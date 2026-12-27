//! Paired SPI transfers and the single-channel copy test.
const ldma = @import("ldma.zig");
pub const Request = ldma.Request;
pub const Descriptor = ldma.Descriptor;
pub const Registers = ldma.Registers;
pub const stop = ldma.stop;

pub const Error = error{ DmaFault, Timeout, FifoFault };
pub const rx: u8 = 1;
pub const tx: u8 = 2;
pub const pair = rx | tx;

pub fn init() void {
    ldma.init();
    stop(Registers{}, pair, @import("microzig").hal.clocks.cpu_deadline(10_000)) catch {};
}

pub fn prepare(io: anytype, channels: u8, descriptors: []const Descriptor, limit: anytype) error{Timeout}!void {
    if (limit.expired()) return error.Timeout;
    io.block(channels);
    io.clear_requests(channels);
    io.clear_flags(channels, false);
    for (descriptors, 0..) |descriptor, channel| io.install(channel, descriptor);
    io.barrier();
    for (descriptors, 0..) |descriptor, channel| io.select(channel, descriptor.request, descriptor.tx);
    if (limit.expired()) return error.Timeout;
    io.enable(channels);
}

pub fn admit_pair(io: anytype, limit: anytype) error{Timeout}!void {
    if (limit.expired()) return error.Timeout;
    io.admit(rx);
    if (limit.expired()) return error.Timeout;
    io.admit(tx);
}

pub fn wait(io: anytype, serial: anytype, channels: u8, limit: anytype) Error!void {
    for (0..@max(limit.budget, 1)) |_| {
        const sample = io.flags();
        if (sample.fault) return error.DmaFault;
        if (serial.fault()) return error.FifoFault;
        if (sample.done & channels == channels) return;
        if (limit.expired()) break;
    }
    return error.Timeout;
}
