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

    /* Resident EL2 Foundation hypervisor code: Stage-2 seals these pages
       S2AP=0b00, XN=1 so EL1 Matrix can neither read nor jump into PL2 code. */
    . = ALIGN(4096);
    __foundation_text_start = .;
    .foundation_text : ALIGN(4096) {
        KEEP(*(.foundation_text))
        *(.foundation_text.*)
    }
    . = ALIGN(4096);
    __foundation_text_end = .;

    __image_text_end = .;
    .rodata : ALIGN(4096) {
        *(.rodata .rodata.*)
    }

    /* Keep mutable data out of the last read-only Stage-2 page. */
    . = ALIGN(4096);
    __image_ro_end = .;
    .data : ALIGN(4096) {
        *(.data .data.*)
    }

    .bss (NOLOAD) : ALIGN(16) {
        __bss_start = .;
        *(.bss .bss.*)
        *(COMMON)
        /* REX is one contiguous, page-aligned extent within one L2 block. */
        . = ALIGN(65536);
        __jit_begin = .;
        *(.rex_code)
        __jit_end = .;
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

    /* Warm reload ABI. The vault stays at 16..18 MiB regardless of the
       preceding image size. Its last page retains Gollum across upgrades. */
    __foundation_base = 0x01000000;
    ASSERT(__stack_top <= __foundation_base, "kernel memory overlaps the Foundation vault")
    .foundation_vault __foundation_base (NOLOAD) : ALIGN(0x00200000) {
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
        __gollum_start = __hyp_vault_end - 4096;
        ASSERT(__hyp_vault_used_end <= __gollum_start, "Gollum overlaps the active vault")
        ASSERT(__hyp_vault_end - __hyp_vault_start == 0x200000, "Stage 2 needs exactly one vault block")
    }

    __kernel_end = .;

    /DISCARD/ : {
        *(.ARM.exidx*)
        *(.ARM.extab*)
        *(.comment)
        *(.note*)
    }
}
