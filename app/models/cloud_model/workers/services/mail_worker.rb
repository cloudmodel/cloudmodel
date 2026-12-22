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
        RSPAMD_SETTINGS = %w[worker-proxy.inc actions.conf greylist.conf milter_headers.conf redis.conf dkim_signing.conf antivirus.conf ratelimit.conf options.inc force_actions.conf groups.conf].freeze

        def write_config
          comment_sub_step "Config mail server #{@model.effective_hostname} (#{@model.domains.size} domains, #{@model.mailboxes.size} mailboxes)"

          locals = { guest: @guest, model: @model }

          # a template built before ManageSieve was part of the component has none
          if @model.user_rules
            chroot! @guest.deploy_path, "dpkg -s dovecot-managesieved >/dev/null 2>&1 || (export DEBIAN_FRONTEND=noninteractive; apt-get update && apt-get install -y dovecot-managesieved)", "Failed to install ManageSieve"
          end

          # the index of words is a package of its own, which the template does not carry
          if @model.full_text_search
            chroot! @guest.deploy_path, "dpkg -s dovecot-flatcurve >/dev/null 2>&1 || (export DEBIAN_FRONTEND=noninteractive; apt-get update && apt-get install -y dovecot-flatcurve)", "Failed to install the search index"
          end

          render_to_guest "/cloud_model/guest/etc/dovecot/dovecot.conf", "/etc/dovecot/dovecot.conf", 0644, locals
          write_due if @model.deferred_mail
          write_retention if @model.folder_retention
          write_notice if @model.notice?
          # the password hashes: for root and Dovecot's auth process only
          render_to_guest "/cloud_model/guest/etc/dovecot/users", "/etc/dovecot/users", 0640, locals
          chroot! @guest.deploy_path, "chown root:dovecot /etc/dovecot/users && chmod 640 /etc/dovecot/users", "Failed to protect the Dovecot user file"

          render_to_guest "/cloud_model/guest/etc/postfix/main.cf", "/etc/postfix/main.cf", 0644, locals
          render_to_guest "/cloud_model/guest/etc/postfix/master.cf", "/etc/postfix/master.cf", 0644, locals
          TABLES.each do |table|
            render_to_guest "/cloud_model/guest/etc/postfix/#{table}", "/etc/postfix/#{table}", 0644, locals
          end
          # local mail (cron, bounces to root) needs the alias table; the package makes none when installed unconfigured
          chroot! @guest.deploy_path, "cd /etc/postfix && postmap #{TABLES.join(' ')} && (test -e /etc/aliases || echo 'postmaster: root' > /etc/aliases) && #{local_alias_commands} && newaliases", "Failed to compile the Postfix tables"
          write_probe
          write_reports if @model.delivery_reports
          # makes the queue directories: Dovecot puts its sockets for Postfix
          # into one of them and starts before Postfix has run once
          chroot! @guest.deploy_path, "postfix check", "Postfix does not accept its configuration"

          write_directory_sync if @model.directory?

          write_certificate
          upload_to_guest @model.oauth2_ca.to_s, CloudModel::Services::Mail::OAUTH2_CA_PATH, "0644" if @model.oauth2? && @model.oauth2_ca.present?
          write_filter_config if @model.spam_filter
          write_network
          # what the web server of the guest answers for the mail service
          # (the web server of another guest writes the same file itself)
          render_to_guest "/cloud_model/guest/etc/nginx/server.d/mail.conf", CloudModel::Services::Mail::WEB_CONFIG, 0644, locals if @model.web_answers_here?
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
          volumes << "d #{CloudModel::Services::Mail::SIGNATURE_DIR} 0755 clamav clamav -\n" if @model.spam_filter && @model.virus_scan
          volumes << "d #{CloudModel::Services::MailMonitoring::PROBE_DIR} 0755 nobody nogroup -\n"
          volumes << "d #{CloudModel::Services::Mail::REPORTS_DIR} 0755 nobody nogroup -\n" if @model.delivery_reports
          upload_to_guest volumes, "/etc/tmpfiles.d/mail.conf", "0644"
        end

        def auto_start
          comment_sub_step "Add mail server (#{units.join(', ')}) to runlevel default"
          units.each do |unit|
            @host.exec "ln -sf /lib/systemd/system/#{unit}.service #{@guest.deploy_path.shellescape}/etc/systemd/system/multi-user.target.wants/"
          end
          chroot! @guest.deploy_path, "mkdir -p /etc/systemd/system/timers.target.wants && " \
            "ln -sf /etc/systemd/system/mail-probe.timer /etc/systemd/system/timers.target.wants/", "Failed to enable the timer of the delivery probe"
          if @model.deferred_mail
            chroot! @guest.deploy_path, "mkdir -p /etc/systemd/system/timers.target.wants && " \
              "ln -sf /etc/systemd/system/mail-due.timer /etc/systemd/system/timers.target.wants/", "Failed to enable the timer for mail that is due"
          end
          if @model.folder_retention
            chroot! @guest.deploy_path, "mkdir -p /etc/systemd/system/timers.target.wants && " \
              "ln -sf /etc/systemd/system/mail-retention.timer /etc/systemd/system/timers.target.wants/", "Failed to enable the timer that clears folders of old mail"
          end
          if @model.directory?
            chroot! @guest.deploy_path, "mkdir -p /etc/systemd/system/timers.target.wants /etc/systemd/system/multi-user.target.wants && " \
              "ln -sf /etc/systemd/system/mail-directory-sync.timer /etc/systemd/system/timers.target.wants/ && " \
              "ln -sf /etc/systemd/system/mail-directory-sync.service /etc/systemd/system/multi-user.target.wants/", "Failed to enable the directory sync"
          end
        end

        # @return [Array<String>] the systemd units of the service
        def units
          @model.units
        end

        private

        # The mail the guest sends to itself for the monitoring: the program,
        # its timer, and the directory the arrival is noted in. Postfix runs
        # what an alias pipes to as nobody.
        def write_probe
          monitoring = CloudModel::Services::MailMonitoring
          locals = { guest: @guest, model: @model }
          render_to_guest "/cloud_model/guest/usr/local/sbin/mail-probe", monitoring::PROBE_SCRIPT, 0755, locals
          render_to_guest "/cloud_model/guest/etc/systemd/system/mail-probe.service", "/etc/systemd/system/mail-probe.service", 0644, locals
          render_to_guest "/cloud_model/guest/etc/systemd/system/mail-probe.timer", "/etc/systemd/system/mail-probe.timer", 0644, locals
          chroot! @guest.deploy_path, "mkdir -p #{monitoring::PROBE_DIR} && chown nobody:nogroup #{monitoring::PROBE_DIR}", "Failed to make the directory of the delivery probe"
        end

        # The resolver of the guest and the daemon that looks up the TLS
        # policies of other domains: packages the template does not carry.
        # The resolver configuration is written after everything is
        # installed, since the resolver does not run during the deploy.
        def write_network
          mail = CloudModel::Services::Mail
          packages = []
          packages << 'unbound' if @model.local_resolver
          packages << 'postfix-mta-sts-resolver' if @model.verify_tls?
          return if packages.empty?

          chroot! @guest.deploy_path, "dpkg -s #{packages.join(' ')} >/dev/null 2>&1 || (export DEBIAN_FRONTEND=noninteractive; apt-get update && apt-get install -y #{packages.join(' ')})", "Failed to install #{packages.join(' and ')}"
          return unless @model.local_resolver

          render_to_guest "/cloud_model/guest/etc/unbound/unbound.conf.d/mail.conf", mail::RESOLVER_CONFIG, 0644, guest: @guest, model: @model
          # may be a link into a directory that is not there in the guest
          chroot! @guest.deploy_path, "rm -f /etc/resolv.conf", "Failed to take out the old resolver configuration"
          upload_to_guest @model.resolv_conf, "/etc/resolv.conf", "0644"
        end

        # Reports of other servers about the mail of the domains: the
        # script their addresses are piped to (as nobody), its settings and
        # the directory it keeps its sums in.
        def write_reports
          mail = CloudModel::Services::Mail
          locals = { guest: @guest, model: @model }
          chroot! @guest.deploy_path, "command -v python3 >/dev/null || (export DEBIAN_FRONTEND=noninteractive; apt-get install -y python3)", "Failed to install python3 for the delivery reports"
          upload_to_guest JSON.pretty_generate(@model.reports_config) + "\n", mail::REPORTS_CONFIG, "0644"
          render_to_guest "/cloud_model/guest/usr/local/sbin/mail-reports", mail::REPORTS_SCRIPT, 0755, locals
          chroot! @guest.deploy_path, "mkdir -p #{mail::REPORTS_DIR} && chown nobody:nogroup #{mail::REPORTS_DIR}", "Failed to make the directory of the delivery reports"
        end

        # @return [Hash{String => String}] local names and the programs
        #   their mail is piped to
        def local_aliases
          monitoring = CloudModel::Services::MailMonitoring
          mail = CloudModel::Services::Mail
          aliases = { monitoring::PROBE_ADDRESS.split('@').first => "#{monitoring::PROBE_SCRIPT} received" }
          aliases[mail::REPORTS_ALIAS] = "#{mail::REPORTS_SCRIPT} receive" if @model.delivery_reports
          aliases
        end

        # @return [String] puts the local names into the alias table, once each
        def local_alias_commands
          local_aliases.map do |name, program|
            line = %(#{name}: "|#{program}")
            "(grep -q '^#{name}:' /etc/aliases || echo #{line.shellescape} >> /etc/aliases)"
          end.join(' && ')
        end

        # Mailboxes, addresses and aliases from a directory: the fixed lists
        # as just rendered are kept as the base, the script adds what the
        # directory says on top of them, at start (from the last good copy
        # when the directory is not up yet) and by its timer.
        def write_directory_sync
          mail = CloudModel::Services::Mail
          comment_sub_step "Config directory sync from #{@model.directory_url}"
          locals = { guest: @guest, model: @model }
          chroot! @guest.deploy_path, "command -v python3 >/dev/null || (export DEBIAN_FRONTEND=noninteractive; apt-get install -y python3)", "Failed to install python3 for the directory sync"
          render_to_guest "/cloud_model/guest/etc/dovecot/users", "#{mail::DIRECTORY_BASE_DIR}/users", 0600, locals
          TABLES.each do |table|
            render_to_guest "/cloud_model/guest/etc/postfix/#{table}", "#{mail::DIRECTORY_BASE_DIR}/#{table}", 0600, locals
          end
          upload_to_guest JSON.pretty_generate(@model.directory_config) + "\n", mail::DIRECTORY_CONFIG, "0600"
          upload_to_guest "#{@model.directory_token}\n", mail::DIRECTORY_TOKEN_FILE, "0600"
          # Dovecot asks these files at every password login: they are there from the start, empty until the sync fills them
          mail.app_password_files.each { |file| upload_to_guest "", file, "0640" }
          chroot! @guest.deploy_path, "chgrp dovecot #{mail.app_password_files.join(' ')}", "Failed to hand the app password files to Dovecot"
          chroot! @guest.deploy_path, "chmod 700 #{mail::DIRECTORY_DIR} #{mail::DIRECTORY_BASE_DIR}", "Failed to protect the directory settings"
          render_to_guest "/cloud_model/guest/usr/local/sbin/mail-directory-sync", mail::DIRECTORY_SCRIPT, 0755, locals
          render_to_guest "/cloud_model/guest/etc/systemd/system/mail-directory-sync.service", "/etc/systemd/system/mail-directory-sync.service", 0644, locals
          render_to_guest "/cloud_model/guest/etc/systemd/system/mail-directory-sync.timer", "/etc/systemd/system/mail-directory-sync.timer", 0644, locals
        end

        # Dovecot says that mail came: the script it runs after a delivery,
        # and the token, which the user that delivers has to read.
        def write_notice
          mail = CloudModel::Services::Mail
          comment_sub_step "Config the notice that mail came to #{@model.notice_url}"
          render_to_guest "/cloud_model/guest/etc/dovecot/mail-notice.lua", mail::NOTICE_SCRIPT, 0644, guest: @guest, model: @model
          upload_to_guest "#{@model.notice_token}\n", mail::NOTICE_TOKEN_FILE, "0640"
          chroot! @guest.deploy_path, "chown root:#{mail::VMAIL_USER} #{mail::NOTICE_TOKEN_FILE} && chmod 640 #{mail::NOTICE_TOKEN_FILE}", "Failed to protect the token of the mail notice"
        end

        # Mail that is put aside until a time is brought back by a script
        # with a timer of its own.
        def write_due
          mail = CloudModel::Services::Mail
          comment_sub_step "Config the return of mail that is due"
          locals = { guest: @guest, model: @model }
          chroot! @guest.deploy_path, "command -v python3 >/dev/null || (export DEBIAN_FRONTEND=noninteractive; apt-get install -y python3)", "Failed to install python3 for mail that is due"
          upload_to_guest JSON.pretty_generate(@model.due_config) + "\n", mail::DUE_CONFIG, "0644"
          render_to_guest "/cloud_model/guest/usr/local/sbin/mail-due", mail::DUE_SCRIPT, 0755, locals
          render_to_guest "/cloud_model/guest/etc/systemd/system/mail-due.service", "/etc/systemd/system/mail-due.service", 0644, locals
          render_to_guest "/cloud_model/guest/etc/systemd/system/mail-due.timer", "/etc/systemd/system/mail-due.timer", 0644, locals
        end

        def write_retention
          mail = CloudModel::Services::Mail
          comment_sub_step "Config the clearing of folders of old mail"
          locals = { guest: @guest, model: @model }
          chroot! @guest.deploy_path, "command -v python3 >/dev/null || (export DEBIAN_FRONTEND=noninteractive; apt-get install -y python3)", "Failed to install python3 for the clearing of folders"
          upload_to_guest JSON.pretty_generate(@model.retention_config) + "\n", mail::RETENTION_CONFIG, "0644"
          render_to_guest "/cloud_model/guest/usr/local/sbin/mail-retention", mail::RETENTION_SCRIPT, 0755, locals
          render_to_guest "/cloud_model/guest/etc/systemd/system/mail-retention.service", "/etc/systemd/system/mail-retention.service", 0644, locals
          render_to_guest "/cloud_model/guest/etc/systemd/system/mail-retention.timer", "/etc/systemd/system/mail-retention.timer", 0644, locals
        end

        def write_filter_config
          if @model.generate_dkim_keys
            # the published records must fit the keys for good: no deploy without storing them
            @model.save or raise "Could not store the generated DKIM keys: #{@model.errors.full_messages.join(', ')}"
          end

          locals = { guest: @guest, model: @model }
          RSPAMD_SETTINGS.each do |file|
            render_to_guest "/cloud_model/guest/etc/rspamd/local.d/#{file}", "/etc/rspamd/local.d/#{file}", 0644, locals
          end

          render_to_guest "/cloud_model/guest/etc/rspamd/rspamd.local.lua", CloudModel::Services::Mail::FILTER_RULES, 0644, locals

          if @model.virus_scan
            # The updater daemon keeps the signatures fresh. The distribution
            # enables a daily one-shot update beside it, which fails as long as
            # the daemon holds the log: mask it, unit and timer.
            chroot! @guest.deploy_path, "ln -sf /dev/null /etc/systemd/system/clamav-freshclam-once.service && ln -sf /dev/null /etc/systemd/system/clamav-freshclam-once.timer", "Failed to switch off the one-shot signature update"
            # A data volume over the signatures comes empty the first time,
            # and the scanner does not start without signatures: keep those
            # of the template beside it (links, no second copy) and put
            # them in before the scanner starts, where there are none.
            mail = CloudModel::Services::Mail
            chroot! @guest.deploy_path, "rm -rf #{mail::SIGNATURE_SEED_DIR} && cp -al #{mail::SIGNATURE_DIR} #{mail::SIGNATURE_SEED_DIR}", "Failed to keep the signatures of the template"
            render_to_guest "/cloud_model/guest/etc/systemd/system/clamav-seed.service", "/etc/systemd/system/clamav-seed.service", 0644, locals
            chroot! @guest.deploy_path, "ln -sf /etc/systemd/system/clamav-seed.service /etc/systemd/system/multi-user.target.wants/", "Failed to enable the seeding of the signatures"
            # the name the distribution writes the switch under, so its package scripts keep it
            macros = @model.macro_alert? ? 'true' : 'false'
            chroot! @guest.deploy_path, "sed -i -e '/^AlertOLE2Macros /d' -e '/^OLE2BlockMacros /d' /etc/clamav/clamd.conf && echo 'OLE2BlockMacros #{macros}' >> /etc/clamav/clamd.conf", "Failed to tell the scanner about macros"
            write_extra_signatures if @model.extra_signatures?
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
          write_junk_learning if @model.junk_learning?
        end

        # Signatures beyond the official ones: the updater of the
        # distribution, its settings and its state, which the unit keeps
        # as the user of the scanner. Its timer starts by the settings.
        def write_extra_signatures
          mail = CloudModel::Services::Mail
          chroot! @guest.deploy_path, "dpkg -s fangfrisch >/dev/null 2>&1 || (export DEBIAN_FRONTEND=noninteractive; apt-get update && apt-get install -y fangfrisch)", "Failed to install the updater of the extra signatures"
          render_to_guest "/cloud_model/guest/etc/fangfrisch.conf", mail::SIGNATURE_UPDATER_CONFIG, 0644, guest: @guest, model: @model
          chroot! @guest.deploy_path, "mkdir -p #{mail::SIGNATURE_UPDATER_DIR} && chown clamav:clamav #{mail::SIGNATURE_UPDATER_DIR} && chmod 770 #{mail::SIGNATURE_UPDATER_DIR} && " \
            "(test -e #{mail::SIGNATURE_UPDATER_DIR}/db.sqlite || runuser -u clamav -- fangfrisch --conf #{mail::SIGNATURE_UPDATER_CONFIG} initdb) && " \
            "mkdir -p /etc/systemd/system/timers.target.wants && ln -sf /usr/lib/systemd/system/fangfrisch.timer /etc/systemd/system/timers.target.wants/", "Failed to set up the updater of the extra signatures"
        end

        # The filter learns from what users move: two rules Dovecot runs on
        # a move into or out of the Junk folder, and the programs they hand
        # the mail to. The rules are compiled here, with the extensions only
        # rules of the administrator may use: the user that runs them cannot
        # write next to them.
        def write_junk_learning
          mail = CloudModel::Services::Mail
          locals = { guest: @guest, model: @model }
          mail::LEARN_SCRIPTS.each do |name, command|
            render_to_guest "/cloud_model/guest/etc/dovecot/sieve/#{name}.sieve", "#{mail::SIEVE_DIR}/#{name}.sieve", 0644, locals
            # never in the way of the move: what the filter answers is not the user's business
            upload_to_guest "#!/bin/sh\n/usr/bin/rspamc -t 20 #{command} >/dev/null 2>&1\nexit 0\n", "#{mail::SIEVE_BIN_DIR}/#{name}", "0755"
          end
          sievec = "sievec -P sieve_imapsieve -P sieve_extprograms -x '+vnd.dovecot.pipe +vnd.dovecot.environment'"
          chroot! @guest.deploy_path, mail::LEARN_SCRIPTS.keys.map { |name| "#{sievec} #{mail::SIEVE_DIR}/#{name}.sieve" }.join(' && '), "Failed to compile the rules the filter learns by"
        end

        # The key is readable by root only; both daemons open it before they
        # drop their privileges.
        def write_certificate
          tls_dir = CloudModel::Services::Mail::TLS_DIR
          crt = CloudModel::Services::Mail::CERT_PATH
          key = CloudModel::Services::Mail::KEY_PATH
          chroot! @guest.deploy_path, "mkdir -p #{tls_dir} && chmod 755 #{tls_dir}", "Failed to create the certificate directory"

          if @model.ssl_certbot
            write_certbot_copy
            cert = nil
          else
            cert = @model.ssl_cert
          end
          if cert
            upload_to_guest [cert.crt, cert.ca].map(&:to_s).reject(&:blank?).join("\n"), crt, "0644"
            upload_to_guest cert.key.to_s, key, "0600"
          else
            comment_sub_step "No certificate chosen: self-signed for #{@model.effective_hostname}"
            subject = "/CN=#{@model.effective_hostname}"
            chroot! @guest.deploy_path, "test -s #{key} || openssl req -x509 -newkey rsa:3072 -nodes -days 825 -subj #{subject.shellescape} -addext #{"subjectAltName=DNS:#{@model.effective_hostname}".shellescape} -keyout #{key} -out #{crt}", "Failed to make a self-signed certificate"
            chroot! @guest.deploy_path, "chmod 600 #{key} && chmod 644 #{crt}", "Failed to protect the certificate key"
          end
        end

        # With Let's Encrypt the daemons start with the self-signed
        # certificate and the guest fetches the real one from the web
        # server's certbot: at boot after nginx (which asks for it when it
        # starts), after each nightly run of the renewal (which also asks
        # again while there is none), and from certbot's own hook.
        def write_certbot_copy
          script = CloudModel::Services::Mail::CERTIFICATE_SCRIPT
          locals = { guest: @guest, model: @model }
          render_to_guest "/cloud_model/guest/usr/local/sbin/mail-certificate", script, 0755, locals
          render_to_guest "/cloud_model/guest/etc/systemd/system/mail-certificate.service", "/etc/systemd/system/mail-certificate.service", 0644, locals
          chroot! @guest.deploy_path, "mkdir -p /etc/systemd/system/certbot-renew.service.d /etc/letsencrypt/renewal-hooks/deploy /etc/systemd/system/multi-user.target.wants && " \
            "printf '[Service]\\nExecStartPost=-%s\\n' #{script} > /etc/systemd/system/certbot-renew.service.d/mail.conf && " \
            "ln -sf #{script} /etc/letsencrypt/renewal-hooks/deploy/mail-certificate && " \
            "ln -sf /etc/systemd/system/mail-certificate.service /etc/systemd/system/multi-user.target.wants/", "Failed to set up the copy of the certificate"
        end
      end
    end
  end
end
