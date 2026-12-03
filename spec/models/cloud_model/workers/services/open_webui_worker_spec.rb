# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Workers::Services::OpenWebuiWorker do
  let(:host) { double CloudModel::Host }
  let(:guest) { double CloudModel::Guest, host: host, deploy_path: '/var/lib/lxc/test/rootfs' }
  let(:lxc) { double CloudModel::LxdContainer, guest: guest }
  let(:model) { CloudModel::Services::OpenWebui.new custom_css: 'body { color: red; }' }
  subject { CloudModel::Workers::Services::OpenWebuiWorker.new lxc, model }

  describe 'write_config' do
    before do
      allow(subject).to receive(:comment_sub_step)
      allow(subject).to receive(:chroot!)
      allow(subject).to receive(:mkdir_p)
      allow(subject).to receive(:render_to_guest)
      allow(subject).to receive(:render_to_remote)
      allow(subject).to receive(:upload_to_guest)
      allow(model).to receive(:save).and_return true
      allow(model).to receive(:oidc?).and_return false
    end

    it 'should generate and save the session key' do
      expect(model).to receive(:save)
      subject.write_config
      expect(model.secret_key).to be_present
    end

    it 'should raise instead of rendering a key the database does not hold' do
      allow(model).to receive(:save).and_return false
      allow(model).to receive_message_chain(:errors, :full_messages).and_return ['invalid']
      expect(subject).not_to receive(:render_to_guest)
      expect { subject.write_config }.to raise_error(/Could not store the generated Open WebUI key: invalid/)
    end

    it 'should render the environment readable by the service user only and the style sheet' do
      expect(subject).to receive(:render_to_guest).with('/cloud_model/guest/etc/open_webui/env', '/etc/open-webui/env', 0640, guest: guest, model: model)
      expect(subject).to receive(:upload_to_guest).with('body { color: red; }', '/etc/open-webui/custom.css', '0644')
      expect(subject).to receive(:chroot!).with('/var/lib/lxc/test/rootfs', %r{chown root:open-webui /etc/open-webui/env && chmod 640 /etc/open-webui/env}, anything)
      subject.write_config
    end

    it 'should add the streaming and style sheet snippet to the guest´s nginx' do
      expect(subject).to receive(:render_to_remote).with('/cloud_model/guest/etc/nginx/server.d/open_webui.conf', '/var/lib/lxc/test/rootfs/etc/nginx/server.d/open_webui.conf', 0644, guest: guest, model: model)
      subject.write_config
    end
  end
end
