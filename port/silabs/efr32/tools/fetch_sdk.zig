const std = @import("std");
const IO = std.Io;

const File = struct {
    path: []const u8,
    size: usize,
    sha256: []const u8,
    lfs: bool = false,
};

const Manifest = struct {
    version: []const u8,
    radio: []const File,
    multiprotocol: []const File = &.{},
    bluetooth: []const File = &.{},
};

pub const manifest: Manifest = @import("sdk_manifest.zon");
/// The sets that a build can ask for by name.
const Set = enum {
    radio,
    bluetooth,

    fn files(set: Set) []const File {
        return switch (set) {
            .radio => manifest.radio,
            .bluetooth => manifest.bluetooth,
        };
    }
};
const source_base = "https://raw.githubusercontent.com/SiliconLabsSoftware/sisdk-release/v";
const lfs_batch = "https://artifacts.silabs.net/artifactory/api/lfs/gsdk/objects/batch";

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3 or args.len > 4) return error.ExpectedOutputDirectorySetAndOptionalSdkPath;
    const set = std.meta.stringToEnum(Set, args[2]) orelse return error.UnknownSdkSet;

    try check_manifest(manifest);
    const cwd = IO.Dir.cwd();
    try cwd.createDirPath(init.io, args[1]);
    const output = try cwd.openDir(init.io, args[1], .{});
    defer output.close(init.io);

    const offline = if (args.len == 4) try cwd.openDir(init.io, args[3], .{}) else null;
    defer if (offline) |dir| dir.close(init.io);

    for (set.files()) |file| {
        install_file(init.gpa, init.io, output, offline, file) catch |err| {
            std.log.err("SDK {s}: {s}", .{ file.path, @errorName(err) });
            return err;
        };
    }
}

fn check_manifest(data: Manifest) !void {
    _ = std.SemanticVersion.parse(data.version) catch return error.InvalidSdkVersion;
    if (data.radio.len == 0) return error.EmptyRadioSet;
    for ([_][]const File{ data.radio, data.multiprotocol, data.bluetooth }) |set| {
        for (set, 0..) |file, i| {
            var digest: [32]u8 = undefined;
            if (file.sha256.len != 64 or file.size == 0) return error.InvalidSdkEntry;
            _ = std.fmt.hexToBytes(&digest, file.sha256) catch return error.InvalidSdkEntry;
            var parts = std.mem.splitScalar(u8, file.path, '/');
            while (parts.next()) |part| {
                if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, ".."))
                    return error.InvalidSdkPath;
                for (part) |ch| {
                    if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '.' and ch != '-')
                        return error.InvalidSdkPath;
                }
            }
            for (set[0..i]) |previous| {
                if (std.mem.eql(u8, previous.path, file.path)) return error.DuplicateSdkPath;
            }
        }
    }
}

fn verify(file: File, bytes: []const u8) !void {
    if (bytes.len != file.size) return error.WrongSdkFileSize;
    var expected: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, file.sha256);
    var actual: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &actual, .{});
    if (!std.mem.eql(u8, &actual, &expected)) return error.WrongSdkFileHash;
}

fn install_file(gpa: std.mem.Allocator, io: IO, output: IO.Dir, offline: ?IO.Dir, file: File) !void {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const bytes = if (offline) |dir|
        dir.readFileAlloc(io, file.path, a, .limited(file.size + 1)) catch |err| switch (err) {
            error.StreamTooLong => return error.WrongSdkFileSize,
            else => return err,
        }
    else
        try download(a, io, file);
    try verify(file, bytes);
    try output.createDirPath(io, std.fs.path.dirname(file.path) orelse ".");
    try output.writeFile(io, .{ .sub_path = file.path, .data = bytes });
}

fn curl(a: std.mem.Allocator, io: IO, args: []const []const u8, limit: usize) ![]const u8 {
    const common = [_][]const u8{
        "curl",                       "--disable", "--fail",            "--silent", "--location", "--proto", "=https",
        "--proto-redir",              "=https",    "--connect-timeout", "15",       "--max-time", "60",      "--max-filesize",
        try a.print("{d}", .{limit}),
    };
    const argv = try std.mem.concat(a, []const u8, &.{ &common, args });
    const result = try std.process.run(a, io, .{ .argv = argv, .stdout_limit = .limited(limit) });
    if (result.term != .exited or result.term.exited != 0) return error.SdkDownloadFailed;
    return result.stdout;
}

fn download(a: std.mem.Allocator, io: IO, file: File) ![]const u8 {
    if (!file.lfs) {
        const url = try a.print(source_base ++ "{s}/{s}", .{ manifest.version, file.path });
        return curl(a, io, &.{url}, file.size + 1);
    }
    const request = try a.print(
        "{{\"operation\":\"download\",\"transfers\":[\"basic\"],\"objects\":[{{\"oid\":\"{s}\",\"size\":{d}}}]}}",
        .{ file.sha256, file.size },
    );
    const response = try curl(a, io, &.{
        "-H",     "Content-Type: application/vnd.git-lfs+json", "-H",      "Accept: application/vnd.git-lfs+json",
        "--data", request,                                      lfs_batch,
    }, 64 * 1024);
    const Object = struct {
        oid: []const u8,
        size: usize,
        actions: ?struct { download: struct { href: []const u8 } } = null,
    };
    const parsed = try std.json.parseFromSlice(struct { objects: []const Object }, a, response, .{
        .ignore_unknown_fields = true,
    });
    const objects = parsed.value.objects;
    if (objects.len != 1 or objects[0].size != file.size or !std.mem.eql(u8, objects[0].oid, file.sha256))
        return error.UnexpectedLfsObject;
    const actions = objects[0].actions orelse return error.LfsDownloadUnavailable;
    return curl(a, io, &.{ "--url", actions.download.href }, file.size + 1);
}

test "pinned manifest is valid and rejects duplicate and escaping paths" {
    try check_manifest(manifest);
    const file = manifest.radio[0];
    try std.testing.expectError(error.DuplicateSdkPath, check_manifest(.{
        .version = manifest.version,
        .radio = &.{ file, file },
    }));
    var escaping = file;
    escaping.path = "../a";
    try std.testing.expectError(error.InvalidSdkPath, check_manifest(.{
        .version = manifest.version,
        .radio = &.{escaping},
    }));
    try std.testing.expectError(error.InvalidSdkPath, check_manifest(.{
        .version = manifest.version,
        .radio = &.{file},
        .bluetooth = &.{escaping},
    }));
}

test "a set is chosen by its name and has its own library" {
    const cases = [_]struct { name: []const u8, library: []const u8 }{
        .{ .name = "radio", .library = "librail_efr32xg24_llvm_release.a" },
        .{ .name = "bluetooth", .library = "liblinklayer.a" },
    };
    for (cases) |case| {
        const set = std.meta.stringToEnum(Set, case.name).?;
        for (set.files()) |file| {
            if (std.mem.eql(u8, std.fs.path.basename(file.path), case.library)) break;
        } else return error.LibraryNotInSet;
    }
}

test "verification rejects wrong size and same-size wrong hash" {
    const file: File = .{
        .path = "radio/file",
        .size = 3,
        .sha256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
    };
    try verify(file, "abc");
    try std.testing.expectError(error.WrongSdkFileSize, verify(file, "ab"));
    try std.testing.expectError(error.WrongSdkFileHash, verify(file, "abd"));
}

test "an offline copy one byte too long is reported as a wrong size" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "file", .data = "abcd" });
    const file: File = .{ .path = "file", .size = 3, .sha256 = &@as([64]u8, @splat('0')) };
    try std.testing.expectError(error.WrongSdkFileSize, install_file(std.testing.allocator, io, tmp.dir, tmp.dir, file));
}
