//! A Thread node that a Bluetooth LE central gives its network, with both radios in one image.
//!
//! The node advertises as `MZ-THREAD`. A central connects, pairs, and writes an active dataset to
//! characteristic FFF1 in the chunks of `thread_commissioning_protocol.zig`. The node joins that
//! network while the connection stays open, and characteristic FFF2 reads and notifies its state.
//! OpenThread's command line is on USB Serial/JTAG, as in `openthread_cli.zig`, `crypto` included,
//! with a status line every few seconds.
//!
//! The settings are in the data partition `openthread`. The README describes it, the GATT service, and
//! what the pairing protects.
//!
//! The main task owns OpenThread and the 802.15.4 radio. A task above it owns the Bluetooth host.
//! They share only `shared`, whose mutex neither holds across a call into its own stack.
const std = @import("std");
const microzig = @import("microzig");
const openthread = @import("openthread");
const crypto_provider = openthread.crypto_provider;
const cli = @import("openthread_console").CommandLine(openthread, Board);
const crypto_options = @import("thread_crypto_options");
const ecc_provider = @import("ecc_provider.zig");
const ecc_binding = @import("ecc_binding.zig");
const ble_time = @import("ble_time.zig");
const protocol = @import("thread_commissioning_protocol.zig");
const stack_usage = @import("stack_usage.zig");

const hal = microzig.hal;
const radio = hal.radio;
const rtos = hal.rtos;
const ble = radio.bluetooth;
const gatt = ble.host.gatt;
const usj = hal.usb_serial_jtag;
const c = openthread.c;
const Flash = hal.drivers.Flash;
const is_h2 = hal.compatibility.chip == .esp32_h2;

/// Radio code that must run from RAM may not reach a panic handler in flash. The port logs the trap.
pub const panic = std.debug.no_panic;
pub const std_options = microzig.std_options(.{
    .log_level = .info,
    .logFn = log,
    .log_scope_levels = &.{ .{ .scope = .esp_radio_osi, .level = .err }, .{ .scope = .esp_radio_timer, .level = .err } },
});
pub const esp_ieee802154_portable: radio.Portable802154 = .{ .wake = .cpu_interrupt_1 };
pub const ieee802154_enhanced = true;
pub const rng_sar_entropy = true;
pub const microzig_options: microzig.Options = .{
    .cpu = .{ .interrupt_stack = .{ .enable = true, .size = radio.ieee802154_portable.minimum_interrupt_stack } },
    .interrupts = .{
        .interrupt28 = ble.interrupt_handler,
        .interrupt29 = radio.ieee802154_portable.interrupt_handler,
        .interrupt30 = if (is_h2) null else radio.interrupt_handler,
        .interrupt31 = rtos.interrupt_handler,
    },
    .hal = .{
        .usb_serial_jtag_log_hold_size = 0,
        .rtos = .{
            .enable = true,
            .priority_bits = 5,
            .preempt_same_priority_tasks_on_tick = true,
            .paint_stack_byte = 0xa5,
        },
        .radio = .{ .radios = .{ .wifi = false, .ble = true, .ieee802154 = true } },
    },
};
/// The crypto of `openthread_cli.zig`: SHA-256 on the SHA accelerator, with a block the
/// accelerator does not finish repeated in software, and P-256 on the ECC accelerator by the
/// image's binding and secret policy (`ecc_provider.zig`), with Mbed TLS software for what that
/// path refuses or faults on. The multiplication runs above the Bluetooth host (`multiply_p256`).
pub const openthread_crypto: crypto_provider.Provider = .{
    .Sha256 = crypto_provider.BlockSha256(sha256_block),
    .p256 = .{ .multiply = multiply_p256 },
    .fault_policy = .{ .sha256 = .retry_software, .p256 = .retry_software },
    .diagnostics = &crypto_diagnostics,
    .fatal = crypto_fatal,
};
var crypto_diagnostics: crypto_provider.Diagnostics = .{};

const clock_config: hal.clocks.Config = .init_comptime(if (is_h2) 96_000_000 else 160_000_000);

pub fn init() void {
    hal.init_sequence(clock_config);
}

comptime {
    _ = microzig.export_startup();
}

/// Above the heaviest call path from `main`. The H2 has less RAM, and its heap needs the rest.
const main_stack_len = if (is_h2) 16 * 1024 else 32 * 1024;
/// The build checks that `serve_ble` fits.
const ble_stack_len = 8 * 1024;
/// Below the controller's tasks, and above the main task, which never sleeps.
const ble_priority: rtos.Priority = @fromBackingInt(4);
const p256_priority: rtos.Priority = @fromBackingInt(5);
/// The host paces pairing by its polls, which may be 13 ms apart at most.
const ble_poll_ms = 13;
const status_period_us = 5_000_000;

const sector_count = 5;
const partition_subtype: hal.partition_table.DataSubtype = @fromBackingInt(0x40);
const Store = microzig.drivers.kv_store.Store(
    Flash,
    openthread.settings.Key,
    openthread.settings.store_options(Flash, sector_count, .{}),
);

extern var microzig_heap_start: u8;

var heap: radio.SharedHeap = undefined;
var main_stack: stack_usage.Main = undefined;
var ieee802154: radio.ieee802154_portable.Radio = .{};
var node: openthread.Node(.{ .Settings = Store }) = undefined;
var controller: ble.Controller = .{};
var provider: ble.SecurityProvider = .{};
var host: ble.host.Host = undefined;
var ble_task: *rtos.Task = undefined;

/// What the two tasks tell each other.
var shared: struct {
    mutex: rtos.Mutex = .{},
    /// From the Bluetooth task, until the main task takes it.
    dataset: ?protocol.Dataset = null,
    /// From the main task.
    status: protocol.Status = .{},
    /// From the Bluetooth task.
    link: Link = .{},

    const Link = struct {
        connected: bool = false,
        encrypted: bool = false,
        disconnects: u32 = 0,
        last_disconnect: ?u8 = null,
        errors: u32 = 0,
        last_error: ?ble.host.Error = null,
    };
} = .{};

/// USB Serial/JTAG, as the shared command line uses it. The port does not say when a host opens it.
const Board = struct {
    /// A transfer that ends in a full packet needs an empty one after it.
    var unterminated = false;

    /// RAM is short with both radios in the image.
    pub const output_len = 4 * 1024;

    pub fn connection() ?u32 {
        return 0;
    }

    pub const read = usj.read;

    pub fn write(bytes: []const u8) usize {
        if (bytes.len == 0 or usj.tx_fifo_full()) return 0;
        const packet = bytes[0..@min(bytes.len, 64)];
        for (packet) |byte| usj.tx_fifo_write(byte);
        unterminated = true;
        return packet.len;
    }

    pub fn flush() void {
        if (!unterminated or usj.tx_fifo_full()) return;
        usj.tx_fifo_flush();
        unterminated = false;
    }

    pub fn run_command(command: []const u8) bool {
        if (std.mem.eql(u8, command, "crypto")) {
            print_crypto();
            return true;
        }
        if (!std.mem.eql(u8, command, "memory")) return false;
        const usage = heap.heap.usage();
        cli.out.print(
            "main stack: {d} of {d} bytes never used\r\nBluetooth stack: {d} of {d} bytes never used\r\n" ++
                "heap: {d} bytes free, {d} of {d} used at the peak\r\nDone\r\n> ",
            .{
                main_stack.untouched(),
                main_stack.len(),
                stack_usage.task_untouched(ble_task),
                ble_task.stack.len,
                heap.heap.free_heap(),
                usage.peak_used,
                usage.pool,
            },
        );
        return true;
    }

    /// As `openthread_cli.zig` prints it.
    fn print_crypto() void {
        var buffer: [ecc_provider.whole.Tally.report_max]u8 = undefined;
        cli.out.write(ecc_provider.tally.report(&buffer));
        const p256 = crypto_provider.counts(.p256);
        const sha256 = crypto_provider.counts(.sha256);
        cli.out.print("P-256 provider: faults={d} retries={d}\r\nSHA-256 provider: faults={d} retries={d}\r\n", .{
            p256.faults, p256.retries, sha256.faults, sha256.retries,
        });
        var cost: [10]u8 = undefined;
        const secret_cost: []const u8 = if (!crypto_options.secret)
            "null"
        else if (ecc_provider.secret_max_us == ecc_binding.test_cost)
            "unmeasured"
        else
            std.fmt.bufPrint(&cost, "{d}", .{ecc_provider.secret_max_us}) catch unreachable;
        cli.out.print("P-256 binding: public_max_us={?d} secret_max_us={s} secret_qualified={} revision={?d} chip_revision={d}\r\nDone\r\n> ", .{
            crypto_options.public_max_us, secret_cost, ecc_provider.secret_qualified, crypto_options.revision, ecc_provider.chip_revision(),
        });
    }

    pub const now_us = ble_time.now_us;
};

pub fn main() void {
    run() catch |err| stop(@errorName(err));
}

fn run() !noreturn {
    const stack_bottom = @intFromPtr(microzig.utilities.end_of_stack) - main_stack_len;
    main_stack = .paint(stack_bottom);
    std.log.info("Thread commissioning over Bluetooth LE on {t}", .{hal.compatibility.chip});
    if (microzig.config.has_board and @hasDecl(microzig.board, "antenna")) {
        const antenna = @import("antenna_options").antenna;
        microzig.board.antenna.apply(@field(microzig.board.antenna.Selection, @tagName(antenna)));
    }

    heap = try .init(free_ram(stack_bottom));
    try radio.attach_shared_heap(&heap);
    const allocator = heap.heap.allocator();
    try controller.start(allocator);
    try ieee802154.init(allocator);
    // Before `node.init` initialises the OpenThread instance, so before its first request.
    ecc_provider.start();
    try node.init(.{
        .radio = ieee802154.ieee802154_radio(),
        .clock = hal.drivers.clock_device(),
        .flash = try init_flash(),
        .entropy = fill_random,
        .sar_entropy = hal.rng.sar_entropy,
        .eui64 = hal.efuse.read_eui64(),
        .aes = encrypt_block,
        .fatal = fatal,
    });
    openthread.cli.init(node.instance, cli.out.reply);

    var commissioning: Commissioning = .{};
    if (c.otDatasetIsCommissioned(node.instance)) commissioning.status.failure = start_thread();
    commissioning.update();
    ble_task = try rtos.spawn(allocator, run_ble, .{}, .{
        .name = "ble_host",
        .priority = ble_priority,
        .stack_size = ble_stack_len,
    });

    var next_status_us = Board.now_us() + status_period_us;
    while (true) {
        cli.step(&node);
        var dataset: protocol.Dataset = .{};
        if (take_dataset(&dataset)) {
            defer dataset.wipe();
            commissioning.apply(&dataset);
        }
        commissioning.update();
        if (Board.now_us() < next_status_us) continue;
        next_status_us += status_period_us;
        commissioning.print();
    }
}

/// What the static data and the main stack leave.
fn free_ram(stack_bottom: usize) []u8 {
    const start = std.mem.alignForward(usize, @intFromPtr(&microzig_heap_start), 16);
    const len = @min(stack_bottom - start, radio.SharedHeap.max_buffer_len);
    return @as([*]u8, @ptrFromInt(start))[0..len];
}

/// The Thread side of the example, on the main task.
const Commissioning = struct {
    status: protocol.Status = .{},
    attachment: protocol.Attachment = .{},

    /// Replace the network with another, without a restart. A dataset that OpenThread refuses leaves
    /// the network as it was.
    fn apply(self: *Commissioning, dataset: *const protocol.Dataset) void {
        self.status.datasets +%= 1;
        self.status.failure = if (is_active(dataset)) start_thread() else self.replace(dataset);
    }

    /// OpenThread takes a dataset's channel, PAN ID and key into use at once only while Thread is off.
    /// An update that is pending for the old network would replace the new one when its delay ends. It
    /// goes first, so that a power cut between the two leaves the node in the old network.
    fn replace(self: *Commissioning, dataset: *const protocol.Dataset) protocol.Failure {
        var tlvs: c.otOperationalDatasetTlvs = std.mem.zeroes(c.otOperationalDatasetTlvs);
        defer std.crypto.secureZero(u8, &tlvs.mTlvs);
        @memcpy(tlvs.mTlvs[0..dataset.len], dataset.slice());
        tlvs.mLength = dataset.len;
        const was_on = c.otThreadGetDeviceRole(node.instance) != c.OT_DEVICE_ROLE_DISABLED;
        if (c.otThreadSetEnabled(node.instance, false) != c.OT_ERROR_NONE) return .start_failed;
        self.attachment.update(.waiting);
        const no_dataset = std.mem.zeroes(c.otOperationalDatasetTlvs);
        if (c.otDatasetSetPendingTlvs(node.instance, &no_dataset) == c.OT_ERROR_NONE and
            c.otDatasetSetActiveTlvs(node.instance, &tlvs) == c.OT_ERROR_NONE) return start_thread();
        if (was_on and start_thread() != .none) return .start_failed;
        return .dataset_refused;
    }

    /// Publish the state, and count a lost network.
    fn update(self: *Commissioning) void {
        const state: protocol.State = switch (c.otThreadGetDeviceRole(node.instance)) {
            c.OT_DEVICE_ROLE_DISABLED => .waiting,
            c.OT_DEVICE_ROLE_CHILD => .child,
            c.OT_DEVICE_ROLE_ROUTER => .router,
            c.OT_DEVICE_ROLE_LEADER => .leader,
            else => .joining,
        };
        self.status.state = state;
        self.status.rloc16 = if (state.is_attached()) c.otThreadGetRloc16(node.instance) else protocol.Status.no_rloc16;
        self.attachment.update(state);
        shared.mutex.lock();
        defer shared.mutex.unlock();
        shared.status = self.status;
    }

    fn print(self: *const Commissioning) void {
        const link = link: {
            shared.mutex.lock();
            defer shared.mutex.unlock();
            break :link shared.link;
        };
        cli.out.print(
            "STATUS s={d} state={t} rloc16={x:0>4} failure={t} datasets={d} detaches={d} ble={s} ble_disconnects={d}",
            .{
                Board.now_us() / std.time.us_per_s, self.status.state,      self.status.rloc16,                                                               self.status.failure,
                self.status.datasets,               self.attachment.losses, if (!link.connected) "off" else if (link.encrypted) "encrypted" else "connected", link.disconnects,
            },
        );
        if (link.last_disconnect) |reason| cli.out.print(" ble_reason={x:0>2}", .{reason});
        cli.out.print(" ble_errors={d}", .{link.errors});
        if (link.last_error) |err| cli.out.print(" ble_error={t}", .{err});
        cli.out.print(" heap={d} main_stack={d} ble_stack={d}\r\n", .{
            heap.heap.free_heap(), main_stack.untouched(), stack_usage.task_untouched(ble_task),
        });
    }
};

fn is_active(dataset: *const protocol.Dataset) bool {
    var tlvs: c.otOperationalDatasetTlvs = std.mem.zeroes(c.otOperationalDatasetTlvs);
    defer std.crypto.secureZero(u8, &tlvs.mTlvs);
    if (c.otDatasetGetActiveTlvs(node.instance, &tlvs) != c.OT_ERROR_NONE) return false;
    var other: c.otOperationalDatasetTlvs = std.mem.zeroes(c.otOperationalDatasetTlvs);
    defer std.crypto.secureZero(u8, &other.mTlvs);
    @memcpy(other.mTlvs[0..dataset.len], dataset.slice());
    other.mLength = dataset.len;
    return c.otDatasetTlvsCompare(&tlvs, &other);
}

fn start_thread() protocol.Failure {
    // OpenThread detaches a node that is on when it is turned on again.
    if (c.otThreadGetDeviceRole(node.instance) != c.OT_DEVICE_ROLE_DISABLED) return .none;
    if (c.otIp6SetEnabled(node.instance, true) != c.OT_ERROR_NONE) return .start_failed;
    if (c.otThreadSetEnabled(node.instance, true) != c.OT_ERROR_NONE) return .start_failed;
    return .none;
}

fn take_dataset(out: *protocol.Dataset) bool {
    shared.mutex.lock();
    defer shared.mutex.unlock();
    if (shared.dataset) |*dataset| {
        out.* = dataset.*;
        dataset.wipe();
        shared.dataset = null;
        return true;
    }
    return false;
}

/// The Bluetooth side of the example, on its own task. Nothing here may use OpenThread, the 802.15.4
/// radio or `cli.out`.
const Peripheral = struct {
    receiver: protocol.Receiver = .{},
    link: @TypeOf(shared).Link = .{},
    /// The connections there had been when advertising last started. A connection ends advertising, so
    /// one more means that it is off.
    advertised_at: ?u32 = null,
    sent: protocol.Status = .{},

    fn start(self: *Peripheral) !void {
        host = .init(controller.transport());
        try host.initialize();
        const crypto = provider.interface();
        var irk: [16]u8 = undefined;
        try crypto.random(&irk);
        try host.configure_security(.{ .crypto = crypto, .irk = irk, .io = .no_input_output });
        try host.configure_advertising(protocol.device_name);
        const server = &host.server.?;
        server.permissions[gatt.value_handle - 1] = .encrypted;
        server.write_handler = .{ .context = self, .write = take_chunk };
        try server.set_notify_value(&self.sent.encode());
    }

    fn step(self: *Peripheral) !void {
        try self.absorb(host.poll(ble_poll_ms));
        const connected = host.connection != null;
        if (!connected and self.advertised_at != host.peripheral_connections) {
            self.receiver.reset();
            const connections = host.peripheral_connections;
            if (host.resume_advertising()) |_| {
                self.advertised_at = connections;
            } else |err| if (err != error.Busy) try self.absorb(err);
        }
        try self.send_status();

        self.link.connected = host.connection != null;
        self.link.encrypted = self.link.connected and host.server.?.encrypted;
        self.link.disconnects = host.peripheral_connections -% @intFromBool(self.link.connected);
        self.link.last_disconnect = host.disconnect_reason;
        shared.mutex.lock();
        defer shared.mutex.unlock();
        shared.link = self.link;
    }

    /// A central that has not subscribed reads the state instead.
    fn send_status(self: *Peripheral) !void {
        const status = status: {
            shared.mutex.lock();
            defer shared.mutex.unlock();
            break :status shared.status;
        };
        if (std.meta.eql(status, self.sent)) return;
        try host.server.?.set_notify_value(&status.encode());
        // It is sent again after an error.
        _ = host.notify() catch |err| return self.absorb(err);
        self.sent = status;
    }

    /// An error that ends the controller's session ends the example. After any other the link, if there
    /// is one, is dropped, so that the central starts from a clean one.
    fn absorb(self: *Peripheral, result: ble.host.Error!void) !void {
        result catch |err| switch (err) {
            error.Timeout, error.InvalidPacket => return, // Idle, or a packet the host skipped.
            error.ControllerReset, error.HardwareError, error.TransportFailed, error.ReceiveOverflow, error.NotEnabled => return err,
            else => {
                self.link.errors +%= 1;
                self.link.last_error = err;
                if (host.connection == null) return;
                host.disconnect() catch |disconnect_err| switch (disconnect_err) {
                    error.Disconnected, error.NoConnection => {},
                    else => return disconnect_err,
                };
            },
        };
    }

    /// The host's write handler: null, or the ATT error of a chunk that is refused.
    fn take_chunk(context: ?*anyopaque, chunk: []const u8) ?u8 {
        const self: *Peripheral = @ptrCast(@alignCast(context.?));
        const dataset = self.receiver.push(host.connection_epoch, chunk) catch |err| return protocol.att_error(err);
        const complete = dataset orelse return null;
        defer self.receiver.reset();
        shared.mutex.lock();
        defer shared.mutex.unlock();
        if (shared.dataset != null) return protocol.att_error(error.Busy);
        shared.dataset = complete.*;
        return null;
    }
};

var peripheral: Peripheral = .{};

fn run_ble() void {
    serve_ble() catch |err| stop(@errorName(err));
}

noinline fn serve_ble() !noreturn {
    try peripheral.start();
    while (true) try peripheral.step();
}

fn init_flash() !Flash {
    const flash = try hal.flash.Flash.init(.{});
    const partition = try hal.partition_table.find_data(flash, partition_subtype, "openthread") orelse
        return error.MissingSettingsPartition;
    const size = sector_count * Flash.erase_size;
    if (partition.flags != 0 or partition.size < size) return error.InvalidSettingsPartition;
    return .init(try flash.data_region(partition.offset, size));
}

fn fill_random(buffer: []u8) error{EntropyUnavailable}!void {
    try ieee802154.entropy_fill(buffer);
}

fn encrypt_block(key: *const [16]u8, input: *const [16]u8, output: *[16]u8) !void {
    var iv: [16]u8 = @splat(0); // ECB does not use it.
    try hal.aes.crypt(key, .ecb, .encrypt, &iv, input, output);
}

fn sha256_block(state: *[8]u32, block: *const [64]u8) ?crypto_provider.Failure {
    hal.sha.sha256_block(state, block) catch |err| switch (err) {
        error.Timeout => return .hardware_fault,
    };
    return null;
}

/// `ecc_provider.zig`'s multiplication, with its binding, run above the Bluetooth host: the
/// accelerator refuses a task that interrupts another's multiplication, and a refused one fails the
/// pairing. So the Bluetooth host waits while OpenThread multiplies.
const multiply_p256: ?crypto_provider.Multiply = if (ecc_provider.multiply) |deployed| blk: {
    var raised = deployed;
    raised.run = run_p256;
    break :blk raised;
} else null;

fn run_p256(out: *crypto_provider.Affine, scalar: *const crypto_provider.Scalar, point: *const crypto_provider.Affine, secrecy: crypto_provider.Secrecy, rng: crypto_provider.Rng) ?crypto_provider.Failure {
    const task = rtos.get_current_task();
    rtos.change_priority(task, p256_priority);
    defer rtos.change_priority(task, .lowest);
    return ecc_provider.multiply.?.run(out, scalar, point, secrecy, rng);
}

/// `hal.sha` has no cleanup that can fail, so nothing calls this.
fn crypto_fatal() noreturn {
    stop("OpenThread crypto cleanup failed");
}

/// OpenThread logs beside a live radio, so its text must not wait for the host as the USB logger does.
fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    if (scope != .openthread) return usj.logger.log(level, scope, format, args);
    cli.out.print("[openthread] " ++ comptime level.asText() ++ ": " ++ format ++ "\r\n", args);
}

fn fatal(cause: openthread.FatalCause) noreturn {
    if (cause == .reset_request) hal.system.restart(); // `reset` and `factoryreset`
    if (cause == .radio) cli.log_faults(&node.adapter);
    stop(@tagName(cause));
}

/// USB Serial/JTAG does not say when a host opens it, and a node that stops while it starts does so
/// before one can. So the reason is repeated. Between two of them, what the command line still holds
/// goes out, the reason of a radio fault included.
fn stop(reason: []const u8) noreturn {
    microzig.cpu.prepare_panic();
    while (true) {
        std.log.err("node stopped: {s}", .{reason});
        const start = hal.time.get_time_since_boot_for_panic().to_us();
        while (hal.time.get_time_since_boot_for_panic().to_us() -% start < 2_000_000) cli.out.send();
    }
}
