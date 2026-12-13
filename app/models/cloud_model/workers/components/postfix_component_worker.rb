module CloudModel
  module Workers
    module Components
      # Component worker that installs Postfix into a guest template chroot.
      #
      # The package is installed without a configuration of its own
      # (debconf "No configuration"): `main.cf` and `master.cf` are written
      # by the {Services::Mail} worker at deploy.
      class PostfixComponentWorker < BaseComponentWorker
        def build build_path
          chroot! build_path, "echo 'postfix postfix/main_mailer_type select No configuration' | debconf-set-selections", "Failed to preseed postfix"
          chroot! build_path, "apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install postfix openssl ca-certificates -y", "Failed to install postfix"
        end
      end
    end
  end
end
