require 'spec_helper'

describe CloudModel::Services::Fleet::CpeTranslation do
  it { expect(subject).to be_embedded_in(:service).of_type CloudModel::Services::Fleet }

  it 'needs a software name or a bundle identifier' do
    subject.skip = true
    expect(subject).not_to be_valid
    expect(subject.errors[:software_name]).to be_present

    subject.bundle_identifier = 'com.example.app'
    expect(subject).to be_valid
  end

  it 'needs a product unless the software is skipped' do
    subject.software_name = 'zlib'
    expect(subject).not_to be_valid
    expect(subject.errors[:product]).to be_present

    subject.product = 'zlib'
    expect(subject).to be_valid
  end

  it 'accepts regular expressions in slashes and refuses broken ones' do
    subject.skip = true
    subject.software_name = '/^Talk - .+$/'
    expect(subject).to be_valid

    subject.software_name = '/(?i)^talk/'
    expect(subject).to be_valid

    subject.software_name = '/^Talk (/'
    expect(subject).not_to be_valid
  end

  it 'refuses what Go´s regular expressions do not have' do
    subject.skip = true
    subject.software_name = '/^Talk(?= )/'
    expect(subject).not_to be_valid

    subject.software_name = '/(a)\1/'
    expect(subject).not_to be_valid
  end

  it 'refuses vendors and products that are no CPE names' do
    subject.assign_attributes software_name: 'zlib', vendor: 'Z Lib', product: 'zlib'
    expect(subject).not_to be_valid
    expect(subject.errors[:vendor]).to be_present
  end

  describe 'to_entry' do
    it 'maps a software to vendor and product' do
      subject.assign_attributes software_name: 'zlib', software_source: 'homebrew_packages', vendor: 'zlib', product: 'zlib', note: 'not the other vendor´s'
      expect(subject.to_entry).to eq(
        'software' => { 'name' => ['zlib'], 'source' => ['homebrew_packages'] },
        'filter' => { 'product' => ['zlib'], 'vendor' => ['zlib'] }
      )
    end

    it 'skips a software, whatever vendor and product say' do
      subject.assign_attributes bundle_identifier: 'com.example.app', skip: true, product: 'ignored'
      expect(subject.to_entry).to eq('software' => { 'bundle_identifier' => ['com.example.app'] }, 'filter' => { 'skip' => true })
    end

    it 'leaves a blank vendor out' do
      subject.assign_attributes software_name: 'go', product: 'go'
      expect(subject.to_entry['filter']).to eq('product' => ['go'])
    end
  end
end
