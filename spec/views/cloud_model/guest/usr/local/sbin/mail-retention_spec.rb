require 'spec_helper'
require 'tmpdir'
require 'open3'
require 'json'

# Runs the script of the guest for real, against a doveadm that keeps its
# mailboxes in a JSON file and answers in the form of the real one (checked
# on a Dovecot 2.4: tables with a head line, a user column with -A, status
# 68 for a folder that is not there, "unflagged" and "savedbefore <n>d" as
# search keys of move and expunge).
RSpec.describe 'cloud_model/guest/usr/local/sbin/mail-retention', type: :view do
  python = ENV['PATH'].to_s.split(File::PATH_SEPARATOR).map { |dir| File.join(dir, 'python3') }.detect { |file| File.executable?(file) }

  define_method(:python) { python }

  doveadm = <<~'PY'.freeze
    import json, sys, time
    path = sys.argv[1]
    args = sys.argv[2:]
    state = json.load(open(path))
    state.setdefault('calls', []).append(args)
    while args and args[0] == '-f':
        args = args[2:]
    def done(code=0):
        json.dump(state, open(path, 'w'))
        sys.exit(code)
    def user():
        return state['users'][args[args.index('-u') + 1]]
    def old(owner):
        folder = owner['folders'].get(args[args.index('mailbox') + 1])
        days = int(args[args.index('savedbefore') + 1].rstrip('d'))
        assert args[-1] == 'unflagged'
        if folder is None:
            return None, []
        return folder, [mail for mail in folder if mail['saved'] < time.time() - days * 86400 and '\\Flagged' not in mail['flags']]
    command = args[0]
    if command == 'mailbox' and args[1] == 'metadata' and args[2] == 'list':
        print('Username\tkey')
        folder, prefix = args[-2], args[-1]
        for name, owner in state['users'].items():
            for key in owner.get('metadata', {}).get(folder, {}):
                if key.startswith(prefix + '/'):
                    print('%s\t%s' % (name, key[len(prefix):]))
        done()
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
        print('mailbox\tmessages')
        if user().get('down'):
            done(75)
        if args[-1] not in user()['folders']:
            done(68)
        print('%s\t%d' % (args[-1], len(user()['folders'][args[-1]])))
        done()
    if command == 'move':
        owner = user()
        if owner.get('full'):
            done(73)
        folder, mails = old(owner)
        for mail in mails:
            folder.remove(mail)
            owner['folders'].setdefault(args[3], []).append(dict(mail, saved=time.time()))
        done()
    if command == 'expunge':
        folder, mails = old(user())
        for mail in mails:
            folder.remove(mail)
        done()
    sys.stderr.write('unknown: %r\n' % args)
    done(64)
  PY

  define_method(:doveadm_source) { doveadm }

  let(:dir) { Dir.mktmpdir }
  let(:script) do
    render template: 'cloud_model/guest/usr/local/sbin/mail-retention'
    File.write("#{dir}/retention.py", rendered)
    "#{dir}/retention.py"
  end
  let(:prefix) { '/private/vendor/cloudmodel/retention' }

  after { FileUtils.remove_entry(dir) }

  def mail(name, days:, flags: []) = { name: name, flags: flags, saved: Time.now.to_f - days * 86_400 }

  def entry(folder) = "#{prefix}/#{folder.unpack1('H*')}"

  def keeping(days_by_folder) = { 'INBOX' => days_by_folder.to_h { |folder, days| [folder.start_with?('/') ? folder : entry(folder), days.to_s] } }

  def clear(users)
    File.write("#{dir}/doveadm.py", doveadm_source)
    File.write("#{dir}/state.json", { users: users }.to_json)
    config = { doveadm: [python, "#{dir}/doveadm.py", "#{dir}/state.json"], entry: prefix, trash: 'Trash', final: %w[Trash Junk],
               kept: %w[Drafts Snoozed Scheduled shared], separator: '/', max_days: 3650 }
    File.write("#{dir}/config.json", config.to_json)
    out, status = Open3.capture2e(python, script, "#{dir}/config.json")
    [out, status.exitstatus, JSON.parse(File.read("#{dir}/state.json"))]
  end

  def names(state, folder, user = 'ada@example.com') = (state['users'][user]['folders'][folder] || []).map { |one| one['name'] }

  it 'puts mail that has been in a folder for longer than its days into the trash, and leaves newer and flagged mail' do
    out, status, state = clear('ada@example.com' => {
      metadata: keeping('Lists' => 30),
      folders: { 'Lists' => [mail('old', days: 31), mail('new', days: 29), mail('starred', days: 400, flags: ['\\Flagged'])], 'Trash' => [] }
    })
    expect([out, status]).to eq ["mail-retention: 1 folders cleared, 0 entries taken out, 0 not done\n", 0]
    expect(names(state, 'Lists')).to eq %w[new starred]
    expect(names(state, 'Trash')).to eq %w[old]
  end

  it 'deletes for good from the trash, from the junk folder and from folders below them' do
    _, _, state = clear('ada@example.com' => {
      metadata: keeping('Trash' => 7, 'Junk' => 7, 'Trash/Old' => 7),
      folders: { 'Trash' => [mail('t', days: 8), mail('fresh', days: 1)], 'Junk' => [mail('j', days: 8)], 'Trash/Old' => [mail('o', days: 8)] }
    })
    expect([names(state, 'Trash'), names(state, 'Junk'), names(state, 'Trash/Old')]).to eq [%w[fresh], [], []]
  end

  it 'reads the name of a folder with spaces and letters beyond ASCII, of every mailbox' do
    _, _, state = clear(
      'ada@example.com' => { metadata: keeping('Ablage für später/2024' => 1), folders: { 'Ablage für später/2024' => [mail('a', days: 2)], 'Trash' => [] } },
      'bob@example.com' => { metadata: keeping('INBOX' => 90), folders: { 'INBOX' => [mail('b', days: 91)], 'Trash' => [] } }
    )
    expect(names(state, 'Trash')).to eq %w[a]
    expect(names(state, 'Trash', 'bob@example.com')).to eq %w[b]
  end

  it 'never clears the folders of mail that is still on its way, nor the mailbox of others a member opens' do
    out, status, state = clear('ada@example.com' => {
      metadata: keeping('Drafts' => 1, 'Snoozed' => 1, 'Scheduled' => 1, 'Drafts/Ideas' => 1, 'shared/team@example.com/Lists' => 1),
      folders: { 'Drafts' => [mail('d', days: 9)], 'Snoozed' => [mail('s', days: 9)], 'Scheduled' => [mail('l', days: 9)], 'Drafts/Ideas' => [mail('i', days: 9)],
                 'shared/team@example.com/Lists' => [mail('t', days: 9)] }
    })
    expect([out, status]).to eq ['', 0]
    expect(%w[Drafts Snoozed Scheduled Drafts/Ideas shared/team@example.com/Lists].map { |folder| names(state, folder) }).to eq [%w[d], %w[s], %w[l], %w[i], %w[t]]
    expect(state['calls'].map(&:first) & %w[move expunge]).to be_empty
  end

  it 'takes out the entry of a folder that is no longer there' do
    out, status, state = clear('ada@example.com' => { metadata: keeping('Gone' => 30), folders: { 'Trash' => [] } })
    expect([out, status]).to eq ["mail-retention: 0 folders cleared, 1 entries taken out, 0 not done\n", 0]
    expect(state['users']['ada@example.com']['metadata']['INBOX']).to be_empty
  end

  { 'no number' => 'soon', 'no days at all' => '0', 'more days than may be named' => '3651', 'a number with something after it' => '30 days' }.each do |what, value|
    it "takes out an entry that names #{what}, and clears nothing" do
      _, status, state = clear('ada@example.com' => { metadata: keeping('Lists' => value), folders: { 'Lists' => [mail('old', days: 5000)], 'Trash' => [] } })
      expect(status).to eq 0
      expect(names(state, 'Lists')).to eq %w[old]
      expect(state['users']['ada@example.com']['metadata']['INBOX']).to be_empty
    end
  end

  { 'that is no hex' => 'Lists', 'that is no UTF-8' => 'ff', 'of a pattern' => '2a', 'that reads like an option' => '2d41', 'with a line end' => '410a42' }.each do |what, key|
    it "takes out an entry with a name #{what}, and asks doveadm nothing about it" do
      _, status, state = clear('ada@example.com' => { metadata: keeping("#{prefix}/#{key}" => 1), folders: { '*' => [mail('old', days: 9)], 'Trash' => [] } })
      expect(status).to eq 0
      expect(names(state, '*')).to eq %w[old]
      expect(state['users']['ada@example.com']['metadata']['INBOX']).to be_empty
      expect(state['calls'].map { |call| call - %w[-f tab] }.map { |call| call.first(3).join(' ') }.uniq).to eq ['mailbox metadata list', 'mailbox metadata unset']
    end
  end

  it 'keeps the entry and fails so that it shows when Dovecot cannot tell whether a folder is there' do
    out, status, state = clear('ada@example.com' => { down: true, metadata: keeping('Lists' => 30), folders: { 'Lists' => [mail('old', days: 31)] } })
    expect([out, status]).to eq ["mail-retention: 0 folders cleared, 0 entries taken out, 1 not done\n", 1]
    expect(state['users']['ada@example.com']['metadata']['INBOX']).not_to be_empty
  end

  it 'goes on with the other folders when one cannot be cleared, and fails so that it shows' do
    out, status, state = clear(
      'ada@example.com' => { full: true, metadata: keeping('Lists' => 30), folders: { 'Lists' => [mail('old', days: 31)], 'Trash' => [] } },
      'bob@example.com' => { metadata: keeping('Lists' => 30), folders: { 'Lists' => [mail('old', days: 31)], 'Trash' => [] } }
    )
    expect([out, status]).to eq ["mail-retention: 1 folders cleared, 0 entries taken out, 1 not done\n", 1]
    expect(names(state, 'Lists')).to eq %w[old]
    expect(names(state, 'Trash', 'bob@example.com')).to eq %w[old]
  end

  it 'says nothing of an address or a folder' do
    out, = clear('ada@example.com' => { metadata: keeping('Secret project' => 1, 'Gone' => 2), folders: { 'Secret project' => [mail('m', days: 3)], 'Trash' => [] } })
    expect(out).not_to match(/ada|example|Secret|Gone/)
  end
end
