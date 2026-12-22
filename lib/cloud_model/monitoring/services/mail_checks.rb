module CloudModel
  module Monitoring
    module Services
      # Checks of a mail service: its ports, and what the guest and the DNS
      # say about it (see {CloudModel::Services::MailMonitoring}).
      class MailChecks < CloudModel::Monitoring::Services::BaseChecks
        def check
          check_reputation

          do_check_for_errors_on data, {
            not_reachable: 'service reachable'
          }
          return unless data.is_a?(Hash) && data[:healthy]

          if (storage = data['storage'])
            do_check :mail_volume, 'Mail lies on a volume of its own', { critical: !storage['volume'] },
              message: "The mailboxes lie in the container: the next deploy of the guest starts without them. Give the guest a volume at #{CloudModel::Services::Mail::VMAIL_DIR}"
            if storage['volume']
              do_check :mail_backups, 'Mail volume has backups', { warning: !storage['backups'] }, message: 'The volume of the mailboxes has no backups'
            end
          end

          if (down = data['units_down'])
            do_check :units_down, 'Units running', { critical: down.any? }, message: "Not running: #{down.join(', ')}", value: down.join(', ')
          end

          if (filter = data['filter'])
            # mail still flows when the filter does not answer, unchecked and unsigned
            do_check :filter_down, 'Filter answers', { critical: !filter['up'] }, message: 'The filter does not answer: mail passes unchecked and unsigned'
          end

          if (queue = data['queue'])
            do_check_value :queue_deferred, queue['deferred'], { warning: 50, critical: 500 }, name: 'Mail waiting for another try'
          end

          if data['signatures_age']
            do_check_value :signatures_age, data['signatures_age'] / 86_400.0, { warning: 3, critical: 7 }, name: 'Age of the virus signatures', unit: ' days'
          end

          if data['certificate_days']
            do_check_above_value :certificate_days, data['certificate_days'], { fatal: 0, critical: 7, warning: 21 }, name: 'Days the certificate is still good', unit: ' days'
          end

          unless data['certificate_waiting'].nil?
            do_check :certificate_waiting, "Certificate comes from Let's Encrypt", { warning: data['certificate_waiting'] },
              message: "The mail server still shows the self-signed certificate it starts with: Let's Encrypt gave the web server of the guest none yet, or none that names the mail server"
          end

          if (age = data['probe_age'])
            interval = CloudModel::Services::MailMonitoring::PROBE_INTERVAL * 60
            # -1: the guest never got its own mail
            age = interval * 6 + 1 if age < 0
            do_check_value :probe_age, age, { warning: interval * 3, critical: interval * 6 },
              name: 'Delivery probe', message: 'The mail the guest sends to itself has not arrived for a while', unit: 's'
          end

          if (reports = data['reports'])
            # servers that could not deliver to us over TLS as our policy asks: mail may be held back
            do_check_value :tls_failed, reports['tls_failed'], { warning: 0 }, name: 'Deliveries to us that failed over TLS (7 days)'
          end

          if (reputation = data['reputation'])
            do_check :reverse_dns, 'Sending address has the name of the server', { warning: !reputation['confirmed'] },
              message: "The sending address resolves to #{reputation['reverse_name'].presence || 'no name'}, not to the name the server greets with (or that name does not lead back): receivers refuse or distrust such mail",
              value: reputation['reverse_name']
            listed = Array(reputation['listed'])
            do_check :blocklisted, 'Sending address on no block list', { critical: listed.any? }, message: "Listed on #{listed.join(', ')}", value: listed.join(', ')
            unless reputation['policy_failed'].nil?
              failed = Array(reputation['policy_failed'])
              do_check :tls_policy, 'TLS policy of the domains is served', { warning: failed.any? },
                message: "Not served, or not the policy of the service, for #{failed.join(', ')}: check the name mta-sts.<domain> and the certificate of the web server", value: failed.join(', ')
            end
          end
        end

        # Name and block lists are looked up once in a while, on the
        # monitoring cycle. A failure is a line in the output, never a
        # failed check.
        def check_reputation
          return unless @subject.reputation_due?

          found = @subject.check_reputation!
          puts "#{line_prefix}  sending address: #{found['reverse_name'] || 'no name'}, #{Array(found['listed']).size} block list(s)"
        rescue => e
          puts "#{line_prefix}  \e[33m! Failed to look up the sending address: #{e.class}: #{e.message}\e[39m"
        end

        # Counters only: lists and names are not numbers.
        def sample_metrics
          return {} unless data.is_a? Hash

          flatten_numeric data.slice('queue', 'filter', 'signatures_age', 'certificate_days', 'probe_age', 'reports')
        end
      end
    end
  end
end
