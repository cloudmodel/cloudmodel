module CloudModel
  module Services
    # Forgejo self-hosted Git service embedded in a {Guest}.
    #
    # Deploys a Forgejo instance (a lightweight Gitea fork) for Git repository
    # hosting. Health status is derived from the Prometheus metrics endpoint at
    # `/metrics`. All secret material (secret key, tokens, JWT secrets) is
    # stored as model fields and rendered into the Forgejo configuration at
    # deploy time.
    #
    # The release follows a channel ({#forgejo_release_channel}): the LTS
    # line, the current stable line (both resolved by {CloudModel::ForgejoReleases})
    # or a release pinned in {#forgejo_version}. The release is part of the
    # component name (`forgejo@<version>`), so a new release yields a new
    # guest template instead of silently reusing the one built for the old one.
    #
    # Login can be restricted to an external OIDC provider whose `groups`
    # claim is mapped onto Forgejo roles and teams (administrators,
    # restricted users, organisation teams, required claim to limit who may
    # log in). Forgejo Actions runners ({ForgejoRunner}) reference this
    # service and are registered with their shared secret on every deploy.
    #
    # Backups: the data volume (`var/lib/forgejo`) is snapshotted by the
    # volume backup; in addition the service backup takes a `forgejo dump`
    # (database, repositories, LFS, config) and stores it in the backup
    # directory.
    class Forgejo < Base
      include CloudModel::Mixins::BackupTools

      # @!attribute [rw] port
      #   @return [Integer] Forgejo HTTP port (default: 3000)
      field :port, type: Integer, default: 3000

      # @!attribute [rw] forgejo_version
      #   @return [String, nil] Forgejo release to install when
      #     {#forgejo_release_channel} is `pinned`
      field :forgejo_version, type: String, default: nil

      # @!attribute [rw] forgejo_release_channel
      #   @return [String] `lts` (the LTS line), `current` (the newest stable
      #     line) or `pinned` ({#forgejo_version}). Services from before the
      #     channel existed count as pinned when they carry a release, else LTS.
      field :forgejo_release_channel, type: String, default: -> { forgejo_version.present? ? 'pinned' : 'lts' }

      # @!attribute [rw] default_theme
      #   @return [String] Forgejo UI theme name (default: `"forgejo-auto"`)
      field :default_theme, type: String, default: "forgejo-auto"

      # @!attribute [rw] logo_svg
      #   @return [String, nil] custom SVG logo markup to override the default Forgejo logo
      field :logo_svg, type: String, default: nil

      # @!attribute [rw] custom_theme_name
      #   @return [String] name of the custom UI theme (`theme-<name>.css`);
      #     offered next to the built-in themes when {#custom_theme_css} is set
      field :custom_theme_name, type: String, default: "custom"

      # @!attribute [rw] custom_theme_css
      #   @return [String, nil] stylesheet of the custom UI theme. Best kept to
      #     overriding Forgejo's CSS variables on top of a built-in theme
      #     (`@import "./theme-forgejo-auto.css";`), which survives upgrades
      #     better than selectors do.
      field :custom_theme_css, type: String, default: nil

      # @!attribute [rw] secret_key
      #   @return [String, nil] global secret key for CSRF and session signing
      field :secret_key, type: String, default: nil

      # @!attribute [rw] internal_token
      #   @return [String, nil] JWT token for internal API calls between Forgejo components
      field :internal_token, type: String, default: nil

      # @!attribute [rw] lfs_jwt_secret
      #   @return [String, nil] secret used to sign Git LFS JWT tokens
      field :lfs_jwt_secret, type: String, default: nil

      # @!attribute [rw] oauth_jwt_secret
      #   @return [String, nil] secret used to sign OAuth2 JWT tokens
      field :oauth_jwt_secret, type: String, default: nil

      # @!attribute [rw] external_login_only
      #   @return [Boolean] the OIDC login source is the only way in: the
      #     built-in sign-in flow, HTTP basic auth with passwords and local
      #     registration are switched off (local admins remain manageable
      #     with the CLI). Only honoured when {#oidc?} is true.
      field :external_login_only, type: Mongoid::Boolean, default: false

      # @!attribute [rw] require_signin_view
      #   @return [Boolean] nothing is shown without signing in: pages and
      #     API calls of anonymous visitors are refused, which also closes the
      #     user search of the API and anonymous clones over HTTP. Switch off
      #     only for an instance that is meant to host public repositories.
      field :require_signin_view, type: Mongoid::Boolean, default: true

      # @!attribute [rw] enable_openid_signin
      #   @return [Boolean] allow signing in via legacy OpenID 2.0 providers
      field :enable_openid_signin, type: Mongoid::Boolean, default: false

      # @!attribute [rw] enable_openid_signup
      #   @return [Boolean] allow self-registration via legacy OpenID 2.0 providers
      field :enable_openid_signup, type: Mongoid::Boolean, default: false

      # @!attribute [rw] oidc_name
      #   @return [String, nil] name of the OIDC login source (e.g. `"sso"`);
      #     when blank no external login source is provisioned
      field :oidc_name, type: String, default: nil

      # @!attribute [rw] oidc_auto_discovery_url
      #   @return [String, nil] OIDC `.well-known/openid-configuration` URL of the provider
      field :oidc_auto_discovery_url, type: String, default: nil

      # @!attribute [rw] oidc_client_id
      #   @return [String, nil] OAuth2 client id registered with the provider
      field :oidc_client_id, type: String, default: nil

      # @!attribute [rw] oidc_client_secret
      #   @return [String, nil] OAuth2 client secret registered with the provider
      field :oidc_client_secret, type: String, default: nil

      # @!attribute [rw] oidc_scopes
      #   @return [String] space separated scopes requested from the provider
      field :oidc_scopes, type: String, default: "openid profile email groups"

      # @!attribute [rw] oidc_skip_local_2fa
      #   @return [Boolean] do not ask for Forgejo's own second factor after a
      #     login through this source (the provider already enforced it)
      field :oidc_skip_local_2fa, type: Mongoid::Boolean, default: false

      # @!attribute [rw] oidc_auto_registration
      #   @return [Boolean] create a Forgejo account on the first login through
      #     the source; off means unknown users are sent to the link-account page
      field :oidc_auto_registration, type: Mongoid::Boolean, default: true

      # @!attribute [rw] oidc_account_linking
      #   @return [String] how an OIDC identity meets an existing local account:
      #     `disabled`, `login` (link after a local login) or `auto` (by email)
      field :oidc_account_linking, type: String, default: "login"

      # @!attribute [rw] oidc_username_source
      #   @return [String] where the Forgejo user name of an auto-registered
      #     account comes from: `nickname` (preferred_username claim), `email`
      #     (local part) or `userid` (subject)
      field :oidc_username_source, type: String, default: "nickname"

      # @!attribute [rw] oidc_group_claim
      #   @return [String, nil] claim carrying the user's groups (e.g. `"groups"`)
      field :oidc_group_claim, type: String, default: "groups"

      # @!attribute [rw] oidc_admin_group
      #   @return [String, nil] group whose members become site administrators
      field :oidc_admin_group, type: String, default: nil

      # @!attribute [rw] oidc_restricted_group
      #   @return [String, nil] group whose members become restricted users
      field :oidc_restricted_group, type: String, default: nil

      # @!attribute [rw] oidc_required_claim_name
      #   @return [String, nil] claim that must be present to log in (e.g. `"groups"`)
      field :oidc_required_claim_name, type: String, default: nil

      # @!attribute [rw] oidc_required_claim_value
      #   @return [String, nil] value the required claim must carry (for list
      #     claims such as `groups`: must contain)
      field :oidc_required_claim_value, type: String, default: nil

      # @!attribute [rw] oidc_group_team_map
      #   @return [String, nil] JSON mapping groups to organisation teams, e.g.
      #     `{"developers": {"myorg": ["developers"]}}`
      field :oidc_group_team_map, type: String, default: nil

      # @!attribute [rw] oidc_group_team_map_removal
      #   @return [Boolean] also remove users from mapped teams when the group
      #     disappears from their claims
      field :oidc_group_team_map_removal, type: Mongoid::Boolean, default: false

      # @!attribute [rw] mailer_enabled
      #   @return [Boolean] send mail: through the guest's sendmail (msmtp
      #     relay), or through an SMTP server when {#smtp_host} is set
      field :mailer_enabled, type: Mongoid::Boolean, default: true

      # @!attribute [rw] smtp_host
      #   @return [String, nil] SMTP server to submit mail to (STARTTLS);
      #     blank keeps the guest's sendmail
      field :smtp_host, type: String, default: nil

      # @!attribute [rw] smtp_port
      #   @return [Integer] port of the SMTP server
      field :smtp_port, type: Integer, default: 587

      # @!attribute [rw] smtp_user
      #   @return [String, nil] SMTP login; blank submits without authentication
      field :smtp_user, type: String, default: nil

      # @!attribute [rw] smtp_password
      #   @return [String, nil] password of the SMTP login; written to app.ini only
      field :smtp_password, type: String, default: nil

      # @!attribute [rw] mail_from
      #   @return [String, nil] sender address; blank uses `forgejo@<external hostname>`
      field :mail_from, type: String, default: nil

      # @!attribute [rw] packages_enabled
      #   @return [Boolean] enable the package registry (container images, gems, npm, …)
      field :packages_enabled, type: Mongoid::Boolean, default: true

      # @!attribute [rw] secret_scanning
      #   @return [Boolean] reject pushes that add secrets: a pre-receive hook
      #     runs gitleaks over the pushed commits in every repository
      field :secret_scanning, type: Mongoid::Boolean, default: true

      # @!attribute [rw] secret_scanning_allowlist_paths
      #   @return [Array<String>] path regexes (Go syntax) gitleaks ignores,
      #     e.g. test fixtures with throwaway keys
      field :secret_scanning_allowlist_paths, type: Array, default: []

      # @!attribute [rw] gitleaks_version
      #   @return [String, nil] gitleaks release; blank uses the component worker default
      field :gitleaks_version, type: String, default: nil

      # @!attribute [rw] actions_enabled
      #   @return [Boolean] enable Forgejo Actions (workflows run on registered {ForgejoRunner}s)
      field :actions_enabled, type: Mongoid::Boolean, default: true

      # @!attribute [rw] actions_default_url
      #   @return [String] base URL for relative `uses:` references in workflows
      field :actions_default_url, type: String, default: "https://data.forgejo.org"

      ACCOUNT_LINKING_MODES = %w[disabled login auto].freeze
      USERNAME_SOURCES = %w[nickname email userid].freeze
      RELEASE_CHANNELS = (CloudModel::ForgejoReleases::CHANNELS + %w[pinned]).freeze
      # Forgejo's own `[ui] THEMES` default.
      BUILTIN_THEMES = %w[
        forgejo-auto forgejo-light forgejo-dark gitea-auto gitea-light gitea-dark
        forgejo-auto-deuteranopia-protanopia forgejo-light-deuteranopia-protanopia forgejo-dark-deuteranopia-protanopia
        forgejo-auto-tritanopia forgejo-light-tritanopia forgejo-dark-tritanopia
      ].freeze

      validates :forgejo_release_channel, inclusion: { in: RELEASE_CHANNELS }
      validates :forgejo_version, presence: true, if: :forgejo_version_pinned?
      validates :forgejo_version, format: { with: /\A\d+\.\d+\.\d+\z/ }, allow_blank: true
      validate :forgejo_release_must_not_go_back_a_line
      validates :oidc_account_linking, inclusion: { in: ACCOUNT_LINKING_MODES }
      # A backtick or line break would end the quoted PASSWD value in app.ini.
      validates :smtp_password, format: { without: /[`\r\n]/ }, allow_blank: true
      validates :smtp_password, presence: true, if: -> { smtp_host.present? && smtp_user.present? }
      validates :oidc_username_source, inclusion: { in: USERNAME_SOURCES }
      validate :oidc_group_team_map_must_be_json
      validates :custom_theme_name, format: { with: /\A[a-z0-9][a-z0-9_-]*\z/ }, exclusion: { in: BUILTIN_THEMES }, if: :custom_theme?
      validates :default_theme, inclusion: { in: ->(service) { service.themes } }

      # @return [Boolean] whether an external OIDC login source should be configured
      def oidc?
        oidc_name.present? && oidc_auto_discovery_url.present? && oidc_client_id.present?
      end

      # @return [Boolean] whether local sign-in is switched off in favour of the OIDC source
      def external_login_only?
        external_login_only && oidc?
      end

      # @return [Array<String>] the scopes requested from the OIDC provider
      def oidc_scope_list
        oidc_scopes.to_s.split(/[\s,]+/).reject(&:blank?).uniq
      end

      # @return [Boolean] whether the release is pinned in {#forgejo_version}
      def custom_theme?
        custom_theme_css.present?
      end

      # Themes users can choose from: the built-in ones and the custom theme.
      def themes
        custom_theme? ? BUILTIN_THEMES + [custom_theme_name] : BUILTIN_THEMES
      end

      def forgejo_version_pinned?
        forgejo_release_channel == 'pinned'
      end

      # @return [String] the Forgejo release this service runs on
      def effective_forgejo_version
        self.class.forgejo_release_for forgejo_release_channel, forgejo_version
      end

      # What the guest's `forgejo-update` needs to follow the release line
      # (see {CloudModel::Workers::Mixins::ReleaseUpdates}).
      # @return [Hash, nil] nil when the release is pinned
      def release_update
        return nil if forgejo_version_pinned?

        {
          name: 'forgejo',
          binary: '/usr/bin/forgejo',
          line: CloudModel::ForgejoReleases.line_of(effective_forgejo_version),
          releases_url: 'https://codeberg.org/api/v1/repos/forgejo/forgejo/releases',
          download_url: 'https://codeberg.org/forgejo/forgejo/releases/download',
          fingerprint: CloudModel::Workers::Components::ForgejoComponentWorker::FORGEJO_RELEASE_KEY,
          unit: 'forgejo',
          health_url: "http://127.0.0.1:#{port}/api/healthz"
        }
      end

      # @param channel [String] one of {RELEASE_CHANNELS}
      # @param pinned_version [String, nil] the release for `pinned`
      # @return [String, nil]
      def self.forgejo_release_for channel, pinned_version
        channel == 'pinned' ? pinned_version.presence : CloudModel::ForgejoReleases.version(channel)
      end

      # @return [String] sender address for notification mails
      def effective_mail_from
        mail_from.presence || "forgejo@#{guest.external_hostname}"
      end

      # @return [Boolean] whether mail goes to an SMTP server instead of sendmail
      def mailer_smtp?
        smtp_host.present?
      end

      # The keys of app.ini's [mailer] section below ENABLED, in order.
      # The password is quoted in backticks, Forgejo's way to take it literally.
      # @return [Hash{String => String, Integer}]
      def mailer_settings
        settings = if mailer_smtp?
          smtp = { 'PROTOCOL' => 'smtp+starttls', 'SMTP_ADDR' => smtp_host, 'SMTP_PORT' => smtp_port.presence || 587 }
          smtp.merge!('USER' => smtp_user, 'PASSWD' => "`#{smtp_password}`") if smtp_user.present?
          smtp
        else
          { 'PROTOCOL' => 'sendmail', 'SENDMAIL_PATH' => '/usr/sbin/sendmail' }
        end
        settings.merge('FROM' => effective_mail_from)
      end

      def kind
        :forgejo
      end

      # Forgejo is a self-contained authenticated web application (its own
      # session/CSRF/JWT secrets), so it may be exposed to public networks.
      def allow_public_service?
        true
      end

      def components_needed
        components = [:"forgejo@#{effective_forgejo_version}"]
        components << :"gitleaks@#{effective_gitleaks_version}" if secret_scanning
        (components + super).uniq
      end

      # @return [String] the gitleaks release used for secret scanning
      def effective_gitleaks_version
        gitleaks_version.presence || CloudModel::Workers::Components::GitleaksComponentWorker::GITLEAKS_VERSION
      end

      # Allowlist paths as one editable line.
      # @return [String]
      def secret_scanning_allowlist_paths_list
        secret_scanning_allowlist_paths.join(', ')
      end

      # @param value [String] comma or newline separated path regexes
      def secret_scanning_allowlist_paths_list=(value)
        self.secret_scanning_allowlist_paths = value.to_s.split(/[\n,]+/).map(&:strip).reject(&:blank?)
      end

      def used_ports
        [[port, :tcp]]
      end

      # @return [String] base URL runners and users reach this instance at
      def root_url
        "https://#{guest.external_hostname}/"
      end

      # Actions runners ({ForgejoRunner} services, usually in other guests) that
      # register with this instance.
      #
      # @return [Array<CloudModel::Services::ForgejoRunner>]
      def actions_runners
        return [] if new_record?

        CloudModel::Guest.where("services._type" => "CloudModel::Services::ForgejoRunner", "services.forgejo_service_id" => id.to_s).flat_map do |g|
          g.services.select { |s| s.is_a?(CloudModel::Services::ForgejoRunner) && s.forgejo_service_id == id.to_s }
        end
      end

      # Custom path (branding, templates) on the root image: everything under
      # the work dir lives on the data volume, which the deploy cannot write.
      CUSTOM_PATH = "/etc/forgejo/custom".freeze

      # Forgejo CLI as argv, run with the deployed config, work dir and custom path.
      # @return [Array<String>]
      def self.cli_argv
        %W[env GITEA_WORK_DIR=/var/lib/forgejo GITEA_CUSTOM=#{CUSTOM_PATH} forgejo --config /etc/forgejo/app.ini]
      end

      # Runs a CLI argv as the forgejo user without an inner shell (one level
      # of quoting, whatever the values contain).
      # @param argv [Array<String>]
      # @return [String] shell command line
      def self.as_forgejo(argv)
        Shellwords.join(%w[runuser -u forgejo --] + argv)
      end

      # Flags of the OIDC login source (without the add/update verb). Every
      # mapping flag is present, empty when unset, so a cleared field clears
      # the source on the next provisioning run.
      # @return [Array<String>]
      def oidc_login_source_flags
        flags = [
          '--name', oidc_name.to_s,
          '--provider', 'openidConnect',
          '--key', oidc_client_id.to_s,
          '--secret', oidc_client_secret.to_s,
          '--auto-discover-url', oidc_auto_discovery_url.to_s,
          "--skip-local-2fa=#{oidc_skip_local_2fa ? 'true' : 'false'}",
          '--group-claim-name', oidc_group_claim.to_s,
          '--admin-group', oidc_admin_group.to_s,
          '--restricted-group', oidc_restricted_group.to_s,
          '--required-claim-name', oidc_required_claim_name.to_s,
          '--required-claim-value', oidc_required_claim_value.to_s,
          '--group-team-map', oidc_group_team_map.to_s,
          "--group-team-map-removal=#{oidc_group_team_map_removal ? 'true' : 'false'}"
        ]
        oidc_scope_list.each { |scope| flags += ['--scopes', scope] }
        flags
      end

      # CLI argv that registers or updates a runner with its shared secret;
      # idempotent on the Forgejo side.
      #
      # @param runner [CloudModel::Services::ForgejoRunner]
      # @return [Array<String>]
      def runner_registration_argv(runner)
        argv = self.class.cli_argv + ['forgejo-cli', 'actions', 'register',
          '--name', runner.effective_runner_name,
          '--labels', runner.label_names.join(','),
          '--secret', runner.registration_secret.to_s]
        argv += ['--scope', runner.scope] if runner.scope.present?
        argv
      end

      # @param runner [CloudModel::Services::ForgejoRunner]
      # @return [String] shell command (as the forgejo user)
      def runner_registration_command(runner)
        self.class.as_forgejo runner_registration_argv(runner)
      end

      # Registers a runner on the running instance (via `lxc exec`), so a newly
      # deployed runner can connect without redeploying this service.
      #
      # @param runner [CloudModel::Services::ForgejoRunner]
      # @return [String] command output
      # @raise [RuntimeError] when the registration fails
      def register_actions_runner!(runner)
        guest.exec! runner_registration_command(runner), "Failed to register runner #{runner.effective_runner_name}"
      end

      def backupable?
        true
      end

      # The data volume holding database, repositories, LFS and packages.
      def backup_data_mount_point
        'var/lib/forgejo'
      end

      # Service-level backup: a `forgejo dump` (zip with database, repositories,
      # LFS, custom files and app.ini), taken inside the guest as the forgejo
      # user, pulled to the host and fetched into the backup directory.
      # @return [Boolean]
      def backup
        return false unless has_backups

        timestamp = Time.now.strftime "%Y%m%d%H%M%S"
        target = "#{backup_directory}/#{timestamp}"
        guest_file = "/var/lib/forgejo/forgejo-dump-#{timestamp}.zip"
        host_file = "/tmp/#{guest.name}-forgejo-dump-#{timestamp}.zip"

        FileUtils.mkdir_p target

        success, output = guest.exec self.class.as_forgejo(self.class.cli_argv + ['dump', '--type', 'zip', '--file', guest_file])
        unless success
          CloudModel.backup_log "forgejo dump failed: #{output.to_s.strip.lines.last.to_s.strip}"
          FileUtils.rm_rf target
          return false
        end

        guest.host.exec! "#{guest.host.lxc_bin} file pull #{guest.current_lxd_container.name.shellescape}#{guest_file} #{host_file.shellescape}", "Failed to pull forgejo dump from guest"
        guest.host.sftp.download! host_file, "#{target}/forgejo-dump.zip"

        FileUtils.rm_f "#{backup_directory}/latest"
        # Relative link: survives Capistrano release pruning.
        FileUtils.ln_s timestamp, "#{backup_directory}/latest"
        record_successful_backup
        cleanup_backups

        true
      rescue Exception => e
        CloudModel.backup_log "forgejo dump failed: #{e.message}"
        FileUtils.rm_rf target
        false
      ensure
        guest.exec "rm -f #{guest_file.shellescape}" rescue nil
        guest.host.exec "rm -f #{host_file.shellescape}" rescue nil
      end

      # Restoring a dump is a manual procedure (`forgejo restore` does not
      # exist; the zip is unpacked into a stopped instance), see the Forgejo
      # backup documentation.
      def restore timestamp='latest'
        raise CloudModel::BackupError, "Forgejo dumps are restored by hand: unpack #{backup_directory}/#{timestamp}/forgejo-dump.zip into a stopped instance"
      end

      # Git pushes in flight finish within seconds; the longest part is
      # Forgejo flushing its queues.
      def stop_timeout
        60
      end

      def ready?
        monitoring_http_get("http://#{guest.private_address}:#{port}/api/healthz").code == '200'
      rescue Exception
        false
      end

      def service_status
        uri = URI("http://#{guest.private_address}:#{port}/metrics")

        data = {}

        begin
          res = nil

          Net::HTTP.start(uri.host, uri.port,
            :use_ssl => uri.scheme == 'https',
            :verify_mode => OpenSSL::SSL::VERIFY_NONE) do |http|

            req = Net::HTTP::Get.new uri.request_uri

            res = http.request req
          end
        rescue Exception => e
           return {key: :not_reachable, error: "#{e.class}\n\n#{e.to_s}", severity: :critical}
        end

        if res.code == '404'
          return {key: :not_found, error: "Metrics not found, but server answering", severity: :warning}
        end

        begin
          res.body.lines.each do |line|
            if line =~ /^\#/
            else
              key, value = line.split(' ')
              data[key] = value
            end
          end
        rescue Exception => e
          {key: :not_parsable, error: "#{e.class}\n\n#{e.to_s}", severity: :critical}
        end

        data
      end

      private

      # Forgejo migrates its database on start and refuses a database written
      # by a newer release, so a deployed service must not move to an older
      # release line (e.g. from current back to LTS).
      def forgejo_release_must_not_go_back_a_line
        return if new_record?
        return unless forgejo_release_channel_changed? || forgejo_version_changed?

        was = self.class.forgejo_release_for(forgejo_release_channel_was, forgejo_version_was)
        now = effective_forgejo_version
        return if was.blank? || now.blank?

        was_line = CloudModel::ForgejoReleases.line_of(was)
        now_line = CloudModel::ForgejoReleases.line_of(now)
        if Gem::Version.new(now_line) < Gem::Version.new(was_line)
          errors.add :forgejo_release_channel, :forgejo_downgrade, from: was, to: now
        end
      rescue KeyError, ArgumentError
        nil
      end

      def oidc_group_team_map_must_be_json
        return if oidc_group_team_map.blank?

        parsed = JSON.parse(oidc_group_team_map)
        errors.add :oidc_group_team_map, :invalid unless parsed.is_a?(Hash)
      rescue JSON::ParserError
        errors.add :oidc_group_team_map, :invalid
      end
    end
  end
end
