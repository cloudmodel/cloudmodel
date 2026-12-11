# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Workers::Services::FleetWorker do
  let(:host) { double CloudModel::Host }
  let(:guest) { double CloudModel::Guest, host: host, deploy_path: '/var/lib/lxc/test/rootfs' }
  let(:lxc) { double CloudModel::LxdContainer, guest: guest }
  let(:model) { CloudModel::Services::Fleet.new }
  subject { CloudModel::Workers::Services::FleetWorker.new lxc, model }

  describe 'write_config' do
    before do
      allow(subject).to receive(:comment_sub_step)
      allow(subject).to receive(:chroot!)
      allow(subject).to receive(:render_to_guest)
      allow(host).to receive(:exec!)
      allow(model).to receive(:save).and_return true
    end

    it 'should generate and save missing secrets' do
      expect(model).to receive(:save)
      subject.write_config
      expect(model.enroll_secret).to be_present
    end

    it 'should raise instead of rendering secrets the database does not hold' do
      allow(model).to receive(:save).and_return false
      allow(model).to receive_message_chain(:errors, :full_messages).and_return ['Admin email can\'t be blank']
      expect(subject).not_to receive(:render_to_guest)

      expect { subject.write_config }.to raise_error(/Could not store the generated Fleet secrets: Admin email/)
    end

    it 'should not save when all secrets are present' do
      model.generate_secrets
      expect(model).not_to receive(:save)
      subject.write_config
    end

    it 'should render the fleet config readable by the service user and the root-only scripts' do
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/fleet/fleet.yml', '/etc/fleet/fleet.yml', 0640, guest: guest, model: model)
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/fleet/prepare_db.sh', '/etc/fleet/prepare_db.sh', 0700, guest: guest, model: model)
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/fleet/provision.sh', '/etc/fleet/provision.sh', 0700, guest: guest, model: model)
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/fleet/provision.yml', '/etc/fleet/provision.yml', 0600, guest: guest, model: model)
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', /chown root:fleet \/etc\/fleet\/fleet.yml && chmod 640/, 'Failed to set fleet config ownership')
      subject.write_config
    end

    it 'should leave the database server alone' do
      expect(subject).not_to receive(:render_to_guest).with(%r{mysql}, any_args)
      expect(host).not_to receive(:exec!)
      subject.write_config
    end
  end

  describe 'write_config with CPE translations' do
    before do
      allow(subject).to receive(:comment_sub_step)
      allow(subject).to receive(:chroot!)
      allow(subject).to receive(:render_to_guest)
      allow(model).to receive(:save).and_return true
    end

    it 'should not render the translations build for a service without entries' do
      expect(subject).not_to receive(:render_to_guest).with(%r{cpe_translations}, any_args)
      subject.write_config
    end

    it 'should render the own entries, the build and the script serving it as the fleet user' do
      model.cpe_translations.build software_name: 'zlib', product: 'zlib'
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/fleet/cpe_translations.own.json', '/etc/fleet/cpe_translations.own.json', 0644, guest: guest, model: model)
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/fleet/build_cpe_translations.sh', '/etc/fleet/build_cpe_translations.sh', 0700, guest: guest, model: model)
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/fleet/serve_cpe_translations.sh', '/etc/fleet/serve_cpe_translations.sh', 0750, guest: guest, model: model)
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', /chown root:fleet \/etc\/fleet\/serve_cpe_translations.sh/, 'Failed to set fleet CPE translations ownership')
      subject.write_config
    end
  end

  describe 'sync_cpe_translations' do
    before { model.cpe_translations.build software_name: 'zlib', product: 'zlib' }

    it 'should ask for a deploy when the guest has no translations build' do
      expect(guest).to receive(:exec).with('test -x /etc/fleet/build_cpe_translations.sh').and_return [false, '']
      expect(subject.sync_cpe_translations).to eq(state: :deploy_required, output: '')
    end

    it 'should write the own entries into the guest and rebuild the file' do
      expect(guest).to receive(:exec).twice do |command|
        next [true, ''] if command == 'test -x /etc/fleet/build_cpe_translations.sh'

        script = Shellwords.split(command).last
        expect(Base64.decode64(script[/echo (\S+) \| base64 -d/, 1])).to eq model.cpe_translations_json
        expect(script).to include 'mv /etc/fleet/cpe_translations.own.json.new /etc/fleet/cpe_translations.own.json; /etc/fleet/build_cpe_translations.sh'
        [true, "translations written\n"]
      end
      expect(subject.sync_cpe_translations).to eq(state: :applied, output: "translations written\n")
    end

    it 'should report a failed build with its output' do
      allow(guest).to receive(:exec).and_return [true, ''], [false, 'not a list of translations']
      expect(subject.sync_cpe_translations).to eq(state: :failed, output: 'not a list of translations')
    end
  end

  describe 'auto_start' do
    before do
      allow(subject).to receive(:comment_sub_step)
      allow(subject).to receive(:mkdir_p)
      allow(subject).to receive(:render_to_remote)
      allow(host).to receive(:exec)
    end

    it 'should not enable the translations units for a service without entries' do
      expect(subject).not_to receive(:render_to_remote).with(%r{cpe_translations}, any_args)
      subject.auto_start
    end

    it 'should enable the translations build, its timer and the socket' do
      model.cpe_translations.build software_name: 'zlib', product: 'zlib'
      %w[fleet_cpe_translations.service fleet_cpe_translations.timer fleet_cpe_translations_http.socket fleet_cpe_translations_http@.service].each do |unit|
        expect(subject).to receive(:render_to_remote).with("/cloud_model/guest/etc/systemd/system/#{unit}", "/var/lib/lxc/test/rootfs/etc/systemd/system/#{unit}", 0644, guest: guest, model: model)
      end
      expect(host).to receive(:exec).with(%r{ln -sf /etc/systemd/system/fleet_cpe_translations_http.socket /var/lib/lxc/test/rootfs/etc/systemd/system/sockets.target.wants/})
      subject.auto_start
    end

    it 'should prepare the database before every fleet start' do
      expect(subject).to receive(:render_to_remote).with('/cloud_model/guest/etc/systemd/system/fleet.service.d/prepare_db.conf', '/var/lib/lxc/test/rootfs/etc/systemd/system/fleet.service.d/prepare_db.conf', 0644)
      subject.auto_start
    end

    it 'should enable fleet and the provisioning unit' do
      expect(host).to receive(:exec).with('ln -sf /etc/systemd/system/fleet_provision.service /var/lib/lxc/test/rootfs/etc/systemd/system/multi-user.target.wants/')
      expect(host).to receive(:exec).with('ln -sf /lib/systemd/system/fleet.service /var/lib/lxc/test/rootfs/etc/systemd/system/multi-user.target.wants/')
      subject.auto_start
    end
  end
end
