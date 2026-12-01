# frozen_string_literal: true

module HybridSubscription
  module Retention
    # Both entry points run under Backend#locked. Only internal callers may omit the token.
    def retention_preview(profile_id, keep)
      retention_plan(profile_id, keep, automatic: false).first
    end

    def prune_releases(profile_id, keep, preview_token: nil)
      result, victims, history = retention_plan(profile_id, keep, automatic: preview_token.nil?)
      unless preview_token.nil? || preview_token == result['token']
        raise Error, 'Release history changed; preview again before pruning.'
      end
      return result if victims.empty?

      root = path('releases')
      victims.each_value do |directory, retired, _|
        File.rename(directory, retired) unless directory == retired
      end
      # Persist removal from the selectable namespace before changing rollback history.
      File.open(root, &:fsync)
      victims.each_value do |_, retired, files|
        files.each { |name| File.unlink(File.join(retired, name)) }
        File.open(retired, &:fsync)
      end
      # Keep the empty directories as recovery markers until the history write is durable.
      if victims.keys.any? { |id| history.key?(id) }
        atomic(path('publication-history.json'), history.except(*victims.keys))
      end
      File.open(@dir, &:fsync)
      victims.each_value { |_, retired, _| Dir.rmdir(retired) }
      File.open(root, &:fsync)
      result
    end

    private

    def retention_plan(profile_id, keep, automatic:)
      retention_directory!(@dir)
      retention_regular?(path('config.json'))
      row = profile(config, profile_id)
      keep = bounded_count(automatic ? row.fetch('release_keep', 0) : keep, 'Release retention count')
      victims = {}
      signature = Digest::SHA256.new << JSON.generate([profile_id, keep])
      bytes = 0
      unless keep.zero?
        root = path('releases')
        retention_directory!(root)
        active = retention_state('published.json')
        raw = retention_state('publication-history.json')
        history = publication_history(active, raw)
        signature << JSON.generate([active[profile_id]])
        victims = retention_candidates(profile_id, keep, active, history)
        bytes = retention_inventory(victims, signature)
      end
      result = {'count'=>victims.size, 'bytes'=>bytes, 'token'=>signature.hexdigest}
      [result, victims, raw]
    end

    def retention_candidates(profile_id, keep, active, history)
      prefix = ".prune.#{profile_id}."
      pinned = active.values + retention_references
      previous = history.each_key.filter_map do |id|
        directory = release_path(id)
        next unless retention_directory!(directory, optional: true)
        manifest = retention_manifest(directory, id)
        id if manifest['profile'] == profile_id && id != active[profile_id]
      end
      # Legacy history records first publication. Rollbacks did not reorder those entries.
      retained = previous.select { |id| history[id]['last_active'] == true }.last(keep)
      victims = {}
      if retained.size == keep
        (previous - retained - pinned).each do |id|
          victims[id] = [release_path(id), path('releases', prefix + id)]
        end
      end
      Dir.children(path('releases')).each do |name|
        next unless name.start_with?(prefix)
        id = name.delete_prefix(prefix)
        live = release_path(id)
        retired = path('releases', name)
        retention_directory!(retired)
        if pinned.include?(id) || retention_directory!(live, optional: true)
          raise Error, 'Retired release conflicts with an existing release reference.'
        end
        if !history.key?(id) && !Dir.empty?(retired)
          raise Error, 'Nonempty retired release has no publication history.'
        end
        if retention_regular?(File.join(retired, 'manifest.json')) && retention_manifest(retired, id)['profile'] != profile_id
          raise Error, 'Retired release does not belong to this profile.'
        end
        victims[id] = [retired, retired]
      end
      retained.each { |id| verify_retained_release!(id) } unless victims.empty?
      victims
    end

    def verify_retained_release!(id)
      directory = release_path(id)
      manifest = retention_manifest(directory, id)
      files = manifest.fetch('formats').map { |format| filename(format) }
      complete = files.any? && (files + ['config.json']).all? { |name| retention_regular?(File.join(directory, name)) }
      raise Error, 'Retained rollback release failed its integrity check.' unless complete && artifacts_intact?(manifest)
    end

    def retention_inventory(victims, signature)
      links = Hash.new(0)
      bytes = 0
      allowed = %w[manifest.json config.json] + Backend::FORMATS.map { |format| filename(format) }
      victims.keys.sort.each do |id|
        directory, retired = victims.fetch(id)
        names = Dir.children(directory).sort
        victims[id] << names
        stat = File.lstat(directory)
        signature << JSON.generate([id, directory == retired, stat.dev, stat.ino])
        names.each do |name|
          stat = File.lstat(File.join(directory, name))
          raise Error, 'Unsafe file in release directory.' unless allowed.include?(name) && stat.file?
          signature << JSON.generate([name, stat.dev, stat.ino, stat.size, stat.blocks, stat.nlink, stat.ctime.to_i, stat.ctime.nsec])
          if stat.nlink > 1
            inode = [stat.dev, stat.ino]
            links[inode] += 1
            next if links[inode] < stat.nlink
          end
          bytes += [stat.size, stat.blocks * 512].min
        end
      end
      bytes
    end

    def retention_references
      intents = retention_state('pending-publications.json').values + retention_state('pending-applies.json').values
      jobs = File.join(@runtime, 'jobs')
      retention_directory!(@runtime)
      retention_directory!(jobs)
      Dir.children(jobs).each do |name|
        next unless name.end_with?('.json')
        file = File.join(jobs, name)
        raise Error, 'Missing job record.' unless retention_regular?(file)
        job = read(file)
        intents << job if %w[queued running].include?(job['state'])
      end
      intents.map { |item| item['release'] }
    end

    def retention_manifest(directory, id)
      file = File.join(directory, 'manifest.json')
      raise Error, 'Missing release manifest.' unless retention_regular?(file)
      manifest = read(file)
      raise Error, 'Release manifest identifier mismatch.' unless manifest['id'] == id
      check_id(manifest['profile'])
      manifest
    end

    def retention_state(name)
      file = path(name)
      retention_regular?(file) ? read(file) : {}
    end

    def retention_regular?(file)
      raise Error, 'Unsafe retention state file.' unless File.lstat(file).file?
      true
    rescue Errno::ENOENT
      false
    end

    def retention_directory!(directory, optional: false)
      raise Error, 'Unsafe release storage directory.' unless File.lstat(directory).directory?
      true
    rescue Errno::ENOENT
      raise unless optional
      false
    end
  end
end
