export fn _start() linksection(".text.user_entry") callconv(.c) noreturn {
    const data: *volatile u32 = @ptrFromInt(0x1001_0000);
    data.* += 1;
    asm volatile ("ecall" ::: .{ .memory = true });
    if (data.* == 2) {
        const unmapped: *volatile u32 = @ptrFromInt(0x1002_0000);
        unmapped.* = data.*;
    }
    while (true) asm volatile ("nop");
}
