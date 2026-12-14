module CloudModel
  module Workers
    module Components
      # Component worker that installs MongoDB into a guest template chroot.
      #
      # Adds the MongoDB apt repository for the requested version (defaults to 7.0),
      # supporting both Ubuntu and Debian base OS flavours. On Ubuntu 18.04 (Bionic)
      # also installs the `libreadline5` compatibility package.
      class MongodbComponentWorker < BaseComponentWorker
        def mongoversion
          @options[:component].try(:version) || "7.0"
        end

        # The name the vendor publishes the release key under: by line up
        # to 8 (server-8.0.asc), by major release from 9 on (server-9.asc).
        def key_name
          major = mongoversion.to_s.split('.').first
          major.to_i >= 9 ? major : mongoversion
        end

        def build build_path
          chroot! build_path, "apt-get install gnupg curl -y", "Failed to install key management"
          chroot! build_path, "curl -fsSL https://pgp.mongodb.com/server-#{key_name}.asc | sudo gpg -o /usr/share/keyrings/mongodb-server-#{mongoversion}.gpg --dearmor", "Failed to add mongodb key"

          if @template.os_version =~ /ubuntu-/
            chroot! build_path, "echo 'deb [ arch=amd64,arm64 signed-by=/usr/share/keyrings/mongodb-server-#{mongoversion}.gpg ] https://repo.mongodb.org/apt/ubuntu #{CloudModel.debian_short_name(@template.os_version)}/mongodb-org/#{mongoversion} multiverse' | sudo tee /etc/apt/sources.list.d/mongodb-org-#{mongoversion}.list", "Failed to add mongodb to list if repos"
          else
            chroot! build_path, "echo 'deb [ signed-by=/usr/share/keyrings/mongodb-server-#{mongoversion}.gpg ] http://repo.mongodb.org/apt/debian #{CloudModel.debian_short_name(@template.os_version)}/mongodb-org/#{mongoversion} main' | sudo tee /etc/apt/sources.list.d/mongodb-org-#{mongoversion}.list", "Failed to add mongodb to list if repos"
          end

          chroot! build_path, "apt-get update", "Failed to update packages"

          if CloudModel.debian_name(@template.os_version) == 'Bionic Beaver'
            chroot! build_path, "apt-get install libreadline5 mongodb-org -y", "Failed to install mongodb"
          else
            chroot! build_path, "apt-get install mongodb-org -y", "Failed to install mongodb"
          end
        end
      end
    end
  end
end