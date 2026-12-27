ENTRY(_rapp_entry)

SECTIONS
{
    . = 0x00000000;

    .rapp_header : {
        KEEP(*(.rapp_header))
        . = 0x40;
    }

    .text : {
        KEEP(*(.text.entry))
        *(.text .text.*)
    }

    .rodata : ALIGN(16) {
        *(.rodata .rodata.*)
    }

    .data : ALIGN(16) {
        *(.data .data.*)
    }

    /DISCARD/ : {
        *(.ARM.exidx*)
        *(.ARM.extab*)
        *(.comment)
        *(.note*)
        *(.eh_frame*)
    }
}
