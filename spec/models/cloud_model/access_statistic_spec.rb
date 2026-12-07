# encoding: UTF-8

require 'spec_helper'

describe CloudModel::AccessStatistic do
  it { expect(subject).to belong_to(:guest).of_type CloudModel::Guest }
  it { expect(subject).to have_field(:service_id).of_type(BSON::ObjectId) }
  it { expect(subject).to have_field(:date).of_type(Date) }
  it { expect(subject).to have_field(:complete).of_type(Mongoid::Boolean).with_default_value_of(false) }
  it { expect(subject).to have_field(:requests).of_type(Integer).with_default_value_of(0) }
  it { expect(subject).to have_field(:visits).of_type(Integer).with_default_value_of(0) }
  it { expect(subject).to have_field(:page_views).of_type(Integer).with_default_value_of(0) }
  it { expect(subject).to have_field(:kinds).of_type(Hash) }
  it { expect(subject).to have_field(:pages).of_type(Array) }
  it { expect(subject).to have_field(:trap).of_type(Hash) }

  it 'should have one record per service and day' do
    index = CloudModel::AccessStatistic.index_specifications.find { |spec| spec.key == {service_id: 1, date: 1} }
    expect(index.options[:unique]).to eq true
  end

  describe 'self.store!' do
    let(:guest) { Factory :guest }
    let(:service) { double CloudModel::Services::Nginx, id: BSON::ObjectId.new, guest: guest }
    let(:date) { Date.new(2026, 12, 6) }
    let(:data) { {requests: 10, visits: 2, page_views: 3, kinds: {'visitor' => 5}, pages: [{path: '/a.b/', views: 3, visits: 2}]} }

    it 'should store a day with string keys' do
      statistic = CloudModel::AccessStatistic.store! service, date, data, complete: true

      statistic.reload
      expect(statistic.attributes.values_at('requests', 'visits', 'page_views', 'complete')).to eq [10, 2, 3, true]
      expect(statistic.pages).to eq [{'path' => '/a.b/', 'views' => 3, 'visits' => 2}]
      expect(statistic.guest).to eq guest
      expect(statistic.service_id).to eq service.id
    end

    it 'should replace the day when counted again' do
      CloudModel::AccessStatistic.store! service, date, data, complete: false
      CloudModel::AccessStatistic.store! service, date, data.merge(requests: 20, visits: 4), complete: true

      expect(CloudModel::AccessStatistic.count).to eq 1
      expect(CloudModel::AccessStatistic.first.attributes.values_at('requests', 'visits', 'complete')).to eq [20, 4, true]
    end

    it 'should keep a stored day that was counted from more of the log' do
      CloudModel::AccessStatistic.store! service, date, data, complete: true

      expect(CloudModel::AccessStatistic.store!(service, date, data.merge(requests: 4, visits: 1), complete: true)).to be_nil
      expect(CloudModel::AccessStatistic.first.visits).to eq 2
    end
  end

  describe 'scopes' do
    it 'should select by services and days' do
      guest = Factory :guest
      first, second = Array.new(2) { double CloudModel::Services::Nginx, id: BSON::ObjectId.new, guest: guest }
      CloudModel::AccessStatistic.store! first, Date.new(2026, 12, 5), {requests: 1}, complete: true
      CloudModel::AccessStatistic.store! first, Date.new(2026, 12, 7), {requests: 2}, complete: true
      CloudModel::AccessStatistic.store! second, Date.new(2026, 12, 7), {requests: 3}, complete: true

      expect(CloudModel::AccessStatistic.for_services([first]).in_days(Date.new(2026, 12, 6), Date.new(2026, 12, 7)).map(&:requests)).to eq [2]
      expect(CloudModel::AccessStatistic.for_services([first, second]).count).to eq 3
    end
  end
end
