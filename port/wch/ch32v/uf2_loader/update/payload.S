// The loader the updater installs: its 8 KiB binary, from the same build. The build writes its
// CRC32 into update_payload.h, beside it.

.section .rodata.update_payload, "a", @progbits
.balign 4
.global update_payload
.global update_payload_end
update_payload:
    .incbin "update_payload.bin"
update_payload_end:
