.section .vector, "ax", @progbits
.global _start
_start:
    la sp, _stack_top
    // An exception, in the loader or before the image has its own vectors, waits for the watchdog.
    la t0, trap
    csrw mtvec, t0
    j boot
// Sizes for emulate.py's fill test, which counts every byte outside a symbol as fill.
.size _start, . - _start

// Aligned to 1 KiB by loader.ld: the QingKe V3 core ignores mtvec bits 9 to 2, and the
// V4 Processor Manual does not say whether this one does.
.section .trap, "ax", @progbits
trap:
    j trap
.size trap, . - trap
