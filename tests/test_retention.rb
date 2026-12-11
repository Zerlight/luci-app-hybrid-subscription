# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../root/usr/share/hybrid-subscription/backend'
require_relative '../root/usr/share/hybrid-subscription/retention'
require_relative '../root/usr/share/hybrid-subscription/download'

class RetentionTest < Minitest::Test
  Error = HybridSubscription::Error
  Interrupted = Class.new(Exception)

  def setup
    @tmp = Dir.mktmpdir
    @data = File.join(@tmp, 'data')
    @runtime = File.join(@tmp, 'runtime')
    restart
    config = @b.blank_config
    config['profiles'] = %w[main other].map { |id| {'id'=>id, 'name'=>id, 'formats'=>['mihomo'], 'sources'=>[]} }
    config['settings']['access_mode'] = 'token'
    @b.atomic(@b.path('config.json'), config)
    @sequence = 0
  end

  def teardown
    FileUtils.remove_entry(@tmp)
  end

  def restart
    @b = HybridSubscription::Backend.new(@data, @runtime, adapter: Object.new)
  end

  def release(profile = 'main', draft: false)
    @sequence += 1
    id = format('r20260101000000-%012x', 1000 - @sequence)
    content = "proxies: []\n# #{id}\n"
    config = @b.config
    manifest = {'id'=>id, 'profile'=>profile, 'created_at'=>@b.now, 'formats'=>['mihomo'], 'warnings'=>[],
                'input_digest'=>@b.digest_inputs(config, @b.caches(config)), 'sha256'=>{'mihomo'=>Digest::SHA256.hexdigest(content)}}
    @b.store_release(manifest, config, {'mihomo'=>content})
    @b.publish({'release'=>id}) unless draft
    id
  end

  def preview(keep = 1, profile = 'main')
    @b.locked { @b.retention_preview(profile, keep) }
  end

  def prune(token, keep = 1, profile = 'main')
    @b.locked { @b.prune_releases(profile, keep, preview_token: token) }
  end

  def save_keep(keep)
    config = @b.config
    config['profiles'].first['release_keep'] = keep
    @b.atomic(@b.path('config.json'), config)
  end

  def visible
    @b.releases.map { |manifest| manifest['id'] }.sort
  end

  def legacy_rollback_history
    # v0.7 persisted this state after publishing A, B, C and rolling back to A, then B.
    ids = Array.new(3) { release(draft: true) }
    @b.atomic(@b.path('publication-history.json'), ids.to_h { |id| [id, {'published_at'=>@b.now}] })
    @b.atomic(@b.path('published.json'), {'main'=>ids[1]})
    ids
  end

  def interrupt_rollback(id)
    write = @b.method(:atomic)
    cut = proc do |file, *args, **opts, &block|
      raise Interrupted if file == @b.path('published.json')
      write.call(file, *args, **opts, &block)
    end
    @b.stub(:atomic, cut) { assert_raises(Interrupted) { @b.publish({'release'=>id}, rollback: true) } }
    restart
  end

  def test_only_committed_boolean_marks_for_this_profiles_predecessors_count
    a, b, c = legacy_rollback_history
    other = release('other', draft: true)
    staged = release(draft: true)
    file = @b.path('publication-history.json')
    raw = @b.read(file)
    raw[a]['last_active'] = 'true'
    raw[b]['last_active'] = true
    raw[other] = {'last_active'=>true}
    raw[staged] = {'staged_for'=>'main', 'last_active'=>true}
    @b.atomic(file, raw)
    assert_equal 0, preview['count']
    raw[a]['last_active'] = true
    @b.atomic(file, raw)
    assert_equal 0, preview(2)['count']
    assert_equal 1, prune(preview.fetch('token'))['count']
    assert_equal raw.except(c), @b.read(file)
    assert_equal [a, b, other, staged].sort, visible
  end

  def test_legacy_rollback_history_waits_for_enough_known_predecessors
    a, b, c = legacy_rollback_history
    save_keep(2)
    assert_equal [0, 0], preview(1).values_at('count', 'bytes')
    assert_equal 0, prune(nil)['count']
    assert_equal [a, b, c].sort, visible

    d = release
    assert_equal 0, preview(2)['count']
    assert_equal 2, preview(1)['count']
    assert_equal [a, b, c, d].sort, visible
    e = release
    assert_equal [b, d, e].sort, visible
    assert_equal visible, @b.publication_history.keys.sort
  end

  def test_interruption_after_marking_a_legacy_active_release_does_not_authorize_pruning
    a, b, c = legacy_rollback_history
    interrupt_rollback(a)
    assert_equal b, @b.published.fetch('main')
    assert_equal true, @b.publication_history.fetch(b)['last_active']
    assert_equal 0, prune(preview.fetch('token'))['count']
    assert_equal [a, b, c].sort, visible

    @b.unpublish('main')
    assert_equal 2, prune(preview.fetch('token'))['count']
    assert_equal [b], visible
    assert_equal b, @b.publish({'release'=>b}, rollback: true)['release']
  end

  def test_manual_cleanup_after_rollback_keeps_last_activation_drafts_and_other_profiles
    oldest, middle, newest = Array.new(3) { release }
    draft = release(draft: true)
    other = release('other')
    @b.publish({'release'=>oldest}, rollback: true)
    current = release
    staged = release(draft: true)
    history_file = @b.path('publication-history.json')
    raw = @b.read(history_file)
    raw[staged] = {'published_at'=>@b.now, 'staged_for'=>'main'}
    @b.atomic(history_file, raw)

    plan = preview
    assert_equal 2, plan['count']
    assert_equal plan, prune(plan.fetch('token'))
    assert_equal [oldest, draft, other, current, staged].sort, visible
    assert_equal raw.except(middle, newest), @b.read(history_file)
    assert_equal oldest, @b.publish({'release'=>oldest}, rollback: true)['release']
    assert_raises(Error) { @b.publish({'release'=>staged}, rollback: true) }
    assert_raises(Error) { @b.publish({'release'=>middle}, rollback: true) }
  end

  def test_previous_active_survives_unpublish_after_rollback
    first = release
    2.times { release }
    @b.publish({'release'=>first}, rollback: true)
    @b.unpublish('main')
    prune(preview.fetch('token'))
    assert_equal [first], visible
    assert_equal first, @b.publish({'release'=>first}, rollback: true)['release']
  end

  def test_interrupted_rollback_does_not_displace_the_last_successful_predecessor
    first, previous, active = Array.new(3) { release }
    interrupt_rollback(first)
    prune(preview.fetch('token'))
    assert_equal [previous, active].sort, visible
  end

  def test_all_active_job_and_persistent_intent_refs_are_pinned
    queued, running, apply, publication, completed, failed, previous, active = Array.new(8) { release }
    %w[queued running completed failed].zip([queued, running, completed, failed]).each do |state, id|
      job = @b.new_job('apply', 'main', id, 0).merge('state'=>state)
      @b.atomic(@b.job_file(job['id']), job)
    end
    @b.atomic(@b.path('pending-applies.json'), {'one'=>{'profile'=>'main', 'release'=>apply}})
    @b.atomic(@b.path('pending-publications.json'), {'main'=>{'release'=>publication, 'sources'=>{}}})
    plan = preview
    assert_equal 2, plan['count']
    prune(plan.fetch('token'))
    assert_equal [queued, running, apply, publication, previous, active].sort, visible
  end

  def test_stale_or_wrong_confirmation_cannot_delete_even_with_equal_count_and_bytes
    first, second = Array.new(4) { release }.first(2)
    file = @b.path('pending-applies.json')
    @b.atomic(file, {'one'=>{'release'=>first}})
    before = preview
    @b.atomic(file, {'one'=>{'release'=>second}})
    after = preview
    assert_equal before.values_at('count', 'bytes'), after.values_at('count', 'bytes')
    refute_equal before['token'], after['token']
    artifact = File.join(@b.release_path(first), 'mihomo.yaml')
    @b.atomic(artifact, File.binread(artifact), json: false)
    [before['token'], after['token'], '', false, preview(2)['token'], preview(1, 'other')['token']].each do |token|
      assert_raises(Error) { prune(token) }
    end
    save_keep(1)
    refute @b.call('prune_releases', {'profile'=>'main', 'keep'=>1})['ok']
    refute @b.call('prune_releases', {'profile'=>'main', 'keep'=>1, 'token'=>nil})['ok']
    assert_equal 4, visible.size
  end

  def test_automatic_policy_is_read_from_disk_and_zero_is_a_no_op
    ids = Array.new(4) { release }
    assert_equal 0, prune(nil)['count']
    save_keep(0)
    assert_equal 0, prune(nil)['count']
    save_keep(2)
    zero = preview(0)
    assert_equal [0, 0], zero.values_at('count', 'bytes')
    assert_equal zero, prune(zero.fetch('token'), 0)
    assert_equal 1, prune(nil, 1)['count']
    assert_equal ids.last(3).sort, visible
    current = release
    assert_equal (ids.last(2) + [current]).sort, visible
  end

  def test_byte_estimate_counts_only_allocated_data_with_all_links_in_the_plan
    first, second, retained = Array.new(4) { release }.first(3)
    initial = preview.fetch('bytes')
    shared = File.join(@b.release_path(first), 'surge.conf')
    File.binwrite(shared, 'a' * 8192)
    File.link(shared, File.join(@b.release_path(second), 'surge.conf'))
    stat = File.stat(shared)
    assert_equal initial + [stat.size, stat.blocks * 512].min, preview.fetch('bytes')
    link = File.join(@b.release_path(retained), 'surge.conf')
    File.link(shared, link)
    assert_equal initial, preview.fetch('bytes')
    sparse = File.join(@b.release_path(first), 'singbox.json')
    File.open(sparse, 'w') { |f| f.truncate(8 * 1024 * 1024) }
    stat = File.stat(sparse)
    plan = preview
    assert_equal initial + [stat.size, stat.blocks * 512].min, plan['bytes']
    prune(plan.fetch('token'))
    assert_equal 'a' * 8192, File.binread(link)
  end

  def test_low_space_auto_publication_prunes_before_reserving_and_keeps_history_trimmed
    first, _, active = Array.new(3) { release }
    config = @b.config
    config['sources'] << {'id'=>'local', 'name'=>'Local'}
    config['profiles'].first.merge!('release_keep'=>1, 'auto_publish'=>true, 'sources'=>['local'], 'final_policy'=>'DIRECT')
    @b.atomic(@b.path('config.json'), config)
    node = {'name'=>'Local node', 'type'=>'vless', 'server'=>'proxy.invalid', 'port'=>443, 'uuid'=>'00000000-0000-4000-8000-000000000001'}
    imported = @b.stub(:spawn_worker, Process.pid) { @b.put_source('local', YAML.dump('proxies'=>[node]), 'mihomo') }
    worker = imported.fetch('auto_publish_jobs').fetch('main')
    space = proc { File.directory?(@b.release_path(first)) ? 0 : 64 * 1024 * 1024 }
    @b.stub(:available_bytes, space) { @b.run_job(worker) }
    job = @b.job_status(worker)
    assert_equal 'completed', job['state'], job['error']
    current = job.fetch('result').fetch('release')
    assert_equal [active, current].sort, visible
    assert_equal visible, @b.publication_history.keys.sort
    assert_equal current, @b.published.fetch('main')
  end

  def test_download_finishes_from_its_snapshot_after_the_original_release_is_pruned
    old = release
    saved = File.binread(File.join(@b.release_path(old), 'mihomo.yaml'))
    save_keep(1)
    drafts = Array.new(2) { release(draft: true) }
    reader = HybridSubscription::Backend.new(@data, @runtime, adapter: Object.new)
    lock = reader.method(:locked)
    after_snapshot = proc do |&snapshot|
      lock.call(&snapshot).tap { drafts.each { |id| @b.publish({'release'=>id}) } }
    end
    token = @b.download_info('main').fetch('token')
    request = {'QUERY_STRING'=>URI.encode_www_form('profile'=>'main', 'format'=>'mihomo', 'token'=>token)}
    response = reader.stub(:locked, after_snapshot) { HybridSubscription::Download.new(reader).response(request) }
    assert_equal [200, saved], response.values_at(0, 2)
    refute File.exist?(@b.release_path(old))
  end

  def test_deleted_profiles_invalid_ids_symlinks_and_manifest_mismatch_fail_closed
    first, _, current = Array.new(3) { release }
    directory = @b.release_path(first)
    token = preview.fetch('token')
    assert_raises(Error) { prune(token, 1, '../main') }
    assert_raises(Error) { prune(token, 1, 'deleted') }
    [-1, '1.5', nil, 101].each { |keep| assert_raises(Error) { preview(keep) } }
    file = File.join(directory, 'config.json')
    File.rename(file, file + '.bak')
    File.symlink(@b.path('config.json'), file)
    assert_raises(Error) { prune(token) }
    File.unlink(file)
    File.rename(file + '.bak', file)
    manifest = @b.release_meta(first)
    @b.atomic(File.join(directory, 'manifest.json'), manifest.merge('id'=>'../../other'))
    assert_raises(Error) { prune(token) }
    @b.atomic(File.join(directory, 'manifest.json'), manifest)
    File.rename(directory, directory + '.bak')
    File.symlink(@b.release_path(current), directory)
    assert_raises(Error) { prune(token) }
    File.unlink(directory)
    File.rename(directory + '.bak', directory)
    root = @b.path('releases')
    File.rename(root, root + '.bak')
    File.symlink(root + '.bak', root)
    assert_raises(Error) { prune(token) }
    assert_equal 3, visible.size
  end

  def test_deleting_a_profile_invalidates_outstanding_confirmation
    ids = Array.new(3) { release }
    @b.unpublish('main')
    token = preview.fetch('token')
    config = @b.config
    config['profiles'].reject! { |profile| profile['id'] == 'main' }
    @b.save_config('config'=>JSON.generate(config), 'version'=>@b.version)
    assert_raises(Error) { prune(token) }
    assert_equal ids.sort, visible
  end

  def test_missing_directory_does_not_consume_a_rollback_slot_and_corruption_blocks_deletion
    oldest, good, broken, current = Array.new(4) { release }
    File.write(File.join(@b.release_path(broken), 'mihomo.yaml'), 'corrupt')
    assert_raises(Error) { preview }
    FileUtils.remove_entry(@b.release_path(broken))
    plan = preview
    assert_equal 1, plan['count']
    prune(plan.fetch('token'))
    assert_equal [good, current].sort, visible
    refute @b.publication_history.key?(oldest)
  end

  def test_unusable_rollback_snapshot_blocks_cleanup_of_older_releases
    old, previous, active = Array.new(3) { release }
    token = preview.fetch('token')
    save_keep(1)
    snapshot = File.join(@b.release_path(previous), 'config.json')
    other = @b.read(snapshot)
    other['profiles'].reject! { |profile| profile['id'] == 'main' }
    ['{', JSON.generate(other)].each do |content|
      File.write(snapshot, content)
      assert_raises(Error) { prune(token) }
      assert_raises(Error) { prune(nil) }
      assert_equal [old, previous, active].sort, visible
    end
  end

  def test_interrupted_unlink_history_write_and_final_rmdir_are_resumable
    old, previous, current = Array.new(3) { release }
    first_token = preview.fetch('token')
    unlink = File.method(:unlink)
    File.stub(:unlink, proc { |file| raise Interrupted if File.basename(file) == 'manifest.json'; unlink.call(file) }) do
      assert_raises(Interrupted) { prune(first_token) }
    end
    restart
    assert_equal [previous, current].sort, visible
    assert @b.publication_history.key?(old)
    assert_raises(Error) { prune(first_token) }
    assert_raises(Error) { @b.publish({'release'=>old}, rollback: true) }
    @b.stub(:atomic, proc { raise Errno::ENOSPC }) do
      assert_raises(Errno::ENOSPC) { prune(preview.fetch('token')) }
    end
    restart
    assert @b.publication_history.key?(old)
    plan = preview
    assert_equal [1, 0], plan.values_at('count', 'bytes')
    Dir.stub(:rmdir, proc { raise Interrupted }) do
      assert_raises(Interrupted) { prune(plan.fetch('token')) }
    end
    restart
    refute @b.publication_history.key?(old)
    assert_equal [previous, current].sort, visible
    prune(preview.fetch('token'))
    assert_equal [previous, current].sort, Dir.children(@b.path('releases')).sort
    assert_equal 0, preview.fetch('count')
  end
end
