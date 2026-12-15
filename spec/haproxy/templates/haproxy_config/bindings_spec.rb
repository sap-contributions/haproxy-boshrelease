# frozen_string_literal: true

require 'rspec'

describe 'config/haproxy.config socket bindings' do
  let(:tcp_router_link) do
    Bosh::Template::Test::Link.new(
      name: 'tcp_router',
      instances: [Bosh::Template::Test::LinkInstance.new(address: '10.0.0.2')]
    )
  end

  let(:tcp_backend_link) do
    Bosh::Template::Test::Link.new(
      name: 'tcp_backend',
      instances: [Bosh::Template::Test::LinkInstance.new(address: '10.0.0.3', name: 'linked')]
    )
  end

  let(:properties) { { 'bindings' => bindings } }
  let(:bindings) { [{ 'ip' => '0.0.0.0', 'mode' => 'v4only' }, { 'ip' => '::', 'mode' => 'v6only' }] }
  let(:links) { [] }
  let(:haproxy_conf) do
    parse_haproxy_config(template.render({ 'ha_proxy' => properties }, consumes: links))
  end
  let(:http_binds) { haproxy_conf.fetch('frontend http-in').grep(/^bind /).map { |line| line.split.join(' ') } }

  it 'creates separate IPv4 and IPv6 sockets for the new list' do
    expect(http_binds).to eq(['bind 0.0.0.0:80', 'bind :::80 v6only'])
  end

  [
    [[{ 'ip' => '192.0.2.1' }], 'bind 192.0.2.1:80'],
    [[{ 'ip' => '2001:db8::1' }], 'bind 2001:db8::1:80'],
    [[{ 'ip' => '' }], 'bind :80'],
    [[{}], 'bind :80'],
    [[{ 'ip' => '::' }], 'bind :::80'],
    [[{ 'ip' => '[::]' }], 'bind [::]:80'],
    [[{ 'ip' => '0.0.0.0', 'mode' => 'v4only' }], 'bind 0.0.0.0:80'],
    [[{ 'mode' => 'v4only' }], 'bind :80'],
    [[{ 'ip' => '::', 'mode' => 'v6only' }], 'bind :::80 v6only'],
    [[{ 'ip' => '::', 'mode' => 'v4v6' }], 'bind :::80 v4v6']
  ].each do |configured_bindings, expected_bind|
    context "with #{configured_bindings.inspect}" do
      let(:bindings) { configured_bindings }

      it 'renders exactly one socket with the requested address family' do
        expect(http_binds).to eq([expected_bind])
      end
    end
  end

  context 'with wildcard addresses and no modes on port 443' do
    let(:bindings) { [{ 'ip' => '' }, { 'ip' => '::' }] }
    let(:properties) do
      super().merge('tcp' => [{ 'name' => 'wildcards', 'port' => 443, 'backend_servers' => ['10.0.0.1'] }])
    end

    it 'renders both wildcard forms without extra bind flags' do
      lines = haproxy_conf.fetch('frontend tcp-frontend_wildcards').grep(/^bind /)
      expect(lines).to eq(['bind :443', 'bind :::443'])
    end
  end

  context 'with all generated listener types enabled' do
    let(:links) { [tcp_router_link, tcp_backend_link] }

    let(:properties) do
      super().merge(
        'ssl_pem' => 'ssl pem contents',
        'enable_4443' => true,
        'enable_http2' => true,
        'accept_proxy' => true,
        'enable_health_check_http' => true,
        'enable_additional_health_check_proxy' => true,
        'stats_enable' => true,
        'tcp_link_port' => 5432,
        'tcp_link_health_check_http' => 9097,
        'tcp' => [
          { 'name' => 'plain', 'port' => 6379, 'backend_servers' => ['10.0.0.1'], 'health_check_http' => 9095 },
          { 'name' => 'tls', 'port' => 6380, 'backend_servers' => ['10.0.0.1'], 'ssl' => true }
        ]
      )
    end

    {
      'frontend http-in' => [80, 'accept-proxy', ''],
      'frontend https-in' => [443, 'accept-proxy ssl crt /var/vcap/jobs/haproxy/config/ssl', 'alpn h2,http/1.1'],
      'frontend wss-in' => [4443, 'accept-proxy ssl crt /var/vcap/jobs/haproxy/config/ssl', ''],
      'frontend cf_tcp_routing' => ['1024-1123', '', ''],
      'frontend tcp-frontend_plain' => [6379, 'accept-proxy', ''],
      'frontend tcp-frontend_tls' => [6380, 'accept-proxy ssl crt /var/vcap/jobs/haproxy/config/ssl', ''],
      'frontend tcp-frontend_linked' => [5432, 'accept-proxy', ''],
      'listen health_check_http_url' => [8080, '', ''],
      'listen health_check_http_url_proxy_protocol' => [8081, 'accept-proxy', ''],
      'listen health_check_http_tcp-plain' => [9095, '', ''],
      'listen health_check_http_tcp-plain_proxy_protocol' => [9096, 'accept-proxy', ''],
      'listen health_check_http_tcp-linked' => [9097, '', ''],
      'listen health_check_http_tcp-linked_proxy_protocol' => [9098, 'accept-proxy', '']
    }.each do |section, (port, options, suffix)|
      it "creates both sockets and preserves bind options in #{section}" do
        actual = haproxy_conf.fetch(section).grep(/^bind /).map { |line| line.split.join(' ') }
        expected = [
          "bind 0.0.0.0:#{port} #{options} #{suffix}",
          "bind :::#{port} #{options} v6only #{suffix}"
        ].map { |line| line.split.join(' ') }
        expect(actual).to eq(expected)
      end
    end

    it 'keeps the independent stats binding' do
      expect(haproxy_conf.fetch('listen stats').grep(/^bind /)).to eq(['bind *:9000'])
    end

    context 'when TCP PROXY protocol is disabled' do
      let(:properties) { super().merge('disable_tcp_accept_proxy' => true) }

      it 'disables it on both sockets without disabling TLS' do
        lines = haproxy_conf.fetch('frontend tcp-frontend_tls').grep(/^bind /)
        expect(lines.length).to eq(2)
        expect(lines).to all(include('ssl crt /var/vcap/jobs/haproxy/config/ssl'))
        expect(lines.join("\n")).not_to include('accept-proxy')
      end
    end
  end

  context 'with explicit legacy defaults' do
    let(:properties) { super().merge('binding_ip' => '', 'v4v6' => false) }

    it 'allows the new bindings' do
      expect(http_binds).to eq(['bind 0.0.0.0:80', 'bind :::80 v6only'])
    end
  end

  [{ 'binding_ip' => '0.0.0.0' }, { 'binding_ip' => '::' }, { 'v4v6' => true }].each do |legacy_properties|
    context "with conflicting legacy properties #{legacy_properties.inspect}" do
      let(:properties) { super().merge(legacy_properties) }

      it 'rejects the conflicting properties with a configuration error' do
        expect { haproxy_conf }.to raise_error(/Conflicting configuration: ha_proxy.bindings cannot be combined/)
      end
    end
  end

  [
    [[], /Invalid ha_proxy.bindings: expected a non-empty list/],
    [{ 'ip' => '::' }, /Invalid ha_proxy.bindings: expected a non-empty list/],
    [['::'], /Invalid ha_proxy.bindings entry: "::"/],
    [[nil], /Invalid ha_proxy.bindings entry: nil/],
    [[{ 'ip' => '0.0.0.0:80' }], /Invalid ha_proxy.bindings ip/],
    [[{ 'ip' => '10.0.0.0/8' }], /Invalid ha_proxy.bindings ip: "10.0.0.0\/8"/],
    [[{ 'ip' => '::/0' }], /Invalid ha_proxy.bindings ip: "::\/0"/],
    [[{ 'ip' => '::', 'mode' => 'v4only' }], /mode v4only requires an empty or IPv4 ip/],
    [[{ 'ip' => '[::]', 'mode' => 'v4only' }], /mode v4only requires an empty or IPv4 ip/],
    [[{ 'ip' => '0.0.0.0', 'mode' => 'v6only' }], /mode v6only requires an IPv6 ip/],
    [[{ 'mode' => 'v6only' }], /mode v6only requires an IPv6 ip/],
    [[{ 'ip' => '192.0.2.1', 'mode' => 'v4v6' }], /mode v4v6 requires an IPv6 ip/],
    [[{ 'ip' => 'not-an-ip' }], /Invalid ha_proxy.bindings ip/],
    [[{ 'ip' => '::', 'mode' => 'unknown' }], /expected v4only, v6only or v4v6/],
    [[{ 'ip' => '::', 'mode' => nil }], /expected v4only, v6only or v4v6/],
    [[{ 'ip' => '::', 'mode' => true }], /expected v4only, v6only or v4v6/]
  ].each do |invalid_bindings, error|
    context "with invalid bindings #{invalid_bindings.inspect}" do
      let(:bindings) { invalid_bindings }

      it 'fails rendering with a meaningful configuration error' do
        expect { haproxy_conf }.to raise_error(error)
      end
    end
  end

  [
    [{}, 'bind :80'],
    [{ 'bindings' => nil }, 'bind :80'],
    [{ 'binding_ip' => '192.0.2.1' }, 'bind 192.0.2.1:80'],
    [{ 'binding_ip' => '::' }, 'bind :::80'],
    [{ 'binding_ip' => '::', 'v4v6' => false }, 'bind :::80'],
    [{ 'binding_ip' => '::', 'v4v6' => true }, 'bind :::80 v4v6'],
    [{ 'binding_ip' => '192.0.2.1', 'v4v6' => true }, 'bind 192.0.2.1:80']
  ].each do |legacy_properties, expected_bind|
    context "without new bindings and with #{legacy_properties.inspect}" do
      let(:properties) { legacy_properties }

      it 'honors the legacy properties' do
        expect(http_binds).to eq([expected_bind])
      end
    end
  end
end
