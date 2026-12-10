# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Services::Jitsi do
  it { expect(subject).to be_a CloudModel::Services::Base }

  it { expect(subject).to have_field(:port).of_type(Integer).with_default_value_of 10000 }
  it { expect(subject).to have_field(:videobridge_port).of_type(Integer).with_default_value_of 9090 }
  it { expect(subject).to have_field(:stun_port).of_type(Integer).with_default_value_of 3478 }
  it { expect(subject).to have_field(:turn_port).of_type(Integer).with_default_value_of 5349 }

  it { expect(subject).to have_field(:lobby_autostart).of_type(Mongoid::Boolean).with_default_value_of false }
  it { expect(subject).to have_field(:own_stun_server).of_type(Mongoid::Boolean).with_default_value_of false }
  it { expect(subject).to have_field(:oidc_auto_discovery_url).of_type(String).with_default_value_of nil }
  it { expect(subject).to have_field(:oidc_client_id).of_type(String).with_default_value_of nil }
  it { expect(subject).to have_field(:oidc_client_secret).of_type(String).with_default_value_of nil }
  it { expect(subject).to have_field(:oidc_scopes).of_type(String).with_default_value_of 'openid profile email' }
  it { expect(subject).to have_field(:oidc_token_lifetime).of_type(Integer).with_default_value_of 8 * 3600 }

  describe 'custom_theme' do
    it 'parses a JSON object and rejects anything else' do
      subject.custom_theme_json = '{"palette": {"ui01": "#1e2a35"}}'
      expect(subject.custom_theme).to eq('palette' => {'ui01' => '#1e2a35'})
      subject.valid?
      expect(subject.errors[:custom_theme_json]).to be_empty
      ['[1]', '{nope'].each do |bad|
        subject.custom_theme_json = bad
        expect(subject.custom_theme).to be_nil
        subject.valid?
        expect(subject.errors[:custom_theme_json]).not_to be_empty
      end
    end
  end

  describe 'oidc?' do
    it 'needs a discovery URL and a client id' do
      expect(subject.oidc?).to eq false
      subject.oidc_auto_discovery_url = 'https://id.example.com/.well-known/openid-configuration'
      expect(subject.oidc?).to eq false
      subject.oidc_client_id = 'client'
      expect(subject.oidc?).to eq true
    end
  end

  describe 'restricted_room_creation?' do
    it 'is on with a secure domain or with OIDC login' do
      expect(subject.restricted_room_creation?).to eq false
      expect(described_class.new(secure_domain: true).restricted_room_creation?).to eq true
      expect(described_class.new(oidc_auto_discovery_url: 'https://id.example.com/d', oidc_client_id: 'c').restricted_room_creation?).to eq true
    end
  end

  describe 'validation' do
    it 'accepts only an https discovery URL' do
      subject.oidc_auto_discovery_url = 'http://id.example.com/.well-known/openid-configuration'
      subject.valid?
      expect(subject.errors[:oidc_auto_discovery_url]).not_to be_empty
      subject.oidc_auto_discovery_url = 'https://id.example.com/.well-known/openid-configuration'
      subject.valid?
      expect(subject.errors[:oidc_auto_discovery_url]).to be_empty
    end

    it 'keeps the token lifetime between five minutes and a week' do
      subject.oidc_token_lifetime = 60
      subject.valid?
      expect(subject.errors[:oidc_token_lifetime]).not_to be_empty
      subject.oidc_token_lifetime = 3600
      subject.valid?
      expect(subject.errors[:oidc_token_lifetime]).to be_empty
    end
  end

  describe 'kind' do
    it 'should return :jitsi' do
      expect(subject.kind).to eq :jitsi
    end
  end

  describe 'allow_public_service?' do
    it 'should allow public exposure' do
      expect(subject.allow_public_service?).to eq true
    end
  end

  describe 'components_needed' do
    it 'should require jitsi component' do
      expect(subject.components_needed).to eq [:jitsi]
    end
  end

  describe 'used_ports' do
    it 'should return media, videobridge, stun and turn ports' do
      expect(subject.used_ports).to eq [
        [10000, :udp],
        [9090, :tcp],
        [3478, :udp],
        [5349, :tcp]
      ]
    end

    it 'should reflect custom port values' do
      subject.port = 20000
      subject.videobridge_port = 8080
      subject.stun_port = 3479
      subject.turn_port = 5350

      expect(subject.used_ports).to eq [
        [20000, :udp],
        [8080, :tcp],
        [3479, :udp],
        [5350, :tcp]
      ]
    end
  end

  describe 'service_status' do
    let(:guest) { double CloudModel::Guest, private_address: '10.0.0.6' }
    before { allow(subject).to receive(:guest).and_return guest }

    let(:stats_body) do
      '{"bridge_selector":{"operational_bridge_count":1,"bridge_count":1,"lost_bridges":0},' \
      '"conferences":2,"participants":5,"largest_conference":3,' \
      '"total_conferences_created":38,"total_participants":78,' \
      '"participant_notifications":{"ice_failed":0},"bridge_failures":{"bridges_removed":0},' \
      '"threads":27,"version":"1.0.1066"}'
    end

    it 'reports bridge/conference metrics from Jicofo stats and videobridge liveness' do
      allow(subject).to receive(:monitoring_tcp_open?).and_return true
      allow(subject).to receive(:monitoring_http_get).and_return(double code: '200', body: stats_body)

      status = subject.service_status
      expect(status['operational_bridges']).to eq 1
      expect(status['videobridge_up']).to eq 1
      expect(status['conferences']).to eq 2
      expect(status['ice_failed']).to eq 0
      expect(status['version']).to eq '1.0.1066'
    end

    it 'takes the unit running in the guest for the videobridge when its port only listens on loopback' do
      allow(subject).to receive(:monitoring_tcp_open?).and_return false
      allow(subject).to receive(:monitoring_http_get).and_return(double code: '200', body: stats_body)
      expect(guest).to receive(:exec).with('systemctl is-active jitsi-videobridge2').and_return [true, "active\n"]
      expect(subject.service_status['videobridge_up']).to eq 1
    end

    it 'reports the videobridge down when neither the port answers nor the unit runs' do
      allow(subject).to receive(:monitoring_tcp_open?).and_return false
      allow(subject).to receive(:monitoring_http_get).and_return(double code: '200', body: stats_body)
      allow(guest).to receive(:exec).with('systemctl is-active jitsi-videobridge2').and_return [false, "inactive\n"]
      expect(subject.service_status['videobridge_up']).to eq 0
    end

    it 'returns a critical not_reachable error when Jicofo is down' do
      allow(subject).to receive(:monitoring_tcp_open?).and_return false
      allow(subject).to receive(:monitoring_http_get).and_raise Errno::ECONNREFUSED
      allow(guest).to receive(:exec).and_return [false, '']
      expect(subject.service_status[:key]).to eq :not_reachable
    end

    it 'reads the stats inside the guest when Jicofo only listens on loopback' do
      allow(subject).to receive(:monitoring_tcp_open?).and_return true
      allow(subject).to receive(:monitoring_http_get).and_raise Errno::ECONNREFUSED
      expect(guest).to receive(:exec).with('curl -s -f -m 5 http://127.0.0.1:8888/stats').and_return [true, stats_body]
      status = subject.service_status
      expect(status['operational_bridges']).to eq 1
      expect(status['conferences']).to eq 2
    end

    it 'warns when the Jicofo stats endpoint returns non-200' do
      allow(subject).to receive(:monitoring_tcp_open?).and_return true
      allow(subject).to receive(:monitoring_http_get).and_return(double code: '404', body: '')
      expect(subject.service_status[:key]).to eq :no_jicofo_stats
    end
  end
end
