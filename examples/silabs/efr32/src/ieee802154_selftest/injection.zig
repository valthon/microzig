//! The driver's calls into RAIL with a hand in between. It does the injection of
//! the trial at hand, notes what RAIL raises, and measures how long the driver
//! masks interrupts and how long its callbacks run. Without an injection every
//! call goes on unchanged.
const cases = @import("cases.zig");
const judge = @import("judge.zig");
const protocol = @import("protocol.zig");
const Injection = cases.Injection;

/// `real` is RAIL, or a simulation of it. `cpu` has `cycles()` and `cycles_per_us`.
/// Each type has one state, as RAIL has.
pub fn Wrapper(comptime rail_calls: type, comptime real: rail_calls.Calls, comptime cpu: type) type {
    return struct {
        const Events = rail_calls.Events;
        const Status = rail_calls.Status;

        /// For the driver.
        pub const calls: rail_calls.Calls = table: {
            var table = real;
            table.mask = mask;
            table.unmask = unmask;
            table.aes = .{ .random = real.aes.?.random, .seed = real.aes.?.seed, .block = aes_block };
            table.start_library = start_library;
            table.set_timer = set_timer;
            table.idle = idle;
            table.cancel_auto_ack = cancel_auto_ack;
            table.write_enhanced_ack = write_enhanced_ack;
            table.start_csma_tx = start_csma_tx;
            table.start_scheduled_tx = start_scheduled_tx;
            table.stop_tx = stop_tx;
            table.calibrate = calibrate;
            break :table table;
        };

        /// Uptime in microseconds.
        pub const Raw = struct { at: u64, what: judge.Local.What };

        pub const Result = struct {
            /// The injection has done its work, first at that time.
            injected_at: ?u64 = null,
            /// A delay was over.
            released_at: ?u64 = null,
            /// Before and after the call that closed reception.
            closing_at: ?u64 = null,
            closed_at: ?u64 = null,
            raw: [@typeInfo(@FieldType(judge.Local, "raw")).array.len]Raw = undefined,
            raw_count: u8 = 0,
            raw_overflow: bool = false,
            longest_mask_us: cases.Times = .initFill(0),
            longest_callback_us: u32 = 0,
        };

        /// Shared by the foreground and RAIL's interrupts. The foreground changes it
        /// with these masked.
        const State = struct {
            injection: Injection = .{},
            /// Uptime from which the injection acts.
            from: u64 = 0,
            /// An injection that acts once has done so.
            spent: bool = false,
            /// The first closing of reception after this uptime counts.
            close_from: ?u64 = null,
            notes: bool = false,
            measures: bool = false,
            result: Result = .{},
        };

        var state: State = .{};

        /// Uptime in microseconds. `from` is where the injection begins.
        pub fn arm(injection: Injection, from: u64, close_from: ?u64) void {
            real.mask();
            defer real.unmask();
            state = .{
                .injection = injection,
                .from = from,
                .close_from = close_from,
                .notes = true,
                // The other injections delay the driver themselves.
                .measures = switch (injection.kind) {
                    .none, .hold_mask, .hold_start => true,
                    else => false,
                },
            };
        }

        /// Leaves the driver alone, and keeps what has been noted.
        pub fn disarm() void {
            real.mask();
            defer real.unmask();
            state.injection = .{};
            state.close_from = null;
            state.notes = false;
            state.measures = false;
        }

        /// A stop masks for longer than any other call, and has a limit of its own.
        pub fn measure(on: bool) bool {
            real.mask();
            defer real.unmask();
            defer state.measures = on;
            return state.measures;
        }

        /// What the masked sections from now on belong to. Returns what it was before.
        /// Only the foreground knows of it, as only the foreground masks.
        pub fn enter(next: cases.Section) cases.Section {
            defer section = next;
            return section;
        }

        pub fn has_acted() bool {
            real.mask();
            defer real.unmask();
            return state.result.injected_at != null;
        }

        /// Valid until the next `arm`.
        pub fn result() *const Result {
            return &state.result;
        }

        /// Only while the radio is idle.
        pub fn entropy(bytes: []u8) bool {
            real.mask();
            defer real.unmask();
            return real.entropy(bytes);
        }

        /// Whether an injection that lasts acts now.
        fn acts(kind: Injection.Kind) bool {
            if (state.injection.kind != kind) return false;
            const now = real.time_us();
            if (now < state.from) return false;
            if (state.result.injected_at == null) state.result.injected_at = now;
            return true;
        }

        /// The same for one that acts once.
        fn acts_once(kind: Injection.Kind) bool {
            if (state.spent or !acts(kind)) return false;
            state.spent = true;
            return true;
        }

        fn delay() void {
            const began = real.time_us();
            // The bound holds if the clock stands still. One read takes far less than 1 us.
            for (0..1_000_000) |_| {
                const now = real.time_us();
                if (now -% began < state.injection.value) continue;
                state.result.released_at = now;
                return;
            }
        }

        var driver_events: *const fn (Events) void = undefined;
        var driver_timer: *const fn () void = undefined;

        /// The driver seals its frames in the clear event and in the timer's callback,
        /// and an ACK in the other events.
        var sealing: enum { frame, ack } = .frame;
        /// Blocks since the start of the callback.
        var blocks: u32 = 0;

        /// Only the foreground masks.
        var mask_depth: u32 = 0;
        var masked_at: u32 = 0;
        var section: cases.Section = .beside;

        fn mask() void {
            real.mask();
            if (mask_depth == 0) masked_at = cpu.cycles();
            mask_depth += 1;
        }

        fn unmask() void {
            mask_depth -= 1;
            if (mask_depth == 0) {
                if (acts_once(switch (section) {
                    .beside => .hold_mask,
                    .start => .hold_start,
                })) delay();
                const longest = state.result.longest_mask_us.getPtr(section);
                if (state.measures) longest.* = @max(longest.*, us_since(masked_at));
            }
            real.unmask();
        }

        fn us_since(began: u32) u32 {
            return (cpu.cycles() -% began) / cpu.cycles_per_us;
        }

        fn start_library(handlers: rail_calls.Handlers) Status {
            driver_events = handlers.events;
            return real.start_library(.{ .events = on_events, .assertion = handlers.assertion });
        }

        /// What ends a frame, an ACK or a wait.
        const completions: Events = .{
            .rx_ack_timeout = true,
            .rx_packet_received = true,
            .rx_frame_error = true,
            .rx_address_filtered = true,
            .rx_packet_aborted = true,
            .tx_packet_sent = true,
            .txack_packet_sent = true,
            .tx_aborted = true,
            .txack_aborted = true,
            .tx_blocked = true,
            .txack_blocked = true,
            .tx_underflow = true,
            .txack_underflow = true,
            .tx_channel_busy = true,
            .tx_scheduled_tx_missed = true,
        };

        fn on_events(raised: Events) void {
            if (state.notes) note(raised);
            follow_transmit(raised);
            var events = raised;
            if (acts(.lose_events)) return;
            if (events.has_any(completions) and acts(.lose_completions)) {
                events = events.without(completions);
                if (events.bits() == 0) return;
            }
            if (acts(.calibrate)) events.cal_needed = true;
            sealing = if (events.tx_channel_clear) .frame else .ack;
            blocks = 0;
            const began = cpu.cycles();
            driver_events(events);
            note_callback(began);
            sealing = .frame;
        }

        fn note(events: Events) void {
            inline for (.{
                .{ "rx_packet_received", .packet },
                .{ "rx_address_filtered", .filtered },
                .{ "rx_frame_error", .bad_fcs },
                .{ "rx_packet_aborted", .aborted },
                .{ "rx_fifo_overflow", .overflow },
                .{ "rx_ack_timeout", .ack_timeout },
                .{ "txack_packet_sent", .ack_sent },
                .{ "tx_started", .tx_started },
                .{ "tx_packet_sent", .tx_sent },
                .{ "tx_aborted", .tx_aborted },
                .{ "tx_underflow", .tx_underflow },
            }) |pair| if (@field(events, pair[0])) keep(pair[1]);
        }

        fn keep(what: judge.Local.What) void {
            const noted = &state.result;
            if (noted.raw_count == noted.raw.len) {
                noted.raw_overflow = true;
                return;
            }
            noted.raw[noted.raw_count] = .{ .at = real.time_us(), .what = what };
            noted.raw_count += 1;
        }

        /// The transmit that has the radio, from the call that starts it to its last
        /// event or a stop. RAIL must not calibrate meanwhile.
        const Transmit = struct { options: rail_calls.TxOptions, sent: bool = false };
        var transmit: ?Transmit = null;

        const ends_transmit: Events = .{
            .rx_ack_timeout = true,
            .tx_aborted = true,
            .tx_blocked = true,
            .tx_underflow = true,
            .tx_channel_busy = true,
            .tx_scheduled_tx_missed = true,
        };

        fn follow_transmit(events: Events) void {
            const current = if (transmit) |*current| current else return;
            if (events.tx_packet_sent) current.sent = true;
            const over = events.has_any(ends_transmit) or
                (current.options.cca_only and events.tx_channel_clear) or
                (current.sent and (!current.options.wait_for_ack or events.rx_packet_received));
            if (over) transmit = null;
        }

        fn begin_transmit(options: rail_calls.TxOptions, status: Status) Status {
            if (status == .ok) transmit = .{ .options = options };
            return status;
        }

        fn start_csma_tx(channel: u8, options: rail_calls.TxOptions, csma: rail_calls.Csma) Status {
            if (acts(.lose_csma)) return .ok;
            return begin_transmit(options, real.start_csma_tx(channel, options, csma));
        }

        fn stop_tx() Status {
            transmit = null;
            return real.stop_tx();
        }

        fn calibrate() Status {
            if (state.notes) keep(if (transmit == null) .calibrated else .calibrated_in_transmit);
            return real.calibrate();
        }

        fn on_timer() void {
            blocks = 0;
            const began = cpu.cycles();
            driver_timer();
            note_callback(began);
        }

        fn note_callback(began: u32) void {
            if (state.measures) state.result.longest_callback_us = @max(state.result.longest_callback_us, us_since(began));
        }

        fn set_timer(time: u32, mode: rail_calls.TimeMode, expired: *const fn () void) Status {
            if (acts(.lose_timer)) return .ok;
            driver_timer = expired;
            return real.set_timer(time, mode, on_timer);
        }

        fn aes_block(key: *const [16]u8, output: *[16]u8, input: *const [16]u8) error{Timeout}!void {
            const index = blocks;
            blocks += 1;
            switch (sealing) {
                .frame => {
                    if (index == 0 and acts_once(.delay_rewrite)) delay();
                    if (index == state.injection.value and acts_once(.fail_launch_block)) return error.Timeout;
                },
                .ack => if (index == state.injection.value and acts_once(.fail_ack_block)) return error.Timeout,
            }
            return real.aes.?.block(key, output, input);
        }

        fn write_enhanced_ack(bytes: []const u8) Status {
            if (acts_once(.delay_ack_write)) delay();
            return real.write_enhanced_ack(bytes);
        }

        fn cancel_auto_ack() Status {
            if (acts_once(.delay_cancel)) delay();
            return real.cancel_auto_ack();
        }

        fn idle(mode: rail_calls.IdleMode, wait: bool) Status {
            defer transmit = null;
            if (mode != .idle) {
                if (acts_once(.delay_abort)) delay();
                return real.idle(mode, wait);
            }
            const from = state.close_from orelse return real.idle(mode, wait);
            const closing = real.time_us();
            if (closing < from) return real.idle(mode, wait);
            // RAIL ends the frame in progress with a change of the channel, whatever
            // the driver knows of that frame.
            if (acts_once(.skip_close)) _ = real.start_rx(protocol.other_channel);
            const status = real.idle(mode, wait);
            if (state.result.closing_at == null) {
                state.result.closing_at = closing;
                state.result.closed_at = real.time_us();
            }
            return status;
        }

        fn start_scheduled_tx(channel: u8, options: rail_calls.TxOptions, start: u32, during_rx: rail_calls.DuringRx) Status {
            const late = if (acts_once(.late_schedule)) state.injection.value else 0;
            return begin_transmit(options, real.start_scheduled_tx(channel, options, start +% late, during_rx));
        }
    };
}
