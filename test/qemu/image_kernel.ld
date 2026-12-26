/* The test kernel links at the base of the page pool of QEMU virt. The first
   fit of Weir puts it there, so it needs no relocation. */
OUTPUT_ARCH(riscv)
ENTRY(_start)

SECTIONS
{
    . = 0x84000000;
    __image_start = .;
    .head : { KEEP(*(.head)) }
    .text : { *(.text .text.*) }
    .rodata : { *(.rodata .rodata.* .srodata .srodata.*) }
    .data : { *(.data .data.* .sdata .sdata.*) }
    .bss (NOLOAD) : {
        *(.bss .bss.* .sbss .sbss.*)
        . = ALIGN(16);
        . += 0x4000;
        __image_stack_top = .;
    }
    . = ALIGN(4096);
    __image_end = .;
    __image_size = __image_end - __image_start;
    /DISCARD/ : { *(.eh_frame .eh_frame_hdr .comment .note .note.*) }
}
