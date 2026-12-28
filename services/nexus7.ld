ENTRY(service_api)
SECTIONS {
    .text 0x0e200000 : { *(.text .text.*) }
    .rodata 0x0e600000 : { KEEP(*(.service_api)) *(.rodata .rodata.*) }
    . = 0x0ea00000;
    .data : { *(.data .data.*) *(.got .got.*) }
    .bss (NOLOAD) : ALIGN(64) { *(.bss .bss.*) *(COMMON) }
    /DISCARD/ : { *(.ARM.exidx*) *(.ARM.extab*) *(.comment) *(.note*) }
}
