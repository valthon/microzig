const hal = @import("microzig").hal;

test "nRF52832 application tests use the target HAL" {
    comptime if (hal.compatibility.chip != .nrf52) @compileError("expected nRF52832 in the application test");
    const pin = hal.gpio.num(0, 17);
    pin.set_direction(.out);
    hal.power.wait_for_interrupt();
    _ = hal.drivers.SPI_Device.init(hal.spim.num(0), .{ .pin = pin });
}
