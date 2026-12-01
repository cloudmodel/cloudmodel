require 'spec_helper'
require 'open3'

# The rendered update script runs here for real, against stubs for curl, gpg,
# dpkg and systemctl on the PATH: release list, downloads, signature,
# restart and health check are what the stubs answer.
RSpec.describe 'cloud_model/guest/usr/local/sbin/release_update', type: :view do
  let(:fingerprint) { 'EB114F5E6C0DC2BCDD183550A4B61A2DC5923710' }
  let(:releases) { %w(17.0.2 15.0.12 16.0.7 17.0.1 15.0.11 15.0.10) }

  around do |example|
    Dir.mktmpdir do |dir|
      @dir = dir
      example.run
    end
  end

  def spec_hash health_url: 'http://127.0.0.1:3000/api/healthz'
    {
      name: 'forgejo', binary: "#{@dir}/bin/forgejo", line: '15.0',
      releases_url: 'https://codeberg.org/api/v1/repos/forgejo/forgejo/releases',
      download_url: 'https://codeberg.org/forgejo/forgejo/releases/download',
      fingerprint: fingerprint, unit: 'forgejo', health_url: health_url
    }
  end

  def stub name, body
    File.write "#{@dir}/stubs/#{name}", "#!/bin/sh\n#{body}"
    File.chmod 0755, "#{@dir}/stubs/#{name}"
  end

  def fake_binary path, version
    FileUtils.mkdir_p File.dirname(path)
    File.write path, "#!/bin/sh\necho \"Forgejo version #{version}+gitea-1.22.0 built with GNU Make\"\n"
    File.chmod 0755, path
  end

  def installed_version
    `#{@dir}/bin/forgejo --version`[/\d+\.\d+\.\d+/]
  end

  def run_script *args, health_url: 'http://127.0.0.1:3000/api/healthz', env: {}, overrides: {}
    render template: 'cloud_model/guest/usr/local/sbin/release_update', locals: { spec: spec_hash(health_url: health_url).merge(overrides) }
    File.write "#{@dir}/update", rendered
    FileUtils.mkdir_p "#{@dir}/stubs"
    File.write "#{@dir}/releases.json", releases.map { |v| { tag_name: "v#{v}", draft: false, prerelease: false } }.to_json
    stub 'curl', <<~SH
      out=""; url=""
      while [ $# -gt 0 ]; do
        case "$1" in
          -o) out="$2"; shift 2 ;;
          --retry|--retry-delay|--max-time) shift 2 ;;
          -*) shift ;;
          *) url="$1"; shift ;;
        esac
      done
      echo "$url" >> "$STUB_LOG"
      case "$url" in
        *"/releases?"*) cat "$RELEASES_JSON" ;;
        *.asc) echo signature > "$out" ;;
        *by-fingerprint*) echo key ;;
        *healthz*) exit "${HEALTH_EXIT:-0}" ;;
        *) version=$(echo "$url" | sed -E 's#.*/v([0-9.]+)/.*#\\1#')
           printf '#!/bin/sh\\necho "Forgejo version %s+gitea-1.22.0"\\n' "$version" > "$out" ;;
      esac
    SH
    stub 'gpg', <<~SH
      case " $* " in
        *" --verify "*) [ -n "${GPG_FPR:-}" ] && echo "[GNUPG:] VALIDSIG 0123ABCD 2026-11-18 1763424000 0 4 0 22 10 00 $GPG_FPR" ;;
        *) cat > /dev/null ;;
      esac
      exit 0
    SH
    stub 'gpgconf', 'exit 0'
    stub 'dpkg', 'echo arm64'
    stub 'systemctl', 'echo "$*" >> "$SYSTEMCTL_LOG"; exit 0'

    environment = {
      'PATH' => "#{@dir}/stubs:#{ENV['PATH']}",
      'STUB_LOG' => "#{@dir}/curl.log", 'SYSTEMCTL_LOG' => "#{@dir}/systemctl.log",
      'RELEASES_JSON' => "#{@dir}/releases.json", 'STATE_DIR' => "#{@dir}/state",
      'GPG_FPR' => fingerprint, 'HEALTH_DELAY' => '0', 'HEALTH_TRIES' => '3'
    }.merge(env)
    out, status = Open3.capture2e(environment, 'sh', "#{@dir}/update", *args)
    [out, status.success?]
  end

  def systemctl_calls
    File.exist?("#{@dir}/systemctl.log") ? File.read("#{@dir}/systemctl.log").lines.map(&:strip) : []
  end

  it 'is valid sh' do
    render template: 'cloud_model/guest/usr/local/sbin/release_update', locals: { spec: spec_hash }
    File.write "#{@dir}/update", rendered
    expect(system('sh', '-n', "#{@dir}/update")).to be true
  end

  it 'leaves the newest release of the line alone' do
    fake_binary "#{@dir}/bin/forgejo", '15.0.12'
    out, ok = run_script
    expect(ok).to be true
    expect(out).to include '15.0.12 is the newest release of line 15.0'
    expect(File.read("#{@dir}/curl.log")).not_to include 'download'
  end

  it 'installs the newest patch of its own line on deploy, without touching the service' do
    fake_binary "#{@dir}/bin/forgejo", '15.0.10'
    out, ok = run_script '--install-only'
    expect(ok).to be true
    expect(out).to include 'installed 15.0.12 (was 15.0.10)'
    expect(installed_version).to eq '15.0.12'
    expect(File.read("#{@dir}/curl.log")).to include 'download/v15.0.12/forgejo-15.0.12-linux-arm64'
    expect(systemctl_calls).to be_empty
  end

  it 'restarts and checks the service at night' do
    fake_binary "#{@dir}/bin/forgejo", '15.0.11'
    out, ok = run_script
    expect(ok).to be true
    expect(out).to include 'forgejo runs on 15.0.12'
    expect(systemctl_calls).to eq ['is-active --quiet forgejo', 'restart forgejo']
    expect(File.read("#{@dir}/curl.log")).to include 'http://127.0.0.1:3000/api/healthz'
  end

  it 'goes back to the old binary when the service does not come up, and does not retry that release' do
    fake_binary "#{@dir}/bin/forgejo", '15.0.11'
    out, ok = run_script env: { 'HEALTH_EXIT' => '7' }
    expect(ok).to be false
    expect(out).to include 'did not come up on 15.0.12, going back to 15.0.11'
    expect(installed_version).to eq '15.0.11'
    expect(systemctl_calls).to eq ['is-active --quiet forgejo', 'restart forgejo', 'restart forgejo']
    expect(File.read("#{@dir}/state/forgejo.failed").strip).to eq '15.0.12'

    out, ok = run_script
    expect(ok).to be true
    expect(out).to include '15.0.12 failed its check before'
    expect(installed_version).to eq '15.0.11'
  end

  it 'refuses a binary whose signature does not name the release key' do
    fake_binary "#{@dir}/bin/forgejo", '15.0.11'
    out, ok = run_script env: { 'GPG_FPR' => 'A' * 40 }
    expect(ok).to be false
    expect(out).to include 'does not verify against'
    expect(installed_version).to eq '15.0.11'
    expect(systemctl_calls).to be_empty
  end

  it 'only checks that a service without a health URL stays up' do
    fake_binary "#{@dir}/bin/forgejo", '15.0.11'
    out, ok = run_script health_url: nil
    expect(ok).to be true
    expect(systemctl_calls).to eq ['is-active --quiet forgejo', 'restart forgejo', 'is-active --quiet forgejo']
    expect(File.read("#{@dir}/curl.log")).not_to include 'healthz'
  end

  it 'fails when the release list has nothing for the line' do
    fake_binary "#{@dir}/bin/forgejo", '14.0.4'
    out, ok = run_script overrides: { line: '14.0' }
    expect(ok).to be false
    expect(out).to include 'no release of line 14.0'
  end
end
