//! Root for the host tests of the crypto drivers. It is here, and not in hal/,
//! because some of them import the whole HAL.
test {
    _ = @import("hal/se_sequence_test.zig");
    _ = @import("hal/sha256.zig");
    _ = @import("hal/radioaes_sequence_test.zig");
    _ = @import("hal/smp_crypto.zig");
}
