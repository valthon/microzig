//! Access to functions and data in the RP2XXX bootrom.
//!
//! The Bootrom contains a number of public functions that provide useful
//! functionality that might be needed in the absence of any other code on the
//! device, as well as highly optimized versions of certain key functionality
//! that would otherwise have to take up space in most user binaries.

const std = @import("std");
const builtin = @import("builtin");
const compatibility = @import("compatibility.zig");
const chip = compatibility.chip;

// The host reboot test substitutes the ROM table, which is absent on the host.
const host_rom_test = builtin.os.tag != .freestanding and @hasDecl(@import("root"), "rom_test");

/// Returns the ROM version number.
pub inline fn get_version_number() u8 {
    if (host_rom_test) return @import("root").rom_test.version;
    const VERSION_NUMBER: *const u8 = @ptrFromInt(0x0000_0013);
    return VERSION_NUMBER.*;
}

pub const lookup_data = chip_specific.lookup_data;
pub const lookup_function = if (host_rom_test) @import("root").rom_test.lookup_function else chip_specific.lookup_function;

pub fn lookup_and_cache_data(comptime code: Data) ?*const anyopaque {
    const S = struct {
        const _code = code;
        var data: ?*const anyopaque = null;
    };

    if (S.data == null) S.data = lookup_data(code);
    return S.data;
}

pub fn lookup_and_cache_function(comptime code: Function) ?*const anyopaque {
    const S = struct {
        const _code = code;
        var f: ?*const anyopaque = null;
    };

    if (S.f == null) S.f = lookup_function(code);
    return S.f;
}

pub const Data = chip_specific.Data;
pub const Function = chip_specific.Function;

pub const signatures = chip_specific.signatures;

pub const chip_specific = switch (chip) {
    .RP2040 => @import("rom/rp2040.zig"),
    .RP2350 => @import("rom/rp2350.zig"),
};

// ++++++++++++++++++++++++++++++++++++++++++++++++++++++++++
// Fast Bit Counting / Manipulation Functions (Datasheet p. 135)
// ++++++++++++++++++++++++++++++++++++++++++++++++++++++++++

/// Counts the number of 1 ones in the binary representation of x.
pub fn popcount32(x: u32) u32 {
    switch (chip) {
        .RP2040 => {
            const f: *const signatures.popcount32 = @ptrCast(@alignCast(lookup_and_cache_function(.popcount32)));
            return f(x);
        },
        // RP2350, supports fast assembly version
        .RP2350 => return @popCount(x),
    }
}

/// Reverses the bits of x.
pub fn reverse32(x: u32) u32 {
    switch (chip) {
        .RP2040 => {
            const f: *const signatures.reverse32 = @ptrCast(@alignCast(lookup_and_cache_function(.reverse32)));
            return f(x);
        },
        // RP2350, supports fast assembly version
        .RP2350 => return @bitReverse(x),
    }
}

/// Returns the number of consecutive high order 0 bits of x.
pub fn clz32(x: u32) u32 {
    switch (chip) {
        .RP2040 => {
            const f: *const signatures.clz32 = @ptrCast(@alignCast(lookup_and_cache_function(.clz32)));
            return f(x);
        },
        // RP2350, supports fast assembly version
        .RP2350 => return @clz(x),
    }
}

/// Returns the number of consecutive low order 0 bits of x.
pub fn ctz32(x: u32) u32 {
    switch (chip) {
        .RP2040 => {
            const f: *const signatures.ctz32 = @ptrCast(@alignCast(lookup_and_cache_function(.ctz32)));
            return f(x);
        },
        // RP2350, supports fast assembly version
        .RP2350 => return @ctz(x),
    }
}

// ++++++++++++++++++++++++++++++++++++++++++++++++++++++++++
// Fast Bulk Memory Fill / Copy Functions (Datasheet p. 136)
// ++++++++++++++++++++++++++++++++++++++++++++++++++++++++++

/// Sets all bytes of dest to the value c and returns ptr.
pub fn memset(dest: []u8, c: u8) []u8 {
    switch (chip) {
        .RP2040 => {
            const f: *const signatures.memset = @ptrCast(@alignCast(lookup_and_cache_function(.memset)));
            return f(dest.ptr, c, dest.len)[0..dest.len];
        },
        .RP2350 => {
            @memset(dest, c);
            return dest;
        },
    }
}

/// Copies bytes from src to dest (must have the same length).
pub fn memcpy(dest: []u8, src: []const u8) []u8 {
    std.debug.assert(dest.len == src.len);
    switch (chip) {
        .RP2040 => {
            const f: *const signatures.memcpy = @ptrCast(@alignCast(lookup_and_cache_function(.memcpy)));
            return f(dest.ptr, src.ptr, dest.len)[0..dest.len];
        },
        .RP2350 => {
            @memcpy(dest, src);
            return dest;
        },
    }
}

// ++++++++++++++++++++++++++++++++++++++++++++++++++++++++++
// Flash Access Functions (Datasheet p. 137)
// ++++++++++++++++++++++++++++++++++++++++++++++++++++++++++

// NOTE: inline these because they are used in the flash hal which has has
// functions that *must* be in ram

/// Restore all QSPI pad controls to their default state, and connect the SSI to
/// the QSPI pads
pub inline fn connect_internal_flash() void {
    const f: *const signatures.connect_internal_flash = @ptrCast(@alignCast(lookup_function(.connect_internal_flash)));
    f();
}

/// Configure the SSI to generate a standard 03h serial read command, with 24
/// address bits, upon each XIP access. This is a very slow XIP configuration,
/// but is very widely supported. The debugger calls this function after
/// performing a flash erase/programming operation, so that the
/// freshly-programmed code and data is visible to the debug host, without
/// having to know exactly what kind of flash device is connected.
pub inline fn flash_enter_cmd_xip() void {
    const f: *const signatures.flash_enter_cmd_xip = @ptrCast(@alignCast(lookup_function(.flash_enter_cmd_xip)));
    f();
}

/// First set up the SSI for serial-mode operations, then issue the fixed XIP
/// exit sequence described in Section 2.8.1.2. Note that the bootrom code uses
/// the IO forcing logic to drive the CS pin, which must be cleared before
/// returning the SSI to XIP mode (e.g. by a call to _flash_flush_cache). This
/// function configures the SSI with a fixed SCK clock divisor of /6.
pub inline fn flash_exit_xip() void {
    const f: *const signatures.flash_exit_xip = @ptrCast(@alignCast(lookup_function(.flash_exit_xip)));
    f();
}

/// This is the method that is entered by core 1 on reset to wait to be launched by core 0.
/// There are few cases where you should call this method (resetting core 1 is much better).
/// This method does not return and should only ever be called on core 1.
pub inline fn flash_flush_cache() void {
    const f: *const signatures.flash_flush_cache = @ptrCast(@alignCast(lookup_function(.flash_flush_cache)));
    f();
}

/// Erase a count bytes, starting at addr (offset from start of flash).
/// Optionally, pass a block erase command e.g. D8h block erase, and the size of
/// the block erased by this command — this function will use the larger block
/// erase where possible, for much higher erase speed. addr must be aligned to a
/// 4096-byte sector, and count must be a multiple of 4096 bytes.
pub inline fn flash_range_erase(addr: u32, count: usize, block_size: u32, block_cmd: u8) void {
    const f: *const signatures.flash_range_erase = @ptrCast(@alignCast(lookup_function(.flash_range_erase)));
    f(addr, count, block_size, block_cmd);
}

/// Program data to a range of flash addresses starting at addr (offset from the
/// start of flash) and count bytes in size. addr must be aligned to a 256-byte
/// boundary, and the length of data must be a multiple of 256.
pub inline fn flash_range_program(addr: u32, data: []const u8) void {
    const f: *const signatures.flash_range_program = @ptrCast(@alignCast(lookup_function(.flash_range_program)));
    f(addr, data.ptr, data.len);
}

/// Reset to USB bootloader with the ROM defaults.
pub fn reset_to_usb_boot() void {
    reset_to_usb_boot_with_options(0, 0);
}

/// Reset to BOOTSEL with an optional one-bit activity GPIO mask and a USB interface disable mask.
pub fn reset_to_usb_boot_with_options(activity_pin_mask: u32, interface_disable_mask: u32) noreturn {
    // Preserve the RP2040 ROM's mask API.
    if (chip == .RP2040) {
        // RP2040 datasheet §2.8.3.1.5, _reset_to_usb_boot.
        const f: *const signatures.reset_to_usb_boot = @ptrCast(@alignCast(lookup_function(.reset_to_usb_boot)));
        f(activity_pin_mask, interface_disable_mask);
    }
    const gpio: ?u6 = if (activity_pin_mask == 0) null else @intCast(@ctz(activity_pin_mask));
    reset_to_usb_boot_with_gpio(gpio, interface_disable_mask, false);
}

/// Number of user GPIOs available for the BOOTSEL activity LED.
pub fn bootsel_gpio_count() u6 {
    // RP2040 datasheet §1.4.3 and RP2350 datasheet §3.1.3.
    return if (chip == .RP2040 or rp2350_is_qfn60()) 30 else 48;
}

/// Reset to BOOTSEL with an optional user GPIO number and a USB interface disable mask.
/// RP2350 supports active-low output. RP2040 uses the ROM's default polarity.
pub fn reset_to_usb_boot_with_gpio(activity_gpio: ?u6, interface_disable_mask: u32, active_low: bool) noreturn {
    if (activity_gpio) |pin| {
        if (pin >= bootsel_gpio_count()) @panic("BOOTSEL activity GPIO is absent on this package");
    }
    switch (chip) {
        .RP2040 => reset_to_usb_boot_with_options(
            if (activity_gpio) |pin| @as(u32, 1) << @as(u5, @intCast(pin)) else 0,
            interface_disable_mask,
        ),
        .RP2350 => {
            const flags = rp2350_bootsel_flags(activity_gpio, compatibility.arch, rp2350_is_qfn60(), get_version_number());
            const riscv_disabled = flags & reboot_to_riscv != 0 and rp2350_riscv_disabled(@ptrCast(@alignCast(lookup_function(.get_sys_info))));
            const rc = rp2350_bootsel(lookup_reboot(), flags, activity_gpio, interface_disable_mask, active_low, riscv_disabled);
            std.debug.panic("ROM BOOTSEL reboot returned {d}", .{rc});
        },
    }
}

fn rp2350_is_qfn60() bool {
    // RP2350 datasheet §12.15.1.2, SYSINFO.PACKAGE_SEL.
    const sysinfo = @import("microzig").chip.peripherals.SYSINFO;
    return sysinfo.PACKAGE_SEL.read().PACKAGE_SEL == 1;
}

/// Request a watchdog reboot into the normal flash boot path.
pub fn reset_to_flash() noreturn {
    switch (chip) {
        .RP2040 => {
            const peripherals = @import("microzig").chip.peripherals;
            trigger_rp2040_flash_reset(peripherals.WATCHDOG, @import("hw.zig").set_alias(&peripherals.PSM.WDSEL));
            while (true) {}
        },
        .RP2350 => {
            // RP2350 datasheet §5.4.8.24, REBOOT_TYPE_NORMAL with NO_RETURN_ON_SUCCESS.
            const rc = lookup_reboot()(0x0100, 10, 0, 0);
            std.debug.panic("ROM flash reboot returned {d}", .{rc});
        },
    }
}

fn trigger_rp2040_flash_reset(watchdog: anytype, wdsel_set: anytype) void {
    // RP2040 datasheet §4.7, WATCHDOG CTRL. Stop the application watchdog before
    // changing reset domains or boot state, as in Pico SDK's watchdog_reboot.
    var control: @TypeOf(watchdog.CTRL).underlying_type = .{
        .TIME = 0,
        .PAUSE_JTAG = 0,
        .PAUSE_DBG0 = 0,
        .PAUSE_DBG1 = 0,
        .ENABLE = 0,
        .TRIGGER = 0,
    };
    watchdog.CTRL.write(control);

    // RP2040 datasheet §2.13.3, PSM WDSEL. Select the same reset domains
    // as the Pico SDK watchdog reboot. TRIGGER needs no countdown.
    wdsel_set.write(.{
        .ROSC = 0,
        .XOSC = 0,
        .CLOCKS = 1,
        .RESETS = 1,
        .BUSFABRIC = 1,
        .ROM = 1,
        .SRAM0 = 1,
        .SRAM1 = 1,
        .SRAM2 = 1,
        .SRAM3 = 1,
        .SRAM4 = 1,
        .SRAM5 = 1,
        .XIP = 1,
        .VREG_AND_CHIP_RESET = 1,
        .SIO = 1,
        .PROC0 = 1,
        .PROC1 = 1,
    });

    // RP2040 datasheet §2.8.1.1–2.8.1.2: zero SCRATCH4 selects the normal boot path.
    watchdog.SCRATCH4.write_raw(0);
    control.TRIGGER = 1;
    watchdog.CTRL.write(control);
}

const Rp2350Reboot = @import("rom/rp2350.zig").signatures.reboot;
const Rp2350GetSysInfo = @import("rom/rp2350.zig").signatures.get_sys_info;
const reboot_to_riscv: u32 = 0x0020;

fn lookup_reboot() *const Rp2350Reboot {
    return @ptrCast(@alignCast(lookup_function(.reboot)));
}

fn rp2350_bootsel_flags(activity_gpio: ?u6, arch: compatibility.Arch, qfn60: bool, rom_version: u8) u32 {
    const reboot_type_bootsel = 0x0002;
    // RP2350 datasheet Appendix E, RP2350-E3. Like Pico SDK's
    // rom_reset_usb_boot, use RISC-V BOOTSEL for the LED on Arm QFN60 A2.
    if (activity_gpio != null and arch == .arm and qfn60 and rom_version == 2)
        return reboot_type_bootsel | reboot_to_riscv;
    return reboot_type_bootsel;
}

fn rp2350_riscv_disabled(get_info: ?*const Rp2350GetSysInfo) bool {
    const get = get_info orelse return false;
    // RP2350 datasheet §5.4.8.17 exposes OTP.CRITICAL through ROM, including
    // for Non-secure callers. If the query fails, let reboot check availability.
    const sys_info_critical = 0x0002;
    var info: [2]u32 = undefined;
    if (get(&info, info.len, sys_info_critical) != info.len or info[0] != sys_info_critical)
        return false;

    // RP2350 datasheet §3.9 and §13.9, OTP.CRITICAL.
    const riscv_disable = 1 << 17;
    const secure_boot_enable = 1 << 0;
    return info[1] & (riscv_disable | secure_boot_enable) != 0;
}

fn rp2350_bootsel(
    reboot: *const Rp2350Reboot,
    flags: u32,
    activity_gpio: ?u6,
    interface_disable_mask: u32,
    active_low: bool,
    riscv_disabled: bool,
) i32 {
    // RP2350 datasheet §5.4.8.24: p0 is flags, p1 is the activity GPIO number.
    const no_return_on_success = 0x0100;
    const interfaces = interface_disable_mask & 0x03;
    const switch_to_riscv = flags & reboot_to_riscv != 0;
    if (!switch_to_riscv or !riscv_disabled) {
        const gpio_pin_specified = 0x20;
        const gpio_pin_active_low = 0x10;
        const activity_flags: u32 = if (activity_gpio != null)
            gpio_pin_specified | (if (active_low) @as(u32, gpio_pin_active_low) else 0)
        else
            0;
        const p0 = interfaces | activity_flags;
        const rc = reboot(flags | no_return_on_success, 10, p0, activity_gpio orelse 0);
        // RP2350 datasheet §§5.4.3, 5.4.8.24: an unsupported architecture
        // returns BOOTROM_ERROR_INVALID_STATE before initiating the reboot.
        const invalid_state = -12;
        if (!switch_to_riscv or rc != invalid_state) return rc;
    }
    // Stay on Arm and omit the LED affected by RP2350-E3.
    return reboot((flags & ~reboot_to_riscv) | no_return_on_success, 10, interfaces, 0);
}

pub fn get_sys_info(out_buffer: [*]u32, out_buffer_word_size: u32, flags: u32) void {
    switch (chip) {
        .RP2040 => @compileError("not supported on this chip"),
        .RP2350 => {
            const f: *const signatures.get_sys_info = @ptrCast(@alignCast(lookup_function(.get_sys_info)));
            const rc = f(out_buffer, out_buffer_word_size, flags);
            std.debug.assert(rc == 4);
        },
    }
}

pub fn get_board_id() [8]u8 {
    var out: [9]u32 = @splat(0);
    get_sys_info(&out, out.len, 0x001);
    var buf: [8]u8 = undefined;
    for (std.mem.asBytes(out[2..])[0..8], 1..) |b, i| {
        buf[8 - i] = b;
    }
    return buf;
}
