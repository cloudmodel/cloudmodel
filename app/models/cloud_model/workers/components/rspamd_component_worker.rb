module CloudModel
  module Workers
    module Components
      # Component worker that installs the rspamd mail filter and a Redis
      # for its statistics and greylist into a guest template chroot. The
      # Redis is the distribution's default: on localhost only.
      class RspamdComponentWorker < BaseComponentWorker
        def build build_path
          chroot! build_path, "apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install rspamd redis-server -y", "Failed to install rspamd"
        end
      end
    end
  end
end
