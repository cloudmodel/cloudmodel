module CloudModel
  module WebApps
    # Nextcloud file-sharing and collaboration web application.
    #
    # The release named by {#effective_nextcloud_version} is fetched into the
    # root image at {.app_folder} (signature checked against
    # {RELEASE_KEY}). Nextcloud itself lives in {LIVE_DIR}, meant to be a
    # data volume: code, `config/config.php`, the data directory and the
    # apps installed from the app store. A data volume is not mounted while
    # the guest is deployed, so everything that needs it happens when the
    # guest starts, in `nextcloud_provision.service`: it creates database
    # and user, brings the code in {LIVE_DIR} to the release of the image,
    # installs or upgrades Nextcloud, sets the system configuration,
    # installs the apps and converges the OIDC provider. It runs on every
    # boot and only changes what differs, so a redeploy with changed fields
    # converges the instance and an existing installation is taken over as
    # it is.
    #
    # Login through an OIDC provider ({#oidc?}) uses the `user_oidc` app.
    # {#oidc_uid_claim} names the claim that carries the account name; with
    # {#oidc_unique_uid} off it is taken literally, and an account of that
    # name that exists already is used instead of a new one. With
    # {#oidc_bearer} on, API and WebDAV requests may authenticate with an
    # access token of the provider (checked at its userinfo endpoint).
    class NextcloudWebApp < ::CloudModel::WebApp
      # Release installed when {#nextcloud_version} is blank and the guest
      # holds no Nextcloud yet.
      NEXTCLOUD_VERSION = '35.0.4'.freeze
      # Nextcloud Security <security@nextcloud.com>, signs the releases.
      RELEASE_KEY = '28806A878AE423A28372792ED75899B9A724937A'.freeze
      # The key server hands this key out without its user id, which gpg
      # does not import; where the key comes from does not matter, the
      # signature has to be made by {RELEASE_KEY}.
      RELEASE_KEY_URL = 'https://nextcloud.com/nextcloud.asc'.freeze
      RELEASE_URL = 'https://download.nextcloud.com/server/releases'.freeze
      # Where Nextcloud runs from; a data volume.
      LIVE_DIR = '/var/www/nextcloud'.freeze
      DATA_DIR = '/var/www/nextcloud/data'.freeze
      # Provisioning script; carries the passwords, hence root only.
      PROVISION_SCRIPT = '/etc/nextcloud/provision.sh'.freeze
      # User the web server and PHP run as.
      WEB_USER = 'www'.freeze

      # @!attribute [rw] nextcloud_version
      #   @return [String, nil] Nextcloud release, e.g. `"34.0.5"`. Blank
      #     installs {NEXTCLOUD_VERSION} into an empty guest and leaves the
      #     code of an existing installation alone.
      field :nextcloud_version, type: String, default: nil

      # @!attribute [rw] mysql_host
      #   @return [String] MariaDB hostname (default: `"localhost"`)
      field :mysql_host, type: String, default: 'localhost'

      # @!attribute [rw] mysql_port
      #   @return [Integer] MariaDB port (default: 3306)
      field :mysql_port, type: Integer, default: 3306

      # @!attribute [rw] mysql_user
      #   @return [String] MariaDB user (default: `"nextcloud"`)
      field :mysql_user, type: String, default: 'nextcloud'

      # @!attribute [rw] mysql_passwd
      #   @return [String, nil] MariaDB password; auto-generated on create
      field :mysql_passwd, type: String, default: nil

      # @!attribute [rw] mysql_database
      #   @return [String] MariaDB database name (default: `"nextcloud"`)
      field :mysql_database, type: String, default: 'nextcloud'

      # @!attribute [rw] nextcloud_instanceid
      #   @return [String, nil] kept for existing documents; Nextcloud
      #     generates its instance id itself when it is installed
      field :nextcloud_instanceid, type: String, default: nil

      # @!attribute [rw] nextcloud_passwordsalt
      #   @return [String, nil] kept for existing documents, see {#nextcloud_instanceid}
      field :nextcloud_passwordsalt, type: String, default: nil

      # @!attribute [rw] admin_user
      #   @return [String] administrator created when Nextcloud is installed
      field :admin_user, type: String, default: 'admin'

      # @!attribute [rw] admin_passwd
      #   @return [String, nil] its password; auto-generated on create and
      #     only used for the installation
      field :admin_passwd, type: String, default: nil

      # @!attribute [rw] default_phone_region
      #   @return [String, nil] ISO 3166-1 country code for phone numbers
      #     without a prefix, e.g. `"DE"`
      field :default_phone_region, type: String, default: nil

      # @!attribute [rw] apps
      #   @return [Array<String>] ids of apps from the app store to install
      #     and enable, e.g. `["calendar", "contacts"]`
      field :apps, type: Array, default: []

      # @!attribute [rw] oidc_name
      #   @return [String] identifier of the provider in `user_oidc`, shown
      #     on the login button
      field :oidc_name, type: String, default: 'sso'

      # @!attribute [rw] oidc_auto_discovery_url
      #   @return [String, nil] `.well-known/openid-configuration` URL of the provider
      field :oidc_auto_discovery_url, type: String, default: nil

      # @!attribute [rw] oidc_client_id
      #   @return [String, nil] client id registered with the provider; its
      #     redirect URI is {#oidc_redirect_uri}
      field :oidc_client_id, type: String, default: nil

      # @!attribute [rw] oidc_client_secret
      #   @return [String, nil] client secret registered with the provider
      field :oidc_client_secret, type: String, default: nil

      # @!attribute [rw] oidc_scopes
      #   @return [String] space separated scopes requested from the provider
      field :oidc_scopes, type: String, default: 'openid email profile'

      # @!attribute [rw] oidc_uid_claim
      #   @return [String] claim that carries the account name
      field :oidc_uid_claim, type: String, default: 'sub'

      # @!attribute [rw] oidc_unique_uid
      #   @return [Boolean] hash the claim together with the provider into
      #     the account name (the default of `user_oidc`). Off takes the
      #     claim literally, which is what lets an existing account of that
      #     name be used.
      field :oidc_unique_uid, type: Mongoid::Boolean, default: true

      # @!attribute [rw] oidc_auto_provision
      #   @return [Boolean] create an account for a login nobody has an
      #     account for; off refuses such a login
      field :oidc_auto_provision, type: Mongoid::Boolean, default: true

      # @!attribute [rw] oidc_bearer
      #   @return [Boolean] accept access tokens of the provider on API and
      #     WebDAV requests
      field :oidc_bearer, type: Mongoid::Boolean, default: false

      # @!attribute [rw] oidc_local_login
      #   @return [Boolean] offer Nextcloud's own login form next to the
      #     provider. Off sends everyone who opens the login page straight
      #     to the provider; `/login?direct=1` still reaches the form, for
      #     the administrator created at installation.
      field :oidc_local_login, type: Mongoid::Boolean, default: true

      # @!attribute [rw] smtp_host
      #   @return [String, nil] server Nextcloud hands its mail to
      #     (notifications, invitations to events); blank leaves the mail
      #     settings of the installation as they are
      field :smtp_host, type: String, default: nil

      # @!attribute [rw] smtp_port
      #   @return [Integer] its port: TLS is started on the connection,
      #     on 465 it is spoken from the start
      field :smtp_port, type: Integer, default: 587

      # @!attribute [rw] smtp_user
      #   @return [String, nil] login at the server; blank sends without login
      field :smtp_user, type: String, default: nil

      # @!attribute [rw] smtp_password
      #   @return [String, nil] its password; written to Nextcloud's configuration only
      field :smtp_password, type: String, default: nil

      # @!attribute [rw] mail_from
      #   @return [String, nil] address the mail comes from
      field :mail_from, type: String, default: nil

      # MySQL identifiers are interpolated unescaped into SQL, so restrict
      # them to a safe character set.
      validates :mysql_user, :mysql_database, format: { with: /\A[a-zA-Z0-9_]+\z/ }
      validates :nextcloud_version, format: { with: /\A\d+\.\d+\.\d+\z/ }, allow_blank: true
      validates :admin_user, format: { with: /\A[a-zA-Z0-9_.@-]+\z/ }
      validates :default_phone_region, format: { with: /\A[A-Z]{2}\z/ }, allow_blank: true
      validates :oidc_name, :oidc_uid_claim, format: { with: /\A[a-zA-Z0-9_.-]+\z/ }
      validates :oidc_auto_discovery_url, format: { with: %r{\Ahttps://\S+\z} }, allow_blank: true
      validates :smtp_host, format: { with: /\A[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?\z/ }, allow_blank: true
      validates :smtp_port, numericality: { only_integer: true, greater_than: 0, less_than: 65_536 }
      validates :mail_from, format: { with: /\A[^@\s]+@[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?\z/ }, allow_blank: true
      validates :mail_from, presence: true, if: -> { smtp_host.present? }
      validates :smtp_password, presence: true, if: -> { smtp_host.present? && smtp_user.present? }
      validate :apps_must_be_app_ids
      validate :oidc_must_be_complete

      before_create :set_mysql_passwd
      before_create :set_admin_passwd

      def set_mysql_passwd
        self.mysql_passwd = SecureRandom.alphanumeric 16
      end

      def set_admin_passwd
        self.admin_passwd ||= SecureRandom.alphanumeric 24
      end

      # @param list [Array<String>, String] app ids, as array or separated
      #   by commas or white space
      def apps= list
        list = list.split(/[\s,]+/) if list.is_a?(String)
        self[:apps] = Array(list).map { |app| app.to_s.strip }.reject(&:blank?).uniq
      end

      def needed_components
        [:php, :php_mysql, :php_imagemagick]
      end

      def additional_allowed_params
        [
          :nextcloud_version, :mysql_host, :mysql_port, :mysql_user, :mysql_database, :admin_user,
          :default_phone_region, :apps, :oidc_name, :oidc_auto_discovery_url, :oidc_client_id,
          :oidc_client_secret, :oidc_scopes, :oidc_uid_claim, :oidc_unique_uid, :oidc_auto_provision,
          :oidc_bearer, :oidc_local_login, :smtp_host, :smtp_port, :smtp_user, :smtp_password, :mail_from,
          { apps: [] }
        ]
      end

      # @return [Boolean] whether Nextcloud sends its mail through {#smtp_host}
      def mailer_smtp?
        smtp_host.present?
      end

      # @return [String] the release fetched into the root image
      def effective_nextcloud_version
        nextcloud_version.presence || NEXTCLOUD_VERSION
      end

      # @return [Boolean] whether login goes through an OIDC provider
      def oidc?
        oidc_auto_discovery_url.present? && oidc_client_id.present?
      end

      # @return [Array<String>] apps to install and enable; `user_oidc`
      #   comes with an OIDC provider
      def effective_apps
        (apps.to_a + (oidc? ? %w[user_oidc] : [])).uniq
      end

      # @param base_uri [String] where the location serves Nextcloud
      # @return [String] OIDC redirect URI to register with the provider
      def oidc_redirect_uri base_uri
        "#{base_uri.to_s.chomp('/')}/apps/user_oidc/code"
      end

      # Arguments of `occ user_oidc:provider` that add or update the provider.
      # @return [Array<String>]
      def oidc_provider_arguments
        [
          oidc_name,
          "--clientid=#{oidc_client_id}",
          "--clientsecret=#{oidc_client_secret}",
          "--discoveryuri=#{oidc_auto_discovery_url}",
          "--scope=#{oidc_scopes}",
          "--mapping-uid=#{oidc_uid_claim}",
          "--unique-uid=#{oidc_unique_uid ? 1 : 0}",
          "--check-bearer=#{oidc_bearer ? 1 : 0}",
          # On logout the provider is shown the user's token, so it can tell
          # the request comes from this instance and end what it issued to it.
          '--send-id-token-hint=1'
        ]
      end

      # Fetches the release into the root image and checks its signature.
      # rsync and bzip2 are what the provisioning script and the archive need.
      # @return [String] shell command, run in the deploy chroot
      def fetch_app_command
        archive = "nextcloud-#{effective_nextcloud_version}.tar.bz2"
        url = "#{RELEASE_URL}/#{archive}"
        [
          'export DEBIAN_FRONTEND=noninteractive',
          'apt-get install -y rsync bzip2 curl gnupg',
          "mkdir -p /opt/web-app #{File.dirname(PROVISION_SCRIPT)}",
          'cd /opt/web-app',
          'rm -rf nextcloud',
          "curl -fsSLO #{url.shellescape}",
          "curl -fsSLO #{"#{url}.asc".shellescape}",
          "curl -fsSL #{RELEASE_KEY_URL.shellescape} | gpg --batch --no-tty --import",
          "gpg --batch --no-tty --status-fd 1 --verify #{archive}.asc #{archive} | grep -qE #{"^\\[GNUPG:\\] VALIDSIG .* #{RELEASE_KEY}$".shellescape}",
          'gpgconf --kill all',
          "tar xjf #{archive}",
          "rm -f #{archive} #{archive}.asc",
          'chown -R root:root /opt/web-app/nextcloud'
        ] * ' && '
      end

      def config_files_to_render
        {
          'cloud_model/web_apps/nextcloud_web_app/provision.sh' => [PROVISION_SCRIPT, 0700],
          'cloud_model/web_apps/nextcloud_web_app/nextcloud_provision.service' => ["/etc/systemd/system/nextcloud_provision.service", 0644],
          'cloud_model/web_apps/nextcloud_web_app/nextcloudcron.service' => ["/etc/systemd/system/nextcloudcron.service", 0644],
          'cloud_model/web_apps/nextcloud_web_app/nextcloudcron.timer' => ["/etc/systemd/system/nextcloudcron.timer", 0644],
        }
      end

      def configure
        [
          ["mkdir -p /etc/systemd/system/timers.target.wants /etc/systemd/system/multi-user.target.wants /etc/systemd/system/nginx.service.requires", "create unit directories"],
          ["ln -sf /etc/systemd/system/nextcloudcron.timer /etc/systemd/system/timers.target.wants/nextcloudcron.timer", "enable nextcloudcron timer"],
          ["ln -sf /etc/systemd/system/nextcloud_provision.service /etc/systemd/system/multi-user.target.wants/nextcloud_provision.service", "enable nextcloud provisioning"],
          # Ordering alone lets the web server start after a failed run; a
          # Nextcloud that is not installed offers its setup page to anyone.
          ["ln -sf /etc/systemd/system/nextcloud_provision.service /etc/systemd/system/nginx.service.requires/nextcloud_provision.service", "serve only after provisioning succeeded"]
        ]
      end

      private

      def apps_must_be_app_ids
        errors.add :apps, :invalid unless apps.to_a.all? { |app| app.to_s.match?(/\A[a-z0-9_]+\z/) }
      end

      def oidc_must_be_complete
        return if oidc_auto_discovery_url.blank? && oidc_client_id.blank?
        errors.add :oidc_client_id, :blank if oidc_client_id.blank?
        errors.add :oidc_auto_discovery_url, :blank if oidc_auto_discovery_url.blank?
      end
    end
  end
end
