//! Foreground DesignWare SDHOST state machine. TRM v1.0 chapter 59;
//! abort sequence: Linux dw_mci_reset / dw_mci_idmac_init.
const logic = @import("logic.zig");

pub const Register = enum { CTRL, CLKDIV, CLKSRC, CLKENA, TMOUT, CTYPE, BLKSIZ, BYTCNT, INTMASK, CMDARG, CMD, RESP0, RESP1, RESP2, RESP3, RINTSTS, STATUS, FIFOTH, BMOD, PLDMND, DBADDR, IDSTS, IDINTEN };
pub const Phase = enum { off, idle, armed, command, data, clock_update, broken };
const start = @as(u32, 1) << 31;
const dma_ctrl = (1 << 25) | (1 << 5);
const dma_mode = (1 << 7) | (1 << 1);
const command_flags = (1 << 1) | (1 << 2) | (1 << 6) | (1 << 8) | (1 << 12);
const data_flags = (1 << 3) | (1 << 7) | (1 << 9) | (1 << 10) | (1 << 11) | (1 << 12) | (1 << 13) | (1 << 15);
const dma_faults = (1 << 2) | (1 << 4) | (1 << 5) | (1 << 9);

/// Backend supplies MMIO, the monotonic timer, cache maintenance, and board setup.
/// The production and simulated backends run this same state machine.
pub fn Controller(comptime Backend: type, comptime sd: type) type {
    return struct {
        const Self = @This();
        pub const max_blocks = 160;
        pub const dma_alignment = 64;
        pub const EnableError = sd.Error || Backend.SetupError;
        backend: Backend = .{},
        phase: Phase = .off,
        clock_hz: u32 = 400_000,
        bus_width: sd.BusWidth = .one_bit,
        chain: logic.Chain align(64) = undefined,
        data: ?sd.Data = null,
        command: sd.Command = .{ .index = 0, .argument = 0, .response = .none },
        command_origin: Phase = .idle,
        command_result: ?sd.CommandStatus = null,
        first_command: bool = true,
        finished: bool = false,

        fn read(self: *Self, comptime reg: Register) u32 {
            return self.backend.read(reg);
        }
        fn write(self: *Self, comptime reg: Register, value: u32) void {
            self.backend.write(reg, value);
        }
        pub fn now_us(self: *Self) u64 {
            return self.backend.now_us();
        }

        fn wait_clear(self: *Self, comptime reg: Register, mask: u32, bound: u64, poll: ?sd.Poll) sd.Error!void {
            const began = self.now_us();
            while (self.read(reg) & mask != 0) {
                sd.Poll.run(poll);
                if (self.read(reg) & mask == 0) return;
                if (self.now_us() - began >= bound) return error.Timeout;
            }
        }

        // Every broken entry ends bus access before returning the caller's buffer.
        fn break_host(self: *Self) void {
            self.dma_off();
            self.backend.reset();
            self.phase = .broken;
        }
        fn dma_off(self: *Self) void {
            self.write(.BMOD, 0);
            self.write(.CTRL, self.read(.CTRL) & ~@as(u32, dma_ctrl));
        }
        fn init_dma(self: *Self, bound: u64, poll: ?sd.Poll) sd.Error!void {
            self.write(.BMOD, 1);
            try self.wait_clear(.BMOD, 1, bound, poll);
            self.write(.CTRL, self.read(.CTRL) | dma_ctrl);
            self.write(.DBADDR, self.backend.address(&self.chain));
            self.write(.IDINTEN, 0x337);
            self.write(.IDSTS, 0xffffffff);
            self.write(.BMOD, dma_mode);
        }
        fn update_clock(self: *Self, bound: u64, poll: ?sd.Poll) sd.Error!void {
            const previous = self.phase;
            self.phase = .clock_update;
            defer if (self.phase == .clock_update) {
                self.phase = previous;
            };
            try self.wait_clear(.CMD, start, bound, poll);
            self.write(.RINTSTS, 1 << 12);
            self.write(.CMD, start | (1 << 21) | (1 << 29));
            try self.wait_clear(.CMD, start, bound, poll);
            if (self.read(.RINTSTS) & (1 << 12) != 0) return error.IoError;
        }
        pub fn enable(self: *Self, max_hz: u32) EnableError!void {
            if (self.phase != .off) return error.IoError;
            const clock = try logic.choose_clock(@min(max_hz, 400_000));
            try self.backend.setup();
            self.phase = .idle; // disable is now responsible for the gates and pads.
            errdefer self.break_host();
            if (!self.backend.capable(@as([*]const u8, @ptrCast(&self.chain))[0..@sizeOf(logic.Chain)])) return error.IoError;
            self.backend.prepare_chain(&self.chain);
            self.backend.set_divider(clock.host);
            self.write(.CTRL, 7);
            try self.wait_clear(.CTRL, 7, 1000, null);
            self.write(.INTMASK, 0);
            self.write(.CTYPE, 0);
            self.bus_width = .one_bit;
            self.write(.FIFOTH, 256 | (255 << 16) | (2 << 28));
            self.write(.TMOUT, 0xffffffff);
            try self.init_dma(1000, null);
            self.write(.RINTSTS, 0xffffffff);
            self.write(.CLKSRC, 0);
            self.write(.CLKDIV, clock.card);
            self.write(.CLKENA, 1);
            try self.update_clock(1000, null);
            self.clock_hz = clock.hz();
            self.first_command = true;
            self.data = null;
            self.command_result = null;
        }
        pub fn disable(self: *Self) void {
            if (self.phase == .off) return;
            if (self.phase == .idle) {
                self.idle_clocks(0, 8, null) catch {}; // time-only, cannot fail
                self.write(.CLKENA, 0);
                self.update_clock(1000, null) catch {}; // reset below is unconditional
            }
            self.dma_off();
            self.backend.reset();
            self.invalidate_read();
            self.data = null;
            self.backend.shutdown();
            self.phase = .off;
        }
        pub fn idle_clocks(self: *Self, delay_us: u32, clocks: u16, poll: ?sd.Poll) sd.Error!void {
            const began = self.now_us();
            const duration = logic.idle_duration(delay_us, clocks, self.clock_hz);
            while (self.now_us() - began < duration) sd.Poll.run(poll);
        }
        pub fn set_clock(self: *Self, max_hz: u32) sd.Error!void {
            if (self.phase != .idle) return error.IoError;
            const clock = try logic.choose_clock(max_hz);
            errdefer self.break_host();
            // Stop and latch the card clock before changing its parent divider.
            self.write(.CLKENA, 0);
            try self.update_clock(1000, null);
            self.backend.set_divider(clock.host);
            self.write(.CLKDIV, clock.card);
            try self.update_clock(1000, null);
            self.write(.CLKENA, 1);
            try self.update_clock(1000, null);
            self.clock_hz = clock.hz();
        }
        pub fn set_bus_width(self: *Self, width: sd.BusWidth) sd.Error!void {
            if (self.phase != .idle) return error.IoError;
            self.write(.CTYPE, if (width == .four_bit) 1 else 0);
            self.bus_width = width;
        }
        pub fn start_command(self: *Self, cmd: sd.Command) sd.Error!void {
            if (self.phase != .idle and self.phase != .armed and !(self.phase == .data and (cmd.index == 12 or cmd.index == 13))) return error.IoError;
            if (self.read(.RINTSTS) & (1 << 12) != 0 or (self.phase == .armed and self.read(.IDSTS) & dma_faults != 0)) return error.IoError;
            try self.wait_clear(.CMD, start, 1000, null);
            const carries_data = self.phase == .armed;
            var bits: u32 = cmd.index | start | (1 << 29);
            if (cmd.response != .none) bits |= 1 << 6;
            if (cmd.response == .r2) bits |= 1 << 7;
            if (cmd.response != .none and cmd.response != .r3) bits |= 1 << 8;
            if (self.first_command) bits |= 1 << 15;
            if (cmd.index == 0 or cmd.index == 12) bits |= 1 << 14;
            if (carries_data) {
                bits |= (1 << 9) | (1 << 13);
                if (self.data.? == .write) bits |= 1 << 10;
            }
            self.write(.RINTSTS, command_flags);
            self.write(.CMDARG, cmd.argument);
            self.write(.CMD, bits);
            self.command = cmd;
            self.command_origin = self.phase;
            self.command_result = null;
            self.phase = .command;
            self.first_command = false;
        }
        pub fn command_status(self: *Self) sd.Error!sd.CommandStatus {
            if (self.phase == .off or self.phase == .broken or self.phase == .clock_update) return error.IoError;
            if (self.read(.RINTSTS) & (1 << 12) != 0) return error.IoError;
            if (self.command_result) |result| return result;
            if (self.phase != .command) return .pending;
            const flags = self.read(.RINTSTS);
            if (flags & (1 << 8) != 0) {
                self.command_result = .timeout;
                return .timeout;
            }
            if (flags & ((1 << 2) | (1 << 6) | (1 << 1)) == 0) return .pending;
            const value = if (self.command.response == .none) 0 else logic.response(.{ self.read(.RESP0), self.read(.RESP1), self.read(.RESP2), self.read(.RESP3) }, self.command.response == .r2);
            if (flags & (1 << 1) != 0) return error.IoError;
            if (flags & (1 << 6) != 0) {
                self.command_result = .{ .crc_fail = value };
            } else {
                try self.command.validate_response_index(@truncate(self.read(.STATUS) >> 11));
                self.command_result = .{ .response = value };
            }
            return self.command_result.?;
        }
        pub fn stop_command(self: *Self) void {
            if (self.phase == .off or self.phase == .broken) return;
            if (self.phase == .command) {
                // RE also means a frame arrived; RTO alone means no data started.
                const flags = self.read(.RINTSTS);
                self.phase = switch (self.command_origin) {
                    .armed => if (flags & (1 << 8) != 0) .armed else .data,
                    .data => .data,
                    else => .idle,
                };
            }
            self.write(.RINTSTS, command_flags);
        }
        pub fn dat0_high(self: *Self) sd.Error!bool {
            return self.read(.STATUS) & (1 << 9) == 0;
        }
        pub fn dma_capable(self: *const Self, bytes: []const u8) bool {
            return self.backend.capable(bytes);
        }
        pub fn start_data(self: *Self, data: sd.Data, block_bytes: u16, timeout_us: u64) sd.Error!void {
            if (self.phase != .idle) return error.IoError;
            const bytes: []const u8 = switch (data) {
                .read => |b| b,
                .write => |b| b,
            };
            if (!self.dma_capable(bytes) or bytes.len == 0 or bytes.len > max_blocks * 512 or block_bytes == 0 or bytes.len % block_bytes != 0) return error.IoError;
            // No descriptor may become OWN while IDMAC can still prefetch it.
            self.dma_off();
            const chain = self.backend.alias(&self.chain);
            _ = logic.build_chain(chain, self.backend.address(&self.chain), self.backend.address(bytes.ptr), bytes.len) catch return error.IoError;
            self.backend.sync(bytes, if (data == .read) .writeback_invalidate else .writeback);
            self.backend.fence();
            self.write(.BLKSIZ, block_bytes);
            self.write(.BYTCNT, @intCast(bytes.len));
            // Read latency is at most 100 ms; do the multiply only after capping.
            const cycles = (@as(u64, @min(timeout_us, 100_000)) * self.clock_hz + 999_999) / 1_000_000;
            self.write(.TMOUT, @as(u32, @intCast(@min(cycles, 0xffffff))) << 8 | 255);
            self.write(.RINTSTS, data_flags);
            self.write(.IDSTS, 0xffffffff);
            self.write(.DBADDR, self.backend.address(&self.chain));
            self.write(.CTRL, self.read(.CTRL) | dma_ctrl);
            self.write(.BMOD, dma_mode);
            self.write(.PLDMND, 1);
            self.data = data;
            self.finished = false;
            self.phase = .armed;
        }
        pub fn data_status(self: *Self) sd.Error!sd.DataStatus {
            if (self.phase == .off or self.phase == .broken or self.phase == .clock_update) return error.IoError;
            const flags = self.read(.RINTSTS);
            const id = self.read(.IDSTS);
            var fault: ?sd.DataStatus.Fault = null;
            if (flags & ((1 << 7) | (1 << 15)) != 0) fault = .crc;
            if (flags & (1 << 9) != 0) fault = .timeout;
            if (flags & (1 << 13) != 0) fault = .start_bit;
            if (flags & ((1 << 10) | (1 << 11)) != 0) fault = if (self.data != null and self.data.? == .write) .underrun else .overrun;
            if (flags & (1 << 12) != 0 or id & dma_faults != 0) fault = .dma;
            if (self.data == null) return .{ .fault = if (flags & (1 << 12) != 0) .dma else null };
            const end = flags & (1 << 3) != 0;
            return .{ .data_end = end, .block_crc_ok = end and fault == null, .dma_done = id & (if (self.data.? == .read) @as(u32, 2) else 1) != 0, .fault = fault };
        }
        pub fn finish_data(self: *Self) sd.Error!void {
            const sample = try self.data_status();
            if (self.phase != .data or !sample.data_end or !sample.block_crc_ok or !sample.dma_done or sample.fault != null or self.read(.STATUS) & (1 << 10) != 0) return error.IoError;
            self.dma_off();
            self.invalidate_read();
            const final = try self.data_status();
            if (final.fault != null) return error.IoError;
            self.finished = true;
        }
        fn invalidate_read(self: *Self) void {
            if (self.data) |data| switch (data) {
                .read => |bytes| self.backend.sync(bytes, .invalidate),
                .write => {},
            };
        }
        fn teardown(self: *Self, poll: ?sd.Poll) sd.Error!void {
            const sample = try self.data_status();
            const complete = self.finished or (sample.fault == null and sample.data_end and sample.dma_done and self.read(.STATUS) & (1 << 10) == 0);
            self.dma_off();
            const abort = self.phase == .command or (self.phase == .data and !complete);
            self.write(.CTRL, self.read(.CTRL) | @as(u32, if (abort) 7 else 6));
            try self.wait_clear(.CTRL, 7, 500_000, poll);
            if (abort) {
                try self.wait_clear(.STATUS, 1 << 31, 500_000, poll);
                self.write(.CTRL, self.read(.CTRL) | 2);
                try self.wait_clear(.CTRL, 2, 500_000, poll);
                try self.init_dma(500_000, poll);
                self.write(.RINTSTS, 0xffffffff);
                try self.update_clock(500_000, poll);
                self.dma_off();
            }
        }
        pub fn stop_data(self: *Self, poll: ?sd.Poll) void {
            if (self.phase == .off or self.phase == .idle or self.phase == .broken) return;
            self.teardown(poll) catch {
                self.break_host();
            };
            self.invalidate_read();
            self.data = null;
            self.finished = false;
            if (self.phase != .broken) self.phase = .idle;
        }
    };
}
