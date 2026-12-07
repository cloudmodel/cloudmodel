module CloudModel
  # One day of a web server's visitors, made from its access log by
  # {AccessLog::Analysis} (see {Services::Nginx#collect_access_statistics!}).
  #
  # Kept for good, and for that reason sums only: no address, no user agent,
  # no single request. Who ran into the traps is kept apart in {AccessProbe},
  # which expires.
  class AccessStatistic
    include Mongoid::Document
    include Mongoid::Timestamps

    # @!attribute [rw] guest
    #   @return [CloudModel::Guest] the guest of the service
    belongs_to :guest, class_name: 'CloudModel::Guest', optional: true
    # @!attribute [rw] service_id
    #   @return [BSON::ObjectId] the nginx service (embedded in the guest)
    field :service_id, type: BSON::ObjectId
    # @!attribute [rw] date
    #   @return [Date] the day (UTC)
    field :date, type: Date
    # @!attribute [rw] complete
    #   @return [Boolean] false while the day was still running when it was counted
    field :complete, type: Mongoid::Boolean, default: false
    field :collected_at, type: Time

    field :requests, type: Integer, default: 0
    field :visits, type: Integer, default: 0
    field :page_views, type: Integer, default: 0
    # requests by kind of client: visitor, trap, bot, probe, other
    field :kinds, type: Hash, default: {}
    # visits by 'mobile' / 'desktop'
    field :devices, type: Hash, default: {}
    # the paid clicks next to the other visits: 'ads' / 'other' => visits, page_views, mobile, bounces, partners
    field :ads, type: Hash, default: {}
    # requests, hits, addresses (a count), posts, endpoints, countries
    field :trap, type: Hash, default: {}
    # Lists as arrays of rows, since their keys (paths, host names) hold dots
    field :pages, type: Array, default: []            # path, views, visits
    field :sources, type: Array, default: []          # name, visits
    field :search_landings, type: Array, default: []  # path, visits
    field :countries, type: Array, default: []        # country, visits, ads
    field :crawlers, type: Array, default: []         # name, requests, pages, not_found
    field :not_found, type: Array, default: []        # path, requests, from

    index({service_id: 1, date: 1}, {unique: true})
    index guest_id: 1, date: 1

    scope :for_services, ->(services) { where(:service_id.in => Array(services).map(&:id)) }
    scope :in_days, ->(from, to) { where(:date.gte => from, :date.lte => to) }

    # Store a day's analysis for a service, replacing what was stored for it.
    # A stored day with more requests stays: the log it was made from held
    # more than this one (rotated away, or cut by the line limit).
    #
    # @param service [CloudModel::Services::Nginx]
    # @param date [Date]
    # @param data [Hash] {AccessLog::Analysis#to_h}
    # @param complete [Boolean] whether the day is over
    # @return [CloudModel::AccessStatistic, nil] nil when the stored day was kept
    def self.store! service, date, data, complete:, at: Time.now
      statistic = find_or_initialize_by service_id: service.id, date: date
      return nil if statistic.persisted? && statistic.requests.to_i > data[:requests].to_i

      statistic.guest = service.guest
      statistic.assign_attributes data.deep_stringify_keys.merge(complete: complete, collected_at: at)
      statistic.save!
      statistic
    end
  end
end
