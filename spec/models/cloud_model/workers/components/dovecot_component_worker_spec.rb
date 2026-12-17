# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Workers::Components::DovecotComponentWorker do
  let(:template) { double 'template', arch: 'amd64' }
  let(:host) { double CloudModel::Host }
  subject { CloudModel::Workers::Components::DovecotComponentWorker.new template, host }

  it { expect(subject).to be_a CloudModel::Workers::Components::BaseComponentWorker }

  it 'should install dovecot and create the user that owns the mailboxes' do
    expect(subject).to receive(:chroot!).with('/tmp/build', 'apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install dovecot-imapd dovecot-lmtpd dovecot-sieve dovecot-managesieved -y', anything).ordered
    expect(subject).to receive(:chroot!).with('/tmp/build', 'getent group vmail || groupadd -g 5000 vmail', anything).ordered
    expect(subject).to receive(:chroot!).with('/tmp/build', %r{\Agetent passwd vmail \|\| useradd -u 5000 -g 5000 -d /var/vmail -M -s /usr/sbin/nologin }, anything).ordered
    expect(subject).to receive(:chroot!).with('/tmp/build', 'mkdir -p /var/vmail && chown vmail:vmail /var/vmail && chmod 750 /var/vmail', anything).ordered
    subject.build '/tmp/build'
  end
end
