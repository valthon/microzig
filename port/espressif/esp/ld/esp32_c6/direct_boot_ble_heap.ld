/* Claim the same inputs as ble_heap.ld before direct boot's flash wildcards.
 * Their load offsets and RAM addresses advance by the same amount so the
 * startup copy can cover the BLE heap, .ram_text and .data in one pass. */
SECTIONS
{
  /* C6 direct boot maps flash offset zero at 0x42000000.
   * ESP32-C6 TRM v1.2, section 5.3.3.1. */
  .ram.ble_heap.text : AT(ABSOLUTE(microzig_data_load_start) - 0x42000000)
  {
    *(.text.allocator.allocator .text.allocator.do_* .text.allocator.Chunk.* .text.allocator.free_index_for_size*)
    *(.text.interrupt.CriticalSectionMutex.* .text.interrupt.CriticalSection.leave .text.interrupt.enter_critical_section)
    *(.text.mem.Allocator.noRemap)
    /* The shared radio heap (hal/radio/tlsf.zig). */
    *(.text.hal.radio.tlsf.*)
    . = ALIGN(ALIGNOF(.ram.ble_heap.rodata));
  } > IRAM

  .ram.ble_heap.rodata : AT(LOADADDR(.ram.ble_heap.text) + SIZEOF(.ram.ble_heap.text))
  {
    *(.rodata.allocator.vtable .srodata.allocator.vtable)
    *(.rodata.hal.radio.tlsf.* .srodata.hal.radio.tlsf.*)
    /* LLVM merges the allocator's clz lookup table into this constant pool. */
    *(.rodata.cst32)
    . = ALIGN(MAX(16, ALIGNOF(.ram_text)));
  } > IRAM

  _ble_heap_size = SIZEOF(.ram.ble_heap.text) + SIZEOF(.ram.ble_heap.rodata);

  ASSERT(microzig_data_start == ADDR(.ram.ble_heap.text) &&
         ADDR(.ram_text) >= microzig_data_start + _ble_heap_size &&
         LOADADDR(.ram_text) == LOADADDR(.ram.ble_heap.text) + (ADDR(.ram_text) - ABSOLUTE(microzig_data_start)) &&
         ADDR(.data) >= ADDR(.ram_text) + SIZEOF(.ram_text) &&
         LOADADDR(.data) == LOADADDR(.ram.ble_heap.text) + (ADDR(.data) - ABSOLUTE(microzig_data_start)),
         "C6 direct-boot BLE requires the script to reserve _ble_heap_size before .ram_text and .data in the startup copy")
}
