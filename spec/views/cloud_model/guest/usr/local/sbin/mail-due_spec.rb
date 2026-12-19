require 'spec_helper'
require 'tmpdir'
require 'open3'
require 'json'
require 'digest'

# Runs the script of the guest for real, against a doveadm that keeps its
# mailboxes in a JSON file and answers in the form of the real one
# (checked on a Dovecot 2.4.1: "text=" framing of the flow formatter,
# tables with a head line, a user column with -A), and against stand-ins
# for the programs that take a mail and that say who may send under an
# address.
RSpec.describe 'cloud_model/guest/usr/local/sbin/mail-due', type: :view do
  python = ENV['PATH'].to_s.split(File::PATH_SEPARATOR).map { |dir| File.join(dir, 'python3') }.detect { |file| File.executable?(file) }

  define_method(:python) { python }

  doveadm = <<~'PY'.freeze
    import json, sys, time
    path = sys.argv[1]
    args = sys.argv[2:]
    state = json.load(open(path))
    state.setdefault('calls', []).append(args)
    tab = flow = False
    while args and args[0] == '-f':
        tab, flow, args = args[1] == 'tab', args[1] == 'flow', args[2:]
    def done(code=0):
        json.dump(state, open(path, 'w'))
        sys.exit(code)
    def same(owner):
        # a mailbox that is reached by a second name
        return state['users'][owner['same']] if 'same' in owner else owner
    def user():
        return same(state['users'][args[args.index('-u') + 1]])
    def box(owner, name):
        return owner['folders'].setdefault(name, {'uidnext': 1, 'mails': []}) if name in ('INBOX', 'Sent', 'Drafts') else owner['folders'].get(name)
    def header(mail, name):
        for line in mail['text'].split('\n\n')[0].split('\n'):
            if line.lower().startswith(name + ':'):
                return line.split(':', 1)[1].strip()
        return ''
    def field(mail, name):
        if name.startswith('hdr.'):
            return header(mail, name[4:])
        return {'flags': ' '.join(mail['flags']), 'uid': str(mail['uid']), 'guid': mail.get('guid', 'guid-0000-%d' % mail['uid']),
                'size.physical': str(len(mail['text'].encode()))}[name]
    def uids(spec):
        if spec.endswith(':*'):
            return lambda uid: uid >= int(spec[:-2])
        return lambda uid: uid == int(spec)
    command = args[0]
    if command == 'mailbox' and args[1] == 'metadata' and args[2] == 'list':
        print('Username\tkey')
        folder, prefix = args[-2], args[-1]
        for name, owner in state['users'].items():
            for key in owner.get('metadata', {}).get(folder, {}):
                if key.startswith(prefix + '/'):
                    print('%s\t%s' % (name, key[len(prefix):]))
        done(68)
    if command == 'mailbox' and args[1] == 'metadata' and args[2] == 'get':
        value = user().get('metadata', {}).get(args[-2], {}).get(args[-1])
        print('value')
        if value is not None:
            print(value)
        done()
    if command == 'mailbox' and args[1] == 'metadata' and args[2] == 'unset':
        user().get('metadata', {}).get(args[-2], {}).pop(args[-1], None)
        done()
    if command == 'mailbox' and args[1] == 'status':
        print('mailbox\tuidnext')
        print('%s\t%d' % (args[-1], box(user(), args[-1])['uidnext']))
        done()
    if command == 'fetch' and '-A' in args:
        fields = args[2].split()
        print('Username\t' + '\t'.join(fields))
        folder = args[args.index('mailbox') + 1]
        age = int(args[-1].replace('secs', '')) if args[-2] == 'savedbefore' else None
        for name, owner in state['users'].items():
            for mail in (same(owner)['folders'].get(folder) or {'mails': []})['mails']:
                if age is None or mail['saved'] < time.time() - age:
                    print('\t'.join([name] + [field(mail, one) for one in fields]).rstrip('\t'))
        done(68)
    if command == 'fetch':
        fields = args[3]
        folder = box(user(), args[args.index('mailbox') + 1])
        wanted = uids(args[args.index('uid', 4) + 1])
        mails = [mail for mail in (folder or {'mails': []})['mails'] if wanted(mail['uid'])]
        if 'savedbefore' in args:
            mails = [mail for mail in mails if mail['saved'] < time.time() - int(args[-1].replace('secs', ''))]
        if fields == 'text':
            for mail in mails:
                sys.stdout.write('text=' + mail['text'] + '\n')
        else:
            print(fields.replace(' ', '\t'))
            for mail in mails:
                print('\t'.join(field(mail, one) for one in fields.split()))
        done()
    if command == 'save':
        owner = user()
        if owner.get('full'):
            done(73)
        text = sys.stdin.read()
        target = args[args.index('-m') + 1]
        if state.get('die_after_save'):
            folder = box(owner, 'INBOX')
            folder['mails'].append({'uid': folder['uidnext'], 'flags': ['\\Recent'], 'text': text, 'saved': time.time()})
            folder['uidnext'] += 1
            json.dump(state, open(path, 'w'))
            import os, signal
            os.kill(os.getppid(), signal.SIGKILL)
            sys.exit(0)
        folder = box(owner, target)
        folder['mails'].append({'uid': folder['uidnext'], 'flags': ['\\Recent'], 'text': text, 'saved': time.time()})
        folder['uidnext'] += 1
        done()
    if command == 'move':
        owner = user()
        source = box(owner, args[args.index('mailbox') + 1])
        target = box(owner, args[3])
        for mail in [mail for mail in source['mails'] if mail['uid'] == int(args[-1])]:
            source['mails'].remove(mail)
            target['mails'].append(dict(mail, uid=target['uidnext']))
            target['uidnext'] += 1
        done()
    if command == 'flags' and args[1] == 'add':
        folder = box(user(), args[args.index('mailbox') + 1])
        for mail in folder['mails']:
            if mail['uid'] == int(args[-1]):
                mail['flags'] = sorted(set(mail['flags']) | set(args[4].split()))
        done()
    if command == 'expunge':
        folder = box(user(), args[args.index('mailbox') + 1])
        folder['mails'] = [mail for mail in folder['mails'] if mail['uid'] != int(args[-1])]
        done()
    sys.stderr.write('unknown: %r\n' % args)
    done(64)
  PY

  define_method(:doveadm_source) { doveadm }

  # takes a mail like sendmail: keeps what it was given, or refuses, or kills
  # the script once it has the mail
  sendmail = <<~'PY'.freeze
    import json, os, signal, sys
    here, args = sys.argv[1], sys.argv[2:]
    text = sys.stdin.read()
    if os.path.exists(here + '/sendmail.refuses'):
        sys.exit(75)
    taken = json.load(open(here + '/taken.json')) if os.path.exists(here + '/taken.json') else []
    taken.append({'args': args, 'text': text})
    json.dump(taken, open(here + '/taken.json', 'w'))
    if os.path.exists(here + '/sendmail.kills'):
        os.kill(os.getppid(), signal.SIGKILL)
  PY

  # answers like "postmap -q <address> <map>": the logins of the address, or nothing and 1
  postmap = <<~'PY'.freeze
    import json, sys
    senders = json.load(open(sys.argv[1] + '/senders.json'))
    if sys.argv[2] != '-q' or sys.argv[4] != 'hash:/senders' or sys.argv[3] not in senders:
        sys.exit(1)
    print(senders[sys.argv[3]])
  PY

  define_method(:sendmail_source) { sendmail }
  define_method(:postmap_source) { postmap }

  let(:dir) { Dir.mktmpdir }
  let(:script) do
    render template: 'cloud_model/guest/usr/local/sbin/mail-due'
    File.write("#{dir}/due.py", rendered)
    "#{dir}/due.py"
  end
  # the settings for sending later; none: nothing is sent
  let(:sending) { nil }
  let(:past) { (Time.now.utc - 60).strftime('%Y-%m-%dT%H:%M:%SZ') }
  let(:future) { (Time.now.utc + 3600).strftime('%Y-%m-%dT%H:%M:%SZ') }
  let(:text) { "From: a@example.org\nSubject: later\n\nline one\n\nlast line without an end" }

  def mail(uid, text: self.text, flags: ['\\Seen'], age: 10)
    { uid: uid, flags: flags, text: text, saved: Time.now.to_f - age }
  end

  def run_due(users, extra = {})
    File.write("#{dir}/doveadm.py", doveadm_source)
    File.write("#{dir}/state.json", { users: users }.merge(extra).to_json)
    config = { doveadm: [python, "#{dir}/doveadm.py", "#{dir}/state.json"], folder: 'Snoozed', entry: '/private/vendor/cloudmodel/due', grace: 300 }
    config[:send] = sending if sending
    File.write("#{dir}/config.json", config.to_json)
    again
  end

  # one more run of the timer over what the last one left
  def again
    out, status = Open3.capture2e(python, script, "#{dir}/config.json")
    [out, status, JSON.parse(File.read("#{dir}/state.json"))]
  end

  def entry(uid) = "/private/vendor/cloudmodel/due/#{uid}"

  before { skip 'python3 is not installed' unless python }
  after { FileUtils.remove_entry(dir) }

  it 'puts a mail that is due back into the inbox: unread, byte for byte, with its other flags' do
    out, status, state = run_due(
      'ada@example.com' => { folders: { 'Snoozed' => { uidnext: 8, mails: [mail(7, flags: ['\\Seen', '\\Flagged', '$label1', '\\Recent'])] } },
                             metadata: { 'Snoozed' => { entry(7) => past } } }
    )
    ada = state['users']['ada@example.com']
    expect(status.exitstatus).to eq 0
    expect(out).to eq "mail-due: 1 back in the inbox, 0 not yet\n"
    expect(ada['folders']['Snoozed']['mails']).to be_empty
    expect(ada['folders']['INBOX']['mails'].map { |m| m['text'] }).to eq [text]
    expect(ada['folders']['INBOX']['mails'].first['flags']).to contain_exactly('\\Recent', '\\Flagged', '$label1')
    expect(ada['metadata']['Snoozed']).to be_empty
  end

  it 'leaves a mail whose time has not come, and says nothing' do
    out, status, state = run_due(
      'ada@example.com' => { folders: { 'Snoozed' => { uidnext: 8, mails: [mail(7, age: 9000)] } }, metadata: { 'Snoozed' => { entry(7) => future } } }
    )
    expect([out, status.exitstatus]).to eq ['', 0]
    expect(state['users']['ada@example.com']['folders']['Snoozed']['mails'].size).to eq 1
    expect(state['users']['ada@example.com']['metadata']['Snoozed']).to eq(entry(7) => future)
  end

  it 'brings back a mail without a time once it has been there for a while, and not before' do
    _, _, state = run_due('ada@example.com' => { folders: { 'Snoozed' => { uidnext: 3, mails: [mail(1, age: 400), mail(2, age: 20)] } } })
    ada = state['users']['ada@example.com']
    expect(ada['folders']['Snoozed']['mails'].map { |m| m['uid'] }).to eq [2]
    expect(ada['folders']['INBOX']['mails'].size).to eq 1
  end

  it 'takes a time nobody can read for due' do
    _, _, state = run_due(
      'ada@example.com' => { folders: { 'Snoozed' => { uidnext: 2, mails: [mail(1)] } }, metadata: { 'Snoozed' => { entry(1) => 'tomorrow; rm -rf /' } } }
    )
    expect(state['users']['ada@example.com']['folders']['INBOX']['mails'].size).to eq 1
  end

  it 'forgets the time of a mail that is no longer in the folder' do
    out, _, state = run_due('ada@example.com' => { folders: { 'Snoozed' => { uidnext: 9, mails: [] } }, metadata: { 'Snoozed' => { entry(4) => past } } })
    expect(state['users']['ada@example.com']['metadata']['Snoozed']).to be_empty
    expect(state['users']['ada@example.com']['folders']).not_to have_key('INBOX')
    expect(out).to include('1 back')
  end

  it 'leaves a mail of a full mailbox where it is, with its time, and fails so that it shows' do
    out, status, state = run_due(
      'ada@example.com' => { full: true, folders: { 'Snoozed' => { uidnext: 2, mails: [mail(1)] } }, metadata: { 'Snoozed' => { entry(1) => past } } },
      'bob@example.com' => { folders: { 'Snoozed' => { uidnext: 2, mails: [mail(1)] } }, metadata: { 'Snoozed' => { entry(1) => past } } }
    )
    expect(status.exitstatus).to eq 1
    expect(out).to eq "mail-due: 1 back in the inbox, 1 not yet\n"
    expect(state['users']['ada@example.com']['folders']['Snoozed']['mails'].size).to eq 1
    expect(state['users']['ada@example.com']['metadata']['Snoozed']).to eq(entry(1) => past)
    expect(state['users']['bob@example.com']['folders']['INBOX']['mails'].size).to eq 1
  end

  it 'loses no mail when it dies between saving and taking out: the mail is there twice at worst' do
    _, status, state = run_due(
      { 'ada@example.com' => { folders: { 'Snoozed' => { uidnext: 2, mails: [mail(1)] } }, metadata: { 'Snoozed' => { entry(1) => past } } } },
      die_after_save: true
    )
    ada = state['users']['ada@example.com']
    expect(status.success?).not_to be true
    expect(ada['folders']['INBOX']['mails'].size).to eq 1
    expect(ada['folders']['Snoozed']['mails'].size).to eq 1
  end

  it 'passes nothing but numbers and fixed words to doveadm beside user, folder and entry' do
    _, _, state = run_due(
      'ada@example.com' => { folders: { 'Snoozed' => { uidnext: 2, mails: [mail(1, flags: ['\\Flagged', 'bad;x(y)', '$ok'])] } },
                             metadata: { 'Snoozed' => { entry(1) => past, '/private/vendor/cloudmodel/due/1 OR ALL' => past } } }
    )
    calls = state['calls'].map { |call| call.join(' ') }
    expect(calls.grep(/OR ALL/).size).to eq 0
    expect(calls.grep(/flags add/)).to eq ['flags add -u ada@example.com \\Flagged $ok mailbox INBOX uid 1']
    expect(state['users']['ada@example.com']['folders']['INBOX']['mails'].size).to eq 1
  end

  it 'says nothing of a mail or an address' do
    out, = run_due('ada@example.com' => { folders: { 'Snoozed' => { uidnext: 2, mails: [mail(1)] } }, metadata: { 'Snoozed' => { entry(1) => past } } })
    expect(out).not_to include('ada', 'later', 'example')
  end

  describe 'mail to send later' do
    let(:settings) do
      { folder: 'Scheduled', header: 'X-Cloudmodel-Send-At', sent: 'Sent', drafts: 'Drafts', sendmail: [python, "#{dir}/sendmail.py", dir],
        sender_lookup: [python, "#{dir}/postmap.py", dir, "-q"], sender_map: 'hash:/senders', journal: "#{dir}/journal", overdue: 86_400,
        notice_from: 'postmaster@example.com', notify_header: 'X-Cloudmodel-Notify' }
    end
    let(:sending) { settings }
    let(:senders) { { 'ada@example.com' => 'ada@example.com, ada-login', 'team@example.com' => 'bob@example.com' } }

    before do
      File.write("#{dir}/sendmail.py", sendmail_source)
      File.write("#{dir}/postmap.py", postmap_source)
      File.write("#{dir}/senders.json", senders.to_json)
    end

    def letter(time, from: 'Ada <ada@example.com>', more: "To: bob@example.org\n", line_end: "\n")
      head = "From: #{from}\n#{more}Subject: quarterly figures\nDate: Mon, 01 Jan 2024 10:00:00 +0000\n"
      head += "X-Cloudmodel-Send-At: #{time}\n" if time
      "#{head}Bcc: carol@example.org\n\nline one\n\nlast line".gsub("\n", line_end)
    end

    def waiting(*mails, uidnext: 9) = { folders: { 'Scheduled' => { uidnext: uidnext, mails: mails } } }

    def send_due(users, extra = {}) = run_due(users, extra)

    def taken = File.exist?("#{dir}/taken.json") ? JSON.parse(File.read("#{dir}/taken.json")) : []

    def journal(guid = 'guid-0000-7')
      file = "#{dir}/journal/#{Digest::SHA256.hexdigest(guid)}"
      File.exist?(file) ? File.read(file) : nil
    end

    def folder(state, name, user = 'ada@example.com') = (state['users'][user]['folders'][name] || { 'mails' => [] })['mails']

    it 'hands a mail that is due to the mail server once, under its sender, and keeps a read copy in the sent folder' do
      out, status, state = send_due('ada@example.com' => waiting(mail(7, text: letter(past), flags: [])))
      expect([out, status.exitstatus]).to eq ["mail-due: 1 sent, 0 put into the drafts, 0 not yet\n", 0]
      expect(taken.size).to eq 1
      expect(taken.first['args']).to eq %w[-t -i -f ada@example.com]
      sent = taken.first['text']
      expect(sent).not_to match(/send-at/i)
      expect(sent).not_to include('01 Jan 2024')
      expect(sent.scan(/^Date: /).size).to eq 1
      expect(sent).to start_with('Date: ')
      expect(sent).to include("From: Ada <ada@example.com>\nTo: bob@example.org\nSubject: quarterly figures\n", "Bcc: carol@example.org\n\nline one\n\nlast line")
      expect(folder(state, 'Scheduled')).to be_empty
      expect(folder(state, 'Sent').map { |m| m['text'] }).to eq [sent]
      expect(folder(state, 'Sent').first['flags']).to include('\\Seen')
      expect(journal).to eq 'sent'
      expect(again.first).to eq ''
      expect(taken.size).to eq 1
    end

    it 'leaves a mail whose time has not come' do
      out, status, state = send_due('ada@example.com' => waiting(mail(7, text: letter(future), age: 90_000)))
      expect([out, status.exitstatus, taken]).to eq ['', 0, []]
      expect(folder(state, 'Scheduled').size).to eq 1
      expect(journal).to be_nil
    end

    it 'sends a mail with the line ends of the wire like any other' do
      send_due('ada@example.com' => waiting(mail(7, text: letter(past, line_end: "\r\n"))))
      expect(taken.first['text']).to include("Subject: quarterly figures\nBcc: carol@example.org\n\nline one")
      expect(taken.first['text']).not_to match(/send-at|\r/i)
    end

    it 'takes the time header out whatever its case and however it is folded' do
      text = letter(nil).sub("Subject:", "x-cloudmodel-SEND-at:\n #{past}\nSubject:")
      _, _, state = send_due('ada@example.com' => waiting(mail(7, text: text.sub("\n #{past}", " #{past}"))))
      expect(taken.size).to eq 1
      expect(taken.first['text']).not_to match(/send-at/i)
      expect(folder(state, 'Scheduled')).to be_empty
    end

    it 'sends a mail of a mailbox that is reached by two names once' do
      send_due('ada@example.com' => waiting(mail(7, text: letter(past))), 'ada-login' => { same: 'ada@example.com' })
      expect(taken.size).to eq 1
    end

    it 'sends under an address one of the names of the mailbox may send under' do
      send_due('bob@example.com' => waiting(mail(7, text: letter(past, from: 'team@example.com'))))
      expect(taken.map { |one| one['args'].last }).to eq ['team@example.com']
    end

    { 'an address the login may not send under' => { from: 'team@example.com' },
      'an address nobody may send under' => { from: 'eve@example.org' },
      'two senders' => { from: 'ada@example.com, team@example.com' },
      'a sender that is no address' => { from: '"-oQ/tmp" <-x@example.com>' } }.each do |what, options|
      it "sends no mail that names #{what}: it goes to the drafts, with a note in the inbox" do
        out, status, state = send_due('ada@example.com' => waiting(mail(7, text: letter(past, **options))))
        expect([out, status.exitstatus, taken]).to eq ["mail-due: 0 sent, 1 put into the drafts, 0 not yet\n", 0, []]
        expect(folder(state, 'Scheduled')).to be_empty
        expect(folder(state, 'Drafts').map { |m| m['text'] }).to eq [letter(past, **options)]
        note = folder(state, 'INBOX').first['text']
        expect(note).to include('From: postmaster@example.com', 'To: ada@example.com', 'Auto-Submitted: auto-generated', 'may send under')
        expect(note).not_to include("quarterly", 'bob@', 'team@', 'eve@')
        expect(journal).to be_nil
      end
    end

    it 'sends a mail written on behalf of somebody under its Sender, which is the address the login has to own' do
      text = letter(past, from: 'Grace <grace@example.com>', more: "Sender: Ada <ada@example.com>\nTo: bob@example.org\n")
      _, _, state = send_due('ada@example.com' => waiting(mail(7, text: text)))
      expect(taken.map { |one| one['args'] }).to eq [%w[-t -i -f ada@example.com]]
      expect(taken.first['text']).to include("From: Grace <grace@example.com>\nSender: Ada <ada@example.com>\n")
      expect(folder(state, 'Sent').size).to eq 1
    end

    { 'a Sender the login may not send under' => "Sender: team@example.com\n",
      'two Senders' => "Sender: ada@example.com, ada@example.com\n",
      'a Sender that is no address' => "Sender: nobody\n",
      'an empty Sender' => "Sender:\n",
      'a Sender beside two addresses in From' => ['Sender: ada@example.com', 'ada@example.com, grace@example.com'] }.each do |what, (sender, from)|
      it "sends no mail that names #{what}" do
        text = letter(past, from: from || 'grace@example.com', more: "#{sender.chomp}\nTo: bob@example.org\n")
        out, _, state = send_due('ada@example.com' => waiting(mail(7, text: text)))
        expect([out, taken]).to eq ["mail-due: 0 sent, 1 put into the drafts, 0 not yet\n", []]
        expect(folder(state, 'Drafts').size).to eq 1
      end
    end

    it 'asks for the notices of delivery a mail names in its header, and takes the header out' do
      text = letter(past, more: "To: bob@example.org\nx-cloudmodel-notify: Success,\n failure\n")
      _, _, state = send_due('ada@example.com' => waiting(mail(7, text: text)))
      expect(taken.map { |one| one['args'] }).to eq [%w[-N success,failure -t -i -f ada@example.com]]
      expect(taken.first['text']).not_to match(/notify/i)
      expect(folder(state, 'Sent').first['text']).not_to match(/notify/i)
    end

    it 'asks for no notice a mail does not name, and for none it makes up' do
      send_due('ada@example.com' => waiting(mail(7, text: letter(past, more: "To: bob@example.org\nX-Cloudmodel-Notify: never, -oQ/tmp, delay;success\n"))))
      expect(taken.map { |one| one['args'] }).to eq [%w[-t -i -f ada@example.com]]
      expect(taken.first['text']).not_to match(/notify/i)
    end

    it 'sends no mail that was sent on from elsewhere, and none without a recipient' do
      _, _, state = send_due(
        'ada@example.com' => waiting(mail(7, text: letter(past, more: "To: bob@example.org\nResent-To: mallory@example.org\n")),
                                     mail(8, text: letter(past, more: '').sub(/^Bcc: .*\n/, '')))
      )
      expect(taken).to be_empty
      expect(folder(state, 'Drafts').size).to eq 2
      expect(folder(state, 'INBOX').map { |m| m['text'] }).to all include('no recipient')
    end

    it 'sends no mail that is long overdue: a restored mailbox sends no old mail' do
      late = (Time.now.utc - 90_000).strftime('%Y-%m-%dT%H:%M:%SZ')
      _, _, state = send_due('ada@example.com' => waiting(mail(7, text: letter(late))))
      expect(taken).to be_empty
      expect(folder(state, 'Drafts').size).to eq 1
      expect(folder(state, 'INBOX').first['text']).to include('long past')
    end

    it 'puts a mail without a readable time into the drafts once it has been there for a while, and not before' do
      _, _, state = send_due('ada@example.com' => waiting(mail(7, text: letter(nil), age: 400), mail(8, text: letter('tomorrow'), age: 20)))
      expect(taken).to be_empty
      expect(folder(state, 'Drafts').size).to eq 1
      expect(folder(state, 'Scheduled').map { |m| m['uid'] }).to eq [8]
    end

    it 'tries a mail again that the mail server did not take, and fails so that it shows' do
      FileUtils.touch("#{dir}/sendmail.refuses")
      out, status, state = send_due('ada@example.com' => waiting(mail(7, text: letter(past))))
      expect([out, status.exitstatus]).to eq ["mail-due: 0 sent, 0 put into the drafts, 1 not yet\n", 1]
      expect(folder(state, 'Scheduled').size).to eq 1
      expect(journal).to be_nil
      FileUtils.rm("#{dir}/sendmail.refuses")
      expect(again.first).to include('1 sent')
      expect(taken.size).to eq 1
    end

    it 'does not send a mail a second time when it died while handing it over: nobody knows whether it went' do
      FileUtils.touch("#{dir}/sendmail.kills")
      _, status, state = send_due('ada@example.com' => waiting(mail(7, text: letter(past))))
      expect(status.success?).not_to be true
      expect(journal).to eq 'sending'
      expect(folder(state, 'Scheduled').size).to eq 1
      FileUtils.rm("#{dir}/sendmail.kills")
      out, _, state = again
      expect(out).to eq "mail-due: 0 sent, 1 put into the drafts, 0 not yet\n"
      expect(taken.size).to eq 1
      expect(folder(state, 'Drafts').size).to eq 1
      expect(folder(state, 'INBOX').first['text']).to include('not known whether')
      expect(journal).to be_nil
    end

    it 'does not send a mail a second time when it died after handing it over: the copy is kept and the mail leaves the folder' do
      FileUtils.mkdir_p("#{dir}/journal")
      File.write("#{dir}/journal/#{Digest::SHA256.hexdigest('guid-0000-7')}", 'sent')
      _, _, state = send_due('ada@example.com' => waiting(mail(7, text: letter(past, from: 'eve@example.org'))))
      expect(taken).to be_empty
      expect(folder(state, 'Scheduled')).to be_empty
      expect(folder(state, 'Sent').size).to eq 1
      expect(folder(state, 'Drafts')).to be_empty
    end

    it 'counts a mail as sent when its copy finds no room' do
      out, _, state = send_due('ada@example.com' => waiting(mail(7, text: letter(past))).merge(full: true))
      expect(out).to include('1 sent')
      expect(taken.size).to eq 1
      expect(folder(state, 'Scheduled')).to be_empty
    end

    it 'forgets what it kept of mails sent a week ago' do
      FileUtils.mkdir_p("#{dir}/journal")
      File.write("#{dir}/journal/old", 'sent')
      File.utime(Time.now - (8 * 86_400), Time.now - (8 * 86_400), "#{dir}/journal/old")
      File.write("#{dir}/journal/new", 'sent')
      send_due('ada@example.com' => waiting)
      expect(Dir.children("#{dir}/journal")).to eq ['new']
    end

    context 'where the settings for it are missing' do
      let(:sending) { nil }

      it 'sends nothing' do
        out, status, state = send_due('ada@example.com' => waiting(mail(7, text: letter(past))))
        expect([out, status.exitstatus, taken]).to eq ['', 0, []]
        expect(folder(state, 'Scheduled').size).to eq 1
        expect(state['calls'].flatten).not_to include('Scheduled')
      end
    end

    it 'says nothing of a mail or an address' do
      out, = send_due('ada@example.com' => waiting(mail(7, text: letter(past)), mail(8, text: letter(past, from: 'eve@example.org'))))
      expect(out).to eq "mail-due: 1 sent, 1 put into the drafts, 0 not yet\n"
    end
  end
end
