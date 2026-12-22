//! Sv32 tables for user mappings with 32-bit physical addresses.
pub const page_size = 4096;
pub const megapage_size = page_size * 1024;
const address_limit = 1 << 32;

pub const Permissions = enum { read, read_write, execute, read_execute };
pub const Access = enum { fetch, load, store };

pub const Entry = packed struct(u32) {
    valid: bool = false,
    read: bool = false,
    write: bool = false,
    execute: bool = false,
    user: bool = false,
    global: bool = false,
    accessed: bool = false,
    dirty: bool = false,
    software: u2 = 0,
    ppn: u22 = 0,

    fn leaf(physical: u64, permissions: Permissions) Entry {
        return .{
            .valid = true,
            .read = permissions != .execute,
            .write = permissions == .read_write,
            .execute = permissions == .execute or permissions == .read_execute,
            .user = true,
            .accessed = true,
            .dirty = true,
            .ppn = @intCast(physical / page_size),
        };
    }

    fn is_leaf(entry: Entry) bool {
        return entry.read or entry.execute;
    }
};

pub const Table = extern struct {
    entries: [1024]Entry align(page_size) = @splat(.{}),
};

pub const Satp = packed struct(u32) {
    ppn: u22 = 0,
    asid: u9 = 0,
    mode: enum(u1) { bare, sv32 } = .bare,
};

pub const Identity = struct {
    pub fn physical(ptr: *const anyopaque) u64 {
        return @intFromPtr(ptr);
    }

    /// Physical address zero is ordinary memory on some chips.
    pub fn pointer(address: u32) [*]allowzero u8 {
        return @ptrFromInt(address);
    }
};

const RangeError = error{ Unaligned, OutOfRange };
fn check_range(start: u64, len: u64) RangeError!void {
    if (start % page_size != 0 or len % page_size != 0) return error.Unaligned;
    if (start > address_limit or len > address_limit - start) return error.OutOfRange;
}

fn root_index(virtual: u64) usize {
    return @intCast(virtual / megapage_size);
}

fn leaf_index(virtual: u64) usize {
    return @intCast(virtual / page_size % 1024);
}

/// Memory translates pointers to physical addresses and back. The owner must
/// exclude table mutations while any hart is using this space.
pub fn AddressSpace(comptime Memory: type) type {
    return struct {
        const Self = @This();
        const EditError = RangeError || error{ NotMapped, SplitsMegapage };

        tables: []Table,
        // One root can reference at most 1024 leaf tables.
        used: [1024]bool = @splat(false),

        pub fn init(pool: []Table) (RangeError || error{OutOfTables})!Self {
            if (pool.len == 0) return error.OutOfTables;
            const tables = pool[0..@min(pool.len, 1025)];
            const base = Memory.physical(&tables[0]);
            try check_range(base, tables.len * page_size);
            for (tables, 0..) |*table, i| {
                if (Memory.physical(table) != base + i * page_size) return error.OutOfRange;
            }
            @memset(tables, .{});
            return .{ .tables = tables };
        }

        pub fn satp(self: *const Self) Satp {
            return .{
                .ppn = @intCast(Memory.physical(&self.tables[0]) / page_size),
                .mode = .sv32,
            };
        }

        fn child(self: *const Self, entry: Entry) ?*Table {
            const root_ppn = self.satp().ppn;
            if (entry.ppn < root_ppn) return null;
            const index = entry.ppn - root_ppn;
            if (index >= self.tables.len) return null;
            return &self.tables[index];
        }

        fn allocate(self: *Self) Entry {
            for (self.used[0 .. self.tables.len - 1], 1..) |*used, i| {
                if (used.*) continue;
                used.* = true;
                return .{ .valid = true, .ppn = @intCast(Memory.physical(&self.tables[i]) / page_size) };
            }
            unreachable; // map reserves enough free tables in its first pass.
        }

        pub fn map(self: *Self, virtual: u64, physical: u64, len: u64, permissions: Permissions) (RangeError || error{ AlreadyMapped, OutOfTables })!void {
            try check_range(virtual, len);
            try check_range(physical, len);
            var needed: usize = 0;
            var offset: u64 = 0;
            while (offset < len) {
                const va = virtual + offset;
                const pa = physical + offset;
                const chunk = @min(len - offset, megapage_size - va % megapage_size);
                const mega = chunk == megapage_size and pa % megapage_size == 0;
                const root = self.tables[0].entries[root_index(va)];
                if (root.valid) {
                    if (root.is_leaf() or mega) return error.AlreadyMapped;
                    const first = leaf_index(va);
                    for (self.child(root).?.entries[first .. first + @as(usize, @intCast(chunk / page_size))]) |entry| {
                        if (entry.valid) return error.AlreadyMapped;
                    }
                } else if (!mega) {
                    needed += 1;
                }
                offset += chunk;
            }

            var free: usize = 0;
            for (self.used[0 .. self.tables.len - 1]) |used| free += @intFromBool(!used);
            if (needed > free) return error.OutOfTables;

            offset = 0;
            while (offset < len) {
                const va = virtual + offset;
                const pa = physical + offset;
                const chunk = @min(len - offset, megapage_size - va % megapage_size);
                const mega = chunk == megapage_size and pa % megapage_size == 0;
                const root = &self.tables[0].entries[root_index(va)];
                if (mega) {
                    root.* = .leaf(pa, permissions);
                } else {
                    if (!root.valid) root.* = self.allocate();
                    const first = leaf_index(va);
                    for (self.child(root.*).?.entries[first .. first + @as(usize, @intCast(chunk / page_size))], 0..) |*entry, i| {
                        entry.* = .leaf(pa + i * page_size, permissions);
                    }
                }
                offset += chunk;
            }
        }

        pub fn protect(self: *Self, virtual: u64, len: u64, permissions: Permissions) EditError!void {
            try self.edit(virtual, len, permissions);
        }

        pub fn unmap(self: *Self, virtual: u64, len: u64) EditError!void {
            try self.edit(virtual, len, null);
        }

        fn edit(self: *Self, virtual: u64, len: u64, permissions: ?Permissions) EditError!void {
            try check_range(virtual, len);
            var offset: u64 = 0;
            while (offset < len) {
                const va = virtual + offset;
                const root = self.tables[0].entries[root_index(va)];
                const chunk = @min(len - offset, megapage_size - va % megapage_size);
                if (!root.valid) return error.NotMapped;
                if (root.is_leaf()) {
                    if (chunk != megapage_size) return error.SplitsMegapage;
                } else {
                    const first = leaf_index(va);
                    for (self.child(root).?.entries[first .. first + @as(usize, @intCast(chunk / page_size))]) |entry| {
                        if (!entry.valid) return error.NotMapped;
                    }
                }
                offset += chunk;
            }

            offset = 0;
            while (offset < len) {
                const va = virtual + offset;
                const root = &self.tables[0].entries[root_index(va)];
                const chunk = @min(len - offset, megapage_size - va % megapage_size);
                if (root.is_leaf()) {
                    update(root, permissions);
                } else {
                    const table = self.child(root.*).?;
                    const first = leaf_index(va);
                    for (table.entries[first .. first + @as(usize, @intCast(chunk / page_size))]) |*entry| update(entry, permissions);
                    if (permissions == null) self.release_if_empty(root, table);
                }
                offset += chunk;
            }
        }

        fn update(entry: *Entry, permissions: ?Permissions) void {
            entry.* = if (permissions) |p| .leaf(@as(u64, entry.ppn) * page_size, p) else .{};
        }

        fn release_if_empty(self: *Self, root: *Entry, table: *Table) void {
            for (table.entries) |entry| if (entry.valid) return;
            const index = (@intFromPtr(table) - @intFromPtr(self.tables.ptr)) / @sizeOf(Table);
            self.used[index - 1] = false;
            root.* = .{};
        }

        pub fn translate(self: *const Self, virtual: u32, access: Access) ?u32 {
            var entry = self.tables[0].entries[root_index(virtual)];
            if (!entry.valid or (entry.write and !entry.read)) return null;
            const size: u32 = if (entry.is_leaf()) megapage_size else page_size;
            if (size == page_size) {
                if (entry.user or entry.accessed or entry.dirty) return null;
                const table = self.child(entry) orelse return null;
                entry = table.entries[leaf_index(virtual)];
            }
            if (!entry.valid or !entry.user or !entry.accessed or (entry.write and !entry.read)) return null;
            if (!(switch (access) {
                .fetch => entry.execute,
                .load => entry.read,
                .store => entry.write and entry.dirty,
            })) return null;
            if (entry.ppn >= address_limit / page_size) return null;
            const base = @as(u32, entry.ppn) * page_size;
            if (base % size != 0) return null;
            return base + virtual % size;
        }

        fn check_copy(self: *const Self, virtual: u32, len: usize, access: Access) error{Fault}!void {
            if (len > address_limit - @as(u64, virtual)) return error.Fault;
            var offset: u64 = 0;
            while (offset < len) {
                const va: u32 = @intCast(virtual + offset);
                _ = self.translate(va, access) orelse return error.Fault;
                offset += page_size - va % page_size;
            }
        }

        /// The firmware buffer must not overlap any physical bytes read by this copy.
        /// User code on another hart can change those bytes meanwhile, so check the
        /// copy and not the user memory.
        pub fn copy_from_user(self: *const Self, buffer: []u8, virtual: u32) error{Fault}!void {
            try self.check_copy(virtual, buffer.len, .load);
            var offset: usize = 0;
            while (offset < buffer.len) {
                const va: u32 = @intCast(@as(u64, virtual) + offset);
                const len = @min(buffer.len - offset, page_size - va % page_size);
                const physical = self.translate(va, .load).?;
                // Volatile: a later use of buffer must not read user memory again.
                const source: []allowzero const volatile u8 = Memory.pointer(physical)[0..len];
                @memcpy(buffer[offset..][0..len], source);
                offset += len;
            }
        }

        /// The firmware buffer must not overlap any physical bytes written by this copy.
        /// User code on another hart can see the bytes arrive in any order.
        pub fn copy_to_user(self: *const Self, virtual: u32, bytes: []const u8) error{Fault}!void {
            try self.check_copy(virtual, bytes.len, .store);
            var offset: usize = 0;
            while (offset < bytes.len) {
                const va: u32 = @intCast(@as(u64, virtual) + offset);
                const len = @min(bytes.len - offset, page_size - va % page_size);
                const physical = self.translate(va, .store).?;
                const target: []allowzero volatile u8 = Memory.pointer(physical)[0..len];
                @memcpy(target, bytes[offset..][0..len]);
                offset += len;
            }
        }
    };
}

test {
    _ = @import("sv32_test.zig");
}
