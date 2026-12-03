# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Workers::Services::OllamaWorker do
  let(:host) { double CloudModel::Host }
  let(:guest) { double CloudModel::Guest, host: host, deploy_path: '/var/lib/lxc/test/rootfs' }
  let(:lxc) { double CloudModel::LxdContainer, guest: guest }
  let(:model) { CloudModel::Services::Ollama.new models: %w[qwen3:8b], custom_models: { 'team/persona:v1' => "FROM qwen3:8b\nSYSTEM hi" } }
  subject { CloudModel::Workers::Services::OllamaWorker.new lxc, model }

  it { expect(subject.modelfile_name('team/persona:v1')).to eq 'team_persona_v1.Modelfile' }

  describe 'write_config' do
    before do
      allow(subject).to receive(:comment_sub_step)
      allow(subject).to receive(:chroot!)
      allow(subject).to receive(:render_to_guest)
      allow(subject).to receive(:upload_to_guest)
    end

    it 'should render the environment and the model sync script' do
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/default/ollama', '/etc/default/ollama', 0644, guest: guest, model: model)
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/usr/local/sbin/ollama-models', '/usr/local/sbin/ollama-models', 0755, guest: guest, model: model, worker: subject)
      subject.write_config
    end

    it 'should write the Modelfiles into a fresh directory' do
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', 'rm -rf /etc/ollama/modelfiles && mkdir -p /etc/ollama/modelfiles', anything).ordered
      expect(subject).to receive(:upload_to_guest).with("FROM qwen3:8b\nSYSTEM hi", '/etc/ollama/modelfiles/team_persona_v1.Modelfile', '0644').ordered
      subject.write_config
    end

    it 'should hand the models directory (a fresh volume too) to the service user' do
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', 'mkdir -p /var/lib/ollama/models && chown ollama:ollama /var/lib/ollama /var/lib/ollama/models', anything)
      subject.write_config
    end
  end

  describe 'auto_start' do
    before do
      allow(subject).to receive(:comment_sub_step)
      allow(subject).to receive(:render_to_remote)
      allow(host).to receive(:exec)
    end

    it 'should enable the model sync and the server' do
      expect(subject).to receive(:render_to_remote).with('/cloud_model/guest/etc/systemd/system/ollama_models.service', '/var/lib/lxc/test/rootfs/etc/systemd/system/ollama_models.service', 0644, model: model)
      expect(host).to receive(:exec).with('ln -sf /etc/systemd/system/ollama_models.service /var/lib/lxc/test/rootfs/etc/systemd/system/multi-user.target.wants/')
      expect(host).to receive(:exec).with('ln -sf /lib/systemd/system/ollama.service /var/lib/lxc/test/rootfs/etc/systemd/system/multi-user.target.wants/')
      subject.auto_start
    end
  end
end
