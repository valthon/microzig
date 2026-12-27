//! What the IEEE 802.15.4 driver asks of RAIL and of the chip, as a table that
//! host tests can replace. See docs/design/efr32-ieee802154.md.

/// The bits of `sl_rail_events_t` that the driver uses, at RAIL's positions.
pub const Events = packed struct(u64) {
    _0: u1 = 0,
    rx_ack_timeout: bool = false,
    _2: u1 = 0,
    rx_packet_received: bool = false,
    _4: u2 = 0,
    rx_sync_detect: bool = false,
    _7: u1 = 0,
    rx_frame_error: bool = false,
    _9: u1 = 0,
    rx_fifo_overflow: bool = false,
    rx_address_filtered: bool = false,
    _12: u4 = 0,
    rx_packet_aborted: bool = false,
    rx_filter_passed: bool = false,
    _18: u3 = 0,
    data_request_command: bool = false,
    _22: u2 = 0,
    tx_packet_sent: bool = false,
    txack_packet_sent: bool = false,
    tx_aborted: bool = false,
    txack_aborted: bool = false,
    tx_blocked: bool = false,
    txack_blocked: bool = false,
    tx_underflow: bool = false,
    txack_underflow: bool = false,
    tx_channel_clear: bool = false,
    tx_channel_busy: bool = false,
    _34: u2 = 0,
    tx_started: bool = false,
    tx_scheduled_tx_missed: bool = false,
    _38: u3 = 0,
    cal_needed: bool = false,
    _42: u22 = 0,

    pub fn bits(self: Events) u64 {
        return @bitCast(self);
    }

    pub fn with(self: Events, other: Events) Events {
        return @bitCast(self.bits() | other.bits());
    }

    pub fn without(self: Events, other: Events) Events {
        return @bitCast(self.bits() & ~other.bits());
    }

    pub fn has_any(self: Events, other: Events) bool {
        return self.bits() & other.bits() != 0;
    }
};

pub const Status = enum { ok, invalid_parameter, invalid_state, other };

pub const Handlers = struct {
    /// RAIL's events callback.
    events: *const fn (Events) void,
    /// `sl_railcb_assert_failed`, with RAIL's code.
    assertion: *const fn (u32) void,
};

pub const TimeMode = enum { absolute, delay };
pub const IdleMode = enum { idle, abort, force_shutdown_clear_flags };
/// `sl_rail_scheduled_tx_during_rx_t`.
pub const DuringRx = enum { postpone, abort };

/// `sl_rail_radio_state_detail_t`, without what the driver does not read.
pub const RadioState = struct { receive: bool, transmit: bool, active: bool };

pub const TxOptions = struct { wait_for_ack: bool = false, cca_only: bool = false };

/// `sl_rail_csma_config_t`.
pub const Csma = struct {
    min_exponent: u8 = 3,
    max_exponent: u8 = 5,
    tries: u8 = 5,

    /// `cca_backoff_us`: the standard's unit of the random backoffs. With both
    /// exponents 0 RAIL takes it for a fixed delay in front of the assessment.
    pub fn backoff_us(self: Csma) u16 {
        return if (self.max_exponent == 0) 0 else 320;
    }
};

pub const RxOptions = struct { ignore_crc_errors: bool = false, disable_frame_detection: bool = false };

/// A complete received packet, from its info and its details.
pub const Packet = struct {
    /// MAC frame and FCS, without the PHR.
    len: u8,
    crc_passed: bool,
    is_ack: bool,
    channel: u8,
    rssi: i8,
    lqi: u8,
    /// End of the sync word on RAIL's clock.
    sync_end: u32,
};

pub const Preamble = struct { status: Status, time: u32 };

pub const max_psdu_len = 127;
pub const tx_fifo_len = 128;

/// The chip's AES engine.
pub const Aes = struct {
    /// Random bits for `seed` from another source than the radio, if the image
    /// has one. Only in the foreground, with the mask open.
    random: *const fn (*[4]u8) bool,
    /// The engine needs a seed before its first block. A later one replaces it.
    seed: *const fn (u32) void,
    /// One AES-128 block. Every failure of the engine is `Timeout`.
    block: *const fn (key: *const [16]u8, output: *[16]u8, input: *const [16]u8) error{Timeout}!void,
};

pub const Calls = struct {
    /// Masks RAIL's interrupts. Calls can nest.
    mask: *const fn () void,
    unmask: *const fn () void,
    /// RAIL's interrupts may not come until the caller returns: it is an interrupt
    /// handler, or holds PRIMASK, FAULTMASK or BASEPRI.
    is_masked: *const fn () bool,
    /// The caller is an interrupt handler that can come into RAIL's callbacks and,
    /// from above the mask, into a masked section.
    outranks_radio: *const fn () bool,
    /// One of the radio's interrupt lines is pending in the NVIC.
    interrupt_pending: *const fn () bool,
    /// `hal.time`, in microseconds.
    time_us: *const fn () u64,
    /// Null in an image without enhanced MAC support.
    aes: ?Aes,

    /// The library half of start-up, once after a chip reset. RAIL finishes it
    /// on its own: wait for `is_initialized` with the mask open.
    start_library: *const fn (Handlers) Status,
    is_initialized: *const fn () bool,
    /// The protocol half: the first time the power amplifier, then radio configuration,
    /// `sl_rail_ieee802154_init`, options, events and the image rejection
    /// calibration. Only while the radio is idle.
    start_protocol: *const fn () Status,
    stop_protocol: *const fn () Status,
    /// The calibrations that RAIL asks for.
    calibrate: *const fn () Status,
    /// Only after the first `start_protocol`. False if RAIL gave less than asked.
    entropy: *const fn ([]u8) bool,

    get_time: *const fn () u32,
    set_timer: *const fn (time: u32, mode: TimeMode, expired: *const fn () void) Status,
    cancel_timer: *const fn () void,

    // `index` is one of RAIL's address slots.
    set_pan_id: *const fn (pan: u16, index: u8) Status,
    set_short_address: *const fn (address: u16, index: u8) Status,
    set_extended_address: *const fn (*const [8]u8, index: u8) Status,
    /// The coordinator option and implicit broadcast.
    set_accept_no_destination: *const fn (bool) Status,
    set_promiscuous: *const fn (bool) Status,
    config_rx_options: *const fn (RxOptions) Status,
    /// In units of 0.1 dBm.
    set_tx_power: *const fn (i16) Status,
    set_cca_threshold: *const fn (i8) Status,

    radio_state: *const fn () RadioState,
    idle: *const fn (mode: IdleMode, wait: bool) Status,
    start_rx: *const fn (channel: u8) Status,
    /// Null is `SL_RAIL_RSSI_INVALID`.
    rssi: *const fn () ?i8,

    /// Copies what has arrived of the frame in progress, and returns the count of octets with the PHR.
    /// Only from RAIL's callbacks.
    incoming: *const fn (*[1 + max_psdu_len]u8) ?u8,
    /// Copies out the oldest complete packet and releases it. Drops one without
    /// a valid length, details or time stamp.
    take_packet: *const fn (*[max_psdu_len]u8) ?Packet,
    reset_rx_fifo: *const fn () Status,

    /// Fails before RAIL's filter has judged the frame, and once the radio has
    /// decided to send the ACK.
    cancel_auto_ack: *const fn () Status,
    toggle_frame_pending: *const fn () Status,
    /// MAC frame without FCS.
    write_enhanced_ack: *const fn ([]const u8) Status,
    pause_rx_auto_ack: *const fn (bool) Status,

    /// The transmit FIFO is application memory.
    tx_fifo: *volatile [tx_fifo_len]u8,
    /// `sl_rail_set_tx_fifo` at offset zero: PHR and MAC frame are in the memory.
    set_tx_fifo: *const fn (len: u8) Status,
    tx_fifo_space: *const fn () u8,
    /// Refuses zero tries, with which RAIL would send without a CCA.
    start_csma_tx: *const fn (channel: u8, options: TxOptions, csma: Csma) Status,
    start_scheduled_tx: *const fn (channel: u8, options: TxOptions, start: u32, during_rx: DuringRx) Status,
    /// `sl_rail_stop_tx` with `SL_RAIL_STOP_MODES_ALL`.
    stop_tx: *const fn () Status,
    /// Valid only after `tx_started` of the same frame. RAIL returns the time of
    /// the frame before, with `ok`, for one that never started.
    tx_preamble_start: *const fn () Preamble,
};
