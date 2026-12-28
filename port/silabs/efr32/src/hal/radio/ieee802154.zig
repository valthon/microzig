//! IEEE 802.15.4 driver for the EFR32MG24 on Silicon Labs' RAIL library. RAIL
//! owns the radio, its interrupts, the address filter and the ACK's turnaround.
//! This driver decides what it does, and gives it the shape of
//! `drivers.base.IEEE802154_Radio`.
//!
//! docs/design/efr32-ieee802154.md has the phases, the events, the timing budget
//! and the reasons. RAIL is reached through a table of calls only, so the same
//! code runs on the host against a simulated radio.
const std = @import("std");
const builtin = @import("builtin");
const rail = @import("rail_calls.zig");
const rules = @import("ieee802154_rules.zig");

pub const Config = struct {
    /// Received frames that can wait for `poll`, with the one that it last returned.
    /// The default is the size of RAIL's own queue: a page erase of `hal.flash`
    /// delays the driver, and frames that the radio acknowledges meanwhile need a slot.
    rx_slots: u8 = 16,
    /// Of the crystal that clocks the radio.
    clock_accuracy_ppm: u8 = 40,
};

// EFR32MG24 data sheet, "RF Transmitter General Characteristics", POUTMIN and
// POUTMAX of the 20 dBm amplifier at PAVDD = 3.3 V, in whole dBm.
const min_tx_power_dbm = -34;
const max_tx_power_dbm = 19;

/// `drivers` is the shared driver library and `raw` the calls to RAIL. The chip
/// has one radio, and one handle can be installed at a time. An image uses one
/// `config`: RAIL cannot be started again for another.
pub fn Radio(comptime drivers: type, comptime raw: rail.Calls, comptime enhanced: bool, comptime config: Config) type {
    if (config.rx_slots == 0 or config.rx_slots > 32)
        @compileError("Config.rx_slots must be 1 to 32");

    return struct {
        const Self = @This();
        const Interface = drivers.base.IEEE802154_Radio;
        const Error = Interface.Error;
        const mac = drivers.ieee802154;
        const Frames = rules.Frames(drivers);

        const Call = std.meta.FieldEnum(rail.Calls);

        /// What outlives a handle: RAIL cannot be stopped or started twice.
        const Chip = struct {
            route: ?*Self = null,
            library: enum { not_started, running, broken } = .not_started,
            protocol: bool = false,
            /// RAIL gave up. Nothing is asked of it until a chip reset.
            asserted: bool = false,
            assertion_code: u32 = 0,
            clock: rules.Clock = .{},
        };
        pub var chip: Chip = .{};

        /// What RAIL was last told to do.
        pub const Phase = enum { disabled, off, rx, csma, tx_cca, armed, tx, ack_wait, ed, cca, quarantined };
        const Operation = enum { none, transmit, energy_scan, cca };

        const Watchdog = struct {
            at: u64,
            /// Of the first expiry. The completion can be latched behind it.
            first: ?u64 = null,

            const Verdict = enum { quiet, expired, unread };

            fn check(self: *Watchdog, now: u64) Verdict {
                if (now < self.at) return .quiet;
                self.at = now + rules.watchdog_grace_us;
                const first = self.first orelse {
                    self.first = now;
                    return .quiet;
                };
                if (!raw.interrupt_pending()) return .expired;
                return if (now - first >= rules.timer_overdue_us) .unread else .quiet;
            }
        };

        const Want = struct {
            /// A late frame must clear both the operation bound and the
            /// start of the current request.
            counts_from: u64 = 0,
            explicit_from: ?u64 = null,
            idle: bool = false,
            idle_suspended: bool = false,
            channel: u8 = 11,
            response_until: ?u64 = null,
            response_channel: u8 = 11,
            promise: enum { none, behind_window, owed } = .none,
            after_fault: ?struct { channel: u8, owed: bool } = null,

            fn intent(self: *const Want) ?u8 {
                return if (self.explicit_from != null or (self.idle and !self.idle_suspended)) self.channel else null;
            }

            fn withdraw(self: *Want) void {
                self.explicit_from = null;
                self.promise = .none;
            }

            fn save(self: *Want) void {
                const channel = self.intent() orelse return;
                const owed = if (self.after_fault) |old| old.channel == channel and old.owed else false;
                self.after_fault = .{ .channel = channel, .owed = owed or self.promise != .none };
            }

            fn end_response(self: *Want, at: u64, promote: bool) void {
                const until = self.response_until orelse return;
                self.counts_from = @max(self.counts_from, @min(at, until));
                // A caller that withdraws the intent clears the promise with it.
                if (promote and self.promise == .behind_window) self.promise = .owed;
                self.response_until = null;
            }
        };

        /// All that decides whether a frame is delivered.
        const Delivery = struct {
            filter: mac.frame.Filter align(4) = .{ .pan = 0xffff, .short = 0xffff, .extended = @splat(0) },
            /// In promiscuous mode only.
            bad_fcs: bool = false,
        };

        const Settings = struct {
            delivery: Delivery = .{},
            /// Of `delivery`, for the frames that have ended.
            history: rules.History(Delivery, rules.delivery_changes) = .{ .present = .{} },
            /// Whether ACKs were paused at the end of a frame. It never runs
            /// full, so that no frame waits for an ACK that is not owed, and no
            /// counter comes back from an ACK that was sent.
            pauses: rules.History(rules.Certainty, 16) = .{ .present = .yes },
            power: i8 = 0,
            cca_threshold: i8 = -75,
            source_match: Frames.SourceMatch = .{},
        };

        /// What RAIL has of the settings, in one word to compare and to copy.
        const Given = packed struct(u32) {
            /// False if RAIL has none of it.
            known: bool = false,
            // Which parts of the address filter are as the settings have them.
            pan: bool = false,
            short: bool = false,
            extended: bool = false,
            alternate_short: bool = false,
            unaddressed: bool = false,
            promiscuous: bool = false,
            ignore_crc_errors: bool = false,
            disable_frame_detection: bool = false,
            paused: bool = false,
            /// Slot 2 has the source address of the frame that we send.
            sender: bool = false,
            _: u5 = 0,
            power: i8 = 0,
            cca_threshold: i8 = 0,
        };

        const Stop = struct { at: u64, waited: bool };

        const Tx = struct {
            plan: mac.keys.TxPlan = .{},
            bytes: [Interface.max_frame_len]u8 = undefined,
            len: u8 = 0,
            header: mac.frame.Header = undefined,
            wants_ack: bool = false,
            channel: u8 = 11,
            /// Null launches without a CCA.
            csma: ?rail.Csma = null,
            power: i8 = 0,
            /// Our extended address at the request: the header has the same one.
            extended: [8]u8 = @splat(0),
            /// Requested end of the SFD.
            at: ?u64 = null,
            receive_after: bool = false,
            keep_receive: bool = false,
            may_open_window: bool = true,
            retries_left: u8 = 0,
            attempt: u16 = 0,

            /// No attempt is on the radio: the next one is due at `due`.
            waiting: bool = false,
            due: u64 = 0,

            // The attempt on the radio.
            /// First octet of the frame that the clear event writes.
            first: ?usize = null,
            /// The FIFO has the request, with zeros from the first octet that a
            /// launch writes.
            staged: bool = false,
            taken: ?mac.keys.TakenCounter = null,
            /// RAIL's start tick, or when the preamble comes at the latest.
            expected: u64 = 0,
            /// Raw capture before launch, or the earliest possible start if the read failed.
            before: union(enum) { retained: u32, since: u64 } = undefined,
            preamble: ?u64 = null,
            stop: ?Stop = null,
            /// Decided before the attempt has ended.
            verdict: ?Interface.TxStatus = null,

            // What the terminal reports.
            spent: ?u32 = null,
            spent_csl: [4]u8 = undefined,
            /// Zero before the first start, and null after a fault.
            started_us: ?u64 = 0,
            reached_air: bool = false,
            ack: Interface.RxFrame = undefined,
            ack_bytes: [Interface.max_frame_len]u8 = undefined,

            fn frame(self: *const Tx) []const u8 {
                return self.bytes[0..self.len];
            }
        };

        const Scan = struct {
            duration: u32 = 0,
            next: u64 = 0,
            settled_by: u64 = 0,
            end: ?u64 = null,
            highest: i8 = 0,
        };

        const Cancel = struct { asked: u64 = 0, agreed: u64 = 0 };

        /// What a request event has decided, and about which frame. It stays the
        /// same until that frame is judged, whatever comes in between.
        const Reply = struct {
            /// False if RAIL gave nothing to know the frame by.
            known: bool = false,
            is_read: bool = false,
            /// The end of the frame, give or take `slack`. Two frames never end
            /// this close to each other.
            end: u64 = 0,
            slack: u64 = 0,
            at: u64 = 0,
            answer: rules.AckAnswer = .{ .ack = false, .pending = false, .power = 0 },
            /// RAIL has agreed to send no ACK.
            cancelled: bool = false,
            /// What RAIL was told to send: the Pending bit, and the length of
            /// an enhanced ACK, with its FCS.
            pending: bool = false,
            len: u8 = 0,
            counter: ?mac.keys.TakenCounter = null,
            key_index: u8 = 0,

            const Place = enum { before, same, after };

            /// Where a frame is that ended at `end`.
            fn place(self: *const Reply, end: u64) Place {
                if (!self.known) return .same;
                if (end + self.slack < self.end) return .before;
                return if (end > self.end + self.slack) .after else .same;
            }
        };

        /// The frame in progress.
        const Staged = struct {
            part: enum { none, arriving, acking } = .none,
            /// When the callback came that told of it.
            told: u64 = 0,
            watchdog: Watchdog = .{ .at = 0 },
            /// The radio was taken from it. Only its latched completion is to come.
            taken: bool = false,
            /// The request event has come.
            requested: bool = false,
            reply: Reply = .{},

            // While its ACK is sent.
            /// The copy. Null if it was rejected.
            slot: ?u8 = null,
            owed: rules.Certainty = .no,
            /// RAIL has an ACK to send. It ends an enhanced one that was not
            /// written with an event of its own.
            has_ack: bool = false,
            ack_end: u64 = 0,
            /// What counts if no other event comes: one that came before can
            /// have been for this ACK.
            sent: bool = false,
            /// How a frame ended whose events came with those of this one.
            loss: ?Interface.RxError = null,

            fn stands(self: *const Staged) bool {
                return self.reply.answer.ack and !self.reply.cancelled;
            }

            /// Whether the frame has ended, by what was read of it.
            fn is_past(self: *const Staged, now: u64) bool {
                return self.reply.known and now > self.reply.end + self.reply.slack;
            }

            /// Whether the frame still arrives, by what was read of it.
            fn arrives(self: *const Staged, now: u64) bool {
                return self.part == .arriving and self.reply.known and now + rules.octet_us < self.reply.end;
            }
        };

        /// The ACKs that are over in the present set of events.
        const Over = struct {
            any: bool = false,
            /// Those that RAIL had to send, for a frame that was kept or not.
            owners: u8 = 0,
            slots: SlotSet = 0,
            /// The ones of them that it owed for certain.
            certain: SlotSet = 0,
        };

        const Slot = struct {
            frame: Interface.RxFrame,
            bytes: [rail.max_psdu_len]u8,
            /// The Pending bit of its ACK, if that was sent.
            pending: bool,
        };

        const Terminal = union(enum) { tx: Interface.TxStatus, scan: ?i8, cca: ?bool };
        const Entry = union(enum) {
            rx: u8,
            rx_error: Interface.RxError,
            tx_started: struct { at: ?u64, attempt: u16 },
            tx_done: Interface.TxStatus,
            scan_done: ?i8,
            cca_done: ?bool,
        };
        /// Identity of a key that no `return_counter` finds.
        const no_key = 0;
        const max_retries = 7;
        const rx_error_entries = 4;
        /// All that can be unread at once: the starts and the terminal of one
        /// operation, the frames, one overrun and the other receive errors.
        const queue_len = (1 + max_retries) + 1 + config.rx_slots + 1 + rx_error_entries;
        const slot_count = config.rx_slots + 1;
        const SlotSet = @Int(.unsigned, slot_count);

        phase: Phase = .disabled,
        op: Operation = .none,
        /// State that a CCA reports.
        cca_state: Interface.State = .sleep,
        /// Nothing starts RAIL: a stop runs, or a fault waits for its settlement.
        stopping: bool = false,
        /// A fault has stopped the radio, and nobody has settled what was left.
        unsettled: bool = false,
        /// The radio cannot be brought back.
        lost: bool = false,
        in_callback: bool = false,
        in_section: bool = false,
        /// The section is inside a mask of its caller, so no callback can run.
        nested: bool = false,

        /// RAIL's receiver is off, or goes off with the frame in progress. RAIL
        /// turns it on at the end of every transmit, however that ends. An
        /// assessment alone leaves it as it was.
        rx_closed: bool = true,
        active_channel: u8 = 11,
        want: Want = .{},
        windows: rules.Windows = .{},
        /// A launch or a retune waits for the end of the frame in progress.
        held: bool = false,
        recheck_at: ?u64 = null,
        /// The deadline for which RAIL's timer is set, and when it expires.
        alarm: ?struct { deadline: u64, expires: u64 } = null,
        watchdog: ?Watchdog = null,

        settings: Settings = .{},
        given: Given = .{},
        mac_state: mac.keys.State = .{},

        tx: Tx = .{},
        scan: Scan = .{},
        staged: Staged = .{},
        part: Frames.Part = undefined,
        /// The last times that RAIL agreed to send no ACK, whatever frames they
        /// were for.
        cancels: [4]Cancel = @splat(.{}),
        /// The end of the last one before those.
        forgotten_cancel: u64 = 0,
        /// Time of the callback's entry.
        entered: u64 = 0,
        over: Over = .{},
        /// What the set says of a frame that did not arrive, until one takes it.
        loss: ?Interface.RxError = null,
        /// The last sync event left no stage, so its frame had ended, and what
        /// became of that is still to come.
        sync_is_open: bool = false,
        /// The next frame ended a stage. How that one ended is still to come.
        end_is_late: bool = false,
        /// The driver has ended reception, and the event of the frame that it
        /// may have cut is still to come. Without this RAIL has aborted a frame
        /// that it did not want.
        has_cut: bool = false,

        terminal: ?Terminal = null,
        unread_terminal: bool = false,
        queue: [queue_len]Entry = undefined,
        queue_head: u8 = 0,
        queue_used: u8 = 0,
        unread_errors: u8 = 0,
        unread_overrun: bool = false,
        slots: [slot_count]Slot = undefined,
        /// The slot that takes the next packet.
        spare: u8 = 0,
        free_slots: SlotSet = std.math.maxInt(SlotSet) - 1,
        /// The slot that `poll` last returned.
        read_slot: ?u8 = null,
        /// Copies for the consumer, valid until the next `poll`.
        report_header: [Interface.max_frame_len]u8 = undefined,
        report_ack: [Interface.max_frame_len]u8 = undefined,

        fault: ?Interface.Fault = null,
        notify: ?Interface.Notify = null,
        notify_pending: bool = false,
        calibration_due: bool = false,
        /// Events that RAIL cannot raise in the phase they came in.
        impossible_events: u32 = 0,

        // Start and end

        /// Installs the handle, whose address stays the same until `deinit`.
        /// After `HardwareFault` it stays installed, and is of no use before a chip reset.
        pub fn init(self: *Self) Error!void {
            // Only foreground code installs a handle.
            if (raw.is_masked() or chip.route != null) return error.Busy;
            self.reset();
            raw.mask();
            chip.route = self;
            self.in_section = true;
            const started = self.start_library() and self.start_protocol();
            if (!started) self.phase = .quarantined;
            self.leave();
            if (!started) return error.HardwareFault;
            if (enhanced and !seed_aes()) {
                raw.mask();
                defer raw.unmask();
                self.phase = .quarantined;
                return error.HardwareFault;
            }
        }

        /// Without the image of a whole handle that `self.* = .{}` would copy.
        fn reset(self: *Self) void {
            const info = @typeInfo(Self).@"struct";
            inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attributes| {
                @field(self, name) = comptime attributes.defaultValue(Field).?;
            }
        }

        /// The radio is still disabled, so no block has been asked for. The
        /// other source of random bits works only with the mask open.
        fn seed_aes() bool {
            var bits: [4]u8 = undefined;
            if (!raw.aes.?.random(&bits)) {
                raw.mask();
                defer raw.unmask();
                if (!ask(.entropy, .{&bits})) return false;
            }
            raw.aes.?.seed(std.mem.readInt(u32, &bits, .little));
            return true;
        }

        /// Everything has to be read first.
        pub fn deinit(self: *Self) Error!void {
            try self.enter();
            defer self.leave();
            if (self.phase == .quarantined) return error.HardwareFault;
            self.disable_live();
            if (self.phase == .quarantined) return error.HardwareFault;
            if (self.queue_used != 0 or self.fault != null) return error.Busy;
            self.mac_state.wipe();
            for (raw.tx_fifo) |*octet| octet.* = 0;
            std.crypto.secureZero(u8, &self.tx.bytes);
            std.crypto.secureZero(u8, &self.tx.plan.sealed);
            _ = ask(.reset_rx_fifo, .{});
            chip.route = null;
        }

        pub fn ieee802154_radio(self: *Self) Interface {
            return .{ .ptr = self, .vtable = &vtable };
        }

        fn start_library(self: *Self) bool {
            if (chip.library == .not_started) chip.library = if (self.launch_library()) .running else .broken;
            return chip.library == .running and !chip.asserted;
        }

        fn launch_library(self: *Self) bool {
            if (ask(.start_library, .{rail.Handlers{ .events = on_events, .assertion = on_assertion }}) != .ok) return false;
            const began = raw.time_us();
            var reads: u32 = 0;
            while (!ask(.is_initialized, .{})) : (reads += 1) {
                if (reads == max_start_reads or raw.time_us() -% began > rules.start_limit_us) return false;
                // The library starts in its interrupts.
                self.run_latched();
            }
            const sample = short_sample() orelse return false;
            return chip.clock.start(&sample);
        }

        /// Bounds the waits on `hal.time`, if that stands still.
        const max_start_reads = 1_000_000;
        const max_wait_reads = 20_000;

        fn start_protocol(self: *Self) bool {
            if (chip.protocol) {
                if (ask(.idle, .{ .force_shutdown_clear_flags, true }) != .ok) return false;
                if (ask(.stop_protocol, .{}) != .ok) return false;
                chip.protocol = false;
            }
            if (ask(.start_protocol, .{}) != .ok) return false;
            chip.protocol = true;
            self.given = .{};
            var wanted = self.desired();
            wanted.paused = true;
            return self.give(wanted);
        }

        fn enable(ptr: *anyopaque) Error!void {
            const self = get(ptr);
            try self.enter();
            defer self.leave();
            switch (self.phase) {
                .quarantined => return error.HardwareFault,
                .disabled => {},
                else => return,
            }
            self.phase = .off;
            self.rx_closed = true;
            // Nothing is received while disabled. A packet whose event was lost
            // is still in RAIL's queue.
            self.staged = .{};
            _ = ask(.reset_rx_fifo, .{});
            self.want.idle_suspended = false;
            try self.require_live();
            self.conclude();
            if (self.stopping) return error.HardwareFault;
        }

        fn disable(ptr: *anyopaque) Error!void {
            const self = get(ptr);
            try self.enter();
            defer self.leave();
            if (self.phase == .quarantined) return;
            self.want.after_fault = null;
            self.disable_live();
            if (self.phase == .quarantined) return error.HardwareFault;
        }

        fn disable_live(self: *Self) void {
            if (self.phase == .disabled) return;
            self.stop();
            if (self.phase == .disabled or self.phase == .quarantined) return;
            self.phase = .disabled;
            var wanted = self.desired();
            wanted.paused = true;
            if (!self.give(wanted)) self.raise(.unexpected_disabled);
            self.finish_fault();
            self.drop_wants();
        }

        fn drop_wants(self: *Self) void {
            self.windows.cancel();
            self.want.withdraw();
            self.held = false;
            self.recheck_at = null;
        }

        // RAIL and the clocks

        fn Answer(comptime call: Call) type {
            const Function = @typeInfo(@FieldType(rail.Calls, @tagName(call))).pointer.child;
            return @typeInfo(Function).@"fn".return_type.?;
        }

        /// The only way to RAIL. After an assertion it refuses everything.
        fn ask(comptime call: Call, arguments: anytype) Answer(call) {
            if (chip.asserted) return switch (Answer(call)) {
                rail.Status => .invalid_state,
                rail.Preamble => .{ .status = .other, .time = 0 },
                rail.RadioState => .{ .receive = false, .transmit = false, .active = false },
                void => {},
                bool => false,
                u8, u32 => 0,
                else => null,
            };
            return @call(.auto, @field(raw, @tagName(call)), arguments);
        }

        fn sample_clock() rules.Clock.Sample {
            const before = raw.time_us();
            const now = ask(.get_time, .{});
            return .{ .before = before, .rail = now, .after = raw.time_us() };
        }

        fn short_sample() ?rules.Clock.Sample {
            for (0..rules.clock_sample_tries) |_| {
                const sample = sample_clock();
                if (sample.is_short()) return sample;
            }
            return null;
        }

        /// The present time, with a look at both clocks.
        fn time(self: *Self) u64 {
            if (chip.asserted or self.phase == .quarantined or !chip.protocol)
                return chip.clock.note(chip.clock.from_hal(raw.time_us()));
            var tries: u32 = 0;
            const reading = while (true) {
                const reading = chip.clock.judge(sample_clock());
                tries += 1;
                if (reading.verdict != .unusable or tries == rules.clock_sample_tries) break reading;
            };
            const now = chip.clock.note(reading.time);
            // The timer may still be pending. Reconcile before foreground
            // selection or callback delivery, using the deadline as the bound.
            if (self.want.response_until) |until| if (now >= until) {
                self.want.end_response(until, true);
            };
            if (reading.verdict == .stalled and self.phase != .disabled and !self.stopping) self.raise(.clock_stalled);
            return now;
        }

        /// The present time by `hal.time` alone, a few microseconds off, for a
        /// section that has looked at both clocks before.
        fn time_since() u64 {
            return @max(chip.clock.last, chip.clock.from_hal(raw.time_us()));
        }

        /// RAIL's clock alone, for times that are compared with RAIL's own.
        fn rail_time() u64 {
            return rules.widen(chip.clock.from_hal(raw.time_us()), ask(.get_time, .{}));
        }

        // Sections

        fn get(ptr: *anyopaque) *Self {
            return @ptrCast(@alignCast(ptr));
        }

        /// Masks the radio, and finishes a fault that a callback has left.
        fn enter(self: *Self) error{ Busy, InvalidState }!void {
            if (raw.is_masked()) return error.Busy;
            try self.begin_section(false);
        }

        /// For a call that cannot tell a refusal. It serves a caller that holds
        /// RAIL's interrupts back too, and leaves a fault to a later section then.
        fn enter_always(self: *Self) error{InvalidState}!void {
            refuse_outranking();
            try self.begin_section(raw.is_masked());
        }

        /// No mask keeps such a caller out of what it interrupted.
        fn refuse_outranking() void {
            if (raw.outranks_radio()) @panic("The radio was called from an interrupt of a higher priority than its own");
        }

        fn begin_section(self: *Self, nested: bool) error{InvalidState}!void {
            raw.mask();
            if (chip.route != self) {
                raw.unmask();
                return error.InvalidState;
            }
            self.in_section = true;
            self.nested = nested;
            if (nested) return;
            self.finish_fault();
            // Even a query or a second admission section can beat the timer.
            if (self.want.response_until != null) {
                _ = self.time();
                self.finish_fault();
            }
        }

        fn enter_live(self: *Self) error{ Busy, InvalidState }!void {
            try self.enter();
            errdefer self.leave();
            try self.require_live();
        }

        fn require_live(self: *Self) error{InvalidState}!void {
            if (self.phase == .disabled or self.phase == .quarantined) return error.InvalidState;
            // An open response window was sampled at section entry.
            if (self.want.response_until == null) _ = self.time();
            self.finish_fault();
            if (self.phase == .disabled or self.phase == .quarantined) return error.InvalidState;
        }

        fn leave(self: *Self) void {
            if (!self.nested) self.finish_fault();
            const notify = self.take_notify();
            self.nested = false;
            self.in_section = false;
            raw.unmask();
            if (notify) |hook| hook.call(hook.context);
        }

        fn take_notify(self: *Self) ?Interface.Notify {
            if (!self.notify_pending) return null;
            self.notify_pending = false;
            return if (self.phase == .quarantined and self.fault == null) null else self.notify;
        }

        fn open_mask(self: *Self) void {
            self.in_section = false;
            raw.unmask();
        }

        /// Lets the events run that are latched behind the mask.
        fn run_latched(self: *Self) void {
            if (chip.asserted) return;
            self.open_mask();
            raw.mask();
            self.in_section = true;
        }

        /// The handle that a callback of RAIL is for.
        fn called() ?*Self {
            const self = chip.route orelse return null;
            if (chip.asserted or self.phase == .quarantined) return null;
            self.in_callback = true;
            self.in_section = true;
            self.entered = self.time();
            return self;
        }

        fn end_callback(self: *Self) void {
            self.conclude();
            self.in_callback = false;
            self.in_section = false;
            if (self.take_notify()) |hook| hook.call(hook.context);
        }

        /// The end of a section that can start or stop something: once, on the
        /// settled state, and at the last time that the section has read.
        fn conclude(self: *Self) void {
            if (self.is_running()) {
                const now = chip.clock.last;
                self.recheck_at = null;
                self.held = false;
                self.windows.advance(now);
                if (self.calibration_due and (self.phase == .off or self.phase == .rx)) {
                    self.calibration_due = false;
                    // RAIL raises the event again if it still wants one.
                    _ = ask(.calibrate, .{});
                }
                self.apply();
                self.proceed();
                self.apply();
            }
            self.publish_terminal();
            self.arm();
        }

        /// The end of a section that has changed settings only, or freed a slot.
        /// Idle points and deadlines belong to the callbacks.
        fn conclude_settings(self: *Self) void {
            const rechecks = self.recheck_at != null;
            self.apply();
            if (!rechecks and self.recheck_at != null) self.arm();
        }

        /// Something may be started.
        fn is_running(self: *const Self) bool {
            return !self.stopping and !chip.asserted and self.phase != .disabled and self.phase != .quarantined;
        }

        // Faults and Stop

        fn record_fault(self: *Self, reason: Interface.FaultReason) void {
            if (self.fault) |*fault| fault.count +|= 1 else self.fault = .{ .reason = reason };
            self.notify_pending = true;
        }

        /// A fault is a Stop, whose last steps the next foreground section does.
        fn raise(self: *Self, reason: Interface.FaultReason) void {
            self.record_fault(reason);
            if (self.unsettled) return;
            self.unsettled = true;
            if (!self.stopping) self.begin_stop();
        }

        fn begin_stop(self: *Self) void {
            self.stopping = true;
            self.alarm = null;
            if (chip.asserted) return;
            ask(.cancel_timer, .{});
            const stopped = self.await_sfd();
            const is_first = self.tx.stop == null;
            if (is_first) self.tx.stop = stopped;
            self.has_cut = true;
            if (ask(.idle, .{ .abort, true }) != .ok and !chip.asserted) {
                self.lost = true;
                self.raise(.radio_timeout);
            }
            self.rx_closed = true;
            // A frame that nobody knew of was on the air until now at the latest.
            if (is_first and !chip.asserted) self.tx.stop.?.at = rail_time();
        }

        fn stop(self: *Self) void {
            // Keep the promise for recovery until the caller can drop the intent.
            self.want.end_response(chip.clock.last, false);
            self.begin_stop();
            self.run_latched();
            self.settle();
            self.stopping = false;
            self.finish_fault();
        }

        fn finish_fault(self: *Self) void {
            if (!self.unsettled) return;
            self.run_latched();
            self.settle();
            self.recover();
        }

        /// Ends what no event can end any more.
        fn settle(self: *Self) void {
            // A packet whose event was lost brings the counter of its ACK along.
            if (self.staged.part == .arriving) self.on_packets();
            var missing = self.staged.part == .arriving;
            self.lose_stage();
            switch (self.op) {
                .none => {},
                .energy_scan => self.finish_scan(null),
                .cca => {
                    missing = true;
                    self.finish_cca(null);
                },
                .transmit => if (self.tx.waiting or self.phase == .ack_wait) {
                    self.finish_transmit(.aborted);
                } else {
                    missing = true;
                    self.end_attempt(.aborted, .failed);
                },
            }
            if (missing and !chip.asserted) self.raise(.radio_timeout);
            self.publish_terminal();
        }

        fn recover(self: *Self) void {
            self.unsettled = false;
            self.stopping = false;
            self.watchdog = null;
            self.want.save();
            self.want.end_response(chip.clock.last, false);
            self.drop_wants();
            self.rx_closed = true;
            self.phase = if (!chip.asserted and !self.lost and self.reset_mac()) .disabled else .quarantined;
            if (self.phase == .quarantined) self.want = .{ .counts_from = self.want.counts_from };
        }

        fn reset_mac(self: *Self) bool {
            const first = short_sample();
            const began = raw.time_us();
            if (!self.start_protocol()) return false;
            var reads: u32 = 0;
            while (raw.time_us() -% began < rules.clock_run_us + rules.clock_sample_us and reads < max_wait_reads) reads += 1;
            // A clock that does not run keeps the old offset, and is found again.
            if (first) |*before| if (short_sample()) |*after| {
                _ = chip.clock.restart(before, after);
            };
            return !chip.asserted;
        }

        /// Waits until it is clear whether the SFD of our frame goes out, and
        /// tells when that is.
        fn await_sfd(self: *Self) Stop {
            if (self.tx.stop != null) return .{ .at = 0, .waited = false };
            // The frame can have started before its events are read.
            if ((self.phase == .csma or self.phase == .armed) and self.tx.preamble == null) self.read_preamble();
            const where: rules.Cut = switch (self.phase) {
                .csma => if (self.tx.preamble != null) .tx else .other,
                .armed => if (self.tx.preamble != null) .tx else .armed,
                .tx => .tx,
                else => .other,
            };
            const now = rail_time();
            const until = rules.cut_until(where, self.tx.preamble, self.tx.expected, now) orelse
                return .{ .at = now, .waited = false };
            // Both clocks can stand still.
            const longest = rules.preamble_after_clear_us + rules.shr_us + rules.callback_delay_us;
            const wait = @min(until -| now, longest);
            const began = raw.time_us();
            var reads: u32 = 0;
            const waited = while (reads < max_wait_reads) : (reads += 1) {
                if (raw.time_us() -% began >= wait) break true;
            } else false;
            return .{ .at = rail_time(), .waited = waited };
        }

        /// Stops our own frame on the air.
        fn cut(self: *Self) void {
            self.tx.stop = self.await_sfd();
            _ = ask(.stop_tx, .{});
        }

        // The queue

        fn push(self: *Self, entry: Entry) void {
            if (self.queue_used == queue_len) {
                self.lost = true;
                self.raise(.event_reservation);
                return;
            }
            self.queue[(@as(usize, self.queue_head) + self.queue_used) % queue_len] = entry;
            self.queue_used += 1;
            self.notify_pending = true;
        }

        fn publish_error(self: *Self, reason: Interface.RxError) void {
            if (reason != .overrun and self.unread_errors < rx_error_entries) {
                self.unread_errors += 1;
                return self.push(.{ .rx_error = reason });
            }
            if (self.unread_overrun) return;
            self.unread_overrun = true;
            self.push(.{ .rx_error = .overrun });
        }

        /// After reception has started, so that a consumer finds it running.
        fn publish_terminal(self: *Self) void {
            const terminal = self.terminal orelse return;
            self.terminal = null;
            self.unread_terminal = true;
            self.push(switch (terminal) {
                .tx => |status| .{ .tx_done = status },
                .scan => |highest| .{ .scan_done = highest },
                .cca => |clear| .{ .cca_done = clear },
            });
        }

        fn poll(ptr: *anyopaque, mode: Interface.PollMode) ?Interface.Event {
            const self = get(ptr);
            // What the entry points to stays as it is until the next `poll`, or
            // until `unread_terminal` lets the next operation begin.
            return switch (self.take(mode) orelse return null) {
                .fault => |fault| .{ .fault = fault },
                .entry => |entry| self.describe(entry),
            };
        }

        const Taken = union(enum) { fault: Interface.Fault, entry: Entry };

        /// The masked part of `poll`.
        fn take(self: *Self, mode: Interface.PollMode) ?Taken {
            self.enter() catch return null;
            defer self.leave();
            if (self.phase != .disabled and self.phase != .quarantined) {
                const now = self.time();
                if (self.alarm) |alarm| if (now > alarm.expires +| rules.timer_overdue_us) self.raise(.radio_timeout);
                self.finish_fault();
            }
            const live = self.phase != .disabled and self.phase != .quarantined;
            if (mode == .preserve_fault and (!live or self.fault != null)) return null;
            if (self.read_slot) |slot| {
                self.free_slots |= slot_bit(slot);
                self.read_slot = null;
                self.conclude_settings();
                self.finish_fault();
                if (mode == .preserve_fault and self.fault != null) return null;
            }
            if (self.fault) |fault| {
                self.fault = null;
                return .{ .fault = fault };
            }
            if (self.queue_used == 0) return null;
            const entry = self.queue[self.queue_head];
            self.queue_head = @intCast((@as(usize, self.queue_head) + 1) % queue_len);
            self.queue_used -= 1;
            switch (entry) {
                .rx => |slot| self.read_slot = slot,
                .rx_error => |reason| if (reason == .overrun) {
                    self.unread_overrun = false;
                } else {
                    self.unread_errors -= 1;
                },
                else => {},
            }
            return .{ .entry = entry };
        }

        fn describe(self: *Self, entry: Entry) Interface.Event {
            switch (entry) {
                .rx => |slot| return .{ .rx = self.slots[slot].frame },
                .rx_error => |reason| return .{ .rx_error = reason },
                .tx_started => |started| return .{ .tx_started = .{ .timestamp_us = started.at, .attempt = started.attempt } },
                else => {},
            }
            defer @atomicStore(bool, &self.unread_terminal, false, .release);
            return switch (entry) {
                .tx_done => |status| .{ .tx_done = self.report(status) },
                .scan_done => |highest| if (highest) |dbm| .{ .energy_scan_done = dbm } else .{ .energy_scan_failed = error.Aborted },
                .cca_done => |clear| .{ .cca_done = clear orelse error.Aborted },
                else => unreachable,
            };
        }

        fn report(self: *Self, status: Interface.TxStatus) Interface.TxDone {
            const tx = &self.tx;
            var done: Interface.TxDone = .{ .status = status, .timestamp_us = tx.started_us };
            if (status == .acked) {
                const len = tx.ack.bytes.len;
                @memcpy(self.report_ack[0..len], tx.ack.bytes);
                tx.ack.bytes = self.report_ack[0..len];
                done.ack = tx.ack;
            }
            if (tx.spent) |counter| {
                const header = self.report_header[0..tx.plan.payload];
                @memcpy(header, tx.bytes[0..header.len]);
                if (tx.plan.csl_offset) |offset| header[offset..][0..4].* = tx.spent_csl;
                std.mem.writeInt(u32, header[tx.plan.aux + 1 ..][0..4], counter, .little);
                done.sent_header = header;
            }
            return done;
        }

        fn slot_bit(slot: u8) SlotSet {
            return @as(SlotSet, 1) << @intCast(slot);
        }

        // Deadlines

        /// The only owner of RAIL's timer.
        fn arm(self: *Self) void {
            if (!self.is_running()) return;
            const deadline = self.next_deadline() orelse {
                if (self.alarm != null) ask(.cancel_timer, .{});
                self.alarm = null;
                return;
            };
            if (self.alarm) |alarm| if (alarm.deadline == deadline) return;
            const arming = rules.arming(deadline, time_since());
            if (ask(.set_timer, .{ arming.time, arming.mode, on_timer }) != .ok) {
                if (!chip.asserted) self.raise(.radio_timeout);
                return;
            }
            self.alarm = .{ .deadline = deadline, .expires = arming.expires };
        }

        fn next_deadline(self: *const Self) ?u64 {
            var next: u64 = std.math.maxInt(u64);
            if (self.windows.deadline()) |at| next = @min(next, at);
            if (self.want.response_until) |at| next = @min(next, at);
            if (self.recheck_at) |at| next = @min(next, at);
            if (self.watchdog) |*dog| next = @min(next, dog.at);
            if (self.staged.part != .none) next = @min(next, self.staged.watchdog.at);
            if (self.phase == .ed) next = @min(next, self.scan.next);
            // A deferred retune cannot postpone a timed commitment.
            if (self.op == .transmit and self.tx.waiting and (!self.held or self.tx.at != null))
                next = @min(next, self.tx.due);
            return if (next == std.math.maxInt(u64)) null else next;
        }

        fn on_timer() void {
            const self = called() orelse return;
            self.alarm = null;
            if (self.is_running()) self.meet_deadlines();
            self.end_callback();
        }

        fn meet_deadlines(self: *Self) void {
            const now = self.entered;
            if (self.watchdog) |*dog| if (dog.check(now) != .quiet) return self.raise(.radio_timeout);
            if (self.staged.part != .none) switch (self.staged.watchdog.check(now)) {
                .quiet => {},
                .unread => return self.raise(.radio_timeout),
                .expired => {
                    // Our own frame begins after the ACK.
                    const sends = self.phase != .tx and ask(.radio_state, .{}).transmit;
                    if (self.staged.part == .arriving or sends)
                        return self.raise(.radio_timeout);
                    self.retire_ack();
                },
            };
            if (self.phase == .ed) self.sample_energy(now);
        }

        // What the radio does next

        /// Acts at an idle point: the next launch, else reception, else nothing.
        fn proceed(self: *Self) void {
            if (!self.is_running() or (self.phase != .off and self.phase != .rx)) return;
            if (self.op == .transmit and self.tx.waiting) {
                if (chip.clock.last >= self.tx.due) {
                    // The timer's callback commits.
                    if (!self.in_callback) return;
                    self.launch();
                    if (self.held or self.stopping or self.phase != .rx) return;
                }
            }
            self.listen();
        }

        fn listen(self: *Self) void {
            const channel = self.wanted_channel() orelse {
                if (self.phase == .off) return;
                if (self.close_rx()) return self.hold();
                self.phase = .off;
                return;
            };
            if (!self.rx_closed and self.phase == .rx and self.active_channel == channel) return;
            if (self.close_rx()) return self.hold();
            if (self.start_receiver(channel)) self.phase = .rx;
        }

        fn wanted_channel(self: *const Self) ?u8 {
            if (self.want.response_until != null) return self.want.response_channel;
            if (self.want.intent()) |channel| return channel;
            return self.windows.wanted();
        }

        fn idle_rx(self: *const Self) bool {
            return self.want.idle and !self.want.idle_suspended;
        }

        fn start_receiver(self: *Self, channel: u8) bool {
            if (self.stopping) return false;
            if (ask(.start_rx, .{channel}) != .ok) {
                self.fail_start();
                return false;
            }
            self.enter_channel(channel);
            self.rx_closed = false;
            return true;
        }

        /// RAIL is on this channel now, and has cut what began on another one.
        fn enter_channel(self: *Self, channel: u8) void {
            if (self.active_channel != channel) self.has_cut = true;
            self.active_channel = channel;
        }

        fn fail_start(self: *Self) void {
            if (!chip.asserted) self.raise(.unexpected_disabled);
        }

        /// The end of the frame in progress is the next idle point. One that
        /// nobody has seen may not come, and is looked for again.
        fn hold(self: *Self) void {
            self.held = true;
            if (self.staged.part == .none) self.recheck_at = chip.clock.last + rules.watchdog_grace_us;
        }

        /// No frame begins after this. True if one is still in progress.
        fn close_rx(self: *Self) bool {
            if (!self.rx_closed and ask(.idle, .{ .idle, false }) != .ok and !chip.asserted) {
                self.lost = true;
                self.raise(.radio_timeout);
            }
            self.rx_closed = true;
            return self.frame_in_progress();
        }

        /// From the sync word to the end of the ACK.
        fn frame_in_progress(self: *const Self) bool {
            if (self.staged.part != .none) return !self.staged.taken;
            return self.phase != .off and self.radio_has_frame();
        }

        /// A frame that arrives, or the ACK to one.
        fn radio_has_frame(self: *const Self) bool {
            const radio = ask(.radio_state, .{});
            // What is sent beside our own frame is an ACK.
            const sending = self.op == .transmit and !self.tx.waiting;
            return radio.active and (radio.receive or !sending);
        }

        /// Takes the radio from a frame that nobody has acknowledged. False if
        /// its ACK is decided, or may be: its end is then near.
        fn take_radio(self: *Self) bool {
            if (self.cancel()) {
                // The ACK is over, and its completion is on its way.
                if (self.staged.part == .acking and self.cancels[0].agreed >= self.staged.ack_end) return false;
            } else if (!self.is_before_ack()) return false;
            if (ask(.idle, .{ .abort, true }) != .ok) {
                if (!chip.asserted) {
                    self.lost = true;
                    self.raise(.radio_timeout);
                }
                return false;
            }
            self.has_cut = true;
            switch (self.staged.part) {
                .none => {},
                .arriving => {
                    self.staged.taken = true;
                    self.staged.reply.cancelled = true;
                },
                // The ACK can have been on the air, so its counter is spent.
                .acking => {
                    self.staged.sent = false;
                    self.retire_ack();
                },
            }
            return true;
        }

        /// Whether RAIL has refused a cancel because its filter has not judged the
        /// frame yet. An abort is then over before an ACK could begin. Pauses
        /// ACKs until `apply`, so that none begins if an interrupt delays that.
        fn is_before_ack(self: *Self) bool {
            const told = switch (self.staged.part) {
                .none => self.entered,
                .arriving => self.staged.told,
                .acking => return false,
            };
            if (rail_time() > told + rules.young_frame_us) return false;
            var wanted = self.given;
            wanted.paused = true;
            self.give_or_fail(wanted);
            // Looked at last: a frame that still arrives here ends in the pause,
            // however late the callback was that told of it.
            const radio = ask(.radio_state, .{});
            return radio.receive and radio.active;
        }

        // Transmit

        fn transmit(ptr: *anyopaque, request: *const Interface.TxRequest) Error!void {
            try get(ptr).submit(request, false, true);
        }

        pub fn transmit_with_poll_response(ptr: *anyopaque, request: *const Interface.TxRequest, allow_poll_response: bool) Error!void {
            if (!is_channel(request.channel)) return error.InvalidArgument;
            try get(ptr).submit(request, true, allow_poll_response);
        }

        fn submit(self: *Self, request: *const Interface.TxRequest, keep: bool, allow: bool) Error!void {
            {
                try self.enter_live();
                defer self.leave();
                try self.admits(request.tx_at_us == null);
            }
            // Nobody else looks at `tx` while there is no transmit.
            try self.prepare(request);
            try self.enter();
            defer self.leave();
            if (!self.is_running()) return error.InvalidState;
            try self.admits(request.tx_at_us == null);
            try self.admit(request, keep, allow);
        }

        /// Whether a new operation can begin. One that needs the radio at once
        /// waits for the end of the frame in progress and its ACK: the ACK
        /// could begin at any moment before the start.
        fn admits(self: *Self, at_once: bool) error{Busy}!void {
            if (self.op != .none or self.unread_terminal) return error.Busy;
            if (at_once and self.frame_in_progress()) return error.Busy;
        }

        /// The part of an admission that takes long and needs no mask.
        fn prepare(self: *Self, request: *const Interface.TxRequest) Error!void {
            if (request.bytes.len > Interface.max_frame_len) return error.InvalidFrame;
            if (!is_channel(request.channel)) return error.InvalidArgument;
            const timed = request.tx_at_us != null;
            if (!enhanced and (timed or request.security != .none)) return error.Unsupported;
            if (request.max_frame_retries > @as(u8, if (timed) 0 else max_retries)) return error.InvalidArgument;
            if (request.tx_power) |dbm| if (!is_power(dbm)) return error.InvalidArgument;
            const csma: ?rail.Csma = if (!request.csma_ca)
                null
            else if (timed)
                rules.csma(0)
            else
                rules.csma(request.max_csma_backoffs) orelse return error.InvalidArgument;

            const tx = &self.tx;
            tx.len = @intCast(request.bytes.len);
            @memmove(tx.bytes[0..tx.len], request.bytes);
            tx.plan = try mac.keys.TxPlan.prepare(tx.frame(), request.security);
            if (!enhanced) tx.plan.csl_offset = null;
            tx.wants_ack = tx.plan.sequence != null;
            if (tx.wants_ack) mac.frame.parse_into(tx.frame(), &tx.header) catch return error.InvalidFrame;
            tx.channel = request.channel;
            tx.csma = csma;
            tx.at = request.tx_at_us;
            tx.receive_after = request.receive_after;
            tx.retries_left = request.max_frame_retries;
            tx.attempt = 0;
            tx.waiting = false;
            self.clear_attempt();
            tx.spent = null;
            tx.started_us = 0;
            tx.reached_air = false;

            const first = Frames.first_rewritten(&tx.plan);
            if (first != null) {
                const header_len = if (tx.plan.security != .none) tx.plan.payload else tx.len;
                rules.copy(&tx.plan.sealed, tx.bytes[0..header_len]);
            }
            rules.stage(raw.tx_fifo, tx.frame(), first);
            tx.staged = true;
        }

        fn admit(self: *Self, request: *const Interface.TxRequest, keep: bool, allow: bool) Error!void {
            const tx = &self.tx;
            const now = chip.clock.last;
            if (tx.at) |at| if (!rules.is_plannable(now, at)) return error.InvalidArgument;
            try tx.plan.admit(&self.mac_state, tx.frame());
            tx.power = request.tx_power orelse self.settings.power;
            tx.extended = self.settings.delivery.filter.extended;
            if (tx.at) |at| {
                self.windows.transmit_admitted(self.phase == .rx and !self.rx_closed and
                    self.windows.wanted() == self.active_channel);
                tx.waiting = true;
                tx.due = rules.commit_time(at, tx.csma != null);
            } else {
                try self.free_channel(if (tx.csma != null) tx.channel else null);
                if (tx.csma == null) {
                    tx.waiting = true;
                    tx.due = now;
                }
            }
            tx.keep_receive = keep;
            tx.may_open_window = allow;
            self.op = .transmit;
            if (!tx.waiting) {
                self.apply();
                if (!self.start_csma()) {
                    self.op = .none;
                    self.fail_start();
                    return error.InvalidState;
                }
            }
            self.conclude();
            try self.require_started();
        }

        /// For an operation that needs the radio at once. What stays on its
        /// channel lets a frame that has just begun finish.
        fn free_channel(self: *Self, channel: ?u8) Error!void {
            if (self.phase == .off) return;
            if (self.active_channel == channel and !self.rx_closed) return;
            if (!self.close_rx()) return;
            self.conclude();
            return error.Busy;
        }

        /// Whether a fault came before the call has returned. What it ended
        /// has no terminal then.
        fn require_started(self: *Self) Error!void {
            if (!self.unsettled) return;
            if (self.op == .none and self.terminal == null) return error.InvalidState;
        }

        /// What the attempt before has left.
        fn clear_attempt(self: *Self) void {
            const tx = &self.tx;
            tx.taken = null;
            tx.preamble = null;
            tx.stop = null;
            tx.verdict = null;
        }

        fn begin_attempt(self: *Self, previous: rail.Preamble) void {
            const tx = &self.tx;
            tx.waiting = false;
            tx.attempt += 1;
            tx.before = if (previous.status == .ok) .{ .retained = previous.time } else .{ .since = chip.clock.last };
            self.watchdog = .{ .at = chip.clock.last + rules.attempt_limit_us };
        }

        /// Writes what the FIFO does not have yet, with zeros from `tx.first`.
        fn fill_fifo(self: *Self) bool {
            const tx = &self.tx;
            const written = Frames.first_rewritten(&tx.plan);
            const sealed = tx.plan.sealed_ok and written != null;
            const bytes = if (sealed or tx.first == null and tx.plan.csl_offset != null) &tx.plan.sealed else &tx.bytes;
            if (!tx.staged)
                rules.stage(raw.tx_fifo, bytes[0..tx.len], tx.first)
            else if (tx.first == null) if (written) |first|
                rules.rewrite(raw.tx_fifo, bytes[0..tx.len], first);
            tx.staged = false;
            barrier();
            return ask(.set_tx_fifo, .{1 + tx.len}) == .ok;
        }

        /// RAIL runs the backoff. Its clear event writes what `tx.first` holds back.
        fn start_csma(self: *Self) bool {
            const tx = &self.tx;
            self.begin_attempt(ask(.tx_preamble_start, .{}));
            tx.first = if (Frames.is_settled(&tx.plan)) null else Frames.first_rewritten(&tx.plan);
            self.give_threshold();
            self.phase = .csma;
            self.give_power();
            if (self.stopping or !self.fill_fifo() or
                ask(.start_csma_tx, .{ tx.channel, rail.TxOptions{ .wait_for_ack = tx.wants_ack }, tx.csma.? }) != .ok)
            {
                self.phase = .rx;
                self.watchdog = null;
                return false;
            }
            self.want.end_response(chip.clock.last, true);
            self.enter_channel(tx.channel);
            self.rx_closed = false;
            return true;
        }

        /// A commitment that is due. It has the radio to itself, so no ACK can
        /// take a later counter and leave earlier.
        fn launch(self: *Self) void {
            const tx = &self.tx;
            if (self.close_rx() and (tx.at == null or !self.take_radio())) {
                if (!self.stopping) self.hold();
                return;
            }
            if (self.stopping) return;
            // Charge the capture read before checking the remaining lead.
            const previous = ask(.tx_preamble_start, .{});
            const now = time_since();
            if (tx.at) |at| if (!rules.is_in_time(now, at, tx.csma != null)) return self.finish_transmit(.missed);

            self.begin_attempt(previous);
            tx.expected = if (tx.at) |at| rules.start_tick(at) else now + rules.timed_commit_lead_us;
            if (!Frames.is_settled(&tx.plan) and Frames.first_rewritten(&tx.plan) != null and
                !self.seal(tx.at orelse tx.expected + rules.shr_us)) return self.abandon(.failed);
            tx.first = null;
            const ready = self.fill_fifo();
            if (tx.at != null and tx.csma != null) {
                self.give_threshold();
                self.phase = .tx_cca;
                self.give_power();
                if (self.stopping or !ready or ask(.start_csma_tx, .{ tx.channel, rail.TxOptions{ .cca_only = true }, tx.csma.? }) != .ok)
                    return self.abandon(.missed);
                self.want.end_response(chip.clock.last, true);
                self.enter_channel(tx.channel);
                return;
            }
            if (!ready) return self.abandon(if (tx.at != null) .missed else .failed);
            self.schedule();
        }

        fn schedule(self: *Self) void {
            const tx = &self.tx;
            self.phase = .armed;
            self.give_power();
            if (self.stopping) return;
            if (!rules.can_schedule(time_since(), tx.expected) or ask(.start_scheduled_tx, .{
                tx.channel,
                rail.TxOptions{ .wait_for_ack = tx.wants_ack },
                @as(u32, @truncate(tx.expected)),
                .abort,
            }) != .ok) return self.abandon(if (tx.at != null) .missed else .failed);
            self.want.end_response(chip.clock.last, true);
            self.enter_channel(tx.channel);
            self.rx_closed = false;
        }

        /// The attempt never got to the radio.
        fn abandon(self: *Self, status: Interface.TxStatus) void {
            if (chip.asserted) return;
            self.settle_counter(false);
            self.finish_transmit(status);
        }

        const Cipher = struct {
            key: *const [16]u8,

            pub fn encrypt(self: Cipher, output: *[16]u8, input: *const [16]u8) error{Timeout}!void {
                return raw.aes.?.block(self.key, output, input);
            }
        };

        /// Builds the octets that go on the air, for an SFD that ends at `sfd_end`.
        fn seal(self: *Self, sfd_end: u64) bool {
            // Without it no frame has an octet to fill in.
            if (!enhanced) return true;
            const tx = &self.tx;
            const plan = &tx.plan;
            const bytes = tx.frame();
            const sealed = plan.sealed[0..tx.len];
            const secured = plan.security != .none;
            // `prepare` has copied it.
            const header = sealed[0..if (secured) plan.payload else bytes.len];
            if (plan.csl_offset) |offset| if (self.mac_state.csl) |*csl| {
                const phase = mac.ack.csl_phase(csl.period, rules.csl_reference(sfd_end), self.mac_state.sample_us).?;
                std.mem.writeInt(u16, header[offset..][0..2], phase, .little);
                std.mem.writeInt(u16, header[offset + 2 ..][0..2], csl.period, .little);
            };
            if (!secured) return true;

            const key = plan.live_key(&self.mac_state.keys) orelse return false;
            const counter = plan.resend_counter orelse fresh: {
                tx.taken = key.take() orelse return false;
                break :fresh tx.taken.?.counter;
            };
            std.mem.writeInt(u32, header[plan.aux + 1 ..][0..4], counter, .little);
            mac.ccm.seal(Cipher{ .key = &key.bytes }, .{
                .extended = tx.extended,
                .counter = counter,
                .level = plan.level,
            }, header, bytes[plan.payload..plan.mic], sealed[plan.payload..plan.mic], sealed[plan.mic..]) catch {
                plan.sealed_ok = false;
                return false;
            };
            plan.sealed_ok = true;
            return true;
        }

        /// A counter that was on the air is reported, and its seal is remembered.
        /// Any other goes back.
        fn settle_counter(self: *Self, on_air: bool) void {
            const tx = &self.tx;
            const plan = &tx.plan;
            const taken = tx.taken orelse return;
            tx.taken = null;
            if (!Frames.counter_is_spent(&self.mac_state.keys, plan.index, taken, on_air)) {
                plan.sealed_ok = false;
                return;
            }
            // Only the counter and CSL IE vary between attempts. Keep both
            // outside the buffer the next seal will overwrite.
            tx.spent = taken.counter;
            if (plan.csl_offset) |offset| tx.spent_csl = plan.sealed[offset..][0..4].*;
            if (!plan.sealed_ok) return;
            const key = plan.live_key(&self.mac_state.keys) orelse return;
            self.mac_state.record_tx_seal(key, taken.counter, plan.sealed[0..plan.payload], plan.aux + 1, &plan.payload_digest);
        }

        /// The clear event of our own CSMA: the frame begins 121 us after it.
        fn begin_frame(self: *Self) void {
            const tx = &self.tx;
            self.phase = .tx;
            tx.expected = self.entered + rules.preamble_after_clear_us;
            const first = tx.first orelse return;
            if (self.stopping) {
                tx.verdict = .aborted;
                return;
            }
            if (self.seal(rules.sfd_end_after_clear(self.entered))) {
                rules.rewrite(raw.tx_fifo, tx.plan.sealed[0..tx.len], first);
                barrier();
                if (rules.rewrite_in_time(rail.tx_fifo_len - 1 - tx.len, ask(.tx_fifo_space, .{}), first)) return;
            }
            tx.verdict = .failed;
            self.cut();
        }

        /// The clear event of a timed transmit's CCA, which ran from idle and
        /// had the receiver on.
        fn schedule_after_cca(self: *Self) void {
            if (self.stopping) return self.abandon(.aborted);
            self.rx_closed = false;
            if (self.close_rx() and !self.take_radio()) {
                if (!self.stopping) self.abandon(.missed);
                return;
            }
            self.schedule();
        }

        fn on_channel_clear(self: *Self) void {
            switch (self.phase) {
                .csma => self.begin_frame(),
                .cca => self.finish_cca(true),
                else => self.impossible_events +|= 1,
            }
        }

        fn on_channel_busy(self: *Self) void {
            switch (self.phase) {
                .csma, .tx_cca => {
                    self.settle_counter(false);
                    self.finish_transmit(.channel_access_failure);
                },
                .cca => self.finish_cca(false),
                else => self.impossible_events +|= 1,
            }
        }

        fn on_started(self: *Self) void {
            const tx = &self.tx;
            if ((self.phase != .armed and self.phase != .tx) or self.is_of_earlier()) {
                self.impossible_events +|= 1;
                return;
            }
            const timed = self.phase == .armed and tx.at != null;
            self.phase = .tx;
            if (!timed or self.stopping) return;
            if (tx.preamble) |preamble| if (rules.is_punctual(preamble, tx.at.?)) return;
            tx.verdict = .failed;
            self.cut();
        }

        /// RAIL tells the start of the last frame that had one, which can be
        /// one of an earlier attempt.
        fn read_preamble(self: *Self) void {
            _ = self.is_of_earlier();
        }

        /// Whether an event of the present set that comes with a start or after
        /// it is late, and about an attempt before this one.
        fn is_of_earlier(self: *Self) bool {
            const start = ask(.tx_preamble_start, .{});
            if (start.status != .ok) return false;
            // Widening alone can put a retained tick inside this attempt.
            if (self.tx.before == .retained and start.time == self.tx.before.retained) return true;
            const now = rail_time();
            const at = rules.widen(now, start.time);
            if (self.tx.before == .since and (at < self.tx.before.since or at > now)) return true;
            self.tx.preamble = at;
            return false;
        }

        fn on_sent(self: *Self) void {
            const tx = &self.tx;
            // It has started too, if nothing has told of that.
            if (self.phase == .armed) {
                self.on_started();
                if (self.phase != .tx) return;
            }
            if (self.phase != .tx or (tx.preamble == null and self.is_of_earlier())) {
                self.impossible_events +|= 1;
                return;
            }
            if (tx.verdict != null or !tx.wants_ack) {
                if (tx.wants_ack) self.end_ack_wait();
                return self.end_attempt(.sent, .sent);
            }
            self.report_start(.sent);
            self.settle_counter(true);
            self.phase = .ack_wait;
        }

        /// The end of an ACK wait, which RAIL begins only after the whole frame.
        fn infer_sent(self: *Self) void {
            if (!self.tx.wants_ack) return;
            // What an attempt before this one left says nothing of this one.
            if (self.phase == .armed) self.read_preamble();
            if (self.phase == .tx or (self.phase == .armed and self.tx.preamble != null)) self.on_sent();
        }

        /// The completions of an attempt that failed: `blocked` never started.
        fn on_cut_off(self: *Self, how: enum { aborted, underflow, blocked }) void {
            const end: End = if (how == .underflow) .underflow else .aborted;
            switch (self.phase) {
                .tx_cca => {
                    self.settle_counter(false);
                    self.finish_transmit(.failed);
                },
                // The frame can have begun without a word.
                .csma, .tx => self.end_attempt(end, .failed),
                .armed => if (how == .blocked) self.on_missed() else self.end_attempt(end, .failed),
                .cca => self.finish_cca(null),
                .ack_wait => self.impossible_events +|= 1,
                // The answer of the CCA in the same set has settled it.
                else => if (how != .blocked) {
                    self.impossible_events +|= 1;
                },
            }
        }

        fn on_missed(self: *Self) void {
            switch (self.phase) {
                .armed => {
                    self.settle_counter(false);
                    self.finish_transmit(if (self.tx.at != null) .missed else .failed);
                },
                .tx => {},
                else => self.impossible_events +|= 1,
            }
        }

        fn on_ack_timeout(self: *Self) void {
            self.infer_sent();
            // An ACK that RAIL has not marked can be in, and its event to come.
            if (self.phase == .ack_wait) self.on_packets();
            switch (self.phase) {
                .ack_wait => self.miss_ack(),
                .tx, .cca => self.impossible_events +|= 1,
                else => {},
            }
        }

        const End = enum { sent, underflow, aborted };

        /// Reports the start of an attempt whose SFD went out. After an assertion
        /// RAIL can neither be asked nor stopped, and every frame that it may have counts.
        fn report_start(self: *Self, how: End) void {
            const tx = &self.tx;
            if (tx.preamble == null) self.read_preamble();
            const end: rules.AttemptEnd = switch (how) {
                .sent => .sent,
                .underflow => .underflow,
                .aborted => .{ .stopped = if (tx.stop) |stopped|
                    .{ .at = stopped.at, .waited = stopped.waited }
                else
                    .{ .at = 0 } },
            };
            const is_earned = if (chip.asserted) self.phase != .tx_cca else rules.start_is_earned(tx.preamble, end);
            if (!is_earned) return;
            tx.started_us = if (self.unsettled) null else if (tx.preamble) |at| at + rules.shr_us else null;
            tx.reached_air = true;
            self.push(.{ .tx_started = .{ .at = tx.started_us, .attempt = tx.attempt } });
        }

        /// An attempt that may have been on the air ends the transmit.
        fn end_attempt(self: *Self, how: End, status: Interface.TxStatus) void {
            self.report_start(how);
            self.settle_counter(true);
            self.finish_transmit(status);
        }

        fn miss_ack(self: *Self) void {
            const tx = &self.tx;
            if (tx.retries_left == 0) return self.finish_transmit(.no_ack);
            if (self.stopping) return self.finish_transmit(.aborted);
            tx.retries_left -= 1;
            self.clear_attempt();
            self.phase = .rx;
            self.watchdog = null;
            if (tx.csma == null) {
                tx.waiting = true;
                tx.due = self.entered;
            } else if (!self.start_csma()) {
                self.finish_transmit(.failed);
                self.fail_start();
            }
        }

        /// The one terminal of a transmit.
        fn finish_transmit(self: *Self, reached: Interface.TxStatus) void {
            const tx = &self.tx;
            var status = tx.verdict orelse reached;
            const by_stop = self.stopping and tx.verdict == null and (status == .failed or status == .missed);
            if (self.unsettled and self.phase == .ack_wait and tx.verdict == null and status != .acked) {
                status = .no_ack;
            } else if (chip.asserted) {
                if (tx.verdict == null) status = .failed;
            } else if (by_stop or status == .aborted) {
                status = if (self.unsettled and tx.reached_air) .failed else .aborted;
            }

            if (self.unsettled) tx.started_us = null;
            tx.waiting = false;
            self.op = .none;
            self.phase = .rx;
            self.watchdog = null;
            if (tx.attempt != 0) self.want.counts_from = @max(self.want.counts_from, chip.clock.last);
            if (tx.at != null) self.windows.transmit_ended(chip.clock.last);
            if (!self.stopping) {
                const want = &self.want;
                if (tx.receive_after) {
                    want.end_response(chip.clock.last, true);
                    const keep = want.promise == .owed or (tx.keep_receive and !tx.reached_air);
                    if (!keep or want.intent() == null) {
                        want.promise = .none;
                        want.explicit_from = chip.clock.last;
                        want.channel = tx.channel;
                    }
                    want.idle = true;
                }
                want.idle_suspended = false;
            }
            self.terminal = .{ .tx = status };
        }

        // Clear channel assessment and energy scan

        fn cca(ptr: *anyopaque) Error!void {
            const self = get(ptr);
            try self.enter_live();
            defer self.leave();
            try self.admits(true);
            const channel = if (self.phase == .rx) self.active_channel else self.want.channel;
            self.cca_state = self.state_now();
            self.give_threshold();
            if (self.stopping) return error.InvalidState;
            if (ask(.start_csma_tx, .{ channel, rail.TxOptions{ .cca_only = true }, rules.csma(0).? }) != .ok) {
                self.fail_start();
                return error.InvalidState;
            }
            self.enter_channel(channel);
            self.want.end_response(chip.clock.last, true);
            self.op = .cca;
            self.phase = .cca;
            self.watchdog = .{ .at = chip.clock.last + rules.cca_limit_us };
            self.conclude();
        }

        /// Null is an assessment without an answer.
        fn finish_cca(self: *Self, clear: ?bool) void {
            self.op = .none;
            self.phase = .rx;
            self.watchdog = null;
            self.terminal = .{ .cca = clear };
        }

        fn energy_scan(ptr: *anyopaque, channel: u8, duration_us: u32) Error!void {
            const self = get(ptr);
            if (!is_channel(channel) or duration_us == 0) return error.InvalidArgument;
            try self.enter_live();
            defer self.leave();
            try self.admits(true);
            try self.free_channel(null);
            // Without the abort, a scan that starts 160 to 215 us after the end of
            // our ACK can make RAIL send a frame that nobody asked for (measured).
            if (!self.stopping and ask(.idle, .{ .abort, true }) != .ok and !chip.asserted) {
                self.lost = true;
                self.raise(.radio_timeout);
            }
            if (self.stopping) return error.InvalidState;
            self.phase = .ed;
            // The scan turns detection off, which ends a frame like a stop.
            self.has_cut = true;
            self.apply();
            if (!self.start_receiver(channel)) {
                self.phase = .rx;
                return error.InvalidState;
            }
            self.want.end_response(chip.clock.last, true);
            self.op = .energy_scan;
            const now = chip.clock.last;
            self.scan = .{ .duration = duration_us, .next = now + rules.scan_sample_us, .settled_by = now + rules.scan_settling_us };
            self.watchdog = .{ .at = now + duration_us + rules.scan_settling_us + rules.scan_grace_us };
            self.conclude();
        }

        fn sample_energy(self: *Self, now: u64) void {
            const scan = &self.scan;
            if (now < scan.next) return;
            // A callback that comes late measures what was after the scan.
            const is_over = if (scan.end) |end| now >= end + rules.scan_sample_us else false;
            if (!is_over) if (ask(.rssi, .{})) |dbm| {
                if (scan.end == null) {
                    scan.end = now + scan.duration;
                    scan.highest = dbm;
                }
                scan.highest = @max(scan.highest, dbm);
            };
            const end = scan.end orelse scan.settled_by;
            scan.next = @min(now + rules.scan_sample_us, end);
            if (now < end) return;
            const highest: ?i8 = if (scan.end != null) scan.highest else null;
            if (ask(.idle, .{ .abort, true }) != .ok and !chip.asserted) {
                self.lost = true;
                return self.raise(.radio_timeout);
            }
            self.finish_scan(highest);
        }

        fn finish_scan(self: *Self, highest: ?i8) void {
            self.op = .none;
            self.phase = .rx;
            self.rx_closed = true;
            self.watchdog = null;
            self.terminal = .{ .scan = highest };
        }

        // RAIL's events

        fn on_events(events: rail.Events) void {
            const self = called() orelse return;
            self.handle(events);
            self.end_callback();
        }

        fn on_assertion(code: u32) void {
            if (chip.asserted) return;
            chip.asserted = true;
            chip.assertion_code = code;
            const self = chip.route orelse return;
            self.record_fault(.radio_reset);
            self.unsettled = true;
            self.stopping = true;
            // A section that RAIL interrupted notifies at its own end.
            if (self.in_section) return;
            if (self.take_notify()) |hook| hook.call(hook.context);
        }

        /// One set, in the order of design table 3.
        fn handle(self: *Self, events: rail.Events) void {
            self.over = .{};
            self.loss = if (events.rx_frame_error) .fcs else if (events.rx_packet_aborted and self.has_cut) .aborted else null;
            // This set can end reception again, with an event in the next one.
            self.has_cut = false;
            var is_untold = events.rx_sync_detect or self.sync_is_open or self.end_is_late;

            if (events.tx_channel_clear and self.phase == .tx_cca) {
                // The rest of the set is older than the launch that this schedules.
                self.schedule_after_cca();
            } else self.follow_transmit(events);
            // RAIL had the frame after it had raised this set, so what ended in
            // the set was before that frame.
            const arrived = self.staged.part == .arriving;
            const is_read = events.data_request_command and self.on_request(events);
            if (is_read) self.staged.watchdog = .{ .at = self.entered + rules.arriving_limit_us };
            if (is_read and arrived) is_untold = true;
            // The error event of an earlier frame can be late, and the ACK of this
            // one on the air. A bad frame is over, and RAIL holds no packet of it.
            const is_at_stake = events.rx_frame_error and arrived and self.staged.reply.counter != null;
            const has_failed = is_at_stake and !self.radio_has_frame();
            if (events.rx_packet_received or has_failed) self.on_packets();
            const is_late = is_at_stake and !has_failed and !self.staged.is_past(self.entered);
            if (self.staged.part == .arriving and !is_read and !is_late) {
                if (self.loss) |loss| {
                    self.loss = null;
                    const is_its_own = !events.rx_sync_detect and (has_failed or self.staged.taken or self.stopping);
                    if (!is_its_own) self.keep_counter();
                    self.end_arrival(loss);
                } else if (events.rx_address_filtered or events.rx_packet_aborted) {
                    self.keep_counter();
                    self.end_arrival(null);
                }
            } else if (events.rx_address_filtered or events.rx_packet_aborted) self.end_is_late = false;
            if (events.rx_fifo_overflow) self.on_overflow();
            if (events.rx_ack_timeout) self.on_ack_timeout();
            if (events.rx_sync_detect and (self.staged.part != .arriving or self.staged.is_past(self.entered))) {
                // The event can be late, or its frame over.
                const radio = ask(.radio_state, .{});
                if (radio.receive and radio.active) {
                    if (self.staged.part == .arriving) self.on_packets();
                    self.on_sync();
                }
            }
            self.settle_acks(events);
            // Of a frame that had no stage any more.
            if (self.loss) |loss| if (is_untold) {
                self.end_is_late = false;
                if (self.staged.part == .acking) self.staged.loss = loss else self.publish_error(loss);
            };
            self.sync_is_open = is_untold and self.staged.part == .none;
            if (events.cal_needed) self.calibration_due = true;
        }

        fn follow_transmit(self: *Self, events: rail.Events) void {
            if (events.tx_channel_clear) self.on_channel_clear();
            if (events.tx_channel_busy) self.on_channel_busy();
            if (events.tx_started) self.on_started();
            if (events.tx_packet_sent) self.on_sent();
            if (events.tx_aborted) self.on_cut_off(.aborted);
            if (events.tx_underflow) self.on_cut_off(.underflow);
            if (events.tx_blocked) self.on_cut_off(.blocked);
            if (events.tx_scheduled_tx_missed) self.on_missed();
        }

        // Reception

        fn on_sync(self: *Self) void {
            self.lose_stage();
            self.staged = .{
                .part = .arriving,
                .told = self.entered,
                .watchdog = .{ .at = self.entered + rules.arriving_limit_us },
            };
            if (self.phase == .csma) self.give_power();
        }

        /// Ends the frame in progress without its packet. `reason` is for one
        /// that did not arrive.
        fn end_arrival(self: *Self, reason: ?Interface.RxError) void {
            self.staged.part = .none;
            self.return_counter(&self.staged.reply);
            if (reason) |loss| self.publish_error(loss);
        }

        /// Ends the frame in progress, of which RAIL has told no end. One that
        /// the driver did not cut is lost if an error still comes for it.
        fn end_untold(self: *Self) void {
            const is_cut = self.staged.taken or self.stopping;
            if (!is_cut) self.end_is_late = true;
            self.end_arrival(if (is_cut) .aborted else null);
        }

        /// Ends the frame in progress, if there is one that RAIL told no end of.
        fn lose_stage(self: *Self) void {
            switch (self.staged.part) {
                .none => {},
                .arriving => {
                    self.keep_counter();
                    self.end_untold();
                },
                .acking => self.retire_ack(),
            }
        }

        /// The ACK of the frame in progress is over, if that has one.
        fn retire_ack(self: *Self) void {
            if (self.staged.part != .acking) return;
            self.staged.part = .none;
            self.end_ack(&self.staged);
        }

        /// Delivers a frame whose ACK is over. `settle_acks` finds out whether
        /// that was sent.
        fn end_ack(self: *Self, staged: *const Staged) void {
            self.over.any = true;
            self.over.owners += @intFromBool(staged.has_ack);
            defer if (staged.loss) |loss| self.publish_error(loss);
            const slot = staged.slot orelse return;
            if (staged.reply.counter) |spent| self.slots[slot].frame.ack_security =
                .{ .frame_counter = spent.counter, .key_index = staged.reply.key_index };
            self.slots[slot].pending = staged.reply.pending;
            self.deliver(slot, staged.sent);
            if (!staged.has_ack) return;
            self.over.slots |= slot_bit(slot);
            if (staged.owed == .yes) self.over.certain |= slot_bit(slot);
        }

        /// Tells what became of the ACKs, once all frames of the set are known.
        /// RAIL ends each one that it owes with one event, and one bit stands
        /// for all events of a kind.
        fn settle_acks(self: *Self, events: rail.Events) void {
            const sent = events.txack_packet_sent;
            const failed = events.txack_aborted or events.txack_blocked;
            const told = sent or failed or events.txack_underflow;
            const staged = &self.staged;
            const over = &self.over;
            var owners = over.owners;
            if (staged.part == .acking) {
                const told_by = staged.ack_end + rules.end_event_us;
                const for_it = told and (!over.any or (sent and staged.has_ack and owners == 0));
                // Without a word about it, one that may not have been owed was not sent.
                if (for_it or (staged.owed == .maybe and self.entered >= told_by)) {
                    self.retire_ack();
                    owners = over.owners;
                } else if (told or self.entered >= told_by) {
                    // Its own event is still to come, or was among those that came.
                    if (staged.owed == .yes and sent and staged.has_ack and self.entered + rules.octet_us >= staged.ack_end) {
                        owners += 1;
                        staged.sent = !failed;
                    }
                    staged.watchdog = .{ .at = @max(told_by, self.entered) };
                }
            }
            if ((sent or failed) and !over.any) {
                self.impossible_events +|= 1;
                self.keep_counter();
            }
            if (!sent and !failed) return;
            var slots = over.slots;
            while (slots != 0) : (slots &= slots - 1) {
                const slot: u8 = @ctz(slots);
                const certain = over.certain & slot_bit(slot) != 0;
                self.note_ack(slot, sent and (owners == 1 or (certain and !failed)));
            }
        }

        fn note_ack(self: *Self, slot: u8, sent: bool) void {
            const frame = &self.slots[slot].frame;
            frame.ack_sent = sent;
            frame.acked_with_frame_pending = sent and self.slots[slot].pending;
        }

        /// An ACK may have been on the air with it: never used again.
        fn keep_counter(self: *Self) void {
            self.staged.reply.counter = null;
        }

        fn return_counter(self: *Self, reply: *Reply) void {
            const counter = reply.counter orelse return;
            reply.counter = null;
            _ = self.mac_state.keys.return_counter(reply.key_index, counter);
        }

        fn cancel_ack(self: *Self) void {
            if (self.cancel()) self.staged.reply.cancelled = true;
        }

        /// A refusal means that RAIL has begun the ACK or owes none, or that its
        /// filter has not judged the frame yet.
        fn cancel(self: *Self) bool {
            const asked = rail_time();
            if (ask(.cancel_auto_ack, .{}) != .ok) return false;
            self.forgotten_cancel = self.cancels[self.cancels.len - 1].agreed;
            std.mem.copyBackwards(Cancel, self.cancels[1..], self.cancels[0 .. self.cancels.len - 1]);
            self.cancels[0] = .{ .asked = asked, .agreed = rail_time() };
            return true;
        }

        /// RAIL applies a cancel to the frame that it receives, whichever the
        /// driver knows.
        fn cancelled(self: *const Self, sfd_end: u64, ack_end: u64) rules.Certainty {
            var result: rules.Certainty = if (sfd_end <= self.forgotten_cancel) .maybe else .no;
            for (&self.cancels) |*made| switch (rules.cancel_reaches(made.asked, made.agreed, sfd_end, ack_end)) {
                .no => {},
                .maybe => if (result == .no) {
                    result = .maybe;
                },
                .yes => return .yes,
            };
            return result;
        }

        /// Whether it could read the frame in progress.
        fn on_request(self: *Self, events: rail.Events) bool {
            const staged = &self.staged;
            if (staged.part != .arriving) {
                // The packet can have been taken first, and its request be late.
                const acked = events.txack_packet_sent or events.txack_aborted or events.txack_blocked or events.txack_underflow;
                if (staged.part == .acking and !acked and self.entered < staged.ack_end) return false;
                if (!self.radio_has_frame()) return false;
                self.on_sync();
            }
            if (staged.requested and !events.rx_sync_detect) self.impossible_events +|= 1;
            if (staged.requested or staged.taken) {
                // The request can be about the next frame, which gets no ACK.
                if (events.rx_sync_detect) _ = self.cancel();
                staged.requested = true;
                return false;
            }
            staged.requested = true;
            const own = events.tx_channel_clear or events.tx_started or events.tx_packet_sent or
                events.tx_aborted or events.tx_underflow or events.tx_blocked;
            const listening = self.phase == .rx or self.phase == .csma or self.phase == .cca;
            if (own or !listening or self.stopping or !self.answer_request()) self.cancel_ack();
            return staged.reply.is_read;
        }

        /// False cancels the ACK.
        fn answer_request(self: *Self) bool {
            const staged = &self.staged;
            var buffer: [1 + rail.max_psdu_len]u8 = undefined;
            var sample: rules.Clock.Sample = undefined;
            var count: u8 = 0;
            var tries: u32 = 0;
            while (tries < rules.clock_sample_tries) : (tries += 1) {
                sample.before = raw.time_us();
                count = ask(.incoming, .{&buffer}) orelse return false;
                sample.rail = ask(.get_time, .{});
                sample.after = raw.time_us();
                if (sample.is_short()) break;
            }
            const len = buffer[0];
            if (count < 2 or len < Interface.fcs_len or count > buffer.len) return false;
            const prefix = buffer[1..count];
            const now = rules.widen(self.entered, sample.rail);
            const end: ?rules.ArrivalEnd = if (sample.is_short()) rules.arrival_end(now, count, len) else null;
            const reply = &staged.reply;
            reply.at = self.entered;
            reply.is_read = true;
            const is_whole = count > len;
            if (is_whole) {
                // RAIL takes an ACK for a frame that has ended just now.
                reply.end = now - rules.ack_write_us / 2;
                reply.slack = rules.ack_write_us / 2 + rules.end_slack_us;
            } else {
                // The count is as old as the first reading of the clock at most.
                const age = sample.after - sample.before;
                if (age > rules.longest_age_us) return false;
                reply.end = rules.arrival_end(now, count, len).middle - age / 2;
                reply.slack = age / 2 + rules.end_slack_us;
                reply.known = true;
            }
            if (!self.part.read(prefix, len - Interface.fcs_len)) return false;
            const answer = self.ack_answer();
            if (!answer.ack) return false;
            if (self.part.header.version < 2) {
                if (answer.pending and ask(.toggle_frame_pending, .{}) != .ok) return false;
            } else {
                reply.len = @intCast(Interface.fcs_len + (self.write_ack(answer.pending, end) orelse return false));
                reply.known = true;
            }
            reply.pending = answer.pending;
            if (self.op == .transmit and self.tx.waiting and self.tx.at != null) {
                const latest = (end orelse return false).latest;
                if (rules.ack_end(latest, @max(reply.len, rules.legacy_ack_len)) > self.tx.due) return false;
            }
            reply.answer = answer;
            return true;
        }

        /// What the settings of this moment say about the frame in `part`.
        fn ack_answer(self: *const Self) rules.AckAnswer {
            const header = &self.part.header;
            const ack = (enhanced or header.version < 2) and self.free_slots != 0 and
                mac.frame.filter_header(header, &self.settings.delivery.filter) == .ack;
            return .{
                .ack = ack,
                .pending = ack and self.settings.source_match.pending(header, self.part.bytes()),
                .power = self.settings.power,
            };
        }

        /// Builds and seals an enhanced ACK, and returns its length without FCS.
        fn write_ack(self: *Self, pending: bool, end: ?rules.ArrivalEnd) ?usize {
            if (!enhanced) return null;
            const reply = &self.staged.reply;
            const header = &self.part.header;
            const state_of_mac = &self.mac_state;
            var key: ?*mac.keys.Key = null;
            if (header.security_enabled) {
                const security = header.security orelse return null;
                if (security.key_mode != 1) return null;
                reply.key_index = security.key_index orelse return null;
                key = state_of_mac.keys.lookup(reply.key_index) orelse return null;
                if (key.?.available() == null) return null;
            }
            var csl: mac.ack.Csl = undefined;
            if (state_of_mac.csl) |*wanted| csl = .{
                .config = wanted,
                .sample_us = state_of_mac.sample_us,
                .reference_us = rules.csl_reference(rules.ack_reference((end orelse return null).middle)),
            };
            const rssi_now = ask(.rssi, .{}) orelse rules.sensitivity_dbm;
            const measured: Interface.RxFrame = .{
                .bytes = &.{},
                .fcs = @splat(0),
                .channel = self.active_channel,
                .rssi = rssi_now,
                .lqi = lqi_of(rssi_now),
                .timestamp_us = null,
            };
            var probing: mac.ack.Probing = undefined;
            var ack: [mac.frame.max_ack_frame_len]u8 = undefined;
            const built = mac.ack.build(&ack, header, &.{
                .frame_pending = pending,
                .counter = if (key) |secure| secure.available() else null,
                .csl = if (state_of_mac.csl != null) &csl else null,
                .probing = state_of_mac.probe_for(&header.source, &measured, rules.sensitivity_dbm, &probing),
            }) catch return null;
            if (key) |secure| {
                reply.counter = secure.take();
                mac.ccm.seal(Cipher{ .key = &secure.bytes }, .{
                    .extended = self.settings.delivery.filter.extended,
                    .counter = reply.counter.?.counter,
                    .level = header.security.?.level,
                }, ack[0..built.header_len], &.{}, &.{}, ack[built.header_len..built.len]) catch {
                    self.return_counter(reply);
                    return null;
                };
            }
            if (ask(.write_enhanced_ack, .{ack[0..built.len]}) != .ok) {
                self.return_counter(reply);
                return null;
            }
            return built.len;
        }

        fn on_packets(self: *Self) void {
            while (ask(.take_packet, .{&self.slots[self.spare].bytes})) |packet| {
                if (packet.len >= Interface.fcs_len and packet.len <= rail.max_psdu_len) self.on_packet(&packet);
            }
        }

        fn on_packet(self: *Self, packet: *const rail.Packet) void {
            const len = packet.len - Interface.fcs_len;
            const psdu = &self.slots[self.spare].bytes;
            const bytes = psdu[0..len];
            // It has begun after that ACK.
            self.retire_ack();

            const sfd_end = rules.widen(self.entered, packet.sync_end);
            const frame: Interface.RxFrame = .{
                .bytes = bytes,
                .fcs = psdu[len..][0..Interface.fcs_len].*,
                .fcs_ok = packet.crc_passed,
                .channel = packet.channel,
                .rssi = packet.rssi,
                .lqi = packet.lqi,
                .timestamp_us = sfd_end,
            };

            const end = rules.end_of_frame(sfd_end, packet.len);

            // The frame in progress can be a later one, or one that never got here.
            const staged = &self.staged;
            const place: Reply.Place = if (staged.part == .arriving) staged.reply.place(end) else .same;
            if (place == .after) {
                self.keep_counter();
                if (self.loss) |loss| self.end_arrival(loss) else self.end_untold();
                self.loss = null;
            }
            // The frame in progress stays as it is behind one that came before it.
            var earlier: Staged = undefined;
            const frame_of = if (place == .before) &earlier else staged;
            if (place != .same or staged.part != .arriving) frame_of.* = .{};
            frame_of.part = .none;
            const reply = &frame_of.reply;

            if (packet.is_ack) self.infer_sent();
            // One from before our frame can only be about an earlier attempt.
            const answers = packet.is_ack or sfd_end > (self.tx.preamble orelse 0);
            if (self.phase == .ack_wait and answers) switch (Frames.judge_ack(packet, self.tx.header, bytes)) {
                .none => {},
                .foreign => self.miss_ack(),
                .ours => {
                    if (!packet.is_ack) self.end_ack_wait();
                    return self.end_with_ack(&frame);
                },
            };

            const is_enhanced = len >= 2 and bytes[1] & 0x20 != 0;
            frame_of.has_ack = !is_enhanced or reply.len != 0;
            frame_of.ack_end = rules.ack_end(end, if (is_enhanced) @max(reply.len, rules.legacy_ack_len) else rules.legacy_ack_len);
            const asked = packet.crc_passed and len != 0 and bytes[0] & 0x20 != 0;
            const is_cancelled = self.cancelled(sfd_end, frame_of.ack_end);
            frame_of.owed = rules.ack_is_owed(asked, is_cancelled, self.settings.pauses.at(end).*);
            // An answer that came after the end knew other settings.
            const stands = reply.answer.ack and is_cancelled != .yes and reply.at <= end;
            frame_of.slot = self.receives(packet, &frame, stands);
            if (frame_of.owed == .no) {
                self.return_counter(reply);
                if (frame_of.slot) |slot| self.deliver(slot, false);
                return;
            }
            // The next frame begins after the ACK.
            if (place == .before) return self.end_ack(frame_of);
            frame_of.part = .acking;
            frame_of.watchdog = .{ .at = if (frame_of.owed == .yes) self.entered + rules.acking_limit_us else frame_of.ack_end + rules.end_event_us };
        }

        /// Keeps a packet that is to be delivered.
        fn receives(self: *Self, packet: *const rail.Packet, frame: *const Interface.RxFrame, stands: bool) ?u8 {
            const settings = &self.settings;
            const end = rules.end_of_frame(frame.timestamp_us.?, packet.len);
            const delivery = settings.history.at(end);
            if (!packet.crc_passed) {
                if (!delivery.filter.promiscuous or !delivery.bad_fcs) {
                    self.publish_error(.fcs);
                    return null;
                }
            } else if (!Frames.accepts(stands, frame.bytes, &delivery.filter)) return null;
            if (self.free_slots == 0) {
                self.publish_error(.overrun);
                return null;
            }
            const slot = self.spare;
            self.slots[slot].frame = frame.*;
            self.spare = @intCast(@ctz(self.free_slots));
            self.free_slots &= ~slot_bit(self.spare);
            return slot;
        }

        fn deliver(self: *Self, slot: u8, ack_sent: bool) void {
            const frame = &self.slots[slot].frame;
            self.note_ack(slot, ack_sent);
            // The captured SFD identifies the request even when the packet
            // event or the completion of its ACK comes after a renewal.
            if (self.want.explicit_from) |from| {
                const sync = frame.timestamp_us.?;
                const during_tx = self.op == .transmit and self.tx.attempt != 0;
                if (frame.fcs_ok and frame.channel == self.want.channel and self.want.response_until == null and
                    !during_tx and sync >= @max(from, self.want.counts_from))
                {
                    self.want.promise = .none;
                    if (!self.idle_rx()) self.want.explicit_from = null;
                }
            }
            if (self.unsettled) frame.timestamp_us = null;
            self.push(.{ .rx = slot });
        }

        /// The ACK of our own frame.
        fn end_with_ack(self: *Self, frame: *const Interface.RxFrame) void {
            const tx = &self.tx;
            @memcpy(tx.ack_bytes[0..frame.bytes.len], frame.bytes);
            tx.ack = frame.*;
            tx.ack.bytes = tx.ack_bytes[0..frame.bytes.len];
            if (tx.may_open_window and tx.plan.possible_data_request and frame.bytes[0] & 0x10 != 0 and !self.want.idle and !self.stopping) {
                self.want.response_until = self.entered + rules.response_window_us;
                self.want.response_channel = tx.channel;
            }
            self.finish_transmit(.acked);
        }

        fn on_overflow(self: *Self) void {
            _ = ask(.reset_rx_fifo, .{});
            self.publish_error(.overrun);
            if (self.staged.part == .arriving) {
                self.keep_counter();
                self.end_arrival(null);
            }
            if (self.phase != .ack_wait) return;
            // The ACK may be what was lost.
            self.end_ack_wait();
            self.miss_ack();
        }

        /// RAIL still waits for an ACK that nobody wants any more.
        fn end_ack_wait(self: *Self) void {
            if (self.stopping) return;
            _ = ask(.idle, .{ .idle, false });
            self.rx_closed = true;
        }

        // Settings

        fn desired_power(self: *const Self) i8 {
            const ours = self.is_sending() or (self.phase == .csma and self.staged.part == .none);
            return if (ours) self.tx.power else self.settings.power;
        }

        fn desired(self: *const Self) Given {
            const settings = &self.settings;
            const given = self.given;
            const sending = self.is_sending();
            // RAIL's filter does not come back around our own frame and its ACK.
            const promiscuous = settings.delivery.filter.promiscuous or (sending and given.promiscuous);
            return .{
                .known = true,
                .pan = true,
                .short = true,
                .extended = true,
                .alternate_short = true,
                .unaddressed = true,
                .promiscuous = promiscuous,
                .ignore_crc_errors = if (sending) given.ignore_crc_errors else promiscuous and
                    settings.delivery.bad_fcs and !(self.op == .transmit and self.tx.wants_ack),
                .disable_frame_detection = if (sending) given.disable_frame_detection else self.phase == .ed,
                .paused = promiscuous or self.free_slots == 0,
                .sender = self.has_old_address(),
                .power = self.desired_power(),
                .cca_threshold = switch (self.phase) {
                    .off, .rx, .disabled => settings.cca_threshold,
                    else => given.cca_threshold,
                },
            };
        }

        /// Whether our frame waits for an ACK to an address that is not in the
        /// settings any more. RAIL filters an enhanced ACK by its destination.
        fn has_old_address(self: *const Self) bool {
            const header = &self.tx.header;
            if (self.op != .transmit or !self.tx.wants_ack or header.version != 2) return false;
            const filter = &self.settings.delivery.filter;
            if (header.source_pan) |pan| if (pan != filter.pan) return true;
            return switch (header.source.?) {
                .short => |short| short != filter.short and short != filter.alternate_short,
                .extended => |*extended| !std.mem.eql(u8, extended, &filter.extended),
            };
        }

        /// From the launch of our frame until its end or that of its ACK.
        fn is_sending(self: *const Self) bool {
            return switch (self.phase) {
                .tx_cca, .armed, .tx, .ack_wait => true,
                else => false,
            };
        }

        /// Gives RAIL what differs. ACKs are paused first and resumed last.
        fn give(self: *Self, wanted: Given) bool {
            const given = self.given;
            const all = !given.known;
            self.given = wanted;
            var ok = true;
            if (wanted.paused and (all or !given.paused)) ok = self.pause(true);
            // An address that moves between its slot and the one of the sender is
            // in the new one before it leaves the old.
            const moves = all or given.sender != wanted.sender;
            if (moves and wanted.sender) ok = ok and self.give_sender(true);
            ok = ok and self.give_addresses(given);
            if (moves and !wanted.sender) ok = ok and self.give_sender(false);
            if (all or given.ignore_crc_errors != wanted.ignore_crc_errors or
                given.disable_frame_detection != wanted.disable_frame_detection)
            {
                ok = ok and ask(.config_rx_options, .{rail.RxOptions{
                    .ignore_crc_errors = wanted.ignore_crc_errors,
                    .disable_frame_detection = wanted.disable_frame_detection,
                }}) == .ok;
            }
            if (all or given.promiscuous != wanted.promiscuous)
                ok = ok and ask(.set_promiscuous, .{wanted.promiscuous}) == .ok;
            if (all or given.power != wanted.power)
                ok = ok and ask(.set_tx_power, .{@as(i16, wanted.power) * 10}) == .ok;
            if (all or given.cca_threshold != wanted.cca_threshold)
                ok = ok and ask(.set_cca_threshold, .{wanted.cca_threshold}) == .ok;
            if (!wanted.paused and (all or given.paused)) ok = ok and self.pause(false);
            return ok;
        }

        fn pause(self: *Self, paused: bool) bool {
            // RAIL looks at the pause when a frame ends.
            self.settings.pauses.change(&.maybe, rail_time());
            const ok = ask(.pause_rx_auto_ack, .{paused}) == .ok;
            self.settings.pauses.change(if (paused) &.yes else &.no, rail_time());
            return ok;
        }

        /// ACKs stay paused for longer rather than that one of the pauses is
        /// forgotten too early. The next one has to find room too.
        fn may_resume(self: *Self) bool {
            const pauses = &self.settings.pauses;
            const needed = 4;
            if (!self.given.paused or pauses.room() >= needed) return true;
            // Every frame that ended before this has been judged.
            if (!self.nested and !raw.interrupt_pending()) pauses.forget(chip.clock.last -| rules.end_event_us);
            if (pauses.room() >= needed) return true;
            self.recheck_at = chip.clock.last + rules.watchdog_grace_us;
            return false;
        }

        // An unused address slot of RAIL holds these.
        const no_pan = 0xffff;
        const no_address = 0xfffe;

        /// Lets the ACK of our frame in, or not any more. What else the slot lets
        /// in is refused by the settings.
        fn give_sender(self: *Self, on: bool) bool {
            if (!on) return ask(.set_pan_id, .{ no_pan, 2 }) == .ok;
            const header = &self.tx.header;
            const address = switch (header.source.?) {
                .short => |short| ask(.set_short_address, .{ short, 2 }),
                .extended => |*extended| ask(.set_extended_address, .{ extended, 2 }),
            };
            return address == .ok and ask(.set_pan_id, .{ header.source_pan orelse no_pan, 2 }) == .ok;
        }

        /// Gives RAIL the parts of the address filter that `given` does not have.
        fn give_addresses(self: *Self, given: Given) bool {
            const filter = &self.settings.delivery.filter;
            const alternate = filter.alternate_short;
            return (given.pan or ask(.set_pan_id, .{ filter.pan, 0 }) == .ok) and
                (given.short or ask(.set_short_address, .{ filter.short, 0 }) == .ok) and
                ((given.pan and given.alternate_short) or
                    ask(.set_pan_id, .{ if (alternate != null) filter.pan else no_pan, 1 }) == .ok) and
                (given.alternate_short or ask(.set_short_address, .{ alternate orelse no_address, 1 }) == .ok) and
                (given.extended or ask(.set_extended_address, .{ &filter.extended, 0 }) == .ok) and
                (given.unaddressed or ask(.set_accept_no_destination, .{filter.pan_coordinator or filter.accept_unaddressed}) == .ok);
        }

        fn give_power(self: *Self) void {
            var wanted = self.given;
            wanted.power = self.desired_power();
            self.give_or_fail(wanted);
        }

        fn give_threshold(self: *Self) void {
            var wanted = self.given;
            wanted.cca_threshold = self.settings.cca_threshold;
            self.give_or_fail(wanted);
        }

        fn give_or_fail(self: *Self, wanted: Given) void {
            if (wanted != self.given and !self.give(wanted)) self.fail_start();
        }

        /// Gives RAIL all settings, unless they could reach the frame in progress.
        fn apply(self: *Self) void {
            if (!self.is_running()) return;
            var wanted = self.desired();
            if (wanted == self.given) return;
            if (!wanted.paused and !self.may_resume()) wanted.paused = true;
            if (wanted == self.given) return;
            if (self.frame_in_progress()) {
                var harmless = self.given;
                harmless.sender = wanted.sender;
                // The next frame meets the pause, and one that is decided does not.
                if (wanted.paused and self.staged.part != .acking) harmless.paused = true;
                self.give_or_fail(harmless);
                if (self.staged.part == .none and self.recheck_at == null)
                    self.recheck_at = chip.clock.last + rules.watchdog_grace_us;
                return;
            }
            self.give_or_fail(wanted);
        }

        /// Ends a setter: judges the ACK of the frame in progress again, then
        /// gives RAIL its half. Every frame that ends later meets the new settings.
        fn end_change(self: *Self) void {
            defer self.leave();
            if (!self.is_running()) return self.note_change();
            const staged = &self.staged;
            if (staged.part == .arriving and staged.stands()) {
                const now = self.ack_answer();
                const radio = ask(.radio_state, .{});
                if (rules.setting_cancels(staged.reply.answer, now, radio.receive and radio.active)) self.cancel_ack();
            }
            const all = self.desired();
            var wanted = all;
            // The rest can reach the frame in progress.
            wanted.promiscuous = self.given.promiscuous;
            wanted.ignore_crc_errors = self.given.ignore_crc_errors or all.ignore_crc_errors;
            wanted.disable_frame_detection = self.given.disable_frame_detection;
            wanted.paused = self.given.paused or all.paused;
            wanted.power = self.given.power;
            wanted.cca_threshold = self.given.cca_threshold;
            const ack_is_due = staged.part == .acking or (staged.part == .arriving and staged.stands());
            if (!ack_is_due) {
                wanted.power = all.power;
                // Else RAIL drops a frame whose destination is still to come.
                if (all.promiscuous) wanted.promiscuous = true;
            }
            self.give_or_fail(wanted);
            self.note_change();
            self.conclude_settings();
        }

        /// The new settings count from now on.
        fn note_change(self: *Self) void {
            const settings = &self.settings;
            if (std.meta.eql(settings.history.present, settings.delivery)) return;
            const now = if (chip.protocol) rail_time() else time_since();
            if (settings.history.room() == 0) {
                const unread_us: u64 = if (self.nested or raw.interrupt_pending()) rules.timer_overdue_us else rules.end_event_us;
                settings.history.forget(now -| unread_us);
            }
            settings.history.change(&settings.delivery, now);
        }

        fn change_filter(ptr: *anyopaque, comptime name: []const u8, value: @FieldType(mac.frame.Filter, name)) void {
            const self = get(ptr);
            self.enter_always() catch return;
            @field(self.settings.delivery.filter, name) = value;
            const part = comptime if (std.mem.eql(u8, name, "pan_coordinator") or std.mem.eql(u8, name, "accept_unaddressed")) "unaddressed" else name;
            if (comptime !std.mem.eql(u8, name, "promiscuous")) @field(self.given, part) = false;
            self.end_change();
        }

        fn set_pan_id(ptr: *anyopaque, pan: u16) void {
            change_filter(ptr, "pan", pan);
        }

        fn set_short_address(ptr: *anyopaque, address: u16) void {
            change_filter(ptr, "short", address);
        }

        fn set_extended_address(ptr: *anyopaque, address: [8]u8) void {
            change_filter(ptr, "extended", address);
        }

        fn set_alternate_short_address(ptr: *anyopaque, address: ?u16) void {
            change_filter(ptr, "alternate_short", address);
        }

        fn set_pan_coordinator(ptr: *anyopaque, coordinator: bool) void {
            change_filter(ptr, "pan_coordinator", coordinator);
        }

        fn set_accept_unaddressed(ptr: *anyopaque, accept: bool) void {
            change_filter(ptr, "accept_unaddressed", accept);
        }

        fn set_promiscuous(ptr: *anyopaque, promiscuous: bool) void {
            change_filter(ptr, "promiscuous", promiscuous);
        }

        fn get_promiscuous(ptr: *anyopaque) bool {
            return get(ptr).settings.delivery.filter.promiscuous;
        }

        fn set_deliver_bad_fcs(ptr: *anyopaque, deliver_them: bool) Error!void {
            const self = get(ptr);
            try self.enter();
            self.settings.delivery.bad_fcs = deliver_them;
            self.end_change();
        }

        fn set_tx_power(ptr: *anyopaque, dbm: i8) Error!void {
            const self = get(ptr);
            if (!is_power(dbm)) return error.InvalidArgument;
            try self.enter();
            self.settings.power = dbm;
            self.end_change();
        }

        fn get_tx_power(ptr: *anyopaque) i8 {
            return get(ptr).settings.power;
        }

        fn set_cca_threshold(ptr: *anyopaque, dbm: i8) Error!void {
            const self = get(ptr);
            try self.enter();
            defer self.leave();
            self.settings.cca_threshold = dbm;
            self.conclude_settings();
        }

        fn get_cca_threshold(ptr: *anyopaque) Error!i8 {
            return get(ptr).settings.cca_threshold;
        }

        fn set_src_match_enabled(ptr: *anyopaque, on: bool) void {
            const self = get(ptr);
            self.enter_always() catch return;
            self.settings.source_match.enabled = on;
            self.end_change();
        }

        fn add_src_match(ptr: *anyopaque, address: Interface.Address) Error!void {
            const self = get(ptr);
            try self.enter();
            defer self.end_change();
            try self.settings.source_match.add(address);
        }

        fn remove_src_match(ptr: *anyopaque, address: Interface.Address) Error!void {
            const self = get(ptr);
            try self.enter();
            defer self.end_change();
            try self.settings.source_match.remove(address);
        }

        fn clear_src_match(ptr: *anyopaque, kind: Interface.AddressKind) void {
            const self = get(ptr);
            self.enter_always() catch return;
            self.settings.source_match.clear(kind);
            self.end_change();
        }

        // Keys, CSL and probing

        fn set_mac_keys(ptr: *anyopaque, keys: *const Interface.MacKeys) Error!void {
            const self = get(ptr);
            try self.enter();
            defer self.leave();
            try self.mac_state.keys.install(keys);
        }

        fn raise_frame_counter(ptr: *anyopaque, counter: u32) void {
            const self = get(ptr);
            self.enter_always() catch return;
            defer self.leave();
            self.mac_state.keys.raise(counter);
            // A counter below the new floor does not go back.
            for ([_]*?mac.keys.TakenCounter{ &self.staged.reply.counter, &self.tx.taken }) |held| if (held.*) |*taken| {
                if (taken.counter < counter) taken.key_identity = no_key;
            };
        }

        fn set_csl(ptr: *anyopaque, csl: ?Interface.Csl) Error!void {
            const self = get(ptr);
            try self.enter();
            defer self.leave();
            self.mac_state.csl = if (csl != null and csl.?.period != 0) csl else null;
        }

        fn set_csl_sample_time(ptr: *anyopaque, sample_us: u64) void {
            const self = get(ptr);
            self.enter_always() catch return;
            defer self.leave();
            self.mac_state.sample_us = sample_us;
        }

        fn set_ack_probing(ptr: *anyopaque, peer: Interface.Peer, metrics: Interface.LinkMetrics) Error!void {
            const self = get(ptr);
            try self.enter();
            defer self.leave();
            try self.mac_state.set_probe(peer, metrics);
        }

        // Reception requests

        fn withdraw_receive(self: *Self) void {
            self.want.withdraw();
            self.want.idle = false;
        }

        pub fn sleep_after_receive(ptr: *anyopaque, close_poll: bool) Error!void {
            const self = get(ptr);
            try self.enter_live();
            defer self.leave();
            self.withdraw_receive();
            if (close_poll) self.want.end_response(chip.clock.last, false);
            if (self.op == .transmit) {
                self.tx.receive_after = false;
                if (close_poll) self.tx.may_open_window = false;
            }
            self.conclude();
            if (self.stopping) return error.InvalidState;
        }

        /// Only a live intent on this channel survives a platform Receive.
        fn request_receive(self: *Self, channel: u8, renew: bool) void {
            const want = &self.want;
            want.after_fault = null;
            if (want.response_until != null and want.response_channel == channel) {
                want.promise = .behind_window;
            } else if (want.response_until == null and want.intent() == channel) {
                if (!renew) return;
            } else {
                want.end_response(chip.clock.last, false);
                want.promise = .none;
            }
            want.channel = channel;
            want.explicit_from = chip.clock.last;
            want.idle_suspended = false;
        }

        pub fn receive_after_exchange(ptr: *anyopaque, channel: u8) Error!void {
            if (!is_channel(channel)) return error.InvalidArgument;
            const self = get(ptr);
            try self.enter_live();
            defer self.leave();
            if (self.op != .none) return error.Busy;
            self.request_receive(channel, false);
            self.conclude();
            if (self.stopping) return error.InvalidState;
        }

        pub fn receive_intent_channel(ptr: *anyopaque) ?u8 {
            const self = get(ptr);
            self.enter_always() catch return null;
            defer self.leave();
            return if (self.is_running()) self.want.intent() else null;
        }

        pub fn is_quarantined(ptr: *anyopaque) bool {
            const self = get(ptr);
            self.enter_always() catch return false;
            defer self.leave();
            return self.phase == .quarantined;
        }

        pub fn recover_fault_receive(ptr: *anyopaque, restore: bool) Error!?u8 {
            const self = get(ptr);
            try self.enter();
            defer self.leave();
            if (!restore) {
                if (self.is_running() and self.want.response_until == null) _ = self.time();
                self.want.after_fault = null;
                if (self.want.idle) self.withdraw_receive();
                if (self.is_running()) self.conclude();
                return null;
            }
            try self.require_live();
            if (self.op != .none) return error.Busy;
            const saved = self.want.after_fault orelse return null;
            self.request_receive(saved.channel, false);
            if (saved.owed) {
                // Enable may already have started idle RX on this channel.
                if (self.want.explicit_from == null) self.want.explicit_from = 0;
                if (self.want.response_until == null) self.want.promise = .owed;
            }
            self.conclude();
            if (self.stopping) return error.InvalidState;
            return saved.channel;
        }

        fn receive(ptr: *anyopaque, channel: u8) Error!void {
            const self = get(ptr);
            if (!is_channel(channel)) return error.InvalidArgument;
            try self.enter_live();
            defer self.leave();
            if (self.op != .none) return error.Busy;
            if (self.active_channel != channel) try self.free_channel(null);
            self.request_receive(channel, true);
            self.conclude();
            if (self.stopping) return error.InvalidState;
        }

        fn receive_at(ptr: *anyopaque, channel: u8, start_us: u64, duration_us: u32) Error!void {
            const self = get(ptr);
            if (duration_us != 0 and !is_channel(channel)) return error.InvalidArgument;
            try self.enter_live();
            defer self.leave();
            self.windows.advance(chip.clock.last);
            self.windows.record(channel, start_us, duration_us);
            self.conclude();
            if (self.stopping) return error.InvalidState;
        }

        fn sleep(ptr: *anyopaque) Error!void {
            const self = get(ptr);
            try self.enter_live();
            defer self.leave();
            self.stop();
            if (self.phase == .disabled or self.phase == .quarantined) return error.InvalidState;
            self.want.withdraw();
            self.want.after_fault = null;
            self.want.idle_suspended = true;
            self.windows.sleep();
            self.phase = .off;
            _ = self.time();
            self.conclude();
        }

        fn set_rx_on_when_idle(ptr: *anyopaque, on: bool) Error!void {
            const self = get(ptr);
            try self.enter();
            defer self.leave();
            if (self.is_running() and self.want.response_until == null) _ = self.time();
            self.tx.receive_after = false;
            if (on) {
                self.want.idle_suspended = false;
            } else if (self.want.idle) self.want.withdraw();
            self.want.idle = on;
            if (self.is_running()) self.conclude();
        }

        // Queries

        fn capabilities(_: *anyopaque) Interface.Capabilities {
            return .{
                .ack_timeout = true,
                .csma_backoff = true,
                .rx_on_when_idle = true,
                .sleep_to_tx = true,
                .transmit_retries = true,
                .energy_scan = true,
                .src_match = true,
                .receive_after_transmit = true,
                .bad_fcs_delivery = true,
                .enhanced_ack = enhanced,
                .transmit_security = enhanced,
                .transmit_timing = enhanced,
                .receive_timing = enhanced,
                .alternate_short_address = enhanced,
            };
        }

        fn now_us(ptr: *anyopaque) u64 {
            const self = get(ptr);
            self.enter_always() catch {
                raw.mask();
                defer raw.unmask();
                return chip.clock.note(chip.clock.from_hal(raw.time_us()));
            };
            defer self.leave();
            return self.time();
        }

        fn state(ptr: *anyopaque) Interface.State {
            const self = get(ptr);
            self.enter() catch return if (chip.route == self) self.state_now() else .disabled;
            defer self.leave();
            return self.state_now();
        }

        fn state_now(self: *const Self) Interface.State {
            if (self.phase == .disabled or self.phase == .quarantined) return .disabled;
            return switch (self.op) {
                .transmit => .transmit,
                .energy_scan => .energy_scan,
                .cca => self.cca_state,
                .none => if (self.phase == .rx or self.want.explicit_from != null) .receive else .sleep,
            };
        }

        fn receive_sensitivity(_: *anyopaque) i8 {
            return rules.sensitivity_dbm;
        }

        fn rssi(ptr: *anyopaque) Error!i8 {
            const self = get(ptr);
            try self.enter_live();
            defer self.leave();
            if (self.phase != .rx and self.phase != .csma) return error.InvalidState;
            if (self.rx_closed or self.staged.part == .acking) return error.Busy;
            return ask(.rssi, .{}) orelse error.Busy;
        }

        fn fault_pending(ptr: *anyopaque) Interface.FaultPending {
            const self = get(ptr);
            refuse_outranking();
            raw.mask();
            defer raw.unmask();
            const fault = self.fault orelse return .{};
            return .{ .pending = true, .reason = fault.reason, .count = fault.count };
        }

        fn set_notify(ptr: *anyopaque, notify: ?Interface.Notify) void {
            const self = get(ptr);
            self.enter_always() catch return;
            defer self.leave();
            self.notify = notify;
        }

        fn clock_accuracy(_: *anyopaque) Interface.ClockAccuracy {
            return .{ .ppm = config.clock_accuracy_ppm, .uncertainty_10us = 1 };
        }

        fn tx_at_lateness_us(_: *anyopaque) u16 {
            return rules.tx_at_lateness_us;
        }

        fn is_channel(channel: u8) bool {
            return channel >= 11 and channel <= 26;
        }

        fn is_power(dbm: i8) bool {
            return dbm >= min_tx_power_dbm and dbm <= max_tx_power_dbm;
        }

        /// RAIL gives no LQI before the end of a frame. IEEE 802.15.4-2006
        /// §6.9.8 lets the signal's strength stand for it: 0 at the
        /// sensitivity, and four steps for each dB above.
        fn lqi_of(dbm: i8) u8 {
            const margin = @as(i32, dbm) - rules.sensitivity_dbm;
            return @intCast(std.math.clamp(margin * 4, 0, 255));
        }

        /// The radio reads the transmit FIFO on its own.
        fn barrier() void {
            if (comptime builtin.target.cpu.arch.isThumb()) asm volatile ("dmb" ::: .{ .memory = true });
        }

        const vtable: Interface.VTable = .{
            .capabilities = capabilities,
            .now_us = now_us,
            .state = state,
            .receive_sensitivity = receive_sensitivity,
            .enable = enable,
            .disable = disable,
            .sleep = sleep,
            .receive = receive,
            .receive_at = if (enhanced) receive_at else null,
            .transmit = transmit,
            .energy_scan = energy_scan,
            .cca = cca,
            .rssi = rssi,
            .poll = poll,
            .fault_pending = fault_pending,
            .set_notify = set_notify,
            .set_pan_id = set_pan_id,
            .set_short_address = set_short_address,
            .set_extended_address = set_extended_address,
            .set_pan_coordinator = set_pan_coordinator,
            .set_promiscuous = set_promiscuous,
            .get_promiscuous = get_promiscuous,
            .set_deliver_bad_fcs = set_deliver_bad_fcs,
            .set_rx_on_when_idle = set_rx_on_when_idle,
            .set_tx_power = set_tx_power,
            .get_tx_power = get_tx_power,
            .set_cca_threshold = set_cca_threshold,
            .get_cca_threshold = get_cca_threshold,
            .set_src_match_enabled = set_src_match_enabled,
            .add_src_match = add_src_match,
            .remove_src_match = remove_src_match,
            .clear_src_match = clear_src_match,
            .set_mac_keys = if (enhanced) set_mac_keys else null,
            .raise_frame_counter = if (enhanced) raise_frame_counter else null,
            .set_csl = if (enhanced) set_csl else null,
            .set_csl_sample_time = if (enhanced) set_csl_sample_time else null,
            .clock_accuracy = if (enhanced) clock_accuracy else null,
            .tx_at_lateness_us = if (enhanced) tx_at_lateness_us else null,
            .set_ack_probing = if (enhanced) set_ack_probing else null,
            .set_alternate_short_address = if (enhanced) set_alternate_short_address else null,
            .set_accept_unaddressed = if (enhanced) set_accept_unaddressed else null,
        };
    };
}
