pub const magic: u32 = 0x1942350;
pub const Mailbox = extern struct {
    magic: u32,
    case: u32,
    status: u32,
    detail: [64]u8,
    cpacr: u32,
    nsacr: u32,
};
pub const mailbox: *volatile Mailbox = @ptrFromInt(0x2007f000);
