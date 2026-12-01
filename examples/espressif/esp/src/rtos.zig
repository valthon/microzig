//! Five ordered deliveries, then an empty-queue timeout. H2 also checks RNG handoff.
//! Expected SELFTEST rtos DONE pass=6 fail=0 on C3/C6 and pass=7 fail=0 on H2.
const std = @import("std");

const microzig = @import("microzig");
const esp = microzig.hal;
const usb_serial_jtag = esp.usb_serial_jtag;
const rtos = esp.rtos;
const is_h2 = esp.compatibility.chip == .esp32_h2;

pub const panic = microzig.panic;

pub const std_options = microzig.std_options(.{
    .logFn = usb_serial_jtag.logger.log,
    .log_level = .debug,
});

comptime {
    _ = microzig.export_startup();
}

pub const microzig_options: microzig.Options = .{
    .interrupts = .{
        .interrupt31 = rtos.interrupt_handler,
    },
    .cpu = .{
        .interrupt_stack = .{
            .enable = true,
            .size = 4096,
        },
    },
    .hal = .{
        .rtos = .{
            .enable = !is_h2,
        },
    },
};

fn task1(queue: *rtos.Queue(u32)) void {
    if (is_h2) {
        h2_rng_owner_ready.take();
        _ = esp.rng.random_u32();
        h2_rng_worker_done.give();
    }
    for (0..5) |i| {
        queue.put_one(@intCast(i), .{ .after = .from_ms(1000) }) catch |err| {
            std.log.err("producer: {s}", .{@errorName(err)});
            return;
        };
        rtos.sleep(.from_ms(500));
    }
}

pub fn main() !void {
    if (!is_h2) {
        const results = try run();
        report(results);
    }

    // Enable the scheduler only after checking for a previous stall and
    // arming an independent reset deadline.
    const watchdog = @import("selftest_h2_irq_watchdog.zig");
    const marker = 0x4852544f;
    if (watchdog.take_timeout(marker)) report(.{});
    watchdog.arm(marker) catch |err| {
        std.log.err("watchdog: {s}", .{@errorName(err)});
        report(.{});
    };
    rtos.init();
    const results = run() catch |err| failed: {
        std.log.err("RTOS test: {s}", .{@errorName(err)});
        break :failed Results{};
    };
    microzig.cpu.interrupt.disable(.interrupt31);
    watchdog.disarm();
    report(results);
}

const Results = struct {
    delivered: [5]bool = @splat(false),
    timed_out: bool = false,
    rng_handoff: bool = false,
};

var h2_buffer: [1]u32 = undefined;
var h2_queue: rtos.Queue(u32) = .init(&h2_buffer);
var h2_rng_owner_ready: rtos.Semaphore = .init(0, 1);
var h2_rng_waiter_queued: rtos.Semaphore = .init(0, 1);
var h2_rng_worker_done: rtos.Semaphore = .init(0, 1);

pub fn h2_rng_selftest_ticket(served: bool) void {
    if (served) {
        // Main holds its ticket until the worker has reserved the next one.
        h2_rng_owner_ready.give();
        h2_rng_waiter_queued.take();
    } else {
        h2_rng_waiter_queued.give();
    }
}

fn run() !Results {
    var heap = try microzig.Allocator.init_with_heap(4096);
    const gpa = heap.allocator();

    var buffer: [1]u32 = undefined;
    var queue: rtos.Queue(u32) = .init(&buffer);

    if (!is_h2) esp.time.sleep_ms(1000);

    const active_queue = if (is_h2) &h2_queue else &queue;
    const task = spawned: {
        if (is_h2) {
            const slow: esp.clocks.Config = .{
                .cpu_clk_source = .xtal,
                .cpu_clk_freq = 32_000_000,
                .ahb_clk_freq = 4_000_000,
                .apb_clk_freq = 1_000_000,
            };
            slow.apply();
        }
        defer if (is_h2) esp.clock_config.apply();
        const producer = try rtos.spawn(gpa, task1, .{active_queue}, .{
            .priority = if (is_h2) .highest else .lowest,
        });
        if (is_h2) {
            _ = esp.rng.random_u32();
            // Restore the APB clock only after both RNG calls have returned.
            h2_rng_worker_done.take();
        }
        break :spawned producer;
    };

    var results: Results = .{ .rng_handoff = is_h2 };
    for (&results.delivered, 0..) |*passed, expected| {
        const item = active_queue.get_one(.{ .after = .from_ms(1000) }) catch |err| {
            std.log.err("consumer: {s}", .{@errorName(err)});
            continue;
        };
        if (!is_h2) std.log.info("got item: {}", .{item});
        passed.* = item == expected;
    }
    // The H2 image runs once and keeps its producer allocation. The shared RTOS
    // reclamation contract is tracked in issue #121.
    if (!is_h2) rtos.wait_and_free(gpa, task);
    const reference: esp.timer.Group = .timg0;
    if (is_h2) {
        reference.configure(.{});
        reference.set_enabled(true);
    }
    defer if (is_h2) reference.set_enabled(false);
    const start = if (is_h2) try reference.read() else 0;
    if (active_queue.get_one(.{ .after = .from_ms(1000) })) |extra| {
        std.log.err("unexpected extra item: {}", .{extra});
    } else |err| {
        results.timed_out = err == error.Timeout;
        if (is_h2) {
            const elapsed = try reference.read() -% start;
            const exited = block: {
                const cs = microzig.interrupt.enter_critical_section();
                defer cs.leave();
                break :block task.state == .exited;
            };
            results.timed_out = results.timed_out and exited and elapsed >= 990_000 and elapsed <= 1_010_000;
        }
        std.log.info("consumer: {s}", .{@errorName(err)});
    }

    return results;
}

fn report(results: Results) noreturn {
    // Repeat the saved result so a host attaching late can still score the run.
    while (true) {
        const total = if (is_h2) 7 else 6;
        var pass: usize = 0;
        for (results.delivered, 0..) |passed, i| {
            if (passed) pass += 1;
            std.log.info("SELFTEST rtos item{d}: {s} expected={d}", .{
                i, if (passed) "PASS" else "FAIL", i,
            });
        }
        if (results.timed_out) pass += 1;
        std.log.info("SELFTEST rtos timeout: {s}", .{if (results.timed_out) "PASS" else "FAIL"});
        if (is_h2) {
            if (results.rng_handoff) pass += 1;
            std.log.info("SELFTEST rtos rng handoff: {s}", .{if (results.rng_handoff) "PASS" else "FAIL"});
        }
        std.log.info("SELFTEST rtos DONE pass={d} fail={d}", .{ pass, total - pass });
        if (is_h2) esp.time.sleep_ms(1000) else rtos.sleep(.from_ms(1000));
    }
}
