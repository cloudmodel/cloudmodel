module CloudModel
  module Components
    # fail2ban from the distribution: shuts addresses out that keep failing
    # to log in. Its jails come from the service that uses it, e.g.
    # {Services::Mail} with `login_ban` on.
    class Fail2banComponent < BaseComponent
    end
  end
end
