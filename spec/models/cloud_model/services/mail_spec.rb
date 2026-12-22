# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Services::Mail do
  let(:guest) { CloudModel::Guest.new name: 'mail06', os_version: 'debian-13' }
  subject do
    CloudModel::Services::Mail.new domains: %w[example.com], mailboxes: %w[ada@example.com grace@example.com],
                                   aliases: "info@example.com ada@example.com, grace@example.com"
  end

  before do
    allow(subject).to receive(:guest).and_return guest
    allow(guest).to receive(:external_hostname).and_return 'mail.example.com'
  end

  it { expect(subject).to be_a CloudModel::Services::Base }
  it { expect(subject).to have_field(:hostname).of_type(String) }
  it { expect(subject).to have_field(:domains).of_type(Array).with_default_value_of [] }
  it { expect(subject).to have_field(:mailboxes).of_type(Array).with_default_value_of [] }
  it { expect(subject).to have_field(:aliases).of_type(String) }
  it { expect(subject).to have_field(:password_hashes).of_type(Hash).with_default_value_of({}) }
  it { expect(subject).to have_field(:oauth2_introspection_url).of_type(String) }
  it { expect(subject).to have_field(:oauth2_username_attribute).of_type(String).with_default_value_of 'email' }
  it { expect(subject).to have_field(:relay_host).of_type(String) }
  it { expect(subject).to have_field(:message_size_limit).of_type(Integer).with_default_value_of 52428800 }
  it { expect(subject).to belong_to(:ssl_cert).of_type CloudModel::Certificate }
  it { expect(subject.kind).to eq :mail }
  it { expect(subject.components_needed).to eq [:postfix, :dovecot, :rspamd, :fail2ban] }
  it { expect(subject.allow_public_service?).to eq true }
  it { expect(subject.used_ports).to eq [[25, :tcp], [465, :tcp], [587, :tcp], [993, :tcp]] }
  it { expect(subject).to have_field(:user_rules).of_type(Mongoid::Boolean).with_default_value_of false }

  it 'should open the ManageSieve port when users keep rules of their own' do
    subject.user_rules = true
    expect(subject.used_ports).to eq [[25, :tcp], [465, :tcp], [587, :tcp], [993, :tcp], [4190, :tcp]]
  end
  it { expect(subject).to be_valid }

  describe 'components_needed' do
    it 'should leave the filter out when it is off' do
      subject.spam_filter = false
      expect(subject.components_needed).to eq [:postfix, :dovecot, :fail2ban]
    end

    it 'should add ClamAV with the virus scan' do
      subject.virus_scan = true
      expect(subject.components_needed).to eq [:postfix, :dovecot, :rspamd, :clamav, :fail2ban]
    end
  end

  describe 'login ban' do
    it { expect(subject.login_ban).to eq true }

    it 'should need no fail2ban when it is off' do
      subject.login_ban = false
      expect(subject.components_needed).to eq [:postfix, :dovecot, :rspamd]
    end

    it 'should take addresses and networks that are never shut out' do
      subject.login_ban_ignored_string = "192.0.2.10, 2001:db8::/32\n198.51.100.0/24"
      expect(subject.login_ban_ignored).to eq %w[192.0.2.10 2001:db8::/32 198.51.100.0/24]
      expect(subject).to be_valid
      expect(subject.login_ban_ignored_string).to eq "192.0.2.10\n2001:db8::/32\n198.51.100.0/24"
    end

    it 'should refuse what is no address' do
      ['example.com', '192.0.2.999', "192.0.2.1\nbantime = 1", '192.0.2.1 [sshd]', '1/2/3'].each do |address|
        subject.login_ban_ignored = ['192.0.2.1', address]
        expect(subject).not_to be_valid, address
        expect(subject.errors[:login_ban_ignored]).to be_present
      end
    end
  end

  describe 'filter settings' do
    it { expect(subject.spam_filter).to eq true }
    it { expect(subject.greylisting).to eq true }
    it { expect(subject.virus_scan).to eq false }
    it { expect(subject.spam_junk_score).to eq 6.0 }
    it { expect(subject.spam_reject_score).to eq 15.0 }
    it { expect(subject.dkim_selector).to eq 'mail' }

    it 'should refuse a reject score that is not above the junk score' do
      subject.spam_reject_score = 6.0
      expect(subject).not_to be_valid
    end

    it 'should refuse the virus scan without the filter' do
      subject.spam_filter = false
      subject.virus_scan = true
      expect(subject).not_to be_valid
      expect(subject.errors[:virus_scan].join).to include 'spam filter'
    end

    it 'should refuse a selector that is no DNS label' do
      ['Mail', 'a b', '-a', 'a.b', '"; x'].each do |selector|
        subject.dkim_selector = selector
        expect(subject).not_to be_valid, selector
      end
    end
  end

  describe 'reports of other servers' do
    it { expect(subject).to have_field(:dmarc_policy).of_type(String).with_default_value_of 'quarantine' }
    it { expect(subject).to have_field(:delivery_reports).of_type(Mongoid::Boolean).with_default_value_of true }

    it 'should take the three policies and no other' do
      %w[none quarantine reject].each do |policy|
        subject.dmarc_policy = policy
        expect(subject).to be_valid, policy
      end
      ['', 'drop', 'reject; x'].each do |policy|
        subject.dmarc_policy = policy
        expect(subject).not_to be_valid, policy
      end
    end

    it 'should keep two addresses of every domain for itself' do
      subject.domains = %w[example.com example.org]
      expect(subject.report_addresses).to eq %w[dmarc-reports@example.com tls-reports@example.com dmarc-reports@example.org tls-reports@example.org]
      subject.delivery_reports = false
      expect(subject.report_addresses).to eq []
    end

    it 'should refuse a mailbox or an alias at one of these addresses' do
      subject.mailboxes = %w[ada@example.com dmarc-reports@example.com]
      expect(subject).not_to be_valid
      expect(subject.errors[:delivery_reports].join).to include 'dmarc-reports@example.com'
      subject.mailboxes = %w[ada@example.com]
      subject.aliases = 'tls-reports@example.com ada@example.com'
      expect(subject).not_to be_valid
      subject.delivery_reports = false
      expect(subject).to be_valid
    end

    it 'should tell the script the domains, where to keep its sums and for how long' do
      expect(subject.reports_config).to eq(domains: %w[example.com], dir: '/var/spool/mail-reports', keep_days: 35)
    end

    it 'should read what the guest counted' do
      expect(guest).to receive(:exec).with('/usr/local/sbin/mail-reports json').and_return [true, '{"dmarc":{"example.com":{"2026-12-21":{"reports":1,"messages":4,"failed":1}}},"tls":{}}']
      expect(subject.delivery_report).to eq('dmarc' => { 'example.com' => { '2026-12-21' => { 'reports' => 1, 'messages' => 4, 'failed' => 1 } } }, 'tls' => {})
    end

    it 'should have no report when the guest cannot be asked, answers nonsense or counts none' do
      allow(guest).to receive(:exec).and_return [false, '']
      expect(subject.delivery_report).to eq nil
      allow(guest).to receive(:exec).and_return [true, 'Traceback']
      expect(subject.delivery_report).to eq nil
      subject.delivery_reports = false
      expect(guest).not_to receive(:exec)
      expect(subject.delivery_report).to eq nil
    end
  end

  describe 'send limit' do
    it { expect(subject).to have_field(:send_limit).of_type(Integer).with_default_value_of 500 }
    it { expect(subject.send_limit?).to eq true }

    it 'should be no limit at 0, without a number and without the filter' do
      subject.send_limit = 0
      expect(subject.send_limit?).to eq false
      subject.send_limit = nil
      expect(subject.send_limit?).to eq false
      expect(subject).to be_valid
      subject.send_limit = 500
      subject.spam_filter = false
      expect(subject.send_limit?).to eq false
    end

    it 'should refuse a limit below 0 and one that is no whole number' do
      [-1, 1.5].each do |limit|
        subject.send_limit = limit
        expect(subject).not_to be_valid, limit.to_s
      end
    end
  end

  describe 'junk learning' do
    it { expect(subject).to have_field(:junk_learning).of_type(Mongoid::Boolean).with_default_value_of true }
    it { expect(subject.junk_learning?).to eq true }

    it 'should need the filter' do
      subject.spam_filter = false
      expect(subject.junk_learning?).to eq false
    end
  end

  describe 'folders that keep their mail for a time' do
    it 'are not cleared unless asked for' do
      expect(subject.folder_retention).to eq false
      expect(subject.metadata?).to eq false
    end

    it 'need the small values kept with a folder, as mail that is put aside does' do
      subject.folder_retention = true
      expect(subject.metadata?).to eq true
      expect(CloudModel::Services::Mail.new(deferred_mail: true).metadata?).to eq true
    end

    it 'tell the script where the days are kept, where old mail goes, where it is deleted and what is never cleared' do
      expect(subject.retention_config).to eq(
        doveadm: ['/usr/bin/doveadm'], entry: '/private/vendor/cloudmodel/retention', trash: 'Trash', final: %w[Trash Junk],
        kept: %w[Drafts Snoozed Scheduled shared], separator: '/', max_days: 3650
      )
    end
  end

  describe 'mail that is put aside until a time' do
    it 'is off unless asked for' do
      expect(subject.deferred_mail).to eq false
    end

    it 'tells the script where mail waits and where its time is kept' do
      expect(subject.due_config).to include(doveadm: ['/usr/bin/doveadm'], folder: 'Snoozed', entry: '/private/vendor/cloudmodel/due', grace: 300)
    end

    it 'tells the script how mail is sent at a time: the folder and the header, who judges the sender, and a journal that outlives the guest' do
      subject.domains = ['example.com']
      expect(subject.due_config[:send]).to eq(
        folder: 'Scheduled', header: 'X-Cloudmodel-Send-At', notify_header: 'X-Cloudmodel-Notify', sent: 'Sent', drafts: 'Drafts', sendmail: ['/usr/sbin/sendmail'],
        sender_lookup: ['/usr/sbin/postmap', '-q'], sender_map: 'hash:/etc/postfix/sender_login', journal: '/var/vmail/.mail-due',
        overdue: 86_400, notice_from: 'postmaster@example.com'
      )
    end
  end

  describe 'full text search' do
    it 'is off unless asked for' do
      expect(subject.full_text_search).to eq false
    end
  end

  describe 'mailbox quota' do
    it 'is none unless a size is given' do
      expect(subject.mailbox_quota).to be_nil
      expect(subject.quota?).to eq false
    end

    it 'takes a size as a number of bytes or as a string with a unit' do
      subject.mailbox_quota = '10G'
      expect(subject.mailbox_quota).to eq 10 * (2**30)
      expect(subject.quota?).to eq true
      subject.mailbox_quota = 5_000_000
      expect(subject.mailbox_quota).to eq 5_000_000
    end

    it 'is none again when the field is emptied' do
      subject.mailbox_quota = '10G'
      subject.mailbox_quota = ''
      expect(subject.mailbox_quota).to be_nil
    end

    it 'refuses what is no size' do
      subject.mailbox_quota = 'plenty'
      subject.valid?
      expect(subject.errors[:mailbox_quota]).not_to be_empty
      expect(subject.mailbox_quota).to be_nil
    end

    it 'gives the trash a tenth more, so that a full mailbox can still be emptied' do
      subject.mailbox_quota = '10G'
      expect(subject.trash_quota_extra).to eq 2**30
    end

    it 'tells the directory sync whether mailboxes have a size' do
      expect(subject.directory_config[:quota]).to eq false
      subject.mailbox_quota = '1G'
      expect(subject.directory_config[:quota]).to eq true
    end
  end

  describe 'DKIM keys' do
    let(:key) { OpenSSL::PKey::RSA.generate(1024) }

    before { allow(OpenSSL::PKey::RSA).to receive(:generate).with(2048).and_return key }

    it 'should make a key for every domain that has none and say so' do
      subject.domains = %w[example.com example.org]
      expect(subject.generate_dkim_keys).to eq true
      expect(subject.dkim_key('example.com')).to eq key.to_pem
      expect(subject.dkim_key('example.org')).to eq key.to_pem
      expect(subject.dkim_keys.keys.join).not_to include '.'
    end

    it 'should keep the keys it has' do
      subject.dkim_keys = { 'example%2Ecom' => 'KEPT' }
      expect(subject.generate_dkim_keys).to eq false
      expect(subject.dkim_key('example.com')).to eq 'KEPT'
    end

    it 'should have no key and no record for a domain without one' do
      expect(subject.dkim_key('example.com')).to eq nil
      expect(subject.dkim_record_value('example.com')).to eq nil
    end

    it 'should publish the public half only' do
      subject.generate_dkim_keys
      value = subject.dkim_record_value('example.com')
      expect(value).to eq "v=DKIM1; k=rsa; p=#{Base64.strict_encode64(key.public_key.to_der)}"
      expect(OpenSSL::PKey::RSA.new(Base64.decode64(value[/p=(.*)/, 1]))).not_to be_private
    end
  end

  describe 'dns_records' do
    it 'should name the server, the only sender and the policy of every domain' do
      subject.domains = %w[example.com example.org]
      records = subject.dns_records
      expect(records).to include(name: 'example.com', type: 'MX', value: '10 mail.example.com.')
      expect(records).to include(name: 'example.org', type: 'TXT', value: 'v=spf1 mx -all')
      expect(records).to include(name: '_dmarc.example.org', type: 'TXT', value: 'v=DMARC1; p=quarantine; rua=mailto:dmarc-reports@example.org')
      expect(records).to include(name: '_smtp._tls.example.org', type: 'TXT', value: 'v=TLSRPTv1; rua=mailto:tls-reports@example.org')
      expect(records.size).to eq 9
    end

    it 'should ask receivers for what the policy says' do
      subject.dmarc_policy = 'reject'
      expect(subject.dns_records).to include(name: '_dmarc.example.com', type: 'TXT', value: 'v=DMARC1; p=reject; rua=mailto:dmarc-reports@example.com')
    end

    it 'should send DMARC reports to the postmaster and ask for no TLS reports when the guest counts none' do
      subject.delivery_reports = false
      records = subject.dns_records
      expect(records).to include(name: '_dmarc.example.com', type: 'TXT', value: 'v=DMARC1; p=quarantine; rua=mailto:postmaster@example.com')
      expect(records.map { |r| r[:name] }).not_to include '_smtp._tls.example.com'
    end

    it 'should let the host name the server greets with send as itself, once' do
      subject.domains = %w[example.com example.org]
      expect(subject.dns_records.select { |r| r[:name] == 'mail.example.com' }).to eq [{ name: 'mail.example.com', type: 'TXT', value: 'v=spf1 a -all' }]
    end

    it 'should leave the host name out where it is a mail domain itself' do
      subject.domains = %w[mail.example.com]
      expect(subject.dns_records.select { |r| r[:type] == 'TXT' && r[:value].start_with?('v=spf1') }).to eq [{ name: 'mail.example.com', type: 'TXT', value: 'v=spf1 mx -all' }]
    end

    it 'should carry the DKIM record of a domain with a key' do
      subject.dkim_keys = { 'example%2Ecom' => OpenSSL::PKey::RSA.generate(1024).to_pem }
      record = subject.dns_records.detect { |r| r[:name] == 'mail._domainkey.example.com' }
      expect(record).to include(type: 'TXT', value: subject.dkim_record_value('example.com'))
    end

    it 'should carry no DKIM record when nothing signs' do
      subject.dkim_keys = { 'example%2Ecom' => OpenSSL::PKey::RSA.generate(1024).to_pem }
      subject.spam_filter = false
      expect(subject.dns_records.map { |r| r[:name] }).not_to include 'mail._domainkey.example.com'
    end
  end

  describe 'directory' do
    it { expect(subject).to have_field(:directory_url).of_type(String) }
    it { expect(subject).to have_field(:directory_token).of_type(String) }

    it 'should be off without an address' do
      subject.valid?
      expect(subject.directory?).to eq false
      expect(subject.directory_token).to be_nil
      expect(subject.directory_token_digest).to be_nil
    end

    it 'should make a token once an address is set, and keep it' do
      subject.directory_url = ' https://webmail.example.com/directory/export '
      subject.valid?
      token = subject.directory_token
      expect(subject.directory_url).to eq 'https://webmail.example.com/directory/export'
      expect(token).to match(/\A[A-Za-z0-9_-]{43}\z/)
      subject.valid?
      expect(subject.directory_token).to eq token
      expect(subject.directory_token_digest).to eq Digest::SHA256.hexdigest(token)
    end

    it 'should want the directory over https' do
      subject.directory_url = 'http://webmail.example.com/directory/export'
      subject.valid?
      expect(subject.errors[:directory_url]).not_to be_empty
    end

    it 'should hand the script the domains and where things are, never the token' do
      subject.domains = %w[example.com]
      subject.directory_url = 'https://webmail.example.com/directory/export'
      subject.valid?
      config = subject.directory_config
      expect(config).to include url: 'https://webmail.example.com/directory/export', domains: %w[example.com], uid: 5000,
                                token_file: '/etc/mail/directory/token', state_dir: '/var/vmail/.mail-directory'
      expect(config.to_json).not_to include subject.directory_token
      expect(config[:app_password_files]).to eq (1..5).map { |slot| "/etc/dovecot/app-passwords.#{slot}" }
      expect(config).to include shared_map_file: '/etc/dovecot/shared-mailboxes', shared_map_group: 'vmail'
    end

    it 'should name the place of the rule logins only where a member can change the rules of a shared mailbox' do
      subject.directory_url = 'https://webmail.example.com/directory/export'
      expect(subject.rule_logins?).to eq false
      expect(subject.directory_config[:rule_login_dir]).to eq nil

      subject.user_rules = true
      subject.oauth2_introspection_url = 'https://login.example.com/oauth/introspect'
      expect(subject.rule_logins?).to eq true
      expect(subject.directory_config).to include rule_login_dir: '/etc/dovecot/rule-logins/sieve', rule_login_group: 'dovecot'

      subject.directory_url = nil
      expect(subject.rule_logins?).to eq false
    end
  end

  describe 'notice that mail came' do
    it { expect(subject).to have_field(:notice_url).of_type(String) }
    it { expect(subject).to have_field(:notice_token).of_type(String) }

    it 'should be off without an address' do
      subject.valid?
      expect(subject.notice?).to eq false
      expect(subject.notice_token).to be_nil
      expect(subject.notice_token_digest).to be_nil
    end

    it 'should make a token once an address is set, and keep it' do
      subject.notice_url = ' https://webmail.example.com/push/mail '
      subject.valid?
      token = subject.notice_token
      expect(subject.notice_url).to eq 'https://webmail.example.com/push/mail'
      expect(subject.notice?).to eq true
      expect(token).to match(/\A[A-Za-z0-9_-]{43}\z/)
      subject.valid?
      expect(subject.notice_token).to eq token
      expect(subject.notice_token_digest).to eq Digest::SHA256.hexdigest(token)
    end

    it 'should have a token of its own, not the one of the directory' do
      subject.directory_url = 'https://webmail.example.com/directory/export'
      subject.notice_url = 'https://webmail.example.com/push/mail'
      subject.valid?
      expect(subject.notice_token).not_to eq subject.directory_token
    end

    it 'should want an https address that can stand in a script' do
      ['http://webmail.example.com/push/mail', 'https://webmail.example.com/a"b', 'https://webmail.example.com/a\\b', 'https://webmail.example.com/a b'].each do |url|
        subject.notice_url = url
        subject.valid?
        expect(subject.errors[:notice_url]).not_to be_empty, url
      end
    end
  end

  describe 'effective_hostname' do
    it { expect(subject.effective_hostname).to eq 'mail.example.com' }

    it 'should prefer the name set on the service' do
      subject.hostname = 'mx.example.com'
      expect(subject.effective_hostname).to eq 'mx.example.com'
    end

    it 'should be asked for when the guest has no name either' do
      allow(guest).to receive(:external_hostname).and_return ''
      expect(subject).not_to be_valid
      expect(subject.errors[:hostname]).to be_present
    end
  end

  describe 'lists' do
    it 'should take domains and mailboxes as text, in any case, once each' do
      subject.domains_string = "Example.com\nexample.org, example.com"
      subject.mailboxes_string = "Ada@Example.com ada@example.com\ngrace@example.org"
      subject.valid?
      expect(subject.domains).to eq %w[example.com example.org]
      expect(subject.mailboxes).to eq %w[ada@example.com grace@example.org]
      expect(subject.domains_string).to eq "example.com\nexample.org"
      expect(subject.mailboxes_string).to eq "ada@example.com\ngrace@example.org"
    end
  end

  describe 'validation' do
    it 'should refuse what is not a domain' do
      subject.domains = ['example.com', 'exa mple', 'example.com, $(reboot)']
      expect(subject).not_to be_valid
      expect(subject.errors[:domains].join).to include '$(reboot)'
    end

    it 'should refuse mailboxes that are no addresses' do
      ["ada", "a:b@example.com", "../etc@example.com", "ada@example.com:x", "a\nb@example.com:{PLAIN}x", ".ada@example.com", "ada.@example.com"].each do |address|
        subject.mailboxes = ['grace@example.com', address]
        subject.aliases = nil
        # a line break or a blank would split the entry: what is left must still be refused or harmless
        subject.valid?
        expect(subject.mailboxes - ['grace@example.com', 'b@example.com:{plain}x', 'a']).to all(satisfy { |m| subject.errors[:mailboxes].join.include?(m) }), address
        expect(subject).not_to be_valid, address
      end
    end

    it 'should refuse mailboxes outside the domains' do
      subject.mailboxes << 'eve@example.org'
      expect(subject).not_to be_valid
      expect(subject.errors[:mailboxes].join).to include 'eve@example.org'
    end

    it 'should refuse an alias without a target, outside the domains or named like a mailbox' do
      subject.aliases = "empty@example.com"
      expect(subject).not_to be_valid

      subject.aliases = "info@example.org ada@example.com"
      expect(subject).not_to be_valid

      subject.aliases = "ada@example.com grace@example.com"
      expect(subject).not_to be_valid
    end

    it 'should take an alias that leads to an address elsewhere' do
      subject.aliases = "extern@example.com somebody@example.org"
      expect(subject).to be_valid
    end

    it 'should refuse a password for an address that is no mailbox' do
      subject.password_hashes = { 'eve@example%2Ecom' => '{PBKDF2}$1$aa$1$bb' }
      expect(subject).not_to be_valid
      expect(subject.errors[:password_hashes].join).to include 'eve@example.com'
    end

    it 'should refuse an introspection URL that would break out of the configuration' do
      ['ftp://auth.example.com/userinfo', "https://auth.example.com/u\n}", 'https://auth.example.com/u # x', 'https://auth.example.com/u"'].each do |url|
        subject.oauth2_introspection_url = url
        expect(subject).not_to be_valid, url
      end
      subject.oauth2_introspection_url = 'https://auth.example.com/oauth/userinfo'
      expect(subject).to be_valid
    end

    it 'should refuse a relay host that is more than a host and a port' do
      subject.relay_host = "smtp.example.com:587\nmynetworks = 0.0.0.0/0"
      expect(subject).not_to be_valid
      subject.relay_host = '[smtp.example.com]:587'
      expect(subject).to be_valid
    end

    it 'should need a guest OS that ships Dovecot 2.4' do
      guest.os_version = 'debian-12'
      expect(subject).not_to be_valid
      expect(subject.errors[:base].join).to include 'debian-13'
    end
  end

  describe 'oauth2_ca' do
    it 'should take certificates and nothing else' do
      key = OpenSSL::PKey::RSA.generate(1024)
      cert = OpenSSL::X509::Certificate.new.tap do |c|
        c.subject = c.issuer = OpenSSL::X509::Name.parse('/CN=Test CA'); c.public_key = key.public_key
        c.serial = 1; c.not_before = Time.now; c.not_after = Time.now + 60; c.sign key, 'SHA256'
      end
      subject.oauth2_ca = cert.to_pem
      expect(subject).to be_valid
      subject.oauth2_ca = "ssl_client_require_valid_cert = no"
      expect(subject).not_to be_valid
      expect(subject.errors[:oauth2_ca]).to be_present
    end
  end

  describe 'oauth2?' do
    it { expect(subject.oauth2?).to eq false }

    it 'should be on with an introspection URL' do
      subject.oauth2_introspection_url = 'https://auth.example.com/oauth/userinfo'
      expect(subject.oauth2?).to eq true
    end
  end

  describe 'passwords' do
    it 'should keep a salted hash, not the password' do
      subject.set_password 'ada@example.com', 'correct horse'
      hash = subject.password_field('ada@example.com')

      expect(hash).to match(/\A\{PBKDF2\}\$1\$\h{32}\$100000\$\h{40}\z/)
      expect(subject.password_hashes.to_s).not_to include 'correct horse'
      expect(subject.password_hashes.keys).to eq ['ada@example%2Ecom']
      expect(subject).to be_valid
    end

    it 'should hash the same password differently each time' do
      subject.set_password 'ada@example.com', 'secret'
      first = subject.password_field('ada@example.com')
      subject.set_password 'ada@example.com', 'secret'
      expect(subject.password_field('ada@example.com')).not_to eq first
    end

    it 'should give a hash Dovecot can check (PBKDF2-HMAC-SHA1)' do
      subject.set_password 'ada@example.com', 'secret'
      _, salt, rounds, digest = subject.password_field('ada@example.com').sub('{PBKDF2}', '').split('$').reject(&:blank?)
      expect(OpenSSL::PKCS5.pbkdf2_hmac_sha1('secret', salt, rounds.to_i, 20).unpack1('H*')).to eq digest
    end

    it 'should give a mailbox without a password a field no password fits' do
      expect(subject.password_field('grace@example.com')).to eq '{CRYPT}*'
    end

    it 'should take the password away again' do
      subject.set_password 'ada@example.com', 'secret'
      subject.set_password 'ada@example.com', ''
      expect(subject.password_hashes).to eq({})
    end

    it 'should not hand a stored value with a colon or a line break to the user file' do
      subject.password_hashes = { 'ada@example%2Ecom' => "{PLAIN}x:0:0::/root::\nroot@example.com:{PLAIN}x" }
      expect(subject.password_field('ada@example.com')).to eq '{CRYPT}*'
    end
  end

  describe 'mailbox_home' do
    it { expect(subject.mailbox_home('ada@example.com')).to eq '/var/vmail/example.com/ada' }
  end

  describe 'alias_targets' do
    it 'should read one alias a line, with commas, blanks or a colon' do
      subject.aliases = "# team\nInfo@example.com: ada@example.com, grace@example.com\n\npostmaster@example.com ada@example.com"
      expect(subject.alias_targets).to eq(
        'info@example.com' => %w[ada@example.com grace@example.com],
        'postmaster@example.com' => %w[ada@example.com]
      )
    end
  end

  describe 'sender_logins' do
    it 'should let a mailbox send under its own address and under the aliases that lead to it' do
      subject.aliases = "info@example.com ada@example.com, grace@example.com\nboss@example.com ada@example.com\nextern@example.com somebody@example.org"
      expect(subject.sender_logins).to eq(
        'ada@example.com' => %w[ada@example.com],
        'grace@example.com' => %w[grace@example.com],
        'info@example.com' => %w[ada@example.com grace@example.com],
        'boss@example.com' => %w[ada@example.com]
      )
    end

    it 'should follow an alias of an alias and survive a loop' do
      subject.aliases = "team@example.com info@example.com\ninfo@example.com grace@example.com\na@example.com b@example.com\nb@example.com a@example.com"
      expect(subject.sender_logins['team@example.com']).to eq %w[grace@example.com]
      expect(subject.sender_logins).not_to have_key 'a@example.com'
    end
  end

  describe 'postmaster_address' do
    it { expect(subject.postmaster_address).to eq 'postmaster@example.com' }
  end

  describe 'service_status' do
    before do
      allow(guest).to receive(:private_address).and_return '10.42.0.7'
      allow(guest).to receive(:exec).and_return [false, '']
    end

    it 'should be healthy when both ports answer' do
      allow(subject).to receive(:monitoring_tcp_open?).and_return true
      expect(subject.service_status).to eq(healthy: true, 'storage' => { 'volume' => false, 'backups' => false })
      expect(subject.ready?).to eq true
    end

    it 'should name the port that does not answer' do
      allow(subject).to receive(:monitoring_tcp_open?).with('10.42.0.7', 993).and_return true
      allow(subject).to receive(:monitoring_tcp_open?).with('10.42.0.7', 25).and_return false
      expect(guest).not_to receive(:exec)
      status = subject.service_status
      expect(status).to include(key: :not_reachable, severity: :critical)
      expect(status[:error]).to eq 'No answer on smtp (25)'
      expect(subject.ready?).to eq false
    end

    it 'should add what the guest says about its mail and what was found about its address' do
      allow(subject).to receive(:monitoring_tcp_open?).and_return true
      allow(subject).to receive(:guest_status).and_return('queue' => { 'size' => 2 })
      subject.reputation = { 'confirmed' => true, 'listed' => [] }
      allow(subject).to receive(:storage_status).and_return('storage' => { 'volume' => true, 'backups' => true })
      expect(subject.service_status).to eq(healthy: true, 'queue' => { 'size' => 2 }, 'reputation' => { 'confirmed' => true, 'listed' => [] }, 'storage' => { 'volume' => true, 'backups' => true })
    end

    it 'should say whether the mail lies on a volume of its own, and whether that has backups' do
      expect(subject.storage_status).to eq('storage' => { 'volume' => false, 'backups' => false })
      guest.lxd_custom_volumes.build mount_point: 'var/lib/redis', has_backups: true
      expect(subject.storage_status).to eq('storage' => { 'volume' => false, 'backups' => false })
      volume = guest.lxd_custom_volumes.build mount_point: 'var/vmail'
      expect(subject.storage_status).to eq('storage' => { 'volume' => true, 'backups' => false })
      volume.has_backups = true
      expect(subject.storage_status).to eq('storage' => { 'volume' => true, 'backups' => true })
    end
  end

  describe 'units' do
    it { expect(subject.units).to eq %w[dovecot postfix redis-server rspamd unbound postfix-mta-sts-resolver fail2ban] }

    it 'should leave fail2ban out without the login ban' do
      subject.login_ban = false
      expect(subject.units).to eq %w[dovecot postfix redis-server rspamd unbound postfix-mta-sts-resolver]
    end

    it 'should be the two daemons alone without the filter' do
      subject.spam_filter = false
      expect(subject.units).to eq %w[dovecot postfix unbound postfix-mta-sts-resolver fail2ban]
    end

    it 'should leave out the resolver and the daemon of the TLS policies where they are off' do
      subject.local_resolver = false
      subject.verify_tls = false
      expect(subject.units).to eq %w[dovecot postfix redis-server rspamd fail2ban]
    end

    it 'should look up no TLS policies for mail that goes to a relay' do
      subject.relay_host = '[relay.example.net]:587'
      expect(subject.units).not_to include 'postfix-mta-sts-resolver'
    end

    it 'should add ClamAV and its updater with the virus scan' do
      subject.virus_scan = true
      expect(subject.units).to eq %w[dovecot postfix redis-server rspamd clamav-freshclam clamav-daemon unbound postfix-mta-sts-resolver fail2ban]
    end
  end

  describe 'guest_status' do
    let(:answer) do
      <<~OUT
        queue=7
        queue_deferred=5
        queue_oldest=3600
        unit_dovecot=active
        unit_postfix=active
        unit_redis-server=active
        unit_rspamd=failed
        unit_unbound=active
        unit_postfix-mta-sts-resolver=active
        unit_fail2ban=active
        filter=0
        filter_scanned=120
        filter_learned=4
        signatures_age=90000
        certificate_days=41
        probe_age=540
        dmarc_reports=3
        dmarc_messages=52
        dmarc_failed=7
        tls_reports=1
        tls_sessions=32
        tls_failed=2
      OUT
    end

    it 'should ask the guest with one command that names the units and reads no mail' do
      expect(guest).to receive(:exec) do |command|
        expect(command).to start_with 'sh -c '
        script = Shellwords.split(command).last
        expect(script).to start_with "UNITS=dovecot\\ postfix\\ redis-server\\ rspamd\\ unbound\\ postfix-mta-sts-resolver\\ fail2ban; CERT=/etc/mail/tls/mail.crt; PROBE=/var/spool/mail-probe; REPORTS=/usr/local/sbin/mail-reports\n"
        expect(script).not_to match(/vmail|doveadm|postcat/)
        [true, answer]
      end
      subject.guest_status
    end

    it 'should read queue, units, filter, certificate and the delivery probe' do
      allow(guest).to receive(:exec).and_return [true, answer]
      expect(subject.guest_status).to eq(
        'queue' => { 'size' => 7, 'deferred' => 5, 'oldest' => 3600 },
        'units_down' => %w[rspamd],
        'filter' => { 'up' => false, 'scanned' => 120, 'learned' => 4 },
        'certificate_days' => 41,
        'probe_age' => 540,
        'reports' => { 'dmarc_reports' => 3, 'dmarc_messages' => 52, 'dmarc_failed' => 7, 'tls_reports' => 1, 'tls_sessions' => 32, 'tls_failed' => 2 }
      )
    end

    it 'should say that the certificate of Let\'s Encrypt is still awaited while the server shows its own' do
      allow(guest).to receive(:exec).and_return [true, answer + "certificate_own=1\n"]
      expect(subject.guest_status).not_to have_key 'certificate_waiting'
      subject.ssl_certbot = true
      expect(subject.guest_status['certificate_waiting']).to eq true
      allow(guest).to receive(:exec).and_return [true, answer]
      expect(subject.guest_status['certificate_waiting']).to eq false
    end

    it 'should read the age of the signatures with the virus scan only' do
      subject.virus_scan = true
      allow(guest).to receive(:exec).and_return [true, answer]
      status = subject.guest_status
      expect(status['signatures_age']).to eq 90_000
      expect(status['units_down']).to eq %w[rspamd clamav-freshclam clamav-daemon]
    end

    it 'should say nothing of the filter without it' do
      subject.spam_filter = false
      allow(guest).to receive(:exec).and_return [true, answer]
      expect(subject.guest_status.keys).not_to include 'filter'
    end

    it 'should be empty when the guest cannot be asked' do
      allow(guest).to receive(:exec).and_return [false, 'no such container']
      expect(subject.guest_status).to eq({})
      allow(guest).to receive(:exec).and_raise 'ssh gone'
      expect(subject.guest_status).to eq({})
    end
  end

  describe 'the name and the block lists of the sending address' do
    let(:resolver) { double 'resolver' }

    before do
      allow(guest).to receive(:external_address).and_return '203.0.113.7'
      allow(resolver).to receive(:getaddresses).and_return []
      allow(subject).to receive(:set) { |values| subject.assign_attributes values }
    end

    it { expect(subject).to have_field(:reputation_checked_at).of_type(Time) }
    it { expect(subject).to have_field(:reputation).of_type(Hash).with_default_value_of({}) }
    it { expect(CloudModel.config.mail_blocklists).to include 'zen.spamhaus.org' }

    it 'should have no sending address behind a relay host or without an external address' do
      expect(subject.sending_address).to eq '203.0.113.7'
      subject.relay_host = 'smtp.example.net'
      expect(subject.sending_address).to eq nil
      expect(subject.reputation_due?).to eq false
      subject.relay_host = nil
      allow(guest).to receive(:external_address).and_return nil
      expect(subject.sending_address).to eq nil
    end

    it 'should be due once a day' do
      now = Time.utc(2026, 12, 22, 12)
      expect(subject.reputation_due?(now: now)).to eq true
      subject.reputation_checked_at = now - 23.hours
      expect(subject.reputation_due?(now: now)).to eq false
      subject.reputation_checked_at = now - 24.hours
      expect(subject.reputation_due?(now: now)).to eq true
    end

    it 'should find the address confirmed when its name is the name of the server and leads back' do
      now = Time.utc(2026, 12, 22, 12)
      allow(resolver).to receive(:getnames).with('203.0.113.7').and_return [Resolv::DNS::Name.create('Mail.Example.com.')]
      allow(resolver).to receive(:getaddresses).with('mail.example.com').and_return [Resolv::IPv4.create('203.0.113.7')]
      expect(subject.check_reputation!(now: now, resolver: resolver)).to eq('reverse_name' => 'mail.example.com', 'confirmed' => true, 'listed' => [])
      expect(subject.reputation_checked_at).to eq now
      expect(subject.reputation).to eq('reverse_name' => 'mail.example.com', 'confirmed' => true, 'listed' => [])
    end

    it 'should not find it confirmed under another name, without a name, or when the name leads elsewhere' do
      allow(resolver).to receive(:getnames).and_return [Resolv::DNS::Name.create('static.203.0.113.7.provider.example.')]
      expect(subject.check_reputation!(resolver: resolver)).to include('reverse_name' => 'static.203.0.113.7.provider.example', 'confirmed' => false)
      allow(resolver).to receive(:getnames).and_return []
      expect(subject.check_reputation!(resolver: resolver)).to include('reverse_name' => nil, 'confirmed' => false)
      allow(resolver).to receive(:getnames).and_return [Resolv::DNS::Name.create('mail.example.com.')]
      allow(resolver).to receive(:getaddresses).with('mail.example.com').and_return [Resolv::IPv4.create('203.0.113.8')]
      expect(subject.check_reputation!(resolver: resolver)).to include('confirmed' => false)
    end

    it 'should name the block lists that list the address, and take a refusal of the asker for no answer' do
      allow(resolver).to receive(:getnames).and_return []
      allow(resolver).to receive(:getaddresses).with('7.113.0.203.bl.spamcop.net').and_return [Resolv::IPv4.create('127.0.0.2')]
      allow(resolver).to receive(:getaddresses).with('7.113.0.203.zen.spamhaus.org').and_return [Resolv::IPv4.create('127.255.255.254')]
      expect(subject.check_reputation!(resolver: resolver)['listed']).to eq %w[bl.spamcop.net]
    end
  end

  describe 'update_crt' do
    let(:host) { double CloudModel::Host, lxc_bin: 'lxc' }

    it 'should do nothing without a certificate' do
      expect(guest).not_to receive(:host)
      subject.update_crt
    end

    it 'should push the certificate and reload both daemons' do
      cert = CloudModel::Certificate.new name: 'mail', crt: "CRT 'x'"
      allow(subject).to receive(:ssl_cert).and_return cert
      allow(guest).to receive(:host).and_return host
      allow(guest).to receive(:current_lxd_container).and_return double(name: 'mail06-1')
      expect(host).to receive(:exec!).with(%r{\Aecho CRT\\ \\'x\\' \| lxc file push - mail06-1/etc/mail/tls/mail\.crt\z}, anything)
      expect(host).to receive(:exec!).with(/lxc exec mail06-1 -- sh -c 'systemctl reload dovecot && systemctl reload postfix'/, anything)
      subject.update_crt
    end
  end

  describe 'certificate from Let\'s Encrypt' do
    subject { CloudModel::Services::Mail.new hostname: 'mail.example.com', domains: %w[example.com] }
    let(:nginx) { CloudModel::Services::Nginx.new ssl_supported: true, ssl_certbot: true }

    before do
      allow(guest).to receive(:external_hostname).and_return 'web.example.com'
      allow(guest).to receive(:external_alt_names).and_return %w[Mail.example.com]
      allow(guest).to receive(:services).and_return [subject, nginx]
    end

    it { expect(subject).to have_field(:ssl_certbot).of_type(Mongoid::Boolean).with_default_value_of(false) }

    it 'should take the certificate certbot keeps under the name of the guest' do
      expect(subject.certbot_live_dir).to eq '/etc/letsencrypt/live/web.example.com'
    end

    it 'should be fine beside a web server with Let\'s Encrypt when the guest carries the name of the mail server' do
      subject.ssl_certbot = true
      subject.valid?
      expect(subject.errors[:ssl_certbot]).to be_empty
    end

    it 'should need the web server that asks for the certificate' do
      subject.ssl_certbot = true
      nginx.ssl_certbot = false
      subject.valid?
      expect(subject.errors[:ssl_certbot]).to eq ["needs a web server with Let's Encrypt on the guest: that one asks for the certificate"]
      allow(guest).to receive(:services).and_return [subject]
      subject.valid?
      expect(subject.errors[:ssl_certbot]).to eq ["needs a web server with Let's Encrypt on the guest: that one asks for the certificate"]
    end

    it 'should need its name among the names of the guest' do
      subject.ssl_certbot = true
      allow(guest).to receive(:external_alt_names).and_return %w[other.example.com]
      subject.valid?
      expect(subject.errors[:ssl_certbot]).to eq ['needs mail.example.com as a name of the guest: the certificate holds the names of the guest only']
    end

    it 'should drop a chosen certificate and leave renewals to the guest' do
      subject.ssl_cert_id = BSON::ObjectId.new
      subject.ssl_certbot = true
      subject.valid?
      expect(subject.ssl_cert_id).to be_nil
      expect(guest).not_to receive(:host)
      subject.update_crt
    end
  end

  describe 'tls policy and client setup' do
    subject { CloudModel::Services::Mail.new hostname: 'mail.example.com', domains: %w[example.com example.org] }
    let(:nginx) { CloudModel::Services::Nginx.new }

    before do
      allow(guest).to receive(:external_hostname).and_return 'web.example.com'
      allow(guest).to receive(:services).and_return [subject, nginx]
    end

    it { expect(subject).to have_field(:tls_policy).of_type(String).with_default_value_of(nil) }
    it { expect(subject).to have_field(:client_setup).of_type(Mongoid::Boolean).with_default_value_of(false) }
    it { expect(subject).to have_field(:client_token_login).of_type(Mongoid::Boolean).with_default_value_of(false) }
    it { expect(subject).to have_field(:groupware_url).of_type(String).with_default_value_of(nil) }

    it 'should take the login by token into the settings only with the settings and the tokens' do
      subject.client_token_login = true
      subject.valid?
      expect(subject.errors[:client_token_login]).to eq ['needs the settings for mail programs', 'needs the login by token']

      subject.client_setup = true
      subject.oauth2_introspection_url = 'https://login.example.com/oauth/introspect'
      subject.valid?
      expect(subject.errors[:client_token_login]).to be_empty
    end

    it 'should take the root of a groupware server over TLS and nothing else' do
      ['https://cloud.example.com/remote.php/dav', 'https://cloud.example.com:8443/dav/', 'https://cloud.example.com', nil, ''].each do |url|
        subject.groupware_url = url
        subject.valid?
        expect(subject.errors[:groupware_url]).to be_empty, url.inspect
      end
      ['http://cloud.example.com/dav', 'https://cloud.example.com/dav?x=1', 'https://cloud.example.com/a b', 'cloud.example.com'].each do |url|
        subject.groupware_url = url
        subject.valid?
        expect(subject.errors[:groupware_url]).not_to be_empty, url
      end
    end

    it 'should publish where address books and calendars are, per domain, only when told' do
      subject.domains = %w[example.com example.org]
      expect(subject.dns_records.map { |r| r[:name] }.grep(/dav/)).to be_empty

      subject.groupware_url = 'https://Cloud.example.com/remote.php/dav'
      records = subject.dns_records
      expect(records).to include(name: '_carddavs._tcp.example.com', type: 'SRV', value: '0 1 443 cloud.example.com.')
      expect(records).to include(name: '_carddavs._tcp.example.com', type: 'TXT', value: 'path=/remote.php/dav')
      expect(records).to include(name: '_caldavs._tcp.example.org', type: 'SRV', value: '0 1 443 cloud.example.com.')
      expect(records).to include(name: '_caldavs._tcp.example.org', type: 'TXT', value: 'path=/remote.php/dav')

      subject.groupware_url = 'https://cloud.example.com:8443'
      expect(subject.dns_records).to include(name: '_caldavs._tcp.example.com', type: 'SRV', value: '0 1 8443 cloud.example.com.')
      expect(subject.dns_records).to include(name: '_caldavs._tcp.example.com', type: 'TXT', value: 'path=/')
    end

    it 'should answer nothing over the web and publish no records by default' do
      expect(subject.web_answers?).to eq false
      expect(subject.web_hostnames).to eq []
      expect(subject.dns_records.map { |r| r[:type] }.uniq.sort).to eq %w[MX TXT]
    end

    it 'should know the modes of a policy only' do
      subject.tls_policy = 'enforce'
      subject.valid?
      expect(subject.errors[:tls_policy]).to be_empty
      subject.tls_policy = 'none'
      subject.valid?
      expect(subject.errors[:tls_policy]).not_to be_empty
    end

    it 'should write the policy for the name the MX records point to, kept a day while tried and a week when it holds' do
      subject.tls_policy = 'testing'
      expect(subject.tls_policy_text).to eq "version: STSv1\r\nmode: testing\r\nmx: mail.example.com\r\nmax_age: 86400\r\n"
      subject.tls_policy = 'enforce'
      expect(subject.tls_policy_text).to eq "version: STSv1\r\nmode: enforce\r\nmx: mail.example.com\r\nmax_age: 604800\r\n"
    end

    it 'should name the policy by its text, so a change makes others fetch it again' do
      subject.tls_policy = 'testing'
      testing = subject.tls_policy_id
      expect(testing).to match(/\A[0-9a-f]{20}\z/)
      expect(subject.tls_policy_id).to eq testing
      subject.tls_policy = 'enforce'
      expect(subject.tls_policy_id).not_to eq testing
    end

    it 'should publish the policy record and lead its name to the web server of the guest' do
      subject.tls_policy = 'enforce'
      records = subject.dns_records
      expect(records).to include(name: '_mta-sts.example.com', type: 'TXT', value: "v=STSv1; id=#{subject.tls_policy_id}")
      expect(records).to include(name: 'mta-sts.example.org', type: 'CNAME', value: 'web.example.com.')
      expect(subject.web_hostnames).to eq %w[mta-sts.example.com mta-sts.example.org]
      expect(records.map { |r| r[:type] }).not_to include 'SRV'
    end

    it 'should publish where mail programs find the settings' do
      subject.client_setup = true
      records = subject.dns_records
      expect(records).to include(name: 'autoconfig.example.com', type: 'CNAME', value: 'web.example.com.')
      expect(records).to include(name: 'autodiscover.example.org', type: 'CNAME', value: 'web.example.com.')
      expect(records).to include(name: '_autodiscover._tcp.example.com', type: 'SRV', value: '0 0 443 web.example.com.')
      expect(records).to include(name: '_imaps._tcp.example.com', type: 'SRV', value: '0 1 993 mail.example.com.')
      expect(records).to include(name: '_submissions._tcp.example.com', type: 'SRV', value: '0 1 465 mail.example.com.')
      expect(records).to include(name: '_submission._tcp.example.com', type: 'SRV', value: '0 2 587 mail.example.com.')
      expect(subject.web_hostnames).to eq %w[autoconfig.example.com autodiscover.example.com autoconfig.example.org autodiscover.example.org]
    end

    it 'should lead the names to the mail server itself where the guest has no name of its own' do
      allow(guest).to receive(:external_hostname).and_return nil
      subject.tls_policy = 'testing'
      expect(subject.dns_records).to include(name: 'mta-sts.example.com', type: 'CNAME', value: 'mail.example.com.')
    end

    context 'with the web server of another guest' do
      let(:web_guest) { CloudModel::Guest.new name: 'web06', external_alt_names: %w[mta-sts.example.com Autoconfig.example.com] }

      before do
        allow(web_guest).to receive(:external_hostname).and_return 'answers.example.net'
        allow(subject).to receive(:web_guest).and_return web_guest
      end

      it 'should lead the names there' do
        subject.tls_policy = 'testing'
        subject.client_setup = true
        records = subject.dns_records
        expect(records).to include(name: 'mta-sts.example.org', type: 'CNAME', value: 'answers.example.net.')
        expect(records).to include(name: 'autodiscover.example.com', type: 'CNAME', value: 'answers.example.net.')
        expect(records).to include(name: '_autodiscover._tcp.example.com', type: 'SRV', value: '0 0 443 answers.example.net.')
        expect(records).to include(name: '_imaps._tcp.example.com', type: 'SRV', value: '0 1 993 mail.example.com.')
      end

      it 'should write no CNAME for a name that guest carries itself, which has its address records already' do
        subject.tls_policy = 'testing'
        subject.client_setup = true
        names = subject.dns_records.select { |r| r[:type] == 'CNAME' }.map { |r| r[:name] }
        expect(names).to eq %w[autodiscover.example.com mta-sts.example.org autoconfig.example.org autodiscover.example.org]
        expect(subject.dns_records).to include(name: '_mta-sts.example.com', type: 'TXT', value: "v=STSv1; id=#{subject.tls_policy_id}")
      end

      it 'should not answer on its own guest' do
        subject.tls_policy = 'testing'
        expect(subject.web_answers_here?).to eq false
      end
    end

    it 'should answer on its own guest where that has the web server' do
      expect(subject.web_answers_here?).to eq false
      subject.client_setup = true
      expect(subject.web_guest).to eq guest
      expect(subject.web_answers_here?).to eq true
    end

    it 'should find the guest whose web server names this one, before its own' do
      mail_guest = Factory(:guest)
      mail = mail_guest.services.build({ domains: %w[example.com], hostname: 'mail.example.com', tls_policy: 'testing' }, CloudModel::Services::Mail)
      expect(mail.web_guest).to be_nil
      mail.valid?
      expect(mail.errors[:tls_policy]).to eq ['needs a web server: on the guest, or on another guest that answers for this one']

      other = Factory(:guest)
      web = other.services.build({ name: 'web', ssl_supported: false, mail_answers_guest_id: mail_guest.id }, CloudModel::Services::Nginx)
      web.save!(validate: false)
      expect(mail.web_guest).to eq other
      mail.valid?
      expect(mail.errors[:tls_policy]).to be_empty

      mail_guest.services.build({ name: 'own', ssl_supported: false }, CloudModel::Services::Nginx)
      expect(mail.own_web_server?).to eq true
      expect(mail.web_guest).to eq other
      expect(mail.web_answers_here?).to eq false
    end

    it 'should need a web server on the guest for either' do
      allow(guest).to receive(:services).and_return [subject]
      subject.valid?
      expect(subject.errors[:tls_policy] + subject.errors[:client_setup]).to be_empty
      subject.tls_policy = 'testing'
      subject.client_setup = true
      subject.valid?
      expect(subject.errors[:tls_policy]).to eq ['needs a web server: on the guest, or on another guest that answers for this one']
      expect(subject.errors[:client_setup]).to eq ['needs a web server: on the guest, or on another guest that answers for this one']
      allow(guest).to receive(:services).and_return [subject, nginx]
      subject.valid?
      expect(subject.errors[:tls_policy] + subject.errors[:client_setup]).to be_empty
    end

    it 'should tell the domains whose policy is not served as written' do
      subject.tls_policy = 'enforce'
      served = { 'example.com' => subject.tls_policy_text, 'example.org' => "version: STSv1\r\nmode: testing\r\n" }
      expect(subject.tls_policy_failures(fetcher: ->(domain) { served[domain] })).to eq %w[example.org]
      expect(subject.tls_policy_failures(fetcher: ->(_) { raise OpenSSL::SSL::SSLError, 'certificate verify failed' })).to eq %w[example.com example.org]
      expect(subject.tls_policy_failures(fetcher: ->(_) { nil })).to eq %w[example.com example.org]
    end

    it 'should look at the policy with the reputation, and only with a policy' do
      allow(subject).to receive(:sending_address).and_return '203.0.113.7'
      allow(subject).to receive(:set)
      resolver = double 'resolver', getnames: [], getaddresses: []
      expect(subject.check_reputation!(resolver: resolver, policy_fetcher: ->(_) { raise 'not asked' })).not_to have_key 'policy_failed'
      subject.tls_policy = 'testing'
      expect(subject.check_reputation!(resolver: resolver, policy_fetcher: ->(_) { subject.tls_policy_text })['policy_failed']).to eq []
    end
  end

  describe 'network' do
    it { expect(subject).to have_field(:local_resolver).of_type(Mongoid::Boolean).with_default_value_of(true) }
    it { expect(subject).to have_field(:screening).of_type(Mongoid::Boolean).with_default_value_of(true) }
    it { expect(subject).to have_field(:screening_lists).of_type(Array) }
    it { expect(subject).to have_field(:verify_tls).of_type(Mongoid::Boolean).with_default_value_of(true) }

    it 'should ask lists by the answers that mean a listing, each service with a list of its own' do
      expect(subject.screening_lists).to eq ['zen.spamhaus.org=127.0.0.[2..11]*2', 'bl.spamcop.net=127.0.0.2', 'psbl.surriel.com=127.0.0.2']
      subject.screening_lists << 'bl.example.net'
      expect(CloudModel::Services::Mail.new.screening_lists.size).to eq 3
    end

    it 'should take block lists in the notation of Postfix and nothing else' do
      subject.screening_lists = ['key123.zen.dq.spamhaus.net=127.0.0.[2..11]*2', 'bl.example.net', 'list.example.org=127.0.0.2', 'good.example.org*-1']
      subject.valid?
      expect(subject.errors[:screening_lists]).to be_empty
      subject.screening_lists = ['bl.example.net, permit', 'bl.example.org']
      subject.valid?
      expect(subject.errors[:screening_lists]).to eq ['holds what is no block list: bl.example.net, permit']
    end

    it 'should follow DANE with a resolver of its own only, and check nothing on the way to a relay' do
      expect(subject.verify_tls?).to eq true
      expect(subject.dane?).to eq true
      subject.local_resolver = false
      expect(subject.verify_tls?).to eq true
      expect(subject.dane?).to eq false
      subject.local_resolver = true
      subject.relay_host = '[relay.example.net]:587'
      expect(subject.verify_tls?).to eq false
      expect(subject.dane?).to eq false
    end

    it 'should ask the resolver of the guest first and keep the configured ones behind it' do
      allow(CloudModel.config).to receive(:dns_servers).and_return %w[192.0.2.53 198.51.100.53]
      expect(subject.resolv_conf.lines.reject { |line| line.start_with?('#') }).to eq ["nameserver 127.0.0.1\n", "nameserver 192.0.2.53\n", "nameserver 198.51.100.53\n", "options edns0 trust-ad timeout:2\n"]
    end
  end

  describe 'what mail may carry' do
    it { expect(subject).to have_field(:extra_signatures).of_type(Mongoid::Boolean).with_default_value_of(false) }
    it { expect(subject).to have_field(:macro_alert).of_type(Mongoid::Boolean).with_default_value_of(true) }
    it { expect(subject).to have_field(:blocked_attachments).of_type(Array) }

    it 'should fetch extra signatures and look for macros with the virus scan only' do
      subject.extra_signatures = true
      expect(subject.extra_signatures?).to eq false
      expect(subject.macro_alert?).to eq false
      subject.virus_scan = true
      expect(subject.extra_signatures?).to eq true
      expect(subject.macro_alert?).to eq true
      subject.spam_filter = false
      expect(subject.extra_signatures?).to eq false
      expect(subject.macro_alert?).to eq false
    end

    it 'should block what runs on a double click by default, each service with a list of its own' do
      expect(subject.blocked_extensions).to include('exe', 'scr', 'js', 'vbs', 'lnk', 'iso')
      expect(subject.blocked_extensions).not_to include('pdf', 'zip', 'docx', 'docm', 'xlsm')
      subject.blocked_attachments << 'zip'
      expect(CloudModel::Services::Mail.new.blocked_extensions).not_to include 'zip'
    end

    it 'should take extensions as people write them and nothing that is none' do
      subject.blocked_attachments = ['.EXE', 'scr', '', 'exe']
      expect(subject.blocked_extensions).to eq %w[exe scr]
      subject.valid?
      expect(subject.errors[:blocked_attachments]).to be_empty
      subject.blocked_attachments = ['exe', '"] = true, os.execute("x")']
      subject.valid?
      expect(subject.errors[:blocked_attachments].first).to start_with 'holds what is no file extension'
    end
  end

  describe 'lists as text' do
    it 'should take the block lists as lines and give them back as lines' do
      subject.screening_lists_string = "zen.example.net=127.0.0.[2..11]*2\n bl.example.org ,\n"
      expect(subject.screening_lists).to eq ['zen.example.net=127.0.0.[2..11]*2', 'bl.example.org']
      expect(subject.screening_lists_string).to eq "zen.example.net=127.0.0.[2..11]*2\nbl.example.org"
      subject.screening_lists_string = ''
      expect(subject.screening_lists).to eq []
    end

    it 'should take the blocked extensions however they are separated and give them back on a line' do
      subject.blocked_attachments_string = ".EXE, scr\njs"
      expect(subject.blocked_attachments).to eq %w[.EXE scr js]
      expect(subject.blocked_attachments_string).to eq 'exe scr js'
      subject.blocked_attachments_string = ' '
      expect(subject.blocked_attachments).to eq []
    end
  end
end
