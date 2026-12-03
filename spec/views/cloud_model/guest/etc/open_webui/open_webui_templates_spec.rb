require 'spec_helper'

RSpec.describe 'open webui guest templates', type: :view do
  let(:guest) { CloudModel::Guest.new name: 'guest06' }
  let(:model) { CloudModel::Services::OpenWebui.new secret_key: 'k"e\\y', webui_name: 'Team "Chat"' }

  before do
    allow(guest).to receive(:external_hostname).and_return 'chat.example.com'
    allow(model).to receive(:guest).and_return guest
    guest.services << CloudModel::Services::Ollama.new
  end

  def render_template name
    render template: "cloud_model/guest/#{name}", locals: { guest: guest, model: model }
    rendered
  end

  it 'renders the environment quoted for systemd' do
    env = render_template('etc/open_webui/env')
    expect(env).to include "OPEN_WEBUI_PORT=8080\n"
    expect(env).to include %Q{WEBUI_SECRET_KEY="k\\"e\\\\y"\n}
    expect(env).to include %Q{WEBUI_NAME="Team \\"Chat\\""\n}
    expect(env).to include %Q{OLLAMA_BASE_URL="http://127.0.0.1:11434"\n}
  end

  it 'never breaks a value over lines' do
    model.webui_name = "two\nlines"
    expect(render_template('etc/open_webui/env')).to include %Q{WEBUI_NAME="two lines"\n}
  end

  it 'renders an nginx snippet that streams and serves the style sheet' do
    conf = render_template('etc/nginx/server_d/open_webui_conf')
    expect(conf).to include 'proxy_buffering off;'
    expect(conf).to include 'proxy_read_timeout 3600s;'
    expect(conf).to include "location = /static/custom.css {\n  alias /etc/open-webui/custom.css;"
  end

  it 'starts Open WebUI on localhost at the configured port' do
    unit = render template: 'cloud_model/guest/lib/systemd/system/open_webui_service'
    expect(unit).to include 'EnvironmentFile=/etc/open-webui/env'
    expect(unit).to include 'ExecStart=/opt/open-webui/bin/open-webui serve --host 127.0.0.1 --port ${OPEN_WEBUI_PORT}'
    expect(unit).to include 'User=open-webui'
  end
end
