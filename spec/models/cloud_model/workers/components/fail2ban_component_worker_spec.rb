# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Workers::Components::Fail2banComponentWorker do
  let(:template) { double 'template', arch: 'amd64' }
  let(:host) { double CloudModel::Host }
  subject { CloudModel::Workers::Components::Fail2banComponentWorker.new template, host }

  it { expect(subject).to be_a CloudModel::Workers::Components::BaseComponentWorker }

  it 'should install fail2ban with nftables and the journal reader' do
    expect(subject).to receive(:chroot!).with('/tmp/build', 'apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install fail2ban nftables python3-systemd -y', anything)
    subject.build '/tmp/build'
  end
end
