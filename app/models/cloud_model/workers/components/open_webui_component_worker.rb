module CloudModel
  module Workers
    module Components
      # Component worker that installs Open WebUI into a guest template chroot.
      #
      # Open WebUI is installed with pip into a virtual environment at
      # {CloudModel::Services::OpenWebui::INSTALL_DIR}, pinned to the release. It pulls in
      # PyTorch (for its built-in embedding model); from PyPI that is the CUDA
      # build with several gigabytes of GPU libraries, which a container
      # without a GPU cannot use, so the CPU build is installed first from
      # PyTorch's own index and pip keeps it. The `open-webui` system user,
      # its directories and the systemd unit are created here so the
      # {Services::OpenWebui} worker only has to render the configuration.
      class OpenWebuiComponentWorker < BaseComponentWorker
        # Open WebUI release installed when the service does not pin one.
        OPEN_WEBUI_VERSION = "0.13.5".freeze

        # PyTorch builds without GPU libraries.
        TORCH_CPU_INDEX = "https://download.pytorch.org/whl/cpu".freeze

        def version
          @options[:component].try(:version).presence || OPEN_WEBUI_VERSION
        end

        def build build_path
          dir = CloudModel::Services::OpenWebui::INSTALL_DIR
          venv_python = "#{dir}/bin/python"

          chroot! build_path, "apt-get install python3 python3-venv python3-dev build-essential curl ca-certificates -y", "Failed to install Python"
          chroot! build_path, "python3 -c 'import sys; sys.exit(0 if (3, 11) <= sys.version_info[:2] < (3, 13) else 1)'", "Open WebUI #{version} needs Python 3.11 or 3.12; the template's Python is not one of them (use #{CloudModel::Services::OpenWebui::PYTHON_OS_VERSIONS.join(' or ')})"

          chroot! build_path, "getent group open-webui || addgroup --system open-webui", "Failed to create open-webui group"
          chroot! build_path, "getent passwd open-webui || adduser --system --home #{CloudModel::Services::OpenWebui::DATA_DIR} --shell /usr/sbin/nologin --ingroup open-webui --disabled-password --gecos 'Open WebUI' open-webui", "Failed to create open-webui user"
          chroot! build_path, "mkdir -p #{CloudModel::Services::OpenWebui::DATA_DIR} #{CloudModel::Services::OpenWebui::CONFIG_DIR} && chown open-webui:open-webui #{CloudModel::Services::OpenWebui::DATA_DIR} && chown root:open-webui #{CloudModel::Services::OpenWebui::CONFIG_DIR} && chmod 750 #{CloudModel::Services::OpenWebui::CONFIG_DIR}", "Failed to create open-webui directories"

          chroot! build_path, "rm -rf #{dir} && python3 -m venv #{dir} && #{venv_python} -m pip install --no-cache-dir --upgrade pip", "Failed to create the Open WebUI virtual environment"
          chroot! build_path, "#{venv_python} -m pip install --no-cache-dir torch --index-url #{TORCH_CPU_INDEX}", "Failed to install PyTorch (CPU)"
          chroot! build_path, "#{venv_python} -m pip install --no-cache-dir #{"open-webui==#{version}".shellescape}", "Failed to install open-webui #{version}"
          chroot! build_path, "#{venv_python} -c 'import torch; assert not torch.version.cuda, \"CUDA build of torch installed\"'", "PyTorch is not the CPU build"
          # The CLI has no top-level --version; check the installed package
          # and that the application imports.
          chroot! build_path, "#{venv_python} -c 'import importlib.metadata as m, open_webui; assert m.version(\"open-webui\") == \"#{version}\"'", "Open WebUI #{version} not importable"

          mkdir_p "#{build_path}/lib/systemd/system"
          render_to_remote "/cloud_model/guest/lib/systemd/system/open_webui.service", "#{build_path}/lib/systemd/system/open_webui.service"
        end
      end
    end
  end
end
