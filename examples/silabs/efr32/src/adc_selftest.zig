const mz = @import("microzig");
const adc = mz.hal.adc;
const clocks = mz.hal.clocks;
const selftest = @import("selftest.zig");

pub const microzig_options: mz.Options = .{ .hal = .{
    .claims = &.{.{ .owner = "IADC self-test", .resources = adc.resources(.IADC0, null) }},
} };
pub const panic = mz.panic;

comptime {
    mz.export_startup();
}

pub fn main() void {
    selftest.reopen_console();
    var results: selftest.Results = .{};
    run(&results) catch |err| results.check("IADC operation", false, "{s}", .{@errorName(err)});
    results.repeat("adc_selftest");
}

fn run(results: *selftest.Results) adc.Error!void {
    var converter: adc.Adc(null) = .{};
    for (0..2) |pass| {
        try converter.init(clocks.cpu_deadline(200));
        {
            errdefer converter.deinit() catch @panic("IADC shutdown timed out");
            var trace: adc.Trace = .{};
            var samples: [6]u12 = undefined;
            var before = true;
            var after = true;
            for (&samples, 0..) |*sample, i| {
                sample.* = try converter.sample_traced(if (i % 2 == 0) .vss else .avdd_div4, clocks.cpu_deadline(200), &trace);
                before = before and idle(trace.before_start.?);
                after = after and idle(trace.finished.?);
            }
            results.check("IADC quiet before start", before, "pass {d}", .{pass});
            results.check("IADC quiet after return", after, "pass {d}", .{pass});
            results.check("IADC fresh FIFO pops", trace.starts == samples.len and trace.pops == trace.starts, "{d} starts, {d} pops", .{ trace.starts, trace.pops });
            for (samples, 0..) |sample, i| {
                if (i % 2 == 0) {
                    results.check("VSS below 1/16 scale", sample < 256, "{d}", .{sample});
                } else {
                    results.check("AVDD/4 above half scale and unsaturated", sample > 2048 and sample < 4095, "{d}", .{sample});
                }
            }
        }
        try converter.deinit();
    }
}

fn idle(s: anytype) bool {
    return @backingInt(s.SINGLEQEN) == 0 and @backingInt(s.SINGLEQUEUEPENDING) == 0 and
        @backingInt(s.CONVERTING) == 0 and @backingInt(s.SYNCBUSY) == 0 and
        @backingInt(s.SINGLEWRITEPENDING) == 0 and @backingInt(s.SINGLEFIFOFLUSHING) == 0 and
        @backingInt(s.SINGLEFIFODV) == 0;
}
