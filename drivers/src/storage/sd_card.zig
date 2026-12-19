//! Native SD memory-card protocol. The controller owns command/DMA mechanics
//! and the card driver owns protocol state. A card borrows one exclusive Host.

const std = @import("std");
const BlockDevice = @import("../base/BlockDevice.zig");
const sd = @import("../base/SD_Host.zig");
const block_size = BlockDevice.block_size;

const identify_hz = 400_000;
const default_hz = 25_000_000;
const high_speed_hz = 50_000_000;
// Hardware timeouts judge command and data lateness while software ceilings bound stalled waits.
const init_us = 1_500_000;
const command_us = 100_000;
const read_us = 100_000;
const write_us = 750_000;

const ocr_voltage = 0x00ff_8000;
const ocr_ready = 1 << 31;
const ocr_high_capacity = 1 << 30;
const out_of_range = 1 << 31;
const ready_for_data = 1 << 8;
const app_cmd = 1 << 5;
// SD 3.01 Table 4-36. Bits 23 and 22 describe the preceding command.
const r1_errors = 0xff39_8008;
const CardState = enum(u4) { tran = 4, data = 5, rcv = 6, prg = 7, _ };

fn check_r1(status: u32, ignored: u32) error{IoError}!void {
    if (status & (r1_errors & ~ignored) != 0) return error.IoError;
}

fn card_state(status: u32) CardState {
    return @fromBackingInt(@intCast(@as(u4, @truncate(status >> 9))));
}

fn capacity(csd: u128) error{UnsupportedCard}!u64 {
    switch (csd >> 126) {
        0 => {
            const read_bl_len: u4 = @truncate(csd >> 80);
            const c_size: u12 = @truncate(csd >> 62);
            const c_size_mult: u3 = @truncate(csd >> 47);
            const bytes = (@as(u64, c_size) + 1) << (@as(u6, read_bl_len) + c_size_mult + 2);
            if (read_bl_len < 9 or read_bl_len > 11 or bytes > @as(u64, 1) << 32) return error.UnsupportedCard;
            return bytes / block_size;
        },
        1 => {
            const c_size: u22 = @truncate(csd >> 48);
            return (@as(u64, c_size) + 1) * 1024;
        },
        else => return error.UnsupportedCard,
    }
}

pub fn SD_Card(comptime Host: type) type {
    const dma_alignment = Host.dma_alignment;
    if (dma_alignment < 4 or dma_alignment > block_size or block_size % dma_alignment != 0)
        @compileError("Host.dma_alignment must be a power of two from 4 through 512");

    return struct {
        const Self = @This();
        pub const InitError = sd.Error || Host.EnableError || error{ Busy, UnsupportedCard, UnsupportedBuffer };
        const Settlement = struct { fault: ?BlockDevice.Error = null };
        const Phase = enum { off, identifying, ready, transferring, settling, failed };

        host: *Host,
        poll: ?sd.Poll = null,
        phase: Phase = .off,
        rca: u32 = 0,
        cid: u128 = 0,
        blocks: u64 = 0,
        block_addressed: bool = false,
        bounce: [block_size]u8 align(dma_alignment) = undefined,

        /// Keep this card stationary while a BlockDevice handle borrows it.
        pub fn block_device(self: *Self) BlockDevice {
            return .{ .ptr = self, .vtable = &.{
                .read_blocks = erased_read,
                .write_blocks = erased_write,
                .sync = erased_sync,
                .block_count = erased_count,
            } };
        }

        fn erased_read(ctx: *anyopaque, first: u64, buf: []u8) BlockDevice.Error!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return self.read_blocks(first, buf);
        }

        fn erased_write(ctx: *anyopaque, first: u64, buf: []const u8) BlockDevice.Error!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return self.write_blocks(first, buf);
        }

        fn erased_sync(ctx: *anyopaque) BlockDevice.Error!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return self.sync();
        }

        fn erased_count(ctx: *anyopaque) BlockDevice.Error!u64 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return self.block_count();
        }

        fn is_busy(self: *const Self) bool {
            return switch (self.phase) {
                .identifying, .transferring, .settling => true,
                else => false,
            };
        }

        fn require_ready(self: *const Self) BlockDevice.Error!void {
            if (self.is_busy()) return error.Busy;
            if (self.phase != .ready) return error.NotInitialized;
        }

        pub fn init(self: *Self) InitError!void {
            if (self.is_busy()) return error.Busy;
            if (self.phase == .ready) self.host.disable();
            self.phase = .identifying;
            errdefer self.fail();
            try self.host.enable(identify_hz);
            if (!self.host.dma_capable(&self.bounce)) return error.UnsupportedBuffer;
            try self.host.idle_clocks(1000, 74, self.poll);
            try self.identify();
            self.phase = .ready;
        }

        fn fail(self: *Self) void {
            self.host.disable();
            self.phase = .failed;
        }

        pub fn deinit(self: *Self) error{Busy}!void {
            if (self.is_busy()) return error.Busy;
            if (self.phase != .off) self.host.disable();
            self.phase = .off;
        }

        pub fn block_count(self: *const Self) BlockDevice.Error!u64 {
            try self.require_ready();
            return self.blocks;
        }

        fn deadline(self: *Self, us: u64) u64 {
            return self.host.now_us() +| us;
        }

        fn command(self: *Self, index: u6, argument: u32, response: sd.Response, until: u64) sd.Error!u128 {
            const payload = try self.wait_response(.{ .index = index, .argument = argument, .response = response }, until);
            if (response == .r1b) try self.wait_dat0(until);
            return payload;
        }

        fn wait_response(self: *Self, cmd: sd.Command, until: u64) sd.Error!u128 {
            const expires = @min(until, self.deadline(command_us));
            if (self.host.now_us() >= expires) return error.Timeout;
            try self.host.start_command(cmd);
            defer self.host.stop_command();

            while (true) {
                sd.Poll.run(self.poll);
                switch (try self.host.command_status()) {
                    .response => |value| return value,
                    .crc_fail => |value| return if (cmd.response == .r3) value else error.IoError,
                    .timeout => return error.Timeout,
                    .pending => if (self.host.now_us() >= expires) return error.Timeout,
                }
            }
        }

        fn wait_dat0(self: *Self, until: u64) sd.Error!void {
            while (true) {
                sd.Poll.run(self.poll);
                if (try self.host.dat0_high()) return;
                if (self.host.now_us() >= until) return error.Timeout;
            }
        }

        fn short(self: *Self, index: u6, argument: u32, response: sd.Response, until: u64) sd.Error!u32 {
            return @truncate(try self.command(index, argument, response, until));
        }

        fn r1(self: *Self, index: u6, argument: u32) sd.Error!u32 {
            const status = try self.short(index, argument, .r1, self.deadline(command_us));
            try check_r1(status, 0);
            return status;
        }

        fn prefix_app(self: *Self, until: u64) sd.Error!void {
            const status = try self.short(55, self.rca, .r1, until);
            try check_r1(status, 0);
            if (status & app_cmd == 0) return error.IoError;
        }

        fn reset_card(self: *Self) sd.Error!void {
            // Give a card left programming by an earlier session time to finish.
            self.wait_dat0(self.deadline(write_us)) catch |err| switch (err) {
                error.Timeout => {},
                else => return err,
            };
            _ = try self.command(0, 0, .none, self.deadline(command_us));
            try self.host.idle_clocks(0, 8, self.poll);
        }

        fn identify(self: *Self) InitError!void {
            self.rca = 0;
            try self.reset_card();
            const if_cond = self.short(8, 0x1aa, .r7, self.deadline(command_us)) catch |err| switch (err) {
                error.Timeout => null,
                else => return err,
            };
            if (if_cond) |echo| {
                if (echo != 0x1aa) return error.UnsupportedCard;
            } else {
                try self.reset_card();
            }

            self.prefix_app(self.deadline(command_us)) catch |err| switch (err) {
                error.Timeout => return error.UnsupportedCard,
                else => return err,
            };
            const ocr_arg = ocr_voltage | if (if_cond != null) @as(u32, ocr_high_capacity) else 0;
            const until = self.deadline(init_us);
            while (true) {
                const ocr = try self.short(41, ocr_arg, .r3, until);
                if (ocr & ocr_voltage == 0) return error.UnsupportedCard;
                if (ocr & ocr_ready != 0) {
                    self.block_addressed = if_cond != null and ocr & ocr_high_capacity != 0;
                    break;
                }
                try self.prefix_app(until);
            }

            self.cid = try self.command(2, 0, .r2, self.deadline(command_us));
            const address = try self.short(3, 0, .r6, self.deadline(command_us));
            // R6 compresses card status. Only bit 13 reports an error of CMD3.
            if (address & (1 << 13) != 0 or address >> 16 == 0) return error.IoError;
            self.rca = address & 0xffff_0000;
            const csd = try self.command(9, self.rca, .r2, self.deadline(command_us));
            self.blocks = try capacity(csd);
            if (self.block_addressed != (csd >> 126 == 1)) return error.UnsupportedCard;

            try check_r1(try self.short(7, self.rca, .r1b, self.deadline(write_us)), 0);
            if (!self.block_addressed) _ = try self.r1(16, block_size);
            try self.prefix_app(self.deadline(command_us));
            _ = try self.read_register(51, 0, self.bounce[0..8], false);
            if (self.bounce[1] & 4 != 0) {
                try self.prefix_app(self.deadline(command_us));
                _ = try self.r1(6, 2);
                try self.host.set_bus_width(.four_bit);
            }

            const high_speed = csd & (@as(u128, 1) << 94) != 0 and try self.switch_speed();
            try self.host.set_clock(if (high_speed) high_speed_hz else default_hz);
        }

        fn read_register(self: *Self, index: u6, arg: u32, buf: []align(4) u8, allow_fallback: bool) sd.Error!bool {
            const until = self.deadline(read_us);
            const data_error: ?sd.Error = result: {
                try self.host.start_data(.{ .read = buf }, @intCast(buf.len), read_us);
                defer self.host.stop_data(self.poll);
                try check_r1(try self.short(index, arg, .r1, until), 0);
                self.wait_data(until) catch |err| break :result err;
                self.host.finish_data() catch |err| break :result err;
                break :result null;
            };
            if (data_error) |err| {
                if (!allow_fallback or (err != error.IoError and err != error.Timeout)) return err;
                const status = try self.r1(13, self.rca);
                if (card_state(status) != .tran or status & ready_for_data == 0) return err;
                return false;
            }
            return true;
        }

        fn switch_speed(self: *Self) sd.Error!bool {
            const status = self.bounce[0..64];
            if (!try self.read_register(6, 0x00ff_fff1, status, true)) return false;
            // SD 3.01 §4.3.10.4: group 1 supports function 1 and says it is selectable.
            if (status[13] & 2 == 0 or status[16] & 0xf != 1) return false;
            if (!try self.read_register(6, 0x80ff_fff1, status, true)) return false;
            try self.host.idle_clocks(0, 8, self.poll);
            return status[16] & 0xf == 1;
        }

        fn wait_data(self: *Self, until: u64) sd.Error!void {
            while (true) {
                sd.Poll.run(self.poll);
                const status = try self.host.data_status();
                if (status.fault) |fault| return if (fault == .timeout) error.Timeout else error.IoError;
                if (status.data_end and status.block_crc_ok and status.dma_done) return;
                if (self.host.now_us() >= until) return error.Timeout;
            }
        }

        pub fn read_blocks(self: *Self, first: u64, buf: []u8) BlockDevice.Error!void {
            return self.transfer(first, buf);
        }

        pub fn write_blocks(self: *Self, first: u64, buf: []const u8) BlockDevice.Error!void {
            return self.transfer(first, buf);
        }

        fn transfer(self: *Self, first: u64, buf: anytype) BlockDevice.Error!void {
            try self.require_ready();
            if (buf.len % block_size != 0) return error.InvalidBuffer;
            if (first > self.blocks or buf.len / block_size > self.blocks - first) return error.InvalidBlock;

            const writing = @TypeOf(buf) == []const u8;
            // Decide before any command: a host that refused the buffer after
            // CMD24/CMD25 would leave the card waiting for data.
            const direct = @intFromPtr(buf.ptr) % dma_alignment == 0 and self.host.dma_capable(buf);
            const limit: usize = if (direct) Host.max_blocks else 1;
            var offset: usize = 0;
            while (offset < buf.len) {
                const count = @min((buf.len - offset) / block_size, limit);
                const chunk = buf[offset..][0 .. count * block_size];
                const data: sd.Data = if (direct)
                    if (writing) .{ .write = @alignCast(chunk) } else .{ .read = @alignCast(chunk) }
                else if (writing) data: {
                    @memcpy(&self.bounce, chunk);
                    break :data .{ .write = &self.bounce };
                } else .{ .read = &self.bounce };
                try self.transfer_chunk(first + offset / block_size, count, data);
                if (!writing and !direct) @memcpy(chunk, &self.bounce);
                offset += chunk.len;
            }
        }

        fn transfer_chunk(self: *Self, first: u64, count: usize, data: sd.Data) BlockDevice.Error!void {
            comptime std.debug.assert(Host.max_blocks > 0 and Host.max_blocks <= 511);
            errdefer self.fail();
            const writing = data == .write;
            const budget = count * @as(u64, if (writing) write_us else read_us);
            const multi = count > 1;
            const index: u6 = if (writing) (if (multi) 25 else 24) else (if (multi) 18 else 17);
            const arg: u32 = @intCast(if (self.block_addressed) first else first * block_size);

            for (0..2) |attempt| {
                self.phase = .transferring;
                const until = self.deadline(budget);
                const data_error: ?BlockDevice.Error = result: {
                    self.transfer_data(index, arg, data, budget, until) catch |err|
                        break :result map_host_error(err);
                    break :result null;
                };
                self.phase = .settling;
                if (data_error) |err| {
                    if (err == error.PinRouteChanged or err == error.CardRemoved) return err;
                }

                const ignored: u32 = if (!writing and multi and first + count == self.blocks and data_error == null)
                    out_of_range
                else
                    0;
                const settle_until = self.deadline(if (data_error != null or writing) write_us else read_us);
                const settlement = try self.settle(data_error == null and multi, ignored, settle_until);
                const attempt_error: ?BlockDevice.Error = if (data_error != null) data_error else settlement.fault;
                if (attempt_error) |err| {
                    if (attempt == 1) return err;
                } else {
                    self.phase = .ready;
                    return;
                }
            }
            unreachable;
        }

        fn transfer_data(self: *Self, index: u6, arg: u32, data: sd.Data, timeout_us: u64, until: u64) sd.Error!void {
            // On every path, release the buffer and clear the data path before CMD12/CMD13.
            defer self.host.stop_data(self.poll);
            try self.host.start_data(data, block_size, timeout_us);
            try check_r1(try self.short(index, arg, .r1, until), 0);
            try self.wait_data(until);
            try self.host.finish_data();
        }

        fn stop(self: *Self, ignored: u32, until: u64) BlockDevice.Error!Settlement {
            const status = self.short(12, 0, .r1b, until) catch |err| switch (err) {
                error.Timeout, error.IoError => return .{ .fault = map_host_error(err) },
                else => return map_host_error(err),
            };
            check_r1(status, ignored) catch |err| return .{ .fault = err };
            return .{};
        }

        /// Return any recoverable error seen en route to tran. An error union
        /// failure means the card could not be brought to a usable state.
        fn settle(self: *Self, stop_multi: bool, ignored: u32, until: u64) BlockDevice.Error!Settlement {
            var result: Settlement = if (stop_multi) try self.stop(ignored, until) else .{};
            var missed: u8 = 0;
            while (true) {
                if (self.host.now_us() >= until) return error.Timeout;
                const status = self.short(13, self.rca, .r1, until) catch |err| switch (err) {
                    error.Timeout, error.IoError => {
                        // The card may have cleared an error in the lost R1.
                        const fault = map_host_error(err);
                        if (result.fault == null) result.fault = fault;
                        missed += 1;
                        if (missed > 3) return fault;
                        continue;
                    },
                    else => return map_host_error(err),
                };
                missed = 0;
                check_r1(status, ignored) catch |err| {
                    if (result.fault == null) result.fault = err;
                };
                switch (card_state(status)) {
                    .tran => if (status & ready_for_data != 0) return result,
                    .prg => {},
                    .data, .rcv => {
                        // Always send the stop, even if an earlier R1 reported an error.
                        const stopped = try self.stop(ignored, until);
                        if (result.fault == null) result.fault = stopped.fault;
                    },
                    else => return error.IoError,
                }
            }
        }

        pub fn sync(self: *Self) BlockDevice.Error!void {
            try self.require_ready();
            self.phase = .settling;
            errdefer self.fail();
            const settlement = try self.settle(false, 0, self.deadline(write_us));
            if (settlement.fault) |err| return err;
            self.phase = .ready;
        }
    };
}

fn map_host_error(err: sd.Error) BlockDevice.Error {
    return switch (err) {
        error.UnsupportedClock => error.IoError,
        error.IoError => error.IoError,
        error.Timeout => error.Timeout,
        error.PinRouteChanged => error.PinRouteChanged,
        error.CardRemoved => error.CardRemoved,
    };
}

test {
    _ = @import("sd_card_test.zig");
}
