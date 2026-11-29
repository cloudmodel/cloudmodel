# encoding: UTF-8

require 'spec_helper'
require 'open3'
require 'tmpdir'

describe 'cloud_model/host/usr/local/sbin/zfs-receive-only' do
  # Runs the rendered forced command with a stub `zfs` that echoes its argv.
  def run_wrapper command
    Dir.mktmpdir do |dir|
      File.write "#{dir}/wrapper", rendered
      File.write "#{dir}/zfs", "#!/bin/sh\necho \"zfs $*\"\n"
      File.chmod 0755, "#{dir}/wrapper", "#{dir}/zfs"
      out, err, status = Open3.capture3({'PATH' => "#{dir}:/usr/bin:/bin", 'SSH_ORIGINAL_COMMAND' => command}, "#{dir}/wrapper")
      [status.exitstatus, out + err]
    end
  end

  let(:rendered) { CloudModel::Workers::BaseWorker.new(nil).render '/cloud_model/host/usr/local/sbin/zfs-receive-only' }

  it 'lets a build volume be received' do
    expect(run_wrapper('zfs receive -u -F guests/build/core/abc')).to eq [0, "zfs receive -u -F guests/build/core/abc\n"]
  end

  it 'lets a Ruby release be received (RubyRelease syncs into the Ruby dataset tree)' do
    expect(run_wrapper('zfs receive -u -F guests/ruby/debian-12-amd64')).to eq [0, "zfs receive -u -F guests/ruby/debian-12-amd64\n"]
    expect(run_wrapper('zfs create -p guests/ruby')).to eq [0, "zfs create -p guests/ruby\n"]
  end

  it 'refuses datasets outside both trees and look-alike prefixes' do
    expect(run_wrapper('zfs receive -u -F guests/containers/x').first).to eq 2
    expect(run_wrapper('zfs receive -u -F guests/rubyx/y').first).to eq 2
    expect(run_wrapper('zfs destroy -r guests/build').first).to eq 2
    expect(run_wrapper('zfs receive -u -F guests/build/a;id').first).to eq 2
  end
end
