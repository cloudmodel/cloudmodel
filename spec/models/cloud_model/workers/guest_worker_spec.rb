require 'spec_helper'

describe CloudModel::Workers::GuestWorker do
  let(:host) { Factory :host }
  let(:guest) { double CloudModel::Guest, host: host, name: 'test-guest', deploy_state: :pending, deploy_path: '/var/lib/lxd/containers/test/rootfs' }
  subject { CloudModel::Workers::GuestWorker.new guest }

  before do
    allow(host).to receive(:exec)
    allow(host).to receive(:exec!)
  end

  describe 'ensure_ruby' do
    let(:lxc) { double 'lxc', name: 'test-lxc' }
    let(:build_host) { double CloudModel::Host, name: 'build-host' }

    before do
      subject.instance_variable_set :@lxc, lxc
      allow(subject).to receive(:comment_sub_step)
      allow(guest).to receive(:os_version).and_return 'debian-12'
      allow(CloudModel::Host).to receive(:build_host).with(host.arch).and_return build_host
    end

    it 'attaches before the services (LXD needs the dataset unmountable for a device add) and writes the layout after them' do
      allow(guest).to receive(:deploy_state).and_return(:pending)
      allow(guest).to receive(:update_attributes)
      allow(guest).to receive(:collection).and_return(double(update_one: true))
      allow(guest).to receive(:id).and_return(BSON::ObjectId.new)
      allow(guest).to receive(:services).and_return([])
      allow(Rails.logger).to receive(:debug)
      allow(subject).to receive(:puts)
      expect(subject).to receive(:run_steps) do |_stage, steps, _options|
        names = steps.map(&:first)
        expect(names.index('Ensure Ruby')).to eq names.index('Config guest services') - 1
        expect(names.index('Write Ruby layout')).to eq names.index('Config guest services') + 1
      end
      subject.deploy
    end

    it 'leaves a guest without a Ruby alone' do
      allow(guest).to receive(:ruby_lines_needed).and_return []
      expect(CloudModel::RubyRelease).not_to receive(:new)
      expect(host).not_to receive(:exec!)
      subject.ensure_ruby
    end

    it 'brings every line onto the host and attaches the dataset read-only once; the layout is written by its own step' do
      allow(guest).to receive(:ruby_lines_needed).and_return %w(3.4 4.0)
      allow(CloudModel::RubyRelease).to receive(:versions_on).with(build_host, 'debian-12', host.arch).and_return %w(3.4.13 4.0.1)
      r34 = double 'release 3.4.13'
      r40 = double 'release 4.0.1'
      expect(CloudModel::RubyRelease).to receive(:new).with(version: '3.4.13', os_version: 'debian-12', arch: host.arch).and_return r34
      expect(CloudModel::RubyRelease).to receive(:new).with(version: '4.0.1', os_version: 'debian-12', arch: host.arch).and_return r40
      expect(r34).to receive(:ensure_on!).with(host, output: anything)
      expect(r40).to receive(:ensure_on!).with(host, output: anything)
      allow(host).to receive(:exec).with('lxc config device get test-lxc ruby source').and_return [false, '']
      expect(host).to receive(:exec!).with("lxc config device add test-lxc ruby disk source=/cloud/ruby/debian-12-#{host.arch} path=/opt/ruby readonly=true", anything)
      allow(subject).to receive(:write_ruby_layout)
      subject.ensure_ruby
      expect(subject).not_to have_received(:write_ruby_layout)

      subject.write_ruby_layout_for_guest
      expect(subject).to have_received(:write_ruby_layout).with(guest.deploy_path, os_version: 'debian-12', arch: host.arch, default_line: '3.4', lines: %w(3.4 4.0)).once
    end

    it 'does not add the device twice' do
      allow(guest).to receive(:ruby_lines_needed).and_return %w(3.4)
      allow(CloudModel::RubyRelease).to receive(:versions_on).and_return %w(3.4.13)
      allow(CloudModel::RubyRelease).to receive(:new).and_return double(ensure_on!: true)
      allow(host).to receive(:exec).with(/lxc config device get/).and_return [true, "/cloud/ruby/debian-12-#{host.arch}\n"]
      expect(host).not_to receive(:exec!).with(/lxc config device add/, anything)
      subject.ensure_ruby
    end

    it 'builds the configured release when the build host has none of the line, and names a line it cannot provide' do
      allow(guest).to receive(:ruby_lines_needed).and_return %w(3.4)
      allow(CloudModel::RubyRelease).to receive(:versions_on).and_return []
      allow(CloudModel.config).to receive(:ruby_version).and_return '3.4.13'
      release = double 'release'
      expect(CloudModel::RubyRelease).to receive(:new).with(version: '3.4.13', os_version: 'debian-12', arch: host.arch).and_return release
      expect(release).to receive(:ensure_on!)
      allow(host).to receive(:exec).and_return [true, '']
      subject.ensure_ruby

      allow(guest).to receive(:ruby_lines_needed).and_return %w(4.0)
      expect { subject.ensure_ruby }.to raise_error(/no Ruby release of line 4.0 for debian-12 #{host.arch}: none built on build-host/)
    end
  end

  describe 'deploy' do
    it 'should return false if not pending and not forced' do
      allow(guest).to receive(:deploy_state).and_return(:finished)
      expect(subject.deploy).to eq false
    end

    it 'should run deployment steps when pending' do
      allow(guest).to receive(:deploy_state).and_return(:pending)
      allow(guest).to receive(:update_attributes)
      allow(guest).to receive(:collection).and_return(double(update_one: true))
      allow(guest).to receive(:id).and_return(BSON::ObjectId.new)
      allow(guest).to receive(:services).and_return([])
      allow(subject).to receive(:run_steps)
      allow(Rails.logger).to receive(:debug)
      lxc = double('lxc', name: 'test-lxc')
      subject.instance_variable_set(:@lxc, lxc)

      expect { subject.deploy }.to output(/Finished/).to_stdout
    end

    context 'with launch: false (two-phase rollout)' do
      let(:collection) { double 'collection' }
      let(:lxc) { double 'lxc', name: 'test-lxc-new' }
      let(:old_lxc) { double 'old lxc', name: 'test-lxc-old' }

      before do
        allow(guest).to receive(:deploy_state).and_return(:pending)
        allow(guest).to receive(:update_attributes)
        allow(guest).to receive(:collection).and_return(collection)
        allow(guest).to receive(:id).and_return(BSON::ObjectId.new)
        allow(guest).to receive(:services).and_return([])
        allow(guest).to receive(:current_lxd_container).and_return(old_lxc)
        allow(guest).to receive(:reload).and_return(guest)
        allow(guest).to receive(:deploy_config_fingerprints).and_return('guest' => 'abc')
        allow(Rails.logger).to receive(:debug)
        allow(subject).to receive(:puts)
        subject.instance_variable_set(:@lxc, lxc)
      end

      it 'runs every step but the launch, leaves the container prepared and marks the guest :prepared' do
        expect(subject).to receive(:run_steps) do |_stage, steps, _options|
          names = steps.map(&:first)
          expect(names).not_to include 'Launch LXD container'
          expect(names.last).to match(/prepared/)
          expect(steps.last[1]).to eq :leave_prepared
        end
        expect(collection).to receive(:update_one).with({ _id: guest.id }, { '$set' => hash_including(deploy_state_id: 0xe1, deploy_prepared_fingerprints: { 'guest' => 'abc' }) })
        expect(collection).not_to receive(:update_one).with(anything, { '$set' => hash_including(deploy_state_id: 0xf0) })

        subject.deploy launch: false
      end

      it 'leave_prepared drops the chroot submounts, unmounts the new container and warms it up (uid shift now, not at the switch)' do
        allow(guest).to receive(:deploy_path).and_return('/deploy')
        allow(subject).to receive(:comment_sub_step)
        expect(subject).to receive(:cleanup_chroot).with('/deploy').ordered
        expect(lxc).to receive(:unmount).ordered
        expect(lxc).to receive(:warm_up!).ordered

        subject.send :leave_prepared
      end
    end
  end

  describe 'launch_prepared!' do
    let(:collection) { double 'collection', update_one: true }
    let(:new_lxc) { double 'new lxc', name: 'test-new', mountpoint: '/var/lib/lxd/storage-pools/default/containers/test-new' }

    before do
      allow(guest).to receive(:update_attributes)
      allow(guest).to receive(:collection).and_return(collection)
      allow(guest).to receive(:id).and_return(BSON::ObjectId.new)
      allow(guest).to receive(:services).and_return([])
      allow(guest).to receive(:deploy_path=)
      allow(guest).to receive(:lxd_containers).and_return(double('containers', desc: double('sorted', first: new_lxc)))
      allow(subject).to receive(:puts)
    end

    it 'refuses a guest that is not prepared' do
      allow(guest).to receive(:deploy_state).and_return(:finished)
      expect { subject.launch_prepared! }.to raise_error(/no prepared container/)
    end

    it 'switches to the newest container, runs only the launch step and marks the guest finished' do
      allow(guest).to receive(:deploy_state).and_return(:prepared)
      expect(guest).to receive(:deploy_path=).with("#{new_lxc.mountpoint}/rootfs")
      expect(subject).to receive(:run_steps).with(:launch, [['Launch LXD container', :start_lxd_container]], {})
      expect(collection).to receive(:update_one).with({ _id: guest.id }, { '$set' => hash_including(deploy_state_id: 0xf0, deploy_prepared_at: nil) })

      subject.launch_prepared!
      expect(subject.instance_variable_get(:@lxc)).to eq new_lxc
    end

    it 'marks the guest failed when the launch raises' do
      allow(guest).to receive(:deploy_state).and_return(:prepared)
      allow(subject).to receive(:run_steps).and_raise('lxc start failed')
      expect(guest).to receive(:update_attributes).with(deploy_state: :failed, deploy_last_issue: 'lxc start failed')

      expect { subject.launch_prepared! }.to raise_error('lxc start failed')
    end
  end

  describe 'redeploy' do
    it 'should delegate to deploy' do
      expect(subject).to receive(:deploy).with({force: true})
      subject.redeploy(force: true)
    end
  end

  describe 'umount_all' do
    it 'should respond to umount_all or equivalent' do
      expect(subject).to respond_to(:cleanup_chroot)
    end
  end

  describe 'mount_all' do
    it 'should respond to mount_all or equivalent' do
      expect(subject).to respond_to(:prepare_chroot)
    end
  end

  describe 'write_fs' do
    it 'should be inherited from BaseWorker' do
      expect(subject).to be_a CloudModel::Workers::BaseWorker
    end
  end

  describe 'mk_root_lv' do
    it 'should be inherited from BaseWorker' do
      expect(subject).to be_a CloudModel::Workers::BaseWorker
    end
  end

  describe 'mk_root_fs' do
    it 'should be inherited from BaseWorker' do
      expect(subject).to be_a CloudModel::Workers::BaseWorker
    end
  end

  describe 'mount_root_fs' do
    it 'should be inherited from BaseWorker' do
      expect(subject).to be_a CloudModel::Workers::BaseWorker
    end
  end

  describe 'unpack_root_image' do
    it 'should be inherited from BaseWorker' do
      expect(subject).to be_a CloudModel::Workers::BaseWorker
    end
  end

  describe 'config_guest' do
    it 'should be inherited from BaseWorker' do
      expect(subject).to be_a CloudModel::Workers::BaseWorker
    end
  end

  describe 'config_services' do
    it 'should configure each service' do
      lxc = double 'lxc', mountpoint: '/var/lib/lxd/containers/test'
      expect(lxc).to receive(:mount)
      subject.instance_variable_set(:@lxc, lxc)
      allow(guest).to receive(:deploy_path=)
      allow(guest).to receive(:deploy_path).and_return("#{lxc.mountpoint}/rootfs")
      allow(guest).to receive(:services).and_return([])
      allow(subject).to receive(:mkdir_p)
      allow(subject).to receive(:render_to_remote)
      allow(host).to receive(:exec!)

      subject.config_services
    end
  end

  describe 'config_network' do
    before do
      subject.instance_variable_set(:@lxc, double('lxc', name: 'test-lxc'))
      allow(guest).to receive(:deploy_path).and_return('/deploy')
      allow(subject).to receive(:mkdir_p)
      allow(subject).to receive(:render_to_remote)
      allow(subject).to receive(:chroot)
    end

    it 'should render network config' do
      subject.config_network
    end

    it 'should render hostname and hosts for the container' do
      expect(subject).to receive(:render_to_remote).with('/cloud_model/guest/etc/hostname', '/deploy/etc/hostname', container_name: 'test-lxc')
      expect(subject).to receive(:render_to_remote).with('/cloud_model/guest/etc/hosts', '/deploy/etc/hosts', container_name: 'test-lxc')

      subject.config_network
    end

    it 'should render the msmtp config readable for services that are not root' do
      expect(subject).to receive(:render_to_remote).with('/cloud_model/guest/etc/msmtprc', '/deploy/etc/msmtprc', 0644, guest: guest)

      subject.config_network
    end
  end

  describe 'config_firewall' do
    it 'should restart firewall' do
      allow(subject).to receive(:comment_sub_step)
      expect(host).to receive(:restart_firewall)

      subject.config_firewall
    end

    it 'should defer the restart in a batch redeploy (skip_firewall)' do
      subject.instance_variable_set :@deploy_options, { skip_firewall: true }
      expect(subject).to receive(:comment_sub_step).with(/deferred/)
      expect(host).not_to receive(:restart_firewall)

      subject.config_firewall
    end
  end

  describe 'activate_address_resolution' do
    it 'should activate resolution if present' do
      resolution = double 'resolution'
      allow(guest).to receive(:external_address_resolution).and_return(resolution)
      allow(guest).to receive(:external_hostname).and_return('test.example.com')
      expect(resolution).to receive(:update_attributes!).with(name: 'test.example.com', active: true)

      subject.activate_address_resolution
    end

    it 'should do nothing if no resolution' do
      allow(guest).to receive(:external_address_resolution).and_return(nil)

      subject.activate_address_resolution
    end
  end

  describe 'publish_dns_records' do
    it 'should publish the records of the guest' do
      expect(guest).to receive(:publish_dns_records).and_return []
      expect(subject).not_to receive(:comment_sub_step)

      subject.publish_dns_records
    end

    it 'should name the records nobody has written' do
      allow(guest).to receive(:publish_dns_records).and_return [{ 'name' => 'example.com', 'type' => 'MX', 'value' => '10 mail.example.com.' }]
      expect(subject).to receive(:comment_sub_step).with('No DNS publisher for example.com MX: set it by hand')

      subject.publish_dns_records
    end

    it 'should not fail the deploy when the provider refuses' do
      allow(guest).to receive(:publish_dns_records).and_raise 'provider says 403'
      expect(subject).to receive(:comment_sub_step).with('DNS records not published: provider says 403')

      expect { subject.publish_dns_records }.not_to raise_error
    end
  end

  describe 'accessors' do
    it 'should expose host' do
      expect(subject.host).to eq host
    end

    it 'should expose guest' do
      expect(subject.guest).to eq guest
    end

    it 'should use guest as error_log_object' do
      expect(subject.error_log_object).to eq guest
    end
  end

  describe 'mkdir_p' do
    it 'should create the dir root-owned — the offline rootfs is unshifted, no host-range chown' do
      expect(host).to receive(:exec!).with('mkdir -p /some/path', 'Failed to make directory /some/path')
      expect(host).not_to receive(:exec!).with(/chown/, anything)

      subject.mkdir_p '/some/path'
    end
  end

  describe 'render_to_remote' do
    it 'should render via super and leave the file root-owned (uid 0 is the container´s root)' do
      sftp = double 'sftp'
      sftp_file = double 'sftp_file'
      allow(host).to receive(:sftp).and_return(sftp)
      allow(sftp).to receive(:file).and_return(sftp_file)
      allow(sftp_file).to receive(:open)
      allow(subject).to receive(:render).and_return('content')
      expect(host).not_to receive(:exec!).with(/chown/, anything)

      subject.render_to_remote '/cloud_model/some/template', '/etc/foo', guest: guest
    end
  end

  describe 'ensure_zfs_template' do
    let(:template) { double 'template' }
    let(:volume) { double CloudModel::BuildZfsVolume }

    before do
      allow(guest).to receive(:template).and_return(template)
      allow(template).to receive(:build_volume).with(host).and_return(volume)
    end

    it 'should do nothing when the template volume is ready on the host' do
      allow(volume).to receive(:ready?).and_return(true)
      expect(template).not_to receive(:ensure_build_volume!)

      subject.ensure_zfs_template
    end

    it 'should sync or build the template volume when missing on the host' do
      allow(volume).to receive(:ready?).and_return(false)
      allow(subject).to receive(:comment_sub_step)
      expect(template).to receive(:ensure_build_volume!).with(host)

      subject.ensure_zfs_template
    end
  end

  describe 'create_lxd_container' do
    it 'should create a container for the guest template, mount it and write the deploy stamp' do
      template = double 'template'
      subject.instance_variable_set(:@template, template)
      lxc = double 'lxc', name: 'test-lxc', mountpoint: '/var/lib/cloudmodel/deploy/test-lxc'
      lxd_containers = double 'lxd_containers'
      allow(guest).to receive(:lxd_containers).and_return(lxd_containers)
      expect(lxd_containers).to receive(:new).with(hash_including(guest_template: template)).and_return(lxc)
      expect(lxc).to receive(:save!)
      expect(lxc).to receive(:mount)
      sftp_file = double 'sftp file'
      allow(host).to receive(:sftp).and_return double('sftp', file: sftp_file)
      expect(sftp_file).to receive(:open).with('/var/lib/cloudmodel/deploy/test-lxc/rootfs/etc/deployed', 'w', 0644).and_yield(double('f', puts: nil))

      subject.create_lxd_container
      expect(subject.instance_variable_get(:@lxc)).to eq lxc
    end
  end

  describe 'mount_lxd_container' do
    it 'should look up the latest container and mount it' do
      lxc = double 'lxc', name: 'test-lxc', mountpoint: '/var/lib/cloudmodel/deploy/test-lxc'
      desc = double 'desc'
      allow(guest).to receive(:lxd_containers).and_return(double('containers', desc: desc))
      allow(desc).to receive(:first).and_return(lxc)
      expect(subject).to receive(:comment_sub_step).with('Mounting guests/containers/test-lxc to /var/lib/cloudmodel/deploy/test-lxc')
      expect(lxc).to receive(:mount)
      sftp_file = double 'sftp file'
      allow(host).to receive(:sftp).and_return double('sftp', file: sftp_file)
      expect(sftp_file).to receive(:open).with('/var/lib/cloudmodel/deploy/test-lxc/rootfs/etc/deployed.resume', 'w', 0644).and_yield(double('f', puts: nil))

      subject.mount_lxd_container
    end
  end

  describe 'ensure_lxd_custom_volumes' do
    it 'should create volumes that do not yet exist and skip existing ones' do
      missing = double 'missing_volume', volume_exists?: false
      existing = double 'existing_volume', volume_exists?: true
      allow(guest).to receive(:lxd_custom_volumes).and_return([missing, existing])
      expect(missing).to receive(:create_volume!)
      expect(existing).not_to receive(:create_volume!)
      # changed ZFS properties (primarycache) reach existing volumes on redeploy
      expect(existing).to receive(:apply_zfs_properties!)

      subject.ensure_lxd_custom_volumes
    end
  end

  describe 'config_lxd_container' do
    it 'should configure the container from the guest' do
      lxc = double 'lxc'
      subject.instance_variable_set(:@lxc, lxc)
      expect(lxc).to receive(:config_from_guest)

      subject.config_lxd_container
    end
  end

  describe 'start_lxd_container' do
    it 'should cleanup chroot, unmount, set booting and restart the guest' do
      lxc = double 'lxc'
      subject.instance_variable_set(:@lxc, lxc)
      allow(guest).to receive(:deploy_path).and_return('/deploy/')
      expect(subject).to receive(:cleanup_chroot).with('/deploy/')
      expect(lxc).to receive(:unmount)
      expect(guest).to receive(:update_attributes).with(deploy_state: :booting)
      expect(guest).to receive(:stop)
      expect(guest).to receive(:start).with(lxc)

      subject.start_lxd_container
    end
  end

  describe 'config_services error handling' do
    it 'should raise a wrapped error when a service worker fails' do
      service = double 'service'
      allow(service).to receive_message_chain(:class, :model_name, :element).and_return('nginx')
      allow(service).to receive(:name).and_return('web')
      lxc = double 'lxc', mountpoint: '/mp', mount: [true, '/mp']
      subject.instance_variable_set(:@lxc, lxc)
      allow(guest).to receive(:deploy_path=)
      allow(guest).to receive(:deploy_path).and_return('/mp/rootfs')
      allow(guest).to receive(:services).and_return([service])
      allow(subject).to receive(:comment_sub_step)
      allow(CloudModel).to receive(:log_exception)
      # Constantizing the worker class will fail for the bogus service name
      allow($stdout).to receive(:puts)

      expect { subject.config_services }.to raise_error(/Failed to configure service/)
    end
  end

  describe 'config_guest_certificates' do
    let(:sftp) { double 'sftp' }
    let(:sftp_file) { double 'sftp_file' }
    let(:file_handle) { double 'file_handle' }

    before do
      allow(host).to receive(:sftp).and_return(sftp)
      allow(sftp).to receive(:file).and_return(sftp_file)
      allow(sftp_file).to receive(:open).and_yield(file_handle)
      allow(file_handle).to receive(:write)
      allow(subject).to receive(:mkdir_p)
      allow(guest).to receive(:deploy_path).and_return('/deploy')
      allow(guest).to receive(:services).and_return([])
    end

    it 'should write crt and key files and set ownership/permissions' do
      certificate = double 'certificate', crt: 'CRT', key: 'KEY'
      cert = double 'cert', path_to_crt: '/etc/ssl/cert.crt', path_to_key: '/etc/ssl/cert.key', certificate: certificate
      allow(guest).to receive(:guest_certificates).and_return([cert])

      expect(sftp_file).to receive(:open).with('/deploy/etc/ssl/cert.crt', 'w').and_yield(file_handle)
      expect(sftp_file).to receive(:open).with('/deploy/etc/ssl/cert.key', 'w').and_yield(file_handle)
      expect(host).not_to receive(:exec!).with(/chown/, anything)
      expect(host).to receive(:exec!).with('chmod 0700 /deploy/etc/ssl/cert.key', 'failed to limit rights for /deploy/etc/ssl/cert.key')

      subject.config_guest_certificates
    end

    it 'should skip cert/key when their paths are blank' do
      cert = double 'cert', path_to_crt: '', path_to_key: ''
      allow(guest).to receive(:guest_certificates).and_return([cert])
      expect(sftp_file).not_to receive(:open)

      subject.config_guest_certificates
    end

    context 'with a certificate inside the web release' do
      let(:nginx) { double 'nginx', www_root: '/var/www/rails', deploy_web_image: double('web image') }
      let(:lxc) { double 'lxc' }
      let(:certificate) { double 'certificate', crt: 'CRT', key: 'KEY' }
      let(:cert) { double 'cert', path_to_crt: '/var/www/rails/current/config/ssl/oauth/staging.crt', path_to_key: '', certificate: certificate }

      before do
        allow(guest).to receive(:services).and_return([nginx])
        allow(guest).to receive(:guest_certificates).and_return([cert])
        subject.instance_variable_set :@lxc, lxc
        allow(lxc).to receive(:host_uid).with(1001).and_return 101001
      end

      it 'should write into the release clone the current symlink points to and own it as www' do
        expect(host).to receive(:exec).with('readlink /deploy/var/www/rails/current').and_return [true, "/var/www/rails/releases/20261016212000\n"]
        expect(subject).to receive(:mkdir_p).with('/cloud/web/test-guest-20261016212000/config/ssl/oauth')
        expect(sftp_file).to receive(:open).with('/cloud/web/test-guest-20261016212000/config/ssl/oauth/staging.crt', 'w').and_yield(file_handle)
        expect(host).to receive(:exec!).with('chown 101001:101001 /cloud/web/test-guest-20261016212000/config/ssl/oauth/staging.crt', /own/)

        subject.config_guest_certificates
      end

      it 'should fall back to the rootfs when current is no release symlink' do
        expect(host).to receive(:exec).with('readlink /deploy/var/www/rails/current').and_return [false, '']
        expect(sftp_file).to receive(:open).with('/deploy/var/www/rails/current/config/ssl/oauth/staging.crt', 'w').and_yield(file_handle)
        expect(host).not_to receive(:exec!).with(/chown/, anything)

        subject.config_guest_certificates
      end

      it 'should leave paths outside the release alone' do
        other = double 'cert', path_to_crt: '/etc/ssl/cert.crt', path_to_key: '', certificate: certificate
        allow(guest).to receive(:guest_certificates).and_return([other])
        expect(host).not_to receive(:exec).with(/readlink/)
        expect(sftp_file).to receive(:open).with('/deploy/etc/ssl/cert.crt', 'w').and_yield(file_handle)

        subject.config_guest_certificates
      end
    end
  end

  describe 'deploy error handling' do
    it 'should cleanup chroot, unmount lxc and re-raise on failure' do
      allow(guest).to receive(:deploy_state).and_return(:pending)
      allow(guest).to receive(:update_attributes)
      allow(guest).to receive(:deploy_path).and_return('/deploy')
      lxc = double 'lxc', blank?: false
      subject.instance_variable_set(:@lxc, lxc)
      allow(subject).to receive(:run_steps).and_raise('boom')
      expect(subject).to receive(:cleanup_chroot).with('/deploy')
      expect(lxc).to receive(:unmount)

      expect { subject.deploy }.to raise_error('boom')
    end
  end
end
