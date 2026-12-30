// The updater's entries and trap; update.ld places them. docs/design/ch32v203-uf2-loader-update.md,
// Invariants, has why each lies where it does.

.option norelax

// The image's first page, which finish and refuse erase, holds nothing but this jump.
.section .update_start, "ax", @progbits
.global update_start
update_start:
    j start

// At 0x00002100: where the stub in page 0 jumps after any reset.
.section .update_resume, "ax", @progbits
.global update_resume
update_resume:
    la sp, _stack_top
    la t0, update_trap
    csrw mtvec, t0
    // No IWDG runs yet: a stop resets once the flash controller is idle.
    la t0, update_guarded
    sw zero, 0(t0)
    la t0, flash_launched
    sb zero, 0(t0)
    li a0, 1                // UPDATE_RESUME
    j update_main

// From a loader. Its mtvec points into a page that the update rewrites.
start:
    la sp, _stack_top
    la t0, update_trap
    csrw mtvec, t0
    // The loader starts no image without the IWDG.
    la t0, update_guarded
    li t1, 1
    sw t1, 0(t0)
    la t0, flash_launched
    sb zero, 0(t0)
    li a0, 0                // UPDATE_START
    j update_main

// Aligned to 1 KiB by update.ld, for the reason startup.S gives for the loader's trap.
// A stop: wait for the IWDG where it runs, else a software reset (PFIC_CFGR SYSRESET,
// CH32FV2x_V3xRM §9.5.2.10) once the flash controller is idle. That is flash_reset without a
// stack: the trap entry has turned interrupts off, and the same bound counts in one register,
// which tests.zig checks it fits.
.section .update_trap, "ax", @progbits
.global update_trap
update_trap:
    la t0, update_guarded
    lw t0, 0(t0)
    bnez t0, 3f
    la t0, flash_reset_kilopolls
    lw t0, 0(t0)
    slli t0, t0, 10
    la t1, flash_launched
    lbu t1, 0(t1)
    li t2, 0x4002200c       // FLASH_STATR
1:
    beqz t0, 2f
    addi t0, t0, -1
    lw t3, 0(t2)
    andi t4, t3, 3          // BSY, WRBSY (RM §32.4.3)
    bnez t4, 1b
    beqz t1, 2f
    andi t4, t3, 0x30       // EOP, WRPRTERR: the launched command has ended
    beqz t4, 1b
2:
    li t0, 0xbeef0080
    li t1, 0xe000e048
    sw t0, 0(t1)
3:
    j 3b
