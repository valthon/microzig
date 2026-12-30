// The page-0 stub: it keeps the board starting into the updater while pages 1 to 31 change.
// Carried as data and programmed to page 0, where the core starts at its alias, address 0
// (CH32FV2x_V3xRM §1.3); it uses absolute addresses only, so it runs wherever it lies.

.option norelax
.option norvc

.section .rodata.update_stub, "a", @progbits
.balign 4
.global update_stub
update_stub:
    lui sp, %hi(_stack_top)
    addi sp, sp, %lo(_stack_top)
    lui t0, %hi(update_trap)
    addi t0, t0, %lo(update_trap)
    csrw mtvec, t0
    lui t0, %hi(update_resume)
    addi t0, t0, %lo(update_resume)
    jr t0
    // The rest of the page reads as erased flash (RM §32.5.7).
    .fill (256 - (. - update_stub)) / 4, 4, 0xe339e339
