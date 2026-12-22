require 'spec_helper'
require 'tmpdir'
require 'open3'
require 'json'
require 'zlib'
require 'stringio'

# Runs the script of the guest for real, on report mails as receivers send
# them: the report gzipped or plain, as an attachment.
RSpec.describe 'cloud_model/guest/usr/local/sbin/mail-reports', type: :view do
  python = ENV['PATH'].to_s.split(File::PATH_SEPARATOR).map { |dir| File.join(dir, 'python3') }.detect { |file| File.executable?(file) }

  let(:dir) { Dir.mktmpdir('mail-reports') }
  let(:config) { File.join(dir, 'reports.json') }
  let(:script) do
    render template: 'cloud_model/guest/usr/local/sbin/mail-reports', locals: {}
    path = File.join(dir, 'mail-reports')
    File.write path, rendered.sub("CONFIG = '/etc/mail/reports.json'", "CONFIG = #{config.inspect}")
    path
  end
  let(:day_end) { Time.now.utc - 3600 }
  let(:day) { day_end.strftime('%Y-%m-%d') }

  before do
    skip 'needs python3' unless python
    File.write config, JSON.generate(domains: %w[example.com], dir: File.join(dir, 'sums'), keep_days: 35)
  end

  after { FileUtils.remove_entry dir }

  def run command, input = ''
    Open3.capture3(self.class.metadata[:python], script, command, stdin_data: input)
  end

  def gzip data
    io = StringIO.new
    Zlib::GzipWriter.wrap(io) { |gz| gz.write data }
    io.string
  end

  def mail name, data, type = 'application/gzip'
    "From: reports@receiver.example\r\nTo: dmarc-reports@example.com\r\nSubject: Report\r\nMIME-Version: 1.0\r\n" \
      "Content-Type: multipart/mixed; boundary=\"b\"\r\n\r\n--b\r\nContent-Type: text/plain\r\n\r\nreport attached\r\n" \
      "--b\r\nContent-Type: #{type}\r\nContent-Disposition: attachment; filename=\"#{name}\"\r\nContent-Transfer-Encoding: base64\r\n\r\n" \
      "#{[data].pack('m')}\r\n--b--\r\n"
  end

  def dmarc domain, id, rows
    records = rows.map do |ip, count, dkim, spf|
      "<record><row><source_ip>#{ip}</source_ip><count>#{count}</count><policy_evaluated><dkim>#{dkim}</dkim><spf>#{spf}</spf></policy_evaluated></row></record>"
    end.join
    "<?xml version=\"1.0\"?><feedback><report_metadata><org_name>receiver.example</org_name><report_id>#{id}</report_id>" \
      "<date_range><begin>#{day_end.to_i - 86_400}</begin><end>#{day_end.to_i}</end></date_range></report_metadata>" \
      "<policy_published><domain>#{domain}</domain></policy_published>#{records}</feedback>"
  end

  def report
    out, _err, status = run('json')
    expect(status).to be_success
    JSON.parse(out)
  end

  metadata[:python] = python

  it 'counts the mail of a DMARC report per sending address, passed by either check' do
    _out, err, status = run 'receive', mail('r1.xml.gz', gzip(dmarc('example.com', 'r1', [['192.0.2.10', 40, 'pass', 'fail'], ['198.51.100.9', 7, 'fail', 'fail']])))
    expect(status).to be_success, err
    expect(report['dmarc']['example.com'][day]).to eq(
      'reports' => 1, 'messages' => 47, 'passed' => 40, 'failed' => 7,
      'sources' => { '198.51.100.9' => { 'passed' => 0, 'failed' => 7 }, '192.0.2.10' => { 'passed' => 40, 'failed' => 0 } }
    )
  end

  it 'takes a report that is not compressed, and one with a namespace' do
    run 'receive', mail('r1.xml', dmarc('example.com', 'r1', [['192.0.2.10', 3, 'pass', 'pass']]).sub('<feedback>', '<feedback xmlns="urn:ietf:params:xml:ns:dmarc-2.0">'), 'text/xml')
    expect(report['dmarc']['example.com'][day]['messages']).to eq 3
  end

  it 'counts a report once, however often it comes' do
    2.times { run 'receive', mail('r1.xml.gz', gzip(dmarc('example.com', 'r1', [['192.0.2.10', 40, 'pass', 'pass']]))) }
    run 'receive', mail('r2.xml.gz', gzip(dmarc('example.com', 'r2', [['192.0.2.10', 2, 'pass', 'pass']])))
    expect(report['dmarc']['example.com'][day]).to include('reports' => 2, 'messages' => 42)
  end

  it 'drops a report about a domain that is not ours, and one that defines entities' do
    run 'receive', mail('r1.xml.gz', gzip(dmarc('other.example', 'r1', [['192.0.2.10', 40, 'fail', 'fail']])))
    run 'receive', mail('r2.xml.gz', gzip(dmarc('example.com', 'r2', [['192.0.2.10', 40, 'fail', 'fail']]).sub('<feedback>', '<!DOCTYPE x [<!ENTITY a "b">]><feedback>')))
    expect(report).to eq('dmarc' => {}, 'tls' => {})
  end

  it 'never fails on a mail nobody can read, and counts nothing of it' do
    ['', 'no mail at all', mail('r1.xml.gz', 'not gzip'), mail('r1.xml.gz', gzip('<feedback><record><row><source_ip>nowhere</source_ip><count>-4</count></row></record></feedback>'))].each do |input|
      _out, _err, status = run 'receive', input
      expect(status).to be_success
    end
    expect(report).to eq('dmarc' => {}, 'tls' => {})
  end

  it 'counts the sessions of a TLS report and what made them fail' do
    tls = { 'organization-name' => 'receiver.example', 'report-id' => 't1',
            'date-range' => { 'start-datetime' => (day_end - 86_400).strftime('%Y-%m-%dT%H:%M:%SZ'), 'end-datetime' => day_end.strftime('%Y-%m-%dT%H:%M:%SZ') },
            'policies' => [
              { 'policy' => { 'policy-type' => 'sts', 'policy-domain' => 'example.com' },
                'summary' => { 'total-successful-session-count' => 30, 'total-failure-session-count' => 2 },
                'failure-details' => [{ 'result-type' => 'certificate-expired', 'failed-session-count' => 2 }] },
              { 'policy' => { 'policy-type' => 'sts', 'policy-domain' => 'other.example' }, 'summary' => { 'total-successful-session-count' => 9, 'total-failure-session-count' => 9 } }
            ] }
    run 'receive', mail('t1.json.gz', gzip(JSON.generate(tls)), 'application/tlsrpt+gzip')
    expect(report['tls']).to eq('example.com' => { day => { 'reports' => 1, 'sessions' => 32, 'failed' => 2, 'failures' => { 'certificate-expired' => 2 } } })
  end

  it 'sums the last days for the monitoring, as numbers only' do
    run 'receive', mail('r1.xml.gz', gzip(dmarc('example.com', 'r1', [['192.0.2.10', 40, 'pass', 'pass'], ['198.51.100.9', 7, 'fail', 'fail']])))
    out, _err, status = run 'summary'
    expect(status).to be_success
    expect(out.lines.map(&:strip)).to eq %w[dmarc_reports=1 dmarc_messages=47 dmarc_failed=7 tls_reports=0 tls_sessions=0 tls_failed=0]
  end

  it 'forgets days older than it is told to keep' do
    old = File.join(dir, 'sums', 'dmarc', 'example.com')
    FileUtils.mkdir_p old
    File.write File.join(old, '2020-01-01.json'), '{"reports": 1, "messages": 1}'
    run 'receive', mail('r1.xml.gz', gzip(dmarc('example.com', 'r1', [['192.0.2.10', 1, 'pass', 'pass']])))
    expect(Dir.children(old)).to eq ["#{day}.json"]
  end
end
