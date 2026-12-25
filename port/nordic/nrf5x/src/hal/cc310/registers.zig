const microzig = @import("microzig");

pub const Reg = enum {
    enable,
    host_signature,
    imr,
    icr,
    irr,
    rng_icr,
    rng_clock,
    rng_reset,
    sample_cnt,
    noise_source,
    rng_isr,
    trng_config,
    trng_debug,
    ehr_data,
    pka_clock,
    hash_clock,
    dma_clock,
    pka_reset,
    pka_done,
    memory_map,
    pka_length,
    pka_special,
    pka_pipe,
    opcode,
    sram_waddr,
    sram_wdata,
    sram_raddr,
    sram_rdata,
    hash_reset,
    hash_h,
    hash_init_state,
    hash_mode,
    hash_pad,
    hash_pad_auto,
    hash_endian,
    hash_len_lo,
    hash_len_hi,
    hash_busy,
    crypto_mode,
    din_source,
    din_size,
    din_reset,
    din_fifo_reset,
};

/// Register index is zero for scalar registers. The host backend uses the same
/// register names to record transactions without mapping peripheral addresses.
pub const Hardware = struct {
    const regs = microzig.chip.peripherals;
    const counter = microzig.cpu.dwt_cycle_counter;

    // Shared by the default driver and every wait-bound variant.
    pub var in_call = false;
    pub var trng_state: @import("trng.zig").State = .{};
    pub const Absolute = microzig.drivers.time.Absolute;

    pub fn now() Absolute {
        return microzig.hal.time.get_time_since_boot();
    }

    inline fn reg(comptime name: Reg, index: usize) switch (name) {
        .enable => @TypeOf(&regs.CRYPTOCELL.ENABLE),
        .host_signature => @TypeOf(&regs.CC_HOST_RGF.HOST_SIGNATURE),
        .imr => @TypeOf(&regs.CC_HOST_RGF.IMR),
        .icr => @TypeOf(&regs.CC_HOST_RGF.ICR),
        .irr => @TypeOf(&regs.CC_HOST_RGF.IRR),
        .rng_icr => @TypeOf(&regs.CC_RNG.RNG_ICR),
        .rng_clock => @TypeOf(&regs.CC_RNG.RNG_CLK),
        .rng_reset => @TypeOf(&regs.CC_RNG.RNG_SW_RESET),
        .sample_cnt => @TypeOf(&regs.CC_RNG.SAMPLE_CNT),
        .noise_source => @TypeOf(&regs.CC_RNG.NOISE_SOURCE),
        .rng_isr => @TypeOf(&regs.CC_RNG.RNG_ISR),
        .trng_config => @TypeOf(&regs.CC_RNG.TRNG_CONFIG),
        .trng_debug => @TypeOf(&regs.CC_RNG.TRNG_DEBUG),
        .ehr_data => @TypeOf(&regs.CC_RNG.EHR_DATA[0]),
        .pka_clock => @TypeOf(&regs.CC_MISC.PKA_CLK),
        .hash_clock => @TypeOf(&regs.CC_MISC.HASH_CLK),
        .dma_clock => @TypeOf(&regs.CC_MISC.DMA_CLK),
        .pka_reset => @TypeOf(&regs.CC_PKA.PKA_SW_RESET),
        .pka_done => @TypeOf(&regs.CC_PKA.PKA_DONE),
        .memory_map => @TypeOf(&regs.CC_PKA.MEMORY_MAP[0]),
        .pka_length => @TypeOf(&regs.CC_PKA.PKA_L[0]),
        .pka_special => @TypeOf(&regs.CC_PKA.N_NP_T0_T1_ADDR),
        .pka_pipe => @TypeOf(&regs.CC_PKA.PKA_PIPE),
        .opcode => @TypeOf(&regs.CC_PKA.OPCODE),
        .sram_waddr => @TypeOf(&regs.CC_PKA.PKA_SRAM_WADDR),
        .sram_wdata => @TypeOf(&regs.CC_PKA.PKA_SRAM_WDATA),
        .sram_raddr => @TypeOf(&regs.CC_PKA.PKA_SRAM_RADDR),
        .sram_rdata => @TypeOf(&regs.CC_PKA.PKA_SRAM_RDATA),
        .hash_reset => @TypeOf(&regs.CC_HASH.HASH_SW_RESET),
        .hash_h => @TypeOf(&regs.CC_HASH.HASH_H[0]),
        .hash_init_state => @TypeOf(&regs.CC_HASH.HASH_INIT_STATE),
        .hash_mode => @TypeOf(&regs.CC_HASH.HASH_CONTROL),
        .hash_pad => @TypeOf(&regs.CC_HASH.HASH_PAD),
        .hash_pad_auto => @TypeOf(&regs.CC_HASH.HASH_PAD_AUTO),
        .hash_endian => @TypeOf(&regs.CC_HASH.HASH_ENDIANNESS),
        .hash_len_lo => @TypeOf(&regs.CC_HASH.HASH_CUR_LEN_0),
        .hash_len_hi => @TypeOf(&regs.CC_HASH.HASH_CUR_LEN_1),
        .hash_busy => @TypeOf(&regs.CC_CTL.HASH_BUSY),
        .crypto_mode => @TypeOf(&regs.CC_CTL.CRYPTO_CTL),
        .din_source => @TypeOf(&regs.CC_DIN.SRC_MEM_ADDR),
        .din_size => @TypeOf(&regs.CC_DIN.SRC_MEM_SIZE),
        .din_reset => @TypeOf(&regs.CC_DIN.DIN_SW_RESET),
        .din_fifo_reset => @TypeOf(&regs.CC_DIN.DIN_FIFO_RESET),
    } {
        return switch (name) {
            .enable => &regs.CRYPTOCELL.ENABLE,
            .host_signature => &regs.CC_HOST_RGF.HOST_SIGNATURE,
            .imr => &regs.CC_HOST_RGF.IMR,
            .icr => &regs.CC_HOST_RGF.ICR,
            .irr => &regs.CC_HOST_RGF.IRR,
            .rng_icr => &regs.CC_RNG.RNG_ICR,
            .rng_clock => &regs.CC_RNG.RNG_CLK,
            .rng_reset => &regs.CC_RNG.RNG_SW_RESET,
            .sample_cnt => &regs.CC_RNG.SAMPLE_CNT,
            .noise_source => &regs.CC_RNG.NOISE_SOURCE,
            .rng_isr => &regs.CC_RNG.RNG_ISR,
            .trng_config => &regs.CC_RNG.TRNG_CONFIG,
            .trng_debug => &regs.CC_RNG.TRNG_DEBUG,
            .ehr_data => &regs.CC_RNG.EHR_DATA[index],
            .pka_clock => &regs.CC_MISC.PKA_CLK,
            .hash_clock => &regs.CC_MISC.HASH_CLK,
            .dma_clock => &regs.CC_MISC.DMA_CLK,
            .pka_reset => &regs.CC_PKA.PKA_SW_RESET,
            .pka_done => &regs.CC_PKA.PKA_DONE,
            .memory_map => &regs.CC_PKA.MEMORY_MAP[index],
            .pka_length => &regs.CC_PKA.PKA_L[index],
            .pka_special => &regs.CC_PKA.N_NP_T0_T1_ADDR,
            .pka_pipe => &regs.CC_PKA.PKA_PIPE,
            .opcode => &regs.CC_PKA.OPCODE,
            .sram_waddr => &regs.CC_PKA.PKA_SRAM_WADDR,
            .sram_wdata => &regs.CC_PKA.PKA_SRAM_WDATA,
            .sram_raddr => &regs.CC_PKA.PKA_SRAM_RADDR,
            .sram_rdata => &regs.CC_PKA.PKA_SRAM_RDATA,
            .hash_reset => &regs.CC_HASH.HASH_SW_RESET,
            .hash_h => &regs.CC_HASH.HASH_H[index],
            .hash_init_state => &regs.CC_HASH.HASH_INIT_STATE,
            .hash_mode => &regs.CC_HASH.HASH_CONTROL,
            .hash_pad => &regs.CC_HASH.HASH_PAD,
            .hash_pad_auto => &regs.CC_HASH.HASH_PAD_AUTO,
            .hash_endian => &regs.CC_HASH.HASH_ENDIANNESS,
            .hash_len_lo => &regs.CC_HASH.HASH_CUR_LEN_0,
            .hash_len_hi => &regs.CC_HASH.HASH_CUR_LEN_1,
            .hash_busy => &regs.CC_CTL.HASH_BUSY,
            .crypto_mode => &regs.CC_CTL.CRYPTO_CTL,
            .din_source => &regs.CC_DIN.SRC_MEM_ADDR,
            .din_size => &regs.CC_DIN.SRC_MEM_SIZE,
            .din_reset => &regs.CC_DIN.DIN_SW_RESET,
            .din_fifo_reset => &regs.CC_DIN.DIN_FIFO_RESET,
        };
    }

    pub inline fn read(comptime name: Reg, index: usize) u32 {
        return reg(name, index).raw;
    }

    pub inline fn write(comptime name: Reg, index: usize, value: u32) void {
        reg(name, index).write_raw(value);
    }

    pub fn thread_mode() bool {
        const ipsr = asm volatile ("mrs %[value], ipsr"
            : [value] "=r" (-> u32),
        );
        return ipsr == 0;
    }

    pub fn enable_cycles() bool {
        counter.enable() catch return false;
        return true;
    }

    pub fn cycles() u32 {
        return counter.read();
    }

    pub inline fn dma_source(staging: *align(4) const [64]u8) u32 {
        asm volatile ("dmb" ::: .{ .memory = true });
        return @intFromPtr(staging);
    }

    pub inline fn reset_delay() void {
        asm volatile ("nop\n\tnop\n\tnop\n\tnop");
    }
};
