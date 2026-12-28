//! Constant-time P-256 arithmetic for secret values, and the two-call blinded multiplication over
//! an accelerator (docs/design/esp-ecc-blinding.md, Constant-time primitive and Shared code).
//!
//! The core's entry points (`blind_prepare`, `scalar_check`, `on_curve`, `equal32`,
//! `copy_if_one`) take secrets and return a mask, all ones or zero, or select bytes by one,
//! computed without a branch or a data-dependent memory access (Gate G1, `gate/`). Branch only on a whole mask, and only where its verdict may be
//! public. `Blinded(Engine).run` is the driver over them, not a mask function: it takes the
//! secret k, branches only on the core's whole verdicts and returns an error union. Import this
//! module as built by its own package, at ReleaseFast, whatever the image's optimize mode: G1
//! holds for that build.

const ct = @import("ct.zig");
const blinded = @import("blinded.zig");

/// The mask an entry point returns for true.
pub const all_ones: u32 = 0xffff_ffff;

/// s = k·r⁻¹ mod n, and all ones when 1 ≤ k < n, 2 ≤ r < n, r ≠ k and neither 16-byte half of r is
/// zero. Big-endian bytes.
pub const blind_prepare = ct.blind_prepare;
/// All ones when 1 ≤ k < n. Big-endian bytes.
pub const scalar_check = ct.scalar_check;
/// All ones when x, y, z are each below p and either z = 0 or (x, y, z) satisfies the curve
/// equation in Jacobian coordinates. Big-endian bytes; an affine point is z = 1.
pub const on_curve = ct.on_curve;
/// All ones when two 32-byte strings are equal.
pub const equal32 = ct.equal32;
/// `on_curve` followed by a scrub of the stack below the caller's frame, which the core's frames
/// used: for every check of a secret point (a product of a secret scalar, a secret term). Gate G1
/// checks the scrub's depth against the check's deepest chain plus the trap-entry margin.
pub const on_curve_scrubbed = blinded.on_curve_scrubbed;
/// `equal32` followed by the same scrub: for every comparison of a secret.
pub const equal32_scrubbed = blinded.equal32_scrubbed;
/// Host tests only: the scrubbed checks run so far, never reset; compare it across the code under
/// test to prove each of its checks of a secret is scrubbed.
pub const scrubbed_checks = blinded.scrubbed_checks;
/// dst = src when k = 1, dst unchanged otherwise. Big-endian bytes.
pub const copy_if_one = ct.copy_if_one;

pub const Blinded = blinded.Blinded;
/// The one-call request, the engine given k (docs/design/esp-ecc-blinding.md, Secret policy).
pub const Direct = blinded.Direct;
pub const Rng = blinded.Rng;
pub const Error = blinded.Error;
pub const max_attempts = blinded.max_attempts;

test {
    _ = ct;
    _ = blinded;
}
