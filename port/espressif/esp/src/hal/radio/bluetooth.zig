//! ESP32-C6 boot-lifetime BLE controller.
const controller = @import("ble/controller.zig");
const Chip = @import("ble/esp32_c6.zig").Chip;
const radio = @import("../radio.zig");

const Core = controller.Core(Chip);
pub const Controller = Core.Controller;
pub const Error = Core.Error;
pub const interrupt_handler = Core.interrupt_handler;
pub const Packet = controller.Packet;
pub const PacketKind = controller.PacketKind;
pub const host = controller.host;
pub const SecurityProvider = controller.SecurityProvider;

test "BLE-only task ABI removes a timed waiter and reclaims the task" {
    try Core.test_scheduler();
}

test "BLE-only task publication, external delete and self-delete preserve ownership" {
    try Core.test_task_lifetime();
}

test "BLE-only allocation and interrupt callbacks report ABI failures" {
    try Core.test_callback_errors();
}

test "BLE ExtFuncs malloc returns null and sets the record" {
    try Core.test_malloc_record();
}

test "BLE ExtFuncs task create records the hook's return address" {
    try Core.test_task_create_record();
}

test "BLE controller reports HCI loss before the receiver runs and wakes a blocked receiver" {
    try Core.test_hci_loss();
}

test "BLE controller admission by phase and context" {
    try Core.test_admission({});
}

test "BLE-only residency rejection preserves the existing radio owner and leaves start retryable" {
    try Core.test_effective_allocator(radio);
}
