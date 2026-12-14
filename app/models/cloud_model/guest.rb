module CloudModel
  # An LXD container (guest) running on a {Host}.
  #
  # A Guest groups all configuration for a single container: network addresses,
  # embedded {Services::Base} documents, {LxdContainer} rootfs snapshots, and
  # {LxdCustomVolume} persistent storage volumes.
  #
  # Deployment builds an LXD image from a {GuestTemplate}, creates a container
  # on the host, renders all service configuration templates, and starts the
  # container. Redeployment creates a fresh container from the latest template
  # and atomically switches over.
  #
  # Remote commands run inside the container via `lxc exec`, tunnelled through
  # the host SSH connection:
  #
  # @example Run a command inside the guest
  #   success, output = guest.exec('php --version')
  #
  # @example Deploy the guest asynchronously
  #   guest.deploy    # enqueues GuestJobs::DeployJob
  #   guest.deploy!   # runs synchronously
  class Guest
    require 'resolv'
    require 'securerandom'

    include Mongoid::Document
    include Mongoid::Timestamps
    include CloudModel::Mixins::LiveLog
    include CloudModel::Mixins::AcceptSizeStrings
    include CloudModel::Mixins::ENumFields
    include CloudModel::Mixins::HasIssues
    prepend CloudModel::Mixins::SmartToString

    belongs_to :host, class_name: "CloudModel::Host"
    embeds_many :services, class_name: "CloudModel::Services::Base", :cascade_callbacks => true
    embeds_many :lxd_containers, class_name: "CloudModel::LxdContainer", :cascade_callbacks => true
    embeds_many :lxd_custom_volumes, class_name: "CloudModel::LxdCustomVolume", :cascade_callbacks => true
    field :current_lxd_container_id, type: BSON::ObjectId
    # autosave: certificates built on an unsaved guest (#copy_to_host) are
    # saved with it; without it they were dropped silently.
    has_many :guest_certificates, class_name: "CloudModel::GuestCertificate", autosave: true
    field :os_version, type: String, default: "ubuntu-#{CloudModel.config.ubuntu_version}"

    accepts_nested_attributes_for :lxd_custom_volumes, allow_destroy: true
    accepts_nested_attributes_for :services, allow_destroy: true

    field :name, type: String

    field :private_address, type: String
    field :external_address, type: String
    field :external_alt_names, type: Array, default: []
    field :mac_address, type: String

    field :lxd_autostart_priority, type: Integer, default: 50
    field :lxd_autostart_delay, type: Integer, default: 0

    # @!attribute [rw] ruby_lines
    #   @return [Array<String>] the Ruby minor lines the guest carries
    #     (e.g. ["3.4", "4.0"]); empty = the lines its services name
    #     (#ruby_lines_needed). CI and build guests list theirs here.
    field :ruby_lines, type: Array, default: []

    field :root_fs_size, type: Integer, default: 10737418240
    field :memory_size, type: Integer, default: 2147483648
    field :cpu_count, type: Integer, default: 2
    accept_size_strings_for :root_fs_size
    accept_size_strings_for :memory_size

    enum_field :deploy_state, {
      0x00 => :pending,
      0x01 => :running,
      0xe0 => :booting,
      0xe1 => :prepared,
      0xf0 => :finished,
      0xf1 => :failed,
      0xff => :not_started
    }, default: :not_started

    # @!attribute [rw] published_dns_records
    #   @return [Array<Hash>] the records of the services a DNS publisher
    #     has written, see {#publish_dns_records}
    field :published_dns_records, type: Array, default: []

    field :deploy_last_issue, type: String
    field :last_deploy_finished_at, type: Time
    # Set while a new container waits for its switch-over (deploy_state :prepared)
    field :deploy_prepared_at, type: Time
    # Fingerprints of the deploy-relevant configuration at preparation time
    # (see #deploy_config_fingerprints) — the switch-over refuses a prepared
    # container whose configuration changed since.
    field :deploy_prepared_fingerprints, type: Hash
    field :deploy_path, type: String

    enum_field :up_state, {
      0x00 => :started,
      0x01 => :stopped,
      0x40 => :booting,
      0x41 => :start_failed,
      0xff => :not_deployed_yet
    }, default: :not_deployed_yet
    field :last_downtime_reason, type: String
    field :last_downtime_at, type: Time

    validates :name, presence: true, uniqueness: { scope: :host }, format: {with: /\A[a-z0-9\-_]+\z/}
    validates :host, presence: true
    validates :private_address, presence: true
    validates :lxd_autostart_priority, presence: true, numericality: {only_integer: true, greater_than_or_equal_to: 0}
    validates :lxd_autostart_delay, presence: true, numericality: {only_integer: true, greater_than_or_equal_to: 0}

    before_validation :set_dhcp_private_address, :on => :create
    before_validation :set_mac_address, :on => :create
    before_save :stage_nginx_config_on_cpu_change
    after_destroy     :remove_external_address_resolution
    after_destroy     :withdraw_dns_records

    around_save :apply_current_lxd_container_config
    around_save :apply_address_resolution

    def current_lxd_container
      lxd_containers.where(id: current_lxd_container_id).first
    end

    # Rootfs origin of the live container (see {LxdContainer::ROOTFS_IMAGE} /
    # {LxdContainer::ROOTFS_TEMPLATE_VOLUME}); nil without a container or while
    # unknown. `detect: true` asks the host once for containers that predate
    # the field and persists the answer.
    def rootfs_origin detect: false
      container = current_lxd_container
      return nil unless container

      container.detect_rootfs_origin! if detect and not container.rootfs_origin_known?
      container.rootfs_origin
    end

    # Guest still runs on the retired image/tarball layout: web image rollouts
    # are refused until one full guest redeploy has moved it to the template
    # volume layout. Unknown (no container, or not detectable) is not legacy.
    def legacy_layout? detect: false
      rootfs_origin(detect: detect) == CloudModel::LxdContainer::ROOTFS_IMAGE
    end

    # Guest's live container was cloned from a template volume — the layout
    # the web image rollout requires.
    def template_volume_layout? detect: false
      rootfs_origin(detect: detect) == CloudModel::LxdContainer::ROOTFS_TEMPLATE_VOLUME
    end

    def available_private_address_collection
      ([private_address] + host.available_private_address_collection - [nil])
    end

    def available_external_address_collection
      ([external_address] + host.available_external_address_collection - [nil])
    end

    def external_hostname
      @external_hostname ||= external_address.blank? ? '' : CloudModel::Address.from_str(external_address).hostname
    end

    def external_hostname= hostname
      unless @external_hostname == hostname
        @external_hostname = hostname
        @external_hostname_changed = true
      end
    end

    def external_address_resolution
      unless external_address.blank?
        CloudModel::AddressResolution.find_or_initialize_by(ip: external_address)
      end
    end

    def apply_address_resolution
      if result = yield and (@external_hostname_changed or (not external_alt_names.blank? and external_alt_names_changed?)) and resolution = external_address_resolution
        resolution.update_attributes name: @external_hostname, alt_names: external_alt_names
        @external_hostname_changed = false
      end
      result
    end

    def remove_external_address_resolution
      if resolution = external_address_resolution
        resolution.destroy
      end
    end

    # @return [Array<Hash>] what the DNS has to say for the services of
    #   the guest, normalized (see {CloudModel::DnsRecords})
    def dns_records
      CloudModel::DnsRecords.normalize services.flat_map(&:dns_records)
    end

    # Brings the DNS to what the services ask for: hands {#dns_records} to
    # the DNS publishers, together with the records written earlier that no
    # service asks for any more, and remembers what was written. A record
    # another guest has published as well is not taken away.
    # @return [Array<Hash>] the records nobody has written (no publisher
    #   for their zone); they have to be set by hand
    # @raise when a publisher fails; nothing is remembered then, so the
    #   next run tries again
    def publish_dns_records
      wanted = dns_records
      stale = dns_records_only_mine(CloudModel::DnsRecords.normalize(published_dns_records) - wanted)
      return [] if wanted.empty? && stale.empty? && published_dns_records.blank?

      written = CloudModel::DnsRecords.publish set: wanted, remove: stale
      set published_dns_records: written unless new_record?
      wanted - written
    end

    # Takes the published records out of the DNS when the guest goes. A
    # failure does not keep the guest: the records stay and are named.
    def withdraw_dns_records
      stale = dns_records_only_mine CloudModel::DnsRecords.normalize(published_dns_records)
      CloudModel::DnsRecords.publish remove: stale
    rescue StandardError => e
      Rails.logger.error "DNS records of guest #{name} not withdrawn (#{e.message}): #{stale.map { |r| r.values_at('name', 'type').join(' ') }.join(', ')}"
    end

    def external_alt_names_string
      external_alt_names * ','
    end

    def external_alt_names_string=(string)
      self.external_alt_names = string.split(',').map &:strip
    end

    # The explicit Ruby lines as one comma-separated string, for forms.
    def ruby_lines_string
      ruby_lines.to_a * ', '
    end

    def ruby_lines_string=(string)
      self.ruby_lines = string.to_s.split(/[\s,]+/).reject(&:blank?)
    end

    # Service fields {#copy_to_host} leaves at their defaults.
    COPY_RUNTIME_SERVICE_FIELDS = /\A(monitoring_last_check_.*|live_log.*|backup_state(_at)?|backups_enabled_at|last_successful_backup_at|redeploy_web_image_(state_id|step)|config_staged_at)\z/

    def copy_to_host host, options={}
      new_name = options[:name] || name

      new_guest = host.guests.new(
        lxd_autostart_priority: lxd_autostart_priority,
        lxd_autostart_delay: lxd_autostart_delay,
        root_fs_size: root_fs_size,
        memory_size: memory_size,
        cpu_count: cpu_count,
        name: new_name,
        private_address: host.dhcp_private_address,
        external_address: external_address.blank? ? nil : host.dhcp_external_address,
        external_hostname: external_address.blank? ? nil : external_hostname,
        external_alt_names: external_alt_names.blank? ? [] : external_alt_names,
        os_version: os_version
      )

      lxd_custom_volumes.each do |volume|
        new_guest.lxd_custom_volumes.new(
          disk_space: volume.disk_space,
          writeable: volume.writeable,
          mount_point: volume.mount_point,
          has_backups: volume.has_backups
        )
      end

      guest_certificates.each do |guest_certificate|
        new_guest.guest_certificates.new(
          certificate_id: guest_certificate.certificate_id,
          path_to_crt: guest_certificate.path_to_crt,
          path_to_key: guest_certificate.path_to_key
        )
      end

      services.each do |service|
        old_service_document = service.as_document
        new_service_document = {}

        service.class.new.fields.keys.each do |k|
          new_service_document[k.to_s] = old_service_document[k.to_s]
        end

        new_service_document.delete('_id')
        new_service_document.delete('updated_at')
        new_service_document.delete('created_at')
        # What the source's runtime left behind (monitoring, live logs,
        # backup and redeploy states) is not part of the definition.
        new_service_document.delete_if { |k, _| k =~ COPY_RUNTIME_SERVICE_FIELDS }

        new_service = new_guest.services.new new_service_document
        copy_embedded_documents service, new_service
      end

      new_guest
    end


    def uuid
      SecureRandom.uuid
    end

    def random_2_digit_hex
      "%02x" % SecureRandom.random_number(256)
    end

    def to_param
      name
    end

    def item_issue_chain
      [host, self]
    end

    def exec command
      host.exec "#{host.lxc_path} exec #{current_lxd_container.name.shellescape} -- #{command}"
    end

    def exec! command, message
      host.exec! "#{host.lxc_path} exec #{current_lxd_container.name.shellescape} -- #{command}", message
    end

    def host_root_path
      "#{host.virtualizer_dir}/containers/#{current_lxd_container.name}/rootfs/"
    end

    def certificates
      ids = guest_certificates.pluck(:certificate_id)
      services.each do |service|
        ids << service.ssl_cert_id if service.respond_to?(:ssl_cert_id) and service.ssl_cert_id
      end

      CloudModel::Certificate.where(:id.in => ids)
    end

    def has_certificates?
      certificates.count > 0
    end

    def update_crt options={}
      puts "Updating certs on guest #{name}" if options[:debug]

      unless current_lxd_container
        puts "  - Guest #{name} not running"
        return false
      end

      guest_certificates.each do |certificate|
        puts "  - Updating cert #{certificate.name} on guest #{name} not implemented" if options[:debug]
        # TODO: Upload crt of guest certificates
      end

      services.each do |service|
        service.update_crt options
      end
    end

    def has_service_type?(service_type)
      service_type = service_type.to_s unless service_type.is_a? String
      services.select{|s| s._type == service_type}.count > 0
    end

    # The Ruby lines the guest gets mounted (CloudModel::RubyRelease): the
    # explicit list, else what the services name; the first is the default
    # line of `/usr/local/ruby/current` and `/etc/ruby-version`.
    # @return [Array<String>]
    def ruby_lines_needed
      explicit = ruby_lines.to_a.map { |l| CloudModel::RubyRelease.line_of l }.reject(&:blank?).uniq
      return explicit if explicit.any?
      services.flat_map(&:ruby_lines).map { |l| CloudModel::RubyRelease.line_of l }.reject(&:blank?).uniq
    end

    def ruby_default_line
      ruby_lines_needed.first
    end

    def components_needed
      components = []
      services.each do |service|
        components += service.components_needed
      end

      components.uniq.sort!{|a,b| a<=>b}

      needed_components=[]
      components.each do |component|
        c = CloudModel::Components::BaseComponent.from_sym component
        needed_components += c.requirements
        needed_components << c.name
      end

      needed_components.uniq
    end

    def template_type
      CloudModel::GuestTemplateType.find_or_create_by components: components_needed, os_version: os_version
    end

    def template
      template_type.last_useable(host)
    end

    def worker
      CloudModel::Workers::GuestWorker.new self
    end

    def self.deploy_state_id_for deploy_state
      enum_fields[:deploy_state][:values].invert[deploy_state]
    end

    def self.deployable_deploy_states
      [:finished, :failed, :not_started]
    end

    def self.deployable_deploy_state_ids
      deployable_deploy_states.map{|s| deploy_state_id_for s}
    end

    def deployable?
      self.class.deployable_deploy_states.include? deploy_state
    end

    def self.deployable
      scoped.where :deploy_state_id.in => deployable_deploy_state_ids
    end

    def deploy(options = {})
      unless deployable? or options[:force]
        return false
      end

      update_attribute :deploy_state, :pending
      reset_live_log

      begin
        CloudModel::GuestJobs::DeployJob.perform_later id.to_s
      rescue Exception => e
        update_attributes deploy_state: :failed, deploy_last_issue: 'Unable to enqueue job! Try again later.'
        CloudModel.log_exception e
        return false
      end
    end

    def deploy!(options={})
      unless deployable? or options[:force]
        return false
      end

      self.deploy_state = :pending

      with_live_log verbose: options[:verbose] do
        worker.deploy options
      end
    end

    def redeploy(options = {})
      unless deployable? or options[:force]
        return false
      end

      update_attribute :deploy_state, :pending
      reset_live_log

      begin
        CloudModel::GuestJobs::RedeployJob.perform_later id.to_s
      rescue Exception => e
        update_attributes deploy_state: :failed, deploy_last_issue: 'Unable to enqueue job! Try again later.'
        CloudModel.log_exception e
        return false
      end
    end

    def redeploy!(options={})
      unless deployable? or options[:force]
        return false
      end

      with_live_log verbose: options[:verbose] do
        worker.redeploy options
      end
    end

    def self.redeploy(ids, options = {})
      criteria = self.where(:id.in => ids.map(&:to_s))
      valid_ids = criteria.pluck(:_id).map(&:to_s)

      return false if valid_ids.empty? and not options[:force]

      criteria.update_all deploy_state_id: deploy_state_id_for(:pending),
        live_log: '', live_log_step: nil, live_log_step_counter: nil, live_log_step_total: nil

      begin
        CloudModel::GuestJobs::RedeployManyJob.perform_later valid_ids.map &:to_s
      rescue Exception => e
        criteria.update_all deploy_state_id: deploy_state_id_for(:failed), deploy_last_issue: 'Unable to enqueue job! Try again later.'
        CloudModel.log_exception e
        return false
      end
    end

    # Inline counterpart of {.redeploy} (no job): marks the guests pending and
    # runs {.redeploy_batch!} right here — for console runs.
    def self.redeploy!(ids, options = {})
      valid_ids = mark_pending! ids
      return false if valid_ids.empty? and not options[:force]
      redeploy_batch! valid_ids, options
    end

    # Redeploys the pending guests among `ids`: full deploy including the
    # switch-over, one guest after another per host (hosts in parallel), the
    # host firewall restarted once per host at the end. A guest that fails
    # keeps its previous container running and does not stop the batch.
    # @return [Hash] `{ deployed: [names], failed: { name => message } }`
    def self.redeploy_batch!(ids, options = {})
      run_batch(pending_guests(ids), 'Redeploy', firewall: true) do |guest|
        guest.with_live_log verbose: true do
          CloudModel::Workers::GuestWorker.new(guest).redeploy options.merge(skip_firewall: true)
        end
      end
    end

    # Phase one of a two-phase rollout: builds every guest's new container
    # (all deploy steps but the switch-over) while the old ones keep
    # serving. Guests end up :prepared; {.launch_prepared!} switches them
    # later, e.g. off-hours. No firewall restart — the switch does it.
    # @return [Hash] `{ deployed: [names], failed: { name => message } }`
    def self.prepare_batch!(ids, options = {})
      valid_ids = mark_pending! ids
      return { deployed: [], failed: {} } if valid_ids.empty?
      run_batch(pending_guests(valid_ids), 'Prepare', firewall: false) do |guest|
        guest.with_live_log verbose: true do
          CloudModel::Workers::GuestWorker.new(guest).redeploy options.merge(launch: false, skip_firewall: true)
        end
      end
    end

    # Phase two: switches the prepared guests over to their new containers —
    # per host strictly one after another, each waited for until its
    # services answer again (or `ready_timeout` passes, which counts as a
    # failure but does not stop the batch), ordered by {#switch_group} so
    # the nodes of one group change close together; hosts in parallel; the
    # firewall restarted once per host at the end. A guest whose
    # configuration changed since it was prepared is skipped: its new
    # container would not reflect it (prepare it again).
    # @param ids [Array, nil] guests to switch; nil = every prepared guest
    # @return [Hash] `{ deployed: [names], failed: { name => message } }`
    def self.launch_prepared!(ids = nil, options = {})
      guests = (ids ? where(:id.in => ids.map(&:to_s)) : all).to_a.select { |g| g.deploy_state == :prepared }
      ready_timeout = options.fetch(:ready_timeout, 120)

      run_batch(guests, 'Switch', firewall: true, order: ->(g) { [g.switch_group, g.name] }) do |guest|
        if (reason = guest.prepared_stale_reason)
          raise "skipped: #{reason}"
        end
        guest.with_live_log verbose: true, restart: false do   # keep the prepare log
          CloudModel::Workers::GuestWorker.new(guest).launch_prepared! options
          puts "Waiting for #{guest.name} to answer (up to #{ready_timeout}s)…"
          unless guest.wait_until_ready timeout: ready_timeout
            raise "switched, but not answering after #{ready_timeout}s — check the guest before going on"
          end
          puts "#{guest.name} is up"
        end
      end
    end

    # Guests whose switch-over should happen close together (the nodes one
    # hostname is served by, say). A host application overrides this; by
    # default every guest is its own group.
    def switch_group
      name
    end

    # Fields that change without the configuration changing: states, logs,
    # monitoring results, backup bookkeeping, timestamps — and the embedded
    # containers, which the preparation itself adds to.
    VOLATILE_FIELD = /\A(monitoring_|live_log|backup_|backups_enabled_at|last_|config_staged|redeploy_web_image_|deploy_state_id|deploy_last_issue|deploy_path|deploy_prepared|up_state_id|current_lxd_container_id|lxd_containers|updated_at|created_at)/

    # What a deploy renders from, condensed: one digest each for the guest
    # itself, its services, volumes and certificates. Volatile fields are
    # left out (VOLATILE_FIELD), so monitoring and state changes don't count
    # as configuration changes while a change to any setting does.
    # @return [Hash{String=>String}]
    def deploy_config_fingerprints
      digest = ->(docs, except = []) { Digest::SHA256.hexdigest(JSON.generate(docs.map { |d| d.attributes.reject { |k, _| k =~ VOLATILE_FIELD || except.include?(k) }.sort.to_h })) }
      {
        # the embedded documents are digested on their own below
        'guest' => digest.call([self], %w(services lxd_custom_volumes guest_certificates)),
        'services' => digest.call(services.to_a.sort_by { |x| x.id.to_s }),
        'volumes' => digest.call(lxd_custom_volumes.to_a.sort_by { |x| x.id.to_s }),
        'certificates' => digest.call(guest_certificates.to_a.sort_by { |x| x.id.to_s })
      }
    end

    # Why a prepared container must not be switched to any more: the
    # configuration it was rendered from has changed since (compared by
    # #deploy_config_fingerprints; a preparation that recorded none cannot
    # be checked and passes).
    # @return [String, nil]
    def prepared_stale_reason
      return nil if deploy_prepared_fingerprints.blank?
      changed = deploy_config_fingerprints.select { |part, sha| deploy_prepared_fingerprints[part] != sha }.keys
      return nil if changed.empty?
      "configuration changed after preparation (#{changed.join(', ')}) — prepare again"
    end

    def self.mark_pending!(ids)
      criteria = where(:id.in => ids.map(&:to_s))
      valid_ids = criteria.pluck(:_id).map(&:to_s)
      criteria.update_all deploy_state_id: deploy_state_id_for(:pending),
        live_log: '', live_log_step: nil, live_log_step_counter: nil, live_log_step_total: nil unless valid_ids.empty?
      valid_ids
    end

    def self.pending_guests(ids)
      where(:id.in => ids.map(&:to_s)).to_a.select { |g| g.deploy_state == :pending }
    end

    # Runs `block` for each guest, one after another per host, the hosts in
    # parallel threads (each host its own SSH connection, so the per-host
    # pace — and the load — stays sequential while hosts don't wait for
    # each other). Failures are collected, not raised; with `firewall:` the
    # host's firewall is restarted once after its guests, whatever happened.
    def self.run_batch(guests, label, firewall:, order: ->(g) { g.name })
      result = { deployed: [], failed: {} }
      mutex = Mutex.new

      threads = guests.group_by(&:host_id).map do |_host_id, host_guests|
        Thread.new do
          host = host_guests.first.host
          puts "** #{label} on host #{host.name}: #{host_guests.size} guest(s)"
          begin
            host_guests.sort_by(&order).each do |guest|
              puts "=> #{label} '#{guest.name}'"
              begin
                yield guest
                mutex.synchronize { result[:deployed] << guest.name }
              rescue Exception => e
                CloudModel.log_exception e unless e.message.start_with? 'skipped:'
                mutex.synchronize { result[:failed][guest.name] = e.message }
                puts "!! #{label} of '#{guest.name}' failed: #{e.message.lines.first.to_s.strip}"
              end
            end
          ensure
            if firewall
              puts "** Restart firewall on #{host.name} (once for the batch)"
              begin
                host.restart_firewall
              rescue Exception => e
                CloudModel.log_exception e
                mutex.synchronize { result[:failed]["#{host.name} firewall"] = e.message }
              end
            end
          end
        end
      end
      threads.each(&:join)

      puts "** #{label} batch done: #{result[:deployed].size} done, #{result[:failed].size} failed"
      result
    end

    # Seconds to wait for the guest's agent socket before falling back to
    # the host; a reachable guest answers within milliseconds.
    CHECK_MK_CONNECT_TIMEOUT = 5

    # Reads the monitoring agent's output over its socket on the guest's
    # private address. One connection only: the socket is activated per
    # connection, so a separate reachability probe would run the whole agent
    # a second time just to be hung up on.
    # @return [Array(Boolean, String)] success and the agent output or error
    def check_mk_agent
      result = +''
      Socket.tcp(private_address, 6556, connect_timeout: CHECK_MK_CONNECT_TIMEOUT) do |s|
        while line = s.gets
          result << line
        end
      end
      [true, result]
    rescue Errno::ECONNREFUSED
      check_mk_agent_via_host
    rescue Errno::ETIMEDOUT, Errno::EHOSTUNREACH, Errno::ENETUNREACH, IO::TimeoutError
      check_mk_agent_via_host
    end

    # Fallback when the guest's private address is not routable from the admin
    # app (e.g. a dev machine outside the VPN): let the host run the agent
    # inside the container over the existing SSH connection.
    def check_mk_agent_via_host
      container = current_lxd_container
      return [false, "Connection refused"] if container.blank?
      success, result = host.exec "#{host.lxc_bin} exec #{container.name.shellescape} -- /usr/bin/check_mk_agent"
      if success
        [true, result]
      else
        [false, "Connection refused (direct and via host)"]
      end
    end

    def system_info
      if current_lxd_container.blank?
        return {'error' => 'No current lxd container for guest'}
      end

      success, result = check_mk_agent
      if success
        #puts result

        # success, df_result = exec('df -k -T')
        # if success
        #   result.gsub! "<<<df>>>", "<<<df_check_mk>>>"
        #   df_result = df_result.lines
        #   df_result.shift
        #   result += "<<<df>>>\n" + (df_result * "")
        # end

        result.gsub! "<<<df>>>", "<<<df_check_mk>>>"
        result.gsub! "<<<df_k>>>", "<<<df>>>"

        CloudModel::CheckMkParser.parse result
      else
        {"error" => result}
      end
    end

    def mem_usage
      if check_result = monitoring_last_check_result and sys_info = check_result['system'] and mem_info = sys_info['mem']
        total = mem_info['mem_total'].to_i
        if total > 0
          available = mem_info['mem_available'].to_i
          100.0 * (total - available) / total
        end
      end
    end

    def swap_usage
      if check_result = monitoring_last_check_result and sys_info = check_result['system'] and mem_info = sys_info['mem']
        total = mem_info['swap_total'].to_i
        available = mem_info['swap_free'].to_i
        if total > 0
          100.0 * (total - available) / total
        end
      end
    end

    def cpu_usage
      if check_result = monitoring_last_check_result and sys_info = check_result['system'] and cpu_info = sys_info['cgroup_cpu']
        cpu_info['last_5_minutes_percentage']
      end
    end

    def apply_memory_size container=nil
      if container ||= current_lxd_container
        container.set_config 'limits.memory', memory_size
      else
        nil
      end
    end

    # nginx sizes its worker processes by cpu_count; on a deployed guest a
    # changed count is a config change the nginx service has not applied yet.
    def stage_nginx_config_on_cpu_change
      return unless cpu_count_changed? and persisted? and current_lxd_container_id.present?
      services.each do |service|
        service.config_staged_at = Time.now if service.is_a?(CloudModel::Services::Nginx)
      end
    end

    def apply_cpu_count container=nil
      if container ||= current_lxd_container
        container.set_config 'limits.cpu', cpu_count
      else
        nil
      end
    end

    def apply_lxd_autostart container=nil
      if container ||= current_lxd_container
        container.set_config 'boot.autostart.priority', lxd_autostart_priority
        container.set_config 'boot.autostart.delay', lxd_autostart_delay
      else
        nil
      end
    end

    def configure_lxd_container container
      apply_memory_size container
      apply_cpu_count container
      apply_lxd_autostart container
      true
    end

    def configure_current_lxd_container
      if current_lxd_container
        configure_lxd_container current_lxd_container
      else
        true # Always be true to not interfere with callbacks
      end
    end

    def apply_current_lxd_container_config
      memory_changed = memory_size_changed?
      cpu_changed    = cpu_count_changed?
      autostart_prio_changed    = lxd_autostart_priority_changed?
      autostart_delay_changed    = lxd_autostart_delay_changed?

      res = yield

      if res and current_lxd_container
        if memory_changed
          current_lxd_container.set_config 'limits.memory', memory_size
        end
        if cpu_changed
          current_lxd_container.set_config 'limits.cpu', cpu_count
        end
        if autostart_prio_changed
          current_lxd_container.set_config 'boot.autostart.priority', lxd_autostart_priority
        end
        if autostart_delay_changed
          current_lxd_container.set_config 'boot.autostart.delay', lxd_autostart_delay
        end
      end
      res
    end

    def live_lxc_info
      current_lxd_container.try :live_lxc_info
    end

    def lxc_info
      current_lxd_container.try :lxc_info
    end

    def start(lxd_container = nil)
      unless lxd_container.blank?
        lxd_container_id = if lxd_container.is_a? CloudModel::LxdContainer
          lxd_container.id
        else
          lxd_container
        end
        self.update_attributes current_lxd_container_id: lxd_container_id
      end

      begin
        return current_lxd_container.start
      rescue Exception => e
        return [false, e.to_s]
      end
    end

    # Stops the guest before anything is removed. The containers are embedded
    # with cascade_callbacks, so Mongoid runs their destroy callbacks ahead of
    # any before_destroy of the guest: a stop there came too late, a running
    # container refused its removal and stayed on the host while the guest
    # left the database.
    def destroy options = nil
      unless stop
        errors.add :base, "Could not stop the guest's containers"
        return false
      end
      super
    end

    def stop options={}
      begin
        lxd_containers.each do |c|
          c.stop options if c.running?
        end
      rescue
        return false
      end
      true
    end

    # Seconds a stop lets the container shut down before it is killed: the
    # longest grace period any of the guest's services asks for (data
    # services 60s, stateless ones 5s), 10s without services.
    def stop_timeout
      [services.map(&:stop_timeout).max || 10, 1].max
    end

    # All services answer again (see Services::Base#ready?).
    def ready?
      services.all?(&:ready?)
    end

    # Polls {#ready?} until it holds or the timeout passes.
    # @return [Boolean] ready within the timeout
    def wait_until_ready timeout: 120, interval: 3
      deadline = Time.now + timeout
      loop do
        return true if ready?
        return false if Time.now > deadline
        sleep interval
      end
    end

    def fix_lxd_custom_volumes
      fixed_volumes = []
      print "Finding not existing volumes on guest... "
      lxd_custom_volumes.each do |volume|
        unless volume.volume_exists?
          fixed_volumes << volume
        end
      end
      puts '[Done]'

      unless fixed_volumes.blank?
        print "Stopping guest #{name}... "
        stop
        puts '[Done]'

        print "Mounting container root... "
        host.exec "zfs mount guests/containers/#{current_lxd_container.name}"
        puts '[Done]'

        fixed_volumes.each do |volume|
          print "Creating Volume #{volume}... "
          volume.create_volume!
          puts '[Done]'

          print "Mounting volume... "
          host.exec "zfs mount guests/custom/#{volume.name}"
          puts '[Done]'

          guest_dir = "#{host_root_path}#{volume.mount_point.gsub(/\/$/, '')}"

          print "Copying data from guest root to Volume... "
          cmd = "cp -ra #{guest_dir}/. #{volume.host_path.gsub(/\/$/, '')}"
          #puts cmd
          host.exec cmd
          puts '[Done]'

          print "Moving data on guest root to backup folder... "
          host.exec "mv #{guest_dir} #{guest_dir}.backup"
          puts '[Done]'

          print "Creating mountpoint on guest root... "
          host.exec "mkdir #{guest_dir}"
          # mountpoint inside a container that has run: on-disk ids are mapped
          host.exec "chown #{current_lxd_container.host_uid(0)}:#{current_lxd_container.host_uid(0)} #{guest_dir}"
          puts '[Done]'

          print "Unmounting volume... "
            host.exec "zfs unmount guests/custom/#{volume.name}"
          puts '[Done]'

          print "Attaching Volume to Guest... "
          current_lxd_container.lxc "storage volume attach default #{volume.name} #{current_lxd_container.name} #{volume.mount_point}"
          puts '[Done]'
        end

        print "Unmounting container root... "
        host.exec "zfs unmount guests/containers/#{current_lxd_container.name}"
        puts '[Done]'

        print "Starting guest #{name}... "
        success, result = start
        if
          puts '[Done]'
        else
          puts '[Failed]'
          puts result
        end
      end
    end

    # Back up every guest (or a passed subset), isolating failures so one
    # broken guest doesn't stop the rest. Each failure is logged and, when
    # ExceptionNotification is available (in the host application), reported via
    # ExceptionNotifier so backup breakage stops being silent. Run from the
    # daily backup timer.
    # @param guests [Enumerable<CloudModel::Guest>] subjects (default: all)
    def self.backup_all guests = all
      CloudModel.parallel_each(guests.to_a) do |guest|
        CloudModel.with_backup_label guest.name do
          begin
            guest.backup
          rescue => e
            CloudModel.backup_log "guest backup FAILED: #{e.message}"
            if defined?(ExceptionNotifier)
              ExceptionNotifier.notify_exception e, data: {guest: guest.name, guest_id: guest.id.to_s}
            end
          ensure
            CloudModel.current_backup_run&.subject_finished!
          end
        end
      end
    end

    # Back up all of this guest's services and volumes that have backups
    # enabled. Raises {CloudModel::BackupError} naming every item that failed,
    # so the failure surfaces instead of being swallowed.
    # @return [true] when all backups succeeded
    def backup
      failed = []

      lxd_custom_volumes.where(has_backups: true).each do |volume|
        started = Time.now
        ok = volume.backup_with_state
        CloudModel.backup_log "volume #{volume.mount_point}: #{ok ? "done (#{(Time.now - started).round}s)" : 'FAILED'}"
        failed << "volume #{volume.mount_point}" unless ok
      end

      services.where(has_backups: true).each do |service|
        started = Time.now
        ok = service.backup_with_state
        CloudModel.backup_log "#{service._type.demodulize.underscore}: #{ok ? "done (#{(Time.now - started).round}s)" : 'FAILED'}"
        failed << "service #{service._type}" unless ok
      end

      if failed.any?
        raise CloudModel::BackupError, "Backup failed for #{name}: #{failed * ', '}"
      end

      true
    end

    def generate_mac_address
      def format_mac_address_postfix(i)
        "00:16:3e:#{host.mac_address_prefix}:#{i.to_s(16).rjust(2,'0').upcase}"
      end

      i=1
      while(i<2**8 and host.guests.where(mac_address: format_mac_address_postfix(i), :_id.ne => id).count > 0)
        i += 1
      end

      self.mac_address = format_mac_address_postfix(i)
    end

    private

    # @return [Array<Hash>] the given records without those another guest
    #   has published as well
    def dns_records_only_mine records
      records.reject do |record|
        CloudModel::Guest.where(:_id.ne => id, published_dns_records: { '$elemMatch' => record }).exists?
      end
    end
    # Embedded documents of a service (an Nginx service's basic auth logins,
    # …) — the field copy in {#copy_to_host} does not reach them.
    def copy_embedded_documents source, target
      copy = ->(doc) { doc.class.new(doc.attributes.except('_id')) }
      source.class.embedded_relations.each do |relation, association|
        value = source.send(relation)
        next if value.blank?
        if association.is_a?(Mongoid::Association::Embedded::EmbedsMany)
          target.send("#{relation}=", value.map(&copy))
        else
          target.send("#{relation}=", copy.call(value))
        end
      end
    end

    def set_dhcp_private_address
      self.private_address = host.dhcp_private_address if private_address.blank?
    end

    def set_mac_address
      generate_mac_address if mac_address.blank?
    end
  end
end
