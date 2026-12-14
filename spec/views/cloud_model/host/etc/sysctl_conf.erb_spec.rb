require 'spec_helper'

describe 'cloud_model/host/etc/sysctl_conf' do
  let(:content) { File.read(CloudModel::Engine.root.join('app/views/cloud_model/host/etc/sysctl_conf.erb')) }

  it 'raises the kernel key quota the containers of a host share' do
    expect(content).to match(/^kernel\.keys\.maxkeys = 20000$/)
    expect(content).to match(/^kernel\.keys\.maxbytes = 2000000$/)
  end
end
