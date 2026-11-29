require 'fileutils'
require 'net/http'
require 'net/sftp'
require 'securerandom'

module CloudModel
  module Workers
    # Worker that provisions and redeploys a physical/virtual {CloudModel::Host}.
    #
    # Handles disk partitioning, RAID and ZFS setup, OS image population,
    # network/firewall/tinc VPN configuration, LXD initialisation, SSH key
    # setup, and grub boot configuration. Also provides {#update_tinc_host_files}
    # for refreshing VPN host entries without a full redeploy.
    class HostWorker < BaseWorker
      include CloudModel::Workers::Mixins::UnattendedUpgrades
      include CloudModel::Workers::Mixins::CheckMkAgentPlugins

      def host
        @host
      end

      def root
        "/mnt/newroot"
      end

      def config_firewall
        #
        # Configure firewall
        #

        CloudModel::Workers::FirewallWorker.new(@host).write_scripts root: root
      end

      def config_fstab
        #
        # Configure fstab
        #

        render_to_remote '/cloud_model/host/etc/fstab', "#{root}/etc/fstab", host: @host, timestamp: @timestamp, swap_disks: @host.system_disks.map{|d| stable_swap_device d}
      end

      def config_zfs
        #
        # Cap the ZFS ARC (modprobe param) so cache growth can't push guest
        # memory into swap. Applies on the reboot that concludes the deploy.
        #
        mkdir_p "#{root}/etc/modprobe.d"
        render_to_remote '/cloud_model/host/etc/modprobe_d/zfs', "#{root}/etc/modprobe.d/zfs.conf", host: @host
      end

      # The controller's own key pair for reaching hosts as root
      # (CloudModel.config.ssh_key_file); created when a deploy first needs it.
      def controller_ssh_key
        CloudModel::SshKeyPair.new CloudModel.config.ssh_key_file, type: 'rsa', bits: 4096
      end

      def set_authorized_keys options={}
        #prepare_chroot root
        controller_ssh_key.ensure!
        @host.sftp.upload! controller_ssh_key.public_key_file, "/root/.ssh/authorized_keys"
        # TODO: Add mode where no initial_root_pw is given, but external ip is used
        # @host.update_attribute :initial_root_pw, nil
      end

      # Installs the host-to-host ZFS sync key (see {CloudModel::ZfsSyncKey}):
      # the private key so this host can push build volumes to its peers, the
      # forced-command wrapper, and the restricted authorized_keys entry so it
      # can receive them. Idempotent; `base_path` is the deploy root during a
      # host deploy and '' for a live push to a running host.
      def deploy_zfs_sync_key base_path = ''
        CloudModel::ZfsSyncKey.ensure!

        ssh_dir = "#{base_path}/root/.ssh"
        mkdir_p ssh_dir
        @host.exec! "chmod 700 #{ssh_dir.shellescape}", 'Failed to set mode on /root/.ssh'

        key_path = "#{base_path}#{CloudModel::ZfsSyncKey::REMOTE_KEY_PATH}"
        @host.sftp.upload! CloudModel::ZfsSyncKey.private_key_file, key_path
        @host.exec! "chmod 600 #{key_path.shellescape}", 'Failed to set mode on the ZFS sync key'

        wrapper_path = "#{base_path}#{CloudModel::ZfsSyncKey::WRAPPER_PATH}"
        mkdir_p File.dirname(wrapper_path)
        render_to_remote "/cloud_model/host#{CloudModel::ZfsSyncKey::WRAPPER_PATH}", wrapper_path, 0755

        # Replace any previous entry for this key (matched by its comment),
        # keep everything else, then append the current restricted line.
        authorized_keys = "#{ssh_dir}/authorized_keys"
        line = CloudModel::ZfsSyncKey.authorized_keys_line
        @host.exec! "touch #{authorized_keys.shellescape} && " \
          "grep -v #{CloudModel::ZfsSyncKey::COMMENT.shellescape} #{authorized_keys.shellescape} > #{authorized_keys.shellescape}.tmp; " \
          "echo #{line.shellescape} >> #{authorized_keys.shellescape}.tmp && " \
          "mv #{authorized_keys.shellescape}.tmp #{authorized_keys.shellescape} && " \
          "chmod 600 #{authorized_keys.shellescape}",
          'Failed to authorize the ZFS sync key'

        @host.update_attribute :zfs_sync_key_deployed_at, Time.now
      end

      # The machine's real architecture wins over whatever was set on host
      # creation — a wrong arch would select the wrong templates and build
      # hosts for everything deployed onto it.
      def detect_arch
        machine = @host.exec!('uname -m', 'Failed to detect architecture').strip
        # Map the kernel arch (uname -m) to the Debian arch name we store.
        arch = case machine
        when 'x86_64' then 'amd64'
        when 'aarch64', 'arm64' then 'arm64'
        when 'ppc64le' then 'ppc64el'
        when 'riscv64' then 'riscv64'
        when 'loongarch64' then 'loong64'
        else machine
        end

        if @host.arch != arch
          comment_sub_step "Correcting arch #{@host.arch.inspect} → #{arch.inspect}"
          @host.update_attributes! arch: arch
        end
      end

      def boot_deploy_root options={}
        comment_sub_step 'Ensure /boot is mounted'
        @host.unmount_boot_fs

        unless @host.mount_boot_fs root
          raise "Failed to mount /boot to chroot"
        end

        comment_sub_step 'Copy kernel and grub to /boot'
        chroot root, "cd /kernel; tar cf - * | ( cd /boot; tar xfp -)"

        # #
        # # chroot to execute grub bootstrap script
        # #
        # success, mtab = @host.exec('mount')
        # print '.'

        #render_to_remote "/cloud_model/host/etc/default/grub", "#{root}/etc/default/grub", root: @deploy_lv

        comment_sub_step 'Setup grub bootloader'
        chroot! root, "mdadm --detail --scan >> /etc/mdadm/mdadm.conf", "Failed to update mdadm.conf"
        chroot! root, "update-initramfs -u", "Failed to update initram"
        chroot! root, "grub-install --no-floppy --recheck /dev/#{@host.system_disks.first}", "Failed to install grub on #{@host.system_disks.first}"
        chroot! root, "grub-mkconfig -o /boot/grub/grub.cfg", 'Failed to config grub'
        @host.system_disks[1..].each do |dev|
          chroot! root, "grub-install --no-floppy /dev/#{dev}", "Failed to install grub on #{dev}"
        end

        unless options[:no_reboot]
          comment_sub_step 'Reboot Host'
          @host.update_attribute :deploy_state, :booting

          #
          # Reboot host
          #

          @host.exec! 'reboot', 'Failed to reboot host'
        end
      end

      # tinc stores one file per node under hosts/, named after the node
      # with hyphens replaced (tinc node names allow no hyphen).
      # @return [String]
      def self.tinc_node_name name
        name.to_s.downcase.gsub('-', '_')
      end

      # Node names that must have a host file: every VPN client and every host.
      # @return [Array<String>]
      def tinc_expected_nodes
        (CloudModel::VpnClient.all.map { |c| self.class.tinc_node_name c.name } +
          CloudModel::Host.all.map { |h| self.class.tinc_node_name h.name }).uniq
      end

      # Host files on the running host that belong to no VPN client and no
      # host any more (a deleted client or host). tincd keeps accepting such
      # a node as long as its file exists.
      # @return [Array<String>] node names
      def stale_tinc_host_files
        expected = tinc_expected_nodes
        return [] if expected.empty? # never treat an empty database as "remove everything"
        _, out = @host.exec "ls -1 /etc/tinc/vpn/hosts/"
        out.to_s.split("\n").map(&:strip).reject(&:blank?) - expected
      end

      # Writes a host file for every VPN client and host. On the running host
      # (root ''), files of nodes that no longer exist are moved aside to
      # /etc/tinc/vpn/hosts.removed/ and tincd re-reads its configuration
      # (SIGHUP), which also closes connections of nodes whose file is gone.
      # @param root [String] system root ('' for the running host)
      # @param prune [Boolean] move stale host files aside (running host only)
      # @return [Array<String>] node names whose files were moved aside
      def update_tinc_host_files root = '', prune: true
        mkdir_p "#{root}/etc/tinc/vpn/hosts/"
        CloudModel::VpnClient.each do |client|
          render_to_remote "/cloud_model/host/etc/tinc/client", "#{root}/etc/tinc/vpn/hosts/#{self.class.tinc_node_name(client.name).shellescape}", client: client
        end

        CloudModel::Host.each do |host|
          render_to_remote "/cloud_model/host/etc/tinc/host", "#{root}/etc/tinc/vpn/hosts/#{self.class.tinc_node_name(host.name).shellescape}", host: host
        end

        removed = []
        if prune and root.empty?
          removed = stale_tinc_host_files
          unless removed.empty?
            stamp = Time.now.utc.strftime('%Y%m%d%H%M%S')
            @host.exec! "mkdir -p /etc/tinc/vpn/hosts.removed", 'Failed to create the folder for removed tinc host files'
            removed.each do |node|
              @host.exec! "mv /etc/tinc/vpn/hosts/#{node.shellescape} /etc/tinc/vpn/hosts.removed/#{node.shellescape}.#{stamp}", "Failed to remove the tinc host file of #{node}"
            end
          end
          # Reload in any case: new or changed client files take effect too.
          @host.exec "systemctl reload tinc@vpn 2>/dev/null || pkill -HUP -x tincd"
        end

        removed
      end

      # Lets tincd use Blowfish where the system runs OpenSSL 3, which keeps
      # it in the legacy provider: writes /etc/tinc/openssl-legacy.cnf and,
      # on OpenSSL 3 only (1.1 does not know the providers section), a
      # tinc@ drop-in pointing OPENSSL_CONF at it.
      # @param root [String] system root ('' for the running host)
      # @return [Boolean] whether the drop-in is in place
      def config_tinc_openssl root = ''
        render_to_remote "/cloud_model/host/etc/tinc/openssl-legacy.cnf", "#{root}/etc/tinc/openssl-legacy.cnf"
        _, version = root.empty? ? @host.exec('openssl version') : @host.exec("chroot #{root.shellescape} openssl version")
        dropin = "#{root}/etc/systemd/system/tinc@.service.d"
        if version.to_s[/\AOpenSSL (\d+)\./, 1].to_i >= 3
          mkdir_p dropin
          render_to_remote "/cloud_model/host/etc/systemd/system/tinc_service_d/openssl_legacy_conf", "#{dropin}/openssl-legacy.conf"
          true
        else
          @host.exec "rm -f #{"#{dropin}/openssl-legacy.conf".shellescape}"
          false
        end
      end

      # Kernel limits for tinc's UDP socket buffers (sysctl.d), applied in
      # place on a running host — they must be up before tincd sets its
      # buffers, so this runs before a tinc restart.
      # @param root [String] system root ('' for the running host)
      def config_tinc_sysctl root = ''
        mkdir_p "#{root}/etc/sysctl.d"
        render_to_remote "/cloud_model/host/etc/sysctl.d/60-tinc.conf", "#{root}/etc/sysctl.d/60-tinc.conf"
        @host.exec! "sysctl -q -p /etc/sysctl.d/60-tinc.conf", 'Failed to apply the tinc sysctl settings' if root.empty?
        true
      end

      # tinc files of the running host and what they render to now, for a
      # dry run.
      # @return [Hash{String=>Array(String, String)}] path => [live, rendered]
      def tinc_config_changes
        files = {
          '/etc/tinc/vpn/tinc.conf' => render("/cloud_model/host/etc/tinc/tinc.conf", host: @host),
          '/etc/tinc/vpn/tinc-up' => render("/cloud_model/host/etc/tinc/tinc-up", host: @host),
          '/etc/sysctl.d/60-tinc.conf' => render("/cloud_model/host/etc/sysctl.d/60-tinc.conf")
        }
        CloudModel::Host.each do |host|
          files["/etc/tinc/vpn/hosts/#{host.name.downcase.gsub('-', '_')}"] = render("/cloud_model/host/etc/tinc/host", host: host)
        end
        files.each_with_object({}) do |(path, rendered), changes|
          _, live = @host.exec "cat #{path.shellescape}"
          changes[path] = [live.to_s, rendered] unless live.to_s.strip == rendered.to_s.strip
        end
      end

      # Pushes the tinc configuration (host files, tinc.conf, tinc-up), the
      # OpenSSL legacy drop-in and the sysctl limits to the running host and
      # sets the interface MTU and queue length in place — the kernel then
      # never hands tinc a packet above the MTU and queues bursts instead of
      # dropping them, without dropping a connection. The running tincd
      # picks up the fixed PMTU, MSS clamping and socket buffers only on a
      # restart, which interrupts traffic between hosts for a few seconds.
      # @param restart [Boolean] restart tincd afterwards
      def deploy_tinc_config restart: false
        update_tinc_host_files
        render_to_remote "/cloud_model/host/etc/tinc/tinc.conf", "/etc/tinc/vpn/tinc.conf", host: @host
        render_to_remote "/cloud_model/host/etc/tinc/tinc-up", "/etc/tinc/vpn/tinc-up", 0755, host: @host
        config_tinc_openssl
        config_tinc_sysctl
        @host.exec! "systemctl daemon-reload", "Failed to reload systemd"
        @host.exec! "ip link set vpn mtu #{CloudModel.config.tinc_mtu.to_i}", "Failed to set the tinc interface MTU"
        @host.exec! "ip link set vpn txqueuelen #{CloudModel.config.tinc_txqueuelen.to_i}", "Failed to set the tinc interface queue length"
        @host.exec! "systemctl restart tinc@vpn", "Failed to restart tinc" if restart
        true
      end

      def disk_partition_device device, number
        if not number.is_a? Integer or number < 1
          raise "Partition number must be a positive integer value. First partition is 1."
        end

        # A system disk may be given by its stable link below /dev
        # (disk/by-id/ata-<model>_<serial>), whose partitions are "-partN".
        if device =~ %r{\Adisk/by-}
          "#{device}-part#{number}"
        elsif device =~ /\A[sh]d/
          "#{device}#{number}"
        else
          "#{device}p#{number}"
        end
      end

      # Disk names are not stable across boots (the rescue system and the
      # installed one may enumerate sdX differently), so what the installed
      # system acts on by itself — the guests pool created on first boot and
      # the swap — is addressed by id. Falls back to the plain name where the
      # device has no such link (e.g. virtual disks).
      # @param partition [String] e.g. "sda7"
      # @return [String] e.g. "/dev/disk/by-id/ata-<model>_<serial>-part7"
      def stable_partition_path partition
        success, links = @host.exec "udevadm info --query=symlink --name=/dev/#{partition.shellescape}"
        if success
          link = links.to_s.split.grep(%r{\Adisk/by-id/(ata|nvme|scsi)-}).reject { |l| l =~ /nvme-eui|nvme-nvme/ }.sort.first
          return "/dev/#{link}" if link
        end
        partition
      end

      # @param device [String] system disk, e.g. "sda"
      # @return [String] fstab device of its swap partition relative to /dev,
      #   by UUID when mkswap has written one
      def stable_swap_device device
        partition = disk_partition_device device, 2
        success, uuid = @host.exec "blkid -s UUID -o value /dev/#{partition.shellescape}"
        uuid = uuid.to_s.strip
        success && uuid =~ /\A[0-9a-f-]+\z/i ? "disk/by-uuid/#{uuid}" : partition
      end

      def init_raid_device md_data, md
        if md_data =~ /#{md[:device]} \: active raid1/
          comment_sub_step "Skip RAID device #{md[:device]} for #{md[:name]}, as already active", indent: 4
        else
          comment_sub_step "Init RAID device #{md[:device]} for #{md[:name]}", indent: 4
          devs = @host.system_disks.map{|dev| "/dev/#{disk_partition_device dev, md[:partition]}"}
          @host.exec "mdadm --zero-superblock #{devs * ' '}"
          # --run: mdadm >= 4.x asks "Continue creating array?" despite -f
          # (e.g. for boot-device metadata) and an exec without a terminal
          # would wait for that answer forever.
          @host.exec "mdadm --create -e1 -f --run /dev/#{md[:device]} --level=1 --raid-devices=#{devs.size} #{devs * ' '}"
        end
      end

      def init_system_disk
        comment_sub_step 'Partition system disks'

        block_size = 2048
        offset_size = 1
        boot_size = 512
        swap_size = 256*1024
        root_size = 32*1024
        cloud_size = 96*1024
        lxd_size = 24*1024

        part_cmd = "sgdisk -go "
        part_cmd += "-n 1:#{offset_size*block_size}:#{(offset_size+boot_size)*block_size-1} -t 1:ef02 -c 1:boot "
        offset_size += boot_size
        part_cmd += "-n 2:#{offset_size*block_size}:#{(offset_size+swap_size)*block_size-1} -t 2:8200 -c 2:swap "
        offset_size += swap_size
        part_cmd += "-n 3:#{offset_size*block_size}:#{(offset_size+root_size)*block_size-1} -t 3:fd00 -c 3:root_a "
        offset_size += root_size
        part_cmd += "-n 4:#{offset_size*block_size}:#{(offset_size+root_size)*block_size-1} -t 4:fd00 -c 4:root_b "
        offset_size += root_size
        part_cmd += "-n 5:#{offset_size*block_size}:#{(offset_size+cloud_size)*block_size-1} -t 5:fd00 -c 5:cloud "
        offset_size += cloud_size
        part_cmd += "-n 6:#{offset_size*block_size}:#{(offset_size+lxd_size)*block_size-1} -t 6:fd00 -c 6:lxd "
        offset_size += lxd_size
        part_cmd += "-N 7 -t 7:8300 -c 7:guests "

        @host.system_disks.each do |dev|
          @host.exec! part_cmd + "/dev/#{dev}", "Failed to create partitions on #{dev}"
        end

        comment_sub_step 'Make RAID'

        if md_data = @host.exec('cat /proc/mdstat') and md_data[0] and md_data = md_data[1]
          init_raid_device md_data, name: 'boot', device: 'md0', partition: 1
          init_raid_device md_data, name: 'cloud', device: 'md1', partition: 5
          init_raid_device md_data, name: 'root_a', device: 'md2', partition: 3
          init_raid_device md_data, name: 'root_b', device: 'md3', partition: 4
          init_raid_device md_data, name: 'lxd', device: 'md4', partition: 6
        else
          raise 'Failed to stat md data'
        end

        comment_sub_step 'Make swap space'

        @host.system_disks.each do |dev|
          @host.exec! "mkswap /dev/#{disk_partition_device dev, 2}", "Failed to create swap on #{dev}"
        end

        comment_sub_step 'Format boot array'

        @host.exec! 'mkfs.ext2 /dev/md0', 'Failed to create boot filesystem'

        comment_sub_step 'Format cloud array'

        @host.exec! 'mkfs.ext4 /dev/md1', 'Failed to create cloud filesystem'
        @host.exec 'mkdir -p /cloud'
        @host.exec! 'mount /dev/md1 /cloud', 'Failed to mount cloud filesystem'

        comment_sub_step "Format #{@host.virtualizer} array"

        @host.exec! 'mkfs.ext4 /dev/md4', "Failed to create #{@host.virtualizer} filesystem"
        @host.exec "mkdir -p #{@host.virtualizer_dir}"
        @host.exec! "mount /dev/md4 #{@host.virtualizer_dir}", "Failed to mount #{@host.virtualizer} filesystem"
      end

      def ensure_cloud_filesystem
        unless @host.mounted_at? '/cloud'
          mkdir_p "/cloud"
          @host.exec! 'mount /dev/md1 /cloud', 'Failed to mount cloud filesystem'
        end
      end

      def deploy_root_device
        if @deploy_root_device
          #debug "DRD cached"
          return @deploy_root_device
        else
          current_root_device = @host.exec('findmnt -n -o SOURCE /')[1].strip
          @deploy_root_device = "/dev/md2"

          if current_root_device == '/dev/md2'
            @deploy_root_device = "/dev/md3"
          end

          @deploy_root_device
        end
      end

      def make_deploy_root
        # Recursive unmount: a retry after a failed deploy leaves the deploy
        # root mounted with the lxd/incus volume (md4) nested below var/lib, so a
        # plain `umount #{root}` would fail busy and leave the device mounted
        # (mkfs then refuses). -R unmounts the nested mount first.
        @host.exec "umount -R #{root}"
        @host.exec "umount --all-targets #{deploy_root_device}"
        mkdir_p root

        @host.exec! "mkfs.ext4 #{deploy_root_device}", "Failed to create system fs"
        @host.exec! "mount #{deploy_root_device} #{root}", "Failed to mount system fs"
        mkdir_p "#{root}#{@host.virtualizer_dir}"
        @host.exec! "mount /dev/md4 #{root}#{@host.virtualizer_dir}", "Failed to mount system fs"
      end

      def use_last_deploy_root
        unless @host.mounted_at? root
          mkdir_p root
          @host.exec "umount #{deploy_root_device}"
          @host.exec! "mount #{deploy_root_device} #{root}", "Failed to mount system fs"
        end
      end

      def populate_deploy_root
        ensure_cloud_filesystem

        # make sure there is a HostTemplate and find out its tar file
        template = CloudModel::HostTemplate.last_useable(@host,
          indent: current_indent + 2,
          counter_prefix: "#{current_counter_prefix}",
          prepend_output: " [Building]\n"
        )

        # TODO: only do this if needed
        upload_template template

        #
        # Populate deploy root with system image
        #
        @host.exec! "cd #{root} && tar xzpf #{template.tarball}", "Failed to unpack system image!"

        mkdir_p "#{root}/inst"
      end

      # The Incus initialisation guest_zpool.service applies on first boot.
      def render_incus_preseed
        return unless @host.incus?
        mkdir_p "#{root}/etc/cloud_model"
        render_to_remote "/cloud_model/host/etc/cloud_model/incus_preseed", "#{root}/etc/cloud_model/incus_preseed.yaml", host: @host
      end

      def render_guest_zpool_service
        # Init zfspool on first boot if needed
        #comment_sub_step 'render guest_zpool service'
        render_to_remote "/cloud_model/host/etc/systemd/system/guest_zpool.service", "#{root}/etc/systemd/system/guest_zpool.service", guests_init_string: "mirror #{@host.system_disks.map{|d| stable_partition_path disk_partition_device(d, 7)} * ' '}", host: @host
        render_incus_preseed
        mkdir_p "#{root}/etc/systemd/system/basic.target.wants"
        chroot! root, "ln -sf /etc/systemd/system/guest_zpool.service /etc/systemd/system/basic.target.wants/guest_zpool.service", "Failed to add guest_zpool to autostart"
      end

      def config_deploy_root
        #mkdir_p "#{root}/etc/conf.d"

        comment_sub_step 'render network config'

        render_to_remote "/cloud_model/host/etc/systemd/system/network.service", "#{root}/etc/systemd/system/network.service", host: @host
        chroot root, "ln -sf /etc/systemd/system/network.service /etc/systemd/system/multi-user.target.wants/"
        render_to_remote "/cloud_model/support/etc/systemd/resolved.conf", "#{root}/etc/systemd/resolved.conf", host: @host
        # Without systemd-resolved (a separate package from Debian 12 on, not
        # in the host template) /etc/resolv.conf is whatever debootstrap
        # copied — the stub of the build host. Write the servers directly.
        unless @host.exec("test -x #{root}/usr/lib/systemd/systemd-resolved -o -x #{root}/lib/systemd/systemd-resolved").first
          @host.exec "rm -f #{root}/etc/resolv.conf"
          render_to_remote "/cloud_model/host/etc/resolve_conf", "#{root}/etc/resolv.conf", 0644, host: @host
        end
        #chroot! root, "systemd-resolve -i eth0#{CloudModel.config.dns_servers.each{|dns_server| " --set-dns #{dns_server}"}} ", "Failed to set DNS Servers"

        comment_sub_step 'config hostname and machine info'

        render_to_remote "/cloud_model/support/etc/hostname", "#{root}/etc/hostname", host: @host
        render_to_remote "/cloud_model/support/etc/machine_info", "#{root}/etc/machine-info", host: @host

        comment_sub_step 'config time synchronisation'

        # ntpsec panics and exits when the clock is off by more than ~1000s
        # (e.g. a QEMU dev VM resuming from host sleep with the frozen guest
        # clock hours behind), leaving the host permanently unsynced — and apt
        # then rejects "not valid yet" repo Release files. Let it step any offset
        # instead of panicking so the clock self-heals, and make sure it runs.
        chroot! root, "grep -q '^tinker panic 0' /etc/ntpsec/ntp.conf 2>/dev/null || echo 'tinker panic 0' >> /etc/ntpsec/ntp.conf", "Failed to configure ntpsec"
        chroot root, "systemctl enable ntpsec 2>/dev/null"

        comment_sub_step 'config firewall'

        config_firewall

        comment_sub_step 'update check_mk agent plugins'

        # Refresh the monitoring plugin set in the new root: the host template
        # may be older than the current plugin set, and a deploy must not
        # silently downgrade monitoring.
        deploy_check_mk_plugins root

        comment_sub_step 'ensure unattended security upgrades'

        # Same reason: the host template may predate the feature.
        refresh_unattended_upgrades root, role: :host

        unless @host.incus?
          # Incus has no lxd-bridge; lxdbr0 is created by guest_zpool.service
          comment_sub_step 'config lxd bridge network'

          render_to_remote "/cloud_model/host/etc/default/lxd-bridge", "#{root}/etc/default/lxd-bridge", host: @host
        end

        comment_sub_step 'config tinc vpn hosts'

        # TINC part
        mkdir_p "#{root}/etc/tinc/vpn"
        update_tinc_host_files root

        comment_sub_step 'render tinc config'

        render_to_remote "/cloud_model/host/etc/tinc/tinc.conf", "#{root}/etc/tinc/vpn/tinc.conf", host: @host
        render_to_remote "/cloud_model/host/etc/tinc/tinc-up", "#{root}/etc/tinc/vpn/tinc-up", 0755, host: @host
        config_tinc_openssl root
        config_tinc_sysctl root


        comment_sub_step 'render fstab'
        config_fstab

        comment_sub_step 'cap zfs arc'
        config_zfs

        comment_sub_step 'config open files'
        render_to_remote "/cloud_model/host/etc/sysctl.conf", "#{root}/etc/sysctl.conf", host: @host
        render_to_remote "/cloud_model/host/etc/security/limits.conf", "#{root}/etc/security/limits.conf", host: @host

        comment_sub_step 'config ssh keys'
        # Config /root/.ssh/authorized_keys
        controller_ssh_key.ensure!
        ssh_dir = "#{root}/root/.ssh"
        mkdir_p ssh_dir

        @host.sftp.upload! controller_ssh_key.public_key_file, "#{ssh_dir}/authorized_keys"
        # Host-to-host build volume sync (appends its restricted key line)
        deploy_zfs_sync_key root

        render_to_remote "/cloud_model/host/etc/ssh/sshd_config", "#{root}/etc/ssh/sshd_config", host: @host

        comment_sub_step 'config exim mailer'

        # Config exim form mail out
        render_to_remote "/cloud_model/host/etc/exim/exim-out.conf", "#{root}/etc/exim4/exim4.conf", host: @host

        comment_sub_step 'config lm_sensors'

        chroot root, "/usr/sbin/sensors-detect --auto"

        return true
      end

      # LXD initialisation (storage pool + lxdbr0) happens on first boot via
      # guest_zpool.service — it cannot run here: pre-boot the deploy root is
      # only a chroot without a running LXD daemon, and the guests zpool does
      # not exist yet either.

      def recover_lxd
        # # lxd recover
       #  This LXD server currently has the following storage pools:
       #  Would you like to recover another storage pool? (yes/no) [default=no]: yes
       #  Name of the storage pool: default
       #  Name of the storage backend (dir, zfs): zfs
       #  Source of the storage pool (block device, volume group, dataset, path, ... as applicable): guests
       #  Additional storage pool configuration property (KEY=VALUE, empty when done): zfs.pool_name=guests
       #  Additional storage pool configuration property (KEY=VALUE, empty when done):
       #  Would you like to recover another storage pool? (yes/no) [default=no]:
      end

      def update_tinc
        begin
          CloudModel::Host.update_tinc_keys
        rescue
        end
      end

      def make_keys
        mkdir_p "#{root}/etc/tinc/vpn/"
        render_to_remote "/cloud_model/host/etc/tinc/rsa_key.priv", "#{root}/etc/tinc/vpn/rsa_key.priv", 0600, host: @host
        # Host SSH keys will not be generated on first host start on Ubuntu
        chroot root, "dpkg-reconfigure openssh-server"
      end

      def copy_keys
        # TODO: put keys to a more failsafe location like somewhere in /inst

        begin
          mkdir_p "#{root}/etc/tinc/vpn/"
          @host.exec! "cp -ra /etc/tinc/vpn/rsa_key.priv #{root}/etc/tinc/vpn/rsa_key.priv", "Failed to copy old tinc key"
        rescue
          print " (old tinc key not found, create new)"
          make_keys
        end

        begin
          @host.exec! "cp -ra /etc/ssh/ssh_host_*key* #{root}/etc/ssh/", "Failed to copy old ssh keys"
        rescue
          print " (old ssh keys not found)"
        end

        # Lets zfs-import-cache import the pools on the first boot already
        @host.exec "mkdir -p #{root}/etc/zfs && cp -a /etc/zfs/zpool.cache #{root}/etc/zfs/zpool.cache"
      end

      def sync_inst_images
        if CloudModel.config.skip_sync_images
          raise 'skipped'
        end

        @host.sync_inst_images
      end

      def deploy options={}
        return false unless @host.deploy_state == :pending or options[:force]

        with_live_log_capture @host, options do
          @host.update_attributes deploy_state: :running, deploy_last_issue: nil

          build_start_at = Time.now

          steps = [
            ['Allow to access with SSH key', :set_authorized_keys],
            ['Detect architecture', :detect_arch],
            ['Prepare disk for new system', :init_system_disk],
            ['Prepare volume for new system', :make_deploy_root, on_skip: :use_last_deploy_root],
            ['Populate volume with new system image', :populate_deploy_root],
            ['Make crypto keys', :make_keys],
            ['Config new system', :config_deploy_root],
            ['Render guest_zpool.service', :render_guest_zpool_service],
            # TODO: apply existing guests and restore backups
            ['Update TINC config', :update_tinc],
            ['Write boot config and reboot', :boot_deploy_root],
          ]

          run_steps :deploy, steps, options

          @host.update_attributes deploy_state: :finished, last_deploy_finished_at: Time.now

          puts "Finished deploy host in #{distance_of_time_in_words_to_now build_start_at}"
        end
      end

      def redeploy options={}
        return false unless @host.deploy_state == :pending or options[:force]

        with_live_log_capture @host, options do
          @host.update_attributes deploy_state: :running, deploy_last_issue: nil

          build_start_at = Time.now

          steps = [
            ['Detect architecture', :detect_arch],
            ['Upsync system images', :sync_inst_images],
            ['Prepare volume for new system', :make_deploy_root, on_skip: :use_last_deploy_root],
            ['Populate volume with new system image', :populate_deploy_root],
            ['Config new system', :config_deploy_root],
            # The new root has neither the pool service nor a zpool.cache:
            # without them the pools (and with them every guest) would not be
            # imported on boot (zfs-import-scan is disabled by default).
            ['Render guest_zpool.service', :render_guest_zpool_service],
            ['Copy crypto keys from old system', :copy_keys],
            ['Write boot config and reboot', :boot_deploy_root],
          ]

          run_steps :deploy, steps, options

          @host.update_attributes deploy_state: :finished, last_deploy_finished_at: Time.now

          puts "Finished redeploy host in #{distance_of_time_in_words_to_now build_start_at}"
        end
      end

    end
  end
end