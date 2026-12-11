# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../root/usr/share/hybrid-subscription/backend'

class OpenClashStartTest < Minitest::Test
  class Backend < HybridSubscription::Backend
    def spawn_worker(_id); Process.pid; end
  end

  def setup
    @root = Dir.mktmpdir
    @selected = '/etc/openclash/config/Personal.yaml'
    @uci = {'enable'=>'0', 'config_path'=>@selected}
    @calls = []
    @running = false
    @adapter = HybridSubscription::OpenClash.new(@root, command_runner: method(:command))
    @backend = Backend.new(File.join(@root, 'etc/hybrid-subscription'), File.join(@root, 'tmp/jobs'), adapter: @adapter)
    write('/etc/init.d/openclash', '')
    write('/etc/openclash/core/clash_meta', '')
    write(@selected, "rules: []\n")
    write('/proc/42/cmdline', %w[/tmp/etc/openclash/core/mihomo -d /etc/openclash -f /etc/openclash/Personal.yaml].join("\0"))
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def write(path, data)
    file = File.join(@root, path)
    FileUtils.mkdir_p(File.dirname(file))
    File.binwrite(file, data)
  end

  def command(argv, timeout)
    @calls << [argv, timeout]
    case argv.first
    when '/bin/busybox'
      [@running ? '42' : '', @running]
    when '/bin/ubus'
      ['{"values":{}}', true]
    when '/sbin/uci'
      if argv.include?('get')
        value = @uci[argv.last.split('.').last]
        return [value.to_s, !value.nil?]
      elsif argv[1] == 'set'
        key, value = argv.last.delete_prefix('openclash.config.').split('=', 2)
        @uci[key] = value
      elsif argv.include?('delete')
        @uci.delete(argv.last.split('.').last)
      elsif argv[1] == 'commit'
        write('/etc/config/openclash', JSON.generate(@uci))
      elsif argv.include?('revert')
        @uci.replace(JSON.parse(File.read(File.join(@root, 'etc/config/openclash'))))
      end
      ['', true]
    when '/etc/init.d/openclash'
      if @fail_restart && argv.last == 'restart'
        @uci['enable'] = '0'
        write('/etc/config/openclash', JSON.generate(@uci))
        @running = false
        return ['', true] # Upstream start_fail stops the service and exits zero.
      end
      @running = argv.last == 'start'
      ['', !(@fail_start && @running)]
    else
      ['', true]
    end
  end

  def start_job
    @backend.call('start_openclash').fetch('job')
  end

  def run_job(id)
    @backend.run_job(id)
    @backend.job_status(id)
  end

  def service_actions
    @calls.filter_map { |args, _timeout| args.last if args.first == '/etc/init.d/openclash' }
  end

  def source_profile
    config = @backend.blank_config
    config['sources'] << {'id'=>'source', 'name'=>'Source', 'url'=>'https://192.0.2.1/nodes'}
    config['profiles'] << {'id'=>'main', 'name'=>'Main', 'formats'=>['mihomo'], 'sources'=>['source'], 'final_policy'=>'DIRECT', 'auto_publish'=>true}
    config['settings'].merge!('openclash_auto_apply'=>true, 'openclash_profile'=>'main')
    @backend.save_config('config'=>JSON.generate(config), 'version'=>@backend.version)
  end

  def nodes
    YAML.dump('proxies'=>[{'name'=>'Node', 'type'=>'vless', 'server'=>'192.0.2.2', 'port'=>443, 'uuid'=>'550e8400-e29b-41d4-a716-446655440000'}])
  end

  def test_source_refresh_finishes_off_and_its_publication_stays_download_only_after_start
    source_profile
    fetch = lambda do |argv, **_options|
      File.write(argv.fetch(argv.index('--output')+1), nodes)
      File.write(argv.fetch(argv.index('--dump-header')+1), '')
      "200\n"
    end
    id = @backend.call('refresh', 'source'=>'source').fetch('job')
    refresh = @backend.stub(:command, fetch) { run_job(id) }
    assert_equal 'completed', refresh['state'], refresh['error']
    result = refresh.fetch('result')
    assert_equal true, result['openclash_stopped']
    assert_empty service_actions
    assert_equal '0', @uci['enable']
    assert run_job(start_job).dig('result', 'started')
    published = @adapter.stub(:apply_storage_bytes, proc { flunk 'reserved space for a stopped apply' }) do
      run_job(result.fetch('auto_publish_jobs').fetch('main'))
    end
    assert_equal 'completed', published['state'], published['error']
    assert_equal @backend.published.fetch('main'), published.dig('result', 'release')
    assert_equal true, published.dig('result', 'openclash_stopped')
    refute published.fetch('result').key?('job')
    assert_empty @backend.all_jobs.select { |j| j['kind'] == 'apply' }
    assert_equal ['start'], service_actions
    assert_equal @selected, @uci['config_path']
  end

  def test_enabled_but_stopped_job_is_deduplicated_and_an_already_running_start_is_a_noop
    @uci['enable'] = '1'
    assert_equal 'stopped', @adapter.service_state
    id = start_job
    assert_equal id, start_job
    assert_equal true, run_job(id).dig('result', 'started')
    assert_equal 'running', @adapter.service_state
    assert_equal false, run_job(start_job).dig('result', 'started')
    assert_equal ['start'], service_actions
    refute @calls.any? { |args, _| args.include?('set') || args.include?('commit') }
    assert_equal 100, @calls.assoc(['/etc/init.d/openclash', 'start']).last
  end

  def test_failed_start_restores_the_previous_enable_value_and_stops_partial_start
    @fail_start = true
    [nil, '0', '1'].each do |previous|
      @uci['enable'] = previous
      @calls.clear
      result = run_job(start_job)
      assert_equal 'failed', result['state']
      assert_equal [previous, @selected], @uci.values_at('enable', 'config_path')
      assert_equal ['start', 'stop'], service_actions
      refute @running
    end
  end

  def test_missing_selection_or_package_does_not_start_or_switch_profiles
    @uci['config_path'] = '/etc/openclash/config/Missing.yaml'
    assert_match(/Select an existing configuration/, run_job(start_job)['error'])
    File.unlink(File.join(@root, '/etc/init.d/openclash'))
    assert_equal 'unavailable', @adapter.service_state
    assert_match(/not installed/, run_job(start_job)['error'])
    refute @calls.any? { |args, _| args.include?('set') }
    assert_empty service_actions
  end

  def test_start_rolls_back_if_openclash_disables_itself_with_a_core_still_present
    @adapter.stub(:running_core_args, proc {
      next unless @running
      @uci['enable'] = '0'
      %w[/etc/openclash/clash -f /etc/openclash/Personal.yaml]
    }) do
      assert_equal 'failed', run_job(start_job)['state']
    end
    assert_equal ['start', 'stop'], service_actions
    assert_equal '0', @uci['enable']
  end

  def test_start_rolls_back_if_the_core_loads_another_configuration
    write('/proc/42/cmdline', %w[/etc/openclash/clash -f /etc/openclash/Other.yaml].join("\0"))
    assert_match(/configuration changed/, run_job(start_job)['error'])
    assert_equal ['start', 'stop'], service_actions
    assert_equal ['0', @selected], @uci.values_at('enable', 'config_path')
  end

  def test_regular_apply_queued_before_stop_completes_without_touching_openclash
    @running = true
    @uci['enable'] = '1'
    source_profile
    id = @backend.put_source('source', nodes, 'mihomo').fetch('auto_publish_jobs').fetch('main')
    apply = run_job(id).fetch('result').fetch('job')
    @running = false
    assert_equal({'skipped'=>true, 'openclash_stopped'=>true}, run_job(apply)['result'])
    assert_empty service_actions
    assert_equal @selected, @uci['config_path']
  end

  def test_stop_during_apply_validation_leaves_selection_untouched
    @running = true
    @uci['enable'] = '1'
    source_profile
    id = @backend.put_source('source', nodes, 'mihomo').fetch('auto_publish_jobs').fetch('main')
    apply = run_job(id).fetch('result').fetch('job')
    job = @adapter.stub(:validate_candidate, proc { @running = false }) { run_job(apply) }
    assert_equal true, job.dig('result', 'openclash_stopped'), job['error']
    assert_empty service_actions
    assert_equal @selected, @uci['config_path']
    refute @calls.any? { |args, _| args.include?('set') }
  end

  def test_start_preserves_current_selection_when_apply_dispatch_recovers_later
    @running = true
    @uci['enable'] = '1'
    source_profile
    publish = @backend.put_source('source', nodes, 'mihomo').fetch('auto_publish_jobs').fetch('main')
    enqueue = @backend.method(:enqueue_locked)
    fail_dispatch = proc do |kind, *args, **options|
      raise Errno::ENOSPC if kind == 'apply'
      enqueue.call(kind, *args, **options)
    end
    apply = start = nil
    @backend.stub(:enqueue_locked, fail_dispatch) do
      apply = run_job(publish).fetch('result').fetch('job')
      @uci['enable'] = '0'
      @running = false
      start = start_job
    end
    assert run_job(start).dig('result', 'started')
    @backend = Backend.new(@backend.dir, File.join(@root, 'tmp/new-runtime'), adapter: @adapter)
    @backend.tick
    assert_equal({'skipped'=>true, 'openclash_stopped'=>true}, run_job(apply).fetch('result'))
    assert_equal @selected, @uci['config_path']
    assert_equal ['start'], service_actions
  end

  def test_apply_fails_when_restart_disables_openclash_and_exits_successfully
    @running = true
    @uci['enable'] = '1'
    write('/etc/config/openclash', JSON.generate(@uci))
    source_profile
    publish = @backend.put_source('source', nodes, 'mihomo').fetch('auto_publish_jobs').fetch('main')
    apply = run_job(publish).fetch('result').fetch('job')
    @fail_restart = true
    job = run_job(apply)
    assert_equal 'failed', job['state']
    assert_match(/disabled before the published policy could be verified/, job['error'])
    assert_equal [@selected, '0'], @uci.values_at('config_path', 'enable')
    refute @running
    assert_equal ['restart'], service_actions
  end

  def test_guard_recovers_an_interrupted_start
    interrupted = Class.new(Exception)
    @adapter.stub(:uci_set, proc { |key, value| @uci[key] = value; raise interrupted }) do
      assert_raises(interrupted) { @adapter.start }
    end
    journal = Dir.glob(File.join(@root, 'etc/hybrid-subscription/openclash-backups/*')).fetch(0)
    @adapter.guard(journal, 0)
    @adapter.guard(journal, 0)
    assert_equal '0', @uci['enable']
    assert_equal ['stop'], service_actions
  end

  def test_service_state_tracks_managed_core_processes_independently_of_uci
    @running = true
    core = '/etc/openclash/core/clash_meta'
    [['/etc/openclash/clash', '-f', '/etc/openclash/Personal.yaml'],
     [core, '-f=/etc/openclash/Personal.yaml'],
     ['/tmp/etc/openclash/core/mihomo', '-f', '/etc/openclash/Personal.yaml']].each do |args|
      write('/proc/42/cmdline', args.join("\0"))
      assert_equal 'running', @adapter.service_state
    end
    [['/opt/mihomo', '-f', '/etc/openclash/Personal.yaml'], [core, '-v'],
     [core, '-t', '-f', '/etc/openclash/Personal.yaml'], [core, '-f', '/tmp/other.yaml']].each do |args|
      write('/proc/42/cmdline', args.join("\0"))
      assert_equal 'stopped', @adapter.service_state
    end
  end

  def test_rpc_start_has_no_profile_argument_and_requires_write_access
    cli = File.expand_path('../root/usr/share/hybrid-subscription/cli.rb', __dir__)
    output, status = Open3.capture2(RbConfig.ruby, cli, 'list')
    assert_predicate status, :success?
    assert_equal({}, JSON.parse(output).fetch('start_openclash'))
    file = File.expand_path('../root/usr/share/rpcd/acl.d/luci-app-hybrid-subscription.json', __dir__)
    acl = JSON.parse(File.read(file)).fetch('luci-app-hybrid-subscription')
    refute_includes acl.dig('read', 'ubus', 'luci.hybrid_subscription'), 'start_openclash'
    assert_includes acl.dig('write', 'ubus', 'luci.hybrid_subscription'), 'start_openclash'
  end
end
