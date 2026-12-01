# frozen_string_literal: true

require 'ipaddr'
require 'socket'
require 'timeout'
require 'uri'

module HybridSubscription
  class DownloadRoutes
    BYPASS_GID = 65_534
    NO_ADDRESS = 'Direct DNS returned no usable real address.'

    def initialize(runtime = {}, openwrt_root: nil)
      @root = openwrt_root
      @gid = BYPASS_GID if @root
      ranges = %w[fake-ip-range fake-ip-range6].filter_map { |key| runtime.dig('dns', key) }
      @fake_ranges = (%w[198.18.0.0/15 2001:2::/48] + ranges.reject { |v| v == '' }).map { |v| IPAddr.new(v) }
      @env_proxy = !@root && %w[http_proxy https_proxy HTTPS_PROXY all_proxy ALL_PROXY].any? { |key| !ENV[key].to_s.empty? }

      port = runtime.values_at('port', 'mixed-port').find { |p| p.to_s.match?(/\A\d{1,5}\z/) && p.to_i.between?(1, 65_535) }
      return unless port
      bind = runtime['allow-lan'] == true ? runtime.fetch('bind-address', '*') : '127.0.0.1'
      bind = '127.0.0.1' if ['*', '', '0.0.0.0'].include?(bind)
      bind = '::1' if ['[::]', '::'].include?(bind)
      ip = address(bind)
      return unless ip && ip.loopback?

      users = Array(runtime['authentication'])
      source = ip.ipv4? ? '127.0.0.1' : '::1'
      unless users.empty? || Array(runtime['skip-auth-prefixes']).any? { |p| IPAddr.new(p).include?(source) }
        @user = users.find { |u| u.is_a?(String) && u.include?(':') && !u.match?(/[[:cntrl:]]/) }
        return unless @user
      end
      @proxy = "http://#{ip.ipv6? ? "[#{ip}]" : ip}:#{port.to_i}"
    rescue ArgumentError, TypeError
      raise OpenClash::Error, 'Invalid OpenClash download configuration.'
    end

    def proxy?
      !!(@proxy || @env_proxy)
    end

    # One hop. The caller combines private config with its URL on curl's stdin.
    # OpenClash's listener follows Mihomo policy. Standalone curl honors its proxy environment.
    def for_url(url, direct:)
      unless direct
        return [[], '', nil] if @env_proxy
        raise OpenClash::Error, 'No local OpenClash download listener is available.' unless proxy?
        escaped = @user&.gsub(/[\\"]/) { |c| "\\#{c}" }
        auth = escaped ? "proxy-user = \"#{escaped}\"\n" : ''
        return [['--proxy', @proxy, '--noproxy', ''], auth, nil]
      end

      uri = URI.parse(url.to_s)
      host = uri.hostname if uri.is_a?(URI::HTTP)
      raise OpenClash::Error, 'Invalid download destination.' unless host && uri.port.between?(1, 65_535)
      if (ip = address(host))
        raise OpenClash::Error, NO_ADDRESS if fake?(ip)
        return [['--noproxy', '*'], '', @gid]
      end
      # curl normalizes legacy numeric IPv4 spellings before consulting --resolve.
      unless host.match?(/\A[a-z0-9_][a-z0-9._-]*\z/i) && !host.match?(/\A(?:0x[\da-f]+|\d+)(?:\.(?:0x[\da-f]+|\d+))*\.?\z/i)
        raise OpenClash::Error, 'Invalid download hostname.'
      end
      ips = resolve(host)
      raise OpenClash::Error, NO_ADDRESS if ips.empty?
      entries = ips.map { |v| v.ipv6? ? "[#{v}]" : v.to_s }.join(',')
      [['--noproxy', '*'], "resolve = \"#{host}:#{uri.port}:#{entries}\"\n", @gid]
    rescue URI::InvalidURIError
      raise OpenClash::Error, 'Invalid download destination.'
    end

    private

    def address(value)
      IPAddr.new(value) if value.is_a?(String) && !value.include?('/')
    rescue IPAddr::Error
      nil
    end

    def fake?(ip)
      @fake_ranges.any? { |net| net.include?(ip) || (ip.ipv4_mapped? && net.include?(ip.native)) }
    end

    def resolve(host)
      if @root
        nameservers.each do |server|
          # A silent AAAA server must not delay or discard a usable A reply.
          queries = %w[A AAAA].map { |type| Thread.new { wan_lookup(host, server, type) } }
          answers = queries.flat_map(&:value).filter_map { |v| address(v) }.reject { |ip| fake?(ip) }
          return answers.uniq unless answers.empty?
        end
      end
      # Also preserves hosts-file and local-only names. Pin only checked answers.
      Addrinfo.getaddrinfo(host, nil, nil, :STREAM, timeout: 3).map { |a| IPAddr.new(a.ip_address) }.uniq.reject { |ip| fake?(ip) }
    rescue SocketError, SystemCallError
      raise OpenClash::Error, NO_ADDRESS
    end

    def nameservers
      %w[/tmp/resolv.conf.d/resolv.conf.auto /tmp/resolv.conf.auto].each do |file|
        path = File.join(@root, file)
        next unless File.file?(path)
        servers = File.foreach(path).filter_map { |line| address(line[/^\s*nameserver\s+(\S+)/, 1]) }.uniq
        return servers.first(3) unless servers.empty?
      end
      []
    end

    def wan_lookup(host, server, type)
      cmd = ['/bin/busybox', 'nslookup', "-type=#{type}", host, server.to_s, { gid: @gid, err: File::NULL }]
      output = IO.popen(cmd) do |pipe|
        Timeout.timeout(2) { pipe.read }
      rescue Timeout::Error
        Process.kill('KILL', pipe.pid)
        ''
      end
      # Only answer records have a Name line. The resolver itself also has an Address line.
      output.scan(/^Name:[^\n]*\nAddress(?: \d+)?:[ \t]+(\S+)/).flatten
    rescue SystemCallError
      []
    end
  end
end
