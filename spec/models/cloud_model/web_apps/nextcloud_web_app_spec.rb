require 'spec_helper'

describe CloudModel::WebApps::NextcloudWebApp do
  it { expect(subject).to be_a CloudModel::WebApp }

  it { expect(subject).to have_field(:nextcloud_version).of_type(String) }
  it { expect(subject).to have_field(:admin_user).of_type(String).with_default_value_of('admin') }
  it { expect(subject).to have_field(:apps).of_type(Array).with_default_value_of([]) }
  it { expect(subject).to have_field(:oidc_uid_claim).of_type(String).with_default_value_of('sub') }
  it { expect(subject).to have_field(:oidc_unique_uid).of_type(Mongoid::Boolean).with_default_value_of(true) }
  it { expect(subject).to have_field(:oidc_auto_provision).of_type(Mongoid::Boolean).with_default_value_of(true) }
  it { expect(subject).to have_field(:oidc_bearer).of_type(Mongoid::Boolean).with_default_value_of(false) }

  it { expect(subject).to have_field(:oidc_local_login).of_type(Mongoid::Boolean).with_default_value_of(true) }

  describe 'secrets' do
    it 'generates the database and the administrator password on create' do
      app = described_class.create! name: 'Cloud'
      expect(app.mysql_passwd).to match(/\A[a-zA-Z0-9]{16}\z/)
      expect(app.admin_passwd).to match(/\A[a-zA-Z0-9]{24}\z/)
    end

    it 'keeps an administrator password that was given' do
      expect(described_class.create!(name: 'Cloud', admin_passwd: 'given').admin_passwd).to eq 'given'
    end
  end

  describe 'validations' do
    it 'takes a release number and nothing else as version' do
      expect(described_class.new(nextcloud_version: '34.0.5')).to be_valid
      expect(described_class.new(nextcloud_version: '')).to be_valid
      expect(described_class.new(nextcloud_version: 'latest; rm -rf /')).not_to be_valid
    end

    it 'refuses database identifiers that would need escaping' do
      expect(described_class.new(mysql_database: 'next`cloud')).not_to be_valid
      expect(described_class.new(mysql_user: "next'cloud")).not_to be_valid
    end

    it 'takes app ids only' do
      expect(described_class.new(apps: %w[calendar files_pdfviewer])).to be_valid
      expect(described_class.new(apps: ['calendar; reboot'])).not_to be_valid
    end

    it 'wants the provider complete or absent' do
      expect(described_class.new(oidc_client_id: 'cloud')).not_to be_valid
      expect(described_class.new(oidc_auto_discovery_url: 'https://auth.example.com/.well-known/openid-configuration')).not_to be_valid
      expect(described_class.new(oidc_client_id: 'cloud', oidc_auto_discovery_url: 'https://auth.example.com/.well-known/openid-configuration')).to be_valid
    end

    it 'wants the discovery over https' do
      expect(described_class.new(oidc_client_id: 'cloud', oidc_auto_discovery_url: 'http://auth.example.com/.well-known/openid-configuration')).not_to be_valid
    end
  end

  describe 'mail' do
    it 'sends through the server named, from an address' do
      expect(subject).to have_field(:smtp_host).of_type(String)
      expect(subject).to have_field(:smtp_port).of_type(Integer).with_default_value_of(587)
      expect(described_class.new(name: 'Cloud').mailer_smtp?).to be false
      expect(described_class.new(name: 'Cloud', smtp_host: 'mail.example.com', mail_from: 'cloud@example.com').mailer_smtp?).to be true
    end

    it 'wants an address to send from once a server is named' do
      app = described_class.new(name: 'Cloud', smtp_host: 'mail.example.com')
      expect(app).not_to be_valid
      expect(app.errors[:mail_from]).to be_present
      app.mail_from = 'not an address'
      expect(app).not_to be_valid
      app.mail_from = 'cloud@example.com'
      expect(app).to be_valid
    end

    it 'takes a host name and a port, nothing a shell or a URL would read otherwise' do
      app = described_class.new(name: 'Cloud', mail_from: 'cloud@example.com')
      ['mail.example.com; id', 'smtp://mail.example.com', 'mail example'].each do |host|
        app.smtp_host = host
        expect(app).not_to be_valid, host
      end
      app.smtp_host = 'mail.example.com'
      app.smtp_port = 70_000
      expect(app).not_to be_valid
    end

    it 'wants the password of a login' do
      app = described_class.new(name: 'Cloud', smtp_host: 'mail.example.com', mail_from: 'cloud@example.com', smtp_user: 'cloud@example.com')
      expect(app).not_to be_valid
      expect(app.errors[:smtp_password]).to be_present
      app.smtp_password = 'secret'
      expect(app).to be_valid
    end

    it 'takes its settings from a form' do
      expect(subject.additional_allowed_params).to include(:smtp_host, :smtp_port, :smtp_user, :smtp_password, :mail_from)
    end
  end

  describe '#apps=' do
    it 'takes a list separated by commas or white space' do
      expect(described_class.new(apps: "calendar, contacts\nnotes calendar").apps).to eq %w[calendar contacts notes]
    end
  end

  describe '#effective_nextcloud_version' do
    it 'is the default release without a version' do
      expect(subject.effective_nextcloud_version).to eq described_class::NEXTCLOUD_VERSION
    end

    it 'is the version of the instance' do
      expect(described_class.new(nextcloud_version: '34.0.5').effective_nextcloud_version).to eq '34.0.5'
    end
  end

  describe '#effective_apps' do
    it 'adds user_oidc when a provider is configured' do
      app = described_class.new(apps: %w[calendar], oidc_client_id: 'cloud', oidc_auto_discovery_url: 'https://auth.example.com/.well-known/openid-configuration')
      expect(app.effective_apps).to eq %w[calendar user_oidc]
    end

    it 'is the list of the instance without a provider' do
      expect(described_class.new(apps: %w[calendar]).effective_apps).to eq %w[calendar]
    end
  end

  describe '#oidc_provider_arguments' do
    it 'names the provider, the client and how an account is found' do
      app = described_class.new(
        oidc_name: 'example', oidc_client_id: 'cloud', oidc_client_secret: 's3cret',
        oidc_auto_discovery_url: 'https://auth.example.com/.well-known/openid-configuration',
        oidc_uid_claim: 'account', oidc_unique_uid: false, oidc_bearer: true
      )
      expect(app.oidc_provider_arguments).to eq [
        'example', '--clientid=cloud', '--clientsecret=s3cret',
        '--discoveryuri=https://auth.example.com/.well-known/openid-configuration',
        '--scope=openid email profile', '--mapping-uid=account', '--unique-uid=0', '--check-bearer=1',
        '--send-id-token-hint=1'
      ]
    end
  end

  describe '#oidc_redirect_uri' do
    it 'is the callback of user_oidc below the location' do
      expect(subject.oidc_redirect_uri('https://cloud.example.com/')).to eq 'https://cloud.example.com/apps/user_oidc/code'
    end
  end

  describe '#fetch_app_command' do
    it 'fetches the release of the instance and checks its signature against the release key' do
      command = described_class.new(nextcloud_version: '34.0.5').fetch_app_command
      expect(command).to include 'curl -fsSLO https://download.nextcloud.com/server/releases/nextcloud-34.0.5.tar.bz2'
      expect(command).to include 'nextcloud-34.0.5.tar.bz2.asc'
      expect(command).to match(/--verify nextcloud-34\.0\.5\.tar\.bz2\.asc nextcloud-34\.0\.5\.tar\.bz2 \| grep -qE .*VALIDSIG.*#{described_class::RELEASE_KEY}/)
      expect(command.index('--verify')).to be < command.index('tar xjf')
    end
  end

  describe '#config_files_to_render' do
    it 'keeps the provisioning script, which carries the passwords, for root' do
      expect(subject.config_files_to_render['cloud_model/web_apps/nextcloud_web_app/provision.sh']).to eq ['/etc/nextcloud/provision.sh', 0700]
    end
  end

  describe '#configure' do
    it 'enables the provisioning and the cron timer' do
      commands = subject.configure.map(&:first).join("\n")
      expect(commands).to include 'multi-user.target.wants/nextcloud_provision.service'
      expect(commands).to include 'timers.target.wants/nextcloudcron.timer'
    end

    it 'makes the web server require the provisioning, so a failed installation is not served' do
      commands = subject.configure.map(&:first).join("\n")
      expect(commands).to include 'ln -sf /etc/systemd/system/nextcloud_provision.service /etc/systemd/system/nginx.service.requires/nextcloud_provision.service'
    end
  end
end
