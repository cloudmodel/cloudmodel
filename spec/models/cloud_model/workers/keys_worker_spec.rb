# encoding: UTF-8

require 'spec_helper'
require 'tmpdir'

describe CloudModel::Workers::KeysWorker do
  before do
    allow(CloudModel::Host).to receive(:all).and_return([])
  end

  subject { CloudModel::Workers::KeysWorker.new }

  let(:old_public_key) { 'ssh-rsa AAAAoldblob root@admin' }
  let(:new_public_key) { 'ssh-ed25519 AAAAnewblob cloudmodel@admin 2026-12' }

  describe '#initialize' do
    it 'should set host to a MockHost' do
      expect(subject.instance_variable_get(:@host)).to be_a CloudModel::Workers::MockHost
    end

    it 'should set hosts from Host.all' do
      hosts = [double('host1'), double('host2')]
      allow(CloudModel::Host).to receive(:all).and_return(hosts)
      worker = CloudModel::Workers::KeysWorker.new
      expect(worker.instance_variable_get(:@hosts)).to eq hosts
    end
  end

  describe '#new_key_pair' do
    it 'should be an ed25519 pair beside the configured key' do
      allow(CloudModel.config).to receive(:ssh_key_file).and_return('/secure/root_key')

      expect(subject.new_key_pair.private_key_file).to eq '/secure/root_key.new'
      expect(subject.new_key_pair.type).to eq 'ed25519'
      expect(subject.new_key_pair.bits).to be_nil
    end
  end

  describe '#key_blob' do
    it 'should take the key body out of a public key line' do
      expect(subject.key_blob(new_public_key)).to eq 'AAAAnewblob'
    end

    it 'should be empty for nothing' do
      expect(subject.key_blob(nil)).to eq ''
    end
  end

  describe '#add_new_ssh_key' do
    it 'should append the public key unless it is there, keeping the other lines' do
      host = double 'host'
      subject.instance_variable_set :@new_public_key, new_public_key

      expect(host).to receive(:exec!) do |command, _message|
        expect(command).to include 'grep -qF AAAAnewblob /root/.ssh/authorized_keys ||'
        expect(command).to include '>> /root/.ssh/authorized_keys'
        expect(command).not_to match(/[^>]> \/root\/\.ssh\/authorized_keys/)
      end
      subject.add_new_ssh_key(host)
    end
  end

  describe '#remove_old_ssh_key' do
    before do
      subject.instance_variable_set :@new_public_key, new_public_key
      subject.instance_variable_set :@old_public_key, old_public_key
    end

    it 'should take out only the line of the old key' do
      host = double 'host'
      expect(host).to receive(:exec!) do |command, _message|
        expect(command).to include 'grep -vF AAAAoldblob /root/.ssh/authorized_keys > /root/.ssh/authorized_keys.rotate'
        expect(command).to include 'grep -qF AAAAnewblob /root/.ssh/authorized_keys.rotate &&'
        expect(command).to include 'mv /root/.ssh/authorized_keys.rotate /root/.ssh/authorized_keys'
      end
      subject.remove_old_ssh_key(host)
    end

    it 'should refuse when the old key is the new key' do
      subject.instance_variable_set :@old_public_key, new_public_key
      host = double 'host'
      expect(host).not_to receive(:exec!)
      expect { subject.remove_old_ssh_key(host) }.to raise_error(/No old key/)
    end
  end

  describe '#verify_new_ssh_key' do
    it 'should drop the open session and run a command over a new one' do
      connection = double 'connection'
      host = double 'host', id: 'h1', ssh_connections: { 'h1' => connection }

      expect(connection).to receive(:close)
      expect(host).to receive(:exec!).with('true', 'The new key is not accepted')

      subject.verify_new_ssh_key(host)
      expect(host.ssh_connections).to be_empty
    end
  end

  context 'with key files on disk' do
    around do |example|
      Dir.mktmpdir do |dir|
        @dir = dir
        example.run
      end
    end

    let(:key_file) { File.join @dir, 'id_rsa' }

    before do
      allow(CloudModel.config).to receive(:ssh_key_file).and_return(key_file)
      File.write key_file, 'old private'
      File.write "#{key_file}.pub", "#{old_public_key}\n"
      File.write File.join(@dir, 'zfs_sync'), 'another key'
    end

    describe '#create_ssh_priv_key' do
      it 'should generate a fresh pair, replacing a leftover one' do
        File.write "#{key_file}.new", 'leftover'
        pair = subject.new_key_pair
        expect(pair).to receive(:ensure!) do
          expect(File.exist?("#{key_file}.new")).to eq false
          true
        end

        subject.create_ssh_priv_key
      end
    end

    describe '#read_ssh_pub_keys' do
      it 'should read the new and the current public key' do
        File.write "#{key_file}.new.pub", "#{new_public_key}\n"

        subject.read_ssh_pub_keys
        expect(subject.instance_variable_get(:@new_public_key)).to eq new_public_key
        expect(subject.instance_variable_get(:@old_public_key)).to eq old_public_key
      end

      it 'should derive the current public key when its file is missing' do
        File.write "#{key_file}.new.pub", "#{new_public_key}\n"
        File.delete "#{key_file}.pub"
        expect(subject).to receive(:local_exec!).with("ssh-keygen -y -f #{key_file}", anything).and_return("#{old_public_key}\n")

        subject.read_ssh_pub_keys
        expect(subject.instance_variable_get(:@old_public_key)).to eq old_public_key
      end

      it 'should refuse when both are the same key' do
        File.write "#{key_file}.new.pub", "ssh-rsa AAAAoldblob again\n"

        expect { subject.read_ssh_pub_keys }.to raise_error(/nothing to rotate/)
      end
    end

    describe '#update_ssh_priv_key and #remove_old_key_files' do
      before do
        File.write "#{key_file}.new", 'new private'
        File.write "#{key_file}.new.pub", "#{new_public_key}\n"
      end

      it 'should put the new pair in place and leave the other files alone' do
        subject.update_ssh_priv_key

        expect(File.read(key_file)).to eq 'new private'
        expect(File.read("#{key_file}.pub").strip).to eq new_public_key
        expect(File.stat(key_file).mode & 0777).to eq 0600
        expect(File.read(File.join(@dir, 'zfs_sync'))).to eq 'another key'
        expect(Dir.glob("#{key_file}.old-*").size).to eq 2
        expect(File.exist?("#{key_file}.new")).to eq false
      end

      it 'should delete the old pair at the end' do
        subject.update_ssh_priv_key
        subject.remove_old_key_files

        expect(Dir.glob("#{key_file}.old-*")).to be_empty
        expect(Dir.children(@dir).sort).to eq %w[id_rsa id_rsa.pub zfs_sync]
      end
    end
  end

  describe '#renew' do
    it 'should check the new key on every host before the old one is removed' do
      steps = nil
      allow(subject).to receive(:run_steps) { |_stage, given, _options| steps = given }
      allow(subject).to receive(:distance_of_time_in_words_to_now).and_return('5 minutes')

      expect { subject.renew }.to output(/Finished/).to_stdout

      order = steps.first.last.map { |step| step[1] }
      expect(order).to eq %i[create_ssh_priv_key read_ssh_pub_keys add_new_ssh_key update_ssh_priv_key verify_new_ssh_key remove_old_ssh_key remove_old_key_files]
    end
  end
end
