require 'net/http'
require 'resolv'

module CloudModel
  module Services
    # What the monitoring looks at in a mail service beyond its ports
    # answering: the queue, the units, the filter, the signatures of the
    # virus scan, the certificate, a mail the guest sends to itself, and —
    # from where the monitoring runs — whether the address the server sends
    # from has a name and is on a block list.
    module MailMonitoring
      extend ActiveSupport::Concern

      # The mail the guest sends to itself (a timer, every
      # {PROBE_INTERVAL} minutes): the program, the local address it goes
      # to and comes back in at, and where the arrival is noted.
      PROBE_SCRIPT = '/usr/local/sbin/mail-probe'.freeze
      PROBE_ADDRESS = 'mail-probe@localhost'.freeze
      PROBE_DIR = '/var/spool/mail-probe'.freeze
      PROBE_INTERVAL = 10

      # Hours between two looks at the name and the block lists.
      REPUTATION_INTERVAL = 24

      # Asked inside the guest; answers a line `key=value` each. Numbers
      # and names of units only, nothing of a mail.
      STATUS_SCRIPT = <<~'SH'.freeze
        q() { find "/var/spool/postfix/$1" -type f 2>/dev/null | wc -l; }
        echo "queue=$(( $(q incoming) + $(q active) + $(q deferred) + $(q hold) + $(q maildrop) ))"
        echo "queue_deferred=$(q deferred)"
        oldest=$(find /var/spool/postfix/incoming /var/spool/postfix/active /var/spool/postfix/deferred -type f -printf '%T@\n' 2>/dev/null | sort -n | head -n 1 | cut -d. -f1)
        now=$(date +%s)
        echo "queue_oldest=$([ -n "$oldest" ] && echo $(( now - oldest )) || echo 0)"
        for unit in $UNITS; do echo "unit_$unit=$(systemctl is-active "$unit" 2>/dev/null | head -n 1)"; done
        if command -v rspamc >/dev/null 2>&1; then
          stat=$(rspamc -t 5 stat 2>/dev/null) && echo "filter=1" || echo "filter=0"
          echo "$stat" | sed -n 's/^Messages scanned: \([0-9]*\).*/filter_scanned=\1/p; s/^Messages learned: \([0-9]*\).*/filter_learned=\1/p; s/^Messages with action reject: \([0-9]*\).*/filter_rejected=\1/p; s/^Messages with action add header: \([0-9]*\).*/filter_junk=\1/p; s/^Messages with action greylist: \([0-9]*\).*/filter_greylisted=\1/p; s/^Messages with action soft reject: \([0-9]*\).*/filter_deferred=\1/p'
        fi
        newest=$(find /var/lib/clamav -maxdepth 1 -type f \( -name '*.cvd' -o -name '*.cld' \) -printf '%T@\n' 2>/dev/null | sort -n | tail -n 1 | cut -d. -f1)
        [ -n "$newest" ] && echo "signatures_age=$(( now - newest ))"
        end=$(openssl x509 -enddate -noout -in "$CERT" 2>/dev/null | cut -d= -f2)
        [ -n "$end" ] && echo "certificate_days=$(( ( $(date -d "$end" +%s) - now ) / 86400 ))"
        [ -n "$end" ] && [ "$(openssl x509 -issuer -noout -in "$CERT" 2>/dev/null | cut -d= -f2-)" = "$(openssl x509 -subject -noout -in "$CERT" 2>/dev/null | cut -d= -f2-)" ] && echo "certificate_own=1"
        [ -e "$PROBE/received" ] && echo "probe_age=$(( now - $(stat -c %Y "$PROBE/received") ))"
        [ -d "$PROBE" ] && [ ! -e "$PROBE/received" ] && echo "probe_age=-1"
        [ -x "$REPORTS" ] && "$REPORTS" summary 2>/dev/null
        exit 0
      SH

      included do
        # @!attribute [rw] reputation_checked_at
        #   @return [Time, nil] when name and block lists were last looked at
        field :reputation_checked_at, type: Time

        # @!attribute [rw] reputation
        #   @return [Hash] what was found then: `reverse_name` (the name the
        #     address resolves to), `confirmed` (whether that name leads back
        #     to the address and is the name the server greets with),
        #     `listed` (the block lists that name the address)
        field :reputation, type: Hash, default: {}
      end

      # The systemd units of the service. ClamAV starts with the signatures
      # its component put into the template.
      # @return [Array<String>]
      def units
        list = %w[dovecot postfix]
        list += %w[redis-server rspamd] if spam_filter
        list += %w[clamav-freshclam clamav-daemon] if spam_filter && virus_scan
        list << 'unbound' if local_resolver
        list << 'postfix-mta-sts-resolver' if verify_tls?
        list << 'fail2ban' if login_ban
        list
      end

      # Both daemons are probed from where the monitoring runs: the IMAP and
      # the SMTP port answer or they do not. What the guest says about
      # itself is added when it can be asked.
      def service_status
        closed = { imap: self.class::IMAPS_PORT, smtp: self.class::SMTP_PORT }.reject { |_, port| monitoring_tcp_open?(guest.private_address, port) }
        unless closed.empty?
          return { key: :not_reachable, error: "No answer on #{closed.map { |name, port| "#{name} (#{port})" }.join(' and ')}", severity: :critical }
        end

        { healthy: true }.merge(guest_status).merge(reputation_status).merge(storage_status)
      rescue Exception => e
        { key: :not_reachable, error: "#{e.class}\n\n#{e}", severity: :critical }
      end

      # Where the mail lies: on a volume of its own it outlives a deploy of
      # the guest, and only a volume has backups.
      # @return [Hash] `'storage' => { 'volume', 'backups' }`
      def storage_status
        mount = self.class::VMAIL_DIR.delete_prefix('/')
        volume = guest.lxd_custom_volumes.detect { |candidate| candidate.mount_point.to_s.delete_prefix('/') == mount }
        { 'storage' => { 'volume' => !volume.nil?, 'backups' => volume&.has_backups ? true : false } }
      end

      # What the guest says about its mail: see {STATUS_SCRIPT}.
      # @return [Hash] empty when the guest cannot be asked
      def guest_status
        script = "UNITS=#{units.join(' ').shellescape}; CERT=#{self.class::CERT_PATH}; PROBE=#{PROBE_DIR}; REPORTS=#{self.class::REPORTS_SCRIPT}\n#{STATUS_SCRIPT}"
        success, out = guest.exec "sh -c #{script.shellescape}"
        return {} unless success

        values = out.to_s.lines.filter_map { |line| line.strip.split('=', 2) if line =~ /\A[a-z_0-9.@-]+=/ }.to_h
        status = {}
        status['queue'] = { 'size' => values['queue'].to_i, 'deferred' => values['queue_deferred'].to_i, 'oldest' => values['queue_oldest'].to_i } if values.key?('queue')
        down = units.reject { |unit| values["unit_#{unit}"] == 'active' }
        status['units_down'] = down if values.keys.any? { |key| key.start_with?('unit_') }
        if spam_filter && values.key?('filter')
          status['filter'] = { 'up' => values['filter'] == '1' }
          %w[scanned learned rejected junk greylisted deferred].each do |count|
            status['filter'][count] = values["filter_#{count}"].to_i if values.key?("filter_#{count}")
          end
        end
        status['signatures_age'] = values['signatures_age'].to_i if spam_filter && virus_scan && values.key?('signatures_age')
        status['certificate_days'] = values['certificate_days'].to_i if values.key?('certificate_days')
        status['certificate_waiting'] = values['certificate_own'] == '1' if ssl_certbot && values.key?('certificate_days')
        status['probe_age'] = values['probe_age'].to_i if values.key?('probe_age')
        if delivery_reports && values.key?('dmarc_reports')
          status['reports'] = %w[dmarc_reports dmarc_messages dmarc_failed tls_reports tls_sessions tls_failed].to_h { |key| [key, values[key].to_i] }
        end
        status
      rescue StandardError
        {}
      end

      # @return [Hash] what the last look at name and block lists found
      def reputation_status
        reputation.present? ? { 'reputation' => reputation.to_h } : {}
      end

      # @return [String, nil] the address the world sees the server send
      #   from; nil when it hands its mail to another server or has none
      def sending_address
        return nil if relay_host.present?

        guest&.external_address.to_s.split('/').first.presence
      end

      # @return [Boolean] whether name and block lists are to be looked at again
      def reputation_due? now: Time.now
        sending_address.present? && (reputation_checked_at.nil? || reputation_checked_at <= now - REPUTATION_INTERVAL.hours)
      end

      # Looks the sending address up the way a receiver does: the name it
      # resolves to, whether that name leads back to it and is the name the
      # server greets with, and whether a block list names it. An answer in
      # 127.255.255.0/24 is a list refusing the asker (a public resolver,
      # too many questions), not a listing.
      # @return [Hash] {#reputation}
      def check_reputation! now: Time.now.utc, resolver: Resolv::DNS.new, policy_fetcher: method(:fetch_tls_policy)
        address = sending_address or return {}
        resolver.timeouts = [3, 5] if resolver.respond_to?(:timeouts=)

        names = resolver.getnames(address).map { |name| name.to_s.downcase.chomp('.') }
        confirmed = names.include?(effective_hostname.to_s.downcase) &&
                    resolver.getaddresses(effective_hostname.to_s).map(&:to_s).include?(address)
        listed = address.include?(':') ? [] : CloudModel.config.mail_blocklists.select do |list|
          answers = resolver.getaddresses("#{address.split('.').reverse.join('.')}.#{list}").map(&:to_s)
          answers.any? { |answer| answer.start_with?('127.') && !answer.start_with?('127.255.255.') }
        end

        found = { 'reverse_name' => names.first, 'confirmed' => confirmed, 'listed' => listed }
        found['policy_failed'] = tls_policy_failures(fetcher: policy_fetcher) if tls_policy?
        set reputation: found, reputation_checked_at: now
        found
      end

      # Fetches the TLS policy of every domain the way a sending server
      # does: under its name, over HTTPS, with a certificate that is
      # checked. A domain whose policy cannot be fetched or is not the one
      # of the service is not protected by it — and with a remembered
      # policy that no longer fits, senders hold their mail back.
      # @return [Array<String>] the domains whose policy is not served
      def tls_policy_failures fetcher: method(:fetch_tls_policy)
        domains.reject do |domain|
          fetcher.call(domain).to_s == tls_policy_text
        rescue StandardError
          false
        end
      end

      # @return [String, nil] the policy a domain serves, nil unless it answers 200
      def fetch_tls_policy domain
        http = Net::HTTP.new("mta-sts.#{domain}", 443)
        http.use_ssl = true
        http.verify_mode = OpenSSL::SSL::VERIFY_PEER
        http.open_timeout = 5
        http.read_timeout = 5
        response = http.get('/.well-known/mta-sts.txt')
        response.code == '200' ? response.body : nil
      end
    end
  end
end
