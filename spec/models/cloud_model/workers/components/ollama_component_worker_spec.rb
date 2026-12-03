# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Workers::Components::OllamaComponentWorker do
  let(:template) { double 'template', arch: 'amd64' }
  let(:host) { double CloudModel::Host }
  subject { CloudModel::Workers::Components::OllamaComponentWorker.new template, host }

  it { expect(subject).to be_a CloudModel::Workers::Components::BaseComponentWorker }
  it { expect(subject.version).to eq '0.40.19' }

  it 'should install the release pinned on the component' do
    worker = CloudModel::Workers::Components::OllamaComponentWorker.new template, host, component: CloudModel::Components::OllamaComponent.new(version: '0.41.0')
    expect(worker.version).to eq '0.41.0'
  end

  describe 'build' do
    before do
      allow(subject).to receive :chroot!
      allow(subject).to receive :mkdir_p
      allow(subject).to receive :render_to_remote
    end

    it 'should refuse architectures Ollama publishes no build for' do
      allow(template).to receive(:arch).and_return 'MOS6502'
      expect(subject).not_to receive(:chroot!)
      expect { subject.build '/tmp/build' }.to raise_error(RuntimeError, /amd64, arm64 only, not for MOS6502/)
    end

    it 'should create the ollama user with the models below its home' do
      expect(subject).to receive(:chroot!).with('/tmp/build', /adduser --system --home \/var\/lib\/ollama .* ollama$/, 'Failed to create ollama user')
      expect(subject).to receive(:chroot!).with('/tmp/build', %r{mkdir -p /var/lib/ollama/models /etc/ollama/modelfiles && chown -R ollama:ollama /var/lib/ollama}, 'Failed to create ollama directories')
      subject.build '/tmp/build'
    end

    it 'should download, check, unpack and strip the GPU runtimes in that order' do
      expect(subject).to receive(:chroot!).with('/tmp/build', %r{releases/download/v0\.40\.19/sha256sum\.txt .*releases/download/v0\.40\.19/ollama-linux-amd64\.tar\.zst}, 'Failed to download ollama 0.40.19 (amd64)').ordered
      expect(subject).to receive(:chroot!).with('/tmp/build', /grep -E .*ollama-linux-amd64.*tar.* sha256sum\.txt \| sed .* \| sha256sum -c --strict -/, 'Checksum of ollama-linux-amd64.tar.zst does not match the release\'s sha256sum.txt').ordered
      expect(subject).to receive(:chroot!).with('/tmp/build', %r{zstd -dc /tmp/ollama/ollama-linux-amd64\.tar\.zst \| tar -xf - -C /usr/local}, 'Failed to install ollama').ordered
      expect(subject).to receive(:chroot!).with('/tmp/build', 'cd /usr/local/lib/ollama && rm -rf cuda_* rocm* vulkan* mlx*', 'Failed to drop the GPU runtimes').ordered
      expect(subject).to receive(:chroot!).with('/tmp/build', /ollama --version .*grep -q 0\.40\.19/, 'Ollama binary not runnable').ordered
      subject.build '/tmp/build'
    end

    it 'should install the systemd unit' do
      expect(subject).to receive(:render_to_remote).with('/cloud_model/guest/lib/systemd/system/ollama.service', '/tmp/build/lib/systemd/system/ollama.service')
      subject.build '/tmp/build'
    end
  end
end
