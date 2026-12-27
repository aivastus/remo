.section .text.boot, "ax"
.global _start
.type _start, %function
.arm
.arch armv7-a
.arch_extension virt
.fpu neon-vfpv4

_start:
    /* Save boot arguments & original CPSR */
    mov     r4, r0
    mov     r5, r1
    mov     r6, r2
    mrs     r7, cpsr

    /* Park secondary cores (MPIDR[1:0] != 0) */
    mrc     p15, 0, r0, c0, c0, 5
    and     r0, r0, #3
    cmp     r0, #0
    bne     park_core

    /* If bootloader entered in HYP mode (0x1A), drop to SVC mode (0x13) */
    and     r0, r7, #0x1F
    cmp     r0, #0x1A
    bne     in_svc

    /* Configure CNTHCTL & CNTVOFF so timers work in SVC */
    mrc     p15, 4, r0, c14, c1, 0  /* CNTHCTL */
    orr     r0, r0, #3
    mcr     p15, 4, r0, c14, c1, 0
    mov     r0, #0
    mcrr    p15, 4, r0, r0, c14     /* CNTVOFF = 0 */

    /* Allow non-secure CP10/CP11 access via HCPTR */
    mov     r0, #0
    mcr     p15, 4, r0, c1, c1, 2   /* HCPTR */
    mcr     p15, 4, r0, c1, c1, 0   /* HCR */

    /* Return from HYP to SVC with IRQ/FIQ/Abort masked */
    mov     r0, #0x1D3              /* SVC + A + I + F */
    msr     spsr_cxsf, r0
    adr     r0, in_svc
    msr     ELR_hyp, r0
    eret

in_svc:
    cpsid   aif, #0x13

    /* Enable CP10 & CP11 (VFP/NEON) in CPACR */
    mrc     p15, 0, r0, c1, c0, 2
    orr     r0, r0, #(0xF << 20)
    mcr     p15, 0, r0, c1, c0, 2
    isb

    /* Enable VFP/NEON (FPEXC.EN = 1) */
    mov     r0, #0x40000000
    vmsr    fpexc, r0

    /* Clear .bss */
    ldr     r0, =__bss_start
    ldr     r1, =__bss_end
    mov     r2, #0
1:
    cmp     r0, r1
    strlo   r2, [r0], #4
    blo     1b

    /* Clear .dma_uncached */
    ldr     r0, =__dma_start
    ldr     r1, =__dma_end
2:
    cmp     r0, r1
    strlo   r2, [r0], #4
    blo     2b

    /* Set up stack */
    ldr     sp, =__stack_top

    /* Jump into Zig kernelMain(r0, r1, r2, boot_cpsr) */
    mov     r0, r4
    mov     r1, r5
    mov     r2, r6
    mov     r3, r7
    bl      kernelMain

park_core:
    wfe
    b       park_core
