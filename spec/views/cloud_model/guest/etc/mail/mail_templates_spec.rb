require 'spec_helper'

RSpec.describe 'mail guest templates', type: :view do
  let(:guest) { CloudModel::Guest.new name: 'mail06', os_version: 'debian-13' }
  let(:model) do
    CloudModel::Services::Mail.new hostname: 'mail.example.com', domains: %w[example.com example.org],
                                   mailboxes: %w[ada@example.com grace@example.org],
                                   aliases: "info@example.com ada@example.com, grace@example.org"
  end

  before do
    allow(model).to receive(:guest).and_return guest
    model.set_password 'ada@example.com', 'secret'
  end

  def render_template name
    render template: "cloud_model/guest/etc/#{name}", locals: { guest: guest, model: model }
    rendered
  end

  describe 'dovecot.conf' do
    it 'serves IMAP over TLS only and keeps the mailboxes under one user' do
      conf = render_template('dovecot/dovecot_conf')
      expect(conf).to include "dovecot_config_version = 2.4.1\n"
      expect(conf).to include "protocols = imap lmtp\n"
      expect(conf).to include "ssl = required\n"
      expect(conf).to include "ssl_server_cert_file = /etc/mail/tls/mail.crt\n"
      expect(conf).to include "mail_home = /var/vmail/%{user | domain}/%{user | username}\n"
      expect(conf).to match(/inet_listener imap \{\n    port = 0\n/)
      expect(conf).to match(/inet_listener imaps \{\n    port = 993\n/)
      expect(conf).to include "postmaster_address = postmaster@example.com\n"
    end

    it 'asks no app password file without a directory' do
      expect(render_template('dovecot/dovecot_conf')).not_to include 'app-passwords'
    end

    it 'asks the app password files of a directory before the user file' do
      model.directory_url = 'https://webmail.example.com/directory/export'
      conf = render_template('dovecot/dovecot_conf')
      (1..5).each do |slot|
        expect(conf).to include "passdb app#{slot} {\n  driver = passwd-file\n  passwd_file_path = /etc/dovecot/app-passwords.#{slot}\n}\n"
      end
      expect(conf.index('passdb app5 {')).to be < conf.index("passdb passwd-file {\n  passwd_file_path = /etc/dovecot/users")
    end

    it 'shares no mailbox without a directory' do
      conf = render_template('dovecot/dovecot_conf')
      expect(conf).not_to include 'namespace shared'
      expect(conf).not_to include 'acl'
    end

    it 'shows the mailboxes a directory shares beside the own one, by rights no client can set' do
      model.directory_url = 'https://webmail.example.com/directory/export'
      conf = render_template('dovecot/dovecot_conf')
      expect(conf).to include "mail_plugins {\n  acl = yes\n}\nacl_driver = vfile\nacl_defaults_from_inbox = yes\n"
      expect(conf).to include "acl_sharing_map {\n  dict file {\n    path = /etc/dovecot/shared-mailboxes\n  }\n}\n"
      expect(conf).to include "namespace shared {\n  type = shared\n  separator = /\n  prefix = shared/$user/\n  mail_path = %{owner_home}/Maildir\n  subscriptions = no\n  list = children\n}\n"
      expect(conf).not_to match(/^\s*imap_acl\s*=/)
    end

    it 'gives Postfix the sockets for delivery and for logins' do
      conf = render_template('dovecot/dovecot_conf')
      expect(conf).to include "unix_listener /var/spool/postfix/private/dovecot-lmtp {"
      expect(conf).to include "unix_listener /var/spool/postfix/private/auth {"
    end

    it 'checks the provider against its own CA only when one is given' do
      model.oauth2_introspection_url = 'https://auth.example.com/oauth/userinfo'
      expect(render_template('dovecot/dovecot_conf')).not_to include 'ssl_client_ca_file'
      model.oauth2_ca = 'PEM'
      expect(render_template('dovecot/dovecot_conf')).to include "  username_attribute = email\n  ssl_client_ca_file = /etc/mail/tls/oauth2-ca.crt\n}"
    end

    it 'takes no tokens unless an introspection URL is set' do
      conf = render_template('dovecot/dovecot_conf')
      expect(conf).not_to include 'oauth'
      expect(conf).to include "  plain = yes\n  login = yes\n}"
    end

    it 'asks the provider whose token a token is' do
      model.oauth2_introspection_url = 'https://auth.example.com/oauth/userinfo'
      conf = render_template('dovecot/dovecot_conf')
      expect(conf).to include "  oauthbearer = yes\n  xoauth2 = yes\n"
      expect(conf).to include "oauth2 {\n  introspection_mode = auth\n  introspection_url = https://auth.example.com/oauth/userinfo\n  username_attribute = email\n}"
    end
  end

  describe 'the size of a mailbox' do
    it 'is not counted unless the service names one' do
      expect(render_template('dovecot/dovecot_conf')).not_to match(/quota/)
      expect(render_template('postfix/main_cf')).not_to match(/quota/)
    end

    it 'is counted by Dovecot and shown to mail programs' do
      model.mailbox_quota = '10G'
      conf = render_template('dovecot/dovecot_conf')

      expect(conf).to match(/^mail_plugins \{\n  quota = yes\n\}/)
      expect(conf).to match(/^protocol imap \{\n  mail_plugins \{\n    imap_quota = yes\n  \}\n\}/)
      expect(conf).to match(/^quota "Mailbox" \{\n  driver = count\n\}/)
      expect(conf).to include "quota_storage_size = #{10 * (2**30)}\n"
      expect(conf).to match(/mailbox Trash \{\n    special_use = \\Trash\n    auto = subscribe\n    quota_storage_extra = #{2**30}\n/)
    end

    it 'has Postfix ask before it takes mail, and never refuses for an address Dovecot does not know' do
      model.mailbox_quota = '10G'
      conf = render_template('dovecot/dovecot_conf')

      expect(conf).to match(%r{^service quota-status \{\n  executable = quota-status -p postfix\n  unix_listener /var/spool/postfix/private/quota-status \{\n    mode = 0660\n    user = postfix\n    group = postfix\n})
      expect(conf).to include "quota_status_nouser = DUNNO\n", "quota_status_success = DUNNO\n", %(quota_status_overquota = "552 5.2.2 Mailbox is full"\n)
      expect(render_template('postfix/main_cf')).to include "smtpd_recipient_restrictions = reject_non_fqdn_recipient, reject_unknown_recipient_domain, check_policy_service unix:private/quota-status\n"
    end
  end

  describe 'the rules of a shared mailbox' do
    before do
      model.user_rules = true
      model.directory_url = 'https://webmail.example.com/directory/export'
      model.oauth2_introspection_url = 'https://login.example.com/oauth/introspect'
    end

    it 'are opened by a member that logs in as the mailbox, to the rules service only and never past a failed lookup' do
      conf = render_template('dovecot/dovecot_conf')

      expect(conf).to include "auth_master_user_separator = *\n"
      expect(conf).to include "passdb members {\n  driver = passwd-file\n  master = yes\n  passwd_file_path = /etc/dovecot/rule-logins/%{protocol}/%{login_user}\n" \
                              "  result_failure = return-fail\n  result_internalfail = return-fail\n}\n"
    end

    it 'need shared mailboxes, rules of users and tokens' do
      [-> { model.user_rules = false }, -> { model.directory_url = nil }, -> { model.oauth2_introspection_url = nil }].each do |without|
        model.user_rules = true
        model.directory_url = 'https://webmail.example.com/directory/export'
        model.oauth2_introspection_url = 'https://login.example.com/oauth/introspect'
        without.call
        expect(render_template('dovecot/dovecot_conf')).not_to match(/auth_master_user_separator|passdb members/)
      end
    end
  end

  describe 'senders a user allows' do
    it 'are a script of the user that runs before the junk rule' do
      model.user_rules = true
      conf = render_template('dovecot/dovecot_conf')
      expect(conf).to include "sieve_script allowed {\n  type = before\n  path = ~/sieve/allowed-senders.sieve\n  precedence = 10\n}\n"
      expect(conf).to include "sieve_script spam {\n  type = before\n  path = /etc/dovecot/sieve/spam.sieve\n  precedence = 20\n}\n"
      expect(conf.index('sieve_script allowed {')).to be < conf.index('sieve_script spam {')
    end

    it 'are not asked where users keep no rules' do
      expect(render_template('dovecot/dovecot_conf')).not_to include 'sieve_script allowed'
    end

    it 'are not asked where nothing is filed as junk' do
      model.user_rules = true
      model.spam_filter = false
      expect(render_template('dovecot/dovecot_conf')).not_to match(/sieve_script (allowed|spam)/)
    end
  end

  describe 'the notice that mail came' do
    it 'is not there unless the service names where to say it' do
      conf = render_template('dovecot/dovecot_conf')
      expect(conf).not_to match(/push_notification|mail_lua|notify/)
    end

    it 'is a script Dovecot runs after a delivery, and only there' do
      model.notice_url = 'https://webmail.example.com/push/mail'
      conf = render_template('dovecot/dovecot_conf')
      expect(conf).to include "protocol lmtp {\n  postmaster_address = postmaster@example.com\n  mail_plugins {\n    sieve = yes\n    mail_lua = yes\n    notify = yes\n    push_notification = yes\n    push_notification_lua = yes\n  }\n}\n"
      expect(conf).to include "push_notification lua {\n  driver = lua\n  lua_file = /etc/dovecot/mail-notice.lua\n}\n"
      expect(conf.scan('push_notification = yes').size).to eq 1
    end

    it 'needs neither the filter nor rules of users' do
      model.notice_url = 'https://webmail.example.com/push/mail'
      model.spam_filter = false
      conf = render_template('dovecot/dovecot_conf')
      expect(conf).to include "  mail_plugins {\n    mail_lua = yes\n    notify = yes\n    push_notification = yes\n    push_notification_lua = yes\n  }\n"
      expect(conf).not_to match(/^\s*sieve = yes/)
    end

    it 'says whose mailbox and which folder, shows the token from its file, and waits two seconds at most' do
      model.notice_url = 'https://webmail.example.com/push/mail'
      model.valid?
      script = render_template('dovecot/mail-notice_lua')
      expect(script).to include %(local url = "https://webmail.example.com/push/mail"\n)
      expect(script).to include %(local token_file = "/etc/dovecot/mail-notice.token"\n)
      expect(script).not_to include model.notice_token
      expect(script).to include %(request_timeout = "2s", request_max_attempts = 1)
      expect(script).to include %q(request:set_payload('{"mailbox":' .. quoted(ctx.address) .. ',"folder":' .. quoted(ctx.folder) .. '}'))
      expect(script).to include 'function dovecot_lua_notify_event_message_new(ctx, event)'
      expect(script).not_to match(/event\.(from|subject|snippet|to)\b/)
    end

    it 'tells nobody about junk, the trash, drafts, sent mail and mail that waits for its time' do
      model.notice_url = 'https://webmail.example.com/push/mail'
      script = render_template('dovecot/mail-notice_lua')
      %w[Junk Trash Drafts Sent Snoozed Scheduled].each { |folder| expect(script).to include %(["#{folder}"] = true) }
      expect(script).not_to include '["INBOX"]'
    end

    it 'names the address as it is, also one with a query' do
      model.notice_url = 'https://webmail.example.com/push/mail?a=1&b=2'
      expect(render_template('dovecot/mail-notice_lua')).to include %(local url = "https://webmail.example.com/push/mail?a=1&b=2"\n)
    end
  end

  describe 'mail that is put aside until a time' do
    it 'has no folder and no metadata unless the service is asked for it' do
      expect(render_template('dovecot/dovecot_conf')).not_to match(/Snoozed|Scheduled|imap_metadata|mail_attribute/)
    end

    it 'gets a folder to wait in, and the times are kept with it as metadata next to the mail' do
      model.deferred_mail = true
      conf = render_template('dovecot/dovecot_conf')
      expect(conf).to match(/^  mailbox Snoozed \{\n    auto = subscribe\n  \}/)
      expect(conf).to match(/^  mailbox Scheduled \{\n    auto = subscribe\n  \}/)
      expect(conf).to match(/^mail_attribute \{\n  dict file \{\n    path = %\{home\}\/dovecot-attributes\n  \}\n\}\nprotocol imap \{\n  imap_metadata = yes\n\}/)
    end

    it 'is looked through every minute by a script that needs Dovecot' do
      expect(render_template('systemd/system/mail-due_timer')).to include "OnUnitInactiveSec=1min\n"
      service = render_template('systemd/system/mail-due_service')
      expect(service).to include "ExecStart=/usr/local/sbin/mail-due /etc/mail/due.json\n", "Requires=dovecot.service\n"
    end
  end

  describe 'folders that keep their mail for a time' do
    it 'have their days kept as metadata, without the folders of mail that is put aside' do
      model.folder_retention = true
      conf = render_template('dovecot/dovecot_conf')
      expect(conf).to match(/^mail_attribute \{\n  dict file \{\n    path = %\{home\}\/dovecot-attributes\n  \}\n\}\nprotocol imap \{\n  imap_metadata = yes\n\}/)
      expect(conf).not_to match(/Snoozed|Scheduled/)
    end

    it 'are cleared once a day by a script that needs Dovecot, also when the guest was down at that hour' do
      expect(render_template('systemd/system/mail-retention_timer')).to include "OnCalendar=*-*-* 03:30:00\n", "Persistent=true\n"
      service = render_template('systemd/system/mail-retention_service')
      expect(service).to include "ExecStart=/usr/local/sbin/mail-retention /etc/mail/retention.json\n", "Requires=dovecot.service\n"
    end
  end

  describe 'searching mail by its text' do
    it 'is left to Dovecot reading every mail unless the service keeps an index' do
      expect(render_template('dovecot/dovecot_conf')).not_to match(/\bfts|^language/)
    end

    it 'keeps an index of words per mailbox that follows the mail as it comes in' do
      model.full_text_search = true
      conf = render_template('dovecot/dovecot_conf')

      expect(conf).to match(/^mail_plugins \{\n  fts = yes\n  fts_flatcurve = yes\n\}/)
      expect(conf).to include "fts_autoindex = yes\n", "fts_search_add_missing = yes\n", "fts_search_timeout = 30s\n"
      expect(conf).to match(/^language en \{\n  default = yes\n\}\nlanguage de \{\n\}/)
      expect(conf).to match(/^fts flatcurve \{\n  substring_search = no\n\}/)
      # without a tokenizer Dovecot 2.4 keeps no index and logs "Empty language_tokenizers" with every access
      expect(conf).to match(/^language_tokenizers = generic email-address\nlanguage_filters = normalizer-icu$/)
    end

    it 'indexes neither junk nor the trash as it comes in' do
      model.full_text_search = true
      conf = render_template('dovecot/dovecot_conf')

      %w[Trash Junk].each { |folder| expect(conf).to match(/mailbox #{folder} \{\n    special_use = \\#{folder}\n    auto = subscribe\n(?:    quota_storage_extra = \d+\n)?    fts_autoindex = no\n/) }
      expect(conf).not_to match(/mailbox Sent \{[^}]*fts_autoindex/)
    end
  end

  describe 'the signatures of the virus scan' do
    it 'are put in from the template before the scanner starts, only where there are none' do
      unit = render_template('systemd/system/clamav-seed_service')
      expect(unit).to include "Before=clamav-daemon.service clamav-freshclam.service\n"
      expect(unit).to include "ConditionPathExistsGlob=!/var/lib/clamav/*.c[vl]d\n"
      expect(unit).to include "cp -a /var/lib/clamav.seed/. /var/lib/clamav/ && chown -R clamav:clamav /var/lib/clamav'\n"
    end
  end

  describe 'the reports of other servers' do
    it 'lead the report addresses of every domain to the script, after the aliases' do
      table = render_template('postfix/virtual')
      expect(table).to include "info@example.com ada@example.com, grace@example.org\n"
      %w[dmarc-reports@example.com tls-reports@example.com dmarc-reports@example.org tls-reports@example.org].each do |address|
        expect(table).to include "#{address} mail-reports@localhost\n"
      end
    end

    it 'have no addresses when the guest counts none' do
      model.delivery_reports = false
      expect(render_template('postfix/virtual')).not_to include 'mail-reports'
    end
  end

  describe 'the certificate from Let\'s Encrypt' do
    require 'tmpdir'
    require 'open3'

    def make_certificate dir, name, days: 30
      FileUtils.mkdir_p dir
      system('openssl', 'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1', '-nodes', '-days', days.to_s,
             '-subj', "/CN=#{name}", '-addext', "subjectAltName=DNS:#{name}", '-keyout', "#{dir}/privkey.pem", '-out', "#{dir}/fullchain.pem",
             out: File::NULL, err: File::NULL) or raise 'no certificate'
    end

    # the script as rendered, with its paths led into a directory of the
    # test and a systemctl that says both daemons run and notes the reloads
    def run_script root
      allow(guest).to receive(:external_hostname).and_return 'web.example.com'
      render template: 'cloud_model/guest/usr/local/sbin/mail-certificate', locals: { guest: guest, model: model }
      script = rendered.gsub('/etc/letsencrypt', "#{root}/letsencrypt").gsub('/etc/mail/tls', "#{root}/tls")
      FileUtils.mkdir_p ["#{root}/bin", "#{root}/tls"]
      File.write "#{root}/bin/systemctl", "#!/bin/sh\n[ \"$1\" = reload ] && echo \"$2\" >> #{root}/reloads\nexit 0\n"
      File.chmod 0755, "#{root}/bin/systemctl"
      File.write "#{root}/script", script
      out, status = Open3.capture2e({ 'PATH' => "#{root}/bin:#{ENV['PATH']}" }, 'sh', "#{root}/script")
      [status.exitstatus, out]
    end

    it 'reads the certificate certbot keeps for the guest and writes where the daemons read' do
      allow(guest).to receive(:external_hostname).and_return 'web.example.com'
      render template: 'cloud_model/guest/usr/local/sbin/mail-certificate', locals: { guest: guest, model: model }
      expect(rendered).to include "LIVE=/etc/letsencrypt/live/web.example.com\n"
      expect(rendered).to include "NAME=mail.example.com\n"
      expect(rendered).to include "CRT=/etc/mail/tls/mail.crt\n"
    end

    it 'does nothing while there is no certificate' do
      Dir.mktmpdir do |root|
        expect(run_script(root)).to eq [0, '']
        expect(Dir.children("#{root}/tls")).to eq []
      end
    end

    it 'copies a certificate that names the mail server, keeps the key closed, reloads both daemons, and once only' do
      Dir.mktmpdir do |root|
        live = "#{root}/letsencrypt/live/web.example.com"
        make_certificate live, 'mail.example.com'
        File.write "#{root}/tls-old", 'x'
        expect(run_script(root)).to eq [0, '']
        expect(File.read("#{root}/tls/mail.crt")).to eq File.read("#{live}/fullchain.pem")
        expect(File.read("#{root}/tls/mail.key")).to eq File.read("#{live}/privkey.pem")
        expect(File.stat("#{root}/tls/mail.key").mode & 0777).to eq 0600
        expect(File.stat("#{root}/tls/mail.crt").mode & 0777).to eq 0644
        expect(File.read("#{root}/reloads")).to eq "dovecot\npostfix\n"
        expect(run_script(root)).to eq [0, '']
        expect(File.read("#{root}/reloads")).to eq "dovecot\npostfix\n"
      end
    end

    it 'leaves what the daemons have when the certificate does not name the mail server, and says so' do
      Dir.mktmpdir do |root|
        make_certificate "#{root}/letsencrypt/live/web.example.com", 'web.example.com'
        FileUtils.mkdir_p "#{root}/tls"
        File.write "#{root}/tls/mail.crt", 'OLD'
        status, out = run_script(root)
        expect(status).to eq 1
        expect(out).to include 'does not name mail.example.com'
        expect(File.read("#{root}/tls/mail.crt")).to eq 'OLD'
        expect(File.exist?("#{root}/reloads")).to eq false
      end
    end

    it 'runs once the web server is up' do
      unit = render_template('systemd/system/mail-certificate_service')
      expect(unit).to include "After=nginx.service dovecot.service postfix.service\n"
      expect(unit).to include "ExecStart=/usr/local/sbin/mail-certificate\n"
    end
  end

  describe 'the delivery probe' do
    it 'sends a mail to a local address and notes its arrival, reading nothing' do
      render template: 'cloud_model/guest/usr/local/sbin/mail-probe', locals: { guest: guest, model: model }
      expect(rendered).to include '/usr/sbin/sendmail -i -f mail-probe@localhost mail-probe@localhost'
      expect(rendered).to match(%r{received\)\n    cat >/dev/null\n    touch "\$dir/received"})
      expect(rendered).to include "dir=/var/spool/mail-probe\n"
    end

    it 'runs by a timer every ten minutes' do
      expect(render_template('systemd/system/mail-probe_timer')).to include "OnUnitActiveSec=10min\n"
      expect(render_template('systemd/system/mail-probe_service')).to include "ExecStart=/usr/local/sbin/mail-probe send\n"
    end
  end

  describe 'the send limit' do
    it 'lets a login send to so many recipients within an hour' do
      model.send_limit = 200
      conf = render_template('rspamd/local_d/ratelimit_conf')
      expect(conf).to match(/rates \{\n  user = \{\n    bucket = \{\n      burst = 200;\n      rate = "200 \/ 1h";/)
    end

    it 'is switched off at 0' do
      model.send_limit = 0
      expect(render_template('rspamd/local_d/ratelimit_conf')).to end_with "enabled = false;\n"
    end
  end

  describe 'junk learning' do
    it 'runs a rule on a move into Junk and one on a move out of it, with programs only the administrator set up' do
      conf = render_template('dovecot/dovecot_conf')
      expect(conf).to match(/protocol imap \{\n  mail_plugins \{\n    imap_sieve = yes\n/)
      expect(conf).to match(/sieve_plugins \{\n  sieve_imapsieve = yes\n  sieve_extprograms = yes\n\}/)
      expect(conf).to match(/sieve_global_extensions \{\n  vnd.dovecot.pipe = yes\n  vnd.dovecot.environment = yes\n\}/)
      expect(conf).to include "sieve_pipe_bin_dir = /etc/dovecot/sieve/bin\n"
      expect(conf).to match(/^mailbox Junk \{\n  sieve_script learn-junk \{\n    type = before\n    cause = copy\n    path = \/etc\/dovecot\/sieve\/learn-junk.sieve\n/)
      expect(conf).to match(/^imapsieve_from Junk \{\n  sieve_script learn-ham \{\n    type = before\n    cause = copy\n    path = \/etc\/dovecot\/sieve\/learn-ham.sieve\n/)
    end

    it 'is left out when the filter is not to learn, and without the filter' do
      model.junk_learning = false
      expect(render_template('dovecot/dovecot_conf')).not_to include 'imap_sieve'
      model.junk_learning = true
      model.spam_filter = false
      expect(render_template('dovecot/dovecot_conf')).not_to include 'imap_sieve'
    end

    it 'learns junk from every move into Junk, and wanted mail from a move out of it that is not into the trash' do
      junk = render_template('dovecot/sieve/learn-junk_sieve')
      expect(junk).to include 'pipe :copy "learn-junk";'
      ham = render_template('dovecot/sieve/learn-ham_sieve')
      expect(ham).to match(/if string "\$\{mailbox\}" "Trash" \{\n  stop;\n\}\npipe :copy "learn-ham";/)
    end
  end

  describe 'users' do
    it 'lists every mailbox with its home and a password field' do
      lines = render_template('dovecot/users').lines.map(&:chomp)
      expect(lines.size).to eq 2
      expect(lines[0]).to match(%r{\Aada@example\.com:\{PBKDF2\}\$1\$\h+\$100000\$\h+:5000:5000::/var/vmail/example\.com/ada::\z})
      expect(lines[1]).to eq 'grace@example.org:{CRYPT}*:5000:5000::/var/vmail/example.org/grace::'
    end

    it 'never leaves a password field empty: an empty one fits the empty password' do
      model.password_hashes = {}
      expect(render_template('dovecot/users')).not_to match(/^[^:]+::/)
    end
  end

  describe 'main.cf' do
    it 'takes mail for the domains and hands it to Dovecot' do
      conf = render_template('postfix/main_cf')
      expect(conf).to include "myhostname = mail.example.com\n"
      expect(conf).to include "virtual_mailbox_domains = example.com, example.org\n"
      expect(conf).to include "virtual_transport = lmtp:unix:private/dovecot-lmtp\n"
      expect(conf).to include "mydestination = localhost\n"
      expect(conf).to include "alias_maps = hash:/etc/aliases\n"
      expect(conf).to include "message_size_limit = 52428800\n"
    end

    it 'is no open relay and takes no login without TLS or on port 25' do
      conf = render_template('postfix/main_cf')
      expect(conf).to include "mynetworks = 127.0.0.0/8 [::1]/128\n"
      expect(conf).to include "smtpd_relay_restrictions = permit_mynetworks, permit_sasl_authenticated, reject_unauth_destination\n"
      expect(conf).to include "smtpd_tls_auth_only = yes\n"
      expect(conf).to include "smtpd_sasl_auth_enable = no\n"
      expect(conf).to include "smtpd_sasl_type = dovecot\n"
    end

    it 'sends through a relay host only when one is set' do
      expect(render_template('postfix/main_cf')).not_to include 'relayhost'
      model.relay_host = '[smtp.example.net]:587'
      expect(render_template('postfix/main_cf')).to include "relayhost = [smtp.example.net]:587\n"
    end
  end

  describe 'the filter' do
    it 'hands every message to rspamd and lets mail through when rspamd is down' do
      conf = render_template('postfix/main_cf')
      expect(conf).to include "smtpd_milters = inet:localhost:11332
"
      expect(conf).to include "non_smtpd_milters = $smtpd_milters
"
      expect(conf).to include "milter_default_action = accept
"
      expect(render_template('rspamd/local_d/worker-proxy_inc')).to include 'bind_socket = "localhost:11332";'
    end

    it 'leaves Postfix and Dovecot without it when it is off' do
      model.spam_filter = false
      expect(render_template('postfix/main_cf')).not_to include 'milter'
      expect(render_template('dovecot/dovecot_conf')).not_to include 'sieve'
    end

    it 'lets users keep rules of their own, managed over ManageSieve and run after the junk rule' do
      expect(render_template('dovecot/dovecot_conf')).not_to match(/managesieve|sieve_script personal/)
      expect(render_template('fail2ban/jail_d/mail_local')).to include "port = imaps\n"

      model.user_rules = true
      conf = render_template('dovecot/dovecot_conf')
      expect(conf).to include "protocols = imap lmtp sieve\n"
      expect(conf).to include "service managesieve-login {\n  inet_listener sieve {\n    port = 4190\n  }\n}"
      expect(conf).to include "sieve_script personal {\n  type = personal\n  path = ~/sieve\n  active_path = ~/.dovecot.sieve\n}"
      expect(conf.index('sieve_script spam')).to be < conf.index('sieve_script personal')
      expect(render_template('fail2ban/jail_d/mail_local')).to include "filter = dovecot-login\nport = imaps,4190\n"
    end

    it 'runs the rules of users on delivery also where nothing is filtered' do
      model.spam_filter = false
      model.user_rules = true
      conf = render_template('dovecot/dovecot_conf')
      expect(conf).to match(/protocol lmtp \{[^}]*mail_plugins \{\n\s+sieve = yes/m)
      expect(conf).not_to include 'sieve_script spam'
    end

    it 'files what is marked as junk into Junk before a user\'s own rules' do
      conf = render_template('dovecot/dovecot_conf')
      expect(conf).to match(/protocol lmtp \{[^}]*mail_plugins \{\n\s+sieve = yes/m)
      expect(conf).to match(%r{sieve_script spam \{\n  type = before\n  path = /etc/dovecot/sieve/spam.sieve\n  precedence = 20\n\}})
      sieve = render_template('dovecot/sieve/spam_sieve')
      expect(sieve).to include 'if header :is "X-Spam" "Yes" {'
      expect(sieve).to include 'fileinto :create "Junk";'
    end

    it 'writes the scores, with the wait below the junk score' do
      model.spam_junk_score = 5
      model.spam_reject_score = 12.5
      conf = render_template('rspamd/local_d/actions_conf')
      expect(conf).to include "reject = 12.5;
"
      expect(conf).to include "add_header = 5.0;
"
      expect(conf).to include "greylist = 3.0;
"
      expect(render_template('rspamd/local_d/greylist_conf')).to include 'enabled = true;'
    end

    it 'lets nobody wait when greylisting is off' do
      model.greylisting = false
      expect(render_template('rspamd/local_d/actions_conf')).to include "greylist = null;
"
      expect(render_template('rspamd/local_d/greylist_conf')).to include 'enabled = false;'
    end

    it 'signs the mail of logged-in clients with the key of its domain' do
      model.dkim_selector = 'k1'
      conf = render_template('rspamd/local_d/dkim_signing_conf')
      expect(conf).to include 'selector = "k1";'
      expect(conf).to include 'path = "/var/lib/rspamd/dkim/$domain.key";'
      expect(conf).to include 'sign_authenticated = true;'
      expect(conf).to include 'allow_hdrfrom_mismatch = false;'
      # without the fallback to path and selector rspamd signs nothing
      expect(conf).not_to include 'try_fallback'
    end

    it 'shows receivers the results and keeps rspamd\'s data in the local Redis' do
      expect(render_template('rspamd/local_d/milter_headers_conf')).to include 'use = ["authentication-results", "x-spam-status", "x-virus"];'
      expect(render_template('rspamd/local_d/redis_conf')).to include 'servers = "127.0.0.1";'
    end

    it 'asks ClamAV only when the virus scan is on, and then refuses what it finds' do
      expect(render_template('rspamd/local_d/antivirus_conf')).to include "enabled = false;
"
      model.virus_scan = true
      conf = render_template('rspamd/local_d/antivirus_conf')
      expect(conf).to include 'servers = "/run/clamav/clamd.ctl";'
      expect(conf).not_to include 'enabled = false'
      # the scanner's word alone forces nothing: what is refused says force_actions.conf
      expect(conf).not_to match(/^\s*action\s*=/)
      expect(render_template('rspamd/local_d/force_actions_conf')).to include %(action = "reject";\n    expression = "CLAM_VIRUS | CLAM_UNOFFICIAL_MALWARE";)
    end

    it 'refuses nothing by the scanner without the virus scan' do
      expect(render_template('rspamd/local_d/force_actions_conf')).not_to include 'rules'
      expect(render_template('rspamd/local_d/groups_conf')).not_to include 'group'
    end

    it 'tells apart what the scanner finds by its name, in this order' do
      model.virus_scan = true
      conf = render_template('rspamd/local_d/antivirus_conf')
      names = conf.scan(/\{ (CLAM_\w+) = "(.*)"; \}/)
      expect(names.map(&:first)).to eq %w[CLAM_MACRO CLAM_UNOFFICIAL_MALWARE CLAM_UNOFFICIAL]
      patterns = names.to_h { |name, pattern| [name, Regexp.new(pattern.gsub('\\\\', '\\'))] }
      first = ->(found) { names.map(&:first).detect { |name| patterns[name].match?(found) } }
      expect(first.call('Heuristics.OLE2.ContainsMacros.VBA')).to eq 'CLAM_MACRO'
      expect(first.call('Sanesecurity.Malware.28845.XlsHeur.UNOFFICIAL')).to eq 'CLAM_UNOFFICIAL_MALWARE'
      expect(first.call('winnow.trojan.12.UNOFFICIAL')).to eq 'CLAM_UNOFFICIAL_MALWARE'
      expect(first.call('winnow.images.test.eicar.com.UNOFFICIAL')).to eq 'CLAM_UNOFFICIAL_MALWARE'
      expect(first.call('Sanesecurity.Phishing.Fake.30934.UNOFFICIAL')).to eq 'CLAM_UNOFFICIAL'
      expect(first.call('Sanesecurity.Junk.5021.UNOFFICIAL')).to eq 'CLAM_UNOFFICIAL'
      expect(first.call('Win.Trojan.Agent-1234')).to be_nil
      expect(first.call('Eicar-Test-Signature')).to be_nil
    end

    it 'weighs what counts towards junk' do
      model.virus_scan = true
      conf = render_template('rspamd/local_d/groups_conf')
      expect(conf).to match(/"CLAM_UNOFFICIAL" \{\n      weight = 6\.0;/)
      expect(conf).to match(/"CLAM_MACRO" \{\n      weight = 4\.0;/)
    end

    it 'fetches the extra signatures from Sanesecurity and tells the scanner' do
      conf = render_template('fangfrisch_conf')
      expect(conf).to include "db_url = sqlite:////var/lib/fangfrisch/db.sqlite\nlocal_directory = /var/lib/clamav\n"
      expect(conf).to include 'on_update_exec = clamdscan --reload'
      expect(conf.scan(/^\[(\w+)\]/).flatten).to eq %w[DEFAULT sanesecurity]
    end
  end

  describe 'blocked attachments' do
    it 'refuses mail with a file of the kinds, as an attachment or in an archive' do
      rules = render_template('rspamd/rspamd_local_lua')
      expect(rules).to include %(["exe"] = true,)
      expect(rules).to include %(["js"] = true,)
      expect(rules).not_to include '&quot;'
      expect(rules).to include "name = 'BLOCKED_ATTACHMENT'"
      expect(rules).to include 'part:get_archive()'
      expect(rules).to include "task:set_pre_result('reject', 'Message refused: files of the kind .' .. found .. ' are not taken', 'blocked_attachment')"
    end

    it 'takes the kinds as they are written in the service' do
      model.blocked_attachments = ['.EXE', 'scr', '']
      rules = render_template('rspamd/rspamd_local_lua')
      expect(rules.scan(/\["(\w+)"\] = true/).flatten).to eq %w[exe scr]
    end

    it 'writes nothing into the rules that is no extension' do
      model.blocked_attachments = ['exe', '"] = true, os.execute("x")']
      rules = render_template('rspamd/rspamd_local_lua')
      expect(rules).not_to include 'os.execute'
      expect(rules.scan(/\["(\w+)"\] = true/).flatten).to eq %w[exe]
    end

    it 'blocks nothing with an empty list' do
      model.blocked_attachments = []
      expect(render_template('rspamd/rspamd_local_lua')).not_to include 'register_symbol'
    end
  end

  describe 'the login ban' do
    it 'watches the logins of Postfix and Dovecot in the journal and bans on the mail ports' do
      conf = render_template('fail2ban/jail_d/mail_local')
      expect(conf).to include "backend = systemd\n"
      expect(conf).to include "maxretry = 5\n"
      expect(conf).to include "[postfix-sasl]\nenabled = true\nport = smtp,465,submission\n"
      expect(conf).to include "[dovecot]\nenabled = true\nfilter = dovecot-login\nport = imaps\n"
      expect(conf).to include "ignoreip = 127.0.0.1/8 ::1\n"
    end

    describe 'the filter for Dovecot 2.4' do
      let(:pattern) do
        line = render_template('fail2ban/filter_d/dovecot-login_conf')[/^failregex = (.*)$/, 1]
        Regexp.new line.sub('<HOST>', '(?<host>[0-9a-fA-F.:]+)')
      end

      it 'finds the address of a failed login' do
        line = 'imap-login: Login aborted: Logged out (auth failed, 1 attempts in 17 secs) (auth_failed): user=<grace@example.com>, method=PLAIN, rip=192.0.2.7, lip=198.51.100.1, TLS: Connection closed, session=<Q6zyZopinKkKQwEC>'
        expect(pattern.match(line)[:host]).to eq '192.0.2.7'
      end

      it 'is not led to another address by what a client sends as user name' do
        line = 'imap-login: Login aborted: Logged out (auth failed, 1 attempts in 2 secs) (auth_failed): user=<x>, rip=203.0.113.9, lip=198.51.100.1, TLS, session=<a>, method=PLAIN, rip=192.0.2.7, lip=198.51.100.1, TLS, session=<Q6zy>'
        expect(pattern.match(line)[:host]).to eq '192.0.2.7'
      end

      it 'leaves successful logins and lost connections alone' do
        expect(pattern).not_to match 'imap-login: Logged in: user=<ada@example.com>, method=XOAUTH2, rip=192.0.2.7, lip=198.51.100.1, mpid=698, TLS, session=<Y0gt>'
        expect(pattern).not_to match 'imap-login: Login aborted: Connection closed (disconnected during TLS handshake) (tls_handshake_not_finished): user=<>, rip=192.0.2.7, lip=198.51.100.1, session=<abc>'
      end
    end

    it 'never shuts out the listed addresses' do
      model.login_ban_ignored = %w[192.0.2.10 198.51.100.0/24]
      expect(render_template('fail2ban/jail_d/mail_local')).to include "ignoreip = 127.0.0.1/8 ::1 192.0.2.10 198.51.100.0/24\n"
    end
  end

  describe 'master.cf' do
    it 'wants TLS, a login and the own address on both submission ports' do
      conf = render_template('postfix/master_cf')
      %w[submission submissions].each do |service|
        block = conf[/^#{service} inet.*?(?=^\w)/m]
        expect(block).to include '-o smtpd_sasl_auth_enable=yes'
        expect(block).to include '-o smtpd_client_restrictions=permit_sasl_authenticated,reject'
        expect(block).to include '-o smtpd_sender_restrictions=reject_sender_login_mismatch'
      end
      expect(conf[/^submission inet.*?(?=^\w)/m]).to include '-o smtpd_tls_security_level=encrypt'
      expect(conf[/^submissions inet.*?(?=^\w)/m]).to include '-o smtpd_tls_wrappermode=yes'
      expect(conf).to match(/^smtp      inet  n       -       y       -       1       postscreen\nsmtpd     pass /)
    end

    it 'gives port 25 to the doorkeeper, with its helpers' do
      conf = render_template('postfix/master_cf')
      expect(conf).to match(/^dnsblog   unix .* dnsblog$/)
      expect(conf).to match(/^tlsproxy  unix .* tlsproxy$/)
      expect(conf).not_to match(/^smtp      inet .* smtpd$/)
    end

    it 'gives port 25 to the mail process itself without the screening' do
      model.screening = false
      conf = render_template('postfix/master_cf')
      expect(conf).to match(/^smtp      inet  n       -       y       -       -       smtpd\n#/)
      expect(conf).not_to match(/postscreen|dnsblog|tlsproxy/)
    end
  end

  describe 'network' do
    it 'screens port 25 by greeting and block lists' do
      conf = render_template('postfix/main_cf')
      expect(conf).to include "postscreen_access_list = permit_mynetworks\npostscreen_greet_action = enforce\n"
      expect(conf).to include "postscreen_dnsbl_sites = zen.spamhaus.org=127.0.0.[2..11]*2, bl.spamcop.net=127.0.0.2, psbl.surriel.com=127.0.0.2\npostscreen_dnsbl_threshold = 2\npostscreen_dnsbl_action = enforce\n"
    end

    it 'screens by the greeting alone without lists, and not at all when off' do
      model.screening_lists = []
      conf = render_template('postfix/main_cf')
      expect(conf).to include 'postscreen_greet_action = enforce'
      expect(conf).not_to include 'postscreen_dnsbl'
      model.screening = false
      expect(render_template('postfix/main_cf')).not_to include 'postscreen'
    end

    it 'checks the servers mail goes to by DANE and by their TLS policy' do
      conf = render_template('postfix/main_cf')
      expect(conf).to include "smtp_dns_support_level = dnssec\nsmtp_tls_security_level = dane\n"
      expect(conf).to include 'smtp_tls_policy_maps = socketmap:inet:127.0.0.1:8461:postfix'
      expect(conf).not_to include 'smtp_tls_security_level = may'
    end

    it 'follows no DANE without a resolver of its own' do
      model.local_resolver = false
      conf = render_template('postfix/main_cf')
      expect(conf).to include 'smtp_tls_security_level = may'
      expect(conf).not_to include 'dnssec'
      expect(conf).to include 'smtp_tls_policy_maps'
    end

    it 'checks nothing when told so or on the way to a relay' do
      model.verify_tls = false
      conf = render_template('postfix/main_cf')
      expect(conf).to include 'smtp_tls_security_level = may'
      expect(conf).not_to match(/dnssec|smtp_tls_policy_maps/)
      model.verify_tls = true
      model.relay_host = '[relay.example.net]:587'
      expect(render_template('postfix/main_cf')).not_to match(/dnssec|smtp_tls_policy_maps/)
    end

    it 'lets the filter ask the resolver of the guest and no other' do
      expect(render_template('rspamd/local_d/options_inc')).to include %(dns {\n  nameserver = ["127.0.0.1"];\n})
      model.local_resolver = false
      expect(render_template('rspamd/local_d/options_inc')).not_to include 'nameserver'
    end

    it 'lets the resolver answer the guest only' do
      conf = render_template('unbound/unbound_conf_d/mail_conf')
      expect(conf).to include "  interface: 127.0.0.1\n  access-control: 127.0.0.0/8 allow\n"
    end
  end

  describe 'the tables' do
    it 'name the mailboxes, the aliases and who may send as whom' do
      expect(render_template('postfix/vmailbox')).to include "ada@example.com OK\ngrace@example.org OK\n"
      expect(render_template('postfix/virtual')).to include "info@example.com ada@example.com, grace@example.org\n"
      login = render_template('postfix/sender_login')
      expect(login).to include "ada@example.com ada@example.com\n"
      expect(login).to include "info@example.com ada@example.com, grace@example.org\n"
    end
  end

  describe 'nginx/server.d/mail.conf' do
    let(:model) { CloudModel::Services::Mail.new hostname: 'mail.example.com', domains: %w[example.com example.org] }

    def web_answers
      render template: 'cloud_model/guest/etc/nginx/server_d/mail_conf', locals: { model: model, guest: nil }
      rendered
    end

    it 'should answer the policy as one line with the line ends the policy asks for' do
      model.tls_policy = 'enforce'
      expect(web_answers).to include 'location = /.well-known/mta-sts.txt {'
      expect(web_answers).to include 'return 200 "version: STSv1\r\nmode: enforce\r\nmx: mail.example.com\r\nmax_age: 604800\r\n";'
      expect(web_answers).not_to include 'clientConfig'
    end

    it 'should answer the settings with the mail address as login, for every domain' do
      model.client_setup = true
      expect(web_answers).not_to include 'mta-sts'
      config = Nokogiri::XML(web_answers[/<\?xml version="1.0" encoding="UTF-8"\?>.*?<\/clientConfig>/m]) { |c| c.strict }
      expect(config.xpath('//domain').map(&:text)).to eq %w[example.com example.org]
      expect(config.xpath('//incomingServer[@type="imap"]/hostname').text).to eq 'mail.example.com'
      expect(config.xpath('//incomingServer/port').text).to eq '993'
      expect(config.xpath('//outgoingServer/port').text).to eq '465'
      expect(config.xpath('//username').map(&:text).uniq).to eq ['%EMAILADDRESS%']
    end

    it 'should name the password alone as the way to log in' do
      model.client_setup = true
      config = Nokogiri::XML(web_answers[/<\?xml version="1.0" encoding="UTF-8"\?>.*?<\/clientConfig>/m]) { |c| c.strict }
      expect(config.xpath('//authentication').map(&:text)).to eq %w[password-cleartext password-cleartext]
    end

    it 'should name the login by token before the password where that is asked for' do
      model.client_setup = true
      model.client_token_login = true
      model.oauth2_introspection_url = 'https://login.example.com/oauth/introspect'
      config = Nokogiri::XML(web_answers[/<\?xml version="1.0" encoding="UTF-8"\?>.*?<\/clientConfig>/m]) { |c| c.strict }
      expect(config.xpath('//incomingServer/authentication').map(&:text)).to eq %w[OAuth2 password-cleartext]
      expect(config.xpath('//outgoingServer/authentication').map(&:text)).to eq %w[OAuth2 password-cleartext]
    end

    it 'should answer Outlook with both servers, whatever case it asks in' do
      model.client_setup = true
      expect(web_answers).to include 'location ~* ^/autodiscover/autodiscover\.xml$ {'
      answer = Nokogiri::XML(web_answers[/<\?xml version="1.0" encoding="utf-8"\?>.*?<\/Autodiscover>/m]) { |c| c.strict }
      answer.remove_namespaces!
      expect(answer.xpath('//Protocol/Type').map(&:text)).to eq %w[IMAP SMTP]
      expect(answer.xpath('//Protocol/Port').map(&:text)).to eq %w[993 465]
      expect(answer.xpath('//Protocol/Server').map(&:text).uniq).to eq ['mail.example.com']
    end

    it 'should hold no quote that ends the answer early' do
      model.client_setup = true
      bodies = web_answers.scan(/return 200 '(.*?)';\n\}/m).flatten
      expect(bodies.size).to eq 2
      bodies.each { |body| expect(body).not_to include "'" }
    end
  end
end
