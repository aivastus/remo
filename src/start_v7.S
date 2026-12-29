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

    /* Park secondary cores if they ever enter _start directly */
    mrc     p15, 0, r0, c0, c0, 5
    and     r0, r0, #3
    cmp     r0, #0
    bne     park_core

    /* If bootloader entered in HYP mode (0x1A = ARMv7 EL2!), install THE FOUNDATION Hypervisor
     * (HVBAR, private banked SP_hyp, HCR.FMO=1 un-maskable EL2 FIQs) BEFORE dropping to SVC! */
    and     r0, r7, #0x1F
    cmp     r0, #0x1A
    bne     in_svc

    /* Assign Core 0's private banked EL2 stack (unreachable from SVC/USR!) */
    ldr     sp, =remox_hyp_stacks_top

    /* Install Foundation EL2 Hyp Vector Table into HVBAR */
    ldr     r0, =remox_hyp_vectors
    mcr     p15, 4, r0, c12, c0, 0  /* HVBAR */

    /* Configure CNTHCTL & CNTVOFF so ARM Generic Timers work in SVC, and CNTHP stays EL2-exclusive! */
    mrc     p15, 4, r0, c14, c1, 0  /* CNTHCTL */
    orr     r0, r0, #3
    mcr     p15, 4, r0, c14, c1, 0
    mov     r0, #0
    mcrr    p15, 4, r0, r0, c14     /* CNTVOFF = 0 */

    /* Ensure CNTHP timer is disabled until .bss/.dma_uncached are cleared */
    mov     r0, #0
    mcr     p15, 4, r0, c14, c2, 1  /* CNTHP_CTL = 0 */

    /* Allow non-secure CP10/CP11 access via HCPTR, and set HCR.FMO=1 (bit 3):
     * ALL physical FIQs route directly to EL2 HYP FIQ (HVBAR+0x1C), UN-MASKABLE by SVC/USR! */
    mov     r0, #0
    mcr     p15, 4, r0, c1, c1, 2   /* HCPTR = 0 */
    mov     r0, #0x08               /* HCR.FMO = 1 (Physical FIQ -> HYP EL2!) */
    mcr     p15, 4, r0, c1, c1, 0   /* HCR */
    isb

    /* Drop HYP (EL2) -> SVC (EL1) with IRQ/FIQ/Abort masked in SVC */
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

    /* Clear active pages of .foundation_vault (before Stage-2 VTTBR seals them!) */
    ldr     r0, =__hyp_vault_start
    ldr     r1, =__hyp_vault_used_end
3:
    cmp     r0, r1
    strlo   r2, [r0], #4
    blo     3b

    /* Set up Core 0 IRQ stack (4KB) */
    cpsid   aif, #0x12              /* IRQ mode */
    ldr     sp, =remox_irq_stacks_top
    cpsid   aif, #0x13              /* Back to SVC mode */

    /* Set up Core 0 SVC stack */
    ldr     sp, =__stack_top

    /* Jump into Zig kernelMain(r0, r1, r2, boot_cpsr) */
    mov     r0, r4
    mov     r1, r5
    mov     r2, r6
    mov     r3, r7
    bl      kernelMain

park_core:
    /* Mirror Raspberry Pi start.elf ROM stub: wait on BCM2836 Mailbox 3 Read/Clear
     * (0x400000CC + core_id*0x10) so secondary cores wake cleanly in BOTH QEMU & real Pi 2B! */
    mrc     p15, 0, r1, c0, c0, 5
    and     r1, r1, #3
    mov     r2, #0x40000000
    add     r2, r2, #0xCC
    add     r2, r2, r1, lsl #4
park_wait_mbox:
    wfe
    ldr     r0, [r2]
    cmp     r0, #0
    beq     park_wait_mbox
    str     r0, [r2]                /* Clear Mailbox 3 */
    bx      r0                      /* Jump to secondary_entry! */

/* ============================================================================
 * Secondary Core SMP Entry Point (Cores 1, 2, 3 woken via BCM2836 Mailbox 3)
 * ============================================================================ */
.global secondary_entry
.type secondary_entry, %function
.balign 4
secondary_entry:
    mrs     r7, cpsr
    and     r0, r7, #0x1F
    cmp     r0, #0x1A
    bne     sec_in_svc

    /* Secondary core entered in real HYP mode (0x1A = EL2!): install Foundation HVBAR + SP_hyp + HCR.FMO=1! */
    mrc     p15, 0, r1, c0, c0, 5
    and     r1, r1, #3              /* core_id = 1..3 */
    ldr     r2, =remox_hyp_stacks_top
    sub     sp, r2, r1, lsl #13     /* Private banked 8KB EL2 stack per core! */

    ldr     r0, =remox_hyp_vectors
    mcr     p15, 4, r0, c12, c0, 0  /* HVBAR */

    mrc     p15, 4, r0, c14, c1, 0
    orr     r0, r0, #3
    mcr     p15, 4, r0, c14, c1, 0
    mov     r0, #0
    mcrr    p15, 4, r0, r0, c14
    mcr     p15, 4, r0, c14, c2, 1  /* CNTHP_CTL = 0 until armed */
    mcr     p15, 4, r0, c1, c1, 2   /* HCPTR = 0 */
    mov     r0, #0x08               /* HCR.FMO = 1 (Un-maskable EL2 FIQ!) */
    mcr     p15, 4, r0, c1, c1, 0
    isb

    mov     r0, #0x1D3
    msr     spsr_cxsf, r0
    adr     r0, sec_in_svc
    msr     ELR_hyp, r0
    eret

sec_in_svc:
    cpsid   aif, #0x13

    /* Enable VFP/NEON on secondary core */
    mrc     p15, 0, r0, c1, c0, 2
    orr     r0, r0, #(0xF << 20)
    mcr     p15, 0, r0, c1, c0, 2
    isb
    mov     r0, #0x40000000
    vmsr    fpexc, r0

    /* Read core_id = MPIDR[1:0] (1..3) */
    mrc     p15, 0, r4, c0, c0, 5
    and     r4, r4, #3

    /* Assign dedicated 4KB IRQ stack: top - core_id * 4096 */
    cpsid   aif, #0x12
    ldr     r1, =remox_irq_stacks_top
    sub     sp, r1, r4, lsl #12
    cpsid   aif, #0x13

    /* Assign dedicated 16KB bootstrap SVC stack: top - (core_id - 1) * 16384 */
    ldr     r1, =remox_sec_svc_stacks_top
    sub     r2, r4, #1
    sub     sp, r1, r2, lsl #14

    mov     r0, r4
    bl      secondaryCoreMain
    b       park_core

/* ============================================================================
 * THE FOUNDATION — ARMv7 HYP (EL2) Exception Vector Table (HVBAR, 32-byte aligned!)
 * Completely unreachable from SVC (EL1) / USR (EL0). Handles:
 *   - 0x14: HVC #imm16 hypercalls (#0xF00D Vote, #0xF001 Attest, #0xF002 ATS1CPR, #0xF003 Arm CNTHP,
 *           #0xB007 HYP-mode Hotload, #0xB008 Secondary HYP Park)
 *   - 0x1C: Un-maskable CNTHP Hardware Hypervisor Timer FIQ (HCR.FMO=1 -> immune to SVC cpsid aif!)
 * ============================================================================ */
.section .foundation_text, "ax"
.global remox_hyp_vectors
.balign 32
remox_hyp_vectors:
    b       remox_hyp_panic         /* 0x00 Unused */
    b       remox_hyp_panic         /* 0x04 Hyp Undef */
    b       remox_hyp_panic         /* 0x08 Unused */
    b       remox_hyp_panic         /* 0x0C Hyp Prefetch Abort */
    b       remox_hyp_panic         /* 0x10 Hyp Data Abort */
    b       remox_hyp_trap_entry    /* 0x14 Hyp Trap (HVC from SVC/USR!) */
    b       remox_hyp_fiq_entry     /* 0x18 Hyp IRQ */
    b       remox_hyp_fiq_entry     /* 0x1C Hyp FIQ (Un-maskable CNTHP EL2 Timer!) */

remox_hyp_panic:
    /* Should never happen: safely return to guest if spurious */
    eret

remox_hyp_trap_entry:
    /* Fast-path check for HVC #0xB007 (Core 0 HYP hotload) & HVC #0xB008 (Secondary HYP park)
     * BEFORE touching SP_hyp, so hot-reloads preserve real HYP mode (0x1A) across kernels! */
    push    {r4-r6}
    mrc     p15, 4, r4, c5, c2, 0   /* r4 = HSR */
    lsr     r5, r4, #26
    cmp     r5, #0x12               /* EC == 0x12 (HVC from AArch32)? */
    bne     hyp_trap_zig
    ldr     r6, =0xFFFF
    and     r5, r4, r6              /* r5 = HVC #imm16 */

    /* HVC #0xB007: Core 0 HYP-Mode Hot-Reload (r0=stage, r1=0x8000, r2=words, r3=trampoline) */
    ldr     r6, =0xB007
    cmp     r5, r6
    bne     hyp_check_park
    pop     {r4-r6}
    mov     r4, #0
    mcr     p15, 4, r4, c14, c2, 1  /* Disable CNTHP EL2 timer */
    mcr     p15, 4, r4, c1, c1, 0   /* Clear HCR (VM=0, FMO=0) */
    mcr     p15, 4, r4, c8, c7, 4   /* TLBIALLNSNH: flush all Stage-1+Stage-2 TLBs */
    /* Disable SVC MMU & caches (already cleaned by Core 0!) */
    mrc     p15, 0, r4, c1, c0, 0
    bic     r4, r4, #0x1000
    bic     r4, r4, #0x0800
    bic     r4, r4, #0x0005
    mcr     p15, 0, r4, c1, c0, 0
    dsb     sy
    isb     sy
    bx      r3                      /* Jump to 0x01F00000 trampoline STILL IN HYP MODE (0x1A)! */

hyp_check_park:
    /* HVC #0xB008: Secondary Core HYP-Mode Hot-Reload Park (r0 = SMP_PARK_STUB_ADDR) */
    ldr     r6, =0xB008
    cmp     r5, r6
    bne     hyp_trap_zig
    pop     {r4-r6}
    mov     r4, #0
    mcr     p15, 4, r4, c14, c2, 1  /* Disable CNTHP EL2 timer */
    mcr     p15, 4, r4, c1, c1, 0   /* Clear HCR (VM=0, FMO=0) */
    mcr     p15, 4, r4, c8, c7, 4   /* TLBIALLNSNH: flush all Stage-1+Stage-2 TLBs */
    dsb     sy
    isb     sy
    bx      r0                      /* Jump to 0x01F01000 park stub STILL IN HYP MODE (0x1A)! */

hyp_trap_zig:
    pop     {r4-r6}
    push    {r1-r12, lr}
    mrc     p15, 4, r3, c5, c2, 0   /* r3 = HSR (passed as 4th arg!) */
    mov     r4, sp
    bic     sp, sp, #7              /* 8-byte AAPCS stack alignment */
    /* Call remoxHypTrapDispatch(r0, r1, r2, hsr) -> returns result in r0 */
    bl      remoxHypTrapDispatch
    mov     sp, r4
    pop     {r1-r12, lr}
    eret

remox_hyp_fiq_entry:
    /* Un-maskable EL2 Hardware CNTHP Timer FIQ! Preserves 100% of guest registers! */
    push    {r0-r3, r12, lr}
    mrc     p15, 0, r0, c0, c0, 5   /* r0 = core_id (0..3) */
    and     r0, r0, #3
    mrs     r1, ELR_hyp             /* r1 = exact interrupted guest PC! */
    mrs     r2, spsr                /* r2 = exact interrupted guest CPSR (USR/SVC/IRQ)! */
    mov     r3, sp
    bic     sp, sp, #7
    push    {r3, lr}
    bl      remoxHypFiqHandler
    pop     {r3, lr}
    mov     sp, r3
    pop     {r0-r3, r12, lr}
    eret

/* ============================================================================
 * REMOX ARMv7 Exception Vector Table (loaded into VBAR, 32-byte aligned)
 * ============================================================================ */
.section .text
.global remox_vectors
.balign 32
remox_vectors:
    b       _start                  /* 0x00 Reset */
    b       remox_undef_entry       /* 0x04 Undefined Instruction */
    b       remox_svc_entry         /* 0x08 Supervisor Call (POSIX SVC #0) */
    b       remox_pabt_entry        /* 0x0C Prefetch Abort */
    b       remox_dabt_entry        /* 0x10 Data Abort */
    nop                             /* 0x14 Reserved */
    b       remox_irq_entry         /* 0x18 IRQ (Preemptive 100Hz Timer) */
    b       remox_fiq_entry         /* 0x1C FIQ */

remox_undef_entry:
    sub     r3, lr, #4              /* fault_pc */
    mov     r0, #1                  /* kind = UNDEF */
    mov     r1, #0
    mov     r2, #0
    b       remox_trap_common

remox_pabt_entry:
    sub     r3, lr, #4              /* fault_pc */
    mov     r0, #3                  /* kind = PABT */
    mrc     p15, 0, r1, c5, c0, 1   /* IFSR */
    mrc     p15, 0, r2, c6, c0, 2   /* IFAR */
    b       remox_trap_common

remox_dabt_entry:
    sub     r3, lr, #8              /* fault_pc */
    mov     r0, #4                  /* kind = DABT */
    mrc     p15, 0, r1, c5, c0, 0   /* DFSR */
    mrc     p15, 0, r2, c6, c0, 0   /* DFAR (exact faulting address!) */

/* Hardware Security Fault Trap: switches to SVC mode (valid kernel stack!),
 * restores kernel DACR, kills ONLY the offending USR process, and resumes next task! */
remox_trap_common:
    cpsid   i, #0x13                /* Switch to SVC mode (sp_svc = current PCB kernel stack!) */
    ldr     r4, =0x55555555
    mcr     p15, 0, r4, c3, c0, 0   /* Restore kernel DACR */
    isb
    bic     sp, sp, #7
    bl      remoxSecurityTrap       /* Returns next safe task SP in r0! */
    b       remox_enter_task

remox_fiq_entry:
    subs    pc, lr, #4

/* POSIX EABI SVC #0 Handler (supports BOTH USR-mode & SVC-mode callers!):
 * r7 = syscall_nr, r0..r3 = args -> returns result in r0! */
remox_svc_entry:
    push    {r1-r12, lr}
    mrs     r4, spsr
    push    {r4}
    /* Align stack to 8 bytes for Zig call, pass (r7, r0, r1, r2) */
    mov     r5, sp
    bic     sp, sp, #7
    mov     r3, r2
    mov     r2, r1
    mov     r1, r0
    mov     r0, r7
    bl      remoxSvcDispatch
    mov     sp, r5
    pop     {r4}
    msr     spsr_cxsf, r4
    pop     {r1-r12, lr}
    movs    pc, lr

/* Preemptive ARMv7 Timer IRQ Handler (Dinosaur Book Ch. 5 + Hardware USR/SVC Context Switch!)
 * Saves complete GPR + USR{sp,lr} + VFP/NEON + {pc, cpsr} frame (84 words = 336 bytes) on SVC stack,
 * invokes remoxIrqPreempt(core_id, cur_sp) -> next_sp (which switches CP15 DACR!), and restores via RFEIA! */
remox_irq_entry:
    sub     lr, lr, #4
    srsdb   sp!, #0x13              /* Push {lr_irq (pc), spsr_irq (cpsr)} onto SVC stack */
    cpsid   i, #0x13                /* Switch to SVC mode with IRQ masked */
    push    {r0-r12, lr}            /* Save 14 GPRs (56 bytes) */
    vmrs    r0, fpscr
    mov     r1, #0
    push    {r0, r1}                /* Save FPSCR + 4B pad (8 bytes) */
    cps     #0x1F                   /* SYS mode shares banked sp_usr & lr_usr! */
    mov     r0, sp
    mov     r1, lr
    cps     #0x13
    push    {r0, r1}                /* Save {sp_usr, lr_usr} (8 bytes) */
    vpush   {d16-d31}               /* Save upper NEON d16-d31 (128 bytes) */
    vpush   {d0-d15}                /* Save lower VFP/NEON d0-d15 (128 bytes) -> total 336 bytes */

    mrc     p15, 0, r0, c0, c0, 5   /* r0 = core_id (0..3) */
    and     r0, r0, #3
    mov     r1, sp                  /* r1 = saved task SP */
    bic     sp, sp, #7              /* Ensure 8-byte AAPCS alignment for Zig call */
    bl      remoxIrqPreempt         /* Switches DACR & returns next task SP in r0 */
    mov     sp, r0

    vpop    {d0-d15}
    vpop    {d16-d31}
    pop     {r0, r1}
    cps     #0x1F
    mov     sp, r0
    mov     lr, r1
    cps     #0x13
    pop     {r0, r1}
    vmsr    fpscr, r0
    pop     {r0-r12, lr}
    rfeia   sp!                     /* Atomically restore {pc, cpsr} into next SVC or USR process! */

/* Jump directly into a freshly crafted or saved PCB stack frame (r0 = task_sp) */
.global remox_enter_task
.type remox_enter_task, %function
remox_enter_task:
    mov     sp, r0
    vpop    {d0-d15}
    vpop    {d16-d31}
    pop     {r0, r1}
    cps     #0x1F
    mov     sp, r0
    mov     lr, r1
    cps     #0x13
    pop     {r0, r1}
    vmsr    fpscr, r0
    pop     {r0-r12, lr}
    rfeia   sp!

/* Live Self-Healing Multikernel Reincarnation Trampoline (OS-3 -> OS-0!).
 * Resets Core 0 to clean SVC mode, kernel DACR, fresh __stack_top, and re-enters UI OS live! */
.global remox_core0_reincarnate
.type remox_core0_reincarnate, %function
remox_core0_reincarnate:
    cpsid   aif, #0x13              /* Clean SVC mode, IRQs masked during stack reset */
    ldr     r0, =0x55555555
    mcr     p15, 0, r0, c3, c0, 0   /* Restore kernel DACR */
    isb
    ldr     sp, =__stack_top        /* Fresh uncorrupted Core 0 stack! */
    bl      remoxCore0RecoverMain   /* Never returns! */

/* Cooperative yield (voluntary context switch via software-crafted frame identical to IRQ!) */
.global remox_yield_now
.type remox_yield_now, %function
remox_yield_now:
    mrs     r12, cpsr
    cpsid   i                       /* Mask IRQ while saving frame */
    str     r12, [sp, #-4]!         /* [sp+4] = saved cpsr */
    str     lr, [sp, #-4]!          /* [sp+0] = return pc (matches RFEIA!) */
    push    {r0-r12, lr}
    vmrs    r0, fpscr
    mov     r1, #0
    push    {r0, r1}
    cps     #0x1F
    mov     r0, sp
    mov     r1, lr
    cps     #0x13
    push    {r0, r1}
    vpush   {d16-d31}
    vpush   {d0-d15}

    mrc     p15, 0, r0, c0, c0, 5
    and     r0, r0, #3
    mov     r1, sp
    bic     sp, sp, #7
    bl      remoxYieldSwitch        /* Switches DACR & returns next task SP in r0 */
    mov     sp, r0

    vpop    {d0-d15}
    vpop    {d16-d31}
    pop     {r0, r1}
    cps     #0x1F
    mov     sp, r0
    mov     lr, r1
    cps     #0x13
    pop     {r0, r1}
    vmsr    fpscr, r0
    pop     {r0-r12, lr}
    rfeia   sp!

/* ============================================================================
 * Hot-Reload Trampoline (copied to 0x01F00000) & Secondary Core Park Stub (0x01F01000)
 * ============================================================================ */
.global hotload_trampoline_start
.global hotload_trampoline_end
.balign 4
hotload_trampoline_start:
    ldr     r3, [r0], #4
    str     r3, [r1], #4
    subs    r2, r2, #1
    bne     hotload_trampoline_start
    mov     r0, #0
    mcr     p15, 0, r0, c7, c5, 0   /* Invalidate entire I-cache */
    dsb     sy
    isb     sy
    mov     r1, #0x0C00
    orr     r1, r1, #0x42
    mov     r2, #0
    mov     pc, #0x8000
hotload_trampoline_end:

/* Position-independent secondary-core park loop (copied to 0x01F01000 before hot-reload).
 * Mirrors Raspberry Pi start.elf ROM: waits on BCM2836 Mailbox 3 Read/Clear (0x400000CC + core*0x10).
 * When the new hot-reloaded kernel writes secondary_entry into Mailbox 3, clears it and jumps! */
.global smp_park_stub_start
.global smp_park_stub_end
.balign 4
smp_park_stub_start:
    cpsid   aif
    /* Disable MMU + caches on this secondary core before Core 0 overwrites 0x8000 */
    mrc     p15, 0, r0, c1, c0, 0
    bic     r0, r0, #0x1000         /* I */
    bic     r0, r0, #0x0800         /* Z */
    bic     r0, r0, #0x0005         /* C | M */
    mcr     p15, 0, r0, c1, c0, 0
    dsb     sy
    isb     sy
    /* Exit Cortex-A7 SMP coherency domain (clear ACTLR.SMP bit 6) until new kernel re-joins! */
    mrc     p15, 0, r0, c1, c0, 1
    bic     r0, r0, #0x40
    mcr     p15, 0, r0, c1, c0, 1
    dsb     sy
    isb     sy
    /* Compute this core's BCM2836 Mailbox 3 Read/Clear address: 0x400000CC + core_id*0x10 */
    mrc     p15, 0, r1, c0, c0, 5
    and     r1, r1, #3
    mov     r2, #0x40000000
    add     r2, r2, #0xCC
    add     r2, r2, r1, lsl #4
    /* Clear any stale value first */
    ldr     r0, [r2]
    str     r0, [r2]
    /* The kernel can be replaced only after this core has reached high RAM.
       The literal travels with the stub and points to uncached identity RAM. */
    ldr     r3, park_ack_address
    mov     r0, #1
    dsb     sy
    str     r0, [r3, r1, lsl #2]
    dsb     sy
1:
    wfe
    ldr     r0, [r2]
    cmp     r0, #0
    beq     1b
    str     r0, [r2]                /* Clear Mailbox 3 */
    mov     r3, #0
    mcr     p15, 0, r3, c7, c5, 0   /* Invalidate I-cache */
    dsb     sy
    isb     sy
    bx      r0                      /* Jump into new kernel's secondary_entry! */
park_ack_address:
    .word core_parked_flags
smp_park_stub_end:

/* Dedicated per-core private EL2 HYP stacks (4 x 8KB inside Stage-2 sealed .foundation_vault!) */
.section .foundation_vault.stacks, "aw", %nobits
.balign 4096
remox_hyp_stacks:
    .space  4 * 8192
remox_hyp_stacks_top:

/* Dedicated per-core IRQ stacks (4 x 4KB) and secondary bootstrap SVC stacks (3 x 16KB) */
.section .bss
.balign 16
remox_irq_stacks:
    .space  4 * 4096
remox_irq_stacks_top:

.balign 16
remox_sec_svc_stacks:
    .space  3 * 16384
remox_sec_svc_stacks_top:
