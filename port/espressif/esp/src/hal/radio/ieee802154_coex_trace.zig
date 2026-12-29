//! Register observations for the coexistence ownership bench. Producers hold the IRQ mask.
const root = @import("root");

pub const enabled = @hasDecl(root, "esp_ieee802154_register_bench") and root.esp_ieee802154_register_bench;

pub const Owner = enum { arbiter_gate, arbiter_clock, timer_retirement, temporary_zb, temporary_bt, shared_reset };
pub const Entry = struct {
    owner: Owner,
    address: usize,
    mask: u32,
    before: u32,
    after: u32,
};

var entries: [64]Entry = undefined;
var count: usize = 0;
var overflow = false;

pub inline fn record(owner: Owner, register: anytype, mask: u32, before: u32) void {
    if (!enabled) return;
    if (count == entries.len) {
        overflow = true;
        return;
    }
    entries[count] = .{
        .owner = owner,
        .address = @intFromPtr(register),
        .mask = mask,
        .before = before,
        .after = if (@hasField(@TypeOf(register.*), "raw")) register.raw else register.read(),
    };
    count += 1;
}

pub const Report = struct { count: usize, overflow: bool };

pub fn drain(output: *[64]Entry) Report {
    if (!enabled) @compileError("select the register ownership bench");
    const result: Report = .{ .count = count, .overflow = overflow };
    @memcpy(output[0..count], entries[0..count]);
    count = 0;
    overflow = false;
    return result;
}
