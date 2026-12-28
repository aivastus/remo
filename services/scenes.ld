ENTRY(service_api)
SECTIONS {
    .text 0x15c00000 : { *(.text .text.*) }
    .rodata 0x15e00000 : { KEEP(*(.service_api)) *(.rodata .rodata.*) }
    . = 0x16000000;
    .data : { *(.data .data.*) *(.got .got.*) }
    .bss (NOLOAD) : ALIGN(64) { *(.bss .bss.*) *(COMMON) }
    /DISCARD/ : { *(.ARM.exidx*) *(.ARM.extab*) *(.comment) *(.note*) }
}
