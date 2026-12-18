//! Digital GPIO interrupt handling while C3 sleep borrows pads.
const microzig = @import("microzig");
const gpio = microzig.chip.peripherals.GPIO;
pub const PinConfig = @TypeOf(gpio.PIN[0].read());
const Status = @FieldType(@TypeOf(gpio.STATUS_W1TC.read()), "STATUS_W1TC");

pub inline fn without_interrupt(config: PinConfig) PinConfig {
    var masked = config;
    masked.PIN_INT_TYPE = 0;
    masked.PIN_INT_ENA = 0;
    return masked;
}

pub inline fn fence() void {
    if (@import("builtin").is_test) microzig.fence() else asm volatile ("fence iorw, iorw" ::: .{ .memory = true });
}

// TRM v1.4 registers 5.12–5.14. The caller masks the selected triggers
// before taking the snapshot and keeps them masked through the clear.
pub inline fn pending_after_mask() Status {
    fence();
    return @truncate(@as(u32, @bitCast(gpio.STATUS.read())));
}

pub inline fn clear_new_pending(mask: Status, pending: Status) void {
    if (mask == 0) return;
    const clear = mask & ~pending;
    if (clear != 0) {
        fence();
        gpio.STATUS_W1TC.write(.{ .STATUS_W1TC = clear });
    }
    fence();
}
