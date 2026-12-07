require 'stringio'
require 'securerandom'

module CloudModel
  module Workers
    module Services
      # Worker that deploys the Solr service inside a guest container.
      #
      # Pushes the Solr binary mirror (from {CloudModel::SolrMirror}) to `/opt`
      # and the Solr configuration image (from {CloudModel::SolrImage}) to
      # `/var/solr`, then renders the systemd service unit.
      class SolrWorker < CloudModel::Workers::Services::BaseWorker
        def write_config
          install_path = "/tmp/opt"
          config_path = "/tmp/solr"

          comment_sub_step "Deploy SOLR Mirror #{@model.deploy_solr_image.solr_version}"
          temp_file_name = "#{install_path.shellescape}.tar.bz2"
          io = StringIO.new(@model.deploy_solr_image.solr_mirror.file.data)
          @host.sftp.upload!(io, temp_file_name)
          mkdir_p install_path
          @host.exec "cd #{install_path.shellescape} && tar xzpf #{temp_file_name}"
          @host.sftp.remove!(temp_file_name)

          solr_version = @model.deploy_solr_image.solr_version.shellescape
          @host.exec! "rm #{install_path}/solr; ln -s /opt/solr-#{solr_version} #{install_path.shellescape}/solr", "Failed to create link to solr version"
          # Patch log4j config to set path to log
          @host.exec "sed -i 's/solr\.log=logs/solr.log=\/var\/solr\/log/' #{install_path.shellescape}/solr-#{solr_version}/server/resources/log4j.properties"

          push_tree install_path, '/', "Failed to upload SOLR Mirror to container", own: "opt/solr-#{solr_version}"

          comment_sub_step "Deploy SOLR Config #{@model.deploy_solr_image.name}"
          temp_file_name = "#{config_path.shellescape}.tar.bz2"
          io = StringIO.new(@model.deploy_solr_image.file.data)
          @host.sftp.upload!(io, temp_file_name)
          mkdir_p "#{config_path.shellescape}/solr"
          @host.exec "cd #{config_path.shellescape}/solr && tar xjpf #{temp_file_name}"
          @host.sftp.remove!(temp_file_name)

          # Create log folder
          mkdir_p "#{config_path.shellescape}/log"
          mkdir_p "#{config_path.shellescape}/cache"
          mkdir_p "#{config_path.shellescape}/data"

          push_tree config_path, '/var/', "Failed to upload SOLR Config to container", uid: 999

          render_to_guest "/cloud_model/guest/etc/systemd/system/solr.service", "/etc/systemd/system/solr.service", 0755, guest: @guest, model: @model
        end

        def service_name
          "solr"
        end

        def auto_start
          mkdir_p overlay_path
          render_to_remote "/cloud_model/guest/etc/systemd/system/solr.service.d/fix_perms.conf", "#{overlay_path}/fix_perms.conf"
          super
        end

        private

        # Brings a directory tree from the host into the container, below
        # `target` under its own name (/tmp/solr with '/var/' => /var/solr),
        # and removes it on the host.
        #
        # Deploy of a stopped container: copied straight into the rootfs
        # through the deploy mount, as upload_to_guest does. A `file push`
        # makes the container manager mount the dataset itself and takes
        # our mount away with it — every later step of the deploy then
        # wrote into the empty mountpoint directory or failed. The rootfs is
        # an unshifted clone, so the tree is owned with the container's own
        # ids (see Workers::BaseWorker#own_in_rootfs).
        #
        # Running container: through the container manager, which maps the
        # ids. Incus refuses ids on a recursive push ("Can't supply
        # uid/gid/mode in recursive mode"); there the tree arrives
        # root-owned and the unit's ExecStartPre (fix_perms.conf) hands
        # /var/solr to solr before every start.
        #
        # @param source [String] directory on the host
        # @param target [String] directory in the container, with trailing slash
        # @param error [String] message when the transfer fails
        # @param uid [Integer] owner (and group) of the tree in the container
        # @param own [String] path below the rootfs to own instead of the
        #   whole tree (a tree copied into a directory other things live in)
        def push_tree source, target, error, uid: 0, own: nil
          if @lxc.mounted?
            rootfs = "#{@lxc.mountpoint}/rootfs"
            dest = "#{rootfs}#{target}#{File.basename(source)}"
            @host.exec!("mkdir -p #{dest.shellescape} && cp -a #{source.shellescape}/. #{dest.shellescape}/ && rm -rf #{source.shellescape}", error)
            own_in_rootfs((own ? "#{rootfs}/#{own}" : dest).shellescape, uid: uid)
          else
            owner = uid == 0 || @host.incus? ? '' : " --uid #{uid} --gid #{uid}"
            @host.exec!("#{@host.lxc_bin} file push #{source.shellescape}/ #{@lxc.name}#{target} -p -r#{owner} && rm -rf #{source.shellescape}", error)
          end
        end
      end
    end
  end
end