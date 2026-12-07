# encoding: UTF-8

require 'spec_helper'

describe CloudModel::AccessLog::CountryDatabase do
  # A tree that sends every address starting with a 0 bit to the first given
  # country and the others to the second
  def file first, second, edition: nil
    index = ->(code) { CloudModel::AccessLog::CountryDatabase::COUNTRIES.index(code) + CloudModel::AccessLog::CountryDatabase::COUNTRY_BEGIN }
    pointer = ->(number) { [number & 0xFF, (number >> 8) & 0xFF, (number >> 16) & 0xFF].pack('C3') }
    data = pointer.(index.(first)) + pointer.(index.(second))
    data += "\xFF\xFF\xFF".b + edition.chr.b if edition
    data
  end

  it 'should find the country of an address' do
    subject = CloudModel::AccessLog::CountryDatabase.new file('DE', 'US'), file('FR', 'JP')

    expect(subject.country('10.1.2.3')).to eq 'DE'
    expect(subject.country('203.0.113.7')).to eq 'US'
    expect(subject.country('2001:db8::1')).to eq 'FR'
    expect(subject.country('::ffff:203.0.113.7')).to eq 'US'
  end

  it 'should know nothing about what is no address, unknown, or without its file' do
    subject = CloudModel::AccessLog::CountryDatabase.new file('--', 'US')

    expect(subject.country('not an address')).to be_nil
    expect(subject.country('10.1.2.3')).to be_nil
    expect(subject.country('2001:db8::1')).to be_nil
  end

  it 'should refuse files of another edition' do
    expect { CloudModel::AccessLog::CountryDatabase.new file('DE', 'US', edition: 2) }.to raise_error ArgumentError, /not a country file/
    expect { CloudModel::AccessLog::CountryDatabase.new file('DE', 'US', edition: 1) }.not_to raise_error
    expect { CloudModel::AccessLog::CountryDatabase.new 'abc' }.to raise_error ArgumentError, /too short/
  end
end
