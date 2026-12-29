ENTRY(service_api)
SECTIONS {
    .text 0x22800000 : { *(.text .text.*) }
    .rodata 0x22A00000 : { KEEP(*(.service_api)) *(.rodata .rodata.*) }
    . = 0x22C00000;
    .data : { *(.data .data.*) *(.got .got.*) }
    .bss (NOLOAD) : ALIGN(64) { *(.bss .bss.*) *(COMMON) }
    /DISCARD/ : { *(.ARM.exidx*) *(.ARM.extab*) *(.comment) *(.note*) }
}
