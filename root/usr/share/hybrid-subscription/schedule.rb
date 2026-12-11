# frozen_string_literal: true

module HybridSubscription
  module Schedule
    DAILY_TIME = /\A(?:[01][0-9]|2[0-3]):[0-5][0-9]\z/
    # Recognize only a standalone root ubus command with one literal source argument.
    DAILY_CRON = %r{
      \A[ \t]*([0-9]{1,2})[ \t]+([0-9]{1,2})[ \t]+\*[ \t]+\*[ \t]+\*[ \t]+
      /bin/ubus[ \t]+call[ \t]+luci\.hybrid_subscription[ \t]+refresh[ \t]+
      '[ \t]*\{[ \t]*"source"[ \t]*:[ \t]*"([a-z][a-z0-9_-]{0,47})"[ \t]*\}[ \t]*'[ \t]*\z
    }x

    def schedule_crontab
      '/etc/crontabs/root'
    end

    def schedule_cron_times
      times = {}
      File.foreach(schedule_crontab, mode: 'rb', chomp: true) do |line|
        match = DAILY_CRON.match(line)
        next unless match
        minute, hour = match[1].to_i, match[2].to_i
        next if minute > 59 || hour > 23
        (times[match[3]] ||= []) << format('%02d:%02d', hour, minute)
      end
      times
    rescue Errno::ENOENT
      {}
    rescue SystemCallError, IOError
      nil
    end

    def schedule_now
      Time.now.getlocal
    end

    def schedule_mode(row)
      mode = row.fetch('update_mode', 'manual')
      mode == 'interval' ? 'scheduled' : mode
    end

    def schedule_enabled?(row)
      row['enabled'] != false && !row['url'].to_s.empty?
    end

    # Called inside save_config's lock, after restoring the saved subscription URL.
    # Explicit adoption binds this source's original cron minute in the config commit.
    # LuCI owns subsequent timing even if the old command remains or changes.
    def validate_schedule!(row, old)
      mode = schedule_mode(row)
      raise Error, 'Unsupported update mode' unless %w[manual scheduled daily].include?(mode)
      row['update_mode'] = mode if row.key?('update_mode')
      row['interval'] = Integer(row.fetch('interval', 86_400))
      raise Error, 'Scheduled update interval must be at least 300 seconds' if row['interval'] < 300
      if mode == 'daily' && !(row['daily_time'].is_a?(String) && DAILY_TIME.match?(row['daily_time']))
        raise Error, 'Daily update time must be HH:MM (00:00 to 23:59)'
      end

      adopt = row.delete('adopt_cron') == true
      row.delete('adopted_cron')
      row['adopted_cron'] = old['adopted_cron'] if old && old['adopted_cron']
      return if row['adopted_cron']
      selecting = schedule_enabled?(row) && mode != 'manual' &&
        (!old || !schedule_enabled?(old) || schedule_mode(old) != mode ||
          (mode == 'daily' && old['daily_time'] != row['daily_time']))
      return unless adopt || selecting

      cron = schedule_cron_times
      raise Error, 'Cannot read the system cron schedule' unless cron
      times = cron.fetch(row['id'], [])
      return if !adopt && times.empty?
      raise Error, 'Confirm adoption of the existing daily cron schedule' unless adopt
      unless mode == 'daily' && schedule_enabled?(row) && times == [row['daily_time']]
        raise Error, 'Adoption requires one matching standalone daily cron entry for this enabled source'
      end
      at = schedule_now
      day = Time.utc(at.year, at.month, at.day)
      # Adoption before the slot includes today. At or after it, begin tomorrow
      # because the unmarked cron request may already have consumed today's pull.
      day -= 86_400 if at < daily_slot(day, row['daily_time'])
      row['adopted_cron'] = {'time'=>row['daily_time'], 'through'=>day.strftime('%F')}
    end

    def daily_slot(day, hhmm)
      hour, minute = hhmm.split(':').map(&:to_i)
      # Prefer the daylight occurrence of a repeated hour. Ruby advances a skipped hour.
      Time.local(0, minute, hour, day.day, day.month, day.year, nil, nil, true, nil)
    end

    def schedule_claim_path(row)
      path('schedule-' + check_id(row['id']) + '.json')
    end

    def scheduled_through(row)
      [row.dig('adopted_cron', 'through').to_s, read(schedule_claim_path(row), '')].max
    end

    def interval_due(row, meta)
      stamp = meta['attempt_at']
      last = stamp && /\A(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)Z\z/.match(stamp.to_s)
      (last ? Time.utc(*last.captures.map(&:to_i)).to_i : 0) + row.fetch('interval', 86_400).to_i
    rescue ArgumentError
      0
    end

    def schedule_driver(row, cron)
      return 'none' unless schedule_enabled?(row)
      unless row['adopted_cron']
        return 'unknown' unless cron
        return 'external' if cron[row['id']]
      end
      schedule_mode(row) == 'manual' ? 'none' : 'scheduler'
    end

    # Supply one schedule_cron_times snapshot for an entire status response.
    def schedule_status(row, meta, cron: schedule_cron_times, at: schedule_now)
      mode = schedule_mode(row)
      times = cron&.fetch(row['id'], []) || []
      driver = schedule_driver(row, cron)
      run = case driver
      when 'external'
        times.map { |time| next_daily_slot(at, time, '', external: true) }.min
      when 'scheduler'
        if mode == 'daily'
          next_daily_slot(at, row.fetch('daily_time'), scheduled_through(row), external: false)
        else
          [Time.at(interval_due(row, meta)), at].max
        end
      end
      {'mode'=>mode, 'daily_time'=>row['daily_time'], 'driver'=>driver,
       'legacy_time'=>times.one? ? times.first : nil, 'adopted_time'=>row.dig('adopted_cron', 'time'),
       'cron_adopted'=>!!row['adopted_cron'], 'timezone'=>at.strftime('%Z (UTC%:z)'),
       'next_local'=>run&.strftime('%F %R %Z (UTC%:z)'), 'next_at'=>run&.to_i}
    end

    def next_daily_slot(at, time, through, external:)
      day = Time.utc(at.year, at.month, at.day)
      if through >= day.strftime('%F')
        day = Time.utc(*through.split('-').map(&:to_i)) + 86_400
      end
      slot = daily_slot(day, time)
      return daily_slot(day + 86_400, time) if external && at.to_i / 60 > slot.to_i / 60
      [slot, at].max
    end

    # The queue retains true for legacy interval jobs and the day/time token for daily jobs.
    def scheduled_refresh_current?(row, scheduled, started: false)
      return true unless scheduled
      return false unless row && schedule_enabled?(row)
      return false unless started || schedule_driver(row, schedule_cron_times) == 'scheduler'
      return schedule_mode(row) == 'scheduled' if scheduled == true
      return false unless schedule_mode(row) == 'daily' && scheduled.is_a?(Array) &&
        scheduled.size == 2 && scheduled.last == row['daily_time']
      return true if started
      at = schedule_now
      scheduled.first == at.strftime('%F') && at >= daily_slot(at, row['daily_time'])
    end

    # Under state.lock, reserve the day before dispatch. A crash in between
    # consumes this slot because replay could spend a second provider pull.
    def enqueue_daily_locked(row, at)
      day = at.strftime('%F')
      time = row.fetch('daily_time')
      return if at < daily_slot(at, time) || scheduled_through(row) >= day
      file = schedule_claim_path(row)
      atomic(file, day)
      File.open(@dir, &:fsync)
      enqueue_locked('refresh', row['id'], scheduled: [day, time])
    end

    # A crond with an older table can still invoke a recently removed or retimed command.
    # Keep its next possible minute in tmpfs. A reboot also discards crond's old table.
    def legacy_minutes_locked(row, cron, at)
      original = row.fetch('adopted_cron').fetch('time')
      file = File.join(@runtime, 'cron-' + check_id(row['id']) + '.json')
      previous = read(file, {'active'=>[], 'retired'=>{}})
      active = cron ? (cron.fetch(row['id'], []).uniq - [original]).sort : previous.fetch('active')
      retired = previous.fetch('retired').select { |minute, until_min| until_min >= at.to_i / 60 && !active.include?(minute) }
      (previous.fetch('active') - active).each do |minute|
        retired[minute] = next_daily_slot(at, minute, '', external: true).to_i / 60
      end
      state = {'active'=>active, 'retired'=>retired}
      atomic(file, state) if state != previous
      [original] + active + retired.keys
    end

    def tick_schedules
      locked do
        cron = schedule_cron_times
        config['sources'].each do |row|
          at = schedule_now
          legacy_minutes_locked(row, cron, at) if row['adopted_cron']
          next unless schedule_driver(row, cron) == 'scheduler'
          mode = schedule_mode(row)
          if mode == 'daily'
            enqueue_daily_locked(row, at)
          elsif mode == 'scheduled'
            meta = read(source_path(row['id'])).fetch('meta', {})
            enqueue_locked('refresh', row['id'], scheduled: true) if at.to_i >= interval_due(row, meta)
          end
        end
      end
    end

    # An unmarked RPC in a known cron minute shares the daily claim. LuCI sends
    # manual=true to allow an explicit pull during that same minute.
    def request_refresh(id, manual: false)
      received = schedule_now
      locked do
        row = source(config, id)
        minute = received.strftime('%R')
        if manual == true || !row['adopted_cron'] ||
            !legacy_minutes_locked(row, schedule_cron_times, received).include?(minute)
          return {'job'=>enqueue_locked('refresh', id)}
        end
        at = schedule_now
        if schedule_enabled?(row) && schedule_mode(row) == 'daily' && row['daily_time'] == minute &&
            received.strftime('%F') == at.strftime('%F')
          job = enqueue_daily_locked(row, at)
          return {'job'=>job} if job
        end
        {'skipped'=>true}
      end
    end
  end
end
