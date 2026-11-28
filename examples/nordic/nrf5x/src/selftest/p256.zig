//! Measures software P-256 on the nRF52840: the cost the BLE host's LE Secure
//! Connections pairing pays in the foreground (docs/design/nrf-ble.md,
//! "Latency target and the P-256 exception"). The design gates host work on
//! each operation taking at most 100 ms.
const std = @import("std");
const microzig = @import("microzig");
const nrf = microzig.hal;
const harness = @import("harness.zig");
const P256 = std.crypto.ecc.P256;

pub const panic = microzig.panic;
pub const init = harness.init;
pub const std_options = microzig.std_options(.{});

comptime {
    _ = microzig.export_startup();
}

const suite = "p256";
const gate_us = 100_000;
const rounds = 3;

// Core v5.4 Vol 3 Part H §2.3.5.6.1 debug key pair: the private key and the
// public X coordinate (which the f4 vector in smp_crypto.zig also uses).
const debug_private = hex("3f49f6d4a3c55f3874c9b3e3d2103f504aff607beb40b7995899b8a6cd3c1abd");
const debug_public_x = hex("20b003d2f297be2c5e2c83a7e9f9a5b9eff49111acf4fddbcc0301480e359de6");
const other_private = hex("55188b3d32f6bb9a900afcfbeed4e72a59cb9ac2f19d7cfb6b4fdd49f47fc5fd");

pub fn main() void {
    var worst_key_us: u64 = 0;
    var worst_dh_us: u64 = 0;
    var ok = true;
    for (0..rounds) |_| {
        const start = now_us();
        const public = P256.basePoint.mul(debug_private, .big) catch {
            ok = false;
            break;
        };
        const key_us = now_us() - start;
        worst_key_us = @max(worst_key_us, key_us);
        if (!std.mem.eql(u8, &public.affineCoordinates().x.toBytes(.big), &debug_public_x)) ok = false;

        const peer = P256.basePoint.mul(other_private, .big) catch {
            ok = false;
            break;
        };
        const dh_start = now_us();
        const shared = peer.mul(debug_private, .big) catch {
            ok = false;
            break;
        };
        const dh_us = now_us() - dh_start;
        worst_dh_us = @max(worst_dh_us, dh_us);
        const mirror = public.mul(other_private, .big) catch {
            ok = false;
            break;
        };
        if (!std.mem.eql(u8, &shared.affineCoordinates().x.toBytes(.big), &mirror.affineCoordinates().x.toBytes(.big))) ok = false;
    }
    harness.check(suite, "debug_vector", ok, "rounds={d}", .{rounds});
    harness.check(suite, "key_pair_gate", ok and worst_key_us <= gate_us, "worst_us={d} gate_us={d}", .{ worst_key_us, gate_us });
    harness.check(suite, "dh_gate", ok and worst_dh_us <= gate_us, "worst_us={d} gate_us={d}", .{ worst_dh_us, gate_us });
    harness.finish(suite);
}

fn now_us() u64 {
    return nrf.time.get_time_since_boot().to_us();
}

fn hex(comptime s: []const u8) [s.len / 2]u8 {
    var out: [s.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, s) catch unreachable;
    return out;
}
