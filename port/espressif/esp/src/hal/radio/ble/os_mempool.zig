//! NimBLE `os_mempool` for the ESP32-C6 BLE controller. The ESP-IDF v6.1 controller library no
//! longer carries its own `r_os_mempool_*` (v5.5.1's did); it calls these unprefixed functions,
//! which IDF builds from components/bt/porting/mem/os_mempool.c (v6.1). A controller-only build
//! defines `MYNEWT_VAL(x)` as 0 (porting/include/mem_api.h), so there is no poison, guard,
//! runtime allocation or block reuse, and the structures have no `mp_alloc_blocks` field
//! (porting/include/os/os_mempool.h). The blob and NPL own their pools and blocks; this file links them under
//! the same critical section NPL gives the blob.
const std = @import("std");
const microzig = @import("microzig");
const cs_enter = microzig.interrupt.enter_critical_section;

const os_ok: c_int = 0;
const os_invalid_parm: c_int = 3;
const os_mem_not_aligned: c_int = 4;
/// BLE_NPL_OS_ALIGNMENT (porting/npl/freertos/include/nimble/nimble_npl_os.h).
const alignment = 4;

// IDF builds get, put and their helpers with MEMPOOL_IRAM_ATTR, which is IRAM_ATTR unless
// CONFIG_BT_CTRL_RUN_IN_FLASH_ONLY: the controller calls them from its IRAM code
// (`r_ble_ll_scan_dup_new`). They are in `.ram_text` here too, with the critical section inline.
const flag_ext: u8 = 1 << 0;
const flag_frag: u8 = 1 << 3;
const flag_combination: u8 = 1 << 7;

/// The blob's blocks are only OS_ALIGNMENT-aligned; on the target that is a pointer's alignment.
const BlockPtr = *align(alignment) Block;
const Block = extern struct { next: ?BlockPtr };
/// uint32_t on the target; host tests need room for a 64-bit address.
const Addr = if (@sizeOf(usize) == 4) u32 else usize;

pub const Mempool = extern struct {
    block_size: u32,
    num_blocks: u16,
    num_free: u16,
    min_free: u16,
    flags: u8,
    membuf_addr: Addr,
    /// STAILQ_ENTRY(os_mempool) mp_list.
    list_next: ?*Mempool,
    /// SLIST_HEAD(, os_memblock): the free list.
    first: ?BlockPtr,
    name: ?[*:0]const u8,
};

pub const PutFn = *const fn (*MempoolExt, ?*anyopaque, ?*anyopaque) callconv(.c) c_int;
pub const GetFn = *const fn (*MempoolExt, ?*anyopaque) callconv(.c) ?*anyopaque;

pub const MempoolExt = extern struct {
    mp: Mempool,
    put_cb: ?PutFn,
    put_arg: ?*anyopaque,
    get_cb: ?GetFn,
    get_arg: ?*anyopaque,
};

comptime {
    // A riscv32 target: membuf_addr is a uint32_t address.
    if (@sizeOf(usize) == 4) std.debug.assert(@sizeOf(Mempool) == 28 and @sizeOf(MempoolExt) == 44);
}

/// g_os_mempool_list, a singly linked tail queue as in IDF.
var list_head: ?*Mempool = null;

fn true_block_size(mp: *const Mempool) linksection(".ram_text") usize {
    return std.mem.alignForward(usize, mp.block_size, alignment);
}

fn chain(mp: *Mempool) void {
    const base: usize = mp.membuf_addr;
    mp.first = @ptrFromInt(base);
    if (mp.num_blocks == 0) return;
    const stride = true_block_size(mp);
    var block: BlockPtr = @ptrFromInt(base);
    for (1..mp.num_blocks) |i| {
        const next: BlockPtr = @ptrFromInt(base + i * stride);
        block.next = next;
        block = next;
    }
    block.next = null;
}

fn init_internal(mp_opt: ?*Mempool, blocks: u16, block_size: u32, membuf: ?*anyopaque, name: ?[*:0]const u8, flags: u8) c_int {
    const mp = mp_opt orelse return os_invalid_parm;
    if (block_size == 0) return os_invalid_parm;
    if (membuf == null and blocks != 0) return os_invalid_parm;
    if (@intFromPtr(membuf) % alignment != 0) return os_mem_not_aligned;
    // Re-initialization: IDF compares the name pointer, not the string. Unlink the old entry
    // (possibly `mp` itself) while its link is still intact, before the fields are overwritten.
    var cur = list_head;
    while (cur) |pool| : (cur = pool.list_next) {
        if (pool.name == name) {
            _ = unregister(pool);
            break;
        }
    }
    // A pool re-initialized under another name would otherwise keep a stale link in the list.
    _ = unregister(mp);
    mp.* = .{
        .block_size = block_size,
        .num_blocks = blocks,
        .num_free = blocks,
        .min_free = blocks,
        .flags = flags,
        .membuf_addr = @intCast(@intFromPtr(membuf)),
        .list_next = null,
        .first = null,
        .name = name,
    };
    chain(mp);
    if (list_head) |head| {
        var tail = head;
        while (tail.list_next) |next| tail = next;
        tail.list_next = mp;
    } else list_head = mp;
    return os_ok;
}

pub fn init(mp: ?*Mempool, blocks: u16, block_size: u32, membuf: ?*anyopaque, name: ?[*:0]const u8) callconv(.c) c_int {
    return init_internal(mp, blocks, block_size, membuf, name, 0);
}

pub fn ext_init(mpe_opt: ?*MempoolExt, blocks: u16, block_size: u32, membuf: ?*anyopaque, name: ?[*:0]const u8) callconv(.c) c_int {
    const mpe = mpe_opt orelse return os_invalid_parm;
    const rc = init_internal(&mpe.mp, blocks, block_size, membuf, name, flag_ext);
    if (rc != 0) return rc;
    mpe.put_cb = null;
    mpe.put_arg = null;
    mpe.get_cb = null;
    mpe.get_arg = null;
    return os_ok;
}

pub fn ext_register_cb(mpe: *MempoolExt, put_cb: ?PutFn, put_arg: ?*anyopaque, get_cb: ?GetFn, get_arg: ?*anyopaque) callconv(.c) void {
    mpe.put_cb = put_cb;
    mpe.put_arg = put_arg;
    mpe.get_cb = get_cb;
    mpe.get_arg = get_arg;
}

pub fn unregister(mp: *Mempool) callconv(.c) c_int {
    var prev: ?*Mempool = null;
    var cur = list_head;
    while (cur) |pool| : ({
        prev = pool;
        cur = pool.list_next;
    }) {
        if (pool != mp) continue;
        if (prev) |p| p.list_next = pool.list_next else list_head = pool.list_next;
        return os_ok;
    }
    return os_invalid_parm;
}

pub fn clear(mp_opt: ?*Mempool) callconv(.c) c_int {
    const mp = mp_opt orelse return os_invalid_parm;
    mp.num_free = mp.num_blocks;
    mp.min_free = mp.num_blocks;
    chain(mp);
    return os_ok;
}

pub fn flags_set(mp: *Mempool, flags: u8) callconv(.c) void {
    mp.flags |= flags;
}

fn from(mp: *const Mempool, block: ?*anyopaque) linksection(".ram_text") bool {
    const addr = @intFromPtr(block);
    const base: usize = mp.membuf_addr;
    const stride = true_block_size(mp);
    if (addr < base or addr >= base + @as(usize, mp.num_blocks) * stride) return false;
    return mp.flags & flag_combination != 0 or (addr - base) % stride == 0;
}

pub fn memblock_get(mp_opt: ?*Mempool) linksection(".ram_text") callconv(.c) ?*anyopaque {
    const mp = mp_opt orelse return null;
    if (mp.flags & flag_ext != 0) {
        const mpe: *MempoolExt = @fieldParentPtr("mp", mp);
        if (mpe.get_cb) |get| return get(mpe, mpe.get_arg);
    }
    const cs = cs_enter();
    defer cs.leave();
    if (mp.num_free == 0) return null;
    const block = mp.first.?;
    mp.first = block.next;
    mp.num_free -= 1;
    mp.min_free = @min(mp.min_free, mp.num_free);
    return block;
}

/// os_memblock_put_from_cb.
fn put_from_cb(mp: *Mempool, block_addr: *anyopaque) linksection(".ram_text") c_int {
    if (mp.flags & flag_frag == 0 and !from(mp, block_addr)) return os_invalid_parm;
    const block: BlockPtr = @ptrCast(@alignCast(block_addr));
    const cs = cs_enter();
    defer cs.leave();
    var cur = mp.first;
    while (cur) |b| : (cur = b.next) if (b == block) return os_invalid_parm;
    if (mp.num_free >= mp.num_blocks) return os_invalid_parm;
    block.next = mp.first;
    mp.first = block;
    mp.num_free += 1;
    return os_ok;
}

pub fn memblock_put(mp_opt: ?*Mempool, block_addr: ?*anyopaque) linksection(".ram_text") callconv(.c) c_int {
    const mp = mp_opt orelse return os_invalid_parm;
    const block = block_addr orelse return os_invalid_parm;
    if (mp.flags & flag_ext != 0) {
        const mpe: *MempoolExt = @fieldParentPtr("mp", mp);
        if (mpe.put_cb) |put| return put(mpe, block, mpe.put_arg);
    }
    return put_from_cb(mp, block);
}

/// Export the functions the C6 BLE controller library imports.
pub fn export_symbols() void {
    @export(&init, .{ .name = "os_mempool_init" });
    @export(&ext_init, .{ .name = "os_mempool_ext_init" });
    @export(&ext_register_cb, .{ .name = "os_ext_mempool_register_cb" });
    @export(&unregister, .{ .name = "os_mempool_unregister" });
    @export(&clear, .{ .name = "os_mempool_clear" });
    @export(&flags_set, .{ .name = "os_mempool_flags_set" });
    @export(&memblock_get, .{ .name = "os_memblock_get" });
    @export(&memblock_put, .{ .name = "os_memblock_put" });
}

test "mempool hands out each aligned block once and takes back only its own" {
    defer list_head = null;
    var buf: [3 * 8]u8 align(@alignOf(Block)) = undefined;
    var mp: Mempool = undefined;
    // 6-byte blocks round up to an 8-byte stride (and hold a host pointer).
    try std.testing.expectEqual(os_ok, init(&mp, 3, 6, &buf, "a"));
    try std.testing.expectEqual(os_mem_not_aligned, init(&mp, 3, 6, @ptrCast(&buf[1]), "a"));
    try std.testing.expectEqual(os_ok, init(&mp, 3, 6, &buf, "a"));
    try std.testing.expectEqual(&mp, list_head.?);
    try std.testing.expectEqual(null, mp.list_next);

    const a = memblock_get(&mp).?;
    const b = memblock_get(&mp).?;
    const c = memblock_get(&mp).?;
    try std.testing.expectEqual(null, memblock_get(&mp));
    try std.testing.expectEqual(@intFromPtr(&buf), @intFromPtr(a));
    try std.testing.expectEqual(@intFromPtr(&buf) + 8, @intFromPtr(b));
    try std.testing.expectEqual(@intFromPtr(&buf) + 16, @intFromPtr(c));
    try std.testing.expectEqual(0, mp.min_free);

    try std.testing.expectEqual(os_invalid_parm, memblock_put(&mp, @ptrCast(&buf[4])));
    try std.testing.expectEqual(os_ok, memblock_put(&mp, b));
    try std.testing.expectEqual(os_invalid_parm, memblock_put(&mp, b));
    try std.testing.expectEqual(b, memblock_get(&mp).?);

    try std.testing.expectEqual(os_ok, clear(&mp));
    try std.testing.expectEqual(3, mp.num_free);
    try std.testing.expectEqual(a, memblock_get(&mp).?);
    try std.testing.expectEqual(os_ok, unregister(&mp));
    try std.testing.expectEqual(os_invalid_parm, unregister(&mp));
}

test "extended mempool routes through its callbacks" {
    defer list_head = null;
    var buf: [2 * 8]u8 align(@alignOf(Block)) = undefined;
    var mpe: MempoolExt = undefined;
    try std.testing.expectEqual(os_ok, ext_init(&mpe, 2, 8, &buf, "ext"));
    try std.testing.expectEqual(flag_ext, mpe.mp.flags);
    const Cb = struct {
        var puts: u32 = 0;
        fn put(ext: *MempoolExt, data: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
            puts += 1;
            return put_from_cb(&ext.mp, data.?);
        }
        fn get(_: *MempoolExt, arg: ?*anyopaque) callconv(.c) ?*anyopaque {
            return arg;
        }
    };
    var marker: u32 = 0;
    ext_register_cb(&mpe, Cb.put, null, Cb.get, &marker);
    try std.testing.expectEqual(@as(?*anyopaque, &marker), memblock_get(&mpe.mp));
    mpe.get_cb = null;
    const block = memblock_get(&mpe.mp).?;
    try std.testing.expectEqual(os_ok, memblock_put(&mpe.mp, block));
    try std.testing.expectEqual(1, Cb.puts);
    try std.testing.expectEqual(2, mpe.mp.num_free);
}

test "re-initializing the head pool in place keeps the pools after it registered" {
    defer list_head = null;
    var buf: [8]u8 align(@alignOf(Block)) = undefined;
    var a: Mempool = undefined;
    var b: Mempool = undefined;
    const name_a: [*:0]const u8 = "a";
    try std.testing.expectEqual(os_ok, init(&a, 1, 8, &buf, name_a));
    try std.testing.expectEqual(os_ok, init(&b, 0, 8, null, "b"));
    try std.testing.expectEqual(os_ok, init(&a, 1, 8, &buf, name_a));
    try std.testing.expectEqual(&b, list_head.?);
    try std.testing.expectEqual(&a, b.list_next.?);
    try std.testing.expectEqual(os_ok, unregister(&b));
}

test "re-initializing a pool under the same name pointer replaces the old list entry" {
    defer list_head = null;
    var buf: [8]u8 align(@alignOf(Block)) = undefined;
    var first: Mempool = undefined;
    var second: Mempool = undefined;
    var third: Mempool = undefined;
    const name: [*:0]const u8 = "pool";
    try std.testing.expectEqual(os_ok, init(&first, 1, 8, &buf, name));
    try std.testing.expectEqual(os_ok, init(&third, 0, 8, null, "other"));
    try std.testing.expectEqual(os_ok, init(&second, 1, 8, &buf, name));
    try std.testing.expectEqual(&third, list_head.?);
    try std.testing.expectEqual(&second, third.list_next.?);
    try std.testing.expectEqual(null, second.list_next);
}
