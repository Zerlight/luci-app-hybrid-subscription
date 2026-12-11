# frozen_string_literal: true
require 'json'
require 'yaml'
require 'digest'
require 'fileutils'
require 'open3'
require 'timeout'
require 'uri'
require 'ipaddr'
require_relative 'engine'
require_relative 'openclash'
require_relative 'quota'
require_relative 'regions'
require_relative 'compatibility'
require_relative 'automatic_publication'
require_relative 'update_reports'
require_relative 'retention'
require_relative 'schedule'

module HybridSubscription
  class Error < StandardError; end unless const_defined?(:Error)
  class Backend
    include AutomaticPublication
    include UpdateReports
    include Retention
    include Schedule
    FORMATS = Engine::FORMATS
    COLLECTIONS = %w[sources profiles groups rule_sets rules rematches sub_rules regions].freeze
    ID = /\A[a-z][a-z0-9_-]{0,47}\z/
    MAX_BYTES = 2 * 1024 * 1024
    attr_reader :dir
    def initialize(dir = '/etc/hybrid-subscription', runtime = '/tmp/hybrid-subscription', adapter: nil, quota_adapter: nil)
      @dir, @runtime = dir, runtime
      @adapter = adapter || OpenClash.new
      @quota_adapter = quota_adapter || Quota.new(command: method(:command))
      [dir, runtime, File.join(dir, 'sources'), File.join(dir, 'releases'), File.join(runtime, 'jobs')].each { |p| FileUtils.mkdir_p(p, mode: 0700); File.chmod(0700, p) }
    end
    def now; Time.now.utc.strftime('%Y-%m-%dT%H:%M:%SZ'); end
    def random; File.binread('/dev/urandom', 24).unpack1('H*'); end
    def check_id(value)
      raise Error, 'Invalid identifier' unless value.is_a?(String) && ID.match?(value)
      value
    end
    def path(*parts); File.join(@dir, *parts); end
    def openclash_stopped?
      @adapter.respond_to?(:service_state) && @adapter.service_state == 'stopped'
    end
    def atomic(file, object, json: true)
      data = json ? JSON.generate(object) : object
      tmp = file + '.tmp-' + random[0, 10]
      File.open(tmp, File::WRONLY | File::CREAT | File::EXCL, 0600) { |f| f.write(data); f.flush; f.fsync }
      yield if block_given?
      File.rename(tmp, file)
    ensure
      File.unlink(tmp) if tmp && File.exist?(tmp)
    end
    def read(file, default = {})
      JSON.parse(File.read(file))
    rescue Errno::ENOENT
      default
    end
    def locked
      File.open(path('state.lock'), File::RDWR | File::CREAT, 0600) { |f| f.flock(File::LOCK_EX); yield }
    end
    def blank_config
      {'schema'=>1, 'settings'=>{'access_mode'=>'lan_token', 'base_url'=>'', 'openclash_auto_apply'=>false, 'openclash_profile'=>'', 'converter_url'=>'http://127.0.0.1:25500'}, 'sources'=>[], 'profiles'=>[], 'groups'=>[], 'rule_sets'=>[], 'rules'=>[], 'rematches'=>[], 'sub_rules'=>[], 'regions'=>[]}
    end
    def config
      c = read(path('config.json'), blank_config)
      %w[rematches sub_rules regions].each { |key| c[key] ||= [] }
      c
    end
    def version(c = config); Digest::SHA256.hexdigest(JSON.generate(c)); end
    def safe_error(error)
      error.to_s.gsub(%r{https?://[^\s\]"']+}, '[URL]').gsub(/[\r\n]+/, ' ')[0, 600]
    end
    def command(argv, seconds: 15, input: nil, gid: nil)
      reader, writer = IO.pipe if input
      output = File.open(File.join(@runtime, 'command-' + random), File::RDWR | File::CREAT | File::EXCL, 0600)
      File.unlink(output.path)
      options = {in: reader || File::NULL, out: output, err: File::NULL, pgroup: true}
      options[:gid] = gid if gid
      pid = Process.spawn(*argv, **options)
      reader&.close
      _, status = Timeout.timeout(seconds) do
        if writer
          begin
            writer.write(input)
          rescue Errno::EPIPE
            # The child's exit status reports an early failure.
          ensure
            writer.close
          end
        end
        Process.wait2(pid)
      end
      pid = nil
      raise Error, "Command failed (#{File.basename(argv.first)})" unless status.success?
      raise Error, 'Command output exceeds size limit' if output.size > MAX_BYTES * 4
      output.rewind
      output.binmode.read
    rescue Timeout::Error
      raise Error, 'Operation timed out; existing cache and published releases remain unchanged'
    ensure
      if pid
        begin; Process.kill('KILL', -pid); rescue Errno::ESRCH; end
        begin; Process.wait(pid); rescue Errno::ECHILD; end
      end
      [reader, writer, output].compact.each { |io| io.close unless io.closed? }
    end
    def url!(url, loopback: false)
      u = URI.parse(url)
      raise Error, 'URL must use HTTP or HTTPS' unless %w[http https].include?(u.scheme) && u.host && !url.match?(/[\x00-\x20\x7f]/)
      raise Error, 'Converter URL must use a loopback address' if loopback && !%w[127.0.0.1 ::1 localhost].include?(u.host)
      u
    rescue URI::InvalidURIError
      raise Error, 'Invalid URL format'
    end
    def sanitized_config(current = config)
      c = current.merge('sources'=>current['sources'].map(&:dup))
      c['sources'].each do |s|
        s['max_attempts'] ||= 1
        %w[url quota_url].each { |key| s['has_'+key] = !s.fetch(key, '').empty?; s[key] = '' }
      end
      c
    end
    def client_update_options(profile)
      enabled = profile.fetch('client_update_enabled', false)
      raise Error, 'Client update option must be a boolean' unless [true, false].include?(enabled)
      interval = profile.fetch('client_update_interval', 24)
      unless interval.is_a?(Integer) || (interval.is_a?(String) && interval.match?(/\A[0-9]+\z/))
        raise Error, 'Client update interval must be a whole number of hours from 1 to 720'
      end
      interval = interval.to_i
      raise Error, 'Client update interval must be a whole number of hours from 1 to 720' unless interval.between?(1, 720)
      {'enabled'=>enabled, 'interval'=>interval}
    end
    def client_update_url(settings, id, format, token)
      base = settings.fetch('base_url', '')
      uri = url!(base)
      raise Error, 'Invalid subscription base URL' if uri.userinfo || uri.query || uri.fragment
      check_id(id); filename(format)
      base.sub(%r{/+\z}, '') + '/cgi-bin/hybrid-subscription?' + URI.encode_www_form('profile'=>id, 'format'=>format, 'token'=>token)
    rescue Error, ArgumentError, TypeError
      raise Error, 'Client update URL is not configured or invalid'
    end
    def client_update_error(options, formats, settings)
      return unless options['enabled'] && (formats & %w[mihomo surge]).any?
      return 'Client updates require token-based download access' if settings['access_mode'] == 'session'
      client_update_url(settings, 'check', 'surge', 'check') if formats.include?('surge')
      nil
    rescue Error => e
      e.message
    end
    def save_config(args)
      locked do
        current = config
        raise Error, 'Configuration was modified in another session; please reload before saving' unless args['version'] == version(current)
        raw = args['config']
        raise Error, 'Configuration exceeds the 2 MiB size limit' unless raw.is_a?(String) && raw.bytesize <= MAX_BYTES
        c = JSON.parse(raw)
        collections = args['collections']
        collections = [] if collections.nil?
        unless collections.is_a?(Array) && collections.all? { |key| (COLLECTIONS + ['settings']).include?(key) } && collections.uniq.length == collections.length
          raise Error, 'Invalid configuration collections'
        end
        unless collections.empty?
          raise Error, 'Partial configuration must be an object' unless c.is_a?(Hash)
          raise Error, 'Partial configuration is missing a selected collection' unless collections.all? { |key| c.key?(key) }
          changes = c
          c = JSON.parse(JSON.generate(current))
          collections.each { |key| c[key] = changes[key] }
        end
        raise Error, 'Unsupported configuration schema version' unless c['schema'] == 1
        %w[rematches sub_rules regions].each { |key| c[key] ||= [] }
        COLLECTIONS.each do |key|
          raise Error, "#{key} must be a list" unless c[key].is_a?(Array) && c[key].length <= 5000
          ids = c[key].map { |row| check_id(row['id']) }
          raise Error, "#{key} contains duplicate identifiers" unless ids.uniq.length == ids.length
        end
        c['sources'].each do |s|
          old = current['sources'].find { |x| x['id'] == s['id'] }
          s['url'] = old.fetch('url', '') if s.fetch('url', '').empty? && old
          s['url'] ||= ''
          url!(s['url']) unless s['url'].empty?
          s.delete('has_url')
          s['quota_url'] = old.fetch('quota_url', '') if s.fetch('quota_url', '').empty? && old
          s['quota_url'] = '' if s.delete('clear_quota_url') == true
          s['quota_url'] ||= ''
          unless s['quota_url'].empty?
            status_uri = url!(s['quota_url'])
            raise Error, 'Quota URL must not contain credentials; use an API token instead' if status_uri.userinfo
            raise Error, 'Dedicated quota URL must not match the subscription URL' if same_url?(s['quota_url'], s['url'])
          end
          s.delete('has_quota_url')
          s['quota_via_subscription'] = false unless s.key?('quota_via_subscription')
          raise Error, 'Quota header query option must be a boolean' unless [true,false].include?(s['quota_via_subscription'])
          s['quota_max_age'] = Integer(s.fetch('quota_max_age', 86400))
          raise Error, 'Quota cache TTL must be between 60 and 31536000 seconds' unless s['quota_max_age'].between?(60,31536000)
          validate_schedule!(s, old)
          if s.key?('drop_percent')
            s['drop_percent'] = bounded_count(s['drop_percent'], 'Node drop percentage')
          end
          attempts = s.fetch('max_attempts') { old ? old.fetch('max_attempts', 1) : 2 }
          raise Error, 'Maximum download attempts must be a whole number from 1 to 6' unless /\A[1-6]\z/.match?(attempts.to_s)
          s['max_attempts'] = attempts.to_i
          raise Error, 'Source name exceeds maximum length' if s.fetch('name', '').bytesize > 200
        end
        Regions.validate!(c['regions'], source_ids: c['sources'].map { |s| s['id'] })
        settings = c['settings']
        raise Error, 'Missing global settings' unless settings.is_a?(Hash)
        raise Error, 'Invalid download access mode' unless %w[lan_token token session].include?(settings['access_mode'])
        url!(settings['base_url']) unless settings.fetch('base_url', '').empty?
        url!(settings.fetch('converter_url', 'http://127.0.0.1:25500'), loopback: true)
        c['profiles'].each do |p|
          raise Error, 'Invalid export format' unless p['formats'].is_a?(Array) && (p['formats'] - FORMATS).empty?
          raise Error, 'Auto-publish option must be a boolean' unless [true, false].include?(p.fetch('auto_publish', false))
          p['release_keep'] = bounded_count(p['release_keep'], 'Release retention count') if p.key?('release_keep')
          updates = client_update_options(p)
          p['client_update_interval'] = updates['interval'] if p.key?('client_update_interval')
          # Editor saves cannot reset the server-owned review baseline.
          previous = current['profiles'].find { |row| row['id'] == p['id'] }
          p.delete('compatibility')
          p['compatibility'] = previous['compatibility'] if previous && previous.key?('compatibility')
        end
        c['rule_sets'].each { |r| FORMATS.each { |format| k = format + '_url'; url!(r[k]) unless r.fetch(k, '').empty? } }
        removed = published.keys - c['profiles'].map { |p| p['id'] }
        raise Error, 'Unpublish the profile before deleting it' unless removed.empty?
        c = c.select { |k,_| (COLLECTIONS + %w[schema settings]).include?(k) }
        raise Error, 'Configuration exceeds the 2 MiB size limit' if JSON.generate(c).bytesize > MAX_BYTES
        atomic(path('config.json'), c)
        trim_publications(c)
        sources = c['sources'].to_h { |row| [row['id'], row] }
        update_reports { |reports| reports.select! { |id, _| sources.key?(id) } }
        current['sources'].each do |old|
          row = sources[old['id']]
          next if row && drop_source_key(row) == drop_source_key(old) && row['enabled'] != false
          cached = read(source_path(old['id']))
          atomic(source_path(old['id']), cached) if cached.delete('candidate')
        end
        {'version'=>version(c)}
      end
    rescue JSON::ParserError, ArgumentError, TypeError
      raise Error, 'Invalid configuration field format'
    end
    def bounded_count(value, label)
      raise Error, "#{label} must be a whole number from 0 to 100" unless /\A(?:0|[1-9]\d?|100)\z/.match?(value.to_s)
      value.to_i
    end
    def source(c, id)
      check_id(id)
      c['sources'].find { |x| x['id'] == id } || (raise Error, 'Subscription source does not exist')
    end
    def profile(c, id)
      check_id(id)
      c['profiles'].find { |x| x['id'] == id } || (raise Error, 'Subscription profile does not exist')
    end
    def source_path(id); path('sources', check_id(id) + '.json'); end
    def caches(c = config)
      c['sources'].each_with_object({}) { |s,h| h[s['id']] = read(source_path(s['id']), {'nodes'=>[], 'meta'=>{}}) }
    end
    def digest_inputs(c, cache)
      # Fetch-attempt timestamps do not change the identity of valid node data.
      Digest::SHA256.hexdigest(JSON.generate([c, cache.transform_values { |x| x['nodes'] }]))
    end
    def engine(c = config, cache = caches(c)); Engine.new(c, cache); end
    def compatibility(args)
      locked do
        current = config
        profile(current, args['profile'])
        Compatibility.new(current, caches(current)).report(args['profile'], review: args['review'] == true).merge('version'=>version(current))
      end
    end
    def compatibility_plan(args, create: false, update: false)
      locked do
        current = config
        profile(current, args['profile'])
        raise Error, 'Use compatibility update to replace an existing draft' if create && args['operation'] == 'reapply'
        args = args.merge('operation'=>'reapply') if update
        if (create || update) && args['version'] != version(current)
          raise Error, 'Configuration was modified in another session; please reload before saving'
        end
        draft, result = Compatibility.new(current, caches(current)).plan(args)
        result['version'] = version(current)
        if create || update
          raise Error, 'Compatibility plan changed; preview the plan again before saving the draft' unless args['plan_token'] == result['plan_token']
          expected = result['changes'].map { |change| change['code'] }.sort
          accepted = args['accepted_changes']
          raise Error, 'Please confirm every compatibility change before saving the draft' unless accepted.is_a?(Array) && accepted.all? { |code| code.is_a?(String) } && accepted.sort == expected
          raise Error, 'Resolve all compatibility errors before saving the draft' unless result['ready']
          atomic(path('config.json'), draft)
          trim_publications(draft)
          result['version'] = version(draft)
          result[update ? 'updated' : 'created'] = true
        end
        result
      end
    end
    def quota(headers); Quota.parse(headers); end
    def same_url?(left, right)
      return false if left.to_s.empty? || right.to_s.empty?
      [left, right].map { |value| u=URI.parse(value); u.fragment=nil; u.normalize.to_s }.uniq.length == 1
    end
    def source_generation(id)
      state = read(source_path(id), {})
      state.fetch('meta', {})['generation'] || Digest::SHA256.hexdigest(JSON.generate(state['nodes']))
    end
    def refresh_current?(id, expected)
      current = config['sources'].find { |s| s['id'] == id }
      current && current['url'] == expected['url'] && current['enabled'] != false &&
        (!expected['source_key'] || drop_source_key(current) == expected['source_key']) &&
        scheduled_refresh_current?(current, expected['scheduled'], started: true) &&
        current.fetch('format', 'auto') == expected['format'] && source_generation(id) == expected['generation']
    end
    def parse_source(content, format)
      raise Error, 'Subscription content exceeds 2 MiB' if content.bytesize > MAX_BYTES
      nodes = Engine.import_nodes(content, format)
      raise Error, 'Subscription contains no valid nodes; previous cache retained' unless nodes.is_a?(Array) && !nodes.empty?
      nodes
    end
    def put_source(id, content, format, headers = '', expected: nil)
      store_nodes(id, content, parse_source(content, format), headers, expected: expected)
    end
    def drop_source_key(row)
      Digest::SHA256.hexdigest(JSON.generate(row.values_at('id', 'url', 'format', 'user_agent', 'drop_percent')))
    end
    def confirm_drop(id, token)
      locked do
        current = config
        row = source(current, id)
        previous = read(source_path(id))
        candidate = previous['candidate']
        unless candidate && candidate.dig('review', 'token') == token && row['enabled'] != false && candidate['source_key'] == drop_source_key(row)
          raise Error, 'Node drop review changed. Refresh the page before confirming.'
        end
        commit_nodes(current, row, previous, candidate.fetch('nodes'), candidate.fetch('sha256'), nil, candidate['attempts'], candidate_fetched_at: candidate.fetch('fetched_at'))
      end
    end
    def store_nodes(id, content, nodes, headers, expected:, attempts: nil)
      sha = Digest::SHA256.hexdigest(content)
      values = quota(headers)
      locked do
        current = config
        row = source(current, id)
        raise Error, 'Source or cache was updated concurrently; discarding stale fetch result' if expected && !refresh_current?(id, expected)
        commit_nodes(current, row, read(source_path(id), {}), nodes, sha, values, attempts)
      end
    end
    def commit_nodes(current, row, previous, nodes, sha, values, attempts, candidate_fetched_at: nil)
      id = row.fetch('id')
      old_nodes = Array(previous['nodes'])
      before, after = [old_nodes, nodes].map { |items| items.to_h { |node| [node['name'], node] } }
      common = before.keys & after.keys
      changes = {'changed'=>old_nodes != nodes, 'initial'=>old_nodes.empty?, 'before_nodes'=>old_nodes.length, 'after_nodes'=>nodes.length,
                 'added'=>(after.keys-before.keys).length, 'removed'=>(before.keys-after.keys).length,
                 'updated'=>common.count { |name| before[name] != after[name] }, 'order_changed'=>common != (after.keys & before.keys)}
      threshold = row.fetch('drop_percent', 0)
      if !candidate_fetched_at && threshold > 0 && !old_nodes.empty? && (old_nodes.size - nodes.size) * 100 >= old_nodes.size * threshold
        review = changes.slice('before_nodes', 'after_nodes').merge('token'=>random)
        old = previous.fetch('meta')
        old['node_revision'] = node_revision(old)
        old.merge!('generation'=>random, 'attempt_at'=>now, 'error'=>nil)
        update_source_quota(old, values)
        previous['candidate'] = {'review'=>review, 'nodes'=>nodes, 'sha256'=>sha, 'fetched_at'=>now, 'attempts'=>attempts, 'source_key'=>drop_source_key(row)}
        atomic(source_path(id), previous)
        record_update(id, attempts, changes: changes, held: true)
        return {'source'=>id, 'nodes'=>old_nodes.size, 'changes'=>changes, 'pending_drop'=>review}
      end
      state = {'nodes'=>changes['changed'] ? nodes : old_nodes, 'meta'=>{'generation'=>random, 'cached_at'=>now, 'attempt_at'=>now, 'sha256'=>sha, 'error'=>nil}}
      state['meta']['last_refresh'] = changes
      old = previous.fetch('meta', {})
      state['meta']['node_revision'] = changes['changed'] ? state['meta']['generation'] : node_revision(old)
      %w[quota quota_generation quota_attempt_at quota_origin quota_error].each { |key| state['meta'][key] = old[key] if old.key?(key) }
      state['meta']['quota_updated_at'] = old.fetch('quota_updated_at', old['cached_at']) if old['quota']
      state['meta']['attempt_at'] = old['attempt_at'] if candidate_fetched_at
      update_source_quota(state['meta'], values)
      affected = current['profiles'].select { |p| Array(p['sources']).include?(id) }
      automatic = affected.select { |p| p['auto_publish'] == true }
      stopped = openclash_stopped?
      record_publications(automatic, id, node_revision(old), stopped: stopped) if changes['changed'] && !automatic.empty?
      atomic(source_path(id), state)
      pending = pending_publications
      profiles = affected.to_h do |profile|
        ticket = pending.dig(profile['id'], 'ticket') if profile['auto_publish'] && pending.dig(profile['id'], 'sources')&.key?(id)
        review = pending.dig(profile['id'], 'review')
        entry = if ticket
          {'ticket'=>ticket, 'state'=>review ? 'review' : 'queued'}
        else
          {'state'=>profile['auto_publish'] ? 'unchanged' : 'manual'}
        end
        [profile['id'], entry]
      end
      record_update(id, attempts, at: candidate_fetched_at || now, changes: changes, profiles: profiles)
      result = {'source'=>id, 'nodes'=>nodes.length, 'cached_at'=>state['meta']['cached_at'], 'changes'=>changes, 'affected_profiles'=>affected.map { |p| p.slice('id', 'name') }}
      result['openclash_stopped'] = true if stopped
      unless automatic.empty?
        jobs = schedule_publications(ids: automatic.map { |p| p['id'] }, changed: changes['changed'])
        result['auto_publish_jobs'] = jobs unless jobs.empty?
      end
      result
    end
    def update_source_quota(meta, values)
      meta.merge!('quota'=>values,'quota_generation'=>random,'quota_updated_at'=>now,'quota_attempt_at'=>now,'quota_origin'=>'subscription_header','quota_error'=>nil) if values
    end
    def refresh_source(id, scheduled: false)
      s, expected = locked do
        current = source(config, id)
        return {'skipped'=>true} if !scheduled_refresh_current?(current, scheduled)
        if scheduled
          state = read(source_path(id), {'nodes'=>[], 'meta'=>{}})
          state['meta']['attempt_at'] = now
          atomic(source_path(id), state)
        end
        [current, {'url'=>current['url'], 'source_key'=>drop_source_key(current), 'format'=>current.fetch('format','auto'), 'generation'=>source_generation(id), 'scheduled'=>scheduled}]
      end
      raise Error, 'No subscription URL configured for this source; import a local file instead' if s.fetch('url', '').empty?
      raise Error, 'Subscription source is disabled' if s['enabled'] == false
      base = File.join(@runtime, 'fetch-' + random)
      body, headers = base + '.body', base + '.headers'
      argv = ['curl', '--disable', '--globoff', '--silent', '--show-error', '--fail', '--connect-timeout', '10', '--max-time', '40', '--max-filesize', MAX_BYTES.to_s, '--proto', '=http,https', '--dump-header', headers, '--output', body, '--write-out', "%{http_code}\n%{redirect_url}", '--config', '-']
      argv += ['--user-agent', s['user_agent']] unless s.fetch('user_agent','').empty?
      url = s['url']
      attempts = []
      routes = @adapter.download_routes
      max_attempts = s.fetch('max_attempts', 1)
      max_attempts.times do |attempt|
        if attempt > 0
          [body, headers].each { |file| File.unlink(file) if File.exist?(file) }
          locked do
            raise Error, 'Source or cache changed during download' unless refresh_current?(id, expected) && source(config, id).fetch('max_attempts', 1) == max_attempts
          end
        end
        begin
          direct = attempt.odd? || !routes.proxy?
          step = {'route'=>direct ? 'direct' : 'proxy', 'outcome'=>'failed'}
          attempts << step
          failure_stage = 'route'
          route, credentials, gid = routes.for_url(url, direct: direct)
          escaped = url.gsub(/[\\"]/) { |char| "\\#{char}" }
          failure_stage = 'request'
          info = command(argv + route, seconds: 45, gid: gid, input: credentials + "url = \"#{escaped}\"\n")
          status, redirect = info.split("\n", 2)
          step['status'] = status.to_i if status.to_s.match?(/\A[1-5]\d\d\z/)
          if %w[301 302 303 307 308].include?(status) && !redirect.to_s.empty?
            raise Error, 'Subscription redirect exceeded the download attempt limit' if attempt + 1 == max_attempts
            target = url!(redirect)
            raise Error, 'Subscription redirect contains credentials' if target.userinfo
            step['outcome'] = 'redirect'
            url = redirect
            next
          end
          raise Error, 'Subscription server did not return a complete HTTP 200 response' unless status == '200'
          response_headers = File.read(headers)
          raise Error, 'Subscription server returned partial content' if response_headers.match?(/^Content-Range:/i)
          content = File.binread(body)
          failure_stage = 'content'
          nodes = parse_source(content, expected['format'])
        rescue Error, OpenClash::Error => error
          step['reason'] = failure_stage
          # Keep only the numeric HTTP status from provider-controlled headers.
          if error.message == 'Command failed (curl)' && (code = failed_http_status(headers))
            step['status'] = code
            error = Error.new("Subscription request failed (HTTP #{code}); cached nodes were kept")
          end
          raise error if attempt + 1 >= max_attempts || !routes.proxy?
          raise error unless locked { refresh_current?(id, expected) }
          next
        end
        step['outcome'] = 'success'
        return store_nodes(id, content, nodes, response_headers, expected: expected, attempts: attempts)
      end
    rescue StandardError => e
      locked do
        if expected && refresh_current?(id, expected)
          state = read(source_path(id), {'nodes'=>[], 'meta'=>{}})
          state['meta']['attempt_at'] = now
          state['meta']['error'] = safe_error(e)
          atomic(source_path(id), state)
          record_update(id, attempts || [], error: safe_error(e))
        end
      end
      raise e
    ensure
      [body, headers].compact.each { |p| File.unlink(p) if File.exist?(p) }
    end
    def failed_http_status(headers)
      data = File.binread(headers, 65536, [File.size(headers)-65536, 0].max)
      code = data.to_s.scan(/^HTTP\/\d+(?:\.\d+)?[ \t]+(\d{3})(?:[ \t]|\r?$)/).last
      code.first.to_i if code && code.first.to_i >= 400
    rescue SystemCallError, IOError
      nil
    end
    def quota_current?(id, expected)
      s = config['sources'].find { |item| item['id'] == id }
      meta = read(source_path(id), {}).fetch('meta', {})
      s && s['url'].to_s == expected['url'] && s['quota_url'].to_s == expected['quota_url'] &&
        (s['quota_via_subscription'] == true) == expected['via_subscription'] &&
        s['user_agent'].to_s == expected['user_agent'] && meta['quota_generation'] == expected['generation']
    end
    def refresh_quota(id)
      s, expected = locked do
        current = source(config,id)
        meta = read(source_path(id), {}).fetch('meta', {})
        [current, {'url'=>current['url'].to_s,'quota_url'=>current['quota_url'].to_s,'via_subscription'=>current['quota_via_subscription']==true,'user_agent'=>current['user_agent'].to_s,'generation'=>meta['quota_generation']}]
      end
      snapshot = @quota_adapter.local_states([s])[id]
      independent = !s['quota_url'].to_s.empty?
      request_url = independent ? s['quota_url'] : (s['quota_via_subscription'] == true ? s['url'] : '')
      unless request_url.to_s.empty?
        uri = url!(request_url)
        raise Error, 'Quota URL must not contain credentials; use an API token instead' if uri.userinfo
        raise Error, 'Dedicated quota URL must not match any subscription URL' if independent && config['sources'].any? { |other| same_url?(request_url,other['url']) }
        raise Error, 'Invalid User-Agent for quota request' if s['user_agent'].to_s.match?(/[[:cntrl:]]/)
        # GET may consume a timed subscription window even when only headers are
        # read. Subscription URLs require opt-in; never follow redirects or retry.
        escaped = request_url.gsub(/[\\"]/) { |char| "\\#{char}" }
        request = "url = \"#{escaped}\"\n"
        argv = ['curl','--disable','--globoff','--silent','--show-error','--fail','--head','--request','GET','--no-location','--connect-timeout','5','--max-time','15','--proto','=http,https','--config','-','--user-agent',s['user_agent'].to_s.empty? ? 'Clash' : s['user_agent']]
        locked { raise Error, 'Source or quota query settings changed; please retry' unless quota_current?(id,expected) }
        headers = command(argv,seconds:20,input:request)
        values = Quota.parse(headers)
        raise Error, 'No valid Subscription-Userinfo header received; previous quota state retained' unless values
        snapshot = {'quota'=>values,'updated_at'=>now,'origin'=>independent ? 'status_url' : 'subscription_header'}
      end
      raise Error, 'No quota query method configured and no local cache available; configure quota query under Subscription Sources' unless snapshot
      locked do
        raise Error, 'Source or quota state was updated concurrently; discarding stale quota result' unless quota_current?(id,expected)
        state = read(source_path(id),{'nodes'=>[],'meta'=>{}})
        state['meta'] ||= {}
        snapshot = cached_quota(state['meta'], snapshot) if request_url.to_s.empty?
        state['meta'].merge!('quota'=>snapshot['quota'],'quota_origin'=>snapshot['origin'],'quota_updated_at'=>snapshot['updated_at'],'quota_attempt_at'=>now,'quota_generation'=>random,'quota_error'=>nil)
        atomic(source_path(id),state)
      end
      {'source'=>id,'quota'=>snapshot['quota'],'updated_at'=>snapshot['updated_at'],'origin'=>snapshot['origin']}
    rescue StandardError => error
      locked do
        if expected && quota_current?(id,expected)
          state = read(source_path(id),{'nodes'=>[],'meta'=>{}})
          state['meta'] ||= {}
          state['meta'].merge!('quota_attempt_at'=>now,'quota_error'=>safe_error(error))
          atomic(source_path(id),state)
        end
      end
      raise error
    end
    def cached_quota(meta, local)
      values = Quota.normalized(meta['quota'])
      return local unless values
      updated = meta.fetch('quota_updated_at', meta['cached_at'])
      return local if local && Quota.timestamp(local['updated_at']) > Quota.timestamp(updated)
      {'quota'=>values, 'updated_at'=>updated, 'origin'=>meta['quota_origin'] || 'subscription_header'}
    end
    def quota_status(s, meta, local)
      values, updated, origin = (cached_quota(meta, local) || {}).values_at('quota','updated_at','origin')
      available = !values.nil?
      stale = !available || Quota.timestamp(updated) == 0 || Time.now.to_i - Quota.timestamp(updated) > s.fetch('quota_max_age',86400).to_i
      query_mode = !s['quota_url'].to_s.empty? ? 'independent' : (s['quota_via_subscription']==true && !s['url'].to_s.empty? ? 'subscription' : 'cache_only')
      details = {'state'=>available ? (stale ? 'stale' : 'fresh') : 'unavailable','available'=>available,'stale'=>stale,'origin'=>origin,'updated_at'=>updated,'attempt_at'=>meta['quota_attempt_at'],'can_refresh'=>query_mode!='cache_only' || !local.nil?,'query_mode'=>query_mode,'error'=>meta['quota_error']}
      [values,details]
    end
    def preview_regions(args)
      raw = args['config']
      raise Error, 'Region preview configuration exceeds size limit' if raw && (!raw.is_a?(String) || raw.bytesize > MAX_BYTES)
      c = raw.to_s.empty? ? config : JSON.parse(raw)
      raise Error, 'Region preview requires sources and regions lists' unless c.is_a?(Hash) && c['sources'].is_a?(Array) && c['regions'].is_a?(Array)
      ids = c['sources'].map { |s| check_id(s['id']) }
      matcher = Regions.new(c['regions'],source_ids:ids)
      selected = args.fetch('sources',[])
      raise Error, 'Invalid source selection for region preview' unless selected.is_a?(Array) && selected.all? { |id| ids.include?(id) }
      rows = c['sources'].select { |s| selected.empty? || selected.include?(s['id']) }.map do |s|
        names = Array(read(source_path(s['id']),{})['nodes']).map { |node| node['name'].to_s }
        matches = matcher.preview(s['id'],names)
        counts = c['regions'].to_h { |region| [region['id'],0] }
        matches.each { |row| row['regions'].each { |region| counts[region] += 1 } }
        {'id'=>s['id'],'name'=>s['name'],'total'=>matches.length,'nodes'=>matches,'counts'=>counts,'unmatched'=>matches.count { |row| row['regions'].empty? },'ambiguous'=>matches.count { |row| row['regions'].length>1 }}
      end
      {'regions'=>c['regions'].map { |region| region.slice('id','name') },'sources'=>rows}
    rescue JSON::ParserError
      raise Error, 'Invalid JSON in region preview configuration'
    end
    def release_path(id)
      raise Error, 'Invalid release identifier' unless id.is_a?(String) && id.match?(/\Ar[0-9]{14}-[a-f0-9]{12}\z/)
      path('releases', id)
    end
    def release_meta(id); read(File.join(release_path(id), 'manifest.json')); end
    def published; read(path('published.json')); end
    def reusable_warnings(manifest, candidate_config = nil)
      return [] if Array(manifest['warnings']).empty?
      previous_id = published[manifest['profile']]
      return [] unless previous_id && publication_history.key?(previous_id)
      previous = release_meta(previous_id)
      return [] unless previous['profile'] == manifest['profile'] && Array(previous['formats']).sort == Array(manifest['formats']).sort
      templates = [release_snapshot(previous), candidate_config || release_snapshot(manifest)].map do |c|
        return [] unless c
        Compatibility.new(c, {}).source_fingerprint(manifest['profile'])
      end
      return [] unless templates.uniq.length == 1
      Array(manifest['warnings']).select { |warning| Array(previous['warnings']).include?(warning) }.map { |warning| warning['code'] }
    rescue Error, KeyError
      # Older incomplete release snapshots require a fresh confirmation.
      []
    end
    def releases
      Dir.glob(path('releases', '*', 'manifest.json')).sort.reverse.map { |p| read(p) }.reject(&:empty?)
    end
    def build_profile(id, auto_job: nil)
      c, p, cache = if auto_job
        locked do
          current = config
          row = current['profiles'].find { |item| item['id'] == id }
          nodes = profile_caches(row)
          return skip_publication(id, auto_job) unless triggered?(pending_publications[id], auto_job, row, nodes)
          auto_job['review_input'] = review_input(current, row, nodes)
          [current, row, nodes]
        end
      else
        current = config
        [current, profile(current, id), caches(current)]
      end
      if auto_job && Compatibility.new(c, {}).strategy_status(id)&.fetch('needs_review')
        raise PublicationReview.new('conversion', 'Saved conversion needs review.')
      end
      e = engine(c, cache)
      updates = client_update_options(p)
      update_error = client_update_error(updates, p['formats'], c['settings'])
      publication_error!(auto_job, update_error) if update_error
      check = e.validate(id)
      publication_error!(auto_job, Array(check['errors']).join('; ')) unless Array(check['errors']).empty?
      output = {}; warnings = Array(check['warnings'])
      p['formats'].each do |fmt|
        r = e.render(id, fmt)
        publication_error!(auto_job, Array(r['errors']).join('; ')) unless Array(r['errors']).empty?
        output[fmt] = r['content']; warnings.concat(Array(r['warnings']))
      end
      raise Error, 'Select at least one export format' if output.empty?
      checks = {}
      if output['mihomo'] && @adapter.respond_to?(:validate_export)
        begin
          checks['mihomo'] = @adapter.validate_export(output['mihomo'])
        rescue OpenClash::ValidationError => error
          raise unless auto_job
          raise PublicationReview.new('validation', error.message)
        end
      end
      rid = 'r' + Time.now.utc.strftime('%Y%m%d%H%M%S') + '-' + random[0,12]
      manifest = {'id'=>rid, 'profile'=>id, 'created_at'=>now, 'formats'=>output.keys, 'warnings'=>warnings.uniq { |w| w['code'] }, 'checks'=>checks, 'client_update'=>updates, 'sha256'=>output.transform_values { |x| Digest::SHA256.hexdigest(x) }}
      if auto_job
        manifest['profile_digest'] = publication_digest(c, p, cache)
        return publish_release(manifest, auto_job: auto_job) do |current, apply|
          bytes = output.values.sum(&:bytesize) + JSON.generate(current).bytesize + JSON.generate(manifest).bytesize
          %w[publication-history.json published.json tokens.json pending-applies.json pending-publications.json publication-receipts.json].each { |file| bytes += File.size?(path(file)).to_i }
          if apply && output['mihomo'] && @adapter.respond_to?(:apply_storage_bytes)
            bytes += @adapter.apply_storage_bytes(id, output['mihomo'].bytesize)
          end
          if p.fetch('release_keep', 0) > 0 && available_bytes < FREE_SPACE_RESERVE + bytes + 65536
            prune_releases(id, p['release_keep'])
          end
          reserve_space!(bytes)
          store_release(manifest, current, output)
        end
      end
      manifest['input_digest'] = digest_inputs(c, cache)
      store_release(manifest, c, output)
      {'release'=>rid, 'warnings'=>manifest['warnings'], 'formats'=>manifest['formats'], 'reused_warnings'=>reusable_warnings(manifest, c)}
    end
    def store_release(manifest, c, output)
      dest = release_path(manifest['id']); FileUtils.mkdir_p(dest, mode: 0700)
      output.each { |fmt, text| atomic(File.join(dest, filename(fmt)), text, json: false) }
      snapshot = JSON.generate(c)
      manifest['config_sha256'] = Digest::SHA256.hexdigest(snapshot)
      atomic(File.join(dest, 'config.json'), snapshot, json: false)
      atomic(File.join(dest, 'manifest.json'), manifest)
      File.open(dest, &:fsync)
      File.open(File.dirname(dest), &:fsync)
    rescue StandardError
      FileUtils.rm_rf(dest) if dest && File.directory?(dest) && !File.file?(File.join(dest, 'manifest.json'))
      raise
    end
    def filename(fmt)
      {'mihomo'=>'mihomo.yaml', 'surge'=>'surge.conf', 'singbox'=>'singbox.json', 'shadowrocket'=>'shadowrocket.yaml'}.fetch(fmt) { raise Error, 'Unsupported export format' }
    end
    def publish(args, rollback: false)
      publish_release(release_meta(args['release']), accepted: Array(args['accepted_warnings']), rollback: rollback)
    end
    def publish_release(manifest, accepted: [], rollback: false, auto_job: nil)
      raise Error, 'Release does not exist' if manifest.empty?
      id = manifest['profile']
      out = {'release'=>manifest['id'], 'profile'=>id}
      locked do
        recover_applies
        c = config
        p = c['profiles'].find { |row| row['id'] == id }
        if auto_job
          verify_worker!(auto_job)
          cache = profile_caches(p)
          pending = pending_publications[id]
          return skip_publication(id, auto_job) unless triggered?(pending, auto_job, p, cache)
          raise PublicationReview.new('conversion', 'Saved conversion needs review.') if Compatibility.new(c, {}).strategy_status(id)&.fetch('needs_review')
        end
        raise Error, 'Subscription profile does not exist' unless p
        update_error = client_update_error(manifest.fetch('client_update', {'enabled'=>false, 'interval'=>24}), manifest['formats'], c['settings'])
        raise Error, update_error if update_error
        prior_history = read(path('publication-history.json'))
        history = publication_history(published, prior_history)
        raise Error, 'Rollback is only allowed for previously published releases' if rollback && !history.key?(manifest['id'])
        unless rollback
          fresh = if manifest['profile_digest']
            manifest['profile_digest'] == publication_digest(c, p, cache || profile_caches(p))
          else
            manifest['input_digest'] == digest_inputs(c, caches(c))
          end
          unless fresh
            return {'retry_job'=>schedule_publications(ids: [id], changed: true).fetch(id)} if auto_job
            raise Error, 'Draft configuration or source cache has changed; please rebuild before publishing'
          end
          expected = manifest['warnings'].map { |w| w['code'] }
          reused = reusable_warnings(manifest, auto_job ? c : nil)
          unless (expected - accepted - reused).empty?
            message = 'Please confirm all compatibility differences before publishing'
            raise PublicationReview.new('warnings', message) if auto_job
            raise Error, message
          end
        end
        settings = c['settings']
        apply = settings['openclash_auto_apply'] && settings['openclash_profile'] == id
        if apply && ((pending && pending['openclash_stopped']) || openclash_stopped?)
          out['openclash_stopped'] = true
          apply = false
        end
        if auto_job
          previous = auto_job['release'] && release_meta(auto_job['release'])
          if previous && previous['sha256'] == manifest['sha256'] && previous.fetch('client_update', {'enabled'=>false,'interval'=>24}) == manifest['client_update'] && artifacts_intact?(previous)
            verify_worker!(auto_job)
            forget_publication(id, auto_job['ticket'])
            return {'unchanged'=>true}
          end
          yield c, apply
          # Preflight pruning can retire old rollback entries while making room.
          prior_history = read(path('publication-history.json'))
          history = publication_history(published, prior_history)
          begin
            raise Error, 'Release artifact integrity check failed' unless artifacts_intact?(manifest)
            verify_worker!(auto_job)
          rescue StandardError
            FileUtils.rm_rf(release_path(manifest['id']))
            raise
          end
        elsif !artifacts_intact?(manifest)
          raise Error, 'Release artifact integrity check failed'
        end
        previous_id = published[id]
        history[previous_id] = history.delete(previous_id).merge('last_active'=>true) if history.key?(previous_id)
        rid = manifest.fetch('id')
        history[rid] ||= {'published_at'=>now, 'staged_for'=>id}
        tokens = read(path('tokens.json'))
        new_token = !tokens[id]
        state = published; state[id] = manifest['id']
        ticket = pending_publications.dig(id, 'ticket')
        begin
          if apply && openclash_stopped?
            out['openclash_stopped'] = true
          elsif apply
            out['job'] = stage_apply(id, manifest['id'], !!auto_job)
          end
          if ticket
            detail = out.slice('release')
            detail.merge!('apply'=>'queued', 'apply_job'=>out['job']) if out['job']
            detail['apply'] = 'stopped' if out['openclash_stopped']
            update_pending('publication-receipts.json') do |receipts|
              receipts[ticket] = detail.merge('profile'=>id, 'state'=>rollback ? 'skipped' : 'published')
            end
          end
          atomic(path('publication-history.json'), history)
          if new_token
            tokens[id] = random
            atomic(path('tokens.json'), tokens)
          end
          # Persist the staged history, token and apply intent before advancing the pointer.
          File.open(@dir, &:fsync)
          atomic(path('published.json'), state) { verify_worker!(auto_job) if auto_job }
          File.open(@dir, &:fsync)
        rescue StandardError
          if auto_job && published[id] != manifest['id']
            atomic(path('publication-history.json'), prior_history)
            if new_token
              tokens.delete(id)
              atomic(path('tokens.json'), tokens)
            end
            FileUtils.rm_rf(release_path(manifest['id']))
          end
          raise
        end
        recover_publication_reports if ticket
        if out['job']
          begin
            out['job'] = enqueue_locked('apply', id, manifest['id'], automatic: !!auto_job, job_id: out['job'])
          rescue IOError, SystemCallError
            # The pointer and job ID are committed; the scheduler retries dispatch.
          end
        end
        if auto_job
          atomic(job_file(auto_job['id']), auto_job.merge('state'=>'completed', 'result'=>out, 'finished_at'=>now))
        end
        if p.fetch('release_keep', 0) > 0
          begin
            prune_releases(id, p['release_keep'])
          rescue StandardError => error
            # The release pointer already committed. Retention can resume on the next pass.
            out['retention_error'] = safe_error(error)
            report_publication(id, ticket, 'published', out.slice('retention_error')) unless rollback
          end
        end
      end
      out
    end
    def unpublish(id)
      locked do
        recover_publication_reports
        c=config; p=profile(c,id)
        if p['auto_publish']
          p['auto_publish']=false
          atomic(path('config.json'),c)
        end
        state=published
        history=read(path('publication-history.json'))
        outgoing = state[id]
        if history.key?(outgoing)
          history = publication_history(state, history)
          history[outgoing] = history.delete(outgoing).merge('last_active'=>true)
          atomic(path('publication-history.json'), history)
          File.open(@dir, &:fsync)
        end
        state.delete(id); atomic(path('published.json'),state)
        tokens=read(path('tokens.json')); tokens.delete(id); atomic(path('tokens.json'),tokens)
        report_publication(id, pending_publications.dig(id, 'ticket'), 'skipped')
        forget_publication(id)
      end
      {'profile'=>id}
    end
    def rotate_token(id)
      locked do
        profile(config, id); tokens = read(path('tokens.json')); tokens[id] = random; atomic(path('tokens.json'), tokens)
      end
      {'profile'=>id}
    end
    def download_info(id)
      c = config; profile(c,id); pub = published[id]
      raise Error, 'Build and publish this profile first' unless pub
      meta = release_meta(pub)
      updates = meta.fetch('client_update', {'enabled'=>false, 'interval'=>24})
      {'profile'=>id, 'token'=>read(path('tokens.json'))[id], 'formats'=>meta['formats'], 'published_release'=>pub, 'access_mode'=>c['settings']['access_mode'], 'base_url'=>c['settings']['base_url'], 'client_update'=>updates, 'client_update_error'=>client_update_error(updates, meta['formats'], c['settings'])}
    end
    def job_file(id)
      raise Error, 'Invalid job identifier' unless id.to_s.match?(/\Aj[a-f0-9]{24}\z/)
      File.join(@runtime,'jobs',id+'.json')
    end
    def all_jobs
      Dir.glob(File.join(@runtime,'jobs','*.json')).map { |p| read(p) }.reject(&:empty?).sort_by { |j| [j.fetch('order',0),j['created_at'].to_s,j['id'].to_s] }
    end
    def process_alive?(pid)
      return false unless pid.is_a?(Integer) && pid > 0
      Process.kill(0,pid); true
    rescue Errno::ESRCH
      false
    rescue Errno::EPERM
      true
    end
    def reconcile_jobs
      all_jobs.each do |j|
        next unless %w[queued running].include?(j['state'])
        next if j['deferred'] && j['state']=='queued'
        created = j['queued_at'] || (Time.utc(*j['created_at'].to_s.scan(/\d+/).map(&:to_i)).to_f rescue 0)
        next if !j['pid'] && Time.now.to_f-created < 5
        stale = Time.now.to_f > j.fetch('deadline',created+1800) || !process_alive?(j['pid'])
        next unless stale
        fail_job(j, 'Background job terminated or timed out; please resubmit')
        save_job_result(j)
      end
    end
    def jobs
      locked { reconcile_jobs; all_jobs.reverse.first(30) }
    end
    def job_status(id)
      locked { reconcile_jobs; read(job_file(id)) }
    end
    def enqueue(kind, value, scheduled: false)
      locked do
        if kind == 'start_openclash' && openclash_stopped?
          # Starting the current selection must not activate an older publication awaiting dispatch.
          %w[pending-publications.json pending-applies.json].each do |file|
            update_pending(file) { |items| items.each_value { |item| item['openclash_stopped'] = true } }
          end
          File.open(@dir, &:fsync)
        end
        recover_applies if %w[apply start_openclash].include?(kind)
        enqueue_locked(kind,value,scheduled: scheduled)
      end
    end
    def spawn_worker(id)
      pid = Process.spawn(RbConfig.ruby, File.join(__dir__, 'cli.rb'), 'job', id, @dir, @runtime, in: File::NULL, out: File::NULL, err: File::NULL, pgroup: true)
      Process.detach(pid)
      pid
    end
    # Caller holds the state lock, including publication plus its apply dispatch.
    def enqueue_locked(kind, value, release = nil, scheduled: false, automatic: false, job_id: nil, stopped: false)
      raise Error, 'Invalid operation' unless %w[refresh refresh_quota build apply compare start_openclash].include?(kind)
      check_id(value)
      if kind == 'apply'
        release ||= published[value]
        raise Error,'Profile has not been published' unless release
        m=release_meta(release)
        raise Error,'Release does not belong to this profile' unless m['profile']==value
        stopped ||= openclash_stopped?
      end
      reconcile_jobs
      records = all_jobs
      pending = records.find do |j|
        next if job_id && j['id'] != job_id
        next unless j['kind']==kind && j['value']==value && j['release']==release && %w[queued running].include?(j['state'])
        next if kind == 'apply' && !job_id && j['openclash_stopped'] && !stopped
        next if scheduled && j['scheduled'] && j['scheduled'] != scheduled
        next false if j['scheduled'] && !scheduled && !scheduled_refresh_current?(source(config, value), j['scheduled'])
        true
      end
      if pending
        if pending['scheduled'] && !scheduled && pending['state']=='queued'
          pending.delete('scheduled')
          atomic(job_file(pending['id']), pending)
        end
        return pending['id']
      end
      j = new_job(kind, value, release, records.last&.fetch('order', 0).to_i+1)
      j['id'] = job_id if job_id
      j['scheduled'] = scheduled if scheduled
      j['automatic'] = true if automatic
      j['openclash_stopped'] = true if stopped
      atomic(job_file(j['id']),j)
      start_worker(j)
      j['id']
    end
    def new_job(kind, value, release, order)
      {'id'=>'j'+random[0,24], 'kind'=>kind, 'value'=>value, 'release'=>release, 'state'=>'queued', 'created_at'=>now, 'queued_at'=>Time.now.to_f, 'deadline'=>Time.now.to_f+1800, 'order'=>order}
    end
    def fail_job(j, error)
      j.merge!('state'=>'failed', 'error'=>safe_error(error), 'finished_at'=>now)
      if j['kind'] == 'auto_publish'
        if error.is_a?(PublicationReview)
          j['review'] = {'kind'=>error.kind, 'message'=>j['error']}
        else
          j['retry_at'] = Time.now.to_i + [60 * (2 ** [j.fetch('attempt', 0), 6].min), 3600].min
        end
      end
    end
    def save_job_result(j)
      atomic(job_file(j['id']), j)
      report_job(j)
      return unless j['retry_at'] || j['review']
      begin
        update_pending do |items|
          item = items[j['value']]
          if item && item['ticket'] == j['ticket']
            if j['review']
              row = config['profiles'].find { |p| p['id'] == j['value'] }
              if row && j['review_input'] == review_input(config, row, profile_caches(row))
                item.merge!('review'=>j['review'], 'review_input'=>j['review_input'])
                item.delete('retry_at')
              end
            else
              item.merge!('attempt'=>j.fetch('attempt', 0)+1, 'retry_at'=>j['retry_at'])
            end
          end
        end
      rescue Errno::ENOSPC, Errno::EROFS
        # The runtime record still carries the retry deadline until the next boot.
      end
    end
    def start_worker(j)
      j.delete('deferred')
      j['deadline'] = Time.now.to_f + 1800
      begin
        j['pid']=spawn_worker(j['id'])
      rescue StandardError
        fail_job(j, 'Failed to start background job; please try again later')
      end
      save_job_result(j)
    end
    def apply_release_job(job)
      return {'skipped'=>true, 'openclash_stopped'=>true} if job['openclash_stopped'] || openclash_stopped?
      rid = job['release']
      raise Error, 'Job is missing a target release' unless rid
      manifest = release_meta(rid)
      raise Error, 'Release does not include Mihomo output' unless Array(manifest['formats']).include?('mihomo')
      digest = manifest.dig('sha256', 'mihomo')
      raise Error, 'Release artifact integrity check failed' unless digest.is_a?(String)
      artifact = File.join(release_path(rid), 'mihomo.yaml')
      snapshot = release_snapshot(manifest) if manifest['id'] == rid && manifest['profile'] == job['value']
      raise Error, 'Release artifact integrity check failed' unless snapshot
      guard = method(:reserve_space!) if job['automatic']
      if @adapter.respond_to?(:apply_pinned)
        return @adapter.apply_pinned(job['value'], artifact, snapshot, digest, &guard)
      end

      # Path-based adapters receive a private copy of the verified bytes.
      content = File.binread(artifact, OpenClash::MAX_BYTES + 1)
      raise Error, 'Release artifact integrity check failed' unless content.bytesize <= OpenClash::MAX_BYTES && Digest::SHA256.hexdigest(content) == digest
      temporary = File.join(@runtime, 'apply-' + job['id'])
      directory = File.join(temporary, rid)
      FileUtils.mkdir_p(directory, mode: 0700)
      copy = File.join(directory, 'mihomo.yaml')
      atomic(copy, content, json: false)
      @adapter.apply(job['value'], copy, snapshot, &guard)
    ensure
      FileUtils.rm_rf(temporary) if temporary
    end
    def run_job(id)
      j = locked do
        record=read(job_file(id))
        raise Error,'Job does not exist' if record.empty?
        return unless record['state']=='queued' && !record['deferred']
        return if record['pid'] && record['pid']!=Process.pid && process_alive?(record['pid'])
        record['pid']=Process.pid; atomic(job_file(id),record); record
      end
      service_jobs = %w[apply start_openclash]
      lock_name = if service_jobs.include?(j['kind'])
        'apply-global'
      elsif j['kind'] == 'auto_publish'
        'auto_publish-global'
      else
        j['kind']+'-'+check_id(j['value'])
      end
      lock=File.open(File.join(@runtime,lock_name+'.lock'),File::RDWR|File::CREAT,0600)
      loop do
        lock.flock(File::LOCK_EX)
        ready=locked do
          reconcile_jobs
          current=read(job_file(id))
          raise Error,'Job has expired; please resubmit' unless current['state']=='queued'
          earlier=service_jobs.include?(j['kind']) && all_jobs.any? { |other| service_jobs.include?(other['kind']) && %w[queued running].include?(other['state']) && other.fetch('order',0)<j.fetch('order',0) }
          unless earlier
            j=current; j['state']='running'; j['started_at']=now; j['deadline']=Time.now.to_f+600; atomic(job_file(id),j)
          end
          !earlier
        end
        break if ready
        lock.flock(File::LOCK_UN); sleep 0.1
      end
      result = case j['kind']
      when 'refresh'; refresh_source(j['value'], scheduled: j['scheduled'])
      when 'refresh_quota'; refresh_quota(j['value'])
      when 'build'; build_profile(j['value'])
      when 'start_openclash'; @adapter.start
      when 'auto_publish'; build_profile(j['value'], auto_job: j)
      when 'compare'
        require_relative 'converter'
        nodes=caches.fetch(j['value'],{})['nodes']; raise Error,'No cached nodes available for this source' if !nodes || nodes.empty?
        Converter.new(config['settings']['converter_url']).compare(nodes)
      when 'apply'; apply_release_job(j)
      end
      j['state']='completed'; j['result']=result
    rescue StandardError => e
      j ||= {'id'=>id}; fail_job(j, e)
    ensure
      if j
        locked do
          current=read(job_file(id))
          if %w[queued running].include?(current['state']) && current['pid']==Process.pid
            j['finished_at']=now; save_job_result(j)
            finish_apply(id) if j['kind'] == 'apply'
          end
          old = Dir.glob(File.join(@runtime,'jobs','*.json')).sort_by { |p| File.mtime(p) }.reverse.drop(60)
          old.each { |p| File.unlink(p) if %w[completed failed].include?(read(p)['state']) }
          dispatch_publication if j['kind']=='auto_publish'
        end
      end
      lock.close if lock
    end
    def import_openclash
      result = @adapter.import_sources
      quota_urls = @quota_adapter.respond_to?(:configured_urls) ? @quota_adapter.configured_urls(Array(result['sources'])) : {}
      locked do
        c=config
        Array(result['sources']).each do |s|
          old=c['sources'].find { |entry| entry['id']==s['id'] }
          if old
            old['quota_url']=quota_urls[s['id']] if quota_urls[s['id']] && old['quota_url'].to_s.empty? && old['url']==s['url']
            next
          end
          s['update_mode']='manual'; s['takeover']=false; s['enabled']=true; s['quota_via_subscription']=false
          s['max_attempts']=2
          s['quota_url']=quota_urls[s['id']] if quota_urls[s['id']]
          c['sources'] << s
          cache = result.fetch('caches',{})[s['id']]
          atomic(source_path(s['id']),cache) if cache
        end
        atomic(path('config.json'),c)
      end
      {'imported'=>Array(result['sources']).map { |s| s['id'] }, 'version'=>version}
    end
    def converter_status
      u=url!(config['settings'].fetch('converter_url','http://127.0.0.1:25500'),loopback:true)
      v=command(['curl','--noproxy','*','-fsS','--max-time','2',u.to_s.sub(%r{/$},'')+'/version'],seconds:3)
      {'available'=>true,'version'=>safe_error(v.strip)}
    rescue StandardError
      {'available'=>false,'version'=>nil}
    end
    def profile_draft_status(p, manifest, renderer)
      return {'draft_status'=>'unpublished'} unless manifest
      formats = p['formats']
      return {'draft_status'=>'invalid'} unless formats.is_a?(Array) && !formats.empty?
      previous_formats = Array(manifest['formats'])
      updates = client_update_options(p)
      changed = formats.sort != previous_formats.sort || updates != manifest.fetch('client_update', {'enabled'=>false, 'interval'=>24})
      formats.each do |format|
        output = renderer.render(p['id'], format)
        return {'draft_status'=>'invalid'} unless Array(output['errors']).empty? && output['content'].is_a?(String)
        expected = manifest.fetch('sha256', {})[format]
        if expected.nil? && previous_formats.include?(format)
          expected = Digest::SHA256.file(File.join(release_path(manifest['id']), filename(format))).hexdigest
        end
        changed ||= expected != Digest::SHA256.hexdigest(output['content'])
      end
      {'draft_status'=>changed ? 'changed' : 'current'}
    rescue StandardError
      # Status must remain readable when a draft or an old release is invalid.
      {'draft_status'=>'invalid'}
    end
    def status
      c=config; pub=published; cache=caches(c); renderer=engine(c, cache)
      history=publication_history(pub)
      cron=schedule_cron_times
      reports=read(path('update-reports.json'))
      pending=pending_publications
      compatibility = Compatibility.new(c, {})
      local_quotas=@quota_adapter.local_states(c['sources'])
      matcher=Regions.new(c['regions'],source_ids:c['sources'].map { |s| s['id'] })
      {'config_version'=>version(c), 'sources'=>c['sources'].map do |s|
        x=cache[s['id']]
        values, details=quota_status(s,x.fetch('meta',{}),local_quotas[s['id']])
        counts=Hash.new(0)
        matcher.preview(s['id'],Array(x['nodes']).map { |node| node['name'].to_s }).each { |node| node['regions'].each { |region| counts[region] += 1 } } unless c['regions'].empty?
        candidate = x['candidate']
        review = candidate['review'] if candidate && s['enabled'] != false && candidate['source_key'] == drop_source_key(s)
        x.fetch('meta',{}).merge('schedule'=>schedule_status(s,x.fetch('meta',{}),cron:cron), 'last_update'=>reports[s['id']], 'pending_drop'=>review, 'id'=>s['id'],'name'=>s['name'],'nodes'=>Array(x['nodes']).length,'update_mode'=>s['update_mode'],'enabled'=>s['enabled'],'regions'=>counts,'quota'=>values,'quota_status'=>details)
      end, 'profiles'=>c['profiles'].map do |p|
        rid=pub[p['id']]; m=rid ? release_meta(rid) : {}
        {'id'=>p['id'],'name'=>p['name'],'published_release'=>rid,'publication_review'=>pending.dig(p['id'],'review'),'formats'=>m['formats'] || [],'generated_at'=>m['created_at'], 'compatibility'=>compatibility.strategy_status(p['id'])}.merge(profile_draft_status(p, rid ? m : nil, renderer))
      end, 'releases'=>releases.map do |r|
        entry = history[r['id']]
        # Only unpublished builds need consent. Rollbacks never re-evaluate warnings.
        r.merge(entry || {}).merge('reused_warnings'=>entry ? [] : reusable_warnings(r),
          'ever_published'=>!entry.nil?, 'published'=>pub[r['profile']]==r['id'])
      end, 'jobs'=>jobs, 'openclash'=>@adapter.status,'converter'=>converter_status}
    end
    def tick
      locked { schedule_publications }
      tick_schedules
    end
    def call(method,args={})
      result=case method
      when 'status'; status
      when 'get_config'
        current = config
        {'config'=>sanitized_config(current), 'version'=>version(current)}
      when 'source_urls'; s=source(config,args['source']); {'url'=>s.fetch('url',''),'quota_url'=>s.fetch('quota_url','')}
      when 'save_config'; save_config(args)
      when 'refresh'; request_refresh(args['source'], manual: args['manual'] == true)
      when 'refresh_quota'; source(config,args['source']); {'job'=>enqueue('refresh_quota',args['source'])}
      when 'region_defaults'; {'regions'=>Regions.defaults}
      when 'preview_regions'; preview_regions(args)
      when 'compare_converter'; source(config,args['source']); {'job'=>enqueue('compare',args['source'])}
      when 'retention_preview'; locked { retention_preview(args['profile'], args.fetch('keep')) }
      when 'prune_releases'
        token = args.fetch('token')
        raise Error, 'Preview cleanup before confirming' unless token.is_a?(String) && !token.empty?
        locked { prune_releases(args['profile'], args.fetch('keep'), preview_token: token) }
      when 'confirm_drop'; confirm_drop(args['source'],args['token'])
      when 'import_source'; s=source(config,args['source']); put_source(s['id'],args.fetch('content'),s.fetch('format','auto'))
      when 'import_openclash'; import_openclash
      when 'validate'
        c=config; p=profile(c,args['profile']); result=engine(c).validate(args['profile'])
        error=client_update_error(client_update_options(p), p['formats'], c['settings'])
        result['errors'] << error if error
        result
      when 'preview'; engine.render(args['profile'],args['format'],redact:true)
      when 'compatibility'; compatibility(args)
      when 'compatibility_plan'; compatibility_plan(args)
      when 'compatibility_create'; compatibility_plan(args, create:true)
      when 'compatibility_update'; compatibility_plan(args, update:true)
      when 'build'; profile(config,args['profile']); {'job'=>enqueue('build',args['profile'])}
      when 'publish'; publish(args)
      when 'rollback'; publish(args,rollback:true)
      when 'download_info'; download_info(args['profile'])
      when 'rotate_token'; rotate_token(args['profile'])
      when 'unpublish'; unpublish(args['profile'])
      when 'apply_openclash'; profile(config,args['profile']); {'job'=>enqueue('apply',args['profile'])}
      when 'start_openclash'; {'job'=>enqueue('start_openclash','openclash')}
      when 'job_status'; {'job'=>job_status(args['job'])}
      else; raise Error,'Unknown operation'
      end
      {'ok'=>true}.merge(result || {})
    rescue StandardError => e
      {'ok'=>false,'error'=>safe_error(e)}
    end
  end
end
