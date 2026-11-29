//! Foreground crypto provider for a single SMP session at a time.
//! All P-256 coordinates, scalars and shared X values are big-endian.
const SMP_Crypto = @This();

ptr: *anyopaque,
vtable: *const VTable,

pub const Error = error{CryptoFailed};
pub const Point = struct { x: [32]u8, y: [32]u8 };
pub const KeyPair = struct { public: Point, private: [32]u8 };
pub const Job = union(enum) {
    key_pair,
    dh: struct { private: [32]u8, peer: Point },
};
pub const Result = union(enum) {
    key_pair: KeyPair,
    dh: [32]u8,
};

pub const VTable = struct {
    random_fn: *const fn (*anyopaque, []u8) Error!void,
    start_fn: *const fn (*anyopaque, Job) Error!void,
    step_fn: *const fn (*anyopaque) Error!?Result,
    cancel_fn: *const fn (*anyopaque) void,
};

/// Fill the caller's buffer before returning.
pub fn random(self: SMP_Crypto, out: []u8) Error!void {
    return self.vtable.random_fn(self.ptr, out);
}

/// Start with no job outstanding. Copies DH inputs and validates the peer's
/// point before returning. A failed start leaves no job. Each key-pair job
/// generates a fresh key pair and excludes the Core v6.2 Vol 3 Part H
/// §2.3.5.6.1 debug key.
pub fn start(self: SMP_Crypto, job: Job) Error!void {
    return self.vtable.start_fn(self.ptr, job);
}

/// Advance the active job once. Null means more steps are needed. A result
/// or error ends the job and wipes provider storage. The caller owns any
/// returned secret. Calling without an active job violates the contract.
pub fn step(self: SMP_Crypto) Error!?Result {
    return self.vtable.step_fn(self.ptr);
}

/// Wipe a pending job. A provider with no active job does nothing.
pub fn cancel(self: SMP_Crypto) void {
    self.vtable.cancel_fn(self.ptr);
}
