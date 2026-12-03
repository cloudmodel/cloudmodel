module CloudModel
  module Workers
    module Components
      # Component worker that installs the Ollama model server into a guest
      # template chroot.
      #
      # Ollama publishes no apt repository; the release archive is downloaded
      # from GitHub and checked against the release's `sha256sum.txt`. The
      # archive carries the GPU runtimes next to the CPU one; cloudmodel
      # passes no GPU into a container, so they are left out of the template
      # (about a gigabyte). The `ollama` system user, its home and the systemd
      # unit are created here so the {Services::Ollama} worker only has to
      # render the configuration.
      class OllamaComponentWorker < BaseComponentWorker
        # Ollama release installed when the service does not pin one.
        OLLAMA_VERSION = "0.40.19".freeze

        # Architectures Ollama publishes a Linux build for.
        ARCHES = %w[amd64 arm64].freeze

        RELEASES = "https://github.com/ollama/ollama/releases/download".freeze

        # Directories of GPU runtimes below lib/ollama.
        GPU_RUNTIMES = %w[cuda_* rocm* vulkan* mlx*].freeze

        def version
          @options[:component].try(:version).presence || OLLAMA_VERSION
        end

        def build build_path
          unless ARCHES.include? @template.arch
            raise "Ollama #{version} publishes Linux builds for #{ARCHES.join(', ')} only, not for #{@template.arch}"
          end

          chroot! build_path, "apt-get install curl ca-certificates zstd -y", "Failed to install download tooling"

          chroot! build_path, "getent group ollama || addgroup --system ollama", "Failed to create ollama group"
          chroot! build_path, "getent passwd ollama || adduser --system --home #{CloudModel::Services::Ollama::DATA_DIR} --shell /usr/sbin/nologin --ingroup ollama --disabled-password --gecos 'Ollama' ollama", "Failed to create ollama user"
          chroot! build_path, "mkdir -p #{CloudModel::Services::Ollama::MODELS_DIR} #{CloudModel::Services::Ollama::MODELFILE_DIR} && chown -R ollama:ollama #{CloudModel::Services::Ollama::DATA_DIR}", "Failed to create ollama directories"

          base = "#{RELEASES}/v#{version}"
          archive = "ollama-linux-#{@template.arch}.tar.zst"

          chroot! build_path, "mkdir -p /tmp/ollama && cd /tmp/ollama && curl -fsSL #{"#{base}/sha256sum.txt".shellescape} -o sha256sum.txt && curl -fsSL #{"#{base}/#{archive}".shellescape} -o #{archive}", "Failed to download ollama #{version} (#{@template.arch})"
          chroot! build_path, "cd /tmp/ollama && grep -E #{"  (\\./)?#{archive.gsub('.', '\\.')}$".shellescape} sha256sum.txt | sed 's#  \\./#  #' | sha256sum -c --strict -", "Checksum of #{archive} does not match the release's sha256sum.txt"
          chroot! build_path, "rm -rf /usr/local/lib/ollama && zstd -dc /tmp/ollama/#{archive} | tar -xf - -C /usr/local && rm -rf /tmp/ollama", "Failed to install ollama"
          chroot! build_path, "cd /usr/local/lib/ollama && rm -rf #{GPU_RUNTIMES.join(' ')}", "Failed to drop the GPU runtimes"
          # Without a running server the client only warns and still prints its
          # own version.
          chroot! build_path, "/usr/local/bin/ollama --version </dev/null 2>&1 | grep -q #{version.shellescape}", "Ollama binary not runnable"

          mkdir_p "#{build_path}/lib/systemd/system"
          render_to_remote "/cloud_model/guest/lib/systemd/system/ollama.service", "#{build_path}/lib/systemd/system/ollama.service"
        end
      end
    end
  end
end
