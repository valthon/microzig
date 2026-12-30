//! OpenThread's AES-128 context is supplied by its core. The node's selected
//! implementation stays fixed for the lifetime of those contexts.
const std = @import("std");
const c = @import("c");
const owner = @import("owner.zig");

extern fn microzig_ot_aes_init(*c.otCryptoContext) c.otError;
extern fn microzig_ot_aes_set_key(*c.otCryptoContext, *const [16]u8) c.otError;
extern fn microzig_ot_aes_encrypt(*c.otCryptoContext, *const [16]u8, *[16]u8) c.otError;
extern fn microzig_ot_aes_free(*c.otCryptoContext) c.otError;

fn key_storage(context: *c.otCryptoContext) ?*[16]u8 {
    if (context.mContextSize < 16) return null;
    return @ptrCast(context.mContext);
}

export fn otPlatCryptoAesInit(raw: ?*c.otCryptoContext) c.otError {
    const context = raw orelse return c.OT_ERROR_INVALID_ARGS;
    if (!owner.is_rcp and owner.current().aes == null) return microzig_ot_aes_init(context);
    const key = key_storage(context) orelse return c.OT_ERROR_INVALID_ARGS;
    @memset(key, 0);
    return c.OT_ERROR_NONE;
}

export fn otPlatCryptoAesSetKey(raw: ?*c.otCryptoContext, input: ?*const c.otCryptoKey) c.otError {
    const context = raw orelse return c.OT_ERROR_INVALID_ARGS;
    const key = input orelse return c.OT_ERROR_INVALID_ARGS;
    if (key.mKeyLength != 16 or key.mKey == null) return c.OT_ERROR_INVALID_ARGS;
    const bytes: *const [16]u8 = key.mKey[0..16];
    if (!owner.is_rcp and owner.current().aes == null) return microzig_ot_aes_set_key(context, bytes);
    const storage = key_storage(context) orelse return c.OT_ERROR_INVALID_ARGS;
    storage.* = bytes.*;
    return c.OT_ERROR_NONE;
}

export fn otPlatCryptoAesEncrypt(raw: ?*c.otCryptoContext, input: *const [16]u8, output: *[16]u8) c.otError {
    const context = raw orelse return c.OT_ERROR_INVALID_ARGS;
    const aes = owner.current().aes;
    const encrypt = if (owner.is_rcp) aes else aes orelse
        return microzig_ot_aes_encrypt(context, input, output);
    const key = key_storage(context) orelse return c.OT_ERROR_INVALID_ARGS;
    const block = input.*;
    encrypt(key, &block, output) catch software_encrypt(key, &block, output);
    return c.OT_ERROR_NONE;
}

// Its key schedule takes over 3 KiB of stack, which the hardware path must not reserve.
noinline fn software_encrypt(key: *const [16]u8, block: *const [16]u8, output: *[16]u8) void {
    std.crypto.core.aes.Aes128.initEnc(key.*).encrypt(output, block);
}

export fn otPlatCryptoAesFree(raw: ?*c.otCryptoContext) c.otError {
    const context = raw orelse return c.OT_ERROR_INVALID_ARGS;
    if (!owner.is_rcp and owner.current().aes == null) return microzig_ot_aes_free(context);
    const key = key_storage(context) orelse return c.OT_ERROR_INVALID_ARGS;
    std.crypto.secureZero(u8, key);
    return c.OT_ERROR_NONE;
}
