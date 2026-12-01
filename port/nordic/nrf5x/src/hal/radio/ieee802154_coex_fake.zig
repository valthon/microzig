//! MPSL timeslot API test double. Constants and fields match mpsl_timeslot.h.
const std = @import("std");

pub const NRF_EAGAIN = 35;
pub const NRF_EINVAL = 22;
pub const NRF_ENOENT = 2;
pub const NRF_ENOMEM = 12;
pub const MPSL_TIMESLOT_SIGNAL_START = 0;
pub const MPSL_TIMESLOT_SIGNAL_TIMER0 = 1;
pub const MPSL_TIMESLOT_SIGNAL_RADIO = 2;
pub const MPSL_TIMESLOT_SIGNAL_EXTEND_FAILED = 3;
pub const MPSL_TIMESLOT_SIGNAL_EXTEND_SUCCEEDED = 4;
pub const MPSL_TIMESLOT_SIGNAL_BLOCKED = 5;
pub const MPSL_TIMESLOT_SIGNAL_CANCELLED = 6;
pub const MPSL_TIMESLOT_SIGNAL_SESSION_IDLE = 7;
pub const MPSL_TIMESLOT_SIGNAL_INVALID_RETURN = 8;
pub const MPSL_TIMESLOT_SIGNAL_SESSION_CLOSED = 9;
pub const MPSL_TIMESLOT_SIGNAL_OVERSTAYED = 10;
pub const MPSL_TIMESLOT_SIGNAL_ACTION_NONE = 0;
pub const MPSL_TIMESLOT_SIGNAL_ACTION_EXTEND = 1;
pub const MPSL_TIMESLOT_SIGNAL_ACTION_END = 2;
pub const MPSL_TIMESLOT_HFCLK_CFG_XTAL_GUARANTEED = 0;
pub const MPSL_TIMESLOT_HFCLK_CFG_NO_GUARANTEE = 1;
pub const MPSL_TIMESLOT_PRIORITY_HIGH = 0;
pub const MPSL_TIMESLOT_PRIORITY_NORMAL = 1;
pub const MPSL_TIMESLOT_REQ_TYPE_EARLIEST = 0;

pub const mpsl_timeslot_session_id_t = u8;
pub const mpsl_timeslot_request_t = struct {
    request_type: u8,
    params: struct {
        earliest: struct {
            hfclk: u8,
            priority: u8,
            length_us: u32,
            timeout_us: u32,
        },
    },
};
pub const mpsl_timeslot_signal_return_param_t = extern struct {
    callback_action: u8,
    params: extern struct { extend: extern struct { length_us: u32 } },
};
const Callback = *const fn (u8, u32) callconv(.c) [*c]mpsl_timeslot_signal_return_param_t;

pub const Fake = struct {
    callback: ?Callback = null,
    request_rc: i32 = 0,
    request_calls: usize = 0,
    close_calls: usize = 0,
    close_stalls: bool = false,
    request_hook: ?*const fn () void = null,
    after_request_hook: ?*const fn () void = null,
    queued_signal: ?u32 = null,
    hfclk_error: ?error{ NotInitialized, HfclkUnavailable } = null,
    hfclk_users: usize = 0,
    hfclk_hook: ?*const fn () void = null,
    initialized: bool = true,
    handler: bool = false,
    reset_exit_code: ?u8 = null,
    basepri: u32 = 0,
};

pub var fake: Fake = .{};

pub fn mpsl_timeslot_session_open(callback: Callback, id: *u8) i32 {
    if (fake.callback != null) return -NRF_ENOMEM;
    fake.callback = callback;
    id.* = 0;
    return 0;
}

pub fn mpsl_timeslot_request(_: u8, request: *const mpsl_timeslot_request_t) i32 {
    std.debug.assert(request.params.earliest.timeout_us > 0);
    fake.request_calls += 1;
    if (fake.request_hook) |hook| hook();
    return fake.request_rc;
}

pub fn after_request() void {
    if (fake.after_request_hook) |hook| hook();
}

pub fn mpsl_timeslot_session_close(_: u8) i32 {
    fake.close_calls += 1;
    if (!fake.close_stalls) fake.queued_signal = MPSL_TIMESLOT_SIGNAL_SESSION_CLOSED;
    return 0;
}

pub fn signal(kind: u32) mpsl_timeslot_signal_return_param_t {
    const result = fake.callback.?(0, kind)[0];
    if (kind == MPSL_TIMESLOT_SIGNAL_SESSION_CLOSED) fake.callback = null;
    return result;
}
