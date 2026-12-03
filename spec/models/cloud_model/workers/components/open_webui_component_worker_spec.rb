# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Workers::Components::OpenWebuiComponentWorker do
  let(:template) { double 'template', arch: 'amd64' }
  let(:host) { double CloudModel::Host }
  subject { CloudModel::Workers::Components::OpenWebuiComponentWorker.new template, host }

  it { expect(subject).to be_a CloudModel::Workers::Components::BaseComponentWorker }
  it { expect(subject.version).to eq '0.13.5' }

  describe 'build' do
    before do
      allow(subject).to receive :chroot!
      allow(subject).to receive :mkdir_p
      allow(subject).to receive :render_to_remote
    end

    it 'should check the template´s Python before anything is installed' do
      expect(subject).to receive(:chroot!).with('/tmp/build', /apt-get install python3 python3-venv/, 'Failed to install Python').ordered
      expect(subject).to receive(:chroot!).with('/tmp/build', /sys\.version_info\[:2\] < \(3, 13\)/, /needs Python 3\.11 or 3\.12.*debian-12 or ubuntu-24\.04/).ordered
      subject.build '/tmp/build'
    end

    it 'should install the CPU build of PyTorch before Open WebUI and check it' do
      expect(subject).to receive(:chroot!).with('/tmp/build', %r{rm -rf /opt/open-webui && python3 -m venv /opt/open-webui}, anything).ordered
      expect(subject).to receive(:chroot!).with('/tmp/build', %r{/opt/open-webui/bin/python -m pip install --no-cache-dir torch --index-url https://download\.pytorch\.org/whl/cpu}, 'Failed to install PyTorch (CPU)').ordered
      expect(subject).to receive(:chroot!).with('/tmp/build', %r{pip install --no-cache-dir open-webui\\=\\=0\.13\.5}, 'Failed to install open-webui 0.13.5').ordered
      expect(subject).to receive(:chroot!).with('/tmp/build', /assert not torch\.version\.cuda/, 'PyTorch is not the CPU build').ordered
      expect(subject).to receive(:chroot!).with('/tmp/build', /import importlib\.metadata as m, open_webui; assert m\.version\("open-webui"\) == "0\.13\.5"/, 'Open WebUI 0.13.5 not importable').ordered
      subject.build '/tmp/build'
    end

    it 'should create the service user and install the systemd unit' do
      expect(subject).to receive(:chroot!).with('/tmp/build', /adduser --system --home \/var\/lib\/open-webui .* open-webui$/, 'Failed to create open-webui user')
      expect(subject).to receive(:render_to_remote).with('/cloud_model/guest/lib/systemd/system/open_webui.service', '/tmp/build/lib/systemd/system/open_webui.service')
      subject.build '/tmp/build'
    end
  end
end
