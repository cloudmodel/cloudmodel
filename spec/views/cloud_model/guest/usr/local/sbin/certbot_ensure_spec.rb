require 'spec_helper'
require 'open3'

RSpec.describe 'cloud_model/guest/usr/local/sbin/certbot-ensure', type: :view do
  let(:guest) { double CloudModel::Guest, external_hostname: 'app.example.com', external_alt_names: ['www.example.com'] }

  before do
    allow(CloudModel.config).to receive(:admin_email).and_return 'admin@example.com'
    render template: 'cloud_model/guest/usr/local/sbin/certbot-ensure', locals: { guest: guest, model: CloudModel::Services::Nginx.new }
  end

  it 'is a valid shell script' do
    _out, err, status = Open3.capture3('sh', '-n', stdin_data: rendered)
    expect(err).to eq ''
    expect(status).to be_success
  end

  it 'does nothing once certbot has a certificate for the host' do
    expect(rendered).to include %([ -e "/etc/letsencrypt/live/$HOST/fullchain.pem" ] && exit 0)
    expect(rendered).to include "HOST=app.example.com\n"
  end

  it 'asks for the certificate of the host and its alternative names' do
    expect(rendered).to include '/usr/bin/certbot --nginx --agree-tos --email admin@example.com --domains app.example.com,www.example.com -n || true'
  end

  it 'renews the bootstrap certificate when it runs out within ten days' do
    expect(rendered).to include 'openssl x509 -checkend 864000 -noout -in "$CRT"'
    expect(rendered).to include 'systemctl reload nginx'
  end
end
