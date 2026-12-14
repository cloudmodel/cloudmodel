require 'spec_helper'

RSpec.describe 'cloud_model/guest/etc/nginx/conf_d/mod-http-passenger_conf', type: :view do
  def conf os_version
    model = CloudModel::Services::Nginx.new(passenger_supported: true)
    render template: 'cloud_model/guest/etc/nginx/conf_d/mod-http-passenger_conf', locals: { model: model, guest: CloudModel::Guest.new(os_version: os_version) }
    rendered
  end

  it 'runs the apps through the Ruby shim' do
    expect(conf('debian-12')).to include 'passenger_ruby /usr/local/ruby/bin/ruby;'
  end

  it "gives Passenger a log of its own where it refuses the web server's" do
    expect(conf('debian-13')).to include 'passenger_log_file /var/log/passenger/passenger.log;'
  end

  it 'leaves the log alone on older guests' do
    expect(conf('debian-12')).not_to include 'passenger_log_file'
  end
end
