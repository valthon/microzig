const common = @import("imu_common.zig");
const microzig = @import("microzig");
pub const batch = common.batch;
pub const Stream = common.Stream;
pub const Bus = common.Bus;
pub const bus = common.bus;
pub const scl_hz = common.scl_hz;
pub const microzig_options = common.microzig_options;
pub const panic = common.panic;
pub const std_options = common.std_options;
pub const init = common.init;
pub const setup_bus = common.setup_bus;
pub const int_pin = common.int_pin;
pub const enable_irq = common.enable_irq;
pub const disable_irq = common.disable_irq;
pub const notify = common.notify;
pub const start_wake_timer = common.start_wake_timer;
pub const stop_wake_timer = common.stop_wake_timer;
pub const timer_interrupt = common.timer_interrupt;
pub const wait = common.wait;
pub const main = common.main;
comptime {
    if (@This() == @import("root")) _ = microzig.export_startup();
}
