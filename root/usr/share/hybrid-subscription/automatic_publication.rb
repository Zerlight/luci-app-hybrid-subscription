# frozen_string_literal: true

module HybridSubscription
  module AutomaticPublication
    FREE_SPACE_RESERVE = 4 * 1024 * 1024

    def pending_publications
      read(path('pending-publications.json'))
    end

    # The caller holds the state lock. Only changes to outstanding work touch flash.
    def update_pending
      pending = pending_publications
      before = JSON.generate(pending)
      yield pending
      atomic(path('pending-publications.json'), pending) unless JSON.generate(pending) == before
    end

    def node_revision(meta)
      meta.fetch('node_revision') { meta['generation'] }
    end

    def record_publications(profiles, source, before_revision)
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
          item.delete('retry_at')
          item.delete('attempt')
        end
      end
    end

    def trim_publications(c)
      profiles = c['profiles'].to_h { |p| [p['id'], p] }
      update_pending do |pending|
        pending.delete_if do |id, item|
          p = profiles[id]
          item['sources'].select! { |source, _| Array(p && p['sources']).include?(source) }
          !p || p['auto_publish'] != true || item['sources'].empty?
        end
      end
    end

    def forget_publication(id, ticket = nil)
      update_pending { |items| items.delete(id) if !ticket || items.dig(id, 'ticket') == ticket }
    end

    def skip_publication(id, job)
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
      reconcile_jobs
      pending = pending_publications
      pending = pending.slice(*ids) if ids
      return {} if ids && pending.empty?
      records = all_jobs
      order = records.last&.fetch('order', 0).to_i
      latest = records.select { |j| j['kind'] == 'auto_publish' }.to_h { |j| [j['ticket'], j] }
      jobs = {}
      pending.each do |id, item|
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

    def artifacts_intact?(manifest)
      manifest['formats'].all? do |format|
        Digest::SHA256.file(File.join(release_path(manifest['id']), filename(format))).hexdigest == manifest['sha256'][format]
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
