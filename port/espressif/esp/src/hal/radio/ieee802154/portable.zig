//! Stationary portable IEEE 802.15.4 handle for the ESP32-C6/H2. Public calls
//! are serialized by the owning task. The masked route also serves slot 29.
const std = @import("std");
const microzig = @import("microzig");
const common = @import("../../radio.zig");
const core = @import("portable_core.zig");
const mac = @import("portable_mac.zig");
const trace = @import("portable_trace.zig");
const lifecycle = @import("portable_lifecycle.zig");
const variant = @import("portable_variant.zig");
pub const has_crc_injection = variant.has_crc_injection;
pub const CompareTrial = mac.CompareTrial;
pub const TraceSample = trace.TraceSample;
pub const Bench = mac.Bench;
pub const TracePoint = trace.TracePoint;
pub const CcaCharges = trace.CcaCharges;
pub const FilterProbe = mac.FilterProbe;
pub const SfdBracket = mac.SfdBracket;

const Interface = microzig.drivers.base.IEEE802154_Radio;
const irq = microzig.cpu.interrupt;
const rtos = microzig.options.hal.rtos;
pub const Options = struct {
    wake: @import("../../system/esp32_c6.zig").CPU_Interrupt,
    instrumented: bool = false,
};

const root = @import("root");
const option: Options = if (@hasDecl(root, "esp_ieee802154_portable"))
    root.esp_ieee802154_portable
else
    @compileError("declare esp_ieee802154_portable in the image root to use the portable radio");
const Executor = mac.Executor(option.wake, option.instrumented);
const Lifecycle = lifecycle.Adapter(Radio, struct {
    pub const RfBinding = variant.NativeRf;
    pub const mask = microzig.interrupt.enter_critical_section;

    pub fn route_busy(_: *Radio) bool {
        return irq.get_mapped_interrupt(.zb_mac) != null or
            irq.get_mapped_interrupt(option.wake.source()) != null or irq.is_enabled(mac.slot);
    }

    pub fn routed(self: *Radio) bool {
        return self.executor.routed;
    }

    pub fn rf_hardware(_: *Radio) RfBinding.Hardware {
        return .{};
    }

    pub fn rf_started(self: *Radio, offset: i8) void {
        self.executor.rf_started(offset, &self.rf.lease);
    }

    pub fn configure_mac(self: *Radio) void {
        self.executor.configure_enabled_mac();
    }

    pub fn rf_stopping(self: *Radio) void {
        self.executor.rf_stopping();
    }
});

extern const __esp154_portable_iram: u8;

var owner: ?*Radio = null;
var releasing = false;

pub const interrupt_handler: microzig.cpu.InterruptHandler = .{ .c = irq_entry };

fn irq_entry(_: *microzig.cpu.TrapFrame) linksection(".ram_text") callconv(.c) void {
    // Slot 29 has highest priority and the ESP RISC-V trampoline keeps MIE masked.
    const self = owner orelse return;
    if (!self.executor.routed) return;
    if (@hasDecl(@import("root"), "esp_ieee802154_usj_overlap"))
        self.executor.bench.usj_overlap = @import("root").esp_ieee802154_usj_overlap();
    self.executor.set_dispatch_origin(.slot29);
    defer {
        self.executor.set_dispatch_origin(.foreground);
        if (@hasDecl(@import("root"), "esp_ieee802154_usj_overlap")) self.executor.bench.usj_overlap = false;
    }
    self.state.dispatch_interrupt(&self.executor);
}

pub const Radio = struct {
    state: core.State = .{},
    executor: Executor = .{},
    rf: Lifecycle.Rf = .{},

    pub const InitError = if (variant.is_h2) Interface.Error || std.mem.Allocator.Error else Interface.Error || common.InitError;

    /// Initialize this stationary handle and reserve the route. Enable
    /// acquires the PHY and maps the two interrupt sources.
    pub fn init(self: *Radio, allocator: std.mem.Allocator) InitError!void {
        // Require the linker layout that keeps the compiler's anonymous
        // ISR constants in RAM with the executable code.
        asm volatile (""
            :
            : [layout] "r" (&__esp154_portable_iram),
        );
        comptime {
            if (!microzig.options.hal.radio.radios.ieee802154)
                @compileError("portable IEEE 802.15.4 requires hal.radio.radios.ieee802154");
            irq.expect_handler(mac.slot, interrupt_handler);
            if (!variant.is_h2 and microzig.options.hal.radio.interrupt == mac.slot)
                @compileError("portable IEEE 802.15.4 reserves CPU interrupt 29");
            if (variant.is_h2 and option.wake == microzig.hal.phy_scheduler_options.cpu_interrupt)
                @compileError("portable IEEE 802.15.4 wake collides with the H2 PHY scheduler");
            if (!variant.is_h2 and rtos.enable and (rtos.interrupt == mac.slot or rtos.cpu_interrupt == option.wake))
                @compileError("portable IEEE 802.15.4 IRQ resources collide with RTOS");
        }
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (owner != null or releasing) return error.Busy;
            self.executor = .{};
            self.rf = .{};
            try as_void(self.dispatch_locked(.{ .init = true }));
            owner = self;
        }
        errdefer {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            self.state.installed = false;
            owner = null;
        }
        if (variant.is_h2) {
            try self.executor.phy_tracker.init(allocator);
        } else {
            try common.init(allocator);
            @import("../timer.zig").prioritize_phy_worker();
        }
    }

    pub fn deinit(self: *Radio) Interface.Error!void {
        errdefer self.release_idle_rf();
        {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (owner != self) return;
            try as_void(self.dispatch_locked(.deinit));
            owner = null;
            releasing = true;
        }
        // RF and timer cleanup can wait on RTOS work. Keep Init excluded
        // until it is safe to give the hardware and common resources away.
        self.release_idle_rf();
        if (variant.is_h2) self.executor.phy_tracker.deinit() else common.deinit();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        releasing = false;
    }

    pub fn ieee802154_radio(self: *Radio) Interface {
        return .{ .ptr = self, .vtable = &vtable };
    }

    pub fn queued_event_count(self: *Radio) usize {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return self.state.queue.len;
    }

    /// Bench-only storage. Inspect trace data while masked or after Disable.
    pub fn bench(self: *Radio) *mac.Bench {
        if (!option.instrumented) @compileError("select IEEE 802.15.4 bench instrumentation");
        return &self.executor.bench;
    }

    /// Capture a live latch while the caller controls interrupt masking.
    pub fn bench_bracket_sfd(self: *Radio, receive: bool, hold_us: u32, timeout_us: u32) ?SfdBracket {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return self.executor.bracket_sfd(receive, hold_us, timeout_us);
    }

    const release_idle_rf = Lifecycle.release_idle_rf;

    fn dispatch_locked(self: *Radio, call: core.Call) core.Reply {
        var unused: ?Interface.Event = null;
        return self.state.dispatch(&self.executor, &call, &unused);
    }

    fn observe(self: *Radio, call: core.Call) core.Reply {
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return self.dispatch_locked(call);
    }

    fn dispatch(self: *Radio, call: core.Call) core.Reply {
        defer self.release_idle_rf();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        return self.dispatch_locked(call);
    }

    fn transmit(self: *Radio, request: *const Interface.TxRequest) Interface.Error!void {
        const vacant = blk: {
            const cs = microzig.interrupt.enter_critical_section();
            defer cs.leave();
            if (self.state.phase == .D) return error.InvalidState;
            break :blk self.state.can_stage_tx();
        };
        // The only writer of this staging slot is this task. With no
        // admitted TX the ISR can't hand it to DMA before the reducer commits.
        const len = if (vacant) self.state.copy_tx(request.bytes) catch 255 else 255;
        const entropy = if (vacant and request.csma_ca and request.max_csma_backoffs != 0)
            variant.entropy()
        else
            1;
        return as_void(self.dispatch(.{ .tx = .{
            .len = len,
            .channel = request.channel,
            .cca = request.csma_ca,
            .max_backoffs = request.max_csma_backoffs,
            .retries = request.max_frame_retries,
            .timed = request.tx_at_us != null,
            .power = if (request.tx_power) |dbm| variant.effective_power(dbm) else null,
            .entropy = entropy,
        } }));
    }

    fn poll(self: *Radio, mode: Interface.PollMode) ?Interface.Event {
        defer self.release_idle_rf();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        var event: ?Interface.Event = null;
        const call: core.Call = .{ .poll = mode };
        _ = self.state.dispatch(&self.executor, &call, &event);
        // IDF v6.1.1 esp_ieee802154_dev.c:ieee802154_rx_frame_info_update
        // compensates the DMA metadata. Keep the reducer's raw frame view shared.
        if (variant.is_h2) if (event) |*result| switch (result.*) {
            .rx => |*frame| frame.rssi +|= self.executor.rssi_offset,
            .tx_done => |*done| if (done.ack) |*ack| {
                ack.rssi +|= self.executor.rssi_offset;
            },
            else => {},
        };
        return event;
    }

    fn typed_setting(self: *Radio, setting: core.Setting) Interface.Error!void {
        return as_void(self.dispatch(.{ .setting = setting }));
    }

    fn rssi(self: *Radio) Interface.Error!i8 {
        defer self.release_idle_rf();
        const cs = microzig.interrupt.enter_critical_section();
        defer cs.leave();
        self.executor.read_rssi = true;
        defer self.executor.read_rssi = false;
        return as_sample(self.dispatch_locked(.rssi));
    }
};

fn from(ptr: *anyopaque) *Radio {
    return @ptrCast(@alignCast(ptr));
}

const as_void = lifecycle.as_void;

fn as_sample(reply: core.Reply) Interface.Error!i8 {
    return switch (reply) {
        .failure => |err| err,
        .sample => |n| n,
        else => unreachable,
    };
}

fn effect(comptime call: core.Call) *const fn (*anyopaque) Interface.Error!void {
    return &struct {
        fn run(ptr: *anyopaque) Interface.Error!void {
            return as_void(from(ptr).dispatch(call));
        }
    }.run;
}

fn setter(comptime tag: std.meta.Tag(core.Setting)) *const fn (*anyopaque, @FieldType(core.Setting, @tagName(tag))) void {
    return &struct {
        fn run(ptr: *anyopaque, value: @FieldType(core.Setting, @tagName(tag))) void {
            _ = from(ptr).dispatch(.{ .setting = @unionInit(core.Setting, @tagName(tag), value) });
        }
    }.run;
}

fn typed_setter(comptime tag: std.meta.Tag(core.Setting)) *const fn (*anyopaque, @FieldType(core.Setting, @tagName(tag))) Interface.Error!void {
    return &struct {
        fn run(ptr: *anyopaque, value: @FieldType(core.Setting, @tagName(tag))) Interface.Error!void {
            return from(ptr).typed_setting(@unionInit(core.Setting, @tagName(tag), value));
        }
    }.run;
}

const vtable: Interface.VTable = .{
    .capabilities = Adapter.capabilities,
    .now_us = Adapter.now_us,
    .state = Adapter.state,
    .receive_sensitivity = Adapter.sensitivity,
    .enable = Lifecycle.enable,
    .disable = Lifecycle.disable,
    .sleep = effect(.sleep),
    .receive = Adapter.receive,
    .transmit = Adapter.transmit,
    .energy_scan = Adapter.scan,
    .cca = effect(.cca),
    .rssi = Adapter.rssi,
    .poll = Adapter.poll,
    .fault_pending = Adapter.fault_pending,
    .set_notify = Adapter.notify,
    .set_pan_id = setter(.pan),
    .set_short_address = setter(.short),
    .set_extended_address = setter(.extended),
    .set_pan_coordinator = setter(.coordinator),
    .set_promiscuous = setter(.promiscuous),
    .get_promiscuous = Adapter.promiscuous,
    .set_rx_on_when_idle = typed_setter(.idle),
    .set_tx_power = Adapter.set_power,
    .get_tx_power = Adapter.power,
    .set_cca_threshold = typed_setter(.threshold),
    .get_cca_threshold = Adapter.threshold,
    .set_src_match_enabled = setter(.match_enabled),
    .add_src_match = typed_setter(.match_add),
    .remove_src_match = typed_setter(.match_remove),
    .clear_src_match = setter(.match_clear),
};

const Adapter = struct {
    fn capabilities(_: *anyopaque) Interface.Capabilities {
        return core.State.capabilities;
    }
    fn now_us(ptr: *anyopaque) u64 {
        return from(ptr).observe(.now_us).time;
    }
    fn state(ptr: *anyopaque) Interface.State {
        return from(ptr).observe(.state).state;
    }
    fn sensitivity(_: *anyopaque) i8 {
        return variant.sensitivity_dbm;
    }
    fn receive(ptr: *anyopaque, channel: u8) Interface.Error!void {
        return as_void(from(ptr).dispatch(.{ .receive = channel }));
    }
    fn transmit(ptr: *anyopaque, request: *const Interface.TxRequest) Interface.Error!void {
        return from(ptr).transmit(request);
    }
    fn scan(ptr: *anyopaque, channel: u8, duration: u32) Interface.Error!void {
        return as_void(from(ptr).dispatch(.{ .scan = .{ .channel = channel, .duration = duration } }));
    }
    fn rssi(ptr: *anyopaque) Interface.Error!i8 {
        return from(ptr).rssi();
    }
    fn poll(ptr: *anyopaque, mode: Interface.PollMode) ?Interface.Event {
        return from(ptr).poll(mode);
    }
    fn fault_pending(ptr: *anyopaque) Interface.FaultPending {
        return from(ptr).observe(.fault_pending).fault;
    }
    fn notify(ptr: *anyopaque, hook: ?Interface.Notify) void {
        _ = from(ptr).dispatch(.{ .notify = hook });
    }
    fn promiscuous(ptr: *anyopaque) bool {
        return from(ptr).observe(.get_promiscuous).value;
    }
    fn set_power(ptr: *anyopaque, dbm: i8) Interface.Error!void {
        return from(ptr).typed_setting(.{ .power = variant.effective_power(dbm) });
    }
    fn power(ptr: *anyopaque) i8 {
        return from(ptr).observe(.get_tx_power).sample;
    }
    fn threshold(ptr: *anyopaque) Interface.Error!i8 {
        return as_sample(from(ptr).observe(.get_cca_threshold));
    }
};
