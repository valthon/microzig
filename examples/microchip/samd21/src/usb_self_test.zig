//! Tests the USB driver of docs/design/samd21-usb.md, and measures the controller, together with
//! scripts/usb_self_test.py on the host. See README.md for the checks and the record. "DS" is DS40001882L.
const std = @import("std");
const microzig = @import("microzig");
const options = @import("usb_self_test_options");
const self_test = @import("self_test.zig");
const test_function = @import("usb_test_function.zig");
const trigger_timer = @import("trigger_timer.zig");
const hal = microzig.hal;
const usb = microzig.core.usb;
const dmac = hal.dmac;
const p = microzig.chip.peripherals;
const types = usb.types;

pub const panic = self_test.panic;
pub const std_options = microzig.std_options(.{});
pub const microzig_options: microzig.Options = .{
    .hal = .{ .clock = self_test.clock },
    .interrupts = .{
        .HardFault = self_test.hard_fault,
        .DMAC = .{ .c = dmac.interrupt },
        .SERCOM5 = .{ .c = Load.on_pixel_gap },
        .USB = if (options.interrupt) .{ .c = Device.interrupt(&device, &function) } else null,
    },
};
comptime {
    _ = microzig.export_startup();
}

const Check = enum(u5) {
    retire,
    withdraw,
    setup_changes,
    setup_bytes,
    status_withdrawn,
    arm_time,
    clock,
    enumeration,
    reset_state,
    echo,
    abandoned,
    halt,
    load_packets,
    load_deadlines,
    suspended,
    remote_wakeup,
    idle_flags,
    idle_signal,
    terminal,
};

/// Where the test is, for the record of a hang. The script starts `setup_timing` to `serial` by these numbers.
const Step = enum(u8) {
    startup,
    clock_alone,
    attach,
    waiting,
    setup_timing,
    late_withdrawal,
    retire,
    withdraw,
    clock_with_frames,
    echo,
    abandoned,
    halt,
    load,
    suspended,
    reattach,
    serial,
    record,
    blink,
};

fn enter(step: Step) void {
    self_test.enter(step);
    watchdog_fed = hal.time.get_ticks();
    current = step;
}

var current: Step = .startup;
var watchdog_fed: u64 = 0;

const magic = 0x31325355; // "US21"

/// The times are in CPU cycles where the name does not say otherwise.
const Record = extern struct {
    magic: u32 = magic,
    version: u32 = 3,
    pass: u32 = 0,
    fail: u32 = 0,
    nominal_hz: u32 = hal.clocks.main_hz,
    dispatch: u8 = @intFromBool(options.interrupt),
    last_step: u8 = 0,
    /// `End`.
    end: u8 = 0,
    /// `DSU.DID`, 0 for revision A.
    revision: u8 = 0,
    /// In 2048 periods of OSCULP32K: before the first attach, with the host's frames, suspended, and right after
    /// the resume.
    clock_alone: u32 = 0,
    clock_with_frames: u32 = 0,
    clock_suspended: u32 = 0,
    clock_resumed: u32 = 0,
    /// In 100 frames of the host.
    frame_cycles: u32 = 0,
    /// Attachments and bus resets that ended with a configuration, and those that took more than one address or
    /// more than two resets.
    enumerations: u16 = 0,
    enumeration_retries: u16 = 0,
    /// From an attach to the configuration, the first one and the longest.
    first_configured_ms: u16 = 0,
    longest_configured_ms: u16 = 0,
    /// `EPSTATUS` of endpoint 1 with every bit set, of endpoint 2 with every bit clear, of endpoint 0, and
    /// `EPCFG` of endpoint 1, before a bus reset and after it.
    before_reset: [4]u8 = @splat(0),
    after_reset: [4]u8 = @splat(0),
    /// From the last look before the first change of `BKnRDY` to `RXSTP`. The first `EPSTATUS` that
    /// differed.
    changes: Longest = .{},
    changes_before: u8 = 0,
    changes_first: u8 = 0,
    /// `RXSTP` came first, or it did not come.
    changes_reversed: u8 = 0,
    changes_unfinished: u8 = 0,
    /// From the last look before the first changed byte to `RXSTP`, with nothing going on, and after a
    /// control write whose status the host has given up.
    bytes_idle: Longest = .{},
    bytes_abandoned: Longest = .{},
    /// `RXSTP` cleared before the status is armed, and left set.
    late_withdrawals: [2]LateWithdrawal = @splat(.{}),
    /// `Polled.longest_arm`.
    longest_arm: u16 = 0,
    /// Among the numbers of the requests.
    number_repeats: u16 = 0,
    number_gaps: u16 = 0,
    reserved: u16 = 0,
    /// A packet of the host meets `STALLRQ0`.
    halted_closed: HaltedBank = .{},
    halted_open: HaltedBank = .{},
    retired: Retired = .{},
    withdrawn: Retired = .{},
    echo_packets: u16 = 0,
    echo_errors: u16 = 0,
    abandoned: u16 = 0,
    abandoned_errors: u16 = 0,
    halts: u16 = 0,
    /// Of packets of the host, and of the device.
    halt_errors: [2]u16 = @splat(0),
    /// Closes at 1200 baud. The script makes one.
    touches: u16 = 0,
    /// Packets of both directions, then `RAMACER` and wrong packets.
    load_packets: u32 = 0,
    late_accesses: u16 = 0,
    load_packet_errors: u16 = 0,
    microphone_halves: u16 = 0,
    microphone_gaps: u8 = 0,
    microphone_overruns: u8 = 0,
    pixel_frames: u16 = 0,
    pixel_gaps: u16 = 0,
    /// Of 4 KiB, by the DMAC.
    memory_blocks: u32 = 0,
    suspends: u8 = 0,
    /// `WakeupResult`.
    wakeup_result: u8 = 0,
    suspend_seen: BusSeen = .{},
    /// From the call to the signal, and the signal itself, each at most.
    wakeup_delay_us: u16 = 0,
    wakeup_signal_us: u16 = 0,
    idle_seen: BusSeen = .{},
    idle_signal_us: u16 = 0,
    terminal_sessions: u16 = 0,
    terminal_errors: u16 = 0,
    terminal_frames: u32 = 0,
    checksum: u32 = 0,

    comptime {
        std.debug.assert(@sizeOf(Record) == 3 * hal.flash.page_size);
    }
};

const Longest = extern struct {
    samples: u16 = 0,
    cycles: u16 = 0,

    fn add(longest: *Longest, cycles: u32) void {
        longest.samples +|= 1;
        longest.cycles = @max(longest.cycles, saturated(cycles));
    }

    fn is_within(longest: Longest, minimum_samples: u16, limit_ns: u32) bool {
        return longest.samples >= minimum_samples and longest.cycles <= cycles_of(limit_ns);
    }
};

/// Of packets taken back at any time.
const Retired = extern struct {
    /// The host has the packet, or has not.
    in_taken: u16 = 0,
    in_kept: u16 = 0,
    /// The host has sent a packet, or has not.
    out_dropped: u16 = 0,
    out_kept: u16 = 0,
    /// Packets that ended while they were taken back.
    in_flight: u16 = 0,
    /// Wrong packets, on both sides, and results that contradict the toggles.
    errors: u16 = 0,

    fn passes(retired: Retired) bool {
        return retired.errors == 0 and retired.in_flight != 0 and retired.in_taken != 0 and retired.in_kept != 0 and
            retired.out_dropped != 0 and retired.out_kept != 0;
    }
};

/// A status that is armed as soon as a SETUP has come, and withdrawn a swept time after `RXSTP`.
const LateWithdrawal = extern struct {
    samples: u16 = 0,
    /// Up to this time none of them went out.
    longest_kept: u16 = 0,
    /// The next time in the sweep. 0 if none went out at all.
    shortest_sent: u16 = 0,
};

/// The OUT bank of a halted endpoint, while the driver does not use it.
const HaltedBank = extern struct {
    /// Packets of the host that got a STALL.
    packets: u8 = 0,
    /// Of these, the ones that set `TRCPT0`, that moved the toggle, and that wrote to the buffer.
    completed: u8 = 0,
    toggled: u8 = 0,
    stored: u8 = 0,
    /// The largest `BYTE_COUNT` after one.
    byte_count: u16 = 0,
};

const BusSeen = packed struct(u16) {
    /// `SUSPEND` set after 3 ms of silence.
    suspended: bool = false,
    /// It set again after it was cleared, with no signal between.
    suspended_again_alone: bool = false,
    /// It set again after a signal, at its end or in the silence that follows.
    suspended_again: bool = false,
    /// `SOF` set, or `FNUM` moved, without a frame of the host.
    false_frame: bool = false,
    /// The device's own signal: it began, it ended, it set `WAKEUP`, and its begin cleared a `SUSPEND` that was set.
    signal_began: bool = false,
    signal_ended: bool = false,
    wakeup_set: bool = false,
    suspended_cleared: bool = false,
    /// `SUSPEND` was set when the signal began.
    suspended_before_signal: bool = false,
    /// The host's frames came back after the signal, and after the suspend that the host ended.
    resumed: bool = false,
    resumed_by_host: bool = false,
    _: u5 = 0,
};

const WakeupResult = enum(u8) { not_tried, ok, NotSuspended, NotSupported, NotConfigured, NotEnabledByHost, Timeout, no_suspend };

const End = enum(u8) {
    none,
    /// By the script, over the vendor interface and over the serial port.
    finished,
    finished_by_serial,
    /// No host has configured the device for 60 s.
    no_host,
    /// No command came for 120 s after the first configuration.
    no_script,
    /// Neither a request nor data for 30 s after the first command.
    silent,
};

var record: Record = .{};

fn mark(check: Check, passed: bool) void {
    self_test.mark(&record, check, passed);
}

fn saturated(value: anytype) u16 {
    return @intCast(@min(value, std.math.maxInt(u16)));
}

// The device, and who polls it

const Device = hal.usb.Polled(.{ .max_endpoint = 2, .dispatch = if (options.interrupt) .interrupt else .foreground, .times_arms = true });
const Function = test_function.Function(Device.device_capabilities, Handler);

var device: Device = .{};
var function: Function = .{};

/// The foreground calls `poll`. The steps that time single events need this in both images.
var polls = true;

fn take_over() void {
    if (options.interrupt) disable_line();
    polls = true;
}

fn give_back() void {
    if (!options.interrupt) return;
    polls = false;
    synchronize_memory();
    microzig.interrupt.enable(.USB);
}

var is_locked = false;

/// Around each access to what the functions of `Handler` use, and to the classes.
fn lock() void {
    is_locked = true;
    synchronize_memory();
    if (options.interrupt and !polls) disable_line();
    synchronize_memory();
}

fn unlock() void {
    synchronize_memory();
    is_locked = false;
    if (options.interrupt and !polls) microzig.interrupt.enable(.USB);
}

fn disable_line() void {
    microzig.interrupt.disable(.USB);
    microzig.cpu.dsb();
    microzig.cpu.isb();
    synchronize_memory();
}

fn synchronize_memory() void {
    asm volatile ("" ::: .{ .memory = true });
}

const Stop = error{
    NoHost,
    NoScript,
    Silent,
    /// The script has sent a command that does not belong to the step.
    Interrupted,
    /// The configuration that the step began with is gone.
    ConfigurationLost,
};

/// One round of every wait. The steps have no time-out of their own beside the ones here and in the script.
fn turn() Stop!void {
    if (polls) {
        log.observe();
        device.poll(&function);
    }
    const now = hal.time.get_ticks();
    if (now - watchdog_fed > hal.clocks.main_hz) enter(current);
    lock();
    defer unlock();
    // This is how the script gives up a step.
    if (link.inbox) |command| if (command.request == .start or command.request == .finish) return error.Interrupted;
    if (link.configurations != step_configuration) return error.ConfigurationLost;
    const silence = now -| link.heard_at;
    if (!link.configured) {
        if (silence > seconds(60)) return error.NoHost;
    } else if (!link.commanded) {
        if (silence > seconds(120)) return error.NoScript;
    } else if (silence > seconds(30)) return error.Silent;
}

fn seconds(count: u64) u64 {
    return count * hal.clocks.main_hz;
}

fn microseconds(cycles: u64) u32 {
    return @truncate(cycles / (hal.clocks.main_hz / 1_000_000));
}

/// For the waits of a step that ends when it has lost its configuration.
var step_configuration: u32 = 0;

fn follow_configuration() void {
    lock();
    defer unlock();
    step_configuration = link.configurations;
}

/// What `Handler` knows of the host.
const Link = struct {
    configured: bool = false,
    configurations: u32 = 0,
    /// A command has come at any time.
    commanded: bool = false,
    /// The last request or packet.
    heard_at: u64 = 0,
    attached_at: ?u64 = null,
    /// `Polled.resets` at the last configuration, and the addresses since then.
    resets_before: u8 = 0,
    addresses: u8 = 0,
    itf: *usb.DeviceInterface = undefined,
    number: u16 = 0,
    inbox: ?Command = null,
};

var link: Link = .{};

// The commands of the script

const Request = enum(u8) {
    // The device answers.
    status = 1,
    record,
    /// `value` is the first entry.
    log,
    /// `value`: bits 0 to 5 are the first byte in the pattern, the others the length.
    read_pattern,
    troubles,
    // The host sends.
    /// `value` is the step, and from bit 8 on its argument.
    start = 16,
    /// The host has no more packets or requests for the step. The data is the number of its packets.
    stop,
    /// The data is the number of errors that the host has seen in the step.
    verdict,
    /// `value` counts up.
    number,
    /// The device does not look for the data, so the host gives up.
    give_up,
    /// `value` is the first byte in the pattern.
    write_pattern,
    finish,
    _,
};

const Command = struct { request: Request, value: u16, data: u32 = 0 };

/// `number` is the last one that has come with `Request.number`.
const Status = extern struct { step: u8, state: u8, number: u16, received: u32, sent: u32, errors: u32 };

/// Where the script has to wait.
var state: enum(u8) { idle, running, measured } = .idle;

const pattern: [64 + 1024]u8 = blk: {
    @setEvalBranchQuota(10_000);
    var bytes: [64 + 1024]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @truncate(i * 7 + i / 256);
    break :blk bytes;
};

/// Runs in `poll`.
const Handler = struct {
    var reply: Status = undefined;

    pub fn before_setup(setup: *const types.SetupPacket) void {
        link.heard_at = hal.time.get_ticks();
        if (setup.request_type.type == .standard and setup.request_type.recipient == .device) {
            const request: types.SetupRequest = @fromBackingInt(setup.request);
            if (request == .set_address) link.addresses +|= 1;
            if (request == .set_configuration and setup.value.native() != 0) on_enumerated();
        }
        if (number_of(setup)) |number| {
            link.number = number;
            if (current == .late_withdrawal) control_numbers.add(number);
        }
    }

    fn number_of(setup: *const types.SetupPacket) ?u16 {
        return if (setup.request_type.type == .vendor and setup.request == @backingInt(Request.number)) setup.value.native() else null;
    }

    fn on_enumerated() void {
        link.configured = true;
        // `on_bus_reset` also comes without a reset, after `stop`.
        const resets = device.resets -% link.resets_before;
        if (resets != 0) {
            record.enumerations +|= 1;
            if (link.addresses != 1 or resets > 2) record.enumeration_retries +|= 1;
        }
        link.resets_before = device.resets;
        link.addresses = 0;
        if (link.attached_at) |start| {
            const ms = saturated(microseconds(link.heard_at - start) / 1_000);
            if (record.first_configured_ms == 0) record.first_configured_ms = ms;
            record.longest_configured_ms = @max(record.longest_configured_ms, ms);
            link.attached_at = null;
        }
    }

    pub fn on_configured(itf: *usb.DeviceInterface) void {
        link.configurations +%= 1;
        link.itf = itf;
        traffic = .{};
        itf.ep_listen(.ep1, 64);
    }

    pub fn on_bus_reset() void {
        if (link.configured) link.configurations +%= 1;
        link.configured = false;
    }

    pub fn on_request(setup: *const types.SetupPacket) ?[]const u8 {
        const request: Request = @fromBackingInt(setup.request);
        const value = setup.value.native();
        if (setup.request_type.direction == .in) switch (request) {
            .status => {
                reply = .{
                    .step = @backingInt(current),
                    .state = @backingInt(state),
                    .number = link.number,
                    .received = traffic.received,
                    .sent = traffic.sent,
                    .errors = traffic.errors,
                };
                return std.mem.asBytes(&reply);
            },
            .record => {
                const bytes = std.mem.asBytes(&record);
                record.checksum = std.hash.Crc32.hash(bytes[0 .. bytes.len - 4]);
                return bytes;
            },
            .log => return std.mem.sliceAsBytes(log.entries[@min(value, log.count)..log.count]),
            .troubles => return std.mem.sliceAsBytes(troubles.entries[0..troubles.count]),
            .read_pattern => return pattern[value & 63 ..][0..@min(value >> 6, 1024)],
            else => return usb.nak,
        };
        switch (request) {
            .number => return usb.ack,
            .give_up => {
                gives_up = true;
                return usb.ack;
            },
            .write_pattern => return if (setup.length.native() != 0) usb.ack else usb.nak,
            .stop, .verdict => return if (setup.length.native() == 4) usb.ack else usb.nak,
            .start, .finish => return if (setup.length.native() == 0 and put(.{ .request = request, .value = value })) usb.ack else usb.nak,
            else => return usb.nak,
        }
    }

    pub fn on_data(setup: *const types.SetupPacket, data: []const u8) bool {
        const value = setup.value.native();
        const request: Request = @fromBackingInt(setup.request);
        switch (request) {
            .write_pattern => {
                if (std.mem.eql(u8, data, pattern[value & 63 ..][0..data.len])) return true;
                record.abandoned_errors +|= 1;
                return false;
            },
            .stop, .verdict => return data.len == 4 and
                put(.{ .request = request, .value = value, .data = std.mem.readInt(u32, data[0..4], .little) }),
            else => return true,
        }
    }

    fn put(command: Command) bool {
        link.commanded = true;
        if (link.inbox != null) return false;
        link.inbox = command;
        return true;
    }

    pub fn on_packet() void {
        link.heard_at = hal.time.get_ticks();
        traffic.on_packet();
    }

    pub fn on_sent() void {
        traffic.on_sent();
    }
};

fn take_command() ?Command {
    lock();
    defer unlock();
    defer link.inbox = null;
    return link.inbox;
}

/// Leaves any other command for `run`.
fn wait_for(request: Request) Stop!u32 {
    while (true) {
        try turn();
        lock();
        defer unlock();
        const command = link.inbox orelse continue;
        if (command.request != request) return error.Interrupted;
        link.inbox = null;
        return command.data;
    }
}

fn has_command() bool {
    lock();
    defer unlock();
    return link.inbox != null;
}

fn set_state(new: @TypeOf(state)) void {
    lock();
    defer unlock();
    state = new;
}

// Packets of endpoint 1

const Traffic = struct {
    const words = 16;

    mode: enum {
        /// Packets of the host are dropped.
        off,
        echo,
        numbers,
    } = .off,
    /// Echo: a packet waits for the one before it to go out.
    held: bool = false,
    armed: bool = false,
    ending: enum { no, asked, last, done } = .no,
    last_packet: [2]u32 = undefined,
    received: u32 = 0,
    /// The number of the packet that is armed or comes next.
    sent: u32 = 0,
    /// The number that the host's next packet has.
    expected: u32 = 0,
    errors: u32 = 0,
    /// What `EPSTATUS` had at the last event.
    toggle_out: bool = false,
    toggle_in: bool = false,
    packet: [words]u32 = undefined,

    fn on_packet(self: *Traffic) void {
        self.toggle_out = !self.toggle_out;
        self.received +%= 1;
        switch (self.mode) {
            .off => self.drop(),
            .echo => if (self.armed) {
                self.held = true;
            } else self.send_back(),
            .numbers => {
                const len = link.itf.ep_readv(.ep1, &.{std.mem.sliceAsBytes(&self.packet)});
                const number = self.packet[0];
                for (self.packet[1..]) |word| {
                    if (len != 64 or word != ~number or number != self.expected) {
                        self.errors +%= 1;
                        troubles.add(.{ .kind = .packet, .length = len, .expected = self.expected, .got = number, .more = word });
                        break;
                    }
                }
                self.expected = number +% 1;
                link.itf.ep_listen(.ep1, 64);
            },
        }
    }

    fn drop(self: *Traffic) void {
        _ = link.itf.ep_readv(.ep1, &.{std.mem.sliceAsBytes(&self.packet)});
        link.itf.ep_listen(.ep1, 64);
    }

    fn send_back(self: *Traffic) void {
        const bytes = std.mem.sliceAsBytes(&self.packet);
        const len = link.itf.ep_readv(.ep1, &.{bytes});
        self.held = false;
        self.armed = true;
        _ = link.itf.ep_writev(.ep1, &.{bytes[0..len]});
        link.itf.ep_listen(.ep1, 64);
    }

    fn on_sent(self: *Traffic) void {
        self.toggle_in = !self.toggle_in;
        self.armed = false;
        if (self.ending == .last) {
            self.ending = .done;
            return;
        }
        self.sent +%= 1;
        switch (self.mode) {
            .off => {},
            .echo => if (self.held) self.send_back(),
            .numbers => self.send_number(),
        }
    }

    fn send_number(self: *Traffic) void {
        switch (self.ending) {
            .no => {
                var packet: [words]u32 = @splat(~self.sent);
                packet[0] = self.sent;
                _ = link.itf.ep_writev(.ep1, &.{std.mem.sliceAsBytes(&packet)});
            },
            // A short packet, so that the host's read ends.
            .asked, .last => {
                self.ending = .last;
                self.last_packet = .{ self.sent, self.errors };
                _ = link.itf.ep_writev(.ep1, &.{std.mem.sliceAsBytes(&self.last_packet)});
            },
            .done => return,
        }
        self.armed = true;
    }
};

var traffic: Traffic = .{};

fn start_traffic(mode: @FieldType(Traffic, "mode")) void {
    lock();
    defer unlock();
    // A step that was given up has left its packet behind.
    if (traffic.armed) link.itf.ep_retire(.in(.ep1), null) catch return;
    const toggles = .{ traffic.toggle_out, traffic.toggle_in };
    traffic = .{ .mode = mode, .toggle_out = toggles[0], .toggle_in = toggles[1] };
    if (mode == .numbers) traffic.send_number();
    state = .running;
}

/// After a step's own part, the packets go on until the script has stopped its own. Returns the errors of both sides,
/// of packets of the host first.
fn end_traffic() Stop![2]u16 {
    set_state(.measured);
    const packets = try wait_for(.stop);
    {
        // The last packet can still wait in the endpoint.
        const start = hal.time.get_ticks();
        while (hal.time.get_ticks() - start < hal.clocks.main_hz / 1_000) try turn();
        lock();
        defer unlock();
        if (traffic.expected != packets) {
            traffic.errors +%= 1;
            troubles.add(.{ .kind = .count, .expected = packets, .got = traffic.expected });
        }
        traffic.ending = .asked;
    }
    const host_errors = try wait_for(.verdict);
    lock();
    defer unlock();
    traffic.mode = .off;
    return .{ saturated(traffic.errors), saturated(host_errors) };
}

/// The first errors of each step in full, for the script. The record has their number.
const Troubles = struct {
    const Entry = extern struct {
        step: u8 = 0,
        kind: enum(u8) {
            /// The number that was due, the one in the packet, and the first word that is wrong with it.
            packet,
            /// How many packets the host has sent, and how many have come.
            count,
            /// The last session and the number that was due, then what the frame has. The session is in the upper half.
            frame,
            /// Bytes that are no frame, in `got` and `more`.
            bytes,
        },
        length: u16 = 0,
        expected: u32 = 0,
        got: u32 = 0,
        more: u32 = 0,
    };
    const count_in_step = 4;

    entries: [4 * count_in_step]Entry = undefined,
    count: usize = 0,

    fn add(self: *Troubles, entry: Entry) void {
        const step = @backingInt(current);
        if (self.count == self.entries.len) return;
        if (self.count >= count_in_step and self.entries[self.count - count_in_step].step == step) return;
        self.entries[self.count] = entry;
        self.entries[self.count].step = step;
        self.count += 1;
    }
};

var troubles: Troubles = .{};

// Registers

const Generated = microzig.chip.types.peripherals.USB;
const regs = &p.USB.DEVICE;
/// DS 32.8.
const endpoints: *volatile [8]Generated.DEVICE_ENDPOINT = @ptrFromInt(@intFromPtr(regs) + 0x100);
const Events = hal.usb.Events;
const EndpointEvents = hal.usb.EndpointEvents;
const EndpointStatus = hal.usb.EndpointStatus;

fn read_events() Events {
    return @bitCast(regs.INTFLAG.raw);
}

fn clear_events(events: Events) void {
    regs.INTFLAG.write_raw(@bitCast(events));
}

fn read_endpoint_events(n: u3) EndpointEvents {
    return @bitCast(endpoints[n].DEVICE.EPINTFLAG.raw);
}

fn read_status(n: u3) EndpointStatus {
    return @bitCast(endpoints[n].DEVICE.EPSTATUS.raw);
}

fn set_status(n: u3, status: EndpointStatus) void {
    synchronize_memory();
    endpoints[n].DEVICE.EPSTATUSSET.write_raw(@bitCast(status));
}

fn clear_status(n: u3, status: EndpointStatus) void {
    synchronize_memory();
    endpoints[n].DEVICE.EPSTATUSCLR.write_raw(@bitCast(status));
}

/// `FSMSTATUS`, DS 32.10.4.
const LinkState = enum(u7) { off = 1, on = 2, suspended = 4, sleep = 8, host_resume = 0x10, own_resume = 0x20, reset = 0x40, _ };

fn read_link_state() LinkState {
    return @fromBackingInt(@as(u7, @truncate(regs.FSMSTATUS.raw)));
}

/// Changes of the bus. Only while the foreground polls.
const Log = struct {
    const Entry = extern struct {
        us: u32,
        events: u16,
        link_state: u8,
        step: u8,
    };

    entries: [96]Entry = undefined,
    count: usize = 0,
    last: struct { Events, LinkState } = .{ .{}, .off },

    fn observe(self: *Log) void {
        var events = read_events();
        // Of no interest here.
        events.ram_access = false;
        const now = .{ events, read_link_state() };
        if (now[0] == self.last[0] and now[1] == self.last[1]) return;
        self.last = now;
        if (self.count == self.entries.len) return;
        self.entries[self.count] = .{
            .us = microseconds(hal.time.get_ticks()),
            .events = @bitCast(events),
            .link_state = @backingInt(now[1]),
            .step = @backingInt(current),
        };
        self.count += 1;
    }
};

var log: Log = .{};

// The run

pub fn init() void {
    self_test.init(.{ .name = "usb", .magic = magic, .console = .off });
}

pub fn main() void {
    enter(.clock_alone);
    self_test.region.erase_row(self_test.row) catch {};
    record.revision = p.DSU.DID.read().REVISION;
    start_reference() catch @panic("the RTC does not start");
    record.clock_alone = measure_clock();

    const end: End = if (run()) |end| end else |err| switch (err) {
        error.NoHost => .no_host,
        error.NoScript => .no_script,
        error.Silent => .silent,
        error.Interrupted, error.ConfigurationLost => unreachable,
    };
    record.end = @backingInt(end);
    record.last_step = @backingInt(current);
    take_over();
    if (end == .no_host) {
        device.stop();
        probe_idle_bus();
    }
    device.leave(&function);
    if (end != .finished_by_serial) mark_enumeration();
    mark_arm_time();
    self_test.finish(Step, &record, self_test.all_checks(Check), true);
}

fn run() Stop!End {
    enter(.attach);
    first_attach() catch |err| switch (err) {
        error.Interrupted, error.ConfigurationLost => unreachable,
        else => |e| return e,
    };
    while (true) {
        enter(.waiting);
        set_state(.idle);
        if (polls) give_back();
        const command = try next_command();
        switch (command.request) {
            .start => {
                const step = std.enums.fromInt(Step, @as(u8, @truncate(command.value))) orelse continue;
                if (step == .serial) return test_serial();
                run_step(step, command.value >> 8) catch |err| switch (err) {
                    error.Interrupted, error.ConfigurationLost => fail(step),
                    else => |e| {
                        fail(step);
                        return e;
                    },
                };
            },
            .finish => return .finished,
            else => {},
        }
    }
}

fn mark_enumeration() void {
    if (record.enumerations != 0) mark(.enumeration, record.enumeration_retries == 0);
}

/// The time starts before the first look and ends after the second. What it has too much makes up for the withdrawal,
/// which it does not have.
fn mark_arm_time() void {
    record.longest_arm = saturated(device.longest_arm);
    if (record.longest_arm != 0) mark(.arm_time, record.longest_arm <= cycles_of(hal.usb.next_token_ns));
}

fn cycles_of(ns: u32) u32 {
    return hal.clocks.main_hz / 1_000_000 * ns / 1_000;
}

fn next_command() Stop!Command {
    while (true) {
        follow_configuration();
        lock();
        mark_enumeration();
        mark_arm_time();
        unlock();
        if (take_command()) |command| return command;
        turn() catch |err| switch (err) {
            error.Interrupted, error.ConfigurationLost => {},
            else => |e| return e,
        };
    }
}

fn run_step(step: Step, argument: u16) Stop!void {
    enter(step);
    switch (step) {
        .setup_timing => try time_setups(),
        .late_withdrawal => try test_late_withdrawal(),
        .retire => try test_retirement(.by_driver),
        .withdraw => try test_retirement(.by_hand),
        .clock_with_frames => try test_clock(),
        .echo => try test_echo(),
        .abandoned => try test_abandoned(),
        .halt => try test_halt(),
        .load => try Load.run(argument),
        .suspended => try test_suspend(),
        .reattach => attach_again(),
        else => {},
    }
}

fn fail(step: Step) void {
    switch (step) {
        .setup_timing => {
            mark(.setup_changes, false);
            mark(.setup_bytes, false);
        },
        .late_withdrawal => mark(.status_withdrawn, false),
        .retire => mark(.retire, false),
        .withdraw => mark(.withdraw, false),
        .clock_with_frames => mark(.clock, false),
        .echo => mark(.echo, false),
        .abandoned => mark(.abandoned, false),
        .halt => mark(.halt, false),
        .load => {
            mark(.load_packets, false);
            mark(.load_deadlines, false);
            Load.stop();
        },
        .suspended => mark(.suspended, false),
        else => {},
    }
}

fn attach() void {
    link.attached_at = hal.time.get_ticks();
    link.heard_at = link.attached_at.?;
    link.configured = false;
    link.resets_before = device.resets;
    link.addresses = 0;
    device.init() catch |err| @panic(@errorName(err));
    // `init` has turned on the interrupt.
    if (options.interrupt and polls) disable_line();
}

/// Endpoints 1 and 2 have no owner yet.
fn first_attach() Stop!void {
    attach();
    for ([_]u3{ 1, 2 }) |n| endpoints[n].DEVICE.EPCFG.write_raw(bulk_in_and_out);
    set_status(1, .{ .toggle_out = true, .toggle_in = true, .stall_out = true, .stall_in = true, .out_full = true, .in_ready = true });
    clear_status(2, .{ .toggle_out = true, .toggle_in = true, .stall_out = true, .stall_in = true, .out_full = true, .in_ready = true });
    record.before_reset = read_reset_state();
    log.observe();
    // `poll` would serve the reset.
    while (!read_events().reset) {
        const now = hal.time.get_ticks();
        if (now - watchdog_fed > hal.clocks.main_hz) enter(.attach);
        if (now - link.heard_at > seconds(60)) return error.NoHost;
        log.observe();
    }
    record.after_reset = read_reset_state();
    // Any answer is right, as the driver writes all of it when it opens an endpoint. The check is only that the
    // reset had something to change.
    mark(.reset_state, record.before_reset[0] & 0xf3 == 0xf3 and record.before_reset[1] & 0xf3 == 0);
    follow_configuration();
    while (!link.configured) turn() catch |err| switch (err) {
        error.ConfigurationLost => follow_configuration(),
        else => |e| return e,
    };
}

const bulk_in_and_out = 0x33;

fn read_reset_state() [4]u8 {
    return .{ endpoints[1].DEVICE.EPSTATUS.raw, endpoints[2].DEVICE.EPSTATUS.raw, endpoints[0].DEVICE.EPSTATUS.raw, endpoints[1].DEVICE.EPCFG.raw };
}

fn attach_again() void {
    take_over();
    // Also gives the host the time for the end of its last request.
    device.leave(&function);
    probe_idle_bus();
    attach();
}

// A SETUP while the banks are armed

/// `Request.give_up` has come, and its data is due.
var gives_up = false;

fn time_setups() Stop!void {
    take_over();
    set_state(.running);
    var watches: enum { changes, order, bytes } = .changes;
    while (!has_command()) {
        try turn();
        if (gives_up) {
            gives_up = false;
            time_bytes_after_give_up();
        } else if (is_control_idle()) {
            switch (watches) {
                .changes, .order => watch_banks(watches == .order),
                .bytes => time_bytes(&record.bytes_idle),
            }
            watches = switch (watches) {
                .changes => .order,
                .order => .bytes,
                .bytes => .changes,
            };
        }
    }
    _ = try wait_for(.stop);
    _ = try end_control_step();
    mark(.setup_changes, record.changes.is_within(50, 1_000) and record.changes_unfinished == 0);
    mark(.setup_bytes, record.bytes_idle.is_within(50, 10_000) and record.bytes_abandoned.is_within(20, 10_000));
}

fn end_control_step() Stop!u16 {
    set_state(.measured);
    return saturated(try wait_for(.verdict));
}

/// No request is open, and no other one has come.
fn is_control_idle() bool {
    return !device.owns_request and @as(u8, @bitCast(read_endpoint_events(0))) & @as(u8, @bitCast(EndpointEvents{ .setup = true, .complete_out = true })) == 0;
}

/// Looks for the host's next request for about 50 ms.
const watch_rounds = 200_000;

/// Arms both banks of endpoint 0, so that a SETUP has to take them back. The host sends nothing else now.
fn watch_banks(watches_order: bool) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    device.io.arm_unless_superseded(.{ .out_full = true }, .{ .in_ready = true });
    if (read_endpoint_events(0).setup) return;
    if (if (watches_order) watch_order() else time_change()) return;
    // No request came.
    clear_status(0, .{ .in_ready = true });
    set_status(0, .{ .out_full = true });
}

/// Whether `RXSTP` sets before the banks change. `time_change` looks at one of them at a time, which is faster. False
/// if no request came.
fn watch_order() bool {
    for (0..watch_rounds) |_| {
        if (!are_banks_armed()) return true;
        if (!read_endpoint_events(0).setup) continue;
        // The banks were still armed a moment ago. Look at them once more.
        if (are_banks_armed()) record.changes_reversed +|= 1;
        return true;
    }
    return false;
}

fn are_banks_armed() bool {
    const status = read_status(0);
    return status.in_ready and !status.out_full;
}

/// The start is before the last look that still found the banks armed, so the time is never too short. It is too long
/// by up to one look at each of the two registers, out of a limit of 48 cycles, hence the assembly. False if no
/// request came.
fn time_change() bool {
    comptime {
        // In a union, at its start.
        const Registers = @FieldType(Generated.DEVICE_ENDPOINT, "DEVICE");
        std.debug.assert(@offsetOf(Registers, "EPSTATUS") == 6);
        std.debug.assert(@offsetOf(Registers, "EPINTFLAG") == 7);
        std.debug.assert(@as(u8, @bitCast(EndpointEvents{ .setup = true })) == 1 << (31 - 27));
    }
    const armed_banks = comptime @as(u8, @bitCast(EndpointStatus{ .in_ready = true })) >> 6;
    const counter = &microzig.cpu.peripherals.systick.VAL;
    var start: u32 = undefined;
    var end: u32 = counter.raw;
    const before = read_status(0);
    if (!before.in_ready or before.out_full) return true;
    var status: u32 = undefined;
    var bits: u32 = undefined;
    var rounds: u32 = watch_rounds;
    // Label 1 waits for a change of the banks, and 2 for `RXSTP`, which the shift puts in the sign bit. It gives up
    // when `rounds` is halved to 0.
    asm volatile (
        \\1:
        \\  mov %[start], %[end]
        \\  ldr %[end], [%[counter]]
        \\  ldrb %[status], [%[endpoint], #6]
        \\  lsrs %[bits], %[status], #6
        \\  cmp %[bits], %[armed]
        \\  bne 2f
        \\  subs %[rounds], %[rounds], #1
        \\  bne 1b
        \\  b 4f
        \\2:
        \\.rept 8
        \\  ldrb %[bits], [%[endpoint], #7]
        \\  lsls %[bits], %[bits], #27
        \\  bmi 3f
        \\.endr
        \\  lsrs %[rounds], %[rounds], #1
        \\  bne 2b
        \\  b 4f
        \\3:
        \\  ldr %[end], [%[counter]]
        \\4:
        : [start] "=&l" (start),
          [end] "+l" (end),
          [status] "=&l" (status),
          [bits] "=&l" (bits),
          [rounds] "+l" (rounds),
        : [counter] "l" (counter),
          [endpoint] "l" (&endpoints[0]),
          [armed] "i" (armed_banks),
        : .{ .cpsr = true });
    if (rounds != 0) {
        record.changes_before = @bitCast(before);
        record.changes_first = @truncate(status);
        record.changes.add(self_test.cycles_between(self_test.counter_value(start), self_test.counter_value(end)));
        return true;
    }
    if (status >> 6 == armed_banks) return false;
    record.changes_unfinished +|= 1;
    return true;
}

/// No request begins like this.
const untouched = 0xa5a5_a5a5;

fn time_bytes(longest: *Longest) void {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    const word: *volatile u32 = @ptrCast(@alignCast(&device.io.buffers[0][0]));
    const flags = &endpoints[0].DEVICE.EPINTFLAG;
    const setup: u8 = @bitCast(EndpointEvents{ .setup = true });
    // Before the last look that still found the word untouched.
    var start = self_test.cycle_counter();
    word.* = untouched;
    for (0..watch_rounds) |_| {
        const looked_at = self_test.cycle_counter();
        if (word.* == untouched) {
            start = looked_at;
            continue;
        }
        for (0..5_000) |_| {
            if (flags.raw & setup != 0) break;
        }
        const cycles = self_test.cycles_since(start);
        // The first byte of the SETUP was there before `untouched`.
        if (@as(u8, @truncate(word.*)) == @as(u8, @truncate(untouched))) return;
        return longest.add(cycles);
    }
}

/// The data of `Request.give_up` has arrived or will. Without a call of `poll` the host gets no status.
fn time_bytes_after_give_up() void {
    var timeout: hal.time.Timeout = .init(50_000);
    while (!read_endpoint_events(0).complete_out) {
        if (timeout.expired() or read_endpoint_events(0).setup) return;
    }
    // The host needs some time-outs of its own to give up.
    for (0..6) |_| {
        const samples = record.bytes_abandoned.samples;
        time_bytes(&record.bytes_abandoned);
        if (record.bytes_abandoned.samples != samples or read_endpoint_events(0).setup) return;
    }
}

// A status that is armed when a SETUP has come already

/// The numbers of the host's requests in the step `late_withdrawal`.
const ControlNumbers = struct {
    next: ?u16 = null,

    fn add(self: *ControlNumbers, number: u16) void {
        if (self.next) |next| {
            if (number +% 1 == next) record.number_repeats +|= 1 else record.number_gaps +|= number -% next;
        }
        self.next = number +% 1;
    }
};

var control_numbers: ControlNumbers = .{};

/// The times between `RXSTP` and the withdrawal, up to 10 us.
const LateSweep = struct {
    const steps = 40;
    const rounds = 3;
    const step_cycles = hal.clocks.main_hz / 4_000_000;

    /// The longest of the step.
    cycles: [steps]u16 = @splat(0),
    sent: [steps]bool = @splat(false),

    fn add(sweep: *LateSweep, step: usize, late: Late) void {
        sweep.cycles[step] = @max(sweep.cycles[step], saturated(late.cycles));
        if (late.sent) sweep.sent[step] = true;
    }

    fn result(sweep: LateSweep) LateWithdrawal {
        var late: LateWithdrawal = .{ .samples = steps * rounds };
        for (sweep.cycles, sweep.sent) |cycles, sent| {
            if (sent) {
                late.shortest_sent = cycles;
                break;
            }
            late.longest_kept = cycles;
        }
        return late;
    }
};

fn test_late_withdrawal() Stop!void {
    take_over();
    control_numbers = .{};
    set_state(.running);
    for (&record.late_withdrawals, [_]bool{ true, false }) |*result, clears_setup| {
        var sweep: LateSweep = .{};
        for (0..LateSweep.steps * LateSweep.rounds) |i| {
            const step = i % LateSweep.steps;
            sweep.add(step, while (true) {
                if (has_command()) return error.Interrupted;
                try wait_for_control_idle();
                if (answer_late(@intCast(step * LateSweep.step_cycles), clears_setup)) |late| break late;
            });
        }
        result.* = sweep.result();
    }
    _ = try wait_for(.stop);
    const host_errors = try end_control_step();
    var passed = record.number_repeats == 0 and record.number_gaps == 0 and host_errors == 0;
    for (record.late_withdrawals) |late| passed = passed and late.longest_kept >= cycles_of(hal.usb.next_token_ns);
    mark(.status_withdrawn, passed);
}

fn wait_for_control_idle() Stop!void {
    while (true) {
        try turn();
        if (is_control_idle()) return;
    }
}

const Late = struct {
    /// From `RXSTP` to the withdrawal, or a little less.
    cycles: u32,
    sent: bool,
};

/// Serves the host's next request in the place of the driver, if it is a number. The driver does not get to see it.
fn answer_late(cycles: u32, clears_setup: bool) ?Late {
    const cs = microzig.interrupt.enter_critical_section();
    defer cs.leave();
    device.io.descriptors[0][1].DEVICE.PCKSIZE.write_raw(@bitCast(hal.usb.PacketSize{ .size = device.in[0].size }));
    clear_control_events(.{ .complete_out = true, .complete_in = true });
    var start: u32 = undefined;
    for (0..watch_rounds) |_| {
        start = self_test.cycle_counter();
        if (read_endpoint_events(0).setup) break;
    } else return null;
    synchronize_memory();
    const words = std.mem.bytesToValue([2]u32, device.io.buffers[0][0][0..8]);
    // To the vendor interface, without data.
    if (@as(u16, @truncate(words[0])) != @as(u16, @backingInt(Request.number)) << 8 | 0x41 or words[1] != 0) return null;
    if (clears_setup) clear_control_events(.{ .setup = true });
    set_status(0, .{ .in_ready = true });
    var late: Late = undefined;
    while (true) {
        late.cycles = self_test.cycles_since(start);
        if (late.cycles >= cycles) break;
    }
    clear_status(0, .{ .in_ready = true });
    clear_control_events(.{ .setup = true });
    // The end of a status that the host is taking.
    hal.time.sleep_us(100);
    late.sent = read_endpoint_events(0).complete_in;
    if (!late.sent) send_status();
    clear_control_events(.{ .complete_in = true });

    const number: u16 = @truncate(words[0] >> 16);
    link.heard_at = hal.time.get_ticks();
    link.number = number;
    control_numbers.add(number);
    return late;
}

fn send_status() void {
    set_status(0, .{ .in_ready = true });
    var timeout: hal.time.Timeout = .init(2_000);
    while (!read_endpoint_events(0).complete_in) if (timeout.expired()) return clear_status(0, .{ .in_ready = true });
}

fn clear_control_events(events: EndpointEvents) void {
    endpoints[0].DEVICE.EPINTFLAG.write_raw(@bitCast(events));
}

// Packets that are taken back

const sweep_steps = 240;
const sweep_rounds = 2;

/// Takes the toggles from the hardware, as they were at the last event.
fn start_numbers() void {
    start_traffic(.numbers);
    var last: ?u16 = null;
    while (true) {
        const status = read_status(1);
        const events = read_endpoint_events(1);
        const now = std.mem.bytesToValue(u16, &[2]u8{ @bitCast(status), @bitCast(events) });
        if (now == last) {
            traffic.toggle_out = status.toggle_out != events.complete_out;
            traffic.toggle_in = status.toggle_in != events.complete_in;
            return;
        }
        // A packet may have ended between the two.
        last = now;
        hal.time.sleep_us(5);
    }
}

/// Returns a time after a packet in one direction or the other.
fn wait_for_packet(round: usize) Stop!void {
    const packets = traffic.received +% traffic.sent;
    while (traffic.received +% traffic.sent == packets) try turn();
    // Half a microsecond more each time, over more than two packets.
    const start = self_test.cycle_counter();
    while (self_test.cycles_since(start) < round % sweep_steps * (hal.clocks.main_hz / 2_000_000)) {}
}

/// By hand, with the same accesses, a completion can be compared with the toggle.
const Retirement = enum { by_driver, by_hand };

fn test_retirement(comptime how: Retirement) Stop!void {
    take_over();
    start_numbers();
    const retired = switch (how) {
        .by_driver => &record.retired,
        .by_hand => &record.withdrawn,
    };
    for (0..2 * sweep_steps * sweep_rounds) |round| {
        try wait_for_packet(round / 2);
        if (round % 2 == 0) retire_in(how, retired) else retire_out(how, retired);
    }
    const errors = try end_traffic();
    retired.errors +|= errors[0] +| errors[1];
    mark(switch (how) {
        .by_driver => .retire,
        .by_hand => .withdraw,
    }, retired.passes());
}

fn retire_in(comptime how: Retirement, retired: *Retired) void {
    const before = read_endpoint_events(1);
    var completed: ?bool = null;
    switch (how) {
        .by_driver => link.itf.ep_retire(.in(.ep1), null) catch {
            retired.errors +|= 1;
            return;
        },
        .by_hand => {
            clear_status(1, .{ .in_ready = true });
            hal.time.sleep_us(100);
            completed = read_endpoint_events(1).complete_in;
            endpoints[1].DEVICE.EPINTFLAG.write_raw(@bitCast(EndpointEvents{ .complete_in = true }));
            device.in[1].state = .idle;
        },
    }
    const taken = read_status(1).toggle_in != traffic.toggle_in;
    // The driver would go by the completion.
    if (completed) |value| retired.errors +|= @intFromBool(value != taken);
    if (taken) {
        retired.in_taken +|= 1;
        retired.in_flight +|= @intFromBool(!before.complete_in);
        // Sends the next one.
        traffic.on_sent();
    } else {
        retired.in_kept +|= 1;
        traffic.send_number();
    }
}

fn retire_out(comptime how: Retirement, retired: *Retired) void {
    const before = read_endpoint_events(1);
    var completed: ?bool = null;
    switch (how) {
        .by_driver => link.itf.ep_retire(.out(.ep1), 64) catch {
            retired.errors +|= 1;
            return;
        },
        .by_hand => {
            set_status(1, .{ .out_full = true });
            hal.time.sleep_us(100);
            completed = read_endpoint_events(1).complete_out;
            endpoints[1].DEVICE.EPINTFLAG.write_raw(@bitCast(EndpointEvents{ .complete_out = true }));
        },
    }
    // The driver has armed the bank again, so the next packet may already have moved the toggle once more.
    const dropped = while (true) {
        const next = read_endpoint_events(1).complete_out;
        const toggle = read_status(1).toggle_out;
        if (read_endpoint_events(1).complete_out == next)
            break (toggle != traffic.toggle_out) != (next and how == .by_driver);
    };
    if (completed) |value| {
        retired.errors +|= @intFromBool(value != dropped);
        device.out[1].state = .idle;
        link.itf.ep_listen(.ep1, 64);
    }
    if (dropped) {
        retired.out_dropped +|= 1;
        retired.in_flight +|= @intFromBool(!before.complete_out);
        traffic.toggle_out = !traffic.toggle_out;
        traffic.expected +%= 1;
    } else retired.out_kept +|= 1;
}

// The clock

const rtc = &p.RTC.MODE0;
const reference_ticks = 2048;

/// OSCULP32K on a generator that no driver here uses (DS 15.8.3, 19.6 and Table 37-56).
fn start_reference() !void {
    hal.clocks.enable_bus(.rtc);
    hal.clocks.clear_protection(p.PAC0, 1 << 5);
    try hal.clocks.disconnect(.RTC);
    try hal.clocks.configure_generator(.GCLK4, .OSCULP32K, 1);
    try hal.clocks.connect(.RTC, .GCLK4);
    try synchronize_reference();
    rtc.CTRL.write(.{ .SWRST = 1, .ENABLE = 0, .MODE = .COUNT32, .MATCHCLR = 0, .PRESCALER = .DIV1 });
    try synchronize_reference();
    rtc.CTRL.write(.{ .SWRST = 0, .ENABLE = 1, .MODE = .COUNT32, .MATCHCLR = 0, .PRESCALER = .DIV1 });
    try synchronize_reference();
    rtc.READREQ.write(.{ .ADDR = 0x10, .RCONT = 1, .RREQ = 1 });
    try synchronize_reference();
}

fn synchronize_reference() error{Timeout}!void {
    for (0..100_000) |_| {
        if (rtc.STATUS.read().SYNCBUSY == 0) return;
    }
    return error.Timeout;
}

/// Takes 62.5 ms. Returns 0 if the oscillator does not run.
fn measure_clock() u32 {
    const limit = hal.clocks.main_hz / 4;
    const begin = hal.time.get_ticks();
    const first = rtc.COUNT.raw;
    while (rtc.COUNT.raw == first) {
        if (hal.time.get_ticks() - begin > limit) return 0;
    }
    const start = hal.time.get_ticks();
    while (rtc.COUNT.raw -% first <= reference_ticks) {
        if (hal.time.get_ticks() - start > limit) return 0;
    }
    return @truncate(hal.time.get_ticks() - start);
}

const measured_frames = 100;

fn measure_frames() Stop!u32 {
    const begin = hal.time.get_ticks();
    const before = read_frame();
    while (read_frame() == before) {
        if (hal.time.get_ticks() - begin > hal.clocks.main_hz / 4) return 0;
        try turn();
    }
    const first = read_frame();
    const start = hal.time.get_ticks();
    while (read_frame() -% first < measured_frames) {
        if (hal.time.get_ticks() - start > hal.clocks.main_hz / 4) return 0;
        try turn();
    }
    return @truncate(hal.time.get_ticks() - start);
}

fn read_frame() u11 {
    return regs.FNUM.read().FNUM;
}

fn test_clock() Stop!void {
    take_over();
    set_state(.running);
    record.clock_with_frames = measure_clock();
    record.frame_cycles = try measure_frames();
    const nominal = hal.clocks.main_hz / 1_000 * measured_frames;
    // USB 2.0, 7.1.11: a full-speed device keeps its rate within 0.25 %.
    _ = try wait_for(.stop);
    _ = try end_control_step();
    mark(.clock, record.clock_alone != 0 and record.clock_with_frames != 0 and
        @abs(@as(i64, record.frame_cycles) - nominal) <= nominal / 400);
}

// The bus with traffic

fn test_echo() Stop!void {
    start_traffic(.echo);
    _ = try wait_for(.stop);
    const host_errors = try end_control_step();
    lock();
    defer unlock();
    traffic.mode = .off;
    record.echo_packets = saturated(traffic.received);
    record.echo_errors = saturated(host_errors);
    mark(.echo, traffic.received != 0 and host_errors == 0);
}

/// Answers so late now and then that the host gives up in every stage of a request.
fn test_abandoned() Stop!void {
    set_state(.running);
    var random: u32 = 0x2545_f491;
    while (!has_command()) {
        const start = hal.time.get_ticks();
        random ^= random << 13;
        random ^= random >> 17;
        random ^= random << 5;
        const pause = random % 8 * (hal.clocks.main_hz / 250);
        if (options.interrupt) disable_line();
        while (hal.time.get_ticks() - start < pause) {}
        if (options.interrupt) microzig.interrupt.enable(.USB);
        const end = hal.time.get_ticks();
        const run_time = (random >> 8) % 16 * (hal.clocks.main_hz / 4_000);
        while (hal.time.get_ticks() - end <= run_time) try turn();
    }
    record.abandoned = saturated(try wait_for(.stop));
    const host_errors = try end_control_step();
    lock();
    defer unlock();
    record.abandoned_errors +|= host_errors;
    mark(.abandoned, record.abandoned >= 10 and record.abandoned_errors == 0);
}

const halt_count = 48;

fn test_halt() Stop!void {
    start_traffic(.numbers);
    while (record.halts < halt_count) {
        const start = hal.time.get_ticks();
        while (hal.time.get_ticks() - start < hal.clocks.main_hz / 50) try turn();
        lock();
        defer unlock();
        const endpoint: types.Endpoint = if (record.halts % 2 == 0) .in(.ep1) else .out(.ep1);
        // The host has not cleared the last one yet.
        if (link.itf.halted.contains(.in(.ep1)) or link.itf.halted.contains(.out(.ep1))) continue;
        if (link.itf.ep_halt(endpoint)) |_| {
            if (endpoint.dir == .out) probe_halted_bank(record.halts % 4 == 1);
            record.halts += 1;
        } else |_| traffic.errors +%= 1;
    }
    record.halt_errors = try end_traffic();
    mark(.halt, record.halt_errors[0] == 0 and record.halt_errors[1] == 0);
}

/// The driver has closed the bank for the time of the halt. This looks at what a packet of the host does to it, also
/// if it is open, and leaves it closed for the clear, after which the host sends the packet again.
fn probe_halted_bank(opens: bool) void {
    // The class has not got its last packet yet.
    if (read_endpoint_events(1).complete_out) return;
    const word: *volatile u32 = @ptrCast(@alignCast(&device.io.buffers[1][0]));
    const size = &device.io.descriptors[1][0].DEVICE.PCKSIZE;
    const flags = &endpoints[1].DEVICE.EPINTFLAG;
    word.* = untouched;
    size.write_raw(@bitCast(hal.usb.PacketSize{ .multi_packet_size = 64, .size = device.out[1].size }));
    flags.write_raw(@bitCast(EndpointEvents{ .stalled_out = true }));
    const toggle = read_status(1).toggle_out;
    if (opens) clear_status(1, .{ .out_full = true });
    var timeout: hal.time.Timeout = .init(5_000);
    const is_stalled = while (!timeout.expired()) {
        if (read_endpoint_events(1).stalled_out) break true;
    } else false;
    // To the end of the packet.
    hal.time.sleep_us(100);
    if (opens) {
        set_status(1, .{ .out_full = true });
        hal.time.sleep_us(100);
    }
    synchronize_memory();
    if (is_stalled) {
        const bank = if (opens) &record.halted_open else &record.halted_closed;
        bank.packets +|= 1;
        bank.completed +|= @intFromBool(read_endpoint_events(1).complete_out);
        bank.toggled +|= @intFromBool(read_status(1).toggle_out != toggle);
        bank.stored +|= @intFromBool(word.* != untouched);
        bank.byte_count = @max(bank.byte_count, size.read().BYTE_COUNT);
    }
    flags.write_raw(@bitCast(EndpointEvents{ .complete_out = true, .stalled_out = true }));
}

/// The bus beside everything else that uses the RAM.
const Load = struct {
    const Microphone = hal.pdm_microphone.Microphone(.{ .generator = .GCLK3 });
    const Pixels = hal.ws2812.Ws2812(.{ .sercom = 5, .data = microzig.board.neopixels, .led_count = 10 });
    const Color = hal.ws2812.Color;
    const pixel_spi = &p.SERCOM5.SPIM;

    var memory: [1024]u32 = undefined;
    var samples: [Microphone.frames]i16 = undefined;
    var mover: ?dmac.Channel = null;
    var pixels_are_on = false;
    var gaps: u16 = 0;
    var blocks: u32 = 0;

    fn run(argument: u16) Stop!void {
        start_all() catch |err| @panic(@errorName(err));
        const late_accesses = device.late_accesses;
        start_traffic(.numbers);

        const duration = seconds(if (argument == 0) 5 else argument);
        const start = hal.time.get_ticks();
        var first = true;
        var pixels_at = start;
        while (true) {
            try turn();
            const now = hal.time.get_ticks();
            if (now - start > duration) break;
            if (Microphone.read(&samples, 0)) |received| {
                record.microphone_halves +|= 1;
                if (received.gap and !first) record.microphone_gaps +|= 1;
                first = false;
            } else |err| if (err != error.Timeout) {
                record.microphone_gaps +|= 1;
                break;
            }
            if (now - pixels_at > hal.clocks.main_hz / 200) {
                pixels_at = now;
                const level: u8 = @truncate(record.pixel_frames >> 3 & 7);
                if (Pixels.write(&@as([10]Color, @splat(.{ .r = 0, .g = level, .b = 7 - level })))) |_| {
                    record.pixel_frames +|= 1;
                    pixel_spi.INTENSET.write_raw(transmit_complete);
                } else |_| gaps +|= 1;
            }
        }
        lock();
        record.load_packets = traffic.received +% traffic.sent;
        record.late_accesses = saturated(device.late_accesses - late_accesses);
        unlock();
        record.microphone_overruns = @intCast(@min(Microphone.status().overruns, 255));
        stop();
        record.pixel_gaps = @as(*volatile u16, &gaps).*;
        record.memory_blocks = @as(*volatile u32, &blocks).*;
        const errors = try end_traffic();
        record.load_packet_errors = errors[0] +| errors[1];
        mark(.load_packets, record.load_packets != 0 and record.memory_blocks != 0 and record.load_packet_errors == 0 and record.late_accesses == 0);
        mark(.load_deadlines, record.microphone_halves != 0 and record.microphone_gaps == 0 and
            record.microphone_overruns == 0 and record.pixel_frames != 0 and record.pixel_gaps == 0);
    }

    fn start_all() !void {
        try Pixels.init();
        pixels_are_on = true;
        microzig.interrupt.enable(.SERCOM5);
        try Microphone.init();
        try Microphone.start();
        mover = try dmac.claim();
        try move_memory();
        try trigger_timer.start(.DIV1, mover_cycles);
    }

    fn stop() void {
        const channel = mover orelse return;
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            mover = null;
        }
        channel.stop() catch @panic("the DMA channel does not stop");
        channel.release();
        trigger_timer.stop();
        Microphone.stop() catch @panic("the microphone does not stop");
        Microphone.deinit() catch {};
        Pixels.write(&@as([10]Color, @splat(.{ .r = 0, .g = 0, .b = 0 }))) catch {};
        microzig.interrupt.disable(.SERCOM5);
        Pixels.deinit();
    }

    /// Between two words. A trigger moves one word (DS 20.6.2.6), so it has to come again and again.
    const mover_cycles = 16;

    /// Onto itself, so that the DMAC only reads and writes RAM.
    fn move_memory() !void {
        const channel = mover orelse return;
        try channel.start(.{
            .source = .{ .increment = @intFromPtr(&memory) },
            .destination = .{ .increment = @intFromPtr(&memory) },
            .beat = .word,
            .count = memory.len,
            .trigger = trigger_timer.trigger,
            .on_done = .init(on_moved, null),
        });
    }

    fn on_moved(_: ?*anyopaque, result: dmac.Result) void {
        if (result == .done) blocks +%= 1;
        move_memory() catch {};
        if (options.interrupt) share_time();
    }

    /// The host always has a packet, so the handler of USB would not leave enough time to compute the samples. It gets
    /// about half of the time in this way, and all that is left between two halves of the ring by `unlock`.
    fn share_time() void {
        if (blocks & 4 == 0) {
            microzig.interrupt.disable(.USB);
        } else if (!is_locked) microzig.interrupt.enable(.USB);
    }

    /// `TXC` sets when the SPI runs out of bytes. While the driver still has the SPI that is a gap in a frame. At the
    /// end of a frame the driver turns the SPI off before the last byte has gone out (DS 27.8.6).
    const transmit_complete = 1 << 1;

    fn on_pixel_gap() callconv(.c) void {
        pixel_spi.INTFLAG.write_raw(transmit_complete);
        pixel_spi.INTENCLR.write_raw(transmit_complete);
        if (pixel_spi.CTRLA.read().ENABLE != 0) gaps +|= 1;
    }
};

// Suspend and resume

fn write_resume() void {
    var control = device.control;
    control.upstream_resume = true;
    regs.CTRLB.write_raw(@bitCast(control));
}

const Signal = struct {
    delay: u64 = 0,
    /// The time between two looks at the link is the difference.
    shortest: u64 = 0,
    longest: u64 = 0,

    /// Of 1 to 15 ms (USB 2.0, 7.1.7.7).
    fn is_valid(signal: Signal, seen: BusSeen) bool {
        return seen.signal_ended and seen.wakeup_set and
            signal.shortest >= hal.clocks.main_hz / 1_000 and signal.longest <= hal.clocks.main_hz / 1_000 * 15;
    }
};

/// Follows the device's own signal from the write of `UPRSM` on, without a call of `poll`. With `clears_suspended` a
/// `SUSPEND` after this can only be one that sets after the signal has begun.
fn watch_signal(seen: *BusSeen, start: u64, clears_suspended: bool) Signal {
    // Before the last look without the signal, after the first one with it, and before the last one with it.
    var absent = start;
    var began: ?u64 = null;
    var present = start;
    seen.suspended_before_signal = read_events().suspended;
    while (true) {
        const before = hal.time.get_ticks();
        const link_state = read_link_state();
        const after = hal.time.get_ticks();
        log.observe();
        if (link_state == .own_resume) {
            if (began == null) {
                began = after;
                seen.signal_began = true;
                seen.suspended_cleared = seen.suspended_before_signal and !read_events().suspended;
                if (clears_suspended) clear_events(.{ .suspended = true });
            }
            present = before;
        } else if (began) |begin| {
            seen.signal_ended = true;
            seen.wakeup_set = read_events().wakeup;
            return .{ .delay = begin - start, .shortest = present -| begin, .longest = after - absent };
        } else absent = before;
        if (after - start > hal.clocks.main_hz / 1_000 * 30) return .{};
    }
}

/// Attaches for less than 60 ms. The host waits for at least 100 ms after an attach (USB 2.0, 7.1.7.3), so it sends
/// nothing in this time. Once is enough.
fn probe_idle_bus() void {
    if (record.idle_seen != BusSeen{}) return;
    take_over();
    device.init() catch |err| @panic(@errorName(err));
    if (options.interrupt) disable_line();
    const seen = &record.idle_seen;
    // The bus can count as silent right at the attach. Then the handler has taken the flag before the line was off.
    seen.suspended = device.bus_state == .suspended or wait_for_silence(10);
    // The host has not sent a frame since the attach, which has cleared both.
    seen.false_frame = read_events().start_of_frame or read_frame() != 0;
    clear_events(.{ .suspended = true, .start_of_frame = true, .wakeup = true });
    seen.suspended_again_alone = wait_for_silence(6);
    seen.false_frame = seen.false_frame or read_events().start_of_frame or read_frame() != 0;
    const start = hal.time.get_ticks();
    write_resume();
    const signal = watch_signal(seen, start, true);
    record.idle_signal_us = saturated(microseconds(signal.longest));
    seen.suspended_again = wait_for_silence(8);
    device.stop();
    mark(.idle_flags, seen.suspended and seen.suspended_again and !seen.false_frame);
    mark(.idle_signal, signal.is_valid(seen.*));
}

fn wait_for_silence(ms: u32) bool {
    var timeout: hal.time.Timeout = .init(ms * 1_000);
    while (!timeout.expired()) {
        log.observe();
        if (read_events().suspended) return true;
    }
    return false;
}

/// The host suspends the device twice. The device ends the first suspend, and the host the second one.
fn test_suspend() Stop!void {
    take_over();
    set_state(.running);
    const seen = &record.suspend_seen;
    if (!try wait_for_suspend()) {
        // The host did not allow it. No check gets a result.
        record.wakeup_result = @backingInt(WakeupResult.no_suspend);
        _ = try wait_for(.stop);
        _ = try end_control_step();
        return;
    }
    record.clock_suspended = measure_clock();
    seen.false_frame = read_events().start_of_frame;

    const start = hal.time.get_ticks();
    if (function.vendor.remote_wakeup(&device.interface)) |_| {
        record.wakeup_result = @backingInt(WakeupResult.ok);
        const signal = watch_signal(seen, start, false);
        record.wakeup_delay_us = saturated(microseconds(signal.delay));
        record.wakeup_signal_us = saturated(microseconds(signal.longest));
        seen.resumed = try wait_until_awake(hal.clocks.main_hz);
        record.clock_resumed = measure_clock();
        mark(.remote_wakeup, seen.resumed and signal.is_valid(seen.*));
        seen.suspended_again = try wait_for_suspend();
    } else |err| record.wakeup_result = @backingInt(switch (err) {
        inline else => |e| @field(WakeupResult, @errorName(e)),
    });
    // The script asks for the status some time after the second suspend.
    if (function.vendor.suspended()) {
        seen.resumed_by_host = try wait_until_awake(seconds(20));
        if (record.clock_resumed == 0) record.clock_resumed = measure_clock();
    }
    _ = try wait_for(.stop);
    _ = try end_control_step();
    mark(.suspended, seen.suspended and seen.resumed_by_host and !seen.false_frame and
        (seen.suspended_again or record.wakeup_result != @backingInt(WakeupResult.ok)));
}

fn wait_for_suspend() Stop!bool {
    const start = hal.time.get_ticks();
    while (!function.vendor.suspended()) {
        if (has_command() or hal.time.get_ticks() - start > seconds(20)) return false;
        try turn();
    }
    record.suspends += 1;
    record.suspend_seen.suspended = true;
    return true;
}

fn wait_until_awake(cycles: u64) Stop!bool {
    const start = hal.time.get_ticks();
    while (function.vendor.suspended()) {
        if (hal.time.get_ticks() - start > cycles) return false;
        try turn();
    }
    return true;
}

// The serial port

/// Both sides send these, numbered from 0 in each session of the terminal.
const Frame = extern struct {
    const first_byte = 0xa5;
    const Kind = enum(u8) { numbers = 'N', finish = 'F', record = 'R', troubles = 'T', _ };

    start: u8 = first_byte,
    kind: Kind,
    /// The host's differs in each session.
    session: u16,
    /// In `finish` the host's errors.
    number: u16,
    check: u16,

    fn init(kind: Kind, session: u16, number: u16) Frame {
        return .{ .kind = kind, .session = session, .number = number, .check = check_of(kind, session, number) };
    }

    fn check_of(kind: Kind, session: u16, number: u16) u16 {
        return number *% 31 +% session *% 257 +% @backingInt(kind) +% 0x5a5a;
    }

    fn is_valid(frame: Frame) bool {
        return frame.start == first_byte and frame.check == check_of(frame.kind, frame.session, frame.number);
    }
};

const Terminal = struct {
    generation: ?u32 = null,
    host_session: ?u16 = null,
    is_new: bool = true,
    /// Bytes of a frame that has not arrived whole.
    received: [@sizeOf(Frame)]u8 = undefined,
    received_len: usize = 0,
    expected: u16 = 0,
    sending: Frame = undefined,
    sent_len: usize = @sizeOf(Frame),
    next: u16 = 0,

    fn begin(self: *Terminal, generation: u32) void {
        self.* = .{ .generation = generation, .host_session = self.host_session };
    }

    /// Returns the host's last frame.
    fn receive(self: *Terminal, port: *usb.drivers.CDC.Runtime) ?Frame {
        while (true) {
            const len = port.read(self.received[self.received_len..]);
            if (len == 0) return null;
            link.heard_at = hal.time.get_ticks();
            self.received_len += len;
            if (self.received_len < self.received.len) continue;
            self.received_len = 0;
            const frame = std.mem.bytesToValue(Frame, &self.received);
            if (!frame.is_valid()) {
                record.terminal_errors +|= 1;
                const bytes = std.mem.bytesToValue([2]u32, &self.received);
                troubles.add(.{ .kind = .bytes, .expected = self.due(), .got = bytes[0], .more = bytes[1] });
                // Look for the next frame at the next byte.
                std.mem.copyForwards(u8, self.received[0 .. self.received.len - 1], self.received[1..]);
                self.received_len = self.received.len - 1;
                continue;
            }
            if (frame.kind == .finish) return frame;
            self.check(frame);
        }
    }

    fn check(self: *Terminal, frame: Frame) void {
        record.terminal_frames +%= 1;
        // Bytes of a terminal that is closed must not come after the next one has opened.
        const wrong_session = if (self.host_session) |last| self.is_new == (last == frame.session) else false;
        if (wrong_session or frame.number != self.expected) {
            record.terminal_errors +|= 1;
            troubles.add(.{ .kind = .frame, .expected = self.due(), .got = @as(u32, frame.session) << 16 | frame.number });
        }
        self.host_session = frame.session;
        self.is_new = false;
        self.expected = frame.number +% 1;
    }

    fn due(self: *const Terminal) u32 {
        return @as(u32, self.host_session orelse 0xffff) << 16 | self.expected;
    }

    fn send(self: *Terminal, port: *usb.drivers.CDC.Runtime) void {
        for (0..8) |_| {
            if (self.sent_len == @sizeOf(Frame)) {
                self.sending = .init(.numbers, @truncate(self.generation.?), self.next);
                self.next +%= 1;
                self.sent_len = 0;
            }
            if (!self.send_rest(port)) return;
        }
    }

    fn send_rest(self: *Terminal, port: *usb.drivers.CDC.Runtime) bool {
        self.sent_len += port.write(std.mem.asBytes(&self.sending)[self.sent_len..]);
        return self.sent_len == @sizeOf(Frame);
    }
};

/// Leaves the bus and comes back as a serial port. The last step.
fn test_serial() Stop!End {
    enter(.serial);
    take_over();
    device.leave(&function);
    function.attached = .serial;
    follow_configuration();
    attach();
    if (options.interrupt) give_back();

    var terminal: Terminal = .{};
    const last = while (true) {
        turn() catch |err| switch (err) {
            error.ConfigurationLost => follow_configuration(),
            else => |e| return e,
        };
        lock();
        defer unlock();
        const port = function.serial_port() orelse continue;
        const session = port.session();
        if (terminal.generation != session.generation) {
            terminal.begin(session.generation);
            if (session.phase == .open) record.terminal_sessions +|= 1;
        }
        if (session.phase != .open) continue;
        if (terminal.receive(port)) |frame| {
            record.touches = saturated(port.closes().touches);
            break frame;
        }
        terminal.send(port);
    };
    record.terminal_errors +|= last.number;
    mark(.terminal, record.terminal_errors == 0 and record.terminal_sessions >= 2 and record.terminal_frames != 0 and
        record.touches == 1);
    mark_enumeration();
    record.end = @backingInt(End.finished_by_serial);
    send_record(&terminal) catch {};
    return .finished_by_serial;
}

/// The host has no other way to read it before the bootloader's drive appears.
fn send_record(terminal: *Terminal) Stop!void {
    const bytes = std.mem.asBytes(&record);
    record.last_step = @backingInt(current);
    record.checksum = std.hash.Crc32.hash(bytes[0 .. bytes.len - 4]);
    const start = hal.time.get_ticks();
    var stage: enum { last_frame, header, record, troubles_header, troubles, flush } = .last_frame;
    var sent: usize = 0;
    const troubles_bytes = std.mem.sliceAsBytes(troubles.entries[0..troubles.count]);
    while (hal.time.get_ticks() - start < seconds(2)) {
        try turn();
        lock();
        defer unlock();
        const port = function.serial_port() orelse return;
        switch (stage) {
            .last_frame => if (terminal.send_rest(port)) {
                terminal.sending = .init(.record, @truncate(terminal.generation.?), bytes.len);
                terminal.sent_len = 0;
                stage = .header;
            },
            .header => if (terminal.send_rest(port)) {
                stage = .record;
            },
            .record => {
                sent += port.write(bytes[sent..]);
                if (sent == bytes.len) {
                    terminal.sending = .init(.troubles, @truncate(terminal.generation.?), @intCast(troubles_bytes.len));
                    terminal.sent_len = 0;
                    stage = .troubles_header;
                }
            },
            .troubles_header => if (terminal.send_rest(port)) {
                sent = 0;
                stage = .troubles;
            },
            .troubles => {
                sent += port.write(troubles_bytes[sent..]);
                if (sent == troubles_bytes.len) stage = .flush;
            },
            .flush => {
                _ = port.flush();
                if (port.session().tx_idle) return;
            },
        }
    }
}
