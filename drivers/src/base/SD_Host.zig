//! Types for a native-SD host controller used by storage.SD_Card(Host).
//! A host must allow repeated disable calls, including after a failed enable.
//! The Host method signatures and polling contract are in docs/design/sd-card.md.

pub const Error = error{ IoError, Timeout, CardRemoved, PinRouteChanged, UnsupportedClock };

pub const Poll = struct {
    context: *anyopaque,
    function: *const fn (*anyopaque) void,

    pub fn run(self: ?Poll) void {
        if (self) |hook| hook.function(hook.context);
    }
};

pub const BusWidth = enum { one_bit, four_bit };
pub const Response = enum { none, r1, r1b, r2, r3, r6, r7 };

pub const Command = struct {
    index: u6,
    argument: u32,
    response: Response,

    /// Use the received header index for every response that echoes a command.
    /// R2 and R3 have reserved bits in that field (SD 3.01 §4.9).
    pub fn validate_response_index(self: Command, received: u6) error{IoError}!void {
        switch (self.response) {
            .r1, .r1b, .r6, .r7 => if (received != self.index) return error.IoError,
            .none, .r2, .r3 => {},
        }
    }
};

pub const CommandStatus = union(enum) {
    pending,
    timeout,
    /// Short responses in bits 31:0, R2 in register bit order (127:0).
    /// A command with no response returns zero once sent. Otherwise the host
    /// checks the echoed index where applicable.
    response: u128,
    /// The response payload remains available. R3 has no CRC.
    crc_fail: u128,
};

/// The host may require stronger alignment than the slice type expresses.
pub const Data = union(enum) {
    read: []align(4) u8,
    write: []align(4) const u8,
};

pub const DataStatus = struct {
    data_end: bool = false,
    /// Provisional completion for the final block. The host checks again at finish_data.
    block_crc_ok: bool = false,
    dma_done: bool = false,
    fault: ?Fault = null,

    pub const Fault = enum { crc, timeout, start_bit, overrun, underrun, dma };
};
