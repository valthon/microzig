const mz = @import("microzig");
const selftest = @import("selftest.zig");
const hal = mz.hal;
const scl = mz.board.i2c_scl;
const sda = mz.board.i2c_sda;
const instance = mz.board.i2c_instance;
const Bus = hal.i2c.Host(instance, scl, sda, true);
const target: hal.i2c.Address = @fromBackingInt(0x50);
const route = &mz.chip.peripherals.GPIO.I2CROUTE[@backingInt(instance)].ROUTEEN;

pub const microzig_options: mz.Options = .{ .hal = .{ .claims = &.{.{
    .owner = "I2C self-test",
    .resources = hal.i2c.resources(instance, scl, sda),
}} } };
pub const std_options = mz.std_options(.{});
pub const panic = mz.panic;

comptime {
    mz.export_startup();
}

pub fn main() void {
    selftest.reopen_console();
    var results: selftest.Results = .{};
    run(&results);
    results.repeat("i2c_selftest");
}

fn run(results: *selftest.Results) void {
    var host: Bus = .{};
    const speed = host.init(.{ .rise_ns = 1000, .fall_ns = 300 }) catch |err| {
        results.check("setup", false, "{t}", .{err});
        return;
    };
    results.check("setup", true, "{d} Hz nominal", .{speed.nominal_hz});

    probe(results, &host, "unloaded address NACK", "unloaded fresh MSTOP");

    route.write(hal.register_value(route, .{ .SCLPEN = 1 }));
    sda.put(false);
    held_probe(results, &host);
    results.check("SDA held low", !sda.get(), "GPIO wired-AND", .{});
    results.check("no START while held", !host.observation.start_commanded and !host.observation.start_observed, "START command and flag", .{});
    results.check("empty staging and no pending commands", host.local_quiet(), "local status", .{});

    sda.put(true);
    if (host.local_quiet()) {
        route.write(hal.register_value(route, .{ .SCLPEN = 1, .SDAPEN = 1 }));
        probe(results, &host, "released address NACK", "released fresh MSTOP");
    } else {
        results.check("released address NACK", false, "controller unavailable", .{});
        results.check("released fresh MSTOP", false, "controller unavailable", .{});
    }

    // SDA and SCL fall as for a START, then rise without a STOP.
    route.write(hal.register_value(route, .{}));
    inline for (.{ sda, scl }) |pin| {
        pin.put(false);
        hal.time.sleep_us(20);
    }
    inline for (.{ sda, scl }) |pin| {
        pin.put(true);
        hal.time.sleep_us(20);
    }
    results.check("missing STOP leaves the bus busy", @backingInt(host.backend.read("STATE").BUSY) != 0, "", .{});
    route.write(hal.register_value(route, .{ .SCLPEN = 1, .SDAPEN = 1 }));
    const start = hal.time.get_time_since_boot();
    probe(results, &host, "address NACK after missing STOP", "fresh MSTOP after missing STOP");
    const elapsed = hal.time.get_time_since_boot() - start;
    results.check("busy bus freed after its idle time", elapsed >= 1000, "{d} us", .{elapsed});

    host.deinit() catch |err| {
        results.check("teardown", false, "{t}", .{err});
        return;
    };
    results.check("teardown", true, "host disabled", .{});
}

fn held_probe(results: *selftest.Results, host: *Bus) void {
    const limit = host.deadline_for(2000) catch |err| {
        results.check("held SDA timeout", false, "{t}", .{err});
        return;
    };
    if (host.writev(target, &.{}, limit)) |_| {
        results.check("held SDA timeout", false, "unexpected success", .{});
    } else |err| {
        results.check("held SDA timeout", err == error.Timeout, "{t}", .{err});
    }
}

fn probe(results: *selftest.Results, host: *Bus, comptime nack_check: []const u8, comptime stop_check: []const u8) void {
    var binding = host.bind_i2c(2000) catch |err| {
        results.check(nack_check, false, "{t}", .{err});
        results.check(stop_check, false, "controller unavailable", .{});
        return;
    };
    if (binding.i2c_device().writev(target, &.{})) |_| {
        results.check(nack_check, false, "unexpected ACK", .{});
    } else |err| {
        results.check(nack_check, err == error.DeviceNotPresent, "{t}", .{err});
    }
    results.check(stop_check, host.observation.stop_observed and host.local_quiet(), "STATE=0x{x} IF=0x{x}", .{
        @as(u32, @bitCast(host.backend.read("STATE"))), @as(u32, @bitCast(host.backend.read("IF"))),
    });
}
