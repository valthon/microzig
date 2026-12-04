//! Shared BLE controller transport and blob hooks.
const std = @import("std");
const microzig = @import("microzig");
const abi = @import("abi.zig");
const npl = @import("npl.zig");
const security_hardware = @import("smp_hardware.zig");
const rtos = @import("../../rtos.zig");
const rng = @import("../../rng.zig");
const blob_osi = @import("../blob_osi.zig");
const shared_heap = @import("../shared_heap.zig");
const callbacks = @import("../callback_context.zig");
const host_test = callbacks.host_test;
const paint_stack: ?u8 = if (host_test and !@hasDecl(microzig, "ble_scheduler_test")) null else microzig.options.hal.rtos.paint_stack_byte;
const coex_enabled = microzig.options.hal.radio.radios.coexistence();
const cs_enter = microzig.interrupt.enter_critical_section;
const HCI_Transport = microzig.drivers.base.HCI_Transport;
pub const host = microzig.drivers.ble.host;
pub const SecurityProvider = security_hardware.Provider;
pub const PacketKind = HCI_Transport.PacketKind;
pub const Packet = HCI_Transport.Packet;

// IDF v6.1.1 esp32{c6,h2}/bt.c task_create_wrapper forwards
// xTaskCreatePinnedToCore (projdefs.h errCOULD_NOT_ALLOCATE_REQUIRED_MEMORY).
const task_create_failed: c_int = -1;
// The same bt.c interrupt wrappers forward intr_alloc.c esp_err_t values.
const invalid_arg: c_int = 0x102;
const invalid_state: c_int = 0x103;
const not_found: c_int = 0x105;
// IDF v6.1.1 hci_transport.c controller EVT/ACL TX and
// hci_driver_standard.c host receive report -1 when delivery is unavailable.
const hci_not_delivered: c_int = -1;

var keys_enabled: bool = false;

pub fn key_material_enabled() bool {
    return @atomicLoad(bool, &keys_enabled, .acquire);
}

pub fn supports_source(allowlist: []const c_int, source: c_int) bool {
    return std.mem.indexOfScalar(c_int, allowlist, source) != null;
}

extern const __ble_heap_ram_start: u8;
extern const __ble_heap_ram_end: u8;

const RAM_Range = struct {
    start: usize,
    end: usize,

    fn contains(ram: RAM_Range, address: usize, size: usize) bool {
        return address >= ram.start and address < ram.end and size <= ram.end - address;
    }
};

noinline fn check_allocator_residency(allocator: std.mem.Allocator, ram: RAM_Range) error{AllocatorNotResident}!void {
    const table = allocator.vtable;
    if (!ram.contains(@intFromPtr(table), @sizeOf(std.mem.Allocator.VTable)))
        return error.AllocatorNotResident;
    if (!ram.contains(@intFromPtr(table.alloc), 1) or
        !ram.contains(@intFromPtr(table.resize), 1) or
        !ram.contains(@intFromPtr(table.free), 1))
        return error.AllocatorNotResident;
}

pub fn Core(comptime Chip: type) type {
    return struct {
        pub const Error = Chip.InitError || std.mem.Allocator.Error || error{ WouldBlock, RtosNotInitialized, AlreadyStarted, AllocatorNotResident, InvalidCpuClock, ControllerFailed, NotEnabled, InvalidPacket, NoBuffer, TransportFailed, ReceiveOverflow, Timeout };
        const ISR = struct {
            source: microzig.cpu.interrupt.Source,
            callback: *const fn (?*anyopaque) callconv(.c) void,
            arg: ?*anyopaque,
        };
        // Only the blob's C ABI uses this singleton. Application state belongs to Controller.
        var active: ?*Controller = null;

        const Phase = enum(u8) { idle, starting, enabled, failed };

        pub const Controller = struct {
            npl_state: npl.State = undefined,
            queue: rtos.Queue(?Packet) = undefined,
            storage: [16]?Packet = undefined,
            overflow: bool = false,
            phase: Phase = .idle,
            blob_task: if (paint_stack != null) ?*rtos.Task else void = if (paint_stack != null) null else {},
            live_tasks: ?*rtos.Task = null,
            retired_tasks: ?*rtos.Task = null,
            next_task_handle: usize = 1,
            isrs: [8]?ISR = @splat(null),

            /// Adapt this controller to the allocation-free Zig host.
            pub fn transport(self: *Controller) HCI_Transport {
                return .{ .ptr = self, .vtable = &.{
                    .send_command_fn = if (host_test) host_tx_unavailable else host_command,
                    .send_acl_fn = if (host_test) host_tx_unavailable else host_acl,
                    .receive_fn = host_receive,
                    .now_ms_fn = host_now,
                } };
            }

            /// Start from task context after RTOS initialization. Admission
            /// failures are retryable. A failure after the claim requires reboot.
            /// AllocatorNotResident checks the vtable and its alloc, resize and free
            /// entries. ReleaseSmall linked-image checks cover the standard heap's
            /// full cache-off path. Custom allocators must keep that path, their
            /// state and their storage in internal RAM.
            pub fn start(self: *Controller, allocator: std.mem.Allocator) Error!void {
                comptime {
                    @export(&blob_putchar, .{ .name = "_putchar" });
                    @import("os_mempool.zig").export_symbols();
                    if (!microzig.options.hal.radio.radios.ble)
                        @compileError("select hal.radio.radios.ble=true for exclusive BLE mode");
                    Chip.export_symbols();
                    microzig.cpu.interrupt.expect_handler(.interrupt29, interrupt_handler);
                }
                const ram: RAM_Range = .{
                    .start = @intFromPtr(&__ble_heap_ram_start),
                    .end = @intFromPtr(&__ble_heap_ram_end),
                };
                const admission = try self.prepare_start(
                    allocator,
                    ram,
                    Chip.admit,
                    Chip.pin_admission,
                    if (@hasDecl(Chip, "init_radio")) null else Chip.prepare,
                );
                errdefer @atomicStore(Phase, &self.phase, .failed, .release);
                try self.npl_state.start(Chip.callout_priority, reap_tasks);
                try checked(abi.esp_register_ext_funcs(&ext_funcs));
                try checked(abi.esp_register_npl_funcs(&npl.funcs));
                try Chip.clocks_on();
                var cfg = common_config(Chip.Config);
                Chip.configure(&cfg, admission);
                var counts: abi.NplCountInfo = .{};
                try checked(abi.r_ble_get_npl_element_info(&cfg, &counts));
                try self.npl_state.init_event_pool(counts.evt_count);
                try checked(abi.ble_osi_coex_funcs_register(&Chip.coex_funcs));
                try Chip.coex_init();
                try checked(abi.esp_ble_register_bb_funcs());
                try checked(Chip.controller_init(&cfg));
                // IDF v6.1.1 bt/controller/ble.c ble_stack_initEnv: the feature stack environments are separate
                // from r_ble_controller_init, even in controller-only mode.
                try checked(abi.base_stack_initEnv());
                try checked(abi.adv_stack_initEnv());
                try checked(abi.extAdv_stack_initEnv());
                try checked(abi.scan_stack_initEnv());
                try checked(abi.sync_stack_initEnv());
                try checked(abi.conn_stack_initEnv());
                abi.r_filter_duplicate_mode_disable(0xffffffff);
                abi.r_filter_duplicate_mode_enable(5); // address + PDU type, bt.c
                abi.r_filter_duplicate_set_ring_list_max_num(100);
                try checked(abi.r_esp_ble_msys_init(128, 320, 12, 12, 1));
                var mac = Chip.public_address();
                std.mem.reverse(u8, &mac);
                try checked(abi.r_esp_ble_ll_set_public_addr(&mac));
                abi.r_ble_hci_trans_cfg_hs(receive_event, self, receive_acl, self);
                try Chip.phy_on();
                // IDF v6.1.1 bt/controller/ble.c ble_stack_enable.
                try checked(abi.base_stack_enable());
                try checked(abi.adv_stack_enable());
                try checked(abi.extAdv_stack_enable());
                try checked(abi.scan_stack_enable());
                try checked(abi.sync_stack_enable());
                try checked(abi.conn_stack_enable());
                try checked(abi.r_ble_controller_enable(1)); // ESP_BT_MODE_BLE
                // The shared PHY's timer tracks the PLL for every enabled modem.
                if (!coex_enabled) _ = try rtos.spawn(allocator, track_phy, .{}, .{
                    .name = "ble_phy",
                    .priority = .lowest,
                    .stack_size = 2048,
                });
                const cs = cs_enter();
                defer cs.leave();
                @atomicStore(Phase, &self.phase, .enabled, .release);
                @atomicStore(bool, &keys_enabled, true, .release);
            }

            fn prepare_start(
                self: *Controller,
                allocator: std.mem.Allocator,
                ram: ?RAM_Range,
                comptime admit: fn () Chip.InitError!Chip.Admission,
                comptime pin_admission: fn (Chip.Admission) void,
                comptime prepare: ?fn (std.mem.Allocator, Chip.Admission) Chip.InitError!void,
            ) Error!Chip.Admission {
                const initialized = rtos.is_initialized();
                // Resolving the marked callback context needs a current task.
                if (if (coex_enabled and initialized) callbacks.active() else callbacks.in_isr())
                    return error.WouldBlock;
                if (!initialized) return error.RtosNotInitialized;

                if (prepare) |prepare_chip| {
                    const admission = try self.admit_and_claim(allocator, allocator, ram, admit, pin_admission);
                    errdefer @atomicStore(Phase, &self.phase, .failed, .release);
                    try prepare_chip(allocator, admission);
                    return admission;
                }

                // The C6 radio owns the lock across allocator selection,
                // admission and acquisition of the radio reference.
                const Claim = struct {
                    controller: *Controller,
                    allocator: std.mem.Allocator,
                    ram: ?RAM_Range,
                    claimed: bool = false,

                    fn run(claim: *@This(), effective: Chip.RadioInitError!std.mem.Allocator) Error!void {
                        try claim.controller.admit_and_claim(claim.allocator, effective, claim.ram, admit, pin_admission);
                        claim.claimed = true;
                    }
                };
                var claim: Claim = .{ .controller = self, .allocator = allocator, .ram = ram };
                errdefer if (claim.claimed) @atomicStore(Phase, &self.phase, .failed, .release);
                try Chip.init_radio(allocator, &claim, Error, Claim.run);
            }

            fn admit_and_claim(
                self: *Controller,
                allocator: std.mem.Allocator,
                effective: Chip.InitError!std.mem.Allocator,
                ram: ?RAM_Range,
                comptime admit: fn () Chip.InitError!Chip.Admission,
                comptime pin_admission: fn (Chip.Admission) void,
            ) Error!Chip.Admission {
                // Clock configuration takes this same mask. Validate and pin
                // the profile without allowing a clock change before claim.
                const cs = cs_enter();
                defer cs.leave();
                // A missing coexistence shared heap is reported before admission, as
                // radio init reported it before the residency check existed.
                const blob_allocator = try effective;
                const admission = try admit();
                if (active != null) return error.AlreadyStarted;
                if (ram) |range| {
                    try check_allocator_residency(allocator, range);
                    if (blob_allocator.vtable != allocator.vtable)
                        try check_allocator_residency(blob_allocator, range);
                }
                pin_admission(admission);
                self.queue = .init(&self.storage);
                self.npl_state = .{ .allocator = allocator };
                active = self;
                @atomicStore(Phase, &self.phase, .starting, .release);
                return admission;
            }

            fn check_phase(self: *const Controller, only_enabled: bool) Error!void {
                if (callbacks.in_isr()) return error.WouldBlock;
                const phase = @atomicLoad(Phase, &self.phase, .acquire);
                if (phase == .idle or (only_enabled and phase != .enabled)) return error.NotEnabled;
            }

            pub fn stack_high_water(self: *const Controller) ?struct { used: usize, capacity: usize } {
                const paint = paint_stack orelse return null;
                const cs = cs_enter();
                defer cs.leave();
                const task = self.blob_task orelse return null;
                const first_used = for (task.stack, 0..) |byte, i| {
                    if (byte != paint) break i;
                } else task.stack.len;
                return .{ .used = task.stack.len - first_used, .capacity = task.stack.len };
            }

            /// The NPL event pool's capacity and the fewest free events it has had since start;
            /// both are zero before `start` creates the pool.
            pub fn npl_event_pool_low_water(self: *const Controller) struct { lowest_free: u16, capacity: u16 } {
                const cs = cs_enter();
                defer cs.leave();
                if (@atomicLoad(Phase, &self.phase, .acquire) == .idle) return .{ .lowest_free = 0, .capacity = 0 };
                const pool = &self.npl_state.event_pool;
                return .{ .lowest_free = pool.min_free, .capacity = pool.num_blocks };
            }

            /// HCI command without an H4 type byte; the transport copies it.
            /// Serialize commands and observe HCI command credits at the host layer.
            pub fn send_command(self: *Controller, data: []const u8) Error!void {
                try self.check_phase(true);
                if (data.len < 3 or data.len > 258 or data.len != @as(usize, data[2]) + 3)
                    return error.InvalidPacket;
                const buf = abi.r_ble_hci_trans_buf_alloc(3) orelse return error.NoBuffer;
                @memcpy(buf[0..data.len], data);
                // As in IDF hci_transport.c, ownership transfers even on a failed TX.
                if (abi.r_ble_hci_trans_hs_cmd_tx(buf) != 0) return error.TransportFailed;
            }

            /// ACL header + payload, without H4 type byte. The host owns ACL credits.
            pub fn send_acl(self: *Controller, data: []const u8) Error!void {
                try self.check_phase(true);
                if (data.len < 4 or data.len > 259 or data.len != @as(usize, std.mem.readInt(u16, data[2..4], .little)) + 4)
                    return error.InvalidPacket;
                // LE Host -> Controller accepts non-flushable starts or continuation,
                // without broadcast flags (Core Vol 4 Part E §5.4.2).
                if (std.mem.readInt(u16, data[0..2], .little) & 0xe000 != 0) return error.InvalidPacket;
                // IDF esp_hci_internal.h: reserve four user-header bytes for ACL.
                const mbuf = abi.r_os_msys_get_pkthdr(@intCast(data.len), 4) orelse return error.NoBuffer;
                if (abi.r_os_mbuf_append(mbuf, data.ptr, @intCast(data.len)) != 0) {
                    _ = abi.r_os_mbuf_free_chain(mbuf);
                    return error.NoBuffer;
                }
                if (abi.r_ble_hci_trans_hs_acl_tx(mbuf) != 0) return error.TransportFailed;
            }

            /// Single consumer. Overflow is explicit: reconnect/reset the host after
            /// packet loss rather than silently continuing with inconsistent credits.
            pub fn receive(self: *Controller, timeout_ms: u32) Error!Packet {
                try self.check_phase(false);
                if (self.did_overflow()) return error.ReceiveOverflow;
                const packet = self.queue.get_one(receive_timeout(timeout_ms));
                if (self.did_overflow()) return error.ReceiveOverflow;
                return (packet catch return error.Timeout) orelse error.ReceiveOverflow;
            }

            fn did_overflow(self: *const Controller) bool {
                const cs = cs_enter();
                defer cs.leave();
                return self.overflow;
            }
        };

        fn host_tx_unavailable(_: *anyopaque, _: []const u8) HCI_Transport.Error!void {
            return error.TransportFailed;
        }

        fn host_command(context: *anyopaque, data: []const u8) HCI_Transport.Error!void {
            const self: *Controller = @ptrCast(@alignCast(context));
            self.send_command(data) catch |err| return transport_error(err);
        }
        fn host_acl(context: *anyopaque, data: []const u8) HCI_Transport.Error!void {
            const self: *Controller = @ptrCast(@alignCast(context));
            self.send_acl(data) catch |err| return transport_error(err);
        }
        fn host_receive(context: *anyopaque, timeout_ms: u32) HCI_Transport.Error!Packet {
            const self: *Controller = @ptrCast(@alignCast(context));
            return self.receive(timeout_ms) catch |err| return transport_error(err);
        }
        fn host_now(_: *anyopaque) u64 {
            const cs = cs_enter();
            defer cs.leave();
            return @import("../../time.zig").get_time_since_boot().to_us() / 1000;
        }
        fn transport_error(err: Error) HCI_Transport.Error {
            return switch (err) {
                error.NotEnabled => error.NotEnabled,
                error.Timeout => error.Timeout,
                error.ReceiveOverflow => error.ReceiveOverflow,
                error.InvalidPacket => error.InvalidPacket,
                error.NoBuffer, error.OutOfMemory => error.NoBuffer,
                else => error.TransportFailed,
            };
        }

        fn checked(rc: c_int) error{ControllerFailed}!void {
            if (rc != 0) return error.ControllerFailed;
        }
        // The bundled tiny printf uses this output hook. Suppress blob diagnostics,
        // as osi.putchar does for Wi-Fi; controller assertions still panic explicitly.
        fn blob_putchar(_: u8) callconv(.c) void {}
        fn push(self: *Controller, packet: ?Packet) c_int {
            var hptw = false;
            const delivered = blk: {
                const cs = cs_enter();
                defer cs.leave();
                // A null entry wakes a reader when ACL delivery fails on an
                // empty queue. A full queue already has entries to wake it.
                const queued = self.queue.put_one_from_isr(packet, &hptw);
                const delivered = queued and packet != null;
                if (!delivered) self.overflow = true;
                break :blk delivered;
            };
            if (hptw) rtos.yield_from_isr();
            return if (delivered) 0 else hci_not_delivered;
        }
        fn receive_event(data: [*]u8, arg: ?*anyopaque) callconv(.c) c_int {
            defer abi.r_ble_hci_trans_buf_free(data);
            const self: *Controller = @ptrCast(@alignCast(arg));
            var packet: Packet = .{ .kind = .event, .len = @as(u16, data[1]) + 2, .bytes = undefined };
            @memcpy(packet.bytes[0..packet.len], data[0..packet.len]);
            return push(self, packet);
        }
        fn receive_acl(mbuf: *abi.Mbuf, arg: ?*anyopaque) callconv(.c) c_int {
            return receive_acl_with(mbuf, arg, abi.r_os_mbuf_copydata, abi.r_os_mbuf_free_chain);
        }
        fn receive_acl_with(mbuf: *abi.Mbuf, arg: ?*anyopaque, comptime copy: anytype, comptime free: anytype) c_int {
            defer _ = free(mbuf);
            const self: *Controller = @ptrCast(@alignCast(arg));
            // os_mbuf_pkthdr immediately follows os_mbuf; it is not at om_data.
            const header: *const abi.PacketHeader = @ptrFromInt(@intFromPtr(mbuf) + @sizeOf(abi.Mbuf));
            var packet: Packet = .{ .kind = .acl, .len = header.len, .bytes = undefined };
            if (packet.len > packet.bytes.len or copy(mbuf, 0, packet.len, &packet.bytes) != 0)
                return push(self, null);
            return push(self, packet);
        }

        // The host scheduler exercises task slots without initializing hardware.
        // The controller keeps the pointer and reads the table on each call, so it is in RAM
        // like IDF v6.1.1's writable `ext_funcs_ro` (bt/controller/{esp32c6,esp32h2}/bt.c).
        const ext_funcs: abi.ExtFuncs linksection(".dram1.ble_ext_funcs") = .{
            .intr_alloc = intr_alloc,
            .intr_free = intr_free,
            .malloc = hook_malloc,
            .free = hook_free,
            .task_create = hook_task_create,
            .task_delete = hook_task_delete,
            .assert = controller_assert,
            .random = if (host_test) undefined else random,
            .ecc_key = if (host_test) undefined else security_hardware.controller_key,
            .ecc_dh = if (host_test) undefined else security_hardware.controller_dh,
            .reset_modem = if (host_test) undefined else Chip.reset_modem,
        };
        pub fn test_admission(comptime admitted: Chip.Admission) !void {
            if (!host_test) return error.SkipZigTest;
            const Probe = struct {
                var failure: ?Chip.InitError = null;
                var pins: usize = 0;
                fn admit() Chip.InitError!Chip.Admission {
                    std.debug.assert(!microzig.interrupt.globally_enabled());
                    if (failure) |err| return err;
                    return admitted;
                }
                fn pin(_: Chip.Admission) void {
                    std.debug.assert(!microzig.interrupt.globally_enabled());
                    std.debug.assert(active == null);
                    pins += 1;
                }
                fn prepare(_: std.mem.Allocator, _: Chip.Admission) Chip.InitError!void {}
            };
            const expect = std.testing.expectEqual;
            const expect_error = std.testing.expectError;
            const alloc = std.testing.allocator;
            var owner: Controller = .{};
            defer active = null;
            const initialized = rtos.TestScheduler.swap_initialized(false);
            defer _ = rtos.TestScheduler.swap_initialized(initialized);
            var candidate: Controller = .{};
            for ([_]Phase{ .idle, .starting, .enabled, .failed }) |phase| {
                owner.phase = phase;
                const prior: ?*Controller = if (phase == .idle) null else &owner;
                active = prior;
                Probe.pins = 0;
                Probe.failure = error.InvalidCpuClock;
                if (coex_enabled) {
                    const scope = callbacks.Scope.enter();
                    defer scope.leave();
                    try expect_error(error.RtosNotInitialized, candidate.prepare_start(alloc, null, Probe.admit, Probe.pin, Probe.prepare));
                }
                {
                    microzig.radio_test.in_isr = true;
                    defer microzig.radio_test.in_isr = false;
                    try expect_error(error.WouldBlock, candidate.prepare_start(alloc, null, Probe.admit, Probe.pin, Probe.prepare));
                    try expect_error(error.WouldBlock, owner.check_phase(true));
                    try expect_error(error.WouldBlock, owner.check_phase(false));
                }
                try expect_error(error.RtosNotInitialized, candidate.prepare_start(alloc, null, Probe.admit, Probe.pin, Probe.prepare));
                try expect(prior, active);
                try expect(.idle, candidate.phase);

                _ = rtos.TestScheduler.swap_initialized(true);
                defer _ = rtos.TestScheduler.swap_initialized(false);
                if (coex_enabled) {
                    const scope = callbacks.Scope.enter();
                    defer scope.leave();
                    try expect_error(error.WouldBlock, candidate.prepare_start(alloc, null, Probe.admit, Probe.pin, Probe.prepare));
                }
                try expect_error(error.InvalidCpuClock, candidate.prepare_start(alloc, null, Probe.admit, Probe.pin, Probe.prepare));
                if (coex_enabled) {
                    Probe.failure = error.SharedHeapNotAttached;
                    try expect_error(error.SharedHeapNotAttached, candidate.prepare_start(alloc, null, Probe.admit, Probe.pin, Probe.prepare));
                }
                try expect(prior, active);
                try expect(.idle, candidate.phase);
                try expect(0, Probe.pins);
                Probe.failure = null;
                if (prior == null) {
                    try expect_error(error.AllocatorNotResident, candidate.prepare_start(alloc, .{ .start = 0, .end = 0 }, Probe.admit, Probe.pin, Probe.prepare));
                    try expect(prior, active);
                    try expect(.idle, candidate.phase);
                    try expect(0, Probe.pins);
                    if (coex_enabled) {
                        var route: shared_heap.TestRoute = .{};
                        route.install(.{ .ptr = alloc.ptr, .vtable = @ptrFromInt(@alignOf(std.mem.Allocator.VTable)) });
                        defer route.restore();
                        const ram: RAM_Range = .{ .start = 4096, .end = std.math.maxInt(usize) };
                        try expect_error(error.AllocatorNotResident, candidate.prepare_start(alloc, ram, Probe.admit, Probe.pin, null));
                        try expect(prior, active);
                        try expect(.idle, candidate.phase);
                        try expect(0, Probe.pins);
                    }
                    try expect(admitted, try candidate.prepare_start(alloc, null, Probe.admit, Probe.pin, Probe.prepare));
                    try expect(&candidate, active);
                    try expect(.starting, candidate.phase);
                    try expect(1, Probe.pins);
                    candidate.phase = .idle;
                } else {
                    try expect_error(error.AlreadyStarted, candidate.prepare_start(alloc, null, Probe.admit, Probe.pin, Probe.prepare));
                    try expect(prior, active);
                    try expect(0, Probe.pins);
                }

                if (phase == .idle)
                    try expect_error(error.NotEnabled, owner.check_phase(false))
                else
                    try owner.check_phase(false);
                if (phase == .enabled)
                    try owner.check_phase(true)
                else
                    try expect_error(error.NotEnabled, owner.check_phase(true));
            }
        }

        pub fn test_effective_allocator(comptime Radio: type) !void {
            if (coex_enabled or !@hasDecl(microzig, "ble_scheduler_test")) return error.SkipZigTest;
            const Probe = struct {
                fn admit() Chip.InitError!Chip.Admission {}
                fn pin(_: Chip.Admission) void {}
            };
            const allocator = std.testing.allocator;
            var vtable = allocator.vtable.*;
            vtable.resize = @ptrFromInt(2);
            const previous: std.mem.Allocator = .{ .ptr = allocator.ptr, .vtable = &vtable };
            const ram: RAM_Range = .{ .start = 4096, .end = std.math.maxInt(usize) };
            var candidate: Controller = .{};
            const initialized = rtos.TestScheduler.swap_initialized(true);
            defer _ = rtos.TestScheduler.swap_initialized(initialized);
            defer active = null;

            {
                try Radio.init(previous);
                defer Radio.deinit();
                try std.testing.expectError(error.AllocatorNotResident, candidate.prepare_start(
                    allocator,
                    ram,
                    Probe.admit,
                    Probe.pin,
                    null,
                ));
                try std.testing.expectEqual(Phase.idle, candidate.phase);
                try std.testing.expect(active == null);
            }

            // The first owner's single release must leave no reference behind.
            // Otherwise the retry would still see the rejected vtable.
            _ = try candidate.prepare_start(allocator, ram, Probe.admit, Probe.pin, null);
            defer Radio.deinit();
            try std.testing.expectEqual(Phase.starting, candidate.phase);
            try std.testing.expect(active == &candidate);
        }

        pub fn test_scheduler() !void {
            if (!@hasDecl(microzig, "ble_scheduler_test")) return error.SkipZigTest;
            comptime std.debug.assert(!coex_enabled and microzig.options.hal.radio.radios.ble);

            const Entry = struct {
                fn run(_: ?*anyopaque) callconv(.c) noreturn {
                    unreachable; // The host scheduler does not switch stacks.
                }
            };
            var accounting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
            blob_osi.gpa = accounting.allocator();
            defer blob_osi.gpa = undefined;
            var instance: Controller = .{};
            active = &instance;
            defer active = null;
            var caller: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
            rtos.TestScheduler.init(&caller);

            var handle: ?*anyopaque = null;
            const entry: *anyopaque = @ptrCast(@constCast(&Entry.run));
            try std.testing.expectEqual(-1, ext_funcs.task_create(entry, "ble", 0, null, 1, @ptrCast(&handle), 0));
            if (@import("builtin").mode == .debug)
                try std.testing.expectEqual(-1, ext_funcs.task_create(entry, "ble", std.math.maxInt(u32), null, 1, @ptrCast(&handle), 0));
            accounting.fail_index = 0;
            try std.testing.expectEqual(-1, ext_funcs.task_create(entry, "ble", 512, null, 1, @ptrCast(&handle), 0));
            accounting.fail_index = std.math.maxInt(usize);
            try std.testing.expectError(error.OutOfMemory, rtos.spawn(accounting.allocator(), Entry.run, .{null}, .{
                .stack_size = std.math.maxInt(usize),
            }));
            try std.testing.expectEqual(null, handle);
            try std.testing.expectEqual(0, accounting.allocations);

            try std.testing.expectEqual(1, ext_funcs.task_create(entry, "ble", 512, null, 1, @ptrCast(&handle), 0));
            const task = instance.live_tasks.?;
            var queue: rtos.PriorityWaitQueue = .{};
            var waiter: rtos.PriorityWaitQueue.Waiter = .{ .task = task };
            rtos.TestScheduler.park(&queue, &waiter);
            try std.testing.expect(rtos.TestScheduler.has_sleepers());
            try std.testing.expect(queue.list.first != null);

            ext_funcs.task_delete(handle);
            try std.testing.expect(!rtos.TestScheduler.has_sleepers());
            try std.testing.expect(queue.list.first == null and queue.list.last == null);
            try std.testing.expectEqual(1, accounting.allocations);
            try std.testing.expectEqual(1, accounting.deallocations);
            try std.testing.expectEqual(accounting.allocated_bytes, accounting.freed_bytes);
        }

        pub fn test_task_lifetime() !void {
            if (!@hasDecl(microzig, "ble_scheduler_test")) return error.SkipZigTest;
            const test_context = microzig.radio_test;
            const expect = std.testing.expect;
            const expect_equal = std.testing.expectEqual;
            const Race = struct {
                var handle: ?*anyopaque = null;
                var detaching: *rtos.Task = undefined;

                fn delete_at_publish() void {
                    const id = handle orelse return;
                    test_context.on_unmask = null;
                    const self = active.?;
                    const task = self.live_tasks.?;
                    std.debug.assert(self.blob_task == task and task.ble.handle == id and task.state == .ready);
                    ext_funcs.task_delete(id);
                }

                fn delete_at_detach() void {
                    test_context.on_unmask = null;
                    const self = active.?;
                    std.debug.assert(self.live_tasks == null and self.blob_task == null and detaching.state == .exited);
                    ext_funcs.task_delete(handle);
                }

                fn run(_: ?*anyopaque) callconv(.c) noreturn {
                    unreachable; // The host scheduler does not switch stacks.
                }
            };

            var accounting = std.testing.FailingAllocator.init(std.testing.allocator, .{});
            blob_osi.gpa = accounting.allocator();
            defer blob_osi.gpa = undefined;
            var instance: Controller = .{};
            active = &instance;
            defer active = null;
            var caller: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
            rtos.TestScheduler.init(&caller);
            defer test_context.on_unmask = null;
            const entry: *anyopaque = @ptrCast(@constCast(&Race.run));

            try expect_equal(-1, ext_funcs.task_create(entry, "ble", 512, null, 1, null, 0));
            active = null;
            try expect_equal(-1, ext_funcs.task_create(entry, "ble", 512, null, 1, @ptrCast(&Race.handle), 0));
            active = &instance;
            instance.next_task_handle = std.math.maxInt(usize);
            try expect_equal(-1, ext_funcs.task_create(entry, "ble", 512, null, 1, @ptrCast(&Race.handle), 0));
            instance.next_task_handle = 1;
            try expect_equal(0, accounting.allocations);

            Race.handle = null;
            test_context.on_unmask = Race.delete_at_publish;
            try expect_equal(1, ext_funcs.task_create(entry, "ble", 512, null, 1, @ptrCast(&Race.handle), 0));
            try expect_equal(1, accounting.deallocations);
            try expect(instance.stack_high_water() == null);

            const stale = Race.handle;
            try expect_equal(1, ext_funcs.task_create(entry, "ble", 512, null, 1, @ptrCast(&Race.handle), 0));
            try expect(stale != Race.handle);
            ext_funcs.task_delete(stale);
            Race.detaching = instance.live_tasks.?;
            @memset(Race.detaching.stack, paint_stack.?);
            Race.detaching.stack[Race.detaching.stack.len - 1] = 0;
            try expect_equal(1, instance.stack_high_water().?.used);
            {
                var queue: rtos.PriorityWaitQueue = .{};
                var waiter: rtos.PriorityWaitQueue.Waiter = .{ .task = Race.detaching };
                rtos.TestScheduler.park(&queue, &waiter);
                var hptw = false;
                queue.wake_one(&hptw);
                try expect(Race.detaching.state == .ready and Race.detaching.wait == .none);
            }
            test_context.on_unmask = Race.delete_at_detach;
            ext_funcs.task_delete(Race.handle);
            try expect_equal(2, accounting.deallocations);
            try expect(instance.stack_high_water() == null);

            for ([_]bool{ false, true }) |explicit_handle| {
                try expect_equal(1, ext_funcs.task_create(entry, "ble", 512, null, 1, @ptrCast(&Race.handle), 0));
                const task = instance.live_tasks.?;
                rtos.TestScheduler.yield_current(.reschedule);
                try expect_equal(task, rtos.get_current_task());
                try expect_equal(Race.handle, npl.current_task());
                ext_funcs.task_delete(if (explicit_handle) Race.handle else null);
                try expect_equal(&caller, rtos.get_current_task());
                try expect_equal(.exited, task.state);
                try expect(instance.stack_high_water() == null);
                try expect_equal(accounting.allocations - 1, accounting.deallocations);
                ext_funcs.task_delete(Race.handle);
                try expect_equal(accounting.allocations - 1, accounting.deallocations);
                reap_tasks(&instance.npl_state);
                try expect_equal(accounting.allocations, accounting.deallocations);
            }
            try expect_equal(accounting.allocated_bytes, accounting.freed_bytes);
        }

        pub fn test_callback_errors() !void {
            if (!@hasDecl(microzig, "ble_scheduler_test")) return error.SkipZigTest;
            try security_hardware.test_failures();
            const Fake = struct {
                fn interrupt(_: ?*anyopaque) callconv(.c) void {}
            };
            const expect = std.testing.expectEqual;
            blob_osi.gpa = std.mem.Allocator.failing;
            defer blob_osi.gpa = undefined;
            try expect(null, ext_funcs.malloc(16));
            try expect(null, ext_funcs.malloc(std.math.maxInt(usize)));
            var handle: ?*anyopaque = null;
            const source = Chip.interrupt_sources[0];
            try expect(0x102, ext_funcs.intr_alloc(-1, 0, Fake.interrupt, null, &handle));
            try expect(0x103, ext_funcs.intr_alloc(source, 0, Fake.interrupt, null, &handle));
            try expect(0x102, ext_funcs.intr_free(&handle));
            var instance: Controller = .{};
            active = &instance;
            defer active = null;
            for (&instance.isrs) |_| try expect(0, ext_funcs.intr_alloc(source, 0, Fake.interrupt, null, &handle));
            try expect(0x105, ext_funcs.intr_alloc(source, 0, Fake.interrupt, null, &handle));
            var stale = handle;
            try expect(0, ext_funcs.intr_free(&handle));
            try expect(0x102, ext_funcs.intr_free(&stale));
            try expect(null, stale);
        }

        pub fn test_hci_loss() !void {
            if (!@hasDecl(microzig, "ble_scheduler_test")) return error.SkipZigTest;
            const expect = std.testing.expectEqual;
            const Fake = struct {
                var instance: *Controller = undefined;
                var result: ?(Error!Packet) = null;
                var copies: usize = 0;
                var frees: usize = 0;

                fn receive_on_unmask() void {
                    microzig.radio_test.on_unmask = null;
                    result = instance.receive(0);
                }
                fn copy(_: *abi.Mbuf, _: c_int, _: c_int, _: [*]u8) c_int {
                    copies += 1;
                    return -1;
                }
                fn free(_: *abi.Mbuf) c_int {
                    frees += 1;
                    return 0;
                }
            };
            var instance: Controller = .{ .phase = .enabled };
            instance.queue = .init(&instance.storage);
            const packet: Packet = .{ .kind = .event, .len = 0, .bytes = @splat(0) };
            for (&instance.storage) |_| try expect(0, push(&instance, packet));
            Fake.instance = &instance;
            Fake.result = null;
            defer microzig.radio_test.on_unmask = null;
            microzig.radio_test.on_unmask = Fake.receive_on_unmask;
            try expect(-1, push(&instance, packet));
            try std.testing.expectError(error.ReceiveOverflow, Fake.result orelse return error.TestUnexpectedResult);

            var incoming: extern struct { mbuf: abi.Mbuf, header: abi.PacketHeader } = undefined;
            Fake.copies = 0;
            Fake.frees = 0;
            var caller: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
            for ([_]u16{ @sizeOf(Packet) + 1, 1 }) |len| {
                rtos.TestScheduler.init(&caller);
                instance.queue = .init(&instance.storage);
                incoming.header.len = len;
                instance.overflow = false;
                var receiver: rtos.Task = .{ .context = undefined, .stack = &.{}, .priority = .lowest };
                {
                    const cs = cs_enter();
                    defer cs.leave();
                    var hptw = false;
                    rtos.make_ready(&receiver, &hptw);
                }
                var waiter: rtos.PriorityWaitQueue.Waiter = .{ .task = &receiver };
                rtos.TestScheduler.park(&instance.queue.type_erased.getters, &waiter);
                try std.testing.expect(rtos.TestScheduler.has_sleepers());
                {
                    const isr = rtos.TestScheduler.enter_isr();
                    defer isr.leave();
                    try expect(-1, receive_acl_with(&incoming.mbuf, &instance, Fake.copy, Fake.free));
                }
                try expect(.ready, receiver.state);
                try std.testing.expect(!rtos.TestScheduler.has_sleepers());
                try std.testing.expectError(error.ReceiveOverflow, instance.receive(0));
            }
            try expect(1, Fake.copies);
            try expect(2, Fake.frees);
        }

        // IDF marks osi_assert_wrapper, osi_random_wrapper and esp_reset_modem IRAM_ATTR;
        // the controller calls them from its IRAM code.
        fn controller_assert(_: u32, _: [*:0]const u8, _: u32, _: u32) linksection(".ram_text") callconv(.c) void {
            fail_assertion();
        }
        noinline fn fail_assertion() noreturn {
            @branchHint(.cold);
            @panic("BLE controller assertion");
        }
        fn intr_alloc(source: c_int, _: c_int, callback: *const fn (?*anyopaque) callconv(.c) void, arg: ?*anyopaque, out: *?*anyopaque) callconv(.c) c_int {
            require_task();
            if (!supports_source(Chip.interrupt_sources, source)) {
                if (!host_test) std.log.scoped(.esp_ble).err("controller requested unsupported interrupt source {d}", .{source});
                return invalid_arg;
            }
            const cs = cs_enter();
            defer cs.leave();
            const self = active orelse return invalid_state;
            for (&self.isrs) |*slot| {
                if (slot.* != null) continue;
                const src: microzig.cpu.interrupt.Source = @fromBackingInt(@as(u7, @intCast(source)));
                slot.* = .{ .source = src, .callback = callback, .arg = arg };
                out.* = slot;
                if (!host_test) {
                    microzig.cpu.interrupt.map(src, .interrupt29);
                    microzig.cpu.interrupt.set_type(.interrupt29, .level);
                    microzig.cpu.interrupt.set_priority(.interrupt29, .highest);
                    microzig.cpu.interrupt.enable(.interrupt29);
                }
                return 0;
            }
            return not_found;
        }
        fn intr_free(handle: *?*anyopaque) callconv(.c) c_int {
            require_task();
            const cs = cs_enter();
            defer cs.leave();
            const value = handle.* orelse return invalid_arg;
            handle.* = null;
            const self = active orelse return invalid_arg;
            for (&self.isrs) |*slot| {
                if (@as(*anyopaque, @ptrCast(slot)) != value) continue;
                const isr = slot.* orelse return invalid_arg;
                slot.* = null;
                for (self.isrs) |other| {
                    if (other != null and other.?.source == isr.source) return 0;
                }
                if (!host_test) microzig.cpu.interrupt.map(isr.source, null);
                return 0;
            }
            return invalid_arg;
        }
        pub const interrupt_handler: microzig.cpu.InterruptHandler = .{ .c = struct {
            fn handler(_: *microzig.cpu.TrapFrame) linksection(".ram_text") callconv(.c) void {
                if (comptime !microzig.options.hal.radio.radios.ble)
                    @compileError("select hal.radio.radios.ble=true to use the BLE interrupt handler");
                const self = active orelse return;
                const status = microzig.cpu.interrupt.Status.init();
                for (self.isrs) |slot| if (slot) |isr| {
                    if (status.is_set(isr.source)) isr.callback(isr.arg);
                };
            }
        }.handler };

        noinline fn fail(comptime message: []const u8) noreturn {
            @branchHint(.cold);
            @panic(message);
        }

        inline fn require_task() void {
            if (@call(.always_inline, callbacks.in_isr, .{}))
                fail("BLE controller called a task-only hook from an ISR");
        }

        inline fn hook_allocator() std.mem.Allocator {
            // Admission requires an attached, resident shared heap before the
            // callbacks are registered. The route cannot change afterward.
            return if (coex_enabled)
                @call(.always_inline, shared_heap.route, .{}) orelse fail("BLE shared heap not attached")
            else
                blob_osi.callback_allocator();
        }

        fn hook_malloc(len: usize) linksection(".ram_text") callconv(.c) ?*anyopaque {
            require_task();
            const alloc_len = blob_osi.prefixed_len(len) orelse return null;
            const buf = hook_allocator().rawAlloc(alloc_len, blob_osi.allocation_alignment, @returnAddress()) orelse return null;
            return blob_osi.store_prefix(buf, len);
        }

        fn hook_free(ptr: ?*anyopaque) linksection(".ram_text") callconv(.c) void {
            require_task();
            if (ptr == null) return;
            hook_allocator().rawFree(blob_osi.prefixed_buffer(ptr.?), blob_osi.allocation_alignment, @returnAddress());
        }

        fn hook_task_create(entry: ?*anyopaque, name: [*c]const u8, stack: u32, arg: ?*anyopaque, priority: u32, handle: ?*anyopaque, _: u32) callconv(.c) i32 {
            require_task();
            // In the pinned IDF v6.1 controller archives, r_ble_controller_enable
            // passes the address of its saved handle. r_ble_log_async_init also
            // passes storage for its worker handle.
            const out: *?*anyopaque = @ptrCast(@alignCast(handle orelse return task_create_failed));
            const self = active orelse return task_create_failed;
            const id: *anyopaque = reserve: {
                const cs = cs_enter();
                defer cs.leave();
                // Odd opaque handles stay distinct from native task IDs and
                // are never reused, even when the allocator reuses a stack.
                const next = self.next_task_handle;
                self.next_task_handle = std.math.add(usize, next, 2) catch return task_create_failed;
                break :reserve @ptrFromInt(next);
            };
            const task = blob_osi.spawn_task(entry, name, stack, arg, priority, true) orelse return task_create_failed;

            const enabled = rtos.interrupts_enabled();
            const cs = cs_enter();
            defer cs.leave();
            task.ble = .{ .handle = id, .next = self.live_tasks };
            self.live_tasks = task;
            if (paint_stack != null and self.blob_task == null) self.blob_task = task;
            out.* = id;
            var hptw = false;
            rtos.make_ready(task, &hptw);
            rtos.reschedule_if_needed(hptw, enabled);
            // It may already have exited and been reclaimed after scheduling.
            return 1;
        }

        fn hook_task_delete(handle: ?*anyopaque) callconv(.c) void {
            require_task();
            rtos.require_reap_context();
            const self = active orelse return;
            const current = rtos.get_current_task();
            // IDF v6.1.1 FreeRTOS tasks.c interprets null as self-delete.
            const id = handle orelse current.ble.handle orelse return;
            const task = detach: {
                const cs = cs_enter();
                defer cs.leave();
                var link = &self.live_tasks;
                while (link.*) |task| : (link = &task.ble.next) {
                    if (task.ble.handle != id) continue;
                    rtos.require_unowned_task(task);
                    link.* = task.ble.next;
                    if (paint_stack != null and self.blob_task == task) self.blob_task = null;
                    if (task == current) {
                        task.ble.next = self.retired_tasks;
                        self.retired_tasks = task;
                        // The RTOS switches stacks before the callout worker can
                        // reclaim the retired task.
                        if (host_test) rtos.TestScheduler.yield_current(.exit) else rtos.yield_from_cs(.exit);
                        return;
                    }
                    rtos.detach_task(task);
                    break :detach task;
                }
                return;
            };
            rtos.free_exited_task(blob_osi.callback_allocator(), task);
        }

        fn reap_tasks(state: *npl.State) void {
            rtos.require_reap_context();
            const self: *Controller = @fieldParentPtr("npl_state", state);
            var next = pending: {
                const cs = cs_enter();
                defer cs.leave();
                const first = self.retired_tasks;
                self.retired_tasks = null;
                break :pending first;
            };
            while (next) |task| {
                next = task.ble.next;
                rtos.free_exited_task(blob_osi.callback_allocator(), task);
            }
        }

        fn random() linksection(".ram_text") callconv(.c) u32 {
            return rng.random_u32_spaced();
        }
    };
}

fn receive_timeout(ms: u32) rtos.Timeout {
    return if (ms == 0) .non_blocking else .{ .after = .from_ms_at_least(ms) };
}

test "BLE controller transport milliseconds advance across SYSTIMER rollover" {
    if (!@hasDecl(microzig, "ble_scheduler_test")) return error.SkipZigTest;
    const TestCore = Core(struct {
        pub const InitError = error{};
    });
    const systimer = @import("../../systimer.zig");
    const timeline = systimer.TestTimeline;
    timeline.reset();
    defer timeline.reset();

    var controller: TestCore.Controller = .{};
    const transport = controller.transport();
    const wrap: u64 = 1 << 52;
    const ticks_per_ms = 1_000 * systimer.ticks_per_us();
    timeline.set_samples(@intCast(wrap - ticks_per_ms - 1), 1);
    try std.testing.expectEqual(wrap / ticks_per_ms - 1, transport.now_ms());
    timeline.set_samples(0, ticks_per_ms);
    try std.testing.expectEqual(wrap / ticks_per_ms + 1, transport.now_ms());
}

test "H2 BLE controller receive preserves an explicit poll and covers the tick phase" {
    if (!@hasDecl(microzig, "ble_scheduler_test") or @import("../../compatibility.zig").chip != .esp32_h2)
        return error.SkipZigTest;
    try std.testing.expectEqual(100, rtos.Duration.tick_hz);
    try std.testing.expectEqual(.non_blocking, receive_timeout(0));
    try std.testing.expectEqual(2, receive_timeout(1).after.to_ticks());
    try std.testing.expectEqual(2, receive_timeout(10).after.to_ticks());
    try std.testing.expectEqual(3, receive_timeout(11).after.to_ticks());
    try std.testing.expectEqual(410_001, receive_timeout(4_100_000).after.to_ticks());
    try std.testing.expectEqual(429_496_731, receive_timeout(0xffffffff).after.to_ticks());
}

extern fn phy_param_track_tot(bool, bool) void;

fn track_phy() void {
    // IDF v6.1.1 esp_phy/Kconfig ESP_PHY_PLL_TRACK_PERIOD_MS defaults to 1 s.
    while (true) {
        rtos.sleep(.from_ms_at_least(1000));
        phy_param_track_tot(false, true);
    }
}

fn common_config(comptime Config: type) Config {
    var cfg = std.mem.zeroes(Config);
    // IDF v6.1 esp32c6/esp_bt.h CONFIG_VERSION.
    cfg.config_version = 0x20260123;
    cfg.config_magic = 0x5a5aa5a5;
    cfg.ble_ll_resolv_list_size = 4;
    cfg.ble_hci_evt_hi_buf_count = 16;
    cfg.ble_hci_evt_lo_buf_count = 8;
    cfg.ble_ll_sync_list_cnt = 5;
    cfg.ble_ll_sync_cnt = 1;
    cfg.ble_ll_rsp_dup_list_count = 20;
    cfg.ble_ll_adv_dup_list_count = 20;
    cfg.ble_ll_sca = 60;
    // IDF v6.1.1 Kconfig.in BT_LE_DFT_TX_POWER_LEVEL_DBM defaults to +9 dBm
    // on both chips (esp_bt.h BT_CONTROLLER_INIT_CONFIG_DEFAULT).
    cfg.ble_ll_tx_pwr_dbm = 9;
    cfg.ch39_txpwr = 9;
    cfg.ble_ll_scan_phy_number = 1;
    cfg.ble_ll_conn_def_auth_pyld_tmo = 3000;
    cfg.ble_ll_jitter_usecs = 16;
    cfg.ble_ll_sched_max_adv_pdu_usecs = 376;
    cfg.ble_ll_sched_direct_adv_max_usecs = 502;
    cfg.ble_ll_sched_adv_max_usecs = 852;
    cfg.ble_scan_rsp_data_max_len = 31;
    cfg.ble_ll_cfg_num_hci_cmd_pkts = 1;
    cfg.ble_ll_ctrl_proc_timeout_ms = 40000;
    cfg.nimble_max_connections = 1;
    cfg.ble_whitelist_size = 8;
    cfg.ble_acl_buf_size = 255;
    cfg.ble_acl_buf_count = 12;
    cfg.ble_hci_evt_buf_size = 257;
    cfg.ble_multi_adv_instances = 1;
    cfg.ble_ext_adv_max_size = 31;
    cfg.controller_task_stack_size = 8192;
    cfg.controller_task_prio = @intCast(@min(@as(u32, 23), @as(u32, @backingInt(rtos.Priority.highest))));
    cfg.cca_rssi_thresh = 196;
    cfg.ble_scan_classify_filter_enable = 1;
    cfg.csa2_select = 1;
    cfg.scan_backoff_upperlimitmax = 256;
    cfg.vhci_enabled = 1;
    cfg.fast_conn_data_tx_en = 1;
    cfg.adv_rsv_cnt = 1;
    cfg.conn_rsv_cnt = 1;
    // BT_LL_CTRL_PRIO_LVL_CFG with the Kconfig defaults: sync and periodic advertising at
    // medium (1), advertising at low (0) (esp_bt_cfg.h, esp32c6/Kconfig.in). The other fields
    // added in v6.1 stay 0, their Kconfig defaults.
    cfg.priority_level_cfg = 1 << 4 | 1 << 2;
    return cfg;
}

test "BLE admission checks each allocator entry used by the controller" {
    const allocator = std.testing.allocator;
    var vtable = allocator.vtable.*;
    const ram: RAM_Range = .{ .start = 4096, .end = std.math.maxInt(usize) };
    const candidate: std.mem.Allocator = .{ .ptr = allocator.ptr, .vtable = &vtable };
    try check_allocator_residency(candidate, ram);
    inline for (.{ "alloc", "resize", "free" }) |entry| {
        @field(vtable, entry) = @ptrFromInt(2);
        try std.testing.expectError(error.AllocatorNotResident, check_allocator_residency(candidate, ram));
        vtable = allocator.vtable.*;
    }
}
