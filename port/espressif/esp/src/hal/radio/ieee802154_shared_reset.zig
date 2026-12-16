//! Shared BTBB/APB reset for an isolated C6 radio domain.
const microzig = @import("microzig");
const std = @import("std");
const park_clock = @import("ieee802154_coex.zig");
const admission = @import("ieee802154_admission.zig");
const analog = @import("../analog/esp32_c6.zig");
const coex = @import("coex.zig");
const osi = @import("osi.zig");
const radio = @import("../radio.zig");
const shared = @import("shared-registers");
const trace = @import("ieee802154_coex_trace.zig");
const transaction = @import("coex_reset_transaction.zig");

const p = microzig.chip.peripherals;

const bluetooth = @import("bluetooth_coex.zig");
pub const Error = radio.InitError || error{Timeout} ||
    (if (microzig.options.hal.radio.radios.ble) bluetooth.Error else error{});
const Portable = @import("ieee802154/portable.zig").Radio;
const root = @import("root");
const observe_boundaries = @hasDecl(root, "esp_ieee802154_shared_reset_bench") and root.esp_ieee802154_shared_reset_bench;
const Boundary = if (observe_boundaries) ?*const fn (bool) void else void;

pub fn standalone(allocator: std.mem.Allocator) Error!void {
    _ = try standalone_timed(allocator);
}

pub fn standalone_timed(allocator: std.mem.Allocator) Error!?Portable.PeerPark.Completion {
    return admission.run_on_owner(on_owner, .{ allocator, if (observe_boundaries) null else {} });
}

pub fn standalone_observed(allocator: std.mem.Allocator, boundary: *const fn (bool) void) Error!?Portable.PeerPark.Completion {
    if (!observe_boundaries) @compileError("select the shared reset bench");
    return admission.run_on_owner(on_owner, .{ allocator, boundary });
}

fn on_owner(allocator: std.mem.Allocator, boundary: Boundary) Error!?Portable.PeerPark.Completion {
    defer park_clock.report_park_diagnostics();
    if (observe_boundaries) if (boundary) |observe| observe(true);
    defer if (observe_boundaries) if (boundary) |observe| observe(false);
    try admission.start_live_peer();
    defer admission.settle_peer(.idle);
    if (microzig.options.hal.radio.radios.ble) {
        if (bluetooth.controller_owner()) |controller| {
            return controller.restart_for_shared_reset() catch |err| switch (err) {
                error.NotEnabled => error.Busy,
                else => |failure| failure,
            };
        }
    }
    const park = try Portable.park_for_peer(.ordinary);
    const acquired = acquire_radio: {
        if (park.radio != null) park_clock.begin_park_wait(park.backstop);
        defer if (park.radio != null) park_clock.end_park_wait();
        break :acquire_radio radio.init(allocator);
    };
    acquired catch |err| {
        _ = park.finish(false);
        return err;
    };

    const bounded = park.bound_unowned_reset() catch @panic("shared radio reset deadline clock unavailable");
    const hardware: Hardware = .{ .park = bounded };
    if (!verify_time(bounded, "on_owner.common_acquire")) @panic("shared radio reset backstop passed after common acquire");
    {
        osi.phy_temperature_lock_before(bounded.backstop);
        defer osi.phy_temperature_unlock();
        transaction.run(hardware) catch @panic("shared radio BTBB reset or restoration verification failed");
    }
    radio.deinit_parked(bounded.backstop);
    return bounded.finish(true);
}

const Hardware = struct {
    park: Portable.PeerPark,

    pub fn acquire_and_verify(self: Hardware) bool {
        if (!analog.temporary_reset_clocks(true)) return verify("acquire_and_verify.clocks", false);
        if (!verify_time(self.park, "acquire_and_verify.clocks")) return false;
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        if (self.park.prepare_cold()) |proof| return mac_failure("acquire_and_verify.cold_idle", proof);
        if (!verify_time(self.park, "acquire_and_verify.cold")) return false;
        if (!self.park.observe_parked()) {
            if (self.park.retirement_fault()) |proof| return mac_failure("acquire_and_verify.retirement", proof);
            return verify("acquire_and_verify.retirement", false);
        }
        return true;
    }

    pub fn in_time(self: Hardware) bool {
        return verify_time(self.park, "before_reset_pulse");
    }

    pub fn pulse(self: Hardware) bool {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        const register = &p.MODEM_SYSCON.MODEM_RST_CONF;
        const before = if (trace.enabled) register.raw else 0;
        if (!verify_reset("pulse.precondition", 0, register.raw, all_reset_mask)) return false;
        Portable.bench_mask_spin(true);
        if (!self.authorize("pulse.entry")) return false;
        shared.modify(register, .{ .RST_BTBB = 1, .RST_BTBB_APB = 1 });
        fence();
        const asserted = register.read();
        trace.record(.shared_reset, register, reset_mask, before);
        shared.modify(register, .{ .RST_BTBB = 0, .RST_BTBB_APB = 0 });
        fence();
        trace.record(.shared_reset, register, reset_mask, @bitCast(asserted));
        const assertion_ok = verify_reset("pulse.assert", reset_mask, @bitCast(asserted), all_reset_mask);
        const release_ok = verify_reset("pulse.release", 0, register.raw, all_reset_mask);
        return assertion_ok and release_ok and verify_time(self.park, "pulse.exit");
    }

    pub fn restore_and_verify(self: Hardware) bool {
        coex.restore_parked_btbb(self.park, if (self.park.radio != null) .leased else .standalone) catch |err| {
            if (err != error.BtbbProofFailed) park_clock.record_park_timing("restore_and_verify.btbb", @errorCast(err));
            return false;
        };
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return verify_reset("restore_and_verify.release", 0, p.MODEM_SYSCON.MODEM_RST_CONF.raw, all_reset_mask) and
            self.authorize("restore_and_verify.park");
    }

    fn authorize(self: Hardware, step: []const u8) bool {
        _ = transaction.authorize(self.park) catch |err| {
            if (err == error.ParkProofFailed) {
                if (self.park.retirement_fault()) |proof| return mac_failure(step, proof);
                return verify(step, false);
            }
            park_clock.record_park_timing(step, @errorCast(err));
            return false;
        };
        return true;
    }

    pub fn release_and_verify(self: Hardware) bool {
        return verify("release_and_verify.clocks", analog.temporary_reset_clocks(false)) and
            verify_time(self.park, "release_and_verify.clocks");
    }
};

noinline fn verify_time(park: Portable.PeerPark, step: []const u8) bool {
    _ = park.sample_before() catch |err| {
        park_clock.record_park_timing(step, err);
        return false;
    };
    return true;
}

noinline fn verify(step: []const u8, ok: bool) bool {
    if (!ok) park_clock.record_park_failure(.{
        .step = step,
        .expected = 1,
    });
    return ok;
}

// ESP-IDF v6.1.1 esp32c6/include/modem/modem_syscon_reg.h: BTBB
// APB is bit 17. Bit 16 is BTMAC, a different reset domain.
const ResetFields = @TypeOf(p.MODEM_SYSCON.MODEM_RST_CONF.read());
const reset_mask = 1 << @bitOffsetOf(ResetFields, "RST_BTBB") | 1 << @bitOffsetOf(ResetFields, "RST_BTBB_APB");
const all_reset_mask = reset_mask |
    1 << @bitOffsetOf(ResetFields, "RST_BTMAC") |
    1 << @bitOffsetOf(ResetFields, "RST_BTMAC_APB") |
    1 << @bitOffsetOf(ResetFields, "RST_ZBMAC");

noinline fn verify_reset(step: []const u8, expected: u32, word: u32, mask: u32) bool {
    const actual = word & mask;
    if (actual == expected) return true;
    park_clock.record_park_failure(.{ .step = step, .address = @intFromPtr(&p.MODEM_SYSCON.MODEM_RST_CONF), .mask = mask, .expected = expected, .actual = actual });
    return false;
}

noinline fn mac_failure(step: []const u8, proof: @import("ieee802154_coex.zig").MacProof) bool {
    park_clock.record_park_failure(.{ .step = step, .check = proof.check, .expected = proof.expected, .actual = proof.actual });
    return false;
}

inline fn fence() void {
    asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}
