module CloudModel
  module Workers
    module Services
      # Worker that configures the Fleet service inside a guest container.
      #
      # Generates the missing secrets and saves them back to the model,
      # renders `/etc/fleet/fleet.yml` and the provisioning scripts:
      # - `fleet.service` gets a drop-in whose root `ExecStartPre` creates
      #   Fleet's database and user in the guest's Percona Server and runs
      #   `fleet prepare db` (migrations, also after a release bump),
      # - `fleet_provision.service` (oneshot, every boot) waits for Fleet,
      #   creates the first administrator and the API-only provisioning user
      #   once, then converges enroll secret and settings with `fleetctl apply`.
      #
      # A service with CPE translations of its own also gets the build that
      # keeps Fleet's translations file (`fleet_cpe_translations.service`
      # before Fleet and every ten minutes by its timer);
      # {#sync_cpe_translations} brings entries, build and units into a
      # running guest without a deploy.
      class FleetWorker < CloudModel::Workers::Services::BaseWorker
        def write_config
          comment_sub_step "Config fleet #{@model.effective_fleet_version} (usage statistics #{@model.telemetry ? 'on' : 'off'})"

          # Never render a secret the database does not hold: the next deploy
          # would generate another one and lock the administrator out.
          if @model.generate_secrets
            @model.save or raise "Could not store the generated Fleet secrets: #{@model.errors.full_messages.join(', ')}"
          end

          render_to_guest "/cloud_model/guest/etc/fleet/fleet.yml", "/etc/fleet/fleet.yml", 0640, guest: @guest, model: @model
          render_to_guest "/cloud_model/guest/etc/fleet/prepare_db.sh", "/etc/fleet/prepare_db.sh", 0700, guest: @guest, model: @model
          render_to_guest "/cloud_model/guest/etc/fleet/provision.sh", "/etc/fleet/provision.sh", 0700, guest: @guest, model: @model
          render_to_guest "/cloud_model/guest/etc/fleet/provision.yml", "/etc/fleet/provision.yml", 0600, guest: @guest, model: @model
          # fleet.yml is read by the service user; scripts and specs carry the
          # passwords and stay root-only.
          chroot! @guest.deploy_path, "chown root:fleet /etc/fleet/fleet.yml && chmod 640 /etc/fleet/fleet.yml && chown root:root /etc/fleet/prepare_db.sh /etc/fleet/provision.sh /etc/fleet/provision.yml", "Failed to set fleet config ownership"

          write_cpe_translations if @model.cpe_translations?
        end

        # The service's own translations and the script that builds Fleet's
        # translations file from them and the vendor's list.
        def write_cpe_translations
          comment_sub_step "Config fleet CPE translations (#{@model.active_cpe_translations.size} own)"
          render_to_guest "/cloud_model/guest/etc/fleet/cpe_translations.own.json", CloudModel::Services::Fleet::CPE_TRANSLATIONS_OWN_FILE, 0644, guest: @guest, model: @model
          render_to_guest "/cloud_model/guest/etc/fleet/build_cpe_translations.sh", "/etc/fleet/build_cpe_translations.sh", 0700, guest: @guest, model: @model
          chroot! @guest.deploy_path, "chown root:root /etc/fleet/build_cpe_translations.sh #{CloudModel::Services::Fleet::CPE_TRANSLATIONS_OWN_FILE}", "Failed to set fleet CPE translations ownership"
        end

        # Units of the translations build, rendered into the guest on deploy
        # and by {#sync_cpe_translations}.
        CPE_TRANSLATIONS_UNITS = %w[fleet_cpe_translations.service fleet_cpe_translations.timer].freeze

        # What an earlier way of handing the file to Fleet left in a guest: a
        # socket on localhost Fleet was pointed at (its HTTP client refuses
        # loopback addresses, which stopped the sync of all its feeds).
        CPE_TRANSLATIONS_LEFTOVERS = %w[
          /etc/systemd/system/fleet_cpe_translations_http.socket
          /etc/systemd/system/fleet_cpe_translations_http@.service
          /etc/systemd/system/sockets.target.wants/fleet_cpe_translations_http.socket
          /etc/fleet/serve_cpe_translations.sh
        ].freeze

        # Brings the service's current translations into the running guest
        # without a deploy: the own entries, the build script and its units
        # (also into a guest deployed without any), then one build, which
        # writes Fleet's translations file; Fleet reads it with its next
        # vulnerability run. A service without entries gets the timer
        # switched off instead. Fleet is restarted only when its config
        # still carried the `cpe_translations_url` of the earlier setup.
        #
        # @return [Hash] `{state: :applied|:failed, output: String}`
        def sync_cpe_translations
          lines = ["set -e", 'put() { printf %s "$2" | base64 -d > "$1.new"; chmod "$3" "$1.new"; mv "$1.new" "$1"; }']
          if @model.cpe_translations?
            locals = { guest: @guest, model: @model }
            files = [
              [CloudModel::Services::Fleet::CPE_TRANSLATIONS_OWN_FILE, @model.cpe_translations_json, '644'],
              ['/etc/fleet/build_cpe_translations.sh', render("/cloud_model/guest/etc/fleet/build_cpe_translations.sh", locals), '700']
            ] + CPE_TRANSLATIONS_UNITS.map { |unit| ["/etc/systemd/system/#{unit}", render("/cloud_model/guest/etc/systemd/system/#{unit}", locals), '644'] }
            lines += files.map { |path, content, mode| "put #{path.shellescape} #{Base64.strict_encode64 content} #{mode}" }
          end
          lines << "systemctl disable --now fleet_cpe_translations_http.socket >/dev/null 2>&1 || true"
          lines << "rm -f #{CPE_TRANSLATIONS_LEFTOVERS.map(&:shellescape).join(' ')}"
          lines << "systemctl daemon-reload"
          if @model.cpe_translations?
            lines << "systemctl enable #{CPE_TRANSLATIONS_UNITS.join(' ')} >/dev/null 2>&1"
            lines << "systemctl start fleet_cpe_translations.timer"
            lines << "/etc/fleet/build_cpe_translations.sh 2>&1"
          else
            lines << "systemctl disable --now fleet_cpe_translations.timer >/dev/null 2>&1 || true"
            lines << "systemctl disable fleet_cpe_translations.service >/dev/null 2>&1 || true"
            lines << "echo 'no own translations: build switched off, Fleet goes back to its vendor´s list with the next release'"
          end
          lines << "if grep -q 'cpe_translations_url:' /etc/fleet/fleet.yml; then sed -i -e '/cpe_translations_url:/d' -e '/Built in the guest: the service/d' /etc/fleet/fleet.yml; systemctl restart fleet.service; echo 'fleet restarted without cpe_translations_url'; fi"

          success, output = @guest.exec "bash -c #{lines.join("\n").shellescape}"
          { state: success ? :applied : :failed, output: output.to_s }
        end

        def enable_cpe_translations
          comment_sub_step "Add fleet CPE translations build to runlevel default"
          units = "#{@guest.deploy_path.shellescape}/etc/systemd/system"
          CPE_TRANSLATIONS_UNITS.each do |unit|
            render_to_remote "/cloud_model/guest/etc/systemd/system/#{unit}", "#{units}/#{unit}", 0644, guest: @guest, model: @model
          end
          @host.exec "mkdir -p #{units}/timers.target.wants && " \
            "ln -sf /etc/systemd/system/fleet_cpe_translations.service #{units}/multi-user.target.wants/ && " \
            "ln -sf /etc/systemd/system/fleet_cpe_translations.timer #{units}/timers.target.wants/"
        end

        def auto_start
          mkdir_p overlay_path
          render_to_remote "/cloud_model/guest/etc/systemd/system/fleet.service.d/prepare_db.conf", "#{overlay_path}/prepare_db.conf", 0644

          comment_sub_step "Add fleet provisioning to runlevel default"
          render_to_remote "/cloud_model/guest/etc/systemd/system/fleet_provision.service", "#{@guest.deploy_path.shellescape}/etc/systemd/system/fleet_provision.service", 0644
          @host.exec "ln -sf /etc/systemd/system/fleet_provision.service #{@guest.deploy_path.shellescape}/etc/systemd/system/multi-user.target.wants/"

          enable_cpe_translations if @model.cpe_translations?

          super
        end
      end
    end
  end
end
