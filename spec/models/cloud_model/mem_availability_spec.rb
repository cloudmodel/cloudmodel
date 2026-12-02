# encoding: UTF-8

require 'spec_helper'

describe CloudModel::MemAvailability do
  describe '.arc_reclaimable_bytes' do
    it 'should be 0 without ARC data' do
      expect(described_class.arc_reclaimable_bytes(nil)).to eq 0
      expect(described_class.arc_reclaimable_bytes({})).to eq 0
    end

    it 'should count only the evictable lists' do
      arc = {'size' => 1000, 'c_min' => 100, 'mru_evictable_data' => 200, 'mru_evictable_metadata' => 10,
             'mfu_evictable_data' => 300, 'mfu_evictable_metadata' => 5}
      expect(described_class.arc_reclaimable_bytes(arc)).to eq 515
    end

    it 'should never take the ARC below c_min' do
      arc = {'size' => 1000, 'c_min' => 800, 'mfu_evictable_data' => 900}
      expect(described_class.arc_reclaimable_bytes(arc)).to eq 200
    end

    it 'should never be negative when the ARC sits below c_min' do
      arc = {'size' => 100, 'c_min' => 800, 'mfu_evictable_data' => 50}
      expect(described_class.arc_reclaimable_bytes(arc)).to eq 0
    end
  end

  describe '.usage_percentage' do
    let(:sys_info) { {
      'mem' => {'mem_total' => '1000 kB', 'mem_available' => '250 kB'},
      'zfs_arc' => {'size' => 500 * 1024, 'c_min' => 100 * 1024, 'mfu_evictable_data' => 300 * 1024}
    } }

    it 'should add the reclaimable ARC to MemAvailable' do
      expect(described_class.available_kb(sys_info)).to eq 550
      expect(described_class.usage_percentage(sys_info)).to eq 45.0
    end

    it 'should ignore the ARC when asked to' do
      expect(described_class.usage_percentage(sys_info, arc: false)).to eq 75.0
    end

    it 'should be MemAvailable alone without ARC data' do
      expect(described_class.usage_percentage({'mem' => sys_info['mem']})).to eq 75.0
    end

    it 'should be nil without memory data' do
      expect(described_class.usage_percentage({})).to be_nil
      expect(described_class.usage_percentage(nil)).to be_nil
      expect(described_class.usage_percentage({'mem' => {'mem_total' => '0'}})).to be_nil
    end
  end
end
