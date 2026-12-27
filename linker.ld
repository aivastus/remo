ENTRY(_start)

SECTIONS
{
    /* Raspberry Pi 32-bit kernel load address */
    . = 0x00008000;
    __kernel_start = .;

    .text : {
        KEEP(*(.text.boot))
        *(.text .text.*)
    }

    .rodata : ALIGN(16) {
        *(.rodata .rodata.*)
    }

    .data : ALIGN(16) {
        *(.data .data.*)
    }

    .bss (NOLOAD) : ALIGN(16) {
        __bss_start = .;
        *(.bss .bss.*)
        *(COMMON)
        . = ALIGN(16);
        __bss_end = .;
    }

    /* 16KB-aligned L1 MMU translation table */
    .mmu_table (NOLOAD) : ALIGN(16384) {
        __mmu_table_start = .;
        *(.mmu_table .mmu_table.*)
        . = ALIGN(16384);
        __mmu_table_end = .;
    }

    /* 1MB-aligned uncached DMA/Mailbox memory section */
    .dma_uncached (NOLOAD) : ALIGN(0x00100000) {
        __dma_start = .;
        *(.dma_uncached .dma_uncached.*)
        . = ALIGN(0x00100000);
        __dma_end = .;
    }

    /* 256KB kernel stack */
    .stack (NOLOAD) : ALIGN(16) {
        __stack_bottom = .;
        . += 0x00040000;
        __stack_top = .;
    }

    __kernel_end = .;

    /DISCARD/ : {
        *(.ARM.exidx*)
        *(.ARM.extab*)
        *(.comment)
        *(.note*)
    }
}
