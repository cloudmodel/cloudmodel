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

    it 'should render the own entries and the build' do
      model.cpe_translations.build software_name: 'zlib', product: 'zlib'
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/fleet/cpe_translations.own.json', '/etc/fleet/cpe_translations.own.json', 0644, guest: guest, model: model)
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/fleet/build_cpe_translations.sh', '/etc/fleet/build_cpe_translations.sh', 0700, guest: guest, model: model)
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', /chown root:root \/etc\/fleet\/build_cpe_translations.sh/, 'Failed to set fleet CPE translations ownership')
      subject.write_config
    end
  end

  describe 'sync_cpe_translations' do
    def script_of command
      Shellwords.split(command).last
    end

    def payload_for script, path
      Base64.decode64 script[/^put #{Regexp.escape path} (\S+) /, 1]
    end

    context 'with own entries' do
      before { model.cpe_translations.build software_name: 'zlib', product: 'zlib' }

      it 'should write entries, build script and units into the guest, switch the timer on and build once' do
        expect(guest).to receive(:exec) do |command|
          expect(command).to start_with 'bash -c '
          script = script_of command
          expect(payload_for(script, '/etc/fleet/cpe_translations.own.json')).to eq model.cpe_translations_json
          expect(payload_for(script, '/etc/fleet/build_cpe_translations.sh')).to include 'live=/var/lib/fleet/vulndb/cpe_translations.json'
          expect(payload_for(script, '/etc/systemd/system/fleet_cpe_translations.timer')).to include 'OnCalendar=*:0/10'
          expect(payload_for(script, '/etc/systemd/system/fleet_cpe_translations.service')).to include 'ExecStart=/etc/fleet/build_cpe_translations.sh'
          expect(script).to match(/^put \/etc\/fleet\/build_cpe_translations.sh \S+ 700$/)
          expect(script).to include "systemctl daemon-reload\nsystemctl enable fleet_cpe_translations.service fleet_cpe_translations.timer >/dev/null 2>&1\nsystemctl start fleet_cpe_translations.timer\n/etc/fleet/build_cpe_translations.sh 2>&1\n"
          [true, "translations written\n"]
        end
        expect(subject.sync_cpe_translations).to eq(state: :applied, output: "translations written\n")
      end

      # Fleet's HTTP client refuses the loopback URL of the earlier setup,
      # and the failed download stopped the sync of all its feeds.
      it 'should take the socket of the earlier setup away and restart fleet only when its config still names the URL' do
        expect(guest).to receive(:exec) do |command|
          script = script_of command
          expect(script).to include 'systemctl disable --now fleet_cpe_translations_http.socket'
          expect(script).to include 'rm -f /etc/systemd/system/fleet_cpe_translations_http.socket /etc/systemd/system/fleet_cpe_translations_http@.service'
          expect(script.lines.last).to start_with "if grep -q 'cpe_translations_url:' /etc/fleet/fleet.yml; then sed -i -e '/cpe_translations_url:/d'"
          expect(script.lines.last).to include 'systemctl restart fleet.service'
          [true, '']
        end
        subject.sync_cpe_translations
      end

      it 'should report a failed run with its output' do
        allow(guest).to receive(:exec).and_return [false, 'not a list of translations']
        expect(subject.sync_cpe_translations).to eq(state: :failed, output: 'not a list of translations')
      end
    end

    it 'should switch the build off for a service without entries and write no files' do
      expect(guest).to receive(:exec) do |command|
        script = script_of command
        expect(script).not_to match(/^put \//)
        expect(script).to include 'systemctl disable --now fleet_cpe_translations.timer'
        expect(script).not_to include "\n/etc/fleet/build_cpe_translations.sh"
        [true, '']
      end
      expect(subject.sync_cpe_translations[:state]).to eq :applied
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

    it 'should enable the translations build and its timer' do
      model.cpe_translations.build software_name: 'zlib', product: 'zlib'
      %w[fleet_cpe_translations.service fleet_cpe_translations.timer].each do |unit|
        expect(subject).to receive(:render_to_remote).with("/cloud_model/guest/etc/systemd/system/#{unit}", "/var/lib/lxc/test/rootfs/etc/systemd/system/#{unit}", 0644, guest: guest, model: model)
      end
      expect(host).to receive(:exec).with(%r{ln -sf /etc/systemd/system/fleet_cpe_translations.timer /var/lib/lxc/test/rootfs/etc/systemd/system/timers.target.wants/})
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
