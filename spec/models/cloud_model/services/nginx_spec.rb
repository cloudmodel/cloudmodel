# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Services::Nginx do
  it { expect(subject).to be_a CloudModel::Services::Base }

  it { expect(subject.allow_public_service?).to eq true }

  it { expect(subject).to have_field(:port).of_type(Integer).with_default_value_of 80 }
  it { expect(subject).to have_field(:client_max_body_size).of_type(Integer).with_default_value_of 600 }
  it { expect(subject).to validate_numericality_of(:client_max_body_size).greater_than_or_equal_to(0) }
  it { expect(subject).to embed_many(:location_overwrites).of_type(CloudModel::Services::Nginx::LocationOverwrite).as_inverse_of(:service) }

  it { expect(subject).to have_field(:ssl_supported).of_type Mongoid::Boolean }
  it { expect(subject).to have_field(:ssl_only).of_type(Mongoid::Boolean).with_default_value_of(false) }
  it { expect(subject).to have_field(:ssl_enforce).of_type(Mongoid::Boolean).with_default_value_of(false) }
  it { expect(subject).to have_field(:ssl_port).of_type(Integer).with_default_value_of(443) }
  it { expect(subject).to have_field(:ssl_certbot).of_type(Mongoid::Boolean).with_default_value_of(false) }
  it { expect(subject).to have_field(:ssl_stapling).of_type(Mongoid::Boolean).with_default_value_of(true) }
  it { expect(subject).to have_field(:http2).of_type(Mongoid::Boolean).with_default_value_of(true) }
  it { expect(subject).to belong_to(:ssl_cert).of_type(CloudModel::Certificate).with_optional.as_inverse_of :services }

  it { expect(subject).to have_field(:passenger_supported).of_type(Mongoid::Boolean).with_default_value_of(false) }
  it { expect(subject).to have_field(:passenger_env).of_type(String).with_default_value_of('production') }
  it { expect(subject).to have_field(:passenger_ruby_version).of_type(String).with_default_value_of(CloudModel.config.ruby_version) }
  it { expect(subject).to have_field(:passenger_max_pool_size).of_type(Integer).with_default_value_of(6) }
  it { expect(subject).to validate_numericality_of(:passenger_max_pool_size).greater_than(0) }
  it { expect(subject).to have_field(:passenger_min_instances).of_type(Integer).with_default_value_of(3) }
  it { expect(subject).to validate_numericality_of(:passenger_min_instances).greater_than(0) }

  it { expect(subject).to have_field(:basic_auth_supported).of_type(Mongoid::Boolean).with_default_value_of(false) }
  it { expect(subject).to have_field(:basic_auth_realm).of_type(String).with_default_value_of('Restricted') }
  it { expect(subject).to have_field(:basic_auth_private_network_bypass).of_type(Mongoid::Boolean).with_default_value_of(true) }
  it { expect(subject).to embed_many(:basic_auth_users).of_type(CloudModel::Services::Nginx::BasicAuthUser).as_inverse_of(:service) }

  it { expect(subject).to have_field(:static_spa_fallback).of_type(Mongoid::Boolean).with_default_value_of(true) }
  it { expect(subject).to have_field(:static_error_page_prefixes).of_type(Array).with_default_value_of([]) }

  it { expect(subject).to have_field(:ssl_enforce_exceptions).of_type(Array).with_default_value_of([]) }
  it { expect(subject).to have_field(:additional_mime_types).of_type(Hash).with_default_value_of({}) }

  describe 'ssl_enforce exceptions' do
    it 'takes them as text and stores them as /path/ prefixes' do
      subject.ssl_enforce_exceptions_string = 'schema, /feeds  /a/b'
      subject.valid?

      expect(subject.ssl_enforce_exceptions).to eq %w(/schema/ /feeds/ /a/b/)
      expect(subject.ssl_enforce_exceptions_string).to eq '/schema/, /feeds/, /a/b/'
    end

    it 'rejects prefixes that are no plain paths' do
      ['/../etc/', '/a b/', '/x;/', '/{x}/'].each do |path|
        subject.ssl_enforce_exceptions = [path]
        subject.valid?
        expect(subject.errors[:ssl_enforce_exceptions]).to be_present, "expected #{path.inspect} to be rejected"
      end
    end
  end

  describe 'redirected host names' do
    let(:rh_guest) { CloudModel::Guest.new name: 'web06', external_alt_names: %w[old.example.com Older.example.com] }
    subject { CloudModel::Services::Nginx.new ssl_supported: true, ssl_certbot: true }

    before { allow(subject).to receive(:guest).and_return rh_guest }

    it { expect(subject).to have_field(:redirected_hostnames).of_type(Array).with_default_value_of([]) }

    it 'takes them as text, in lower case, and goes live with a sync' do
      subject.redirected_hostnames_string = "Old.example.com,\n older.example.com old.example.com"
      subject.valid?
      expect(subject.errors[:redirected_hostnames]).to be_empty
      expect(subject.redirected_hostnames).to eq %w[old.example.com older.example.com]
      expect(subject.redirected_hostnames_string).to eq 'old.example.com, older.example.com'
      expect(CloudModel::Services::Nginx::LIVE_SYNCABLE_ATTRIBUTES).to include 'redirected_hostnames'
    end

    it 'refuses what is no host name, since the names go into the configuration' do
      ['old.example.com;', 'a b', '$host', 'x) { return 200', 'localhost', '-a.example.com'].each do |name|
        subject.redirected_hostnames = [name]
        subject.valid?
        expect(subject.errors[:redirected_hostnames]).to be_present, "expected #{name.inspect} to be rejected"
      end
    end

    it 'refuses a name the guest does not carry beside its own' do
      subject.redirected_hostnames = %w[other.example.com]
      subject.valid?
      expect(subject.errors[:redirected_hostnames]).to eq ['holds what is no further name of the guest: other.example.com']
    end

    it 'needs TLS' do
      subject.ssl_supported = false
      subject.redirected_hostnames = %w[old.example.com]
      subject.valid?
      expect(subject.errors[:redirected_hostnames]).to eq ['needs TLS: the names are sent on over https']
    end
  end

  describe 'additional MIME types' do
    it 'takes them as ext=type text' do
      subject.additional_mime_types_string = '.XSD=application/xml, rss=application/rss+xml'

      expect(subject.additional_mime_types).to eq('xsd' => 'application/xml', 'rss' => 'application/rss+xml')
      expect(subject.additional_mime_types_string).to eq 'xsd=application/xml, rss=application/rss+xml'
    end

    it 'rejects what nginx could not read as a type' do
      [{ 'xsd' => 'xml' }, { 'x;y' => 'application/xml' }, { 'xsd' => 'application/xml;' }].each do |types|
        subject.additional_mime_types = types
        subject.valid?
        expect(subject.errors[:additional_mime_types]).to be_present, "expected #{types.inspect} to be rejected"
      end
    end

    it 'goes live without a redeploy, as do the exceptions' do
      expect(CloudModel::Services::Nginx::LIVE_SYNCABLE_ATTRIBUTES).to include 'additional_mime_types', 'ssl_enforce_exceptions'
    end
  end

  describe 'passenger root query params' do
    it 'takes them as text and builds a regex matching whole parameter names' do
      subject.passenger_root_query_params_string = 'author, rest_route  author'
      subject.valid?

      expect(subject.passenger_root_query_params).to eq %w(author rest_route)
      expect(subject.passenger_root_query_params_string).to eq 'author, rest_route'
      regex = Regexp.new(subject.passenger_root_query_regex)
      expect('author=1').to match regex
      expect('utm_source=x&rest_route=/wp/v2/users').to match regex
      expect('author').to match regex
      expect('authors=1').not_to match regex
      expect('utm_source=author').not_to match regex
    end

    it 'has no regex without parameters' do
      expect(subject.passenger_root_query_params).to eq []
      expect(subject.passenger_root_query_regex).to be_nil
    end

    it 'escapes dots' do
      subject.passenger_root_query_params = ['a.b']
      expect(subject.passenger_root_query_regex).to eq '(^|&)(a\\.b)(=|&|$)'
    end

    it 'rejects names that could break the nginx config' do
      subject.passenger_root_query_params = ['a"b', 'x;y', 'p|q']
      subject.valid?

      expect(subject.errors[:passenger_root_query_params]).to be_present
    end

    it 'goes live without a redeploy' do
      expect(CloudModel::Services::Nginx::LIVE_SYNCABLE_ATTRIBUTES).to include 'passenger_root_query_params'
    end
  end

  describe 'static error page prefixes' do
    it 'takes them as text and stores bare paths' do
      subject.static_error_page_prefixes_string = '/de/, fr  en/'
      subject.valid?

      expect(subject.static_error_page_prefixes).to eq %w(de fr en)
      expect(subject.static_error_page_prefixes_string).to eq 'de, fr, en'
    end

    it 'rejects prefixes that are no plain paths' do
      subject.static_error_page_prefixes = ['de;', '../x', 'a b']
      subject.valid?

      expect(subject.errors[:static_error_page_prefixes]).to be_present
    end

    it 'goes live without a redeploy' do
      expect(CloudModel::Services::Nginx::LIVE_SYNCABLE_ATTRIBUTES).to include 'static_spa_fallback', 'static_error_page_prefixes'
    end
  end

  describe 'basic auth' do
    def add_user name, password
      subject.basic_auth_users.build name: name, password: password
    end

    it 'is off without the option, even with logins' do
      add_user 'demo', 'opensesame'

      expect(subject.basic_auth?).to eq false
    end

    it 'is on with the option and a login' do
      subject.basic_auth_supported = true
      add_user 'demo', 'opensesame'

      expect(subject.basic_auth?).to eq true
    end

    it 'needs a login when switched on' do
      subject.basic_auth_supported = true
      subject.valid?

      expect(subject.errors[:basic_auth_users]).to be_present
    end

    it 'does not count logins marked for removal' do
      subject.basic_auth_supported = true
      add_user('demo', 'opensesame').flagged_for_destroy = true

      expect(subject.basic_auth?).to eq false
      subject.valid?
      expect(subject.errors[:basic_auth_users]).to be_present
    end

    it 'rejects realms that would break out of the quoted nginx string' do
      subject.basic_auth_supported = true
      add_user 'demo', 'opensesame'
      ['a"b', 'a$host', "a\nb", 'a;b', 'a{b', ''].each do |realm|
        subject.basic_auth_realm = realm
        subject.valid?
        expect(subject.errors[:basic_auth_realm]).to be_present, "expected #{realm.inspect} to be rejected"
      end

      subject.basic_auth_realm = 'Staging (preview)'
      subject.valid?
      expect(subject.errors[:basic_auth_realm]).to be_empty
    end

    it 'rejects the realm "off", which nginx would read as no auth' do
      subject.basic_auth_supported = true
      add_user 'demo', 'opensesame'
      subject.basic_auth_realm = 'off'
      subject.valid?
      expect(subject.errors[:basic_auth_realm]).to be_present

      subject.basic_auth_realm = 'Off limits'
      subject.valid?
      expect(subject.errors[:basic_auth_realm]).to be_empty
    end

    it 'renders one htpasswd line per login' do
      subject.basic_auth_supported = true
      a = add_user 'demo', 'opensesame'
      b = add_user 'review', 'secret'

      expect(subject.basic_auth_htpasswd).to eq "demo:#{a.password_hash}\nreview:#{b.password_hash}\n"
    end

    it 'goes live without a redeploy' do
      expect(CloudModel::Services::Nginx::LIVE_SYNCABLE_ATTRIBUTES).to include 'basic_auth_supported', 'basic_auth_realm', 'basic_auth_private_network_bypass'
    end

    it 'takes logins through nested attributes, skipping empty rows' do
      subject.basic_auth_users_attributes = { '0' => { name: 'demo', password: 'opensesame' }, '1' => { name: '', password: '' } }

      expect(subject.basic_auth_users.map(&:name)).to eq ['demo']
    end
  end

  describe 'passenger_min_instances within the pool' do
    it 'rejects more minimum instances than the pool holds' do
      subject.passenger_max_pool_size = 4
      subject.passenger_min_instances = 5
      subject.valid?
      expect(subject.errors[:passenger_min_instances]).not_to be_empty
    end

    it 'accepts a minimum equal to the pool size' do
      subject.passenger_max_pool_size = 4
      subject.passenger_min_instances = 4
      subject.valid?
      expect(subject.errors[:passenger_min_instances]).to be_empty
    end
  end
  it { expect(subject).to have_field(:delayed_jobs_supported).of_type(Mongoid::Boolean).with_default_value_of(false) }
  it { expect(subject).to have_field(:delayed_jobs_queues).of_type(Array).with_default_value_of(['default']) }

  it { expect(subject).to have_field(:capistrano_supported).of_type(Mongoid::Boolean).with_default_value_of(false) }
  it { expect(subject).to have_and_belong_to_many(:capistrano_ssh_groups).as_inverse_of(:services).of_type CloudModel::SshGroup }

  it { expect(subject).to have_field(:unsafe_inline_script_allowed).of_type(Mongoid::Boolean).with_default_value_of(false) }
  it { expect(subject).to have_field(:unsafe_eval_script_allowed).of_type(Mongoid::Boolean).with_default_value_of(false) }
  it { expect(subject).to have_field(:google_analytics_supported).of_type(Mongoid::Boolean).with_default_value_of(false) }
  it { expect(subject).to have_field(:hubspot_forms_supported).of_type(Mongoid::Boolean).with_default_value_of(false) }
  it { expect(subject).to have_field(:pingdom_supported).of_type(Mongoid::Boolean).with_default_value_of(false) }

  it { expect(subject).to embed_many(:web_locations).of_type(CloudModel::WebLocation).as_inverse_of(:service) }
  it { expect(subject).to accept_nested_attributes_for(:web_locations) }

  it { expect(subject).to belong_to(:deploy_web_image).of_type(CloudModel::WebImage).with_optional.as_inverse_of :services }

  it { expect(subject).to have_enum(:redeploy_web_image_state).with_values(
    0x00 => :pending,
    0x01 => :running,
    0xf0 => :finished,
    0xf1 => :failed,
    0xf2 => :guest_redeploy_required,
    0xff => :not_started
  ).with_default_value_of(:not_started) }
  it { expect(subject).to have_field(:redeploy_web_image_last_issue).of_type(String) }

  it { expect(subject).to have_field(:deploy_mongodb_host).of_type(String) }
  it { expect(subject).to have_field(:deploy_mongodb_port).of_type(Integer).with_default_value_of(27017) }
  it { expect(subject).to have_field(:deploy_mongodb_database).of_type(String) }
  it { expect(subject).to belong_to(:deploy_mongodb_replication_set).with_optional.of_type(CloudModel::MongodbReplicationSet) }
  it { expect(subject).to have_field(:deploy_mongodb_write_concern).of_type(String).with_default_value_of 'majority' }
  it { expect(subject).to have_field(:deploy_mongodb_read_preference).of_type(String).with_default_value_of 'primary' }


  it { expect(subject).to have_field(:deploy_redis_host).of_type(String) }
  it { expect(subject).to have_field(:deploy_redis_port).of_type(Integer).with_default_value_of(6379) }
  it { expect(subject).to belong_to(:deploy_redis_sentinel_set).with_optional.of_type(CloudModel::RedisSentinelSet) }

  describe 'mail answers' do
    let(:mail_guest) { Factory(:guest) }
    let(:web_guest) { Factory(:guest) }
    subject { web_guest.services.build({ name: 'web', ssl_supported: false }, CloudModel::Services::Nginx) }

    before { allow(subject).to receive(:guest).and_return web_guest }

    it { expect(subject).to belong_to(:mail_answers_guest).of_type CloudModel::Guest }

    it 'should answer for nobody by default' do
      expect(subject.mail_answers_service).to be_nil
      subject.valid?
      expect(subject.errors[:mail_answers_guest]).to be_empty
    end

    it 'should not take a guest without a mail service, nor its own' do
      subject.mail_answers_guest = mail_guest
      subject.valid?
      expect(subject.errors[:mail_answers_guest]).to eq ['has no mail service']
      subject.mail_answers_guest = web_guest
      subject.valid?
      expect(subject.errors[:mail_answers_guest]).to eq ['is this guest: its own mail service is answered for anyway']
      expect(subject.mail_answers_service).to be_nil
    end

    it 'should know the mail service of its own guest once that wants answers here' do
      expect(subject.own_mail_answers_service).to be_nil
      mail = web_guest.services.build({ domains: %w[example.com], hostname: 'mail.example.com' }, CloudModel::Services::Mail)
      allow(mail).to receive(:guest).and_return web_guest
      expect(subject.own_mail_answers_service).to be_nil
      mail.client_setup = true
      expect(subject.own_mail_answers_service).to eq mail
    end

    it 'should answer for the mail service of the guest once that wants answers' do
      mail = mail_guest.services.build({ domains: %w[example.com], hostname: 'mail.example.com' }, CloudModel::Services::Mail)
      subject.mail_answers_guest = mail_guest
      subject.valid?
      expect(subject.errors[:mail_answers_guest]).to be_empty
      expect(subject.mail_answers_service).to be_nil
      mail.client_setup = true
      expect(subject.mail_answers_service).to eq mail
    end
  end

  describe 'kind' do
    it 'should return :http' do
      expect(subject.kind).to eq :http
    end
  end

  describe 'components_needed' do
    it 'should require only nginx be default' do
      expect(subject.components_needed).to eq [:nginx]
    end

    it 'should require nginx and ruby if passenger supported' do
      subject.passenger_supported = true
      # the component carries no version: the release comes from the host's dataset (ruby_lines)
      expect(subject.components_needed).to eq [:ruby, :nginx]
      expect(subject.ruby_lines).to eq ['3.4']
    end

    it 'keeps the WebImage runtime additional_components but drops build-only toolchain (rust/clang)' do
      web_image = double CloudModel::WebImage, ruby_version: '3.4.10', additional_components: ['imagemagick', 'rust']
      subject.passenger_ruby_version = '2.5'
      subject.passenger_supported = true
      allow(subject).to receive(:deploy_web_image).and_return web_image
      expect(subject.components_needed).to eq [:ruby, :nginx, :imagemagick]
      # the deployed web image's ruby wins over the service's own setting
      expect(subject.ruby_lines).to eq ['3.4.10']
    end

    it 'names no ruby line without passenger or capistrano' do
      expect(subject.ruby_lines).to eq []
    end

    it 'should require web app components' do
      web_app = double 'web_app', needed_components: [:php]
      location = double 'web_location', web_app: web_app
      allow(subject).to receive(:web_locations).and_return([location])
      expect(subject.components_needed).to include(:php)
    end
  end

  describe 'used_ports' do
    it 'should return http port by default' do
      expect(subject.used_ports).to eq [[80, :tcp]]
    end

    it 'should return http and https port if ssl enabled' do
      subject.ssl_supported = true
      expect(subject.used_ports).to eq [[80, :tcp], [443, :tcp]]
    end

    it 'should return https port if ssl_only' do
      subject.ssl_supported = true
      subject.ssl_only = true
      expect(subject.used_ports).to eq [[443, :tcp]]
    end

    it 'should return custom ports' do
      subject.ssl_supported = true
      subject.ssl_port = 445
      subject.port = 8080
      expect(subject.used_ports).to eq [[8080, :tcp], [445, :tcp]]
    end
  end

  let(:guest) { double CloudModel::Guest, private_address: '10.42.0.1' }
  before { allow(subject).to receive(:guest).and_return(guest) }

  describe 'external_uri' do
    it 'should return http URI by default' do
      expect(subject.external_uri).to eq 'http://10.42.0.1:80/'
    end

    it 'should return https URI when ssl supported' do
      subject.ssl_supported = true
      expect(subject.external_uri).to eq 'https://10.42.0.1:443/'
    end

    it 'should use custom ssl port' do
      subject.ssl_supported = true
      subject.ssl_port = 8443
      expect(subject.external_uri).to eq 'https://10.42.0.1:8443/'
    end
  end

  describe 'internal_uri' do
    it 'should return same as external_uri' do
      expect(subject.internal_uri).to eq subject.external_uri
    end
  end

  describe 'status_uri' do
    it 'should append /nginx_status to internal_uri' do
      expect(subject.status_uri).to eq "#{subject.internal_uri}/nginx_status"
    end
  end

  describe 'stop_timeout' do
    it 'is short — the app needs no graceful shutdown, every second is downtime on a switch' do
      expect(subject.stop_timeout).to eq 5
    end
  end

  describe 'ready?' do
    let(:http) { double 'http' }

    before do
      subject.ssl_supported = false
      allow(subject).to receive(:ready_uri).and_return 'http://10.42.0.23:80/'
    end

    it 'is ready on any HTTP answer, a redirect included' do
      expect(Net::HTTP).to receive(:start) do |host, port, **opts, &block|
        expect([host, port, opts[:use_ssl], opts[:open_timeout]]).to eq ['10.42.0.23', 80, false, 5]
        block.call http
      end
      allow(http).to receive(:request).and_return Net::HTTPFound.new('1.1', '302', 'Found')
      expect(subject.ready?).to eq true
    end

    it 'is not ready while the connection is refused' do
      expect(Net::HTTP).to receive(:start).and_raise(Errno::ECONNREFUSED)
      expect(subject.ready?).to eq false
    end
  end

  describe 'service_status' do
    it 'should return parsed nginx status on success' do
      body = "Active connections: 42\nserver accepts handled requests\n 100 100 500\nReading: 1 Writing: 2 Waiting: 39\n"
      response = double 'response', code: '200', body: body, http_version: '1.1'
      allow(Net::HTTP).to receive(:start).and_yield(double('http').tap { |h| allow(h).to receive(:request).and_return(response) })
      timing_line = "#{Time.now.to_f} 200 0.042 0.040 \"GET / HTTP/2.0\"\n"
      allow(guest).to receive(:exec).with(/tail .*timing\.log/).and_return [true, timing_line]

      result = subject.service_status
      expect(result['active']).to eq 42
      expect(result['accepted']).to eq 100
      expect(result['requests']).to eq 500
      expect(result['timing']['count']).to eq 1
      expect(result['timing']['request_ms']['max']).to eq 42.0
    end

    it 'omits timing when the timing log is not available' do
      body = "Active connections: 42\nserver accepts handled requests\n 100 100 500\nReading: 1 Writing: 2 Waiting: 39\n"
      response = double 'response', code: '200', body: body, http_version: '1.1'
      allow(Net::HTTP).to receive(:start).and_yield(double('http').tap { |h| allow(h).to receive(:request).and_return(response) })
      allow(guest).to receive(:exec).with(/tail .*timing\.log/).and_return [false, '']

      result = subject.service_status
      expect(result['active']).to eq 42
      expect(result).not_to have_key 'timing'
    end

    it 'should return error hash when connection fails' do
      allow(Net::HTTP).to receive(:start).and_raise(Errno::ECONNREFUSED)

      result = subject.service_status
      expect(result[:key]).to eq :not_reachable
      expect(result[:severity]).to eq :critical
    end
  end

  describe '.aggregate_timing_lines' do
    let(:now) { Time.at 1_000_000 }
    let(:since) { now - 100 }

    def line at, status, request_time, upstream_time, request = 'GET /x HTTP/2.0'
      "#{at.to_f} #{status} #{request_time} #{upstream_time} \"#{request}\"\n"
    end

    it 'aggregates request and upstream times into percentiles' do
      lines = (1..100).map { |i| line(since + i, 200, i / 1000.0, (i / 2000.0).round(4)) }
      result = CloudModel::Services::Nginx.aggregate_timing_lines lines, since: since, now: now

      expect(result['count']).to eq 100
      expect(result['rps']).to eq 1.0
      expect(result['request_ms']['p50']).to eq 50.0
      expect(result['request_ms']['p95']).to eq 95.0
      expect(result['request_ms']['max']).to eq 100.0
      expect(result['upstream_ms']['p95']).to eq 47.5
    end

    it 'ignores entries older than since' do
      lines = [line(since - 10, 200, 0.5, 0.4), line(since + 10, 200, 0.1, 0.1)]
      result = CloudModel::Services::Nginx.aggregate_timing_lines lines, since: since, now: now

      expect(result['count']).to eq 1
      expect(result['request_ms']['max']).to eq 100.0
    end

    it 'counts error classes as rates over the window' do
      lines = [
        line(since + 1, 200, 0.1, 0.1),
        line(since + 2, 404, 0.1, '-'),
        line(since + 3, 502, 0.1, '-'),
        line(since + 4, 500, 0.1, '-')
      ]
      result = CloudModel::Services::Nginx.aggregate_timing_lines lines, since: since, now: now

      expect(result['rate_4xx']).to eq 0.01
      expect(result['rate_5xx']).to eq 0.02
    end

    it 'sums multi-upstream times and skips dashes' do
      lines = [line(since + 1, 200, 0.3, '0.100, 0.050 : 0.025')]
      result = CloudModel::Services::Nginx.aggregate_timing_lines lines, since: since, now: now

      expect(result['upstream_ms']['max']).to eq 175.0
    end

    it 'returns zero counts without request_ms for an empty window' do
      result = CloudModel::Services::Nginx.aggregate_timing_lines [], since: since, now: now

      expect(result['count']).to eq 0
      expect(result['rps']).to eq 0.0
      expect(result).not_to have_key 'request_ms'
      expect(result).not_to have_key 'upstream_ms'
    end
  end

  describe '.percentile' do
    it 'uses nearest-rank on the sorted list' do
      expect(CloudModel::Services::Nginx.percentile([1.0, 2.0, 3.0, 4.0], 50)).to eq 2.0
      expect(CloudModel::Services::Nginx.percentile([1.0, 2.0, 3.0, 4.0], 100)).to eq 4.0
      expect(CloudModel::Services::Nginx.percentile([], 95)).to eq 0.0
    end
  end

  describe 'allowed_deploy_mongodb_read_preferences' do
    it 'should return allowed read prefernce values' do
      expect(subject.allowed_deploy_mongodb_read_preferences).to eq [
        'nearest',
        'primary',
        'primary_preferred',
        'secondary',
        'secondary_preferred'
      ]
    end
  end

  describe 'www_home' do
    it 'it should return "/var/www" for now' do
      expect(subject.www_home).to eq '/var/www'
    end
  end

  describe 'www_root' do
    it 'it should return "/var/www/rails" for now' do
      expect(subject.www_root).to eq '/var/www/rails'
    end
  end

  describe 'passenger_env_vars validation' do
    it 'refuses values with a dollar sign (nginx would expand it as a variable)' do
      subject.passenger_env_vars = {'DB_PASSWORD' => 'pa$$word'}
      subject.valid?
      expect(subject.errors[:passenger_env_vars].first).to match(/DB_PASSWORD must not contain '\$'/)

      subject.passenger_env_vars = {'DB_PASSWORD' => 'plain'}
      subject.valid?
      expect(subject.errors[:passenger_env_vars]).to be_empty
    end
  end

  describe '#redeployable_redeploy_web_image_states' do
    it 'should return finished, failed, and not_started' do
      expect(CloudModel::Services::Nginx.redeployable_redeploy_web_image_states).to eq [:finished, :failed, :guest_redeploy_required, :not_started]
    end
  end

  describe 'redeployable?' do
    it 'should return true for not_started state' do
      subject.redeploy_web_image_state = :not_started
      expect(subject.redeployable?).to eq true
    end

    it 'should return false for running state' do
      subject.redeploy_web_image_state = :running
      expect(subject.redeployable?).to eq false
    end
  end

  describe 'worker' do
    it 'should return NginxWorker instance' do
      container = double 'container'
      allow(guest).to receive(:current_lxd_container).and_return(container)
      allow(CloudModel::Workers::Services::NginxWorker).to receive(:new).with(container, subject).and_return(double('worker'))

      expect(subject.worker).to be_truthy
    end
  end

  describe 'content_security_policy' do
    it 'should restrict scripts source to self' do
      expect(subject.content_security_policy).to eq "script-src 'self';"
    end

    it 'should restrict scripts source to self and Google Analytics, if Google Analytics is supported' do
      subject.google_analytics_supported = true
      expect(subject.content_security_policy).to eq "script-src 'self' https://www.google-analytics.com https://ssl.google-analytics.com;"
    end

    it 'should restrict scripts source to self and Pingdom, if Pingdom is supported' do
      subject.pingdom_supported = true
      expect(subject.content_security_policy).to eq "script-src 'self' https://rum-static.pingdom.net;"
    end

    it 'should restrict scripts source to self and HubSpot forms, if HubSpot is supported' do
      subject.hubspot_forms_supported = true
      expect(subject.content_security_policy).to eq "script-src 'self' https://js.hsforms.net https://forms.hsforms.com https://www.google.com https://www.gstatic.com;"
    end

    it 'should allow inline scripts, if configured' do
      subject.unsafe_inline_script_allowed = true
      expect(subject.content_security_policy).to eq "script-src 'self' 'unsafe-inline';"
    end

    it 'should allow eval scripts, if configured' do
      subject.unsafe_eval_script_allowed = true
      expect(subject.content_security_policy).to eq "script-src 'self' 'unsafe-eval';"
    end

    it 'should restrict scripts source to self, google analytics and unsafe inline, if google analytics is supported and inline allowed' do
      subject.unsafe_inline_script_allowed = true
      subject.google_analytics_supported = true
      expect(subject.content_security_policy).to eq "script-src 'self' https://www.google-analytics.com https://ssl.google-analytics.com 'unsafe-inline';"
    end
  end

  describe 'redeploy!' do
    it 'should return false if not redeployable and not pending' do
      subject.redeploy_web_image_state = :running
      expect(subject.redeploy!).to eq false
    end

    it 'should call worker redeploy_web_image when redeployable' do
      subject.redeploy_web_image_state = :not_started
      worker = double 'worker'
      allow(subject).to receive(:worker).and_return(worker)
      allow(worker).to receive(:redeploy_web_image)

      subject.redeploy!
      expect(worker).to have_received(:redeploy_web_image)
    end
  end
  describe 'ssl cert handling with certbot' do
    it 'clears a selected certificate when certbot is enabled' do
      subject.ssl_supported = true
      subject.ssl_certbot = true
      subject.ssl_cert_id = BSON::ObjectId.new

      subject.valid?
      expect(subject.ssl_cert_id).to be_nil
    end

    it 'requires a certificate for manual ssl without certbot' do
      subject.ssl_supported = true
      subject.ssl_certbot = false
      subject.ssl_cert = nil

      subject.valid?
      expect(subject.errors[:ssl_cert]).not_to be_empty
    end

    it 'does not require a certificate with certbot' do
      subject.ssl_supported = true
      subject.ssl_certbot = true

      subject.valid?
      expect(subject.errors[:ssl_cert]).to be_empty
    end
  end

  describe '#passenger_log_file' do
    it 'is a file in a directory of root from Debian 13 on' do
      subject.passenger_supported = true
      expect(subject.passenger_log_file('debian-13')).to eq '/var/log/passenger/passenger.log'
      expect(subject.passenger_log_file('debian-14')).to eq '/var/log/passenger/passenger.log'
    end

    it 'is none on older guests and on other systems, which keep the error log' do
      subject.passenger_supported = true
      expect(subject.passenger_log_file('debian-12')).to be_nil
      expect(subject.passenger_log_file('ubuntu-24.04')).to be_nil
      expect(subject.passenger_log_file(nil)).to be_nil
    end

    it 'is none without Passenger' do
      expect(subject.passenger_log_file('debian-13')).to be_nil
    end
  end

end