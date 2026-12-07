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
and digest, before creating the output. The ESP port targets use the ESP-IDF
single-factory partition layout by default. A custom layout should supply its
app slot size in the ESP binary format options.
