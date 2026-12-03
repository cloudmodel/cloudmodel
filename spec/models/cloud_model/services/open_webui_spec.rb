# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Services::OpenWebui do
  let(:guest) { CloudModel::Guest.new name: 'guest06', os_version: 'debian-12' }
  subject { CloudModel::Services::OpenWebui.new secret_key: 'sekrit' }

  before do
    allow(guest).to receive(:external_hostname).and_return 'chat.example.com'
    allow(subject).to receive(:guest).and_return guest
    guest.services << CloudModel::Services::Ollama.new
  end

  it { expect(subject).to be_a CloudModel::Services::Base }
  it { expect(subject).to have_field(:port).of_type(Integer).with_default_value_of 8080 }
  it { expect(subject).to have_field(:oidc_scopes).of_type(String).with_default_value_of 'openid email profile groups' }
  it { expect(subject).to have_field(:community_sharing).of_type(Mongoid::Boolean).with_default_value_of false }
  it { expect(subject.kind).to eq :open_webui }
  it { expect(subject.allow_public_service?).to eq false }
  it { expect(subject.components_needed).to eq [:"open_webui@0.13.5"] }
  it { expect(subject.root_url).to eq 'https://chat.example.com' }
  it { expect(subject.oidc_redirect_uri).to eq 'https://chat.example.com/oauth/oidc/login/callback' }

  describe 'effective_ollama_url' do
    it 'should use the Ollama service of the guest' do
      expect(subject.effective_ollama_url).to eq 'http://127.0.0.1:11434'
    end

    it 'should prefer an URL set on the service' do
      subject.ollama_url = 'http://10.0.0.5:11434'
      expect(subject.effective_ollama_url).to eq 'http://10.0.0.5:11434'
    end
  end

  describe 'validation' do
    it { expect(subject).to be_valid }

    it 'should need an Ollama service in the guest or an URL' do
      guest.services.clear
      expect(subject).not_to be_valid
      expect(subject.errors[:base]).to include 'needs an Ollama service in the same guest or an Ollama URL'
      subject.ollama_url = 'http://10.0.0.5:11434'
      expect(subject).to be_valid
    end

    it 'should need an external hostname' do
      allow(guest).to receive(:external_hostname).and_return ''
      expect(subject).not_to be_valid
      expect(subject.errors[:base].join).to match(/needs a guest with an external address/)
    end

    it 'should refuse guest OS versions without Python 3.11 or 3.12' do
      guest.os_version = 'debian-13'
      expect(subject).not_to be_valid
      expect(subject.errors[:base]).to include 'needs Python 3.11 or 3.12; debian-13 has none of them (use debian-12, ubuntu-24.04)'
      guest.os_version = 'ubuntu-24.04.1'
      expect(subject).to be_valid
    end

    it 'should need both discovery URL and client id for OIDC' do
      subject.oidc_client_id = 'client'
      expect(subject).not_to be_valid
      expect(subject.errors[:oidc_auto_discovery_url]).not_to be_empty
    end
  end

  describe 'generate_secrets' do
    it 'should generate the session key once' do
      subject.secret_key = nil
      expect(subject.generate_secrets).to eq true
      key = subject.secret_key
      expect(key.size).to eq 48
      expect(subject.generate_secrets).to eq false
      expect(subject.secret_key).to eq key
    end
  end

  describe 'environment' do
    it 'should talk to the guest´s Ollama only and switch update checks, sharing and telemetry off' do
      env = subject.environment
      expect(env).to include(
        'DATA_DIR' => '/var/lib/open-webui',
        'WEBUI_URL' => 'https://chat.example.com',
        'WEBUI_SECRET_KEY' => 'sekrit',
        'OLLAMA_BASE_URL' => 'http://127.0.0.1:11434',
        'ENABLE_OPENAI_API' => 'False',
        'ENABLE_COMMUNITY_SHARING' => 'False',
        'ENABLE_VERSION_UPDATE_CHECK' => 'False',
        'ANONYMIZED_TELEMETRY' => 'False'
      )
      expect(env.keys).not_to include('WEBUI_NAME', 'OAUTH_CLIENT_ID', 'ENABLE_LOGIN_FORM', 'RAG_EMBEDDING_ENGINE')
    end

    it 'should pass the name and an Ollama embedding model when set' do
      subject.webui_name = 'Team Chat'
      subject.embedding_model = 'nomic-embed-text'
      expect(subject.environment).to include('WEBUI_NAME' => 'Team Chat', 'RAG_EMBEDDING_ENGINE' => 'ollama', 'RAG_EMBEDDING_MODEL' => 'nomic-embed-text')
    end

    describe 'with OIDC' do
      before do
        subject.oidc_name = 'Example ID'
        subject.oidc_auto_discovery_url = 'https://id.example.com/.well-known/openid-configuration'
        subject.oidc_client_id = 'client'
        subject.oidc_client_secret = 'secret'
      end

      it 'should sign users in at the provider only' do
        expect(subject.environment).to include(
          'ENABLE_OAUTH_SIGNUP' => 'True',
          'ENABLE_LOGIN_FORM' => 'False',
          'ENABLE_SIGNUP' => 'False',
          'DEFAULT_USER_ROLE' => 'user',
          'OAUTH_CLIENT_ID' => 'client',
          'OAUTH_CLIENT_SECRET' => 'secret',
          'OPENID_PROVIDER_URL' => 'https://id.example.com/.well-known/openid-configuration',
          'OPENID_REDIRECT_URI' => 'https://chat.example.com/oauth/oidc/login/callback',
          'OAUTH_PROVIDER_NAME' => 'Example ID',
          'OAUTH_SCOPES' => 'openid email profile groups'
        )
        expect(subject.environment.keys).not_to include('ENABLE_OAUTH_ROLE_MANAGEMENT')
      end

      it 'should let in allowed groups, make admin groups administrators and leave group-less accounts pending' do
        subject.oidc_allowed_groups = 'staff, interns'
        subject.oidc_admin_groups = 'ops'
        expect(subject.environment).to include(
          'ENABLE_OAUTH_ROLE_MANAGEMENT' => 'True',
          'OAUTH_ROLES_CLAIM' => 'groups',
          'OAUTH_ALLOWED_ROLES' => 'staff,interns,ops',
          'OAUTH_ADMIN_ROLES' => 'ops',
          'DEFAULT_USER_ROLE' => 'pending'
        )
      end
    end
  end

  describe 'service_status' do
    it 'should be healthy when /health answers inside the guest' do
      expect(guest).to receive(:exec).with('curl -fsS --max-time 5 http://127.0.0.1:8080/health').and_return [true, '{"status":true}']
      expect(subject.service_status).to eq(healthy: true)
    end

    it 'should be critical otherwise' do
      allow(guest).to receive(:exec).and_return [false, 'curl: (7) Failed to connect']
      expect(subject.service_status).to eq(key: :not_reachable, error: 'curl: (7) Failed to connect', severity: :critical)
    end
  end
end
