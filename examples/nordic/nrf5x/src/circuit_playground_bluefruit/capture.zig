//! Record the board's microphone without a gap into buffers that the foreground
//! polls for.
const microzig = @import("microzig");
const board = microzig.board;
const hal = microzig.hal;
const common = @import("circuit_playground");

pub const buffer_len = 1024;
pub const Buffer = [buffer_len]i16;

/// The time to discard after the start, about 2 s. The output removes DC with one
/// pole of about 4096 samples, so the offset of the start reads as a loud sound for
/// several of these. This is measured; the datasheet does not give it.
pub const settling_samples = 8 * 4096;

// nRF52840 PS v1.11 §6.15.4. At 16 kHz a buffer spans 64 ms.
// Keep the foreground service gap below half a buffer so a late poll
// cannot mistake a reused DMA pointer for a valid buffer transition.
var buffers: [3]Buffer align(4) = undefined;
const service_budget_us = 25_000;
const boundary_budget_us = 90_000;

pub const Rate = enum {
    /// 32 MHz / 31 / 64, about 16129 Hz, the default of the PDM.
    default,
    /// 32 MHz / 25 / 80, exactly 16 kHz.
    @"16k",
};

pub const Capture = struct {
    pdm: hal.pdm.Pdm,
    /// The buffer that the PDM fills. The one after it is queued.
    active: usize = 0,
    started: bool = false,
    ended: bool = false,
    last_poll: u64 = 0,
    last_boundary: u64 = 0,

    /// HFXO must run. After an error from `start`, `poll` or `follow`, call `stop`.
    pub fn init(rate: Rate) !Capture {
        board.set_peripheral_power(true);
        board.mic_data.set_pull(.down);
        return .{ .pdm = try .init(.{
            .clk = board.mic_clk,
            .din = board.mic_data,
            .edge = board.mic_edge,
            .frequency = if (rate == .@"16k") .@"1280K" else .Default,
            .ratio = if (rate == .@"16k") .Ratio80 else .Ratio64,
        }) };
    }

    pub fn start(self: *Capture) !void {
        try self.pdm.start(&buffers[0]);
        if (!self.wait_event(.started, service_budget_us)) return error.StartTimeout;
        try self.begin(0);
    }

    /// Return a buffer that has just been filled. It stays valid for as long as the
    /// next one takes. `error.DmaOverrun` means that samples were lost, which
    /// happens if this is not called at least every 25 ms.
    pub fn poll(self: *Capture) !?*const Buffer {
        const now = hal.time.get_time_since_boot().to_us();
        if (now - self.last_poll >= service_budget_us or now - self.last_boundary >= boundary_budget_us)
            return error.DmaOverrun;
        self.last_poll = now;
        if (self.pdm.take_event(.started)) {
            if (self.started) return error.DmaOverrun;
            self.started = true;
        }
        if (self.pdm.take_event(.end)) {
            if (self.ended) return error.DmaOverrun;
            self.ended = true;
        }
        if (!self.started or !self.ended) return null;

        const completed = self.active;
        self.active = after(completed);
        // The third buffer is free. Keep the completed one out of the DMA queue
        // until the next boundary, so that the caller owns it.
        try self.pdm.queue_buffer(&buffers[after(self.active)]);
        self.started = false;
        self.ended = false;
        self.last_boundary = now;
        return &buffers[completed];
    }

    /// Go on after a time without `poll`, at the start of the next buffer. This
    /// waits for up to 64 ms.
    ///
    /// While nobody polls, EasyDMA uses the queued buffer again at every boundary,
    /// and so that is the active one after the boundary awaited here.
    pub fn follow(self: *Capture) !void {
        _ = self.pdm.take_event(.started);
        if (!self.wait_event(.started, boundary_budget_us)) return error.StartTimeout;
        // END of the buffer before comes with STARTED. Take it well before the next.
        hal.time.sleep_ms(1);
        _ = self.pdm.take_event(.end);
        try self.begin(after(self.active));
    }

    /// Stop the PDM and release it. After an error it still owns the buffers.
    pub fn stop(self: *Capture) !void {
        self.pdm.request_stop();
        if (self.pdm.state == .stopping and !self.wait_event(.stopped, 100_000)) return error.StopTimeout;
        try self.pdm.deinit();
    }

    /// `active` has just started.
    fn begin(self: *Capture, active: usize) !void {
        self.active = active;
        try self.pdm.queue_buffer(&buffers[after(active)]);
        self.started = false;
        self.ended = false;
        self.last_poll = hal.time.get_time_since_boot().to_us();
        self.last_boundary = self.last_poll;
    }

    fn wait_event(self: *Capture, comptime event: hal.pdm.Event, limit_us: u64) bool {
        const expires = common.deadline(limit_us);
        while (!expires.is_reached_by(hal.time.get_time_since_boot())) {
            if (self.pdm.take_event(event)) return true;
        }
        return false;
    }
};

fn after(index: usize) usize {
    return (index + 1) % buffers.len;
}
