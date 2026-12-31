const compatibility = @import("../compatibility.zig");
const microzig = @import("microzig");
const selection = @import("radios.zig");

pub const blobs = if (microzig.options.hal.radio.radios.ble)
    unavailable_with_ble("blobs")
else
    @import("esp32_h2_blobs.zig");
pub const PhyState = @import("phy_modems.zig").State;
pub const ClockUsers = @import("shared_clocks.zig").Users;

pub const Options = struct {
    radios: selection.Radios = .{ .wifi = false },
    /// See the C3/C6 `radio.Options.fail_stop_on_allocation_failure`.
    fail_stop_on_allocation_failure: bool = false,
    /// See the C3/C6 `radio.Options.ble_controller_p256`.
    ble_controller_p256: bool = false,
};

pub const wifi = unsupported("wifi");
pub const espnow = unsupported("espnow");
pub const bluetooth = if (microzig.options.hal.radio.radios.ble) @import("esp32_h2_bluetooth.zig") else unsupported("bluetooth");
/// Use this in microzig_options.interrupts to avoid reading those options
/// while they are being constructed. The controller still requires BLE.
pub const ble_interrupt_handler = @import("esp32_h2_bluetooth.zig").interrupt_handler;
pub const ieee802154 = unsupported("ieee802154");

pub const Radios = unsupported("Radios");
pub const coex_enabled = unsupported("coex_enabled");
pub const InitError = unsupported("InitError");
pub const SharedHeap = unsupported("SharedHeap");
pub const AttachError = unsupported("AttachError");
pub const attach_shared_heap = unsupported("attach_shared_heap");
pub const init = unsupported("init");
pub const deinit = unsupported("deinit");
pub const coex_semaphore_stats = unsupported("coex_semaphore_stats");
pub const read_mac = unsupported("read_mac");
pub const interrupt_handler = unsupported("interrupt_handler");

/// The radio heap exhaustion record: failed allocations through the image's
/// recording route (the shared heap, the single-radio callback allocator
/// and the BLE NPL allocator), with the last failure's size and the return
/// address its allocator received. Safe from task or ISR context, and with
/// the flash cache off: it runs from RAM.
pub fn heap_exhaustion() linksection(".ram_text") @import("heap_record.zig").Snapshot {
    return @import("heap_record.zig").snapshot();
}

/// A bench root's `esp_radio_heap_fault` names the one allocation site it
/// fails (docs/design/esp-radio.md, "Test plan").
pub const HeapFaultSite = @import("heap_record.zig").FaultSite;

fn unsupported(comptime name: []const u8) type {
    compatibility.require_not_esp32_h2("hal.radio." ++ name);
    return void;
}

fn unavailable_with_ble(comptime name: []const u8) type {
    @compileError("hal.radio." ++ name ++ " is unavailable in ESP32-H2 BLE images");
}

/// Apply H2's common PHY, baseband and coexistence gates. The caller owns
/// the reference counts and serializes their updates with these writes.
/// Gates specific to one MAC belong to the respective radio driver.
///
/// ESP-IDF v6.1.1 esp_hw_support/modem/port/esp32h2/modem_clock_impl.c,
/// hal/esp32h2/modem_clock_hal.c and esp_hal_regi2c/esp32h2/include/hal/regi2c_ctrl_ll.h.
pub fn apply_shared_clocks(users: ClockUsers, phy_active: bool) void {
    if (microzig.options.hal.radio.radios.ble)
        @compileError("hal.radio.apply_shared_clocks is unavailable in ESP32-H2 BLE images");
    @import("esp32_h2_clock_gates.zig").apply(users, phy_active);
}
