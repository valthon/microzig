const common = @import("common.zig");

const gpio = @import("../gpio.zig");
const hw = @import("../hw.zig");

pub const PIO = enum(u1) {
    pio0 = 0,
    pio1 = 1,

    const PIO_Impl = common.PioImpl(PIO, .RP2040);
    pub fn get_regs(self: PIO) *volatile common.PIO {
        const regs = switch (self) {
            .pio0 => common.PIO0,
            .pio1 => common.PIO1,
        };
        // 50DS §11.7 DBG_CFGINFO: version 0 has the upper bits reserved as zero.
        if (@import("builtin").mode == .debug) @import("std").debug.assert(regs.DBG_CFGINFO.raw >> 28 == 0);
        return regs;
    }

    pub const add_program_at_offset = PIO_Impl.add_program_at_offset;
    pub const remove_program = PIO_Impl.remove_program;
    pub const clear_instruction_memory = PIO_Impl.clear_instruction_memory;
    pub const claim_state_machine = PIO_Impl.claim_state_machine;
    pub const claim_sm_mask = PIO_Impl.claim_sm_mask;
    pub const unclaim = PIO_Impl.unclaim;
    pub const is_claimed = PIO_Impl.is_claimed;
    pub const set_input_sync_bypass_mask = PIO_Impl.set_input_sync_bypass_mask;
    pub const irq_flags = PIO_Impl.irq_flags;
    pub const clear_irq_flags = PIO_Impl.clear_irq_flags;
    pub const force_irq_flags = PIO_Impl.force_irq_flags;
    pub const set_interrupt_enabled = PIO_Impl.set_interrupt_enabled;
    pub const set_interrupt_forced = PIO_Impl.set_interrupt_forced;
    pub const interrupt_status = PIO_Impl.interrupt_status;
    pub const irq_number = PIO_Impl.irq_number;
    pub const sm_dreq = PIO_Impl.sm_dreq;
    pub const set_sm_mask_enabled = PIO_Impl.set_sm_mask_enabled;
    pub const restart_sm_mask = PIO_Impl.restart_sm_mask;
    pub const clkdiv_restart_sm_mask = PIO_Impl.clkdiv_restart_sm_mask;
    pub const enable_sm_mask_in_sync = PIO_Impl.enable_sm_mask_in_sync;
    pub const sm_get_pc = PIO_Impl.sm_get_pc;
    pub const sm_is_exec_stalled = PIO_Impl.sm_is_exec_stalled;
    pub const sm_exec_wait_blocking = PIO_Impl.sm_exec_wait_blocking;
    pub const sm_is_rx_fifo_full = PIO_Impl.sm_is_rx_fifo_full;
    pub const sm_is_tx_fifo_empty = PIO_Impl.sm_is_tx_fifo_empty;
    pub const sm_drain_tx_fifo = PIO_Impl.sm_drain_tx_fifo;
    pub const sm_fdebug = PIO_Impl.sm_fdebug;
    pub const dbg_padout = PIO_Impl.dbg_padout;
    pub const dbg_padoe = PIO_Impl.dbg_padoe;
    pub const dbg_cfginfo = PIO_Impl.dbg_cfginfo;
    pub const sm_set_consecutive_pindirs = PIO_Impl.sm_set_consecutive_pindirs;
    pub const sm_set_pins_with_mask = PIO_Impl.sm_set_pins_with_mask;
    pub const sm_set_pindirs_with_mask = PIO_Impl.sm_set_pindirs_with_mask;
    pub const lock_resources = common.lock_resources;
    pub const unlock_resources = common.unlock_resources;

    pub const get_instruction_memory = PIO_Impl.get_instruction_memory;

    pub fn gpio_init(self: PIO, pin: gpio.Pin) void {
        pin.set_function(switch (self) {
            .pio0 => .pio0,
            .pio1 => .pio1,
        });
    }

    pub const can_add_program_at_offset = PIO_Impl.can_add_program_at_offset;
    pub const find_offset_for_program = PIO_Impl.find_offset_for_program;
    pub const add_program = PIO_Impl.add_program;
    pub const claim_unused_state_machine = PIO_Impl.claim_unused_state_machine;
    pub const set_input_sync_bypass = PIO_Impl.set_input_sync_bypass;
    pub const get_sm_regs = PIO_Impl.get_sm_regs;
    pub const get_irq_regs = PIO_Impl.get_irq_regs;
    pub const sm_set_clkdiv = PIO_Impl.sm_set_clkdiv;
    pub fn get_gpio_base(self: PIO) u32 {
        // There are only 32 GPIOs on rp2040, so the base is always 0
        _ = self;
        return 0;
    }
    pub const sm_set_exec_options = PIO_Impl.sm_set_exec_options;

    pub fn sm_set_shift_options(self: PIO, sm: common.StateMachine, options: common.ShiftOptions(.RP2040)) void {
        const sm_regs = self.get_sm_regs(sm);
        sm_regs.shiftctrl.write(.{
            .AUTOPUSH = @intFromBool(options.autopush),
            .AUTOPULL = @intFromBool(options.autopull),

            .IN_SHIFTDIR = @backingInt(options.in_shiftdir),
            .OUT_SHIFTDIR = @backingInt(options.out_shiftdir),

            .PUSH_THRESH = options.push_threshold,
            .PULL_THRESH = options.pull_threshold,

            .FJOIN_TX = @intFromBool(options.join_tx),
            .FJOIN_RX = @intFromBool(options.join_rx),
        });
    }

    pub const sm_set_pin_mappings = PIO_Impl.sm_set_pin_mappings;
    pub const sm_set_pindir = PIO_Impl.sm_set_pindir;
    pub const sm_set_pin = PIO_Impl.sm_set_pin;
    pub const sm_get_rx_fifo = PIO_Impl.sm_get_rx_fifo;
    pub const sm_is_rx_fifo_empty = PIO_Impl.sm_is_rx_fifo_empty;
    pub const sm_blocking_read = PIO_Impl.sm_blocking_read;
    pub const sm_read = PIO_Impl.sm_read;
    pub const sm_is_tx_fifo_full = PIO_Impl.sm_is_tx_fifo_full;
    pub const sm_get_tx_fifo = PIO_Impl.sm_get_tx_fifo;
    pub const sm_write = PIO_Impl.sm_write;
    pub const sm_blocking_write = PIO_Impl.sm_blocking_write;
    pub const sm_set_enabled = PIO_Impl.sm_set_enabled;
    pub const sm_clear_debug = PIO_Impl.sm_clear_debug;

    /// changing the state of fifos will clear them
    pub fn sm_clear_fifos(self: PIO, sm: common.StateMachine) void {
        const sm_regs = self.get_sm_regs(sm);
        const xor_shiftctrl = hw.xor_alias(&sm_regs.shiftctrl);
        const mask = @TypeOf(common.PIO0.SM0_SHIFTCTRL).underlying_type{
            .FJOIN_TX = 1,
            .FJOIN_RX = 1,

            .AUTOPUSH = 0,
            .AUTOPULL = 0,
            .IN_SHIFTDIR = 0,
            .OUT_SHIFTDIR = 0,
            .PUSH_THRESH = 0,
            .PULL_THRESH = 0,
        };

        xor_shiftctrl.write(mask);
        xor_shiftctrl.write(mask);
    }

    pub const sm_fifo_level = PIO_Impl.sm_fifo_level;
    pub const sm_restart = PIO_Impl.sm_restart;
    pub const sm_clkdiv_restart = PIO_Impl.sm_clkdiv_restart;
    pub const sm_init = PIO_Impl.sm_init;
    pub const sm_exec = PIO_Impl.sm_exec;
    pub const sm_load_and_start_program = PIO_Impl.sm_load_and_start_program;

    pub const sm_exec_set_x = PIO_Impl.sm_exec_set_x;
    pub const sm_exec_set_y = PIO_Impl.sm_exec_set_y;
    pub const sm_exec_set_pindir = PIO_Impl.sm_exec_set_pindir;
    pub const sm_exec_jmp = PIO_Impl.sm_exec_jmp;
};
