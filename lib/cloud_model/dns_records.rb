module CloudModel
  # What the services of a guest want the DNS to say beyond the address of
  # the guest: a mail service its MX, SPF, DKIM and DMARC records.
  #
  # A service names its records in `dns_records` (`:name`, `:type`,
  # `:value`; the value as the record says it, a TXT value without quotes).
  # {Guest#publish_dns_records} hands them to the publishers registered
  # here. The engine writes no DNS itself: a plugin for a DNS provider
  # registers a publisher, and without one the records are only shown.
  #
  # A publisher is called with `set:` and `remove:` (both lists of
  # normalized records) and returns the records of `set` that are in the
  # DNS now. It leaves alone what belongs to zones it does not manage, and
  # it has to keep the other values of a record set it adds to. It raises
  # when the provider refuses.
  module DnsRecords
    KEYS = %w[name type value].freeze

    # @return [Hash{Symbol => #call}] publishers by name; a plugin sets its
    #   own key, so loading it twice does not register it twice
    def self.publishers
      @publishers ||= {}
    end

    # @param records [Array<Hash>]
    # @return [Array<Hash{String => String}>] name (lower case, no trailing
    #   dot), type (upper case) and value, without doubles
    def self.normalize records
      Array(records).filter_map do |record|
        next unless record.respond_to?(:to_h)
        record = record.to_h.stringify_keys
        normalized = {
          'name' => record['name'].to_s.strip.downcase.chomp('.'),
          'type' => record['type'].to_s.strip.upcase,
          'value' => record['value'].to_s.strip
        }
        normalized if normalized.values.all?(&:present?)
      end.uniq
    end

    # @param set [Array<Hash>] records the DNS has to hold
    # @param remove [Array<Hash>] records the DNS has to lose
    # @return [Array<Hash>] the records of `set` a publisher has written
    def self.publish set: [], remove: []
      set = normalize set
      remove = normalize(remove) - set
      return [] if set.empty? && remove.empty?

      publishers.values.inject([]) do |written, publisher|
        written | normalize(publisher.call(set: set, remove: remove))
      end
    end
  end
end
