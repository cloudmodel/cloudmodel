# encoding: UTF-8

require 'spec_helper'

describe CloudModel::ForgejoReleases do
  let(:table) do
    { 'lts' => { 'line' => '15.0', 'version' => '15.0.11' }, 'current' => { 'line' => '17.0', 'version' => '17.0.1' } }
  end

  it 'ships a release for every channel' do
    described_class.reload!
    described_class::CHANNELS.each do |channel|
      expect(described_class.version(channel)).to match(/\A\d+\.\d+\.\d+\z/)
      expect(described_class.line_of(described_class.version(channel))).to eq described_class.line(channel)
    end
  end

  describe '.version' do
    before { allow(described_class).to receive(:table).and_return table }

    it 'resolves a channel' do
      expect(described_class.version(:lts)).to eq '15.0.11'
      expect(described_class.version('current')).to eq '17.0.1'
    end

    it 'fails loudly for an unknown channel' do
      expect { described_class.version('nightly') }.to raise_error KeyError
    end
  end

  describe '.line_of' do
    it 'cuts the patch level' do
      expect(described_class.line_of('17.0.2')).to eq '17.0'
      expect(described_class.line_of(nil)).to be_nil
    end
  end

  describe '.probe' do
    def release tag, prerelease: false, draft: false
      { 'tag_name' => tag, 'prerelease' => prerelease, 'draft' => draft }
    end

    it 'keeps the newest stable release per line' do
      allow(described_class).to receive(:fetch_releases).with(1).and_return [
        release('v17.0.2'), release('v15.0.12'), release('v17.0.1'), release('v16.0.7'),
        release('v18.0.0-rc1', prerelease: true), release('v15.0.13', draft: true), release('v15.0.10')
      ]
      expect(described_class.probe).to eq('17.0' => '17.0.2', '16.0' => '16.0.7', '15.0' => '15.0.12')
    end

    it 'reads further pages while they are full' do
      full = Array.new(described_class::PAGE_SIZE) { |i| release("v17.0.#{i}") }
      allow(described_class).to receive(:fetch_releases).with(1).and_return full
      allow(described_class).to receive(:fetch_releases).with(2).and_return [release('v15.0.12')]
      expect(described_class.probe).to eq('17.0' => "17.0.#{described_class::PAGE_SIZE - 1}", '15.0' => '15.0.12')
    end
  end

  describe '.resolve' do
    before { allow(described_class).to receive(:table).and_return table }

    it 'moves the LTS line to its newest release and current to the newest line' do
      resolved = described_class.resolve('15.0' => '15.0.12', '16.0' => '16.0.7', '17.0' => '17.0.2')
      expect(resolved).to eq('lts' => { 'line' => '15.0', 'version' => '15.0.12' }, 'current' => { 'line' => '17.0', 'version' => '17.0.2' })
      expect(described_class.diff(table, resolved)).to eq ['lts: 15.0.11 → 15.0.12', 'current: 17.0.1 → 17.0.2']
    end

    it 'keeps the stored LTS release when its line is not in the list' do
      expect(described_class.resolve('17.0' => '17.0.2').dig('lts', 'version')).to eq '15.0.11'
    end
  end

  describe '.to_yaml' do
    it 'writes a file the loader reads back' do
      yaml = described_class.to_yaml(table, date: Date.new(2026, 12, 1))
      expect(YAML.safe_load(yaml)).to eq table
      expect(yaml).to include 'on 2026-12-01'
    end
  end
end
