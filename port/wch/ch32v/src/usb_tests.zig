test {
    // The USB HAL tests live beside each HAL.
    _ = @import("hals/irq_share.zig");
    _ = @import("hals/usb_detach.zig");
    _ = @import("hals/usbd.zig");
    _ = @import("hals/usbfs.zig");
    _ = @import("hals/usbhs.zig");
}
