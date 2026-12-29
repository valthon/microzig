ENTRY(_start)

MEMORY
{
    FLASH (rx) : ORIGIN = 0x00000000, LENGTH = 8K
    RAM (rw) : ORIGIN = 0x20000000, LENGTH = 10K
}

/* info.h INFO_ADDRESS: the last 32 bytes of the loader. */
INFO_ADDRESS = 0x1FE0;

SECTIONS
{
    /*
     * One output section covers the whole 8 KiB, so that every byte no input section covers
     * is filled, and the ELF, its binary and the updater's payload hold the same bytes.
     * The fill is erased flash: LLD writes a FILL value most significant byte first, so
     * 0x39e339e3 gives the bytes 39 e3 39 e3, which erased flash holds (0x39 at even, 0xe3 at
     * odd addresses, CH32FV2x_V3xRM §32.5.7) and which read as the word 0xe339e339.
     * FILL(0xe339e339) would write e3 39 e3 39. LLD starts the pattern again at each gap, so
     * a gap after an input section that ends on an odd address would start with 0x39 there:
     * every input section ends on an even address. Code comes in 2-byte units, and usb.c pads
     * its text files to an even size.
     */
    .text : {
        FILL(0x39e339e3)
        KEEP(*(.vector))
        *(.rodata .rodata.* .srodata .srodata.*)
        *(.text .text.*)
        . = ALIGN(1024);
        KEEP(*(.trap))
        _code_end = .;
        . = INFO_ADDRESS;
        KEEP(*(.info))
        . = LENGTH(FLASH);
    } > FLASH

    .data : { *(.data .data.* .sdata .sdata.*) } > RAM AT> FLASH

    .bss (NOLOAD) : { *(.bss .bss.* .sbss .sbss.* COMMON) } > RAM

    _stack_top = ORIGIN(RAM) + LENGTH(RAM);

    /DISCARD/ : { *(.eh_frame .eh_frame_hdr .comment .riscv.attributes) }

    /* USBD registers and packet memory */
    R16_USBD_EPR = 0x40005C00;
    R16_USBD_CNTR = 0x40005C40;
    R16_USBD_ISTR = 0x40005C44;
    R16_USBD_DADDR = 0x40005C4C;
    USB_DESCS = 0x40006000;
    USB_EP0_OUT = 0x40006020;
    USB_EP0_IN = 0x40006030;
    USB_EP1_OUT = 0x40006040;
    USB_EP1_IN = 0x400060c0;
}

/* The loader copies no initialized data, and zeroes its state itself. */
ASSERT(SIZEOF(.data) == 0, "the loader must not have initialized data")
ASSERT(_code_end <= INFO_ADDRESS, "the loader's code runs into its info record")
ASSERT(SIZEOF(.text) == LENGTH(FLASH), "the loader must fill its 8 KiB")
