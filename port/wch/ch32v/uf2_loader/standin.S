// emulate.py's stand-in for a loader from before the info record: the loader's own sources with
// this file linked after them. Each instruction here lies after a jump and never runs; together
// they make every page differ from the loader's. The one in .vector follows _start's jump to
// boot and moves everything behind it, the one in .trap follows the trap's loop. emulate.py
// gives the stand-in its older version and removes its record.

// Four bytes, not a compressed nop: a 2-byte shift would end at the first word-aligned object.
.section .vector, "ax", @progbits
.option push
.option norvc
    nop
.option pop

.section .trap, "ax", @progbits
    nop
