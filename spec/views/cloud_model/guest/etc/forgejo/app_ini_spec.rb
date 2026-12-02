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
end
