require 'spec_helper'

# The units that run the app's code from /var/www/rails/current must outlive a
# guest that has no release yet: an AssertPathExists failed once at boot and
# was never retried, so the unit stayed dead after the first deploy.
RSpec.describe 'units running the app from current', type: :view do
  let(:model) { double 'nginx service', passenger_env: 'production' }

  def unit template
    render template: "cloud_model/guest/etc/systemd/system/#{template}", locals: { model: model, guest: nil }
    rendered.lines.map(&:strip).reject { |l| l.empty? || l.start_with?('#') }
  end

  {
    'delayed_jobs@_service' => '/var/www/rails/current/bin/delayed_job',
    'monitoring_service' => '/var/www/rails/current/Gemfile'
  }.each do |template, needed|
    describe template do
      it 'waits for the release instead of asserting it' do
        lines = unit template
        expect(lines.grep(/\AAssert|\ACondition/)).to be_empty
        expect(lines).to include 'WorkingDirectory=-/var/www/rails/current'
        expect(lines).to include 'TimeoutStartSec=infinity'
        expect(lines).to include "ExecStartPre=/bin/sh -c 'until [ -e #{needed} ]; do sleep 30; done'"
        expect(lines).to include 'Restart=always'
      end

      it 'waits as long as the file is missing and goes on once it is there' do
        cmd = unit(template).find { |l| l.start_with? 'ExecStartPre=' }[/sh -c '(.*)'\z/, 1]
        Dir.mktmpdir do |dir|
          local = cmd.gsub('/var/www/rails/current', dir).sub('sleep 30', 'sleep 0.1')
          FileUtils.mkdir_p File.dirname("#{dir}#{needed.delete_prefix '/var/www/rails/current'}")
          waiting = IO.popen(['sh', '-c', local])
          sleep 0.3
          expect(Process.waitpid(waiting.pid, Process::WNOHANG)).to be_nil
          FileUtils.touch "#{dir}#{needed.delete_prefix '/var/www/rails/current'}"
          Timeout.timeout(5) { Process.waitpid waiting.pid }
          expect($?.success?).to be true
        end
      end
    end
  end
end
