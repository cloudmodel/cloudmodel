module CloudModel
  module Workers
    # Worker that builds {CloudModel::HostTemplate} images.
    #
    # Bootstraps a full host OS (Ubuntu/Debian), installs the Linux kernel,
    # RAID/ZFS tools, LXD or Incus, tinc VPN, Exim mailer, check_mk monitoring agent,
    # and grub, then tarballs the result for use when provisioning bare-metal
    # or virtual hosts.
    class HostTemplateWorker < TemplateWorker
      include CloudModel::Workers::Mixins::UnattendedUpgrades
      include CloudModel::Workers::Mixins::CheckMkAgentPlugins

      def build_path
        if @options[:build_path]
           @options[:build_path]
         else
           "/cloud/build/host/#{@template.id}/"
         end
      end

      def error_log_object
        @template
      end

      def install_host_unattended_upgrades
        install_unattended_upgrades build_path, role: :host
      end

      def install_utils
        comment_sub_step 'Install console-setup'
        chroot! build_path, "apt-get install console-setup -y", "Failed to install console-setup"
        comment_sub_step 'Install mdadm'
        chroot! build_path, "apt-get install mdadm -y", "Failed to install mdadm"
        # mdmonitor exits 1 without MAILADDR/PROGRAM in mdadm.conf; RAID health
        # is covered by monitoring's check_md, so mask the redundant unit.
        chroot! build_path, "ln -sf /dev/null /etc/systemd/system/mdmonitor.service", "Failed to mask mdmonitor"
        # comment_sub_step 'Install btrfs'
        # chroot! build_path, "apt-get install sudo btrfs-tools -y", "Failed to install btrfs"
        comment_sub_step 'Install zfs'
        #chroot! build_path, "apt-get install zfs-dkms -y", "Failed to install zfs"
        chroot! build_path, "apt-get install zfs-initramfs -y", "Failed to install zfs"

        # Admins' ssh clients send LANG/LC_* (e.g. de_DE.UTF-8); without the
        # locales generated every login and script warns about it.
        comment_sub_step 'Install locales'
        chroot! build_path, "apt-get install locales -y", "Failed to install locales"
        chroot! build_path, "sed -i -E 's/^# *(en_US.UTF-8|de_DE.UTF-8)/\\1/' /etc/locale.gen && locale-gen", "Failed to generate locales"

        comment_sub_step 'Install curl and nano'
        chroot! build_path, "apt-get install sudo curl nano -y", "Failed to install curl and nano"
        comment_sub_step 'Install debootstrap'
        chroot! build_path, "apt-get install sudo debootstrap -y", "Failed to install debootstrap"
      end

      def install_network
        comment_sub_step 'Install netbase'
        chroot! build_path, "apt-get install netbase iproute2 iptables -y", "Failed to install network base"
        comment_sub_step 'Install bridge-utils'
        chroot! build_path, "apt-get install bridge-utils -y", "Failed to install bridge-utils"

        mkdir_p "#{build_path}/etc/systemd/system/basic.target.wants"

        comment_sub_step 'Setup NTP service'
        # ntpsec directly: "ntp" is only a transitional package to it on
        # Debian 12 and gone on Debian 13.
        chroot! build_path, "apt-get install ntpsec -y", "Failed to install ntpsec"
        chroot! build_path, "ln -s /lib/systemd/system/ntpsec.service /etc/systemd/system/basic.target.wants/ntpsec.service", "Failed to add ntp to autostart"

        comment_sub_step 'Setup Firewall service'
        render_to_remote "/cloud_model/host/etc/systemd/system/firewall.service", "#{build_path}/etc/systemd/system/firewall.service"
        chroot! build_path, "ln -s /etc/systemd/system/firewall.service /etc/systemd/system/basic.target.wants/firewall.service", "Failed to add firewall to autostart"
      end

      def install_tinc
        chroot! build_path, "apt-get install tinc -y", "Failed to install tinc"
        #mkdir_p "#{build_path}/etc/systemd/system/basic.target.wants"
        mkdir_p "#{build_path}/etc/systemd/system/tinc.service.wants"
        chroot! build_path, "ln -s /lib/systemd/system/tinc@.service /etc/systemd/system/tinc.service.wants/tinc@vpn.service", "Failed to add tinc to autostart"
        #chroot! build_path, "echo vpn >> /etc/tinc/nets.boot", "Failed to add vpn to boot networks of tinc"
      end

      def virtualizer
        @template.virtualizer.presence || 'lxd'
      end

      def install_virtualizer
        virtualizer == 'incus' ? install_incus : install_lxd
      end

      # Incus from Debian 13 on. Containers stay
      # unprivileged: root gets the same subordinate id range Incus falls
      # back to without one (1000000, 10^9 ids), written down so that
      # installing uidmap later cannot leave Incus without a range.
      def install_incus
        chroot! build_path, "apt-get install incus lxcfs -y", "Failed to install Incus"
        %w(subuid subgid).each do |file|
          chroot! build_path, "grep -q '^root:' /etc/#{file} 2>/dev/null || echo 'root:1000000:1000000000' >> /etc/#{file}", "Failed to set root #{file} range"
        end

        render_to_remote "/cloud_model/host/etc/systemd/system/lxcfs.service", "#{build_path}/etc/systemd/system/lxcfs.service"
      end

      def install_lxd
        chroot! build_path, "apt-get install lxd -y", "Failed to install LXD"

        mkdir_p "/etc/systemd/system/multi-user.target.wants"
        mkdir_p "/etc/systemd/system/sockets.target.wants"
        #chroot! build_path, "ln -s /lib/systemd/system/lxd-containers.service /etc/systemd/system/multi-user.target.wants/lxd-containers.service", "Failed to add lxd containers to autostart"
        #chroot! build_path, "ln -s /lib/systemd/system/lxd-agent.service /etc/systemd/system/multi-user.target.wants/lxd-agent.service", "Failed to add lxd agent to autostart"
        #chroot! build_path, "ln -s /lib/systemd/system/lxd.socket /etc/systemd/system/sockets.target.wants/lxd.socket", "Failed to add lxd socket to autostart"

        render_to_remote "/cloud_model/host/etc/systemd/system/lxcfs.service", "#{build_path}/etc/systemd/system/lxcfs.service"

        #comment_sub_step 'Create guests directory'
        #mkdir_p "#{build_path}/cloud/guests"
      end

      def install_exim
        chroot! build_path, "apt-get install exim4 -y", "Failed to install Exim"

        mkdir_p "#{build_path}/etc/systemd/system/basic.target.wants"
        chroot! build_path, "ln -s /lib/systemd/system/exim4.service /etc/systemd/system/basic.target.wants/exim4.service", "Failed to add exim to autostart"
      end

      def install_check_mk_agent
        chroot! build_path, "apt-get install lm-sensors smartmontools -y", "Failed to install CheckMKAgent dependencies"

        # The agent script comes with the plugin set (deploy_check_mk_agent).
        deploy_check_mk_plugins build_path

        render_to_remote "/cloud_model/guest/etc/systemd/system/check_mk@.service", "#{build_path}/etc/systemd/system/check_mk@.service"
        render_to_remote "/cloud_model/guest/etc/systemd/system/check_mk.socket", "#{build_path}/etc/systemd/system/check_mk.socket"
        mkdir_p "#{build_path}/etc/systemd/system/sockets.target.wants"
        chroot! build_path, "ln -s /etc/systemd/system/check_mk.socket /etc/systemd/system/sockets.target.wants/check_mk.socket", "Failed to add check_mk to autostart"

        # (cgroup_load_writer itself is rendered by deploy_check_mk_plugins)
        render_to_remote "/cloud_model/guest/etc/systemd/system/cgroup_load_writer.service", "#{build_path}/etc/systemd/system/cgroup_load_writer.service"
        render_to_remote "/cloud_model/guest/etc/systemd/system/cgroup_load_writer.timer", "#{build_path}/etc/systemd/system/cgroup_load_writer.timer"
        chroot! build_path, "ln -s /etc/systemd/system/cgroup_load_writer.timer /etc/systemd/system/timers.target.wants/cgroup_load_writer.timer", "Failed to enable cgroup_load_writer service"
      end

      def install_kernel
        chroot! build_path, "apt-get install --install-recommends linux-image-#{ubuntu_arch} -y", "Failed to install linux kernel"
        # zfs-dkms builds the module against the headers of the installed
        # kernel; Debian 13 no longer pulls them in, and without them DKMS
        # only registers the module and the host boots without ZFS.
        if os_version =~ /\Adebian-/
          chroot! build_path, "apt-get install linux-headers-#{ubuntu_arch} -y", "Failed to install linux headers"
        end
      end

      def install_grub
        chroot! build_path, "apt-get install grub2 -y", "Failed to install Grub"
        render_to_remote "/cloud_model/host/etc/default/grub", "#{build_path}/etc/default/grub"
      end

      def pack_template
        @template.update_attribute :build_state, :packaging

        host.exec "rm #{build_path}/etc/udev/rules.d/70-persistent-cd.rules #{build_path}/etc/udev/rules.d/70-persistent-net.rules #{build_path}/etc/mdadm/mdadm.conf"
        chroot! build_path, "mv /boot /kernel", "Failed to move boot to kernel"
        tar_template build_path, @template
        chroot! build_path, "mv /kernel /boot", "Failed to move kernal back to boot"
      end

      def build_template template, options={}
        return false unless template.build_state == :pending or options[:force]

        @template = template

        template.update_attributes build_state: :running, os_version: os_version
        mkdir_p build_path
        mkdir_p download_path

        steps = [
          ["De-Bootstrap system", :fetch_os],
          ["Update base system", :update_base],
          ["Install kernel", :install_kernel],
          ["Install basic utils", :install_utils],
          ["Install network utils", :install_network],
          ["Install SSH server", :install_ssh],
          ["Install tinc VPN server", :install_tinc],
          ["Install #{virtualizer == 'incus' ? 'Incus' : 'LXD'} virtualizer", :install_virtualizer],
          ["Install mailer (exim) for mail out", :install_exim],
          ["Install check_mk agent for monitoring", :install_check_mk_agent],
          ["Enable unattended security upgrades", :install_host_unattended_upgrades],
          ["Install bootloader grub", :install_grub],
          ["Pack template tarball", :pack_template],
          ["Download template tarball", :download_new_template],
          ["Finalize", :finalize_template]
        ]


        if options[:prepend_output]
          puts options[:prepend_output]
        end

        begin
          run_steps :build, steps, options
        rescue Exception => e
          CloudModel.log_exception e
          template.update_attributes build_state: :failed, build_last_issue: "#{e}"
          #cleanup_chroot build_path
          raise "Failed to build host image!"
        end

        template.update_attributes build_state: :finished, build_last_issue: ""

        return template
      end
    end
  end
end