//! No-wire RMT qualification on the Waveshare ESP32-S31-Zero. TX0 drives the
//! board LED pad GPIO60 (WS2812B-1010 behind Q1; schematic page 1) and RX0
//! samples the same pad through the GPIO matrix (input and output 246). Each
//! received frame is decoded back to the bytes sent; the LED shows red, green,
//! blue, then off for a human observer. Every pad register is restored.
const std = @import("std");
const microzig = @import("microzig");
const hal = microzig.hal;
const rmt = hal.rmt;
const irq = microzig.cpu.interrupt;
const systimer = hal.systimer;

pub fn Checks(comptime line: microzig.cpu.Interrupt) type {
    return struct {
        var group: rmt.Group = .{};
        var tx: rmt.Tx = .{};
        var rx: rmt.Rx = .{};
        var received: [rmt.block_words]rmt.Item = undefined;

        pub const handler = rmt.Group.interrupt_handler;

        const pad = microzig.board.rgb_data;
        const pad_bit: u32 = 1 << (60 - 32);
        const timing: rmt.Ws2812Timing = .{};
        /// RX samples the TX waveform on the same pad: allow 100 ns.
        const tolerance = 4;
        const hold_us = 500_000;
        /// GRB bytes at about an eighth of full brightness.
        const colors = [_]struct { name: []const u8, grb: [3]u8 }{
            .{ .name = "red", .grb = .{ 0x00, 0x20, 0x00 } },
            .{ .name = "green", .grb = .{ 0x20, 0x00, 0x00 } },
            .{ .name = "blue", .grb = .{ 0x00, 0x00, 0x20 } },
        };

        pub const Result = struct {
            outcome: []const u8 = "none",
            items: ?u16 = null,
            raw: u32 = 0,
            channel_status: u32 = 0,
            latched: bool = false,
            gap_us: ?u64 = null,
            tx_active: bool = false,
            idle_ns: u32 = 50_000,
            passed: bool = false,
            stage: []const u8 = "off",
            /// LED frames whose received pulses decoded to the bytes sent.
            frames: u32 = 0,
            /// RX codes counted for the last verified frame.
            rx_items: u16 = 0,
            /// RX codes counted when the RAM-full error ended reception.
            error_items: u16 = 0,
            interrupts: u32 = 0,
            /// Proven by RX decoding before cancel and the TX terminal outcome.
            stop_window: []const u8 = "not_attempted",
        };

        const Pad = struct { mux: u32, out_sel: u32, enabled: bool, in_sel: u32, pad_driver: u1 };

        fn save_pad() Pad {
            const p = microzig.chip.peripherals;
            return .{
                .mux = p.IO_MUX.GPIO60.raw,
                .out_sel = p.GPIO.FUNC60_OUT_SEL_CFG.raw,
                .enabled = p.GPIO.ENABLE1.raw & pad_bit != 0,
                .in_sel = p.GPIO.FUNC246_IN_SEL_CFG.raw,
                .pad_driver = p.GPIO.PIN60.read().PAD_DRIVER,
            };
        }

        fn restore_pad(saved: Pad) void {
            const p = microzig.chip.peripherals;
            p.GPIO.FUNC246_IN_SEL_CFG.raw = saved.in_sel;
            p.GPIO.FUNC60_OUT_SEL_CFG.raw = saved.out_sel;
            pad.set_open_drain(saved.pad_driver != 0);
            if (saved.enabled) p.GPIO.ENABLE1_W1TS.raw = pad_bit else p.GPIO.ENABLE1_W1TC.raw = pad_bit;
            p.IO_MUX.GPIO60.raw = saved.mux;
        }

        fn now_us() ?u64 {
            const ticks = systimer.unit(0).try_read() catch return null;
            return ticks / systimer.ticks_per_us();
        }

        // Independent of SYSTIMER: successful snapshots may still be frozen.
        const wait_poll_limit = 10_000_000;

        fn wait_us(us: u64) bool {
            const start = now_us() orelse return false;
            for (0..wait_poll_limit) |_| {
                const now = now_us() orelse return false;
                if (now -% start >= us) return true;
            }
            return false;
        }

        fn wait_interrupt(before: u32, timeout_us: u64) bool {
            const start = now_us() orelse return false;
            for (0..wait_poll_limit) |_| {
                if ((group.interrupts_seen() catch return false) > before) return true;
                const now = now_us() orelse return false;
                if (now -% start >= timeout_us) return false;
            }
            return false;
        }

        fn wait_completion(handle: anytype, timeout_us: u64) ?rmt.Completion {
            const start = now_us() orelse return null;
            for (0..wait_poll_limit) |_| {
                const completion = handle.poll() catch return null;
                const now = now_us() orelse return null;
                if (now -% start >= timeout_us) return null;
                if (completion) |value| return value;
            }
            return null;
        }

        fn expect_error(result: anytype, expected: anyerror) bool {
            if (result) |_| return false else |err| return err == expected;
        }

        fn fail(result: *Result, stage: []const u8) void {
            result.passed = false;
            result.stage = stage;
        }

        fn cleanup() bool {
            var clean = true;
            inline for (.{ &tx, &rx }) |handle| {
                // A handle this check already released reports Unavailable.
                handle.stop(10_000, 100_000) catch |err| {
                    if (err != error.Unavailable) clean = false;
                };
                _ = handle.poll() catch |err| {
                    if (err != error.Unavailable) clean = false;
                };
                handle.deinit() catch {
                    clean = false;
                };
            }
            group.deinit() catch {
                clean = false;
            };
            return clean;
        }

        pub fn run() Result {
            var frame: [rmt.block_words]rmt.Item = undefined;
            const idle = rmt.pack_ws2812(&.{ 0, 0, 0 }, timing, &frame) catch return .{ .stage = "pack" };
            if (!expect_error(tx.start(idle), error.Unavailable)) return .{ .stage = "off_start" };
            if (!expect_error(tx.claim(&group, 0, .{}), error.Unavailable)) return .{ .stage = "off_claim" };
            const saved = save_pad();
            group.init(line) catch |err| return .{ .stage = @errorName(err) };
            var result: Result = .{ .stage = "claim" };
            if (tx.claim(&group, 0, .{})) |_| {
                if (rx.claim(&group, 0, .{})) |_| {
                    pad.apply(.{ .output_enable = true, .input_enable = true });
                    pad.connect_peripheral_to_output(.{ .signal = hal.gpio.signals.output.rmt_sig_out0 });
                    pad.connect_input_to_peripheral(.{ .signal = hal.gpio.signals.input.rmt_sig_in0 });
                    result = run_claimed();
                } else |err| result.stage = @errorName(err);
            } else |err| result.stage = @errorName(err);
            if (rx.diagnostics()) |snapshot| {
                result.raw = snapshot.raw;
                result.channel_status = snapshot.channel_status;
                result.latched = snapshot.latched;
                if (snapshot.completion) |completion| {
                    result.outcome = @tagName(completion.outcome);
                    result.items = completion.items;
                } else {
                    result.items = snapshot.items;
                }
            } else |err| result.outcome = @errorName(err);
            result.interrupts = group.interrupts_seen() catch 0;
            if (!cleanup()) fail(&result, "cleanup_retained");
            restore_pad(saved);
            const after = save_pad();
            if (after.mux != saved.mux or after.out_sel != saved.out_sel or after.enabled != saved.enabled or
                after.in_sel != saved.in_sel or after.pad_driver != saved.pad_driver)
                fail(&result, "pad_restore");
            if ((group.status() catch .fault) != .off) fail(&result, "group_retained");
            return result;
        }

        /// Send one frame and check both channels' completions and the decoded bytes.
        /// With `irq_delivery`, the first ISR is awaited before any `poll`:
        /// a poll acknowledges latched events, and one that wins the race
        /// with the interrupt entry leaves no ISR to count.
        fn exchange(result: *Result, grb: [3]u8, irq_delivery: bool) ?[]const u8 {
            var frame: [rmt.block_words]rmt.Item = undefined;
            const codes = rmt.pack_ws2812(&grb, timing, &frame) catch return "pack";
            const before = group.interrupts_seen() catch return "irq_count";
            const rx_generation = rx.start(&received) catch return "rx_start";
            const tx_generation = tx.start(codes) catch return "tx_start";
            if (irq_delivery and !wait_interrupt(before, 10_000)) return "irq_delivery";
            const sent = wait_completion(&tx, 10_000) orelse return "tx_completion";
            if (sent.generation != tx_generation or sent.outcome != .done) return "tx_outcome";
            const seen = wait_completion(&rx, 10_000) orelse return "rx_completion";
            if (seen.generation != rx_generation or seen.outcome != .done) return "rx_outcome";
            var bytes: [3]u8 = undefined;
            const decoded = rmt.decode_ws2812(&received, timing, tolerance, &bytes) catch return "rx_pulses";
            if (!std.mem.eql(u8, decoded, &grb)) return "rx_bytes";
            result.rx_items = seen.items;
            result.frames += 1;
            return null;
        }

        fn run_claimed() Result {
            var result: Result = .{ .stage = "double_claim" };
            if (!expect_error(tx.claim(&group, 0, .{}), error.Busy)) return result;
            var other: rmt.Tx = .{};
            if (!expect_error(other.claim(&group, 0, .{}), error.Busy)) return result;
            result.stage = "group_busy";
            if (!expect_error(group.recover(), error.Busy)) return result;
            if (!expect_error(group.deinit(), error.Busy)) return result;
            if ((group.rate_hz() catch 0) != 40_000_000) {
                result.stage = "group_rate";
                return result;
            }

            // Polled delivery: CPU interrupts stay off, poll records the events.
            const enabled = irq.globally_enabled();
            const threshold = irq.get_priority_threshold();
            irq.disable_interrupts();
            defer {
                if (enabled) irq.enable_interrupts() else irq.disable_interrupts();
                irq.set_priority_threshold(threshold);
            }
            if (exchange(&result, colors[0].grb, false)) |stage| {
                result.stage = stage;
                return result;
            }
            irq.set_priority_threshold(.zero);
            irq.enable_interrupts();
            if (!wait_us(hold_us)) {
                result.stage = "systimer";
                return result;
            }
            const polled_interrupts = group.interrupts_seen() catch 0;

            // IRQ delivery for the remaining colors.
            for (colors[1..]) |color| {
                if (exchange(&result, color.grb, true)) |stage| {
                    result.stage = stage;
                    return result;
                }
                if (!wait_us(hold_us)) {
                    result.stage = "systimer";
                    return result;
                }
            }
            if ((group.interrupts_seen() catch 0) < polled_interrupts + 2) {
                result.stage = "irq_delivery";
                return result;
            }
            if (run_stops(&result)) |stage| {
                result.stage = stage;
                return result;
            }
            if (run_busy_rx_stops(&result)) |stage| {
                result.stage = stage;
                return result;
            }
            if (run_ram_full(&result)) |stage| {
                result.stage = stage;
                return result;
            }
            // The channel reset after the error leaves RX usable: LED off.
            if (exchange(&result, .{ 0, 0, 0 }, false)) |stage| {
                result.stage = stage;
                return result;
            }
            result.stage = "done";
            result.passed = true;
            return result;
        }

        /// Busy admission while active, then stop of an idle RX and of a TX
        /// inside its long reset-low code.
        fn run_stops(result: *Result) ?[]const u8 {
            var frame: [rmt.block_words]rmt.Item = undefined;
            const long = rmt.pack_ws2812(&.{ 0, 0, 0 }, .{ .reset_low_ticks = 2 * 32767 }, &frame) catch return "pack_long";
            const rx_generation = rx.start(&received) catch return "stop_rx_start";
            if (!expect_error(rx.configure(.{}), error.Busy)) return "busy_rx_configure";
            const tx_generation = tx.start(long) catch return "stop_tx_start";
            if (!expect_error(tx.start(long), error.Busy)) return "busy_tx_start";
            if (!expect_error(tx.configure(.{}), error.Busy)) return "busy_tx_configure";
            if (!expect_error(tx.recover(), error.Busy)) return "busy_tx_recover";
            // RX idle detection (TRM v0.2 §32.3.5.1) observes the long
            // low after the data. Decode all 24 bits before cancelling;
            // merely delaying from start does not establish this window.
            result.stop_window = "waiting_for_reset";
            const rx_done = wait_completion(&rx, 10_000) orelse return "stop_rx_completion";
            if (rx_done.generation != rx_generation or rx_done.outcome != .done) return "stop_rx_outcome";
            var bytes: [3]u8 = undefined;
            const decoded = rmt.decode_ws2812(&received, timing, tolerance, &bytes) catch return "stop_rx_pulses";
            if (!std.mem.eql(u8, decoded, &.{ 0, 0, 0 })) return "stop_rx_bytes";
            // Cancel reconciles natural completion under its interrupt mask.
            // A delayed observer must report completion, never claim that its
            // stop landed in reset-low. No new data follows the decoded bits.
            tx.cancel() catch return "tx_cancel";
            tx.stop(10_000, 100_000) catch return "tx_stop";
            const tx_done = (tx.poll() catch return "tx_stop_poll") orelse return "tx_stop_completion";
            result.stop_window = switch (tx_done.outcome) {
                .stopped => "reset_low",
                .done => "completed",
                .failed, .timeout => "failed",
            };
            if (tx_done.generation != tx_generation or tx_done.outcome != .stopped) return "tx_stop_outcome";
            // With no edges RX never idles: only stop ends it, with nothing counted.
            const quiet = rx.start(&received) catch return "quiet_rx_start";
            if (!wait_us(1000)) return "systimer";
            if ((rx.status() catch .fault) != .active) return "quiet_rx_active";
            rx.stop(10_000, 100_000) catch return "rx_stop";
            const stopped = (rx.poll() catch return "rx_stop_poll") orelse return "rx_stop_completion";
            if (stopped.generation != quiet or stopped.outcome != .stopped or stopped.items != 0) return "rx_stop_outcome";
            if (rx.poll() catch return "rx_repoll") |_| return "rx_republished";
            return null;
        }

        /// Stop RX while its input keeps toggling: once with the block part
        /// filled and once with it full. The receiver must report idle, or
        /// the stop faults and nothing is published.
        fn run_busy_rx_stops(result: *Result) ?[]const u8 {
            var frame: [rmt.block_words]rmt.Item = undefined;
            const zeros = rmt.pack_ws2812(&.{ 0, 0, 0, 0, 0 }, timing, &frame) catch return "pack_busy";
            rx.configure(.{ .idle_threshold = std.math.maxInt(u15) }) catch return "busy_stop_configure";
            result.idle_ns = 819_175;
            // Check-only continuous TX, as in run_ram_full.
            const regs = microzig.chip.peripherals.RMT;
            const saved = regs.CH0CONF0.read();
            regs.CH0CONF0.modify(.{ .TX_CONTI_MODE_CH = 1 });
            defer {
                regs.CH0CONF0.modify(.{ .TX_CONTI_MODE_CH = saved.TX_CONTI_MODE_CH });
                regs.CH0CONF0.modify(.{ .CONF_UPDATE_CH = 1 });
            }
            _ = tx.start(zeros) catch return "busy_stop_tx_start";
            result.tx_active = true;
            const stage = check: {
                for ([_]u64{ 30, 2000 }) |fill_us| {
                    const generation = rx.start(&received) catch break :check "busy_stop_rx_start";
                    if (!wait_us(fill_us)) break :check "systimer";
                    rx.stop(10_000, 100_000) catch break :check "busy_stop_rx_stop";
                    const stopped = (rx.poll() catch break :check "busy_stop_rx_poll") orelse break :check "busy_stop_rx_completion";
                    // An END that latches as the receiver stops wins over the stop,
                    // and an END with a full block is reported as failed.
                    const full = stopped.items == rmt.block_words;
                    const ended: rmt.Outcome = if (full) .failed else .done;
                    if (stopped.generation != generation or (stopped.outcome != .stopped and stopped.outcome != ended)) break :check "busy_stop_rx_outcome";
                    if (full != (fill_us == 2000) or stopped.items == 0) break :check "busy_stop_rx_items";
                }
                break :check null;
            };
            tx.stop(10_000, 100_000) catch return "busy_stop_tx_stop";
            result.tx_active = false;
            _ = tx.poll() catch return "busy_stop_tx_poll";
            if (stage) |failure| return failure;
            rx.configure(.{}) catch return "busy_stop_reconfigure";
            result.idle_ns = 50_000;
            return null;
        }

        /// Hardware repetition removes software gaps from the idle window.
        /// MEM_FULL, even with RX END alone, must produce a failed completion.
        fn run_ram_full(result: *Result) ?[]const u8 {
            var frame: [rmt.block_words]rmt.Item = undefined;
            const zeros = rmt.pack_ws2812(&.{ 0, 0, 0, 0, 0 }, timing, &frame) catch return "pack_full";
            rx.configure(.{ .idle_threshold = std.math.maxInt(u15) }) catch return "full_rx_configure";
            result.idle_ns = 819_175;
            const generation = rx.start(&received) catch return "full_rx_start";
            // Check-only continuous TX (TRM §32.3.4.4): the end marker
            // restarts this block in hardware. No refill, DMA or wrap mode.
            // The preceding 150 us low half exceeds equation (32.3)'s
            // 10 APB + 19 RMT clock requirement even at APB = 40 MHz.
            const regs = microzig.chip.peripherals.RMT;
            const saved = regs.CH0CONF0.read();
            regs.CH0CONF0.modify(.{ .TX_CONTI_MODE_CH = 1 });
            defer {
                regs.CH0CONF0.modify(.{ .TX_CONTI_MODE_CH = saved.TX_CONTI_MODE_CH });
                regs.CH0CONF0.modify(.{ .CONF_UPDATE_CH = 1 });
            }
            _ = tx.start(zeros) catch return "full_tx_start";
            result.tx_active = true;
            // Two 350 us frames already exceed the 48-word block. Allow
            // 2 ms, then stop the source so RX can detect 819.175 us idle.
            const filled = wait_us(2000);
            tx.stop(10_000, 100_000) catch return "full_tx_stop";
            result.tx_active = false;
            if (!filled) return "full_fill_wait";
            const sent = (tx.poll() catch return "full_tx_poll") orelse return "full_tx_completion";
            if (sent.outcome != .stopped) return "full_tx_outcome";
            const seen = wait_completion(&rx, 10_000) orelse return "full_rx_completion";
            if (seen.generation != generation or seen.outcome != .failed or seen.items != rmt.block_words) return "full_rx_outcome";
            const evidence = rx.diagnostics() catch return "full_rx_diagnostics";
            if (!evidence.latched or evidence.channel_status & (1 << 26) == 0) return "full_rx_mem_full";
            result.error_items = seen.items;
            rx.recover() catch return "full_rx_recover";
            rx.configure(.{}) catch return "full_rx_reconfigure";
            result.idle_ns = 50_000;
            return null;
        }
    };
}
