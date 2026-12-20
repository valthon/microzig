const std = @import("std");
const builtin = @import("builtin");
const c = @import("c");
const owner = @import("owner.zig");
const Frame = @import("abi.zig").Frame;
const Adapter = @import("radio.zig").Adapter;
const Radio = @import("radio.zig").Radio;
const crypto = @import("crypto.zig");

const log = std.log.scoped(.zigbee);

fn adapter() *Adapter {
    return &owner.current().radio;
}

export fn ezb_tasklet_signal_pending() void {
    if (owner.active.load(.acquire)) |active| active.wake.store(true, .release);
}

export fn ezb_plat_radio_enable() c.ezb_err_t {
    adapter().enable();
    return c.EZB_ERR_NONE;
}

export fn ezb_plat_radio_disable() c.ezb_err_t {
    adapter().disable();
    return c.EZB_ERR_NONE;
}

export fn ezb_plat_radio_is_enabled() bool {
    return adapter().phase != .disabled;
}

export fn ezb_plat_radio_sleep() c.ezb_err_t {
    adapter().sleep();
    return c.EZB_ERR_NONE;
}

export fn ezb_plat_radio_receive(channel: u8) c.ezb_err_t {
    return adapter().receive(channel);
}

export fn ezb_plat_radio_get_transmit_buffer() *Frame {
    return &adapter().tx_frame;
}

export fn ezb_plat_radio_transmit(frame: *Frame) c.ezb_err_t {
    return adapter().transmit(frame);
}

export fn ezb_plat_radio_energy_detect(channel: u8, duration: u32) c.ezb_err_t {
    return adapter().energy_detect(channel, duration);
}

export fn ezb_plat_radio_get_capabilities() u16 {
    return c.EZB_RADIO_CAPS_ACK_TIMEOUT;
}

export fn ezb_plat_radio_get_macaddr(dest: *[8]u8) void {
    dest.* = adapter().eui64;
}

export fn ezb_plat_radio_set_panid(pan: u16) void {
    adapter().set_pan(pan);
}

export fn ezb_plat_radio_set_shortaddr(address: u16) void {
    adapter().set_short(address);
}

export fn ezb_plat_radio_set_extaddr(address: *const [8]u8) void {
    adapter().set_extended(address.*);
}

export fn ezb_plat_radio_set_tx_power(power: i8) void {
    adapter().set_power(power);
}

export fn ezb_plat_radio_get_tx_power(power: *i8) void {
    const radio = adapter();
    power.* = if (radio.phase == .disabled) radio.shadow.power orelse radio.radio.get_tx_power() else radio.radio.get_tx_power();
}

export fn ezb_plat_radio_set_rx_when_idle(enabled: bool) c.ezb_err_t {
    adapter().core_rx_when_idle = enabled;
    return c.EZB_ERR_NONE;
}

export fn ezb_plat_radio_set_src_match(enabled: bool) void {
    adapter().set_src(enabled);
}

fn source_address(bytes: [*]const u8, short: bool) Radio.Address {
    return if (short) .{ .short = std.mem.readInt(u16, bytes[0..2], .little) } else .{ .extended = bytes[0..8].* };
}

export fn ezb_plat_radio_add_src_match_entry(bytes: [*]const u8, short: bool) c.ezb_err_t {
    return adapter().add_src(source_address(bytes, short));
}

export fn ezb_plat_radio_clear_src_match_entry(bytes: [*]const u8, short: bool) c.ezb_err_t {
    return adapter().remove_src(source_address(bytes, short));
}

export fn ezb_plat_radio_clear_src_match_entries(short: bool) void {
    adapter().clear_src(if (short) .short else .extended);
}

export fn ezb_plat_micro_alarm_get_now() u32 {
    return owner.current().alarms.now(.micro);
}

export fn ezb_plat_milli_alarm_get_now() u32 {
    return owner.current().alarms.now(.milli);
}

export fn ezb_plat_micro_alarm_start_at(t0: u32, dt: u32) void {
    owner.current().alarms.start(.micro, t0, dt);
}

export fn ezb_plat_milli_alarm_start_at(t0: u32, dt: u32) void {
    owner.current().alarms.start(.milli, t0, dt);
}

export fn ezb_plat_micro_alarm_stop() void {
    owner.current().alarms.stop(.micro);
}

export fn ezb_plat_milli_alarm_stop() void {
    owner.current().alarms.stop(.milli);
}

export fn ezb_plat_datasets_init() void {}
export fn ezb_plat_datasets_deinit() void {}

export fn ezb_plat_datasets_get(key: u16, index: c_int, value: ?[*]u8, length: ?*u16) c.ezb_err_t {
    const state = owner.current();
    state.datasets.get(state.datasets.ptr, key, index, value, length) catch |err| switch (err) {
        error.NotFound, error.ShortBuffer => return c.EZB_ERR_NOT_FOUND,
        else => state.radio.fail(.store),
    };
    return c.EZB_ERR_NONE;
}

export fn ezb_plat_datasets_set(key: u16, value: ?[*]const u8, length: u16) c.ezb_err_t {
    const state = owner.current();
    const bytes = dataset_bytes(value, length);
    state.datasets.set(state.datasets.ptr, key, bytes) catch state.radio.fail(.store);
    return c.EZB_ERR_NONE;
}

export fn ezb_plat_datasets_add(key: u16, value: ?[*]const u8, length: u16) c.ezb_err_t {
    const state = owner.current();
    const bytes = dataset_bytes(value, length);
    state.datasets.add(state.datasets.ptr, key, bytes) catch state.radio.fail(.store);
    return c.EZB_ERR_NONE;
}

fn dataset_bytes(value: ?[*]const u8, length: u16) []const u8 {
    if (length == 0) return &.{};
    return (value orelse adapter().fail(.store))[0..length];
}

export fn ezb_plat_datasets_delete(key: u16, index: c_int) c.ezb_err_t {
    const state = owner.current();
    state.datasets.delete(state.datasets.ptr, key, index) catch |err| switch (err) {
        error.NotFound => return c.EZB_ERR_NOT_FOUND,
        else => state.radio.fail(.store),
    };
    return c.EZB_ERR_NONE;
}

export fn ezb_plat_datasets_wipe() void {
    const state = owner.current();
    state.datasets.wipe(state.datasets.ptr) catch state.radio.fail(.store);
}

fn draw(output: ?[*]u8, len: usize) void {
    if (len == 0) return;
    const state = owner.current();
    state.entropy((output orelse state.fail(.entropy, null))[0..len]) catch state.fail(.entropy, null);
}

export fn ezb_plat_crypto_entropy_get(output: ?[*]u8, len: u16) c.ezb_err_t {
    draw(output, len);
    return c.EZB_ERR_NONE;
}

export fn mbedtls_psa_external_get_random(_: ?*anyopaque, output: ?[*]u8, len: usize, written: *usize) i32 {
    draw(output, len);
    written.* = len;
    return 0;
}

export fn microzig_zigbee_aes_encrypt(key: *const [16]u8, input: *const [16]u8, output: *[16]u8) void {
    const hook = if (owner.active.load(.acquire)) |state| state.aes else null;
    crypto.encrypt(hook, key, input, output);
}

export fn microzig_zigbee_log(level: c_int, message: [*:0]const u8) void {
    const line = std.mem.span(message);
    switch (level) {
        c.EZB_LOG_LEVEL_ERROR => log.err("{s}", .{line}),
        c.EZB_LOG_LEVEL_WARN => log.warn("{s}", .{line}),
        c.EZB_LOG_LEVEL_INFO => log.info("{s}", .{line}),
        c.EZB_LOG_LEVEL_DEBUG, c.EZB_LOG_LEVEL_VERBOSE => log.debug("{s}", .{line}),
        else => {},
    }
}

export fn microzig_zigbee_fatal(assertion: bool, file: ?[*:0]const u8, line: c_int) noreturn {
    owner.current().fail(
        if (assertion) .assertion else .abort,
        if (file) |name| .{ .file = std.mem.span(name), .line = line } else null,
    );
}

fn malloc(size: usize) callconv(.c) ?[*]u8 {
    return owner.current().heap.alloc(size);
}

fn calloc(count: usize, size: usize) callconv(.c) ?[*]u8 {
    return owner.current().heap.calloc(count, size);
}

fn realloc(ptr: ?[*]u8, size: usize) callconv(.c) ?[*]u8 {
    return owner.current().heap.realloc(ptr, size);
}

fn free(ptr: ?[*]u8) callconv(.c) void {
    if (ptr != null) owner.current().heap.free(ptr);
}

comptime {
    if (!builtin.is_test) {
        @export(&malloc, .{ .name = "malloc" });
        @export(&calloc, .{ .name = "calloc" });
        @export(&realloc, .{ .name = "realloc" });
        @export(&free, .{ .name = "free" });
    }
}
