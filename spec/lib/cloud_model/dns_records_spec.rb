require 'spec_helper'

describe CloudModel::DnsRecords do
  after { described_class.publishers.clear }

  let(:mx) { { 'name' => 'example.com', 'type' => 'MX', 'value' => '10 mail.example.com.' } }
  let(:spf) { { 'name' => 'example.com', 'type' => 'TXT', 'value' => 'v=spf1 mx -all' } }

  describe '.normalize' do
    it 'turns records into name, type and value as strings, in that order' do
      expect(described_class.normalize([{ value: '10 mail.example.com.', type: :mx, name: 'Example.com.' }])).to eq [mx]
      expect(described_class.normalize([{ value: 'a', type: 'TXT', name: 'x.example.com' }]).first.keys).to eq %w[name type value]
    end

    it 'drops doubles and what is incomplete' do
      expect(described_class.normalize([mx, mx.symbolize_keys, { name: 'example.com', type: 'TXT', value: '' }, nil])).to eq [mx]
    end
  end

  describe '.publish' do
    it 'does nothing without a publisher' do
      expect(described_class.publish(set: [mx], remove: [spf])).to eq []
    end

    it 'hands the records to every publisher and returns what they have taken' do
      first = double 'publisher'
      second = double 'publisher'
      described_class.publishers[:first] = first
      described_class.publishers[:second] = second
      expect(first).to receive(:call).with(set: [mx, spf], remove: []).and_return [mx.symbolize_keys]
      expect(second).to receive(:call).with(set: [mx, spf], remove: []).and_return [spf, mx]

      expect(described_class.publish(set: [mx, spf.symbolize_keys])).to eq [mx, spf]
    end

    it 'does not ask anyone when there is nothing to say' do
      publisher = double 'publisher'
      described_class.publishers[:first] = publisher
      expect(publisher).not_to receive(:call)

      expect(described_class.publish(set: [], remove: [])).to eq []
    end
  end
end
