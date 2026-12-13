# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Workers::Components::RspamdComponentWorker do
  let(:template) { double 'template', arch: 'amd64' }
  let(:host) { double CloudModel::Host }
  subject { CloudModel::Workers::Components::RspamdComponentWorker.new template, host }

  it { expect(subject).to be_a CloudModel::Workers::Components::BaseComponentWorker }

  it 'should install rspamd and the Redis it keeps its data in' do
    expect(subject).to receive(:chroot!).with('/tmp/build', 'apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install rspamd redis-server -y', anything)
    subject.build '/tmp/build'
  end
end
