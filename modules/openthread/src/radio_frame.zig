//! ABI views for the radio types translate-c cannot translate because of bitfields.
const c = @import("c");

pub const Frame = extern struct {
    psdu: [*]u8,
    length: u16 = 0,
    channel: u8 = 0,
    radio_type: u8 = 0,
    info: FrameInfo = .{ .tx = .{} },
};

const FrameInfo = extern union {
    tx: TxInfo,
    rx: RxInfo,
};

pub const TxInfo = extern struct {
    aes_key: ?*const c.otMacKeyMaterial = null,
    ie_info: ?*c.otRadioIeInfo = null,
    delay_base_time: u32 = 0,
    delay: u32 = 0,
    max_csma_backoffs: u8 = 0,
    max_frame_retries: u8 = 0,
    rx_channel_after_tx_done: u8 = 0,
    power: i8 = c.OT_RADIO_POWER_INVALID,
    flags: packed struct(u8) {
        is_header_updated: bool = false,
        is_a_retx: bool = false,
        csma_ca_enabled: bool = false,
        csl_present: bool = false,
        is_security_processed: bool = false,
        _: u3 = 0,
    } = .{},
    timestamp: u64 = 0,
};

pub const RxInfo = extern struct {
    timestamp: u64,
    ack_frame_counter: u32,
    ack_key_id: u8,
    rssi: i8,
    lqi: u8,
    flags: packed struct(u8) {
        acked_with_frame_pending: bool = false,
        acked_with_sec_enh_ack: bool = false,
        _: u6 = 0,
    } = .{},
};

pub const LinkMetrics = extern struct {
    flags: packed struct(u8) {
        pdu_count: bool = false,
        lqi: bool = false,
        link_margin: bool = false,
        rssi: bool = false,
        reserved: bool = false,
        _: u3 = 0,
    } = .{},
};

pub extern fn otPlatRadioReceiveDone(instance: *c.otInstance, frame: ?*Frame, err: c.otError) void;
pub extern fn otPlatRadioTxStarted(instance: *c.otInstance, frame: *Frame) void;
pub extern fn otPlatRadioTxDone(instance: *c.otInstance, frame: *Frame, ack: ?*Frame, err: c.otError) void;

comptime {
    const check_layout = @import("abi.zig").check_layout;
    check_layout(Frame, c.microzig_RadioFrame);
    check_layout(FrameInfo, c.microzig_RadioFrameInfo);
    check_layout(TxInfo, c.microzig_RadioTxInfo);
    check_layout(RxInfo, c.microzig_RadioRxInfo);
    check_layout(LinkMetrics, c.microzig_LinkMetrics);
}
