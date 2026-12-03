module CloudModel
  module Workers
    module Services
      # Worker that configures the Ollama service inside a guest container.
      #
      # Renders the server environment (`/etc/default/ollama`), the
      # Modelfiles of the custom models and `ollama-models`, run on every
      # boot by `ollama_models.service` after the server answers: it pulls
      # the listed models and (re)creates the custom ones. The models
      # directory belongs to the service user, also when it is a freshly
      # attached data volume.
      class OllamaWorker < CloudModel::Workers::Services::BaseWorker
        def write_config
          comment_sub_step "Config ollama #{@model.effective_ollama_version} (#{@model.models_to_pull.size} models, #{@model.custom_models.to_h.size} custom)"

          render_to_guest "/cloud_model/guest/etc/default/ollama", "/etc/default/ollama", 0644, guest: @guest, model: @model

          dir = CloudModel::Services::Ollama::MODELFILE_DIR
          chroot! @guest.deploy_path, "rm -rf #{dir.shellescape} && mkdir -p #{dir.shellescape}", "Failed to reset the Modelfile directory"
          @model.custom_models.to_h.each do |name, modelfile|
            upload_to_guest modelfile.to_s, "#{dir}/#{modelfile_name name}", "0644"
          end

          render_to_guest "/cloud_model/guest/usr/local/sbin/ollama-models", "/usr/local/sbin/ollama-models", 0755, guest: @guest, model: @model, worker: self
          chroot! @guest.deploy_path, "mkdir -p #{CloudModel::Services::Ollama::MODELS_DIR.shellescape} && chown ollama:ollama #{CloudModel::Services::Ollama::DATA_DIR.shellescape} #{CloudModel::Services::Ollama::MODELS_DIR.shellescape}", "Failed to hand the models directory to ollama"
        end

        def auto_start
          comment_sub_step "Add ollama model sync to runlevel default"
          render_to_remote "/cloud_model/guest/etc/systemd/system/ollama_models.service", "#{@guest.deploy_path.shellescape}/etc/systemd/system/ollama_models.service", 0644, model: @model
          @host.exec "ln -sf /etc/systemd/system/ollama_models.service #{@guest.deploy_path.shellescape}/etc/systemd/system/multi-user.target.wants/"

          super
        end

        # File name of a custom model's Modelfile (`/` of a namespace and `:`
        # of a tag are not wanted in a file name).
        # @param name [String]
        # @return [String]
        def modelfile_name name
          "#{name.to_s.gsub(/[^a-zA-Z0-9._-]/, '_')}.Modelfile"
        end
      end
    end
  end
end
