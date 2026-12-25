//! One AES-128 block operation on RADIOAES for the ACK trial, as a cipher for
//! `drivers/src/ieee802154/ccm.zig`. The reference manual lists the registers
//! only. Descriptor tags, the leading mask descriptor and the clock gates
//! follow the SDK's Zlib sources: sli_protocol_crypto_radioaes.c
//! (sli_aes_crypt_ecb_radio) and sli_radioaes_management.c.
const mz = @import("microzig");
const p = mz.chip.peripherals;
const aes = p.RADIOAES;
const time = mz.hal.time;

const Descriptor = extern struct {
    address: u32,
    next: u32,
    length: u32,
    tag: u32,
};

const stop = 1;
const engine_aes = 1;
const is_config = 1 << 4;
const is_last = 1 << 5;
const key_offset = 8 << 8;
const mask_tag = 0x6811;
const mask_length = 0x2000_0000 | @sizeOf(u32);
const timeout_us = 50;

/// The engine rejects a mask without its top bit. The SDK draws a random one
/// against power analysis, which a public test key does not need.
var mask: u32 = 0x8000_0001;
/// ECB, AES-128, encrypt.
var mode: u32 = 1 << 8;
// The callback and foreground code with the radio lines masked share this
// storage. It is static because the engine can still access it after a timeout.
var key: [16]u8 align(4) = undefined;
var input: [16]u8 align(4) = undefined;
var output: [16]u8 align(4) = undefined;
var fetch: [4]Descriptor = undefined;
var push: Descriptor = undefined;
var failed = false;

pub fn init(aes_key: [16]u8) void {
    mz.hal.write_alias_bits(&p.CMU.CLKEN0, .set, &.{"RADIOAES"});
    mz.hal.write_alias_bits(&p.CMU.RADIOCLKCTRL, .set, &.{"EN"});
    key = aes_key;
    fetch = .{
        .{ .address = @intFromPtr(&mask), .next = @intFromPtr(&fetch[1]), .length = mask_length, .tag = mask_tag },
        .{ .address = @intFromPtr(&key), .next = @intFromPtr(&fetch[2]), .length = key.len, .tag = engine_aes | is_config | key_offset },
        .{ .address = @intFromPtr(&mode), .next = @intFromPtr(&fetch[3]), .length = @sizeOf(u32), .tag = engine_aes | is_config },
        .{ .address = @intFromPtr(&input), .next = stop, .length = input.len, .tag = engine_aes | is_last },
    };
    push = .{ .address = @intFromPtr(&output), .next = stop, .length = output.len, .tag = engine_aes | is_last };
}

pub const Cipher = struct {
    pub fn encrypt(_: Cipher, out: *[16]u8, block: *const [16]u8) !void {
        if (failed or busy()) return error.RadioAesBusy;
        input = block.*;
        aes.CTRL.write(mz.hal.register_value(&aes.CTRL, .{ .FETCHERSCATTERGATHER = 1, .PUSHERSCATTERGATHER = 1 }));
        aes.IF_CLR.write(mz.hal.register_value(&aes.IF_CLR, .{ .FETCHERERROR = 1, .PUSHERERROR = 1 }));
        aes.FETCHADDR.write_raw(@intFromPtr(&fetch));
        aes.PUSHADDR.write_raw(@intFromPtr(&push));
        // The engine reads the descriptors and buffers through its own DMA.
        asm volatile ("dmb" ::: .{ .memory = true });
        aes.CMD.write(mz.hal.register_value(&aes.CMD, .{ .STARTFETCHER = 1, .STARTPUSHER = 1 }));
        const start = time.get_time_since_boot();
        while (busy()) {
            if (time.get_time_since_boot() - start >= timeout_us) {
                failed = true;
                return error.RadioAesTimeout;
            }
        }
        const flags = aes.IF.read();
        if (@backingInt(flags.FETCHERERROR) != 0 or @backingInt(flags.PUSHERERROR) != 0)
            return error.RadioAesDma;
        asm volatile ("dmb" ::: .{ .memory = true });
        out.* = output;
    }

    fn busy() bool {
        const status = aes.STATUS.read();
        return @backingInt(status.FETCHERBSY) != 0 or @backingInt(status.PUSHERBSY) != 0 or
            @backingInt(status.SOFTRSTBSY) != 0;
    }
};
