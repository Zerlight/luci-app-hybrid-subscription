# frozen_string_literal: true
require 'minitest/autorun'
require 'tmpdir'
require_relative '../root/usr/share/hybrid-subscription/backend'

class ScheduleTest < Minitest::Test
  ID = 'sample-feed'
  LEGACY = %q(0 5 * * * /bin/ubus call luci.hybrid_subscription refresh '{"source":"sample-feed"}')

  class Router < HybridSubscription::Backend
    attr_accessor :clock, :during_fetch, :fail_spawn
    attr_reader :pulls

    def initialize(*args)
      super(*args, adapter: self)
      @pulls = 0
    end

    def schedule_now; clock; end
    def now; clock.getutc.strftime('%Y-%m-%dT%H:%M:%SZ'); end
    def schedule_crontab; path('crontab'); end
    def download_routes; self; end
    def proxy?; false; end
    def for_url(_url, direct:); [[], '', nil]; end

    def spawn_worker(_id)
      raise Errno::EAGAIN if fail_spawn
      Process.pid
    end

    def command(argv, **)
      raise 'Unexpected command' unless argv.first == 'curl' && argv.include?('--output')
      @pulls += 1
      during_fetch&.call
      File.write(argv.fetch(argv.index('--output') + 1), <<~YAML)
        proxies:
          - {name: Example, type: trojan, server: example.test, port: 443, password: fixture}
      YAML
      File.write(argv.fetch(argv.index('--dump-header') + 1), '')
      "200\n"
    end
  end

  def setup
    @tz = ENV['TZ']
    ENV['TZ'] = 'Asia/Kathmandu'
    @tmp = Dir.mktmpdir
    @router = Router.new(File.join(@tmp, 'data'), File.join(@tmp, 'run'))
    @router.clock = Time.local(2025, 2, 12, 4, 59)
    save('id'=>ID, 'name'=>'Example', 'url'=>'https://example.test/sub', 'max_attempts'=>1)
  end

  def teardown
    ENV['TZ'] = @tz
    FileUtils.remove_entry(@tmp)
  end

  def row
    @router.config.fetch('sources').first
  end

  def save(changes)
    config = @router.config
    source = config.fetch('sources').first || {}
    config['sources'] = [source.merge(changes)]
    @router.save_config('config'=>JSON.generate(config), 'version'=>@router.version)
  end

  def cron(content)
    File.write(@router.schedule_crontab, content)
  end

  def adopt
    cron(LEGACY)
    save('update_mode'=>'daily', 'daily_time'=>'05:00', 'adopt_cron'=>true)
  end

  def status
    @router.schedule_status(row, {})
  end

  def refresh(manual: false)
    args = {'source'=>ID}
    args['manual'] = true if manual
    result = @router.call('refresh', args)
    assert result['ok'], result.inspect
    result
  end

  def test_time_validation_and_interval_compatibility
    [nil, 500, '5:00', '24:00', '23:60', '00:00 ', "01:02\n"].each do |time|
      assert_raises(HybridSubscription::Error) { save('update_mode'=>'daily', 'daily_time'=>time) }
    end
    assert_raises(HybridSubscription::Error) { save('update_mode'=>'hourly') }
    assert_raises(HybridSubscription::Error) { save('interval'=>299) }
    %w[scheduled interval].each do |mode|
      save('update_mode'=>mode, 'interval'=>'300')
      assert_equal 'scheduled', row['update_mode']
      assert_equal 'scheduled', status['mode']
      assert @router.scheduled_refresh_current?(row, true)
      @router.atomic(@router.source_path(ID), {'meta'=>{'attempt_at'=>'2025-02-11T23:11:00Z'}})
      @router.tick_schedules
      assert_empty @router.jobs
    end
    @router.clock += 120
    @router.tick_schedules
    assert_equal true, @router.jobs.fetch(0)['scheduled']
  end

  def test_queued_refresh_yields_to_new_external_cron
    save('update_mode'=>'scheduled', 'interval'=>300)
    @router.tick_schedules
    job = @router.jobs.fetch(0)
    cron(LEGACY)
    assert_equal 'external', status['driver']
    @router.run_job(job['id'])
    assert @router.job_status(job['id']).dig('result', 'skipped')
    assert_equal 0, @router.pulls
    @router.clock += 60
    @router.run_job(refresh.fetch('job'))
    assert_equal 1, @router.pulls
  end

  def test_manual_file_only_and_disabled_sources
    @router.tick_schedules
    assert_nil status['next_at']
    save('enabled'=>false, 'update_mode'=>'daily', 'daily_time'=>'00:00')
    @router.tick_schedules
    config = @router.config
    config['sources'] << row.merge('id'=>'file', 'enabled'=>true, 'url'=>'')
    @router.save_config('config'=>JSON.generate(config), 'version'=>@router.version)
    @router.tick_schedules
    assert_empty @router.jobs
    assert_nil @router.schedule_status(@router.config['sources'].last, {})['next_local']
  end

  def test_only_exact_single_source_command_can_be_adopted
    unrelated = [LEGACY.sub(ID, 'other'), '#' + LEGACY, LEGACY + ' >/tmp/log',
      LEGACY + ' && true', LEGACY.sub('/bin/ubus', 'ubus'), LEGACY.sub('0 5', '*/5 *'),
      LEGACY.sub('0 5', '60 24'), LEGACY.sub('{"source":', '{"manual":true,"source":')]
    cron(unrelated.join("\n"))
    assert_nil status['legacy_time']
    options = {'update_mode'=>'daily', 'daily_time'=>'05:00', 'adopt_cron'=>true}
    assert_raises(HybridSubscription::Error) { save(options) }
    content = (unrelated + [LEGACY]).join("\n") + "\n"
    cron(content)
    assert_equal '05:00', status['legacy_time']
    save('name'=>'Renamed', 'adopted_cron'=>{'time'=>'00:00'})
    refute row.key?('adopted_cron')
    assert_raises(HybridSubscription::Error) { save(options.merge('adopt_cron'=>false)) }
    assert_raises(HybridSubscription::Error) { save(options.merge('daily_time'=>'06:00')) }
    cron(content + LEGACY)
    assert_raises(HybridSubscription::Error) { save(options) }
    cron(content)
    save(options)
    refute row.key?('adopt_cron')
    save('adopted_cron'=>{'time'=>'09:00'}, 'name'=>'Updated')
    assert_equal '05:00', status['adopted_time']
    assert_equal content, File.read(@router.schedule_crontab)
  end

  def test_cron_whitespace_and_mixed_duplicate_entries
    spaced = "0 5 * * * /bin/ubus  call\tluci.hybrid_subscription  refresh\t' { \"source\"\t: \"sample-feed\" } '"
    cron(spaced)
    daily = {'update_mode'=>'daily', 'daily_time'=>'05:00'}
    assert_equal '05:00', status['legacy_time']
    assert_raises(HybridSubscription::Error) { save(daily) }
    ['0 5', '15 6'].each do |fields|
      cron([LEGACY, spaced.sub('0 5', fields)].join("\n"))
      assert_nil status['legacy_time']
      assert_raises(HybridSubscription::Error) { save(daily.merge('adopt_cron'=>true)) }
      refute row.key?('adopted_cron')
    end

    cron(spaced)
    save(daily.merge('adopt_cron'=>true))
    @router.clock += 60
    @router.tick_schedules
    @router.run_job(@router.jobs.fetch(0).fetch('id'))
    assert refresh['skipped']
    cron(spaced.sub('0 5', '1 5'))
    @router.clock += 60
    assert refresh['skipped']
    assert_equal 1, @router.jobs.size
    assert_equal 1, @router.pulls
  end

  def test_tick_and_legacy_rpc_race_without_cron_daemon
    adopt
    assert_equal 'scheduler', status['driver']
    assert_equal Time.local(2025, 2, 12, 5).to_i, status['next_at']
    assert_includes status['next_local'], 'UTC+05:45'
    assert_includes status['timezone'], 'UTC+05:45'
    @router.clock += 60
    workers = 8.times.map do |index|
      Thread.new { index.even? ? @router.tick_schedules : @router.request_refresh(ID) }
    end
    workers.each(&:value)
    assert_equal 1, @router.jobs.size
    job = @router.jobs.first
    assert_equal ['2025-02-12', '05:00'], job.fetch('scheduled')
    @router.during_fetch = -> { raise HybridSubscription::Error, 'Download failed' }
    @router.run_job(job.fetch('id'))
    assert_equal 'failed', @router.job_status(job.fetch('id'))['state']
    assert_equal 1, @router.pulls
    assert refresh['skipped']
    @router.tick_schedules
    assert_equal 1, @router.jobs.size
    assert_equal Time.local(2025, 2, 13, 5).to_i, status['next_at']
    @router.clock += 86_400
    @router.tick_schedules
    assert_equal 2, @router.jobs.size
  end

  def test_manual_rpc_after_adoption_and_explicit_override_in_the_cron_minute
    adopt
    @router.clock += 60
    @router.run_job(refresh.fetch('job'))
    assert refresh['skipped']
    @router.run_job(refresh(manual: true).fetch('job'))
    @router.clock += 60
    @router.run_job(refresh.fetch('job'))
    assert_equal 3, @router.pulls
  end

  def test_cron_retimed_removed_and_gui_retimed_or_disabled
    adopt
    save('daily_time'=>'07:00')
    @router.clock += 60
    assert refresh['skipped']
    cron(LEGACY.sub('0 5', '15 6'))
    @router.tick_schedules
    assert_equal '06:15', status['legacy_time']
    @router.clock = Time.local(2025, 2, 12, 6, 15)
    File.unlink(@router.schedule_crontab)
    assert refresh['skipped']
    assert_empty @router.jobs
    @router.clock = Time.local(2025, 2, 12, 7, 2)
    @router.tick_schedules
    assert_equal 1, @router.jobs.size
    @router.run_job(@router.jobs.first['id'])
    save('update_mode'=>'manual')
    @router.clock = Time.local(2025, 2, 13, 5)
    assert refresh['skipped']
    @router.tick_schedules
    assert_equal 1, @router.jobs.size
    @router.clock += 60
    @router.run_job(refresh.fetch('job'))
    save('update_mode'=>'interval', 'interval'=>300)
    @router.clock = Time.local(2025, 2, 14, 5)
    assert refresh['skipped']
    @router.atomic(@router.source_path(ID), {'meta'=>{}})
    @router.tick_schedules
    assert_equal true, @router.jobs.first['scheduled']
  end

  def test_cutover_after_due_time_and_reboot_after_failed_dispatch
    @router.clock += 60
    adopt
    @router.tick_schedules
    assert refresh['skipped']
    assert_empty @router.jobs
    @router.clock += 86_400
    @router.fail_spawn = true
    @router.tick_schedules
    assert_equal 'failed', @router.jobs.first['state']
    rebooted = Router.new(@router.dir, File.join(@tmp, 'after-reboot'))
    rebooted.clock = @router.clock
    rebooted.tick_schedules
    assert_equal({'skipped'=>true}, rebooted.request_refresh(ID))
    rebooted.clock -= 86_400
    rebooted.tick_schedules
    assert_empty rebooted.jobs
    rebooted.clock += 2 * 86_400
    rebooted.tick_schedules
    assert_equal 1, rebooted.jobs.size
  end

  def test_midnight_completion_and_queue_rollover
    @router.clock = Time.local(2025, 2, 12, 23, 59)
    save('update_mode'=>'daily', 'daily_time'=>'23:59')
    @router.tick_schedules
    job = @router.jobs.first
    @router.during_fetch = -> { @router.clock += 61 }
    @router.run_job(job['id'])
    assert_equal 'completed', @router.job_status(job['id'])['state']
    assert_equal 1, @router.pulls
    refute @router.scheduled_refresh_current?(row, job['scheduled'])
    assert @router.scheduled_refresh_current?(row, job['scheduled'], started: true)
    refute @router.scheduled_refresh_current?(row.merge('daily_time'=>'22:00'), job['scheduled'], started: true)
    @router.clock = Time.local(2025, 2, 13, 23, 59)
    @router.tick_schedules
    yesterday = @router.jobs.first
    @router.clock += 120
    save('daily_time'=>'00:01')
    @router.tick_schedules
    today = @router.jobs.first
    refute_equal yesterday['id'], today['id']
    assert_equal today['id'], refresh.fetch('job')
    @router.run_job(yesterday['id'])
    assert @router.job_status(yesterday['id']).dig('result', 'skipped')
    @router.run_job(today['id'])
    assert_equal 2, @router.pulls
  end

  def test_crash_between_durable_claim_and_queue_creation
    adopt
    @router.clock += 60
    @router.stub(:enqueue_locked, ->(*, **) { raise IOError, 'Queue unavailable' }) do
      assert_raises(IOError) { @router.tick_schedules }
    end
    assert_empty @router.jobs
    rebooted = Router.new(@router.dir, File.join(@tmp, 'empty-queue'))
    rebooted.clock = @router.clock
    rebooted.tick_schedules
    assert_equal({'skipped'=>true}, rebooted.request_refresh(ID))
    assert_empty rebooted.jobs
  end

  def test_dst_gap_and_both_occurrences_of_repeated_hour
    ENV['TZ'] = 'America/New_York'
    @router.clock = Time.local(2025, 3, 9, 1, 30)
    save('update_mode'=>'daily', 'daily_time'=>'02:30')
    assert_equal Time.local(2025, 3, 9, 3, 30).to_i, status['next_at']
    assert_includes status['next_local'], 'UTC-04:00'
    @router.clock = Time.utc(2025, 11, 2, 5, 29).getlocal
    save('daily_time'=>'01:30')
    assert_equal Time.utc(2025, 11, 2, 5, 30).to_i, status['next_at']
    @router.clock += 60
    @router.tick_schedules
    @router.run_job(@router.jobs.first['id'])
    @router.clock += 3600
    @router.tick_schedules
    assert_equal 1, @router.jobs.size
    assert_equal Time.local(2025, 11, 3, 1, 30).to_i, status['next_at']
    assert_includes status['next_local'], 'UTC-05:00'
  end
end
