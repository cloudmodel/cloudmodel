module CloudModel
  # A client that ran into a web server's traps on one day (see
  # {AccessLog::Analysis}): the address, how often, where to.
  #
  # Unlike {AccessStatistic} this holds addresses — to see who attacks and
  # whom to block — and is therefore short-lived: MongoDB drops a record
  # {CloudModel::Config#access_probe_retention} after its day through the TTL
  # index on {#expires_at}.
  class AccessProbe
    include Mongoid::Document

    # Records kept per service and day, the busiest clients first
    LIMIT = 500

    belongs_to :guest, class_name: 'CloudModel::Guest', optional: true
    field :service_id, type: BSON::ObjectId
    field :date, type: Date
    field :address, type: String
    field :country, type: String
    # all requests of the client that day / those for trap addresses / POSTs among them
    field :requests, type: Integer, default: 0
    field :hits, type: Integer, default: 0
    field :posts, type: Integer, default: 0
    field :endpoints, type: Array, default: [] # name, requests
    field :client, type: String
    field :first_at, type: Time
    field :last_at, type: Time
    field :expires_at, type: Time

    index service_id: 1, date: 1
    index({expires_at: 1}, {expire_after_seconds: 0})

    scope :for_services, ->(services) { where(:service_id.in => Array(services).map(&:id)) }

    # Replace a service's records of one day
    #
    # @param service [CloudModel::Services::Nginx]
    # @param date [Date]
    # @param clients [Array<Hash>] {AccessLog::Analysis#trap_clients}
    def self.store! service, date, clients
      expires_at = date.to_time(:utc) + 1.day + CloudModel.config.access_probe_retention
      where(service_id: service.id, date: date).delete_all
      return if clients.empty? || expires_at <= Time.now

      collection.insert_many(clients.first(LIMIT).map do |client|
        client.deep_stringify_keys.merge('_id' => BSON::ObjectId.new, 'service_id' => service.id, 'guest_id' => service.guest.id,
                                         'date' => date.to_time(:utc), 'expires_at' => expires_at)
      end)
    end
  end
end
