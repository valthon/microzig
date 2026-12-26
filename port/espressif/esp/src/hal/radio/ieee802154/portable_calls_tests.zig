//! The driver's call table and `TxRequest` translation
//! (docs/design/esp-openthread.md proposal 16, "The host test").
const std = @import("std");
const Interface = @import("drivers").base.IEEE802154_Radio;
const requirements = @import("openthread_radio_requirements");
const core = @import("portable_core.zig");
const host = @import("portable_host_radio.zig");
const HostRadio = host.HostRadio;

const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;

test "the driver declares what the OpenThread adapter requires" {
    var radio: HostRadio = undefined;
    try radio.init(host.qualified_cpu_hz);
    if (requirements.missing(radio.interface())) |name| {
        if (!core.enhanced) return;
        std.debug.print("the driver lacks {s}\n", .{name});
        return error.Unsupported;
    }
    try expect(core.enhanced);
    // At any other CPU clock the driver offers no timed operations.
    try radio.init(host.qualified_cpu_hz / 2);
    try std.testing.expectError(error.Unsupported, requirements.check(radio.interface()));
    try expect(radio.interface().capabilities().receive_after_transmit);
}

fn translate(request: *const Interface.TxRequest) !core.Tx {
    var radio: HostRadio = undefined;
    try radio.init(host.qualified_cpu_hz);
    var call: core.Call = undefined;
    try HostRadio.Table.stage_tx(&radio, request, &call);
    return call.tx;
}

test "every TxRequest field reaches the reducer's call" {
    // A secured version-2 data frame: key ID mode 1, level 5, ACK requested.
    const secured = [_]u8{ 0x69, 0xa8, 7, 0x34, 0x12, 1, 0, 2, 0, 0x0d, 1, 0, 0, 0, 1, 0xaa, 0xbb, 0, 0, 0, 0 };
    const plain: Interface.TxRequest = .{ .bytes = &secured, .channel = 11 };
    const base = try translate(&plain);
    // A field added to `TxRequest` does not compile until it is handled here.
    inline for (comptime std.enums.values(std.meta.FieldEnum(Interface.TxRequest))) |field| {
        var request = plain;
        switch (field) {
            .bytes => {
                request.bytes = secured[0 .. secured.len - 1];
                try expect_equal(base.len - 1, (try translate(&request)).len);
                var radio: HostRadio = undefined;
                try radio.init(host.qualified_cpu_hz);
                var call: core.Call = undefined;
                try HostRadio.Table.stage_tx(&radio, &request, &call);
                try std.testing.expectEqualSlices(u8, request.bytes, radio.mac.state.tx_staging()[1..][0..request.bytes.len]);
            },
            .channel => {
                request.channel = 26;
                try expect_equal(26, (try translate(&request)).channel);
            },
            .csma_ca => {
                request.csma_ca = false;
                try expect(base.cca and !(try translate(&request)).cca);
            },
            .max_csma_backoffs => {
                request.max_csma_backoffs = 0;
                try expect_equal(0, (try translate(&request)).max_backoffs);
            },
            .max_frame_retries => {
                request.max_frame_retries = 7;
                try expect_equal(7, (try translate(&request)).retries);
            },
            .tx_at_us => {
                request.tx_at_us = 123_456;
                // Without the opt-in the reducer needs only to know that the
                // request is timed, to refuse it.
                try expect_equal(if (core.enhanced) 123_456 else true, (try translate(&request)).timed);
            },
            .tx_power => {
                request.tx_power = 4;
                try expect(base.power == null);
                try expect_equal(3, (try translate(&request)).power);
            },
            .security => if (core.enhanced) {
                request.security = .assign_counter;
                try expect_equal(Interface.TxSecurity.assign_counter, (try translate(&request)).security.security);
            }, // Otherwise `Interface.transmit` refuses it before the table.
            .receive_after => if (core.enhanced) {
                request.receive_after = true;
                try expect(!base.receive_after and (try translate(&request)).receive_after);
            }, // Otherwise `Interface.transmit` refuses it before the table.
        }
    }
}
