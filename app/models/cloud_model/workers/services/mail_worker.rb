module CloudModel
  module Workers
    module Services
      # Worker that configures the mail server (Postfix and Dovecot) inside
      # a guest container.
      #
      # Renders Dovecot's configuration and user file and Postfix's
      # `main.cf`, `master.cf` and lookup tables, compiles the tables, puts
      # the certificate in place (the service's, else a self-signed one made
      # in the guest) and hands the mailbox directory to its user — also
      # when it is a freshly attached data volume (tmpfiles.d sets the owner
      # on every boot). With the filter on it
      # also renders rspamd's settings, makes and stores the DKIM keys of
      # domains that have none, and writes them where rspamd reads them.
      class MailWorker < CloudModel::Workers::Services::BaseWorker
        # Postfix lookup tables, compiled with postmap after rendering.
        TABLES = %w[vmailbox virtual sender_login].freeze
        # rspamd settings below /etc/rspamd/local.d.
        RSPAMD_SETTINGS = %w[worker-proxy.inc actions.conf greylist.conf milter_headers.conf redis.conf dkim_signing.conf antivirus.conf].freeze

        def write_config
          comment_sub_step "Config mail server #{@model.effective_hostname} (#{@model.domains.size} domains, #{@model.mailboxes.size} mailboxes)"

          locals = { guest: @guest, model: @model }

          render_to_guest "/cloud_model/guest/etc/dovecot/dovecot.conf", "/etc/dovecot/dovecot.conf", 0644, locals
          # the password hashes: for root and Dovecot's auth process only
          render_to_guest "/cloud_model/guest/etc/dovecot/users", "/etc/dovecot/users", 0640, locals
          chroot! @guest.deploy_path, "chown root:dovecot /etc/dovecot/users && chmod 640 /etc/dovecot/users", "Failed to protect the Dovecot user file"

          render_to_guest "/cloud_model/guest/etc/postfix/main.cf", "/etc/postfix/main.cf", 0644, locals
          render_to_guest "/cloud_model/guest/etc/postfix/master.cf", "/etc/postfix/master.cf", 0644, locals
          TABLES.each do |table|
            render_to_guest "/cloud_model/guest/etc/postfix/#{table}", "/etc/postfix/#{table}", 0644, locals
          end
          # local mail (cron, bounces to root) needs the alias table; the package makes none when installed unconfigured
          chroot! @guest.deploy_path, "cd /etc/postfix && postmap #{TABLES.join(' ')} && (test -e /etc/aliases || echo 'postmaster: root' > /etc/aliases) && newaliases", "Failed to compile the Postfix tables"
          # makes the queue directories: Dovecot puts its sockets for Postfix
          # into one of them and starts before Postfix has run once
          chroot! @guest.deploy_path, "postfix check", "Postfix does not accept its configuration"

          write_certificate
          upload_to_guest @model.oauth2_ca.to_s, CloudModel::Services::Mail::OAUTH2_CA_PATH, "0644" if @model.oauth2? && @model.oauth2_ca.present?
          write_filter_config if @model.spam_filter
          if @model.login_ban
            render_to_guest "/cloud_model/guest/etc/fail2ban/filter.d/dovecot-login.conf", "/etc/fail2ban/filter.d/dovecot-login.conf", 0644, locals
            render_to_guest "/cloud_model/guest/etc/fail2ban/jail.d/mail.local", "/etc/fail2ban/jail.d/mail.local", 0644, locals
          end

          dir = CloudModel::Services::Mail::VMAIL_DIR
          user = CloudModel::Services::Mail::VMAIL_USER
          chroot! @guest.deploy_path, "mkdir -p #{dir} && chown #{user}:#{user} #{dir} && chmod 750 #{dir}", "Failed to hand the mailbox directory to #{user}"
          # data volumes are mounted over the directories when the guest
          # starts and come with their own owner: set it on every boot
          volumes = "d #{dir} 0750 #{user} #{user} -\n"
          volumes << "d #{CloudModel::Services::Mail::FILTER_DATA_DIR} 0750 redis redis -\n" if @model.spam_filter
          upload_to_guest volumes, "/etc/tmpfiles.d/mail.conf", "0644"
        end

        def auto_start
          comment_sub_step "Add mail server (#{units.join(', ')}) to runlevel default"
          units.each do |unit|
            @host.exec "ln -sf /lib/systemd/system/#{unit}.service #{@guest.deploy_path.shellescape}/etc/systemd/system/multi-user.target.wants/"
          end
        end

        # The systemd units of the service. ClamAV starts with the signatures
        # its component put into the template.
        # @return [Array<String>]
        def units
          list = %w[dovecot postfix]
          list += %w[redis-server rspamd] if @model.spam_filter
          list += %w[clamav-freshclam clamav-daemon] if @model.spam_filter && @model.virus_scan
          list << 'fail2ban' if @model.login_ban
          list
        end

        private

        def write_filter_config
          if @model.generate_dkim_keys
            # the published records must fit the keys for good: no deploy without storing them
            @model.save or raise "Could not store the generated DKIM keys: #{@model.errors.full_messages.join(', ')}"
          end

          locals = { guest: @guest, model: @model }
          RSPAMD_SETTINGS.each do |file|
            render_to_guest "/cloud_model/guest/etc/rspamd/local.d/#{file}", "/etc/rspamd/local.d/#{file}", 0644, locals
          end

          dkim_dir = CloudModel::Services::Mail::DKIM_DIR
          chroot! @guest.deploy_path, "rm -rf #{dkim_dir} && mkdir -p #{dkim_dir}", "Failed to reset the DKIM key directory"
          @model.domains.each do |domain|
            key = @model.dkim_key(domain) or next
            upload_to_guest key, "#{dkim_dir}/#{domain}.key", "0600"
          end
          chroot! @guest.deploy_path, "chown -R _rspamd:_rspamd #{dkim_dir} && chmod 700 #{dkim_dir}", "Failed to hand the DKIM keys to rspamd"

          render_to_guest "/cloud_model/guest/etc/dovecot/sieve/spam.sieve", "/etc/dovecot/sieve/spam.sieve", 0644, locals
          chroot! @guest.deploy_path, "sievec /etc/dovecot/sieve/spam.sieve", "Failed to compile the junk rule"
        end

        # The key is readable by root only; both daemons open it before they
        # drop their privileges.
        def write_certificate
          tls_dir = CloudModel::Services::Mail::TLS_DIR
          crt = CloudModel::Services::Mail::CERT_PATH
          key = CloudModel::Services::Mail::KEY_PATH
          chroot! @guest.deploy_path, "mkdir -p #{tls_dir} && chmod 755 #{tls_dir}", "Failed to create the certificate directory"

          if (cert = @model.ssl_cert)
            upload_to_guest [cert.crt, cert.ca].map(&:to_s).reject(&:blank?).join("\n"), crt, "0644"
            upload_to_guest cert.key.to_s, key, "0600"
          else
            comment_sub_step "No certificate chosen: self-signed for #{@model.effective_hostname}"
            subject = "/CN=#{@model.effective_hostname}"
            chroot! @guest.deploy_path, "test -s #{key} || openssl req -x509 -newkey rsa:3072 -nodes -days 825 -subj #{subject.shellescape} -addext #{"subjectAltName=DNS:#{@model.effective_hostname}".shellescape} -keyout #{key} -out #{crt}", "Failed to make a self-signed certificate"
            chroot! @guest.deploy_path, "chmod 600 #{key} && chmod 644 #{crt}", "Failed to protect the certificate key"
          end
        end
      end
    end
  end
end
