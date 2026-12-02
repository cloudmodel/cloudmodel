# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Host do

  it { expect(subject).to have_timestamps }
  it { expect(subject).to have_field(:name).of_type String }
  it { expect(subject).to have_field(:tinc_public_key).of_type String }
  it { expect(subject).to have_field(:initial_root_pw).of_type String }
  it { expect(subject).to have_field(:cpu_name).of_type(String) }
  it { expect(subject).to have_field(:cpu_count).of_type(Integer).with_default_value_of -1 }
  it { expect(subject).to have_field(:arch).of_type(String).with_default_value_of 'amd64' }
  it { expect(subject).to have_field(:zfs_sync_key_deployed_at).of_type Time }

  describe 'zfs_sync_key_deployed?' do
    it 'should be false until the sync key was pushed' do
      expect(subject.zfs_sync_key_deployed?).to eq false
      subject.zfs_sync_key_deployed_at = Time.now
      expect(subject.zfs_sync_key_deployed?).to eq true
    end
  end
  it { expect(subject).to have_field(:mac_address_prefix).of_type String }
  it { expect(subject).to have_field(:system_disks).of_type(Array).with_default_value_of ['sda', 'sdb'] }
  it { expect(subject).to embed_many(:extra_zpools).of_type CloudModel::Zpool }
  it { expect(subject).to have_field(:os_version).of_type String }
  it { expect(subject).to have_field(:virtualizer).of_type(String).with_default_value_of 'lxd' }

  describe 'virtualizer' do
    it 'uses the LXD CLI and state directory by default' do
      expect(subject.incus?).to eq false
      expect(subject.lxc_bin).to eq 'lxc'
      expect(subject.lxc_path).to eq '/usr/bin/lxc'
      expect(subject.lxc_command('list')).to eq 'lxc list'
      expect(subject.virtualizer_dir).to eq '/var/lib/lxd'
    end

    it 'uses the Incus CLI and state directory on an Incus host' do
      subject.virtualizer = 'incus'
      expect(subject.incus?).to eq true
      expect(subject.lxc_bin).to eq 'incus'
      expect(subject.lxc_path).to eq '/usr/bin/incus'
      expect(subject.lxc_command('list --format yaml')).to eq 'incus list --format yaml'
      expect(subject.virtualizer_dir).to eq '/var/lib/incus'
    end

    it 'defaults the host OS to the engine default' do
      expect(subject.effective_os_version).to eq "debian-#{CloudModel.config.debian_version}"
      subject.os_version = 'debian-13'
      expect(subject.effective_os_version).to eq 'debian-13'
    end

    it 'knows where which virtualizer can be installed' do
      expect(CloudModel::Host.virtualizer_available?('lxd', 'debian-12')).to eq true
      expect(CloudModel::Host.virtualizer_available?('lxd', 'ubuntu-22.04')).to eq true
      expect(CloudModel::Host.virtualizer_available?('lxd', 'debian-13')).to eq true
      expect(CloudModel::Host.virtualizer_available?('incus', 'debian-13')).to eq true
      expect(CloudModel::Host.virtualizer_available?('incus', 'debian-14')).to eq true
      expect(CloudModel::Host.virtualizer_available?('incus', 'debian-12')).to eq false
      expect(CloudModel::Host.virtualizer_available?('incus', 'ubuntu-24.04')).to eq false
      expect(CloudModel::Host.virtualizer_available?('docker', 'debian-13')).to eq false
    end

    it 'rejects a virtualizer the host OS does not ship' do
      subject.os_version = 'debian-12'
      subject.virtualizer = 'incus'
      subject.valid?
      expect(subject.errors[:virtualizer]).to be_present

      subject.os_version = 'debian-13'
      subject.valid?
      expect(subject.errors[:virtualizer]).to be_blank
    end

    it 'rejects an unknown virtualizer' do
      subject.virtualizer = 'docker'
      subject.valid?
      expect(subject.errors[:virtualizer]).to be_present
    end
  end
  it { expect(subject).to accept_nested_attributes_for(:extra_zpools) }

  it { expect(subject).to have_enum(:stage).with_values(
    0x00 => :pending,
    0x10 => :testing,
    0x30 => :staging,
    0x40 => :production,
  ).with_default_value_of(:pending) }

  it { expect(subject).to have_enum(:deploy_state).with_values(
    0x00 => :pending,
    0x01 => :running,
    0xe0 => :booting,
    0xf0 => :finished,
    0xf1 => :failed,
    0xff => :not_started
  ).with_default_value_of(:not_started) }

  it { expect(subject).to have_field(:deploy_last_issue).of_type String }
  it { expect(subject).to have_field(:last_deploy_finished_at).of_type Time }

  it { expect(subject).to have_many(:guests).of_type CloudModel::Guest }
  it { expect(subject).to embed_many(:addresses).of_type CloudModel::Address }
  it { expect(subject).to accept_nested_attributes_for(:addresses) }
  it { expect(subject).to embed_one(:primary_address).of_type CloudModel::Address }
  it { expect(subject).to accept_nested_attributes_for(:primary_address) }
  it { expect(subject).to embed_one(:private_network).of_type CloudModel::Address }
  it { expect(subject).to accept_nested_attributes_for(:private_network) }

  it { expect(subject).to validate_presence_of(:name) }
  it { expect(subject).to validate_uniqueness_of(:name) }
  it { expect(subject).to validate_format_of(:name).to_allow("host-name-01") }
  it { expect(subject).to validate_format_of(:name).not_to_allow("Test Host") }
  it { expect(subject).to validate_presence_of(:primary_address) }
  it { expect(subject).to validate_presence_of(:private_network) }
  it { expect(subject).to validate_presence_of(:mac_address_prefix) }
  it { expect(subject).to validate_uniqueness_of(:mac_address_prefix) }

  describe 'addresses=' do
    it 'should accept strings to be added' do
      subject.addresses << CloudModel::Address.new(ip: '10.42.23.11', subnet: 26)
      subject.addresses << '192.168.42.1/28'
      expect(subject.addresses.size).to eq 2
      expect(subject.addresses.map(&:class)).to eq [CloudModel::Address, CloudModel::Address]
      expect(subject.addresses.map(&:to_s)).to eq ['10.42.23.11/26', '192.168.42.1/28']
    end

    it 'should accept strings as initial array' do
      subject.addresses << '10.23.0.42/29'
      subject.addresses = [CloudModel::Address.new(ip: '10.42.23.11', subnet: 26), '192.168.42.1/28']
      expect(subject.addresses.size).to eq 2
      expect(subject.addresses.map(&:class)).to eq [CloudModel::Address, CloudModel::Address]
      expect(subject.addresses.map(&:to_s)).to eq ['10.42.23.11/26', '192.168.42.1/28']
    end

    it 'should accept hashes to be added' do
      subject.addresses << CloudModel::Address.new(ip: '10.42.23.11', subnet: 26)
      subject.addresses << {ip: '192.168.42.1', subnet: 28}
      expect(subject.addresses.size).to eq 2
      expect(subject.addresses.map(&:class)).to eq [CloudModel::Address, CloudModel::Address]
      expect(subject.addresses.map(&:to_s)).to eq ['10.42.23.11/26', '192.168.42.1/28']
    end

    it 'should accept hashes as initial array' do
      subject.addresses << {ip: '10.23.0.42', subnet: 29}
      subject.addresses = [CloudModel::Address.new(ip: '10.42.23.11', subnet: 26), '192.168.42.1/28']
      expect(subject.addresses.size).to eq 2
      expect(subject.addresses.map(&:class)).to eq [CloudModel::Address, CloudModel::Address]
      expect(subject.addresses.map(&:to_s)).to eq ['10.42.23.11/26', '192.168.42.1/28']
    end
  end

  describe 'to_param' do
    it 'should return name as param' do
      subject.name = 'some_host'
      expect(subject.to_param).to eq 'some_host'
    end
  end

  describe 'primary_address=' do
    context 'should accept string' do
      before do
        subject.primary_address = '192.168.42.1/28'
      end

      it 'should convert to CloudModel::Address' do
        expect(subject.primary_address.class).to eq CloudModel::Address
      end

      it 'should store ip' do
        expect(subject.primary_address.ip).to eq '192.168.42.1'
      end

      it 'should store subnet' do
        expect(subject.primary_address.subnet).to eq 28
      end
    end

    context 'should accept hash' do
      before do
        subject.primary_address = {ip: '192.168.42.1' ,subnet: 28}
      end

      it 'should convert to CloudModel::Address' do
        expect(subject.primary_address.class).to eq CloudModel::Address
      end

      it 'should store ip' do
        expect(subject.primary_address.ip).to eq '192.168.42.1'
      end

      it 'should store subnet' do
        expect(subject.primary_address.subnet).to eq 28
      end
    end

    context 'should accept hash on mass assign' do
      let(:host) { CloudModel::Host.new primary_address: {ip: '192.168.42.1' ,subnet: 28} }

      it 'should convert to CloudModel::Address' do
        expect(host.primary_address.class).to eq CloudModel::Address
      end

      it 'should store ip' do
        expect(host.primary_address.ip).to eq '192.168.42.1'
      end

      it 'should store subnet' do
        expect(host.primary_address.subnet).to eq 28
      end
    end

    context 'should accept string on mass assign' do
      let(:host) { CloudModel::Host.new primary_address: '192.168.42.1/28' }

      it 'should convert to CloudModel::Address' do
        expect(host.primary_address.class).to eq CloudModel::Address
      end

      it 'should store ip' do
        expect(host.primary_address.ip).to eq '192.168.42.1'
      end

      it 'should store subnet' do
        expect(host.primary_address.subnet).to eq 28
      end
    end
  end

  describe 'private_network=' do
    context 'should accept string' do
      before do
        subject.private_network = '10.42.23.14/27'
      end

      it 'should convert to CloudModel::Address' do
        expect(subject.private_network.class).to eq CloudModel::Address
      end

      it 'should store ip' do
        expect(subject.private_network.ip).to eq '10.42.23.14'
      end

      it 'should store subnet' do
        expect(subject.private_network.subnet).to eq 27
      end
    end

    context 'should accept hash' do
      before do
        subject.private_network = {ip: '10.42.23.14', subnet: 27}
      end

      it 'should convert to CloudModel::Address' do
        expect(subject.private_network.class).to eq CloudModel::Address
      end

      it 'should store ip' do
        expect(subject.private_network.ip).to eq '10.42.23.14'
      end

      it 'should store subnet' do
        expect(subject.private_network.subnet).to eq 27
      end
    end

    context 'should accept hash on mass assign' do
      let(:host) { CloudModel::Host.new private_network: {ip: '192.168.42.1' ,subnet: 28} }

      it 'should convert to CloudModel::Address' do
        expect(host.private_network.class).to eq CloudModel::Address
      end

      it 'should store ip' do
        expect(host.private_network.ip).to eq '192.168.42.1'
      end

      it 'should store subnet' do
        expect(host.private_network.subnet).to eq 28
      end
    end

    context 'should accept string on mass assign' do
      let(:host) { CloudModel::Host.new private_network: '192.168.42.1/28' }

      it 'should convert to CloudModel::Address' do
        expect(host.private_network.class).to eq CloudModel::Address
      end

      it 'should store ip' do
        expect(host.private_network.ip).to eq '192.168.42.1'
      end

      it 'should store subnet' do
        expect(host.private_network.subnet).to eq 28
      end
    end
  end

  describe 'available_private_address_collection' do
    it 'should get the last available address from block' do
      subject.private_network = '10.42.42.0/29'
      subject.private_network.gateway = '10.42.42.1'

      expect(subject.available_private_address_collection).to eq ["10.42.42.2", "10.42.42.3", "10.42.42.4", "10.42.42.5", "10.42.42.6"]

      subject.guests = [CloudModel::Guest.new(private_address: '10.42.42.6')]

      expect(subject.available_private_address_collection).to eq ["10.42.42.2", "10.42.42.3", "10.42.42.4", "10.42.42.5"]
    end

    it 'should return empty array if no addresses available' do
      subject.private_network = '10.42.42.0/30'
      subject.private_network.gateway = '10.42.42.1'

      expect(subject.available_private_address_collection).to eq ['10.42.42.2']

      subject.guests = [
        CloudModel::Guest.new(private_address: '10.42.42.2')
      ]

      expect(subject.available_private_address_collection).to eq []
    end
  end

  describe 'available_external_address_collection' do
    it 'should get the last available address from block' do
      subject.addresses << '192.168.42.0/30'

      expect(subject.available_external_address_collection).to eq ['192.168.42.1', '192.168.42.2']

      subject.guests = [CloudModel::Guest.new(external_address: '192.168.42.2')]

      expect(subject.available_external_address_collection).to eq ['192.168.42.1']
    end

    it 'should return empty array if no addresses available' do
      subject.addresses << '192.168.42.0/30'

      expect(subject.dhcp_external_address).to eq '192.168.42.2'

      subject.guests = [
        CloudModel::Guest.new(external_address: '192.168.42.1'),
        CloudModel::Guest.new(external_address: '192.168.42.2')
      ]

      expect(subject.available_external_address_collection).to eq []
    end

    it 'should only return IPv4 addresses' do
      subject.addresses << '192.168.42.0/30'
      subject.addresses << '2a01:4f8:160:9281::42/64'
      subject.addresses << '2a01:4f8:160:9281::43/64'
      subject.addresses << '2a01:4f8:160:9281::44/64'

      expect(subject.available_external_address_collection).to eq ['192.168.42.1', '192.168.42.2']
    end
  end

  describe '#external_address_resolutions' do
    it 'should return sorted address resolutions for all addresses' do
      addr_v4 = double 'addr_v4', ip_version: 4
      addr_v6 = double 'addr_v6', ip_version: 6
      allow(subject).to receive(:addresses).and_return([addr_v4, addr_v6])

      res_v4 = double 'res_v4', cidr: double(cmp: 0)
      res_v6 = double 'res_v6', cidr: double(cmp: 0)

      allow(CloudModel::AddressResolution).to receive(:for_subnet).with(addr_v4).and_return([res_v4])
      allow(CloudModel::AddressResolution).to receive(:for_subnet).with(addr_v6).and_return([res_v6])

      expect(subject.external_address_resolutions).to eq [res_v4, res_v6]
    end
  end

  describe '#external_address_resolution_hash' do
    it 'should transform external_address_resolutions to hash of ip to name' do
      expect(subject).to receive(:external_address_resolutions).and_return [
        double(CloudModel::AddressResolution, ip: '10.42.23.13', name: 'my.host.name'),
        double(CloudModel::AddressResolution, ip: 'fe::2', name: 'my-other.host.name'),
        double(CloudModel::AddressResolution, ip: '192.168.42.1', name: 'foo.bar.baz'),
      ]
      expect(subject.external_address_resolution_hash).to eq(
        "10.42.23.13" => "my.host.name",
        "192.168.42.1" => "foo.bar.baz",
        "fe::2" => "my-other.host.name"
      )
    end
  end

  describe '#dhcp_private_address' do
    it 'should get the last available address from block' do
      subject.private_network = '10.42.42.0/28'
      subject.private_network.gateway = '10.42.42.1'

      expect(subject.dhcp_private_address).to eq '10.42.42.14'

      subject.guests = [CloudModel::Guest.new(private_address: '10.42.42.14')]

      expect(subject.dhcp_private_address).to eq '10.42.42.13'
    end

    it 'should return nil if no addresses available' do
      subject.private_network = '10.42.42.0/30'
      subject.private_network.gateway = '10.42.42.1'

      expect(subject.dhcp_private_address).to eq '10.42.42.2'

      subject.guests = [
        CloudModel::Guest.new(private_address: '10.42.42.2')
      ]

      expect(subject.dhcp_private_address).to be_nil
    end
  end

  describe '#dhcp_external_address' do
    it 'should get the last available address from block' do
      subject.addresses << '192.168.42.0/28'

      expect(subject.dhcp_external_address).to eq '192.168.42.14'

      subject.guests = [CloudModel::Guest.new(external_address: '192.168.42.14')]

      expect(subject.dhcp_external_address).to eq '192.168.42.13'
    end

    it 'should return nil if no addresses available' do
      subject.addresses << '192.168.42.0/30'

      expect(subject.dhcp_external_address).to eq '192.168.42.2'

      subject.guests = [
        CloudModel::Guest.new(external_address: '192.168.42.1'),
        CloudModel::Guest.new(external_address: '192.168.42.2')
      ]

      expect(subject.dhcp_external_address).to be_nil
    end

    it 'should only return IPv4 addresses' do
      subject.addresses << '192.168.42.0/28'
      subject.addresses << '2a01:4f8:160:9281::42/64'
      subject.addresses << '2a01:4f8:160:9281::43/64'
      subject.addresses << '2a01:4f8:160:9281::44/64'

      expect(subject.dhcp_external_address).to eq '192.168.42.14'
    end
  end

  describe 'private_address' do
    it 'should return first address of private network' do
      subject.private_network = CloudModel::Address.new ip: '10.42.23.0', subnet: 24

      expect(subject.private_address).to eq '10.42.23.1'
    end
  end

  describe 'email_hostname' do
    it 'should return hostname from primary address' do
      primary = double 'primary_address', hostname: 'mail.example.com', ip: '192.168.1.1'
      allow(subject).to receive(:primary_address).and_return(primary)

      expect(subject.email_hostname).to eq 'mail.example.com'
    end

    it 'should use name with email domain when hostname equals IP' do
      primary = double 'primary_address', hostname: '192.168.1.1', ip: '192.168.1.1'
      allow(subject).to receive(:primary_address).and_return(primary)
      subject.name = 'myhost'
      allow(CloudModel.config).to receive(:email_domain).and_return('corp.example.com')

      expect(subject.email_hostname).to eq 'myhost.corp.example.com'
    end
  end

  describe 'name_with_stage' do
    it 'should concatinate name with stage' do
      subject.name = 'some_host'
      subject.stage = :production

      expect(subject.name_with_stage).to eq '[production] some_host'
    end
  end

  describe 'tinc_name' do
    it 'turns the name into a valid tinc node name' do
      subject.name = 'Core-v6only'
      expect(subject.tinc_name).to eq 'core_v6only'
    end
  end

  describe '.tinc_peers_of' do
    it 'lists deployed hosts with a key, except the asking host' do
      me = Factory :host, name: 'me', tinc_public_key: 'K', deploy_state: :finished
      peer = Factory :host, name: 'peer', tinc_public_key: 'K', deploy_state: :finished
      Factory :host, name: 'no-key', tinc_public_key: '', deploy_state: :finished
      Factory :host, name: 'not-deployed', tinc_public_key: 'K', deploy_state: :not_started
      expect(CloudModel::Host.tinc_peers_of(me).map(&:name)).to eq %w(peer)
      expect(CloudModel::Host.tinc_peers_of(nil).map(&:name).sort).to eq %w(me peer)
    end
  end

  describe 'tinc_private_key' do
    it 'should generate new key pair' do
      key = 'PRIVATE_KEY'
      allow(key).to receive(:public_key) { 'PUBLIC_KEY'}
      expect(OpenSSL::PKey::RSA).to receive(:new).and_return(key)

      expect(subject.tinc_private_key).to eq 'PRIVATE_KEY'
      expect(subject.tinc_public_key).to eq 'PUBLIC_KEY'
    end
  end

  describe 'ssh_connection' do
    before do
      subject.primary_address = CloudModel::Address.new ip: "192.168.42.14", subnet: 28, gateway: "192.168.42.15"
      subject.private_network = CloudModel::Address.new ip: "10.42.1.128", subnet: 25, gateway: "10.42.1.129"
      CloudModel.config.use_external_ip = false
    end

    it "should open a new SSH connection to the host on first call via external address" do
      CloudModel.config.use_external_ip = true
      allow(CloudModel.config).to receive(:data_directory).and_return '/var/cloudmodel'
      expect(Net::SSH).to receive(:start).with(subject.primary_address.ip, "root", {keys: ["/var/cloudmodel/keys/id_rsa"], keys_only: true, password: '', **CloudModel::Host::SSH_OPTIONS}).and_return "SSH CONNECTION"
      expect(subject.ssh_connection).to eq "SSH CONNECTION"
    end

    it "should open a new SSH connection to the host on first call via private address" do
      allow(CloudModel.config).to receive(:data_directory).and_return '/var/cloudmodel'
      expect(Net::SSH).to receive(:start).with(subject.private_address, "root", {keys: ["/var/cloudmodel/keys/id_rsa"], keys_only: true, password: '', **CloudModel::Host::SSH_OPTIONS}).and_return "SSH CONNECTION"
      expect(subject.ssh_connection).to eq "SSH CONNECTION"
    end

    it "should reuse SSH connection on further calls" do
      allow(CloudModel.config).to receive(:data_directory).and_return '/var/cloudmodel'
      allow(Net::SSH).to receive(:start).with(subject.private_address, "root", {keys: ["/var/cloudmodel/keys/id_rsa"], keys_only: true, password: '', **CloudModel::Host::SSH_OPTIONS}).and_return "SSH CONNECTION"
      subject.ssh_connection
      expect(Net::SSH).not_to receive(:start)
      expect(subject.ssh_connection).to eq "SSH CONNECTION"
    end

    it "should keep one connection per thread" do
      allow(CloudModel.config).to receive(:data_directory).and_return '/var/cloudmodel'
      allow(Net::SSH).to receive(:start).and_return "SSH CONNECTION 1", "SSH CONNECTION 2"
      expect(subject.ssh_connection).to eq "SSH CONNECTION 1"
      expect(Thread.new { subject.ssh_connection }.value).to eq "SSH CONNECTION 2"
      expect(subject.ssh_connection).to eq "SSH CONNECTION 1"
    end

    it "should drop only the current thread's connection" do
      allow(CloudModel.config).to receive(:data_directory).and_return '/var/cloudmodel'
      connection = double 'ssh', shutdown!: nil
      allow(Net::SSH).to receive(:start).and_return connection, "SSH CONNECTION 2", "SSH CONNECTION 3"
      subject.ssh_connection
      other = Thread.new { subject.ssh_connection; Thread.stop; subject.ssh_connection }
      sleep 0.01 until other.status == 'sleep'

      expect(connection).to receive(:shutdown!)
      subject.drop_ssh_connection!
      expect(subject.ssh_connection).to eq "SSH CONNECTION 3"
      other.wakeup
      expect(other.value).to eq "SSH CONNECTION 2"
    end

    it "should try to access host via external address if internal failed" do
      allow(CloudModel.config).to receive(:data_directory).and_return '/var/cloudmodel'
      allow(Net::SSH).to receive(:start).with(subject.private_address, "root", {keys: ["/var/cloudmodel/keys/id_rsa"], keys_only: true, password: '', **CloudModel::Host::SSH_OPTIONS}).and_raise Errno::ENETUNREACH
      allow(Net::SSH).to receive(:start).with(subject.primary_address.ip, "root", {keys: ["/var/cloudmodel/keys/id_rsa"], keys_only: true, password: '', **CloudModel::Host::SSH_OPTIONS}).and_return "SSH CONNECTION"
      subject.ssh_connection
    end
  end

  describe 'sftp' do
    it 'should return the sftp of the ssh connection' do
      ssh_connection = double
      sftp_connection = double

      allow(subject).to receive(:ssh_connection).and_return ssh_connection
      expect(ssh_connection).to receive(:sftp).and_return sftp_connection

      expect(subject.sftp).to eq sftp_connection
    end
  end

  describe 'ssh_address' do
    it 'should return address of ssh connection' do
      connection = double Net::SSH::Connection::Session
      allow(subject).to receive(:ssh_connection).and_return connection
      allow(connection).to receive(:host).and_return '10.42.23.1'

      expect(subject.ssh_address).to eq '10.42.23.1'
    end
  end

  describe 'shell' do
    # Goal is an interactive shell, but for now it puts ssh command to copy

    it 'should output the command to connect with ssh' do
      allow(CloudModel.config).to receive(:data_directory).and_return '/var/cloudmodel'
      allow(subject).to receive(:ssh_address).and_return '10.42.23.1'

      expect{ subject.shell }.to output("ssh -i /var/cloudmodel/keys/id_rsa root@10.42.23.1\n").to_stdout
    end
  end

  describe 'sync_inst_images' do
    it 'should call rsync for cloud directory' do
      allow(subject).to receive(:ssh_address).and_return '10.42.23.1'
      allow(CloudModel.config).to receive(:data_directory).and_return '/var/cloudmodel'
      allow(CloudModel.config).to receive(:skip_sync_images).and_return false
      allow(subject).to receive(:`).with("rsync -avz -e 'ssh -i /var/cloudmodel/keys/id_rsa' /var/cloudmodel/cloud/ root@10.42.23.1:/cloud").and_return("rsync result")

      expect(subject.sync_inst_images).to eq "rsync result"
    end


    it 'should skip sync if skip_sync_images config option is set' do
      allow(CloudModel.config).to receive(:skip_sync_images).and_return true

      expect(subject.sync_inst_images).to eq true
    end
  end

  describe 'exec', type: :ssh do
    let(:sftp_session) { double('Net::SFTP::Session', close_channel: true) }
    before do
      allow(subject).to receive(:sftp).and_return sftp_session
    end

    it 'should call exec on ssh_connection' do
      story_with_new_channel do |channel|
        channel.sends_exec "command"
        channel.gets_data "result of command"
        channel.gets_extended_data 'FAILURE'
        channel.gets_exit_status 0
      end

      script_with_connection do
        expect(subject.exec 'command').to eq [true, 'result of command']
      end
    end

    it 'should return success false if exec on ssh_connection fails' do
      story_with_new_channel do |channel|
        channel.sends_exec "command"
        channel.gets_data "result of command"
        channel.gets_extended_data 'FAILURE'
        channel.gets_exit_status 1
      end

      script_with_connection do
        expect(subject.exec 'command').to eq [false, "result of command\n\nFAILURE"]
      end
    end

    it 'should close sftp channel' do
      ssh_session = double 'Net::SSH::Session', open_channel: true, loop: true
      allow(subject).to receive(:ssh_connection).and_return ssh_session
      expect(sftp_session).to receive(:close_channel)
      expect(ssh_session).to receive(:instance_variable_set).with('@sftp', nil)
      subject.exec 'command'
    end

    it 'should return valid UTF-8 whatever bytes the command printed' do
      story_with_new_channel do |channel|
        channel.sends_exec "command"
        channel.gets_data "ok \xF0\x9F\x99\x8F broken \xF0".b
        channel.gets_exit_status 0
      end

      script_with_connection do
        success, out = subject.exec 'command'
        expect(success).to eq true
        expect(out).to eq 'ok 🙏 broken ?'
        expect(out.encoding).to eq Encoding::UTF_8
      end
    end

    it 'should stream scrubbed lines into a captured console and never let the console abort the dispatch' do
      story_with_new_channel do |channel|
        channel.sends_exec "command"
        channel.gets_data "one \xF0\ntwo".b
        channel.gets_exit_status 0
      end

      seen = +''
      sink = lambda do |text|
        seen << text
        raise Encoding::UndefinedConversionError, 'terminal broken' if text.include? 'one'
      end

      script_with_connection do
        CloudModel::StdoutTee.capture sink, passthrough: false do
          expect(subject.exec 'command').to eq [true, "one ?\ntwo"]
        end
      end

      expect(seen).to include "one ?\n"
      expect(seen).to include "two"
    end

    it 'should drop the connection when the event loop is torn down by an exception' do
      ssh_session = double 'Net::SSH::Session', open_channel: true
      allow(ssh_session).to receive(:instance_variable_set)
      allow(ssh_session).to receive(:loop).and_raise(Encoding::UndefinedConversionError, 'boom')
      subject.ssh_connections[subject.id] = ssh_session

      expect(ssh_session).to receive(:shutdown!)
      expect { subject.exec 'command' }.to raise_error(Encoding::UndefinedConversionError, 'boom')
      expect(subject.ssh_connections[subject.id]).to be_nil
    end
  end

  describe 'drop_ssh_connection!' do
    it 'forgets the connection and shuts its socket' do
      ssh_session = double 'Net::SSH::Session'
      subject.ssh_connections[subject.id] = ssh_session
      expect(ssh_session).to receive(:shutdown!)
      subject.drop_ssh_connection!
      expect(subject.ssh_connections[subject.id]).to be_nil
    end

    it 'does nothing without a connection' do
      expect { subject.drop_ssh_connection! }.not_to raise_error
    end

    it 'swallows a failing shutdown — the point is to forget the connection' do
      ssh_session = double 'Net::SSH::Session'
      allow(ssh_session).to receive(:shutdown!).and_raise(IOError, 'closed stream')
      subject.ssh_connections[subject.id] = ssh_session
      expect { subject.drop_ssh_connection! }.not_to raise_error
      expect(subject.ssh_connections[subject.id]).to be_nil
    end
  end

  describe 'exec!' do
    it 'should call exec with same command' do
      expect(subject).to receive(:exec).with('command', quiet: false).and_return [true, 'true']
      expect(subject.exec! 'command', 'message').to eq 'true'
    end

    it 'should forward quiet so secret-carrying commands stay out of the console' do
      expect(subject).to receive(:exec).with('command', quiet: true).and_return [true, 'true']
      subject.exec! 'command', 'message', quiet: true
    end

    it 'should raise error with given message if exec fails' do
      expect(subject).to receive(:exec).with('command', quiet: false).and_return [false, 'An error occured']
      expect { subject.exec! 'command', 'message' }.to raise_error(RuntimeError, "message:\n\nAn error occured")
    end
  end

  describe 'ensure_lxd_empty_image!' do
    it 'should return the alias without importing when the image is registered' do
      expect(subject).to receive(:exec).with('lxc image info cloudmodel-empty', quiet: true).and_return [true, 'Fingerprint: abc']
      expect(subject).not_to receive(:exec!)

      expect(subject.ensure_lxd_empty_image!).to eq 'cloudmodel-empty'
    end

    it 'should build and import the metadata + empty rootfs tarballs once' do
      expect(subject).to receive(:exec).with('lxc image info cloudmodel-empty', quiet: true).and_return [false, 'Error: not found']
      expect(subject).to receive(:exec!) do |command, message|
        expect(command).to include 'architecture: %s'
        expect(command).to include '"$(uname -m)"'
        expect(command).to include 'tar -czf metadata.tar.gz metadata.yaml'
        expect(command).to include 'tar -czf rootfs.tar.gz -C rootfs .'
        expect(command).to include 'lxc image import metadata.tar.gz rootfs.tar.gz --alias cloudmodel-empty'
        expect(command).to end_with 'rm -rf "$d"'
        expect(message).to match(/empty LXD image/)
        ''
      end

      expect(subject.ensure_lxd_empty_image!).to eq 'cloudmodel-empty'
    end
  end

  describe 'mounted_at?' do
    it 'should ask mountpoint(8) quietly and return true when it is one' do
      expect(subject).to receive(:exec).with('mountpoint -q /var/lib/lxd/storage-pools/default/custom/app', quiet: true).and_return [true, '']

      expect(subject.mounted_at? '/var/lib/lxd/storage-pools/default/custom/app').to eq true
    end

    it 'should return false when nothing is mounted there' do
      expect(subject).to receive(:exec).with('mountpoint -q /mnt/nothing', quiet: true).and_return [false, '']

      expect(subject.mounted_at? '/mnt/nothing').to eq false
    end

    it 'should join root and mountpoint without doubled slashes and shell-escape the path' do
      expect(subject).to receive(:exec).with('mountpoint -q /cloud/build/x/rootfs/dev/pts', quiet: true).and_return [true, '']
      expect(subject.mounted_at? 'dev/pts', '/cloud/build/x/rootfs/').to eq true

      expect(subject).to receive(:exec).with('mountpoint -q /mnt/odd\\ name', quiet: true).and_return [true, '']
      expect(subject.mounted_at? '/mnt/odd name').to eq true
    end
  end

  describe 'boot_fs_mounted?' do
    it 'should return true if /boot is mounted' do
      expect(subject).to receive(:exec).with('mountpoint -q /boot', quiet: true).and_return [true, '']
      expect(subject.boot_fs_mounted?).to eq true
    end

    it 'should return false if /boot is not mounted' do
      expect(subject).to receive(:exec).with('mountpoint -q /boot', quiet: true).and_return [false, '']
      expect(subject.boot_fs_mounted?).to eq false
    end

    it 'should probe below the given root' do
      expect(subject).to receive(:exec).with('mountpoint -q /mnt/root/boot', quiet: true).and_return [true, '']
      expect(subject.boot_fs_mounted? '/mnt/root').to eq true
    end
  end

  describe 'mount_boot_fs' do
    it 'should call mount if not mounted' do
      allow(subject).to receive(:boot_fs_mounted?).and_return false

      expect(subject).to receive(:exec).with('mkdir -p /boot && mount /dev/md0 /boot').and_return [true, 'success']
      expect(subject.mount_boot_fs).to eq true
    end

    it 'should not call mount if mounted' do
      allow(subject).to receive(:boot_fs_mounted?).and_return true

      expect(subject).not_to receive(:exec)
      expect(subject.mount_boot_fs).to eq true
    end

    it 'should fallback to rescue device if mount fails' do
      allow(subject).to receive(:boot_fs_mounted?).and_return false

      expect(subject).to receive(:exec).with('mkdir -p /boot && mount /dev/md0 /boot').and_return [false, 'fail']
      expect(subject).to receive(:exec).with('mount /dev/md/rescue:0 /boot').and_return [true, 'success']
      expect(subject.mount_boot_fs).to eq true
    end

    it 'should raise error if mount fails' do
      allow(subject).to receive(:boot_fs_mounted?).and_return false

      expect(subject).to receive(:exec).with('mkdir -p /boot && mount /dev/md0 /boot').and_return [false, 'fail']
      expect(subject).to receive(:exec).with('mount /dev/md/rescue:0 /boot').and_return [false, 'fail']
      expect(subject.mount_boot_fs).to eq false
    end
  end

  describe 'unmount_boot_fs' do
    it 'should call umount on host and return true on success' do
      expect(subject).to receive(:exec).with('umount /boot').and_return [true, '']

      expect(subject.unmount_boot_fs).to eq true
    end

    it 'should call umount on host and return false on failure success' do
      expect(subject).to receive(:exec).with('umount /boot').and_return [false, '']

      expect(subject.unmount_boot_fs).to eq false
    end
  end

  describe 'system_info' do
    it 'should parse check_mk_agent output on success' do
      allow(subject).to receive(:private_network).and_return(double(list_ips: ['10.42.0.1']))
      allow(subject).to receive(:exec).with('check_mk_agent').and_return([true, "<<<mem>>>\nMemTotal: 1024\n"])
      allow(subject).to receive(:exec).with('df -k -T').and_return([false, ''])

      result = subject.system_info
      expect(result).to be_a Hash
    end

    it 'should return error hash on failure' do
      allow(subject).to receive(:private_network).and_return(double(list_ips: ['10.42.0.1']))
      allow(subject).to receive(:exec).with('check_mk_agent').and_return([false, 'Connection refused'])

      result = subject.system_info
      expect(result['error']).to eq 'Connection refused'
    end
  end

  describe 'live_lxc_info' do
    it 'should parse YAML lxc list output' do
      yaml_data = [{'name' => 'container1', 'status' => 'Running'}].to_yaml
      allow(subject).to receive(:exec).with('lxc list --format yaml').and_return([true, yaml_data])

      result = subject.live_lxc_info
      expect(result).to eq({'container1' => {'status' => 'Running'}})
    end

    it 'should return empty hash on failure' do
      allow(subject).to receive(:exec).with('lxc list --format yaml').and_return([false, 'error'])

      expect(subject.live_lxc_info).to eq({})
    end
  end

  describe 'memory_size' do
    it 'should return total memory in bytes from monitoring data' do
      allow(subject).to receive(:monitoring_last_check_result).and_return({
        'system' => {'mem' => {'mem_total' => '1048576'}}
      })

      expect(subject.memory_size).to eq 1048576 * 1024
    end

    it 'should return nil if no monitoring data' do
      allow(subject).to receive(:monitoring_last_check_result).and_return(nil)
      expect(subject.memory_size).to eq nil
    end
  end

  describe 'mem_usage' do
    it 'should count the reclaimable ARC as available' do
      allow(subject).to receive(:monitoring_last_check_result).and_return({
        'system' => {
          'mem' => {'mem_total' => '1000 kB', 'mem_available' => '250 kB'},
          'zfs_arc' => {'size' => 500 * 1024, 'c_min' => 100 * 1024, 'mfu_evictable_data' => 300 * 1024}
        }
      })
      expect(subject.mem_usage).to eq 45.0
    end

    it 'should return nil if no monitoring data' do
      allow(subject).to receive(:monitoring_last_check_result).and_return(nil)
      expect(subject.mem_usage).to eq nil
    end
  end

  describe 'cpu_usage' do
    it 'should return cpu percentage from cgroup_cpu' do
      allow(subject).to receive(:monitoring_last_check_result).and_return({
        'system' => {'cgroup_cpu' => {'last_5_minutes_percentage' => 42.5}}
      })
      expect(subject.cpu_usage).to eq 42.5
    end

    it 'should return nil if no monitoring data' do
      allow(subject).to receive(:monitoring_last_check_result).and_return(nil)
      expect(subject.cpu_usage).to eq nil
    end
  end

  describe 'deployable?' do
    it 'should not be deployable if deploy state is :pending' do
      subject.deploy_state = :pending
      expect(subject).not_to be_deployable
    end

    it 'should not be deployable if deploy state is :running' do
      subject.deploy_state = :running
      expect(subject).not_to be_deployable
    end

    it 'should not be deployable if deploy state is :booting' do
      subject.deploy_state = :booting
      expect(subject).not_to be_deployable
    end

    it 'should be deployable if deploy state is :finished' do
      subject.deploy_state = :finished
      expect(subject).to be_deployable
    end

    it 'should be deployable if deploy state is :failed' do
      subject.deploy_state = :failed
      expect(subject).to be_deployable
    end

    it 'should be deployable if deploy state is :not_started' do
      subject.deploy_state = :not_started
      expect(subject).to be_deployable
    end
  end

  describe 'worker' do
    it 'should return worker for host' do
      worker = double CloudModel::Workers::HostWorker
      expect(CloudModel::Workers::HostWorker).to receive(:new).with(subject).and_return worker

      expect(subject.worker).to eq worker
    end
  end

  describe 'deploy' do
    it 'should enqueue job to depoly host with host´s id' do
      job = double "ActiveJob"
      expect(CloudModel::HostJobs::DeployJob).to receive(:perform_later).with(subject.id).and_return job
      subject.deploy
    end

    it 'should add an error if enqueue job excepts' do
      expect(CloudModel::HostJobs::DeployJob).to receive(:perform_later).with(subject.id).and_raise 'ERROR 42'

      expect(subject.deploy).to eq false
      expect(subject.deploy_state).to eq :failed
      expect(subject.deploy_last_issue).to eq 'Unable to enqueue job! Try again later.'
    end

    it 'should not enqueue job if not deployable' do
      expect(CloudModel::HostJobs::DeployJob).not_to receive(:perform_later)
      allow(subject).to receive(:deployable?).and_return false
      subject.deploy
    end
  end

  describe 'deploy!' do
    it 'should call worker to deploy Host' do
      worker = double CloudModel::Workers::HostWorker, deploy: true
      expect(subject).to receive(:worker).and_return worker
      allow(subject).to receive(:deployable?).and_return true

      expect(subject.deploy!).to eq true
    end

    it 'should return false and not run worker if not deployable' do
      expect(subject).not_to receive(:worker)
      allow(subject).to receive(:deployable?).and_return false

      expect(subject.deploy!).to eq false
      expect(subject.deploy_state).to eq :not_started
    end

    it 'should allow to force deploy if not deployable' do
      worker = double CloudModel::Workers::HostWorker, deploy: true
      expect(subject).to receive(:worker).and_return worker
      allow(subject).to receive(:deployable?).and_return false

      expect(subject.deploy! force:true).to eq true
    end
  end

  describe 'redeploy' do
    it 'should enqueue job to redeploy host with host´s id' do
      job = double "ActiveJob"
      expect(CloudModel::HostJobs::RedeployJob).to receive(:perform_later).with(subject.id).and_return job

      expect(subject.redeploy).to eq job
    end

    it 'should add an error if enqueue job excepts' do
      expect(CloudModel::HostJobs::RedeployJob).to receive(:perform_later).and_raise 'ERROR 42'

      expect(subject.redeploy).to eq false

      expect(subject.deploy_state).to eq :failed
      expect(subject.deploy_last_issue).to eq 'Unable to enqueue job! Try again later.'
    end

    it 'should not enqueue job if not deployable' do
      expect(CloudModel::HostJobs::RedeployJob).not_to receive(:perform_later)
      allow(subject).to receive(:deployable?).and_return false
      subject.redeploy
    end
  end

  describe 'redeploy!' do
    it 'should call worker to deploy Host' do
      worker = double CloudModel::Workers::HostWorker, redeploy: true
      expect(subject).to receive(:worker).and_return worker
      allow(subject).to receive(:deployable?).and_return true

      expect(subject.redeploy!).to eq true
    end

    it 'should return false and not run worker if not deployable' do
      expect(subject).not_to receive(:worker)
      allow(subject).to receive(:deployable?).and_return false

      expect(subject.redeploy!).to eq false
      expect(subject.deploy_state).to eq :not_started
    end

    it 'should allow to force deploy if not deployable' do
      worker = double CloudModel::Workers::HostWorker, redeploy: true
      expect(subject).to receive(:worker).and_return worker
      allow(subject).to receive(:deployable?).and_return false

      expect(subject.redeploy! force:true).to eq true
    end
  end

  describe '.local' do
    before { Thread.current[:cloud_model_local_host] = nil }
    after  { Thread.current[:cloud_model_local_host] = nil }

    it 'resolves the host of the guest whose private address is a local IP' do
      addr = double ipv4?: true, ip_address: '10.0.3.5'
      allow(Socket).to receive(:ip_address_list).and_return [addr]
      guest = double 'guest', host: subject
      allow(CloudModel::Guest).to receive(:where).and_return(double(first: guest))

      expect(CloudModel::Host.local).to eq subject
    end

    it 'is nil when no guest matches a local IP' do
      addr = double ipv4?: true, ip_address: '10.0.3.5'
      allow(Socket).to receive(:ip_address_list).and_return [addr]
      allow(CloudModel::Guest).to receive(:where).and_return(double(first: nil))

      expect(CloudModel::Host.local).to be_nil
    end

    it 'memoizes per thread, so each backup worker gets its own SSH session' do
      addr = double ipv4?: true, ip_address: '10.0.3.5'
      allow(Socket).to receive(:ip_address_list).and_return [addr]
      guest = double 'guest', host: subject
      allow(CloudModel::Guest).to receive(:where).and_return(double(first: guest))

      CloudModel::Host.local
      expect(Thread.current[:cloud_model_local_host]).to eq subject
      expect(Thread.new { Thread.current[:cloud_model_local_host] }.value).to be_nil
    end
  end

  describe '.build_host' do
    it 'resolves the host configured as build host' do
      host = Factory :host, name: 'buildhost'
      allow(CloudModel.config).to receive(:build_host_name).and_return('buildhost')

      expect(CloudModel::Host.build_host).to eq host
    end

    it 'is nil when no build host is configured' do
      allow(CloudModel.config).to receive(:build_host_name).and_return(nil)

      expect(CloudModel::Host.build_host).to be_nil
    end


    it 'is nil when the configured build host is unknown' do
      allow(CloudModel.config).to receive(:build_host_name).and_return('missing')

      expect(CloudModel::Host.build_host).to be_nil
    end

    context 'with per-arch configuration' do
      before do
        allow(CloudModel.config).to receive(:build_host_name)
          .and_return({'arm64' => 'armbuild', 'amd64' => 'intelbuild'})
      end

      it 'resolves the build host for the requested arch' do
        arm = Factory :host, name: 'armbuild'
        intel = Factory :host, name: 'intelbuild'

        expect(CloudModel::Host.build_host('arm64')).to eq arm
        expect(CloudModel::Host.build_host(:amd64)).to eq intel
      end

      it 'is nil for an arch without a configured build host' do
        expect(CloudModel::Host.build_host('riscv')).to be_nil
      end

      it 'is nil when called without an arch (must target a platform)' do
        expect(CloudModel::Host.build_host).to be_nil
      end

      it 'default_build_arch is the first configured arch' do
        expect(CloudModel::Host.default_build_arch).to eq 'arm64'
      end
    end

    it 'default_build_arch is nil for a plain-string config' do
      allow(CloudModel.config).to receive(:build_host_name).and_return('buildhost')
      expect(CloudModel::Host.default_build_arch).to be_nil
    end

    it 'applies a plain string configuration to its own arch only' do
      host = Factory :host, name: 'buildhost', arch: 'amd64'
      allow(CloudModel.config).to receive(:build_host_name).and_return('buildhost')

      expect(CloudModel::Host.build_host).to eq host
      expect(CloudModel::Host.build_host('amd64')).to eq host
      # cannot build arm64 natively → no build host, the caller builds on the target
      expect(CloudModel::Host.build_host('arm64')).to be_nil
    end
  end

  describe 'architecture support' do
    it 'lists the recognized arches, with amd64/arm64 marked tested' do
      expect(CloudModel::Host::ARCHITECTURES).to include('amd64', 'arm64', 'ppc64el', 'riscv64', 'loong64')
      expect(CloudModel::Host::TESTED_ARCHITECTURES).to eq %w(amd64 arm64)
    end

    describe '.arches_for_os' do
      it 'excludes riscv64 on Debian 12 but includes it from Debian 13' do
        expect(CloudModel::Host.arches_for_os('debian-12')).not_to include('riscv64')
        expect(CloudModel::Host.arches_for_os('debian-13')).to include('riscv64')
      end

      it 'matches an os_version by prefix (ubuntu-22.04.4 → ubuntu-22.04)' do
        expect(CloudModel::Host.arches_for_os('ubuntu-22.04.4')).to include('amd64', 'riscv64')
      end

      it 'falls back to the tested arches for an unknown OS' do
        expect(CloudModel::Host.arches_for_os('MOS6502-DOS')).to eq CloudModel::Host::TESTED_ARCHITECTURES
      end
    end

    describe '.os_supports_arch?' do
      it { expect(CloudModel::Host.os_supports_arch?('debian-13', 'riscv64')).to be true }
      it { expect(CloudModel::Host.os_supports_arch?('debian-12', 'riscv64')).to be false }
    end
  end
end