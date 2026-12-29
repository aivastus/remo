//! REMOX BCM2836 Quad-Core SMP Bringup, ARMv7 Hardware Spinlocks & Per-Core Generic Timers.
//! Gracefully degrades to single-core on Pi 1 (ARMv6).

const std = @import("std");
const hw = @import("hw.zig");
const mmu = @import("mmu.zig");
const sched = @import("sched.zig");
const hyp_el2 = @import("hyp_el2.zig");

pub const MAX_CORES: usize = if (hw.IS_ARMV7) 4 else 1;
pub const SMP_PARK_STUB_ADDR: usize = 0x01F0_1000;

// BCM2836 ARM Local Peripherals (0x4000_0000 on Pi 2B / Pi 3)
const LOCAL_BASE: u32 = 0x4000_0000;
const LOCAL_CONTROL: u32 = LOCAL_BASE + 0x00;
const LOCAL_PRESCALER: u32 = LOCAL_BASE + 0x08;
const CORE_TIMER_IRQCNTL_BASE: u32 = LOCAL_BASE + 0x40; // + core*4
const CORE_IRQ_SOURCE_BASE: u32 = LOCAL_BASE + 0x60; // + core*4
const MBOX3_SET_BASE: u32 = LOCAL_BASE + 0x8C; // + core*0x10
const MBOX3_CLR_BASE: u32 = LOCAL_BASE + 0xCC; // + core*0x10

// Uncached SMP handshake flags so Cores 0..3 stay coherent even before/after MMU toggle!
var core_online_flags: [4]u32 align(32) linksection(".dma_uncached") = .{ 1, 0, 0, 0 };
var core_park_req: u32 align(32) linksection(".dma_uncached") = 0;
export var core_parked_flags: [4]u32 align(32) linksection(".dma_uncached") = .{ 0, 0, 0, 0 };

pub var online_core_count: u32 = 1;
const policy = @import("foundation_policy.zig");
pub var timer_freq_hz: u32 linksection(".foundation_vault.ro") = 0;
pub var advertised_hz: u32 linksection(".foundation_vault.ro") = 0;
pub var quantum_ms: u32 = 10; // Xkernel live-tunable quantum (1..50 ms!)
pub var quantum_ticks: u32 = 192_000; // 10ms (100 Hz)

/// Xkernel live kernel knob: dynamically retune preemption quantum (1..50 ms) across all 4 cores!
pub fn setQuantumMs(ms: u32) void {
    const clamped = @min(@max(ms, 1), 50);
    quantum_ms = clamped;
    quantum_ticks = (timer_freq_hz / 1000) * clamped;
}

/// Return current physical CPU core ID (0..3 on Pi 2B/3, always 0 on Pi 1).
pub inline fn coreId() u32 {
    if (!hw.IS_ARMV7) return 0;
    const mpidr = asm volatile ("mrc p15, 0, %[r], c0, c0, 5"
        : [r] "=r" (-> u32),
    );
    return mpidr & 3;
}

pub inline fn isCoreOnline(cid: usize) bool {
    if (cid >= 4) return false;
    return @atomicLoad(u32, &core_online_flags[cid], .acquire) != 0;
}

pub inline fn isParkRequested() bool {
    return @atomicLoad(u32, &core_park_req, .acquire) != 0;
}

/// ARMv7 LDREX/STREX Hardware SpinLock with IRQ-save support (Dinosaur Book Ch. 6).
pub const SpinLock = struct {
    locked: u32 = 0,

    pub fn lock(self: *SpinLock) void {
        if (!hw.IS_ARMV7) return;
        asm volatile (
            \\1:
            \\ldrex r1, [%[ptr]]
            \\cmp   r1, #0
            \\wfene
            \\bne   1b
            \\mov   r2, #1
            \\strex r1, r2, [%[ptr]]
            \\cmp   r1, #0
            \\bne   1b
            \\dmb   ish
            :
            : [ptr] "r" (&self.locked),
            : .{ .r1 = true, .r2 = true, .cpsr = true, .memory = true });
    }

    pub fn unlock(self: *SpinLock) void {
        if (!hw.IS_ARMV7) return;
        asm volatile (
            \\dmb   ish
            \\mov   r1, #0
            \\str   r1, [%[ptr]]
            \\dsb   ish
            \\sev
            :
            : [ptr] "r" (&self.locked),
            : .{ .r1 = true, .memory = true });
    }

    pub fn lockIrqSave(self: *SpinLock) u32 {
        if (!hw.IS_ARMV7) return 0;
        const cpsr = asm volatile ("mrs %[r], cpsr"
            : [r] "=r" (-> u32),
        );
        asm volatile ("cpsid i" ::: .{ .memory = true });
        self.lock();
        return cpsr;
    }

    pub fn unlockIrqRestore(self: *SpinLock, saved_cpsr: u32) void {
        if (!hw.IS_ARMV7) return;
        self.unlock();
        if ((saved_cpsr & 0x80) == 0) {
            asm volatile ("cpsie i" ::: .{ .memory = true });
        }
    }
};

/// Install REMOX ARMv7 Exception Vector Table into VBAR on the current core.
pub fn installVectors() void {
    if (!hw.IS_ARMV7) return;
    const remox_vectors = @extern(*const u8, .{ .name = "remox_vectors" });
    const vbar: u32 = @intFromPtr(remox_vectors);
    asm volatile ("mcr p15, 0, %[v], c12, c0, 0"
        :
        : [v] "r" (vbar),
        : .{ .memory = true });
    hw.isb();
}

/// Enable ARMv7 Cortex-A7 1-cycle hardware PMU Cycle Counter (`PMCCNTR`) for BOTH PL1 & PL0!
pub inline fn initCorePmu() void {
    if (!hw.IS_ARMV7) return;
    asm volatile (
        \\mov r0, #1
        \\mcr p15, 0, r0, c9, c14, 0   @ PMUSERENR.EN = 1 (allow PL0 read of PMCCNTR)
        \\mov r0, #0x80000000
        \\mcr p15, 0, r0, c9, c12, 1   @ PMCNTENSET.C = 1 (enable cycle counter)
        \\mov r0, #5
        \\mcr p15, 0, r0, c9, c12, 0   @ PMCR: E=1, C=1 (reset & start 1:1 cycle counter)
        ::: .{ .r0 = true, .memory = true });
    hw.isb();
}

/// Read Cortex-A7 32-bit hardware CPU cycle counter (`PMCCNTR`, ~1 ns resolution @ 1 GHz).
pub inline fn readPmccntr() u32 {
    if (!hw.IS_ARMV7) return 0;
    return asm volatile ("mrc p15, 0, %[r], c9, c13, 0"
        : [r] "=r" (-> u32),
    );
}

/// Read signed `CNTP_TVAL` countdown register (negative value on IRQ entry = exact hardware IRQ latency!).
pub inline fn readCntpTval() i32 {
    if (!hw.IS_ARMV7) return 0;
    const raw = asm volatile ("mrc p15, 0, %[r], c14, c2, 0"
        : [r] "=r" (-> u32),
    );
    return @bitCast(raw);
}

/// Enable the ARM Generic Physical Timer (CNTP) 100 Hz IRQ + PMU Cycle Counter on the current core!
pub fn initCoreTimer(cid: u32) void {
    if (!hw.IS_ARMV7) return;
    initCorePmu();
    // Route Non-Secure Physical Timer IRQ (bit 1 = nCNTPNSIRQ) to this core's IRQ line
    // while preserving EL2's un-maskable CNTHP FIQ bit (bit 6 = 0x40)!
    const cur = hw.read32(CORE_TIMER_IRQCNTL_BASE + cid * 4);
    hw.write32(CORE_TIMER_IRQCNTL_BASE + cid * 4, (cur & 0x40) | 0x02);
    // Program initial 10 ms countdown & enable CNTP_CTL (ENABLE=1, IMASK=0)
    const ticks = quantum_ticks;
    asm volatile (
        \\mcr p15, 0, %[t], c14, c2, 0
        \\mov r1, #1
        \\mcr p15, 0, r1, c14, c2, 1
        :
        : [t] "r" (ticks),
        : .{ .r1 = true, .memory = true });
    hw.isb();
}

pub var input_period: u32 = 0;

/// Program THIS core's ARM Generic Physical Timer (`CNTP_TVAL`) for an exact microsecond one-shot
/// wakeup (`delta_us`), rounded UP with +1 us crystal margin to eliminate double-IRQ early wakeups!
pub inline fn armCoreTimerUs(cid: u32, delta_us: u32) void {
    if (!hw.IS_ARMV7) return;
    const hz: u64 = if (timer_freq_hz != 0) timer_freq_hz else 19_200_000;
    const req_ticks: u64 = ((@as(u64, delta_us) + 1) * hz + 999_999) / 1_000_000;
    var ticks: u32 = @intCast(@min(req_ticks, @as(u64, quantum_ticks)));
    const input_ticks = @atomicLoad(u32, &input_period, .acquire);
    if (input_ticks != 0 and cid == 1) ticks = @min(ticks, input_ticks);
    // Floor at ~10 us (192 ticks @ 19.2 MHz) to prevent zero-countdown IRQ storms.
    const min_ticks: u32 = @intCast(@max((hz * 10) / 1_000_000, 128));
    if (ticks < min_ticks) ticks = min_ticks;
    asm volatile ("mcr p15, 0, %[t], c14, c2, 0"
        :
        : [t] "r" (ticks),
        : .{ .memory = true });
}

pub inline fn rearmCoreTimer() void {
    if (!hw.IS_ARMV7) return;
    const input_ticks = @atomicLoad(u32, &input_period, .acquire);
    const ticks = if (input_ticks != 0 and coreId() == 1) @min(quantum_ticks, input_ticks) else quantum_ticks;
    asm volatile ("mcr p15, 0, %[t], c14, c2, 0"
        :
        : [t] "r" (ticks),
        : .{ .memory = true });
}

pub inline fn disableCoreTimer(cid: u32) void {
    if (!hw.IS_ARMV7) return;
    asm volatile (
        \\mov r1, #2
        \\mcr p15, 0, r1, c14, c2, 1
        ::: .{ .r1 = true, .memory = true });
    // Only the guest timer is being stopped. Retain the PL2 timer route
    // through a PL1 panic. The Hyp handoff itself disables CNTHP.
    const reg = CORE_TIMER_IRQCNTL_BASE + cid * 4;
    hw.write32(reg, hw.read32(reg) & 0x40);
}

pub inline fn enableIrq() void {
    if (!hw.IS_ARMV7) return;
    asm volatile ("cpsie i" ::: .{ .memory = true });
}

pub inline fn disableIrq() void {
    if (!hw.IS_ARMV7) return;
    asm volatile ("cpsid i" ::: .{ .memory = true });
}

/// Measure the effective counter rate before sealing the shared PL2 page.
pub fn initTimerFreq() void {
    if (!hw.IS_ARMV7) return;
    advertised_hz = asm volatile ("mrc p15, 0, %[r], c14, c0, 0"
        : [r] "=r" (-> u32),
    );
    const f = @import("foundation.zig");
    const start = hw.nowUs();
    const t0 = f.readCntpct();
    hw.delayUs(policy.calibration_us);
    const ticks = f.readCntpct() -% t0;
    timer_freq_hz = policy.counterHz(advertised_hz, ticks, hw.nowUs() -% start);
    setQuantumMs(quantum_ms);
    hw.dsb();
}

/// Wake up Cores 1, 2, and 3 on BCM2836/2837 via Local Mailbox 3 + SEV!
/// Returns total number of online cores (4 on Pi 2B / QEMU raspi2b, 1 on Pi 1).
pub fn bootSecondaryCores() u32 {
    if (!hw.IS_ARMV7) return 1;

    // Reset uncached handshake flags via atomic release stores
    @atomicStore(u32, &core_online_flags[0], 1, .release);
    @atomicStore(u32, &core_online_flags[1], 0, .release);
    @atomicStore(u32, &core_online_flags[2], 0, .release);
    @atomicStore(u32, &core_online_flags[3], 0, .release);
    @atomicStore(u32, &core_parked_flags[0], 0, .release);
    @atomicStore(u32, &core_parked_flags[1], 0, .release);
    @atomicStore(u32, &core_parked_flags[2], 0, .release);
    @atomicStore(u32, &core_parked_flags[3], 0, .release);
    @atomicStore(u32, &core_park_req, 0, .release);
    hw.dsb();

    const secondary_entry = @extern(*const u8, .{ .name = "secondary_entry" });
    const entry_addr: u32 = @intFromPtr(secondary_entry);

    // Kick Cores 1, 2, 3 via BCM2836 Mailbox 3 Set registers
    var c: u32 = 1;
    while (c < 4) : (c += 1) {
        hw.write32(MBOX3_SET_BASE + c * 0x10, entry_addr);
    }
    hw.dsb();
    asm volatile ("sev" ::: .{ .memory = true });

    // Wait up to 250ms for all secondary cores to come online
    const t0 = hw.nowUs();
    while ((hw.nowUs() -% t0) < 250_000) {
        if (@atomicLoad(u32, &core_online_flags[1], .acquire) != 0 and
            @atomicLoad(u32, &core_online_flags[2], .acquire) != 0 and
            @atomicLoad(u32, &core_online_flags[3], .acquire) != 0)
        {
            break;
        }
        hw.delayUs(500);
    }

    var count: u32 = 1;
    if (@atomicLoad(u32, &core_online_flags[1], .acquire) != 0) count += 1;
    if (@atomicLoad(u32, &core_online_flags[2], .acquire) != 0) count += 1;
    if (@atomicLoad(u32, &core_online_flags[3], .acquire) != 0) count += 1;
    online_core_count = count;
    return count;
}

/// Safely park Cores 1..3 into the high-RAM stub (0x01F0_1000) before Core 0 hot-reloads a new kernel!
pub fn parkSecondaryCoresForHotload() bool {
    if (!hw.IS_ARMV7) return true;

    // 1. Copy position-independent parking stub to 0x01F0_1000 and clean to PoC
    const s_start = @intFromPtr(@extern(*const u8, .{ .name = "smp_park_stub_start" }));
    const s_end = @intFromPtr(@extern(*const u8, .{ .name = "smp_park_stub_end" }));
    const s_len = s_end - s_start;
    const src: [*]const u8 = @ptrFromInt(s_start);
    const dst: [*]u8 = @ptrFromInt(SMP_PARK_STUB_ADDR);
    @memcpy(dst[0..s_len], src[0..s_len]);

    // Clean stub through L1+L2 to PoC and broadcast Inner-Shareable I-cache invalidate!
    var a: usize = SMP_PARK_STUB_ADDR & ~@as(usize, 31);
    while (a < SMP_PARK_STUB_ADDR + s_len + 64) : (a += 32) {
        asm volatile ("mcr p15, 0, %[addr], c7, c10, 1"
            :
            : [addr] "r" (@as(u32, @truncate(a))),
            : .{ .memory = true });
    }
    hw.dsb();
    asm volatile ("mcr p15, 0, %[z], c7, c1, 0" // ICIALLUIS
        :
        : [z] "r" (@as(u32, 0)),
        : .{ .memory = true });
    hw.dsb();
    hw.isb();

    // 2. Signal secondary cores to park & wake them via SEV
    @atomicStore(u32, &core_park_req, 1, .release);
    hw.dsb();
    asm volatile ("sev" ::: .{ .memory = true });

    // The relocated assembly acknowledges after the last access to the
    // old kernel. A timed-out core must never run through overwritten code.
    const t0 = hw.nowUs();
    while ((hw.nowUs() -% t0) < @import("foundation_policy.zig").park_timeout_us) {
        var all_done = true;
        for (1..MAX_CORES) |c| {
            if (isCoreOnline(c) and @atomicLoad(u32, &core_parked_flags[c], .acquire) == 0) all_done = false;
        }
        if (all_done) return true;
        hw.delayUs(500);
    }
    return false;
}

/// Called from a secondary core when it sees park_req == 1. Never returns!
pub fn enterParkStub(cid: u32) noreturn {
    disableIrq();
    disableCoreTimer(cid);
    mmu.setDacr(mmu.DACR_KERNEL);
    mmu.cleanInvalidateL1DcacheV7();
    hw.dsb();
    if (hyp_el2.isActive()) {
        // Re-enter EL2 HYP mode (0x1A) via HVC #0xB008 so hot-reloaded kernel wakes secondary core IN HYP!
        hyp_el2.parkSecondaryInHyp(@intCast(SMP_PARK_STUB_ADDR));
    }
    const StubFn = *const fn () callconv(.c) noreturn;
    const stub: StubFn = @ptrFromInt(SMP_PARK_STUB_ADDR);
    stub();
}

/// Secondary core C/Zig bootstrap entry called from `secondary_entry` in start_v7.S.
export fn secondaryCoreMain(cid: u32) callconv(.c) noreturn {
    if (!hw.IS_ARMV7) while (true) {};

    // 1. Join SMP cache coherency domain & enable MMU sharing Core 0's L1 page table!
    mmu.enableSecondaryV7();
    installVectors();

    // Make the protection and timer state visible before publishing online.
    _ = hyp_el2.armStage2OnThisCore();
    initCoreTimer(cid);
    _ = hyp_el2.armCnthpOnThisCore();
    if (cid < 4) @atomicStore(u32, &core_online_flags[cid], 1, .release);
    hw.dsb();
    asm volatile ("sev" ::: .{ .memory = true });
    sched.enterSecondaryScheduler(cid);
}
