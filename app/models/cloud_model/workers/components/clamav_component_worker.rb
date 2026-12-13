module CloudModel
  module Workers
    module Components
      # Component worker that installs the ClamAV daemon and its signature
      # updater into a guest template chroot, and fetches the signatures:
      # the distribution's units start the daemon and its socket only when
      # signatures are there, so a guest without them would come up without
      # a scanner. The running guest keeps them fresh with freshclam.
      class ClamavComponentWorker < BaseComponentWorker
        def build build_path
          chroot! build_path, "apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install clamav-daemon clamav-freshclam -y", "Failed to install clamav"
          chroot! build_path, "freshclam --quiet", "Failed to fetch the ClamAV signatures"
        end
      end
    end
  end
end
