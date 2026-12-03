module CloudModel
  module Components
    # Ollama model server, installed from the upstream release archive. Its
    # configuration comes from a {Services::Ollama} service in the guest.
    class OllamaComponent < BaseComponent
      def human_name
        "Ollama #{version}".strip
      end
    end
  end
end
