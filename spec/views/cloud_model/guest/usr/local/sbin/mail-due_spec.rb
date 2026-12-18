require 'spec_helper'
require 'tmpdir'
require 'open3'
require 'json'

# Runs the script of the guest for real, against a doveadm that keeps its
# mailboxes in a JSON file and answers in the form of the real one
# (checked on a Dovecot 2.4.1: "text=" framing of the flow formatter,
# tables with a head line, a user column with -A).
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
    def user():
        return state['users'][args[args.index('-u') + 1]]
    def box(owner, name):
        return owner['folders'].setdefault(name, {'uidnext': 1, 'mails': []}) if name == 'INBOX' else owner['folders'].get(name)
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
        print('INBOX\t%d' % box(user(), 'INBOX')['uidnext'])
        done()
    if command == 'fetch' and '-A' in args:
        print('Username\tuid')
        folder, age = args[args.index('mailbox') + 1], int(args[-1].replace('secs', ''))
        for name, owner in state['users'].items():
            for mail in (owner['folders'].get(folder) or {'mails': []})['mails']:
                if mail['saved'] < time.time() - age:
                    print('%s\t%d' % (name, mail['uid']))
        done(68)
    if command == 'fetch':
        fields = args[3]
        folder = box(user(), args[args.index('mailbox') + 1])
        wanted = uids(args[-1])
        mails = [mail for mail in (folder or {'mails': []})['mails'] if wanted(mail['uid'])]
        if fields == 'text':
            for mail in mails:
                sys.stdout.write('text=' + mail['text'] + '\n')
        else:
            print(fields.replace(' ', '\t'))
            for mail in mails:
                print('\t'.join({'flags': ' '.join(mail['flags']), 'uid': str(mail['uid']), 'size.physical': str(len(mail['text'].encode()))}[field] for field in fields.split()))
        done()
    if command == 'save':
        owner = user()
        if owner.get('full'):
            done(73)
        text = sys.stdin.read()
        if state.get('die_after_save'):
            folder = box(owner, 'INBOX')
            folder['mails'].append({'uid': folder['uidnext'], 'flags': ['\\Recent'], 'text': text, 'saved': time.time()})
            folder['uidnext'] += 1
            json.dump(state, open(path, 'w'))
            import os, signal
            os.kill(os.getppid(), signal.SIGKILL)
            sys.exit(0)
        folder = box(owner, 'INBOX')
        folder['mails'].append({'uid': folder['uidnext'], 'flags': ['\\Recent'], 'text': text, 'saved': time.time()})
        folder['uidnext'] += 1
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

  let(:dir) { Dir.mktmpdir }
  let(:script) do
    render template: 'cloud_model/guest/usr/local/sbin/mail-due'
    File.write("#{dir}/due.py", rendered)
    "#{dir}/due.py"
  end
  let(:past) { (Time.now.utc - 60).strftime('%Y-%m-%dT%H:%M:%SZ') }
  let(:future) { (Time.now.utc + 3600).strftime('%Y-%m-%dT%H:%M:%SZ') }
  let(:text) { "From: a@example.org\nSubject: later\n\nline one\n\nlast line without an end" }

  def mail(uid, text: self.text, flags: ['\\Seen'], age: 10)
    { uid: uid, flags: flags, text: text, saved: Time.now.to_f - age }
  end

  def run_due(users, extra = {})
    File.write("#{dir}/doveadm.py", doveadm_source)
    File.write("#{dir}/state.json", { users: users }.merge(extra).to_json)
    File.write("#{dir}/config.json", { doveadm: [python, "#{dir}/doveadm.py", "#{dir}/state.json"], folder: 'Snoozed',
                                       entry: '/private/vendor/cloudmodel/due', grace: 300 }.to_json)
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
end
