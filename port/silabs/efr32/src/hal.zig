const microzig = @import("microzig");

pub const RegisterAlias = enum(usize) {
    set = 0x1000,
    clear = 0x2000,
    toggle = 0x3000,
};

/// Write a mask through an atomic alias of a register in a block that provides
/// SET/CLR/TGL windows. See EFR32xG24 Reference Manual §4.2.4.3.
pub inline fn write_alias(register: anytype, alias: RegisterAlias, mask: u32) void {
    const address = @intFromPtr(register) + @backingInt(alias);
    const window: *volatile microzig.mmio.Mmio(u32) = @ptrFromInt(address);
    window.write_raw(mask);
}

/// Build a full register value with zero in every unspecified field.
pub inline fn register_value(register: anytype, fields: anytype) @TypeOf(register.*).underlying_type {
    const Value = @TypeOf(register.*).underlying_type;
    var value: Value = @bitCast(@as(u32, 0));
    inline for (@typeInfo(@TypeOf(fields)).@"struct".field_names) |name| {
        const field = @field(fields, name);
        @field(value, name) = switch (@typeInfo(@TypeOf(field))) {
            .int, .comptime_int => if (@typeInfo(@FieldType(Value, name)) == .@"enum")
                @fromBackingInt(@intCast(field))
            else
                field,
            else => field,
        };
    }
    return value;
}

/// Build a mask from the generated names of single-bit fields.
pub inline fn field_mask(register: anytype, comptime names: []const []const u8) u32 {
    const Value = @TypeOf(register.*).underlying_type;
    return comptime blk: {
        var mask: u32 = 0;
        for (names) |name| {
            if (@bitSizeOf(@FieldType(Value, name)) != 1)
                @compileError("Expected a single-bit field: " ++ name);
            mask |= @as(u32, 1) << @bitOffsetOf(Value, name);
        }
        break :blk mask;
    };
}

pub inline fn write_alias_bits(register: anytype, alias: RegisterAlias, comptime names: []const []const u8) void {
    write_alias(register, alias, field_mask(register, names));
}

pub const clocks = @import("hal/clocks.zig");
pub const security = @import("hal/security.zig");
pub const power = @import("hal/power.zig");
pub const drivers = @import("hal/drivers.zig");
pub const time = @import("hal/time.zig");
pub const ownership = @import("hal/ownership.zig");
pub const atomic = @import("hal/atomic.zig");

pub const ble = @import("hal/radio/ble.zig");
pub const radio = @import("hal/radio/platform.zig");

/// The IEEE 802.15.4 driver on RAIL, for `drivers.base.IEEE802154_Radio`. It
/// needs `HAL_Options.radio` and the library (`link_rail_msla` in the port's
/// build.zig). See docs/design/efr32-ieee802154.md.
pub const ieee802154 = struct {
    const driver = @import("hal/radio/ieee802154.zig");

    /// Factory EUI-64 in network order (EFR32xG24 RM §§6.4.2.13–14).
    pub fn eui64() [8]u8 {
        const mem = @import("std").mem;
        const info = microzig.chip.peripherals.DEVINFO;
        var address: [8]u8 = undefined;
        mem.writeInt(u32, address[0..4], info.EUI64H.raw, .big);
        mem.writeInt(u32, address[4..8], info.EUI64L.raw, .big);
        return address;
    }

    pub const Config = driver.Config;

    pub fn Radio(comptime config: Config) type {
        if (options.bluetooth != null) @compileError("Bluetooth and IEEE 802.15.4 cannot share RAIL");
        if (options.radio == null) @compileError("The IEEE 802.15.4 driver needs HAL_Options.radio");
        if (options.ieee802154_enhanced and !ownership.claimed(options.claims, .RADIOAES))
            @compileError("HAL_Options.ieee802154_enhanced needs radioaes.resources() in the HAL option `claims`");
        return driver.Radio(microzig.drivers, radio.rail.calls(options.ieee802154_enhanced), options.ieee802154_enhanced, config);
    }
};

pub const BoardOptions = struct {
    clock: clocks.Config = .hfxo_dpll_78mhz,
    low_frequency: clocks.LfSource = .lfrco,
    supply: power.Supply = .external_dvdd,
    hfxo_hz: u32 = 39_000_000,
    hfxo_tuning: u8 = 60,
    lfxo_tuning: u7 = 0,
    lfxo_gain: u2 = 1,
};

pub const HAL_Options = struct {
    clock: ?clocks.Config = null,
    low_frequency: ?clocks.LfSource = null,
    time_base: clocks.TimeBase = .timer1,
    em2_debug: bool = false,
    low_power: ?power.Options = null,
    radio: ?radio.Options = null,
    bluetooth: ?ble.Options = null,
    /// Include enhanced IEEE 802.15.4 MAC support in the radio's driver. It
    /// encrypts on RADIOAES, so `claims` has to hold `radioaes.resources()`.
    ieee802154_enhanced: bool = false,
    /// Use driver resource functions to declare instances and pins before clocks resolve.
    claims: []const ownership.Claim = &.{},
    /// Release the default USB serial reservation when the application provides
    /// its own console claim or can leave the board UART idle while in use.
    reserve_board_console: bool = true,
};

pub const options = microzig.options.hal;
pub const board_options: BoardOptions = if (microzig.config.has_board)
    microzig.board.options
else
    .{};

pub const default_interrupts: microzig.InterruptOptions = blk: {
    if (options.low_power != null) power.validate_interrupts(microzig.options.interrupts);
    var vectors: microzig.InterruptOptions = .{
        .SMU_SECURE = .{ .c = security.fault },
        .TIMER1 = if (options.time_base == .timer1) .{ .c = time.interrupt } else null,
    };
    if (options.bluetooth) |config| {
        const settings = options.radio orelse @compileError("Bluetooth needs HAL_Options.radio");
        radio.require_crystal_time();
        if (settings.priority == .lowest) @compileError("Bluetooth needs a lower priority for SW0");
        if (!ownership.claimed(options.claims, .SEMAILBOX)) @compileError("Bluetooth needs se.resources() in claims");
        if (!ownership.claimed(options.claims, .RADIOAES)) @compileError("Bluetooth needs radioaes.resources() in claims");
        if (options.ieee802154_enhanced) @compileError("Bluetooth and IEEE 802.15.4 cannot share RAIL");
        if (microzig.options.interrupts.SW0 != null) @compileError("Interrupt SW0 belongs to Bluetooth");
        if (config.max_power_dbm < -20 or config.max_power_dbm > 10)
            @compileError("Bluetooth max_power_dbm must be in -20...10");
        if (config.buffer_memory < ble.min_buffer_memory)
            @compileError("Bluetooth buffer_memory must be at least 4096");
        if (config.heap_size < @as(u64, config.buffer_memory) + ble.min_heap_margin)
            @compileError("Bluetooth heap_size must exceed buffer_memory by at least 1024");
        ble.export_functions();
        vectors.SW0 = .{ .c = ble.sw0 };
    }
    if (options.radio) |config| radio.install_vectors(&vectors, config);
    break :blk vectors;
};

extern const _vector_table: u8;

pub fn early_core_init() void {
    const arm = microzig.cpu;
    arm.interrupt.disable_interrupts();
    stop_systick();
    for (0..3) |bank| {
        arm.peripherals.nvic.ICER[bank] = 0xffff_ffff;
        arm.peripherals.nvic.ICPR[bank] = 0xffff_ffff;
    }
    // The core has already installed the vector table of a RAM image.
    if (!arm.using_ram_vector_table and !microzig.config.ram_image) arm.peripherals.scb.VTOR = @intFromPtr(&_vector_table);
    arm.enable_fpu();
    clocks.start_cycle_counter();
}

pub inline fn stop_systick() void {
    const peripherals = microzig.cpu.peripherals;
    peripherals.systick.CTRL.write(.{ .ENABLE = 0, .TICKINT = 0, .CLKSOURCE = 0, .COUNTFLAG = 0 });
    const icsr = &peripherals.scb.ICSR;
    icsr.write(register_value(icsr, .{ .PENDSTCLR = 1 }));
}

pub const console_claim: ?ownership.Claim = if (microzig.config.has_board and options.reserve_board_console and @hasDecl(microzig.board, "console_claim"))
    microzig.board.console_claim
else
    null;

pub const radio_claim: ?ownership.Claim = if (microzig.config.has_board and options.radio != null and @hasDecl(microzig.board, "radio_claim"))
    microzig.board.radio_claim
else
    null;

pub const claims = options.claims ++
    (if (console_claim) |claim| &[_]ownership.Claim{claim} else &[_]ownership.Claim{}) ++
    (if (radio_claim) |claim| &[_]ownership.Claim{claim} else &[_]ownership.Claim{}) ++
    (if (options.low_power != null) &[_]ownership.Claim{power.claim()} else &[_]ownership.Claim{});

pub fn init() void {
    comptime ownership.validate(options.time_base, null, null, claims);
    early_core_init();
    const cause = power.read_reset_cause();
    power.ensure_reset(cause);
    security.init();
    clocks.open_startup_gates();
    power.init_voltage();
    clocks.select_fsrco();
    power.init(cause, options.em2_debug, board_options.supply);
    clocks.init_high_frequency();
    clocks.init_low_frequency();
    if (options.time_base == .timer1) time.init();
    if (options.low_power != null) power.init_sleep();
    if (options.radio) |settings| radio.init(settings);
    security.check();
    microzig.cpu.interrupt.enable_interrupts();
}

pub const gpio = @import("hal/gpio.zig");
pub const uart = @import("hal/uart.zig");
pub const uart_buffered = @import("hal/uart_buffered.zig");
pub const uart_dma = @import("hal/uart_dma.zig");
pub const spi = @import("hal/spi.zig");
pub const timer = @import("hal/timer.zig");
pub const adc = @import("hal/adc.zig");
pub const i2c = @import("hal/i2c.zig");
pub const watchdog = @import("hal/watchdog.zig");
pub const flash = @import("hal/flash.zig");
pub const se = @import("hal/se.zig");
pub const sha256 = @import("hal/sha256.zig");
pub const radioaes = @import("hal/radioaes.zig");
pub const smp_crypto = @import("hal/smp_crypto.zig");
