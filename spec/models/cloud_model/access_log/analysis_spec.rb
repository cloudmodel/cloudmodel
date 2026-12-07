# encoding: UTF-8

require 'spec_helper'

describe CloudModel::AccessLog::Analysis do
  let(:firefox) { 'Mozilla/5.0 (X11; Linux x86_64; rv:142.0) Gecko/20100101 Firefox/142.0' }
  let(:phone) { 'Mozilla/5.0 (Linux; Android 15) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/146.0.0.0 Mobile Safari/537.36' }
  let(:googlebot) { 'Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)' }
  let(:geo) { double 'geo' }

  def request minute, ip, target, status: 200, ua: firefox, referer: nil, method: 'GET'
    path, query = target.split('?', 2)
    {'ip' => ip, 'at' => Time.utc(2026, 12, 7, 10, minute), 'method' => method, 'path' => path, 'query' => query,
     'status' => status, 'bytes' => 100, 'referer' => referer, 'ua' => ua}
  end

  # a page and the stylesheet a browser fetches for it
  def visit minute, ip, target, **options
    [request(minute, ip, target, **options), request(minute, ip, '/css/site.css', **options.merge(referer: "https://www.example.com#{target}"))]
  end

  def analysis requests, **options
    CloudModel::AccessLog::Analysis.new requests, site_hosts: %w(www.example.com), **options
  end

  it 'should tell people from crawlers, probes and scripts' do
    requests = visit(1, '203.0.113.1', '/') + [request(2, '203.0.113.1', '/product/')]
    requests += visit(3, '203.0.113.2', '/', ua: googlebot)
    requests += visit(4, '203.0.113.3', '/') + [request(4, '203.0.113.3', '/backup.sql', status: 404)]
    requests << request(5, '203.0.113.4', '/')
    requests << request(6, '203.0.113.5', '/', ua: nil)

    data = analysis(requests).to_h

    expect(data[:kinds]).to eq 'visitor' => 3, 'trap' => 0, 'bot' => 3, 'probe' => 3, 'other' => 1
    expect(data.values_at(:requests, :visits, :page_views)).to eq [10, 1, 2]
    expect(data[:pages]).to eq [{path: '/', views: 1, visits: 1}, {path: '/product/', views: 1, visits: 1}]
    expect(data[:devices]).to eq 'desktop' => 1
  end

  it 'should count one address with two browsers as two visits' do
    data = analysis(visit(1, '203.0.113.1', '/') + visit(2, '203.0.113.1', '/blog/') + visit(3, '203.0.113.1', '/', ua: phone)).to_h

    expect(data[:visits]).to eq 2
    expect(data[:devices]).to eq 'desktop' => 1, 'mobile' => 1
  end

  it 'should name where visits come from' do
    requests = visit(1, '203.0.113.1', '/about/', referer: 'https://www.google.de/')
    requests += visit(2, '203.0.113.2', '/', referer: 'https://www.example.com/blog/')
    requests += visit(3, '203.0.113.3', '/?gad_source=5', referer: 'https://syndicatedsearch.goog/', ua: phone)
    requests += visit(4, '203.0.113.4', '/', referer: 'https://Other.example.org/links?a=b')
    requests += visit(5, '203.0.113.5', '/', referer: 'https://203.0.113.9:443')

    data = analysis(requests).to_h

    expect(data[:sources]).to eq [
      {name: '(direct)', visits: 1}, {name: '(server address)', visits: 1}, {name: 'Google', visits: 1},
      {name: 'Google Ads', visits: 1}, {name: 'other.example.org', visits: 1}
    ]
    expect(data[:search_landings]).to eq [{path: '/about/', visits: 1}]
    expect(data[:ads]).to eq(
      'ads' => {'visits' => 1, 'page_views' => 1, 'mobile' => 1, 'bounces' => 1, 'partners' => 1},
      'other' => {'visits' => 4, 'page_views' => 4, 'mobile' => 0, 'bounces' => 4, 'partners' => 0}
    )
  end

  it 'should count countries with the paid clicks among them' do
    allow(geo).to receive(:country) { |ip| ip == '203.0.113.1' ? 'DE' : nil }
    requests = visit(1, '203.0.113.1', '/') + visit(2, '203.0.113.2', '/?gclid=x') + visit(3, '203.0.113.3', '/')

    expect(analysis(requests, geo: geo).to_h[:countries]).to eq [{country: '??', visits: 2, ads: 1}, {country: 'DE', visits: 1, ads: 0}]
    expect(analysis(requests).to_h[:countries]).to eq []
  end

  it 'should keep the clients of the traps apart, with all their requests' do
    allow(geo).to receive(:country).and_return 'PH'
    requests = visit(1, '203.0.113.1', '/')
    requests += visit(2, '203.0.113.2', '/') + [request(2, '203.0.113.2', '/wp-login.php', method: 'POST')]
    requests += (3..5).map { |minute| request(minute, '203.0.113.3', '/xmlrpc.php', method: 'POST', ua: 'Jetpack by WordPress.com') }
    requests << request(6, '203.0.113.4', '/?author=1') << request(6, '203.0.113.4', '/wp-json/wp/v2/users')
    requests << request(7, '203.0.113.5', '/wp-login.php', ua: googlebot)
    subject = analysis requests, geo: geo, trap_paths: %w(/wp-login.php /xmlrpc.php /wp-json/), trap_params: %w(author)

    data = subject.to_h

    expect(data[:visits]).to eq 1
    expect(data[:crawlers].map { |row| row[:name] }).to eq ['Googlebot']
    expect(data[:kinds]['trap']).to eq 8
    expect(data[:trap]).to eq(
      'requests' => 8, 'hits' => 6, 'addresses' => 3, 'posts' => 4,
      'endpoints' => [{name: '/xmlrpc.php', requests: 3}, {name: '/wp-json', requests: 1}, {name: '/wp-login.php', requests: 1}, {name: '?author=', requests: 1}],
      'countries' => [{country: 'PH', requests: 8, addresses: 3}]
    )
    expect(subject.trap_clients.first).to eq(
      address: '203.0.113.2', country: 'PH', requests: 3, hits: 1, posts: 1, endpoints: [{name: '/wp-login.php', requests: 1}],
      client: 'Mozilla', first_at: Time.utc(2026, 12, 7, 10, 2), last_at: Time.utc(2026, 12, 7, 10, 2)
    )
    expect(subject.trap_clients.map { |row| row[:address] }).to eq %w(203.0.113.2 203.0.113.3 203.0.113.4)
  end

  it 'should have no traps unless the site names some' do
    data = analysis([request(1, '203.0.113.1', '/wp-login.php', method: 'POST')]).to_h

    expect(data[:kinds]).to include 'trap' => 0, 'probe' => 1
    expect(data[:trap]).to include 'hits' => 0, 'endpoints' => []
  end

  it 'should list what people and search engines asked for in vain' do
    requests = visit(1, '203.0.113.1', '/') + [request(2, '203.0.113.1', '/old/', status: 404, referer: 'https://other.example.org/x')]
    requests << request(3, '203.0.113.2', '/old/', status: 404, ua: googlebot)
    requests << request(4, '203.0.113.3', '/old/', status: 404, ua: 'curl/8.5.0')

    expect(analysis(requests).to_h[:not_found]).to eq [{path: '/old/', requests: 2, from: 'other.example.org'}]
  end

  it 'should leave ignored addresses out and hold no address in the sums' do
    requests = visit(1, '203.0.113.1', '/') + visit(2, '198.51.100.1', '/')
    subject = analysis requests, ignored_addresses: %w(203.0.113.1)

    expect(subject.to_h[:visits]).to eq 1
    expect(subject.to_h.to_json).not_to match(/198\.51\.100\.1|203\.0\.113/)
  end
end
