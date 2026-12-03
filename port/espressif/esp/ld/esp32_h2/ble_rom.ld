/* H2 BLE images take these runtime routines from ROM, as C6 images and IDF do, so the BLE
 * callbacks in RAM never call compiler-rt's copies in flash. */

/* ESP-IDF v6.1.1 components/esp_rom/esp32h2/ld/esp32h2.rom.libgcc.ld. */
__divdi3 = 0x400008a0;
__moddi3 = 0x40000928;
__udivdi3 = 0x40000998;
__udivmoddi4 = 0x4000099c;
__umoddi3 = 0x400009a8;

/* ESP-IDF v6.1.1 components/esp_rom/esp32h2/ld/esp32h2.rom.libc.ld. */
memset = 0x400004a0;
