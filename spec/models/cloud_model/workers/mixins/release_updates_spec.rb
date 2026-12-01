# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Workers::Mixins::ReleaseUpdates do
  let(:host) { double CloudModel::Host }
  let(:guest) { double CloudModel::Guest, host: host, deploy_path: '/var/lib/lxc/test/rootfs' }
  let(:lxc) { double CloudModel::LxdContainer, guest: guest }
  let(:model) { CloudModel::Services::Forgejo.new port: 3000 }
  let(:spec) { model.release_update }
  let(:root) { '/var/lib/lxc/test/rootfs' }
  subject(:worker) { CloudModel::Workers::Services::ForgejoWorker.new lxc, model }

  around do |example|
    before = CloudModel.config.forgejo_unattended
    CloudModel.config.forgejo_unattended = true
    example.run
  ensure
    CloudModel.config.forgejo_unattended = before
  end

  before do
    allow(worker).to receive(:comment_sub_step)
    allow(worker).to receive(:mkdir_p)
    allow(worker).to receive(:render_to_remote)
    allow(host).to receive(:exec!)
    allow(worker).to receive(:chroot).and_return([true, "forgejo-update: installed 15.0.12 (was 15.0.11)\n"])
    worker.instance_variable_set :@host, host
  end

  it 'renders the script and the units through the dotted template paths' do
    script = worker.send(:render, described_class::SCRIPT_TEMPLATE, spec: spec)
    expect(script).to start_with "#!/bin/sh\n"
    expect(script).to include "LINE=15.0\n", "HEALTH_URL=http://127.0.0.1:3000/api/healthz\n"
    service = worker.send(:render, "#{described_class::UNIT_TEMPLATE}.service", spec: spec)
    expect(service).to include 'ExecStart=/usr/local/sbin/forgejo-update', 'Type=oneshot'
    timer = worker.send(:render, "#{described_class::UNIT_TEMPLATE}.timer", spec: spec)
    expect(timer).to include 'OnCalendar=*-*-* 02:30:00 UTC', 'RandomizedDelaySec=30min', 'WantedBy=timers.target'
  end

  it 'installs script and timer into the new root and runs the update there once' do
    expect(worker).to receive(:render_to_remote).with(described_class::SCRIPT_TEMPLATE, "#{root}/usr/local/sbin/forgejo-update", 0755, spec: spec)
    expect(worker).to receive(:render_to_remote).with("#{described_class::UNIT_TEMPLATE}.service", "#{root}/etc/systemd/system/forgejo-update.service", 0644, spec: spec)
    expect(worker).to receive(:render_to_remote).with("#{described_class::UNIT_TEMPLATE}.timer", "#{root}/etc/systemd/system/forgejo-update.timer", 0644, spec: spec)
    expect(host).to receive(:exec!).with(%r{ln -sf /etc/systemd/system/forgejo-update.timer #{root}/etc/systemd/system/timers.target.wants/}, anything)
    expect(worker).to receive(:chroot).with(root, '/usr/local/sbin/forgejo-update --install-only')
    expect(worker).to receive(:comment_sub_step).with('forgejo-update: installed 15.0.12 (was 15.0.11)')
    expect(worker.write_release_update(spec)).to be true
  end

  it 'does not fail the deploy when the update fails' do
    allow(worker).to receive(:chroot).and_return([false, "forgejo-update: no release of line 15.0 in https://codeberg.org/…\n"])
    expect(worker).to receive(:comment_sub_step).with(/not updated, the nightly run retries: forgejo-update: no release/)
    expect(worker.write_release_update(spec)).to be true
  end

  it 'does nothing for a pinned release' do
    expect(worker).not_to receive(:render_to_remote)
    expect(worker.write_release_update(nil)).to be false
  end

  it 'does nothing while switched off' do
    CloudModel.config.forgejo_unattended = false
    expect(worker).not_to receive(:render_to_remote)
    expect(worker).not_to receive(:chroot)
    expect(worker.write_release_update(spec)).to be false
  end
end
