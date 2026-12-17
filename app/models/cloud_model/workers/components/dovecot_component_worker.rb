module CloudModel
  module Workers
    module Components
      # Component worker that installs Dovecot (IMAP, LMTP, Sieve and ManageSieve) into a guest
      # template chroot and creates the system user that owns the mailboxes,
      # so the {Services::Mail} worker only has to render the configuration.
      class DovecotComponentWorker < BaseComponentWorker
        def build build_path
          chroot! build_path, "apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install dovecot-imapd dovecot-lmtpd dovecot-sieve dovecot-managesieved -y", "Failed to install dovecot"

          user = CloudModel::Services::Mail::VMAIL_USER
          uid = CloudModel::Services::Mail::VMAIL_UID
          dir = CloudModel::Services::Mail::VMAIL_DIR
          chroot! build_path, "getent group #{user} || groupadd -g #{uid} #{user}", "Failed to create #{user} group"
          chroot! build_path, "getent passwd #{user} || useradd -u #{uid} -g #{uid} -d #{dir} -M -s /usr/sbin/nologin -c 'mailboxes' #{user}", "Failed to create #{user} user"
          chroot! build_path, "mkdir -p #{dir} && chown #{user}:#{user} #{dir} && chmod 750 #{dir}", "Failed to create the mailbox directory"
        end
      end
    end
  end
end
