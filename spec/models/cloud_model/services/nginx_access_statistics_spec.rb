# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Services::Nginx do
  let(:host) { double CloudModel::Host, lxc_path: '/usr/bin/lxc' }
  let(:guest) { Factory :guest }
  let(:container) { double CloudModel::LxdContainer, name: 'web-1' }
  let(:agent) { 'Mozilla/5.0 (X11; Linux x86_64; rv:142.0) Gecko/20100101 Firefox/142.0' }
  let(:now) { Time.utc(2026, 12, 7, 15, 0) }
  subject { guest.services.create!({name: 'nginx', access_statistics: true, access_trap_paths: '/wp-login.php'}, CloudModel::Services::Nginx) }

  def line day, ip, target, method: 'GET', status: 200
    %('#{ip}--[#{day}/Dec/2026:10:00:00 +0000]"#{method} #{target} HTTP/2.0"''#{status}100"-"''"#{agent}""-"')
  end

  before do
    allow(guest).to receive(:host).and_return host
    allow(guest).to receive(:current_lxd_container).and_return container
    allow(subject).to receive(:guest).and_return guest
    allow(CloudModel::AccessLog::CountryDatabase).to receive(:local).and_return nil
    allow(CloudModel::Services::Nginx).to receive(:guest_country_database).and_return nil
  end

  it { expect(subject).to have_field(:access_statistics).of_type(Mongoid::Boolean).with_default_value_of(false) }
  it { expect(subject).to have_field(:access_statistics_hosts).of_type(Array).with_default_value_of([]) }
  it { expect(subject).to have_field(:access_statistics_ignored_addresses).of_type(Array).with_default_value_of([]) }
  it { expect(subject).to have_field(:access_trap_paths).of_type(Array).with_default_value_of([]) }
  it { expect(subject).to have_field(:access_trap_params).of_type(Array).with_default_value_of([]) }
  it { expect(subject).to have_field(:access_statistics_collected_at).of_type(Time) }

  it 'should take its lists from comma or space separated text' do
    subject.access_trap_paths = ' /wp-login.php, /xmlrpc.php  /wp-login.php '
    subject.access_statistics_ignored_addresses = ['203.0.113.1 ', '']

    expect(subject.access_trap_paths).to eq %w(/wp-login.php /xmlrpc.php)
    expect(subject.access_statistics_ignored_addresses).to eq %w(203.0.113.1)
  end

  describe 'access_statistics_due?' do
    it 'should be due when switched on and never or long ago collected' do
      expect(subject.access_statistics_due?(now: now)).to eq true
      subject.access_statistics_collected_at = now - 2.hours
      expect(subject.access_statistics_due?(now: now)).to eq true
      subject.access_statistics_collected_at = now - 10.minutes
      expect(subject.access_statistics_due?(now: now)).to eq false
    end

    it 'should never be due when switched off' do
      subject.access_statistics = false
      expect(subject.access_statistics_due?(now: now)).to eq false
    end
  end

  describe 'access_site_hosts' do
    it 'should be the guest names unless the service names its own' do
      allow(guest).to receive(:external_hostname).and_return 'web.example.com'
      allow(guest).to receive(:external_alt_names).and_return ['www.example.com']
      expect(subject.access_site_hosts).to eq %w(web.example.com www.example.com)

      subject.access_statistics_hosts = %w(example.com)
      expect(subject.access_site_hosts).to eq %w(example.com)
    end
  end

  describe 'collect_access_statistics!' do
    let(:log) do
      [line('06', '203.0.113.1', '/'), line('06', '203.0.113.1', '/css/site.css'),
       line('07', '203.0.113.2', '/wp-login.php', method: 'POST'), line('07', '203.0.113.3', '/'), line('07', '203.0.113.3', '/js/site.js')].join("\n")
    end

    it 'should read all logs the first time, quietly, and store a statistic per day and the trap clients' do
      expect(host).to receive(:exec).with(
        "/usr/bin/lxc exec web-1 -- sh -c zcat\\ -f\\ /var/log/nginx/access.log\\*\\ 2\\>/dev/null\\ \\|\\ tail\\ -n\\ 1000000", quiet: true
      ).and_return [true, log]

      # the trap clients of a day are only kept while they are young enough
      Timecop.freeze(now) { expect(subject.collect_access_statistics!(now: now)).to eq [Date.new(2026, 12, 6), Date.new(2026, 12, 7)] }

      yesterday, today = CloudModel::AccessStatistic.for_services([subject]).order(date: 1).to_a
      expect(yesterday.attributes.values_at('requests', 'visits', 'page_views', 'complete')).to eq [2, 1, 1, true]
      expect(today.attributes.values_at('requests', 'visits', 'complete')).to eq [3, 1, false]
      expect(today.trap).to include 'hits' => 1, 'addresses' => 1, 'posts' => 1
      expect(today.guest).to eq guest
      expect(CloudModel::AccessProbe.for_services([subject]).map { |probe| [probe.date, probe.address] }).to eq [[Date.new(2026, 12, 7), '203.0.113.2']]
      expect(subject.access_statistics_collected_at).to eq now
      expect(guest.reload.services.first.access_statistics_collected_at).to eq now
    end

    it 'should read only the running log and the one before from then on' do
      subject.access_statistics_collected_at = now - 1.hour
      expect(host).to receive(:exec).with(a_string_including('access.log.1\\ /var/log/nginx/access.log\\ 2'), quiet: true).and_return [true, log]

      subject.collect_access_statistics! now: now
    end

    it 'should read all logs again when asked to' do
      subject.access_statistics_collected_at = now - 1.hour
      expect(host).to receive(:exec).with(a_string_including('access.log\\*'), quiet: true).and_return [true, '']

      expect(subject.collect_access_statistics!(full: true, now: now)).to eq []
    end

    it 'should leave ignored addresses out' do
      subject.access_statistics_ignored_addresses = %w(203.0.113.3)
      allow(host).to receive(:exec).and_return [true, log]

      subject.collect_access_statistics! now: now

      expect(CloudModel::AccessStatistic.find_by(date: Date.new(2026, 12, 7)).visits).to eq 0
    end

    it 'should store nothing when the log cannot be read' do
      allow(host).to receive(:exec).and_return [false, 'no such container']

      expect(subject.collect_access_statistics!(now: now)).to be_nil
      expect(CloudModel::AccessStatistic.count).to eq 0
      expect(subject.access_statistics_collected_at).to be_nil
    end
  end

  describe 'self.guest_country_database' do
    before { allow(CloudModel::Services::Nginx).to receive(:guest_country_database).and_call_original }

    it 'should read the country files from the guest once' do
      leaf = ->(code) { n = CloudModel::AccessLog::CountryDatabase::COUNTRIES.index(code) + CloudModel::AccessLog::CountryDatabase::COUNTRY_BEGIN; [n & 0xFF, (n >> 8) & 0xFF, (n >> 16) & 0xFF].pack('C3') }
      expect(host).to receive(:exec).with('/usr/bin/lxc exec web-1 -- base64 /usr/share/GeoIP/GeoIP.dat', quiet: true).once.and_return [true, [leaf.('DE') + leaf.('US')].pack('m')]
      expect(host).to receive(:exec).with('/usr/bin/lxc exec web-1 -- base64 /usr/share/GeoIP/GeoIPv6.dat', quiet: true).once.and_return [false, '']

      database = CloudModel::Services::Nginx.guest_country_database guest
      expect(database.country('10.0.0.1')).to eq 'DE'
      expect(CloudModel::Services::Nginx.guest_country_database(guest)).to equal database
    end

    it 'should be nil for a guest without the files' do
      allow(host).to receive(:exec).and_return [false, '']
      expect(CloudModel::Services::Nginx.guest_country_database(guest, now: Time.now + 2.days)).to be_nil
    end
  end
end
