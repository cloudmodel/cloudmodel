module CloudModel
  module Services
    # Ollama model server embedded in a {Guest}: runs large language models
    # on the guest's CPUs (cloudmodel passes no GPU into a container) and
    # answers its HTTP API on localhost only. A web front end in the same
    # guest ({OpenWebui}) talks to it there; it is never public itself.
    #
    # The Ollama release is part of the component name (`ollama@<version>`),
    # so bumping {#ollama_version} (or the worker default) yields a new
    # template.
    #
    # The models live below {MODELS_DIR}, meant to be a data volume so a
    # redeploy does not download them again. On every boot
    # `ollama_models.service` pulls the models listed in {#models} (an
    # already present model is only checked for a newer digest) and creates
    # the {#custom_models} from their Modelfiles — a custom model is a base
    # model with its own system prompt and parameters, so it survives a
    # rebuild of the guest as configuration and not as data. Models that are
    # no longer listed are left in place; remove them with `ollama rm`.
    class Ollama < Base
      # @!attribute [rw] port
      #   @return [Integer] HTTP port of the API on localhost (default: 11434)
      field :port, type: Integer, default: 11434

      # @!attribute [rw] ollama_version
      #   @return [String, nil] Ollama release to install; blank uses
      #     {CloudModel::Workers::Components::OllamaComponentWorker::OLLAMA_VERSION}
      field :ollama_version, type: String, default: nil

      # @!attribute [rw] models
      #   @return [Array<String>] models pulled on every boot, as Ollama names
      #     them (`<model>:<tag>`, e.g. `qwen3:8b`)
      field :models, type: Array, default: []

      # @!attribute [rw] custom_models
      #   @return [Hash{String => String}] models created on every boot from a
      #     Modelfile: name => Modelfile text (`FROM <model>`, `SYSTEM`,
      #     `PARAMETER`, ...). The `FROM` model is pulled first when it is not
      #     a local one.
      field :custom_models, type: Hash, default: {}

      # @!attribute [rw] keep_alive
      #   @return [String] how long a model stays loaded after its last
      #     request (Ollama duration, e.g. `30m`, `-1` for always)
      field :keep_alive, type: String, default: '30m'

      # @!attribute [rw] context_length
      #   @return [Integer, nil] default context window in tokens; blank
      #     keeps Ollama's default. A larger window costs memory per loaded model.
      field :context_length, type: Integer, default: nil

      # @!attribute [rw] num_parallel
      #   @return [Integer, nil] requests one loaded model answers at the same
      #     time; blank keeps Ollama's default
      field :num_parallel, type: Integer, default: nil

      # Home of the service user; the models are below it.
      DATA_DIR = '/var/lib/ollama'.freeze
      # Where the model blobs are stored; meant to be a data volume.
      MODELS_DIR = '/var/lib/ollama/models'.freeze
      # Modelfiles of {#custom_models}, rendered on deploy.
      MODELFILE_DIR = '/etc/ollama/modelfiles'.freeze

      # Ollama model names: lowercase name, optional namespace and tag.
      MODEL_NAME = %r{\A[a-z0-9][a-z0-9._\-/]*(:[a-zA-Z0-9._\-]+)?\z}

      validates :port, numericality: { only_integer: true, greater_than: 0, less_than: 65536 }
      validates :keep_alive, format: { with: /\A(-1|\d+(\.\d+)?[smh]?)\z/ }
      validates :context_length, numericality: { only_integer: true, greater_than_or_equal_to: 512 }, allow_nil: true
      validates :num_parallel, numericality: { only_integer: true, greater_than: 0, less_than_or_equal_to: 32 }, allow_nil: true
      validate :model_names_must_be_valid
      validate :custom_models_must_have_a_from_line
      validate :host_arch_must_have_an_ollama_build, if: :new_record?

      def kind
        :ollama
      end

      # @return [String] the Ollama release this service runs on
      def effective_ollama_version
        ollama_version.presence || CloudModel::Workers::Components::OllamaComponentWorker::OLLAMA_VERSION
      end

      def components_needed
        ([:"ollama@#{effective_ollama_version}"] + super).uniq
      end

      def used_ports
        [[port, :tcp]]
      end

      # @return [String] URL of the API inside the guest
      def local_url
        "http://127.0.0.1:#{port}"
      end

      # Assigns the models from a text field: one per line, or separated by
      # commas or spaces.
      # @param value [String]
      def models_string= value
        self.models = value.to_s.split(/[\s,]+/).map(&:strip).reject(&:blank?).uniq
      end

      # @return [String] the models, one per line
      def models_string
        Array(models).join("\n")
      end

      # @return [Array<String>] every model to pull: {#models} and the
      #   `FROM` models of {#custom_models} that are not custom models themselves
      def models_to_pull
        bases = custom_models.to_h.values.filter_map { |modelfile| modelfile_base modelfile }
        (Array(models) + bases).reject { |name| custom_models.to_h.key? name }.uniq
      end

      # @param modelfile [String]
      # @return [String, nil] the model named in the Modelfile's `FROM` line
      def modelfile_base modelfile
        modelfile.to_s[/^\s*FROM\s+(\S+)/i, 1]
      end

      # Environment of `ollama serve`.
      # @return [Hash{String => String}]
      def environment
        env = {
          'OLLAMA_HOST' => "127.0.0.1:#{port}",
          'OLLAMA_MODELS' => MODELS_DIR,
          'OLLAMA_KEEP_ALIVE' => keep_alive.to_s,
          # No cloud features (remote inference, web search): prompts stay
          # in the guest.
          'OLLAMA_NO_CLOUD' => '1'
        }
        env['OLLAMA_CONTEXT_LENGTH'] = context_length.to_s if context_length
        env['OLLAMA_NUM_PARALLEL'] = num_parallel.to_s if num_parallel
        env
      end

      # Loading a model can take a while; give a running request time to end.
      def stop_timeout
        30
      end

      def ready?
        monitoring_http_get("http://#{guest.private_address}:#{port}/api/version").code == '200'
      rescue Exception
        false
      end

      # The API answers on localhost only, so the check runs inside the guest.
      def service_status
        success, output = guest.exec("curl -fsS --max-time 5 #{"#{local_url}/api/tags".shellescape}")
        return { key: :not_reachable, error: output.to_s.strip[0, 500], severity: :critical } unless success

        present = (JSON.parse(output)['models'] || []).map { |m| m['name'] }
        missing = (models_to_pull + custom_models.to_h.keys).reject do |name|
          present.include?(name) || present.include?("#{name}:latest")
        end
        data = { models: present }
        if missing.any?
          data.merge! key: :models_missing, error: "Not present (yet): #{missing.join(', ')}", severity: :warning
        end
        data
      rescue JSON::ParserError => e
        { key: :not_reachable, error: "Unexpected answer from /api/tags: #{e.message}", severity: :critical }
      rescue Exception => e
        { key: :not_reachable, error: "#{e.class}\n\n#{e}", severity: :critical }
      end

      private

      def model_names_must_be_valid
        invalid = (Array(models) + custom_models.to_h.keys).reject { |name| name.to_s =~ MODEL_NAME }
        errors.add :models, :invalid_names, names: invalid.join(', ') if invalid.any?
      end

      def custom_models_must_have_a_from_line
        without = custom_models.to_h.select { |_name, modelfile| modelfile_base(modelfile).blank? }.keys
        errors.add :custom_models, :needs_from, names: without.join(', ') if without.any?
      end

      def host_arch_must_have_an_ollama_build
        arch = guest&.host&.arch
        arches = CloudModel::Workers::Components::OllamaComponentWorker::ARCHES
        return if arch.blank? || arches.include?(arch)

        errors.add :base, :ollama_needs_arch, arch: arch, arches: arches.join(', ')
      end
    end
  end
end
