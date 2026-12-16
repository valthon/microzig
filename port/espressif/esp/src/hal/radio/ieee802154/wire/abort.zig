//! ESP-IDF v6.1.1 ieee802154_common_ll.h RX/TX abort reason encodings.
pub const Arm = enum { data, own_ack, sender, peer, measurement };
pub const Disposition = enum { listen, reject, stopped, lost_ack, timeout, busy, failed, aborted, fault };
pub const tx_ack_stop = 17;
pub const tx_stop = 17;
pub const crc_error = 3;
pub const rx_restart = 9;

pub fn classify(arm: Arm, reason: u8, stop_issued: bool) linksection(".iram1.esp154") Disposition {
    return switch (arm) {
        .data => switch (reason) {
            1 => if (stop_issued) .stopped else .fault,
            2...6, 8, rx_restart => if (stop_issued) .reject else .listen,
            7 => .reject,
            else => .fault,
        },
        .own_ack => switch (reason) {
            16, 18 => .lost_ack,
            tx_ack_stop => if (stop_issued) .stopped else .fault,
            else => .fault,
        },
        .sender => switch (reason) {
            tx_stop => if (stop_issued) .stopped else .fault,
            24 => .failed,
            25 => .busy,
            else => .fault,
        },
        .peer => switch (reason) {
            1 => if (stop_issued) .stopped else .fault,
            2...6, 8, 9 => .reject,
            16 => .timeout,
            else => .fault,
        },
        .measurement => switch (reason) {
            24, 26 => .aborted,
            25 => if (stop_issued) .stopped else .fault,
            else => .fault,
        },
    };
}
