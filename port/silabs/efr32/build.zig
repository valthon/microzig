const std = @import("std");
const microzig = @import("microzig/build-internals");

const Self = @This();

chips: struct {
    efr32mg24b220f1536im48: *const microzig.Target,
},

boards: struct { seeed_xiao_mg24: *const microzig.Target },

pub fn init(dep: *std.Build.Dependency) ?Self {
    const b = dep.builder;
    const chip = b.allocator.create(microzig.Target) catch @panic("out of memory");
    chip.* = .{
        .dep = dep,
        .preferred_binary_format = .elf,
        .zig_target = .{
            .cpu_arch = .thumb,
            .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m33 },
            .cpu_features_add = std.Target.arm.featureSet(&.{.fp_armv8d16sp}),
            .os_tag = .freestanding,
            .abi = .eabihf,
        },
        .chip = .{
            .name = "EFR32MG24B220F1536IM48",
            .url = "https://www.silabs.com/wireless/zigbee/efr32mg24-series-2-socs",
            .register_definition = .{ .svd = b.path("src/chips/EFR32MG24B220F1536IM48.svd") },
            .memory_regions = &.{
                .{ .tag = .flash, .offset = 0x08000000, .length = 1536 * 1024, .access = .rx },
                .{ .tag = .ram, .offset = 0x20000000, .length = 256 * 1024, .access = .rwx },
            },
        },
        .hal = .{ .root_source_file = b.path("src/hal.zig") },
    };
    return .{
        .chips = .{ .efr32mg24b220f1536im48 = chip },
        .boards = .{ .seeed_xiao_mg24 = chip.derive(.{ .board = .{
            .name = "Seeed Studio XIAO MG24",
            .url = "https://wiki.seeedstudio.com/xiao_mg24_getting_started/",
            .root_source_file = b.path("src/boards/seeed_xiao_mg24.zig"),
        } }) },
    };
}

pub fn build(b: *std.Build) void {
    const headers = b.option([]const u8, "headers", "Simplicity SDK EFR32MG24 Include directory");
    const sdk_version = b.option([]const u8, "sdk-version", "Simplicity SDK version of the headers, recorded in the SVD");
    const output = b.option([]const u8, "svd-out", "Destination SVD file");
    const converter = b.createModule(.{
        .root_source_file = b.path("tools/headers_to_svd.zig"),
        .target = b.graph.host,
    });

    converter.addAnonymousImport("access", .{ .root_source_file = b.path("patches/access.zig") });

    converter.addAnonymousImport("geometry", .{ .root_source_file = b.path("patches/geometry.zig") });

    const tests = b.addTest(.{ .root_module = converter });
    const test_step = b.step("test", "Run the port's host tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    const executable = b.addExecutable(.{ .name = "headers_to_svd", .root_module = converter });
    const stubs = b.addWriteFiles();
    // The converter needs device declarations only. Stub the CMSIS core
    // include and exclude the SDK startup declarations to avoid a CMSIS dependency.
    const stub = stubs.add("core_cm33.h", "");

    const fixture = b.path("tools/fixtures/efr32mg24b220f1536im48.h");
    for ([_][]const u8{ "CONTROL", "GUARD", "COMMENT", "PHYSICAL_ALIAS", "NESTED", "OWNER", "PART_FIELD" }, 0..) |probe, index| {
        const input = preprocess(b, fixture, stubs.getDirectory(), b.fmt("-DPROBE_{s}", .{probe}));
        const run = b.addRunArtifact(executable);
        run.addFileArg(input);
        run.addFileArg(fixture);
        run.addFileArg(stub);
        run.addArgs(&.{ "/dev/stdout", "0.0.0" });
        run.expectExitCode(@intFromBool(index != 0 and index != 4));
        switch (index) {
            0 => run.expectStdOutMatch("<resetValue>0x8</resetValue>"),
            1 => run.expectStdErrMatch("Unsupported SDK declaration: #define DEMO_NS"),
            2 => run.expectStdErrMatch("efr32mg24_demo.h:14: invalid SDK input"),
            3 => run.expectStdErrMatch("Unsupported SDK declaration: PEER_NS_BASE"),
            4 => run.expectStdOutMatch("<enumeratedValue><name>NESTED</name><value>0x2</value>"),
            5 => run.expectStdErrMatch("Unsupported SDK declaration: ABSENT_RX"),
            6 => run.expectStdErrMatch("Unsupported SDK declaration: _DEMO_CTRL_VAL_LOST"),
            else => unreachable,
        }
        test_step.dependOn(&run.step);
    }

    for ([_][]const u8{
        "src/hal/clocks/plan.zig",
        "src/hal/clocks/tuning.zig",
        "src/hal/flash_sequence.zig",
        "src/hal/watchdog_sequence.zig",
        "src/hal/time_arithmetic.zig",
        "src/hal/power_rules.zig",
        "src/hal/power_sequence.zig",
        "src/hal/uart_receive.zig",
        "src/hal/clocks/uart_baud.zig",
        "src/hal/uart_buffered_state.zig",
        "src/hal/uart_stream.zig",
        "src/hal/eusart_sequence.zig",
        "src/hal/spi_logic.zig",
        "src/hal/timer_sequence.zig",
        "src/hal/adc_sequence.zig",
        "src/boards/battery.zig",
        "src/hal/voltage_limits.zig",
        "src/hal/reset_causes.zig",
    }) |source| {
        const hal_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(source),
                .target = b.graph.host,
            }),
        });
        test_step.dependOn(&b.addRunArtifact(hal_tests).step);
    }

    const i2c_drivers = b.createModule(.{
        .root_source_file = b.path("../../../drivers/src/root.zig"),
        .target = b.graph.host,
    });
    const i2c_driver_options = b.addOptions();
    i2c_driver_options.addOption(bool, "asserts", true);
    i2c_drivers.addOptions("config", i2c_driver_options);
    const i2c_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/hal/i2c_test.zig"),
        .target = b.graph.host,
        .imports = &.{.{ .name = "drivers", .module = i2c_drivers }},
    }) });
    test_step.dependOn(&b.addRunArtifact(i2c_tests).step);

    const crypto_microzig = b.createModule(.{
        .root_source_file = b.path("tools/crypto_test_microzig.zig"),
        .imports = &.{.{ .name = "drivers", .module = i2c_drivers }},
    });
    const crypto_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/crypto_tests.zig"),
        .target = b.graph.host,
        .imports = &.{.{ .name = "microzig", .module = crypto_microzig }},
    }) });
    const run_crypto_tests = b.addRunArtifact(crypto_tests);
    b.step("test-crypto", "Run the crypto driver tests").dependOn(&run_crypto_tests.step);
    test_step.dependOn(&run_crypto_tests.step);

    add_spi_trace_tests(b, test_step);
    add_power_register_tests(b, test_step);
    add_ieee802154_tests(b, test_step);
    const ble_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/hal/radio/ble_tests.zig"),
        .target = b.graph.host,
        .imports = &.{.{ .name = "radio_drivers", .module = i2c_drivers }},
    }) });
    const ble_step = b.step("test-ble", "Run the Bluetooth controller and memory tests");
    ble_step.dependOn(&b.addRunArtifact(ble_tests).step);
    test_step.dependOn(ble_step);
    add_clock_rejection_tests(b, test_step);
    add_ownership_rejection_tests(b, test_step);
    add_power_rejection_tests(b, test_step);
    add_crypto_rejection_tests(b, test_step);
    add_uart_pin_rejection_tests(b, test_step);
    const serial = b.createModule(.{ .root_source_file = b.path("test/uart_dma.zig"), .target = b.graph.host });
    const uart_state = b.createModule(.{ .root_source_file = b.path("src/hal/uart_dma_state.zig") });
    serial.addImport("uart", uart_state);
    const serial_run = b.addRunArtifact(b.addTest(.{ .root_module = serial }));
    const uart_step = b.step("test-uart-dma", "Run LDMA UART model");
    uart_step.dependOn(&serial_run.step);
    test_step.dependOn(uart_step);
    const send_cases = b.addWriteFiles();
    const no_timer = b.createModule(.{
        .root_source_file = send_cases.add("no_timer.zig",
            \\pub const drivers = @import("drivers");
            \\pub const hal = struct {
            \\    pub const options = .{ .time_base = .none };
            \\    pub const time = struct {
            \\        pub fn get_time_since_boot() u64 { return 0; }
            \\    };
            \\};
            \\comptime { _ = @import("adapter").clock_device(); }
        ),
        .target = b.graph.host,
    });
    no_timer.addImport("drivers", i2c_drivers);
    const adapter = b.createModule(.{ .root_source_file = b.path("src/hal/drivers.zig") });
    adapter.addImport("microzig", no_timer);
    no_timer.addImport("adapter", adapter);
    const clock_rejection = b.addObject(.{ .name = "clock-without-timer", .root_module = no_timer });
    clock_rejection.expect_errors = .{ .contains = "clock_device requires the TIMER1 time base" };
    uart_step.dependOn(&clock_rejection.step);
    for ([_][]const u8{ "closed", "busy" }, 0..) |phase, busy| {
        const name = b.fmt("send-{s}", .{phase});
        const rejection = b.addObject(.{
            .name = name,
            .root_module = b.createModule(.{
                .target = b.graph.host,
                .root_source_file = send_cases.add(b.fmt("{s}.zig", .{name}), b.fmt(
                    \\comptime {{
                    \\    var port = @import("uart").Port(struct {{}}){{ .baud = {d}, .tx_until = {d} }};
                    \\    port.send("");
                    \\}}
                , .{ busy * 115200, busy })),
            }),
        });
        rejection.root_module.addImport("uart", uart_state);
        rejection.expect_errors = .{ .contains = "DMA UART send requires open idle TX" };
        uart_step.dependOn(&rejection.step);
    }
    add_i2c_route_rejection_tests(b, test_step);
    const fetch_tests = b.addTest(.{ .root_module = sdk_fetch_module(b) });
    test_step.dependOn(&b.addRunArtifact(fetch_tests).step);

    const svd = b.step("svd", "Generate the EFR32MG24 register definitions");
    if (headers != null and sdk_version != null and output != null) {
        const header: std.Build.LazyPath = .{ .cwd_relative = b.pathResolve(&.{ headers.?, "efr32mg24b220f1536im48.h" }) };
        const input = preprocess(b, header, stubs.getDirectory(), null);
        const run = b.addRunArtifact(executable);
        run.addFileArg(input);
        run.addFileArg(header);
        run.addFileArg(stub);
        run.addArgs(&.{ output.?, sdk_version.? });
        run.has_side_effects = true;
        svd.dependOn(&run.step);
    } else {
        svd.dependOn(&b.addFail("Supply -Dheaders, -Dsdk-version and -Dsvd-out").step);
    }
}

fn generate_test_chip(b: *std.Build) ?std.Build.LazyPath {
    const regz = b.lazyDependency("regz", .{ .optimize = .safe }) orelse return null;
    const generate = b.addRunArtifact(regz.artifact("regz"));
    generate.addArgs(&.{ "--format", "svd", "--output_path" });
    const chips = generate.addOutputDirectoryArg2("chips", .{});
    generate.addFileArg(b.path("src/chips/EFR32MG24B220F1536IM48.svd"));
    return chips.path(b, "EFR32MG24B220F1536IM48.zig");
}

fn add_power_register_tests(b: *std.Build, test_step: *std.Build.Step) void {
    const source = generate_test_chip(b) orelse return;
    const step = b.step("test-power", "Run the low-power register model");
    test_step.dependOn(step);
    for ([_]enum { full, even, normal, services }{ .full, .even, .normal, .services }) |profile| {
        const tests = b.createModule(.{
            .root_source_file = b.path("src/power_register_tests.zig"),
            .target = b.graph.host,
        });
        const chip = b.createModule(.{ .root_source_file = source });
        const cpu = b.createModule(.{ .root_source_file = b.path("../../../core/src/cpus/cortex_m.zig") });
        const model = b.createModule(.{ .root_source_file = b.path("tools/power_test_microzig.zig") });
        const mmio = b.createModule(.{ .root_source_file = b.path("../../../core/src/mmio.zig") });
        const config = b.addOptions();
        config.addOption([]const u8, "profile", @tagName(profile));
        model.addOptions("test_config", config);
        model.addImport("chip", chip);
        model.addImport("cpu", cpu);
        model.addImport("mmio", mmio);
        model.addImport("power_register_tests", tests);
        chip.addImport("microzig", model);
        cpu.addImport("microzig", model);
        tests.addImport("microzig", model);
        const run = b.addRunArtifact(b.addTest(.{ .root_module = tests }));
        step.dependOn(&run.step);
    }
}

fn add_spi_trace_tests(b: *std.Build, test_step: *std.Build.Step) void {
    // The model maps the MCU SRAM range and observes reset in a child process.
    if (b.graph.host.result.os.tag != .linux) return;
    const source = generate_test_chip(b) orelse return;

    const trace = b.createModule(.{ .root_source_file = b.path("src/spi_register_tests.zig"), .target = b.graph.host });
    const chip = b.createModule(.{ .root_source_file = source });
    const model = b.createModule(.{ .root_source_file = b.path("tools/spi_test_microzig.zig") });
    const drivers = b.createModule(.{ .root_source_file = b.path("../../../drivers/src/root.zig") });
    const config = b.addOptions();
    config.addOption(bool, "asserts", true);
    drivers.addOptions("config", config);
    model.addImport("drivers", drivers);
    model.addImport("spi_register_tests", trace);
    model.addImport("chip", chip);
    chip.addImport("microzig", model);
    trace.addImport("microzig", model);
    trace.addImport("servo_pulse", b.createModule(.{ .root_source_file = b.path("../../../examples/shared/servo_pulse.zig") }));
    const tests = b.addTest(.{ .root_module = trace });
    const run = b.addRunArtifact(tests);
    b.step("test-spi", "Run SPI register traces").dependOn(&run.step);
    test_step.dependOn(&run.step);
}

fn add_uart_pin_rejection_tests(b: *std.Build, test_step: *std.Build.Step) void {
    const sources = b.addWriteFiles();
    const hal = b.createModule(.{ .root_source_file = b.path("src/hal.zig") });
    const cases = [_]struct {
        name: []const u8,
        expression: []const u8,
        diagnostic: []const u8,
    }{
        .{ .name = "eusart0-tx-route", .expression = "hal.uart_buffered.BufferedUart(.eusart0, .{ .port = .c, .index = 0 }, a)", .diagnostic = "EUSART0 TX requires port A or B" },
        .{ .name = "eusart0-rx-route", .expression = "hal.uart_buffered.resources(.eusart0, a, .{ .port = .d, .index = 0 })", .diagnostic = "EUSART0 RX requires port A or B" },
        .{ .name = "polling-uart-pins", .expression = "hal.uart.Uart(a, a, 115200)", .diagnostic = "UART needs distinct TX and RX pins" },
        .{ .name = "polling-uart-resources", .expression = "hal.uart.resources(.usart0, a, a)", .diagnostic = "UART needs distinct TX and RX pins" },
        .{ .name = "spi-sck-route", .expression = "hal.spi.Host(.eusart0, .{ .port = .c, .index = 0 }, a, .{ .port = .b, .index = 1 })", .diagnostic = "EUSART0 SCLK requires port A or B" },
        .{ .name = "spi-resources-sck", .expression = "hal.spi.resources(.eusart0, .{ .port = .d, .index = 0 }, a, .{ .port = .b, .index = 1 })", .diagnostic = "EUSART0 SCLK requires port A or B" },
    };
    for (cases) |case| {
        const object = b.addObject(.{
            .name = case.name,
            .root_module = b.createModule(.{
                .root_source_file = sources.add(b.fmt("{s}.zig", .{case.name}), b.fmt(
                    \\const hal = @import("hal");
                    \\const a: hal.gpio.Pin = .{{ .port = .a, .index = 0 }};
                    \\comptime {{ _ = {s}; }}
                , .{case.expression})),
                .target = b.graph.host,
            }),
        });
        object.root_module.addImport("hal", hal);
        object.expect_errors = .{ .contains = case.diagnostic };
        test_step.dependOn(&object.step);
    }
}

fn add_i2c_route_rejection_tests(b: *std.Build, test_step: *std.Build.Step) void {
    const sources = b.addWriteFiles();
    const hal = b.createModule(.{ .root_source_file = b.path("src/hal.zig") });
    for ([_][]const u8{ "Host", "resources" }) |entry_point| {
        const extra = if (std.mem.eql(u8, entry_point, "Host")) ", false" else "";
        for ([_][]const u8{ "a", "b" }) |port| {
            for ([_][]const u8{ "SCL", "SDA" }, 0..) |signal, index| {
                const name = b.fmt("i2c1-{s}-{s}-{s}", .{ entry_point, signal, port });
                const bad = b.fmt(".{{ .port = .{s}, .index = 0 }}", .{port});
                const ok = ".{ .port = .c, .index = 0 }";
                const source = sources.add(b.fmt("{s}.zig", .{name}), b.fmt(
                    \\const i2c = @import("hal").i2c;
                    \\comptime {{ _ = i2c.{s}(.i2c1, {s}, {s}{s}); }}
                , .{
                    entry_point, if (index == 0) bad else ok, if (index == 1) bad else ok, extra,
                }));
                const object = b.addObject(.{
                    .name = name,
                    .root_module = b.createModule(.{ .root_source_file = source, .target = b.graph.host }),
                });
                object.root_module.addImport("hal", hal);
                object.expect_errors = .{ .contains = b.fmt("I2C1 {s} requires port C or D", .{signal}) };
                test_step.dependOn(&object.step);
            }
        }
    }
}

fn add_ownership_rejection_tests(b: *std.Build, test_step: *std.Build.Step) void {
    const sources = b.addWriteFiles();
    const hal = b.createModule(.{ .root_source_file = b.path("src/hal.zig") });
    const cases = [_]struct {
        name: []const u8,
        claims: []const u8,
        diagnostic: []const u8,
    }{
        .{
            .name = "dma-uart-rx",
            .claims = "&.{serial, claim(\"other\", .{ .dma_channel = 2 })}",
            .diagnostic = "LDMA channel 2 claimed by DMA UART and other",
        },
        .{
            .name = "dma-uart-tx",
            .claims = "&.{serial, claim(\"other\", .{ .dma_channel = 3 })}",
            .diagnostic = "LDMA channel 3 claimed by DMA UART and other",
        },
        .{
            .name = "dma-uart-instance",
            .claims = "&.{serial, claim(\"other\", .{ .peripheral = .EUSART0 })}",
            .diagnostic = "EUSART0 claimed by DMA UART and other",
        },
        .{
            .name = "dma-uart-pin",
            .claims = "&.{serial, claim(\"other\", .{ .pin = .{ .port = .b, .index = 1 } })}",
            .diagnostic = "PB1 claimed by DMA UART and other",
        },
        .{
            .name = "console-instance",
            .claims = "&.{claim(\"SPI\", .{ .peripheral = .USART0 })}",
            .diagnostic = "USART0 claimed by USB console and SPI",
        },
        .{
            .name = "console-pin",
            .claims = "&.{claim(\"PWM\", pin(.a, 8))}",
            .diagnostic = "PA8 claimed by USB console and PWM",
        },
        .{
            .name = "debug-pin",
            .claims = "&.{claim(\"UART\", pin(.a, 1))}",
            .diagnostic = "PA1 claimed by SWD debug and UART",
        },
        .{
            .name = "radio-pin",
            .claims = "&.{claim(\"I2C\", pin(.b, 4))}",
            .diagnostic = "PB4 claimed by radio and I2C",
        },
        .{
            .name = "timer-time-base",
            .claims = "&.{claim(\"PWM\", .{ .peripheral = .TIMER1 })}",
            .diagnostic = "TIMER1 claimed by TIMER1 time base and PWM",
        },
        .{
            .name = "serial-instance",
            .claims = "&.{claim(\"UART\", .{ .peripheral = .EUSART1 }), claim(\"SPI\", .{ .peripheral = .EUSART1 })}",
            .diagnostic = "EUSART1 claimed by UART and SPI",
        },
        .{
            .name = "shared-analog-bus",
            .claims = "&.{claim(\"ADC A\", abus(pin(.c, 0))), claim(\"ADC B\", abus(pin(.d, 2)))}",
            .diagnostic = "CDEVEN0 claimed by ADC A and ADC B",
        },
        .{
            .name = "dma-channel",
            .claims = "&.{claim(\"SPI\", .{ .dma_channel = 0 }), claim(\"copy test\", .{ .dma_channel = 0 })}",
            .diagnostic = "LDMA channel 0 claimed by SPI and copy test",
        },
        .{
            .name = "prs-route",
            .claims = "&.{claim(\"capture\", .{ .sync_prs_channel = 0 }), claim(\"compare\", .{ .sync_prs_channel = 0 })}",
            .diagnostic = "synchronous PRS channel 0 claimed by capture and compare",
        },
        .{
            .name = "secure-engine",
            .claims = "&.{claim(\"crypto\", .{ .peripheral = .SEMAILBOX }), claim(\"driver\", .{ .peripheral = .SEMAILBOX })}",
            .diagnostic = "SEMAILBOX claimed by crypto and driver",
        },
        .{
            .name = "radio-aes",
            .claims = "&.{claim(\"crypto\", .{ .peripheral = .RADIOAES }), claim(\"driver\", .{ .peripheral = .RADIOAES })}",
            .diagnostic = "RADIOAES claimed by crypto and driver",
        },
        .{
            .name = "duplicate-pin",
            .claims = "&.{.{ .owner = \"UART\", .resources = &.{ pin(.c, 0), pin(.c, 0) } }}",
            .diagnostic = "PC0 claimed by UART and UART",
        },
        .{
            .name = "missing-pin",
            .claims = "&.{claim(\"UART\", pin(.d, 6))}",
            .diagnostic = "Pin does not exist on EFR32MG24B220F1536IM48",
        },
    };
    for (cases) |case| {
        const source = sources.add(b.fmt("{s}.zig", .{case.name}), b.fmt(
            \\const own = @import("hal").ownership;
            \\const Pin = @FieldType(own.Resource, "pin");
            \\fn pin(port: @FieldType(Pin, "port"), index: u4) own.Resource {{
            \\    return .{{ .pin = .{{ .port = port, .index = index }} }};
            \\}}
            \\fn abus(comptime resource: own.Resource) own.Resource {{
            \\    return .{{ .analog_bus = resource.pin.analog_bus() }};
            \\}}
            \\fn claim(comptime owner: []const u8, comptime resource: own.Resource) own.Claim {{
            \\    return .{{ .owner = owner, .resources = &.{{resource}} }};
            \\}}
            \\const serial: own.Claim = .{{ .owner = "DMA UART", .resources = @import("hal").uart_dma.resources(.eusart0, .{{ .port = .b, .index = 1 }}, .{{ .port = .b, .index = 2 }}, .{{}}) }};
            \\const console: own.Claim = .{{ .owner = "USB console", .resources = &.{{
            \\    .{{ .peripheral = .USART0 }}, pin(.a, 8), pin(.a, 9),
            \\}} }};
            \\comptime {{ own.validate(.timer1, console, claim("radio", pin(.b, 4)), {s}); }}
        , .{case.claims}));
        const object = b.addObject(.{
            .name = case.name,
            .root_module = b.createModule(.{ .root_source_file = source, .target = b.graph.host }),
        });
        object.root_module.addImport("hal", hal);
        object.expect_errors = .{ .contains = case.diagnostic };
        test_step.dependOn(&object.step);
    }
}

fn add_power_rejection_tests(b: *std.Build, test_step: *std.Build.Step) void {
    const sources = b.addWriteFiles();
    const cases = [_]struct {
        name: []const u8,
        options: []const u8,
        source: []const u8,
        diagnostic: []const u8,
    }{
        .{
            .name = "em2-without-low-power",
            .options = ".{}",
            .source =
            \\const Guard = struct { pub fn ready(_: @This()) bool { return false; } };
            \\export fn reject() void { _ = hal.power.sleep(.em2, null, Guard{}) catch unreachable; }
            ,
            .diagnostic = "EM2 requires low_power",
        },
        .{
            .name = "em4-without-low-power",
            .options = ".{}",
            .source =
            \\export fn reject() void { hal.power.enter_em4(.{}) catch return; }
            ,
            .diagnostic = "enter_em4 requires low_power",
        },
        .{
            .name = "low-power-without-lfxo",
            .options = ".{ .low_power = .{} }",
            .source = "comptime { _ = hal.power.claim(); }",
            .diagnostic = "low_power requires low_frequency = .lfxo",
        },
        .{
            .name = "invalid-power-wake-pin",
            .options = ".{ .low_frequency = .lfxo, .low_power = .{ .wake_pins = &.{.{ .pin = .{ .port = .c, .index = 1 }, .level = .low }} } }",
            .source = "comptime { _ = hal.power.claim(); }",
            .diagnostic = "Cannot assign a low_power wake pin: NoWakeRoute",
        },
        .{
            .name = "claimed-power-wake-pin",
            .options =
            \\.{ .low_frequency = .lfxo,
            \\   .claims = &.{.{ .owner = "application", .resources = &.{.{ .pin = .{ .port = .c, .index = 0 } }} }},
            \\   .low_power = .{ .wake_pins = &.{.{ .pin = .{ .port = .c, .index = 0 }, .level = .low }} } }
            ,
            .source = "comptime { hal.ownership.validate(.timer1, null, null, hal.claims); }",
            .diagnostic = "PC0 claimed by application and low_power",
        },
        .{
            .name = "power-vector-sysrtc-app",
            .options = ".{}",
            .source = "comptime { hal.power.validate_interrupts(.{ .SYSRTC_APP = @as(?u8, 1), .LFXO = @as(?u8, null), .TIMER1 = @as(?u8, null) }); }",
            .diagnostic = "Interrupt SYSRTC_APP belongs to low_power",
        },
        .{
            .name = "power-vector-lfxo",
            .options = ".{}",
            .source = "comptime { hal.power.validate_interrupts(.{ .SYSRTC_APP = @as(?u8, null), .LFXO = @as(?u8, 1), .TIMER1 = @as(?u8, null) }); }",
            .diagnostic = "Interrupt LFXO belongs to low_power",
        },
        .{
            .name = "power-vector-timer1",
            .options = ".{}",
            .source = "comptime { hal.power.validate_interrupts(.{ .SYSRTC_APP = @as(?u8, null), .LFXO = @as(?u8, null), .TIMER1 = @as(?u8, 1) }); }",
            .diagnostic = "Interrupt TIMER1 belongs to low_power",
        },
        .{
            .name = "short-debug-window",
            .options = ".{ .low_frequency = .lfxo, .low_power = .{ .debug_window_ms = 99 } }",
            .source = "comptime { _ = hal.power.claim(); }",
            .diagnostic = "low_power debug_window_ms must be at least 100 without allow_unreachable",
        },
    };
    for (cases) |case| {
        const hal = b.createModule(.{ .root_source_file = b.path("src/hal.zig") });
        const stub = b.createModule(.{ .root_source_file = sources.add(b.fmt("{s}-microzig.zig", .{case.name}), b.fmt(
            \\const hal = @import("hal");
            \\pub const config = .{{ .has_board = false }};
            \\pub const cpu = struct {{ pub const interrupt = struct {{ pub const Priority = enum(u4) {{ _ }}; }}; }};
            \\pub const options = .{{ .hal = @as(hal.HAL_Options, {s}) }};
        , .{case.options})) });
        hal.addImport("microzig", stub);
        stub.addImport("hal", hal);
        const object = b.addObject(.{
            .name = case.name,
            .root_module = b.createModule(.{
                .root_source_file = sources.add(b.fmt("{s}.zig", .{case.name}), b.fmt("const hal = @import(\"hal\");\n{s}", .{case.source})),
                .target = b.graph.host,
                .imports = &.{.{ .name = "hal", .module = hal }},
            }),
        });
        object.expect_errors = .{ .contains = case.diagnostic };
        test_step.dependOn(&object.step);
    }
}

fn add_crypto_rejection_tests(b: *std.Build, test_step: *std.Build.Step) void {
    const sources = b.addWriteFiles();
    const sequence = b.createModule(.{ .root_source_file = b.path("src/hal/se_sequence.zig") });
    for ([_][]const u8{ "start_key_pair", "start_multiply", "poll" }) |call| {
        const object = b.addObject(.{
            .name = b.fmt("no-time-base-{s}", .{call}),
            .root_module = b.createModule(.{
                .root_source_file = sources.add(b.fmt("{s}.zig", .{call}), b.fmt(
                    \\const sequence = @import("sequence");
                    \\const Io = struct {{ pub const has_time = false; }};
                    \\comptime {{ _ = &sequence.Driver(Io).{s}; }}
                , .{call})),
                .target = b.graph.host,
            }),
        });
        object.root_module.addImport("sequence", sequence);
        object.expect_errors = .{ .contains = "P-256 jobs need a time base" };
        test_step.dependOn(&object.step);
    }
}

fn preprocess(b: *std.Build, header: std.Build.LazyPath, stubs: std.Build.LazyPath, flag: ?[]const u8) std.Build.LazyPath {
    const run = b.addSystemCommand(&.{
        b.graph.zig_exe, "cc",                        "-E",               "-dD",                  "-Werror",                                 "-nostdinc",
        "-target",       "thumb-freestanding-eabihf", "-mcpu=cortex_m33", "-DSYSTEM_EFR32MG24_H", "-DSL_TRUSTZONE_PERIPHERAL_SMU_CFGNS_S=1",
    });
    if (flag) |value| run.addArg(value);
    run.addDirectoryArg2(stubs, .{ .prefix = "-I" });
    run.addFileArg(header);
    run.addArgs(&.{ "-MD", "-MF" });
    _ = run.addDepFileOutputArg2("device.d", .{});
    run.addArg("-o");
    return run.addOutputFileArg("device.i");
}

fn add_ieee802154_tests(b: *std.Build, test_step: *std.Build.Step) void {
    const drivers = b.createModule(.{
        .root_source_file = b.path("../../../drivers/src/root.zig"),
        .target = b.graph.host,
    });
    const config = b.addOptions();
    config.addOption(bool, "asserts", true);
    drivers.addOptions("config", config);
    const contract = b.createModule(.{
        .root_source_file = b.path("../../../modules/openthread/test/receive_contract.zig"),
    });
    const driver_step = b.step("test-ieee802154-driver", "Run the IEEE 802.15.4 driver on a simulated radio");
    for ([_][]const u8{
        "ieee802154_fake_rail_tests.zig",
        "ieee802154_scenarios.zig",
        "ieee802154_rules_tests.zig",
        "ieee802154_tests.zig",
        "ieee802154_table_tests.zig",
        "ieee802154_race_tests.zig",
        "ieee802154_behavior_tests.zig",
    }) |source| {
        const tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/hal/radio/{s}", .{source})),
            .target = b.graph.host,
            .imports = &.{
                .{ .name = "radio_drivers", .module = drivers },
                .{ .name = "receive_contract", .module = contract },
            },
        }) });
        driver_step.dependOn(&b.addRunArtifact(tests).step);
    }
    test_step.dependOn(driver_step);
}

fn add_clock_rejection_tests(b: *std.Build, test_step: *std.Build.Step) void {
    const sources = b.addWriteFiles();
    const plan = b.createModule(.{ .root_source_file = b.path("src/hal/clocks/plan.zig") });
    // Each clock plan must fail at comptime with its named diagnostic.
    const cases = [_]struct {
        name: []const u8,
        config: []const u8,
        hfxo: u32,
        time_base: []const u8,
    }{
        .{ .name = "PresetRequires39MHz", .config = ".hfxo_39mhz", .hfxo = 40_000_000, .time_base = ".none" },
        .{ .name = "HfxoOutOfRange", .config = custom_hfxo, .hfxo = 40_000_001, .time_base = ".none" },
        .{ .name = "FractionalTimerPrescale", .config = custom_hfxo, .hfxo = 39_500_000, .time_base = ".timer1" },
        .{ .name = "SysclkTooFast", .config = custom_dpll, .hfxo = 39_000_001, .time_base = ".none" },
        .{ .name = "PclkTooFast", .config = custom_dpll, .hfxo = 39_000_000, .time_base = ".none" },
        .{ .name = "RhclkTooFast", .config = custom_dpll_pclk_divided, .hfxo = 39_000_000, .time_base = ".none" },
        .{ .name = "FractionalBusRate", .config = custom_hfxo_pclk_divided, .hfxo = 39_000_001, .time_base = ".none" },
        .{ .name = "PeripheralGroupTooFast", .config = custom_em01_dpll, .hfxo = 39_000_000, .time_base = ".none" },
        .{ .name = "ConflictingDpllRatios", .config = custom_two_dplls, .hfxo = 39_000_000, .time_base = ".none" },
        .{ .name = "FractionalDpllRate", .config = custom_fractional_dpll, .hfxo = 39_000_001, .time_base = ".none" },
        .{ .name = "DpllNTooSmall", .config = clock_config(".{ .dpll = .{ .n = 300, .m = 300 } }", ".hfxo", ".div1"), .hfxo = 39_000_000, .time_base = ".none" },
        .{ .name = "DpllOutsideHfrcoBands", .config = clock_config(".{ .dpll = .{ .n = 319, .m = 3999 } }", ".hfxo", ".div1"), .hfxo = 39_000_000, .time_base = ".none" },
        .{ .name = "DpllRateTooLarge", .config = custom_large_dpll, .hfxo = 39_000_000, .time_base = ".none" },
    };
    for (cases) |case| {
        const object = b.addObject(.{
            .name = case.name,
            .root_module = b.createModule(.{
                .root_source_file = sources.add(b.fmt("{s}.zig", .{case.name}), b.fmt(
                    \\comptime {{ _ = @import("plan").resolve({s}, {d}, {s}); }}
                , .{ case.config, case.hfxo, case.time_base })),
                .target = b.graph.host,
            }),
        });
        object.root_module.addImport("plan", plan);
        object.expect_errors = .{ .contains = b.fmt("Invalid EFR32MG24 clock plan: {s}", .{case.name}) };
        test_step.dependOn(&object.step);
    }
    // These expressions exceed oscillator tuning or USART baud limits.
    const hardware_cases = [_]struct {
        name: []const u8,
        module: []const u8,
        expression: []const u8,
        diagnostic: []const u8,
    }{
        .{ .name = "lfxo-captune", .module = "tuning", .expression = "lfxo_captune(0x50)", .diagnostic = "LFXO CAPTUNE must be at most 0x4f" },
        .{ .name = "baud-oversampling", .module = "plan", .expression = "uart_divider(39000000, m.tolerance(.hfxo), 3000000)", .diagnostic = "No USART divider meets the 2 percent baud tolerance" },
        .{ .name = "baud-divider-width", .module = "plan", .expression = "uart_divider(39000000, m.tolerance(.hfxo), 1)", .diagnostic = "No USART divider meets the 2 percent baud tolerance" },
        .{ .name = "baud-source-tolerance", .module = "plan", .expression = "uart_divider(20000000, m.tolerance(.fsrco), 115200)", .diagnostic = "No USART divider meets the 2 percent baud tolerance" },
    };
    for (hardware_cases) |case| {
        const object = b.addObject(.{
            .name = case.name,
            .root_module = b.createModule(.{
                .root_source_file = sources.add(b.fmt("invalid-{s}.zig", .{case.name}), b.fmt(
                    \\const m = @import("{s}");
                    \\comptime {{ _ = m.{s}; }}
                , .{ case.module, case.expression })),
                .target = b.graph.host,
            }),
        });
        object.root_module.addImport(case.module, b.createModule(.{
            .root_source_file = b.path(b.fmt("src/hal/clocks/{s}.zig", .{case.module})),
        }));
        object.expect_errors = .{ .contains = case.diagnostic };
        test_step.dependOn(&object.step);
    }
    const hal = b.createModule(.{ .root_source_file = b.path("src/hal.zig") });
    for ([_][]const u8{ "ldma", "prs", "msc", "sysrtc", "gpio", "semailbox", "radioaes" }) |gate| {
        const object = b.addObject(.{
            .name = b.fmt("disable-{s}", .{gate}),
            .root_module = b.createModule(.{
                .root_source_file = sources.add(b.fmt("disable-{s}.zig", .{gate}), b.fmt(
                    \\const clocks = @import("hal").clocks;
                    \\comptime {{ clocks.disable(.{s}); }}
                , .{gate})),
                .target = b.graph.host,
            }),
        });
        object.root_module.addImport("hal", hal);
        object.expect_errors = .{ .contains = "EFR32 gate stays open" };
        test_step.dependOn(&object.step);
    }
}

const custom_hfxo = clock_config(".hfxo", ".hfxo", ".div1");
const custom_dpll = clock_config(".{ .dpll = .{ .n = 3839, .m = 1919 } }", ".hfxo", ".div1");
const custom_dpll_pclk_divided = clock_config(".{ .dpll = .{ .n = 3839, .m = 1919 } }", ".hfxo", ".div2");
const custom_hfxo_pclk_divided = clock_config(".hfxo", ".hfxo", ".div2");
const custom_em01_dpll = clock_config(".hfxo", ".{ .dpll = .{ .n = 3839, .m = 1279 } }", ".div1");
const custom_two_dplls = clock_config(".{ .dpll = .{ .n = 3839, .m = 1919 } }", ".{ .dpll = .{ .n = 3839, .m = 1279 } }", ".div2");
const custom_fractional_dpll = clock_config(".hfxo", ".{ .dpll = .{ .n = 3839, .m = 1022 } }", ".div1");
const custom_large_dpll = clock_config(".hfxo", ".{ .dpll = .{ .n = 4095, .m = 0 } }", ".div1");

fn clock_config(comptime sysclk: []const u8, comptime em01a: []const u8, comptime pclk_div: []const u8) []const u8 {
    return ".{ .custom = .{ .sysclk = " ++ sysclk ++ ", .em01a = " ++ em01a ++
        ", .em01c = .fsrco, .pclk_div = " ++ pclk_div ++ ", .rhclk_div = .div1 } }";
}

pub const RailOptions = struct {
    sdk_path: ?[]const u8 = null,
    /// Also link the Bluetooth LE link layer, and expose its public API as "btctrl".
    bluetooth: bool = false,
};

/// Link the IEEE 802.15.4 RAIL library and expose its public API as "rail" to
/// the application and to the HAL.
/// The application selects the vectors with microzig_options.hal.radio.
pub fn link_rail_msla(port: Self, zig: *std.Build.Step.Compile, options: RailOptions) void {
    const b = port.chips.efr32mg24b220f1536im48.dep.builder;
    const firmware = zig.root_module;
    const fetch = b.addExecutable(.{
        .name = "fetch_silabs_sdk",
        .root_module = sdk_fetch_module(b),
    });
    const sdk = fetch_sdk_set(b, fetch, "radio", options.sdk_path);

    const libc = b.dependency("foundation_libc", .{
        .target = firmware.resolved_target.?,
        .optimize = firmware.optimize.?,
        .single_threaded = true,
    }).artifact("foundation");

    const config = b.path("src/hal/radio/config");
    const translate = b.addTranslateC(.{
        .root_source_file = b.path("src/hal/radio/api.h"),
        .target = firmware.resolved_target.?,
        .optimize = firmware.optimize.?,
        .link_libc = false,
    });
    translate.addCFlags(&.{ "-mcpu", "cortex_m33" });
    translate.addIncludePath(config);
    translate.addIncludePath(libc.getEmittedIncludeTree());
    firmware.addIncludePath(config);
    firmware.linkLibrary(libc);
    for (rail_include_dirs) |dir| {
        const include = sdk.path(b, dir);
        firmware.addIncludePath(include);
        translate.addIncludePath(include);
    }
    for (rail_defines) |define| {
        const split = std.mem.indexOfScalar(u8, define, '=').?;
        firmware.addCMacro(define[0..split], define[split + 1 ..]);
        translate.defineCMacroRaw(define);
    }
    for (rail_sources) |path|
        firmware.addCSourceFile(.{ .file = sdk.path(b, path), .flags = &.{"-ffreestanding"} });
    firmware.addObjectFile(sdk.path(b, "rail_library/autogen/librail_release/librail_efr32xg24_llvm_release.a"));
    // One module, so that the application and the HAL have the same types.
    const hal = firmware.import_table.get("microzig").?.import_table.get("hal").?;
    const api = translate.createModule();
    firmware.addImport("rail", api);
    hal.addImport("rail", api);

    if (!options.bluetooth) return;
    const bluetooth = fetch_sdk_set(b, fetch, "bluetooth", options.sdk_path);
    const controller = b.addTranslateC(.{
        .root_source_file = b.path("src/hal/radio/btctrl_api.h"),
        .target = firmware.resolved_target.?,
        .optimize = firmware.optimize.?,
        .link_libc = false,
    });
    controller.addCFlags(&.{ "-mcpu", "cortex_m33" });
    controller.addIncludePath(libc.getEmittedIncludeTree());
    controller.addIncludePath(sdk.path(b, platform ++ "common/inc"));
    controller.addIncludePath(bluetooth.path(b, link_layer ++ "inc"));
    firmware.addIncludePath(bluetooth.path(b, "bluetooth_common/inc"));
    firmware.addIncludePath(bluetooth.path(b, link_layer ++ "generated/inc"));
    // The vendor's project generator selects a feature with a macro in the component catalog.
    firmware.addCSourceFile(.{
        .file = bluetooth.path(b, link_layer ++ "generated/src/sli_ll_context_tables.c"),
        .flags = &.{ "-ffreestanding", "-DSL_CATALOG_BLUETOOTH_FEATURE_CONNECTION_PRESENT=1" },
    });
    firmware.addObjectFile(bluetooth.path(b, link_layer ++ "build/llvm/xg24/release/liblinklayer.a"));
    firmware.addObjectFile(bluetooth.path(b, "bluetooth_common/lib/build/llvm/cortex-m33/bgcommon/release/libbgcommon.a"));
    const controller_api = controller.createModule();
    firmware.addImport("btctrl", controller_api);
    hal.addImport("btctrl", controller_api);
}

/// Get one set of the SDK manifest, from Silicon Labs or from the copy at `sdk_path`.
fn fetch_sdk_set(
    b: *std.Build,
    tool: *std.Build.Step.Compile,
    comptime set: []const u8,
    sdk_path: ?[]const u8,
) std.Build.LazyPath {
    const fetch = b.addRunArtifact(tool);
    const sdk = fetch.addOutputDirectoryArg2("sisdk-" ++ set, .{});
    fetch.addArg(set);
    if (sdk_path) |path| {
        const offline: std.Build.LazyPath = .{ .cwd_relative = path };
        fetch.addDirectoryArg2(offline, .{});
        for (@field(@import("tools/fetch_sdk.zig").manifest, set)) |file|
            fetch.addFileInput(offline.path(b, file.path));
    }
    return sdk;
}

fn sdk_fetch_module(b: *std.Build) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("tools/fetch_sdk.zig"),
        .target = b.graph.host,
    });
}

const phys = "rail_library/plugin/sl_rail_util_built_in_phys/";
const pa = "rail_library/plugin/sl_rail_util_pa_conversions/";
const platform = "platform_core/platform/";
const link_layer = "bluetooth_le_controller/";
const rail_sources = [_][]const u8{
    phys ++ "sl_rail_util_built_in_phys.c",
    phys ++ "efr32xg24/sl_rail_ble_config_39MHz.c",
    phys ++ "efr32xg24/sl_rail_ieee802154_config_39MHz.c",
    phys ++ "efr32xg24/sl_rail_rfsense_ook_config_39MHz.c",
    pa ++ "sl_rail_util_pa_conversions.c",
    pa ++ "sl_rail_util_pa_tables.c",
};

const rail_include_dirs = [_][]const u8{
    "rail_library/plugin/sl_rail_util_pa_tables/efr32xg24/config/20dbm",
    platform ++ "service/sl_log/config",
    platform ++ "service/sl_log/inc",
    "rail_library/plugin/sl_rail_util_compatible_pa",
    platform ++ "service/device_manager/inc",
    platform ++ "service/power_manager/inc",
    "rail_library/common",
    "rail_library/chip/efr32/efr32xg2x",
    "rail_library/protocol/ble",
    "rail_library/protocol/ieee802154",
    "rail_library/protocol/zwave",
    "rail_library/protocol/sidewalk",
    pa,
    "rail_library/plugin/sl_rail_util_pa_tables/efr32xg24",
    "rail_library/plugin/sl_rail_util_pa_tables/efr32xg24/config",
    phys ++ "efr32xg24",
    platform ++ "Device/SiliconLabs/EFR32MG24/Include",
    "cmsis/Core/Include",
    platform ++ "common/inc",
    platform ++ "common/config",
    platform ++ "emlib/inc",
    platform ++ "peripheral/inc",
};

const rail_defines = [_][]const u8{
    "EFR32MG24B220F1536IM48=1",
    "SL_COMPONENT_CATALOG_PRESENT=1",
    "SL_RAIL_LIB_MULTIPROTOCOL_SUPPORT=0",
    "SL_RAIL_UTIL_PA_CONFIG_HEADER=\"sl_rail_util_pa_config.h\"",
};
