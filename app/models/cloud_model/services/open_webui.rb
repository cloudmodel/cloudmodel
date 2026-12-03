module CloudModel
  module Services
    # Open WebUI, a chat front end for language models, embedded in a
    # {Guest}. It speaks plain HTTP on localhost; an {Nginx} service with
    # `reverse_proxy_for http://localhost:<port>` in the same guest
    # terminates TLS. The models come from an {Ollama} service in the same
    # guest unless {#ollama_url} points elsewhere.
    #
    # Open WebUI is a Python application, installed into a virtual
    # environment below {INSTALL_DIR} by the `open_webui@<version>`
    # component (PyTorch in its CPU build), so a release bump yields a new
    # template. It needs Python 3.11 or 3.12: the guest OS must be one of
    # {PYTHON_OS_VERSIONS}. Chats, users and settings live in {DATA_DIR},
    # meant to be a data volume.
    #
    # Login: with an OIDC provider configured ({#oidc?}) users sign in
    # there and are created on their first login; the login form and
    # sign-up are switched off. Who may enter is decided by the provider
    # (which accounts it issues a token for this client to) and, when
    # {#oidc_allowed_groups} is set, by the groups claim: a login whose
    # groups match none is refused, an account without any group waits as
    # `pending` for an administrator; members of {#oidc_admin_groups} become
    # administrators. The very first account is always made administrator
    # by Open WebUI. The OAuth settings are
    # read from the environment on every start (Open WebUI does not persist
    # them), the other settings only seed its database on the first start
    # and are kept in the admin panel from then on.
    #
    # Branding: {#webui_name} is shown as "<name> (Open WebUI)" — the
    # suffix is Open WebUI's own and its license does not allow removing
    # or replacing its branding beyond small deployments. {#custom_css} is
    # served as `/static/custom.css`, which Open WebUI loads after its own
    # styles, by the guest's nginx.
    class OpenWebui < Base
      # @!attribute [rw] port
      #   @return [Integer] HTTP port on localhost (default: 8080)
      field :port, type: Integer, default: 8080

      # @!attribute [rw] open_webui_version
      #   @return [String, nil] Open WebUI release to install; blank uses
      #     {CloudModel::Workers::Components::OpenWebuiComponentWorker::OPEN_WEBUI_VERSION}
      field :open_webui_version, type: String, default: nil

      # @!attribute [rw] webui_name
      #   @return [String, nil] name shown in the interface; blank keeps "Open WebUI"
      field :webui_name, type: String, default: nil

      # @!attribute [rw] ollama_url
      #   @return [String, nil] Ollama API the models come from; blank uses
      #     the {Ollama} service of the guest
      field :ollama_url, type: String, default: nil

      # @!attribute [rw] embedding_model
      #   @return [String, nil] Ollama model that embeds documents for
      #     retrieval; blank uses Open WebUI's built-in model, which it
      #     downloads from Hugging Face on the first start. Only read on the
      #     first start, later changed in the admin panel.
      field :embedding_model, type: String, default: nil

      # @!attribute [rw] secret_key
      #   @return [String, nil] key Open WebUI signs its sessions with (generated)
      field :secret_key, type: String, default: nil

      # @!attribute [rw] custom_css
      #   @return [String, nil] style sheet loaded after Open WebUI's own
      field :custom_css, type: String, default: nil

      # @!attribute [rw] oidc_name
      #   @return [String, nil] provider name on the login button
      field :oidc_name, type: String, default: nil

      # @!attribute [rw] oidc_auto_discovery_url
      #   @return [String, nil] `.well-known/openid-configuration` URL of the provider
      field :oidc_auto_discovery_url, type: String, default: nil

      # @!attribute [rw] oidc_client_id
      #   @return [String, nil] client id registered with the provider; its
      #     redirect URI is `https://<external hostname>/oauth/oidc/login/callback`
      field :oidc_client_id, type: String, default: nil

      # @!attribute [rw] oidc_client_secret
      #   @return [String, nil] client secret registered with the provider
      field :oidc_client_secret, type: String, default: nil

      # @!attribute [rw] oidc_scopes
      #   @return [String] space separated scopes requested from the provider
      field :oidc_scopes, type: String, default: "openid email profile groups"

      # @!attribute [rw] oidc_groups_claim
      #   @return [String] claim carrying the user's groups
      field :oidc_groups_claim, type: String, default: "groups"

      # @!attribute [rw] oidc_allowed_groups
      #   @return [String, nil] comma separated groups whose members may sign
      #     in; blank lets in everyone the provider issues a token to
      field :oidc_allowed_groups, type: String, default: nil

      # @!attribute [rw] oidc_admin_groups
      #   @return [String, nil] comma separated groups whose members become
      #     administrators
      field :oidc_admin_groups, type: String, default: nil

      # @!attribute [rw] community_sharing
      #   @return [Boolean] offer sharing chats on the Open WebUI community site
      field :community_sharing, type: Mongoid::Boolean, default: false

      # Where the virtual environment is installed.
      INSTALL_DIR = '/opt/open-webui'.freeze
      # Chats, users, uploads, vector store; meant to be a data volume.
      DATA_DIR = '/var/lib/open-webui'.freeze
      # Environment file and style sheet.
      CONFIG_DIR = '/etc/open-webui'.freeze
      CUSTOM_CSS_PATH = '/etc/open-webui/custom.css'.freeze
      # Path of the OIDC callback below the external hostname.
      OIDC_CALLBACK_PATH = '/oauth/oidc/login/callback'.freeze

      # Guest OS versions whose Python (3.11/3.12) Open WebUI runs on.
      PYTHON_OS_VERSIONS = %w[debian-12 ubuntu-24.04].freeze

      validates :port, numericality: { only_integer: true, greater_than: 0, less_than: 65536 }
      validates :ollama_url, format: { with: %r{\Ahttps?://\S+\z} }, allow_blank: true
      validates :oidc_auto_discovery_url, format: { with: %r{\Ahttps://\S+\z} }, allow_blank: true
      validate :guest_must_have_ollama
      validate :guest_must_have_external_hostname
      validate :guest_os_must_have_a_supported_python
      validate :oidc_must_be_complete

      def kind
        :open_webui
      end

      # @return [String] the Open WebUI release this service runs on
      def effective_open_webui_version
        open_webui_version.presence || CloudModel::Workers::Components::OpenWebuiComponentWorker::OPEN_WEBUI_VERSION
      end

      def components_needed
        ([:"open_webui@#{effective_open_webui_version}"] + super).uniq
      end

      def used_ports
        [[port, :tcp]]
      end

      # @return [String] URL users reach Open WebUI at
      def root_url
        "https://#{guest.external_hostname}"
      end

      # @return [CloudModel::Services::Ollama, nil] the Ollama service in the guest
      def ollama_service
        guest&.services&.to_a&.detect { |s| s.is_a?(CloudModel::Services::Ollama) }
      end

      # @return [String, nil] Ollama API the models come from
      def effective_ollama_url
        ollama_url.presence || ollama_service&.local_url
      end

      # @return [Boolean] whether login goes through an OIDC provider
      def oidc?
        oidc_auto_discovery_url.present? && oidc_client_id.present?
      end

      # @return [String] OIDC redirect URI to register with the provider
      def oidc_redirect_uri
        "#{root_url}#{OIDC_CALLBACK_PATH}"
      end

      # @return [Array<String>]
      def oidc_allowed_group_list
        oidc_allowed_groups.to_s.split(',').map(&:strip).reject(&:blank?)
      end

      # @return [Array<String>]
      def oidc_admin_group_list
        oidc_admin_groups.to_s.split(',').map(&:strip).reject(&:blank?)
      end

      # Generates the session key when missing; an existing one is kept.
      # @return [Boolean] whether a key was generated
      def generate_secrets
        return false if secret_key.present?
        self.secret_key = SecureRandom.alphanumeric(48)
        true
      end

      # Environment of the Open WebUI process.
      # @return [Hash{String => String}]
      def environment
        env = {
          'DATA_DIR' => DATA_DIR,
          'WEBUI_URL' => root_url,
          'WEBUI_SECRET_KEY' => secret_key.to_s,
          'OLLAMA_BASE_URL' => effective_ollama_url.to_s,
          # Only the Ollama connection; no preset OpenAI endpoint.
          'ENABLE_OPENAI_API' => 'False',
          'ENABLE_COMMUNITY_SHARING' => community_sharing ? 'True' : 'False',
          'ENABLE_VERSION_UPDATE_CHECK' => 'False',
          # Usage statistics of bundled libraries (vector store, model hub,
          # package analytics).
          'ANONYMIZED_TELEMETRY' => 'False',
          'DO_NOT_TRACK' => 'True',
          'SCARF_NO_ANALYTICS' => 'True',
          'HF_HUB_DISABLE_TELEMETRY' => '1'
        }
        env['WEBUI_NAME'] = webui_name if webui_name.present?
        if embedding_model.present?
          env['RAG_EMBEDDING_ENGINE'] = 'ollama'
          env['RAG_EMBEDDING_MODEL'] = embedding_model
        end

        if oidc?
          env.merge!(
            'ENABLE_OAUTH_SIGNUP' => 'True',
            'ENABLE_LOGIN_FORM' => 'False',
            'ENABLE_SIGNUP' => 'False',
            'DEFAULT_USER_ROLE' => 'user',
            'OAUTH_MERGE_ACCOUNTS_BY_EMAIL' => 'True',
            'OAUTH_CLIENT_ID' => oidc_client_id.to_s,
            'OAUTH_CLIENT_SECRET' => oidc_client_secret.to_s,
            'OPENID_PROVIDER_URL' => oidc_auto_discovery_url.to_s,
            'OPENID_REDIRECT_URI' => oidc_redirect_uri,
            'OAUTH_PROVIDER_NAME' => oidc_name.presence || 'SSO',
            'OAUTH_SCOPES' => oidc_scopes.to_s,
            'OAUTH_UPDATE_NAME_ON_LOGIN' => 'True',
            'OAUTH_UPDATE_EMAIL_ON_LOGIN' => 'True'
          )
          if oidc_allowed_group_list.any? || oidc_admin_group_list.any?
            env.merge!(
              # Open WebUI refuses a login whose groups match none of these,
              # but lets an account without any group in with the default
              # role — so that role is `pending` (waits for an administrator).
              'DEFAULT_USER_ROLE' => 'pending',
              'ENABLE_OAUTH_ROLE_MANAGEMENT' => 'True',
              'OAUTH_ROLES_CLAIM' => oidc_groups_claim.presence || 'groups',
              'OAUTH_ALLOWED_ROLES' => (oidc_allowed_group_list + oidc_admin_group_list).uniq.join(','),
              'OAUTH_ADMIN_ROLES' => oidc_admin_group_list.join(',')
            )
          end
        end
        env
      end

      def stop_timeout
        30
      end

      def ready?
        monitoring_http_get("http://#{guest.private_address}:#{port}/health").code == '200'
      rescue Exception
        false
      end

      # Open WebUI listens on localhost only, so the check runs inside the guest.
      def service_status
        success, output = guest.exec("curl -fsS --max-time 5 #{"http://127.0.0.1:#{port}/health".shellescape}")
        if success
          { healthy: true }
        else
          { key: :not_reachable, error: output.to_s.strip[0, 500], severity: :critical }
        end
      rescue Exception => e
        { key: :not_reachable, error: "#{e.class}\n\n#{e}", severity: :critical }
      end

      private

      def guest_must_have_ollama
        return unless guest
        errors.add :base, :open_webui_needs_ollama if effective_ollama_url.blank?
      end

      def guest_must_have_external_hostname
        return unless guest
        errors.add :base, :open_webui_needs_external_hostname if guest.external_hostname.blank?
      end

      def guest_os_must_have_a_supported_python
        os = guest&.os_version
        return if os.blank? || PYTHON_OS_VERSIONS.include?(CloudModel::ComponentPlatforms.os_key(os))

        errors.add :base, :open_webui_needs_python, os: os, oses: PYTHON_OS_VERSIONS.join(', ')
      end

      def oidc_must_be_complete
        return if oidc_auto_discovery_url.blank? && oidc_client_id.blank?
        errors.add :oidc_client_id, :blank if oidc_client_id.blank?
        errors.add :oidc_auto_discovery_url, :blank if oidc_auto_discovery_url.blank?
      end
    end
  end
end
