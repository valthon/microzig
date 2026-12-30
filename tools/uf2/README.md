# uf2

USB Flashing Format (UF2) for your build.zig

This package is for assembling uf2 files from ELF binaries. This format is used for flashing a microcontroller over a mass storage interface, such as the Pi Pico.

See https://github.com/microsoft/uf2#file-containers for how we're going to embed file source into the format.

# Usage

As a library: checkout [example.zig](src/example.zig).

elf2uf2 in build.zig:

```zig
const uf2 = @import("uf2");

pub fn build(b: *Build) void {
    // ...
    const uf2_dep = b.dependency("uf2", .{});

    const uf2_file = uf2.from_elf(uf2_dep, elf_file, .{ .family_id = .RP2040 });
    _ = b.addInstallFile(uf2_file, "bin/test.uf2");
}

```

Execute elf2uf2 manually:

```zig
pub fn build(b: *Build) void {
    // ...

    const uf2_dep = b.dependency("uf2", .{});

    const elf2uf2_run = b.addRunArtifact(uf2_dep.artifact("elf2uf2"));

    // family id
    elf2uf2_run.addArgs(&.{"--family-id", "RP2040"});

    // elf file
    elf2uf2_run.addArg("--elf-path");
    elf2uf2_run.addArtifactArg(exe);

    // output file
    const uf2_file = elf2uf2_run.addPrefixedOutputFileArg("--output-path", "test.uf2");
    _ = b.addInstallFile(uf2_file, "bin/test.uf2");
}
```

# Load a UF2 file onto a board

`uf2-upload` copies a file to the USB drive that a board's loader shows, on Linux, macOS and Windows. It is for
the RP2040 and RP2350, for boards with Adafruit's UF2 bootloaders, such as those with an nRF52840 or SAMD21, and for the
[CH32V203 loader](../../port/wch/ch32v/uf2_loader/README.md). Bring the board into its loader, then run this in this
directory:

```sh
zig build upload -- path/to/firmware.uf2
```

To load your own firmware from your own `build.zig`, add a step. `zig build upload` then builds and loads it:

```zig
const upload_step = b.step("upload", "Load the firmware onto a board");
upload_step.dependOn(&mb.add_upload(fw).step);
```

Options follow after `--` in both cases:

| Option | Effect |
| --- | --- |
| `--drive <path>` | loads the board with this drive, such as `E:` or `/media/me/RPI-RP2` |
| `--port <port>` | first brings the running board into its loader: opens its serial port at 1200 baud and closes it, which the image must support |

On Linux the drive must be mounted, as desktops do on their own.

## Which board it loads

The tool compares the family IDs in the file with the chip that `INFO_UF2.TXT` on each drive names. It knows the
RP2040, RP2350, nRF52833, nRF52840, SAMD21, SAMD51 and CH32V203; any other board needs `--drive`. It waits up to
a minute for a board that takes the file. If several do, or none is known to, it lists the drives and
loads nothing: choose one with `--drive`. With `--port`, only a drive that appears after
the request counts. The tool cannot tell whether it is the board that had the port, so bring no other board into its
loader meanwhile.

## When an upload has worked

A loader resets the board once it has the last block, often before the system has written the file's directory entry.
The system then reports an error for a good copy. The tool therefore writes and syncs everything up to
the last block for this board first, where each error is a real one. After the last block, the upload has worked if the drive goes away.

If a drive or port does not answer for half a minute, the tool names it and ends. A copy gets more time by its size. The system may
hold the ended program until that device is unplugged. The tool reads every drive that can be a loader's, so one that
hangs stops it; with `--drive` it reads only that one.

Adafruit's loaders for the SAMD21 and SAMD51 before
[v4.0.0](https://github.com/adafruit/uf2-samdx1/releases/tag/v4.0.0) can stop answering when the system sends the drive a
command that they do not know. Update such a loader, or press reset and retry.

## Windows

Windows remembers what it wrote to a drive's directory, but a loader does not keep it. After a while Windows can
find the directory corrupted and refuse to create a file whose name takes one directory entry. The tool uses a name that takes several.
If Windows still refuses, the tool says so. Eject the drive or unplug the board, then bring the board into its loader again:
Windows then reads the directory anew. The tool cannot do this itself, because it takes administrator rights.
