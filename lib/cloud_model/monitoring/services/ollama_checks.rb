module CloudModel
  module Monitoring
    module Services
      class OllamaChecks < CloudModel::Monitoring::Services::BaseChecks
        def check
          do_check_for_errors_on data, {
            not_reachable: 'service reachable',
            models_missing: 'configured models present'
          }
        end
      end
    end
  end
end
