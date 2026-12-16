# esp image

Esp image creator for your build.zig.

## Example
```zig
const esp_image = @import("esp_image");

pub fn build(b: *Build) void {
    // ...

    const esp_image_dep = b.dependency("esp_image", .{});
    const image_file = esp_image.from_elf(esp_image_dep, elf_file, .{
        .chip_id = .esp32_c3,
        .app_partition_size = 1024 * 1024,
    });

    b.addInstallFile(image_file, "test.bin");
}
```

Set `app_partition_size` to the capacity in bytes of the destination app slot.
The converter checks the packaged image, including segment padding, checksum
and digest, before creating the output, and fails if the image does not fit.
The ESP port's image-boot targets package for the factory slot of ESP-IDF's
single-app partition table (`default_app_partition_size` in the port's
`build.zig`). For a custom layout, derive the target with the port's
`with_app_partition_size(target, size)`, which sets this option. The ESP
examples take the same size as `-Dapp_partition_size`.
