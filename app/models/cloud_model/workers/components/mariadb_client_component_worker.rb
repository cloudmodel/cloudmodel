module CloudModel
  module Workers
    module Components
      # Component worker that installs the MariaDB client and development headers
      # into a guest template chroot.
      #
      # Adds the official MariaDB repository via the `mariadb_repo_setup` script
      # to ensure a recent version, then installs `mariadb-client` and
      # `libmariadb-dev`.
      class MariadbClientComponentWorker < BaseComponentWorker
        def build build_path
          # A MySQL server of another distribution brings its own client, and
          # the packages conflict: installing mariadb-client next to it would
          # remove that server again. Its client serves the same purpose.
          success, _ = chroot build_path, "command -v mysql"
          return if success

          # Use latest mariadb instead of Ubunu's one
          chroot! build_path, "apt-get install curl -y", "Failed to install curl"
          chroot! build_path, "curl -sS https://dlm.mariadb.com/MariaDB/mariadb_repo_setup | bash", "Failed to setup mariadb repository"

          chroot! build_path, "apt-get install mariadb-client libmariadb-dev -y", "Failed to install mariadb client"
        end
      end
    end
  end
end