module CloudModel
  module Components
    # Open WebUI chat front end, installed from PyPI into a virtual
    # environment. Its configuration comes from a {Services::OpenWebui}
    # service in the guest.
    class OpenWebuiComponent < BaseComponent
      def human_name
        "Open WebUI #{version}".strip
      end
    end
  end
end
