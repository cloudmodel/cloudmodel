module CloudModel
  module Services
    # Jitsi Meet video-conferencing service embedded in a {Guest}.
    #
    # Deploys the Jitsi stack (Meet, Videobridge, Jicofo). Exposes four ports:
    # the main media UDP port, the Videobridge HTTP port, a STUN port, and a
    # TURN/TLS port. Service status is not actively probed (returns `{}`).
    class Jitsi < Base
      # @!attribute [rw] port
      #   @return [Integer] main media UDP port (default: 10000)
      field :port, type: Integer, default: 10000

      # @!attribute [rw] videobridge_port
      #   @return [Integer] Videobridge HTTP/colibri port (default: 9090)
      field :videobridge_port, type: Integer, default: 9090

      # @!attribute [rw] stun_port
      #   @return [Integer] STUN UDP port (default: 3478)
      field :stun_port, type: Integer, default: 3478

      # @!attribute [rw] turn_port
      #   @return [Integer] TURN/TLS TCP port (default: 5349)
      field :turn_port, type: Integer, default: 5349

      # @!attribute [rw] jicofo_stats_port
      #   @return [Integer] Jicofo REST port exposing `/stats` health data
      #     (default: 8888). Internal port used only for monitoring, not a
      #     publicly exposed service port.
      field :jicofo_stats_port, type: Integer, default: 8888

      # @!attribute [rw] app_name
      #   @return [String] product name shown in the UI (interface_config `APP_NAME`)
      field :app_name, type: String, default: "Jitsi Meet"

      # @!attribute [rw] provider_name
      #   @return [String, nil] operator name shown in the UI (`PROVIDER_NAME`)
      field :provider_name, type: String, default: nil

      # @!attribute [rw] watermark_link
      #   @return [String, nil] URL the watermark logo links to (`JITSI_WATERMARK_LINK`)
      field :watermark_link, type: String, default: nil

      # @!attribute [rw] watermark_svg
      #   @return [String, nil] custom SVG watermark/logo markup overriding the default
      field :watermark_svg, type: String, default: nil

      # @!attribute [rw] default_background
      #   @return [String, nil] CSS color for the conference background
      #     (interface_config `DEFAULT_BACKGROUND`), e.g. `"rgb(0, 38, 50)"`
      field :default_background, type: String, default: nil

      # @!attribute [rw] welcome_page_url
      #   @return [String, nil] external URL the welcome page redirects to
      #     (config.js `welcomePage.customUrl`); nil keeps Jitsi's own page
      field :welcome_page_url, type: String, default: nil

      # @!attribute [rw] secure_domain
      #   @return [Boolean] "secure domain" setup: creating a room requires a
      #     registered XMPP user (prosody `internal_hashed` on the main vhost +
      #     jicofo XMPP authentication), while guests join running rooms
      #     anonymously via a `guest.<domain>` vhost
      field :secure_domain, type: Mongoid::Boolean, default: false

      # @!attribute [rw] admin_user
      #   @return [String, nil] XMPP user to provision on deploy (only with
      #     {#secure_domain}) — the account that may open rooms. Containers are
      #     rebuilt from the template on every redeploy, so the account is
      #     (re-)registered each deploy.
      field :admin_user, type: String, default: nil

      # @!attribute [rw] admin_password
      #   @return [String, nil] password for {#admin_user}
      field :admin_password, type: String, default: nil

      # @!attribute [rw] background_svg
      #   @return [String, nil] SVG markup shown behind the pre-join screen,
      #     lobby and empty conference (dynamic branding `backgroundImageUrl`)
      field :background_svg, type: String, default: nil

      # @!attribute [rw] custom_theme_json
      #   @return [String, nil] JSON object passed to Jitsi as dynamic branding
      #     `customTheme` (`palette`, `typography`, …: Jitsi's own theme tokens,
      #     one palette — Jitsi has no light/dark switch)
      field :custom_theme_json, type: String, default: nil

      # @!attribute [rw] custom_css
      #   @return [String, nil] stylesheet loaded after Jitsi's own CSS
      #     (through `plugin.head.html`); may use `prefers-color-scheme` for the
      #     parts that are plain CSS
      field :custom_css, type: String, default: nil

      # @!attribute [rw] lobby_autostart
      #   @return [Boolean] every room starts with its lobby switched on, so a
      #     participant waits until a moderator admits them. Only useful with
      #     moderators who can admit (a secure domain or OIDC login).
      field :lobby_autostart, type: Mongoid::Boolean, default: false

      # @!attribute [rw] own_stun_server
      #   @return [Boolean] peer-to-peer connections (a room of two) learn their
      #     public address from the guest's own coturn on {#stun_port} instead of
      #     the Jitsi project's STUN server the package puts into config.js
      #     (`p2p.stunServers`), which otherwise sees the address of every
      #     participant of such a room
      field :own_stun_server, type: Mongoid::Boolean, default: false

      # @!attribute [rw] oidc_auto_discovery_url
      #   @return [String, nil] OpenID Connect discovery document of the
      #     identity provider (`…/.well-known/openid-configuration`). Together
      #     with {#oidc_client_id} it switches the guest to OIDC login: opening
      #     a room requires a login at the provider, guests still join running
      #     rooms anonymously. Jitsi only understands its own JWTs, so a small
      #     relying party in the guest ({OIDC_ADAPTER_PATH}) turns the login
      #     into a Jitsi token. Replaces the XMPP accounts of {#secure_domain}.
      field :oidc_auto_discovery_url, type: String, default: nil

      # @!attribute [rw] oidc_client_id
      #   @return [String, nil] client id registered at the provider; its
      #     redirect URI is `https://<external hostname>/oidc/callback`
      field :oidc_client_id, type: String, default: nil

      # @!attribute [rw] oidc_client_secret
      #   @return [String, nil] client secret (confidential client); blank for a
      #     public client, which then relies on PKCE alone
      field :oidc_client_secret, type: String, default: nil

      # @!attribute [rw] oidc_scopes
      #   @return [String] space separated scopes requested at the provider
      field :oidc_scopes, type: String, default: "openid profile email"

      # @!attribute [rw] oidc_token_lifetime
      #   @return [Integer] lifetime of the Jitsi token in seconds. Prosody
      #     checks it on connect and on stream resumption, so it bounds how long
      #     a host can rejoin without logging in again.
      field :oidc_token_lifetime, type: Integer, default: 8 * 3600

      # URL path below which the relying party is served (Jitsi's nginx site).
      OIDC_ADAPTER_PATH = "/oidc/".freeze
      # Loopback port of the relying party inside the guest.
      OIDC_ADAPTER_PORT = 8095

      validates :oidc_auto_discovery_url, format: {with: %r{\Ahttps://[^\s]+\z}, message: :invalid}, allow_blank: true
      validates :oidc_token_lifetime, numericality: {only_integer: true, greater_than_or_equal_to: 300, less_than_or_equal_to: 7 * 86400}

      validate :custom_theme_json_must_be_an_object

      # @return [Hash, nil] {#custom_theme_json} parsed, nil when blank or invalid
      def custom_theme
        return nil if custom_theme_json.blank?
        parsed = JSON.parse(custom_theme_json)
        parsed.is_a?(Hash) ? parsed : nil
      rescue JSON::ParserError
        nil
      end

      # @return [Boolean] whether a dynamic branding file is served
      def dynamic_branding?
        default_background.present? || background_svg.present? || custom_theme.present?
      end

      # @return [Boolean] whether rooms are opened through an OIDC login
      def oidc?
        oidc_auto_discovery_url.present? && oidc_client_id.present?
      end

      # @return [Boolean] whether opening a room needs an authenticated user
      #   (XMPP accounts or OIDC); guests join running rooms anonymously either way
      def restricted_room_creation?
        secure_domain? || oidc?
      end


      def kind
        :jitsi
      end

      # Jitsi serves WebRTC media (UDP/STUN/TURN) that must be reachable
      # directly by clients, so it may be exposed to public networks.
      def allow_public_service?
        true
      end

      def components_needed
        ([:jitsi] + super).uniq
      end

      def used_ports
        [[port, :udp], [videobridge_port, :tcp], [stun_port, :udp], [turn_port, :tcp]]
      end

      # Probe the Jitsi stack for monitoring. Jicofo (the conference focus) is
      # the source of truth: its REST `/stats` reports how many video bridges
      # are actually operational — the single best "can a conference be hosted?"
      # signal. The Videobridge's own HTTP port is additionally TCP-probed for
      # process liveness (its REST stats API is not exposed there). Returns a
      # data hash, or an error hash `{key:, error:, severity:}` consumed by
      # {CloudModel::Monitoring::Services::JitsiChecks}.
      def service_status
        status = {}

        status['videobridge_up'] =
          monitoring_tcp_open?(guest.private_address, videobridge_port) || videobridge_active_in_guest? ? 1 : 0

        begin
          res = monitoring_http_get "http://#{guest.private_address}:#{jicofo_stats_port}/stats"
          unless res.code == '200'
            return { key: :no_jicofo_stats,
                     error: "#{res.code}: Jicofo /stats unavailable", severity: :warning }
          end
          body = res.body
        rescue Exception => e
          # Jicofo's REST interface listens on loopback unless configured
          # otherwise (the packages' default) — then it is asked from inside
          # the guest before the stack is called unreachable.
          body = jicofo_stats_from_guest
          unless body
            return { key: :not_reachable,
                     error: "Jicofo REST unreachable on :#{jicofo_stats_port}: #{e.class}\n\n#{e}",
                     severity: :critical }
          end
        end

        begin
          stats = JSON.parse body
        rescue Exception => e
          return { key: :parse_result, error: "#{e.class}\n\n#{e}", severity: :warning }
        end

        bridges = stats['bridge_selector'] || {}
        status['operational_bridges']       = bridges['operational_bridge_count']
        status['bridge_count']              = bridges['bridge_count']
        status['lost_bridges']              = bridges['lost_bridges']
        status['conferences']               = stats['conferences']
        status['participants']              = stats['participants']
        status['largest_conference']        = stats['largest_conference']
        status['total_conferences_created'] = stats['total_conferences_created']
        status['total_participants']        = stats['total_participants']
        status['ice_failed']                = stats.dig('participant_notifications', 'ice_failed')
        status['bridges_removed']           = stats.dig('bridge_failures', 'bridges_removed')
        status['threads']                   = stats['threads']
        status['version']                   = stats['version']
        status
      end

      private

      # The packaged videobridge binds its HTTP interface to loopback, so a
      # probe from outside finds no port although the bridge runs — then the
      # unit's state in the guest is the liveness signal.
      def videobridge_active_in_guest?
        success, output = guest.exec 'systemctl is-active jitsi-videobridge2'
        !!success && output.to_s.strip == 'active'
      rescue Exception
        false
      end

      # @return [String, nil] Jicofo's /stats as fetched on the guest's
      #   loopback, nil when that fails too
      def jicofo_stats_from_guest
        success, output = guest.exec "curl -s -f -m 5 http://127.0.0.1:#{jicofo_stats_port.to_i}/stats"
        success && output.present? ? output : nil
      rescue Exception
        nil
      end

      def custom_theme_json_must_be_an_object
        return if custom_theme_json.blank? || custom_theme
        errors.add :custom_theme_json, :invalid
      end

    end
  end
end