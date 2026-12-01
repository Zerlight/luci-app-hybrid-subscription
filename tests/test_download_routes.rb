# frozen_string_literal: true

require 'minitest/autorun'
require 'stringio'
require 'tmpdir'
require_relative '../root/usr/share/hybrid-subscription/openclash'

class DownloadRoutesTest < Minitest::Test
  Error = HybridSubscription::OpenClash::Error
  URL = 'https://source.example.test/private?token=fixture'

  def setup
    @root = Dir.mktmpdir
    @calls = []
    @pids = '42'
    @adapter = HybridSubscription::OpenClash.new(@root, command_runner: lambda do |argv, timeout|
      @calls << [argv, timeout]
      assert_equal ['/bin/busybox', 'pidof', 'clash', 'clash_meta', 'mihomo'], argv
      [@pids, !@pids.empty?]
    end)
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def write(path, content)
    file = File.join(@root, path)
    FileUtils.mkdir_p(File.dirname(file))
    File.binwrite(file, content)
  end

  def running(config)
    write('etc/init.d/openclash', '')
    write('proc/42/cmdline', ["/etc/openclash/clash", "-d", "/etc/openclash", "-f", "/etc/openclash/Active Profile.yaml", ""].join("\0"))
    write('etc/openclash/Active Profile.yaml', YAML.dump(config))
    @adapter.download_routes
  end

  def test_uses_runtime_listener_and_sends_escaped_credentials_only_on_proxy_hop
    write('etc/openclash/config/Active Profile.yaml', YAML.dump('port' => 1234))
    routes = running('port' => 7890, 'mixed-port' => 7893, 'authentication' => ['reader:a"b\\c'])
    assert routes.proxy?
    argv, input, gid = routes.for_url(URL, direct: false)
    assert_equal ['--proxy', 'http://127.0.0.1:7890', '--noproxy', ''], argv
    assert_equal %q(proxy-user = "reader:a\"b\\\\c") + "\n", input
    assert_nil gid
    assert_equal [['--noproxy', '*'], '', 65_534], routes.for_url('https://192.0.2.5/', direct: true)
  end

  def test_mixed_listener_and_loopback_auth_exemption
    routes = running('port' => 0, 'mixed-port' => 7893, 'allow-lan' => true, 'bind-address' => '[::]',
                     'authentication' => ['reader:pw'], 'skip-auth-prefixes' => ['::1/128'])
    assert_equal [['--proxy', 'http://[::1]:7893', '--noproxy', ''], '', nil], routes.for_url(URL, direct: false)
  end

  def test_rejects_nonlocal_listener_and_invalid_credentials
    [{ 'port' => 70000, 'socks-port' => 7891 },
     { 'port' => 7890, 'allow-lan' => true, 'bind-address' => '192.0.2.10' },
     { 'port' => 7890, 'authentication' => ["reader:pw\nurl = other"] }].each do |config|
      routes = running(config)
      refute routes.proxy?
      assert_raises(Error) { routes.for_url(URL, direct: false) }
    end
  end

  def test_stopped_core_skips_stale_listener_and_needs_no_core_file_or_start
    running('port' => 7890)
    @pids = ''
    File.unlink(File.join(@root, 'proc/42/cmdline'))
    routes = @adapter.download_routes
    refute routes.proxy?
    assert_equal [['--noproxy', '*'], '', 65_534], routes.for_url('http://[2001:db8::1]/', direct: true)
    assert_equal 3, @calls.last.last
  end

  def test_direct_on_host_without_openclash_uses_system_addresses_and_no_gid
    routes = ENV.stub(:[], nil) { @adapter.download_routes }
    refute routes.proxy?
    Addrinfo.stub(:getaddrinfo, [Addrinfo.ip('198.18.20.1'), Addrinfo.ip('192.0.2.12')]) do
      assert_equal [['--noproxy', '*'], "resolve = \"source.example.test:443:192.0.2.12\"\n", nil], routes.for_url(URL, direct: true)
    end
    assert_empty @calls
  end

  def test_standalone_proxy_environment_is_left_to_curl
    env = { 'HTTPS_PROXY' => 'http://reader:pw@proxy.example.test:3128', 'NO_PROXY' => '.internal' }
    routes = ENV.stub(:[], env.method(:[])) { @adapter.download_routes }
    assert routes.proxy?
    assert_equal [[], '', nil], routes.for_url(URL, direct: false)
    assert_equal [['--noproxy', '*'], '', nil], routes.for_url('http://192.0.2.1', direct: true)
  end

  def test_process_discovery_handles_core_variants_and_disappearing_pids
    running('port' => 7890)
    @pids = '38 39 40 41'
    write('proc/38/cmdline', "/etc/openclash/clash\0-v\0")
    write('proc/39/cmdline', "/etc/openclash/core/clash_meta\0-t\0-f\0/tmp/check.yaml\0")
    write('proc/41/cmdline', "/opt/mihomo\0-f\0/etc/openclash/unrelated.yaml\0")
    refute @adapter.download_routes.proxy?
    @pids += ' 43 44'
    write('proc/43/cmdline', "/etc/openclash/core/mihomo\0-f\0/opt/work/profile.yaml\0")
    write('proc/44/cmdline', "/etc/openclash/clash\0-f=/etc/openclash/Active Profile.yaml\0--f=/tmp/other.yaml\0")
    refute @adapter.download_routes.proxy?
    @pids += ' 42'
    write('proc/42/cmdline', "/tmp/etc/openclash/core/clash_meta\0-f=/etc/openclash/Active Profile.yaml\0")
    assert @adapter.download_routes.proxy?
  end

  def test_wan_dns_is_exempt_even_without_a_listener_and_pins_each_hop
    routes = running('dns' => { 'fake-ip-range' => '10.12.0.1/16', 'fake-ip-range6' => 'fd00:17::1/64' })
    write('tmp/resolv.conf.d/resolv.conf.auto', "nameserver invalid\nnameserver 192.0.2.53\nnameserver 192.0.2.54\n")
    refute routes.proxy?
    lookup = lambda do |args, &read|
      assert_equal ['/bin/busybox', 'nslookup'], args.first(2)
      assert_equal({ gid: 65_534, err: File::NULL }, args.last)
      type, host, server = args[2, 3]
      assert_includes %w[-type=A -type=AAAA], type
      addresses = %w[198.19.1.1 2001:2::3 ::ffff:10.12.1.10 fd00:17::5 192.0.2.0/24]
      if server == '192.0.2.54'
        addresses << (host == 'cdn.example.test' ? '192.0.2.81' : '192.0.2.80') if type == '-type=A'
        addresses << '2001:db8::80' if type == '-type=AAAA' && host == 'source.example.test'
      end
      records = addresses.map { |ip| "Name:\t#{host}\nAddress: #{ip}\n" }.join
      read.call(StringIO.new("Server:\t#{server}\nAddress:\t#{server}\n\n" + records))
    end
    IO.stub(:popen, lookup) do
      assert_equal [['--noproxy', '*'], "resolve = \"source.example.test:443:192.0.2.80,[2001:db8::80]\"\n", 65_534],
                   routes.for_url(URL, direct: true)
      assert_equal [['--noproxy', '*'], "resolve = \"cdn.example.test:8443:192.0.2.81\"\n", 65_534],
                   routes.for_url('https://cdn.example.test:8443/next?token=fixture', direct: true)
    end
  end

  def test_all_fake_or_missing_answers_fail_without_an_unpinned_curl_route
    routes = running('dns' => { 'fake-ip-range' => '10.20.0.0/16' })
    write('tmp/resolv.conf.auto', "nameserver 192.0.2.53\n")
    output = "Server: 192.0.2.53\nAddress: 192.0.2.53\n\nName: source.example.test\nAddress: 10.20.0.1\n"
    IO.stub(:popen, ->(_, &block) { block.call(StringIO.new(output)) }) do
      Addrinfo.stub(:getaddrinfo, [Addrinfo.ip('::ffff:198.18.1.2')]) do
        assert_equal 'Direct DNS returned no usable real address.', assert_raises(Error) { routes.for_url(URL, direct: true) }.message
      end
    end
    %w[198.18.1.1 10.20.0.5 [::ffff:10.20.0.1] 0xc6120001 198.18.1.1. %31%39%38.18.1.1].each do |host|
      assert_raises(Error) { routes.for_url("http://#{host}/", direct: true) }
    end
  end

  def test_stalled_aaaa_lookup_is_killed_and_reaped_while_ipv4_remains_usable
    routes = running({})
    write('tmp/resolv.conf.auto', "nameserver 192.0.2.53\n")
    popen = IO.method(:popen)
    pid = nil
    status = nil
    lookup = lambda do |argv, &read|
      if argv.include?('-type=A')
        read.call(StringIO.new("Name: source.example.test\nAddress: 192.0.2.90\n"))
      else
        output = popen.call([RbConfig.ruby, '-e', 'sleep 30']) do |pipe|
          pid = pipe.pid
          read.call(pipe)
        end
        status = $?
        output
      end
    end
    IO.stub(:popen, lookup) do
      assert_equal "resolve = \"source.example.test:443:192.0.2.90\"\n", routes.for_url(URL, direct: true)[1]
    end
    assert_equal Signal.list.fetch('KILL'), status.termsig
    assert_raises(Errno::ECHILD) { Process.waitpid(pid, Process::WNOHANG) }
  end
end
