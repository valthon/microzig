/* Included before the image-boot script's flash wildcards by with_ble. */
SECTIONS
{
  .ram.ble_heap.text : ALIGN(4)
  {
    *(.text.allocator.allocator .text.allocator.do_* .text.allocator.Chunk.* .text.allocator.free_index_for_size*)
    *(.text.interrupt.CriticalSectionMutex.* .text.interrupt.CriticalSection.leave .text.interrupt.enter_critical_section)
    *(.text.mem.Allocator.noRemap)
    /* The shared radio heap (hal/radio/tlsf.zig). */
    *(.text.hal.radio.tlsf.*)
  } > IRAM

  .ram.ble_heap.rodata : ALIGN(4)
  {
    *(.rodata.allocator.vtable .srodata.allocator.vtable)
    *(.rodata.hal.radio.tlsf.* .srodata.hal.radio.tlsf.*)
    /* LLVM merges the allocator's clz lookup table into this constant pool. */
    *(.rodata.cst32)
  } > IRAM
}
