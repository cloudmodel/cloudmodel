module CloudModel
  module Services
    # Abstract base class for all services embedded in a {CloudModel::Guest}.
    #
    # Services are Mongoid embedded documents stored inside a guest's `services`
    # array. Each concrete subclass (e.g. {Nginx}, {Mongodb}, {Rake}) represents
    # one running daemon or headless process inside the LXD container.
    #
    # The base class provides:
    # - Common fields (`name`, `public_service`, `has_backups`, `additional_components`)
    # - Registry of all known service types via {.service_types}
    # - Address delegation to the parent guest
    # - Default no-op implementations of backup, restore, and SSL certificate hooks
    class Base
      include Mongoid::Document
      include Mongoid::Timestamps
      include CloudModel::Mixins::BackupTools

      # Written by record_successful_backup — DB-based backup freshness, see
      # BackupTools#last_backup_at.
      field :last_successful_backup_at, type: Time
      include CloudModel::Mixins::Backupable
      include CloudModel::Mixins::HasIssues
      include CloudModel::Mixins::LiveLog

      # @!attribute [rw] name
      #   @return [String, nil] optional human-readable label for this service instance
      field :name, type: String

      # @!attribute [rw] public_service
      #   @return [Boolean] when true, {#external_address} returns the guest's public IP
      field :public_service, type: Mongoid::Boolean, default: false

      # @!attribute [rw] has_backups
      #   @return [Boolean] whether backup scheduling is enabled for this service;
      #     forced to `false` unless {#backupable?} returns `true`
      field :has_backups, type: Mongoid::Boolean, default: false

      # @!attribute [rw] additional_components
      #   @return [Array<String>] extra component symbols to install alongside the
      #     service's own required components (stored as strings, returned as symbols
      #     by {#components_needed})
      field :additional_components, type: Array, default: []

      # @!attribute [rw] config_staged_at
      #   @return [Time, nil] set when the stored configuration was changed while
      #     the guest was already deployed and the change was not applied live —
      #     i.e. the running guest does not reflect the stored config. Cleared by
      #     a successful deploy (and, for nginx, by a successful live config sync
      #     when no deploy-only change is pending).
      field :config_staged_at, type: Time
      # @!attribute [rw] config_staged_deploy_required
      #   @return [Boolean] true when the staged change needs a full redeploy
      #     (systemd units, web image, dependencies, …) — a live config sync is
      #     not enough then
      field :config_staged_deploy_required, type: Mongoid::Boolean, default: false
      # @!attribute [rw] config_staged_changes
      #   @return [Array<String>] the attribute names whose staged changes need
      #     the deploy — shown in the admin UI so a stale/false marker is
      #     recognizable instead of a bare "deploy required"
      field :config_staged_changes, type: Array, default: []

      # The running guest does not reflect the stored config yet?
      def config_staged?
        !config_staged_at.nil?
      end

      embedded_in :guest, class_name: "CloudModel::Guest", inverse_of: :services

      # Reject exposing service types that must never be reachable from public
      # networks (e.g. unauthenticated datastores).
      validate :public_service_must_be_allowed

      # @return [Hash{Symbol => Class}] map of service type keys to their model classes
      def self.service_types
        {
          ssh: CloudModel::Services::Ssh,
          nginx: CloudModel::Services::Nginx,
          phpfpm: CloudModel::Services::Phpfpm,
          mongodb: CloudModel::Services::Mongodb,
          redis: CloudModel::Services::Redis,
          mariadb: CloudModel::Services::Mariadb,
          mysql: CloudModel::Services::Mysql,
          neo4j: CloudModel::Services::Neo4j,
          fuseki: CloudModel::Services::Fuseki,
          solr: CloudModel::Services::Solr,
          tomcat: CloudModel::Services::Tomcat,
          collabora: CloudModel::Services::Collabora,
          jitsi: CloudModel::Services::Jitsi,
          forgejo: CloudModel::Services::Forgejo,
          forgejo_runner: CloudModel::Services::ForgejoRunner,
          fleet: CloudModel::Services::Fleet,
          ollama: CloudModel::Services::Ollama,
          open_webui: CloudModel::Services::OpenWebui,
          mail: CloudModel::Services::Mail,
          rake: CloudModel::Services::Rake,
          backup: CloudModel::Services::Backup,
          monitoring: CloudModel::Services::Monitoring,
        }
      end

      # @return [Symbol, nil] the key from {.service_types} matching this instance's class
      def service_type
        self.class.service_types.each do |type, model_class|
          if self.class == model_class
            return type
          end
        end
        nil
      end

      # Finds a service by its embedded document ID across all guests.
      #
      # @param id [String, BSON::ObjectId] the service `_id`
      # @return [Base] the matching service instance
      def self.find(id)
        CloudModel::Guest.find_by("services._id" => id).services.find(id)
      end

      # @return [CloudModel::Host] the host running this service's guest
      def host
        guest.host
      end

      # @return [String] the guest's private IP address
      def private_address
        guest.private_address
      end

      # @return [String, nil] the guest's external IP when {#public_service} is true
      #   and this service type may be publicly exposed, else `nil`
      def external_address
        if public_service && allow_public_service?
          guest.external_address
        end
      end

      # @return [Boolean] whether this service type is allowed to be exposed to
      #   public networks via {#public_service}. Defaults to `false` (private):
      #   services are reachable only on the private/tinc network unless a
      #   subclass explicitly overrides this to `true` because it is safe to
      #   expose directly (e.g. authenticated, internet-facing services).
      def allow_public_service?
        false
      end

      # @return [Array] issue chain for monitoring: `[host, guest, self]`
      def item_issue_chain
        [host, guest, self]
      end

      # @return [Array<Array>] list of `[port, protocol]` pairs this service uses;
      #   default is `[[port, :tcp]]` — override for multi-port or UDP services
      def used_ports
        [[port, :tcp]]
      end

      # @return [Symbol] service kind used by the worker to choose the deploy strategy
      def kind
        :unknown
      end

      # @return [Array<Symbol>] component symbols required by this service, including
      #   any symbols from {#additional_components}
      def components_needed
        additional_components.map &:to_sym
      end

      # The Ruby lines (or versions) the service needs on its guest; the
      # guest mounts the releases and the shims pick them (Guest#ruby_lines_needed).
      # @return [Array<String>]
      def ruby_lines
        additional_components.map(&:to_s).filter_map { |c| name, version = c.split('@', 2); version if name == 'ruby' }
      end

      # @return [Hash, false] monitoring data hash, or `false` if no health check is available
      def service_status
        false
      end

      # Hook called after deployment to install SSL certificates.
      # Default no-op; override in subclasses that support TLS.
      def update_crt(options = {})
        # No ssl certs used by default, do nothing
      end

      # @return [Boolean] whether this service supports backup scheduling (default: `false`)
      def backupable?
        false
      end

      # Mount point (without leading slash, matching {LxdCustomVolume#mount_point})
      # of the volume holding this service's data, or nil if it has no dedicated
      # data volume. Used to pair a volume backup with the service to quiesce.
      # @return [String, nil]
      def backup_data_mount_point
        nil
      end

      # Run a block while the service is in a backup-consistent state. DB
      # services override this to flush/lock around a filesystem snapshot of
      # their data volume. Default: no-op (just yields).
      def with_backup_consistency
        yield
      end

      # Setter that prevents enabling backups when {#backupable?} is false.
      # @param state [Boolean]
      def has_backups=(state)
        state = false unless backupable?
        self[:has_backups] = state
      end

      # @return [String] filesystem path where backups for this service are stored
      def backup_directory
        "#{CloudModel.config.backup_directory}/#{guest.host_id}/#{guest.id}/services/#{id}"
      end

      # Perform a backup. Raises unless overridden by a backupable subclass.
      def backup
        raise "Service has no backups"
      end

      # Restore from a backup. Raises unless overridden by a backupable subclass.
      # @param timestamp [String] backup label to restore (default: `"latest"`)
      def restore timestamp='latest'
        raise "Service has no restore"
      end

      # Seconds the container gets to shut this service down cleanly before
      # it is killed (the guest takes the longest of its services, see
      # {Guest#stop_timeout}). Stateless services need next to none — a
      # shorter stop is less downtime on every switch-over; services that
      # hold data override this with a generous grace period.
      def stop_timeout
        5
      end

      # Whether the service answers after a (re)start — polled by a batch
      # switch-over before the next guest of the host is restarted. The base
      # has nothing to probe and counts as ready; services with a port or an
      # HTTP endpoint override it. A host application may override it further
      # (e.g. with an application health endpoint).
      def ready?
        true
      end

      # What the DNS has to say for this service beyond the address of the
      # guest (see {CloudModel::DnsRecords}); nothing for most services.
      # @return [Array<Hash>] `:name`, `:type`, `:value`
      def dns_records
        []
      end

      private

      # Short-timeout HTTP GET for monitoring probes of a service endpoint.
      # @return [Net::HTTPResponse]
      def monitoring_http_get url, timeout: 5
        uri = URI(url)
        Net::HTTP.start(uri.host, uri.port,
          open_timeout: timeout, read_timeout: timeout) do |http|
          http.request Net::HTTP::Get.new(uri.request_uri)
        end
      end

      # True if a TCP connect to host:port succeeds within the timeout.
      def monitoring_tcp_open? host, port, timeout: 3
        Socket.tcp(host, port, connect_timeout: timeout) { true }
      rescue Exception
        false
      end

      # Validation: forbid marking a non-exposable service as a public service.
      def public_service_must_be_allowed
        if public_service && !allow_public_service?
          errors.add :public_service, "is not allowed for #{service_type || 'this'} services"
        end
      end
    end
  end
end
