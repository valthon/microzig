//! Foreground crypto provider for a single SMP session at a time. Call it with
//! interrupts enabled, since hardware may need them or a long wait.
//! All P-256 coordinates, scalars and shared X values are big-endian.
//!
//! `encrypt` wipes its own staging. `cancel`, and a `step` that returns a result
//! or an error, wipe the storage of the job they end. If hardware missed its
//! limit and may still write to that storage, they wipe what it holds now. What
//! the hardware writes later is never returned, and the provider wipes it before
//! it uses that storage again.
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
    encrypt_fn: *const fn (*anyopaque, key: *const [16]u8, block: *const [16]u8) Error![16]u8,
    start_fn: *const fn (*anyopaque, Job) Error!void,
    step_fn: *const fn (*anyopaque) Error!?Result,
    cancel_fn: *const fn (*anyopaque) void,
};

/// Fill the caller's buffer before returning.
pub fn random(self: SMP_Crypto, out: []u8) Error!void {
    return self.vtable.random_fn(self.ptr, out);
}

/// Encrypt one AES-128 block synchronously. Key, block and result use
/// FIPS-197 byte order. The provider wipes the staging of this call before
/// returning, with the exception above for late hardware. An active job goes on.
pub fn encrypt(self: SMP_Crypto, key: *const [16]u8, block: *const [16]u8) Error![16]u8 {
    return self.vtable.encrypt_fn(self.ptr, key, block);
}

/// Start with no job outstanding. Copies DH inputs and validates the peer's
/// point before returning. A failed start leaves no job. Each key-pair job
/// generates a fresh key pair and excludes the Core v6.2 Vol 3 Part H
/// §2.3.5.6.1 debug key.
pub fn start(self: SMP_Crypto, job: Job) Error!void {
    return self.vtable.start_fn(self.ptr, job);
}

/// Advance the active job once. Null means more steps are needed. A result
/// or error ends the job and wipes its storage, with the exception above
/// for late hardware. The caller owns any returned secret. Calling
/// without an active job violates the contract.
pub fn step(self: SMP_Crypto) Error!?Result {
    return self.vtable.step_fn(self.ptr);
}

/// End and wipe a pending job, with the exception above for late hardware.
/// A provider with no active job does nothing.
pub fn cancel(self: SMP_Crypto) void {
    self.vtable.cancel_fn(self.ptr);
}
