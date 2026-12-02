module CloudModel
  # Memory a host can still hand out, from the parsed check_mk `system`
  # section. MemAvailable leaves the ZFS ARC out, so on a ZFS host it reads as
  # nearly full once the ARC has grown. The ARC gives memory back under
  # pressure, but never below c_min and never the buffers in use, so only
  # the evictable part above c_min counts as available.
  module MemAvailability
    ARC_EVICTABLE = %w(mru_evictable_data mru_evictable_metadata mfu_evictable_data mfu_evictable_metadata).freeze

    module_function

    # @param arc [Hash, nil] the `zfs_arc` section (bytes)
    # @return [Integer] ARC bytes the kernel can reclaim
    def arc_reclaimable_bytes arc
      return 0 unless arc.is_a?(Hash) and arc['size']
      above_min = arc['size'].to_i - arc['c_min'].to_i
      evictable = ARC_EVICTABLE.sum { |k| arc[k].to_i }
      [[evictable, above_min].min, 0].max
    end

    # @param sys_info [Hash] the parsed `system` section with `mem` (kB) and,
    #   on ZFS hosts, `zfs_arc` (bytes); pass `arc: false` for guests, which
    #   would otherwise be credited with the host's cache
    # @return [Integer, nil] available kB, nil without memory data
    def available_kb sys_info, arc: true
      return nil unless sys_info and mem = sys_info['mem']
      available = mem['mem_available'].to_i
      available += arc_reclaimable_bytes(sys_info['zfs_arc']) / 1024 if arc
      available
    end

    # @return [Float, nil] used memory in percent of MemTotal
    def usage_percentage sys_info, arc: true
      return nil unless sys_info and mem = sys_info['mem']
      total = mem['mem_total'].to_i
      return nil if total <= 0
      100.0 * (total - available_kb(sys_info, arc: arc)) / total
    end
  end
end
