.section .text.boot, "ax"
.global _start
.type _start, %function
.arm

_start:
    /* Save boot arguments (r0=0, r1=machine_id, r2=atags/dtb) */
    mov     r4, r0
    mov     r5, r1
    mov     r6, r2

    /* Disable IRQ & FIQ, ensure SVC mode */
    cpsid   aif, #0x13

    /* Enable CP10 & CP11 (VFPv2) in CPACR */
    mrc     p15, 0, r0, c1, c0, 2
    orr     r0, r0, #(0xF << 20)
    mcr     p15, 0, r0, c1, c0, 2
    mov     r0, #0
    mcr     p15, 0, r0, c7, c5, 4   /* ARMv6 flush prefetch buffer (ISB) */

    /* Enable VFP unit (FPEXC.EN = 1) */
    mov     r0, #0x40000000
    fmxr    fpexc, r0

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

    /* Set up 8-byte aligned kernel stack */
    ldr     sp, =__stack_top

    /* Jump into Zig kernelMain(r0, r1, r2, boot_cpsr) */
    mov     r0, r4
    mov     r1, r5
    mov     r2, r6
    mrs     r3, cpsr
    bl      kernelMain

halt:
    mcr     p15, 0, r0, c7, c0, 4   /* ARMv6 WFI */
    b       halt
