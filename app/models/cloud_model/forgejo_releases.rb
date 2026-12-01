require 'net/http'

module CloudModel
  # The Forgejo release behind each release channel a {Services::Forgejo}
  # service can follow.
  #
  # Forgejo publishes a stable major every quarter with three months of fixes
  # and, in the first quarter of each year, an LTS line with fifteen months.
  # `lts` is the LTS line, `current` the newest stable line. Each resolves to
  # one patch release, so a template is built per release and a deploy never
  # picks up a new release on its own: the release only changes with this
  # table.
  #
  # The table lives in `config/forgejo_releases.yml` of the engine. Which line
  # is the LTS line is set there by hand; `rake cloudmodel:components:forgejo_releases`
  # compares the patch releases and the current line with Codeberg's release
  # list (prints the differences; WRITE=1 writes the file).
  module ForgejoReleases
    FILE = File.expand_path('../../../config/forgejo_releases.yml', __dir__).freeze

    # Channels resolved through the table.
    CHANNELS = %w(lts current).freeze

    # Codeberg's release list of the Forgejo repository (Gitea API).
    RELEASES_URL = 'https://codeberg.org/api/v1/repos/forgejo/forgejo/releases'.freeze

    # Releases per request; Codeberg times out on large pages.
    PAGE_SIZE = 30

    # Release tags of stable releases (`v15.0.12`).
    STABLE_TAG = /\Av(\d+)\.(\d+)\.(\d+)\z/

    # @return [Hash] channel => {"line" => "15.0", "version" => "15.0.12"}
    def self.table
      @table ||= File.exist?(FILE) ? (YAML.safe_load(File.read(FILE)) || {}) : {}
    end

    def self.reload!
      @table = nil
      table
    end

    # @param channel [String, Symbol] `lts` or `current`
    # @return [String] the release the channel stands for
    # @raise [KeyError] when the table has no release for the channel
    def self.version channel
      table.dig(channel.to_s, 'version').presence&.to_s or raise KeyError, "no Forgejo release for channel #{channel.inspect} in #{FILE}"
    end

    # @param channel [String, Symbol]
    # @return [String, nil] the release line (`"15.0"`) of the channel
    def self.line channel
      table.dig(channel.to_s, 'line')&.to_s
    end

    # The release line of a release (`"17.0.2"` → `"17.0"`).
    # @return [String, nil]
    def self.line_of version
      version.to_s[/\A\d+\.\d+/]
    end

    # Newest stable release per line from Codeberg's release list (drafts and
    # pre-releases left out).
    #
    # @param pages [Integer] pages of {PAGE_SIZE} releases to read, newest first
    # @param log [#call, nil] receives one line per page read
    # @return [Hash] line => newest release, e.g. {"15.0" => "15.0.12", "17.0" => "17.0.2"}
    def self.probe pages: 2, log: nil
      newest = {}
      1.upto(pages) do |page|
        releases = fetch_releases page
        log&.call "page #{page}: #{releases.size} releases"
        releases.each do |release|
          next if release['draft'] || release['prerelease']
          next unless (match = STABLE_TAG.match(release['tag_name'].to_s))

          version = match[1..3].join('.')
          line = line_of version
          newest[line] = version if newest[line].nil? || Gem::Version.new(version) > Gem::Version.new(newest[line])
        end
        break if releases.size < PAGE_SIZE
      end
      newest
    end

    # The table for the newest releases: the LTS line stays the one in the
    # table, its release moves to the line's newest; current is the newest line.
    #
    # @param newest [Hash] result of {.probe}
    # @param lts_line [String]
    # @return [Hash] table as in the file
    def self.resolve newest, lts_line = line('lts')
      current_line = newest.keys.max_by { |l| Gem::Version.new(l) }
      {
        'lts' => { 'line' => lts_line, 'version' => newest[lts_line] || table.dig('lts', 'version') },
        'current' => { 'line' => current_line, 'version' => newest[current_line] }
      }
    end

    # @return [Array<String>] differences between two tables, one line each
    def self.diff stored, resolved
      CHANNELS.filter_map do |channel|
        was = stored.dig(channel, 'version').to_s
        now = resolved.dig(channel, 'version').to_s
        "#{channel}: #{was.presence || '–'} → #{now}" unless was == now
      end
    end

    # @return [String] the table as written to {FILE}
    def self.to_yaml table, date: Date.today
      <<~YAML
        # Forgejo release per channel. The LTS line is set by hand when a new LTS
        # appears; `rake cloudmodel:components:forgejo_releases` checks the patch
        # releases and the current line against Codeberg (WRITE=1 rewrites the file)
        # on #{date.iso8601}.
        lts:
          line: '#{table.dig('lts', 'line')}'
          version: #{table.dig('lts', 'version')}
        current:
          line: '#{table.dig('current', 'line')}'
          version: #{table.dig('current', 'version')}
      YAML
    end

    # Codeberg answers 504 now and then; a page is tried this often.
    ATTEMPTS = 3

    def self.fetch_releases page
      uri = URI("#{RELEASES_URL}?limit=#{PAGE_SIZE}&page=#{page}&draft=false&pre-release=false")
      ATTEMPTS.times do |attempt|
        response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 15, read_timeout: 60) do |http|
          http.request Net::HTTP::Get.new(uri, 'Accept' => 'application/json')
        end
        return JSON.parse(response.body) if response.is_a?(Net::HTTPSuccess)
        raise "Codeberg release list answered #{response.code}" unless response.is_a?(Net::HTTPServerError) && attempt < ATTEMPTS - 1

        sleep 2 * (attempt + 1)
      end
    end
    private_class_method :fetch_releases
  end
end
