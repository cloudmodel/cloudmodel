# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Monitoring::Services::MailChecks do
  let(:host) { double CloudModel::Host, name: 'testhost' }
  let(:guest) { double CloudModel::Guest, host: host }
  let(:service) { double CloudModel::Services::Mail, guest: guest, reputation_due?: false }
  subject { CloudModel::Monitoring::Services::MailChecks.new service, skip_header: true }

  before do
    allow(subject).to receive(:puts)
    allow(subject).to receive(:do_check_for_errors_on)
    allow(subject).to receive(:do_check)
    allow(subject).to receive(:do_check_value)
    allow(subject).to receive(:do_check_above_value)
  end

  it { expect(subject).to be_a CloudModel::Monitoring::Services::BaseChecks }

  describe 'check' do
    it 'should check the ports and stop there when they do not answer' do
      data = { key: :not_reachable, error: 'No answer on smtp (25)', severity: :critical }
      allow(subject).to receive(:data).and_return data
      subject.check
      expect(subject).to have_received(:do_check_for_errors_on).with(data, not_reachable: 'service reachable')
      expect(subject).not_to have_received(:do_check)
      expect(subject).not_to have_received(:do_check_value)
    end

    it 'should check nothing more of a guest that could not be asked' do
      allow(subject).to receive(:data).and_return(healthy: true)
      subject.check
      expect(subject).not_to have_received(:do_check)
      expect(subject).not_to have_received(:do_check_value)
      expect(subject).not_to have_received(:do_check_above_value)
    end

    it 'should be critical about units that do not run and a filter that does not answer' do
      allow(subject).to receive(:data).and_return(healthy: true, 'units_down' => %w[rspamd], 'filter' => { 'up' => false })
      subject.check
      expect(subject).to have_received(:do_check).with(:units_down, 'Units running', { critical: true }, message: 'Not running: rspamd', value: 'rspamd')
      expect(subject).to have_received(:do_check).with(:filter_down, 'Filter answers', { critical: true }, message: /unchecked and unsigned/)
    end

    it 'should be content with running units and an answering filter' do
      allow(subject).to receive(:data).and_return(healthy: true, 'units_down' => [], 'filter' => { 'up' => true })
      subject.check
      expect(subject).to have_received(:do_check).with(:units_down, 'Units running', { critical: false }, anything)
      expect(subject).to have_received(:do_check).with(:filter_down, 'Filter answers', { critical: false }, anything)
    end

    it 'should warn while a server with Let\'s Encrypt still shows its own certificate, and say nothing without' do
      allow(subject).to receive(:data).and_return(healthy: true, 'certificate_days' => 800, 'certificate_waiting' => true)
      subject.check
      expect(subject).to have_received(:do_check).with(:certificate_waiting, "Certificate comes from Let's Encrypt", { warning: true }, hash_including(:message))
    end

    it 'should not ask where the certificate comes from for a chosen one' do
      allow(subject).to receive(:data).and_return(healthy: true, 'certificate_days' => 80)
      subject.check
      expect(subject).not_to have_received(:do_check).with(:certificate_waiting, any_args)
    end

    it 'should watch the mail that waits, the signatures, the certificate and the delivery probe' do
      allow(subject).to receive(:data).and_return(healthy: true, 'queue' => { 'size' => 9, 'deferred' => 7, 'oldest' => 60 },
                                                  'signatures_age' => 172_800, 'certificate_days' => 12, 'probe_age' => 700)
      subject.check
      expect(subject).to have_received(:do_check_value).with(:queue_deferred, 7, { warning: 50, critical: 500 }, name: 'Mail waiting for another try')
      expect(subject).to have_received(:do_check_value).with(:signatures_age, 2.0, { warning: 3, critical: 7 }, name: 'Age of the virus signatures', unit: ' days')
      expect(subject).to have_received(:do_check_above_value).with(:certificate_days, 12, { fatal: 0, critical: 7, warning: 21 }, name: 'Days the certificate is still good', unit: ' days')
      expect(subject).to have_received(:do_check_value).with(:probe_age, 700, { warning: 1800, critical: 3600 }, hash_including(name: 'Delivery probe'))
    end

    it 'should warn when servers could not deliver to us over TLS' do
      allow(subject).to receive(:data).and_return(healthy: true, 'reports' => { 'tls_failed' => 2, 'dmarc_failed' => 7 })
      subject.check
      expect(subject).to have_received(:do_check_value).with(:tls_failed, 2, { warning: 0 }, name: 'Deliveries to us that failed over TLS (7 days)')
    end

    it 'should take a probe that never arrived for one that is long overdue' do
      allow(subject).to receive(:data).and_return(healthy: true, 'probe_age' => -1)
      subject.check
      expect(subject).to have_received(:do_check_value).with(:probe_age, 3601, { warning: 1800, critical: 3600 }, anything)
    end

    it 'should warn about a sending address without the name of the server and be critical about a block list' do
      allow(subject).to receive(:data).and_return(healthy: true, 'reputation' => { 'reverse_name' => 'static.example.net', 'confirmed' => false, 'listed' => %w[bl.spamcop.net] })
      subject.check
      expect(subject).to have_received(:do_check).with(:reverse_dns, anything, { warning: true }, message: /resolves to static.example.net/, value: 'static.example.net')
      expect(subject).to have_received(:do_check).with(:blocklisted, anything, { critical: true }, message: 'Listed on bl.spamcop.net', value: 'bl.spamcop.net')
    end
  end

  describe 'storage' do
    it 'should be critical about mail that lies in the container, and ask no more' do
      allow(subject).to receive(:data).and_return(healthy: true, 'storage' => { 'volume' => false, 'backups' => false })
      subject.check
      expect(subject).to have_received(:do_check).with(:mail_volume, anything, { critical: true }, hash_including(:message))
      expect(subject).not_to have_received(:do_check).with(:mail_backups, any_args)
    end

    it 'should warn about a mail volume without backups' do
      allow(subject).to receive(:data).and_return(healthy: true, 'storage' => { 'volume' => true, 'backups' => false })
      subject.check
      expect(subject).to have_received(:do_check).with(:mail_volume, anything, { critical: false }, anything)
      expect(subject).to have_received(:do_check).with(:mail_backups, anything, { warning: true }, anything)
    end

    it 'should be content with a volume that has backups' do
      allow(subject).to receive(:data).and_return(healthy: true, 'storage' => { 'volume' => true, 'backups' => true })
      subject.check
      expect(subject).to have_received(:do_check).with(:mail_backups, anything, { warning: false }, anything)
    end
  end

  describe 'tls policy' do
    it 'should say nothing without a policy' do
      allow(subject).to receive(:data).and_return(healthy: true, 'reputation' => { 'confirmed' => true, 'listed' => [] })
      expect(subject).not_to receive(:do_check).with(:tls_policy, any_args)
      allow(subject).to receive(:do_check)
      subject.check
    end

    it 'should warn about domains whose policy is not served' do
      allow(subject).to receive(:data).and_return(healthy: true, 'reputation' => { 'confirmed' => true, 'listed' => [], 'policy_failed' => %w[example.org] })
      allow(subject).to receive(:do_check)
      expect(subject).to receive(:do_check).with(:tls_policy, anything, { warning: true }, hash_including(value: 'example.org'))
      subject.check
    end

    it 'should be content when every policy is served' do
      allow(subject).to receive(:data).and_return(healthy: true, 'reputation' => { 'confirmed' => true, 'listed' => [], 'policy_failed' => [] })
      allow(subject).to receive(:do_check)
      expect(subject).to receive(:do_check).with(:tls_policy, anything, { warning: false }, anything)
      subject.check
    end
  end

  describe 'check_reputation' do
    it 'should leave the DNS alone while no look is due' do
      expect(service).not_to receive(:check_reputation!)
      subject.check_reputation
    end

    it 'should look when due and say what it found' do
      allow(service).to receive(:reputation_due?).and_return true
      expect(service).to receive(:check_reputation!).and_return('reverse_name' => 'mail.example.com', 'confirmed' => true, 'listed' => [])
      subject.check_reputation
      expect(subject).to have_received(:puts).with(/sending address: mail.example.com, 0 block list\(s\)/)
    end

    it 'should not fail the check when the look fails' do
      allow(service).to receive(:reputation_due?).and_return true
      allow(service).to receive(:check_reputation!).and_raise 'no resolver'
      expect { subject.check_reputation }.not_to raise_error
      expect(subject).to have_received(:puts).with(/Failed to look up the sending address: RuntimeError: no resolver/)
    end
  end

  describe 'sample_metrics' do
    it 'should record the counters, not names and lists' do
      allow(subject).to receive(:data).and_return(healthy: true, 'queue' => { 'size' => 3, 'deferred' => 1, 'oldest' => 9 }, 'filter' => { 'up' => true, 'scanned' => 40 },
                                                  'units_down' => %w[rspamd], 'certificate_days' => 30, 'reputation' => { 'listed' => [] })
      expect(subject.sample_metrics).to eq('queue.size' => 3.0, 'queue.deferred' => 1.0, 'queue.oldest' => 9.0, 'filter.up' => 1.0, 'filter.scanned' => 40.0, 'certificate_days' => 30.0)
    end
  end
end
