const std = @import("std");
const sd = @import("../base/SD_Host.zig");
const BlockDevice = @import("../base/BlockDevice.zig");
const SD_Card = @import("sd_card.zig").SD_Card;
const block_size = BlockDevice.block_size;
const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;
const expect_error = std.testing.expectError;

const rca = 0x1234_0000;
const illegal_command = 1 << 22;
const previous_crc_error: u32 = 1 << 23;
const out_of_range = 1 << 31;
const general_error = 1 << 19;
const voltage = 0x00ff_8000;

fn SimHost(comptime alignment: comptime_int) type {
    return struct {
        const Self = @This();
        pub const dma_alignment = alignment;
        pub const max_blocks = 511;
        pub const EnableError = sd.Error;
        const Completion = enum { data_end, block_crc, dma };
        const State = enum(u4) { idle, ready, ident, stby, tran, data, rcv, prg, ina = 9 };
        const CommandFault = struct {
            index: u6,
            status: sd.CommandStatus,
            left: usize = 1,
            takes_effect: bool = false,
        };
        const DataFault = struct {
            index: u6,
            fault: ?sd.DataStatus.Fault,
            left: usize = 1,
            state: ?State = null,
            argument: ?u32 = null,
            simultaneous: bool = false,
            remove: bool = false,
        };
        // app records whether CMD55 prefixed the command, including regular fallbacks.
        const LoggedCommand = struct { index: u6, arg: u32, app: bool };

        us: u64 = 0,
        enabled: bool = false,
        /// Memory the simulated DMA cannot reach, such as flash.
        no_dma: ?[]const u8 = null,
        route_changed: bool = false,
        clock_rejected: bool = false,
        removed: bool = false,
        card_detect: bool = false,
        powered_up: bool = false,
        clocks_after_reset: bool = false,
        clocks_after_switch: bool = false,
        hz: u32 = 0,
        host_width: sd.BusWidth = .one_bit,
        card_width: sd.BusWidth = .one_bit,

        state: State = .idle,
        supports_cmd8: bool = true,
        echo: u32 = 0x1aa,
        high_capacity: bool = true,
        ocr_crc_flag: bool = true,
        ocr_voltage: u32 = voltage,
        busy_ocr: usize = 0,
        ocr_polls: usize = 0,
        first_ocr_us: ?u64 = null,
        last_ocr_us: u64 = 0,
        app: bool = false,
        app_supported: bool = true,
        csd_version: u2 = 1,
        csd_size: u22 = 0,
        csd_v1_mult: u3 = 3,
        csd_v1_read_len: u4 = 9,
        csd_read: bool = false,
        block_len: u32 = 0,
        supports_wide: bool = true,
        switch_class: bool = true,
        supports_fast: bool = true,
        switch_query_selection: u4 = 1,
        switch_selection: u4 = 1,
        select_busy_samples: usize = 0,
        select_busy_left: usize = 0,
        dat0_samples: usize = 0,
        busy_statuses: usize = 2,
        not_ready_statuses: usize = 1,
        busy_left: usize = 0,
        busy_at_reset: usize = 0,
        not_ready_left: usize = 0,
        early_status_error: u32 = 0,
        sticky_error: u32 = 0,
        illegal_count: usize = 0,

        command_fault: ?CommandFault = null,
        data_fault: ?DataFault = null,
        finish_faults: u8 = 0,
        last_completion: Completion = .dma,
        transfer_status_error: u32 = 0,
        stop_status_error: u32 = 0,
        report_read_ahead: bool = false,
        read_ahead_at_status: bool = false,

        response: ?sd.CommandStatus = null,
        active_command: sd.Command = undefined,
        response_index: u6 = 0,
        wrong_index_for: ?u6 = null,
        command_samples: usize = 0,
        data: ?sd.Data = null,
        data_index: ?u6 = null,
        data_samples: usize = 0,
        last_data_samples: usize = 0,
        write_starts: usize = 0,
        stop_wait_turns: usize = 0,
        waiting_to_stop: bool = false,
        first_block: u64 = 0,
        switch_argument: u32 = 0,
        data_len: usize = 0,
        media: [4][block_size]u8 = @splat(@splat(0)),

        commands: [2048]LoggedCommand = undefined,
        command_count: usize = 0,
        data_budget: u64 = 0,
        enable_count: usize = 0,
        trailing_clocks: usize = 0,

        pub fn now_us(self: *Self) u64 {
            return self.us;
        }

        pub fn enable(self: *Self, max_hz: u32) EnableError!void {
            std.debug.assert(!self.enabled);
            std.debug.assert(max_hz >= 100_000 and max_hz <= 400_000);
            if (self.clock_rejected) return error.UnsupportedClock;
            self.enabled = true;
            self.enable_count += 1;
            self.powered_up = false;
            self.route_changed = false;
            self.hz = max_hz;
            self.host_width = .one_bit;
        }

        pub fn disable(self: *Self) void {
            std.debug.assert(self.data == null and self.response == null);
            if (!self.enabled) return;
            self.advance_clocks(8);
            self.trailing_clocks += 8;
            self.enabled = false;
        }

        fn advance_clocks(self: *Self, clocks: u16) void {
            self.us += std.math.divCeil(u64, @as(u64, clocks) * 1_000_000, self.hz) catch unreachable;
        }

        pub fn idle_clocks(self: *Self, delay_us: u32, clocks: u16, hook: ?sd.Poll) sd.Error!void {
            std.debug.assert(self.enabled and self.data == null and self.response == null);
            sd.Poll.run(hook);
            try self.check_route();
            self.us += delay_us;
            self.advance_clocks(clocks);
            if (!self.powered_up) {
                std.debug.assert(delay_us >= 1000 and clocks >= 74);
                self.powered_up = true;
            } else if (self.state == .idle) {
                self.clocks_after_reset = clocks >= 8;
            } else if (self.state == .tran) {
                self.clocks_after_switch = clocks >= 8;
            }
        }

        pub fn set_clock(self: *Self, max_hz: u32) sd.Error!void {
            std.debug.assert(self.data == null and self.response == null and self.state == .tran);
            try self.check_route();
            if (max_hz > 25_000_000) std.debug.assert(self.clocks_after_switch and max_hz <= 50_000_000);
            self.hz = max_hz;
        }

        pub fn set_bus_width(self: *Self, width: sd.BusWidth) sd.Error!void {
            std.debug.assert(self.data == null and self.response == null and self.card_width == width);
            try self.check_route();
            self.host_width = width;
        }

        fn check_route(self: *Self) sd.Error!void {
            if (self.route_changed) return error.PinRouteChanged;
            if (self.removed and self.card_detect) return error.CardRemoved;
        }

        pub fn start_command(self: *Self, command: sd.Command) sd.Error!void {
            std.debug.assert(self.enabled and self.powered_up and self.response == null);
            try self.check_route();
            const is_app = self.app and command.index != 55;
            self.app = false;
            self.commands[self.command_count] = .{ .index = command.index, .arg = command.argument, .app = is_app };
            self.command_count += 1;
            if (command.index == 24 or command.index == 25) {
                std.debug.assert(self.data.? == .write and self.data_len == block_size);
                std.debug.assert(self.data_index == null);
            }
            self.command_samples = 0;
            self.active_command = command;
            self.response_index = switch (command.response) {
                .r2, .r3 => 63,
                else => command.index,
            };
            if (self.wrong_index_for == command.index) {
                self.wrong_index_for = null;
                self.response_index = command.index ^ 1;
            }

            if (self.removed and command.index != 0) {
                self.response = .timeout;
                return;
            }
            if (self.command_fault) |*fault| {
                if (fault.left != 0 and fault.index == command.index) {
                    fault.left -= 1;
                    if (fault.takes_effect) _ = self.respond(command, is_app);
                    self.response = fault.status;
                    return;
                }
            }
            self.response = self.respond(command, is_app);
        }

        pub fn command_status(self: *Self) sd.Error!sd.CommandStatus {
            try self.check_route();
            self.us += 1000;
            self.command_samples += 1;
            // Give the hook a turn before and during each wait.
            if (self.command_samples == 1) return .pending;
            const status = self.response.?;
            if (status == .response) try self.active_command.validate_response_index(self.response_index);
            if (self.data != null and self.data.? == .write and self.data_index == null and
                (status == .response or status == .crc_fail))
            {
                self.data_index = self.active_command.index;
                self.write_starts += 1;
            }
            return status;
        }

        pub fn stop_command(self: *Self) void {
            std.debug.assert(self.response != null);
            self.response = null;
        }

        pub fn dat0_high(self: *Self) sd.Error!bool {
            std.debug.assert(self.enabled and self.response == null and self.data == null);
            try self.check_route();
            self.us += 1000;
            self.dat0_samples += 1;
            if (self.select_busy_left != 0) {
                self.select_busy_left -= 1;
                return false;
            }
            if (self.state == .prg) {
                self.advance_programming();
                return false;
            }
            return true;
        }

        fn advance_programming(self: *Self) void {
            if (self.busy_left == 0) return;
            self.busy_left -= 1;
            if (self.busy_left == 0) self.state = .tran;
        }

        fn illegal(self: *Self) sd.CommandStatus {
            self.illegal_count += 1;
            self.sticky_error |= illegal_command;
            return .timeout;
        }

        fn r1(self: *Self, extra: u32) sd.CommandStatus {
            const ready: u32 = if (self.state == .tran and self.not_ready_left == 0) 1 << 8 else 0;
            const result = extra | self.sticky_error | (@as(u32, @backingInt(self.state)) << 9) | ready;
            self.sticky_error = 0;
            return .{ .response = result };
        }

        fn respond(self: *Self, cmd: sd.Command, is_app: bool) sd.CommandStatus {
            const arg = cmd.argument;
            if (self.state == .ina) return if (cmd.response == .none) .{ .response = 0 } else self.illegal();
            if (self.select_busy_left != 0 and cmd.index != 0 and cmd.index != 13) return self.illegal();
            if (is_app) switch (cmd.index) {
                41 => {
                    if (self.state != .idle or arg & voltage == 0 or cmd.response != .r3) return self.illegal();
                    if ((arg & (1 << 30) != 0) != self.supports_cmd8) return self.illegal();
                    if (self.first_ocr_us == null) self.first_ocr_us = self.us;
                    self.last_ocr_us = self.us;
                    self.ocr_polls += 1;
                    const compatible = self.ocr_voltage & arg & voltage != 0;
                    const ready = compatible and self.ocr_polls > self.busy_ocr;
                    if (!compatible) self.state = .ina else if (ready) self.state = .ready;
                    const ocr = self.ocr_voltage |
                        (if (ready) @as(u32, 1 << 31) else 0) |
                        (if (self.high_capacity) @as(u32, 1 << 30) else 0);
                    return if (self.ocr_crc_flag) .{ .crc_fail = ocr } else .{ .response = ocr };
                },
                51 => {
                    if (self.state != .tran or arg != 0 or cmd.response != .r1) return self.illegal();
                    const status = self.r1(1 << 5);
                    self.begin_read(cmd.index, 8);
                    return status;
                },
                6 => {
                    if (self.state != .tran or arg != 2 or !self.supports_wide or cmd.response != .r1)
                        return self.illegal();
                    const status = self.r1(1 << 5);
                    self.card_width = .four_bit;
                    return status;
                },
                // The simulator has no implementation of these defined ACMDs.
                13, 18, 22, 23, 25, 26, 38, 42, 43...49 => return self.illegal(),
                // An undefined ACMD is interpreted as a regular command (SD §4.3.9.1).
                else => {},
            };
            switch (cmd.index) {
                0 => {
                    if (arg != 0 or cmd.response != .none) return self.illegal();
                    self.state = .idle;
                    self.csd_read = false;
                    self.block_len = if (self.high_capacity) block_size else 0;
                    self.card_width = .one_bit;
                    self.clocks_after_reset = false;
                    self.clocks_after_switch = false;
                    self.ocr_polls = 0;
                    self.first_ocr_us = null;
                    self.busy_at_reset = self.busy_left;
                    self.busy_left = 0;
                    self.select_busy_left = 0;
                    self.not_ready_left = 0;
                    self.sticky_error = 0;
                    return .{ .response = 0 };
                },
                8 => {
                    if (self.state != .idle or !self.clocks_after_reset or arg != 0x1aa or cmd.response != .r7)
                        return self.illegal();
                    if (!self.supports_cmd8) return self.illegal();
                    return .{ .response = self.echo };
                },
                55 => {
                    if (!self.clocks_after_reset or cmd.response != .r1 or
                        !((self.state == .idle and arg == 0) or
                            (arg == rca and @backingInt(self.state) >= @backingInt(State.stby))))
                        return self.illegal();
                    self.app = self.app_supported;
                    return self.r1(if (self.app) 1 << 5 else 0);
                },
                2 => {
                    if (self.state != .ready or arg != 0 or cmd.response != .r2) return self.illegal();
                    self.state = .ident;
                    return .{ .response = 0xaabb_ccdd_eeff_1122_3344_5566_7788_9900 };
                },
                3 => {
                    if (self.state != .ident or arg != 0 or cmd.response != .r6) return self.illegal();
                    self.state = .stby;
                    return .{ .response = rca };
                },
                9 => {
                    if (self.state != .stby or arg != rca or cmd.response != .r2) return self.illegal();
                    self.csd_read = true;
                    const size = if (self.csd_version == 0)
                        (@as(u128, self.csd_size) << 62) | (@as(u128, self.csd_v1_mult) << 47) |
                            (@as(u128, self.csd_v1_read_len) << 80)
                    else
                        @as(u128, self.csd_size) << 48;
                    return .{ .response = (@as(u128, self.csd_version) << 126) | size |
                        (@as(u128, @intFromBool(self.switch_class)) << 94) };
                },
                7 => {
                    if (self.state != .stby or arg != rca or !self.csd_read or cmd.response != .r1b)
                        return self.illegal();
                    const status = self.r1(0);
                    self.state = .tran;
                    self.select_busy_left = self.select_busy_samples;
                    return status;
                },
                16 => {
                    if (self.state != .tran or self.high_capacity or arg != block_size or cmd.response != .r1)
                        return self.illegal();
                    self.block_len = arg;
                    return self.r1(0);
                },
                6 => {
                    if (self.state != .tran or !self.switch_class or cmd.response != .r1 or
                        (arg != 0x00ff_fff1 and arg != 0x80ff_fff1)) return self.illegal();
                    const status = self.r1(0);
                    self.switch_argument = arg;
                    self.begin_read(cmd.index, 64);
                    return status;
                },
                17, 18, 24, 25 => {
                    if (self.state != .tran or self.not_ready_left != 0 or self.block_len != block_size or
                        cmd.response != .r1) return self.illegal();
                    if (!self.high_capacity and arg % block_size != 0) return self.r1(1 << 30);
                    self.first_block = if (self.high_capacity) arg else arg / block_size;
                    if (self.first_block >= self.num_blocks()) return self.r1(out_of_range);
                    const transfer_error = self.transfer_status_error;
                    self.transfer_status_error = 0;
                    const status = self.r1(transfer_error);
                    if (transfer_error & ~(previous_crc_error | illegal_command) != 0) return status;
                    if (cmd.index == 17 or cmd.index == 18) {
                        self.begin_read(cmd.index, block_size);
                    } else {
                        self.state = .rcv;
                    }
                    return status;
                },
                12 => {
                    std.debug.assert(self.data == null);
                    if ((self.state != .data and self.state != .rcv) or arg != 0 or cmd.response != .r1b)
                        return self.illegal();
                    const status = self.r1(self.stop_status_error);
                    self.stop_status_error = 0;
                    if (self.state == .rcv) self.begin_programming() else self.state = .tran;
                    return status;
                },
                13 => {
                    std.debug.assert(self.data == null);
                    if (arg != rca or cmd.response != .r1 or @backingInt(self.state) < @backingInt(State.stby))
                        return self.illegal();
                    const status = self.r1(self.early_status_error);
                    self.early_status_error = 0;
                    if (self.state == .prg and self.busy_left != 0) {
                        self.advance_programming();
                    } else if (self.state == .tran and self.not_ready_left != 0) {
                        self.not_ready_left -= 1;
                    }
                    return status;
                },
                else => return self.illegal(),
            }
        }

        pub fn dma_capable(self: *const Self, bytes: []const u8) bool {
            const region = self.no_dma orelse return true;
            const start = @intFromPtr(bytes.ptr);
            const end = start + bytes.len;
            return end <= @intFromPtr(region.ptr) or start >= @intFromPtr(region.ptr) + region.len;
        }

        pub fn start_data(self: *Self, data: sd.Data, len: u16, budget: u64) sd.Error!void {
            std.debug.assert(self.enabled and self.response == null and self.data == null);
            try self.check_route();
            std.debug.assert(self.host_width == self.card_width);
            const span: []const u8 = switch (data) {
                .read => |buf| buf,
                .write => |buf| buf,
            };
            std.debug.assert(@intFromPtr(span.ptr) % dma_alignment == 0 and self.dma_capable(span));
            const bytes = span.len;
            std.debug.assert(bytes > 0 and bytes % len == 0 and bytes / len <= max_blocks);
            self.data = data;
            self.data_len = len;
            self.data_samples = 0;
            self.data_budget = budget;
        }

        fn begin_read(self: *Self, index: u6, len: u16) void {
            std.debug.assert(self.data.? == .read and self.data_len == len);
            self.data_index = index;
            self.state = .data;
        }

        fn begin_programming(self: *Self) void {
            self.busy_left = self.busy_statuses;
            self.not_ready_left = self.not_ready_statuses;
            self.state = if (self.busy_left == 0) .tran else .prg;
        }

        fn num_blocks(self: *Self) u64 {
            const units = @as(u64, self.csd_size) + 1;
            if (self.high_capacity) return units * 1024;
            return (units << (@as(u6, self.csd_v1_mult) + self.csd_v1_read_len + 2)) / block_size;
        }

        fn complete_data(self: *Self, index: u6) void {
            switch (self.data.?) {
                .read => |buf| switch (index) {
                    51 => {
                        @memset(buf, 0);
                        buf[1] = if (self.supports_wide) 5 else 1;
                        self.state = .tran;
                    },
                    6 => {
                        @memset(buf, 0);
                        buf[13] = if (self.supports_fast) 3 else 1;
                        buf[16] = if (self.switch_argument & 0x8000_0000 == 0)
                            self.switch_query_selection
                        else
                            self.switch_selection;
                        self.state = .tran;
                    },
                    17, 18 => {
                        const count = buf.len / block_size;
                        std.debug.assert((count == 1) == (index == 17));
                        std.debug.assert(self.first_block + count <= self.num_blocks());
                        for (0..count) |i| {
                            const block = self.first_block + i;
                            const dst = buf[i * block_size ..][0..block_size];
                            if (block < self.media.len) @memcpy(dst, &self.media[@intCast(block)]) else @memset(dst, @truncate(block));
                        }
                        if (index == 17) self.state = .tran;
                        if (index == 18 and self.first_block + count == self.num_blocks() and self.report_read_ahead) {
                            if (self.read_ahead_at_status) self.early_status_error |= out_of_range else self.sticky_error |= out_of_range;
                        }
                    },
                    else => unreachable,
                },
                .write => |buf| {
                    const count = buf.len / block_size;
                    std.debug.assert((count == 1) == (index == 24));
                    std.debug.assert(self.first_block + count <= self.num_blocks());
                    for (0..count) |i| {
                        const block = self.first_block + i;
                        if (block < self.media.len) @memcpy(&self.media[@intCast(block)], buf[i * block_size ..][0..block_size]);
                    }
                    if (index == 24) self.begin_programming();
                },
            }
        }

        pub fn data_status(self: *Self) sd.Error!sd.DataStatus {
            try self.check_route();
            const index = self.data_index.?;
            self.us += 1000;
            self.data_samples += 1;
            if (self.data_fault) |*fault| {
                if (fault.left != 0 and fault.index == index and
                    (fault.argument == null or fault.argument == self.switch_argument))
                {
                    if (fault.fault == null) return .{};
                    fault.left -= 1;
                    if (fault.state) |state| {
                        if (state == .prg) self.begin_programming() else self.state = state;
                    }
                    if (fault.remove) self.removed = true;
                    return .{
                        .fault = fault.fault,
                        .data_end = fault.simultaneous,
                        .block_crc_ok = fault.simultaneous,
                        .dma_done = fault.simultaneous,
                    };
                }
            }
            const complete = self.data_samples >= 4;
            if (self.data_samples == 4) self.complete_data(index);
            return .{
                .data_end = complete or self.last_completion != .data_end,
                .block_crc_ok = complete or self.last_completion != .block_crc,
                .dma_done = complete or self.last_completion != .dma,
            };
        }

        pub fn finish_data(self: *Self) sd.Error!void {
            try self.check_route();
            std.debug.assert(self.data != null and self.data_samples >= 4);
            const write = self.data.? == .write;
            self.stop_data(null);
            if (write and self.finish_faults != 0) {
                self.finish_faults -= 1;
                return error.IoError;
            }
        }

        pub fn stop_data(self: *Self, poll_hook: ?sd.Poll) void {
            if (self.data == null) return;
            self.waiting_to_stop = true;
            for (0..self.stop_wait_turns) |_| {
                sd.Poll.run(poll_hook);
                self.us += 1000;
            }
            self.waiting_to_stop = false;
            self.last_data_samples = self.data_samples;
            self.data = null;
            self.data_index = null;
        }

        fn log(self: *Self) []const LoggedCommand {
            return self.commands[0..self.command_count];
        }

        fn clear_log(self: *Self) void {
            self.command_count = 0;
        }

        fn count_commands(self: *Self, index: u6, is_app: bool) usize {
            var n: usize = 0;
            for (self.log()) |cmd| {
                if (cmd.index == index and cmd.app == is_app) n += 1;
            }
            return n;
        }

        fn expect_commands(self: *Self, indices: []const u6) !void {
            try expect_equal(indices.len, self.log().len);
            for (indices, self.log()) |index, cmd| try expect_equal(index, cmd.index);
        }
    };
}

const Sim = SimHost(4);
const Card = SD_Card(Sim);

test "identification: v1, v2, bad echo" {
    var v1: Sim = .{ .supports_cmd8 = false, .high_capacity = false, .csd_version = 0, .switch_class = false };
    var card: Card = .{ .host = &v1 };
    try card.init();
    try v1.expect_commands(&.{ 0, 8, 0, 55, 41, 2, 3, 9, 7, 16, 55, 51, 55, 6 });
    try expect_equal(@as(u32, voltage), v1.log()[4].arg);
    try expect_equal(@as(usize, 1), v1.illegal_count); // CMD8 on v1.

    var v2: Sim = .{};
    card = .{ .host = &v2 };
    try card.init();
    try expect_equal(@as(usize, 1), v2.count_commands(0, false));
    try expect_equal(@as(u32, voltage | (1 << 30)), v2.log()[3].arg);

    for ([_]u32{ 0x1ab, 0x2aa }) |echo| {
        var bad: Sim = .{ .echo = echo };
        card = .{ .host = &bad };
        try expect_error(error.UnsupportedCard, card.init());
        try bad.expect_commands(&.{ 0, 8 });
        try expect(!bad.enabled);
    }
}

test "addressing by capacity" {
    for ([_]bool{ false, true }) |high_capacity| {
        var sim: Sim = .{
            .high_capacity = high_capacity,
            .csd_version = if (high_capacity) 1 else 0,
            .busy_ocr = 3,
            .csd_size = 7,
        };
        var card: Card = .{ .host = &sim };
        try card.init();
        try expect_equal(@as(usize, 4), sim.count_commands(41, true));
        for (0..4) |i| {
            try expect_equal(@as(u6, 55), sim.log()[2 + i * 2].index);
            try expect_equal(@as(u32, 0), sim.log()[2 + i * 2].arg);
        }
        sim.clear_log();
        var buf: [block_size]u8 align(4) = @splat(42);
        const device = card.block_device();
        try device.write_blocks(3, &buf);
        @memset(&buf, 0);
        try device.read_blocks(3, &buf);
        try expect_equal(@as(u8, 42), buf[0]);
        for (sim.log()) |cmd| {
            if (cmd.index == 17 or cmd.index == 24)
                try expect_equal(@as(u32, if (high_capacity) 3 else 3 * block_size), cmd.arg);
        }
        try expect_equal(@as(usize, 0), sim.illegal_count);
    }

    var busy: Sim = .{ .busy_ocr = std.math.maxInt(usize) };
    var card: Card = .{ .host = &busy };
    try expect_error(error.Timeout, card.init());
    try expect(busy.last_ocr_us - busy.first_ocr_us.? >= 1_490_000);
    try expect(busy.us - busy.first_ocr_us.? <= 1_505_000);
    try expect_equal(@as(usize, 0), busy.count_commands(2, false));
}

test "R1 errors fail" {
    var buf: [block_size]u8 align(4) = undefined;
    // Every current-command error in SD Table 4-36, and the locked status.
    for ([_]u5{ 31, 30, 29, 28, 27, 26, 25, 24, 21, 20, 19, 16, 15, 3 }) |bit| {
        var sim: Sim = .{};
        var card: Card = .{ .host = &sim };
        try card.init();
        sim.clear_log();
        sim.transfer_status_error = @as(u32, 1) << bit;
        try card.read_blocks(0, &buf);
        try sim.expect_commands(&.{ 17, 13, 17, 13 });
    }
    var sim: Sim = .{};
    var card: Card = .{ .host = &sim };
    try card.init();
    sim.clear_log();
    sim.transfer_status_error = previous_crc_error | illegal_command;
    try card.read_blocks(0, &buf);
    try sim.expect_commands(&.{ 17, 13 });
}

test "last block read" {
    var sim: Sim = .{ .report_read_ahead = true };
    var card: Card = .{ .host = &sim };
    try card.init();
    var buf: [2 * block_size]u8 align(4) = undefined;

    for ([_]bool{ false, true }) |at_status| {
        sim.clear_log();
        sim.read_ahead_at_status = at_status;
        try card.read_blocks(1022, &buf);
        try sim.expect_commands(&.{ 18, 12, 13 });
    }
    sim.clear_log();
    sim.stop_status_error = out_of_range;
    try card.read_blocks(1021, &buf);
    try sim.expect_commands(&.{ 18, 12, 13, 18, 12, 13 });
    sim.clear_log();
    sim.transfer_status_error = out_of_range;
    try card.read_blocks(1022, &buf);
    try sim.expect_commands(&.{ 18, 13, 18, 12, 13 });
    sim.clear_log();
    sim.stop_status_error = general_error;
    try card.read_blocks(1022, &buf);
    try sim.expect_commands(&.{ 18, 12, 13, 18, 12, 13 });
    sim.clear_log();
    sim.early_status_error = out_of_range;
    try card.read_blocks(1023, buf[0..block_size]);
    try sim.expect_commands(&.{ 17, 13, 17, 13 });
}

test "multi-block ends" {
    var sim: Sim = .{};
    var card: Card = .{ .host = &sim };
    try card.init();
    var buf: [2 * block_size]u8 align(4) = @splat(7);
    sim.clear_log();
    try card.write_blocks(0, &buf);
    const expected: [2 * block_size]u8 = @splat(7);
    @memset(&buf, 0);
    try card.read_blocks(0, &buf);
    try std.testing.expectEqualSlices(u8, &expected, &buf);
    try sim.expect_commands(&.{ 25, 12, 13, 13, 18, 12, 13 });
    try expect_equal(@as(usize, 0), sim.illegal_count);
}

test "recovery by card state" {
    var buf: [2 * block_size]u8 align(4) = @splat(42);
    for ([_]Sim.State{ .data, .rcv, .prg, .tran }) |state| {
        var sim: Sim = .{};
        var card: Card = .{ .host = &sim };
        try card.init();
        sim.clear_log();
        const index: u6 = if (state == .rcv or state == .prg) 25 else 18;
        sim.data_fault = .{ .index = index, .fault = .crc, .state = state };
        if (index == 25) try card.write_blocks(0, &buf) else try card.read_blocks(0, &buf);
        try expect_equal(@as(usize, 2), sim.count_commands(index, false));
        try expect_equal(@as(usize, if (state == .data or state == .rcv) 2 else 1), sim.count_commands(12, false));
        try expect_equal(@as(u6, 13), sim.log()[1].index);
        try expect_equal(@as(usize, 0), sim.illegal_count);
    }
}

test "identification order" {
    for ([_]bool{ false, true }) |high_capacity| {
        var sim: Sim = .{ .high_capacity = high_capacity, .csd_version = if (high_capacity) 1 else 0 };
        var card: Card = .{ .host = &sim };
        try card.init();
        try expect_equal(@as(u6, 9), sim.log()[6].index);
        try expect_equal(@as(u6, 7), sim.log()[7].index);
        try expect_equal(@as(usize, if (high_capacity) 0 else 1), sim.count_commands(16, false));
        if (!high_capacity) try expect_equal(@as(u32, block_size), sim.log()[8].arg);
    }
}

test "CSD capacity" {
    var v1: Sim = .{
        .high_capacity = false,
        .csd_version = 0,
        .csd_size = 0xabc,
        .csd_v1_mult = 7,
        .csd_v1_read_len = 10,
    };
    var card: Card = .{ .host = &v1 };
    try card.init();
    try expect_equal(@as(u64, (0xabc + 1) * 1024), try card.block_count());

    var v2: Sim = .{ .csd_size = 0x3f_ffff };
    card = .{ .host = &v2 };
    try card.init();
    try expect_equal(@as(u64, 1) << 32, try card.block_count());
    var last: [block_size]u8 align(4) = undefined;
    try card.read_blocks(0xffff_ffff, &last);

    for ([_]u2{ 2, 3 }) |version| {
        for ([_]bool{ false, true }) |high_capacity| {
            var unsupported: Sim = .{ .csd_version = version, .high_capacity = high_capacity };
            card = .{ .host = &unsupported };
            try expect_error(error.UnsupportedCard, card.init());
            try expect_equal(@as(usize, 0), unsupported.count_commands(7, false));
        }
    }
}

test "bus width" {
    for ([_]bool{ false, true }) |wide| {
        var sim: Sim = .{ .supports_wide = wide };
        var card: Card = .{ .host = &sim };
        try card.init();
        try expect_equal(@as(usize, @intFromBool(wide)), sim.count_commands(6, true));
        try expect_equal(if (wide) sd.BusWidth.four_bit else .one_bit, sim.host_width);
        try expect_equal(@as(usize, 0), sim.illegal_count);
    }
}

test "speed switch" {
    const Case = struct { class: bool, support: bool, query: u4, selected: u4, cmds: usize, hz: u32 };
    for ([_]Case{
        .{ .class = false, .support = true, .query = 1, .selected = 1, .cmds = 0, .hz = 25_000_000 },
        .{ .class = true, .support = false, .query = 1, .selected = 1, .cmds = 1, .hz = 25_000_000 },
        .{ .class = true, .support = true, .query = 0, .selected = 1, .cmds = 1, .hz = 25_000_000 },
        .{ .class = true, .support = true, .query = 1, .selected = 0xf, .cmds = 2, .hz = 25_000_000 },
        .{ .class = true, .support = true, .query = 1, .selected = 1, .cmds = 2, .hz = 50_000_000 },
    }) |case| {
        var sim: Sim = .{
            .switch_class = case.class,
            .supports_fast = case.support,
            .switch_query_selection = case.query,
            .switch_selection = case.selected,
        };
        var card: Card = .{ .host = &sim };
        try card.init();
        try expect_equal(case.cmds, sim.count_commands(6, false));
        try expect_equal(case.hz, sim.hz);
    }
}

test "write waits for programming" {
    var sim: Sim = .{};
    var card: Card = .{ .host = &sim };
    try card.init();
    const buf: [block_size]u8 align(4) = @splat(35);
    sim.clear_log();
    try card.write_blocks(0, &buf);
    try sim.expect_commands(&.{ 24, 13, 13, 13, 13 });
    try expect_equal(Sim.State.tran, sim.state);
    try expect_equal(@as(usize, 0), sim.not_ready_left);
    try expect_equal(@as(u64, 750_000), sim.data_budget);
    sim.clear_log();
    sim.begin_programming();
    try card.block_device().sync();
    try sim.expect_commands(&.{ 13, 13, 13, 13 });
}

test "identifying command failures and probes" {
    const Case = struct { index: u6, response: sd.CommandStatus, err: Card.InitError };
    for ([_]Case{
        .{ .index = 55, .response = .timeout, .err = error.UnsupportedCard },
        .{ .index = 55, .response = .{ .crc_fail = 1 << 5 }, .err = error.IoError },
        .{ .index = 8, .response = .{ .crc_fail = 0x1aa }, .err = error.IoError },
        .{ .index = 41, .response = .timeout, .err = error.Timeout },
        .{ .index = 2, .response = .timeout, .err = error.Timeout },
        .{ .index = 9, .response = .pending, .err = error.Timeout },
        .{ .index = 9, .response = .{ .crc_fail = @as(u128, 1) << 126 }, .err = error.IoError },
        .{ .index = 6, .response = .{ .crc_fail = 0 }, .err = error.IoError },
        .{ .index = 3, .response = .{ .response = rca | (1 << 13) }, .err = error.IoError },
    }) |case| {
        var sim: Sim = .{
            .supports_wide = false,
            .command_fault = .{ .index = case.index, .status = case.response },
        };
        var card: Card = .{ .host = &sim };
        try expect_error(case.err, card.init());
        try expect_equal(case.index, sim.log()[sim.log().len - 1].index);
        try expect(!sim.enabled);
        try expect_error(error.NotInitialized, card.block_count());
        if (case.response == .pending) try expect(sim.us < 120_000);
    }
    var sim: Sim = .{ .app_supported = false };
    var card: Card = .{ .host = &sim };
    try expect_error(error.IoError, card.init());
    try sim.expect_commands(&.{ 0, 8, 55 });
    sim.app_supported = true;
    sim.ocr_voltage = 0;
    try expect_error(error.UnsupportedCard, card.init());
    sim.ocr_voltage = voltage;
    sim.clock_rejected = true;
    sim.clear_log();
    try expect_error(error.UnsupportedClock, card.init());
    try sim.expect_commands(&.{});
}

test "identifying data completion and faults" {
    for (std.enums.values(sd.DataStatus.Fault)) |fault| {
        var sim: Sim = .{ .data_fault = .{ .index = 51, .fault = fault, .simultaneous = true } };
        var card: Card = .{ .host = &sim };
        try expect_error(if (fault == .timeout) error.Timeout else error.IoError, card.init());
        try expect_equal(@as(usize, 0), sim.count_commands(6, true));
        try expect(!sim.enabled);
    }
    var sim: Sim = .{ .switch_class = false };
    var card: Card = .{ .host = &sim };
    try card.init();
    try expect_equal(@as(usize, 4), sim.last_data_samples);
    sim.data_fault = .{ .index = 51, .fault = null };
    try expect_error(error.Timeout, card.init());
    try expect_equal(@as(usize, 98), sim.last_data_samples);
}

test "CMD6 data faults require a responsive card in tran" {
    const Case = struct { state: Sim.State, status: ?sd.CommandStatus, ready: bool, err: ?Card.InitError };
    const cases = [_]Case{
        .{ .state = .tran, .status = null, .ready = true, .err = null },
        .{ .state = .data, .status = null, .ready = false, .err = error.IoError },
        .{ .state = .tran, .status = .timeout, .ready = false, .err = error.Timeout },
        .{ .state = .tran, .status = .{ .response = 4 << 9 }, .ready = false, .err = error.IoError },
    };
    for ([_]u32{ 0x00ff_fff1, 0x80ff_fff1 }, 1..) |arg, cmd_count| {
        for (cases) |case| {
            var sim: Sim = .{ .data_fault = .{ .index = 6, .fault = .crc, .state = case.state, .argument = arg } };
            if (case.status) |status| sim.command_fault = .{ .index = 13, .status = status };
            var card: Card = .{ .host = &sim };
            if (case.err) |err| {
                try expect_error(err, card.init());
            } else {
                try card.init();
                try expect_equal(@as(u32, 25_000_000), sim.hz);
            }
            try expect_equal(case.ready, sim.enabled);
            try expect_equal(@as(usize, 1), sim.count_commands(13, false));
            try expect_equal(cmd_count, sim.count_commands(6, false));
            try expect_equal(arg, sim.log()[sim.log().len - 2].arg);
        }
    }
}

test "transferring command errors recover from both sides of acceptance" {
    for ([_]sd.CommandStatus{ .timeout, .{ .crc_fail = 0 }, .pending }) |status| {
        for ([_]bool{ false, true }) |accepted| {
            var sim: Sim = .{ .command_fault = .{ .index = 17, .status = status, .takes_effect = accepted } };
            var card: Card = .{ .host = &sim };
            try card.init();
            sim.clear_log();
            var buf: [block_size]u8 align(4) = undefined;
            try card.read_blocks(0, &buf);
            if (accepted)
                try sim.expect_commands(&.{ 17, 13, 12, 13, 17, 13 })
            else
                try sim.expect_commands(&.{ 17, 13, 17, 13 });
            try expect_equal(@as(usize, 0), sim.illegal_count);
        }
    }

    for ([_]sd.CommandStatus{ .timeout, .{ .crc_fail = 0 }, .{ .response = general_error } }) |status| {
        for ([_]bool{ false, true }) |accepted| {
            var sim: Sim = .{
                .command_fault = .{ .index = 24, .status = status, .takes_effect = accepted },
                .busy_statuses = 0,
                .not_ready_statuses = 0,
            };
            var card: Card = .{ .host = &sim };
            try card.init();
            sim.clear_log();
            const buf: [block_size]u8 align(4) = @splat(23);
            try card.write_blocks(0, &buf);
            if (accepted)
                try sim.expect_commands(&.{ 24, 13, 12, 13, 24, 13 })
            else
                try sim.expect_commands(&.{ 24, 13, 24, 13 });
            try expect_equal(@as(usize, if (status == .timeout) 1 else 2), sim.write_starts);
            try std.testing.expectEqualSlices(u8, &buf, &sim.media[0]);
        }
    }
}

test "transferring data faults win over completion and retry once" {
    for (std.enums.values(sd.DataStatus.Fault)) |fault| {
        var sim: Sim = .{ .data_fault = .{
            .index = 17,
            .fault = fault,
            .left = 2,
            .simultaneous = true,
        } };
        var card: Card = .{ .host = &sim };
        try card.init();
        sim.clear_log();
        var buf: [block_size]u8 align(4) = undefined;
        try expect_error(if (fault == .timeout) error.Timeout else error.IoError, card.read_blocks(0, &buf));
        try sim.expect_commands(&.{ 17, 13, 12, 13, 17, 13, 12, 13 });
        try expect(!sim.enabled);
        try expect_error(error.NotInitialized, card.read_blocks(0, &buf));
    }
    var sim: Sim = .{ .data_fault = .{ .index = 17, .fault = null } };
    var card: Card = .{ .host = &sim };
    try card.init();
    sim.clear_log();
    var buf: [block_size]u8 align(4) = undefined;
    try expect_error(error.Timeout, card.read_blocks(0, &buf));
    try sim.expect_commands(&.{ 17, 13, 12, 13, 17, 13, 12, 13 });
    try expect_equal(@as(usize, 98), sim.last_data_samples);
    try expect(!sim.enabled);
}

test "a write fault during data teardown wins over provisional completion" {
    for ([_]u8{ 1, 2 }) |faults| {
        var sim: Sim = .{ .finish_faults = faults, .busy_statuses = 0, .not_ready_statuses = 0 };
        var card: Card = .{ .host = &sim };
        try card.init();
        sim.clear_log();
        var buf: [2 * block_size]u8 align(4) = @splat(0x5a);
        if (faults == 1) {
            try card.write_blocks(0, &buf);
        } else {
            try expect_error(error.IoError, card.write_blocks(0, &buf));
        }
        // A suspect chunk is stopped only after CMD13 confirms rcv.
        try sim.expect_commands(if (faults == 1)
            &.{ 25, 13, 12, 13, 25, 12, 13 }
        else
            &.{ 25, 13, 12, 13, 25, 13, 12, 13 });
        try expect_equal(@as(u8, 0), sim.finish_faults);
    }
}

test "each data completion event is required during identification and transfer" {
    for (std.enums.values(Sim.Completion)) |event| {
        var sim: Sim = .{ .switch_class = false, .last_completion = event };
        var card: Card = .{ .host = &sim };
        try card.init();
        try expect_equal(@as(usize, 4), sim.last_data_samples);
        var buf: [block_size]u8 align(4) = undefined;
        try card.read_blocks(0, &buf);
        try expect_equal(@as(usize, 4), sim.last_data_samples);
        try expect_equal(@as(usize, 1), sim.count_commands(17, false));
    }
}

test "recovery checks the state again after a lost stop command" {
    var sim: Sim = .{
        .data_fault = .{ .index = 17, .fault = .crc },
        .command_fault = .{ .index = 12, .status = .timeout },
    };
    var card: Card = .{ .host = &sim };
    try card.init();
    sim.clear_log();
    var buf: [block_size]u8 align(4) = undefined;
    try card.read_blocks(0, &buf);
    try sim.expect_commands(&.{ 17, 13, 12, 13, 12, 13, 17, 13 });
    try expect_equal(@as(usize, 0), sim.illegal_count);
}

test "CMD12 response loss is reconciled by CMD13 before retry" {
    for ([_]sd.CommandStatus{ .timeout, .{ .crc_fail = 0 } }) |status| {
        for ([_]bool{ false, true }) |take_effect| {
            var sim: Sim = .{ .command_fault = .{ .index = 12, .status = status, .takes_effect = take_effect } };
            var card: Card = .{ .host = &sim };
            try card.init();
            sim.clear_log();
            var buf: [2 * block_size]u8 align(4) = undefined;
            try card.read_blocks(0, &buf);
            if (take_effect)
                try sim.expect_commands(&.{ 18, 12, 13, 18, 12, 13 })
            else
                try sim.expect_commands(&.{ 18, 12, 13, 12, 13, 18, 12, 13 });
            try expect_equal(@as(usize, 0), sim.illegal_count);
        }
    }
}

test "settling retries CMD13 response errors up to three times" {
    for ([_]sd.CommandStatus{ .timeout, .{ .crc_fail = 0 } }) |status| {
        for ([_]usize{ 3, 4 }) |misses| {
            var sim: Sim = .{ .command_fault = .{ .index = 13, .status = status, .left = misses } };
            var card: Card = .{ .host = &sim };
            try card.init();
            sim.clear_log();
            var buf: [block_size]u8 align(4) = undefined;
            if (misses == 3) {
                try card.read_blocks(0, &buf);
                try sim.expect_commands(&.{ 17, 13, 13, 13, 13, 17, 13 });
            } else {
                try expect_error(if (status == .timeout) error.Timeout else error.IoError, card.read_blocks(0, &buf));
                try sim.expect_commands(&.{ 17, 13, 13, 13, 13 });
                try expect(!sim.enabled);
            }
        }
    }
}

test "lost CMD13 can consume a write or sync error" {
    for ([_]sd.CommandStatus{ .timeout, .{ .crc_fail = 0 } }) |status| {
        for ([_]usize{ 1, 2 }) |blocks| {
            var sim: Sim = .{ .busy_statuses = 0, .not_ready_statuses = 0 };
            var card: Card = .{ .host = &sim };
            try card.init();
            sim.clear_log();
            sim.early_status_error = general_error;
            sim.command_fault = .{ .index = 13, .status = status, .takes_effect = true };
            const buf: [2 * block_size]u8 align(4) = @splat(66);
            try card.write_blocks(0, buf[0 .. blocks * block_size]);
            if (blocks == 1)
                try sim.expect_commands(&.{ 24, 13, 13, 24, 13 })
            else
                try sim.expect_commands(&.{ 25, 12, 13, 13, 25, 12, 13 });
            try expect_equal(@as(u32, 0), sim.early_status_error);
        }

        var sim: Sim = .{};
        var card: Card = .{ .host = &sim };
        try card.init();
        sim.clear_log();
        sim.early_status_error = general_error;
        sim.command_fault = .{ .index = 13, .status = status, .takes_effect = true };
        try expect_error(if (status == .timeout) error.Timeout else error.IoError, card.sync());
        try sim.expect_commands(&.{ 13, 13 });
        try expect_equal(@as(u32, 0), sim.early_status_error);
        try expect(!sim.enabled);
    }
}

test "settling software deadline and removal require init" {
    var sim: Sim = .{ .busy_statuses = 10_000 };
    var card: Card = .{ .host = &sim };
    try card.init();
    var buf: [block_size]u8 align(4) = @splat(13);
    const start = sim.us;
    try expect_error(error.Timeout, card.write_blocks(0, &buf));
    try expect(sim.us - start >= 750_000 and sim.us - start < 760_000);
    try expect_equal(@as(usize, 1), sim.count_commands(24, false));
    try expect_equal(@as(usize, 0), sim.count_commands(12, false));
    try expect_error(error.NotInitialized, card.sync());

    sim.clear_log();
    try card.init();
    sim.data_fault = .{ .index = 17, .fault = .timeout, .remove = true };
    try expect_error(error.Timeout, card.read_blocks(0, &buf));
    try expect_equal(@as(usize, 4), sim.count_commands(13, false));
    sim.removed = false;
    try expect_error(error.NotInitialized, card.read_blocks(0, &buf));
    try card.init();
    try card.read_blocks(0, &buf);
    sim.removed = true;
    sim.card_detect = true;
    try expect_error(error.CardRemoved, card.sync());
    try expect(!sim.enabled);
}

test "write and sync check CMD12 and CMD13 error bits" {
    for ([_]bool{ false, true }) |at_stop| {
        var sim: Sim = .{};
        var card: Card = .{ .host = &sim };
        try card.init();
        if (at_stop) sim.stop_status_error = general_error else sim.early_status_error = general_error;
        const buf: [2 * block_size]u8 align(4) = @splat(66);
        try card.write_blocks(0, &buf);
        try expect_equal(@as(usize, 2), sim.count_commands(25, false));
        try expect_equal(@as(usize, 2), sim.count_commands(12, false));
        try expect_equal(@as(usize, 0), sim.illegal_count);
    }
    var sim: Sim = .{};
    var card: Card = .{ .host = &sim };
    try card.init();
    sim.early_status_error = general_error;
    sim.begin_programming();
    try expect_error(error.IoError, card.sync());
    try expect_equal(Sim.State.tran, sim.state);
    try expect_equal(@as(usize, 0), sim.not_ready_left);
    try expect_error(error.NotInitialized, card.sync());
}

test "block device validation and transfer splitting" {
    var sim: Sim = .{};
    var card: Card = .{ .host = &sim };
    const dev = card.block_device();
    var buf: [512 * block_size]u8 align(4) = @splat(76);
    try card.deinit();
    try expect_error(error.NotInitialized, dev.read_blocks(0, buf[0..0]));
    try expect_error(error.NotInitialized, dev.write_blocks(0, buf[0..0]));
    try expect_error(error.NotInitialized, dev.block_count());
    try expect_error(error.NotInitialized, dev.sync());
    try card.init();
    try expect_equal(@as(u64, 1024), try dev.block_count());
    sim.clear_log();
    try expect_error(error.InvalidBuffer, dev.read_blocks(0, buf[0..1]));
    try expect_error(error.InvalidBuffer, dev.write_blocks(0, buf[0..1]));
    try expect_error(error.InvalidBlock, dev.read_blocks(std.math.maxInt(u64), &buf));
    try expect_error(error.InvalidBlock, dev.write_blocks(513, &buf));
    try dev.read_blocks(1024, buf[0..0]);
    try dev.write_blocks(1024, buf[0..0]);
    try sim.expect_commands(&.{});

    try dev.write_blocks(0, &buf);
    try sim.expect_commands(&.{ 25, 12, 13, 13, 24, 13, 13, 13, 13 });
    try expect_equal(@as(u32, 511), sim.log()[4].arg);
    sim.clear_log();
    @memset(&buf, 0);
    try dev.read_blocks(0, &buf);
    try sim.expect_commands(&.{ 18, 12, 13, 17, 13 });
    try expect_equal(@as(u32, 511), sim.log()[3].arg);
    try expect_equal(@as(u8, 76), buf[0]);
    try expect_equal(@as(u8, 254), buf[510 * block_size]);
    try expect_equal(@as(u8, 255), buf[511 * block_size]);
    try expect_equal(@as(usize, 4), sim.last_data_samples);
    try expect_equal(@as(u64, 100_000), sim.data_budget);

    sim.clear_log();
    sim.data_fault = .{ .index = 17, .fault = .crc };
    try dev.read_blocks(0, &buf);
    try sim.expect_commands(&.{ 18, 12, 13, 17, 13, 12, 13, 17, 13 });
    try expect_equal(@as(u32, 511), sim.log()[3].arg);
    try expect_equal(@as(u32, 511), sim.log()[7].arg);

    try card.init();
    try expect_equal(@as(usize, 2), sim.enable_count);
    try card.deinit();
    try expect(!sim.enabled);
}

test "unaligned transfers bounce one block at a time" {
    var sim: Sim = .{};
    var card: Card = .{ .host = &sim };
    try card.init();
    sim.clear_log();
    var backing: [2 * block_size + 2]u8 align(4) = @splat(99);
    const buf = backing[1..][0 .. 2 * block_size];
    @memset(buf[0..block_size], 23);
    @memset(buf[block_size..], 45);
    try card.write_blocks(1, buf);
    try sim.expect_commands(&.{ 24, 13, 13, 13, 13, 24, 13, 13, 13, 13 });
    try expect_equal(@as(u32, 1), sim.log()[0].arg);
    try expect_equal(@as(u32, 2), sim.log()[5].arg);
    sim.clear_log();
    @memset(buf, 0);
    try card.read_blocks(1, buf);
    try sim.expect_commands(&.{ 17, 13, 17, 13 });
    const first: [block_size]u8 = @splat(23);
    const second: [block_size]u8 = @splat(45);
    try std.testing.expectEqualSlices(u8, &first, buf[0..block_size]);
    try std.testing.expectEqualSlices(u8, &second, buf[block_size..]);
    try expect_equal(@as(u8, 99), backing[0]);
    try expect_equal(@as(u8, 99), backing[backing.len - 1]);
}

test "buffers the host cannot reach by DMA bounce one block at a time" {
    var sim: Sim = .{};
    var card: Card = .{ .host = &sim };
    try card.init();
    var buf: [2 * block_size]u8 align(4) = undefined;
    @memset(buf[0..block_size], 23);
    @memset(buf[block_size..], 45);
    sim.no_dma = &buf;
    sim.clear_log();
    try card.write_blocks(1, &buf);
    try sim.expect_commands(&.{ 24, 13, 13, 13, 13, 24, 13, 13, 13, 13 });
    sim.clear_log();
    @memset(&buf, 0);
    try card.read_blocks(1, &buf);
    try sim.expect_commands(&.{ 17, 13, 17, 13 });
    const first: [block_size]u8 = @splat(23);
    const second: [block_size]u8 = @splat(45);
    try std.testing.expectEqualSlices(u8, &first, buf[0..block_size]);
    try std.testing.expectEqualSlices(u8, &second, buf[block_size..]);
}

const Hook = struct {
    card: *Card,
    calls: [3]usize = @splat(0),
    reentry_error: bool = false,
    select_busy_polls: usize = 0,
    delay_data_end: bool = false,
    change_route_in: ?usize = null,

    fn poll(ctx: *anyopaque) void {
        const self: *Hook = @ptrCast(@alignCast(ctx));
        const card = self.card;
        const sim = card.host;
        const phase: usize = switch (card.phase) {
            .identifying => 0,
            .transferring => 1,
            .settling => 2,
            else => unreachable,
        };
        self.calls[phase] += 1;
        if (sim.select_busy_left != 0 and sim.response == null) self.select_busy_polls += 1;
        self.check_reentry() catch {
            self.reentry_error = true;
        };
        if (self.delay_data_end and phase == 1 and sim.data_samples == 3) sim.us += 101_000;
        if (self.change_route_in == phase) sim.route_changed = true;
    }

    fn check_reentry(self: *Hook) !void {
        const card = self.card;
        const dev = card.block_device();
        var empty: [0]u8 = .{};
        try expect_error(error.Busy, card.init());
        try expect_error(error.Busy, card.deinit());
        try expect_error(error.Busy, dev.read_blocks(std.math.maxInt(u64), &empty));
        try expect_error(error.Busy, dev.write_blocks(std.math.maxInt(u64), &empty));
        try expect_error(error.Busy, dev.sync());
        try expect_error(error.Busy, dev.block_count());
    }

    fn attach(self: *Hook) void {
        self.card.poll = .{ .context = self, .function = poll };
    }
};

test "poll hook rejects every reentrant entry point and samples completion before timeout" {
    var sim: Sim = .{};
    var card: Card = .{ .host = &sim };
    var hook: Hook = .{ .card = &card, .delay_data_end = true };
    hook.attach();
    try card.init();
    var buf: [block_size]u8 align(4) = undefined;
    try card.read_blocks(0, &buf);
    try expect(!hook.reentry_error);
    try expect(hook.calls[0] > 0);
    try expect_equal(@as(usize, 6), hook.calls[1]); // Two response and four data samples.
    try expect_equal(@as(usize, 2), hook.calls[2]); // CMD13.
    try expect_equal(@as(usize, 1), sim.count_commands(17, false));
}

test "host route invalidation is terminal in every active phase" {
    for (0..3) |phase| {
        var sim: Sim = .{};
        var card: Card = .{ .host = &sim };
        var hook: Hook = .{ .card = &card };
        hook.attach();
        if (phase == 0) {
            hook.change_route_in = phase;
            try expect_error(error.PinRouteChanged, card.init());
        } else {
            try card.init();
            hook.change_route_in = phase;
            var buf: [block_size]u8 align(4) = undefined;
            try expect_error(error.PinRouteChanged, card.read_blocks(0, &buf));
            try expect_equal(@as(usize, 1), sim.count_commands(17, false));
        }
        try expect_error(error.NotInitialized, card.block_count());
        try expect(!sim.enabled);
        hook.change_route_in = null;
        try card.init();
        try expect_equal(@as(u64, 1024), try card.block_count());
    }
    var sim: Sim = .{};
    var card: Card = .{ .host = &sim };
    try card.init();
    sim.route_changed = true;
    try expect_error(error.PinRouteChanged, card.sync());
    try expect_error(error.NotInitialized, card.block_count());
}

test "simulated illegal commands time out and report the previous command error" {
    var sim: Sim = .{};
    var card: Card = .{ .host = &sim };
    try card.init();
    try sim.start_command(.{ .index = 12, .argument = 0, .response = .r1b });
    try expect_equal(sd.CommandStatus.pending, try sim.command_status());
    try expect_equal(sd.CommandStatus.timeout, try sim.command_status());
    sim.stop_command();
    try sim.start_command(.{ .index = 13, .argument = rca, .response = .r1 });
    try expect_equal(sd.CommandStatus.pending, try sim.command_status());
    try expect((try sim.command_status()).response & illegal_command != 0);
    sim.stop_command();
}

test "CMD7 waits for DAT0 before identification continues" {
    for ([_]bool{ false, true }) |high_capacity| {
        var sim: Sim = .{
            .high_capacity = high_capacity,
            .csd_version = if (high_capacity) 1 else 0,
            .select_busy_samples = 3,
        };
        var card: Card = .{ .host = &sim };
        var hook: Hook = .{ .card = &card };
        hook.attach();
        try card.init();
        try expect_equal(@as(usize, 5), sim.dat0_samples); // One reset check, four selection samples.
        try expect_equal(@as(usize, 3), hook.select_busy_polls);
        try expect_equal(@as(usize, 0), sim.illegal_count);
        try expect(!hook.reentry_error);

        sim.clear_log();
        sim.select_busy_samples = std.math.maxInt(usize);
        const start = sim.us;
        try expect_error(error.Timeout, card.init());
        try sim.expect_commands(&.{ 0, 8, 55, 41, 2, 3, 9, 7 });
        try expect(sim.us - start >= 750_000 and sim.us - start < 775_000);
        try expect(!sim.enabled);
    }
}

test "CMD12 checks DAT0 before status queries" {
    var sim: Sim = .{ .busy_statuses = 5 };
    var card: Card = .{ .host = &sim };
    try card.init();
    sim.clear_log();
    sim.dat0_samples = 0;
    const buf: [2 * block_size]u8 align(4) = @splat(66);
    try card.write_blocks(0, &buf);
    try expect_equal(@as(usize, 6), sim.dat0_samples);
    try sim.expect_commands(&.{ 25, 12, 13, 13 });

    sim.clear_log();
    sim.busy_statuses = std.math.maxInt(usize);
    try expect_error(error.Timeout, card.write_blocks(0, &buf));
    try sim.expect_commands(&.{ 25, 12 });
    try expect(!sim.enabled);
}

test "host rejects a CRC-valid response with the wrong command index" {
    for ([_]u6{ 8, 55, 3, 7 }) |index| {
        var sim: Sim = .{ .wrong_index_for = index };
        var card: Card = .{ .host = &sim };
        try expect_error(error.IoError, card.init());
        try expect_equal(index, sim.log()[sim.log().len - 1].index);
    }
    var sim: Sim = .{};
    var card: Card = .{ .host = &sim };
    try card.init();
    var buf: [2 * block_size]u8 align(4) = undefined;

    sim.clear_log();
    sim.wrong_index_for = 18;
    try card.read_blocks(0, &buf);
    try sim.expect_commands(&.{ 18, 13, 12, 13, 18, 12, 13 });

    sim.clear_log();
    sim.wrong_index_for = 12;
    try card.read_blocks(0, &buf);
    try sim.expect_commands(&.{ 18, 12, 13, 18, 12, 13 });

    sim.clear_log();
    sim.wrong_index_for = 13;
    try expect_error(error.IoError, card.sync());
    try sim.expect_commands(&.{ 13, 13 });
}

test "register reads occupy data state until completion" {
    var sim: Sim = .{ .high_capacity = false, .csd_version = 0 };
    var card: Card = .{ .host = &sim };
    try card.init();
    for ([_]sd.Command{
        .{ .index = 51, .argument = 0, .response = .r1 },
        .{ .index = 6, .argument = 0x00ff_fff1, .response = .r1 },
        .{ .index = 6, .argument = 0x80ff_fff1, .response = .r1 },
    }) |cmd| {
        if (cmd.index == 51) {
            try sim.start_command(.{ .index = 55, .argument = rca, .response = .r1 });
            try expect_equal(sd.CommandStatus.pending, try sim.command_status());
            try expect((try sim.command_status()).response & (1 << 5) != 0);
            sim.stop_command();
        }
        const len: u16 = if (cmd.index == 51) 8 else 64;
        var buf: [64]u8 align(4) = undefined;
        try sim.start_data(.{ .read = buf[0..len] }, len, 100_000);
        try sim.start_command(cmd);
        try expect_equal(sd.CommandStatus.pending, try sim.command_status());
        try expect_equal(@as(u128, 4), (try sim.command_status()).response >> 9);
        sim.stop_command();
        try expect_equal(Sim.State.data, sim.state);

        const set_len: sd.Command = .{ .index = 16, .argument = block_size, .response = .r1 };
        try sim.start_command(set_len);
        try expect_equal(sd.CommandStatus.pending, try sim.command_status());
        try expect_equal(sd.CommandStatus.timeout, try sim.command_status());
        sim.stop_command();
        for (0..4) |_| _ = try sim.data_status();
        sim.stop_data(null);
        try expect_equal(Sim.State.tran, sim.state);

        try sim.start_command(set_len);
        try expect_equal(sd.CommandStatus.pending, try sim.command_status());
        try expect((try sim.command_status()).response & illegal_command != 0);
        sim.stop_command();
    }
}

test "ACMD41 voltage mismatch enters inactive and rejects later commands" {
    var sim: Sim = .{ .ocr_voltage = 1 << 7, .busy_ocr = 3 };
    var card: Card = .{ .host = &sim };
    try expect_error(error.UnsupportedCard, card.init());
    try expect_equal(Sim.State.ina, sim.state);
    try sim.expect_commands(&.{ 0, 8, 55, 41 });

    try sim.enable(400_000);
    defer sim.disable();
    try sim.idle_clocks(1000, 74, null);
    try sim.start_command(.{ .index = 0, .argument = 0, .response = .none });
    try expect_equal(sd.CommandStatus.pending, try sim.command_status());
    try expect_equal(@as(u128, 0), (try sim.command_status()).response);
    sim.stop_command();
    try expect_equal(Sim.State.ina, sim.state);
    try sim.start_command(.{ .index = 2, .argument = 0, .response = .r2 });
    try expect_equal(sd.CommandStatus.pending, try sim.command_status());
    try expect_equal(sd.CommandStatus.timeout, try sim.command_status());
    sim.stop_command();
    try expect_equal(@as(usize, 1), sim.illegal_count);
}

test "host clocks trail deinit, reinit and failure cleanup" {
    var sim: Sim = .{};
    var card: Card = .{ .host = &sim };
    try card.init();
    try card.init();
    try expect_equal(@as(usize, 8), sim.trailing_clocks);
    try card.deinit();
    try expect_equal(@as(usize, 16), sim.trailing_clocks);
    sim.echo = 0x2aa;
    try expect_error(error.UnsupportedCard, card.init());
    try expect_equal(@as(usize, 24), sim.trailing_clocks);
    try card.deinit();
    try expect_equal(@as(usize, 24), sim.trailing_clocks);
    sim.echo = 0x1aa;
    try card.init();
    sim.route_changed = true;
    try expect_error(error.PinRouteChanged, card.sync());
    try expect_equal(@as(usize, 32), sim.trailing_clocks);
}

test "init gives programming a bounded wait before CMD0 after teardown" {
    for ([_]usize{ 400, 10_000 }) |busy_statuses| {
        var sim: Sim = .{ .busy_statuses = busy_statuses };
        var card: Card = .{ .host = &sim };
        try card.init();
        const buf: [block_size]u8 align(4) = @splat(13);
        try expect_error(error.Timeout, card.write_blocks(0, &buf));
        try expect_equal(Sim.State.prg, sim.state);
        const busy_left = sim.busy_left;
        try expect(busy_left != 0);
        try card.deinit();

        // The next handle has no knowledge of the previous write.
        var reopened: Card = .{ .host = &sim };
        sim.clear_log();
        sim.dat0_samples = 0;
        try reopened.init();
        try expect_equal(@as(u6, 0), sim.log()[0].index);
        if (busy_statuses == 400) {
            try expect_equal(@as(usize, 0), sim.busy_at_reset);
            // One high sample before CMD0 and one after CMD7.
            try expect_equal(busy_left + 2, sim.dat0_samples);
        } else {
            // The timeout bounds the wait even when the line never rises.
            try expect_equal(busy_left - 750, sim.busy_at_reset);
            try expect_equal(@as(usize, 751), sim.dat0_samples);
        }
    }
}

test "reinitialization after a lost CMD55 recognizes regular CMD0" {
    var sim: Sim = .{ .command_fault = .{ .index = 55, .status = .timeout, .takes_effect = true } };
    var card: Card = .{ .host = &sim };
    try expect_error(error.UnsupportedCard, card.init());
    try sim.expect_commands(&.{ 0, 8, 55 });
    try expect(sim.app);

    sim.clear_log();
    try card.init();
    try expect_equal(@as(u6, 0), sim.log()[0].index);
    try expect(sim.log()[0].app);
    try expect_equal(@as(usize, 0), sim.illegal_count);
    try expect_equal(@as(u64, 1024), try card.block_count());
}

test "64-byte DMA alignment selects direct transfers and bounce transfers" {
    const WideHost = SimHost(64);
    var sim: WideHost = .{};
    var card: SD_Card(WideHost) = .{ .host = &sim };
    try card.init();
    var backing: [2 * block_size + 4]u8 align(64) = @splat(23);
    try card.write_blocks(0, backing[0 .. 2 * block_size]);
    try expect_equal(@as(usize, 1), sim.count_commands(25, false));

    const shifted = backing[4..];
    @memset(shifted, 45);
    try card.write_blocks(0, shifted);
    try expect_equal(@as(usize, 2), sim.count_commands(24, false));
    @memset(shifted, 0);
    try card.read_blocks(0, shifted);
    try expect_equal(@as(usize, 2), sim.count_commands(17, false));
    const expected: [2 * block_size]u8 = @splat(45);
    try std.testing.expectEqualSlices(u8, &expected, shifted);

    try card.read_blocks(0, backing[0 .. 2 * block_size]);
    try expect_equal(@as(usize, 1), sim.count_commands(18, false));
}

test "init rejects a bounce block the host cannot reach" {
    inline for (.{ 4, 64 }) |alignment| {
        var sim: SimHost(alignment) = .{};
        var card: SD_Card(SimHost(alignment)) = .{ .host = &sim };
        sim.no_dma = &card.bounce;
        try expect_error(error.UnsupportedBuffer, card.init());
        try expect(!sim.enabled);
        try expect_equal(@as(usize, 0), sim.command_count);
        sim.no_dma = null;
        try card.init();
    }
}

test "stop_data runs the hook each wait turn and holds the card busy" {
    const StopHook = struct {
        card: *Card,
        calls: usize = 0,
        busy: usize = 0,

        fn poll(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (!self.card.host.waiting_to_stop) return;
            self.calls += 1;
            const result = self.card.sync();
            if (result == error.Busy) self.busy += 1;
        }
    };

    var sim: Sim = .{};
    var card: Card = .{ .host = &sim };
    try card.init();
    var hook: StopHook = .{ .card = &card };
    card.poll = .{ .context = &hook, .function = StopHook.poll };
    sim.stop_wait_turns = 3;
    sim.command_fault = .{ .index = 24, .status = .{ .response = general_error } };
    const buf: [block_size]u8 align(4) = @splat(23);
    try card.write_blocks(0, &buf);
    try expect_equal(@as(usize, 3), hook.calls);
    try expect_equal(hook.calls, hook.busy);
}
