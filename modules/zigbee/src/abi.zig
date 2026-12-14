pub const Frame = extern struct {
    psdu: [*]u8,
    length: u8,
    channel: u8,
    info: extern union {
        tx: extern struct {
            timestamp: u64,
            max_frame_retries: u8,
            max_csma_backoffs: u8,
            max_csma_be: u8,
            min_csma_be: u8,
        },
        rx: extern struct {
            timestamp: u64,
            rssi: i8,
            lqi: u8,
            // The SDK's bool bitfield occupies the low bit of this byte.
            flags: u8,
        },
    },
};

comptime {
    const info_offset = if (@sizeOf(usize) == 4) 8 else 16;
    if (@offsetOf(Frame, "info") != info_offset or @sizeOf(Frame) != info_offset + 16 or @alignOf(Frame) != 8)
        @compileError("Zigbee radio frame ABI mismatch");
}
