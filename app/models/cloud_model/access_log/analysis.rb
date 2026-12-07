module CloudModel
  module AccessLog
    # What the requests of one day say about a site's visitors.
    #
    # A visit is one address with one browser on that day. Visits are split
    # into kinds:
    # - `visitor`: asks for a page and for its stylesheet, script or font, as
    #   a browser does. Whoever returns with these still cached is missed, so
    #   the numbers are a lower bound.
    # - `trap`: asks for one of the site's trap addresses (paths nobody with a
    #   use for the site asks for, e.g. the login of software it does not
    #   run) — with all requests of that day, and in no other kind. The
    #   crawlers of the search engines are exempt.
    # - `bot`: names itself in the user agent.
    # - `probe`: asks for scripts, dot files, dumps.
    # - `other`: a browser's user agent that only fetches the HTML.
    #
    # Addresses are used to tell visits apart and for the country; the result
    # ({#to_h}) holds none. {#trap_clients} does: it is for the short-lived
    # {AccessProbe} records.
    class Analysis
      BOT = /bot\b|bot[^a-z]|spider|crawl|slurp|fetch|scan|https?:|python|curl|wget|go-http|java|okhttp|headless|
             wordpress|jetpack|feed|reeder|monitor|preview|lighthouse|pingdom|uptime|\A\z/xi
      SEARCH_BOT = /Googlebot|bingbot|DuckDuckBot|YandexBot|Baiduspider|Applebot|Slurp/i
      PROBE = %r{\.php\z|/\.\w|\.(?:env|sql|bak|old|zip|yml|yaml|log|cgi|svc)\z|\A/wp-(?:admin|includes)/}
      ASSET = %r{\A/(?:css|js|fonts?|assets|vite)/|\.(?:css|js|woff2?)\z}
      ADS = /(?:\A|[?&])(?:gclid|gbraid|wbraid|gad_source)=/
      AD_PARTNERS = 'syndicatedsearch.goog'.freeze # Google's search partner network
      FEED = %r{(?:\A|/)feed/\z}
      SEARCH = {
        /(?:\A|\.)google\./ => 'Google', /(?:\A|\.)bing\.com\z/ => 'Bing', /duckduckgo\./ => 'DuckDuckGo',
        /yahoo\./ => 'Yahoo', /yandex\./ => 'Yandex', /baidu\./ => 'Baidu', /ecosia\./ => 'Ecosia',
        /startpage\./ => 'Startpage', /qwant\./ => 'Qwant', /search\.brave\.com\z/ => 'Brave'
      }.freeze
      # Rows kept per list: a day's long tail is not worth its storage
      LIMIT = 100

      # A successful page: Hugo, Rails and friends serve pages without an
      # extension, assets and downloads with one.
      def self.page? request
        request['method'] == 'GET' && [200, 304].include?(request['status']) &&
          !request['path'].match?(/\.\w{1,5}\z/) && !request['path'].match?(FEED) && !request['path'].match?(ASSET)
      end

      def self.bot_name ua
        return '(no user agent)' if ua.to_s.empty?

        ua[%r{compatible;\s*([^;/()\s]+)}, 1] || ua[%r{([\w.-]+)/[\d.]+ \(\+http}, 1] ||
          ua[/[\w.-]*(?:bot|spider|crawler|crawl|slurp|fetcher)[\w-]*/i] || ua[%r{\A[^/\s(;]+}] || ua[0, 30]
      end

      attr_reader :requests

      # @param requests [Array<Hash>] the requests of one day (see {AccessLog.parse})
      # @param site_hosts [Array<String>] the site's own host names; their referers are no source
      # @param ignored_addresses [Array<String>] addresses left out (the operator's own)
      # @param trap_paths [Array<String>] paths (and everything below them) that are traps
      # @param trap_params [Array<String>] query parameters that are traps
      # @param geo [#country, nil] e.g. {CountryDatabase}
      def initialize requests, site_hosts: [], ignored_addresses: [], trap_paths: [], trap_params: [], geo: nil
        @requests = requests.reject { |r| ignored_addresses.include? r['ip'] }.sort_by { |r| r['at'] }
        @site_hosts = site_hosts.map(&:downcase)
        @trap_paths = trap_paths.map { |path| path.to_s.chomp('/') }.reject(&:empty?)
        @trap_params = trap_params.map(&:to_s).reject(&:empty?)
        @geo = geo
        @countries = {}
      end

      def trap? request
        @trap_paths.any? { |path| request['path'] == path || request['path'].start_with?("#{path}/") } ||
          (@trap_params.any? && request['query'].to_s.split('&').any? { |pair| @trap_params.include? pair.split('=', 2).first })
      end

      # @return [Array<Hash>] kind:, ip:, ua:, requests:
      def visits
        @visits ||= requests.group_by { |r| [r['ip'], r['ua']] }.map do |(ip, ua), list|
          {kind: kind(ua, list), ip: ip, ua: ua, requests: list}
        end
      end

      def visitors
        @visitors ||= visits.select { |v| v[:kind] == :visitor }
      end

      # The day in numbers and lists, without any address
      def to_h
        page_views = visitors.sum { |v| pages_of(v).size }
        {
          requests: requests.size, visits: visitors.size, page_views: page_views,
          kinds: requests_by_kind, devices: tally(visitors.map { |v| mobile?(v) ? 'mobile' : 'desktop' }),
          pages: pages, sources: rows(tally(visitors.map { |v| source(v) }), :name, :visits),
          search_landings: rows(tally(visitors.select { |v| SEARCH.value?(source(v)) }.filter_map { |v| pages_of(v).first&.fetch('path') }), :path, :visits),
          countries: countries, ads: ads, trap: trap, crawlers: crawlers, not_found: not_found
        }
      end

      # Who asked for trap addresses, with the address — for {AccessProbe}
      # @return [Array<Hash>] address:, country:, requests:, hits:, posts:, endpoints:, client:, first_at:, last_at:
      def trap_clients
        visits.select { |v| v[:kind] == :trap }.group_by { |v| v[:ip] }.map do |ip, list|
          all = list.flat_map { |v| v[:requests] }
          hits = all.select { |r| trap? r }
          {
            address: ip, country: country(ip), requests: all.size, hits: hits.size,
            posts: hits.count { |r| r['method'] == 'POST' }, endpoints: rows(tally(hits.map { |r| endpoint(r) }), :name, :requests),
            client: self.class.bot_name(all.last['ua']), first_at: all.map { |r| r['at'] }.min, last_at: all.map { |r| r['at'] }.max
          }
        end.sort_by { |row| [-row[:requests], row[:address]] }
      end

      private

      def kind ua, list
        return :trap if !ua.to_s.match?(SEARCH_BOT) && list.any? { |r| trap? r }
        return :bot if ua.to_s.match?(BOT)
        return :probe if list.any? { |r| r['path'].match?(PROBE) }

        list.any? { |r| self.class.page?(r) } && list.any? { |r| r['path'].match?(ASSET) && r['status'] < 400 } ? :visitor : :other
      end

      def requests_by_kind
        counts = {'visitor' => 0, 'trap' => 0, 'bot' => 0, 'probe' => 0, 'other' => 0}
        visits.each { |v| counts[v[:kind].to_s] += v[:requests].size }
        counts
      end

      def pages_of visit
        visit[:pages] ||= visit[:requests].select { |r| self.class.page?(r) }
      end

      def pages
        visitors.flat_map { |v| pages_of(v).map { |r| [r['path'], v] } }.group_by(&:first).map do |path, list|
          {path: path, views: list.size, visits: list.map(&:last).uniq.size}
        end.sort_by { |row| [-row[:views], row[:path]] }.first(LIMIT)
      end

      # 'Google Ads' (the address carries a click id), a search engine, a host
      # name, '(server address)' (the site opened by IP) or '(direct)'
      def source visit
        visit[:source] ||= begin
          from = visit[:requests].filter_map { |r| host(r['referer']) }.find { |name| !@site_hosts.include?(name) }
          if visit[:requests].any? { |r| r['query'].to_s.match?(ADS) || r['referer'].to_s.match?(ADS) } then 'Google Ads'
          elsif !from then '(direct)'
          elsif from.match?(/\A[\d.]+\z/) then '(server address)'
          else SEARCH.find { |pattern, _| from.match?(pattern) }&.last || from
          end
        end
      end

      def countries
        return [] unless @geo

        visitors.group_by { |v| country(v[:ip]) }.map do |code, list|
          {country: code, visits: list.size, ads: list.count { |v| source(v) == 'Google Ads' }}
        end.sort_by { |row| [-row[:visits], row[:country]] }
      end

      # Paid clicks next to all other visits
      def ads
        paid, rest = visitors.partition { |v| source(v) == 'Google Ads' }
        %w(ads other).zip([paid, rest]).to_h do |name, list|
          [name, {
            'visits' => list.size, 'page_views' => list.sum { |v| pages_of(v).size }, 'mobile' => list.count { |v| mobile?(v) },
            'bounces' => list.count { |v| pages_of(v).size <= 1 },
            'partners' => list.count { |v| v[:requests].any? { |r| host(r['referer']) == AD_PARTNERS } }
          }]
        end
      end

      def trap
        list = visits.select { |v| v[:kind] == :trap }
        all = list.flat_map { |v| v[:requests] }
        hits = all.select { |r| trap? r }
        by_country = !@geo ? [] : list.group_by { |v| country(v[:ip]) }.map do |code, found|
          {country: code, requests: found.sum { |v| v[:requests].size }, addresses: found.map { |v| v[:ip] }.uniq.size}
        end
        {
          'requests' => all.size, 'hits' => hits.size, 'addresses' => list.map { |v| v[:ip] }.uniq.size,
          'posts' => hits.count { |r| r['method'] == 'POST' },
          'endpoints' => rows(tally(hits.map { |r| endpoint(r) }), :name, :requests),
          'countries' => by_country.sort_by { |row| [-row[:requests], row[:country]] }.first(LIMIT)
        }
      end

      def crawlers
        visits.select { |v| v[:kind] == :bot }.group_by { |v| self.class.bot_name(v[:ua]) }.map do |name, list|
          all = list.flat_map { |v| v[:requests] }
          {name: name, requests: all.size, pages: all.count { |r| self.class.page?(r) }, not_found: all.count { |r| r['status'] == 404 }}
        end.sort_by { |row| [-row[:requests], row[:name]] }.first(LIMIT)
      end

      # Addresses people and search engines asked for in vain
      def not_found
        seen = visits.select { |v| v[:kind] == :visitor || (v[:kind] == :bot && v[:ua].to_s.match?(SEARCH_BOT)) }
        missed = seen.flat_map { |v| v[:requests] }.select { |r| r['status'] == 404 && !r['path'].match?(PROBE) }
        missed.group_by { |r| r['path'] }.map do |path, list|
          from = tally(list.filter_map { |r| host(r['referer']) }).keys.first
          {path: path, requests: list.size, from: (from.to_s.match?(/\A[\d.]+\z/) ? '(server address)' : from)}
        end.sort_by { |row| [-row[:requests], row[:path]] }.first(LIMIT)
      end

      # The trap a request ran into: its path's first segment or its parameter
      def endpoint request
        path = @trap_paths.find { |p| request['path'] == p || request['path'].start_with?("#{p}/") }
        return path if path

        "?#{request['query'].to_s.split('&').map { |pair| pair.split('=', 2).first }.find { |name| @trap_params.include? name }}="
      end

      def host referer
        referer.to_s[%r{\Ahttps?://([^/:?#]+)}i, 1]&.downcase
      end

      def mobile? visit
        visit[:ua].to_s.match?(/Mobile|Android|iPhone|iPad/)
      end

      def country ip
        @countries.fetch(ip) { @countries[ip] = @geo&.country(ip) || '??' }
      end

      # counts, most frequent first
      def tally values
        values.tally.sort_by { |key, n| [-n, key.to_s] }.to_h
      end

      def rows counts, key, value
        counts.first(LIMIT).map { |name, n| {key => name, value => n} }
      end
    end
  end
end
