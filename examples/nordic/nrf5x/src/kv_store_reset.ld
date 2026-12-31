
SECTIONS {
  /* The bootloader reads the word at offset 0x200 of the application (kv_store_reset_guard.zig). */
  .single_tap :
  {
    . = ALIGN(0x200);
    KEEP(*(.single_tap))
  } > flash0

  ASSERT(ADDR(.single_tap) + SIZEOF(.single_tap) == ORIGIN(flash0) + 0x204,
         "The single-tap word must be at offset 0x200 of the application")
}
INSERT AFTER .flash_start;
