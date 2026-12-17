module CloudModel
  module Services
    # MongoDB database service embedded in a {Guest}.
    #
    # Supports standalone and replica-set configurations. When assigned to a
    # {MongodbReplicationSet}, the `mongodb_replication_priority` and
    # `mongodb_replication_arbiter_only` fields control this node's role within
    # the set. Backups use `mongodump --gzip`.
    class Mongodb < Base
      include CloudModel::Mixins::ServerPlatform
      # @!attribute [rw] port
      #   @return [Integer] MongoDB listen port (default: 27017)
      field :port, type: Integer, default: 27017

      # @!attribute [rw] mongodb_version
      #   @return [String] release line to install, e.g. `"8.0"` (default: `"8.0"`)
      field :mongodb_version, type: String, default: '8.0'

      # @!attribute [rw] mongodb_distribution
      #   @return [String] server packages: `"mongodb"` (MongoDB Community from
      #     MongoDB's repository) or `"percona"` (Percona Server for MongoDB, a
      #     drop-in replacement from Percona's repository; same data files, so
      #     a member can be switched by a redeploy). Default `"mongodb"`.
      field :mongodb_distribution, type: String, default: 'mongodb'

      # @!attribute [rw] telemetry
      #   @return [Boolean] Percona Server for MongoDB only: send usage
      #     telemetry to Percona (server parameter and telemetry agent). Off by default.
      field :telemetry, type: Mongoid::Boolean, default: false

      # @!attribute [rw] mongodb_replication_priority
      #   @return [Integer] replica-set election priority (0–100; 0 = never elected)
      field :mongodb_replication_priority, type: Integer, default: 50

      # @!attribute [rw] mongodb_replication_arbiter_only
      #   @return [Boolean] when true, this node is an arbiter and gets priority 0
      field :mongodb_replication_arbiter_only, type: Boolean, default: false

      # @!attribute [rw] mongodb_replication_set
      #   @return [CloudModel::MongodbReplicationSet, nil] the replica set this node belongs to
      belongs_to :mongodb_replication_set, class_name: "CloudModel::MongodbReplicationSet", optional: true

      # @!attribute [rw] mongodb_backup_exclude_collection_prefixes
      #   @return [Array<String>] collection-name prefixes to skip in the
      #     per-service mongodump backup (standalone members only; replica sets
      #     take their excludes from the associated WebImage)
      field :mongodb_backup_exclude_collection_prefixes, type: Array, default: []

      # @!attribute [rw] patch_without_backup
      #   @return [Boolean] standalone services only (a member's set has the
      #     same switch): the data is not worth a backup, so the patch run
      #     takes the service although none is configured
      field :patch_without_backup, type: Mongoid::Boolean, default: false

      # @!attribute [rw] wiredtiger_cache_size_gb
      #   @return [Float, nil] WiredTiger cache in GB; nil derives it from the
      #     guest's memory (see #effective_wiredtiger_cache_size_gb)
      field :wiredtiger_cache_size_gb, type: Float

      # The WiredTiger cache mongod runs with. mongod's own default (half of
      # RAM minus 1 GB) is meant for a server shared with other software; in a
      # container that runs nothing else it wastes most of the memory. Derived
      # here as three quarters of the guest's memory, but leaving at least
      # 1.5 GB: the rest is connections, mongod's own bookkeeping and the
      # container's page cache (the host's ARC adds to it unless the volume
      # runs with primarycache=metadata). Rounded down to 0.25 GB.
      # @return [Float] cache size in GB
      def effective_wiredtiger_cache_size_gb
        return wiredtiger_cache_size_gb.to_f if wiredtiger_cache_size_gb.to_f > 0
        memory_gb = guest&.memory_size.to_f / 1024**3
        return 0.25 if memory_gb <= 0
        cache = [memory_gb * 0.75, memory_gb - 1.5].min
        [(cache * 4).floor / 4.0, 0.25].max
      end

      # Sets the WiredTiger cache of the running mongod to
      # #effective_wiredtiger_cache_size_gb — no restart, mongod resizes the
      # cache in place. The config file is updated by the caller (see
      # Workers::Services::MongodbWorker#apply_wiredtiger_cache_live!).
      # @return [Boolean] whether mongod accepted it
      def set_runtime_wiredtiger_cache!
        client = Mongo::Client.new(["#{guest.private_address}:#{port}"], direct_connection: true,
          connect_timeout: 5, server_selection_timeout: 5, database: 'admin')
        megabytes = (effective_wiredtiger_cache_size_gb * 1024).round
        client.database.command(setParameter: 1, wiredTigerEngineRuntimeConfig: "cache_size=#{megabytes}M")
        true
      ensure
        client&.close
      end

      # The cache mongod is actually running with, in GB.
      def running_wiredtiger_cache_size_gb
        client = Mongo::Client.new(["#{guest.private_address}:#{port}"], direct_connection: true,
          connect_timeout: 5, server_selection_timeout: 5, database: 'admin')
        bytes = client.database.command(serverStatus: 1).first.dig('wiredTiger', 'cache', 'maximum bytes configured')
        (bytes.to_f / 1024**3).round(2)
      ensure
        client&.close
      end

      # Whether this member is the replica set's primary right now.
      def running_primary?
        client = Mongo::Client.new(["#{guest.private_address}:#{port}"], direct_connection: true,
          connect_timeout: 5, server_selection_timeout: 5, database: 'admin')
        doc = client.database.command(hello: 1).first
        doc['isWritablePrimary'] || doc['ismaster']
      ensure
        client&.close
      end

      # Accept a whitespace/comma-separated string from forms as well as an array.
      def mongodb_backup_exclude_collection_prefixes=(value)
        value = value.split(/[\s,]+/) if value.is_a?(String)
        super(Array(value).map { |v| v.to_s.strip }.reject(&:blank?))
      end

      DISTRIBUTIONS = %w(mongodb percona).freeze

      validates :mongodb_replication_priority, inclusion: {in: 0..100}
      validates :mongodb_distribution, inclusion: {in: DISTRIBUTIONS}

      # @return [Boolean] whether the server comes from Percona
      def percona?
        mongodb_distribution == 'percona'
      end

      def self.server_distribution_field
        :mongodb_distribution
      end

      def self.server_version_field
        :mongodb_version
      end

      # Lines offered where the platform table knows nothing.
      def self.default_lines distribution
        distribution == 'percona' ? %w(7.0 8.0) : CloudModel.mongodb_version_path
      end

      # @return [Symbol] component name of the distribution (without line)
      def component_for distribution
        distribution == 'percona' ? :percona_server_mongodb : :mongodb
      end

      # System user the server packages run mongod as (and own the data
      # directory): `mongodb` for MongoDB's packages, `mongod` for Percona's.
      # @return [String]
      def mongodb_user
        percona? ? 'mongod' : 'mongodb'
      end

      # Server package of the distribution; the others of the family share
      # its name as prefix (`mongodb-org*`, `percona-server-mongodb*`).
      # @return [String]
      def server_package
        percona? ? 'percona-server-mongodb-server' : 'mongodb-org-server'
      end

      # Replica-set members are backed up ONCE at the set level, so enabling
      # backups on a member toggles the set instead; the member stores/reports
      # false. Standalone members back up per service via mongodump.
      def has_backups
        if mongodb_replication_set
          !!mongodb_replication_set.has_backups
        else
          super
        end
      end

      def has_backups=(state)
        if rs = mongodb_replication_set
          self[:has_backups] = false
          rs.has_backups = state
          rs.save if rs.persisted? && rs.changed?
        else
          super
        end
      end

      def kind
        :mongodb
      end

      def components_needed
        server = percona? ? :"percona_server_mongodb@#{mongodb_version}" : :"mongodb@#{mongodb_version}"
        ([server] + super).uniq
      end

      def sanitize_service_data data
        data.keys.each do |k|
          if k =~ /^\$/
            new_k = k.gsub(/^\$/, '')
            data[new_k] = data.delete k
            k = new_k
          end

          v = data[k]
          if v.is_a? Hash
            data[k] = sanitize_service_data data[k]
          end
        end
        data
      end

      # Holds data: let it flush and close cleanly before the container is killed.
      def stop_timeout
        60
      end

      # Driver errors a second attempt usually cures: a handshake that
      # overran the budget (a cross-site path while backups load both ends),
      # or the socket the driver then finds closed. With a one second budget
      # these raised false "not reachable" issues at night.
      TRANSIENT_STATUS_ERRORS = [
        Mongo::Error::NoServerAvailable, Mongo::Error::SocketError,
        Mongo::Error::SocketTimeoutError, Mongo::Error::ConnectionPerished
      ].freeze

      def service_status
        attempts = 0
        begin
          attempts += 1
          mongo_client = Mongo::Client.new(["#{server_uri}"], connect_timeout: 5, server_selection_timeout: 5, socket_timeout: 10, connect: :direct)
          data = mongo_client.database.command('serverStatus' => true).first
          data['featureCompatibilityVersion'] = mongo_client.database.command(getParameter: 1, featureCompatibilityVersion: 1).first['featureCompatibilityVersion']['version']
        rescue *TRANSIENT_STATUS_ERRORS => e
          # ensure does not run on retry — release the failed client here.
          mongo_client&.close
          mongo_client = nil
          retry if attempts < 2
          severity = e.is_a?(Mongo::Error::NoServerAvailable) ? :critical : :warning
          return {key: :not_reachable, error: "#{e.class}\n\n#{e.to_s}", severity: severity}
        rescue Exception => e
          return {key: :not_reachable, error: "#{e.class}\n\n#{e.to_s}", severity: :warning}
        ensure
          mongo_client&.close
        end

        # Remove keys containing config details and doubled values
        %w(host process pid uptimeMillis uptimeEstimate localTime ).each do |k|
          data.delete(k)
        end

        begin
          data['backgroundFlushing'].delete('last_finished')
        rescue
        end

        sanitize_service_data data.as_json
      end

      def server_uri
        "#{private_address}:#{port}"
      end

      def mongodb_replication_priority
        # Make sure it sets priority to 0 if it is arbiter only
        if mongodb_replication_arbiter_only
          0
        else
          super
        end
      end

      def mongodb_replication_set_master?
        if monitoring_last_check_result and monitoring_last_check_result['repl'] and monitoring_last_check_result['repl']['primary']
          monitoring_last_check_result['repl']['primary'] == "#{guest.private_address}:#{port}"
        else
          nil
        end
      end

      def mongodb_replication_set_version
        if monitoring_last_check_result and monitoring_last_check_result['repl']
          monitoring_last_check_result['repl']['setVersion']
        else
          # Not available via monitoring for some reasons
          "-"
        end
      end

      def backupable?
        true
      end

      # MongoDB's data (and journal) live here; this is the dataset that the ZFS
      # volume backup snapshots, so it pairs this service with that volume.
      def backup_data_mount_point
        'var/lib/mongodb'
      end

      # Flush and lock writes around a filesystem snapshot, then unlock. The
      # atomic ZFS snapshot is already crash-consistent (journal on the same
      # dataset); this is belt-and-suspenders to get a checkpoint-clean image.
      # The lock is held only for the (near-instant) snapshot. Best run against
      # a secondary.
      def with_backup_consistency
        client = Mongo::Client.new(
          [server_uri], connect_timeout: 5, server_selection_timeout: 5, connect: :direct
        )
        client.use(:admin).database.command(fsync: 1, lock: true)
        begin
          yield
        ensure
          client.use(:admin).database.command(fsyncUnlock: 1)
        end
      ensure
        client&.close
      end

      def backup
        return false unless has_backups
        # Replica-set members are dumped once at the set level, not per member.
        return false if mongodb_replication_set

        timestamp = Time.now.strftime "%Y%m%d%H%M%S"
        target = "#{backup_directory}/#{timestamp}"
        FileUtils.mkdir_p backup_directory

        if run_mongodump target
          FileUtils.rm_f "#{backup_directory}/latest"
          # Relative link: survives Capistrano release pruning.
          FileUtils.ln_s timestamp, "#{backup_directory}/latest"
          record_successful_backup
          cleanup_backups

          true
        else
          FileUtils.rm_rf target
          false
        end
      end

      # Restore a dump back into this standalone member. `mongorestore --drop`
      # drops each collection before reloading it, destroying current data, so
      # this is guarded by `force:` to prevent an accidental console trigger.
      # @param timestamp [String] 'latest' or a 14-digit backup timestamp
      # @param force [Boolean] must be true to acknowledge the destructive --drop
      def restore timestamp='latest', force: false
        unless force
          raise CloudModel::BackupError,
            "Refusing to restore mongodb #{name}: `mongorestore --drop` " \
            "destroys current collections. Pass force: true to proceed."
        end

        source = "#{backup_directory}/#{timestamp}"
        if File.exist? source
          command = "LC_ALL=C mongorestore --drop -h #{guest.private_address.shellescape} --port #{port.to_i} #{source.shellescape}"

          Rails.logger.debug command
          Rails.logger.debug `#{command}`

          return $?.success?
        else
          return false
        end
      end

      private

      # Run mongodump for this (standalone) member. With configured exclusion
      # prefixes, dump each database separately (mongodump's exclusion flags
      # require --db); otherwise dump the whole node.
      # @return [Boolean]
      def run_mongodump target
        base = "LC_ALL=C mongodump --gzip -h #{guest.private_address.shellescape} --port #{port.to_i}"

        prefixes = mongodb_backup_exclude_collection_prefixes
        if prefixes.blank?
          return run_command "#{base} -o #{target.shellescape}"
        end

        exclude = prefixes.map { |p| "--excludeCollectionsWithPrefix=#{p.shellescape}" }.join(' ')
        dbs = backup_databases
        return false if dbs.blank?
        dbs.all? do |db|
          run_command "#{base} --db #{db.shellescape} #{exclude} -o #{target.shellescape}"
        end
      end

      # Names of the non-system databases on this member.
      # @return [Array<String>]
      def backup_databases
        client = Mongo::Client.new(
          [server_uri], connect_timeout: 5, server_selection_timeout: 5, connect: :direct
        )
        client.database_names - %w(admin config local)
      ensure
        client&.close
      end

      def run_command command
        CloudModel.backup_exec command
      end
    end
  end
end
