# frozen_string_literal: true

module HybridSubscription
  module AutomaticPublication
    class PublicationReview < StandardError
      attr_reader :kind
      def initialize(kind, message)
        @kind = kind
        super(message)
      end
    end

    def publication_error!(auto_job, message)
      raise PublicationReview.new('validation', message) if auto_job
      raise Error, message
    end

    def review_input(c, profile, cache)
      id = profile.fetch('id')
      compatibility = Compatibility.new(c, {})
      options = client_update_options(profile)
      settings = c['settings'].slice('base_url', 'access_mode') if options['enabled']
      revisions = cache.transform_values { |source| node_revision(source.fetch('meta', {})) }
      Digest::SHA256.hexdigest(JSON.generate([compatibility.source_fingerprint(id), compatibility.strategy_status(id), options, settings, revisions]))
    end

    FREE_SPACE_RESERVE = 4 * 1024 * 1024

    def pending_publications
      read(path('pending-publications.json'))
    end

    # A staged history entry becomes eligible only when its release pointer commits.
    def publication_history(active = published, entries = read(path('publication-history.json')))
      entries.each_with_object({}) do |(release, entry), history|
        profile = entry['staged_for']
        history[release] = entry.reject { |key, _| key == 'staged_for' } if !profile || active[profile] == release
      end
    end

    def stage_apply(profile, release, automatic)
      intents = read(path('pending-applies.json'))
      queued = all_jobs.reverse.find { |j| j['kind'] == 'apply' && %w[queued running].include?(j['state']) }
      last_id, last = intents.to_a.last
      job = queued['id'] if queued && !queued['openclash_stopped'] && queued['release'] == release && (!last || last_id == queued['id'])
      job ||= last_id if !queued && last && !last['outcome'] && !last['openclash_stopped'] && last['release'] == release
      job ||= 'j' + random[0,24]
      intents[job] = {'profile'=>profile, 'release'=>release, 'automatic'=>automatic}
      atomic(path('pending-applies.json'), intents)
      job
    end

    def finish_apply(id)
      intents = read(path('pending-applies.json'))
      return unless intents.key?(id)
      # A later completed apply supersedes older dispatches that never started.
      intents.each do |job_id, item|
        item['outcome'] ||= apply_outcome(read(job_file(job_id))) || {'apply'=>'skipped'}
        break if job_id == id
      end
      save_apply_outcomes(intents)
    end

    def save_apply_outcomes(intents)
      file = path('pending-applies.json')
      atomic(file, intents) unless read(file) == intents
      File.open(@dir, &:fsync)
      # Keep the terminal outcome until its publication and its report are both durable.
      staged = publication_receipts.values.filter_map { |receipt| receipt['apply_job'] }
      delivered = intents.reject! do |id, item|
        item['outcome'] && !staged.include?(id) && report_apply(item['profile'], id, item['outcome'])
      end
      if delivered
        File.open(@dir, &:fsync)
        atomic(path('pending-applies.json'), intents)
        File.open(@dir, &:fsync)
      end
    end

    # The state lock serializes pointer changes, dispatch and worker acknowledgements.
    def recover_applies
      recover_publication_reports
      intents = read(path('pending-applies.json'))
      return if intents.empty?
      active = published
      latest = {}
      intents.each { |id, item| latest[item['profile']] = id if item['release'] == active[item['profile']] }
      reconcile_jobs
      intents.each do |id, item|
        next if item['outcome']
        job = read(job_file(id))
        if job['state'] == 'completed' || (job['state'] == 'failed' && job['started_at'])
          item['outcome'] = apply_outcome(job)
        elsif id != latest[item['profile']] || active[item['profile']] != item['release']
          item['outcome'] = {'apply'=>'skipped'} unless %w[queued running].include?(job['state'])
        elsif job.empty? || job['state'] == 'failed'
          begin
            enqueue_locked('apply', item['profile'], item['release'], automatic: item['automatic'], job_id: id, stopped: item['openclash_stopped'])
          rescue IOError, SystemCallError
            # Keep the intent while the runtime job directory is unavailable.
          end
        elsif item['openclash_stopped'] && job['state'] == 'queued' && !job['openclash_stopped']
          atomic(job_file(id), job.merge('openclash_stopped'=>true))
        end
      end
      save_apply_outcomes(intents) if intents.values.any? { |item| item['outcome'] }
    end

    # The caller holds the state lock. Only changes to outstanding work touch flash.
    def update_pending(file = 'pending-publications.json')
      pending = read(path(file))
      before = JSON.generate(pending)
      yield pending
      atomic(path(file), pending) unless JSON.generate(pending) == before
    end

    def node_revision(meta)
      meta.fetch('node_revision') { meta['generation'] }
    end

    def record_publications(profiles, source, before_revision, stopped: false)
      recover_publication_reports
      active = published
      update_pending do |pending|
        profiles.each do |p|
          id = p['id']
          item = pending[id]
          if !item || item['release'] != active[id]
            item = pending[id] = {'ticket'=>random, 'release'=>active[id], 'sources'=>{}}
          end
          # Stage before replacing the cache. A crash before rename leaves the old revision.
          item['sources'][source] = before_revision unless item['sources'].key?(source)
          item['openclash_stopped'] = true if stopped
          item.delete('retry_at')
          item.delete('attempt')
          item.delete('review')
          item.delete('review_input')
        end
      end
    end

    def trim_publications(c)
      recover_publication_reports
      profiles = c['profiles'].to_h { |p| [p['id'], p] }
      update_pending do |pending|
        pending.delete_if do |id, item|
          p = profiles[id]
          excluded = item['sources'].keys - Array(p && p['sources'])
          report_publication(id, item['ticket'], 'skipped', {}, sources: excluded) unless excluded.empty?
          excluded.each { |source| item['sources'].delete(source) }
          removed = !p || p['auto_publish'] != true || item['sources'].empty?
          if removed
            report_publication(id, item['ticket'], 'skipped')
          elsif item['review'] && item['review_input'] != review_input(c, p, profile_caches(p))
            item.delete('review')
            item.delete('review_input')
            report_publication(id, item['ticket'], 'queued')
          end
          removed
        end
      end
    end

    def forget_publication(id, ticket = nil)
      update_pending { |items| items.delete(id) if !ticket || items.dig(id, 'ticket') == ticket }
    end

    def skip_publication(id, job)
      receipt = publication_receipts[job['ticket']]
      if receipt && (receipt['committed'] || receipt['release'] == published[id])
        recover_publication_reports
        return {'superseded'=>true}
      end
      forget_publication(id, job['ticket']) if job['ticket']
      {'skipped'=>true}
    end

    def triggered?(item, job, p, cache)
      item && item['ticket'] == job['ticket'] && p && p['auto_publish'] == true &&
        published[p['id']] == item['release'] && item['sources'].any? do |id, before|
          state = cache[id]
          Array(p['sources']).include?(id) && state && node_revision(state.fetch('meta', {})) != before
        end
    end

    def profile_caches(p)
      Array(p && p['sources']).to_h { |id| [id, read(source_path(id))] }
    end

    def publication_digest(c, p, cache)
      template = Compatibility.new(c, {}).source_fingerprint(p['id'])
      takeover = c['sources'].select { |s| cache.key?(s['id']) && s['takeover'] == true }.map { |s| s.slice('id', 'openclash_section') }
      Digest::SHA256.hexdigest(JSON.generate([template, client_update_options(p), takeover, cache.transform_values { |s| s['nodes'] }]))
    end

    def schedule_publications(ids: nil, changed: false)
      recover_applies
      reconcile_jobs
      pending = pending_publications
      pending = pending.slice(*ids) if ids
      return {} if ids && pending.empty?
      records = all_jobs
      order = records.last&.fetch('order', 0).to_i
      latest = records.select { |j| j['kind'] == 'auto_publish' }.to_h { |j| [j['ticket'], j] }
      jobs = {}
      pending.each do |id, item|
        next if item['review']
        last = latest[item['ticket']]
        if last && last['state'] == 'queued'
          jobs[id] = last['id']
          next
        end
        retry_at = [item.fetch('retry_at', 0), last&.fetch('retry_at', 0).to_i].max
        next if !changed && (last&.fetch('state') == 'running' || retry_at > Time.now.to_i)
        order += 1
        job = new_job('auto_publish', id, item['release'], order)
        job.merge!('ticket'=>item['ticket'], 'deferred'=>true, 'attempt'=>item.fetch('attempt', 0))
        atomic(job_file(job['id']), job)
        jobs[id] = job['id']
      end
      dispatch_publication
      jobs
    end

    def dispatch_publication
      active = all_jobs.select { |j| j['kind'] == 'auto_publish' && %w[queued running].include?(j['state']) }
      return if active.empty? || active.any? { |j| !j['deferred'] }
      start_worker(active.first)
    end

    def verify_worker!(job)
      current = read(job_file(job['id']))
      unless current['state'] == 'running' && current['pid'] == Process.pid && current['deadline'].to_f >= Time.now.to_f
        raise Error, 'Job has expired; please resubmit'
      end
    end

    def release_snapshot(manifest)
      snapshot = File.join(release_path(manifest['id']), 'config.json')
      return unless File.lstat(snapshot).file?
      bytes = File.binread(snapshot)
      return if manifest.key?('config_sha256') && Digest::SHA256.hexdigest(bytes) != manifest['config_sha256']
      # Older releases have no snapshot digest. Check the profile and source bindings too.
      config = JSON.parse(bytes)
      return unless config.is_a?(Hash)
      %w[profiles sources].each do |key|
        rows = config[key]
        return unless rows.is_a?(Array) && rows.all? { |row| row.is_a?(Hash) && row['id'].is_a?(String) }
      end
      profile = config['profiles'].find { |row| row['id'] == manifest['profile'] }
      return unless profile && profile['sources'].is_a?(Array)
      return unless (profile['sources'] - config['sources'].map { |s| s['id'] }).empty?
      formats = manifest['formats']
      config if formats.is_a?(Array) && !formats.empty? && formats == profile['formats']
    rescue Errno::ENOENT, JSON::ParserError
      nil
    end

    def artifacts_intact?(manifest)
      return false unless manifest['sha256'].is_a?(Hash) && release_snapshot(manifest)
      directory = release_path(manifest['id'])
      manifest['formats'].all? do |format|
        file = File.join(directory, filename(format))
        File.lstat(file).file? && Digest::SHA256.file(file).hexdigest == manifest['sha256'][format]
      end
    rescue Errno::ENOENT
      false
    end

    def available_bytes
      output = command(['df', '-Pk', @dir])
      blocks = output.lines.last.to_s[/\s+\d+\s+\d+\s+(\d+)\s+\d+%\s+/, 1]
      raise Error, 'Could not determine free space for automatic publication.' unless blocks
      blocks.to_i * 1024
    end

    def reserve_space!(bytes)
      # Allow for directory entries, block rounding and atomic metadata replacement.
      raise Error, 'Automatic publication paused to keep 4 MiB of free space.' if available_bytes < FREE_SPACE_RESERVE + bytes + 65536
    end
  end
end
