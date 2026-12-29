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

    /* Page-align writable data so PL2 Stage-2 can enforce strict split W^X
       (RX code+rodata pages, RW+XN data/bss/stack pages, RX exit trampoline). */
    . = ALIGN(4096);
    .data : ALIGN(4096) {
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
