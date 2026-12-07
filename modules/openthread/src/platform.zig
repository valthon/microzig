const std = @import("std");
const c = @import("c");
const owner = @import("owner.zig");
const log = std.log.scoped(.openthread);

export fn otPlatEntropyGet(buffer: [*]u8, length: u16) c.otError {
    const node = owner.current();
    node.entropy(buffer[0..length]) catch node.radio.fail(.entropy);
    return c.OT_ERROR_NONE;
}

export fn otPlatLogOutput(_: ?*c.otInstance, level: c.otLogLevel, line: [*:0]const u8) void {
    const message = std.mem.span(line);
    switch (level) {
        c.OT_LOG_LEVEL_CRIT => log.err("{s}", .{message}),
        c.OT_LOG_LEVEL_WARN => log.warn("{s}", .{message}),
        c.OT_LOG_LEVEL_NOTE, c.OT_LOG_LEVEL_INFO => log.info("{s}", .{message}),
        c.OT_LOG_LEVEL_DEBG => log.debug("{s}", .{message}),
        else => {},
    }
}

export fn otPlatReset(instance: *c.otInstance) void {
    owner.from(instance).radio.fail(.reset_request);
}

export fn otPlatGetResetReason(_: *c.otInstance) c.otPlatResetReason {
    return c.OT_PLAT_RESET_REASON_UNKNOWN;
}

export fn otPlatAssertFail(file: [*:0]const u8, line: c_int) noreturn {
    const radio = owner.current().radio;
    radio.disable_for_fatal();
    log.err("OpenThread assertion at {s}:{d}", .{ std.mem.span(file), line });
    radio.fatal(.assertion);
}

export fn otTaskletsSignalPending(instance: *c.otInstance) void {
    owner.from(instance).pending.store(true, .release);
}

export fn otPlatSettingsInit(_: *c.otInstance, _: ?[*]const u16, _: u16) void {}
export fn otPlatSettingsDeinit(_: *c.otInstance) void {}

export fn otPlatSettingsGet(instance: *c.otInstance, key: u16, index: c_int, value: ?[*]u8, length: ?*u16) c.otError {
    const node = owner.from(instance);
    const settings = node.settings;
    const dst = if (value) |ptr| ptr[0..if (length) |len| len.* else 0] else null;
    settings.get(settings.ptr, key, index, dst, length) catch |err| switch (err) {
        error.NotFound => return c.OT_ERROR_NOT_FOUND,
        else => node.radio.fail(.store),
    };
    return c.OT_ERROR_NONE;
}

extern fn microzig_ot_counters_wrapped(value: ?[*]const u8, length: u16) bool;

export fn otPlatSettingsSet(instance: *c.otInstance, key: u16, value: ?[*]const u8, length: u16) c.otError {
    const node = owner.from(instance);
    const settings = node.settings;
    const bytes = setting_bytes(value, length) orelse return c.OT_ERROR_INVALID_ARGS;
    // Every frame-counter reservation, at boot or later, is a write of this key.
    if (key == c.OT_SETTINGS_KEY_NETWORK_INFO and microzig_ot_counters_wrapped(value, length))
        node.radio.fail(.counters_exhausted);
    settings.set(settings.ptr, key, bytes) catch node.radio.fail(.store);
    return c.OT_ERROR_NONE;
}

export fn otPlatSettingsAdd(instance: *c.otInstance, key: u16, value: ?[*]const u8, length: u16) c.otError {
    const node = owner.from(instance);
    const settings = node.settings;
    const bytes = setting_bytes(value, length) orelse return c.OT_ERROR_INVALID_ARGS;
    settings.add(settings.ptr, key, bytes) catch |err| switch (err) {
        error.NoSpace => return c.OT_ERROR_NO_BUFS,
        else => node.radio.fail(.store),
    };
    return c.OT_ERROR_NONE;
}

export fn otPlatSettingsDelete(instance: *c.otInstance, key: u16, index: c_int) c.otError {
    const node = owner.from(instance);
    const settings = node.settings;
    settings.delete(settings.ptr, key, index) catch |err| switch (err) {
        error.NotFound => return c.OT_ERROR_NOT_FOUND,
        else => node.radio.fail(.store),
    };
    return c.OT_ERROR_NONE;
}

export fn otPlatSettingsWipe(instance: *c.otInstance) void {
    const node = owner.from(instance);
    node.settings.wipe(node.settings.ptr) catch node.radio.fail(.store);
}

fn setting_bytes(value: ?[*]const u8, length: u16) ?[]const u8 {
    if (value) |ptr| return ptr[0..length];
    return if (length == 0) "" else null;
}
