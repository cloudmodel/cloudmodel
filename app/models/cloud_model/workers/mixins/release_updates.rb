module CloudModel
  module Workers
    module Mixins
      # Unattended updates of a release binary (Forgejo, the Forgejo runner)
      # within its release line, the way unattended-upgrades handles the
      # distribution's packages.
      #
      # The service model describes the binary ({Services::Forgejo#release_update},
      # {Services::ForgejoRunner#release_update}); nil means the release is
      # pinned and nothing is installed. Each deploy renders
      # `/usr/local/sbin/<name>-update` and a nightly timer into the new root
      # and runs the script there once with `--install-only`. A guest whose
      # template carries an older patch release starts on the newest one, the
      # way a deploy applies the security updates published since the
      # template was built. At night the timer runs it with a restart, a
      # health check and a way back to the old binary. Switched on with
      # `CloudModel.config.forgejo_unattended`.
      module ReleaseUpdates
        SCRIPT_TEMPLATE = '/cloud_model/guest/usr/local/sbin/release_update'.freeze
        UNIT_TEMPLATE = '/cloud_model/guest/etc/systemd/system/release_update'.freeze

        # @param spec [Hash, nil] the model's release_update
        # @return [Boolean] whether the script and timer were installed
        def write_release_update spec
          return false unless spec
          unless CloudModel.config.forgejo_unattended
            comment_sub_step "Unattended #{spec[:name]} updates disabled by configuration (config.forgejo_unattended)"
            return false
          end

          root = @guest.deploy_path
          script = "/usr/local/sbin/#{spec[:name]}-update"
          units = "#{root}/etc/systemd/system"
          comment_sub_step "Unattended #{spec[:name]} updates (line #{spec[:line]}, nightly at #{CloudModel.config.forgejo_unattended_time} UTC)"

          mkdir_p "#{root}/usr/local/sbin"
          render_to_remote SCRIPT_TEMPLATE, "#{root}#{script}", 0755, spec: spec
          render_to_remote "#{UNIT_TEMPLATE}.service", "#{units}/#{spec[:name]}-update.service", 0644, spec: spec
          render_to_remote "#{UNIT_TEMPLATE}.timer", "#{units}/#{spec[:name]}-update.timer", 0644, spec: spec
          @host.exec! "mkdir -p #{"#{units}/timers.target.wants".shellescape} && ln -sf #{"/etc/systemd/system/#{spec[:name]}-update.timer".shellescape} #{"#{units}/timers.target.wants/".shellescape}",
            "Failed to enable the #{spec[:name]} update timer"

          # Not fatal, like the security updates on deploy: a Codeberg outage
          # must not block a deploy, the nightly run retries.
          success, out = chroot root, "#{script} --install-only"
          message = out.to_s.lines.map(&:strip).reject(&:blank?).last
          comment_sub_step(success ? message.to_s : "#{spec[:name]} not updated, the nightly run retries: #{message}")
          true
        end
      end
    end
  end
end
