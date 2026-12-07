require 'spec_helper'
require 'tmpdir'
require 'open3'

# The plugin is plain bash; run it against a canned kernel log.
describe 'check_mk agent plugin kernel_log' do
  let(:plugin) { File.expand_path('../../../../../../../../../app/views/cloud_model/support/usr/lib/check_mk_agent/plugins/kernel_log.erb', __FILE__) }

  def counts_for kernel_log
    Dir.mktmpdir do |dir|
      File.write "#{dir}/kernel.log", kernel_log
      File.write "#{dir}/journalctl", "#!/bin/bash\ncat #{dir}/kernel.log\n"
      File.chmod 0755, "#{dir}/journalctl"
      out, status = Open3.capture2({'PATH' => "#{dir}:#{ENV['PATH']}"}, 'bash', plugin)
      expect(status).to be_success
      out.lines.map(&:split).select { |parts| parts.size == 2 }.to_h
    end
  end

  it 'does not count the machine-check setup lines of a boot as hardware errors' do
    counts = counts_for <<~LOG
      Dec 07 18:39:54 host kernel: mce: CPU0: Thermal monitoring enabled (TM1)
      Dec 07 18:39:54 host kernel: mce: CPU supports 23 MCE banks
      Dec 07 18:39:55 host kernel: MCE: In-kernel MCE decoding enabled.
    LOG

    expect(counts['mce']).to eq '0'
  end

  it 'counts machine check events' do
    counts = counts_for <<~LOG
      Dec 07 18:39:54 host kernel: mce: CPU0: Thermal monitoring enabled (TM1)
      Dec 07 19:00:00 host kernel: mce: [Hardware Error]: Machine check events logged
      Dec 07 19:00:00 host kernel: [Hardware Error]: Corrected error, no action required.
    LOG

    expect(counts['mce']).to eq '2'
  end

  it 'counts block I/O errors' do
    counts = counts_for "Dec 07 17:53:51 host kernel: blk_update_request: I/O error, dev sdb, sector 7666552632 op 0x0:(READ)\n"

    expect(counts['io_error']).to eq '1'
    expect(counts['mce']).to eq '0'
  end
end
