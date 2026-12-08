require 'spec_helper'

RSpec.describe 'cloud_model/guest/etc/logrotate_d/nginx', type: :view do
  def rules(**attributes)
    model = CloudModel::Services::Nginx.new(**attributes)
    render template: 'cloud_model/guest/etc/logrotate_d/nginx', locals: { model: model, guest: CloudModel::Guest.new }
    rendered
  end

  it 'reopens the logs through nginx' do
    expect(rules).to include <<~RULES.gsub(/^/, "\t")
      postrotate
      \t[ -s /run/nginx.pid ] && kill -USR1 "$(cat /run/nginx.pid)" >/dev/null 2>&1 || true
      endscript
    RULES
  end

  # logrotate.service has a private /tmp and would not find Passenger's instance there
  it 'tells Passenger to reopen the error log too, from a unit of its own, where Passenger runs' do
    expect(rules(passenger_supported: true)).to include <<~RULES.gsub(/^/, "\t")
      postrotate
      \t[ -s /run/nginx.pid ] && kill -USR1 "$(cat /run/nginx.pid)" >/dev/null 2>&1 || true
      \t/usr/bin/systemd-run --quiet --collect --no-block /usr/bin/passenger-config reopen-logs --ignore-passenger-not-running >/dev/null 2>&1 || true
      endscript
    RULES
  end

  it 'leaves Passenger out of a guest without it' do
    expect(rules).not_to include 'reopen-logs'
  end
end
