/* Only portable 802.15.4 image-boot targets include this script. LLVM emits
 * jump tables and anonymous constants outside their functions' IRAM sections.
 * Keep this image's constants resident, including compiler-generated tables.
 * The app descriptor remains in its ordinary flash-mapped segment. */
SECTIONS
{
  .ram.ieee802154.const : ALIGN(16)
  {
    *(.rodata* .srodata*)
  } > IRAM
}

SECTIONS
{
  .ram.ieee802154.helpers : ALIGN(16)
  {
    *(.text.hal.radio.ieee802154.header.*)
    *(.text.hal.radio.ieee802154.security.Auxiliary.*)
    *(.text.hal.radio.ieee802154.security.KeyId.*)
    *(.text.hal.radio.ieee802154.security.mic_len*)
    *(.text.hal.radio.ieee802154.portable_events.*)
    *(.text.hal.radio.ieee802154_frame.power_index*)
    *(.text.hal.systimer.Unit.read*)
    *(.text.hal.systimer.Alarm.*)
    *(.text.hal.rtos.DoublyLinkedList.* .text.hal.rtos.ReadyPriorityQueue* .text.hal.rtos.ReadyTaskConstraint.*)
    /* Debug emits out-of-line queue and tick helpers from the standard library. */
    *(.text.enums.EnumArray?hal.rtos.Priority* .text.enums.EnumSet?hal.rtos.Priority* .text.enums.EnumIndexer?hal.rtos.Priority*)
    *(.text.bit_set.Integer* .text.mem.swap* .text.debug.assert*)
    *(.text.__zig_is_named_enum_value_*hal.rtos.ReadyTaskConstraint*
      .text.__zig_is_named_enum_value_*hal.radio.ieee802154.portable_core.*
      .text.__zig_is_named_enum_value_*base.IEEE802154_Radio.Event*
      .text.__zig_is_named_enum_value_interrupt_encoding.Interrupt*)
    *(.text.hal.system.esp32_c6.CPU_Interrupt.* .text.hal.system.esp32_h2.CPU_Interrupt.*)
    *(.text.esp_riscv.interrupt.* .text.esp_riscv.esp32_c6.* .text.esp_riscv.esp32_h2.*)
    *(.text.interrupt_encoding.interrupt_from_map_bits*)
    *(.text.mem.eql* .text.mem.sliceAsBytes* .text.lang.returnError*)
    *(.text.memcpy .text.memmove .text.memset)
    *(.text.compiler_rt.memcpy.* .text.compiler_rt.memmove.*
      .text.compiler_rt.fastMemset* .text.compiler_rt.smallMemset*)
  } > IRAM
}

__esp154_portable_iram = 1;
