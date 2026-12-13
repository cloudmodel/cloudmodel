module CloudModel
  module Workers
    module Components
      # Component worker that installs fail2ban into a guest template
      # chroot, with nftables to shut addresses out and the journal reader
      # (a guest keeps its logs in the journal only).
      class Fail2banComponentWorker < BaseComponentWorker
        def build build_path
          chroot! build_path, "apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install fail2ban nftables python3-systemd -y", "Failed to install fail2ban"
        end
      end
    end
  end
end
