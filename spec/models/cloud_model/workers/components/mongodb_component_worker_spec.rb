# encoding: UTF-8

require 'spec_helper'

describe CloudModel::Workers::Components::MongodbComponentWorker do
  let(:template) {double os_version: 'ubuntu-22.04'}
  let(:host) {double CloudModel::Host}
  let(:component) {double CloudModel::Components::MongodbComponent, version: nil}
  subject {CloudModel::Workers::Components::MongodbComponentWorker.new template, host, component: component}

  it { expect(subject).to be_a CloudModel::Workers::Components::BaseComponentWorker }

  describe 'build' do
    before do
      allow(subject).to receive :chroot!
    end

    it 'should apt-get mongodb-org with default version 7.0' do
      expect(subject).to receive(:chroot!).with('/tmp/build', "apt-get install gnupg curl -y", "Failed to install key management")

      expect(subject).to receive(:chroot!).with('/tmp/build', "curl -fsSL https://pgp.mongodb.com/server-7.0.asc | sudo gpg -o /usr/share/keyrings/mongodb-server-7.0.gpg --dearmor", "Failed to add mongodb key")
      expect(subject).to receive(:chroot!).with('/tmp/build', "echo 'deb [ arch=amd64,arm64 signed-by=/usr/share/keyrings/mongodb-server-7.0.gpg ] https://repo.mongodb.org/apt/ubuntu jammy/mongodb-org/7.0 multiverse' | sudo tee /etc/apt/sources.list.d/mongodb-org-7.0.list", "Failed to add mongodb to list if repos")

      expect(subject).to receive(:chroot!).with('/tmp/build', "apt-get update", "Failed to update packages")


      expect(subject).to receive(:chroot!).with('/tmp/build', 'apt-get install mongodb-org -y', 'Failed to install mongodb')

      subject.build '/tmp/build'
    end

    it 'should apt-get mongodb-org with specified version' do
      allow(template).to receive(:os_version).and_return 'ubuntu-18.04'
      allow(component).to receive(:version).and_return('5.6')

      expect(subject).to receive(:chroot!).with('/tmp/build', "apt-get install gnupg curl -y", "Failed to install key management")

      expect(subject).to receive(:chroot!).with('/tmp/build', "curl -fsSL https://pgp.mongodb.com/server-5.6.asc | sudo gpg -o /usr/share/keyrings/mongodb-server-5.6.gpg --dearmor", "Failed to add mongodb key")

      expect(subject).to receive(:chroot!).with('/tmp/build', "echo 'deb [ arch=amd64,arm64 signed-by=/usr/share/keyrings/mongodb-server-5.6.gpg ] https://repo.mongodb.org/apt/ubuntu bionic/mongodb-org/5.6 multiverse' | sudo tee /etc/apt/sources.list.d/mongodb-org-5.6.list", "Failed to add mongodb to list if repos")

      expect(subject).to receive(:chroot!).with('/tmp/build', "apt-get update", "Failed to update packages")


      expect(subject).to receive(:chroot!).with('/tmp/build', 'apt-get install libreadline5 mongodb-org -y', 'Failed to install mongodb')

      subject.build '/tmp/build'
    end

    it 'should apt-get mongodb-org with debian' do
      allow(template).to receive(:os_version).and_return 'debian-13'
      allow(component).to receive(:version).and_return('8.6')

      expect(subject).to receive(:chroot!).with('/tmp/build', "apt-get install gnupg curl -y", "Failed to install key management")

      expect(subject).to receive(:chroot!).with('/tmp/build', "curl -fsSL https://pgp.mongodb.com/server-8.6.asc | sudo gpg -o /usr/share/keyrings/mongodb-server-8.6.gpg --dearmor", "Failed to add mongodb key")

      expect(subject).to receive(:chroot!).with('/tmp/build', "echo 'deb [ signed-by=/usr/share/keyrings/mongodb-server-8.6.gpg ] http://repo.mongodb.org/apt/debian trixie/mongodb-org/8.6 main' | sudo tee /etc/apt/sources.list.d/mongodb-org-8.6.list", "Failed to add mongodb to list if repos")

      expect(subject).to receive(:chroot!).with('/tmp/build', "apt-get update", "Failed to update packages")


      expect(subject).to receive(:chroot!).with('/tmp/build', 'apt-get install mongodb-org -y', 'Failed to install mongodb')

      subject.build '/tmp/build'
    end
  end
  describe 'key_name' do
    it 'is the line up to MongoDB 8' do
      allow(subject).to receive(:mongoversion).and_return '8.0'
      expect(subject.key_name).to eq '8.0'
    end

    it 'is the major release from MongoDB 9 on' do
      allow(subject).to receive(:mongoversion).and_return '9.0'
      expect(subject.key_name).to eq '9'
      allow(subject).to receive(:mongoversion).and_return '10.2'
      expect(subject.key_name).to eq '10'
    end
  end

end