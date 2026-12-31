//! Root of G1's std controls: pulls in the control file, built as the `p256_ct` module, whose
//! functions are `export`.
comptime {
    _ = @import("p256_ct");
}
