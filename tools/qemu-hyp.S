/* QEMU-only firmware handoff for raspi2b. Each CPU starts in Secure SVC.
 * Expose the nonsecure FP unit, enable HVC and return from Monitor to
 * nonsecure Hyp. REMOX _start parks the secondaries on their mailboxes. */
.syntax unified
.arch armv7-a
.arch_extension sec
.arch_extension virt
.text
.arm
    cpsid   aif, #0x16
    mrc     p15, 0, r0, c1, c1, 2   /* NSACR */
    orr     r0, r0, #(3 << 10)
    mcr     p15, 0, r0, c1, c1, 2
    mrc     p15, 0, r0, c1, c1, 0   /* SCR.NS and SCR.HCE */
    orr     r0, r0, #1
    orr     r0, r0, #(1 << 8)
    mcr     p15, 0, r0, c1, c1, 0
    isb
    movw    r0, #0x1da              /* AIF masked, Hyp */
    msr     spsr_cxsf, r0
    mov     r0, #0
    mov     r1, #0
    mov     r2, #0
    mov     lr, #0x8000
    movs    pc, lr
