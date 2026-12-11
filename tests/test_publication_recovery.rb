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

  def test_committed_receipt_recovers_before_apply_replay
    job = import(8443).fetch('auto_publish_jobs').fetch('main')
    recover = @backend.method(:recover_publication_reports)
    cutoff = proc do
      raise Interrupted if @backend.published['main'] != @first['release']
      recover.call
    end
    @backend.stub(:recover_publication_reports, cutoff) do
      assert_raises(Interrupted) { @backend.run_job(job) }
    end
    active = @backend.published.fetch('main')
    restart
    @backend.tick
    receipt = proc { @backend.read(@backend.path('update-reports.json')).dig('local','profiles','main') }
    assert_equal ['published', active, 'queued'], receipt.call.values_at('state','release','apply')
    fake_openclash { @backend.run_job(apply_jobs.fetch(0)['id']) }
    assert_equal 'applied', receipt.call['apply']
    assert_empty @backend.pending_publications
  end

  def with_full_report_storage
    write = @backend.method(:atomic)
    @backend.stub(:atomic, proc { |file, *args, **options, &block|
      raise Errno::ENOSPC if file == @backend.path('update-reports.json')
      write.call(file, *args, **options, &block)
    }) { yield }
  end

  def receipt(source = 'local')
    @backend.read(@backend.path('update-reports.json')).dig(source, 'profiles', 'main')
  end

  def test_superseded_worker_leaves_committed_receipt_replayable
    old = import(8443).fetch('auto_publish_jobs').fetch('main')
    release = nil
    with_full_report_storage do
      release = publish_draft
      @backend.run_job(old)
      assert_equal release['release'], @backend.publication_receipts.values.fetch(0).fetch('release')
    end
    restart
    @backend.tick
    assert_equal ['published',release['release'],'queued'], receipt.values_at('state','release','apply')
  end

  def test_apply_completion_survives_unwritable_report_and_runtime_loss
    worker = import(8443).fetch('auto_publish_jobs').fetch('main')
    @backend.run_job(worker)
    id = @backend.job_status(worker).dig('result','job')
    with_full_report_storage { fake_openclash { @backend.run_job(id) } }
    assert_equal 'queued', receipt['apply']
    assert_equal 'applied', @backend.read(@backend.path('pending-applies.json')).dig(id,'outcome','apply')
    restart
    @backend.tick
    assert_equal 'applied', receipt['apply']
    assert_empty apply_jobs
    assert_empty @backend.read(@backend.path('pending-applies.json'))
  end

  def test_reboot_closes_the_receipt_for_an_obsolete_apply
    c = @backend.config
    c['sources'] << c['sources'].first.merge('id'=>'second', 'name'=>'Second')
    @backend.save_config('config'=>JSON.generate(c),'version'=>@backend.version)
    node = @backend.caches.fetch('local').fetch('nodes').first
    @backend.put_source('second', YAML.dump('proxies'=>[node]), 'mihomo')
    c['profiles'].first['sources'] << 'second'
    @backend.save_config('config'=>JSON.generate(c),'version'=>@backend.version)
    first = import(8443).fetch('auto_publish_jobs').fetch('main')
    @backend.run_job(first)
    node = @backend.caches.fetch('local').fetch('nodes').first.merge('port'=>9443)
    second = @backend.put_source('second', YAML.dump('proxies'=>[node]), 'mihomo').fetch('auto_publish_jobs').fetch('main')
    @backend.run_job(second)
    latest = @backend.job_status(second)
    assert_equal 'completed', latest['state'], latest['error']
    refute_equal receipt['release'], latest.fetch('result').fetch('release')
    assert_equal 'queued', receipt['apply']
    restart
    @backend.tick
    assert_equal 'skipped', receipt['apply']
    assert_equal 'queued', receipt('second')['apply']
    assert_equal 1, apply_jobs.size
  end

  def test_new_source_ticket_cannot_displace_an_undelivered_committed_receipt
    c = @backend.config
    c['sources'] << c['sources'].first.merge('id'=>'second', 'name'=>'Second')
    @backend.save_config('config'=>JSON.generate(c), 'version'=>@backend.version)
    node = @backend.caches.fetch('local').fetch('nodes').first
    @backend.put_source('second', YAML.dump('proxies'=>[node]), 'mihomo')
    c['profiles'].first['sources'] << 'second'
    @backend.save_config('config'=>JSON.generate(c), 'version'=>@backend.version)
    first = import(8443).fetch('auto_publish_jobs').fetch('main')
    second = nil
    with_full_report_storage do
      @backend.run_job(first)
      second = @backend.put_source('second', YAML.dump('proxies'=>[node.merge('port'=>9443)]), 'mihomo').fetch('auto_publish_jobs').fetch('main')
    end
    first_release = @backend.published.fetch('main')
    @backend.run_job(second)
    refute_equal first_release, @backend.published.fetch('main')
    restart
    @backend.tick
    assert_equal ['published', first_release, 'skipped'], receipt.values_at('state','release','apply')
    assert_equal 1, apply_jobs.size
    fake_openclash { @backend.run_job(apply_jobs.fetch(0)['id']) }
    assert_empty @backend.publication_receipts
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

  def test_rollback_requires_the_saved_profile_before_switching_releases
    current = publish_draft
    directory = @backend.release_path(@first['release'])
    manifest = @backend.release_meta(@first['release'])
    manifest.delete('config_sha256')
    @backend.atomic(File.join(directory, 'manifest.json'), manifest)
    snapshot = File.join(directory, 'config.json')
    config = @backend.read(snapshot)
    File.unlink(snapshot)
    wrong_format = config['profiles'].first.merge('formats'=>['surge'])
    invalid = [nil, '{', JSON.generate(config.merge('profiles'=>[])), JSON.generate(config.merge('sources'=>[])),
               JSON.generate(config.merge('profiles'=>[wrong_format]))]
    invalid.each do |content|
      File.write(snapshot, content) if content
      error = assert_raises(HybridSubscription::Error) { @backend.publish({'release'=>@first['release']}, rollback: true) }
      assert_match(/integrity check failed/, error.message)
      assert_equal current['release'], @backend.published.fetch('main')
      assert_equal [current['job']], apply_jobs.map { |job| job['id'] }
    end
    @backend.atomic(snapshot, config)
    @backend.publish({'release'=>@first['release']}, rollback: true)
    assert_equal @first['release'], @backend.published.fetch('main')
  end

  def test_apply_and_rollback_reject_changed_source_settings_in_saved_config
    result = publish_draft
    snapshot = File.join(@backend.release_path(result['release']), 'config.json')
    config = @backend.read(snapshot)
    config['sources'].first['takeover'] = true
    @backend.atomic(snapshot, config)
    fake_openclash { @backend.run_job(result['job']) }
    assert_match(/integrity check failed/, @backend.job_status(result['job'])['error'])
    assert_empty @calls.reject { |cmd| cmd[0,3] == %w[/sbin/uci -q get] }
    @backend.publish({'release'=>@first['release']}, rollback: true)
    assert_raises(HybridSubscription::Error) { @backend.publish({'release'=>result['release']}, rollback: true) }
    assert_equal @first['release'], @backend.published.fetch('main')
  end

  def test_automatic_publication_repairs_a_missing_snapshot_even_when_output_matches
    File.unlink(File.join(@backend.release_path(@first['release']), 'config.json'))
    job = import(8443).fetch('auto_publish_jobs').fetch('main')
    import(443)
    @backend.run_job(job)
    current = @backend.published.fetch('main')
    refute_equal @first['release'], current
    assert_equal @backend.release_meta(@first['release'])['sha256'], @backend.release_meta(current)['sha256']
    assert_equal @backend.config, @backend.read(File.join(@backend.release_path(current), 'config.json'))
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
