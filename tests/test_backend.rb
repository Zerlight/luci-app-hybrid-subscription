require 'minitest/autorun'
require 'tmpdir'
require_relative '../root/usr/share/hybrid-subscription/backend'
require_relative '../root/usr/share/hybrid-subscription/download'
class BackendTest < Minitest::Test
  class Adapter
    def download_routes; self; end
    def proxy?; true; end
    def for_url(_url, direct:)
      direct ? [['--noproxy', '*'], '', 65534] : [['--proxy', 'http://127.0.0.1:7890', '--noproxy', ''], '', nil]
    end
    def status; {'installed'=>true,'integration'=>false}; end
    def import_sources; {'sources'=>[],'caches'=>{}}; end
  end
  class App < HybridSubscription::Backend
    attr_reader :enqueued
    def enqueue(kind,id,scheduled:false); (@enqueued||=[]) << [kind,id]; 'j'+'a'*24; end
    def enqueue_locked(kind,id,release=nil,**); enqueue(kind,id); end
    def converter_status; {'available'=>false}; end
  end
  class QueueApp < HybridSubscription::Backend
    attr_reader :fetch_attempts
    attr_accessor :spawn_error, :fetch_hook, :fetch_content, :fetch_headers, :fetch_error, :fetch_info
    def spawn_worker(id)
      raise Errno::EAGAIN if spawn_error
      Process.pid
    end
    def command(argv, **options)
      return super unless argv.first=='curl' && argv.include?('--output') && fetch_content
      (@fetch_attempts ||= []) << [argv, options]
      fetch_hook.call if fetch_hook
      File.write(argv[argv.index('--output')+1],fetch_content)
      File.write(argv[argv.index('--dump-header')+1],fetch_headers || '')
      raise fetch_error if fetch_error
      fetch_info || "200\n"
    end
  end
  class ApplyAdapter < Adapter
    attr_reader :applied
    attr_accessor :before_apply
    def initialize; @applied=[]; end
    def apply(profile,artifact,config)
      @applied << [File.basename(File.dirname(artifact)),config]
      before_apply.call if before_apply
      {'ok'=>true}
    end
  end
  class QuotaAdapter
    attr_accessor :states, :before_read
    def initialize; @states={}; end
    def local_states(_sources); before_read.call if before_read; @states; end
  end
  class QuotaApp < App
    attr_accessor :response_headers, :status_hook, :status_error
    attr_reader :status_requests
    def command(argv, **options)
      raise 'Unexpected network or helper command' unless argv.first=='curl' && argv.include?('--head')
      (@status_requests||=[]) << [argv,options]
      status_hook.call if status_hook
      raise status_error if status_error
      response_headers || ''
    end
  end
  def setup
    @tmp=Dir.mktmpdir
    @b=App.new(File.join(@tmp,'data'),File.join(@tmp,'run'),adapter:Adapter.new)
    @c=@b.blank_config
    @c['sources']=[{'id'=>'test','name'=>'Test','enabled'=>true,'url'=>'https://invalid.example/secret','format'=>'mihomo','update_mode'=>'manual','interval'=>86400}]
    @c['profiles']=[{'id'=>'main','name'=>'Main','sources'=>['test'],'formats'=>%w[mihomo surge singbox],'final_policy'=>'proxy','mihomo_core'=>'standard'}]
    @c['groups']=[{'id'=>'proxy','profile'=>'main','name'=>'Proxy','sources'=>['test'],'filter'=>'','exclude_filter'=>'','members'=>[],'mihomo_type'=>'select','surge_type'=>'select','singbox_type'=>'selector','url'=>'https://www.gstatic.com/generate_204','interval'=>300,'tolerance'=>50}]
    @b.save_config('config'=>JSON.generate(@c),'version'=>@b.version)
    @node={'name'=>'Node','type'=>'anytls','server'=>'proxy.example','port'=>443,'password'=>'private-password','client-fingerprint'=>'chrome'}
    @b.put_source('test',YAML.dump('proxies'=>[@node]),'mihomo')
  end
  def teardown; FileUtils.rm_rf(@tmp); end
  def test_installed_core_validation_precedes_release_creation
    adapter=Adapter.new
    def adapter.validate_export(content)
      raise HybridSubscription::Error, 'Core rejected the generated policy'
    end
    b=App.new(@b.dir,File.join(@tmp,'run'),adapter:adapter)
    assert_raises(HybridSubscription::Error) { b.build_profile('main') }
    assert_empty b.releases
  end
  def test_legacy_draft_upgrades_special_rule_collections
    legacy=JSON.parse(JSON.generate(@c))
    legacy.delete('rematches'); legacy.delete('sub_rules')
    @b.atomic(@b.path('config.json'),legacy)
    assert_equal [],@b.config['rematches']
    assert_equal [],@b.config['sub_rules']
    legacy['rematches']=[{'id'=>'follow','profile'=>'main','name'=>'Follow','target_sub_rule'=>'region','rematch_name'=>'Provider'}]
    legacy['sub_rules']=[{'id'=>'region','profile'=>'main','name'=>'Region','final_policy'=>'proxy'}]
    @b.save_config('config'=>JSON.generate(legacy),'version'=>@b.version)
    assert_equal 'follow',@b.config['rematches'][0]['id']
    assert_equal 'region',@b.config['sub_rules'][0]['id']
  end
  def test_default_config_hides_source_url_and_blank_save_preserves_it
    r=@b.call('get_config'); refute_includes JSON.generate(r),'https://invalid.example/secret'
    assert r['config']['sources'][0]['has_url']
    r2=@b.call('save_config','config'=>JSON.generate(r['config']),'version'=>r['version']);assert r2['ok']
    assert_equal @c['sources'][0]['url'],@b.config['sources'][0]['url']
  end
  def test_get_config_version_belongs_to_the_returned_draft_during_a_concurrent_save
    read_config = @b.method(:config)
    concurrent = @b.config
    concurrent['sources'][0]['name'] = 'New name'
    snapshot = @b.stub(:config, proc {
      draft = read_config.call
      @b.atomic(@b.path('config.json'), concurrent)
      draft
    }) { @b.call('get_config') }
    assert_equal 'Test', snapshot.dig('config', 'sources', 0, 'name')
    result = @b.call('save_config', 'config'=>JSON.generate(snapshot['config']), 'version'=>snapshot['version'])
    refute result['ok']
    assert_equal concurrent, @b.config
  end
  def test_partial_source_save_preserves_other_collections_and_private_urls
    c=@b.config
    c['sources'][0]['quota_url']='https://status.invalid/query?token=quota-fixture'
    c['profiles'][0]['mihomo_dns']={'nameserver'=>['https://resolver.invalid/dns-query']}
    @b.atomic(@b.path('config.json'),c)
    update=@b.sanitized_config['sources']
    update[0]['name']='Edited Source'
    result=@b.call('save_config','config'=>JSON.generate('sources'=>update),'collections'=>['sources'],'version'=>@b.version)
    assert result['ok'],result.inspect
    after=@b.config
    assert_equal 'Edited Source',after['sources'][0]['name']
    assert_equal c['sources'][0]['url'],after['sources'][0]['url']
    assert_equal c['sources'][0]['quota_url'],after['sources'][0]['quota_url']
    refute after['sources'][0].key?('has_url')
    refute after['sources'][0].key?('has_quota_url')
    (HybridSubscription::Backend::COLLECTIONS-['sources']+['settings']).each { |key| assert_equal c[key],after[key],key }
    assert_equal @b.version,result['version']
  end
  def test_partial_group_save_preserves_source_secrets_and_conversion_strategy
    create_tracked_profile
    before=@b.config
    groups=JSON.parse(JSON.generate(before['groups']))
    groups[0]['name']='Edited Group'
    result=@b.call('save_config','config'=>JSON.generate('groups'=>groups),'collections'=>['groups'],'version'=>@b.version)
    assert result['ok'],result.inspect
    after=@b.config
    assert_equal 'Edited Group',after['groups'][0]['name']
    (HybridSubscription::Backend::COLLECTIONS-['groups']+['settings']).each { |key| assert_equal before[key],after[key],key }
  end
  def test_partial_save_checks_version_and_full_configuration_validation
    before=@b.config
    stale=@b.version
    changed=@b.sanitized_config['sources']
    changed[0]['name']='New Name'
    @b.save_config('config'=>JSON.generate('sources'=>changed),'collections'=>['sources'],'version'=>stale)
    current=@b.config
    result=@b.call('save_config','config'=>JSON.generate('sources'=>before['sources']),'collections'=>['sources'],'version'=>stale)
    refute result['ok']
    assert_match(/modified in another session/,result['error'])
    assert_equal current,@b.config
    changed[0]['url']='not-a-url'
    result=@b.call('save_config','config'=>JSON.generate('sources'=>changed),'collections'=>['sources'],'version'=>@b.version)
    refute result['ok']
    assert_equal current,@b.config
  end
  def test_partial_save_rejects_invalid_or_missing_collections_without_mutation
    before=@b.config
    [false,'sources',{},['schema'],['unknown'],['sources','sources'],[nil],[1],['settings']].each do |collections|
      result=@b.call('save_config','config'=>JSON.generate('sources'=>before['sources']),'collections'=>collections,'version'=>@b.version)
      refute result['ok'],collections.inspect
      assert_equal before,@b.config
    end
    result=@b.call('save_config','config'=>'[]','collections'=>['sources'],'version'=>@b.version)
    refute result['ok']
    assert_equal before,@b.config
    [nil,[]].each do |collections|
      result=@b.call('save_config','config'=>JSON.generate(@b.sanitized_config),'collections'=>collections,'version'=>@b.version)
      assert result['ok'],result.inspect
      assert_equal before,@b.config
    end
  end
  def test_source_urls_are_requested_for_one_existing_source_only
    c=@b.config
    c['sources'][0]['quota_url']='https://status.invalid/query?token=quota-fixture'
    c['sources'] << {'id'=>'other','url'=>'https://other.invalid/private-fixture','quota_url'=>''}
    @b.atomic(@b.path('config.json'),c)
    before=@b.version
    result=@b.call('source_urls','source'=>'test')
    assert_equal({'ok'=>true,'url'=>c['sources'][0]['url'],'quota_url'=>c['sources'][0]['quota_url']},result)
    refute_includes JSON.generate(result),'private-fixture'
    assert_equal before,@b.version
    assert_nil @b.enqueued
    assert_equal({'ok'=>true,'url'=>c['sources'][1]['url'],'quota_url'=>''},@b.call('source_urls','source'=>'other'))
    %w[missing ../test].each do |id|
      result=@b.call('source_urls','source'=>id)
      refute result['ok']
      refute_includes JSON.generate(result),c['sources'][0]['url']
      refute_includes JSON.generate(result),'quota-fixture'
    end
    acl=JSON.parse(File.read(File.expand_path('../root/usr/share/rpcd/acl.d/luci-app-hybrid-subscription.json',__dir__)))['luci-app-hybrid-subscription']
    refute_includes acl['read']['ubus']['luci.hybrid_subscription'],'source_urls'
    assert_includes acl['write']['ubus']['luci.hybrid_subscription'],'source_urls'
    output,status=Open3.capture2(RbConfig.ruby,File.expand_path('../root/usr/share/hybrid-subscription/cli.rb',__dir__),'list')
    assert status.success?
    declared=JSON.parse(output)
    assert_equal({'source'=>''},declared['source_urls'])
    assert_equal({'config'=>'','version'=>'','collections'=>[]},declared['save_config'])
  end
  def create_tracked_profile
    @b.put_source('test', YAML.dump('proxies'=>[@node.merge('type'=>'trojan')]), 'mihomo')
    request = {'profile'=>'main', 'format'=>'surge', 'id'=>'compatible', 'name'=>'Compatible', 'resolutions'=>'{}'}
    plan = @b.call('compatibility_plan', request)
    assert plan['ok'] && plan['ready'], plan.inspect
    result = @b.call('compatibility_create', request.merge('version'=>plan['version'], 'plan_token'=>plan['plan_token'], 'accepted_changes'=>plan['changes'].map { |change| change['code'] }))
    assert result['ok'] && result['created'], result.inspect
    request
  end
  def test_editor_cannot_forge_or_reset_conversion_strategy_baselines
    create_tracked_profile
    saved = @b.config['profiles'].last['compatibility']
    refute_nil saved
    c = @b.sanitized_config
    c['profiles'].last['compatibility']['source_digest'] = 'forged'
    c['profiles'].first['compatibility'] = {'source_profile'=>'compatible'}
    @b.save_config('config'=>JSON.generate(c), 'version'=>@b.version)
    assert_equal saved, @b.config['profiles'].last['compatibility']
    refute @b.config['profiles'].first.key?('compatibility')
    c = @b.sanitized_config
    c['profiles'].last.delete('compatibility')
    c['profiles'].last['name'] = 'My edited copy'
    @b.save_config('config'=>JSON.generate(c), 'version'=>@b.version)
    assert_equal saved, @b.config['profiles'].last['compatibility']
    status = @b.status['profiles'].find { |item| item['id'] == 'compatible' }['compatibility']
    assert status['target_changed']
    refute status['source_changed']
    review = @b.call('compatibility', 'profile'=>'compatible', 'review'=>true)
    assert review['ok'], review.inspect
    assert_equal 'main', review['profile']['id']
    assert_equal 'compatible', review['strategy']['id']
    c = @b.config
    c['profiles'].last.delete('compatibility')
    c['profiles'].first['notes'] = 'x' * (HybridSubscription::Backend::MAX_BYTES - JSON.generate(c).bytesize - 20)
    raw = JSON.generate(c)
    assert_operator raw.bytesize, :<=, HybridSubscription::Backend::MAX_BYTES
    assert_match(/size limit/, assert_raises(HybridSubscription::Error) { @b.save_config('config'=>raw, 'version'=>@b.version) }.message)
    assert_equal saved, @b.config['profiles'].last['compatibility']
  end
  def test_compatibility_update_only_changes_draft_after_fresh_exact_confirmation
    request = create_tracked_profile
    built = @b.build_profile('compatible')
    @b.publish({'release'=>built['release'], 'accepted_warnings'=>built['warnings'].map { |warning| warning['code'] }})
    info = @b.download_info('compatible')
    files = Dir.glob(File.join(@b.dir, '**', '*')).select { |file| File.file?(file) && !%w[config.json state.lock].include?(File.basename(file)) }.to_h { |file| [file, File.binread(file)] }
    c = @b.config
    c['groups'].find { |group| group['profile'] == 'main' }['name'] = 'Updated source group'
    c['profiles'].last['name'] = 'My Surge subscription'
    @b.save_config('config'=>JSON.generate(c), 'version'=>@b.version)
    plan = @b.call('compatibility_plan', request.merge('operation'=>'reapply'))
    assert plan['ok'] && plan['ready'], plan.inspect
    apply = request.merge('version'=>plan['version'], 'plan_token'=>plan['plan_token'], 'accepted_changes'=>plan['changes'].map { |change| change['code'] })
    before = @b.config
    refute @b.call('compatibility_update', apply.merge('accepted_changes'=>[]))['ok']
    refute @b.call('compatibility_update', apply.merge('accepted_changes'=>apply['accepted_changes'] + [apply['accepted_changes'].first]))['ok']
    refute @b.call('compatibility_update', apply.merge('plan_token'=>'stale'))['ok']
    refute @b.call('compatibility_update', apply.merge('version'=>'stale'))['ok']
    refute @b.call('compatibility_create', apply.merge('operation'=>'reapply'))['ok']
    assert_equal before, @b.config
    result = @b.call('compatibility_update', apply)
    assert result['ok'] && result['updated'], result.inspect
    assert_equal 'My Surge subscription', @b.config['profiles'].last['name']
    assert_equal 'Updated source group', @b.config['groups'].find { |group| group['profile'] == 'compatible' }['name']
    assert_equal info, @b.download_info('compatible')
    files.each { |file, content| assert_equal content, File.binread(file), file }
    state = @b.status['profiles'].find { |item| item['id'] == 'compatible' }['compatibility']
    refute state['needs_review'], state.inspect
  end
  def quota_app
    @quota_adapter=QuotaAdapter.new
    QuotaApp.new(@b.dir,File.join(@tmp,'run'),adapter:Adapter.new,quota_adapter:@quota_adapter)
  end
  def configure_quota(b)
    c=b.config;c['sources'][0]['quota_url']='https://status.invalid/metadata?token=private-status-token'
    b.save_config('config'=>JSON.generate(c),'version'=>b.version)
  end
  def enable_subscription_quota(b)
    c=b.config;c['sources'][0]['quota_via_subscription']=true
    b.save_config('config'=>JSON.generate(c),'version'=>b.version)
  end
  def test_subscription_quota_requires_strict_boolean_opt_in
    b=quota_app
    assert_equal false,b.config['sources'][0]['quota_via_subscription']
    [nil,'true','false',1,0].each do |invalid|
      c=b.config;c['sources'][0]['quota_via_subscription']=invalid
      assert_raises(HybridSubscription::Error) { b.save_config('config'=>JSON.generate(c),'version'=>b.version) }
    end
    assert_nil b.status_requests
    enable_subscription_quota(b)
    assert_equal true,b.call('get_config')['config']['sources'][0]['quota_via_subscription']
    c=b.config;c['sources'][0].delete('quota_via_subscription')
    b.save_config('config'=>JSON.generate(c),'version'=>b.version)
    assert_equal false,b.config['sources'][0]['quota_via_subscription']
  end
  def test_subscription_quota_requests_only_explicitly_selected_source
    b=quota_app;enable_subscription_quota(b)
    c=b.config
    c['sources'] << {'id'=>'timed','name'=>'Manual Window Source','enabled'=>true,'url'=>'https://window.invalid/sub?token=limited-fixture','format'=>'mihomo','update_mode'=>'manual'}
    b.save_config('config'=>JSON.generate(c),'version'=>b.version)
    b.put_source('timed',YAML.dump('proxies'=>[@node.merge('name'=>'Other Node')]),'mihomo')
    before=b.caches
    b.response_headers="HTTP/2 200\r\nSubscription-Userinfo: upload=0; download=25; total=100; expire=0\r\n"
    result=b.refresh_quota('test')
    assert_equal 'subscription_header',result['origin']
    assert_equal 1,b.status_requests.length
    assert_includes b.status_requests[0][1][:input],c['sources'][0]['url']
    refute_includes b.status_requests[0][0].join(' '),c['sources'][0]['url']
    refute_includes JSON.generate(b.status_requests),'window.invalid'
    assert_equal before['test']['nodes'],b.caches['test']['nodes']
    assert_equal before['timed'],b.caches['timed']
    statuses=b.status['sources'].to_h { |item| [item['id'],item['quota_status']] }
    assert statuses['test']['can_refresh']
    assert_equal 'subscription',statuses['test']['query_mode']
    refute statuses['timed']['can_refresh']
    assert_equal 'cache_only',statuses['timed']['query_mode']
    assert_raises(HybridSubscription::Error) { b.refresh_quota('timed') }
    assert_equal 1,b.status_requests.length
    assert_equal before['timed']['nodes'],b.caches['timed']['nodes']
  end
  def test_subscription_opt_in_does_not_make_status_tick_or_download_fetch
    b=quota_app;enable_subscription_quota(b)
    built=b.build_profile('main')
    b.publish({'release'=>built['release'],'accepted_warnings'=>built['warnings'].map { |warning| warning['code'] }})
    b.status;b.tick
    info=b.download_info('main')
    endpoint=HybridSubscription::Download.new(b)
    env={'REMOTE_ADDR'=>'127.0.0.1','QUERY_STRING'=>'profile=main&format=mihomo&token='+info['token']}
    %w[GET HEAD].each { |method| assert_equal 200,endpoint.response(env.merge('REQUEST_METHOD'=>method))[0] }
    assert_nil b.status_requests
    assert_nil b.enqueued
  end
  def test_independent_status_endpoint_has_priority_and_failure_never_falls_back
    b=quota_app;configure_quota(b);enable_subscription_quota(b)
    b.response_headers="Subscription-Userinfo: total=123\n";b.refresh_quota('test')
    before=b.caches['test']
    assert_equal 'independent',b.status['sources'][0]['quota_status']['query_mode']
    ["HTTP/2 200\r\n\r\n", "HTTP/1.1 302 Found\r\nLocation: https://window.invalid/sub\r\n\r\n"].each do |headers|
      b.response_headers=headers
      assert_raises(HybridSubscription::Error) { b.refresh_quota('test') }
      assert_equal before['nodes'],b.caches['test']['nodes']
      assert_equal before['meta']['quota'],b.caches['test']['meta']['quota']
    end
    assert_equal 3,b.status_requests.length
    b.status_requests.each do |argv,options|
      assert_includes options[:input],'https://status.invalid/metadata'
      refute_includes options[:input],b.config['sources'][0]['url']
      assert_equal '--disable',argv[1]
      assert_includes argv,'--no-location'
      refute_includes argv,'--location'
    end
  end
  def test_disabling_subscription_quota_discards_inflight_result
    b=quota_app;enable_subscription_quota(b);before=b.caches['test']
    b.response_headers="Subscription-Userinfo: total=123\n"
    b.status_hook=proc { c=b.config;c['sources'][0]['quota_via_subscription']=false;b.atomic(b.path('config.json'),c) }
    assert_raises(HybridSubscription::Error) { b.refresh_quota('test') }
    assert_equal before,b.caches['test']
    refute b.status['sources'][0]['quota_status']['can_refresh']
    assert_equal 1,b.status_requests.length
  end
  def test_disabling_subscription_quota_before_send_prevents_request
    b=quota_app;enable_subscription_quota(b);before=b.caches['test']
    @quota_adapter.before_read=proc { c=b.config;c['sources'][0]['quota_via_subscription']=false;b.atomic(b.path('config.json'),c) }
    assert_raises(HybridSubscription::Error) { b.refresh_quota('test') }
    assert_nil b.status_requests
    assert_equal before,b.caches['test']
  end
  def test_independent_url_cannot_bypass_another_sources_opt_in
    b=quota_app;enable_subscription_quota(b)
    c=b.config
    c['sources'] << {'id'=>'timed','name'=>'Another Manual Source','enabled'=>true,'url'=>'https://window.invalid/sub?token=limited-fixture','format'=>'mihomo','update_mode'=>'manual','quota_via_subscription'=>false}
    c['sources'][0]['quota_url']=c['sources'][1]['url']+'#ignored'
    b.atomic(b.path('config.json'),c)
    assert_raises(HybridSubscription::Error) { b.refresh_quota('test') }
    assert_nil b.status_requests
  end
  def test_subscription_opt_in_without_url_cannot_refresh
    b=quota_app;c=b.config
    c['sources'] << {'id'=>'file-only','name'=>'Imported File','enabled'=>true,'url'=>'','format'=>'mihomo','update_mode'=>'manual','quota_via_subscription'=>true}
    b.save_config('config'=>JSON.generate(c),'version'=>b.version)
    details=b.status['sources'].find { |s| s['id']=='file-only' }['quota_status']
    assert_equal 'cache_only',details['query_mode']
    refute details['can_refresh']
    assert_raises(HybridSubscription::Error) { b.refresh_quota('file-only') }
    assert_nil b.status_requests
  end
  def test_default_config_hides_quota_url_preserves_it_and_allows_explicit_clear
    b=quota_app;configure_quota(b)
    result=b.call('get_config')
    assert result['config']['sources'][0]['has_quota_url']
    assert_equal '',result['config']['sources'][0]['quota_url']
    refute_includes JSON.generate(result),'private-status-token'
    b.save_config('config'=>JSON.generate(result['config']),'version'=>result['version'])
    assert_includes b.config['sources'][0]['quota_url'],'private-status-token'
    result=b.call('get_config');result['config']['sources'][0]['clear_quota_url']=true
    b.save_config('config'=>JSON.generate(result['config']),'version'=>result['version'])
    assert_equal '',b.config['sources'][0]['quota_url']
    bad=b.config;bad['sources'][0]['quota_url']=bad['sources'][0]['url']+'#fragment'
    assert_raises(HybridSubscription::Error) { b.save_config('config'=>JSON.generate(bad),'version'=>b.version) }
  end
  def test_status_refresh_updates_only_quota_and_preserves_published_candidate
    b=quota_app;configure_quota(b)
    before=b.caches['test'];build=b.build_profile('main')
    b.response_headers="HTTP/2 200\r\nSubscription-Userinfo: upload=10; download=20; total=100; expire=0\r\n"
    b.refresh_quota('test')
    after=b.caches['test']
    assert_equal before['nodes'],after['nodes']
    %w[generation cached_at attempt_at sha256].each { |key| assert_equal before['meta'][key],after['meta'][key] }
    assert_equal 100,after['meta']['quota']['total']
    request=b.status_requests.first
    assert_includes request[0],'--head'
    assert_includes request[0],'GET'
    assert_equal '--disable',request[0][1]
    assert_includes request[0],'--no-location'
    refute_includes request[0],'--location'
    refute_includes request[0],'--max-filesize'
    refute_includes request[0].join(' '),'private-status-token'
    assert_includes request[1][:input],'private-status-token'
    b.publish({'release'=>build['release'],'accepted_warnings'=>build['warnings'].map { |warning| warning['code'] }})
    assert_equal build['release'],b.published['main']
    info=b.status['sources'][0]['quota_status']
    assert_equal 'fresh',info['state']
    assert info['can_refresh']
  end
  def test_quota_failure_keeps_values_and_hides_private_url
    b=quota_app;configure_quota(b)
    b.response_headers="Subscription-Userinfo: total=123\n";b.refresh_quota('test')
    before=b.caches['test']
    b.status_error=HybridSubscription::Error.new('failed https://status.invalid/metadata?token=private-status-token')
    assert_raises(HybridSubscription::Error) { b.refresh_quota('test') }
    after=b.caches['test']
    assert_equal before['nodes'],after['nodes']
    assert_equal before['meta']['quota'],after['meta']['quota']
    refute_includes JSON.generate(b.status),'private-status-token'
    assert_match(/\[URL\]/,after['meta']['quota_error'])
  end
  def test_missing_status_endpoint_never_falls_back_to_subscription
    b=quota_app
    assert_raises(HybridSubscription::Error) { b.refresh_quota('test') }
    assert_nil b.status_requests
    details=b.status['sources'][0]['quota_status']
    assert_equal 'unavailable',details['state']
    refute details['can_refresh']
    b.tick;assert_nil b.enqueued
    result=b.call('refresh_quota','source'=>'test')
    assert result['ok']
    assert_equal [['refresh_quota','test']],b.enqueued
  end
  def test_quota_failure_does_not_change_legacy_node_cache_generation
    b=quota_app
    cached=b.caches['test'];cached['meta'].delete('generation');b.atomic(b.source_path('test'),cached)
    generation=b.source_generation('test')
    assert_raises(HybridSubscription::Error) { b.refresh_quota('test') }
    assert_equal generation,b.source_generation('test')
    assert_equal cached['nodes'],b.caches['test']['nodes']
  end
  def test_local_cached_quota_is_reused_and_marked_stale_without_upstream
    b=quota_app
    @quota_adapter.states={'test'=>{'quota'=>{'total'=>999},'updated_at'=>'2020-01-01T00:00:00Z','origin'=>'openclash_cache'}}
    info=b.status['sources'][0]
    assert_equal 999,info['quota']['total']
    assert info['quota_status']['can_refresh']
    assert_equal 'stale',info['quota_status']['state']
    b.refresh_quota('test')
    assert_nil b.status_requests
    @quota_adapter.states={}
    info=b.status['sources'][0]
    assert_equal 999,info['quota']['total']
    refute info['quota_status']['can_refresh']
  end
  def test_cache_only_refresh_keeps_newer_subscription_quota
    b = quota_app
    b.put_source('test', YAML.dump('proxies'=>[@node]), 'mihomo', "Subscription-Userinfo: total=123\n")
    @quota_adapter.states = {'test'=>{'quota'=>{'total'=>999}, 'updated_at'=>'2020-01-01T00:00:00Z', 'origin'=>'openclash_cache'}}
    assert_equal 123, b.status['sources'].first.dig('quota', 'total')
    assert_equal 123, b.refresh_quota('test').dig('quota', 'total')
    assert_equal 'subscription_header', b.caches['test']['meta']['quota_origin']
    assert_nil b.status_requests
  end
  def test_node_import_does_not_refresh_undated_or_legacy_quota
    b = quota_app
    @quota_adapter.states = {'test'=>{'quota'=>{'total'=>999}, 'updated_at'=>nil, 'origin'=>'openclash_cache'}}
    b.refresh_quota('test')
    @quota_adapter.states.clear
    b.put_source('test', YAML.dump('proxies'=>[@node]), 'mihomo')
    details = b.status['sources'].first['quota_status']
    assert_nil details['updated_at']
    assert details['stale']

    state = b.caches['test']
    state['meta'] = {'quota'=>{'total'=>123}, 'cached_at'=>'2020-01-01T00:00:00Z'}
    b.atomic(b.source_path('test'), state)
    b.put_source('test', YAML.dump('proxies'=>[@node]), 'mihomo')
    details = b.status['sources'].first['quota_status']
    assert_equal '2020-01-01T00:00:00Z', details['updated_at']
    assert details['stale']
  end
  def test_import_without_headers_keeps_quota_and_new_headers_replace_it
    b=quota_app;configure_quota(b)
    b.response_headers="Subscription-Userinfo: total=123\n";b.refresh_quota('test')
    b.put_source('test',YAML.dump('proxies'=>[@node]),'mihomo')
    assert_equal 123,b.caches['test']['meta']['quota']['total']
    b.put_source('test',YAML.dump('proxies'=>[@node]),'mihomo',"Subscription-Userinfo: total=456\n")
    assert_equal 456,b.caches['test']['meta']['quota']['total']
    assert_equal 'subscription_header',b.caches['test']['meta']['quota_origin']
  end
  def test_stale_status_url_result_does_not_clobber_newer_state
    b=quota_app;configure_quota(b);before=b.caches['test']
    b.response_headers="Subscription-Userinfo: total=123\n"
    b.status_hook=proc { c=b.config;c['sources'][0]['quota_url']='https://status.invalid/new';b.atomic(b.path('config.json'),c) }
    assert_raises(HybridSubscription::Error) { b.refresh_quota('test') }
    assert_equal before,b.caches['test']
  end
  def test_new_subscription_header_wins_over_inflight_status_refresh
    b=quota_app;configure_quota(b)
    b.response_headers="Subscription-Userinfo: total=123\n"
    b.status_hook=proc { b.put_source('test',YAML.dump('proxies'=>[@node]),'mihomo',"Subscription-Userinfo: total=456\n") }
    assert_raises(HybridSubscription::Error) { b.refresh_quota('test') }
    assert_equal 456,b.caches['test']['meta']['quota']['total']
    assert_nil b.caches['test']['meta']['quota_error']
  end
  def test_status_fetch_uses_real_curl_headers_despite_large_declared_body
    require 'socket'
    server=TCPServer.new('127.0.0.1',0)
    request=nil
    worker=Thread.new do
      client=server.accept
      request=client.gets
      while (line=client.gets) && line!="\r\n"; end
      # A header-only GET must not demand or reject the advertised subscription body.
      client.write("HTTP/1.1 200 OK\r\nSubscription-Userinfo: upload=5; download=6; total=999\r\nContent-Length: 10485760\r\nConnection: close\r\n\r\n")
      client.close
    end
    b=HybridSubscription::Backend.new(@b.dir,File.join(@tmp,'run'),adapter:Adapter.new,quota_adapter:QuotaAdapter.new)
    c=b.config;c['sources'][0]['quota_url']="http://127.0.0.1:#{server.addr[1]}/status?token=fixture[1-1]"
    b.save_config('config'=>JSON.generate(c),'version'=>b.version)
    before=b.caches['test']['nodes']
    assert_equal 999,b.refresh_quota('test')['quota']['total']
    worker.join(3)
    assert_equal "GET /status?token=fixture[1-1] HTTP/1.1\r\n",request
    assert_equal before,b.caches['test']['nodes']
    assert_empty Dir.glob(File.join(@tmp,'run','command-*'))
  ensure
    server.close if server
    worker.kill if worker && worker.alive?
  end
  def test_regions_preview_is_draft_only_and_contains_no_node_secrets
    b=quota_app
    defaults=b.call('region_defaults')
    assert defaults['ok'];assert defaults['regions'].any? { |r| r['id']=='jp' }
    draft=b.sanitized_config;draft['regions']=[{'id'=>'jp','name'=>'Japan','pattern'=>'Node','source_patterns'=>{}}]
    result=b.call('preview_regions','config'=>JSON.generate(draft),'sources'=>['test'])
    assert result['ok'];assert_equal [{'name'=>'Node','regions'=>['jp']}],result['sources'][0]['nodes']
    assert_equal({'jp'=>1},result['sources'][0]['counts'])
    refute_includes JSON.generate(result),'private-password'
    assert_empty b.config['regions']
    b.save_config('config'=>JSON.generate(draft),'version'=>b.version)
    assert_equal 'jp',b.config['regions'][0]['id']
    assert_equal({'jp'=>1},b.status['sources'][0]['regions'])
    draft['regions'][0]['source_patterns']={'missing'=>'JP'}
    assert_raises(HybridSubscription::Error) { b.save_config('config'=>JSON.generate(draft),'version'=>b.version) }
  end
  def test_optimistic_save_and_unsafe_ids
    r=@b.call('save_config','config'=>JSON.generate(@c),'version'=>'stale');refute r['ok']
    r=@b.call('refresh','source'=>'../../etc/passwd');refute r['ok'];assert_nil @b.enqueued
  end
  def test_converter_settings_use_the_audit_url_rules
    config = @b.config
    before = @b.version
    %w[http://localhost:25500 http://user@127.0.0.1 http://127.0.0.1/?key=value http://127.0.0.1:65536].each do |url|
      config['settings']['converter_url'] = url
      refute @b.call('save_config', 'config'=>JSON.generate(config), 'version'=>before)['ok'], url
      assert_equal before, @b.version
    end
    config['settings']['converter_url'] = 'http://[::1]:25500/'
    @b.save_config('config'=>JSON.generate(config), 'version'=>before)
    assert_equal config, @b.config
  end
  def test_legacy_converter_url_does_not_block_unrelated_source_edits
    config = @b.config
    config['settings']['converter_url'] = 'http://localhost:25500'
    @b.atomic(@b.path('config.json'), config)
    config['sources'].first['name'] = 'Renamed'
    @b.save_config('config'=>JSON.generate(config.slice('sources')), 'collections'=>['sources'], 'version'=>@b.version)
    assert_equal config, @b.config
  end
  def test_invalid_import_preserves_cache
    before=@b.caches['test']
    r=@b.call('import_source','source'=>'test','content'=>'<html>expired</html>');refute r['ok']
    assert_equal before,@b.caches['test']
  end
  def test_build_requires_ack_and_history_for_rollback
    build=@b.build_profile('main'); assert_equal 3,build['formats'].length
    refute_empty build['warnings']
    assert_raises(HybridSubscription::Error) { @b.publish({'release'=>build['release'],'accepted_warnings'=>[]}) }
    assert_raises(HybridSubscription::Error) { @b.publish({'release'=>build['release']},rollback:true) }
    pub=@b.publish({'release'=>build['release'],'accepted_warnings'=>build['warnings'].map { |w| w['code'] }})
    assert_equal build['release'],pub['release'];assert_nil @b.enqueued
    assert @b.status['releases'][0]['ever_published']
    @b.publish({'release'=>build['release']},rollback:true)
  end
  def test_changed_source_invalidates_candidate
    r=@b.build_profile('main');@node['password']='new-value';@b.put_source('test',YAML.dump('proxies'=>[@node]),'mihomo')
    assert_raises(HybridSubscription::Error) { @b.publish({'release'=>r['release'],'accepted_warnings'=>r['warnings'].map { |w| w['code'] }}) }
  end
  def test_published_warning_confirmation_survives_node_refresh_for_the_same_template
    first = publish_build(@b)
    @node['password'] = 'updated-password'
    @b.put_source('test', YAML.dump('proxies'=>[@node]), 'mihomo')
    build = @b.build_profile('main')
    assert_equal @b.release_meta(first['release'])['warnings'].map { |w| w['code'] }, build['reused_warnings']
    assert_equal build['reused_warnings'], @b.status['releases'].find { |r| r['id'] == build['release'] }['reused_warnings']
    @b.publish({'release'=>build['release'], 'accepted_warnings'=>[]})
    assert_equal build['release'], @b.published['main']
    @b.stub(:release_snapshot, proc { flunk 'Published history does not require a new consent check' }) do
      assert_equal 2, @b.status['releases'].size
    end
  end
  def test_new_or_changed_warnings_still_require_confirmation
    publish_build(@b)
    @node['unsupported-option'] = true
    @b.put_source('test', YAML.dump('proxies'=>[@node]), 'mihomo')
    build = @b.build_profile('main')
    new_codes = build['warnings'].map { |w| w['code'] } - build['reused_warnings']
    refute_empty build['reused_warnings']
    refute_empty new_codes
    assert_raises(HybridSubscription::Error) { @b.publish({'release'=>build['release']}) }
    manifest = @b.release_meta(build['release'])
    old_code = build['reused_warnings'].first
    manifest['warnings'].find { |w| w['code'] == old_code }['message'] += ' Changed behavior.'
    @b.atomic(File.join(@b.release_path(build['release']), 'manifest.json'), manifest)
    refute_includes @b.reusable_warnings(manifest), old_code
    assert_raises(HybridSubscription::Error) { @b.publish({'release'=>build['release'], 'accepted_warnings'=>new_codes}) }
    @b.publish({'release'=>build['release'], 'accepted_warnings'=>new_codes + [old_code]})
  end
  def test_damaged_snapshot_disables_warning_reuse_without_blocking_rebuild
    first = publish_build(@b)
    File.write(File.join(@b.release_path(first['release']), 'config.json'), '{')
    build = @b.build_profile('main')
    refute_empty build['warnings']
    assert_empty build['reused_warnings']
    assert_equal 2, @b.status['releases'].size
    assert_raises(HybridSubscription::Error) { @b.publish({'release'=>build['release']}) }
  end
  def test_warning_reuse_requires_a_published_matching_template
    unpublished = @b.build_profile('main')
    assert_empty unpublished['reused_warnings']
    assert_empty @b.build_profile('main')['reused_warnings']
    publish_build(@b)
    c = @b.config
    c['groups'][0]['interval'] = 120
    @b.save_config('config'=>JSON.generate(c), 'version'=>@b.version)
    changed = @b.build_profile('main')
    assert_empty changed['reused_warnings']
    assert_raises(HybridSubscription::Error) { @b.publish({'release'=>changed['release']}) }
    foreign = @b.release_meta(changed['release']).merge('profile'=>'other')
    assert_empty @b.reusable_warnings(foreign)
    @b.unpublish('main')
    assert_empty @b.reusable_warnings(@b.release_meta(unpublished['release']))
  end
  def test_source_refresh_summary_covers_initial_import_and_direct_profile_references
    expected={'changed'=>true,'initial'=>true,'before_nodes'=>0,'after_nodes'=>1,'added'=>1,'removed'=>0,'updated'=>0,'order_changed'=>false}
    assert_equal expected,@b.caches['test']['meta']['last_refresh']
    c=@b.config
    c['profiles'] << c['profiles'][0].merge('id'=>'copy','name'=>'Copy')
    c['profiles'] << c['profiles'][0].merge('id'=>'unrelated','sources'=>[])
    @b.atomic(@b.path('config.json'),c)
    result=@b.put_source('test',YAML.dump('proxies'=>[@node]),'mihomo')
    assert_equal [{'id'=>'main','name'=>'Main'},{'id'=>'copy','name'=>'Copy'}],result['affected_profiles']
    assert_equal result['changes'],@b.status['sources'][0]['last_refresh']
    refute @b.caches['test']['meta']['last_refresh'].key?('affected_profiles')
    refute_includes JSON.generate(result),@node['password']
  end
  def test_identical_refresh_ignores_formatting_and_hash_order_and_keeps_candidate_publishable
    built=@b.build_profile('main')
    before=@b.caches['test']
    reordered=@node.to_a.reverse.to_h
    content="# Provider notice changed\n"+YAML.dump('proxies'=>[reordered])
    result=@b.put_source('test',content,'mihomo',"Subscription-Userinfo: total=456\n")
    expected={'changed'=>false,'initial'=>false,'before_nodes'=>1,'after_nodes'=>1,'added'=>0,'removed'=>0,'updated'=>0,'order_changed'=>false}
    assert_equal expected,result['changes']
    after=@b.caches['test']
    assert_equal expected,after['meta']['last_refresh']
    assert_equal JSON.generate(before['nodes']),JSON.generate(after['nodes'])
    refute_equal before['meta']['generation'],after['meta']['generation']
    refute_equal before['meta']['sha256'],after['meta']['sha256']
    assert_equal 456,after['meta']['quota']['total']
    @b.publish({'release'=>built['release'],'accepted_warnings'=>built['warnings'].map { |w| w['code'] }})
    assert_equal 'current',@b.status['profiles'][0]['draft_status']
  end
  def test_source_refresh_counts_added_removed_updated_and_common_node_order
    first=@node.merge('name'=>'First');second=@node.merge('name'=>'Second');removed=@node.merge('name'=>'Removed')
    @b.put_source('test',YAML.dump('proxies'=>[first,second,removed]),'mihomo')
    result=@b.put_source('test',YAML.dump('proxies'=>[second.merge('password'=>'changed-secret'),first,@node.merge('name'=>'Added')]),'mihomo')
    assert_equal({'changed'=>true,'initial'=>false,'before_nodes'=>3,'after_nodes'=>3,'added'=>1,'removed'=>1,'updated'=>1,'order_changed'=>true},result['changes'])
    assert_equal result['changes'],@b.caches['test']['meta']['last_refresh']
    refute_includes JSON.generate(result),'changed-secret'
    result=@b.put_source('test',YAML.dump('proxies'=>[first,second.merge('password'=>'changed-secret'),@node.merge('name'=>'Added')]),'mihomo')
    assert_equal({'changed'=>true,'initial'=>false,'before_nodes'=>3,'after_nodes'=>3,'added'=>0,'removed'=>0,'updated'=>0,'order_changed'=>true},result['changes'])
  end
  def test_node_additions_and_removals_do_not_count_as_common_node_reordering
    first=@node.merge('name'=>'First');second=@node.merge('name'=>'Second');added=@node.merge('name'=>'Added')
    @b.put_source('test',YAML.dump('proxies'=>[first,second]),'mihomo')
    result=@b.put_source('test',YAML.dump('proxies'=>[added,first,second]),'mihomo')
    assert_equal 1,result['changes']['added'];refute result['changes']['order_changed']
    result=@b.put_source('test',YAML.dump('proxies'=>[first,second]),'mihomo')
    assert_equal 1,result['changes']['removed'];refute result['changes']['order_changed']
  end
  def test_refresh_job_keeps_change_summary_and_does_not_publish_or_create_release
    b=queue_app
    b.fetch_content=YAML.dump('proxies'=>[@node,@node.merge('name'=>'New Node')])
    id=b.enqueue('refresh','test');b.run_job(id)
    job=b.job_status(id)
    assert_equal 'completed',job['state']
    assert_equal 1,job['result']['changes']['added']
    assert_equal [{'id'=>'main','name'=>'Main'}],job['result']['affected_profiles']
    assert_equal job['result']['changes'],b.caches['test']['meta']['last_refresh']
    assert_empty b.releases;assert_empty b.published
    assert_equal({'draft_status'=>'unpublished'},b.profile_draft_status(b.config['profiles'][0],nil,b.engine))
  end
  def test_scheduled_refresh_publishes_mixed_profile_using_manual_cache
    b = queue_app
    c = b.config
    scheduled = c['sources'][0]
    scheduled['update_mode'] = 'scheduled'
    c['sources'] << scheduled.merge('id'=>'manual', 'name'=>'Manual', 'update_mode'=>'manual')
    c['sources'] << scheduled.merge('id'=>'file', 'name'=>'File', 'url'=>'')
    c['profiles'][0]['sources'] << 'manual'
    c['profiles'] << c['profiles'][0].merge('id'=>'other', 'name'=>'Other', 'final_policy'=>'DIRECT')
    b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
    b.call('import_source', 'source'=>'manual', 'content'=>YAML.dump('proxies'=>[@node.merge('name'=>'Cached')]))
    original = publish_build(b)
    token = b.download_info('main')['token']
    c = b.config
    c['profiles'][0]['auto_publish'] = true
    b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
    state = b.caches['test']
    state['meta'].delete('attempt_at')
    b.atomic(b.source_path('test'), state)
    b.tick
    assert_equal [['refresh','test']], b.jobs.map { |j| j.values_at('kind','value') }
    refresh = b.jobs.first['id']
    b.fetch_content = YAML.dump('proxies'=>[@node.merge('password'=>'updated')])
    b.run_job(refresh)
    jobs = b.job_status(refresh)['result']['auto_publish_jobs']
    assert_equal ['main'], jobs.keys
    b.fetch_hook = proc { flunk 'Auto-publication fetched a subscription' }
    b.run_job(jobs['main'])
    release = b.job_status(jobs['main']).fetch('result').fetch('release')
    refute_equal original['release'], release
    assert_equal({'main'=>release}, b.published)
    assert_equal token, b.download_info('main')['token']
    nodes = YAML.safe_load(File.read(File.join(b.release_path(release), 'mihomo.yaml')))['proxies']
    assert_equal ['Test | Node','Manual | Cached'], nodes.map { |n| n['name'] }
    assert_equal ['updated',@node['password']], nodes.map { |n| n['password'] }
  end

  def test_local_import_auto_publication_checks_warnings_and_validation_before_writing
    b = queue_app
    c = b.config
    c['profiles'][0]['auto_publish'] = true
    c['sources'][0]['url'] = ''
    b.atomic(b.path('config.json'), c)
    original = publish_build(b)
    auto_apply(b)
    import = proc do |node|
      result = b.call('import_source', 'source'=>'test', 'content'=>YAML.dump('proxies'=>[node]))
      job = result.fetch('auto_publish_jobs').fetch('main')
      b.run_job(job)
      b.job_status(job)
    end
    warning = import.call(@node.merge('unsupported-option'=>true))
    assert_match(/confirm all compatibility differences/, warning['error'])
    c = b.config
    c['profiles'][0]['final_policy'] = 'missing'
    b.atomic(b.path('config.json'), c)
    invalid = import.call(@node)
    assert_equal 'failed', invalid['state']
    assert_equal [original['release']], b.releases.map { |r| r['id'] }
    assert_equal original['release'], b.published['main']
    refute b.jobs.any? { |j| j['kind']=='apply' }
    c['profiles'][0].merge!('formats'=>['mihomo'], 'final_policy'=>'DIRECT')
    b.atomic(b.path('config.json'), c)
    published = import.call(@node.merge('port'=>8443)).fetch('result')
    assert_equal published.fetch('release'), b.published['main']
    assert_equal published['release'], b.job_status(published.fetch('job'))['release']
  end

  def test_auto_publish_waits_for_conversion_review
    create_tracked_profile
    b = queue_app
    c = b.config
    c['profiles'].last['auto_publish'] = true
    c['profiles'].first['name'] = 'Changed source template'
    b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
    result = b.put_source('test', YAML.dump('proxies'=>[@node.merge('type'=>'trojan','port'=>8443)]), 'mihomo')
    job = result.fetch('auto_publish_jobs').fetch('compatible')
    b.run_job(job)
    assert_equal 'Saved conversion needs review.', b.job_status(job)['error']
    assert_empty b.releases
  end

  def test_auto_publish_coalesces_imports_and_skips_unchanged_or_unpublished_work
    b = queue_app
    c = b.config
    c['profiles'][0].merge!('formats'=>['mihomo'], 'auto_publish'=>true)
    c['sources'][0]['exclude_filter'] = '^Info'
    b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
    import = proc { |nodes| b.put_source('test', YAML.dump('proxies'=>nodes), 'mihomo') }
    refute import.call([@node]).key?('auto_publish_jobs')
    job = import.call([@node.merge('port'=>8443)]).fetch('auto_publish_jobs')['main']
    assert_equal job, import.call([@node.merge('port'=>8444)]).fetch('auto_publish_jobs')['main']
    b.run_job(job)
    first = b.job_status(job).fetch('result').fetch('release')
    assert_equal first, b.published['main']
    changed = import.call([@node.merge('port'=>8444), @node.merge('name'=>'Info')])
    job = changed.fetch('auto_publish_jobs')['main']
    b.run_job(job)
    assert b.job_status(job)['result']['unchanged']
    assert_equal [first], b.releases.map { |r| r['id'] }
    pending = import.call([@node]).fetch('auto_publish_jobs')['main']
    b.unpublish('main')
    b.run_job(pending)
    assert b.job_status(pending)['result']['skipped']
    assert_empty b.published
    refute b.config['profiles'][0]['auto_publish']
  end

  def test_auto_publish_retries_concurrent_cache_changes_without_stale_artifacts
    adapter = Adapter.new
    b = queue_app(adapter)
    c = b.config
    c['profiles'][0].merge!('formats'=>['mihomo'], 'auto_publish'=>true)
    b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
    import = proc { |port| b.put_source('test', YAML.dump('proxies'=>[@node.merge('port'=>port)]), 'mihomo')['auto_publish_jobs']['main'] }
    pending = import.call(8443)
    successor = nil
    adapter.define_singleton_method(:validate_export) { |_| successor ||= import.call(8444); {} }
    b.run_job(pending)
    assert_equal successor, b.job_status(pending).fetch('result').fetch('retry_job')
    assert_empty b.releases
    b.run_job(successor)
    release = b.job_status(successor).fetch('result').fetch('release')
    assert_equal [release], b.releases.map { |r| r['id'] }
    assert_equal 8444, YAML.safe_load(File.read(File.join(b.release_path(release), 'mihomo.yaml')))['proxies'][0]['port']
  end

  def test_queued_scheduled_refresh_respects_switch_to_manual
    b = queue_app
    c = b.config
    c['sources'][0]['update_mode'] = 'scheduled'
    b.atomic(b.path('config.json'), c)
    job = b.enqueue('refresh', 'test', scheduled:true)
    c['sources'][0]['update_mode'] = 'manual'
    b.atomic(b.path('config.json'), c)
    b.fetch_content = YAML.dump('proxies'=>[@node.merge('port'=>8443)])
    b.fetch_hook = proc { flunk 'Scheduled refresh contacted a manual source' }
    b.run_job(job)
    assert b.job_status(job)['result']['skipped']
    b.fetch_hook = nil
    manual = b.call('refresh', 'source'=>'test').fetch('job')
    b.run_job(manual)
    assert b.job_status(manual)['result']['changes']['changed']
  end
  def test_profile_draft_status_compares_exports_without_unrelated_or_runtime_changes
    published=publish_build(@b)
    assert_equal 'current',@b.status['profiles'][0]['draft_status']
    c=@b.config
    c['settings']['base_url']='https://downloads.invalid'
    c['settings']['openclash_auto_apply']=true
    c['sources'][0]['update_mode']='scheduled'
    c['sources'] << {'id'=>'unused','name'=>'Unused','enabled'=>true,'url'=>'','format'=>'mihomo'}
    @b.atomic(@b.path('config.json'),c)
    unused=@b.put_source('unused',YAML.dump('proxies'=>[@node.merge('name'=>'Unrelated','password'=>'other-password')]),'mihomo')
    assert_empty unused['affected_profiles']
    state=@b.caches['test'];state['meta'].merge!('quota'=>{'total'=>123},'quota_updated_at'=>@b.now,'attempt_at'=>@b.now,'error'=>'Previous fetch failed')
    @b.atomic(@b.source_path('test'),state)
    files=Dir.glob(@b.path('**','*')).select { |file| File.file?(file) }.to_h { |file| [file,Digest::SHA256.file(file).hexdigest] }
    assert_equal 'current',@b.status['profiles'][0]['draft_status']
    assert_equal files,files.keys.to_h { |file| [file,Digest::SHA256.file(file).hexdigest] }
    assert_equal published['release'],@b.published['main']
    @b.put_source('test',YAML.dump('proxies'=>[@node.merge('password'=>'new-password')]),'mihomo')
    assert_equal 'changed',@b.status['profiles'][0]['draft_status']
    assert_equal published['release'],@b.published['main']
  end
  def test_profile_draft_status_detects_profile_and_format_changes_and_invalid_drafts
    publish_build(@b)
    c=@b.config;c['profiles'][0]['formats'].reverse!
    @b.atomic(@b.path('config.json'),c)
    assert_equal 'current',@b.status['profiles'][0]['draft_status']
    c['groups'][0]['name']='Renamed Group';@b.atomic(@b.path('config.json'),c)
    assert_equal 'changed',@b.status['profiles'][0]['draft_status']
    c['groups'][0]['name']='Proxy'
    c['profiles'][0]['formats']=['mihomo'];@b.atomic(@b.path('config.json'),c)
    assert_equal 'changed',@b.status['profiles'][0]['draft_status']
    c['profiles'][0]['formats']=[];@b.atomic(@b.path('config.json'),c)
    assert_equal 'invalid',@b.status['profiles'][0]['draft_status']
    c['profiles'][0]['formats']=['mihomo'];c['profiles'][0]['final_policy']='missing'
    @b.atomic(@b.path('config.json'),c)
    assert_equal 'invalid',@b.status['profiles'][0]['draft_status']
    renderer=Object.new
    def renderer.render(*); {'errors'=>['private-render-error'],'content'=>''}; end
    assert_equal({'draft_status'=>'invalid'},@b.profile_draft_status(c['profiles'][0],{},renderer))
    def renderer.render(*); raise 'https://private.invalid/credential-secret'; end
    assert_equal({'draft_status'=>'invalid'},@b.profile_draft_status(c['profiles'][0],{},renderer))
    assert_equal({'draft_status'=>'unpublished'},@b.profile_draft_status(c['profiles'][0],nil,renderer))
  end
  def test_filtered_information_node_changes_do_not_mark_published_output_stale
    c=@b.config;c['sources'][0]['exclude_filter']='^Info'
    @b.atomic(@b.path('config.json'),c)
    @b.put_source('test',YAML.dump('proxies'=>[@node,@node.merge('name'=>'Info Old')]),'mihomo')
    publish_build(@b)
    result=@b.put_source('test',YAML.dump('proxies'=>[@node.merge('name'=>'Info New','password'=>'new-information-value'),@node]),'mihomo')
    assert result['changes']['changed']
    assert_equal 1,result['changes']['added']
    assert_equal 1,result['changes']['removed']
    assert_equal 'current',@b.status['profiles'][0]['draft_status']
  end
  def test_profile_draft_status_supports_existing_manifests_without_new_metadata
    published=publish_build(@b)
    manifest=@b.release_meta(published['release'])
    refute manifest.key?('draft_status');refute manifest.key?('last_refresh')
    assert_equal 'current',@b.status['profiles'][0]['draft_status']
    manifest.delete('sha256')
    @b.atomic(File.join(@b.release_path(published['release']),'manifest.json'),manifest)
    assert_equal 'current',@b.status['profiles'][0]['draft_status']
    @b.put_source('test',YAML.dump('proxies'=>[@node.merge('port'=>8443)]),'mihomo')
    assert_equal 'changed',@b.status['profiles'][0]['draft_status']
  end
  def test_download_does_not_fetch_and_old_tokens_revoke
    r=@b.build_profile('main');@b.publish({'release'=>r['release'],'accepted_warnings'=>r['warnings'].map { |w| w['code'] }})
    info=@b.download_info('main');d=HybridSubscription::Download.new(@b)
    env={'REQUEST_METHOD'=>'GET','REMOTE_ADDR'=>'127.0.0.1','QUERY_STRING'=>'profile=main&format=mihomo&token='+info['token']}
    status,headers,body=d.response(env);assert_equal 200,status;assert_includes body,'private-password';assert_equal body.bytesize.to_s,headers['Content-Length']
    status,headers,body=d.response(env.merge('REQUEST_METHOD'=>'HEAD'));assert_equal 200,status;assert_empty body
    assert_equal 403,d.response(env.merge('REMOTE_ADDR'=>'203.0.113.1'))[0]
    assert_equal 400,d.response(env.merge('QUERY_STRING'=>'profile=../../root&format=mihomo'))[0]
    assert_equal 400,d.response(env.merge('QUERY_STRING'=>env['QUERY_STRING']+'&profile=main'))[0]
    @b.rotate_token('main');assert_equal 403,d.response(env)[0]
    assert_nil @b.enqueued
  end
  def test_client_update_transport_setup_is_checked_by_validation_and_build
    c=@b.config; c['profiles'][0]['client_update_enabled']=true
    @b.save_config('config'=>JSON.generate(c),'version'=>@b.version)
    assert_includes @b.call('validate','profile'=>'main')['errors'],'Client update URL is not configured or invalid'
    assert_raises(HybridSubscription::Error) { @b.build_profile('main') }
    assert_empty @b.releases
    c=@b.config; c['settings']['base_url']='https://router.example.test';c['settings']['access_mode']='session'
    @b.save_config('config'=>JSON.generate(c),'version'=>@b.version)
    assert_includes @b.call('validate','profile'=>'main')['errors'],'Client updates require token-based download access'
    assert_raises(HybridSubscription::Error) { @b.build_profile('main') }
    assert_empty @b.releases
  end
  def test_client_update_options_follow_publication_and_rollback
    original=publish_build(@b)
    c=@b.config;c['settings']['base_url']='https://router.example.test'
    c['profiles'][0].merge!('client_update_enabled'=>true,'client_update_interval'=>48)
    @b.save_config('config'=>JSON.generate(c),'version'=>@b.version)
    assert_equal 'changed',@b.status['profiles'][0]['draft_status']
    assert_equal({'enabled'=>false,'interval'=>24},@b.download_info('main')['client_update'])
    candidate=@b.build_profile('main')
    assert_equal({'enabled'=>true,'interval'=>48},@b.release_meta(candidate['release'])['client_update'])
    assert_equal({'enabled'=>false,'interval'=>24},@b.download_info('main')['client_update'])
    @b.publish({'release'=>candidate['release'],'accepted_warnings'=>candidate['warnings'].map { |w| w['code'] }})
    assert_equal 'current',@b.status['profiles'][0]['draft_status']
    assert_equal({'enabled'=>true,'interval'=>48},@b.download_info('main')['client_update'])
    @b.publish({'release'=>original['release']},rollback:true)
    assert_equal({'enabled'=>false,'interval'=>24},@b.download_info('main')['client_update'])
    assert_equal 'changed',@b.status['profiles'][0]['draft_status']
  end
  def test_rollback_cannot_restore_unusable_managed_downloads
    c=@b.config;c['settings']['base_url']='https://router.example.test'
    c['profiles'][0]['client_update_enabled']=true
    @b.save_config('config'=>JSON.generate(c),'version'=>@b.version)
    managed=publish_build(@b)
    c=@b.config;c['profiles'][0]['client_update_enabled']=false
    @b.save_config('config'=>JSON.generate(c),'version'=>@b.version)
    current=publish_build(@b)
    ['', 'session'].each do |setting|
      c=@b.config
      c['settings']['base_url']=setting.empty? ? '' : 'https://router.example.test'
      c['settings']['access_mode']=setting.empty? ? 'lan_token' : 'session'
      @b.save_config('config'=>JSON.generate(c),'version'=>@b.version)
      tokens=@b.read(@b.path('tokens.json'))
      assert_raises(HybridSubscription::Error) { @b.publish({'release'=>managed['release']},rollback:true) }
      assert_equal current['release'],@b.published['main']
      assert_equal tokens,@b.read(@b.path('tokens.json'))
    end
  end
  def test_download_detects_tampering
    r=@b.build_profile('main');@b.publish({'release'=>r['release'],'accepted_warnings'=>r['warnings'].map { |w| w['code'] }})
    File.write(File.join(@b.release_path(r['release']),'mihomo.yaml'),'tampered')
    env={'REMOTE_ADDR'=>'127.0.0.1','QUERY_STRING'=>'profile=main&format=mihomo&token='+@b.download_info('main')['token']}
    assert_equal 503,HybridSubscription::Download.new(@b).response(env)[0]
  end
  def test_shadowrocket_build_publish_and_authenticated_download
    @b.put_source('test', YAML.dump('proxies'=>[@node.merge('type'=>'anytls', 'alpn'=>['h2'], 'idle-session-timeout'=>60)]), 'mihomo')
    @c['profiles'][0]['formats'] = ['shadowrocket']
    @b.save_config('config'=>JSON.generate(@c), 'version'=>@b.version)
    build = @b.build_profile('main')
    assert_equal ['shadowrocket'], build['formats']
    assert_raises(HybridSubscription::Error) { @b.publish({'release'=>build['release'], 'accepted_warnings'=>[]}) }
    @b.publish({'release'=>build['release'], 'accepted_warnings'=>build['warnings'].map { |warning| warning['code'] }})
    endpoint = HybridSubscription::Download.new(@b)
    info = @b.download_info('main')
    env = {'REMOTE_ADDR'=>'127.0.0.1', 'QUERY_STRING'=>'profile=main&format=shadowrocket&token='+info['token']}
    status, headers, body = endpoint.response(env)
    assert_equal 200, status
    assert_equal 'application/yaml; charset=utf-8', headers['Content-Type']
    assert_includes headers['Content-Disposition'], 'main-shadowrocket.yaml'
    document = YAML.safe_load(body, permitted_classes: [], permitted_symbols: [], aliases: false)
    assert_equal 'anytls', document['proxies'][0]['type']
    assert_equal 60, document['proxies'][0]['idle-session-timeout']
    assert_equal ['h2'], document['proxies'][0]['alpn']
    refute_empty document['proxy-groups']
    refute_empty document['rules']
    assert_includes body, 'private-password'
    assert_equal @b.release_meta(build['release'])['sha256']['shadowrocket'], Digest::SHA256.hexdigest(body)
    assert_equal 403, endpoint.response(env.merge('QUERY_STRING'=>'profile=main&format=shadowrocket&token=wrong'))[0]
    assert_equal 200, endpoint.response(env.merge('REQUEST_METHOD'=>'HEAD'))[0]
    assert_empty endpoint.response(env.merge('REQUEST_METHOD'=>'HEAD'))[2]
    File.write(File.join(@b.release_path(build['release']), 'shadowrocket.yaml'), 'tampered')
    assert_equal 503, endpoint.response(env)[0]
    assert_nil @b.enqueued
  end

  def test_shadowrocket_rule_set_url_is_validated_on_save
    @c['rule_sets'] = [{'id'=>'remote', 'shadowrocket_url'=>'file:///etc/passwd'}]
    before = @b.version
    assert_raises(HybridSubscription::Error) { @b.save_config('config'=>JSON.generate(@c), 'version'=>before) }
    assert_equal before, @b.version
  end
  def test_manual_update_never_scheduled
    @b.tick;assert_nil @b.enqueued
    c=@b.config;c['sources'][0]['update_mode']='scheduled';c['sources'][0]['interval']=300
    @b.atomic(@b.path('config.json'),c)
    @b.atomic(@b.source_path('test'),{'nodes'=>[@node],'meta'=>{'attempt_at'=>'2020-01-01T00:00:00Z'}})
    @b.tick;assert_equal [['refresh','test']],@b.enqueued
  end
  def test_auto_apply_only_selected_profile
    r=@b.build_profile('main')
    c=@b.config;c['settings']['openclash_auto_apply']=true;c['settings']['openclash_profile']='main';@b.atomic(@b.path('config.json'),c)
    r=@b.build_profile('main');@b.publish({'release'=>r['release'],'accepted_warnings'=>r['warnings'].map { |w| w['code'] }})
    assert_equal [['apply','main']],@b.enqueued
  end
  def test_command_timeout_kills_child
    started=Time.now
    assert_raises(HybridSubscription::Error) { @b.command([RbConfig.ruby,'-e','sleep 30'],seconds:0.1) }
    assert_operator Time.now-started,:<,3
    assert_empty Dir.glob(File.join(@tmp,'run','command-*'))
  end
  def test_preview_redacts_password
    r=@b.call('preview','profile'=>'main','format'=>'mihomo');assert r['ok'];refute_includes r['content'],'private-password'
  end
  def queue_app(adapter=ApplyAdapter.new)
    QueueApp.new(File.join(@tmp,'data'),File.join(@tmp,'run'),adapter:adapter)
  end
  def automatic_app(adapter = Adapter.new, count: 1)
    b = queue_app(adapter)
    c = b.config
    c['sources'] << c['sources'][0].merge('id'=>'spare', 'name'=>'Spare')
    c['profiles'][0].merge!('formats'=>['mihomo'], 'final_policy'=>'DIRECT', 'auto_publish'=>true)
    c['groups'] = []
    (2..count).each { |i| c['profiles'] << c['profiles'][0].merge('id'=>"p#{i}", 'name'=>"Profile #{i}") }
    b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
    change_nodes(b, 'spare', 443)
    publish_build(b)
    b
  end
  def change_nodes(b, source, port)
    b.put_source(source, YAML.dump('proxies'=>[@node.merge('port'=>port)]), 'mihomo')
  end
  def test_failed_dispatch_survives_runtime_loss_and_retries_without_node_changes
    b = automatic_app
    old = b.published
    b.spawn_error = true
    job = change_nodes(b, 'test', 8443).fetch('auto_publish_jobs').fetch('main')
    retry_at = b.job_status(job).fetch('retry_at')
    assert_operator retry_at, :>, Time.now.to_i
    b = QueueApp.new(b.dir, File.join(@tmp, 'fresh-runtime'), adapter: Adapter.new)
    b.tick
    assert_empty b.jobs
    assert_equal old, b.published
    Time.stub(:now, Time.at(retry_at + 1)) do
      same = change_nodes(b, 'test', 8443)
      refute same['changes']['changed']
      retry_job = same.fetch('auto_publish_jobs').fetch('main')
      b.tick
      assert_equal [retry_job], b.jobs.map { |j| j['id'] }
      b.run_job(retry_job)
      refute_equal old, b.published
      assert_empty b.pending_publications
    end
  end
  def test_staged_trigger_requires_a_committed_cache_change
    b = automatic_app
    old = b.published
    write = b.method(:atomic)
    b.stub(:atomic, proc { |file, *args, **kw| raise IOError if file == b.source_path('test'); write.call(file, *args, **kw) }) do
      assert_raises(IOError) { change_nodes(b, 'test', 8443) }
    end
    refute_empty b.pending_publications
    b.tick
    job = b.jobs.first.fetch('id')
    b.run_job(job)
    assert b.job_status(job)['result']['skipped']
    assert_empty b.pending_publications
    assert_equal old, b.published
  end
  def test_only_one_auto_worker_is_dispatched_for_multiple_profiles
    b = automatic_app(count: 4)
    jobs = change_nodes(b, 'test', 8443).fetch('auto_publish_jobs')
    assert_equal 4, jobs.size
    4.times do |i|
      queued = b.all_jobs.select { |j| j['state']=='queued' }
      assert_equal 4-i, queued.size
      assert_equal 1, queued.count { |j| j['pid'] }
      assert_equal 3-i, queued.count { |j| j['deferred'] }
      b.run_job(queued.first.fetch('id'))
    end
    assert b.jobs.all? { |j| j['state']=='completed' }
    assert_empty b.pending_publications
  end
  def test_removing_trigger_before_build_or_during_validation_cancels_publication
    adapter = Adapter.new
    b = automatic_app(adapter)
    old = b.published
    set_source = proc do |id|
      c = b.config
      c['profiles'][0]['sources'] = [id]
      b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
    end
    first = change_nodes(b, 'test', 8443).fetch('auto_publish_jobs').fetch('main')
    set_source.call('spare')
    b.run_job(first)
    assert b.job_status(first)['result']['skipped']
    set_source.call('test')
    second = change_nodes(b, 'test', 8444).fetch('auto_publish_jobs').fetch('main')
    adapter.define_singleton_method(:validate_export) { |_| set_source.call('spare'); {} }
    b.run_job(second)
    assert b.job_status(second)['result']['skipped']
    assert_equal old, b.published
    assert_equal 1, b.releases.size
    assert_empty b.pending_publications
  end
  def test_unrelated_source_and_template_edits_do_not_restart_auto_build
    adapter = Adapter.new
    b = automatic_app(adapter)
    job = change_nodes(b, 'test', 8443).fetch('auto_publish_jobs').fetch('main')
    update_spare = proc { change_nodes(b, 'spare', 9443) }
    adapter.define_singleton_method(:validate_export) do |_|
      update_spare.call
      c = b.config
      c['profiles'] << c['profiles'][0].merge('id'=>'another', 'sources'=>['spare'])
      b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
      {}
    end
    b.run_job(job)
    assert_equal b.job_status(job).fetch('result').fetch('release'), b.published['main']
    assert_equal [job], b.jobs.map { |j| j['id'] }
  end
  def test_manual_request_queues_once_behind_cancelled_scheduled_fetch
    b = automatic_app
    c = b.config
    c['sources'][0]['update_mode'] = 'scheduled'
    b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
    scheduled = b.enqueue('refresh', 'test', scheduled:true)
    manual = nil
    b.fetch_hook = proc do
      c['sources'][0]['update_mode'] = 'manual'
      b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
      manual = b.call('refresh', 'source'=>'test').fetch('job')
      assert_equal manual, b.call('refresh', 'source'=>'test').fetch('job')
    end
    b.fetch_content = YAML.dump('proxies'=>[@node.merge('port'=>8443)])
    b.run_job(scheduled)
    refute_equal scheduled, manual
    assert_equal 'failed', b.job_status(scheduled)['state']
    b.fetch_hook = nil
    b.run_job(manual)
    assert_equal 'completed', b.job_status(manual)['state']
    assert_equal 8443, b.caches['test']['nodes'][0]['port']
  end
  def test_expired_worker_cannot_commit_or_dispatch_apply
    adapter = Adapter.new
    b = automatic_app(adapter)
    auto_apply(b)
    old = b.published
    job = change_nodes(b, 'test', 8443).fetch('auto_publish_jobs').fetch('main')
    adapter.define_singleton_method(:validate_export) do |_|
      b.locked do
        current = b.read(b.job_file(job))
        b.atomic(b.job_file(job), current.merge('deadline'=>Time.now.to_f-1))
      end
      b.job_status(job)
      {}
    end
    b.run_job(job)
    assert_equal 'failed', b.job_status(job)['state']
    assert_equal old, b.published
    assert_equal 1, b.releases.size
    refute b.jobs.any? { |j| j['kind']=='apply' }
    refute_empty b.pending_publications
  end
  def test_low_space_preserves_release_and_resumes_from_cache
    b = automatic_app
    old = b.published
    auto_apply(b)
    job = change_nodes(b, 'test', 8443).fetch('auto_publish_jobs').fetch('main')
    b.stub(:available_bytes, HybridSubscription::AutomaticPublication::FREE_SPACE_RESERVE) { b.run_job(job) }
    failed = b.job_status(job)
    assert_match(/free space/, failed['error'])
    assert_equal old, b.published
    assert_equal 1, b.releases.size
    refute b.jobs.any? { |j| j['kind']=='apply' }
    Time.stub(:now, Time.at(failed.fetch('retry_at')+1)) do
      b.tick
      retry_job = b.jobs.first.fetch('id')
      b.run_job(retry_job)
      assert_equal b.job_status(retry_job).fetch('result').fetch('release'), b.published['main']
      refute_equal old, b.published
    end
  end
  def test_low_space_can_retire_only_superseded_published_releases_before_build
    b = automatic_app
    oldest = b.published.fetch('main')
    publish_build(b)
    previous = publish_build(b).fetch('release')
    draft = b.build_profile('main').fetch('release')
    c = b.config
    c['profiles'].first['release_keep'] = 1
    b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
    job = change_nodes(b, 'test', 8443).fetch('auto_publish_jobs').fetch('main')
    space = proc { File.directory?(b.release_path(oldest)) ? 0 : 64 * 1024 * 1024 }
    b.stub(:available_bytes, space) { b.run_job(job) }
    current = b.job_status(job).fetch('result').fetch('release')
    assert_equal [previous, current, draft].sort, b.releases.map { |r| r['id'] }.sort
    refute b.publication_history.key?(oldest)
    assert b.publish({'release'=>previous}, rollback: true)
    refute b.call('rollback', 'release'=>draft)['ok']
  end

  def test_expiry_during_metadata_writes_preserves_publication_and_history
    b = automatic_app
    auto_apply(b)
    before = b.published
    history = b.read(b.path('publication-history.json'))
    job = change_nodes(b, 'test', 8443).fetch('auto_publish_jobs').fetch('main')
    write = b.method(:atomic)
    slow_write = proc do |file, data, **kwargs, &guard|
      write.call(file, data, **kwargs, &guard)
      if file == b.path('publication-history.json') && data.size > history.size
        record = b.read(b.job_file(job))
        write.call(b.job_file(job), record.merge('deadline'=>Time.now.to_f-1))
      end
    end
    b.stub(:atomic, slow_write) { b.run_job(job) }
    assert_equal 'failed', b.job_status(job)['state']
    assert_equal before, b.published
    assert_equal history, b.read(b.path('publication-history.json'))
    assert_equal before.values, b.releases.map { |r| r['id'] }
    refute b.jobs.any? { |j| j['kind']=='apply' }
  end
  def test_auto_publish_repairs_damaged_or_missing_downloads
    b = automatic_app
    info = b.download_info('main')
    env = {'REMOTE_ADDR'=>'127.0.0.1', 'QUERY_STRING'=>'profile=main&format=mihomo&token='+info['token']}
    download = HybridSubscription::Download.new(b)
    expected = download.response(env).last
    c = b.config
    c['sources'][0]['exclude_filter'] = '^Info'
    b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
    %w[damaged missing].each do |damage|
      old = b.published['main']
      artifact = File.join(b.release_path(old), 'mihomo.yaml')
      damage == 'damaged' ? File.write(artifact, '') : File.unlink(artifact)
      result = b.put_source('test', YAML.dump('proxies'=>[@node, @node.merge('name'=>"Info #{damage}")]), 'mihomo')
      job = result.fetch('auto_publish_jobs').fetch('main')
      b.run_job(job)
      refute_equal old, b.published['main']
      assert_equal expected, download.response(env).last
    end
  end
  def auto_apply(b)
    c=b.config;c['settings']['openclash_auto_apply']=true;c['settings']['openclash_profile']='main'
    b.atomic(b.path('config.json'),c)
  end
  def publish_build(b)
    built=b.build_profile('main')
    b.publish({'release'=>built['release'],'accepted_warnings'=>built['warnings'].map { |w| w['code'] }})
  end
  def test_overlapping_publications_have_pinned_serial_apply_jobs
    adapter=ApplyAdapter.new;b=queue_app(adapter);auto_apply(b)
    entered=Queue.new;proceed=Queue.new
    adapter.before_apply=proc { if adapter.applied.length==1;entered << true;proceed.pop;end }
    first=publish_build(b)
    first_thread=Thread.new { b.run_job(first['job']) }
    Timeout.timeout(3) { entered.pop }
    @node['password']='second-release';b.put_source('test',YAML.dump('proxies'=>[@node]),'mihomo')
    second=publish_build(b)
    refute_equal first['job'],second['job']
    assert_equal first['release'],b.job_status(first['job'])['release']
    assert_equal second['release'],b.job_status(second['job'])['release']
    second_thread=Thread.new { b.run_job(second['job']) }
    sleep 0.03
    assert_equal 'queued',b.job_status(second['job'])['state']
    draft=b.config;draft['sources'][0]['takeover']=true;b.atomic(b.path('config.json'),draft)
    proceed << true
    Timeout.timeout(4) { first_thread.join;second_thread.join }
    assert_equal [first['release'],second['release']],adapter.applied.map(&:first)
    refute adapter.applied.last[1]['sources'][0]['takeover']
    assert_equal 'completed',b.job_status(second['job'])['state']
  ensure
    proceed << true if proceed
    [first_thread,second_thread].compact.each { |t| t.kill if t.alive? }
  end
  def test_simultaneous_enqueues_deduplicate_under_state_lock
    b=queue_app
    ids=8.times.map { Thread.new { b.enqueue('refresh','test') } }.map(&:value)
    assert_equal 1,ids.uniq.length
    assert_equal 1,b.all_jobs.length
  end
  def test_stale_url_fetch_does_not_replace_cache_or_record_error
    b=queue_app;before=b.caches['test'];b.fetch_content=YAML.dump('proxies'=>[@node.merge('password'=>'old-url-result')])
    b.fetch_hook=proc { c=b.config;c['sources'][0]['url']='https://new.invalid/sub';b.atomic(b.path('config.json'),c) }
    assert_raises(HybridSubscription::Error) { b.refresh_source('test') }
    assert_equal before,b.caches['test']
  end
  def test_download_alternates_proxy_and_direct_and_stops_on_valid_content
    b = queue_app
    config = b.config
    config['sources'][0]['max_attempts'] = 5
    b.save_config('config'=>JSON.generate(config), 'version'=>b.version)
    b.fetch_content = '<html>Unavailable</html>'
    b.fetch_hook = proc do
      b.fetch_error = b.fetch_attempts.size == 2 ? HybridSubscription::Error.new('Command failed (curl)') : nil
      b.fetch_content = YAML.dump('proxies'=>[@node]) if b.fetch_attempts.size == 4
    end
    assert_equal 1, b.refresh_source('test')['nodes']
    routes = b.fetch_attempts.map do |argv, options|
      [argv.include?('--proxy') && argv[argv.index('--proxy') + 1], argv[argv.index('--noproxy') + 1], options[:gid]]
    end
    assert_equal [['http://127.0.0.1:7890', '', nil], [false, '*', 65534]] * 2, routes
  end
  def test_refresh_report_joins_fallback_publication_and_openclash_application
    adapter = ApplyAdapter.new
    b = queue_app(adapter)
    c = b.config
    c['profiles'][0].merge!('formats'=>['mihomo'], 'auto_publish'=>true)
    c['sources'][0]['max_attempts'] = 2
    c['settings'].merge!('openclash_auto_apply'=>true, 'openclash_profile'=>'main')
    b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
    b.fetch_content = YAML.dump('proxies'=>[@node.merge('port'=>8443)])
    b.fetch_hook = proc do
      first = b.fetch_attempts.size == 1
      b.fetch_headers = first ? "HTTP/2 502\r\n" : ''
      b.fetch_error = first ? HybridSubscription::Error.new('Command failed (curl)') : nil
    end
    update = b.refresh_source('test')
    report = proc { b.status['sources'].first.fetch('last_update') }
    assert_equal [['proxy','failed',502],['direct','success',200]], report.call['attempts'].map { |a| a.values_at('route','outcome','status') }
    assert_equal 'queued', report.call.dig('profiles','main','state')
    job = update.fetch('auto_publish_jobs').fetch('main')
    b.run_job(job)
    release = b.job_status(job).fetch('result')
    assert_equal ['published',release['release'],'queued'], report.call.dig('profiles','main').values_at('state','release','apply')
    b.run_job(release.fetch('job'))
    assert_equal 'applied', report.call.dig('profiles','main','apply')
    b = QueueApp.new(b.dir, File.join(@tmp,'new-run'), adapter: adapter)
    assert_equal 'applied', report.call.dig('profiles','main','apply')
    refute_includes JSON.generate(report.call), @node.fetch('server')
  end

  def test_node_drop_requires_exact_current_candidate_and_publishes_without_refetch
    b = queue_app
    c = b.config
    c['profiles'][0].merge!('formats'=>['mihomo'], 'auto_publish'=>true)
    c['sources'][0]['drop_percent'] = 75
    b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
    larger = 8.times.map { |i| @node.merge('name'=>"node #{i}") }
    import = proc { |nodes| b.put_source('test', YAML.dump('proxies'=>nodes), 'mihomo') }
    initial = import.call(larger)
    b.run_job(initial.fetch('auto_publish_jobs').fetch('main'))
    release = b.published['main']
    first = import.call(larger.take(2)).fetch('pending_drop')
    second = import.call(larger.take(1)).fetch('pending_drop')
    assert_equal [8,1], second.values_at('before_nodes','after_nodes')
    assert_equal 8, b.caches['test']['nodes'].length
    assert_equal release, b.published['main']
    assert_empty b.pending_publications
    rpc = proc { |token| b.call('confirm_drop', 'source'=>'test', 'token'=>token) }
    refute rpc.call(first['token'])['ok']
    assert_equal second, b.status['sources'][0]['pending_drop']
    refute_includes JSON.generate(b.status), @node.fetch('server')
    accepted = rpc.call(second['token'])
    assert accepted['ok'], accepted.inspect
    b.run_job(accepted.fetch('auto_publish_jobs').fetch('main'))
    refute_equal release, b.published['main']
    assert_equal 1, b.caches['test']['nodes'].length
    refute rpc.call(second['token'])['ok']
    assert_nil b.fetch_attempts
    assert_nil b.status['sources'][0]['pending_drop']
  end

  def test_held_drop_cannot_be_approved_after_source_edit_or_new_healthy_update
    b = queue_app
    c = b.config
    c['sources'][0]['drop_percent'] = 50
    b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
    import = proc { |nodes| b.put_source('test', YAML.dump('proxies'=>nodes), 'mihomo') }
    two = [@node,@node.merge('name'=>'extra')]
    import.call(two)
    candidate = import.call(two.take(1)).fetch('pending_drop')
    import.call(two)
    refute b.call('confirm_drop', 'source'=>'test','token'=>candidate['token'])['ok']
    candidate = import.call(two.take(1)).fetch('pending_drop')
    c['sources'][0]['url'] = 'https://new.invalid/sub'
    b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
    refute b.call('confirm_drop', 'source'=>'test','token'=>candidate['token'])['ok']
    assert_nil b.status['sources'].first['pending_drop']
  end

  def test_warning_review_waits_across_reboot_until_input_change_or_explicit_publish
    b = queue_app
    c = b.config
    c['profiles'][0]['auto_publish'] = true
    b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
    import = proc { |port| b.put_source('test', YAML.dump('proxies'=>[@node.merge('port'=>port)]), 'mihomo') }
    job = import.call(8443).fetch('auto_publish_jobs').fetch('main')
    b.run_job(job)
    assert_equal 'warnings', b.status['profiles'][0].dig('publication_review','kind')
    refute b.job_status(job)['retry_at']
    b = QueueApp.new(b.dir, File.join(@tmp,'new-run'), adapter: Adapter.new)
    b.tick
    assert_empty b.jobs
    refute import.call(8443).key?('auto_publish_jobs')
    # Saving an unrelated source setting keeps the confirmation outstanding.
    c = b.config
    c['sources'][0]['interval'] += 300
    b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
    b.tick
    assert_empty b.jobs
    next_job = import.call(8444).fetch('auto_publish_jobs').fetch('main')
    b.run_job(next_job)
    assert_equal 'review', b.status['sources'][0].dig('last_update','profiles','main','state')
    release = publish_build(b)
    assert_equal release['release'], b.status['sources'][0].dig('last_update','profiles','main','release')
    assert_empty b.pending_publications
  end

  def test_obsolete_download_identity_cannot_create_a_drop_candidate
    b = queue_app
    c = b.config
    c['sources'].first['drop_percent'] = 50
    b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
    many = [@node, @node.merge('name'=>'Second')]
    b.put_source('test', YAML.dump('proxies'=>many), 'mihomo')
    b.fetch_content = YAML.dump('proxies'=>[@node])
    b.fetch_hook = proc do
      c['sources'].first['user_agent'] = 'updated-client'
      b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
    end
    assert_raises(HybridSubscription::Error) { b.refresh_source('test') }
    assert_nil b.status['sources'].first['pending_drop']
    assert_equal many, b.caches['test']['nodes']
  end

  def test_committed_receipt_survives_superseded_worker_and_retry_of_apply
    b = automatic_app(ApplyAdapter.new)
    auto_apply(b)
    worker = change_nodes(b, 'test', 8443).fetch('auto_publish_jobs')['main']
    b.spawn_error = true
    release = publish_build(b)
    receipt = proc { b.read(b.path('update-reports.json')).dig('test','profiles','main') }
    assert_equal 'failed', receipt.call['apply']
    b.spawn_error = false
    b.tick
    b.run_job(release.fetch('job'))
    b.run_job(worker)
    assert_equal ['published', release['release'], 'applied', nil], receipt.call.values_at('state','release','apply','error')
  end

  def test_coalesced_receipts_cancel_only_removed_source_and_clear_on_unpublish
    b = automatic_app
    c = b.config
    c['profiles'].first['sources'] << 'spare'
    b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
    worker = change_nodes(b, 'test', 8443).fetch('auto_publish_jobs')['main']
    assert_equal worker, change_nodes(b, 'spare', 8080).fetch('auto_publish_jobs')['main']
    c['profiles'].first['sources'].delete('test')
    b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
    receipt = proc { |source| b.read(b.path('update-reports.json')).dig(source,'profiles','main','state') }
    b.run_job(worker)
    assert_equal 'skipped', receipt.call('test')
    assert_equal 'published', receipt.call('spare')
    change_nodes(b, 'spare', 8000)
    b.unpublish('main')
    assert_equal 'skipped', receipt.call('spare')
  end

  def test_native_validation_error_waits_but_helper_failure_retries
    adapter = Adapter.new
    b = queue_app(adapter)
    c = b.config
    c['profiles'].first.merge!('formats'=>['mihomo'], 'auto_publish'=>true)
    b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
    native_error = HybridSubscription::OpenClash::ValidationError.new('This export requires the installed Mihomo Smart core.')
    adapter.define_singleton_method(:validate_export) { |_| raise native_error }
    first = change_nodes(b, 'test', 8443).fetch('auto_publish_jobs')['main']
    b.run_job(first)
    assert_equal 'validation', b.pending_publications.dig('main','review','kind')
    refute b.job_status(first)['retry_at']
    native_error = HybridSubscription::OpenClash::Error.new('Operation timed out')
    next_job = change_nodes(b, 'test', 8444).fetch('auto_publish_jobs')['main']
    b.run_job(next_job)
    assert b.job_status(next_job)['retry_at']
    assert_nil b.pending_publications.dig('main','review')
  end

  def test_download_limit_applies_to_legacy_sources_and_single_request_sources
    b = queue_app
    config = b.config
    b.fetch_content = 'invalid'
    [nil, 1].each do |limit|
      src = config['sources'].first
      limit ? src['max_attempts'] = limit : src.delete('max_attempts')
      b.atomic(b.path('config.json'), config)
      before = Array(b.fetch_attempts).size
      assert_raises(HybridSubscription::Error) { b.refresh_source('test') }
      assert_equal limit || 1, b.fetch_attempts.size - before
      assert_equal [@node], b.caches['test']['nodes']
    end
    [0, 7, 1.5, 'bad'].each do |invalid|
      config['sources'].first['max_attempts'] = invalid
      assert_raises(HybridSubscription::Error) { b.save_config('config'=>JSON.generate(config), 'version'=>b.version) }
    end
  end
  def test_redirects_consume_attempts_and_partial_responses_cannot_publish
    b = queue_app
    before = b.caches['test']['nodes']
    b.fetch_content = YAML.dump('proxies'=>[@node.merge('name'=>'Incomplete')])
    b.fetch_hook = proc do
      b.fetch_info = b.fetch_attempts.length == 1 ? "302\nhttps://mirror.invalid/sub" : "206\n"
    end
    error = assert_raises(HybridSubscription::Error) { b.refresh_source('test') }
    assert_match(/complete HTTP 200/, error.message)
    assert_equal 2, b.fetch_attempts.size
    first, second = b.fetch_attempts
    assert_includes second.last[:input], 'https://mirror.invalid/sub'
    refute_includes first.first, '--location'
    assert_includes first.first, '--globoff'
    assert_equal before, b.caches['test']['nodes']
    assert_empty b.releases
  end
  def test_private_download_config_reaches_child_only_through_stdin
    child = 'abort unless STDIN.stat.pipe? && Dir.glob(File.join(ARGV.first, "command-*")).empty?; STDOUT.write(STDIN.read)'
    input = "proxy-user = \"example:fixture\"\n"
    assert_equal input, @b.command([RbConfig.ruby, '-e', child, File.join(@tmp, 'run')], input: input)
  end
  def test_scheduled_download_cannot_start_without_recording_its_attempt
    b = queue_app
    c = b.config
    c['sources'].first['update_mode'] = 'scheduled'
    b.save_config('config'=>JSON.generate(c), 'version'=>b.version)
    b.fetch_content = 'invalid'
    b.define_singleton_method(:atomic) do |file, *values, **options, &block|
      raise Errno::ENOSPC if file == source_path('test')
      super(file, *values, **options, &block)
    end
    assert_raises(Errno::ENOSPC) { b.refresh_source('test', scheduled: true) }
    assert_nil b.fetch_attempts
  end
  def test_malformed_surge_response_falls_back_to_valid_subscription
    b = queue_app
    b.fetch_content = "[Proxy]\nBad = ss, example.invalid\n"
    b.fetch_hook = proc { b.fetch_content = YAML.dump('proxies'=>[@node]) if b.fetch_attempts.size == 2 }
    assert_equal 1, b.refresh_source('test')['nodes']
    assert_equal 2, b.fetch_attempts.size
  end
  def test_subscription_http_failure_reports_final_status_without_exposing_response_or_changing_nodes
    b=queue_app
    b.fetch_content='private-response-body-with-token'
    b.fetch_error=HybridSubscription::Error.new('Command failed (curl)')
    [
      ["HTTP/2 404\r\nX-Private: private-header-token\r\n\r\n",404],
      ["HTTP/1.1 200 Connection established\r\n\r\nHTTP/1.1 302 Found\r\nLocation: https://invalid.example/private-redirect-token\r\n\r\nHTTP/2 400 Bad Request\r\n\r\n",400],
      ["HTTP/1.1 503 Unavailable\r\nX-Padding: #{'x'*70000}\r\n\r\nHTTP/2 404\r\n\r\n",404]
    ].each do |headers,status|
      before=b.caches['test']
      b.fetch_headers=headers
      error=assert_raises(HybridSubscription::Error) { b.refresh_source('test') }
      assert_equal "Subscription request failed (HTTP #{status}); cached nodes were kept",error.message
      after=b.caches['test']
      assert_equal before['nodes'],after['nodes']
      %w[generation cached_at sha256].each { |key| assert_equal before['meta'][key],after['meta'][key] }
      assert_equal error.message,after['meta']['error']
      refute_match(/private|https?:\/\//,after['meta']['error'])
      assert_empty Dir.glob(File.join(@tmp,'run','fetch-*'))
    end
    b.fetch_headers="HTTP/1.1 404 Not Found\r\n\r\nHTTP/2 200\r\n\r\n"
    error=assert_raises(HybridSubscription::Error) { b.refresh_source('test') }
    assert_equal 'Command failed (curl)',error.message
    b.fetch_headers="HTTP/2 400\r\n\r\n"
    b.fetch_error=HybridSubscription::Error.new('Operation timed out; existing cache and published releases remain unchanged')
    error=assert_raises(HybridSubscription::Error) { b.refresh_source('test') }
    assert_equal b.fetch_error.message,error.message
  end
  def test_subscription_http_failure_does_not_overwrite_a_concurrent_import
    b=queue_app
    b.fetch_content='private-response-body'
    b.fetch_headers="HTTP/2 404\r\n\r\n"
    b.fetch_error=HybridSubscription::Error.new('Command failed (curl)')
    imported=nil
    b.fetch_hook=proc { b.put_source('test',YAML.dump('proxies'=>[@node.merge('name'=>'Imported')]),'mihomo');imported=b.caches['test'] }
    error=assert_raises(HybridSubscription::Error) { b.refresh_source('test') }
    assert_match(/HTTP 404/,error.message)
    assert_equal 1, b.fetch_attempts.length
    assert_equal imported,b.caches['test']
    assert_nil b.caches['test']['meta']['error']
  end
  def test_manual_import_wins_over_inflight_refresh_even_with_same_nodes
    b=queue_app;b.fetch_content=YAML.dump('proxies'=>[@node.merge('password'=>'stale-download')])
    imported=nil
    b.fetch_hook=proc { b.put_source('test',YAML.dump('proxies'=>[@node]),'mihomo');imported=b.caches['test'] }
    assert_raises(HybridSubscription::Error) { b.refresh_source('test') }
    assert_equal imported,b.caches['test']
    assert_nil b.caches['test']['meta']['error']
  end
  def test_spawn_failure_is_failed_job_after_successful_publication
    b=queue_app;auto_apply(b);b.spawn_error=true
    result=publish_build(b)
    assert_equal result['release'],b.published['main']
    assert_equal 'failed',b.job_status(result['job'])['state']
    assert_match(/Failed to start/,b.job_status(result['job'])['error'])
  end
  def test_stale_dead_and_expired_jobs_stop_blocking_updates
    b=queue_app
    old=b.enqueue('refresh','test');j=b.read(b.job_file(old));j['pid']=nil;j['queued_at']=Time.now.to_f-10;b.atomic(b.job_file(old),j)
    fresh=b.enqueue('refresh','test')
    refute_equal old,fresh
    assert_equal 'failed',b.job_status(old)['state']
    j=b.read(b.job_file(fresh));j['state']='running';j['deadline']=Time.now.to_f-1;b.atomic(b.job_file(fresh),j)
    assert_equal 'failed',b.job_status(fresh)['state']
    assert b.process_alive?(Process.pid)
    new_id='j'+'f'*24
    b.atomic(b.job_file(new_id),{'id'=>new_id,'kind'=>'build','value'=>'main','state'=>'queued','created_at'=>b.now,'queued_at'=>Time.now.to_f,'deadline'=>Time.now.to_f+1800,'order'=>99})
    assert_equal 'queued',b.job_status(new_id)['state']
  end
  def test_unpublish_revokes_downloads_before_deleting_profile
    r=publish_build(@b);info=@b.download_info('main')
    c=@b.config;c['profiles']=[]
    assert_raises(HybridSubscription::Error) { @b.save_config('config'=>JSON.generate(c),'version'=>@b.version) }
    @b.unpublish('main')
    env={'REMOTE_ADDR'=>'127.0.0.1','QUERY_STRING'=>'profile=main&format=mihomo&token='+info['token']}
    assert_equal 403,HybridSubscription::Download.new(@b).response(env)[0]
    @b.save_config('config'=>JSON.generate(c),'version'=>@b.version)
    assert_empty @b.config['profiles']
    assert File.file?(File.join(@b.release_path(r['release']),'manifest.json'))
  end
end
