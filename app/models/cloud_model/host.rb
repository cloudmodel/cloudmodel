require 'net/ssh'
require 'net/sftp'

unless defined?(Zeitwerk)
  require_relative('mixins/e_num_fields')
  require_relative('mixins/has_issues')
  require_relative('mixins/smart_to_string')
end

module CloudModel
  # Represents a physical or virtual server managed by CloudModel.
  #
  # A Host runs Ubuntu or Debian with LXD and ZFS. It is the root of the
  # management hierarchy: hosts own {Guest}s (LXD containers), network
  # {Address}es, {FirewallRule}s, and extra {Zpool}s.
  #
  # All remote operations (command execution, file transfer, LXD control) go
  # through an SSH connection established via {#ssh_connection}. CloudModel
  # authenticates using the key at `CloudModel.config.ssh_key_file`.
  #
  # @example Connect and run a command
  #   success, output = host.exec('uname -r')
  #
  # @example Deploy a host asynchronously
  #   host.deploy   # enqueues HostJobs::DeployJob
  #   host.deploy!  # runs synchronously
  class Host

    module SmartGettersAndSetters
      def cpu_count
       if super < 0
         begin
           success, result = exec 'grep processor.*:\ [0-9] /proc/cpuinfo | wc -l'
           self.cpu_count = result.to_i
         rescue
         end
       end
       super
      end

      def primary_address=(value)
        if value.class == String
         value = CloudModel::Address.from_str(value)
        end

        super value
      end

      def private_network=(value)
        if value.class == String
          value = CloudModel::Address.from_str(value)
        end

        super value
      end
    end

    include Mongoid::Document
    include Mongoid::Timestamps
    include CloudModel::Mixins::LiveLog
    include CloudModel::Mixins::ENumFields
    include CloudModel::Mixins::HasIssues
    prepend CloudModel::Mixins::SmartToString
    prepend SmartGettersAndSetters

    field :name, type: String
    field :tinc_public_key, type: String
    field :initial_root_pw, type: String
    field :cpu_name, type: String
    field :cpu_count, type: Integer, default: -1
    # Debian architecture names. amd64/arm64 are tested end-to-end; ppc64el,
    # riscv64 and loong64 are recognized for future use (i18n, forms, arch
    # detection) but NOT yet validated for template builds or VM provisioning.
    ARCHITECTURES = %w(amd64 arm64 ppc64el riscv64 loong64).freeze
    TESTED_ARCHITECTURES = %w(amd64 arm64).freeze

    # Which arches each OS release sensibly supports as an official *release*
    # architecture (not Debian-ports). Guides valid arch/os_version combos;
    # keys are matched by prefix so "ubuntu-22.04.4" resolves to "ubuntu-22.04".
    # Notably: riscv64 is a Debian release arch only from Debian 13 (trixie);
    # loong64 (LoongArch) has no stable release yet — recognized but with no OS.
    OS_ARCHITECTURES = {
      'debian-12'    => %w(amd64 arm64 ppc64el),
      'debian-13'    => %w(amd64 arm64 ppc64el riscv64),
      'ubuntu-18.04' => %w(amd64 arm64 ppc64el),
      'ubuntu-20.04' => %w(amd64 arm64 ppc64el riscv64),
      'ubuntu-22.04' => %w(amd64 arm64 ppc64el riscv64),
      'ubuntu-24.04' => %w(amd64 arm64 ppc64el riscv64),
    }.freeze

    # Arches the given OS version sensibly supports (falls back to the tested
    # set for an unknown OS). @param os_version [String] e.g. "debian-13"
    def self.arches_for_os(os_version)
      key = OS_ARCHITECTURES.keys.find { |k| os_version.to_s.start_with?(k) }
      key ? OS_ARCHITECTURES[key] : TESTED_ARCHITECTURES
    end

    # @return [Boolean] whether os_version sensibly runs on arch
    def self.os_supports_arch?(os_version, arch)
      arches_for_os(os_version).include?(arch.to_s)
    end

    field :arch, type: String, default: 'amd64'
    field :mac_address_prefix, type: String
    field :system_disks, type: Array, default: ['sda', 'sdb']

    # OS of the host system itself (the HostTemplate it is deployed from);
    # nil means the engine default ("debian-#{CloudModel.config.debian_version}").
    field :os_version, type: String

    # Container manager on the host. LXD for every host deployed so far;
    # Incus from Debian 13 on (where it is the maintained one; Debian 13
    # still carries the frozen LXD 5.0.2 as well). The CLI
    # of both is the same for everything cloudmodel calls (init, config,
    # file, exec, storage, network, list, image), only the binary and the
    # state directory differ — see #lxc_bin and #virtualizer_dir.
    VIRTUALIZERS = %w(lxd incus).freeze
    field :virtualizer, type: String, default: 'lxd'
    field :zfs_arc_max, type: Integer # bytes; nil = auto, see #effective_zfs_arc_max
    # When the host-to-host ZFS sync key + forced command were last pushed
    # (see ZfsSyncKey); nil = volumes to/from this host still route through
    # the controller.
    field :zfs_sync_key_deployed_at, type: Time
    embeds_many :extra_zpools, class_name: "CloudModel::Zpool", inverse_of: :host
    accepts_nested_attributes_for :extra_zpools, allow_destroy: true

    enum_field :stage, {
      0x00 => :pending,
      0x10 => :testing,
      0x30 => :staging,
      0x40 => :production,
    }, default: :pending

    enum_field :deploy_state, {
      0x00 => :pending,
      0x01 => :running,
      0xe0 => :booting,
      0xf0 => :finished,
      0xf1 => :failed,
      0xff => :not_started
    }, default: :not_started

    field :deploy_last_issue, type: String
    field :last_deploy_finished_at, type: Time

    has_many :guests, class_name: "CloudModel::Guest", inverse_of: :host
    embeds_many :addresses, class_name: "CloudModel::Address", inverse_of: :host do
      def << (value)
        if value.class == String
          value = CloudModel::Address.from_str(value)
        elsif value.class == Hash
          value = CloudModel::Address.new(value)
        end

        super value
      end
    end
    accepts_nested_attributes_for :addresses, allow_destroy: true

    embeds_many :firewall_rules, class_name: "CloudModel::FirewallRule", inverse_of: :host
    accepts_nested_attributes_for :firewall_rules, allow_destroy: true

    embeds_one :primary_address, class_name: "CloudModel::Address", autobuild: true, inverse_of: :host
    accepts_nested_attributes_for :primary_address

    embeds_one :private_network, class_name: "CloudModel::Address", autobuild: true, inverse_of: :host
    accepts_nested_attributes_for :private_network

    validates :name, presence: true, uniqueness: true, format: {with: /\A[a-z0-9\-_]+\z/}
    validates :primary_address, presence: true
    validates :private_network, presence: true
    validates :mac_address_prefix, presence: true, uniqueness: true
    validates :virtualizer, inclusion: {in: VIRTUALIZERS}
    validate :virtualizer_available_on_os

    before_validation :generate_mac_address_prefix

    def addresses=(value)
      self.addresses.clear
      value.each do |v|
        self.addresses << v
      end
    end

    def to_param
      name
    end

    def private_address_collection
      private_network.list_ips - [private_network.gateway]
    end

    def available_private_address_collection
      all = private_address_collection
      used = guests.map{ |g| g.private_address }
      all - used
    end

    def external_address_collection
      addresses.map{ |a| a.list_ips if a.ip_version == 4 }.flatten
    end

    def available_external_address_collection
      all = external_address_collection
      used = guests.map{ |g| g.external_address }
      all - used - [nil]
    end

    def external_address_resolutions
      resolutions_v4 = []
      resolutions_v6 = []

      addresses.each do |address|
        if address.ip_version == 6
          resolutions_v6 += CloudModel::AddressResolution.for_subnet(address).to_a
        else
          resolutions_v4 += CloudModel::AddressResolution.for_subnet(address).to_a
        end
      end

      resolutions_v6 = resolutions_v6.flatten.sort{|a,b| a.cidr.cmp b.cidr}
      resolutions_v4 = resolutions_v4.flatten.sort{|a,b| a.cidr.cmp b.cidr}
      resolutions_v4 + resolutions_v6
    end

    def external_address_resolution_hash
      result = {}
      external_address_resolutions.each do |resolution|
        result[resolution.ip] = resolution.name
      end
      result
    end

    def dhcp_private_address
      available_private_address_collection.last
    end

    def dhcp_external_address
      available_external_address_collection.last
    end

    def private_address
      private_network.list_ips.first
    end

    def email_hostname
      hostname = primary_address.hostname

      if hostname == primary_address.ip.to_s or hostname !~ /.*\..*/
        hostname = "#{name}.#{CloudModel.config.email_domain || 'example.com'}"
      end

      hostname
    end

    def name_with_stage
      "[#{stage}] #{name}"
    end

    # tinc node name: tinc allows only letters, digits and underscores.
    # @return [String]
    def tinc_name
      name.downcase.gsub('-', '_')
    end

    # Hosts a node should keep a tinc meta connection to: deployed hosts
    # with a key, except itself (nil = a VPN client, which connects to all).
    # @param me [CloudModel::Host, nil]
    # @return [Array<CloudModel::Host>]
    def self.tinc_peers_of me
      all.select { |h| h.deploy_state == :finished and h.tinc_public_key.present? and h != me }
    end

    def self.update_tinc_keys
      CloudModel::Host.each do |host|
        begin
          host.worker.update_tinc_host_files
          puts "Updated keys on #{host.name}"
        rescue
          puts "Failed to update for #{host.name}"
        end
      end
    end

    # The host THIS cloudmodel instance runs on, resolved by matching a local
    # IP to a guest's private address (the app runs inside a guest container).
    # Used as the local ZFS receive target for pull backups.
    #
    # Memoized PER THREAD: the instance carries a Net::SSH session, which is
    # not thread safe — parallel backup workers and transfer monitors all
    # exec through this host, and a process-wide shared instance dies with
    # "stream closed in another thread" for every user at once. One instance
    # (and thus one SSH session) per thread keeps them isolated while still
    # reusing the connection within a worker.
    # @return [CloudModel::Host, nil]
    def self.local
      # Only memoize a resolved host: caching nil (e.g. DB not yet reachable on
      # first call) would pin the failure for the whole thread lifetime.
      cached = Thread.current[:cloud_model_local_host]
      return cached if cached
      require 'socket'
      ips = Socket.ip_address_list.select(&:ipv4?).map(&:ip_address)
      Thread.current[:cloud_model_local_host] = CloudModel::Guest.where(:private_address.in => ips).first&.host
    end

    # The host guest templates are built on, as configured via
    # `CloudModel.config.build_host_name` — either one name for all
    # architectures or a hash mapping arch to name
    # (e.g. `{'amd64' => 'core06', 'arm64' => 'host22'}`). Templates are
    # arch-specific, so builds must happen on a host of the template's arch;
    # an arch without a configured build host returns nil (the caller then
    # builds on the target host itself).
    # @param arch [String, nil] architecture the build is for. On a per-arch
    #   (hash) config an arch is required; without one there is no meaningful
    #   build host (building must target a specific platform) → nil.
    # @return [CloudModel::Host, nil] nil if not configured or unknown
    def self.build_host arch = nil
      config = CloudModel.config.build_host_name
      name = config.is_a?(Hash) ? (arch ? (config[arch.to_s] || config[arch.to_s.to_sym]) : nil) : config
      return nil if name.blank?
      host = where(name: name).first
      # A plain-string config names one host for everything; it can only
      # build natively for its own arch. For any other arch there is no
      # build host (the caller then builds on the target host itself). A
      # per-arch hash states the mapping explicitly and is trusted.
      return nil if host and arch and !config.is_a?(Hash) and host.arch.to_s != arch.to_s
      host
    end

    # The arch an arch-agnostic caller should build for by default: the first
    # configured build-host arch (hash config), or nil for a plain-string
    # config that already applies to every arch.
    def self.default_build_arch
      name = CloudModel.config.build_host_name
      name.is_a?(Hash) ? name.keys.first&.to_s : nil
    end

    def tinc_private_key
      require 'openssl'
      key = OpenSSL::PKey::RSA.new(2048)

      self.update_attributes tinc_public_key: key.public_key.to_s

      key
    end

    # Guards against silently dead connections: without keepalive a dropped
    # peer blocks a Net::SSH read FOREVER (in-process, so not even visible as
    # a child process) — a single unreachable host could hang a whole backup
    # run. With these options Net::SSH probes every 15s and raises after 3
    # missed answers (~45s); `timeout` bounds the initial TCP connect.
    SSH_OPTIONS = {
      timeout: 15,
      keepalive: true,
      keepalive_interval: 15,
      keepalive_maxcount: 3
    }.freeze

    # The SSH session to the host, one per host and thread: a Net::SSH
    # session is a single event loop that two threads cannot drive at once,
    # and one host document is shared by several threads when a monitoring
    # cycle checks a host's guests a few at a time. A thread that is done
    # with the host calls {#drop_ssh_connection!}.
    def ssh_connection
      ssh_connections[id] ||= if initial_root_pw
        Net::SSH.start(primary_address.ip, "root",
          password: initial_root_pw,
          verify_host_key: :never,
          **SSH_OPTIONS
        )
      else
        host_ip = if CloudModel.config.use_external_ip
          primary_address.ip
        else
          private_network.list_ips.first
        end

        begin
          Net::SSH.start(host_ip, "root",
            keys: [CloudModel.config.ssh_key_file],
            keys_only: true,
            password: '',
            **SSH_OPTIONS
          )
        rescue Errno::EHOSTUNREACH, Errno::ETIMEDOUT, Errno::ENETUNREACH, Net::SSH::ConnectionTimeout
          # If not reachable via VPN, try external IP.
          # Since SSH_OPTIONS sets timeout:, Net::SSH raises its own
          # ConnectionTimeout instead of the OS-level Errno::ETIMEDOUT.
          Net::SSH.start(primary_address.ip, "root",
            keys: [CloudModel.config.ssh_key_file],
            keys_only: true,
            password: '',
            **SSH_OPTIONS
          )
        end
      end
    end

    def sftp
      ssh_connection.sftp
    end

    # The current thread's SSH sessions by host id.
    def ssh_connections
      Thread.current[:cloud_model_ssh_connections] ||= {}
    end

    # Host can take part in direct host-to-host build volume syncs (as source
    # or target) — see ZfsSyncKey and Mixins::ZfsDatasetSync.
    def zfs_sync_key_deployed?
      zfs_sync_key_deployed_at.present?
    end

    def ssh_address
      ssh_connection.host
      #initial_root_pw ? primary_address.ip : private_address
    end

    def shell
      puts "ssh -i #{CloudModel.config.ssh_key_file.shellescape} root@#{ssh_address}"
    end

    def sync_inst_images
      if CloudModel.config.skip_sync_images
        return true
      end

      # TODO: make work with initial root pw
      command = "rsync -avz -e 'ssh -i #{CloudModel.config.ssh_key_file.shellescape}' #{CloudModel.config.data_directory.shellescape}/cloud/ root@#{ssh_address.to_s.shellescape}:/cloud"
      Rails.logger.debug command
      `#{command}`
    end

    # @param quiet [Boolean] don't echo the command into the live console
    #   (for commands that carry secrets; the output is still streamed)
    def exec command, quiet: false
      Rails.logger.debug "EXEC: #{quiet ? '(quiet command)' : command}"
      # Echo the remote command into the running flow's console — with only
      # the step names the live log gives no clue WHAT a step was doing when
      # it failed. Outside a capture (monitoring, rails console) stay quiet.
      stream_output = CloudModel::StdoutTee.capturing?
      puts "\n      $ #{command}" if stream_output and not quiet
      # Long-running commands (debootstrap, apt) stream their output LIVE
      # into the console line by line; \r counts as a line break so apt
      # progress updates don't buffer forever. The bytes are scrubbed to
      # valid UTF-8 per complete line (so a multi-byte character split across
      # two SSH packets survives), and nothing the console does may escape
      # this callback: it runs inside Net::SSH's packet dispatch, and an
      # exception there leaves the connection mid-dispatch — every later
      # channel on it (the next SFTP session, say) then waits forever.
      stream_buffer = ''.b
      stream_lines = lambda do |data|
        stream_buffer << data.b
        while i = stream_buffer.index(/[\r\n]/)
          line = stream_buffer.slice!(0..i)
          puts "        #{console_text line.chomp("\n").chomp("\r")}"
        end
      rescue => e
        Rails.logger.warn "Host#exec: console stream failed: #{e.class}: #{e.message}"
      end

      stdout_data = ''
      stderr_data = {}
      exit_status = nil
      exit_signal = nil
      #puts command

      # Close SFTP channel as it would break the ssh loop
      sftp.close_channel
      ssh_connection.instance_variable_set('@sftp', nil)

      begin
        ssh_connection.open_channel do |channel|
          channel.exec(command) do |ch, success|
            unless success
              abort "FAILED: couldn't execute command (ssh.channel.exec)"
            end
            channel.on_data do |ch,data|
              Rails.logger.debug "  STDOUT: #{data}"
              stdout_data += data
              stream_lines.call data if stream_output
            end

            channel.on_extended_data do |ch,type,data|
              Rails.logger.debug "  STDERR: (#{type}): #{data}"
              stderr_data[type] ||= ''
              stderr_data[type] += data
              stream_lines.call data if stream_output
            end

            channel.on_request("exit-status") do |ch,data|
              exit_status = data.read_long
              Rails.logger.debug "  exit-status: #{exit_status}"
            end

            channel.on_request("exit-signal") do |ch, data|
              exit_signal = data.read_long
              Rails.logger.debug "  exit-signal: #{exit_signal}"
            end
          end
        end
        ssh_connection.loop
      rescue Exception
        # Whatever tore us out of the event loop (a callback failure, an
        # interrupt, a dropped peer) leaves Net::SSH mid-dispatch; reusing
        # that connection hangs the next channel. Reconnect on the next call.
        drop_ssh_connection!
        raise
      end

      success = exit_status == 0
      Rails.logger.debug [success, stdout_data, stderr_data, exit_status, exit_signal]

      # Net::SSH hands over raw bytes; what we return ends up in live logs,
      # error messages and Mongo documents, which need valid UTF-8.
      stdout = console_text stdout_data
      unless success
        stdout += "\n\n" + stderr_data.values.map { |e| console_text e } * "\n"
      end

      # Flush a trailing partial line of the live stream
      puts "        #{console_text stream_buffer}" if stream_output and not stream_buffer.empty?

      return [success, stdout]
    end

    # Raw command output as valid UTF-8 (undecodable bytes become '?').
    def console_text bytes
      bytes.to_s.dup.force_encoding(Encoding::UTF_8).scrub('?')
    end

    # Forgets the current thread's SSH connection to this host and closes its
    # socket, so the next {#ssh_connection} opens a fresh one. For connections
    # whose event loop was aborted (see {#exec}) — Net::SSH offers no way to
    # resync them — and for threads that are done with the host.
    def drop_ssh_connection!
      connection = ssh_connections.delete id
      connection&.shutdown!
    rescue => e
      Rails.logger.warn "Host#drop_ssh_connection!: #{e.class}: #{e.message}"
    end

    def exec! command, message, quiet: false
      success, data = exec command, quiet: quiet

      unless success
        raise "#{message}:\n\n#{data}"
      end
      data
    end

    # Alias of the content-less LXD image that stands in for `lxc init
    # --empty` on LXD versions without it (see LxdContainer#init_empty_container).
    LXD_EMPTY_IMAGE_ALIAS = 'cloudmodel-empty'

    # @return [String] OS of the host system, e.g. "debian-13"
    def effective_os_version
      os_version.presence || "debian-#{CloudModel.config.debian_version}"
    end

    # @return [Boolean] whether the host runs Incus instead of LXD
    def incus?
      virtualizer == 'incus'
    end

    # @return [String] the container manager's CLI as found in PATH
    #   ("lxc" or "incus")
    def lxc_bin
      incus? ? 'incus' : 'lxc'
    end

    # @return [String] absolute path of the container manager's CLI (systemd
    #   units, and where the PATH of a non-interactive shell is not trusted)
    def lxc_path
      "/usr/bin/#{lxc_bin}"
    end

    # @param command [String] arguments of the container manager's CLI
    # @return [String] the full command line, e.g. "incus list"
    def lxc_command command
      "#{lxc_bin} #{command}"
    end

    # @return [String] the container manager's state directory (on md4)
    def virtualizer_dir
      incus? ? '/var/lib/incus' : '/var/lib/lxd'
    end

    # Incus is in no Debian release before 13 (bookworm only has it in
    # backports); LXD is in every release the host templates are built from.
    INCUS_MIN_DEBIAN = 13

    # @return [Boolean] whether the given virtualizer can be installed on the OS
    def self.virtualizer_available?(virtualizer, os_version)
      debian = os_version.to_s[/\Adebian-(\d+)/, 1]&.to_i
      case virtualizer.to_s
      when 'incus' then !debian.nil? && debian >= INCUS_MIN_DEBIAN
      when 'lxd' then true
      else false
      end
    end

    # Makes sure the empty image is registered with this host's LXD and
    # returns its alias. The image is a metadata tarball (architecture from
    # the host kernel, which LXD accepts under its own alias names) plus a
    # rootfs tarball holding nothing but the top-level directory — a few
    # hundred bytes, imported once; every later init reuses it.
    # @return [String] the image alias
    def ensure_lxd_empty_image!
      return LXD_EMPTY_IMAGE_ALIAS if exec(lxc_command("image info #{LXD_EMPTY_IMAGE_ALIAS}"), quiet: true).first

      exec! [
        'd=$(mktemp -d)',
        'cd "$d"',
        %(printf 'architecture: %s\\ncreation_date: %s\\nproperties:\\n  description: cloudmodel empty image (template volume attached after init)\\n' "$(uname -m)" "$(date +%s)" > metadata.yaml),
        'tar -czf metadata.tar.gz metadata.yaml',
        'mkdir rootfs',
        'tar -czf rootfs.tar.gz -C rootfs .',
        lxc_command("image import metadata.tar.gz rootfs.tar.gz --alias #{LXD_EMPTY_IMAGE_ALIAS}"),
        'cd /',
        'rm -rf "$d"'
      ] * ' && ', "Failed to import the empty LXD image"

      LXD_EMPTY_IMAGE_ALIAS
    end

    # Whether something is mounted at `mountpoint` (below `root`). Asks the
    # kernel through mountpoint(8) rather than grepping `mount`, whose output
    # on a host with a hundred containers is a screenful per probe — and
    # prepare_chroot probes four times per chroot. Quiet: the probe is noise
    # in a build console, and it prints nothing anyway.
    def mounted_at? mountpoint, root=''
      path = "#{root.gsub(/[\/]$/, '')}/#{mountpoint.gsub(/^[\/]/, '')}"
      exec("mountpoint -q #{path.shellescape}", quiet: true).first
    end

    def boot_fs_mounted? root=''
      mounted_at? '/boot', root
    end

    def mount_boot_fs root=''
      # Don't mount /boot if already mounted!
      if boot_fs_mounted? root
        return true
      else
        boot = "#{root}/boot".shellescape
        success, data = exec "mkdir -p #{boot} && mount /dev/md0 #{boot}"
        unless success
          success, data = exec "mount /dev/md/rescue:0 #{boot}"
        end

        return success
      end
    end

    def unmount_boot_fs root=''
      success, data = exec "umount #{"#{root}/boot".shellescape}"

      return success
    end

    def cpu_name
      if super.blank?
        success, result = exec('cat /proc/cpuinfo')
        # ARM kernels (e.g. aarch64 VMs) have no "model name" in cpuinfo —
        # fall back to lscpu's "Model name" there.
        line = success && result.lines.find{|l| l =~ /model name/}
        unless line
          success, result = exec('lscpu')
          line = success && result.lines.find{|l| l =~ /Model name/}
        end
        name = line && line.split(':')[1].to_s.strip
        if name.blank? or name == '-' # QEMU's virtual CPU reports no model
          success, machine = exec('uname -m')
          name = success ? "Unknown (#{machine.strip})" : nil
        end
        if name
          update_attribute :cpu_name, name
          name
        else
          "Unknown"
        end
      else
        super
      end
    end

    # No reachability probe first: an ICMP ping needs privileges the app
    # user may not have, and the SSH connect timeout answers the question
    # anyway.
    def system_info
      success, result = exec('check_mk_agent')
      if success
        success, df_result = exec('df -k -T')
        if success
          result.gsub! "<<<df>>>", "<<<df_check_mk>>>"
          df_result = df_result.lines
          df_result.shift
          result += "<<<df>>>\n" + (df_result * "")
        end
        CloudModel::CheckMkParser.parse result
      else
        {'error' => result}
      end
    end

    def live_lxc_info
      begin
        success, result = exec(lxc_command('list --format yaml'))
        if success
          result = YAML.load(result, permitted_classes: [Symbol, Time])

          result ||= []
          info = {}

          result.each do |c|
            info[c.delete('name')] = c
          end

          info
        else
          {}
        end
      rescue
        {}
      end
    end

    def memory_size
      if check_result = monitoring_last_check_result and sys_info = check_result['system'] and mem_info = sys_info['mem']
        mem_info['mem_total'].to_i * 1024
      end
    end

    # Upper bound for the ZFS ARC in bytes, written to modprobe on deploy so the
    # cache can't grow until it pushes guest/app memory into swap. An explicit
    # {#zfs_arc_max} wins; otherwise default to 1/8 of RAM (min 2 GiB), leaving
    # the bulk of RAM for guests. nil when RAM is unknown (no monitoring yet) —
    # the template then omits the cap and ZFS keeps its own ~50%-of-RAM default.
    def effective_zfs_arc_max
      return zfs_arc_max if zfs_arc_max.to_i > 0
      ram = memory_size.to_i
      return nil if ram <= 0
      [ram / 8, 2 * 1024**3].max
    end

    def mem_usage
      if check_result = monitoring_last_check_result and sys_info = check_result['system'] and mem_info = sys_info['mem']
        total = memory_size
        available = mem_info['mem_available'].to_i * 1024
        100.0 * (total - available) / total
      end
    end

    def cpu_usage
      if check_result = monitoring_last_check_result and sys_info = check_result['system'] and cpu_info = sys_info['cgroup_cpu']
        cpu_info['last_5_minutes_percentage']
      end
    end

    def deployable?
      [:finished, :failed, :not_started].include? deploy_state
    end

    def worker
      CloudModel::Workers::HostWorker.new self
    end

    def deploy(options = {})
      unless deployable? or options[:force]
        return false
      end

      update_attribute :deploy_state, :pending
      reset_live_log

      begin
        CloudModel::HostJobs::DeployJob.perform_later id.to_s
      rescue Exception => e
        update_attributes deploy_state: :failed, deploy_last_issue: 'Unable to enqueue job! Try again later.'
        CloudModel.log_exception e
        return false
      end
    end

    def deploy!(options={})
      unless deployable? or options[:force]
        return false
      end

      with_live_log verbose: options[:verbose] do
        worker.deploy options
      end
    end

    def redeploy(options = {})
      unless deployable? or options[:force]
        return false
      end

      update_attribute :deploy_state, :pending
      reset_live_log

      begin
        CloudModel::HostJobs::RedeployJob.perform_later id.to_s
      rescue Exception => e
        update_attributes deploy_state: :failed, deploy_last_issue: 'Unable to enqueue job! Try again later.'
        CloudModel.log_exception e
        return false
      end
    end

    def redeploy!(options={})
      unless deployable? or options[:force]
        return false
      end

      with_live_log verbose: options[:verbose] do
        worker.redeploy options
      end
    end

    def restart_firewall
      CloudModel::Workers::FirewallWorker.new(self).write_scripts
      exec! "/etc/cloud_model/firewall_stop && /etc/cloud_model/firewall_start", "Failed to restart Firewall!"
    end

    def generate_mac_address_prefix
      def format_mac_address_prefix(i)
        i.to_s(16).rjust(4,'0').upcase.scan(/.{1,2}/) * ':'
      end
      i = CloudModel.config.host_mac_address_prefix_init.gsub(':', '').hex

      while(i<2**16 and CloudModel::Host.where(mac_address_prefix: format_mac_address_prefix(i), :_id.ne => id).count > 0)
        i += 1
      end

      self.mac_address_prefix = format_mac_address_prefix(i)
    end

    private
    def virtualizer_available_on_os
      return if errors.include?(:virtualizer)
      unless self.class.virtualizer_available?(virtualizer, effective_os_version)
        errors.add :virtualizer, :not_available_on_os, os_version: effective_os_version
      end
    end

    def set_mac_address_prefix
      generate_mac_address_prefix if mac_address_prefix.blank?
    end
  end
end
