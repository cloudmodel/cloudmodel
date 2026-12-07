# encoding: UTF-8

require 'spec_helper'

describe CloudModel::AccessProbe do
  it { expect(subject).to belong_to(:guest).of_type CloudModel::Guest }
  it { expect(subject).to have_field(:service_id).of_type(BSON::ObjectId) }
  it { expect(subject).to have_field(:date).of_type(Date) }
  it { expect(subject).to have_field(:address).of_type(String) }
  it { expect(subject).to have_field(:expires_at).of_type(Time) }

  it 'should expire through a TTL index' do
    ttl = CloudModel::AccessProbe.index_specifications.find { |spec| spec.key == {expires_at: 1} }
    expect(ttl.options[:expire_after]).to eq 0
  end

  describe 'self.store!' do
    let(:guest) { Factory :guest }
    let(:service) { double CloudModel::Services::Nginx, id: BSON::ObjectId.new, guest: guest }
    let(:date) { Date.current - 1 }
    let(:client) do
      {address: '203.0.113.2', country: 'PH', requests: 3, hits: 2, posts: 1, endpoints: [{name: '/wp-login.php', requests: 2}],
       client: 'curl', first_at: Time.now.utc - 1.day, last_at: Time.now.utc - 1.day}
    end

    it 'should store the clients of a day, to expire after the retention' do
      CloudModel::AccessProbe.store! service, date, [client]

      probe = CloudModel::AccessProbe.first
      expect(probe.attributes.values_at('address', 'country', 'requests', 'hits', 'posts', 'client')).to eq ['203.0.113.2', 'PH', 3, 2, 1, 'curl']
      expect(probe.endpoints).to eq [{'name' => '/wp-login.php', 'requests' => 2}]
      expect(probe.date).to eq date
      expect(probe.guest).to eq guest
      expect(probe.expires_at).to eq date.to_time(:utc) + 1.day + CloudModel.config.access_probe_retention
    end

    it 'should replace the day when counted again' do
      CloudModel::AccessProbe.store! service, date, [client, client.merge(address: '203.0.113.3')]
      CloudModel::AccessProbe.store! service, date, [client]

      expect(CloudModel::AccessProbe.for_services([service]).map(&:address)).to eq ['203.0.113.2']
    end

    it 'should not store a day whose retention is over' do
      CloudModel::AccessProbe.store! service, Date.current - 30, [client]

      expect(CloudModel::AccessProbe.count).to eq 0
    end

    it 'should keep the busiest clients only' do
      stub_const 'CloudModel::AccessProbe::LIMIT', 1
      CloudModel::AccessProbe.store! service, date, [client, client.merge(address: '203.0.113.3')]

      expect(CloudModel::AccessProbe.count).to eq 1
    end
  end
end
