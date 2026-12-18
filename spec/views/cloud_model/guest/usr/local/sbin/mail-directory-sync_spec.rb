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
      postfix_dir: "#{dir}/postfix", postmap: nil, timeout: 5, guard_from: 4,
      app_password_files: (1..3).map { |slot| "#{dir}/app-passwords.#{slot}" }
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

  describe 'app passwords' do
    def hash_of(seed)
      "{PBKDF2}$1$#{seed * 32}$100000$#{seed * 40}"
    end

    it 'puts the n-th password of a login into the n-th file, for the logins of the directory only' do
      @state[:export] = export.merge(app_passwords: [
        { login: 'Ada.L@login.example', hashes: [hash_of('a'), hash_of('b')] },
        { login: 'grace@login.example', hashes: [hash_of('c')] },
        { login: 'fixed@example.com', hashes: [hash_of('d')] },
        { login: 'stranger@login.example', hashes: [hash_of('e')] }
      ])

      out, status = run_sync

      expect(status).to eq(0), out
      expect(lines('app-passwords.1')).to eq ["ada.l@login.example:#{hash_of('a')}", "grace@login.example:#{hash_of('c')}"]
      expect(lines('app-passwords.2')).to eq ["ada.l@login.example:#{hash_of('b')}"]
      expect(lines('app-passwords.3')).to eq []
      expect(File.stat("#{dir}/app-passwords.1").mode & 0777).to eq 0640
      expect(out).to include "left out: app passwords of 'fixed@example.com': not a login of the directory"
      expect(out).to include '3 app passwords; changed: users, app passwords'
    end

    it 'takes nothing that is no hash and no more than it has files for, and logs no hash' do
      injected = "#{hash_of('f')}\nroot:{PLAIN}x"
      @state[:export] = export.merge(app_passwords: [
        { login: 'ada.l@login.example', hashes: ['{PLAIN}secret', injected, nil, hash_of('a'), hash_of('b'), hash_of('c'), hash_of('d')] }
      ])

      out, status = run_sync

      expect(status).to eq(0), out
      expect((1..3).flat_map { |slot| lines("app-passwords.#{slot}") }).to eq %w[a b c].map { |seed| "ada.l@login.example:#{hash_of(seed)}" }
      expect(out).to include 'app passwords of ada.l@login.example: 3 that are no hash', '1 more than the 3 this server takes'
      expect(out).not_to include 'PBKDF2', 'secret'
    end

    it 'empties the files when the passwords are gone, and keeps them from the last copy while the directory is down' do
      @state[:export] = export.merge(app_passwords: [{ login: 'grace@login.example', hashes: [hash_of('c')] }])
      run_sync
      expect(File.stat("#{dir}/state/last.json").mode & 0777).to eq 0600

      @state[:export] = nil
      File.delete "#{dir}/app-passwords.1"
      out, status = run_sync
      expect(status).to eq(2), out
      expect(lines('app-passwords.1')).to eq ["grace@login.example:#{hash_of('c')}"]

      @state[:export] = export
      run_sync
      expect(lines('app-passwords.1')).to eq []
    end
  end

  describe 'shared mailboxes' do
    let(:vmail) { "#{dir}/vmail" }
    let(:team) { "#{vmail}/example.com/team/Maildir" }
    let(:shared_export) do
      {
        version: 1,
        mailboxes: [
          { address: 'team@example.com', owners: ['grace@login.example'], addresses: ['crew@example.com'],
            members: ['Ada.L@login.example', 'grace@login.example', 'stranger@login.example', 'fixed@example.com', 'not an address'] },
          { address: 'ada@example.com', owners: ['ada.l@login.example'], addresses: [] }
        ],
        aliases: []
      }
    end

    before do
      config = JSON.parse(File.read("#{dir}/config.json"))
      File.write "#{dir}/config.json", config.merge(vmail_dir: vmail, uid: Process.uid, shared_map_file: "#{dir}/shared-mailboxes").to_json
      @state[:export] = shared_export
    end

    it 'gives each member the rights of the mailbox, lists it for them, and lets them send as it' do
      out, status = run_sync

      expect(status).to eq(0), out
      expect(File.read("#{team}/dovecot-acl").lines.map(&:chomp)).to eq ['user=ada.l@login.example lrwstipekx', 'user=fixed@example.com lrwstipekx']
      expect(File.stat("#{team}/dovecot-acl").mode & 0777).to eq 0600
      expect(%w[cur new tmp].map { |sub| File.directory?("#{team}/#{sub}") }).to all(eq true)
      expect(lines('shared-mailboxes')).to eq ['shared/shared-boxes/user/ada.l@login.example/team@example.com', '1',
                                               'shared/shared-boxes/user/fixed@example.com/team@example.com', '1']
      expect(lines('postfix/sender_login')).to include 'team@example.com team@example.com, grace@login.example, ada.l@login.example, fixed@example.com',
                                                       'crew@example.com team@example.com, grace@login.example, ada.l@login.example, fixed@example.com',
                                                       'ada@example.com ada@example.com, ada.l@login.example'
      expect(out).to include 'member grace@login.example of team@example.com: opens it already',
                             'member stranger@login.example of team@example.com: has no mailbox of its own',
                             "member 'not an address' of team@example.com: not an address"
      expect(out).to include 'shared mailboxes'
      expect(File.exist?("#{vmail}/example.com/ada/Maildir")).to eq false
    end

    it 'gives no right that hands rights on' do
      run_sync
      expect(File.read("#{team}/dovecot-acl")).not_to match(/ \S*a\S*$/)
    end

    it 'takes a member out of every folder of the mailbox, also where a folder has rights of its own' do
      run_sync
      FileUtils.mkdir_p ["#{team}/.Trash", "#{team}/.Projects"]
      File.write "#{team}/.Trash/dovecot-acl", "user=ada.l@login.example akxeilprwts\n"

      @state[:export] = shared_export.merge(mailboxes: [shared_export[:mailboxes][0].merge(members: ['fixed@example.com']), shared_export[:mailboxes][1]])
      out, status = run_sync
      expect(status).to eq(0), out
      expect(File.read("#{team}/dovecot-acl")).to eq "user=fixed@example.com lrwstipekx\n"
      expect(File.read("#{team}/.Trash/dovecot-acl")).to eq "user=fixed@example.com lrwstipekx\n"
      expect(File.exist?("#{team}/.Projects/dovecot-acl")).to eq false

      @state[:export] = shared_export.merge(mailboxes: [shared_export[:mailboxes][0].merge(members: []), shared_export[:mailboxes][1]])
      out, status = run_sync
      expect(status).to eq(0), out
      expect(Dir.glob("#{team}/**/dovecot-acl", File::FNM_DOTMATCH)).to eq []
      expect(File.read("#{dir}/shared-mailboxes")).to eq ''
      expect(lines('postfix/sender_login')).to include 'team@example.com team@example.com, grace@login.example'
    end

    it 'writes nothing about them the second time' do
      run_sync
      out, status = run_sync
      expect(status).to eq(0), out
      expect(out).not_to include 'shared mailboxes'
    end

    describe 'whose rules a member changes' do
      let(:logins) { "#{dir}/rule-logins/sieve" }

      before do
        config = JSON.parse(File.read("#{dir}/config.json"))
        File.write "#{dir}/config.json", config.merge(rule_login_dir: logins).to_json
      end

      it 'get a file of their members, without a password in it' do
        out, status = run_sync

        expect(status).to eq(0), out
        expect(Dir.children(logins)).to eq ['team@example.com']
        expect(File.read("#{logins}/team@example.com").lines.map(&:chomp)).to eq ['ada.l@login.example:{CRYPT}*', 'fixed@example.com:{CRYPT}*']
        expect(File.stat("#{logins}/team@example.com").mode & 0777).to eq 0640
        expect(out).to include 'rule logins'
      end

      it 'lose a member, and the file with the last one' do
        run_sync
        @state[:export] = shared_export.merge(mailboxes: [shared_export[:mailboxes][0].merge(members: ['fixed@example.com']), shared_export[:mailboxes][1]])
        run_sync
        expect(File.read("#{logins}/team@example.com")).to eq "fixed@example.com:{CRYPT}*\n"

        @state[:export] = shared_export.merge(mailboxes: [shared_export[:mailboxes][0].merge(members: []), shared_export[:mailboxes][1]])
        out, status = run_sync
        expect(status).to eq(0), out
        expect(Dir.children(logins)).to eq []
      end

      it 'lose the file with the mailbox, and say nothing the second time' do
        run_sync
        out, = run_sync
        expect(out).not_to include 'rule logins'

        @state[:export] = shared_export.merge(mailboxes: [shared_export[:mailboxes][1]])
        File.write "#{dir}/state/accept-next", ''
        out, status = run_sync
        expect(status).to eq(0), out
        expect(Dir.children(logins)).to eq []
      end
    end

    it 'writes no such files where the settings name no place for them' do
      out, status = run_sync
      expect(status).to eq(0), out
      expect(File.exist?("#{dir}/rule-logins")).to eq false
      expect(out).not_to include 'rule logins'
    end

    it 'does without it where the settings name no list' do
      config = JSON.parse(File.read("#{dir}/config.json"))
      File.write "#{dir}/config.json", config.except('shared_map_file').to_json
      out, status = run_sync
      expect(status).to eq(0), out
      expect(File.exist?("#{vmail}")).to eq false
    end
  end

  describe 'the size of a mailbox' do
    def with_quota(on)
      config = JSON.parse(File.read("#{dir}/config.json")).merge('quota' => on)
      File.write "#{dir}/config.json", config.to_json
    end

    before do
      @state[:export] = export.merge(mailboxes: [
        export[:mailboxes][0].merge(quota: 5 * (2**30)),
        export[:mailboxes][1].merge(quota: 0),
        { address: 'odd@example.com', owners: ['odd@login.example'], quota: '5G' },
        { address: 'neg@example.com', owners: [], quota: -1 },
        { address: 'plain@example.com', owners: [] }
      ])
    end

    it 'is written on the line of the mailbox and on the line of every owner, since each of them is a way in' do
      with_quota(true)
      out, status = run_sync
      expect(status).to eq(0), out

      users = lines('users')
      expect(users).to include("ada@example.com:{CRYPT}*:5000:5000::/var/vmail/example.com/ada::userdb_quota_storage_size=#{5 * (2**30)}")
      expect(users).to include("ada.l@login.example:{CRYPT}*:5000:5000::/var/vmail/example.com/ada::userdb_user=ada@example.com userdb_home=/var/vmail/example.com/ada userdb_quota_storage_size=#{5 * (2**30)}")
      # nought is no limit, said out loud
      expect(users).to include('team@example.com:{CRYPT}*:5000:5000::/var/vmail/example.com/team::userdb_quota_storage_size=0')
      expect(users).to include('grace@login.example:{CRYPT}*:5000:5000::/var/vmail/example.com/team::userdb_user=team@example.com userdb_home=/var/vmail/example.com/team userdb_quota_storage_size=0')
    end

    it 'is the one of the server where the directory names none or names nonsense' do
      with_quota(true)
      out, status = run_sync
      expect(status).to eq(0), out

      users = lines('users')
      expect(users).to include('plain@example.com:{CRYPT}*:5000:5000::/var/vmail/example.com/plain::')
      expect(users).to include('odd@example.com:{CRYPT}*:5000:5000::/var/vmail/example.com/odd::')
      expect(users).to include('neg@example.com:{CRYPT}*:5000:5000::/var/vmail/example.com/neg::')
      expect(out).to match(/quota .* of odd@example.com: not a size/)
    end

    it 'is left out where the server counts no sizes: Dovecot would not know the word' do
      with_quota(false)
      out, status = run_sync
      expect(status).to eq(0), out

      expect(File.read("#{dir}/users")).not_to include('quota')
    end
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
