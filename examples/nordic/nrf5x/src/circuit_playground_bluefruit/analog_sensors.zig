const microzig = @import("microzig");
const board = microzig.board;
const hal = microzig.hal;
const common = @import("circuit_playground");
const Console = @import("console.zig").Console;

pub const panic = microzig.panic;
pub const std_options = microzig.std_options(.{});

comptime {
    _ = microzig.export_startup();
}

pub fn main() void {
    var console = Console.init();
    board.set_peripheral_power(true);
    hal.saadc.calibrate_offset(common.deadline(20_000)) catch |err|
        console.fail("SAADC calibration: {s}", .{@errorName(err)});
    var next: u64 = 0;
    while (true) {
        console.poll();
        if (console.serial() == null) continue;
        const now = hal.time.get_time_since_boot().to_us();
        if (now < next) continue;
        next = now + 500_000;
        report(&console) catch |err| switch (err) {
            error.Disconnected => continue, // Wait for the next connection.
        };
    }
}

fn report(console: *Console) error{Disconnected}!void {
    const light = common.analog_count(board.light_input);
    const ntc = common.analog_count(board.thermistor_input);
    const temp = if (ntc) |count| board.thermistor.milli_celsius(count, common.adc_full_scale) else |err| err;
    try console.print("light={!d}/{d} thermistor={!d}/{d} temperature={!d} mC", .{
        light, common.adc_full_scale, ntc, common.adc_full_scale, temp,
    });
}
