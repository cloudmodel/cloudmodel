# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Monitoring::Services::MailChecks do
  let(:host) { double CloudModel::Host, name: 'testhost' }
  let(:guest) { double CloudModel::Guest, host: host }
  let(:service) { double CloudModel::Services::Mail, guest: guest }
  subject { CloudModel::Monitoring::Services::MailChecks.new service, skip_header: true }

  it { expect(subject).to be_a CloudModel::Monitoring::Services::BaseChecks }

  it 'should check whether the mail server is reachable' do
    test_data = {healthy: true}
    allow(subject).to receive(:data).and_return test_data
    allow(subject).to receive(:do_check_for_errors_on)

    subject.check

    expect(subject).to have_received(:do_check_for_errors_on).with(test_data, {
        not_reachable: 'service reachable'
    })
  end
end
