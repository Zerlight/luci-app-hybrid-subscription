# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../root/usr/share/hybrid-subscription/backend'

class PublicationRecoveryTest < Minitest::Test
  class Backend < HybridSubscription::Backend
    def spawn_worker(_id)
      Process.pid
    end
  end

  Interrupted = Class.new(Exception)

  def setup
    @root = Dir.mktmpdir
    @data = File.join(@root, 'etc/hybrid-subscription')
    @calls = []
    @adapter = HybridSubscription::OpenClash.new(@root, command_runner: lambda do |argv, _timeout|
      @calls << argv
      @during_validation.call if @during_validation && argv.include?('-t')
      next ['1', true] if argv == %w[/sbin/uci -q get openclash.config.enable]
      next ['', false] if argv[0,3] == %w[/sbin/uci -q get]
      [argv.first == '/bin/ubus' ? '{"values":{}}' : '', true]
    end)
    @backend = Backend.new(@data, File.join(@root, 'run'), adapter: @adapter)
    config = @backend.blank_config
    config['sources'] << {'id'=>'local', 'name'=>'Local'}
    config['profiles'] << {'id'=>'main', 'name'=>'Main', 'formats'=>['mihomo'], 'sources'=>['local'], 'final_policy'=>'DIRECT'}
    @backend.save_config('config'=>JSON.generate(config), 'version'=>@backend.version)
    import(443)
    @first = publish_draft
    config = @backend.config
    config['profiles'].first['auto_publish'] = true
    config['settings'].merge!('openclash_auto_apply'=>true, 'openclash_profile'=>'main')
    @backend.save_config('config'=>JSON.generate(config), 'version'=>@backend.version)
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def import(port)
    node = {'name'=>'Node', 'type'=>'trojan', 'server'=>'fixture.invalid', 'port'=>port, 'password'=>'fixture'}
    @backend.put_source('local', YAML.dump('proxies'=>[node]), 'mihomo')
  end

  def publish_draft
    draft = @backend.build_profile('main')
    @backend.publish({'release'=>draft.fetch('release')})
  end

  def restart
    @backend = Backend.new(@data, Dir.mktmpdir('runtime', @root), adapter: @adapter)
  end

  def apply_jobs
    @backend.all_jobs.select { |job| job['kind'] == 'apply' }
  end

  def fake_openclash
    %w[etc/init.d/openclash etc/openclash/core/clash_meta].each do |name|
      file = File.join(@root, name)
      FileUtils.mkdir_p(File.dirname(file))
      File.write(file, '')
    end
    args = %w[/etc/openclash/core/clash_meta -d /etc/openclash -f /etc/openclash/HybridSubscriptions-main.yaml]
    @adapter.stub(:running_core_args, args) do
      @adapter.stub(:verify_running, true) { yield }
    end
  end

  def test_auto_publication_recovers_dispatch_and_queued_job_after_runtime_loss
    worker = import(8443).fetch('auto_publish_jobs').fetch('main')
    @backend.stub(:enqueue_locked, proc { raise Errno::ENOSPC }) { @backend.run_job(worker) }
    release = @backend.published.fetch('main')
    result = @backend.job_status(worker).fetch('result')
    assert_equal release, result['release']
    refute_equal @first['release'], release
    assert_empty apply_jobs
    restart
    @backend.tick
    job = apply_jobs.fetch(0)
    assert_equal [result.fetch('job'), release, true], job.values_at('id', 'release', 'automatic')
    restart
    2.times { @backend.tick }
    assert_equal [job['id']], apply_jobs.map { |j| j['id'] }
    fake_openclash { @backend.run_job(job['id']) }
    finished = @backend.job_status(job['id'])
    assert_equal 'completed', finished['state'], finished['error']
    restart
    @backend.tick
    assert_empty apply_jobs
    assert_equal release, @backend.published.fetch('main')
  end

  def test_interrupted_history_cannot_authorize_rollback_or_dispatch
    draft = @backend.build_profile('main')
    write = @backend.method(:atomic)
    @backend.stub(:atomic, proc { |file, *args, **opts, &block|
      raise Interrupted if file == @backend.path('published.json')
      write.call(file, *args, **opts, &block)
    }) { assert_raises(Interrupted) { @backend.publish({'release'=>draft['release']}) } }
    restart
    assert_equal @first['release'], @backend.published.fetch('main')
    error = assert_raises(HybridSubscription::Error) { @backend.publish({'release'=>draft['release']}, rollback: true) }
    assert_match(/previously published/, error.message)
    @backend.tick
    assert_empty apply_jobs
    @backend.unpublish('main')
    assert_equal @first['release'], @backend.publish({'release'=>@first['release']}, rollback: true)['release']
  end

  def test_old_history_and_successful_publish_response_remain_usable
    @backend.atomic(@backend.path('publication-history.json'), {@first['release']=>{'published_at'=>@backend.now}})
    @backend.unpublish('main')
    result = @backend.publish({'release'=>@first['release']}, rollback: true)
    assert_equal [@first['release'], 'main'], result.values_at('release', 'profile')
    assert_equal [result.fetch('job')], apply_jobs.map { |j| j['id'] }
  end

  def test_rollback_queues_after_an_intervening_apply_and_recovers_only_the_current_release
    first = publish_draft
    second = publish_draft
    rollback = @backend.publish({'release'=>first['release']}, rollback: true)
    assert_equal [first['job'], second['job'], rollback['job']], apply_jobs.map { |j| j['id'] }
    refute_equal first['job'], rollback['job']
    restart
    @backend.tick
    assert_equal [[rollback['job'], first['release']]], apply_jobs.map { |j| j.values_at('id', 'release') }
    @backend.unpublish('main')
    restart
    @backend.tick
    assert_empty apply_jobs
  end

  def test_queued_apply_rejects_changed_yaml_before_touching_openclash
    result = publish_draft
    artifact = File.join(@backend.release_path(result['release']), 'mihomo.yaml')
    File.open(artifact, 'a') { |file| file.puts('# rewritten') }
    fake_openclash { @backend.run_job(result['job']) }
    assert_match(/integrity check failed/, @backend.job_status(result['job'])['error'])
    assert_empty @calls.reject { |cmd| cmd[0,3] == %w[/sbin/uci -q get] }
    restart
    @backend.tick
    assert_empty apply_jobs
  end

  def test_installs_the_verified_bytes_when_release_file_changes_during_validation
    result = publish_draft
    artifact = File.join(@backend.release_path(result['release']), 'mihomo.yaml')
    expected = File.binread(artifact)
    @during_validation = proc { File.write(artifact, "# replacement\n" + expected) }
    fake_openclash { @backend.run_job(result['job']) }
    finished = @backend.job_status(result['job'])
    assert_equal 'completed', finished['state'], finished['error']
    refute_equal expected, File.binread(artifact)
    assert_equal expected, File.binread(File.join(@root, 'etc/openclash/config/HybridSubscriptions-main.yaml'))
  end
end
