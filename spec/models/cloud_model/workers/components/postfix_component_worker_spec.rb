# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Workers::Components::PostfixComponentWorker do
  let(:template) { double 'template', arch: 'amd64' }
  let(:host) { double CloudModel::Host }
  subject { CloudModel::Workers::Components::PostfixComponentWorker.new template, host }

  it { expect(subject).to be_a CloudModel::Workers::Components::BaseComponentWorker }

  it 'should install postfix without a configuration of the package and without asking' do
    expect(subject).to receive(:chroot!).with('/tmp/build', "echo 'postfix postfix/main_mailer_type select No configuration' | debconf-set-selections", anything).ordered
    expect(subject).to receive(:chroot!).with('/tmp/build', 'apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install postfix openssl ca-certificates -y', anything).ordered
    subject.build '/tmp/build'
  end
end
