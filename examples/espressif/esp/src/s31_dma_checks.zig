//! No-wire SRAM qualification. Hardware behaviour is built only until run
//! on the Waveshare ESP32-S31-Zero. All retained loans have static storage.
const std = @import("std");
const microzig = @import("microzig");
const dma = microzig.hal.gdma;
const irq = microzig.cpu.interrupt;
pub fn Checks(comptime bus: dma.Bus, comptime tx_line: microzig.cpu.Interrupt, comptime rx_line: microzig.cpu.Interrupt) type {
    return struct {
        const D = dma.descriptor_type(bus);
        const Engine = dma.Copy(bus, 0);
        const last_pair = switch (bus) {
            .ahb => 4,
            .axi => 2,
            .lp_ahb => 1,
        };
        var sibling: dma.Channel(bus, last_pair, .rx) = .{};
        var engine: Engine = .{};
        var source: [10032]u8 align(16) = undefined;
        var destination: [10032]u8 align(16) = undefined;
        var output: [3]D align(8) = undefined;
        var input: [3]D align(8) = undefined;

        pub const tx_handler = dma.Channel(bus, 0, .tx).interrupt_handler;
        pub const rx_handler = dma.Channel(bus, 0, .rx).interrupt_handler;

        pub const Result = struct { passed: bool = false, stage: []const u8 = "claim", generations: u32 = 0 };

        fn cleanup() bool {
            sibling.deinit() catch return false;
            engine.stop(100_000, 100_000) catch {
                engine.recover() catch return false;
            };
            _ = engine.poll() catch return false;
            engine.deinit() catch return false;
            return true;
        }

        fn wait() ?dma.Completion {
            for (0..1_000_000) |_| {
                if ((engine.status() catch return null) == .fault) return null;
                if (engine.poll() catch return null) |completion| return completion;
            }
            return null;
        }

        fn irqs_received(tx_before: u32, rx_before: u32) bool {
            const start = microzig.hal.systimer.unit(0).try_read() catch return false;
            for (0..1_000_000) |_| {
                if ((engine.tx.interrupts_seen() catch return false) > tx_before and
                    (engine.rx.interrupts_seen() catch return false) > rx_before) return true;
                const now = microzig.hal.systimer.unit(0).try_read() catch return false;
                if (now -% start >= 100_000 * microzig.hal.systimer.ticks_per_us()) return false;
            }
            return false;
        }

        pub fn run() Result {
            engine.claim(tx_line, rx_line) catch |err| return .{ .stage = @errorName(err) };
            // The function restores both caller-local controls, including a masked MIE.
            const enabled = irq.globally_enabled();
            const threshold = irq.get_priority_threshold();
            irq.set_priority_threshold(.zero);
            irq.enable_interrupts();
            defer {
                if (!enabled) irq.disable_interrupts();
                irq.set_priority_threshold(threshold);
            }
            var result = run_claimed();
            if (!cleanup()) {
                result.passed = false;
                result.stage = "cleanup_retained";
            }
            return result;
        }

        fn run_claimed() Result {
            var result: Result = .{};
            const wrong: dma.Attachment = .{ .trigger = if (bus == .axi) .rmt else .spi2, .direction = .rx };
            if (sibling.attach(wrong)) |_| {
                return .{ .stage = "off_attach" };
            } else |err| {
                if (err != error.Unavailable) return .{ .stage = "off_attach_admission" };
            }
            if (sibling.start(&input, destination[0..0], 0, 0)) |_| {
                return .{ .stage = "off_start" };
            } else |err| {
                if (err != error.Unavailable) return .{ .stage = "off_start_admission" };
            }
            for ([_]usize{ 1, 64, 4092, 4093, 10000 }) |length| {
                @memset(&source, 0xa5);
                @memset(&destination, 0x5a);
                for (source[16 .. 16 + length], 0..) |*byte, i| byte.* = @truncate(i *% 73 +% 19);
                const tx_before = engine.tx.interrupts_seen() catch return .{ .stage = "tx_status" };
                const rx_before = engine.rx.interrupts_seen() catch return .{ .stage = "rx_status" };
                const generation = engine.start(destination[16 .. 16 + length], source[16 .. 16 + length], &output, &input, 100_000, 100_000) catch |err| return .{ .stage = @errorName(err) };
                if (engine.start(destination[0..0], source[0..0], &output, &input, 0, 0)) |_| {
                    return .{ .stage = "busy_start" };
                } else |err| {
                    if (err != error.Busy) return .{ .stage = "busy_start_admission" };
                }
                // A later channel claim must not reset the active copy's bus.
                sibling.claim(null) catch return .{ .stage = "sibling_claim" };
                if (sibling.attach(wrong)) |_| {
                    return .{ .stage = "wrong_bus_accepted" };
                } else |err| {
                    if (err != error.WrongBus) return .{ .stage = "wrong_bus_error" };
                }
                const trigger: dma.Trigger = switch (bus) {
                    .ahb => .rmt,
                    .axi => .spi3,
                    .lp_ahb => .adc,
                };
                sibling.attach(.{ .trigger = trigger, .direction = .rx }) catch return .{ .stage = "attachment" };
                sibling.deinit() catch return .{ .stage = "sibling_release" };
                if (!irqs_received(tx_before, rx_before)) return .{ .stage = "irq" };
                const completion = wait() orelse return .{ .stage = "completion" };
                if (completion.generation != generation or completion.outcome != .success or completion.valid_bytes != length) return .{ .stage = "outcome" };
                if (!std.mem.eql(u8, destination[16 .. 16 + length], source[16 .. 16 + length]) or
                    !std.mem.allEqual(u8, destination[0..16], 0x5a) or
                    !std.mem.allEqual(u8, destination[16 + length ..], 0x5a) or
                    !std.mem.allEqual(u8, source[0..16], 0xa5) or
                    !std.mem.allEqual(u8, source[16 + length ..], 0xa5)) return .{ .stage = "pattern_guard" };
                if ((engine.poll() catch return .{ .stage = "poll" }) != null) return .{ .stage = "duplicate" };
                result.generations += 1;
            }
            // Mask only the two DMA slots: other interrupts and foreground remain live.
            // Reconcile latched EOF before stop decides whether this was cancellation.
            {
                irq.disable(tx_line);
                irq.disable(rx_line);
                defer irq.enable(tx_line);
                defer irq.enable(rx_line);
                const generation = engine.start(destination[16..80], source[16..80], &output, &input, 100_000, 100_000) catch return .{ .stage = "masked_start" };
                var latched = false;
                for (0..1_000_000) |_| {
                    const registers = switch (bus) {
                        .ahb => microzig.chip.peripherals.AHB_DMA,
                        .axi => microzig.chip.peripherals.AXI_DMA,
                        .lp_ahb => microzig.chip.peripherals.LP_AHB_DMA,
                    };
                    const prefix = if (bus == .lp_ahb) "AHB_DMA_" else "";
                    const rx = @field(registers, prefix ++ "IN_INT_RAW_CH0").read();
                    const tx = @field(registers, prefix ++ "OUT_INT_RAW_CH0").read();
                    if (@field(rx, prefix ++ "IN_SUC_EOF_CH_INT_RAW") != 0 and @field(tx, prefix ++ "OUT_TOTAL_EOF_CH_INT_RAW") != 0) {
                        latched = true;
                        break;
                    }
                }
                if (!latched) return .{ .stage = "masked_latch" };
                engine.stop(100_000, 100_000) catch return .{ .stage = "masked_stop" };
                const completion = (engine.poll() catch return .{ .stage = "masked_poll" }) orelse return .{ .stage = "masked_completion" };
                if (completion.generation != generation or completion.outcome != .success) return .{ .stage = "masked_outcome" };
            }
            // Cancel immediately; hardware may already have completed. A failed stop
            // is recovered explicitly, never interpreted as a successful cancellation.
            _ = engine.start(destination[16..10016], source[16..10016], &output, &input, 100_000, 100_000) catch return .{ .stage = "cancel_start" };
            engine.stop(100_000, 100_000) catch {
                engine.recover() catch return .{ .stage = "cancel_recover" };
            };
            const cancelled = (engine.poll() catch return .{ .stage = "cancel_poll" }) orelse return .{ .stage = "cancel_terminal" };
            if (cancelled.outcome != .success and cancelled.outcome != .cancelled) return .{ .stage = "cancel_outcome" };
            @memset(source[16..80], 0x3c);
            @memset(destination[16..80], 0xc3);
            const next = engine.start(destination[16..80], source[16..80], &output, &input, 100_000, 100_000) catch return .{ .stage = "restart" };
            const restarted = wait() orelse return .{ .stage = "restart_completion" };
            if (restarted.generation != next or restarted.outcome != .success or !std.mem.allEqual(u8, destination[16..80], 0x3c)) return .{ .stage = "stale" };
            result.passed = true;
            result.stage = "done";
            return result;
        }
    };
}
