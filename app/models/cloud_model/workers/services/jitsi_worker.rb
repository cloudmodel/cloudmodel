module CloudModel
  module Workers
    module Services
      # Worker that configures the Jitsi Meet service inside a guest container.
      #
      # The {Components::JitsiComponentWorker} installs the full stack into the
      # template against a placeholder hostname. At deploy time this worker
      # applies the guest-specific branding (product name, provider, watermark
      # logo) to the pre-installed web UI.
      #
      # At deploy time this worker re-points the pre-installed stack from the
      # build placeholder hostname to the guest's real {Guest#external_hostname}
      # (prosody vhost, nginx site, config.js, jicofo/jvb properties + prosody
      # certs) and applies the guest-specific branding.
      class JitsiWorker < CloudModel::Workers::Services::BaseWorker
        WEB_ROOT = "/usr/share/jitsi-meet".freeze
        INTERFACE_CONFIG = "#{WEB_ROOT}/interface_config.js".freeze
        BUILD_HOSTNAME = CloudModel::Workers::Components::JitsiComponentWorker::BUILD_HOSTNAME

        OIDC_DIR = "/usr/local/lib/jitsi-oidc".freeze
        OIDC_CONFIG = "/etc/jitsi/oidc/config.json".freeze
        OIDC_USER = "jitsi-oidc".freeze
        # Issuer/audience of the tokens the OIDC relying party signs
        OIDC_APP_ID = "cloudmodel-oidc".freeze
        JVB_CONF = "/etc/jitsi/videobridge/jvb.conf".freeze
        MANAGED_MARKER = "managed by cloudmodel".freeze

        def write_config
          repoint_domain
          apply_secure_domain
          apply_oidc
          apply_lobby_autostart
          apply_nat_mapping
          apply_own_stun_server
          apply_welcome_page

          comment_sub_step "Brand jitsi UI"

          if @model.watermark_svg
            upload_to_guest @model.watermark_svg, "#{WEB_ROOT}/images/watermark.svg", "0644"
            # The brand watermark shows the same uploaded logo
            set_interface_value "BRAND_WATERMARK_LINK", "images/watermark.svg"
          end

          set_interface_value "APP_NAME", @model.app_name if @model.app_name.present?
          set_interface_value "PROVIDER_NAME", @model.provider_name if @model.provider_name.present?
          set_interface_value "JITSI_WATERMARK_LINK", @model.watermark_link if @model.watermark_link.present?
          set_interface_value "DEFAULT_BACKGROUND", @model.default_background if @model.default_background.present?

          apply_theme
          dedupe_nginx_directives
        end

        # Theme beyond interface_config: Jitsi's dynamic branding file
        # (background color and image, `customTheme` palette) and an own
        # stylesheet pulled in by `plugin.head.html`, the hook the package keeps
        # empty for exactly this. Both live in the web root the container
        # rebuild resets, so nothing has to be cleaned up when a field is emptied.
        def apply_theme
          host = @guest.external_hostname
          return if host.blank?
          config = "/etc/jitsi/meet/#{host}-config.js"
          head = []

          if @model.background_svg.present?
            upload_to_guest @model.background_svg, "#{WEB_ROOT}/images/background.svg", "0644"
          end

          if @model.dynamic_branding?
            comment_sub_step "Theme jitsi UI"
            upload_to_guest theme_branding(host).to_json, "#{WEB_ROOT}/static/branding.json", "0644"
            line = "config.dynamicBrandingUrl = 'https://#{host}/static/branding.json';"
            chroot! @guest.deploy_path, <<~SH, "Failed to set jitsi dynamic branding"
              sed -i "/^config.dynamicBrandingUrl = /d" #{config.shellescape}
              printf '%s\\n' #{line.shellescape} >> #{config.shellescape}
            SH
          end

          if @model.custom_css.present?
            upload_to_guest @model.custom_css, "#{WEB_ROOT}/static/theme.css", "0644"
            head << %Q(<link rel="stylesheet" href="/static/theme.css?v=#{Digest::SHA256.hexdigest(@model.custom_css)[0, 12]}">)
          end

          upload_to_guest head.join("\n"), "#{WEB_ROOT}/plugin.head.html", "0644" if head.any?
        end

        # Dynamic branding document (fetched by the web client from
        # config.dynamicBrandingUrl).
        def theme_branding host
          branding = {}
          branding[:backgroundColor] = @model.default_background if @model.default_background.present?
          branding[:backgroundImageUrl] = "https://#{host}/images/background.svg" if @model.background_svg.present?
          branding[:customTheme] = @model.custom_theme if @model.custom_theme.present?
          # With dynamic branding the corner logo comes from here, not from
          # interface_config: without logoImageUrl it disappears.
          branding[:logoImageUrl] = "https://#{host}/images/watermark.svg" if @model.watermark_svg.present?
          branding[:logoClickUrl] = @model.watermark_link if @model.watermark_link.present?
          branding
        end

        # Re-point the whole Jitsi stack from the build placeholder hostname to
        # the guest's real hostname. jitsi-meet bakes the domain into per-host
        # file NAMES (prosody vhost, web config.js, nginx site) and into the
        # CONTENTS of the prosody/jicofo/jvb/web configs, plus the prosody XMPP
        # certs. We rename the per-host files, rewrite every reference, and
        # regenerate the prosody certs for the new XMPP domains. Idempotent: a
        # second run finds nothing left to rename/replace.
        #
        # NOTE: exercised via a real Jitsi redeploy — the cert location can vary
        # by prosody/jitsi package version; adjust {regenerate_prosody_certs} if a
        # deploy shows prosody failing to load the new vhost cert.
        def repoint_domain
          old = BUILD_HOSTNAME
          new = @guest.external_hostname
          return if new.blank? || new == old

          comment_sub_step "Re-point jitsi #{old} -> #{new}"
          rename_host_files old, new
          rewrite_host_references old, new
          regenerate_prosody_certs new
          provision_service_accounts new
        end

        # Register jicofo's and jvb's XMPP accounts on the auth vhost with the
        # passwords the package wrote to its config files. The package postinst
        # does this itself on a live system, but in the template-build chroot
        # that registration does not survive — without the accounts jicofo
        # loops with SASL failures and every conference stays black.
        def provision_service_accounts new
          chroot! @guest.deploy_path, <<~SH, "Failed to provision jitsi service accounts"
            # jicofo: current packages keep the password in jicofo.conf
            # (client.password); older ones in /etc/jitsi/jicofo/config.
            FPW=$(sed -nE 's/^\\s*password: "(.*)"\\s*$/\\1/p' /etc/jitsi/jicofo/jicofo.conf 2>/dev/null | head -1)
            [ -n "$FPW" ] || FPW=$(sed -n 's/^JICOFO_AUTH_PASSWORD=//p' /etc/jitsi/jicofo/config 2>/dev/null)
            [ -n "$FPW" ] && prosodyctl register focus auth.#{new} "$FPW" </dev/null >/dev/null 2>&1 || true
            # jvb: xmpp-client shard PASSWORD in jvb.conf; older packages in
            # /etc/jitsi/videobridge/config.
            JPW=$(sed -nE 's/^\\s*PASSWORD="(.*)"\\s*$/\\1/p' /etc/jitsi/videobridge/jvb.conf 2>/dev/null | head -1)
            [ -n "$JPW" ] || JPW=$(sed -n 's/^JVB_AUTH_PASSWORD=//p' /etc/jitsi/videobridge/config 2>/dev/null)
            [ -n "$JPW" ] && prosodyctl register jvb auth.#{new} "$JPW" </dev/null >/dev/null 2>&1 || true
            # The focus client_proxy component only learns jicofo's sessions via
            # presence, which requires this roster subscription (the package
            # postinst does it on a live system) — without it every conference
            # request bounces with service-unavailable.
            timeout 60 prosodyctl mod_roster_command subscribe focus.#{new} focus@auth.#{new} </dev/null >/dev/null 2>&1 || true
            chown -R prosody:prosody /var/lib/prosody 2>/dev/null || true
          SH
        end

        # jitsi-meet's own nginx site re-declares `server_names_hash_bucket_size`
        # (and other http-context tunables) that cloudmodel already sets in its
        # global config. The duplicate makes `nginx -t` fail and nginx refuses to
        # start, so comment it out in the jitsi site(s) — identified by their
        # jitsi-meet web root — without touching cloudmodel's own config.
        def dedupe_nginx_directives
          chroot! @guest.deploy_path,
            "grep -rl '#{WEB_ROOT}' /etc/nginx/sites-available/ 2>/dev/null | " \
            "xargs -r sed -i 's/^\\s*server_names_hash_bucket_size/#&/' || true",
            "Failed to de-duplicate jitsi nginx directives"
        end

        def auto_restart
          true
        end

        # "Secure domain": only authenticated users may open a room; guests
        # join running rooms anonymously via a guest.<host> vhost. Mirrors the
        # canonical Jitsi secure-domain setup: prosody main vhost switches to
        # an authenticating provider + a guest vhost is added, jicofo gets
        # authentication, and config.js advertises the anonymous guest domain.
        # The provider is prosody's own accounts (`internal_hashed`, jicofo
        # type XMPP) or, with OIDC login, Jitsi tokens (`token`, jicofo type
        # JWT; see {#apply_oidc}).
        # All edits are idempotent (guarded by grep) so redeploys are stable.
        def apply_secure_domain
          return unless @model.restricted_room_creation?
          host = @guest.external_hostname
          return if host.blank?

          oidc = @model.oidc?
          comment_sub_step "Configure jitsi secure domain (#{oidc ? 'OIDC login' : 'XMPP accounts'})"
          provider = oidc ? 'token' : 'internal_hashed'
          jicofo_type = oidc ? 'JWT' : 'XMPP'

          prosody = "/etc/prosody/conf.avail/#{host}.cfg.lua"
          config  = "/etc/jitsi/meet/#{host}-config.js"
          jicofo  = "/etc/jitsi/jicofo/jicofo.conf"

          chroot! @guest.deploy_path, <<~SH, "Failed to configure jitsi secure domain"
            set -e
            # 1. main vhost: require authenticated users
            sed -i 's/authentication = "jitsi-anonymous"/authentication = "#{provider}"/' #{prosody}
            # 2. anonymous guest vhost (inserted before the conference component)
            if ! grep -q 'VirtualHost "guest.#{host}"' #{prosody}; then
              sed -i '/^Component "conference.#{host}"/i VirtualHost "guest.#{host}"\\n    authentication = "anonymous"\\n    c2s_require_encryption = false\\n' #{prosody}
            fi
            # 3. only authenticated users create rooms
            if ! grep -q 'restrict_room_creation' #{prosody}; then
              sed -i '/^Component "conference.#{host}"/a\\    restrict_room_creation = true' #{prosody}
            fi
            # 4. web client: guests join via the anonymous domain (anchor on the
            # ACTIVE line only — the stock config carries a commented-out
            # anonymousdomain example that must not satisfy the guard)
            if ! grep -qE "^\\s*anonymousdomain:" #{config}; then
              sed -i "s|^\\(\\s*\\)domain: '#{host}',|\\1domain: '#{host}',\\n\\1anonymousdomain: 'guest.#{host}',|" #{config}
            fi
            # 5. jicofo: require authentication to open a room. The block
            # lives at jicofo.authentication (top level) — nested under xmpp it
            # parses but is silently ignored ("Authentication service disabled").
            if ! grep -q 'authentication:' #{jicofo}; then
              sed -i 's|^jicofo {|jicofo {\\n  authentication: {\\n    enabled: true\\n    type: #{jicofo_type}\\n    login-url: "#{host}"\\n  }|' #{jicofo}
            fi
          SH

          provision_admin_user host unless oidc
        end

        # OIDC login: prosody's main vhost accepts Jitsi tokens signed with an
        # app secret, config.js sends a host who wants to open a room to the
        # relying party (`tokenAuthUrl`), which logs them in at the provider and
        # comes back with a token. The secret is drawn anew on every deploy —
        # prosody and the relying party live in the same container, which a
        # redeploy rebuilds anyway; tokens issued before simply expire.
        def apply_oidc
          return unless @model.oidc?
          host = @guest.external_hostname
          return if host.blank?

          comment_sub_step "Configure jitsi OIDC login"
          prosody = "/etc/prosody/conf.avail/#{host}.cfg.lua"
          config  = "/etc/jitsi/meet/#{host}-config.js"
          site    = "/etc/nginx/sites-available/#{host}.conf"
          path    = CloudModel::Services::Jitsi::OIDC_ADAPTER_PATH
          port    = CloudModel::Services::Jitsi::OIDC_ADAPTER_PORT
          auth_url = "https://#{host}#{path}auth?room={room}"

          # Token settings right below the main vhost's `authentication = "token"`
          # (the only token vhost); stale or commented copies go first.
          chroot! @guest.deploy_path, <<~SH, "Failed to configure jitsi token authentication"
            set -e
            sed -i -E '/^\\s*-*\\s*(app_id|app_secret|allow_empty_token)\\s*=/d' #{prosody.shellescape}
            sed -i '/^\\s*authentication = "token"/a\\    app_id = "#{OIDC_APP_ID}"\\n    app_secret = "#{oidc_app_secret}"\\n    allow_empty_token = false' #{prosody.shellescape}
            grep -q '^\\s*app_secret = "#{oidc_app_secret}"' #{prosody.shellescape}
            sed -i '/^config.tokenAuthUrl = /d' #{config.shellescape}
            printf '%s\\n' #{"config.tokenAuthUrl = '#{auth_url}';".shellescape} >> #{config.shellescape}
            # The relying party behind Jitsi's own site, ahead of its room
            # locations (a ^~ prefix wins over the regex ones anyway).
            if ! grep -q '# #{MANAGED_MARKER}: oidc' #{site.shellescape}; then
              sed -i '0,/^\\s*location = \\/http-bind/s||    location ^~ #{path} { # #{MANAGED_MARKER}: oidc\\n        proxy_pass http://127.0.0.1:#{port};\\n        proxy_set_header Host $host;\\n    }\\n\\n&|' #{site.shellescape}
            fi
            grep -q '# #{MANAGED_MARKER}: oidc' #{site.shellescape}
            id -u #{OIDC_USER} >/dev/null 2>&1 || useradd -r -M -d /nonexistent -s /usr/sbin/nologin #{OIDC_USER}
            mkdir -p #{OIDC_DIR} #{File.dirname(OIDC_CONFIG)}
          SH

          render_to_guest "/cloud_model/guest/usr/local/lib/jitsi-oidc/jitsi_oidc.py", "#{OIDC_DIR}/jitsi_oidc.py", 0644
          upload_to_guest oidc_adapter_config(host).to_json, OIDC_CONFIG, "0640"
          chroot! @guest.deploy_path, "chown root:#{OIDC_USER} #{OIDC_CONFIG}", "Failed to set jitsi OIDC config ownership"
        end

        # Settings of the relying party (read by the service user only).
        def oidc_adapter_config host
          {
            port: CloudModel::Services::Jitsi::OIDC_ADAPTER_PORT,
            public_url: "https://#{host}",
            domain: host,
            app_id: OIDC_APP_ID,
            app_secret: oidc_app_secret,
            discovery_url: @model.oidc_auto_discovery_url,
            client_id: @model.oidc_client_id,
            client_secret: @model.oidc_client_secret.presence,
            scopes: @model.oidc_scopes.presence || "openid",
            token_lifetime: @model.oidc_token_lifetime
          }
        end

        # Every room starts with its lobby on: a small prosody module on the
        # conference component fires the event mod_persistent_lobby (main vhost)
        # turns into the lobby room.
        def apply_lobby_autostart
          return unless @model.lobby_autostart?
          host = @guest.external_hostname
          return if host.blank?

          comment_sub_step "Switch on the jitsi lobby for every room"
          prosody = "/etc/prosody/conf.avail/#{host}.cfg.lua"
          render_to_guest "/cloud_model/guest/usr/share/jitsi-meet/prosody-plugins/mod_lobby_autostart.lua",
            "#{WEB_ROOT}/prosody-plugins/mod_lobby_autostart.lua", 0644
          chroot! @guest.deploy_path, <<~SH, "Failed to enable the jitsi lobby autostart"
            set -e
            f=#{prosody.shellescape}
            # main vhost: the module list follows `VirtualHost "<host>"`
            if ! grep -q '"persistent_lobby"' "$f"; then
              sed -i '/^VirtualHost "#{host}"/,/modules_enabled = {/ s/modules_enabled = {/modules_enabled = {\\n        "persistent_lobby";/' "$f"
            fi
            if ! grep -q '"lobby_autostart"' "$f"; then
              sed -i '/^Component "conference.#{host}" "muc"/,/modules_enabled = {/ s/modules_enabled = {/modules_enabled = {\\n        "lobby_autostart";/' "$f"
            fi
            grep -q '"persistent_lobby"' "$f"
            grep -q '"lobby_autostart"' "$f"
          SH
          whitelist_lobby_for_hosts host if @model.restricted_room_creation?
        end

        # The lobby is on before anyone is in the room, so the authenticated
        # host would wait in it too ("asking to join", nobody to admit) and
        # the conference expires. Users of the main domain — the only ones who
        # can open a room once it is restricted — pass the lobby; guests of
        # guest.<host> still wait for a moderator.
        def whitelist_lobby_for_hosts host
          prosody = "/etc/prosody/conf.avail/#{host}.cfg.lua"
          chroot! @guest.deploy_path, <<~SH, "Failed to let jitsi hosts pass the lobby"
            set -e
            f=#{prosody.shellescape}
            if ! grep -q '^\\s*muc_lobby_whitelist = { "#{host}" }' "$f"; then
              sed -i '/^\\s*lobby_muc = "lobby.#{host}"/a\\    muc_lobby_whitelist = { "#{host}" }' "$f"
            fi
            grep -q '^\\s*muc_lobby_whitelist = { "#{host}" }' "$f"
          SH
        end

        # The videobridge sits behind the host's NAT: its candidates must carry
        # the guest's public address, or media only flows through TURN (if at
        # all). A static ice4j mapping replaces the STUN lookup; coturn gets
        # the same pair as its external-ip.
        def apply_nat_mapping
          public_ip = @guest.external_address.to_s
          local_ip = @guest.private_address.to_s
          return if public_ip.blank? || local_ip.blank? || public_ip == local_ip

          comment_sub_step "Map jitsi videobridge #{local_ip} -> #{public_ip}"
          block = <<~HOCON
            # #{MANAGED_MARKER}: nat mapping
            ice4j.harvest.mapping.stun.enabled = false
            ice4j.harvest.mapping.static-mappings = [
              { local-address = "#{local_ip}", public-address = "#{public_ip}", name = "cloudmodel" }
            ]
          HOCON
          turn = "# #{MANAGED_MARKER}: nat mapping\nexternal-ip=#{public_ip}/#{local_ip}\n"
          chroot! @guest.deploy_path, <<~SH, "Failed to set the jitsi videobridge NAT mapping"
            sed -i '/^# #{MANAGED_MARKER}: nat mapping$/,$d' #{JVB_CONF}
            printf '%s' #{block.shellescape} >> #{JVB_CONF}
            # coturn relays for clients that cannot reach the bridge directly;
            # it has to hand out the public address too
            if [ -f /etc/turnserver.conf ]; then
              sed -i '/^# #{MANAGED_MARKER}: nat mapping$/,/^external-ip=/d' /etc/turnserver.conf
              printf #{turn.shellescape} >> /etc/turnserver.conf
            fi
          SH
        end

        def auto_start
          super
          return unless @model.oidc?
          comment_sub_step "Add jitsi OIDC login to runlevel default"
          render_to_remote "/cloud_model/guest/etc/systemd/system/jitsi-oidc.service", "#{@guest.deploy_path.shellescape}/etc/systemd/system/jitsi-oidc.service", 0644
          @host.exec "ln -sf /etc/systemd/system/jitsi-oidc.service #{@guest.deploy_path.shellescape}/etc/systemd/system/multi-user.target.wants/"
        end

        # Register the room-opening account. The container is rebuilt from the
        # template on every redeploy (prosody's account store lives inside), so
        # this runs each deploy; `register` writes the store directly, no
        # running prosody needed.
        def provision_admin_user host
          return if @model.admin_user.blank? || @model.admin_password.blank?
          require 'shellwords'
          user = @model.admin_user.shellescape
          pass = @model.admin_password.shellescape
          chroot! @guest.deploy_path,
            "prosodyctl register #{user} #{host} #{pass} </dev/null >/dev/null 2>&1 || true",
            "Failed to register jitsi admin user"
        end

        # The package's config.js sends peer-to-peer connections to the Jitsi
        # project's STUN server, which then sees the address of both
        # participants. The guest runs coturn anyway: every active entry of
        # `p2p.stunServers` becomes the guest's own (the commented example
        # lines stay). Fails when no entry was there to replace, so a changed
        # package layout does not pass silently.
        def apply_own_stun_server
          return unless @model.own_stun_server?
          host = @guest.external_hostname
          return if host.blank?
          config = "/etc/jitsi/meet/#{host}-config.js"
          entry = "{ urls: 'stun:#{host}:#{@model.stun_port.to_i}' },"
          program = "s|^([[:space:]]*)\\{ urls: 'stun:[^']*' \\},|\\1#{entry}|"
          comment_sub_step "Point jitsi peer-to-peer connections at the guest's own STUN server"
          chroot! @guest.deploy_path, <<~SH, "Failed to set the jitsi STUN server"
            sed -i -E #{program.shellescape} #{config.shellescape}
            grep -qF #{entry.shellescape} #{config.shellescape}
          SH
        end

        # Redirect the welcome page to an external URL (config.js
        # welcomePage.customUrl). Appended as a config override so the
        # package-managed block stays untouched; idempotent via marker.
        def apply_welcome_page
          return if @model.welcome_page_url.blank?
          host = @guest.external_hostname
          return if host.blank?
          config = "/etc/jitsi/meet/#{host}-config.js"
          # The URL lands in a single-quoted JS string: backslashes and quotes
          # escaped for JS, the whole line shell-escaped for the printf.
          url = @model.welcome_page_url.gsub(/[\\']/) { "\\#{$&}" }
          line = "config.welcomePage = { customUrl: '#{url}' };"
          chroot! @guest.deploy_path, <<~SH, "Failed to set jitsi welcome page"
            sed -i "/^config.welcomePage = /d" #{config.shellescape}
            printf '%s\\n' #{line.shellescape} >> #{config.shellescape}
          SH
        end

        private

        # Whether a TLS nginx service of this guest writes the guest's
        # certificate to /etc/nginx/ssl/<external hostname>.{crt,key}.
        def nginx_tls?
          @guest.services.any? { |s| s.is_a?(CloudModel::Services::Nginx) && s.ssl_supported? }
        end

        def oidc_app_secret
          @oidc_app_secret ||= SecureRandom.hex(32)
        end

        # Rename the per-host files jitsi-meet created against the placeholder,
        # fixing the prosody conf.d and nginx sites-enabled symlinks.
        def rename_host_files old, new
          chroot! @guest.deploy_path, <<~SH, "Failed to rename jitsi per-host files"
            set -e
            # prosody virtual-host config
            if [ -f /etc/prosody/conf.avail/#{old}.cfg.lua ]; then
              mv -f /etc/prosody/conf.avail/#{old}.cfg.lua /etc/prosody/conf.avail/#{new}.cfg.lua
              rm -f /etc/prosody/conf.d/#{old}.cfg.lua
              ln -sf ../conf.avail/#{new}.cfg.lua /etc/prosody/conf.d/#{new}.cfg.lua
            fi
            # jitsi-meet web config + the package's self-signed web cert pair
            # (the nginx site references them by domain name)
            [ -f /etc/jitsi/meet/#{old}-config.js ] && mv -f /etc/jitsi/meet/#{old}-config.js /etc/jitsi/meet/#{new}-config.js || true
            for ext in crt key; do
              [ -f /etc/jitsi/meet/#{old}.$ext ] && mv -f /etc/jitsi/meet/#{old}.$ext /etc/jitsi/meet/#{new}.$ext || true
            done
            # Prefer the real certificate of the guest's nginx service over the
            # package's self-signed one, for the web UI and coturn alike.
            # Symlinks so cert renewals stay live. Decided from the guest
            # definition, not from the files: the nginx service may come after
            # this one and write /etc/nginx/ssl only later in the deploy.
            #{nginx_tls? ? "ln -sf /etc/nginx/ssl/#{new}.crt /etc/jitsi/meet/#{new}.crt\n            ln -sf /etc/nginx/ssl/#{new}.key /etc/jitsi/meet/#{new}.key" : ': # no TLS nginx service in this guest'}
            # nginx site
            if [ -f /etc/nginx/sites-available/#{old}.conf ]; then
              mv -f /etc/nginx/sites-available/#{old}.conf /etc/nginx/sites-available/#{new}.conf
              rm -f /etc/nginx/sites-enabled/#{old}.conf
              ln -sf ../sites-available/#{new}.conf /etc/nginx/sites-enabled/#{new}.conf
            fi
            # prosody datastore dirs (URL-encoded hostnames): carries the
            # focus/jvb service accounts — registered at package install under
            # the placeholder auth domain — over to the new domain, passwords
            # intact. Without this jicofo loops with failed logins (JID=null).
            for pre in "" "auth." "guest."; do
              o="/var/lib/prosody/$(echo "$pre#{old}" | sed 's/\\./%2e/g')"
              n="/var/lib/prosody/$(echo "$pre#{new}" | sed 's/\\./%2e/g')"
              [ -d "$o" ] && [ ! -d "$n" ] && mv "$o" "$n" || true
            done
          SH
        end

        # Replace every reference to the placeholder hostname across the prosody,
        # jitsi (jicofo/jvb/web) and nginx config trees. The old name is
        # escaped for sed's regex (`.`, `[`, `]`, `*`, `^`, `$`, `\`, `/`), the
        # new one for its replacement (`\`, `&`, `/`), so both are literal.
        def rewrite_host_references old, new
          old_re = old.gsub(%r{[.\[\]*^$\\/]}) { "\\#{$&}" }
          new_re = new.gsub(%r{[\\&/]}) { "\\#{$&}" }
          chroot! @guest.deploy_path,
            "grep -rlF #{old.shellescape} /etc/prosody /etc/jitsi /etc/nginx /etc/turnserver.conf 2>/dev/null | " \
            "xargs -r sed -i #{"s/#{old_re}/#{new_re}/g".shellescape} || true",
            "Failed to rewrite jitsi hostname references"
        end

        # Prosody references self-signed certs named after the XMPP domains
        # (`<host>` and `auth.<host>`); after the rename those point at files that
        # don't exist, so regenerate them. Plain `openssl req -batch` instead of
        # `prosodyctl cert generate` — prosodyctl prompts on stdin (even with
        # output redirected) and hangs forever in a non-interactive SSH exec.
        # Best-effort (timeout + || true) so a cert quirk doesn't abort the whole
        # deploy — the web UI TLS is served by cloudmodel's own nginx cert
        # regardless; these certs only cover prosody's internal XMPP TLS.
        def regenerate_prosody_certs new
          chroot! @guest.deploy_path, <<~SH, "Failed to regenerate prosody certs"
            mkdir -p /etc/prosody/certs /usr/local/share/ca-certificates
            for host in #{new} auth.#{new}; do
              timeout 60 openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 -nodes \
                -batch -subj "/CN=$host" \
                -keyout "/etc/prosody/certs/$host.key" \
                -out "/etc/prosody/certs/$host.crt" </dev/null >/dev/null 2>&1 || true
              # Trust the new cert system-wide AND in the Java truststore (the
              # ca-certificates-java hook syncs it): jicofo/jvb connect to
              # prosody over TLS and reject an untrusted cert — the package did
              # this for its build-time cert, which the re-point replaced.
              cp "/etc/prosody/certs/$host.crt" "/usr/local/share/ca-certificates/prosody-$host.crt" 2>/dev/null || true
            done
            timeout 120 update-ca-certificates </dev/null >/dev/null 2>&1 || true
            chown -R prosody:prosody /var/lib/prosody /etc/prosody/certs 2>/dev/null || true
          SH
        end

        # Rewrites a `KEY: 'value'` entry in interface_config.js in place.
        def set_interface_value key, value
          # Three layers, innermost first: the JS string (escape quotes), the
          # sed replacement (`&`, `|`, `\` are special), and the bash double
          # quotes the s/// program travels through (`\`, `"`, `$`, backtick).
          js  = value.to_s.gsub(/[\r\n]/, ' ').gsub(/[\\']/) { "\\#{$&}" }
          sed = js.gsub(/[\\&|]/) { "\\#{$&}" }
          esc = sed.gsub(/[\\"$`]/) { "\\#{$&}" }
          chroot! @guest.deploy_path,
            "sed -i \"s|^\\s*#{key}:.*|    #{key}: '#{esc}',|\" #{INTERFACE_CONFIG}",
            "Failed to set jitsi interface value #{key}"
        end
      end
    end
  end
end
