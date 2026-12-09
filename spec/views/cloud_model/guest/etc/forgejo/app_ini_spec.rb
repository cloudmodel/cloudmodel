require 'spec_helper'

RSpec.describe 'cloud_model/guest/etc/forgejo/app.ini', type: :view do
  let(:guest) { double 'guest', external_hostname: 'git.example.com', name: 'git' }
  let(:model) { CloudModel::Services::Forgejo.new name: 'Git', default_theme: 'forgejo-auto' }

  before { allow(model).to receive(:guest).and_return(guest) }

  def ui_section
    render template: 'cloud_model/guest/etc/forgejo/app_ini', locals: { guest: guest, model: model }
    rendered[/^\[ui\]\n(.*?)\n\n/m, 1].lines.map(&:strip).reject(&:empty?)
  end

  it 'leaves the theme list to Forgejo without a custom theme' do
    expect(ui_section).to eq ['DEFAULT_THEME = forgejo-auto']
  end

  it 'lists the custom theme next to the built-in ones' do
    model.custom_theme_name = 'house'
    model.custom_theme_css = ':root {}'
    model.default_theme = 'house'
    expect(ui_section).to eq [
      'DEFAULT_THEME = house',
      "THEMES = #{(CloudModel::Services::Forgejo::BUILTIN_THEMES + ['house']) * ','}"
    ]
  end

  describe 'the mailer section' do
    def mailer_section
      render template: 'cloud_model/guest/etc/forgejo/app_ini', locals: { guest: guest, model: model }
      rendered[/^\[mailer\]\n.*?(?=^\[)/m]
    end

    it 'sends through the guest sendmail by default' do
      section = mailer_section
      expect(section).to include("ENABLED = true\n")
      expect(section).to include("PROTOCOL = sendmail\n")
      expect(section).to include("SENDMAIL_PATH = /usr/sbin/sendmail\n")
      expect(section).to include("FROM = forgejo@git.example.com\n")
      expect(section).not_to include('SMTP_ADDR')
    end

    it 'submits to the SMTP server with the login when a host is set' do
      model.attributes = { smtp_host: 'mail.example.com', smtp_user: 'forgejo', smtp_password: 'p+ss/w=rd' }
      section = mailer_section
      expect(section).to include("PROTOCOL = smtp+starttls\n")
      expect(section).to include("SMTP_ADDR = mail.example.com\n")
      expect(section).to include("SMTP_PORT = 587\n")
      expect(section).to include("USER = forgejo\n")
      expect(section).to include("PASSWD = `p+ss/w=rd`\n")
      expect(section).to include("FROM = forgejo@git.example.com\n")
      expect(section).not_to include('sendmail')
    end

    it 'writes no mailer settings when mail is off' do
      model.mailer_enabled = false
      section = mailer_section
      expect(section).to include("ENABLED = false\n")
      expect(section).not_to include('PROTOCOL')
    end
  end

  describe 'service section' do
    def service_section
      render template: 'cloud_model/guest/etc/forgejo/app_ini', locals: { guest: guest, model: model }
      rendered[/^\[service\]\n.*?(?=^\[)/m]
    end

    it 'requires signing in by default' do
      expect(service_section).to include("REQUIRE_SIGNIN_VIEW = true\n")
    end

    it 'shows public content to anonymous visitors when switched off' do
      model.require_signin_view = false
      expect(service_section).to include("REQUIRE_SIGNIN_VIEW = false\n")
    end
  end
end
