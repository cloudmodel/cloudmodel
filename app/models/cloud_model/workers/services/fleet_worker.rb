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
      # A service with CPE translations of its own also gets the build of
      # Fleet's translations file (`fleet_cpe_translations.service` before
      # Fleet and daily by its timer) and the socket that serves the file to
      # Fleet on localhost; {#sync_cpe_translations} brings changed entries
      # into a running guest.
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

        # The service's own translations, the script that builds Fleet's
        # translations file from them and the vendor's list, and the script
        # that answers Fleet's download on localhost (run as the fleet user).
        def write_cpe_translations
          comment_sub_step "Config fleet CPE translations (#{@model.active_cpe_translations.size} own)"
          render_to_guest "/cloud_model/guest/etc/fleet/cpe_translations.own.json", CloudModel::Services::Fleet::CPE_TRANSLATIONS_OWN_FILE, 0644, guest: @guest, model: @model
          render_to_guest "/cloud_model/guest/etc/fleet/build_cpe_translations.sh", "/etc/fleet/build_cpe_translations.sh", 0700, guest: @guest, model: @model
          render_to_guest "/cloud_model/guest/etc/fleet/serve_cpe_translations.sh", "/etc/fleet/serve_cpe_translations.sh", 0750, guest: @guest, model: @model
          chroot! @guest.deploy_path, "chown root:root /etc/fleet/build_cpe_translations.sh #{CloudModel::Services::Fleet::CPE_TRANSLATIONS_OWN_FILE} && chown root:fleet /etc/fleet/serve_cpe_translations.sh && chmod 750 /etc/fleet/serve_cpe_translations.sh", "Failed to set fleet CPE translations ownership"
        end

        # Brings the service's current translations into the running guest
        # and rebuilds Fleet's translations file there; Fleet reads it with
        # its next vulnerability run. Only a guest deployed with translations
        # has the build and the socket Fleet is pointed at — a first entry
        # needs a deploy.
        #
        # @return [Hash] `{state: :applied|:deploy_required|:failed, output: String}`
        def sync_cpe_translations
          success, = @guest.exec "test -x /etc/fleet/build_cpe_translations.sh"
          return { state: :deploy_required, output: '' } unless success

          own = CloudModel::Services::Fleet::CPE_TRANSLATIONS_OWN_FILE
          payload = Base64.strict_encode64 @model.cpe_translations_json
          script = "set -e; echo #{payload} | base64 -d > #{own}.new; chmod 644 #{own}.new; mv #{own}.new #{own}; /etc/fleet/build_cpe_translations.sh 2>&1"
          success, output = @guest.exec "bash -c #{script.shellescape}"
          { state: success ? :applied : :failed, output: output.to_s }
        end

        def enable_cpe_translations
          comment_sub_step "Add fleet CPE translations build and socket to runlevel default"
          units = "#{@guest.deploy_path.shellescape}/etc/systemd/system"
          %w[fleet_cpe_translations.service fleet_cpe_translations.timer fleet_cpe_translations_http.socket fleet_cpe_translations_http@.service].each do |unit|
            render_to_remote "/cloud_model/guest/etc/systemd/system/#{unit}", "#{units}/#{unit}", 0644, guest: @guest, model: @model
          end
          @host.exec "mkdir -p #{units}/timers.target.wants #{units}/sockets.target.wants && " \
            "ln -sf /etc/systemd/system/fleet_cpe_translations.service #{units}/multi-user.target.wants/ && " \
            "ln -sf /etc/systemd/system/fleet_cpe_translations.timer #{units}/timers.target.wants/ && " \
            "ln -sf /etc/systemd/system/fleet_cpe_translations_http.socket #{units}/sockets.target.wants/"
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
