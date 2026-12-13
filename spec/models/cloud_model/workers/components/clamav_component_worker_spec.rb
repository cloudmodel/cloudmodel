# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Workers::Components::ClamavComponentWorker do
  let(:template) { double 'template', arch: 'amd64' }
  let(:host) { double CloudModel::Host }
  subject { CloudModel::Workers::Components::ClamavComponentWorker.new template, host }

  it { expect(subject).to be_a CloudModel::Workers::Components::BaseComponentWorker }

  it 'should install ClamAV and fetch the signatures the daemon needs to start' do
    expect(subject).to receive(:chroot!).with('/tmp/build', 'apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install clamav-daemon clamav-freshclam -y', anything).ordered
    expect(subject).to receive(:chroot!).with('/tmp/build', 'freshclam --quiet', anything).ordered
    subject.build '/tmp/build'
  end
end
