SECTIONS {
  .bootmeta :
  {
    __bootmeta_start__ = .;
    KEEP(*(.bootmeta))
    __bootmeta_end__ = .;
  } > flash0

  .powman_persistent (NOLOAD) :
  {
    __powman_persistent_start__ = .;
    KEEP(*(.powman_persistent .powman_persistent.*))
    __powman_persistent_end__ = .;
  } > ram1

  ASSERT(__powman_persistent_start__ >= 0x20000000 &&
         __powman_persistent_end__ <= 0x20040000,
         "Fixture data must remain Secure; this fixture never enters POWMAN")
}
INSERT AFTER .flash_start;
