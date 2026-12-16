require 'spec_helper'
require 'tmpdir'
require 'socket'
require 'open3'

# Runs the script of the guest for real, against a directory served from
# this process and files in a temporary directory.
RSpec.describe 'cloud_model/guest/usr/local/sbin/mail-directory-sync', type: :view do
  # found by walking PATH: `command` is a shell builtin and no program everywhere
  python = ENV['PATH'].to_s.split(File::PATH_SEPARATOR).map { |dir| File.join(dir, 'python3') }.detect { |file| File.executable?(file) }

  before(:all) do
    # The examples get copies of these variables, so what they change
    # has to live inside an object the server thread shares with them.
    @state = { export: nil }
    state = @state
    @server = TCPServer.new('127.0.0.1', 0)
    @port = @server.addr[1]
    @thread = Thread.new do
      loop do
        client = @server.accept
        headers = []
        while (line = client.gets) && line != "\r\n" do headers << line.chomp end
        status, body =
          if !headers.include?('Authorization: Bearer s3cret') then [401, '']
          elsif state[:export].nil? then [500, '']
          else [200, state[:export].is_a?(String) ? state[:export] : state[:export].to_json]
          end
        client.write "HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}"
        client.close
      rescue IOError, Errno::EBADF
        break
      rescue StandardError
        next
      end
    end
  end

  after(:all) do
    @server.close
    @thread.join(2)
  end

  let(:dir) { Dir.mktmpdir }
  let(:script) do
    render template: 'cloud_model/guest/usr/local/sbin/mail-directory-sync'
    File.write("#{dir}/sync.py", rendered)
    "#{dir}/sync.py"
  end
  let(:export) do
    {
      version: 1,
      mailboxes: [
        { address: 'ada@example.com', owners: ['Ada.L@login.example'], addresses: ['a.lovelace@example.com', 'ada@elsewhere.example'] },
        { address: 'team@example.com', owners: ['grace@login.example', 'team@example.com'], addresses: [] }
      ],
      aliases: [{ address: 'info@example.com', targets: ['ada@example.com', 'someone@elsewhere.example'] }]
    }
  end

  before do
    skip 'python3 is not installed' unless python
    %w[base state postfix].each { |sub| Dir.mkdir "#{dir}/#{sub}" }
    File.write "#{dir}/token", "s3cret\n"
    File.write "#{dir}/base/users", "fixed@example.com:{PBKDF2}hash:5000:5000::/var/vmail/example.com/fixed::\n"
    File.write "#{dir}/base/vmailbox", "# The addresses that have a mailbox.\nfixed@example.com OK\n"
    File.write "#{dir}/base/virtual", "# Alias and where its mail goes.\npostmaster@example.com fixed@example.com\n"
    File.write "#{dir}/base/sender_login", "# Sender address and the mailboxes that may send under it.\nfixed@example.com fixed@example.com\npostmaster@example.com fixed@example.com\n"
    File.write "#{dir}/config.json", {
      url: "http://127.0.0.1:#{@port}/export", token_file: "#{dir}/token", domains: %w[example.com], uid: 5000,
      vmail_dir: '/var/vmail', base_dir: "#{dir}/base", state_dir: "#{dir}/state", users_file: "#{dir}/users",
      postfix_dir: "#{dir}/postfix", postmap: nil, timeout: 5, guard_from: 4
    }.to_json
    @state[:export] = export
  end

  after { FileUtils.remove_entry dir }

  define_method(:python) { python }

  def run_sync
    out, status = Open3.capture2e(python, script, "#{dir}/config.json")
    [out, status.exitstatus]
  end

  def lines name
    File.read("#{dir}/#{name}").lines.map(&:chomp)
  end

  it 'adds the mailboxes with a line per owner that leads the login into the mailbox' do
    out, status = run_sync
    expect(status).to eq(0), out
    expect(lines('users')).to eq [
      'fixed@example.com:{PBKDF2}hash:5000:5000::/var/vmail/example.com/fixed::',
      'ada@example.com:{CRYPT}*:5000:5000::/var/vmail/example.com/ada::',
      'ada.l@login.example:{CRYPT}*:5000:5000::/var/vmail/example.com/ada::userdb_user=ada@example.com userdb_home=/var/vmail/example.com/ada',
      'team@example.com:{CRYPT}*:5000:5000::/var/vmail/example.com/team::',
      'grace@login.example:{CRYPT}*:5000:5000::/var/vmail/example.com/team::userdb_user=team@example.com userdb_home=/var/vmail/example.com/team'
    ]
    expect(File.stat("#{dir}/users").mode & 0777).to eq 0640
  end

  it 'writes the tables: mailboxes, further addresses and aliases of its own domains, and who may send as what' do
    out, = run_sync
    expect(lines('postfix/vmailbox')).to eq ['# The addresses that have a mailbox.', 'fixed@example.com OK', 'ada@example.com OK', 'team@example.com OK']
    expect(lines('postfix/virtual')).to eq [
      '# Alias and where its mail goes.', 'postmaster@example.com fixed@example.com',
      'a.lovelace@example.com ada@example.com', 'info@example.com ada@example.com, someone@elsewhere.example'
    ]
    expect(lines('postfix/sender_login')).to include(
      'fixed@example.com fixed@example.com', 'postmaster@example.com fixed@example.com',
      'ada@example.com ada@example.com, ada.l@login.example', 'a.lovelace@example.com ada@example.com, ada.l@login.example',
      'team@example.com team@example.com, grace@login.example'
    )
    expect(out).to include "left out: address of ada@example.com 'ada@elsewhere.example': not an address of this server"
  end

  it 'never lets the directory take an address of the fixed lists or write something that is no address' do
    @state[:export] = { version: 1, mailboxes: [
      { address: 'fixed@example.com', owners: ['eve@login.example'], addresses: [] },
      { address: "eve@example.com\nroot@example.com OK", owners: ['eve@login.example'], addresses: [] },
      { address: 'eve@example.com', owners: ['fixed@example.com', 'eve@login.example:x'], addresses: ['postmaster@example.com'] }
    ], aliases: [{ address: 'list@example.com', targets: ["a@example.com\nb"] }] }
    out, status = run_sync
    expect(status).to eq(0), out
    expect(lines('users')).to eq [
      'fixed@example.com:{PBKDF2}hash:5000:5000::/var/vmail/example.com/fixed::',
      'eve@example.com:{CRYPT}*:5000:5000::/var/vmail/example.com/eve::'
    ]
    expect(lines('postfix/virtual')).to eq ['# Alias and where its mail goes.', 'postmaster@example.com fixed@example.com']
    expect(out).to include 'mailbox fixed@example.com: in use already', 'owner fixed@example.com of eve@example.com: is a login already', 'alias list@example.com: leads nowhere'
  end

  it 'keeps the last good copy when the directory does not answer' do
    run_sync
    @state[:export] = nil
    File.delete "#{dir}/users"
    out, status = run_sync
    expect(status).to eq(2), out
    expect(lines('users').size).to eq 5
    expect(out).to include 'directory not taken', 'last good directory: 2 mailboxes, 1 aliases'
  end

  it 'leaves the fixed lists alone when there is neither a directory nor a copy' do
    @state[:export] = 'not json'
    out, status = run_sync
    expect(status).to eq(1), out
    expect(File.exist?("#{dir}/users")).to eq false
  end

  it 'refuses an export that lost more than half of its entries, until told to accept it' do
    @state[:export] = { version: 1, mailboxes: (1..6).map { |n| { address: "box#{n}@example.com", owners: ["p#{n}@login.example"], addresses: [] } }, aliases: [] }
    run_sync
    @state[:export] = { version: 1, mailboxes: [{ address: 'box1@example.com', owners: ['p1@login.example'], addresses: [] }], aliases: [] }
    out, status = run_sync
    expect(status).to eq(2), out
    expect(out).to include 'export has 1 entries, the last one had 6: refused'
    expect(lines('postfix/vmailbox').size).to eq 8

    FileUtils.touch "#{dir}/state/accept-next"
    out, status = run_sync
    expect(status).to eq(0), out
    expect(lines('postfix/vmailbox').size).to eq 3
    expect(File.exist?("#{dir}/state/accept-next")).to eq false
  end

  it 'refuses a wrong token like a directory that is down' do
    File.write "#{dir}/token", "wrong\n"
    out, status = run_sync
    expect(status).to eq(1), out
    expect(out).to include 'directory not taken'
  end
end
