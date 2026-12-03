module CloudModel
  module Workers
    module Services
      # Worker that configures the Open WebUI service inside a guest container.
      #
      # Generates the session key when missing and saves it back to the
      # model, renders the environment file (`/etc/open-webui/env`, readable
      # by the service user only: it carries the OIDC client secret), the
      # optional style sheet and an nginx snippet: chat answers are streamed,
      # so the reverse proxy must not buffer them and waits long for a slow
      # model; `/static/custom.css` is served from the style sheet.
      class OpenWebuiWorker < CloudModel::Workers::Services::BaseWorker
        def write_config
          comment_sub_step "Config open-webui #{@model.effective_open_webui_version} (#{@model.oidc? ? 'OIDC login' : 'local accounts'})"

          # Never render a key the database does not hold: the next deploy
          # would generate another one and end every session.
          if @model.generate_secrets
            @model.save or raise "Could not store the generated Open WebUI key: #{@model.errors.full_messages.join(', ')}"
          end

          render_to_guest "/cloud_model/guest/etc/open_webui/env", "#{CloudModel::Services::OpenWebui::CONFIG_DIR}/env", 0640, guest: @guest, model: @model
          upload_to_guest @model.custom_css.to_s, CloudModel::Services::OpenWebui::CUSTOM_CSS_PATH, "0644"
          chroot! @guest.deploy_path, "chown root:open-webui #{CloudModel::Services::OpenWebui::CONFIG_DIR}/env && chmod 640 #{CloudModel::Services::OpenWebui::CONFIG_DIR}/env && chmod 755 #{CloudModel::Services::OpenWebui::CONFIG_DIR} && chown open-webui:open-webui #{CloudModel::Services::OpenWebui::DATA_DIR}", "Failed to set open-webui config ownership"

          mkdir_p "#{@guest.deploy_path}/etc/nginx/server.d"
          render_to_remote "/cloud_model/guest/etc/nginx/server.d/open_webui.conf", "#{@guest.deploy_path}/etc/nginx/server.d/open_webui.conf", 0644, guest: @guest, model: @model
        end
      end
    end
  end
end
