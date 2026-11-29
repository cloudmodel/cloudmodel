# encoding: UTF-8

require 'spec_helper'

describe CloudModel::HostTemplate do
  it { expect(subject).to have_timestamps }

  it { expect(subject).to have_field(:os_version).of_type String }
  it { expect(subject).to have_field(:arch).of_type String }

  it { expect(subject).to have_enum(:build_state).with_values(
    0x00 => :pending,
    0x01 => :running,
    0x05 => :packaging,
    0x10 => :downloading,
    0xf0 => :finished,
    0xf1 => :failed,
    0xff => :not_started
  ).with_default_value_of(:not_started) }
  it { expect(subject).to have_field(:build_last_issue).of_type(String) }

  let(:host) { double CloudModel::Host, id: BSON::ObjectId.new, arch: 'MOS6502', effective_os_version: 'debian-12', virtualizer: 'lxd'}

  describe '#buildable_build_states' do
    it 'should return buildable states' do
      expect(CloudModel::HostTemplate.buildable_build_states).to eq [:finished, :failed, :not_started]
    end
  end

  describe 'buildable?' do
    it 'should be true if current build state is buildable' do
      subject.build_state = :finished
      expect(subject.buildable?).to eq true
    end

    it 'should be false if current build state is not buildable' do
      subject.build_state = :pending
      expect(subject.buildable?).to eq false
    end
  end

  describe '#latest_created_at' do
    it 'should get creation of latest successfully build template' do
      scoped = double
      collection = double
      created_at = Time.now - 10.days
      allow(CloudModel::HostTemplate).to receive(:scoped).and_return scoped
      allow(scoped).to receive(:where).with(build_state_id: 0xf0).and_return collection
      expect(collection).to receive(:max).with(:created_at).and_return created_at

      expect(CloudModel::HostTemplate.latest_created_at).to eq created_at
    end
  end

  describe '#new_template_to_build' do
    it 'should create new HostTemplateWorker' do
      template = double
      expect(CloudModel::HostTemplate).to receive(:create).with(arch: 'MOS6502', os_version: 'debian-12', virtualizer: 'lxd').and_return template
      expect(CloudModel::HostTemplate.new_template_to_build host).to eq template
    end
  end

  describe '#build!' do
    it 'should create new template and build it' do
      template = double CloudModel::HostTemplate

      expect(CloudModel::HostTemplate).to receive(:new_template_to_build).with(host).and_return template
      expect(template).to receive(:build!).with(host, {})

      CloudModel::HostTemplate.build! host
    end

    it 'should pass options to build process' do
      options = double
      template = double CloudModel::HostTemplate

      expect(CloudModel::HostTemplate).to receive(:new_template_to_build).with(host).and_return template
      expect(template).to receive(:build!).with(host, options)

      CloudModel::HostTemplate.build! host, options
    end
  end

  describe 'build' do
    it 'should enqueue job to build HostTemplate' do
      job = double "ActiveJob"
      expect(CloudModel::HostTemplateJobs::BuildJob).to receive(:perform_later).with(subject.id.to_s, host.id.to_s).and_return job

      allow(subject).to receive(:buildable?).and_return true

      expect(subject.build host).to eq job
    end

    it 'should set build_state to :pending' do
      job = double "ActiveJob"
      expect(CloudModel::HostTemplateJobs::BuildJob).to receive(:perform_later).with(subject.id.to_s, host.id.to_s).and_return job
      allow(subject).to receive(:buildable?).and_return true

      expect(subject.build host).to eq job

      expect(subject.build_state).to eq :pending
    end

    it 'should return false and not enqueue job if not buildable' do
      expect(CloudModel::HostTemplateJobs::BuildJob).not_to receive(:perform_later)

      allow(subject).to receive(:buildable?).and_return false

      expect(subject.build host).to eq false
      expect(subject.build_state).to eq :not_started
    end

    it 'should allow to force enqueue build if not buildable' do
      job = double "ActiveJob"
      expect(CloudModel::HostTemplateJobs::BuildJob).to receive(:perform_later).with(subject.id.to_s, host.id.to_s).and_return job

      allow(subject).to receive(:buildable?).and_return false

      expect(subject.build host, force:true).to eq job
      expect(subject.build_state).to eq :pending
    end

    it 'should mark template build as failed if enqueue job raises anerror' do
      expect(CloudModel::HostTemplateJobs::BuildJob).to receive(:perform_later).with(subject.id.to_s, host.id.to_s).and_raise 'Rake failed to call'

      expect(subject.build host).to eq false
      expect(subject.build_state).to eq :failed
      expect(subject.build_last_issue).to eq 'Unable to enqueue job! Try again later.'
    end
  end

  describe 'worker' do
    it 'should return worker for HostTemplate' do
      worker = double CloudModel::Workers::HostTemplateWorker
      expect(CloudModel::Workers::HostTemplateWorker).to receive(:new).with(host).and_return worker
      expect(subject.worker host).to eq worker
    end
  end

  describe 'build!' do
    it 'should call worker to build HostTemplate' do
      worker = double CloudModel::Workers::HostTemplateWorker, build_template: true
      expect(subject).to receive(:worker).and_return worker
      allow(subject).to receive(:buildable?).and_return true

      expect(subject.build! host).to eq true
      expect(subject.build_state).to eq :pending
    end

    it 'should return false and not run worker if not buildable' do
      expect(subject).not_to receive(:worker)
      allow(subject).to receive(:buildable?).and_return false

      expect(subject.build! host).to eq false
      expect(subject.build_state).to eq :not_started
    end

    it 'should allow to force build if not buildable' do
      worker = double CloudModel::Workers::HostTemplateWorker, build_template: true
      expect(subject).to receive(:worker).and_return worker
      allow(subject).to receive(:buildable?).and_return false

      expect(subject.build! host, force:true).to eq true
    end

    it 'should pass template type and options to worker build_template' do
      worker = double CloudModel::Workers::HostTemplateWorker, build_template: true
      allow(subject).to receive(:worker).and_return worker
      allow(subject).to receive(:buildable?).and_return true

      expect(worker).to receive(:build_template).with(subject, {debug: true}).and_return true

      expect(subject.build! host, debug: true).to eq true
    end
  end

  describe '.useable_for' do
    def finished attrs
      CloudModel::HostTemplate.create!({arch: 'MOS6502', build_state: :finished}.merge(attrs))
    end

    it 'treats templates without a virtualizer as LXD ones of the same OS' do
      unset = finished os_version: 'debian-12'
      lxd = finished os_version: 'debian-12', virtualizer: 'lxd'
      finished os_version: 'debian-13', virtualizer: 'incus'
      finished os_version: 'debian-12', arch: 'amd64'

      expect(subject.class.useable_for(host).to_a).to eq [unset, lxd]
    end

    it 'only offers Incus templates of the OS to an Incus host' do
      incus_host = double CloudModel::Host, arch: 'MOS6502', effective_os_version: 'debian-13', virtualizer: 'incus'
      finished os_version: 'debian-12'
      finished os_version: 'debian-13', virtualizer: 'lxd'
      incus = finished os_version: 'debian-13', virtualizer: 'incus'
      finished os_version: 'debian-13', virtualizer: 'incus', build_state: :failed

      expect(subject.class.useable_for(incus_host).to_a).to eq [incus]
    end
  end

  describe '#last_useable' do
    it 'should get latest finished template for given host arch' do
      template = double subject.class
      expect(subject.class).to receive(:useable_for).with(host).and_return [template]
      expect(subject.class.last_useable host).to eq template
    end

    it 'should build new template if non is found' do
      template = double subject.class
      options = double
      expect(subject.class).to receive(:useable_for).with(host).and_return []
      expect(subject.class).to receive(:new_template_to_build).with(host).and_return template

      # NO pending pre-set: build! guards on buildable? and a pending state
      # made it silently skip the build
      expect(template).not_to receive(:build_state=)
      expect(template).to receive(:build!).with(host, options).and_return template

      expect(subject.class.last_useable host, options).to eq template
    end

    it 'raises a clear error when the build was skipped or failed' do
      template = double subject.class
      allow(subject.class).to receive(:useable_for).and_return []
      allow(subject.class).to receive(:new_template_to_build).and_return template
      allow(template).to receive(:build!).and_return false
      allow(template).to receive(:reload).and_return template
      allow(template).to receive(:build_state).and_return :not_started
      allow(template).to receive(:build_last_issue).and_return nil

      expect { subject.class.last_useable host }.to raise_error(/Failed to build host template/)
    end
  end

  describe 'tarball' do
    it 'should return path to templates tarball' do
      expect(subject.tarball).to eq "/cloud/templates/host/#{subject.id}.tar.gz"
    end
  end
end