require 'spec_helper'

describe CloudModel::Workers::Services::BaseWorker do
  let(:host) {double CloudModel::Host, lxc_bin: 'lxc', lxc_path: '/usr/bin/lxc', virtualizer_dir: '/var/lib/lxd'}
  let(:guest) {double CloudModel::Guest, host: host, deploy_path: '/var/lib/lxc/test/rootfs'}
  let(:lxc) {double CloudModel::LxdContainer, guest: guest}
  let(:model) {double 'ServiceModel', class: CloudModel::Services::Ssh}
  subject {CloudModel::Workers::Services::BaseWorker.new lxc, model}

  before do
    allow(subject).to receive(:comment_sub_step)
    allow(subject).to receive(:mkdir_p)
    allow(subject).to receive(:render_to_remote)
    allow(host).to receive(:exec)
  end

  describe 'auto_start' do
    it 'should add service to runlevel default' do
      expect(host).to receive(:exec).with("ln -sf /lib/systemd/system/ssh.service /var/lib/lxc/test/rootfs/etc/systemd/system/multi-user.target.wants/")
      subject.auto_start
    end

    it 'should comment the sub step' do
      expect(subject).to receive(:comment_sub_step).with("Add SSH Service to runlevel default")
      subject.auto_start
    end

    it 'should not write restart drop-in when auto_restart is false' do
      allow(subject).to receive(:auto_restart).and_return(false)
      expect(subject).not_to receive(:render_to_remote).with("/cloud_model/support/etc/systemd/unit.d/restart.conf", anything, anything)
      subject.auto_start
    end

    it 'should write restart drop-in when auto_restart is true' do
      allow(subject).to receive(:auto_restart).and_return(true)
      expect(subject).to receive(:mkdir_p).with(subject.overlay_path)
      expect(subject).to receive(:render_to_remote).with("/cloud_model/support/etc/systemd/unit.d/restart.conf", "#{subject.overlay_path}/restart.conf", 644)
      subject.auto_start
    end

    it 'should leave the overlay root-owned (unshifted rootfs)' do
      expect(host).not_to receive(:exec).with(/chown/)
      subject.auto_start
    end
  end

  describe 'render_to_guest' do
    it 'uploads the rendered template with the given octal mode' do
      expect(subject).to receive(:render).with('/cloud_model/guest/etc/x.conf', {a: 1}).and_return 'rendered'
      expect(subject).to receive(:upload_to_guest).with('rendered', '/etc/x.conf', '0644')

      subject.render_to_guest '/cloud_model/guest/etc/x.conf', '/etc/x.conf', 0644, a: 1
    end

    it 'defaults to a root-only file' do
      expect(subject).to receive(:render).with('/cloud_model/guest/etc/x.conf', {a: 1}).and_return 'rendered'
      expect(subject).to receive(:upload_to_guest).with('rendered', '/etc/x.conf', '0600')

      subject.render_to_guest '/cloud_model/guest/etc/x.conf', '/etc/x.conf', a: 1
    end
  end

  describe 'upload_to_guest' do
    let(:sftp_file) { double 'sftp file' }

    before do
      allow(lxc).to receive(:name).and_return 'test-20200331133742'
      allow(host).to receive(:sftp).and_return double('sftp', file: sftp_file)
      allow(sftp_file).to receive(:open).and_yield double('f', puts: nil)
      allow(host).to receive(:exec!)
      allow(BSON::ObjectId).to receive(:new).and_return 'tmpid'
    end

    it 'should write straight into the deploy mount while the container is being deployed' do
      allow(lxc).to receive(:mounted?).and_return true
      allow(lxc).to receive(:mountpoint).and_return '/var/lib/cloudmodel/deploy/test-20200331133742'
      expect(host).to receive(:exec!).with('mkdir -p /var/lib/cloudmodel/deploy/test-20200331133742/rootfs/etc', 'Failed to create directory for /etc/motd').ordered
      expect(sftp_file).to receive(:open).with('/var/lib/cloudmodel/deploy/test-20200331133742/rootfs/etc/motd', 'w', 0644).and_yield(double('f', puts: nil)).ordered
      expect(host).to receive(:exec!).with('chmod 0644 /var/lib/cloudmodel/deploy/test-20200331133742/rootfs/etc/motd', 'Failed to set mode of /etc/motd').ordered
      expect(host).not_to receive(:exec!).with(/lxc file push/, anything)

      expect(subject.upload_to_guest 'hello', '/etc/motd', '0644').to eq true
    end

    it 'should push the content via lxc file push into a running container and remove the temp file' do
      allow(lxc).to receive(:mounted?).and_return false
      expect(host).to receive(:exec!).with("lxc file push /tmp/cloudmodel_tmpid test-20200331133742//etc/motd -p --mode 0644", 'Failed to upload /etc/motd')
      expect(host).to receive(:exec).with('rm /tmp/cloudmodel_tmpid')

      expect(subject.upload_to_guest 'hello', '/etc/motd', '0644').to eq true
    end
  end
end