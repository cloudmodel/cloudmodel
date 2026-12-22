module CloudModel
  module Services
    # Nginx web server / reverse proxy service embedded in a {Guest}.
    #
    # Nginx is the primary public-facing service. It supports:
    # - Static file serving and reverse proxying
    # - TLS termination (manual certificate or Certbot)
    # - Phusion Passenger (for Rails/Ruby apps)
    # - Capistrano deployments
    # - {WebImage} deployment (Rails apps packaged as GridFS tarballs)
    # - {WebLocation}s that mount {WebApp} subclasses at URL path prefixes
    # - Content Security Policy generation
    #
    # The `redeploy_web_image_state` tracks rolling out a new {WebImage} build
    # independently of the guest's `deploy_state`.
    class Nginx < Base
      include CloudModel::Mixins::ENumFields

      field :port, type: Integer, default: 80
      # Upper bound of a request body in megabytes (`client_max_body_size` in
      # the server context, both listeners). 0 switches the check off.
      field :client_max_body_size, type: Integer, default: 600
      validates :client_max_body_size, numericality: {only_integer: true, greater_than_or_equal_to: 0}

      embeds_many :location_overwrites, class_name: CloudModel::Services::Nginx::LocationOverwrite, inverse_of: :service
      accepts_nested_attributes_for :location_overwrites, allow_destroy: true

      # SSL/TLS settings
      field :ssl_supported, type: Mongoid::Boolean#, default: false
      field :ssl_only, type: Mongoid::Boolean, default: false
      field :ssl_enforce, type: Mongoid::Boolean, default: false
      field :ssl_port, type: Integer, default: 443
      field :ssl_certbot, type: Mongoid::Boolean, default: false
      # OCSP stapling in the vhost. Disable for certificates whose OCSP
      # responder is not reachable from this network (e.g. customer-internal
      # CAs) — the futile fetches during TLS handshakes can drop connections
      # at strict CDNs/clients.
      field :ssl_stapling, type: Mongoid::Boolean, default: true
      # HTTP/2 on the TLS listener. Per service so a fleet can drop back to
      # HTTP/1.1 (`rake cloudmodel:guest:set_nginx_http2 HTTP2=off`) while an
      # nginx HTTP/2 vulnerability has no distribution fix yet, and come back
      # once it has — both without a redeploy, through the live config sync.
      field :http2, type: Mongoid::Boolean, default: true
      # Path prefixes (e.g. "/schema/") the plain-http listener serves itself
      # from the document root although ssl_enforce redirects everything else
      # to https: for clients that fetch over http and do not follow a switch
      # to https (XML validators loading schemas).
      field :ssl_enforce_exceptions, type: Array, default: []
      # Further names of the guest that are no longer the site's: a request
      # for one over TLS is sent on to the name of the guest (301, path and
      # query kept). For a site that moved to a new name while the old one
      # still has to lead somewhere; the certificate has to hold both.
      # Names not listed here keep being served as the site itself.
      field :redirected_hostnames, type: Array, default: []
      before_validation :normalize_redirected_hostnames
      validate :redirected_hostnames_are_further_names
      before_validation :normalize_ssl_enforce_exceptions
      validate :ssl_enforce_exceptions_are_paths
      # Content types nginx's mime.types lacks, extension => type (e.g.
      # "xsd" => "application/xml"). Rendered as an additional `types` block
      # at http level, which adds to mime.types (one inside `server` would
      # replace them).
      field :additional_mime_types, type: Hash, default: {}
      validate :additional_mime_types_are_valid
      belongs_to :ssl_cert, class_name: CloudModel::Certificate, inverse_of: :services, optional: true
      # With Let's Encrypt the cert is certbot's business: no preselected
      # certificate — the deploy bootstraps a self-signed one so nginx comes
      # up at all (no ssl listener without cert files, no running nginx no
      # ACME challenge) and certbot replaces it on first start.
      before_validation :clear_ssl_cert_for_certbot
      validates :ssl_cert, presence: true, if: -> { ssl_supported? && !ssl_certbot? }

      # Content Security Policies
      field :unsafe_inline_script_allowed, type: Mongoid::Boolean, default: false
      field :unsafe_eval_script_allowed, type: Mongoid::Boolean, default: false
      field :google_analytics_supported, type: Mongoid::Boolean, default: false
      field :hubspot_forms_supported, type: Mongoid::Boolean, default: false
      field :pingdom_supported, type: Mongoid::Boolean, default: false

      # Visitor statistics from the access log ({CloudModel::AccessStatistic}),
      # collected by the monitoring. Off by default: what a site's operator
      # may count is his decision, and reading the log costs a transfer.
      field :access_statistics, type: Mongoid::Boolean, default: false
      # The site's own host names (their referers are no source); empty means
      # the guest's external host name and its alternative names
      field :access_statistics_hosts, type: Array, default: []
      # Addresses left out of the statistics (the operator's own)
      field :access_statistics_ignored_addresses, type: Array, default: []
      # Paths (with everything below them) and query parameters nobody with a
      # use for the site asks for, e.g. the login of software it does not run.
      # Their clients are counted apart, see {CloudModel::AccessLog::Analysis}.
      field :access_trap_paths, type: Array, default: []
      field :access_trap_params, type: Array, default: []
      field :access_statistics_collected_at, type: Time
      # The lists come from forms as comma or space separated text
      %i(access_statistics_hosts access_statistics_ignored_addresses access_trap_paths access_trap_params).each do |name|
        define_method "#{name}=" do |value|
          value = value.split(/[\s,]+/) if value.is_a? String
          super Array(value).map { |item| item.to_s.strip }.reject(&:empty?).uniq
        end
      end

      # Support reverse proxy
      field :reverse_proxy_supported, type: Mongoid::Boolean, default: false
      field :reverse_proxy_for, type: String, default: nil

      # HTTP basic auth in front of the whole site (both listeners), e.g. to
      # keep a staging site out of public view. The logins are
      # basic_auth_users, written to BASIC_AUTH_USER_FILE. With
      # basic_auth_private_network_bypass, requests from the private network
      # (CloudModel.config.tinc_network: CI runners, monitoring, other guests,
      # VPN clients) pass without a login. The ACME challenge path always stays
      # open, so certbot can renew.
      field :basic_auth_supported, type: Mongoid::Boolean, default: false
      field :basic_auth_realm, type: String, default: 'Restricted'
      field :basic_auth_private_network_bypass, type: Mongoid::Boolean, default: true
      embeds_many :basic_auth_users, class_name: CloudModel::Services::Nginx::BasicAuthUser, inverse_of: :service
      accepts_nested_attributes_for :basic_auth_users, allow_destroy: true, reject_if: ->(attrs) { attrs['id'].blank? && attrs['name'].blank? && attrs['password'].blank? }
      # The realm lands in a quoted nginx string that also expands variables.
      validates :basic_auth_realm, presence: true, format: { with: /\A[^"\\$\r\n{};]+\z/ }, if: :basic_auth_supported?
      # nginx reads the evaluated value `off` as "no auth": a realm of that
      # name would switch the protection off while the form shows it on.
      validates :basic_auth_realm, exclusion: { in: %w(off) }, if: :basic_auth_supported?
      validate :basic_auth_users_present, if: :basic_auth_supported?

      BASIC_AUTH_USER_FILE = '/etc/nginx/.htpasswd'.freeze

      # Attribute changes fully covered by the rendered config files —
      # NginxWorker#sync_config can push them to the running guest without a
      # redeploy. Everything else (ports/firewall, SSL certs, systemd units,
      # web image, dependencies, web locations, …) only takes effect on the
      # next deploy. Changes to embedded location_overwrites and
      # basic_auth_users are live-syncable too (the htpasswd file is part of
      # the sync); embedded web_locations are not (their app confs render at
      # deploy).
      # passenger_env and passenger_env_vars also render into /etc/default/rails,
      # which the sync writes as well; the nginx reload restarts the Passenger
      # app with the new environment, the job workers read the file on their
      # next restart (every web image deploy restarts them).
      LIVE_SYNCABLE_ATTRIBUTES = %w(
        ssl_only ssl_enforce ssl_stapling http2 client_max_body_size
        unsafe_inline_script_allowed unsafe_eval_script_allowed
        google_analytics_supported hubspot_forms_supported pingdom_supported
        reverse_proxy_for passenger_env passenger_env_vars passenger_max_pool_size passenger_min_instances rails_cable_supported
        passenger_root_query_params
        basic_auth_supported basic_auth_realm basic_auth_private_network_bypass
        static_spa_fallback static_error_page_prefixes
        ssl_enforce_exceptions additional_mime_types redirected_hostnames
      ).freeze

      # Passenger support
      field :passenger_supported, type: Mongoid::Boolean, default: false
      field :passenger_env, type: String, default: 'production'
      field :passenger_ruby_version, type: String, default: CloudModel.config.ruby_version
      # Upper bound of concurrent Passenger app processes (http-context
      # directive; Passenger's own default is 6). Sized against guest RAM —
      # roughly 400MB per app process.
      field :passenger_max_pool_size, type: Integer, default: 6
      validates :passenger_max_pool_size, numericality: {only_integer: true, greater_than: 0}
      # App processes Passenger keeps running per location even when idle
      # (location directive; Passenger's own default is 1): spares the first
      # visitors the cold start. Never more than the pool holds.
      field :passenger_min_instances, type: Integer, default: 3
      validates :passenger_min_instances, numericality: {only_integer: true, greater_than: 0}
      validate :passenger_min_instances_within_pool
      validate :passenger_env_vars_without_nginx_variables
      # Extra environment variables exposed to the Passenger app, rendered as
      # `passenger_env_var KEY VALUE;`. Keys must look like environment variable
      # names; anything else is skipped at render time. Useful to let a single
      # app image advertise a per-deployment hostname or similar.
      field :passenger_env_vars, type: Hash, default: {}
      # Query parameters that hand "/" to the Passenger app instead of the
      # static public/index.html (e.g. "author" for /?author=1). Passenger
      # serves "/" from its page cache whatever the query string; with a
      # listed parameter the root page is mapped to a directory that does not
      # exist, so the app gets the request, still as "/". Empty: "/" is
      # always static, as before.
      field :passenger_root_query_params, type: Array, default: []
      before_validation :normalize_passenger_root_query_params
      validate :passenger_root_query_params_are_names
      field :delayed_jobs_supported, type: Mongoid::Boolean, default: false
      field :delayed_jobs_queues, type: Array, default: ['default']
      # Serve /cable (Rails ActionCable WebSocket) in a dedicated Passenger app
      # group with unlimited request concurrency, so open sockets don't pin
      # regular app processes.
      field :rails_cable_supported, type: Mongoid::Boolean, default: false

      # Deploy via capistrano
      field :capistrano_supported, type: Mongoid::Boolean, default: false
      has_and_belongs_to_many :capistrano_ssh_groups, class_name: CloudModel::SshGroup, inverse_of: :services
      # Unknown paths of a static (Capistrano, no Passenger) site: with the
      # fallback (default, single-page apps) they get /index.html with 200;
      # without it a real 404 with the site's own /404.html. A path prefix in
      # static_error_page_prefixes (e.g. "de" for a German section) gets its
      # own <prefix>/404.html.
      field :static_spa_fallback, type: Mongoid::Boolean, default: true
      field :static_error_page_prefixes, type: Array, default: []
      before_validation :normalize_static_error_page_prefixes
      validate :static_error_page_prefixes_are_paths

      # WebLocation support
      embeds_many :web_locations, class_name: CloudModel::WebLocation, inverse_of: :service
      accepts_nested_attributes_for :web_locations, allow_destroy: true

      # WebImage support
      belongs_to :deploy_web_image, class_name: CloudModel::WebImage, inverse_of: :services, optional: true
      enum_field :redeploy_web_image_state, {
        0x00 => :pending,
        0x01 => :running,
        0xf0 => :finished,
        0xf1 => :failed,
        # Rollout refused: the guest still runs the retired image layout, where
        # releases are directories inside the container rather than attached
        # ZFS clones. One full guest redeploy moves it over; until then the
        # web image is not touched on this guest (see NginxWorker).
        0xf2 => :guest_redeploy_required,
        0xff => :not_started
      }, default: :not_started
      field :redeploy_web_image_last_issue, type: String

      # Current step of a running web image rollout on this service
      # (unroll/transfer/permissions/activate/restart/done) — drives the
      # per-instance progress bar on the WebImage page.
      field :redeploy_web_image_step, type: String

      # MongoDB config for web image
      field :deploy_mongodb_host, type: String
      field :deploy_mongodb_port, type: Integer, default: 27017
      field :deploy_mongodb_database, type: String
      field :deploy_mongodb_write_concern, type: String, default: 'majority'
      field :deploy_mongodb_read_preference, type: String, default: 'primary'
      validates :deploy_mongodb_read_preference, inclusion: {in: :allowed_deploy_mongodb_read_preferences}
      belongs_to :deploy_mongodb_replication_set, class_name: '::CloudModel::MongodbReplicationSet', optional: true

      # Redis config for web image
      field :deploy_redis_host, type: String
      field :deploy_redis_port, type: Integer, default: 6379
      belongs_to :deploy_redis_sentinel_set, class_name: '::CloudModel::RedisSentinelSet', optional: true

      # Another guest whose mail service this web server answers for: the
      # TLS policy other mail servers fetch and the settings mail programs
      # ask for (see {Mail#web_answers?}). The names they are asked under
      # ({Mail#web_hostnames}) have to be names of this guest, with a
      # certificate that holds them. Empty: a mail service on the same
      # guest is answered for, as ever.
      belongs_to :mail_answers_guest, class_name: '::CloudModel::Guest', optional: true
      validate :mail_answers_guest_has_mail

      def kind
        :http
      end

      # @return [CloudModel::Services::Mail, nil] the mail service of
      #   another guest this web server answers for, once it wants answers
      def mail_answers_service
        return unless mail_answers_guest_id && mail_answers_guest_id != guest&.id

        service = mail_answers_guest&.services&.detect { |item| item.is_a?(CloudModel::Services::Mail) }
        service if service&.web_answers?
      end

      # @return [CloudModel::Services::Mail, nil] the mail service of the
      #   same guest, where this web server answers for it
      def own_mail_answers_service
        service = guest&.services&.detect { |item| item.is_a?(CloudModel::Services::Mail) }
        service if service&.web_answers_here?
      end

      # Nginx is the primary public-facing web server / reverse proxy.
      def allow_public_service?
        true
      end

      # The Ruby line the Passenger/Capistrano app runs on: the deployed web
      # image's, else the service's own setting.
      def ruby_lines
        return super unless passenger_supported or capistrano_supported
        [deploy_web_image&.ruby_version.presence || passenger_ruby_version].compact + super
      end

      def components_needed
        components = [:nginx]

        web_locations.each do |loc|
          components = loc.web_app.needed_components + components
        end

        if passenger_supported or capistrano_supported
          # The Ruby itself comes from the host's release dataset at run time
          # (CloudModel::RubyRelease, #ruby_lines); the component only brings
          # the libraries and build dependencies into the template.
          components = [:ruby] + components
          if deploy_web_image
            # The web image's additional_components are its runtime libraries
            # (e.g. imagemagick, libxml2) and stay in the guest template — only
            # the build-only compilers (rust/clang) are dropped, since they live
            # in WebImage#build_env_template and only the compiled native
            # extensions run at runtime.
            build_only = %i[rust clang]
            components += deploy_web_image.additional_components.map(&:to_sym) - build_only
          end
          (components + super).uniq
        else
          (components + super).uniq
        end
      end

      def used_ports
        if ssl_supported?
          if ssl_only?
            [[ssl_port, :tcp]]
          else
            [[port, :tcp], [ssl_port, :tcp]]
          end
        else
          super
        end
      end

      def delayed_jobs_queues=(queues)
        if queues.is_a? String
          queues = queues.split(' ')
        end

        super queues
      end

      def external_uri
        "http#{ssl_supported ? 's' : ''}://#{guest.private_address}:#{ssl_supported ? ssl_port : port}/"
      end

      def internal_uri
        "http#{ssl_supported ? 's' : ''}://#{guest.private_address}:#{ssl_supported ? ssl_port : port}/"
      end

      def status_uri
        "#{internal_uri}/nginx_status"
      end

      # URL a batch switch-over polls to see the service back up; the root by
      # default — any HTTP answer there means nginx is up and, with Passenger,
      # the app has spawned (its first response is the slow one). A host
      # application may point this at its own health endpoint instead.
      def ready_uri
        internal_uri
      end

      # Any HTTP response counts, including 3xx/4xx/5xx: those come from the
      # application, a connection failure does not.
      def ready?
        uri = URI(ready_uri)
        Net::HTTP.start(uri.host, uri.port, use_ssl: ssl_supported,
            verify_mode: OpenSSL::SSL::VERIFY_NONE, open_timeout: 5, read_timeout: 30) do |http|
          http.request(Net::HTTP::Get.new(uri.request_uri)).is_a?(Net::HTTPResponse)
        end
      rescue Exception
        false
      end

      def service_status
        data = {}
        uri = URI(status_uri)
        res = nil
        cert = nil

        begin
          Net::HTTP.start(uri.host, uri.port,
            :use_ssl => ssl_supported,
            :verify_mode => OpenSSL::SSL::VERIFY_NONE) do |http|

            if ssl_supported
              cert = http.peer_cert
            end

            req = Net::HTTP::Get.new uri.request_uri
            res = http.request req
          end
        rescue Exception => e
          return {key: :not_reachable, error: "#{e.class}\n\n#{e.to_s}", severity: :critical}
        end

        begin
          data['http_version'] = res.http_version
          data['active'] = res.body.lines[0].gsub('Active connections: ', '').to_i
          data['accepted'], data['handled'], data['requests'] = res.body.lines[2].strip.split(' ').map(&:to_i)

          # "Reading: 0 Writing: 1 Waiting: 0" — tokens in pairs, no regex
          res.body.lines[3].split.each_slice(2) do |k, v|
            data[k.chomp(':').downcase] = v
          end
        rescue Exception => e
           return {key: :parse_nginx_result, error: "#{e.class}\n\n#{e.to_s}", severity: :warning}
        end

        begin
          if ssl_supported
            data['ssl_cert'] = {
              'not_before' => cert.not_before,
              'not_after' => cert.not_after,
              'issuer' => cert.issuer.to_a.map{|v| [v[0],v[1]]}.to_h,
              'subject' => cert.subject.to_a.map{|v| [v[0],v[1]]}.to_h
            }
          end
        rescue
          return {key: :parse_ssl_cert, error: "#{e.class}\n\n#{e.to_s}", severity: :warning}
        end

        if res.code == '404'
          return {key: :no_nginx_status, error: "404: nginx_status not found on server, but server running", severity: :warning}
        end
        if res.code == '403'
          return {key: :ngnix_status_forbidden, error: "403: no privileges to access nginx_status on server", severity: :warning}
        end

        if passenger_supported
          success, passenger_data = guest.exec('passenger-status --show xml')

          if success
            data['passenger'] = Hash.from_xml(passenger_data)['info']

            begin
              if data['passenger']['supergroups'] and data['passenger']['supergroups']['supergroup']
                supergroups = data['passenger']['supergroups']['supergroup']
                supergroups = [supergroups] unless supergroups.is_a? Array

                supergroups.each do |supergroup|
                  if supergroup['group'] and supergroup['group']['processes']
                    processes = supergroup['group']['processes']['process']
                    processes = [processes] unless processes.is_a? Array
                    supergroup['group']['processes'] = processes
                  end
                end

                data['passenger']['supergroups'] = supergroups
              end
            rescue => e
              return {key: :parse_passenger_result, error: "#{e.class}\n\n#{e.to_s}", severity: :warning}
            end
          else
            return {key: :no_passenger_status, error: "passenger_status not found on server", severity: :warning}
          end

        end

        if timing = timing_status
          data['timing'] = timing
        end

        data
      end

      ACCESS_LOG_PATH = '/var/log/nginx/access.log'
      # Lines read per collection at most; bounds the transfer on busy servers
      ACCESS_LOG_MAX_LINES = 1_000_000
      # The running day is counted again after this time
      ACCESS_STATISTICS_INTERVAL = 1.hour

      def access_statistics_due? now: Time.now
        access_statistics? && (access_statistics_collected_at.nil? || access_statistics_collected_at <= now - ACCESS_STATISTICS_INTERVAL)
      end

      # Host names whose referers are the site itself
      def access_site_hosts
        hosts = access_statistics_hosts.presence || [guest.external_hostname, *guest.external_alt_names]
        hosts.map(&:to_s).reject(&:blank?)
      end

      # Read the access log from the guest and store one {CloudModel::AccessStatistic}
      # per day in it, and the day's trap clients as {CloudModel::AccessProbe}.
      # Normally the running log and the one before (yesterday, complete since
      # the rotation at midnight); all rotated logs the first time or with
      # `full`. The lines are read quietly: they hold addresses and must not
      # show up in a live console.
      #
      # @param full [Boolean] read all rotated logs
      # @return [Array<Date>, nil] the days stored; nil when the log could not be read
      def collect_access_statistics! full: false, now: Time.now.utc
        files = full || access_statistics_collected_at.nil? ? "#{ACCESS_LOG_PATH}*" : "#{ACCESS_LOG_PATH}.1 #{ACCESS_LOG_PATH}"
        command = "zcat -f #{files} 2>/dev/null | tail -n #{ACCESS_LOG_MAX_LINES}"
        success, out = guest.host.exec "#{guest.host.lxc_path} exec #{guest.current_lxd_container.name.shellescape} -- sh -c #{command.shellescape}", quiet: true
        return nil unless success

        geo = access_country_database
        days = CloudModel::AccessLog.parse(out.to_s.each_line).group_by { |request| request['at'].to_date }
        stored = days.sort.filter_map do |date, requests|
          analysis = CloudModel::AccessLog::Analysis.new requests, site_hosts: access_site_hosts, geo: geo,
            ignored_addresses: access_statistics_ignored_addresses, trap_paths: access_trap_paths, trap_params: access_trap_params
          next unless CloudModel::AccessStatistic.store! self, date, analysis.to_h, complete: date < now.to_date, at: now

          CloudModel::AccessProbe.store! self, date, analysis.trap_clients
          date
        end
        set access_statistics_collected_at: now
        stored
      end

      # The country files of this machine, else those of the guest (Debian's
      # geoip-database), read once per process and day; nil without any.
      def access_country_database
        CloudModel::AccessLog::CountryDatabase.local || self.class.guest_country_database(guest)
      end

      def self.guest_country_database guest, now: Time.now
        @guest_country_databases ||= {}
        cached = @guest_country_databases[guest.id]
        return cached[:database] if cached && cached[:at] > now - 1.day

        files = %w(GeoIP.dat GeoIPv6.dat).map do |name|
          success, out = guest.host.exec "#{guest.host.lxc_path} exec #{guest.current_lxd_container.name.shellescape} -- base64 #{File.join(CloudModel::AccessLog::CountryDatabase::PATH, name).shellescape}", quiet: true
          success && out.present? ? out.unpack1('m') : nil
        end
        database = begin
          files.first && CloudModel::AccessLog::CountryDatabase.new(*files)
        rescue ArgumentError
          nil
        end
        @guest_country_databases[guest.id] = {database: database, at: now}
        database
      end

      # Path of the request-timing access log written by the timing log_format
      # (see the nginx.conf template).
      TIMING_LOG_PATH = '/var/log/nginx/timing.log'

      # How many recent timing log lines to fetch per check at most. Bounds the
      # transfer for high-traffic servers; metrics then describe a sample of
      # the newest requests within the window instead of all of them.
      TIMING_LOG_MAX_LINES = 20000

      # Read the tail of the timing log from the guest and aggregate the
      # entries since the last monitoring check into latency/traffic metrics.
      # Returns nil when the log is not available (yet) — e.g. before the
      # updated nginx config was synced.
      def timing_status
        since = monitoring_last_check_at || 5.minutes.ago
        since = [since, 15.minutes.ago].max
        success, out = guest.exec "tail -n #{TIMING_LOG_MAX_LINES} #{TIMING_LOG_PATH} 2>/dev/null"
        return nil unless success and out.present?

        self.class.aggregate_timing_lines out.each_line, since: since
      rescue
        nil
      end

      # Aggregate timing log lines ("$msec $status $request_time
      # $upstream_response_time \"$request\"") newer than `since` into a flat
      # metrics hash. Upstream times may be '-' for locally served requests or
      # comma/colon separated lists when nginx tried several upstreams — those
      # are summed, as they add up to the request's total upstream wait.
      #
      # @param lines [Enumerable<String>] raw log lines
      # @param since [Time] only count entries at or after this time
      # @param now [Time] end of the window (defaults to Time.now)
      # @return [Hash] aggregated metrics
      def self.aggregate_timing_lines lines, since:, now: Time.now
        window = (now - since).to_f
        window = 1.0 if window < 1.0
        request_times = []
        upstream_times = []
        statuses = Hash.new 0

        lines.each do |line|
          # Upstream time may contain spaces ("0.100, 0.050" when nginx tried
          # several upstreams), so a plain split would truncate it — match up
          # to the quoted request instead.
          match = line.match(/\A(\S+)\s+(\S+)\s+(\S+)\s+(.*?)\s+"/)
          next unless match
          msec, status, request_time, upstream_time = match.captures
          next if msec.to_f < since.to_f

          request_times << request_time.to_f * 1000.0
          statuses["#{status[0]}xx"] += 1 if status =~ /\A\d{3}\z/
          if upstream_time and upstream_time != '-'
            parts = upstream_time.split(/[,:]/).map(&:to_f)
            upstream_times << parts.sum * 1000.0 unless parts.empty?
          end
        end

        request_times.sort!
        upstream_times.sort!

        result = {
          'count' => request_times.size,
          'rps' => (request_times.size / window).round(3),
          'rate_4xx' => (statuses['4xx'] / window).round(3),
          'rate_5xx' => (statuses['5xx'] / window).round(3)
        }
        unless request_times.empty?
          result['request_ms'] = {
            'p50' => percentile(request_times, 50),
            'p95' => percentile(request_times, 95),
            'max' => request_times.last.round(1)
          }
        end
        unless upstream_times.empty?
          result['upstream_ms'] = {
            'p50' => percentile(upstream_times, 50),
            'p95' => percentile(upstream_times, 95),
            'max' => upstream_times.last.round(1)
          }
        end
        result
      end

      # Nearest-rank percentile of an already sorted list.
      # @return [Float]
      def self.percentile sorted, pct
        return 0.0 if sorted.empty?
        index = ((pct / 100.0) * sorted.size).ceil - 1
        sorted[index.clamp(0, sorted.size - 1)].round(1)
      end

      def allowed_deploy_mongodb_read_preferences
        ['nearest', 'primary', 'primary_preferred', 'secondary', 'secondary_preferred']
      end

      def www_home
        "/var/www"
      end

      def www_root
        "#{www_home}/rails"
      end

      # nginx expands `$name` inside double-quoted directive values and offers
      # no escape for a literal dollar, so such values cannot be passed.
      def passenger_min_instances_within_pool
        return unless passenger_min_instances.is_a?(Integer) and passenger_max_pool_size.is_a?(Integer)
        if passenger_min_instances > passenger_max_pool_size
          errors.add :passenger_min_instances, :less_than_or_equal_to, count: passenger_max_pool_size
        end
      end

      # Where Passenger writes its own log on guests whose Passenger refuses
      # the web server's error log: from Debian 13 on its watchdog does not
      # open a log in a directory someone other than root can write (the
      # nginx log directory belongs to the web user) and does not start.
      # Older guests keep the error log, where their apps' output has
      # always been.
      PASSENGER_LOG_FILE = '/var/log/passenger/passenger.log'.freeze

      # @param os_version [String, nil] e.g. `"debian-13"`
      # @return [String, nil] the log file of Passenger's own, nil where it
      #   shares the web server's error log
      def passenger_log_file os_version = guest.try(:os_version)
        return unless passenger_supported
        PASSENGER_LOG_FILE if os_version.to_s =~ /\Adebian-(\d+)/ && $1.to_i >= 13
      end

      def passenger_env_vars_without_nginx_variables
        (passenger_env_vars || {}).each do |key, value|
          errors.add :passenger_env_vars, "value of #{key} must not contain '$' (nginx would expand it as a variable)" if value.to_s.include?('$')
        end
      end

      def self.redeployable_redeploy_web_image_states
        [:finished, :failed, :guest_redeploy_required, :not_started]
      end

      def redeployable?
        self.class.redeployable_redeploy_web_image_states.include? redeploy_web_image_state
      end

      def worker
        CloudModel::Workers::Services::NginxWorker.new self.guest.current_lxd_container, self
      end

      def content_security_policy
        policies = {'script-src' => ["'self'"]}

        if google_analytics_supported?
          policies['script-src'] += %w(https://www.google-analytics.com https://ssl.google-analytics.com)
        end

        if hubspot_forms_supported?
          policies['script-src'] += %w(https://js.hsforms.net https://forms.hsforms.com https://www.google.com https://www.gstatic.com)
        end

        if pingdom_supported?
          policies['script-src'] << "https://rum-static.pingdom.net"
        end

        if unsafe_inline_script_allowed?
          policies['script-src'] << "'unsafe-inline'"
        end

        if unsafe_eval_script_allowed?
          policies['script-src'] << "'unsafe-eval'"
        end

        "#{policies.map{|k,v| "#{k} #{v.uniq * ' '}"} * ';'};"
      end

      def update_crt(options = {})
        if ssl_supported? and not ssl_certbot?
          puts "  - Updating nginx '#{name}' cert #{ssl_cert.name} on guest #{guest.name}" if options[:debug]
          guest.host.exec!("echo '#{ssl_cert.crt}' | #{guest.host.lxc_bin} file push - #{guest.current_lxd_container.name}/etc/nginx/ssl/#{guest.external_hostname}.crt", "Failed to copy crt")
          guest.host.exec!("#{guest.host.lxc_bin} exec #{guest.current_lxd_container.name} -- systemctl reload nginx", "Failed to reload nginx")
        end
      end

      def mail_answers_guest_has_mail
        return if mail_answers_guest_id.blank?

        if mail_answers_guest_id == guest&.id
          errors.add :mail_answers_guest, 'is this guest: its own mail service is answered for anyway'
        elsif mail_answers_guest.nil? || mail_answers_guest.services.none? { |item| item.is_a?(CloudModel::Services::Mail) }
          errors.add :mail_answers_guest, 'has no mail service'
        end
      end

      def clear_ssl_cert_for_certbot
        self.ssl_cert_id = nil if ssl_certbot?
      end

      # The logins that stay after this save (rows marked for removal in a
      # nested form are still in the relation until then).
      # @return [Array<BasicAuthUser>]
      def active_basic_auth_users
        basic_auth_users.reject(&:marked_for_destruction?)
      end

      # Whether the rendered config puts basic auth in front of the site.
      # @return [Boolean]
      def basic_auth?
        !!basic_auth_supported? && active_basic_auth_users.any?
      end

      # @return [String] htpasswd file content, one `name:{SSHA}…` line per login
      def basic_auth_htpasswd
        active_basic_auth_users.map(&:htpasswd_line).join("\n") + "\n"
      end

      # Accepts "/schema/, /feeds" and stores ["/schema/", "/feeds/"].
      # @param value [String]
      def ssl_enforce_exceptions_string= value
        self.ssl_enforce_exceptions = value.to_s.split(/[\s,]+/)
      end

      # @return [String] the prefixes as the form shows them
      def ssl_enforce_exceptions_string
        Array(ssl_enforce_exceptions).join(', ')
      end

      # Accepts "old.example.com, older.example.com".
      # @param value [String]
      def redirected_hostnames_string= value
        self.redirected_hostnames = value.to_s.split(/[\s,]+/)
      end

      # @return [String] the names as the form shows them
      def redirected_hostnames_string
        Array(redirected_hostnames).join(', ')
      end

      def normalize_redirected_hostnames
        self.redirected_hostnames = Array(redirected_hostnames).map { |name| name.to_s.strip.downcase }.reject(&:blank?).uniq
      end

      # The names go into the configuration as they are: only what is a
      # host name, and only names the guest carries beside its own.
      def redirected_hostnames_are_further_names
        names = Array(redirected_hostnames)
        return if names.empty?

        bad = names.reject { |name| name.match?(/\A[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+\z/) }
        return errors.add(:redirected_hostnames, "holds what is no host name: #{bad.join(', ')}") if bad.any?
        return errors.add(:redirected_hostnames, 'needs TLS: the names are sent on over https') unless ssl_supported?

        further = Array(guest&.external_alt_names).map { |name| name.to_s.downcase }
        foreign = names - further
        errors.add :redirected_hostnames, "holds what is no further name of the guest: #{foreign.join(', ')}" if guest && foreign.any?
      end

      def normalize_ssl_enforce_exceptions
        self.ssl_enforce_exceptions = Array(ssl_enforce_exceptions).map { |p| p.to_s.strip }.reject(&:blank?).map { |p| "/#{p.delete_prefix('/').delete_suffix('/')}/" }.uniq
      end

      def ssl_enforce_exceptions_are_paths
        bad = Array(ssl_enforce_exceptions).reject { |p| p.match?(%r{\A/([A-Za-z0-9._-]+/)+\z}) && !p.include?('/../') && !p.include?('/./') }
        errors.add :ssl_enforce_exceptions, :invalid if bad.any?
      end

      # Accepts "xsd=application/xml, rss=application/rss+xml".
      # @param value [String]
      def additional_mime_types_string= value
        self.additional_mime_types = value.to_s.split(/[\s,]+/).reject(&:blank?).to_h do |pair|
          ext, type = pair.split('=', 2)
          [ext.to_s.strip.delete_prefix('.').downcase, type.to_s.strip]
        end
      end

      # @return [String] the types as the form shows them
      def additional_mime_types_string
        (additional_mime_types || {}).map { |ext, type| "#{ext}=#{type}" }.join(', ')
      end

      def additional_mime_types_are_valid
        bad = (additional_mime_types || {}).reject { |ext, type| ext.to_s.match?(/\A[a-z0-9]+\z/) && type.to_s.match?(%r{\A[A-Za-z0-9!#$&^_.+-]+/[A-Za-z0-9!#$&^_.+-]+\z}) }
        errors.add :additional_mime_types, :invalid if bad.any?
      end

      # Accepts "author, rest_route" and stores ["author", "rest_route"].
      # @param value [String]
      def passenger_root_query_params_string= value
        self.passenger_root_query_params = value.to_s.split(/[\s,]+/)
      end

      # @return [String] the parameters as the form shows them
      def passenger_root_query_params_string
        Array(passenger_root_query_params).join(', ')
      end

      # nginx regex for $args matching one of the parameters as a whole name
      # ("author" and "author=1", not "authors=1"); nil without parameters.
      # @return [String, nil]
      def passenger_root_query_regex
        names = Array(passenger_root_query_params)
        return if names.empty?
        "(^|&)(#{names.map { |n| Regexp.escape(n) }.join('|')})(=|&|$)"
      end

      def normalize_passenger_root_query_params
        self.passenger_root_query_params = Array(passenger_root_query_params).map { |p| p.to_s.strip }.reject(&:blank?).uniq
      end

      def passenger_root_query_params_are_names
        bad = Array(passenger_root_query_params).reject { |p| p.match?(/\A[A-Za-z0-9_.-]+\z/) }
        errors.add :passenger_root_query_params, :invalid if bad.any?
      end

      # Accepts "de", "/de/" or "de, fr" and stores ["de", "fr"].
      # @param value [String, Array<String>]
      def static_error_page_prefixes_string= value
        self.static_error_page_prefixes = value.to_s.split(/[\s,]+/)
      end

      # @return [String] the prefixes as the form shows them
      def static_error_page_prefixes_string
        Array(static_error_page_prefixes).join(', ')
      end

      def normalize_static_error_page_prefixes
        self.static_error_page_prefixes = Array(static_error_page_prefixes).map { |p| p.to_s.strip.delete_prefix('/').delete_suffix('/') }.reject(&:blank?).uniq
      end

      def static_error_page_prefixes_are_paths
        bad = Array(static_error_page_prefixes).reject { |p| p.match?(%r{\A[A-Za-z0-9_-]+(/[A-Za-z0-9_-]+)*\z}) }
        errors.add :static_error_page_prefixes, :invalid if bad.any?
      end

      def basic_auth_users_present
        errors.add :basic_auth_users, :blank if active_basic_auth_users.empty?
      end

      def redeploy!(options = {})
        unless redeployable? or redeploy_web_image_state == :pending or options[:force]
          return false
        end

        # Per-instance console: the rollout details land on this nginx
        # service, while the web image build_log keeps its summary lines.
        # Nested captures propagate outward via StdoutTee.
        with_live_log verbose: options[:verbose] do
          worker.redeploy_web_image options
        end
      end

    end
  end
end