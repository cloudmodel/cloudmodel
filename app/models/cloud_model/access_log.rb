module CloudModel
  # Reads nginx access logs of a guest into requests. The statistics made from
  # them ({AccessLog::Analysis}, stored as {AccessStatistic}) need no script
  # and no cookie on the site and keep no address of a visitor.
  module AccessLog
    # The `main` log_format as the guests have written it so far: the fields
    # glued together, the format's quotes in the line.
    #   'ip-user[time]"request"''statusbytes"referer"''"agent""forwarded"'
    GLUED = /\A'([0-9a-fA-F:.]+)-(.*?)\[([^\]]+)\]"(.*?)"''(\d{3})(\d*)-?"(.*?)"''"(.*?)""(.*?)"'\s*\z/
    # nginx's combined format, with or without the forwarded-for field
    COMBINED = /\A([0-9a-fA-F:.]+) \S+ (.*?) \[([^\]]+)\] "(.*?)" (\d{3}) (\d+|-) "(.*?)" "(.*?)"/
    MONTHS = %w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec).each_with_index.to_h { |name, i| [name, i + 1] }.freeze

    # @param lines [Enumerable<String>] raw log lines
    # @return [Array<Hash>] one hash per request ('ip', 'at', 'method', 'path',
    #   'query', 'status', 'bytes', 'referer', 'ua'); other lines are skipped
    def self.parse lines
      lines.filter_map do |line|
        line = line.to_s.scrub
        match = GLUED.match(line) || COMBINED.match(line) or next
        at = time(match[3]) or next
        method, target, = match[4].split(' ', 3)
        next unless target

        path, query = target.split('?', 2)
        {
          'ip' => match[1], 'at' => at, 'method' => method, 'path' => path.to_s, 'query' => query,
          'status' => match[5].to_i, 'bytes' => match[6].to_i,
          'referer' => (match[7] unless match[7] == '-'), 'ua' => (match[8] unless match[8] == '-')
        }
      end
    end

    # @param text [String] nginx's $time_local, e.g. "07/Dec/2026:14:38:34 +0000"
    # @return [Time, nil] in UTC
    def self.time text
      match = %r{\A(\d\d)/(\w{3})/(\d{4}):(\d\d):(\d\d):(\d\d) ([+-])(\d\d)(\d\d)\z}.match(text) or return
      month = MONTHS[match[2]] or return
      offset = (match[8].to_i * 3600 + match[9].to_i * 60) * (match[7] == '-' ? -1 : 1)
      Time.utc(match[3].to_i, month, match[1].to_i, match[4].to_i, match[5].to_i, match[6].to_i) - offset
    end
  end
end
