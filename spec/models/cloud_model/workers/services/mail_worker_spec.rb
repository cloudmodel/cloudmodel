# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Workers::Services::MailWorker do
  let(:host) { double CloudModel::Host }
  let(:guest) { double CloudModel::Guest, host: host, deploy_path: '/var/lib/lxc/test/rootfs' }
  let(:lxc) { double CloudModel::LxdContainer, guest: guest }
  let(:model) { CloudModel::Services::Mail.new hostname: 'mail.example.com', domains: %w[example.com], mailboxes: %w[ada@example.com] }
  subject { CloudModel::Workers::Services::MailWorker.new lxc, model }

  it { expect(subject).to be_a CloudModel::Workers::Services::BaseWorker }

  describe 'write_config' do
    before do
      allow(subject).to receive(:comment_sub_step)
      allow(subject).to receive(:chroot!)
      allow(subject).to receive(:render_to_guest)
      allow(subject).to receive(:upload_to_guest)
      model.spam_filter = false
    end

    it 'should render the Dovecot configuration and keep the user file from everybody but Dovecot' do
      locals = { guest: guest, model: model }
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/dovecot/dovecot.conf', '/etc/dovecot/dovecot.conf', 0644, locals)
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/dovecot/users', '/etc/dovecot/users', 0640, locals)
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', 'chown root:dovecot /etc/dovecot/users && chmod 640 /etc/dovecot/users', anything)
      subject.write_config
    end

    it 'should not touch ManageSieve unless users keep rules of their own' do
      expect(subject).not_to receive(:chroot!).with('/var/lib/lxc/test/rootfs', /dovecot-managesieved/, anything)
      subject.write_config
    end

    it 'should install ManageSieve where the template has none when users keep rules of their own' do
      model.user_rules = true
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', /dpkg -s dovecot-managesieved .*apt-get install -y dovecot-managesieved/, anything)
      subject.write_config
    end

    it 'should not touch the search index unless mail is searched by its text' do
      expect(subject).not_to receive(:chroot!).with('/var/lib/lxc/test/rootfs', /dovecot-flatcurve/, anything)
      subject.write_config
    end

    it 'should install the search index where the template has none when mail is searched by its text' do
      model.full_text_search = true
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', /dpkg -s dovecot-flatcurve .*apt-get install -y dovecot-flatcurve/, anything)
      subject.write_config
    end

    it 'should not install the return of mail that is due unless mail may be put aside' do
      expect(subject).not_to receive(:render_to_guest).with('/cloud_model/guest/usr/local/sbin/mail-due', any_args)
      subject.write_config
    end

    it 'should install the script that brings back mail that is due, with its settings, unit and timer' do
      model.deferred_mail = true
      locals = { guest: guest, model: model }
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', /command -v python3 .*apt-get install -y python3/, anything)
      expect(subject).to receive(:upload_to_guest).with(/"folder": "Snoozed"/, '/etc/mail/due.json', '0644')
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/usr/local/sbin/mail-due', '/usr/local/sbin/mail-due', 0755, locals)
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/systemd/system/mail-due.service', '/etc/systemd/system/mail-due.service', 0644, locals)
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/systemd/system/mail-due.timer', '/etc/systemd/system/mail-due.timer', 0644, locals)
      subject.write_config
    end

    it 'should not install the clearing of folders unless folders keep their mail for a time' do
      expect(subject).not_to receive(:render_to_guest).with('/cloud_model/guest/usr/local/sbin/mail-retention', any_args)
      subject.write_config
    end

    it 'should install the script that clears folders of old mail, with its settings, unit and timer' do
      model.folder_retention = true
      locals = { guest: guest, model: model }
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', /command -v python3 .*apt-get install -y python3/, anything)
      expect(subject).to receive(:upload_to_guest).with(%r{"entry": "/private/vendor/cloudmodel/retention"}, '/etc/mail/retention.json', '0644')
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/usr/local/sbin/mail-retention', '/usr/local/sbin/mail-retention', 0755, locals)
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/systemd/system/mail-retention.service', '/etc/systemd/system/mail-retention.service', 0644, locals)
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/systemd/system/mail-retention.timer', '/etc/systemd/system/mail-retention.timer', 0644, locals)
      subject.write_config
    end

    it 'should render the Postfix configuration and compile its tables' do
      locals = { guest: guest, model: model }
      %w[main.cf master.cf vmailbox virtual sender_login].each do |file|
        expect(subject).to receive(:render_to_guest).with("/cloud_model/guest/etc/postfix/#{file}", "/etc/postfix/#{file}", 0644, locals)
      end
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', "cd /etc/postfix && postmap vmailbox virtual sender_login && (test -e /etc/aliases || echo 'postmaster: root' > /etc/aliases) && (grep -q '^mail-probe:' /etc/aliases || echo mail-probe:\\ \\\"\\|/usr/local/sbin/mail-probe\\ received\\\" >> /etc/aliases) && (grep -q '^mail-reports:' /etc/aliases || echo mail-reports:\\ \\\"\\|/usr/local/sbin/mail-reports\\ receive\\\" >> /etc/aliases) && newaliases", anything)
      subject.write_config
    end

    it 'should let Postfix check its configuration, which makes the queue directories Dovecot needs' do
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', "cd /etc/postfix && postmap vmailbox virtual sender_login && (test -e /etc/aliases || echo 'postmaster: root' > /etc/aliases) && (grep -q '^mail-probe:' /etc/aliases || echo mail-probe:\\ \\\"\\|/usr/local/sbin/mail-probe\\ received\\\" >> /etc/aliases) && (grep -q '^mail-reports:' /etc/aliases || echo mail-reports:\\ \\\"\\|/usr/local/sbin/mail-reports\\ receive\\\" >> /etc/aliases) && newaliases", anything).ordered
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', 'postfix check', anything).ordered
      subject.write_config
    end

    it 'should install the mail the guest sends to itself for the monitoring, with its timer and the place its arrival is noted' do
      locals = { guest: guest, model: model }
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/usr/local/sbin/mail-probe', '/usr/local/sbin/mail-probe', 0755, locals)
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/systemd/system/mail-probe.service', '/etc/systemd/system/mail-probe.service', 0644, locals)
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/systemd/system/mail-probe.timer', '/etc/systemd/system/mail-probe.timer', 0644, locals)
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', 'mkdir -p /var/spool/mail-probe && chown nobody:nogroup /var/spool/mail-probe', anything)
      subject.write_config
    end

    it 'should install the script that counts the reports of other servers, with its settings and the place for its sums' do
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', /command -v python3 .*apt-get install -y python3/, anything)
      expect(subject).to receive(:upload_to_guest).with(%r{"dir": "/var/spool/mail-reports"}, '/etc/mail/reports.json', '0644')
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/usr/local/sbin/mail-reports', '/usr/local/sbin/mail-reports', 0755, { guest: guest, model: model })
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', 'mkdir -p /var/spool/mail-reports && chown nobody:nogroup /var/spool/mail-reports', anything)
      subject.write_config
    end

    it 'should leave the reports alone when the guest counts none' do
      model.delivery_reports = false
      expect(subject).not_to receive(:render_to_guest).with('/cloud_model/guest/usr/local/sbin/mail-reports', any_args)
      expect(subject).not_to receive(:chroot!).with(anything, /mail-reports/, anything)
      subject.write_config
    end

    it 'should hand the mailbox directory to its user on every boot, for a volume mounted over it' do
      expect(subject).to receive(:upload_to_guest).with("d /var/vmail 0750 vmail vmail -\nd /var/spool/mail-probe 0755 nobody nogroup -\nd /var/spool/mail-reports 0755 nobody nogroup -\n", '/etc/tmpfiles.d/mail.conf', '0644')
      subject.write_config
    end

    it 'should give the web server nothing to answer unless the service asks for it' do
      expect(subject).not_to receive(:render_to_guest).with(%r{nginx}, any_args)
      subject.write_config
    end

    it 'should leave the answers to the web server of another guest where that one answers' do
      model.client_setup = true
      allow(model).to receive(:web_answers_here?).and_return false
      expect(subject).not_to receive(:render_to_guest).with(%r{nginx}, any_args)
      subject.write_config
    end

    it 'should write what the web server answers for the mail service' do
      model.client_setup = true
      allow(model).to receive(:web_answers_here?).and_return true
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/nginx/server.d/mail.conf', '/etc/nginx/server.d/mail.conf', 0644, { guest: guest, model: model })
      subject.write_config
    end

    it 'should install the resolver and the daemon of the TLS policies where the template has none' do
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', /\Adpkg -s unbound postfix-mta-sts-resolver .*apt-get install -y unbound postfix-mta-sts-resolver\)\z/, anything)
      subject.write_config
    end

    it 'should make the resolver of the guest the one that is asked, after everything is installed' do
      allow(CloudModel.config).to receive(:dns_servers).and_return %w[192.0.2.53]
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/unbound/unbound.conf.d/mail.conf', '/etc/unbound/unbound.conf.d/mail.conf', 0644, { guest: guest, model: model })
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', /apt-get install -y unbound/, anything).ordered
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', 'rm -f /etc/resolv.conf', anything).ordered
      expect(subject).to receive(:upload_to_guest).with(/^nameserver 127\.0\.0\.1\nnameserver 192\.0\.2\.53\noptions /, '/etc/resolv.conf', '0644')
      subject.write_config
    end

    it 'should leave the resolver configuration alone without a resolver of its own' do
      model.local_resolver = false
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', /apt-get install -y postfix-mta-sts-resolver\)\z/, anything)
      expect(subject).not_to receive(:chroot!).with(anything, 'rm -f /etc/resolv.conf', anything)
      expect(subject).not_to receive(:upload_to_guest).with(anything, '/etc/resolv.conf', anything)
      expect(subject).not_to receive(:render_to_guest).with(%r{unbound}, any_args)
      subject.write_config
    end

    it 'should install neither where both are off' do
      model.local_resolver = false
      model.verify_tls = false
      expect(subject).not_to receive(:chroot!).with(anything, /unbound|mta-sts/, anything)
      subject.write_config
    end

    it 'should hand the mailbox directory to its user' do
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', 'mkdir -p /var/vmail && chown vmail:vmail /var/vmail && chmod 750 /var/vmail', anything)
      subject.write_config
    end

    it 'should make a self-signed certificate when none is chosen, and only once' do
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', %r{\Atest -s /etc/mail/tls/mail\.key \|\| openssl req -x509 .* -subj /CN\\=mail\.example\.com -addext subjectAltName\\=DNS:mail\.example\.com -keyout /etc/mail/tls/mail\.key -out /etc/mail/tls/mail\.crt\z}, anything)
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', 'chmod 600 /etc/mail/tls/mail.key && chmod 644 /etc/mail/tls/mail.crt', anything)
      expect(subject).not_to receive(:upload_to_guest).with(anything, %r{\A/etc/mail/tls/}, anything)
      subject.write_config
    end

    it 'should put the chosen certificate with its chain in place and keep the key to root' do
      allow(model).to receive(:ssl_cert).and_return CloudModel::Certificate.new(crt: 'CRT', ca: 'CA', key: 'KEY')
      expect(subject).to receive(:upload_to_guest).with("CRT\nCA", '/etc/mail/tls/mail.crt', '0644')
      expect(subject).to receive(:upload_to_guest).with('KEY', '/etc/mail/tls/mail.key', '0600')
      expect(subject).not_to receive(:chroot!).with(anything, /openssl req/, anything)
      subject.write_config
    end

    it 'should start with a self-signed certificate and set up the copy of the web server\'s with Let\'s Encrypt' do
      model.ssl_certbot = true
      allow(model).to receive(:ssl_cert).and_return CloudModel::Certificate.new(crt: 'CRT', ca: 'CA', key: 'KEY')
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', /openssl req -x509/, anything)
      expect(subject).not_to receive(:upload_to_guest).with(anything, %r{\A/etc/mail/tls/}, anything)
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/usr/local/sbin/mail-certificate', '/usr/local/sbin/mail-certificate', 0755, { guest: guest, model: model })
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/systemd/system/mail-certificate.service', '/etc/systemd/system/mail-certificate.service', 0644, { guest: guest, model: model })
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs',
        "mkdir -p /etc/systemd/system/certbot-renew.service.d /etc/letsencrypt/renewal-hooks/deploy /etc/systemd/system/multi-user.target.wants && " \
        "printf '[Service]\\nExecStartPost=-%s\\n' /usr/local/sbin/mail-certificate > /etc/systemd/system/certbot-renew.service.d/mail.conf && " \
        "ln -sf /usr/local/sbin/mail-certificate /etc/letsencrypt/renewal-hooks/deploy/mail-certificate && " \
        "ln -sf /etc/systemd/system/mail-certificate.service /etc/systemd/system/multi-user.target.wants/", anything)
      subject.write_config
    end

    it 'should set up no copy without Let\'s Encrypt' do
      expect(subject).not_to receive(:render_to_guest).with(%r{mail-certificate}, any_args)
      subject.write_config
    end

    it 'should put the CA of the token provider in place when there is one' do
      model.oauth2_introspection_url = 'https://auth.example.com/oauth/userinfo'
      model.oauth2_ca = 'CA PEM'
      expect(subject).to receive(:upload_to_guest).with('CA PEM', '/etc/mail/tls/oauth2-ca.crt', '0644')
      subject.write_config
    end

    it 'should hand the directory of what the filter learned to its Redis on every boot' do
      model.spam_filter = true
      model.dkim_keys = { 'example%2Ecom' => 'KEY' }
      expect(subject).to receive(:upload_to_guest).with("d /var/vmail 0750 vmail vmail -\nd /var/lib/redis 0750 redis redis -\nd /var/spool/mail-probe 0755 nobody nogroup -\nd /var/spool/mail-reports 0755 nobody nogroup -\n", '/etc/tmpfiles.d/mail.conf', '0644')
      subject.write_config
    end

    it 'should render the jails of the login ban, and none when it is off' do
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/fail2ban/filter.d/dovecot-login.conf', '/etc/fail2ban/filter.d/dovecot-login.conf', 0644, anything)
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/fail2ban/jail.d/mail.local', '/etc/fail2ban/jail.d/mail.local', 0644, anything)
      subject.write_config
      model.login_ban = false
      expect(subject).not_to receive(:render_to_guest).with(/fail2ban/, anything, anything, anything)
      subject.write_config
    end

    it 'should set up no directory sync without a directory' do
      expect(subject).not_to receive(:render_to_guest).with('/cloud_model/guest/usr/local/sbin/mail-directory-sync', any_args)
      subject.write_config
    end

    context 'with a directory' do
      before { model.directory_url = 'https://webmail.example.com/directory/export'; model.valid? }

      it 'should keep the fixed lists as the base the script adds to' do
        locals = { guest: guest, model: model }
        expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/dovecot/users', '/etc/mail/directory/base/users', 0600, locals)
        %w[vmailbox virtual sender_login].each do |table|
          expect(subject).to receive(:render_to_guest).with("/cloud_model/guest/etc/postfix/#{table}", "/etc/mail/directory/base/#{table}", 0600, locals)
        end
        subject.write_config
      end

      it 'should put settings and token where only root reads them' do
        expect(subject).to receive(:upload_to_guest).with(JSON.pretty_generate(model.directory_config) + "\n", '/etc/mail/directory/config.json', '0600')
        expect(subject).to receive(:upload_to_guest).with("#{model.directory_token}\n", '/etc/mail/directory/token', '0600')
        expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', 'chmod 700 /etc/mail/directory /etc/mail/directory/base', anything)
        subject.write_config
      end

      it 'should put the empty app password files where Dovecot reads them' do
        files = (1..5).map { |slot| "/etc/dovecot/app-passwords.#{slot}" }
        files.each { |file| expect(subject).to receive(:upload_to_guest).with('', file, '0640') }
        expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', "chgrp dovecot #{files.join(' ')}", anything)
        subject.write_config
      end

      it 'should install the script with its unit and timer, and python3 where it is missing' do
        locals = { guest: guest, model: model }
        expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', /command -v python3 .*apt-get install -y python3/, anything)
        expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/usr/local/sbin/mail-directory-sync', '/usr/local/sbin/mail-directory-sync', 0755, locals)
        expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/systemd/system/mail-directory-sync.service', '/etc/systemd/system/mail-directory-sync.service', 0644, locals)
        expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/systemd/system/mail-directory-sync.timer', '/etc/systemd/system/mail-directory-sync.timer', 0644, locals)
        subject.write_config
      end
    end

    context 'with the filter' do
      let(:key) { OpenSSL::PKey::RSA.generate(1024).to_pem }

      before do
        model.spam_filter = true
        model.dkim_keys = { 'example%2Ecom' => key }
        allow(model).to receive(:save).and_return true
      end

      it 'should render the rspamd settings' do
        locals = { guest: guest, model: model }
        %w[worker-proxy.inc actions.conf greylist.conf milter_headers.conf redis.conf dkim_signing.conf antivirus.conf ratelimit.conf].each do |file|
          expect(subject).to receive(:render_to_guest).with("/cloud_model/guest/etc/rspamd/local.d/#{file}", "/etc/rspamd/local.d/#{file}", 0644, locals)
        end
        subject.write_config
      end

      it 'should write the DKIM keys of the domains, and no others, for rspamd only' do
        model.dkim_keys = { 'example%2Ecom' => key, 'gone%2Eexample' => 'OLD' }
        expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', 'rm -rf /var/lib/rspamd/dkim && mkdir -p /var/lib/rspamd/dkim', anything).ordered
        expect(subject).to receive(:upload_to_guest).with(key, '/var/lib/rspamd/dkim/example.com.key', '0600').ordered
        expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', 'chown -R _rspamd:_rspamd /var/lib/rspamd/dkim && chmod 700 /var/lib/rspamd/dkim', anything).ordered
        expect(subject).not_to receive(:upload_to_guest).with('OLD', anything, anything)
        subject.write_config
      end

      it 'should keep existing DKIM keys and not save' do
        expect(model).not_to receive(:save)
        subject.write_config
        expect(model.dkim_key('example.com')).to eq key
      end

      it 'should make and store the key of a domain that has none' do
        model.dkim_keys = {}
        allow(OpenSSL::PKey::RSA).to receive(:generate).and_return OpenSSL::PKey::RSA.new(key)
        expect(model).to receive(:save).and_return true
        expect(subject).to receive(:upload_to_guest).with(key, '/var/lib/rspamd/dkim/example.com.key', '0600')
        subject.write_config
      end

      it 'should not deploy keys it could not store' do
        model.dkim_keys = {}
        allow(OpenSSL::PKey::RSA).to receive(:generate).and_return OpenSSL::PKey::RSA.new(key)
        allow(model).to receive(:save).and_return false
        expect(subject).not_to receive(:upload_to_guest).with(key, anything, anything)
        expect { subject.write_config }.to raise_error(/Could not store the generated DKIM keys/)
      end

      it 'should put the rules the filter learns by in place, with their programs, and compile them as rules of the administrator' do
        locals = { guest: guest, model: model }
        expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/dovecot/sieve/learn-junk.sieve', '/etc/dovecot/sieve/learn-junk.sieve', 0644, locals)
        expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/dovecot/sieve/learn-ham.sieve', '/etc/dovecot/sieve/learn-ham.sieve', 0644, locals)
        expect(subject).to receive(:upload_to_guest).with("#!/bin/sh\n/usr/bin/rspamc -t 20 learn_spam >/dev/null 2>&1\nexit 0\n", '/etc/dovecot/sieve/bin/learn-junk', '0755')
        expect(subject).to receive(:upload_to_guest).with("#!/bin/sh\n/usr/bin/rspamc -t 20 learn_ham >/dev/null 2>&1\nexit 0\n", '/etc/dovecot/sieve/bin/learn-ham', '0755')
        sievec = "sievec -P sieve_imapsieve -P sieve_extprograms -x '+vnd.dovecot.pipe +vnd.dovecot.environment'"
        expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', "#{sievec} /etc/dovecot/sieve/learn-junk.sieve && #{sievec} /etc/dovecot/sieve/learn-ham.sieve", anything)
        subject.write_config
      end

      it 'should put no learning rules in place when the filter is not to learn from the users' do
        model.junk_learning = false
        expect(subject).not_to receive(:render_to_guest).with(%r{sieve/learn-}, any_args)
        expect(subject).not_to receive(:chroot!).with(anything, /learn-/, anything)
        subject.write_config
      end

      it 'should leave the one-shot signature update of the distribution alone without the virus scan' do
        expect(subject).not_to receive(:chroot!).with(anything, /clamav-freshclam-once/, anything)
        subject.write_config
      end

      it 'should switch off the one-shot signature update beside the updater daemon with the virus scan' do
        model.virus_scan = true
        expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', 'ln -sf /dev/null /etc/systemd/system/clamav-freshclam-once.service && ln -sf /dev/null /etc/systemd/system/clamav-freshclam-once.timer', anything)
        subject.write_config
      end

      it 'should keep the signatures of the template for a signature volume that comes empty, and hand the volume to the scanner on every boot' do
        model.virus_scan = true
        expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', 'rm -rf /var/lib/clamav.seed && cp -al /var/lib/clamav /var/lib/clamav.seed', anything)
        expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/systemd/system/clamav-seed.service', '/etc/systemd/system/clamav-seed.service', 0644, { guest: guest, model: model })
        expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', 'ln -sf /etc/systemd/system/clamav-seed.service /etc/systemd/system/multi-user.target.wants/', anything)
        expect(subject).to receive(:upload_to_guest).with("d /var/vmail 0750 vmail vmail -\nd /var/lib/redis 0750 redis redis -\nd /var/lib/clamav 0755 clamav clamav -\nd /var/spool/mail-probe 0755 nobody nogroup -\nd /var/spool/mail-reports 0755 nobody nogroup -\n", '/etc/tmpfiles.d/mail.conf', '0644')
        subject.write_config
      end

      it 'should tell the scanner to name documents with macros, under the name the distribution keeps' do
        model.virus_scan = true
        expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', "sed -i -e '/^AlertOLE2Macros /d' -e '/^OLE2BlockMacros /d' /etc/clamav/clamd.conf && echo 'OLE2BlockMacros true' >> /etc/clamav/clamd.conf", anything)
        subject.write_config
      end

      it 'should tell the scanner to leave macros alone when they are not to count' do
        model.virus_scan = true
        model.macro_alert = false
        expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', /echo 'OLE2BlockMacros false' >> \/etc\/clamav\/clamd.conf\z/, anything)
        subject.write_config
      end

      it 'should fetch no extra signatures unless asked' do
        model.virus_scan = true
        expect(subject).not_to receive(:chroot!).with(anything, /fangfrisch/, anything)
        expect(subject).not_to receive(:render_to_guest).with(/fangfrisch/, any_args)
        subject.write_config
      end

      it 'should set up the updater of the extra signatures with its state and its timer' do
        model.virus_scan = true
        model.extra_signatures = true
        expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', /\Adpkg -s fangfrisch .*apt-get install -y fangfrisch\)\z/, anything)
        expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/fangfrisch.conf', '/etc/fangfrisch.conf', 0644, { guest: guest, model: model })
        expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', "mkdir -p /var/lib/fangfrisch && chown clamav:clamav /var/lib/fangfrisch && chmod 770 /var/lib/fangfrisch && (test -e /var/lib/fangfrisch/db.sqlite || runuser -u clamav -- fangfrisch --conf /etc/fangfrisch.conf initdb) && mkdir -p /etc/systemd/system/timers.target.wants && ln -sf /usr/lib/systemd/system/fangfrisch.timer /etc/systemd/system/timers.target.wants/", anything)
        subject.write_config
      end

      it 'should write the rules of the filter for blocked attachments' do
        expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/rspamd/rspamd.local.lua', '/etc/rspamd/rspamd.local.lua', 0644, { guest: guest, model: model })
        subject.write_config
      end

      it 'should not touch the signatures without the virus scan' do
        expect(subject).not_to receive(:chroot!).with(anything, /clamav/, anything)
        expect(subject).not_to receive(:render_to_guest).with(/clamav-seed/, any_args)
        subject.write_config
      end

      it 'should render and compile the junk rule' do
        expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/dovecot/sieve/spam.sieve', '/etc/dovecot/sieve/spam.sieve', 0644, anything)
        expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', 'sievec /etc/dovecot/sieve/spam.sieve', anything)
        subject.write_config
      end
    end

    context 'without the filter' do
      it 'should leave rspamd, DKIM keys and the junk rule alone' do
        expect(subject).not_to receive(:render_to_guest).with(%r{rspamd|sieve}, anything, anything, anything)
        expect(subject).not_to receive(:chroot!).with(anything, /rspamd|sievec/, anything)
        expect(model).not_to receive(:generate_dkim_keys)
        subject.write_config
      end
    end
  end

  describe 'write_config with a notice that mail came' do
    before do
      allow(subject).to receive(:render_to_guest)
      allow(subject).to receive(:upload_to_guest)
      allow(subject).to receive(:chroot!)
      allow(model).to receive(:save).and_return true
    end

    it 'should write no script and no token unless the service names where to say it' do
      expect(subject).not_to receive(:render_to_guest).with(%r{mail-notice}, anything, anything, anything)
      expect(subject).not_to receive(:upload_to_guest).with(anything, '/etc/dovecot/mail-notice.token', anything)
      subject.write_config
    end

    it 'should write the script and the token, the token readable by the user that delivers and nobody else' do
      model.notice_url = 'https://webmail.example.com/push/mail'
      model.valid?
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/dovecot/mail-notice.lua', '/etc/dovecot/mail-notice.lua', 0644, guest: guest, model: model)
      expect(subject).to receive(:upload_to_guest).with("#{model.notice_token}\n", '/etc/dovecot/mail-notice.token', '0640')
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', 'chown root:vmail /etc/dovecot/mail-notice.token && chmod 640 /etc/dovecot/mail-notice.token', anything)
      subject.write_config
    end
  end

  describe 'auto_start with folders that keep their mail for a time' do
    it 'should enable the timer that clears them' do
      model.folder_retention = true
      allow(host).to receive(:exec)
      allow(subject).to receive(:chroot!)
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', %r{ln -sf /etc/systemd/system/mail-retention.timer /etc/systemd/system/timers.target.wants/}, anything)
      subject.auto_start
    end
  end

  describe 'auto_start with mail that is put aside' do
    it 'should enable the timer for mail that is due' do
      model.deferred_mail = true
      allow(host).to receive(:exec)
      allow(subject).to receive(:chroot!)
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', %r{ln -sf /etc/systemd/system/mail-due.timer /etc/systemd/system/timers.target.wants/}, anything)
      subject.auto_start
    end
  end

  describe 'units' do
    it 'should be the units of the service' do
      model.virus_scan = true
      expect(subject.units).to eq model.units
    end
  end

  describe 'auto_start with the delivery probe' do
    it 'should enable its timer' do
      allow(host).to receive(:exec)
      allow(subject).to receive(:comment_sub_step)
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', %r{ln -sf /etc/systemd/system/mail-probe.timer /etc/systemd/system/timers.target.wants/}, anything)
      subject.auto_start
    end
  end

  describe 'auto_start' do
    it 'should enable every unit of the service' do
      allow(subject).to receive(:comment_sub_step)
      allow(subject).to receive(:chroot!)
      %w[dovecot postfix redis-server rspamd unbound postfix-mta-sts-resolver fail2ban].each do |unit|
        expect(host).to receive(:exec).with("ln -sf /lib/systemd/system/#{unit}.service /var/lib/lxc/test/rootfs/etc/systemd/system/multi-user.target.wants/")
      end
      subject.auto_start
    end
  end
end
