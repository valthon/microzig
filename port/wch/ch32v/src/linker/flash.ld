ch32v_flash_base = 0x08000000;
ch32v_r0wait_end = ch32v_flash_base + ch32v_r0wait_size;
/* Stock targets link in the zero-based boot alias. Convert it to the
 * controller's physical address space without shifting the chip boundary. */
ch32v_flash_alias_bias = ORIGIN(flash0) < ch32v_flash_base ? ch32v_flash_base : 0;

SECTIONS
{
  .flash_start : {
    KEEP(*(microzig_flash_start))
  } > flash0

  .text : {
    KEEP(*(.ch32v_flash_requirement))
    *(.ch32v_flash_near_probe)
    /* The USBD path, first in zero-wait flash ("Merged-stage code placement"
     * in docs/design/usb-device.md). The patterns name the files the path
     * reaches; the post-link check, not this list, decides what must be
     * here. A change is reviewed against that section. */
    ch32v_usbd_placed_start = .;
    *(.text.irq_share.* .text.usbd.* .text.usb_detach.* .text.extend.* .text.gpio.*)
    *(.text.clocks.* .text.time.* .text.systick_deadline.*)
    *(.text.can.* .text.can_protocol.*)
    *(.text.core.usb.* .text.interrupt.* .text.compiler_rt.*)
    *(.ch32v_usbd_path .ch32v_usbd_path.*)
    ch32v_usbd_placed_end = .;
    *(.text .text.* .init .fini .plt)
    *(.srodata*)
    *(.rodata*)
    /* The USBD placement check's roots: nothing references these words, so
     * --gc-sections would drop them, and an orphan section could land among
     * the RAM sections and change the binary's layout. */
    KEEP(*(.ch32v_r0wait_roots))
  } > flash0

  /* Nothing unwinds from DWARF CFI on this target, so the tables only cost
   * flash, as in the CH32H scripts. */
  /DISCARD/ : { *(.eh_frame*) }

  /* Keep flash VMA sections before the RAM VMA section, including when
   * .data has no contents. Zig objcopy emits binaries in this order. */
  .ch32v_flash_probe (DEFINED(ch32v_flash_bench_allow_past_r0wait) ? MAX(ch32v_r0wait_end - ch32v_flash_alias_bias, .) : .) : {
    *(.ch32v_flash_probe)
    /* Startup copies .data with word loads from its load address. */
    . = ALIGN(4);
  } > flash0

  .data : {
    . = ALIGN(4);
    microzig_data_start = .;
    *(.sdata*)
    *(.data*)
    /* Code placed in SRAM, copied with .data at startup, as the generated
     * script does for executable RAM (WCH EVT Link.ld maps RAM as xrw). */
    KEEP(*(.ram_text .ram_text.*))
    /* Keep a real flash LMA segment even with no initialized globals.
     * Otherwise Zig objcopy can treat the empty RAM section as binary data. */
    LONG(0)
    . = ALIGN(4);
    microzig_data_end = .;
  } > ram0 AT> flash0

  /* Collect any executable input not matched above, including custom
   * sections. It follows .data so the .ram_text rule there wins; its
   * load address follows the .data image. */
  .other_exec : {
    INPUT_SECTION_FLAGS (SHF_EXECINSTR) *(*)
    /* Never empty: Zig objcopy assigns sections to LOAD segments by file
     * offset, and an empty section here shares its offset with the .bss
     * segment, whose RAM address then sets the binary's length. */
    LONG(0)
  } > flash0
  ch32v_executable_end = ADDR(.other_exec) + SIZEOF(.other_exec) + ch32v_flash_alias_bias;

  .bss (NOLOAD) : {
    . = ALIGN(4);
    microzig_bss_start = .;
    *(.sbss*)
    *(.bss*)
    . = ALIGN(4);
    microzig_bss_end = .;
  } > ram0

  .heap (NOLOAD) : {
    microzig_heap_start = .;
    . = ORIGIN(ram0) + LENGTH(ram0);
    microzig_heap_end = .;
  } > ram0

  microzig_data_load_start = LOADADDR(.data);
  microzig_stack_free_start_0 = microzig_heap_start;
  microzig_stack_free_end_0 = ORIGIN(ram0) + LENGTH(ram0);
  PROVIDE(__global_pointer$ = microzig_data_start + 0x800);

  microzig_flash_end = MAX(LOADADDR(.data) + SIZEOF(.data), ADDR(.other_exec) + SIZEOF(.other_exec));
  ch32v_flash_image_end = microzig_flash_end + ch32v_flash_alias_bias;
}

ASSERT(LOADADDR(.data) % 4 == 0, "CH32V: .data load address must be word aligned for the startup copy");
ASSERT(!DEFINED(ch32v_flash_driver_linked) || DEFINED(ch32v_flash_bench_allow_past_r0wait) ||
       (ch32v_executable_end <= ch32v_r0wait_end &&
        ch32v_flash_image_end <= ch32v_r0wait_end),
       "CH32V flash driver requires the whole image to fit in R0WAIT")
/* Compared in the physical address space, as above; the flash bench opt-out
 * does not exempt it. */
ASSERT(!DEFINED(ch32v_usbd_roots) ||
       ch32v_usbd_placed_end + ch32v_flash_alias_bias <= ch32v_r0wait_end,
       "CH32V USBD path requires the placed group to end inside R0WAIT")
