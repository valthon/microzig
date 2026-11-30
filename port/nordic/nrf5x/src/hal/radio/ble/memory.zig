//! Static SoftDevice Controller pool for one central and one peripheral link.
const std = @import("std");

pub const central_count = 1;
pub const peripheral_count = 1;
pub const advertising_set_count = 1;

// Default legacy buffer sizes and counts from sdk-nrfxlib v3.4.2 sdc.h.
pub const tx_packet_size = 27;
pub const rx_packet_size = 27;
pub const tx_packet_count = 3;
pub const rx_packet_count = 2;
pub const advertising_buffer_size = 31;
pub const scan_buffer_count = 3;
pub const filter_accept_list_size = 8;
pub const pool_alignment = 8; // sdk-nrfxlib v3.4.2 sdc.h, sdc_enable.

/// The controller reports its actual requirement through sdc_cfg_set(SDC_CFG_TYPE_NONE).
pub const pool_size = pool_bound(@import("nrf_sdc"));

fn pool_bound(comptime sdc: type) usize {
    return @intCast(
        central_count * sdc.SDC_MEM_PER_CENTRAL_LINK(tx_packet_size, rx_packet_size, tx_packet_count, rx_packet_count) +
            sdc.SDC_MEM_CENTRAL_LINKS_SHARED +
            peripheral_count * sdc.SDC_MEM_PER_PERIPHERAL_LINK(tx_packet_size, rx_packet_size, tx_packet_count, rx_packet_count) +
            sdc.SDC_MEM_PERIPHERAL_LINKS_SHARED +
            advertising_set_count * sdc.SDC_MEM_PER_ADV_SET(advertising_buffer_size) +
            sdc.SDC_MEM_SCAN(scan_buffer_count) +
            sdc.SDC_MEM_INITIATOR +
            sdc.SDC_MEM_FAL(filter_accept_list_size),
    );
}

// sdk-nrfxlib v3.4.2 sdc.h formulas, specialized to the legacy configuration.
// Each link's base includes one default packet buffer in each direction.
const PinnedMacros = struct {
    const SDC_MEM_CENTRAL_LINKS_SHARED = 21;
    const SDC_MEM_PERIPHERAL_LINKS_SHARED = 17;
    const SDC_MEM_INITIATOR = 384;

    fn additional_link_bytes(tx_size: usize, rx_size: usize, tx_count: usize, rx_count: usize) usize {
        const overhead = 15;
        const default_buffers = 2 * (27 + overhead);
        return tx_count * (tx_size + overhead) + rx_count * (rx_size + overhead) - default_buffers;
    }

    fn SDC_MEM_PER_CENTRAL_LINK(tx_size: usize, rx_size: usize, tx_count: usize, rx_count: usize) usize {
        return 811 + additional_link_bytes(tx_size, rx_size, tx_count, rx_count);
    }

    fn SDC_MEM_PER_PERIPHERAL_LINK(tx_size: usize, rx_size: usize, tx_count: usize, rx_count: usize) usize {
        return 931 + additional_link_bytes(tx_size, rx_size, tx_count, rx_count);
    }

    fn SDC_MEM_PER_ADV_SET(data_len: usize) usize {
        std.debug.assert(data_len < 255);
        return (5184 + 18 * data_len) / 10;
    }

    fn SDC_MEM_SCAN(buffers: usize) usize {
        return 408 + 104 * buffers;
    }

    fn SDC_MEM_FAL(entries: usize) usize {
        return if (entries > 0) 4 + 8 * entries else 0;
    }
};

test "memory: pool bound equals the SDC_MEM_* formula for the role configuration" {
    try std.testing.expectEqual(3778, comptime pool_bound(PinnedMacros));
}
