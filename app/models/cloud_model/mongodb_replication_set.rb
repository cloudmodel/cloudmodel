module CloudModel
  # The release lines a set steps through, one featureCompatibilityVersion
  # at a time (#update_feature_compatibility_version!). Major releases only:
  # MongoDB stops patching a minor release (8.2, 8.3) once the next one is
  # out, and before 9.0 a set on a minor cannot leave it but through every
  # later minor; 8.0 upgrades to 9.0 directly. From 9.0 on, self-managed
  # deployments get majors and the yearly x.5 Feature Update release only.
  def self.mongodb_version_path
    ["3.2", "3.4", "3.6", "4.0", "4.2", "4.4", "5.0", "6.0", "7.0", "8.0", "9.0"]
  end

  # Manages a MongoDB replica set across multiple {Services::Mongodb} instances.
  #
  # After creating and configuring the member services, call {#initiate} once to
  # bootstrap the replica set. Subsequent membership changes are handled via
  # {#reconfig}. The {#status} method reflects the live replica set state
  # returned by `replSetGetStatus`.
  class MongodbReplicationSet
    include Mongoid::Document
    include Mongoid::Timestamps
    include CloudModel::Mixins::HasIssues
    include CloudModel::Mixins::BackupTools

    # Written by record_successful_backup — DB-based backup freshness, see
    # BackupTools#last_backup_at.
    field :last_successful_backup_at, type: Time
    include CloudModel::Mixins::Backupable
    prepend CloudModel::Mixins::SmartToString

    # @!attribute [rw] name
    #   @return [String] replica set name (used in MongoDB config as `_id`)
    field :name, type: String

    # @!attribute [rw] initiated
    #   @return [Boolean] true once `rs.initiate()` has been run successfully
    field :initiated, type: Boolean, default: false

    # @!attribute [rw] active
    #   @return [Boolean, nil] whether the replica set is currently considered active
    field :active, type: Boolean

    # @!attribute [rw] has_backups
    #   @return [Boolean] back this replica set up once (via mongodump against a
    #     secondary) instead of per member
    field :has_backups, type: Boolean, default: false

    # @!attribute [rw] patch_without_backup
    #   @return [Boolean] the set holds nothing worth a backup (test data):
    #     the patch run takes it although no backup is configured
    field :patch_without_backup, type: Boolean, default: false

    # @!attribute [rw] web_image
    #   @return [CloudModel::WebImage, nil] the app using this set; its
    #     `mongodb_backup_exclude_collection_prefixes` are skipped in backups
    belongs_to :web_image, class_name: "CloudModel::WebImage", optional: true

    # @!attribute [rw] mongodb_backup_exclude_collection_prefixes
    #   @return [Array<String>] collection-name prefixes to skip in this set's
    #     mongodump backup, in addition to those from the associated WebImage
    field :mongodb_backup_exclude_collection_prefixes, type: Array, default: []

    # Accept a whitespace/comma-separated string from forms as well as an array.
    def mongodb_backup_exclude_collection_prefixes=(value)
      value = value.split(/[\s,]+/) if value.is_a?(String)
      super(Array(value).map { |v| v.to_s.strip }.reject(&:blank?))
    end

    # @return [Mongoid::Criteria<CloudModel::Guest>] guests running a member service
    def guests
      CloudModel::Guest.where("services.mongodb_replication_set_id" => id)
    end

    # @return [Array<CloudModel::Services::Mongodb>] all member services
    def services
      guests.map{ |guest|
        guest.services.where(mongodb_replication_set_id: id).to_a
      }.flatten
    end

    # Adds a MongoDB service to this replica set.
    # @param service [CloudModel::Services::Mongodb]
    def add_service service
      service.update_attribute :mongodb_replication_set_id, id
    end

    # Reads the current `featureCompatibilityVersion` from the live replica set.
    # @return [String, nil] e.g. `"6.0"`, or nil if unreachable
    def feature_compatibility_version
      begin
        db_command(getParameter: 1, featureCompatibilityVersion: 1).first['featureCompatibilityVersion']['version']
      rescue
      end
    end

    # Builds the `rs.initiate()` JavaScript command string for this replica set.
    # @return [String]
    def init_rs_cmd
      cmd = "rs.initiate( {\n" +
            "   _id : \"#{name}\",\n" +
            "   members: [\n"

      services.each_with_index do |service,i|
        cmd += "      { _id: #{i}, host: \"#{service.private_address}:#{service.port}\", arbiterOnly: #{service.mongodb_replication_arbiter_only}, priority: #{service.mongodb_replication_priority} },\n"
      end

      cmd += "   ]\n" +
             "})\n"

      cmd
    end

    # @return [Array<String>] MongoDB URIs for all member services
    def service_uris
      services.map do |service|
        service.server_uri
      end
    end

    # @return [Array<String>] URIs for services not in a `:critical` monitoring state
    def operational_service_uris
      services.map do |service|
        service.server_uri if service.state != :critical
      end - [nil]
    end

    # Returns a live Mongo::Client connected to the operational members, or false/nil
    # when the set is uninitiated or all members are down.
    # @return [Mongo::Client, false, nil]
    def client
      if initiated? and operational_service_uris.first
        begin
          Mongo::Client.new(operational_service_uris, connect_timeout: 1, server_selection_timeout: 1)
        rescue
          false
        end
      else
        nil
      end
    end

    # Runs a MongoDB admin command and returns the result documents.
    # @param command [Hash] the command hash, e.g. `{ replSetGetStatus: true }`
    # @return [Array<Hash>, nil]
    def db_command command
      if c = client
        begin
          c.database.command(command).documents
        rescue Exception => e
          [{'retval' => {error: "Can´t execute #{command}"}, 'exception' => e.to_s}]
        ensure
          c.close
        end
      end
    end

    # def eval js
    #   if res = db_command(eval: js)
    #     res.first['retval']
    #   else
    #     false
    #   end
    # end

    # Bootstraps the replica set by running `rs.initiate()` on a member whose
    # deploy has finished — a data member before an arbiter — or, when none
    # has, on the first guest. Sets {#initiated} to true on success and
    # triggers a monitoring check (whose failure does not undo the success).
    # @return [Array(Boolean, String)] `[success, output]`
    def initiate
      members = guests.to_a
      if members.blank?
        return false, 'No guests found'
      end
      finished = members.select { |guest| guest.deploy_state == :finished }
      runner = finished.detect { |guest| not arbiter_guest?(guest) } || finished.first || members.first
      ret, msg = runner.exec "mongosh --quiet --eval #{init_rs_cmd.shellescape}"
      if ret
        ret = false if msg =~ /"ok"\s\:\s0/
        update_attribute :initiated, true if ret
        begin
          CloudModel::Monitoring::MongodbReplicationSetChecks.new(self).check
        rescue => e
          Rails.logger.warn "Replica set #{name}: monitoring check after initiate failed: #{e.class}: #{e.message}"
        end
      end
      return ret, msg
    end

    def arbiter_guest? guest
      guest.services.any? { |service| service.is_a?(CloudModel::Services::Mongodb) and service.mongodb_replication_arbiter_only }
    end

    # Returns the live replica set status merged with service metadata.
    # @param options [Hash]
    # @option options [Boolean] :service_id_only replace service objects with their IDs
    # @return [Hash]
    def status options={}
      data = db_command(replSetGetStatus: true).try :first
      data ||= {}
      data['members'] ||= []

      services.each do |service|
        member = data['members'].find{|member| member['name'] == service.server_uri}

        if member
          member['found'] = true
          member['service'] = service
        else
          data['members'] << {
            '_id' => nil,
            'name' => service.server_uri,
            'found' => false,
            'service' => service,
            'state' => -1,
            'stateStr' => 'N/C'
          }
        end
      end

      data['clusterTime'] = data.delete('$clusterTime')

      if options[:service_id_only]
        data['members'] = data['members'].map do |member|
          if member['service']
            member['host_id'] = member['service'].guest.host_id
            member['guest_id'] = member['service'].guest.id
            member['service_id'] = member.delete('service').id
            member
          end
        end
      end

      data
    end

    def read_config
      config = db_command(replSetGetConfig: true, commitmentStatus: true)
      if config.first['exception']
        raise RuntimeError, "#{config.first['retval'][:error]}\n\n#{config.first['exception']}"
      end
      unless config.first['commitmentStatus']
        raise RuntimeError, "Previous reconfig has not been committed yet"
      end
      config.first['config']
    end

    # Reconciles the live replica set configuration with the current service list,
    # adding missing members and updating priorities. Handles the arbiter-only
    # constraint by calling itself recursively when that setting changes.
    # @return [Array<Hash>] result documents from `replSetReconfig`
    def reconfig
      begin
        config = read_config
      rescue Exception => e
        puts e
        initiate
        config = read_config
      end

      new_members = []
      max_member_id = config['members'].map{|m| m['_id']}.max
      has_changed_arbiter_setting_on_member = false

      services.each do |service|
        member = config['members'].find{|m| m['host'] == service.server_uri} || {
          '_id' => (max_member_id += 1),
          'host' => service.server_uri,
          'arbiterOnly' => service.mongodb_replication_arbiter_only
        }

        member['priority'] = service.mongodb_replication_priority

        # Increase id if arbiterOnly did change from previous config
        if not member['arbiterOnly'].nil? and member['arbiterOnly'] != service.mongodb_replication_arbiter_only
          puts "#{service} on #{service.guest} changed arbiter to #{member['arbiterOnly']}"
          has_changed_arbiter_setting_on_member = true
        else
          new_members << member
        end
      end

      config['version'] += 1
      config['members'] = new_members

      res = db_command replSetReconfig: config

      if has_changed_arbiter_setting_on_member and res.first['ok']
        puts 'Reconfig again to change arbiter setting...'
        return reconfig
      end

      res
    end


    # def add host
    #   eval "rs.add('#{host}')"
    # end
    #
    # def remove host
    #   eval "rs.remove('#{host}')"
    # end

    # Steps the `featureCompatibilityVersion` up to `version` one step at a time,
    # redeploying services as needed to match the required MongoDB binary version.
    # @param version [String] target FCV, e.g. `"7.0"`
    # @param options [Hash]
    # @option options [Boolean] :debug verbose logging
    # @return [Boolean] false if already at target or upgrade is impossible
    def update_feature_compatibility_version! version, options={}
      unless CloudModel::mongodb_version_path.index(version)
        puts "Version #{version} is not in the allowed versions (#{CloudModel::mongodb_version_path * ', '})"
        return false
      end

      if services.blank?
        puts "No services found"
        return false
      end

      features = feature_compatibility_version

      if version == features
        puts "Already on requested feature level #{version}"
        return false
      end
      if version < features
        puts "You can not downgrade a replication set (#{features} => #{version})"
        return false
      end
      unless CloudModel::mongodb_version_path.index(features)
        puts "Current feature level #{features} is not in the version path (#{CloudModel::mongodb_version_path * ', '}): a minor release — set the next major by hand first"
        return false
      end

      if latest_compatible_version = CloudModel::mongodb_version_path[CloudModel::mongodb_version_path.index(features) + 1]
        puts "# Check if version of current services is #{latest_compatible_version}"
        deployed = false
        # ensure all guests are up to there set mongo version
        services.each do |service|
          unless current_version = service.service_status['version']
            puts "Service #{service.name} on guest #{service.guest.host.name}:#{service.guest.name} not running?"
          end
          service.update_attribute :mongodb_version, latest_compatible_version
          if service.mongodb_version > current_version
            puts "### Service #{service.name} on guest #{service.guest.host.name}:#{service.guest.name} needs updating (#{current_version} => #{service.mongodb_version})"
            service.guest.redeploy! force: true, debug: options[:debug]
            deployed = true
          end
        end
        if deployed
          puts "# Waiting for service to restart"
          sleep 60
        end
        puts "# Set Feature Compatibility Version to #{latest_compatible_version}"
        # From 7.0 on mongod refuses an FCV upgrade without the explicit
        # confirmation that there is no downgrade afterwards.
        fcv = { setFeatureCompatibilityVersion: latest_compatible_version }
        fcv[:confirm] = true if Gem::Version.new(latest_compatible_version) >= Gem::Version.new('7.0')
        puts db_command(fcv)
      else
        puts "There is no newer version available as the current compatibility version (#{features})"
        return false
      end

      if latest_compatible_version < version
        #next_version = CloudModel::mongodb_version_path[CloudModel::mongodb_version_path.index(latest_compatible_version) + 1]
        update_feature_compatibility_version! version, options
      end
      true
    end

    # Backup
    #
    # Logical, selective backup of the whole replica set with a SINGLE
    # `mongodump` (run from the admin instance against a secondary member, not
    # per member). Collections whose names start with a prefix listed in the
    # associated {WebImage}'s `mongodb_backup_exclude_collection_prefixes` are
    # skipped — the exclude list is read from the WebImage record here (the
    # WebImage does not run on the mongo host, so the admin forwards it to the
    # dump). Stored under {#backup_directory}; retention via BackupTools.

    # @param sets [Enumerable<CloudModel::MongodbReplicationSet>] subjects
    #   (default: all sets with backups enabled)
    def self.backup_all sets = where(has_backups: true)
      CloudModel.parallel_each(sets.to_a) do |set|
        CloudModel.with_backup_label set.name do
          started = Time.now
          begin
            if set.backup_with_state
              CloudModel.backup_log "replica set backup finished (#{(Time.now - started).round}s)"
            else
              CloudModel.backup_log "replica set backup FAILED"
            end
          rescue => e
            CloudModel.backup_log "replica set backup FAILED: #{e.message}"
            if defined?(ExceptionNotifier)
              ExceptionNotifier.notify_exception e, data: {replication_set: set.name, id: set.id.to_s}
            end
          ensure
            CloudModel.current_backup_run&.subject_finished!
          end
        end
      end
    end

    def backup_directory
      "#{CloudModel.config.backup_directory}/mongodb_replication_sets/#{id}"
    end

    # A non-arbiter secondary to dump from (falls back to any non-arbiter member).
    # @return [CloudModel::Services::Mongodb, nil]
    def backup_member
      members = services.reject(&:mongodb_replication_arbiter_only)
      members.find { |s| s.mongodb_replication_set_master? == false } || members.first
    end

    # Effective collection-name prefixes to exclude. When a WebImage is set its
    # list takes over (the app owns the list); otherwise the set's own list is
    # used.
    # @return [Array<String>]
    def backup_exclude_collection_prefixes
      if web_image
        web_image.mongodb_backup_exclude_collection_prefixes || []
      else
        mongodb_backup_exclude_collection_prefixes
      end
    end

    def backup
      return false unless has_backups

      member = backup_member
      unless member
        CloudModel.backup_log "no usable member to dump replica set #{name} from"
        Rails.logger.error "ReplSet backup: no usable member for #{name}"
        return false
      end
      CloudModel.backup_log "dumping via #{member.guest.name}:#{member.port}"

      timestamp = Time.now.strftime "%Y%m%d%H%M%S"
      target = "#{backup_directory}/#{timestamp}"
      FileUtils.mkdir_p backup_directory

      if run_replset_mongodump member, target
        FileUtils.rm_f "#{backup_directory}/latest"
        # Relative link: an absolute path would run through the Capistrano
        # release dir and dangle once that release is pruned.
        FileUtils.ln_s timestamp, "#{backup_directory}/latest"
        record_successful_backup
        cleanup_backups
        true
      else
        FileUtils.rm_rf target
        false
      end
    end

    # Restore a dump back into the set (writes go to the primary via the set
    # URI). `mongorestore --drop` drops each collection before reloading it,
    # destroying current data, so this is guarded by `force:` to prevent an
    # accidental console trigger.
    # @param timestamp [String] 'latest' or a 14-digit backup timestamp
    # @param force [Boolean] must be true to acknowledge the destructive --drop
    def restore timestamp = 'latest', force: false
      unless force
        raise CloudModel::BackupError,
          "Refusing to restore replica set #{name}: `mongorestore --drop` " \
          "destroys current collections. Pass force: true to proceed."
      end

      source = "#{backup_directory}/#{timestamp}"
      return false unless File.exist? source

      uri = "mongodb://#{service_uris * ','}/?replicaSet=#{name}"
      command = "LC_ALL=C mongorestore --drop --uri #{uri.shellescape} #{source.shellescape}"
      Rails.logger.debug command
      Rails.logger.debug `#{command}`
      $?.success?
    end

    private

    # Run a single mongodump against `member` (a secondary). When the WebImage
    # configures collection-prefix exclusions, dump each database separately
    # (mongodump's exclusion flags require --db); otherwise dump the whole node.
    # @return [Boolean]
    def run_replset_mongodump member, target
      host = member.guest.private_address
      port = member.port
      base = "LC_ALL=C mongodump --gzip --readPreference=secondary -h #{host.shellescape} --port #{port.to_i}"

      prefixes = backup_exclude_collection_prefixes
      if prefixes.blank?
        return run_command "#{base} -o #{target.shellescape}"
      end

      exclude = prefixes.map { |p| "--excludeCollectionsWithPrefix=#{p.shellescape}" }.join(' ')
      dbs = backup_databases host, port
      return false if dbs.blank?
      dbs.all? do |db|
        run_command "#{base} --db #{db.shellescape} #{exclude} -o #{target.shellescape}"
      end
    end

    # Names of the non-system databases on the dump member.
    # @return [Array<String>]
    def backup_databases host, port
      client = Mongo::Client.new(
        ["#{host}:#{port}"],
        connect_timeout: 5, server_selection_timeout: 5, connect: :direct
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
