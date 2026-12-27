const std = @import("std");
const size = 2048;
// A panic writer can enter while the foreground starts or cuts TX.
const tx_transition = std.math.maxInt(u64);

/// Foreground only. The handle, including the descriptor and both buffers,
/// must stay in place from init through deinit.
pub fn Port(comptime Io: type) type {
    return struct {
        const Self = @This();
        io: Io = .{},
        ring: [size]u8 = undefined,
        descriptor: [4]u32 = undefined,
        staging: [size]u8 = undefined,
        actual_baud: u32 = 0,
        baud: u32 = 0,
        position: usize = 0,
        unread: usize = 0,
        sampled_at: u64 = 0,
        lost: bool = false,
        remaining: []const u8 = &.{},
        tx_until: u64 = 0,

        pub fn init(self: *Self, baud: u32) error{ Busy, InvalidBaud, Timeout }!void {
            if (self.baud != 0) return error.Busy;
            if (baud > 921_600) return error.InvalidBaud;
            self.io.check_ram(std.mem.asBytes(self));
            const selected = try self.io.select(baud);
            const owner = self.io.owner();
            if (owner.*) return error.Busy;
            owner.* = true;
            errdefer self.shutdown();
            self.clear_transfer();
            self.lost = false;
            try self.io.prepare();
            self.reset_ring(false);
            // Enable can time out after TX has already started.
            self.actual_baud = selected.actual;
            try self.io.enable(selected.divider);
            self.baud = baud;
        }

        fn clear_transfer(self: *Self) void {
            self.remaining = &.{};
            self.tx_until = 0;
        }

        fn pause_tx(self: *Self) void {
            self.io.pause_tx((20_000_000 + self.actual_baud - 1) / self.actual_baud);
        }

        fn shutdown(self: *Self) void {
            // Close foreground entry points before disabling the transmitter.
            self.baud = 0;
            self.io.disable();
            _ = self.io.stop(true, true);
            self.io.close();
            self.clear_transfer();
            if (self.actual_baud != 0) self.pause_tx();
            self.actual_baud = 0;
            self.io.owner().* = false;
        }

        // RX DMA is detached. Reset already emptied the FIFO at init.
        fn reset_ring(self: *Self, drain: bool) void {
            self.io.clear_errors();
            self.io.clear_done();
            var ready = self.io.status();
            if (drain) {
                for (0..64) |_| {
                    if (!ready) break;
                    _ = self.io.pop();
                    ready = self.io.status();
                }
                self.io.clear_underflow();
            }
            self.position = 0;
            self.unread = 0;
            self.sampled_at = self.io.now();
            self.io.arm(&self.ring, &self.descriptor);
        }

        fn cut_tx(self: *Self) void {
            self.tx_until = tx_transition;
            self.io.wait_command(.initial);
            inline for (.{ .off, .clear, .on }) |cmd| {
                self.io.command(cmd);
                self.io.wait_command(cmd);
            }
            self.pause_tx();
            self.tx_until = 0;
        }

        fn restart(self: *Self, stop_tx: bool) void {
            if (stop_tx) {
                _ = self.io.stop(false, true);
                self.cut_tx();
            }
            // Even an empty FIFO can have a final LDMA store in flight.
            if (self.io.stop(true, false) and !stop_tx) {
                _ = self.io.stop(false, true);
                self.cut_tx();
            }
            self.reset_ring(true);
            self.lost = true;
        }

        pub fn poll(self: *Self) void {
            if (self.baud == 0) return;
            // Bracket DST so a callback cannot make the interval look shorter.
            const before = self.io.now();
            const raw = self.io.destination(&self.ring);
            const flags = self.io.flags();
            const errors = self.io.errors();
            const after = self.io.now();
            if (flags.fault or errors.overrun or errors.bad) return self.restart(flags.fault);
            const at = raw % size;
            // Even with TIMER1 14% slow and the host 2% fast, 1536
            // nominal frames cover at most 1822 arrivals plus a partial
            // frame, 16 in the FIFO, one DMA store and timer rounding.
            const long = after - self.sampled_at > 1536 * @as(u64, 10_000_000) / self.baud;
            const new = if (long) raw -| self.position else (at + size - self.position) % size;
            if ((long and (flags.rx or raw < self.position)) or self.unread + new > size - 64) {
                return self.restart(false);
            }
            if (at < self.position) {
                self.io.clear_done();
                // A callback before the clear could have let DONE latch again.
                // A wrap used at least one new byte before position zero,
                // so at least 65 remain. Half that distance at nominal
                // baud leaves room for the same backlog and clock errors.
                const elapsed = self.io.now() - before;
                const half_wrap = @as(u64, size - at) * 5_000_000 / self.baud;
                if (elapsed > half_wrap) return self.restart(false);
            }
            self.unread += new;
            self.position = at;
            self.sampled_at = before;
        }

        fn sample(self: *Self) error{Lost}!void {
            self.poll();
            if (self.lost) {
                self.lost = false;
                return error.Lost;
            }
        }

        /// On Lost the buffer contents are unspecified. Only a successful
        /// second sample releases the copied bytes from the ring.
        pub fn receive(self: *Self, buffer: []u8) error{Lost}!usize {
            if (self.baud == 0) return 0;
            try self.sample();
            const n = @min(self.unread, buffer.len);
            if (n == 0) return 0;
            const start = (self.position + size - self.unread) % size;
            const first = @min(n, size - start);
            self.io.barrier();
            self.io.copy(buffer[0..first], self.ring[start..][0..first]);
            self.io.copy(buffer[first..n], self.ring[0 .. n - first]);
            // Order the last SRAM read before DST. Keep all n bytes unread
            // so a callback anywhere in the copy can still invalidate it.
            self.io.barrier();
            try self.sample();
            self.unread -= n;
            return n;
        }

        /// Borrow the entire SRAM slice until sent returns true or abort returns.
        pub fn send(self: *Self, bytes: []const u8) void {
            if (self.baud == 0 or self.tx_until != 0 or self.remaining.len != 0) @panic("DMA UART send requires open idle TX");
            if (bytes.len == 0) return;
            self.io.check_ram(std.mem.asBytes(self));
            self.io.check_ram(bytes);
            self.remaining = bytes;
            self.next();
        }

        fn next(self: *Self) void {
            const n = @min(size, self.remaining.len);
            self.tx_until = tx_transition;
            const part = self.remaining[0..n];
            self.remaining = self.remaining[n..];
            self.io.transmit(part);
            // At +6% TIMER1 and -2% baud this still allows over 1.8
            // wire times plus 9 ms. DONE takes precedence over timeout.
            self.tx_until = self.io.now() + (20_000_000 * @as(u64, n) + self.baud - 1) / self.baud + 10_000;
        }

        pub fn sent(self: *Self) bool {
            if (self.baud == 0) return true;
            if (self.tx_until == tx_transition) return false;
            const now = self.io.now();
            const flags = self.io.flags();
            if (flags.fault) {
                self.restart(true);
            } else if (self.tx_until != 0) {
                if (!flags.tx and now < self.tx_until) return false;
                if (self.io.stop(false, true)) {
                    self.cut_tx();
                    self.restart(false);
                } else if (!flags.tx) {
                    self.cut_tx();
                }
                self.tx_until = 0;
            }
            if (self.remaining.len == 0) return true;
            self.next();
            return false;
        }

        pub fn write(self: *Self, bytes: []const u8) usize {
            if (self.baud == 0 or !self.sent()) return 0;
            const n = @min(bytes.len, self.staging.len);
            @memcpy(self.staging[0..n], bytes[0..n]);
            self.send(self.staging[0..n]);
            return n;
        }

        pub fn flush(self: *Self, deadline: anytype) bool {
            if (self.baud == 0) return true;
            for (0..@max(deadline.budget, 1)) |_| {
                if (self.sent() and self.io.complete()) return true;
                if (deadline.expired()) break;
            }
            return false;
        }

        pub fn abort(self: *Self) void {
            if (self.baud == 0) return;
            self.restart(self.tx_until != 0);
            self.clear_transfer();
            self.lost = false;
        }

        pub fn deinit(self: *Self) void {
            if (self.baud != 0) self.shutdown();
        }
    };
}
