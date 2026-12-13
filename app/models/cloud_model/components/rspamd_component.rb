module CloudModel
  module Components
    # rspamd mail filter with the Redis it keeps what it learns in, from the
    # distribution. Its configuration comes from a {Services::Mail} service
    # in the guest.
    class RspamdComponent < BaseComponent
    end
  end
end
