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

    /* 512KB kernel stack */
    .stack (NOLOAD) : ALIGN(16) {
        __stack_bottom = .;
        . += 0x00080000;
        __stack_top = .;
    }

    /* 2MB-aligned EL2 Foundation Hardware Vault (ARMv7 LPAE Stage-2 VTTBR sealed from EL1/EL0!) */
    .foundation_vault (NOLOAD) : ALIGN(0x00200000) {
        __hyp_vault_start = .;
        *(.foundation_vault.stacks)       /* 4x8KB private SP_hyp stacks -> Stage-2 NO ACCESS! */
        . = ALIGN(4096);
        __hyp_s2_tables_start = .;
        *(.foundation_vault.tables)       /* LPAE Stage-2 L1/L2/L3 tables -> Stage-2 NO ACCESS! */
        . = ALIGN(4096);
        __hyp_secret_start = .;
        *(.foundation_vault.secret)       /* EL2 private secret vault -> Stage-2 NO ACCESS! */
        . = ALIGN(4096);
        __hyp_ro_start = .;
        *(.foundation_vault.ro)           /* g_mailboxes + hyp_state -> Stage-2 READ-ONLY! */
        . = ALIGN(4096);
        __hyp_ro_end = .;
        __hyp_vault_used_end = .;
        . = ALIGN(0x00200000);
        __hyp_vault_end = .;
    }

    __kernel_end = .;

    /DISCARD/ : {
        *(.ARM.exidx*)
        *(.ARM.extab*)
        *(.comment)
        *(.note*)
    }
}
