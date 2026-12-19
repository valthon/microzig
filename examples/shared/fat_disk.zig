//! FatFs drive zero for foreground-only firmware. FatFs passes a drive
//! number to its C callbacks, so the mount owns one stationary disk handle.
const std = @import("std");
const BlockDevice = @import("microzig").drivers.base.BlockDevice;
const ff = @import("fatfs");

pub const Disk = struct {
    device: BlockDevice,
    last_error: ?BlockDevice.Error = null,

    pub fn attach(self: *Disk) error{DriveInUse}!void {
        if (drive != null) return error.DriveInUse;
        drive = self;
    }

    /// Unmount and close all open files before releasing the drive.
    pub fn detach(self: *Disk) void {
        if (drive == self) drive = null;
    }

    fn fail(self: *Disk, err: BlockDevice.Error) ff.DRESULT {
        self.last_error = err;
        return switch (err) {
            error.NotInitialized, error.CardRemoved, error.PinRouteChanged => ff.RES_NOTRDY,
            error.InvalidBlock, error.InvalidBuffer => ff.RES_PARERR,
            else => ff.RES_ERROR,
        };
    }
};

var drive: ?*Disk = null;

fn get_drive(pdrv: ff.BYTE) ?*Disk {
    return if (pdrv == 0) drive else null;
}

export fn disk_initialize(pdrv: ff.BYTE) ff.DSTATUS {
    return disk_status(pdrv);
}

export fn disk_status(pdrv: ff.BYTE) ff.DSTATUS {
    const disk = get_drive(pdrv) orelse return ff.STA_NOINIT;
    _ = disk.device.block_count() catch |err| {
        disk.last_error = err;
        return ff.STA_NOINIT;
    };
    return 0;
}

fn byte_count(count: ff.UINT) ?usize {
    if (count == 0) return null;
    return std.math.mul(usize, count, BlockDevice.block_size) catch null;
}

export fn disk_read(pdrv: ff.BYTE, buff: [*c]ff.BYTE, sector: ff.LBA_t, count: ff.UINT) ff.DRESULT {
    const disk = get_drive(pdrv) orelse return ff.RES_NOTRDY;
    const bytes = byte_count(count) orelse return ff.RES_PARERR;
    if (buff == null) return ff.RES_PARERR;
    disk.device.read_blocks(sector, buff[0..bytes]) catch |err| return disk.fail(err);
    return ff.RES_OK;
}

export fn disk_write(pdrv: ff.BYTE, buff: [*c]const ff.BYTE, sector: ff.LBA_t, count: ff.UINT) ff.DRESULT {
    const disk = get_drive(pdrv) orelse return ff.RES_NOTRDY;
    const bytes = byte_count(count) orelse return ff.RES_PARERR;
    if (buff == null) return ff.RES_PARERR;
    disk.device.write_blocks(sector, buff[0..bytes]) catch |err| return disk.fail(err);
    return ff.RES_OK;
}

export fn disk_ioctl(pdrv: ff.BYTE, cmd: ff.BYTE, buff: ?*anyopaque) ff.DRESULT {
    const disk = get_drive(pdrv) orelse return ff.RES_NOTRDY;
    if (cmd == ff.CTRL_SYNC) {
        disk.device.sync() catch |err| return disk.fail(err);
        return ff.RES_OK;
    }
    const out = buff orelse return ff.RES_PARERR;
    const blocks = disk.device.block_count() catch |err| return disk.fail(err);
    switch (cmd) {
        ff.GET_SECTOR_COUNT => {
            const value = std.math.cast(ff.LBA_t, blocks) orelse return ff.RES_PARERR;
            @as(*align(1) ff.LBA_t, @ptrCast(out)).* = value;
        },
        ff.GET_SECTOR_SIZE => @as(*align(1) ff.WORD, @ptrCast(out)).* = BlockDevice.block_size,
        ff.GET_BLOCK_SIZE => @as(*align(1) ff.DWORD, @ptrCast(out)).* = 1,
        else => return ff.RES_PARERR,
    }
    return ff.RES_OK;
}
