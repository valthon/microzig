//! What host tests of the adapters need of microzig.
pub const core = struct {
    pub const usb = @import("core").core.usb;
};
pub const drivers = @import("drivers");
