module CloudModel
  module Components
    # ClamAV virus scanner (daemon and signature updater) from the
    # distribution, asked by rspamd in a guest with a {Services::Mail}
    # service that has `virus_scan` on.
    class ClamavComponent < BaseComponent
      def human_name
        "ClamAV #{version}".strip
      end
    end
  end
end
