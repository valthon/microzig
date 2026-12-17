//! Synchronous access to a medium organized into 512-byte logical blocks.
//! Keep the borrowed context stationary. Serialize calls in the owning context.

pub const block_size = 512;

pub const Error = error{
    Busy,
    NotInitialized,
    InvalidBlock,
    InvalidBuffer,
    Timeout,
    IoError,
    CardRemoved,
    PinRouteChanged,
};

pub const VTable = struct {
    read_blocks: *const fn (*anyopaque, u64, []u8) Error!void,
    write_blocks: *const fn (*anyopaque, u64, []const u8) Error!void,
    sync: *const fn (*anyopaque) Error!void,
    block_count: *const fn (*anyopaque) Error!u64,
};

const BlockDevice = @This();
ptr: *anyopaque,
vtable: *const VTable,

/// Buffers may have any alignment. Their length must be a multiple of block_size.
/// An empty request may start at block_count(). An error can leave part of buf modified.
pub fn read_blocks(self: BlockDevice, first: u64, buf: []u8) Error!void {
    return self.vtable.read_blocks(self.ptr, first, buf);
}

/// Success means the medium accepted every block. An error can leave blocks written.
pub fn write_blocks(self: BlockDevice, first: u64, buf: []const u8) Error!void {
    return self.vtable.write_blocks(self.ptr, first, buf);
}

/// Wait for accepted writes to be durable.
pub fn sync(self: BlockDevice) Error!void {
    return self.vtable.sync(self.ptr);
}

pub fn block_count(self: BlockDevice) Error!u64 {
    return self.vtable.block_count(self.ptr);
}
