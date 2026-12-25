const kat = @import("crypto_known_answers.zig");

comptime {
    _ = @import("root.zig");
    if (@hasDecl(@import("root"), "openthread_crypto"))
        @compileError("the software crypto test must exercise the default provider");
}

test "software-only Mbed TLS SHA-256, HMAC, HKDF, ECDSA and EC-JPAKE known answers" {
    try kat.sha256();
    try kat.hmac_hkdf();
    try kat.ecdsa();
    try kat.ecjpake();
}
