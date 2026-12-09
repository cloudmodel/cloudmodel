# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Services::Forgejo do
  it { expect(subject).to be_a CloudModel::Services::Base }

  it { expect(subject).to have_field(:port).of_type(Integer).with_default_value_of 3000 }
  it { expect(subject).to have_field(:default_theme).of_type(String).with_default_value_of "forgejo-auto" }
  it { expect(subject).to have_field(:logo_svg).of_type(String) }
  it { expect(subject).to have_field(:custom_theme_name).of_type(String).with_default_value_of "custom" }
  it { expect(subject).to have_field(:custom_theme_css).of_type(String) }
  it { expect(subject).to have_field(:secret_key).of_type(String) }
  it { expect(subject).to have_field(:internal_token).of_type(String) }
  it { expect(subject).to have_field(:lfs_jwt_secret).of_type(String) }
  it { expect(subject).to have_field(:oauth_jwt_secret).of_type(String) }

  describe 'kind' do
    it 'should return :forgejo' do
      expect(subject.kind).to eq :forgejo
    end
  end

  describe 'allow_public_service?' do
    it 'should allow public exposure' do
      expect(subject.allow_public_service?).to eq true
    end
  end

  it { expect(subject).to have_field(:forgejo_version).of_type(String) }
  it { expect(subject).to have_field(:external_login_only).of_type(Mongoid::Boolean).with_default_value_of false }
  it { expect(subject).to have_field(:require_signin_view).of_type(Mongoid::Boolean).with_default_value_of true }
  it { expect(subject).to have_field(:oidc_scopes).of_type(String).with_default_value_of 'openid profile email groups' }
  it { expect(subject).to have_field(:oidc_group_claim).of_type(String).with_default_value_of 'groups' }
  it { expect(subject).to have_field(:oidc_admin_group).of_type(String) }
  it { expect(subject).to have_field(:oidc_restricted_group).of_type(String) }
  it { expect(subject).to have_field(:oidc_group_team_map).of_type(String) }
  it { expect(subject).to have_field(:oidc_group_team_map_removal).of_type(Mongoid::Boolean).with_default_value_of false }
  it { expect(subject).to have_field(:oidc_skip_local_2fa).of_type(Mongoid::Boolean).with_default_value_of false }
  it { expect(subject).to have_field(:oidc_auto_registration).of_type(Mongoid::Boolean).with_default_value_of true }
  it { expect(subject).to have_field(:oidc_account_linking).of_type(String).with_default_value_of 'login' }
  it { expect(subject).to have_field(:oidc_username_source).of_type(String).with_default_value_of 'nickname' }
  it { expect(subject).to validate_inclusion_of(:oidc_username_source).to_allow('nickname', 'email', 'userid') }
  it { expect(subject).to have_field(:mailer_enabled).of_type(Mongoid::Boolean).with_default_value_of true }
  it { expect(subject).to have_field(:smtp_host).of_type(String) }
  it { expect(subject).to have_field(:smtp_port).of_type(Integer).with_default_value_of 587 }
  it { expect(subject).to have_field(:smtp_user).of_type(String) }
  it { expect(subject).to have_field(:smtp_password).of_type(String) }
  it { expect(subject).to have_field(:packages_enabled).of_type(Mongoid::Boolean).with_default_value_of true }
  it { expect(subject).to have_field(:actions_enabled).of_type(Mongoid::Boolean).with_default_value_of true }
  it { expect(subject).to have_field(:actions_default_url).of_type(String).with_default_value_of 'https://data.forgejo.org' }

  it { expect(subject).to validate_inclusion_of(:oidc_account_linking).to_allow('disabled', 'login', 'auto') }

  it { expect(subject).to have_field(:secret_scanning).of_type(Mongoid::Boolean).with_default_value_of true }
  it { expect(subject).to have_field(:secret_scanning_allowlist_paths).of_type(Array).with_default_value_of [] }
  it { expect(subject).to have_field(:gitleaks_version).of_type(String) }

  describe 'mailer_settings' do
    before { subject.mail_from = 'forgejo@git.example.com' }

    it 'uses the guest sendmail without an SMTP host' do
      expect(subject.mailer_smtp?).to be false
      expect(subject.mailer_settings).to eq(
        'PROTOCOL' => 'sendmail', 'SENDMAIL_PATH' => '/usr/sbin/sendmail', 'FROM' => 'forgejo@git.example.com'
      )
    end

    it 'submits to the SMTP server with STARTTLS and the login' do
      subject.attributes = { smtp_host: 'mail.example.com', smtp_user: 'forgejo', smtp_password: 'p+ss/w=rd' }
      expect(subject.mailer_smtp?).to be true
      expect(subject.mailer_settings).to eq(
        'PROTOCOL' => 'smtp+starttls', 'SMTP_ADDR' => 'mail.example.com', 'SMTP_PORT' => 587,
        'USER' => 'forgejo', 'PASSWD' => '`p+ss/w=rd`', 'FROM' => 'forgejo@git.example.com'
      )
    end

    it 'leaves the login out without a user' do
      subject.attributes = { smtp_host: 'relay.example.com', smtp_port: 25 }
      expect(subject.mailer_settings.keys).to eq %w[PROTOCOL SMTP_ADDR SMTP_PORT FROM]
      expect(subject.mailer_settings['SMTP_PORT']).to eq 25
    end

    it 'ends with the sender in both modes' do
      expect(subject.mailer_settings.keys.last).to eq 'FROM'
      subject.smtp_host = 'mail.example.com'
      expect(subject.mailer_settings.keys.last).to eq 'FROM'
    end
  end

  describe 'smtp_password' do
    def errors_for attributes
      subject.attributes = attributes
      subject.valid?
      subject.errors[:smtp_password]
    end

    it 'must not contain a backtick or a line break, which would end the quoted value' do
      expect(errors_for(smtp_host: 'm', smtp_user: 'u', smtp_password: 'a`b')).not_to be_empty
      expect(errors_for(smtp_host: 'm', smtp_user: 'u', smtp_password: "a\nb")).not_to be_empty
    end

    it 'is required once host and user are set' do
      expect(errors_for(smtp_host: 'm', smtp_user: 'u', smtp_password: nil)).not_to be_empty
      expect(errors_for(smtp_host: 'm', smtp_user: 'u', smtp_password: 'secret')).to be_empty
    end

    it 'is not required for sendmail' do
      expect(errors_for(smtp_host: nil, smtp_user: nil, smtp_password: nil)).to be_empty
    end
  end

  describe 'components_needed' do
    let(:lts) { CloudModel::ForgejoReleases.version('lts') }

    it 'should require the forgejo component of the LTS release and gitleaks for the secret scanning' do
      expect(subject.components_needed).to eq [:"forgejo@#{lts}", :"gitleaks@8.30.1"]
    end

    it 'should pin the releases set on the service' do
      subject.forgejo_release_channel = 'pinned'
      subject.forgejo_version = '15.0.9'
      subject.gitleaks_version = '8.31.0'
      expect(subject.components_needed).to eq [:"forgejo@15.0.9", :"gitleaks@8.31.0"]
    end

    it 'should leave gitleaks out when secret scanning is off' do
      subject.secret_scanning = false
      expect(subject.components_needed).to eq [:"forgejo@#{lts}"]
    end
  end

  describe 'release_update' do
    it 'follows the line of the channel with the health check on the service port' do
      subject.port = 3010
      spec = subject.release_update
      expect(spec[:line]).to eq CloudModel::ForgejoReleases.line('lts')
      expect(spec).to include name: 'forgejo', binary: '/usr/bin/forgejo', unit: 'forgejo', health_url: 'http://127.0.0.1:3010/api/healthz'
      expect(spec[:fingerprint]).to eq CloudModel::Workers::Components::ForgejoComponentWorker::FORGEJO_RELEASE_KEY
    end

    it 'leaves a pinned release alone' do
      subject.forgejo_release_channel = 'pinned'
      subject.forgejo_version = '15.0.9'
      expect(subject.release_update).to be_nil
    end
  end

  describe 'release channel' do
    before do
      allow(CloudModel::ForgejoReleases).to receive(:table).and_return(
        'lts' => { 'line' => '15.0', 'version' => '15.0.12' }, 'current' => { 'line' => '17.0', 'version' => '17.0.2' }
      )
    end

    it { expect(subject).to have_field(:forgejo_release_channel).of_type(String) }

    it 'follows the LTS line by default' do
      expect(subject.forgejo_release_channel).to eq 'lts'
      expect(subject.effective_forgejo_version).to eq '15.0.12'
    end

    it 'follows the current line' do
      subject.forgejo_release_channel = 'current'
      expect(subject.effective_forgejo_version).to eq '17.0.2'
    end

    it 'uses the pinned release only when pinned' do
      subject.forgejo_version = '15.0.9'
      expect(subject.effective_forgejo_version).to eq '15.0.12'
      subject.forgejo_release_channel = 'pinned'
      expect(subject.effective_forgejo_version).to eq '15.0.9'
    end

    it 'requires a well-formed release when pinned' do
      subject.forgejo_release_channel = 'pinned'
      subject.valid?
      expect(subject.errors[:forgejo_version]).to be_present
      subject.forgejo_version = 'latest'
      subject.valid?
      expect(subject.errors[:forgejo_version]).to be_present
      subject.forgejo_version = '17.0.2'
      subject.valid?
      expect(subject.errors[:forgejo_version]).to be_empty
    end

    it 'rejects unknown channels' do
      subject.forgejo_release_channel = 'nightly'
      subject.valid?
      expect(subject.errors[:forgejo_release_channel]).to be_present
    end

    it 'treats services from before the channel as pinned when they carry a release' do
      old_service = CloudModel::Services::Forgejo.instantiate('_id' => BSON::ObjectId.new, 'forgejo_version' => '15.0.9')
      expect(old_service.forgejo_release_channel).to eq 'pinned'
      expect(old_service.effective_forgejo_version).to eq '15.0.9'
      expect(CloudModel::Services::Forgejo.instantiate('_id' => BSON::ObjectId.new).forgejo_release_channel).to eq 'lts'
    end

    describe 'on a deployed service' do
      subject { CloudModel::Services::Forgejo.instantiate('_id' => BSON::ObjectId.new, 'forgejo_release_channel' => 'current') }

      it 'refuses to go back to an older line' do
        subject.forgejo_release_channel = 'lts'
        subject.valid?
        expect(subject.errors[:forgejo_release_channel].join).to include '17.0.2', '15.0.12'
      end

      it 'refuses a pinned release of an older line' do
        subject.forgejo_release_channel = 'pinned'
        subject.forgejo_version = '16.0.7'
        subject.valid?
        expect(subject.errors[:forgejo_release_channel]).to be_present
      end

      it 'allows a pin within the line' do
        subject.forgejo_release_channel = 'pinned'
        subject.forgejo_version = '17.0.1'
        subject.valid?
        expect(subject.errors[:forgejo_release_channel]).to be_empty
      end
    end

    it 'allows moving from LTS to current' do
      service = CloudModel::Services::Forgejo.instantiate('_id' => BSON::ObjectId.new, 'forgejo_release_channel' => 'lts')
      service.forgejo_release_channel = 'current'
      service.valid?
      expect(service.errors[:forgejo_release_channel]).to be_empty
    end
  end

  describe 'secret_scanning_allowlist_paths_list' do
    it 'should split on commas and newlines' do
      subject.secret_scanning_allowlist_paths_list = "dummy_idp/.*\nspec/fixtures/.*, docs/"
      expect(subject.secret_scanning_allowlist_paths).to eq ['dummy_idp/.*', 'spec/fixtures/.*', 'docs/']
      expect(subject.secret_scanning_allowlist_paths_list).to eq 'dummy_idp/.*, spec/fixtures/.*, docs/'
    end
  end

  describe 'oidc?' do
    it 'should need name, discovery url and client id' do
      expect(subject.oidc?).to eq false
      subject.oidc_name = 'sso'
      subject.oidc_auto_discovery_url = 'https://auth.example.com/.well-known/openid-configuration'
      subject.oidc_client_id = 'client'
      expect(subject.oidc?).to eq true
    end
  end

  describe 'external_login_only?' do
    it 'should only take effect with a configured OIDC source' do
      subject.external_login_only = true
      expect(subject.external_login_only?).to eq false
      subject.oidc_name = 'sso'
      subject.oidc_auto_discovery_url = 'https://auth.example.com/.well-known/openid-configuration'
      subject.oidc_client_id = 'client'
      expect(subject.external_login_only?).to eq true
    end
  end

  describe 'oidc_scope_list' do
    it 'should split the scopes on blanks and commas' do
      subject.oidc_scopes = 'openid, profile email  groups'
      expect(subject.oidc_scope_list).to eq %w[openid profile email groups]
    end
  end

  describe 'custom theme' do
    it 'should offer only the built-in themes without a stylesheet' do
      expect(subject.custom_theme?).to eq false
      expect(subject.themes).to eq described_class::BUILTIN_THEMES
    end

    it 'should add the custom theme to the choice when it has a stylesheet' do
      subject.custom_theme_name = 'house'
      subject.custom_theme_css = ':root { --color-primary: #123456; }'
      expect(subject.themes.last).to eq 'house'
      expect(subject.themes).to include 'forgejo-auto'
    end

    it 'should accept the custom theme as default' do
      subject.custom_theme_name = 'house'
      subject.custom_theme_css = ':root {}'
      subject.default_theme = 'house'
      subject.valid?
      expect(subject.errors[:default_theme]).to be_empty
    end

    it 'should reject the custom theme as default without a stylesheet' do
      subject.default_theme = 'custom'
      subject.valid?
      expect(subject.errors[:default_theme]).not_to be_empty
    end

    it 'should reject names that are no file name or shadow a built-in theme' do
      subject.custom_theme_css = ':root {}'
      ['../x', 'Has Space', '', 'forgejo-dark'].each do |name|
        subject.custom_theme_name = name
        subject.valid?
        expect(subject.errors[:custom_theme_name]).not_to be_empty, name
      end
    end
  end

  describe 'oidc_group_team_map validation' do
    it 'should accept a JSON object' do
      subject.oidc_group_team_map = '{"developers": {"org": ["developers"]}}'
      subject.valid?
      expect(subject.errors[:oidc_group_team_map]).to be_empty
    end

    it 'should reject anything that is not a JSON object' do
      subject.oidc_group_team_map = '[1,2]'
      subject.valid?
      expect(subject.errors[:oidc_group_team_map]).not_to be_empty

      subject.oidc_group_team_map = 'not json'
      subject.valid?
      expect(subject.errors[:oidc_group_team_map]).not_to be_empty
    end
  end

  describe 'backups' do
    it { expect(subject.backupable?).to eq true }
    it { expect(subject.backup_data_mount_point).to eq 'var/lib/forgejo' }
  end

  describe 'runner_registration_command' do
    let(:runner) { CloudModel::Services::ForgejoRunner.new runner_name: 'ci', registration_secret: 'a' * 40, labels: ['ubuntu-latest:host', 'self-hosted:host'] }

    it 'should register the runner as the forgejo user with its secret and label names, without an inner shell' do
      expect(subject.runner_registration_command(runner)).to eq "runuser -u forgejo -- env GITEA_WORK_DIR\\=/var/lib/forgejo GITEA_CUSTOM\\=/etc/forgejo/custom forgejo --config /etc/forgejo/app.ini forgejo-cli actions register --name ci --labels ubuntu-latest,self-hosted --secret #{'a' * 40}"
    end

    it 'should scope the runner when a scope is set' do
      runner.scope = 'myorg'
      expect(subject.runner_registration_command(runner)).to end_with ' --scope myorg'
    end
  end

  describe 'oidc_login_source_flags' do
    before do
      subject.oidc_name = 'sso'
      subject.oidc_auto_discovery_url = 'https://auth.example.com/.well-known/openid-configuration'
      subject.oidc_client_id = 'client'
      subject.oidc_client_secret = 'se cret'
      subject.oidc_admin_group = 'admins'
      subject.oidc_group_team_map = '{"staff": {"org": ["staff"]}}'
      subject.oidc_skip_local_2fa = true
    end

    it 'should carry every mapping flag (empty when unset) and one --scopes per scope' do
      flags = subject.oidc_login_source_flags
      expect(flags).to include('--provider', 'openidConnect', '--key', 'client', '--secret', 'se cret', '--skip-local-2fa=true', '--group-claim-name', 'groups', '--admin-group', 'admins', '--restricted-group', '', '--group-team-map', '{"staff": {"org": ["staff"]}}', '--group-team-map-removal=false')
      expect(flags.each_cons(2).count { |k, v| k == '--scopes' }).to eq 4
      expect(Shellwords.join(flags)).to include("--secret se\\ cret")
    end
  end

  describe 'used_ports' do
    it 'should return the configured tcp port' do
      subject.port = 3000
      expect(subject.used_ports).to eq [[3000, :tcp]]
    end
  end

  describe 'service_status' do
    let(:guest) { double CloudModel::Guest, private_address: '10.42.0.1' }
    before { allow(subject).to receive(:guest).and_return(guest) }

    it 'should return error hash when HTTP fails' do
      allow(Net::HTTP).to receive(:start).and_raise(Errno::ECONNREFUSED)

      result = subject.service_status
      expect(result[:key]).to eq :not_reachable
      expect(result[:severity]).to eq :critical
    end

    it 'should return warning on 404' do
      response = double 'response', code: '404', body: ''
      allow(Net::HTTP).to receive(:start).and_yield(double('http').tap { |h| allow(h).to receive(:request).and_return(response) })

      result = subject.service_status
      expect(result[:key]).to eq :not_found
      expect(result[:severity]).to eq :warning
    end

    it 'should parse prometheus metrics into a hash' do
      body = "# HELP some help\nforgejo_users 5\nforgejo_repos 12\n"
      response = double 'response', code: '200', body: body
      allow(Net::HTTP).to receive(:start).and_yield(double('http').tap { |h| allow(h).to receive(:request).and_return(response) })

      result = subject.service_status
      expect(result['forgejo_users']).to eq '5'
      expect(result['forgejo_repos']).to eq '12'
    end
  end
end
