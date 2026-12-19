require 'spec_helper'
require 'open3'

RSpec.describe 'cloud_model/web_apps/nextcloud_web_app/provision_sh', type: :view do
  let(:model) do
    CloudModel::WebApps::NextcloudWebApp.new(
      name: 'Cloud', mysql_passwd: 'dbpass', admin_passwd: "ad'min pass", nextcloud_version: '34.0.5',
      default_phone_region: 'DE', apps: %w[calendar]
    )
  end
  let(:guest) { double 'Guest', external_hostname: 'cloud.example.com', external_alt_names: ['files.example.com'] }
  let(:web_location) { double 'WebLocation', base_uri: 'https://cloud.example.com/' }

  def script
    render template: 'cloud_model/web_apps/nextcloud_web_app/provision_sh', locals: { model: model, guest: guest, web_location: web_location, service: nil }
    rendered
  end

  it 'is valid bash' do
    out, status = Open3.capture2e('bash', '-n', stdin_data: script)
    expect(status.success?).to be(true), out
  end

  it 'creates database and user without failing on a second run' do
    expect(script).to include 'CREATE DATABASE IF NOT EXISTS `nextcloud`'
    expect(script).to include "CREATE USER IF NOT EXISTS 'nextcloud'@'localhost' IDENTIFIED BY 'dbpass';"
  end

  it 'leaves the database alone when it lives on another machine' do
    model.mysql_host = 'db.example.com'
    expect(script).not_to include 'CREATE DATABASE'
    expect(script).to include '--database-host=db.example.com:3306'
  end

  it 'names the release of the instance, so that the code follows it' do
    expect(script).to include 'wanted=34.0.5'
  end

  it 'names no release when the instance has none, so that existing code stays' do
    model.nextcloud_version = nil
    expect(script).to include "wanted=''"
  end

  it 'installs with the passwords quoted for the shell' do
    expect(script).to include '--database-pass=dbpass'
    expect(script).to include "--admin-pass=ad\\'min\\ pass"
  end

  it 'never replaces config, data or apps from the app store when the code is brought to a release' do
    expect(script).to include '--exclude=/config/ --exclude=/data/ --exclude=/apps/ --exclude=/custom_apps/ --exclude=/themes/'
  end

  it 'writes the app directories in one piece and not key by key' do
    expect(script).to include %q(mv "$live/config/apps.config.php.new" "$live/config/apps.config.php")
    expect(script).not_to include 'set_system apps_paths'
  end

  context 'with a mail server' do
    before do
      model.assign_attributes smtp_host: 'mail.example.com', mail_from: 'cloud@example.com', smtp_user: 'cloud@example.com',
                              smtp_password: "pa'ss word"
    end

    it 'is valid bash' do
      out, status = Open3.capture2e('bash', '-n', stdin_data: script)
      expect(status.success?).to be(true), out
    end

    it 'sends through it, logged in, from the address given' do
      expect(script).to include 'set_system mail_smtpmode --value=smtp'
      expect(script).to include 'set_system mail_smtphost --value=mail.example.com'
      expect(script).to include 'set_system mail_smtpport --value=587 --type=integer'
      expect(script).to include 'set_system mail_from_address --value=cloud'
      expect(script).to include 'set_system mail_domain --value=example.com'
      expect(script).to include 'set_system mail_smtpauth --value=true --type=boolean'
      expect(script).to include 'set_system mail_smtpname --value=cloud@example.com'
      expect(script).to include "set_system mail_smtppassword --value=pa\\'ss\\ word"
    end

    it 'starts TLS on the submission port and speaks TLS from the start on 465' do
      expect(script).to include "set_system mail_smtpsecure --value=''"
      model.smtp_port = 465
      expect(script).to include 'set_system mail_smtpsecure --value=ssl'
    end

    it 'does not log in without a user' do
      model.smtp_user = nil
      expect(script).to include 'set_system mail_smtpauth --value=false --type=boolean'
      expect(script).not_to include 'mail_smtppassword'
    end
  end

  it 'leaves the mail settings of an installation alone when no server is named' do
    expect(script).not_to include 'mail_smtp'
  end

  it 'fails when Nextcloud does not answer in the end' do
    expect(script).to include 'Nextcloud does not answer after provisioning'
  end

  it 'trusts the host names of the guest' do
    expect(script).to include 'grep -qxF cloud.example.com'
    expect(script).to include 'grep -qxF files.example.com'
    expect(script).to include 'set_system overwrite.cli.url --value=https://cloud.example.com'
  end

  it 'installs and enables the apps' do
    expect(script).to include 'occ app:install calendar'
    expect(script).to include 'occ app:enable calendar'
  end

  it 'configures no login provider without one' do
    expect(script).not_to include 'user_oidc'
  end

  context 'with a login provider' do
    before do
      model.assign_attributes(
        oidc_name: 'example', oidc_client_id: 'cloud', oidc_client_secret: 's3cret',
        oidc_auto_discovery_url: 'https://auth.example.com/.well-known/openid-configuration',
        oidc_uid_claim: 'account', oidc_unique_uid: false, oidc_auto_provision: false, oidc_bearer: true
      )
    end

    it 'installs user_oidc and converges the provider' do
      expect(script).to include 'occ app:install user_oidc'
      expect(script).to include 'occ user_oidc:provider example --clientid\\=cloud --clientsecret\\=s3cret'
      expect(script).to include '--mapping-uid\\=account --unique-uid\\=0 --check-bearer\\=1'
    end

    it 'takes existing accounts, creates none and checks tokens at the provider' do
      expect(script).to include 'set_system user_oidc auto_provision --value=false --type=boolean'
      expect(script).to include 'set_system user_oidc soft_auto_provision --value=true --type=boolean'
      expect(script).to include 'set_system user_oidc enrich_login_id_token_with_userinfo --value=true --type=boolean'
      expect(script).to include 'set_system user_oidc userinfo_bearer_validation --value=true --type=boolean'
      expect(script).to include 'occ config:app:set --type=string --value=1 user_oidc allow_multiple_user_backends'
    end

    it 'sends the login page straight to the provider without the local login' do
      model.oidc_local_login = false
      expect(script).to include 'occ config:app:set --type=string --value=0 user_oidc allow_multiple_user_backends'
    end

    it 'names the redirect URI to register' do
      expect(script).to include 'https://cloud.example.com/apps/user_oidc/code'
    end
  end
end
