//! State that `lp_echo_companion.zig` keeps in LP RAM for its HP self-test.
//! The HP reads it directly, so it can see the companion idle in a wait
//! without waking it.

pub const Status = extern struct {
    /// LP starts since the image was loaded. Each PMU wake is a start.
    starts: u32 = 0,
    /// Calls to `lp_companion.wait`.
    waits: u32 = 0,
    /// `starts` at the most recent call to `lp_companion.wait`.
    wait_start: u32 = 0,
    /// `waits` when the companion last published an answer. The wait after
    /// that publish is `answer_waits + 1`. A later wait came after the HP
    /// drained the answer or after a pass that a modem assertion caused
    /// while the answer was still undrained. That wait is an interrupt wait,
    /// which the drain ends at once, so the HP's settle time covers it.
    answer_waits: u32 = 0,
};

/// The companion answers an input with this bit set with the address of
/// its `Status` in the second payload word. Test inputs keep it clear. The
/// HP sets random low bits, so a query after an HP-only reset is new.
pub const status_query: u32 = 0x8000_0000;
