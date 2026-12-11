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
