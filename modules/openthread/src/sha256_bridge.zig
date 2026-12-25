const provider = @import("provider.zig");
const options = @import("openthread_options");
const Sha256 = provider.selected.Sha256;
const Software = provider.SoftwareSha256;

comptime {
    if (@sizeOf(Software) != 104 or @alignOf(Software) != @alignOf(u32))
        @compileError("OpenThread software SHA layout must match sha256_alt.h");
    if (@alignOf(Sha256) > @alignOf(u32))
        @compileError("OpenThread SHA contexts must fit the OpenThread heap alignment");
    if (@sizeOf(Sha256) != options.sha_size or @alignOf(Sha256) != options.sha_align)
        @compileError("OpenThread SHA metadata does not match the image provider");
    if ((Sha256 != Software) != options.crypto_sha_hardware)
        @compileError("OpenThread SHA capability does not match the image provider");
    if (Sha256 != Software and (provider.selected.fatal == null or provider.selected.diagnostics == null))
        @compileError("OpenThread hardware providers require a fatal callback and diagnostics storage");
}

fn status(failure: ?provider.Failure) c_int {
    return switch (failure orelse return 0) {
        .invalid_input => -0x0074, // MBEDTLS_ERR_SHA256_BAD_INPUT_DATA
        .rng_failed => |code| code,
        .unavailable => -0x0070, // MBEDTLS_ERR_PLATFORM_HW_ACCEL_FAILED
        .hardware_fault => blk: {
            provider.record_fault(.sha256);
            break :blk -0x0070;
        },
        .cleanup_failed => {
            provider.record_fault(.sha256);
            if (provider.selected.fatal) |fatal| fatal() else unreachable;
        },
    };
}

fn context(comptime Hash: type, raw: *anyopaque) *Hash {
    return @ptrCast(@alignCast(raw));
}

fn source(comptime Hash: type, raw: *const anyopaque) *const Hash {
    return @ptrCast(@alignCast(raw));
}

fn release(comptime Hash: type, raw: *anyopaque) void {
    if (context(Hash, raw).free() != null) _ = status(.cleanup_failed);
}

comptime {
    if (options.crypto_reference) {
        @export(&reference_init, .{ .name = "microzig_ref_sha_init" });
        @export(&reference_free, .{ .name = "microzig_ref_sha_free" });
        @export(&reference_starts, .{ .name = "microzig_ref_sha_starts" });
        @export(&reference_update, .{ .name = "microzig_ref_sha_update" });
        @export(&reference_finish, .{ .name = "microzig_ref_sha_finish" });
        @export(&reference_clone, .{ .name = "microzig_ref_sha_clone" });
    }
}

fn reference_init(raw: *anyopaque) callconv(.c) void {
    context(Software, raw).* = Software.init();
}

fn reference_free(raw: *anyopaque, _: *const u8) callconv(.c) void {
    release(Software, raw);
}

fn reference_starts(raw: *anyopaque, _: *u8) callconv(.c) c_int {
    return status(context(Software, raw).starts());
}

fn reference_update(raw: *anyopaque, _: *u8, bytes: [*]const u8, len: usize) callconv(.c) c_int {
    return status(context(Software, raw).update(bytes[0..len]));
}

fn reference_finish(raw: *anyopaque, _: *u8, out: *[32]u8) callconv(.c) c_int {
    return status(context(Software, raw).finish(out));
}

fn reference_clone(src: *const anyopaque, dst: *anyopaque, _: *u8) callconv(.c) c_int {
    return status(source(Software, src).clone_into(context(Software, dst)));
}

export fn microzig_sha_init(raw: *anyopaque) void {
    context(Sha256, raw).* = Sha256.init();
}

export fn microzig_sha_free(raw: *anyopaque, software: *const u8) void {
    if (software.* != 0) release(Software, raw) else release(Sha256, raw);
}

export fn microzig_sha_starts(raw: *anyopaque, software: *u8) c_int {
    if (context(Sha256, raw).starts()) |failure| {
        if (failure != .unavailable) return status(failure);
        release(Sha256, raw);
        software.* = 1;
        context(Software, raw).* = Software.init();
        return status(context(Software, raw).starts());
    }
    return 0;
}

fn run(
    raw: *anyopaque,
    software: *u8,
    comptime operation: enum { update, finish },
    args: anytype,
) c_int {
    if (software.* != 0)
        return status(@call(.auto, @field(Software, @tagName(operation)), .{context(Software, raw)} ++ args));

    const hw = context(Sha256, raw);
    if (Sha256 == Software or !@hasDecl(Sha256, "checkpoint"))
        return status(@call(.auto, @field(Sha256, @tagName(operation)), .{hw} ++ args));

    // A busy first claim can follow changes to the RAM tail or count. Preserve
    // the state from before this call even when accepted faults cannot retry.
    var snapshot = Software.init();
    defer _ = status(snapshot.free());
    if (hw.checkpoint(&snapshot)) |failure| return status(failure);
    if (@call(.auto, @field(Sha256, @tagName(operation)), .{hw} ++ args)) |failure| {
        switch (failure) {
            .unavailable => {},
            .hardware_fault => {
                if (provider.selected.fault_policy.sha256 == .fail) return status(failure);
                provider.record_fault(.sha256);
            },
            else => return status(failure),
        }
        release(Sha256, raw);
        if (failure == .hardware_fault) provider.record_retry(.sha256);
        software.* = 1;
        context(Software, raw).* = snapshot;
        return status(@call(.auto, @field(Software, @tagName(operation)), .{context(Software, raw)} ++ args));
    }
    return 0;
}

export fn microzig_sha_update(raw: *anyopaque, software: *u8, bytes: [*]const u8, len: usize) c_int {
    return run(raw, software, .update, .{bytes[0..len]});
}

export fn microzig_sha_finish(raw: *anyopaque, software: *u8, out: *[32]u8) c_int {
    return run(raw, software, .finish, .{out});
}

export fn microzig_sha_clone(src: *const anyopaque, dst: *anyopaque, software: *u8) c_int {
    if (software.* == 0) return status(source(Sha256, src).clone_into(context(Sha256, dst)));
    release(Sha256, dst);
    context(Software, dst).* = Software.init();
    return status(source(Software, src).clone_into(context(Software, dst)));
}
