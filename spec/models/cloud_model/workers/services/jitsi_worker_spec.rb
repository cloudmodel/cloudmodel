# encoding: UTF-8

require 'spec_helper'
require 'tmpdir'

describe CloudModel::Workers::Services::JitsiWorker do
  let(:host) {double CloudModel::Host}
  let(:guest) {double CloudModel::Guest, host: host, services: []}
  let(:lxc) {double CloudModel::LxdContainer, guest: guest}
  let(:model) {CloudModel::Services::Jitsi.new}
  subject {CloudModel::Workers::Services::JitsiWorker.new lxc, model}

  describe 'write_config' do
    before do
      allow(guest).to receive(:deploy_path).and_return('/var/lib/lxc/test/rootfs')
      allow(subject).to receive(:comment_sub_step)
      allow(subject).to receive(:chroot!)
      allow(guest).to receive(:external_address).and_return(nil)
      allow(guest).to receive(:private_address).and_return('10.0.0.7')
    end

    context 'when the guest has no external hostname yet' do
      before { allow(guest).to receive(:external_hostname).and_return(nil) }

      it 'brands the UI and dedupes nginx, skipping the domain re-point' do
        expect(subject).to receive(:comment_sub_step).with('Brand jitsi UI')
        expect(subject).to receive(:chroot!).at_least(:once) # dedupe
        expect { subject.write_config }.not_to raise_error
      end
    end

    context 'when the guest has a real external hostname' do
      before { allow(guest).to receive(:external_hostname).and_return('meet.example.com') }

      it 're-points the stack from the build placeholder to the guest hostname' do
        expect(subject).to receive(:comment_sub_step).with(/Re-point jitsi/)
        # rename per-host files + rewrite references + regenerate certs (+ dedupe)
        expect(subject).to receive(:chroot!).at_least(3).times
        expect { subject.write_config }.not_to raise_error
      end
    end
  end

  describe 'OIDC login, lobby and NAT mapping' do
    let(:commands) { [] }
    let(:uploads) { {} }
    # The scripts with shell escapes taken out (shellescaped words)
    def plain(script) = script.gsub(/\\(.)/m, '\\1')

    before do
      allow(guest).to receive(:deploy_path).and_return('/var/lib/lxc/test/rootfs')
      allow(guest).to receive(:external_hostname).and_return('meet.example.com')
      allow(guest).to receive(:external_address).and_return('198.51.100.7')
      allow(guest).to receive(:private_address).and_return('10.0.0.7')
      allow(subject).to receive(:comment_sub_step)
      allow(subject).to receive(:chroot!) { |_dir, cmd, _msg| commands << cmd }
      allow(subject).to receive(:upload_to_guest) { |content, file, _perm| uploads[file] = content }
      allow(subject).to receive(:render_to_guest) { |template, file, *_rest| uploads[file] = template }
    end

    context 'with OIDC login' do
      before do
        model.oidc_auto_discovery_url = 'https://id.example.com/.well-known/openid-configuration'
        model.oidc_client_id = 'meet-client'
        model.oidc_client_secret = 's3cret'
      end

      it 'switches the main vhost to tokens and jicofo to JWT instead of XMPP accounts' do
        model.admin_user = 'admin'
        model.admin_password = 'pw'
        subject.write_config
        script = commands.join("\n")
        expect(script).to include 'authentication = "token"'
        expect(script).to include 'type: JWT'
        expect(script).not_to include 'type: XMPP'
        expect(script).not_to include 'prosodyctl register admin'
        expect(script).to include 'VirtualHost "guest.meet.example.com"'
      end

      it 'shares one fresh secret between prosody and the relying party' do
        subject.write_config
        config = JSON.parse uploads['/etc/jitsi/oidc/config.json']
        expect(config['app_secret']).to match(/\A\h{64}\z/)
        expect(commands.join("\n")).to include %Q(app_secret = "#{config['app_secret']}")
        expect(config).to include(
          'public_url' => 'https://meet.example.com',
          'domain' => 'meet.example.com',
          'discovery_url' => 'https://id.example.com/.well-known/openid-configuration',
          'client_id' => 'meet-client',
          'client_secret' => 's3cret',
          'port' => CloudModel::Services::Jitsi::OIDC_ADAPTER_PORT
        )
      end

      it 'hands sed escaped newlines, never literal ones (a literal newline ends the sed command)' do
        model.lobby_autostart = true
        subject.write_config
        sed_programs = commands.join("\n").scan(/sed -i (?:-E )?'([^']*)'/).flatten
        expect(sed_programs).not_to be_empty
        sed_programs.each { |program| expect(program).not_to include "\n" }
        expect(commands.join("\n")).to include 'app_id = "cloudmodel-oidc"\n    app_secret'
        expect(commands.join("\n")).to include '0,/^\s*location = \/http-bind/'
      end

      it 'points config.js at the relying party and puts it behind the jitsi site' do
        subject.write_config
        script = plain commands.join("\n")
        expect(script).to include "config.tokenAuthUrl = 'https://meet.example.com/oidc/auth?room={room}';"
        expect(script).to include "proxy_pass http://127.0.0.1:#{CloudModel::Services::Jitsi::OIDC_ADAPTER_PORT};"
        expect(uploads['/usr/local/lib/jitsi-oidc/jitsi_oidc.py']).to eq '/cloud_model/guest/usr/local/lib/jitsi-oidc/jitsi_oidc.py'
      end

      it 'lets the logged-in hosts pass the lobby, guests still wait' do
        model.lobby_autostart = true
        subject.write_config
        script = commands.join("\n")
        expect(script).to include %q(sed -i '/^\s*lobby_muc = "lobby.meet.example.com"/a\    muc_lobby_whitelist = { "meet.example.com" }')
        expect(script).not_to include 'muc_lobby_whitelist = { "guest.meet.example.com" }'
      end

      it 'enables the relying party unit' do
        allow(host).to receive(:exec)
        allow(subject).to receive(:mkdir_p)
        allow(subject).to receive(:render_to_remote)
        expect(subject).to receive(:render_to_remote).with('/cloud_model/guest/etc/systemd/system/jitsi-oidc.service', '/var/lib/lxc/test/rootfs/etc/systemd/system/jitsi-oidc.service', 0644)
        expect(host).to receive(:exec).with('ln -sf /etc/systemd/system/jitsi-oidc.service /var/lib/lxc/test/rootfs/etc/systemd/system/multi-user.target.wants/')
        subject.auto_start
      end
    end

    context 'with a secure domain and no OIDC' do
      before { model.secure_domain = true }

      it 'keeps the XMPP accounts and renders no relying party' do
        subject.write_config
        script = commands.join("\n")
        expect(script).to include 'authentication = "internal_hashed"'
        expect(script).to include 'type: XMPP'
        expect(script).not_to include 'tokenAuthUrl'
        expect(uploads).not_to have_key '/etc/jitsi/oidc/config.json'
      end
    end

    it 'renders the lobby module and enables it only when asked' do
      subject.write_config
      expect(commands.join("\n")).not_to include 'lobby_autostart'
      model.lobby_autostart = true
      subject.write_config
      expect(commands.join("\n")).to include '"lobby_autostart";'
      expect(commands.join("\n")).to include '"persistent_lobby";'
      expect(uploads).to have_key '/usr/share/jitsi-meet/prosody-plugins/mod_lobby_autostart.lua'
      # open rooms have no authenticated hosts to let through
      expect(commands.join("\n")).not_to include 'muc_lobby_whitelist'
    end

    it 'serves background, palette and stylesheet through dynamic branding and plugin.head.html' do
      model.default_background = '#0c1216'
      model.background_svg = '<svg/>'
      model.custom_theme_json = '{"palette": {"action01": "#377584"}}'
      model.custom_css = 'body { color: red; }'
      model.watermark_svg = '<svg id="logo"/>'
      model.watermark_link = 'https://example.com'
      subject.write_config
      branding = JSON.parse uploads['/usr/share/jitsi-meet/static/branding.json']
      expect(branding).to eq(
        'backgroundColor' => '#0c1216',
        'backgroundImageUrl' => 'https://meet.example.com/images/background.svg',
        'customTheme' => {'palette' => {'action01' => '#377584'}},
        'logoImageUrl' => 'https://meet.example.com/images/watermark.svg',
        'logoClickUrl' => 'https://example.com'
      )
      expect(uploads['/usr/share/jitsi-meet/images/background.svg']).to eq '<svg/>'
      expect(uploads['/usr/share/jitsi-meet/static/theme.css']).to eq 'body { color: red; }'
      expect(uploads['/usr/share/jitsi-meet/plugin.head.html']).to match %r{\A<link rel="stylesheet" href="/static/theme.css\?v=\h{12}">\z}
      expect(plain(commands.join("\n"))).to include "config.dynamicBrandingUrl = 'https://meet.example.com/static/branding.json';"
    end

    it 'leaves the theme alone without theme fields' do
      subject.write_config
      expect(uploads.keys.grep(/branding|plugin.head|theme.css/)).to be_empty
      expect(commands.join("\n")).not_to include 'dynamicBrandingUrl'
    end

    it "links the nginx service's certificate even when that service is configured later" do
      allow(guest).to receive(:services).and_return([model, CloudModel::Services::Nginx.new(ssl_supported: true)])
      subject.write_config
      script = commands.join("\n")
      expect(script).to include 'ln -sf /etc/nginx/ssl/meet.example.com.crt /etc/jitsi/meet/meet.example.com.crt'
      expect(script).to include 'ln -sf /etc/nginx/ssl/meet.example.com.key /etc/jitsi/meet/meet.example.com.key'
      expect(script).not_to include '[ -f /etc/nginx/ssl/'
    end

    it 'keeps the package certificate without a TLS nginx service' do
      allow(guest).to receive(:services).and_return([model, CloudModel::Services::Nginx.new(ssl_supported: false)])
      subject.write_config
      expect(commands.join("\n")).not_to include 'ln -sf /etc/nginx/ssl/'
    end

    it 'maps the private address of the videobridge and coturn to the public one' do
      subject.write_config
      script = plain commands.join("\n")
      expect(script).to include 'local-address = "10.0.0.7", public-address = "198.51.100.7"'
      expect(script).to include 'external-ip=198.51.100.7/10.0.0.7'
    end

    it 'skips the NAT mapping without a public address' do
      allow(guest).to receive(:external_address).and_return(nil)
      subject.write_config
      expect(commands.join("\n")).not_to include 'static-mappings'
    end

    it "keeps the package's STUN server unless asked" do
      subject.write_config
      expect(commands.join("\n")).not_to include 'stun:'
    end

    context 'with the own STUN server' do
      let(:model) { CloudModel::Services::Jitsi.new own_stun_server: true, stun_port: 3479 }

      it "replaces the active p2p STUN entries of config.js with the guest's coturn and checks the result" do
        subject.write_config
        script = commands.find { |c| c.include? 'stun:' }
        expect(plain script).to include "{ urls: 'stun:meet.example.com:3479' },"
        expect(script).to match %r{^sed -i -E .* /etc/jitsi/meet/meet\.example\.com-config\.js$}
        expect(script).to match %r{^grep -qF .* /etc/jitsi/meet/meet\.example\.com-config\.js$}
      end

      it 'rewrites a real config.js: the active entry changes, the commented example stays' do
        subject.write_config
        script = commands.find { |c| c.include? 'stun:' }
        Dir.mktmpdir do |dir|
          file = File.join dir, 'config.js'
          File.write file, <<~JS
            var config = {
                p2p: {
                    stunServers: [

                        // { urls: 'stun:meet.example.com:3478' },
                        { urls: 'stun:meet-jit-si-turnrelay.jitsi.net:443' },
                    ],
                },
            };
          JS
          # GNU sed in the guest; BSD sed needs a suffix argument for -i
          local = script.gsub('/etc/jitsi/meet/meet.example.com-config.js', file)
          local = local.sub('sed -i -E', 'sed -i.bak -E') if RUBY_PLATFORM.include? 'darwin'
          expect(system('sh', '-ec', local)).to be true
          result = File.read file
          expect(result).to include "            { urls: 'stun:meet.example.com:3479' },"
          expect(result).to include "// { urls: 'stun:meet.example.com:3478' },"
          expect(result).not_to include 'jitsi.net'
        end
      end
    end
  end

  describe 'set_interface_value' do
    before { allow(guest).to receive(:deploy_path).and_return('/var/lib/lxc/test/rootfs') }

    # What bash makes of a double-quoted word (\\ \" \$ \` are the escapes it honours)
    def bash_dq(str) = str.gsub(/\\([\\"$`])/) { $1 }
    # What GNU sed puts into the output for a replacement text (\\, \&, \| → literal)
    def sed_replacement(str) = str.gsub(/\\([\\&|])/) { $1 }

    it 'escapes for the JS string, the sed replacement and the shell layer the program passes through' do
      command = nil
      expect(subject).to receive(:chroot!) { |_dir, cmd, _msg| command = cmd }
      subject.send :set_interface_value, 'PROVIDER_NAME', "Meet & Greet | Co \\ Ltd's $HOME"

      program = command[/sed -i "(.*)" \/usr\/share\/jitsi-meet\/interface_config.js\z/, 1]
      replacement = bash_dq(program)[%r{\|    PROVIDER_NAME: '(.*)',\|\z}, 1]
      # a literal backslash is `\\` in the JS string, the quote `\'`
      expect(sed_replacement(replacement)).to eq "Meet & Greet | Co \\\\ Ltd\\'s $HOME"
    end

    it 'keeps a multi-line value on one line' do
      expect(subject).to receive(:chroot!).with(anything, /PROVIDER_NAME: 'one two',/, anything)
      subject.send :set_interface_value, 'PROVIDER_NAME', "one\ntwo"
    end
  end

  describe 'service_name' do
    it 'should return jitsi' do
      expect(subject.service_name).to eq 'jitsi'
    end
  end

  describe 'auto_restart' do
    it 'should return true' do
      expect(subject.auto_restart).to eq true
    end
  end

  describe 'auto_start' do
    before do
      allow(guest).to receive(:deploy_path).and_return('/var/lib/lxc/test/rootfs')
      allow(host).to receive(:exec)
      allow(host).to receive(:exec!)
      allow(subject).to receive(:comment_sub_step)
      allow(subject).to receive(:mkdir_p)
      allow(subject).to receive(:render_to_remote)
    end

    it 'should call super to add service to runlevel default' do
      expect(host).to receive(:exec).with("ln -sf /lib/systemd/system/jitsi.service /var/lib/lxc/test/rootfs/etc/systemd/system/multi-user.target.wants/")
      subject.auto_start
    end

    it 'should write the restart drop-in since auto_restart is true' do
      expect(subject).to receive(:mkdir_p).with('/var/lib/lxc/test/rootfs/etc/systemd/system/jitsi.service.d')
      expect(subject).to receive(:render_to_remote).with("/cloud_model/support/etc/systemd/unit.d/restart.conf", "/var/lib/lxc/test/rootfs/etc/systemd/system/jitsi.service.d/restart.conf", 644)
      subject.auto_start
    end
  end
end
