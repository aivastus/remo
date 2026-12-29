//! REMOX Preemptive SMP Process Scheduler & POSIX Syscall Dispatcher (Silberschatz Ch. 3-6!).
//! Features:
//!   - 16-slot Process Control Block (PCB) table with PID, Priority, State, Core affinity & CPU %
//!   - True 100 Hz (10 ms) ARM Generic Timer preemptive context switching across Cores 1..3
//!   - Per-core idle threads + live 1-second rolling CPU utilization % for every physical core
//!   - Real ARM EABI SVC #0 POSIX syscalls (write, getpid, sched_getcpu, usleep, sched_yield, clock_us, exit)

const std = @import("std");
const hw = @import("hw.zig");
const mmu = @import("mmu.zig");
const smp = @import("smp.zig");
const multikernel = @import("multikernel.zig");
const fat32 = @import("fat32.zig");
const log_mod = @import("log.zig");
const hdmi_audio = @import("hdmi_audio.zig");
const foundation = @import("foundation.zig");
const posix_vfs = @import("posix_vfs.zig");
const remoxfs = @import("remoxfs.zig");
const rt = @import("rt_partition.zig");
const posix_shm = @import("posix_shm.zig");

pub const MAX_PROCS: usize = 16;
const STACK_SIZE: usize = 32768; // 32 KB stack per process (+ 64-byte bottom guard canary!)

pub const ProcState = enum(u8) {
    unused = 0,
    ready = 1,
    running = 2,
    sleeping = 3,
    zombie = 4,
    sin_city = 5, // Retired user context

    pub fn shortName(self: ProcState) []const u8 {
        return switch (self) {
            .unused => "FREE",
            .ready => "RDY ",
            .running => "RUN ",
            .sleeping => "SLP ",
            .zombie => "ZOMB",
            .sin_city => "SINC",
        };
    }
};

pub const ProcFn = *const fn (arg: usize) callconv(.c) void;

pub const CAP_STDOUT: u32 = posix_vfs.CAP_STDOUT;
pub const CAP_CLOCK: u32 = posix_vfs.CAP_CLOCK;
pub const CAP_SLEEP: u32 = posix_vfs.CAP_SLEEP;
pub const CAP_FS_READ: u32 = posix_vfs.CAP_FS_READ;
pub const CAP_DEV_VSYNC: u32 = posix_vfs.CAP_DEV_VSYNC;
pub const CAP_DEV_INPUT: u32 = posix_vfs.CAP_DEV_INPUT;
pub const CAP_DEV_DISPLAY: u32 = posix_vfs.CAP_DEV_DISPLAY;
pub const CAP_ALL: u32 = posix_vfs.CAP_ALL;

pub const PCB = struct {
    pid: u32 = 0,
    parent_pid: u32 = 0,
    state: ProcState = .unused,
    priority: u8 = 2, // 0=realtime, 1=interactive, 2=normal, 3=idle
    core_affinity: i8 = -1, // -1 = any worker core (1..3), 0..3 = pinned
    running_core: u8 = 255,
    is_kernel: bool = true,
    domain_id: u8 = 0, // 0 = Kernel SVC, 1..8 = Hardware-isolated ARMv7 USR MMU Domain!
    shm_domain_mask: u8 = 0, // Bits 0..3 = hardware-enforced SHM MMU Domains 9..12!
    reaped: bool = false,
    sandbox_base: usize = 0, // 0x0600_0000 + slot*1MB (validated on every SVC pointer!)
    image_crc32: u32 = 0,
    caps: u32 = CAP_ALL,
    fds: posix_vfs.FdTable = .{},
    part: rt.TimePartition = .{},
    pulses: rt.PulseQueue = .{},
    kill_requested: bool = false,
    exit_code: i32 = 0,
    sp: usize = 0,
    ticks_total: u64 = 0,
    ticks_window: u32 = 0,
    run_us_total: u64 = 0, // OSDI '26 Blink: exact microsecond runtime (no sampling bias!)
    run_us_window: u64 = 0,
    wcet_budget_us: u64 = 0, // Hardware CNTP WCET fuse (0 = unbounded, >0 = banish to Sin City on overrun!)
    cpu_pct: u8 = 0,
    wake_us: u64 = 0,
    entry_arg: usize = 0,
    name_len: usize = 0,
    name: [20]u8 = @splat(0),

    pub fn nameSlice(self: *const PCB) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn setName(self: *PCB, s: []const u8) void {
        const n = @min(s.len, self.name.len);
        @memcpy(self.name[0..n], s[0..n]);
        self.name_len = n;
    }
};

pub const CoreStats = struct {
    online: bool = false,
    ticks_total: u64 = 0,
    ticks_busy: u64 = 0,
    win_start_us: u64 = 0,
    win_busy_us: u64 = 0, // OSDI '26 Blink: exact active microseconds per core!
    last_switch_us: u64 = 0,
    load_pct: u8 = 0,
    cur_slot: usize = 0,
    ctx_switches: u64 = 0,
};

// OSDI '26 kSTEP: Deterministic lock-free scheduler context-switch trace ring!
pub const TraceEvent = struct {
    t_us: u64 = 0,
    core: u8 = 0,
    reason: u8 = 0, // 0=IRQ preempt, 1=YIELD/SLEEP
    from_pid: u16 = 0,
    to_pid: u16 = 0,
};
const TRACE_CAP: usize = 64;
var trace_ring: [TRACE_CAP]TraceEvent = @splat(.{});
var trace_seq: u32 = 0;

// OSDI '26 Xkernel: Live-tunable scheduling policy (0 = Priority RR, 1 = Pure Fair RR)
var sched_policy: u32 = 0;
pub fn isFair() bool {
    return @atomicLoad(u32, &sched_policy, .acquire) != 0;
}
pub fn setFair(fair: bool) void {
    @atomicStore(u32, &sched_policy, @intFromBool(fair), .release);
}

fn recordTraceLocked(t_us: u64, cid: u32, reason: u8, from_pid: u32, to_pid: u32) void {
    trace_ring[trace_seq % TRACE_CAP] = .{
        .t_us = t_us,
        .core = @truncate(cid),
        .reason = reason,
        .from_pid = @truncate(from_pid),
        .to_pid = @truncate(to_pid),
    };
    trace_seq +%= 1;
}

// Global scheduler state (protected by sched_lock)
var sched_lock: smp.SpinLock = .{};
pub var procs: [MAX_PROCS]PCB = @splat(.{});
var pi_table: rt.PiTable = .{};
var shm_table: posix_shm.ShmTable = .{};
var last_pulse_vsync_seq: u32 = 0;
var proc_stacks: [MAX_PROCS][STACK_SIZE]u8 align(16) = undefined;
pub var core_stats: [4]CoreStats = @splat(.{});
var next_pid: u32 = 1;
pub var total_jiffies: u64 = 0;
pub var syscall_count: u64 = 0;
var initialized: bool = false;

// Hardware Security Audit Vault (updated live by Cortex-A7 silicon fault traps & SVC guards!)
pub var sec_faults_blocked: u32 = 0;
pub var sec_last_pid: u32 = 0;
pub var sec_last_addr: u32 = 0;
pub var sec_last_fsr: u32 = 0;
pub var sec_last_pc: u32 = 0;
pub var sec_last_domain: u8 = 0;
pub var sec_last_kind_len: usize = 0;
pub var sec_last_kind: [12]u8 = @splat(0);
pub var sec_last_proc_len: usize = 0;
pub var sec_last_proc: [20]u8 = @splat(0);

fn recordSecurityTrapLocked(kind: []const u8, pid: u32, proc_name: []const u8, dom: u8, fsr: u32, addr: u32, pc: u32) void {
    sec_faults_blocked +%= 1;
    sec_last_pid = pid;
    sec_last_addr = addr;
    sec_last_fsr = fsr;
    sec_last_pc = pc;
    sec_last_domain = dom;
    const kl = @min(kind.len, sec_last_kind.len);
    @memcpy(sec_last_kind[0..kl], kind[0..kl]);
    sec_last_kind_len = kl;
    const pl = @min(proc_name.len, sec_last_proc.len);
    @memcpy(sec_last_proc[0..pl], proc_name[0..pl]);
    sec_last_proc_len = pl;
}

inline fn applyProcDacr(slot: usize) void {
    if (!hw.IS_ARMV7) return;
    if (slot < MAX_PROCS and !procs[slot].is_kernel and procs[slot].domain_id > 0) {
        mmu.setDacr(mmu.dacrForUserAndShm(procs[slot].domain_id, procs[slot].shm_domain_mask));
    } else {
        mmu.setDacr(mmu.DACR_KERNEL);
    }
}

fn releaseProcShmLocked(p: *PCB) void {
    var s: u3 = 0;
    while (s < posix_shm.MAX_SHM_REGIONS) : (s += 1) {
        if ((p.shm_domain_mask & (@as(u8, 1) << s)) != 0) {
            shm_table.release(s);
        }
    }
    p.shm_domain_mask = 0;
    for (&p.fds.slots) |*f| {
        if (f.kind == .shm_obj) {
            shm_table.release(f.last_seq);
            f.* = .{};
        }
    }
}

// Live POSIX syscall numbers (ARM EABI conventions + Phase A VFS/Clocks/Poll!)
pub const SYS_EXIT: u32 = 1;
pub const SYS_READ: u32 = 3;
pub const SYS_WRITE: u32 = 4;
pub const SYS_OPEN: u32 = 5;
pub const SYS_CLOSE: u32 = 6;
pub const SYS_LSEEK: u32 = 19;
pub const SYS_GETPID: u32 = 20;
pub const SYS_MUNMAP: u32 = 91;
pub const SYS_FSTAT: u32 = 108;
pub const SYS_WAITPID: u32 = 114;
pub const SYS_YIELD: u32 = 158;
pub const SYS_USLEEP: u32 = 162;
pub const SYS_POLL: u32 = 168;
pub const SYS_MMAP2: u32 = 192;
pub const SYS_CLOCK_GETTIME: u32 = 263;
pub const SYS_CLOCK_US: u32 = 265;
pub const SYS_CLOCK_NANOSLEEP: u32 = 266;
pub const SYS_GETCPU: u32 = 345;
pub const SYS_SET_PARTITION: u32 = 350;
pub const SYS_PULSE_SEND: u32 = 351;
pub const SYS_PI_MUTEX: u32 = 352;
pub const SYS_POSIX_SPAWN: u32 = 353;
pub const SYS_SHM_OPEN: u32 = 354;
pub const SYS_TANDEM_VOTE: u32 = 355;
pub const SYS_SET_PRIO: u32 = 356;

// POSIX-callable wrappers (invoke real ARM `svc #0` on ARMv7!)
pub fn posixWrite(fd: u32, buf: []const u8) i32 {
    if (!hw.IS_ARMV7) return @intCast(buf.len);
    return svc3(SYS_WRITE, fd, @intFromPtr(buf.ptr), buf.len);
}

pub fn posixGetPid() u32 {
    if (!hw.IS_ARMV7) return 1;
    return @bitCast(svc0(SYS_GETPID));
}

pub fn posixGetCpu() u32 {
    if (!hw.IS_ARMV7) return 0;
    return @bitCast(svc0(SYS_GETCPU));
}

pub fn posixUsleep(usec: u32) void {
    if (!hw.IS_ARMV7) {
        hw.delayUs(usec);
        return;
    }
    _ = svc1(SYS_USLEEP, usec);
}

pub fn posixYield() void {
    if (!hw.IS_ARMV7) return;
    _ = svc0(SYS_YIELD);
}

pub fn posixClockUs() u32 {
    if (!hw.IS_ARMV7) return @truncate(hw.nowUs());
    return @bitCast(svc0(SYS_CLOCK_US));
}

inline fn svc0(nr: u32) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (nr),
        : .{ .r1 = true, .r2 = true, .r3 = true, .r12 = true, .lr = true, .memory = true });
}

inline fn svc1(nr: u32, a0: u32) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (nr),
          [p0] "{r0}" (a0),
        : .{ .r1 = true, .r2 = true, .r3 = true, .r12 = true, .lr = true, .memory = true });
}

inline fn svc3(nr: u32, a0: u32, a1: u32, a2: u32) i32 {
    return asm volatile ("svc #0"
        : [ret] "={r0}" (-> i32),
        : [n] "{r7}" (nr),
          [p0] "{r0}" (a0),
          [p1] "{r1}" (a1),
          [p2] "{r2}" (a2),
        : .{ .r3 = true, .r12 = true, .lr = true, .memory = true });
}

/// Yield a kernel worker until its next timer tick. Save the wake deadline
/// under the same lock as retirement so another core cannot dispatch early.
pub fn sleepWorker() void {
    const flags = sched_lock.lockIrqSave();
    const slot = core_stats[smp.coreId()].cur_slot;
    procs[slot].wake_us = hw.nowUs() + 100;
    sched_lock.unlockIrqRestore(flags);
    const yield_now = @extern(*const fn () callconv(.c) void, .{ .name = "remox_yield_now" });
    yield_now();
}

/// Idle thread for secondary cores (Cores 1..3): sleeps in WFI until next 10ms timer IRQ!
fn idleThreadMain(arg: usize) callconv(.c) void {
    const cid: u32 = @truncate(arg);
    while (true) {
        if (smp.isParkRequested()) {
            smp.enterParkStub(cid);
        }
        asm volatile ("wfi" ::: .{ .memory = true });
    }
}

/// Real-time Core 1 (OS-1: 3D-COMPUTE) asynchronous geometry & Quake SMP blit callback!
pub var core1_geom_pump: ?*const fn () callconv(.c) void = null;
pub var core1_fast_wake: u32 = 0; // Set to 1 during Quake SMP blit so Core 1 wakes via WFE/SEV in <50ns!

/// Built-in REMOX SMP Core 1 Asynchronous 3D Geometry & Demo Engine (pinned to Core 1!)
fn core1ComputeMain(_: usize) callconv(.c) void {
    while (true) {
        if (smp.isParkRequested()) smp.enterParkStub(1);
        multikernel.beat(1);
        if (core1_geom_pump) |pump_fn| {
            pump_fn();
        }
        if (@atomicLoad(u32, &core1_fast_wake, .acquire) != 0) {
            asm volatile ("wfe" ::: .{ .memory = true });
            continue;
        }
        // Sleep via tickless one-shot CNTP timer instead of blocking Core 1 in `wfi`!
        // Lets PL0 real-time tasks yield in ~1 us and wakes `os1-3d-geom` deterministically.
        const period_us: u64 = if (@atomicLoad(u32, &@import("vchiq.zig").v3d_running, .acquire) != 0) 400 else 4000;
        sleepUntilUs(1, hw.nowUs() + period_us);
    }
}

/// Real-time Core 2 (OS-2: AUDIO/VAULT) audio DSP callback registered by main.zig!
/// Keeps 44.1 kHz HDMI MAI DMA ring buffer 100% fed even when Core 0 runs 10 FPS QuickJS!
pub var core2_audio_pump: ?*const fn () callconv(.c) void = null;

/// Built-in REMOX SMP Core 2 Real-Time Audio DSP & Non-Blocking SD Vault Worker (pinned to Core 2!)
fn kworkerMain(_: usize) callconv(.c) void {
    while (true) {
        if (smp.isParkRequested()) smp.enterParkStub(2);
        multikernel.beat(2);
        if (core2_audio_pump) |pump_fn| {
            pump_fn();
        }
        // Run any queued background SD card CoW flash on Core 2 (zero freeze on Core 0 UI/mouse/network!)
        fat32.core2VaultPump(core2_audio_pump);
        // Priority-1 250 Hz tickless sleep: preempts any PL0 load/fork-bomb while freeing Core 2 for Tandem!
        sleepUntilUs(2, hw.nowUs() + 4000);
    }
}

/// Exit trampoline placed in LR of every newly spawned process stack frame!
export fn procExitTrampoline() callconv(.c) noreturn {
    exitCurrentProcess(0);
}

pub fn exitCurrentProcess(code: i32) noreturn {
    const cid = smp.coreId();
    const flags = sched_lock.lockIrqSave();
    const slot = core_stats[cid].cur_slot;
    if (slot < MAX_PROCS and procs[slot].pid != 0) {
        // Release any SHM domains & PI mutexes held by this process and wake blocked waiters!
        releaseProcShmLocked(&procs[slot]);
        var woken: [rt.MAX_PI_MUTEXES]usize = undefined;
        const wn = pi_table.releaseAllOwned(slot, &woken);
        for (0..wn) |wi| {
            const w = woken[wi];
            if (procs[w].state == .sleeping) {
                procs[w].wake_us = 0;
                procs[w].state = .ready;
            }
        }
        // This CPU is still executing on the task's stack. Publish the
        // reusable slot only after saving context in retireSliceLocked.
        procs[slot].kill_requested = true;
        procs[slot].exit_code = code;
    }
    sched_lock.unlockIrqRestore(flags);

    // Yield away forever (scheduler will never re-pick a ZOMBIE PCB)
    while (true) {
        if (hw.IS_ARMV7) {
            const remox_yield_now = @extern(*const fn () callconv(.c) void, .{ .name = "remox_yield_now" });
            remox_yield_now();
        }
        asm volatile ("wfi");
    }
}

/// Build an initial ARMv7 SVC or Hardware-Isolated USR stack frame (84 words = 336 bytes):
///   [sp +   0..127] d0..d15     (32 words = 0)
///   [sp + 128..255] d16..d31    (32 words = 0)
///   [sp + 256..263] sp_usr,lr_u (2 words)
///   [sp + 264..271] fpscr,pad   (2 words = 0)
///   [sp + 272..327] r0..r12,lr  (14 words: r0 = arg, lr_svc = procExitTrampoline)
///   [sp + 328..335] pc, cpsr    (2 words: 0x53 = SVC kernel, 0x50 = isolated USR mode!)
fn craftInitialStackEx(slot: usize, entry_addr: usize, arg: usize, is_user: bool, sp_usr: usize, lr_usr: usize) usize {
    // Stamp 64-byte stack-overflow canary at the bottom of every thread's stack!
    const canary: [*]u32 = @ptrCast(@alignCast(&proc_stacks[slot][0]));
    for (0..16) |ci| canary[ci] = 0xDEAD_BEEF ^ @as(u32, @intCast(slot));
    const top = (@intFromPtr(&proc_stacks[slot][0]) + STACK_SIZE) & ~@as(usize, 7);
    const frame_words: usize = 84; // 336 bytes (8-byte aligned!)
    const sp = top - frame_words * 4;
    const words: [*]u32 = @ptrFromInt(sp);
    @memset(words[0..frame_words], 0);

    words[64] = @truncate(sp_usr);
    words[65] = @truncate(lr_usr);
    words[68] = @truncate(arg); // r0
    words[81] = if (is_user) 0 else @intFromPtr(&procExitTrampoline); // lr_svc
    words[82] = @truncate(entry_addr); // pc
    words[83] = if (is_user) 0x0000_0050 else 0x0000_0053; // USR (0x10) vs SVC (0x13), IRQ enabled!
    return sp;
}

fn craftInitialStack(slot: usize, entry: ProcFn, arg: usize) usize {
    return craftInitialStackEx(slot, @intFromPtr(entry), arg, false, 0, 0);
}

/// Spawn a hardware-isolated ARMv7 USR-mode process locked inside its own 1 MB MMU Domain (1..8)!
pub fn spawnUserSandbox(name: []const u8, entry_addr: usize, sandbox_base: usize, domain_id: u8, arg: usize) u32 {
    return spawnUserSandboxWithWcet(name, entry_addr, sandbox_base, domain_id, arg, 0);
}

fn sandboxBusyLocked(base: usize) bool {
    for (&procs) |*p| {
        if (p.is_kernel or p.sandbox_base != base) continue;
        switch (p.state) {
            .running, .ready, .sleeping => return true,
            else => {},
        }
    }
    return false;
}

pub fn sandboxBusy(base: usize) bool {
    const flags = sched_lock.lockIrqSave();
    defer sched_lock.unlockIrqRestore(flags);
    return sandboxBusyLocked(base);
}

/// Spawn a hardware-isolated ARMv7 USR-mode process with an optional hardware CNTP WCET fuse (`wcet_budget_us`)!
/// If it exceeds `wcet_budget_us` or hits an MMU/UNDEF trap, The Matrix Judge permanently banishes it to Sin City!
pub fn spawnUserSandboxWithWcet(name: []const u8, entry_addr: usize, sandbox_base: usize, domain_id: u8, arg: usize, wcet_budget_us: u64) u32 {
    return spawnBound(name, entry_addr, sandbox_base, domain_id, arg, wcet_budget_us, null);
}

/// Set up a private reply channel before another core can dispatch the PID.
/// The callback runs under the scheduler lock and must never block.
pub fn spawnBound(name: []const u8, entry_addr: usize, sandbox_base: usize, domain_id: u8, arg: usize, wcet_budget_us: u64, bind: ?*const fn (u32) void) u32 {
    return spawnBoundWithCrc(name, entry_addr, sandbox_base, domain_id, arg, wcet_budget_us, 0, bind);
}

pub fn spawnBoundWithCrc(name: []const u8, entry_addr: usize, sandbox_base: usize, domain_id: u8, arg: usize, wcet_budget_us: u64, image_crc32: u32, bind: ?*const fn (u32) void) u32 {
    return spawnBoundEx(name, entry_addr, sandbox_base, domain_id, arg, wcet_budget_us, image_crc32, 0, bind);
}

pub const MAX_USER_PROCS: usize = 6; // Hard fork-bomb cap: always reserves >= 3 PCB slots for system/Tandem!

pub fn spawnBoundEx(name: []const u8, entry_addr: usize, sandbox_base: usize, domain_id: u8, arg: usize, wcet_budget_us: u64, image_crc32: u32, parent_pid: u32, bind: ?*const fn (u32) void) u32 {
    return spawnBoundPinned(name, entry_addr, sandbox_base, domain_id, arg, wcet_budget_us, image_crc32, parent_pid, -1, false, bind);
}

pub fn spawnBoundPinned(
    name: []const u8,
    entry_addr: usize,
    sandbox_base: usize,
    domain_id: u8,
    arg: usize,
    wcet_budget_us: u64,
    image_crc32: u32,
    parent_pid: u32,
    pinned_core: i8,
    allow_concurrent: bool,
    bind: ?*const fn (u32) void,
) u32 {
    const flags = sched_lock.lockIrqSave();
    defer sched_lock.unlockIrqRestore(flags);

    if (!allow_concurrent and sandboxBusyLocked(sandbox_base)) return 0;

    // Fork-bomb immunity: enforce hard cap on active non-kernel user processes!
    var active_user: usize = 0;
    for (4..MAX_PROCS) |k| {
        if (!procs[k].is_kernel and (procs[k].state == .ready or procs[k].state == .running or procs[k].state == .sleeping)) {
            active_user += 1;
        }
    }
    if (active_user >= MAX_USER_PROCS) return 0;

    var slot: ?usize = null;
    var i: usize = 4;
    while (i < MAX_PROCS) : (i += 1) {
        if (procs[i].state == .unused) {
            slot = i;
            break;
        }
    }
    if (slot == null) {
        i = 4;
        while (i < MAX_PROCS) : (i += 1) {
            if (procs[i].state == .zombie or procs[i].state == .sin_city) {
                slot = i;
                break;
            }
        }
    }
    const s = slot orelse return 0;
    const pid = next_pid;
    next_pid +%= 1;

    // Per-PCB isolated 16 KiB user stack inside RW+XN pages (zero collision for Tandem / concurrent spawn!);
    // page 255 holds the immutable RX exit trampoline!
    const user_tramp: usize = sandbox_base + 0x000F_FFE0;
    const user_sp: usize = sandbox_base + 0x000F_EFF0 - ((s - 4) * 0x4000);

    const init_prio: u8 = if (pinned_core >= 1) 1 else 2;
    procs[s] = .{
        .pid = pid,
        .parent_pid = parent_pid,
        .state = .ready,
        .priority = init_prio,
        .core_affinity = pinned_core,
        .running_core = 255,
        .is_kernel = false,
        .domain_id = domain_id,
        .sandbox_base = sandbox_base,
        .image_crc32 = image_crc32,
        .caps = posix_vfs.CAP_DEFAULT_USER,
        .sp = craftInitialStackEx(s, entry_addr, arg, hw.IS_ARMV7, user_sp, user_tramp),
        .wcet_budget_us = wcet_budget_us,
        .entry_arg = arg,
    };
    procs[s].fds.initStdio(procs[s].caps);
    procs[s].pulses.clear();
    pi_table.resetSlot(s, procs[s].priority);
    procs[s].setName(name);
    if (bind) |f| f(pid);
    return pid;
}

/// Ruthlessly banish a misbehaving USR-mode (EL0) process to SIN CITY:
///   1. Permanently seals PCB state as `.sin_city` (never rescheduled).
///   2. Invalidates the saved stack and clears the first and last 64 KiB.
///   3. Records its crime into The Foundation's immutable Sin City Tribunal Ring.
fn banishToSinCityLocked(
    slot: usize,
    cid: u32,
    crime: foundation.SinCityCrime,
    fault_pc: u32,
    fault_addr: u32,
    fsr_or_us: u32,
) void {
    if (slot >= MAX_PROCS or procs[slot].is_kernel or procs[slot].pid == 0) return;
    const p = &procs[slot];
    const pid = p.pid;
    const dom = p.domain_id;
    const sbase = p.sandbox_base;
    var name_copy: [20]u8 = @splat(0);
    const nlen = p.name_len;
    @memcpy(name_copy[0..nlen], p.name[0..nlen]);

    p.state = .sin_city;
    p.exit_code = -99;
    p.running_core = 255;
    p.kill_requested = false;
    p.sp = 0;
    p.pulses.clear();
    releaseProcShmLocked(p);
    var woken: [rt.MAX_PI_MUTEXES]usize = undefined;
    const wn = pi_table.releaseAllOwned(slot, &woken);
    for (0..wn) |wi| {
        const w = woken[wi];
        if (procs[w].state == .sleeping) {
            procs[w].wake_us = 0;
            procs[w].state = .ready;
        }
    }

    // Disarm execute permissions (RW+XN) in Stage-2 and wipe criminal's sandbox (or stack slice if shared)!
    mmu.setDacr(mmu.DACR_KERNEL);
    var wiped: u32 = 0;
    if (sbase >= 0x0600_0000 and sbase < 0x0680_0000) {
        const sptr: [*]u8 = @ptrFromInt(sbase);
        if (!sandboxBusyLocked(sbase)) {
            const hyp_el2 = @import("hyp_el2.zig");
            if (hyp_el2.isStage2Active()) {
                const app_slot: u32 = @intCast((sbase - 0x0600_0000) >> 20);
                _ = hyp_el2.setAppPermissions(app_slot, 0);
            }
            @memset(sptr[0 .. 64 * 1024], 0);
            @memset(sptr[1024 * 1024 - 64 * 1024 .. 1024 * 1024], 0);
            wiped = 128 * 1024;
        } else if (slot >= 4) {
            const stack_top = 0x000F_F000 - ((slot - 4) * 0x4000);
            @memset(sptr[stack_top - 0x4000 .. stack_top], 0);
            wiped = 16 * 1024;
        }
    }
    hw.dsb();

    const verdict = foundation.recordSinCityBanishment(
        pid,
        name_copy[0..nlen],
        p.image_crc32,
        cid,
        dom,
        crime,
        fault_pc,
        fault_addr,
        fsr_or_us,
        wiped,
    );
    log_mod.logFmt("[SIN-CITY] {s} PID={d} ({s} USR/D{d} C{d}) crime={s} strikes={d}/3 pc=0x{X:0>8} addr=0x{X:0>8} wiped={d}KB!", .{
        if (verdict.banished_permanently) "BANISHED-FOREVER" else "PROBATION",
        pid,
        name_copy[0..nlen],
        dom,
        cid,
        crime.label(),
        verdict.strikes,
        fault_pc,
        fault_addr,
        wiped / 1024,
    });
}

/// Initialize the REMOX PCB table, Core 0 main process, per-core idle threads, and kworker.
pub fn init() void {
    const flags = sched_lock.lockIrqSave();
    defer sched_lock.unlockIrqRestore(flags);

    for (&procs) |*p| p.* = .{};
    for (&core_stats) |*cs| cs.* = .{};
    pi_table = .{};
    shm_table = .{};
    next_pid = 1;

    // Slot 0: PID 1 = Core 0 Master UI / Desktop / Net / Audio OS thread (pinned to Core 0)
    procs[0] = .{
        .pid = 1,
        .state = .running,
        .priority = 1,
        .core_affinity = 0,
        .running_core = 0,
        .is_kernel = true,
    };
    procs[0].fds.initStdio(CAP_ALL);
    pi_table.resetSlot(0, procs[0].priority);
    procs[0].setName("remox-ui");
    const boot_us = hw.nowUs();
    core_stats[0].online = true;
    core_stats[0].cur_slot = 0;
    core_stats[0].win_start_us = boot_us;
    core_stats[0].last_switch_us = boot_us;
    next_pid = 2;

    // Slots 1..3: Per-core Idle threads for Cores 1, 2, 3 (priority 3)
    if (hw.IS_ARMV7) {
        var c: usize = 1;
        while (c < 4) : (c += 1) {
            procs[c] = .{
                .pid = 0, // Special idle PID
                .state = .ready,
                .priority = 3,
                .core_affinity = @intCast(c),
                .running_core = 255,
                .is_kernel = true,
                .sp = craftInitialStack(c, idleThreadMain, c),
            };
            var nb: [12]u8 = undefined;
            const nm = std.fmt.bufPrint(&nb, "idle/{d}", .{c}) catch "idle";
            procs[c].setName(nm);
            pi_table.resetSlot(c, procs[c].priority);
        }
    }

    @atomicStore(bool, &initialized, true, .release);
}

/// Spawn a new kernel or user process onto the SMP scheduler! Returns PID (or 0 if full).
pub fn spawn(name: []const u8, entry: ProcFn, arg: usize, priority: u8, affinity: i8, is_kernel: bool) u32 {
    const flags = sched_lock.lockIrqSave();
    defer sched_lock.unlockIrqRestore(flags);

    // Find an unused (or zombie) slot starting at slot 4 (slots 0..3 reserved for Core 0 + idle1..3)
    var slot: ?usize = null;
    var i: usize = 4;
    while (i < MAX_PROCS) : (i += 1) {
        if (procs[i].state == .unused) {
            slot = i;
            break;
        }
    }
    if (slot == null) {
        // Reclaim a ZOMBIE slot if all slots are occupied
        i = 4;
        while (i < MAX_PROCS) : (i += 1) {
            if (procs[i].state == .zombie) {
                slot = i;
                break;
            }
        }
    }
    const s = slot orelse return 0;

    const pid = next_pid;
    next_pid +%= 1;
    if (next_pid < 2) next_pid = 2;

    procs[s] = .{
        .pid = pid,
        .state = .ready,
        .priority = priority,
        .core_affinity = affinity,
        .running_core = 255,
        .is_kernel = is_kernel,
        .sp = craftInitialStack(s, entry, arg),
        .entry_arg = arg,
    };
    procs[s].fds.initStdio(CAP_ALL);
    pi_table.resetSlot(s, procs[s].priority);
    procs[s].setName(name);
    return pid;
}

/// Start built-in SMP background daemon(s) after secondary cores are awake.
pub fn startSystemDaemons() void {
    if (!hw.IS_ARMV7) return;
    _ = spawn("os1-3d-geom", core1ComputeMain, 0, 2, 1, true);
    // Priority 1 so 44.1 kHz HDMI audio DMA always preempts user apps & fork bombs with 0 glitch!
    _ = spawn("os2-audio", kworkerMain, 0, 1, 2, true);
    // Dedicated OS-3 Immortal Debugger & Live Video Streamer pinned EXCLUSIVELY to Core 3!
    _ = spawn("os3-dbg-vid", multikernel.core3ImmortalDebuggerMain, 0, 0, 3, true);
}

/// Check whether a PID is still live (ready, running, or sleeping).
pub fn isPidAlive(pid: u32) bool {
    if (pid == 0) return false;
    const flags = sched_lock.lockIrqSave();
    defer sched_lock.unlockIrqRestore(flags);
    for (1..MAX_PROCS) |i| {
        if (procs[i].pid == pid and (procs[i].state == .ready or procs[i].state == .running or procs[i].state == .sleeping)) {
            return true;
        }
    }
    return false;
}

/// Terminate a user/background process by PID (cannot kill PID 0 or PID 1!).
pub fn killPid(pid: u32) bool {
    if (pid <= 1) return false;
    const flags = sched_lock.lockIrqSave();
    defer sched_lock.unlockIrqRestore(flags);

    var i: usize = 4;
    while (i < MAX_PROCS) : (i += 1) {
        if (procs[i].pid == pid and procs[i].state != .unused) {
            if (procs[i].is_kernel) return false;
            if (procs[i].state == .running) {
                // Mark for immediate preemption death on its next 10ms tick
                procs[i].kill_requested = true;
                procs[i].exit_code = -9;
            } else {
                procs[i].state = .zombie;
                procs[i].exit_code = -9;
                procs[i].running_core = 255;
            }
            return true;
        }
    }
    return false;
}

/// Emergency Network Deadman helper: terminates any non-kernel worker pinned to `core`
/// if `lan9514-rx` is ever starved, restoring remote SSH/hotload recoverability immediately!
pub fn killUnprotectedOnCore(core: u8) u32 {
    const flags = sched_lock.lockIrqSave();
    defer sched_lock.unlockIrqRestore(flags);
    var killed: u32 = 0;
    var i: usize = 4;
    while (i < MAX_PROCS) : (i += 1) {
        if (procs[i].state != .unused and !procs[i].is_kernel and (procs[i].core_affinity == @as(i8, @intCast(core)) or procs[i].running_core == core)) {
            if (procs[i].state == .running) {
                procs[i].kill_requested = true;
                procs[i].exit_code = -9;
            } else {
                procs[i].state = .zombie;
                procs[i].exit_code = -9;
                procs[i].running_core = 255;
            }
            killed += 1;
        }
    }
    return killed;
}

/// Called by Cores 1..3 after MMU + VBAR + Timer are initialized. Never returns!
pub fn enterSecondaryScheduler(cid: u32) noreturn {
    if (!hw.IS_ARMV7) while (true) {};

    // Wait until Core 0 finishes sched.init()
    while (!@atomicLoad(bool, &initialized, .acquire)) {
        hw.delayUs(100);
    }

    const flags = sched_lock.lockIrqSave();
    const now_us = hw.nowUs();
    core_stats[cid].online = true;
    core_stats[cid].cur_slot = cid; // Start on this core's idle thread (slot 1..3)
    core_stats[cid].win_start_us = now_us;
    core_stats[cid].last_switch_us = now_us;
    procs[cid].state = .running;
    procs[cid].running_core = @truncate(cid);
    const first_sp = procs[cid].sp;
    sched_lock.unlockIrqRestore(flags);

    const remox_enter_task = @extern(*const fn (usize) callconv(.c) noreturn, .{ .name = "remox_enter_task" });
    remox_enter_task(first_sp);
}

const Rotation = @import("rotation.zig").Rotation;
var rotation: [4]Rotation = @splat(.{});

/// Internal helper (called with sched_lock held): pick next READY process for `cid` (1..3).
/// Honors INTEGRITY periodic throttling, Priority Inheritance (`pi_table.eff_prio`), and Xkernel policy!
fn pickNextSlotLocked(cid: u32, now_us: u64) usize {
    var best_slot: usize = cid; // Default fallback: this core's idle thread (slot 1..3)
    var best_prio: u8 = 4;
    const fair = isFair();
    const isolated = foundation.isIsolated(cid);

    for (1..MAX_PROCS) |idx| {
        const p = &procs[idx];
        if (p.state != .ready or (isolated and !p.is_kernel)) continue;
        if (p.part.isThrottled(now_us)) continue;
        // Core 3 is reserved EXCLUSIVELY for OS-3 Immortal Debugger (affinity == 3)!
        if (cid == 3 and p.core_affinity != 3) continue;
        if (p.core_affinity >= 0 and @as(u32, @intCast(p.core_affinity)) != cid) continue;
        // CPU 1 shares normal rotation when there is no geometry work.
        // During V3D it must meet the deadline for the next vertex buffer.
        const rendering = p.is_kernel and p.core_affinity == 1 and p.priority == 2 and
            @atomicLoad(u32, &@import("vchiq.zig").v3d_running, .acquire) != 0;
        const raw_prio = if (rendering) 1 else pi_table.eff_prio[idx];
        const eff_prio = @import("foundation_policy.zig").rank(raw_prio, fair);
        if (rotation[cid].better(eff_prio, idx, best_prio, best_slot)) {
            best_prio = eff_prio;
            best_slot = idx;
        }
    }
    rotation[cid].selected(best_prio, best_slot);
    return best_slot;
}

/// OSDI '26 Blink: charge exact microsecond runtime to `cur_slot` and `core_stats[cid]`; returns `dt_us`.
fn accountBlinkLocked(cid: u32, now_us: u64) u64 {
    const cs = &core_stats[cid];
    if (cs.last_switch_us == 0) cs.last_switch_us = now_us;
    if (cs.win_start_us == 0) cs.win_start_us = now_us;
    const dt_us = now_us -% cs.last_switch_us;
    cs.last_switch_us = now_us;

    const cur_slot = cs.cur_slot;
    const is_idle = (cur_slot >= 1 and cur_slot <= 3);
    if (!is_idle and cur_slot < MAX_PROCS) {
        const p = &procs[cur_slot];
        if (!p.is_kernel) {
            const canary: [*]const u32 = @ptrCast(@alignCast(&proc_stacks[cur_slot][0]));
            if (canary[0] != (0xDEAD_BEEF ^ @as(u32, @intCast(cur_slot)))) {
                p.state = .zombie;
                sec_faults_blocked +%= 1;
            }
        }
    }
    if (!is_idle) {
        cs.win_busy_us +%= dt_us;
    }
    if (cur_slot < MAX_PROCS) {
        procs[cur_slot].run_us_total +%= dt_us;
        procs[cur_slot].run_us_window +%= dt_us;
    }

    // Recompute exact 1-second microsecond utilization window (zero tick-sampling bias!)
    const win_dt = now_us -% cs.win_start_us;
    if (win_dt >= 1_000_000) {
        cs.load_pct = @intCast(@min((cs.win_busy_us * 100) / win_dt, 100));
        cs.win_busy_us = 0;
        cs.win_start_us = now_us;
        if (cid == 0) {
            for (&procs) |*p| {
                if (p.state != .unused) {
                    p.cpu_pct = @intCast(@min((p.run_us_window * 100) / win_dt, 100));
                    p.run_us_window = 0;
                }
            }
        }
    }
    return dt_us;
}

// Voluntary yields and timer preemption charge both cumulative WCET and INTEGRITY periodic budgets.
fn retireSliceLocked(cid: u32, cur_slot: usize, cur_sp: usize, now_us: u64, dt_us: u64) void {
    const p = &procs[cur_slot];
    if (!p.is_kernel and p.wcet_budget_us > 0 and p.run_us_total >= p.wcet_budget_us) {
        const fault_pc: u32 = if (cur_sp != 0) @as([*]const u32, @ptrFromInt(cur_sp))[82] else 0;
        banishToSinCityLocked(cur_slot, cid, .wcet_overrun, fault_pc, @truncate(p.wcet_budget_us), @truncate(p.run_us_total));
        return;
    }
    if (!p.is_kernel and p.part.enabled) {
        switch (p.part.charge(now_us, dt_us)) {
            .ok => {},
            .throttle => |wake_us| {
                if (p.wake_us == 0 or wake_us > p.wake_us) p.wake_us = wake_us;
            },
            .sin_city => {
                const fault_pc: u32 = if (cur_sp != 0) @as([*]const u32, @ptrFromInt(cur_sp))[82] else 0;
                banishToSinCityLocked(cur_slot, cid, .wcet_overrun, fault_pc, @truncate(p.part.budget_us), p.part.overruns_total);
                return;
            },
        }
    }
    if (p.kill_requested) {
        p.state = .zombie;
        p.running_core = 255;
        p.kill_requested = false;
    } else if (p.state == .running) {
        p.state = if (p.wake_us != 0 or pi_table.waiting_on[cur_slot] >= 0) .sleeping else .ready;
        p.running_core = 255;
    }
}

/// Wake all sleeping processes whose microsecond deadline has arrived.
fn wakeExpiredSleepersLocked(now_us: u64) void {
    var i: usize = 4;
    while (i < MAX_PROCS) : (i += 1) {
        if (procs[i].state == .sleeping and pi_table.waiting_on[i] < 0 and procs[i].wake_us != 0 and now_us >= procs[i].wake_us) {
            procs[i].wake_us = 0;
            procs[i].state = .ready;
        }
    }
}

/// Program tickless one-shot `CNTP_TVAL` on worker cores (1, 2) for the earliest upcoming sleeper
/// or throttled periodic-partition wakeup, bounded above by `quantum_ms`.
fn rearmTicklessTimerLocked(cid: u32, now_us: u64) void {
    if (cid != 1 and cid != 2) return;
    const max_us: u32 = smp.quantum_ms * 1000;
    var best_us: u32 = max_us;
    var i: usize = 4;
    while (i < MAX_PROCS) : (i += 1) {
        const p = &procs[i];
        if (p.core_affinity >= 0 and @as(u32, @intCast(p.core_affinity)) != cid) continue;
        if (p.state == .sleeping and pi_table.waiting_on[i] < 0 and p.wake_us != 0) {
            if (p.wake_us <= now_us) {
                best_us = 10;
                break;
            }
            const rem: u32 = @intCast(@min(p.wake_us - now_us, @as(u64, max_us)));
            if (rem < best_us) best_us = rem;
        } else if (p.state == .ready and p.part.enabled and p.part.isThrottled(now_us)) {
            const win_end = p.part.window_start_us + p.part.period_us;
            const rem: u32 = if (win_end <= now_us) 10 else @intCast(@min(win_end - now_us, @as(u64, max_us)));
            if (rem < best_us) best_us = rem;
        }
    }
    smp.armCoreTimerUs(cid, best_us);
}

// Exact silicon hardware Timer IRQ response latency stats per core (from -CNTP_TVAL in 19.2 MHz ticks!)
pub const IrqLatStats = struct {
    min_ticks: u32 = 0xFFFF_FFFF,
    max_ticks: u32 = 0,
    sum_ticks: u64 = 0,
    samples: u32 = 0,
};
pub var irq_lat_stats: [4]IrqLatStats = @splat(.{});

/// Preemptive Timer IRQ Scheduler Entry (called from `remox_irq_entry` in start_v7.S!).
export fn remoxIrqPreempt(cid: u32, cur_sp: usize) callconv(.c) usize {
    // 0. Sample EXACT hardware timer IRQ latency (-CNTP_TVAL) BEFORE re-arming!
    //    Include `tv == 0` (sub-1-tick / <1us hardware IRQ response!) so fast entries aren't excluded.
    if (hw.IS_ARMV7 and cid < 4 and initialized) {
        const tv = smp.readCntpTval();
        if (tv <= 0) {
            const lag: u32 = @intCast(-tv);
            if (lag < 50_000) {
                const st = &irq_lat_stats[cid];
                if (lag < st.min_ticks) st.min_ticks = lag;
                if (lag > st.max_ticks) st.max_ticks = lag;
                st.sum_ticks +%= lag;
                st.samples +%= 1;
            }
        }
    }
    // 1. Re-arm THIS core's ARM Generic Physical Timer (refined to tickless one-shot below for Cores 1/2!)
    smp.rearmCoreTimer();

    if (cid >= 4 or !initialized) return cur_sp;

    // Sample Core 0's live PC/LR/SP/CPSR from the 84-word IRQ stack frame for Core 3 JTAG-like crash dumps!
    if (cid == 0 and cur_sp != 0) {
        const frame: [*]const u32 = @ptrFromInt(cur_sp);
        multikernel.sampleCore0Regs(frame[82], frame[81], @truncate(cur_sp), frame[83]);
        // Live Self-Healing Reincarnation: if OS-3 commanded OS-0 to resurrect from a hung loop,
        // hijack Core 0 right here in hardware IRQ context (zero locks held!) -> fresh Desktop!
        if (hw.IS_ARMV7 and multikernel.isCore0ReincarnateRequested()) {
            const reinc = @extern(*const fn () callconv(.c) noreturn, .{ .name = "remox_core0_reincarnate" });
            reinc();
        }
    }

    // 2. If Core 0 requested hot-reload park, secondary cores park cleanly right now!
    if (cid != 0 and smp.isParkRequested()) {
        smp.enterParkStub(cid);
    }

    const now_us = hw.nowUs();
    sched_lock.lock();
    defer sched_lock.unlock();

    // Update global jiffies, broadcast QNX VSync Pulses, & wake sleeping/throttled processes
    if (cid == 0) {
        total_jiffies +%= 1;
        const vs = currentVsyncEvent();
        if (vs.seq != last_pulse_vsync_seq) {
            last_pulse_vsync_seq = vs.seq;
            var j: usize = 4;
            while (j < MAX_PROCS) : (j += 1) {
                if (procs[j].state == .unused or procs[j].state == .zombie or procs[j].state == .sin_city) continue;
                if ((procs[j].pulses.subscribed_mask & (@as(u8, 1) << rt.PULSE_VSYNC)) != 0) {
                    procs[j].pulses.push(.{ .code = rt.PULSE_VSYNC, .priority = 1, .value = vs.seq, .timestamp_us = now_us });
                    if (procs[j].state == .sleeping and pi_table.waiting_on[j] < 0 and !procs[j].part.isThrottled(now_us)) {
                        procs[j].wake_us = 0;
                        procs[j].state = .ready;
                    }
                }
            }
        }
    }
    if (cid <= 2) {
        wakeExpiredSleepersLocked(now_us);
    }

    const cs = &core_stats[cid];
    cs.ticks_total +%= 1;
    // The worker loop owns its heartbeat. Timer delivery alone is insufficient.
    const cur_slot = cs.cur_slot;
    if (cur_slot < MAX_PROCS) procs[cur_slot].ticks_total +%= 1;

    // Exact Blink microsecond accounting!
    const dt_us = accountBlinkLocked(cid, now_us);

    // Core 0 stays pinned on remox-ui (slot 0) so HDMI/USB/Net stay rock-solid
    if (cid == 0) return cur_sp;

    // Cores 1..3: True Preemptive Context Switch + Periodic Partition & WCET Enforcement!
    const from_pid = procs[cur_slot].pid;
    procs[cur_slot].sp = cur_sp;
    retireSliceLocked(cid, cur_slot, cur_sp, now_us, dt_us);

    const next_slot = pickNextSlotLocked(cid, now_us);
    procs[next_slot].state = .running;
    procs[next_slot].running_core = @truncate(cid);
    cs.cur_slot = next_slot;
    if (next_slot != cur_slot) {
        cs.ctx_switches +%= 1;
        recordTraceLocked(now_us, cid, 0, from_pid, procs[next_slot].pid);
    }
    applyProcDacr(next_slot);
    rearmTicklessTimerLocked(cid, hw.nowUs());
    return procs[next_slot].sp;
}

/// Voluntary Yield Context Switch (called from `remox_yield_now` in start_v7.S!).
export fn remoxYieldSwitch(cid: u32, cur_sp: usize) callconv(.c) usize {
    if (cid == 0 or cid >= 4 or !initialized) return cur_sp;

    const now_us = hw.nowUs();
    sched_lock.lock();
    defer sched_lock.unlock();

    if (cid <= 2) wakeExpiredSleepersLocked(now_us);

    const dt_us = accountBlinkLocked(cid, now_us);

    const cs = &core_stats[cid];
    const cur_slot = cs.cur_slot;
    const from_pid = procs[cur_slot].pid;
    procs[cur_slot].sp = cur_sp;
    retireSliceLocked(cid, cur_slot, cur_sp, now_us, dt_us);

    const next_slot = pickNextSlotLocked(cid, now_us);
    procs[next_slot].state = .running;
    procs[next_slot].running_core = @truncate(cid);
    cs.cur_slot = next_slot;
    if (next_slot != cur_slot) {
        cs.ctx_switches +%= 1;
        recordTraceLocked(now_us, cid, 1, from_pid, procs[next_slot].pid);
    }
    applyProcDacr(next_slot);
    rearmTicklessTimerLocked(cid, hw.nowUs());
    return procs[next_slot].sp;
}

// Confused-deputy defense: validate that a user pointer range lies strictly inside the process's
// 1 MiB isolated sandbox (and never inside sealed RX code/trampoline pages when `write_to_user` is true).
fn validateUserBuf(p: *const PCB, ptr: u32, len: usize, write_to_user: bool) bool {
    if (p.is_kernel) return ptr != 0;
    if (len == 0) return true;
    const sb = p.sandbox_base;
    const stride = @import("app_loader.zig").APP_SLOT_STRIDE;
    if (ptr < sb) {
        const fl = sched_lock.lockIrqSave();
        recordSecurityTrapLocked("SVC-ESC", p.pid, p.nameSlice(), p.domain_id, 0xE014, ptr, 0);
        sched_lock.unlockIrqRestore(fl);
        return false;
    }
    const off: usize = ptr - sb;
    if (len > stride or off > stride - len) {
        const fl = sched_lock.lockIrqSave();
        recordSecurityTrapLocked("SVC-ESC", p.pid, p.nameSlice(), p.domain_id, 0xE014, ptr, 0);
        sched_lock.unlockIrqRestore(fl);
        return false;
    }
    if (write_to_user and hw.IS_ARMV7) {
        const hyp_el2 = @import("hyp_el2.zig");
        if (hyp_el2.isStage2Active() and sb >= 0x0600_0000 and sb < 0x0680_0000) {
            const app_slot = (sb - 0x0600_0000) >> 20;
            const rx_pages = hyp_el2.hyp_manifest.app_wx_pages[app_slot];
            if (rx_pages != 0 and (off < rx_pages * 4096 or off + len > 255 * 4096)) {
                const fl = sched_lock.lockIrqSave();
                recordSecurityTrapLocked("SVC-WX", p.pid, p.nameSlice(), p.domain_id, 0xE015, ptr, 0);
                sched_lock.unlockIrqRestore(fl);
                return false;
            }
        }
    }
    return true;
}

fn readUserCstr(p: *const PCB, ptr: u32, out: *[64]u8) ?[]const u8 {
    if (!validateUserBuf(p, ptr, 1, false)) return null;
    const stride = @import("app_loader.zig").APP_SLOT_STRIDE;
    const max_scan: usize = if (p.is_kernel) 64 else @min(64, stride - (ptr - p.sandbox_base));
    const src: [*]const u8 = @ptrFromInt(ptr);
    var i: usize = 0;
    while (i < max_scan) : (i += 1) {
        const c = src[i];
        if (c == 0) return out[0..i];
        out[i] = c;
    }
    return null;
}

fn currentVsyncEvent() posix_vfs.VsyncEvent {
    const mbox = @import("mailbox.zig");
    const seq: u32 = @truncate(@as(*const volatile u64, &mbox.vsync_hw_count).*);
    const w: u16 = @truncate(@min(@atomicLoad(u32, &multikernel.rescue_fb_w, .monotonic), 65535));
    const h: u16 = @truncate(@min(@atomicLoad(u32, &multikernel.rescue_fb_h, .monotonic), 65535));
    return .{
        .seq = if (seq != 0) seq else @truncate(hw.nowUs() / 16_667),
        .width = w,
        .height = h,
        .timestamp_us = hw.nowUs(),
    };
}

fn currentInputEvent() posix_vfs.InputEvent {
    const usb = @import("usb_eth.zig");
    const seq = @atomicLoad(u32, &usb.hid_ticks, .monotonic);
    return .{
        .seq = seq,
        .timestamp_us = @truncate(hw.nowUs()),
    };
}

fn fillUrandom(dst: []u8) void {
    var seed: u64 = hw.nowUs() ^ (@as(u64, smp.coreId() + 1) << 32) ^ (@as(u64, syscall_count) << 16);
    if (hw.IS_ARMV7) seed ^= foundation.readCntpct();
    for (dst) |*b| {
        // SplitMix64 step (fast, non-blocking, zero PL2 vault exposure)
        seed +%= 0x9E37_79B9_7F4A_7C15;
        var z = seed;
        z = (z ^ (z >> 30)) *% 0xBF58_476D_1CE4_E5B9;
        z = (z ^ (z >> 27)) *% 0x94D0_49BB_1331_11EB;
        b.* = @truncate(z ^ (z >> 31));
    }
}

fn pollFdRevents(p: *const PCB, entry: *const posix_vfs.FdEntry, events: i16) i16 {
    var rev: i16 = 0;
    switch (entry.kind) {
        .unused => return posix_vfs.POLLNVAL,
        .dev_null, .dev_zero, .dev_clock, .dev_urandom, .dev_display, .dev_v3d, .dev_audio, .shm_obj => {
            if ((events & posix_vfs.POLLIN) != 0 and (entry.rights & posix_vfs.RIGHT_READ) != 0) rev |= posix_vfs.POLLIN;
            if ((events & posix_vfs.POLLOUT) != 0 and (entry.rights & posix_vfs.RIGHT_WRITE) != 0) rev |= posix_vfs.POLLOUT;
        },
        .dev_console => {
            if ((events & posix_vfs.POLLOUT) != 0 and (entry.rights & posix_vfs.RIGHT_WRITE) != 0) rev |= posix_vfs.POLLOUT;
        },
        .dev_vsync => {
            if ((events & posix_vfs.POLLIN) != 0) {
                const ev = currentVsyncEvent();
                if (ev.seq != entry.last_seq) rev |= posix_vfs.POLLIN;
            }
        },
        .dev_input => {
            if ((events & posix_vfs.POLLIN) != 0) {
                const ev = currentInputEvent();
                if (ev.seq != entry.last_seq) rev |= posix_vfs.POLLIN;
            }
        },
        .dev_pulse => {
            if ((events & posix_vfs.POLLIN) != 0 and !p.pulses.isEmpty()) rev |= posix_vfs.POLLIN;
        },
        .fs_file => {
            if ((events & posix_vfs.POLLIN) != 0 and entry.offset <= entry.file_size) rev |= posix_vfs.POLLIN;
        },
    }
    return rev;
}

fn sleepUntilUs(cid: u32, wake_us: u64) void {
    const now = hw.nowUs();
    if (wake_us <= now) return;
    if (cid == 0) {
        hw.delayUs(wake_us - now);
        return;
    }
    const flags = sched_lock.lockIrqSave();
    const slot = core_stats[cid].cur_slot;
    if (slot >= 4 and slot < MAX_PROCS) {
        procs[slot].wake_us = wake_us;
    }
    sched_lock.unlockIrqRestore(flags);
    if (hw.IS_ARMV7) {
        const remox_yield_now = @extern(*const fn () callconv(.c) void, .{ .name = "remox_yield_now" });
        remox_yield_now();
    }
}

/// Genuine ARMv7 POSIX SVC #0 Syscall Dispatcher (called from `remox_svc_entry` in start_v7.S!).
export fn remoxSvcDispatch(nr: u32, a0: u32, a1: u32, a2: u32) callconv(.c) i32 {
    const cid = smp.coreId();
    syscall_count +%= 1;

    switch (nr) {
        SYS_GETPID => {
            const slot = core_stats[cid].cur_slot;
            return @intCast(procs[slot].pid);
        },
        SYS_GETCPU => return @intCast(cid),
        SYS_CLOCK_US => return @bitCast(@as(u32, @truncate(hw.nowUs()))),
        @import("uhd.zig").page_call, @import("uhd.zig").strip_call, @import("uhd.zig").submit_call, @import("uhd.zig").sample_call, @import("uhd.zig").overlay_call => {
            const uhd = @import("uhd.zig");
            const slot = core_stats[cid].cur_slot;
            if (slot < 4 or slot >= MAX_PROCS or procs[slot].is_kernel) return -1;
            const p = &procs[slot];
            if (nr == uhd.page_call) return uhd.pollPage(p.pid);
            if (nr == uhd.strip_call) {
                const limit = @min(@import("matrix_services.zig").arm_limit, uhd.strip_end);
                if (limit < uhd.live_required) return -12;
                const pixels: [*]u32 = @ptrFromInt(uhd.back);
                const primary: [*]u32 = @ptrFromInt(uhd.base);
                return uhd.submitRow(p.pid, p.sandbox_base, @import("app_loader.zig").APP_SLOT_STRIDE, a0, a1, a2, .{
                    .primary = primary[0 .. uhd.page_bytes / 4],
                    .secondary = pixels[0 .. (limit - uhd.back) / 4],
                });
            }
            if (nr != uhd.submit_call) return uhd.exchange(p.pid, p.sandbox_base, @import("app_loader.zig").APP_SLOT_STRIDE, a0, nr == uhd.overlay_call);
            return uhd.submit(p.pid, p.sandbox_base, @import("app_loader.zig").APP_SLOT_STRIDE, a0, a1, a2);
        },
        SYS_OPEN => {
            const slot = core_stats[cid].cur_slot;
            if (slot >= MAX_PROCS) return posix_vfs.EBADF;
            const p = &procs[slot];
            var path_buf: [64]u8 = undefined;
            const path = readUserCstr(p, a0, &path_buf) orelse return posix_vfs.EFAULT;
            const resolved = posix_vfs.resolvePath(path);
            const open_flags = a1;
            switch (resolved) {
                .invalid => return posix_vfs.EACCES,
                .device => |kind| {
                    const rights = posix_vfs.openRights(kind, p.caps, open_flags) orelse return posix_vfs.EPERM;
                    const fd = p.fds.allocFd() orelse return posix_vfs.EMFILE;
                    p.fds.slots[fd] = .{
                        .kind = kind,
                        .rights = rights,
                        .flags = open_flags,
                        .last_seq = if (kind == .dev_vsync) currentVsyncEvent().seq else if (kind == .dev_input) currentInputEvent().seq else 0,
                    };
                    if (kind == .dev_pulse) {
                        const fl = sched_lock.lockIrqSave();
                        p.pulses.subscribed_mask |= (@as(u8, 1) << rt.PULSE_VSYNC);
                        sched_lock.unlockIrqRestore(fl);
                    }
                    return @intCast(fd);
                },
                .fs_rel => |rel| {
                    const rights = posix_vfs.openRights(.fs_file, p.caps, open_flags) orelse return posix_vfs.EPERM;
                    const fsize = remoxfs.statFileSize(rel) orelse return posix_vfs.ENOENT;
                    const fd = p.fds.allocFd() orelse return posix_vfs.EMFILE;
                    p.fds.slots[fd] = .{
                        .kind = .fs_file,
                        .rights = rights,
                        .flags = open_flags,
                        .offset = 0,
                        .file_size = fsize,
                    };
                    p.fds.slots[fd].setPath(rel);
                    return @intCast(fd);
                },
            }
        },
        SYS_CLOSE => {
            const slot = core_stats[cid].cur_slot;
            if (slot >= MAX_PROCS) return posix_vfs.EBADF;
            const fd: i32 = @bitCast(a0);
            if (procs[slot].fds.get(fd)) |e| {
                if (e.kind == .shm_obj) {
                    const fl = sched_lock.lockIrqSave();
                    shm_table.release(e.last_seq);
                    sched_lock.unlockIrqRestore(fl);
                }
            }
            return procs[slot].fds.close(fd);
        },
        SYS_READ => {
            const slot = core_stats[cid].cur_slot;
            if (slot >= MAX_PROCS) return posix_vfs.EBADF;
            const p = &procs[slot];
            const entry = p.fds.get(@bitCast(a0)) orelse return posix_vfs.EBADF;
            if ((entry.rights & posix_vfs.RIGHT_READ) == 0) return posix_vfs.EPERM;
            const len: usize = @min(a2, 4096);
            if (len == 0) return 0;
            if (!validateUserBuf(p, a1, len, true)) return posix_vfs.EFAULT;
            const dst: [*]u8 = @ptrFromInt(a1);
            switch (entry.kind) {
                .unused, .dev_console => return posix_vfs.EBADF,
                .dev_null => return 0,
                .dev_zero => {
                    @memset(dst[0..len], 0);
                    return @intCast(len);
                },
                .dev_vsync => {
                    if (len < @sizeOf(posix_vfs.VsyncEvent)) return posix_vfs.EINVAL;
                    const ev = currentVsyncEvent();
                    entry.last_seq = ev.seq;
                    const bytes = std.mem.asBytes(&ev);
                    @memcpy(dst[0..bytes.len], bytes);
                    return @intCast(bytes.len);
                },
                .dev_clock => {
                    if (len < @sizeOf(posix_vfs.Timespec)) return posix_vfs.EINVAL;
                    const ts = posix_vfs.Timespec.fromUs(hw.nowUs());
                    const bytes = std.mem.asBytes(&ts);
                    @memcpy(dst[0..bytes.len], bytes);
                    return @intCast(bytes.len);
                },
                .dev_urandom => {
                    fillUrandom(dst[0..len]);
                    return @intCast(len);
                },
                .dev_input => {
                    if (len < @sizeOf(posix_vfs.InputEvent)) return posix_vfs.EINVAL;
                    const ev = currentInputEvent();
                    entry.last_seq = ev.seq;
                    const bytes = std.mem.asBytes(&ev);
                    @memcpy(dst[0..bytes.len], bytes);
                    return @intCast(bytes.len);
                },
                .dev_display => {
                    if (len < @sizeOf(posix_vfs.VsyncEvent)) return posix_vfs.EINVAL;
                    const ev = currentVsyncEvent();
                    const bytes = std.mem.asBytes(&ev);
                    @memcpy(dst[0..bytes.len], bytes);
                    return @intCast(bytes.len);
                },
                .dev_pulse => {
                    if (len < @sizeOf(rt.Pulse)) return posix_vfs.EINVAL;
                    const fl = sched_lock.lockIrqSave();
                    const popped = p.pulses.pop();
                    sched_lock.unlockIrqRestore(fl);
                    const pulse = popped orelse return posix_vfs.EAGAIN;
                    const bytes = std.mem.asBytes(&pulse);
                    @memcpy(dst[0..bytes.len], bytes);
                    return @intCast(bytes.len);
                },
                .dev_v3d => {
                    if (len < @sizeOf(posix_vfs.V3dInfo)) return posix_vfs.EINVAL;
                    const v3d = @import("v3d.zig");
                    const info = posix_vfs.V3dInfo{
                        .ready = if (v3d.info.available) 1 else 0,
                        .qpus = v3d.info.total_qpus,
                        .gpu_mhz = v3d.info.v3d_hz / 1_000_000,
                        .frames = v3d.info.frames_rendered,
                        .triangles = v3d.info.last_tris,
                        .render_us = v3d.info.last_ren_us,
                    };
                    const bytes = std.mem.asBytes(&info);
                    @memcpy(dst[0..bytes.len], bytes);
                    return @intCast(bytes.len);
                },
                .dev_audio, .shm_obj => return posix_vfs.EBADF,
                .fs_file => {
                    var chunk: [512]u8 = undefined;
                    const to_read = @min(len, chunk.len);
                    const got = remoxfs.readRange(entry.pathSlice(), entry.offset, chunk[0..to_read]) orelse return posix_vfs.ENOENT;
                    if (got > 0) {
                        @memcpy(dst[0..got], chunk[0..got]);
                        entry.offset += got;
                    }
                    return @intCast(got);
                },
            }
        },
        SYS_WRITE => {
            const slot = core_stats[cid].cur_slot;
            if (slot >= MAX_PROCS) return posix_vfs.EBADF;
            const p = &procs[slot];
            const entry = p.fds.get(@bitCast(a0)) orelse return posix_vfs.EBADF;
            if ((entry.rights & posix_vfs.RIGHT_WRITE) == 0) return posix_vfs.EPERM;
            const max_w: usize = if (entry.kind == .dev_audio) 4096 else 256;
            const len: usize = @min(a2, max_w);
            if (len == 0) return 0;
            if (!validateUserBuf(p, a1, len, false)) return posix_vfs.EFAULT;
            const ptr: [*]const u8 = @ptrFromInt(a1);
            switch (entry.kind) {
                .dev_null, .dev_zero => return @intCast(len),
                .dev_console => {
                    const slice = ptr[0..len];
                    hw.uartPuts(slice);
                    log_mod.append(slice);
                    return @intCast(len);
                },
                .dev_audio => {
                    const pushed = hdmi_audio.pushUserPcmBytes(ptr[0..len]);
                    return @intCast(pushed);
                },
                else => return posix_vfs.EBADF,
            }
        },
        SYS_LSEEK => {
            const slot = core_stats[cid].cur_slot;
            if (slot >= MAX_PROCS) return posix_vfs.EBADF;
            const entry = procs[slot].fds.get(@bitCast(a0)) orelse return posix_vfs.EBADF;
            return posix_vfs.seekEntry(entry, @bitCast(a1), a2);
        },
        SYS_FSTAT => {
            const slot = core_stats[cid].cur_slot;
            if (slot >= MAX_PROCS) return posix_vfs.EBADF;
            const p = &procs[slot];
            const entry = p.fds.get(@bitCast(a0)) orelse return posix_vfs.EBADF;
            if ((entry.rights & posix_vfs.RIGHT_STAT) == 0) return posix_vfs.EPERM;
            if (!validateUserBuf(p, a1, @sizeOf(posix_vfs.RemoxStat), true)) return posix_vfs.EFAULT;
            const st = posix_vfs.RemoxStat{
                .st_mode = (if (entry.kind == .fs_file) posix_vfs.S_IFREG else posix_vfs.S_IFCHR) | 0o444,
                .st_ino = @as(u32, @intFromEnum(entry.kind)) * 100 + a0,
                .st_size = if (entry.kind == .fs_file) entry.file_size else 0,
                .st_blksize = 4096,
                .st_blocks = if (entry.kind == .fs_file) (entry.file_size + 511) / 512 else 0,
                .st_rights = entry.rights,
                .st_dev_kind = @intFromEnum(entry.kind),
            };
            const dst: [*]u8 = @ptrFromInt(a1);
            @memcpy(dst[0..@sizeOf(posix_vfs.RemoxStat)], std.mem.asBytes(&st));
            return 0;
        },
        SYS_POLL => {
            const slot = core_stats[cid].cur_slot;
            if (slot >= MAX_PROCS) return posix_vfs.EBADF;
            const p = &procs[slot];
            const nfds: usize = a1;
            if (nfds == 0) return 0;
            if (nfds > posix_vfs.MAX_FDS) return posix_vfs.EINVAL;
            if (!validateUserBuf(p, a0, nfds * @sizeOf(posix_vfs.PollFd), true)) return posix_vfs.EFAULT;
            const timeout_ms: i32 = @bitCast(a2);
            const deadline_us: u64 = if (timeout_ms <= 0) 0 else hw.nowUs() + @as(u64, @intCast(timeout_ms)) * 1000;
            const fds_ptr: [*]align(1) posix_vfs.PollFd = @ptrFromInt(a0);

            while (true) {
                var ready_cnt: i32 = 0;
                for (0..nfds) |i| {
                    const pfd = fds_ptr[i];
                    const rev: i16 = if (pfd.fd < 0) 0 else if (p.fds.get(pfd.fd)) |e| pollFdRevents(p, e, pfd.events) else posix_vfs.POLLNVAL;
                    fds_ptr[i].revents = rev;
                    if (rev != 0) ready_cnt += 1;
                }
                if (ready_cnt > 0 or timeout_ms == 0) return ready_cnt;
                const now = hw.nowUs();
                if (timeout_ms > 0 and now >= deadline_us) return 0;
                const step = if (timeout_ms > 0) @min(deadline_us - now, 2000) else 2000;
                sleepUntilUs(cid, now + step);
            }
        },
        SYS_CLOCK_GETTIME => {
            const slot = core_stats[cid].cur_slot;
            if (slot >= MAX_PROCS) return posix_vfs.EBADF;
            const p = &procs[slot];
            if ((p.caps & CAP_CLOCK) == 0) return posix_vfs.EPERM;
            if (a0 != posix_vfs.CLOCK_REALTIME and a0 != posix_vfs.CLOCK_MONOTONIC) return posix_vfs.EINVAL;
            if (!validateUserBuf(p, a1, @sizeOf(posix_vfs.Timespec), true)) return posix_vfs.EFAULT;
            const ts = posix_vfs.Timespec.fromUs(hw.nowUs());
            const dst: [*]u8 = @ptrFromInt(a1);
            @memcpy(dst[0..@sizeOf(posix_vfs.Timespec)], std.mem.asBytes(&ts));
            return 0;
        },
        SYS_CLOCK_NANOSLEEP => {
            const slot = core_stats[cid].cur_slot;
            if (slot >= MAX_PROCS) return posix_vfs.EBADF;
            const p = &procs[slot];
            if ((p.caps & CAP_SLEEP) == 0) return posix_vfs.EPERM;
            if (a0 != posix_vfs.CLOCK_REALTIME and a0 != posix_vfs.CLOCK_MONOTONIC) return posix_vfs.EINVAL;
            if (!validateUserBuf(p, a2, @sizeOf(posix_vfs.Timespec), false)) return posix_vfs.EFAULT;
            var ts: posix_vfs.Timespec = undefined;
            const src: [*]const u8 = @ptrFromInt(a2);
            @memcpy(std.mem.asBytes(&ts), src[0..@sizeOf(posix_vfs.Timespec)]);
            const req_us = ts.toUs() orelse return posix_vfs.EINVAL;
            const wake_us: u64 = if ((a1 & posix_vfs.TIMER_ABSTIME) != 0) req_us else hw.nowUs() + req_us;
            sleepUntilUs(cid, wake_us);
            return 0;
        },
        SYS_USLEEP => {
            sleepUntilUs(cid, hw.nowUs() + @as(u64, a0));
            return 0;
        },
        SYS_YIELD => {
            if (cid != 0 and hw.IS_ARMV7) {
                const remox_yield_now = @extern(*const fn () callconv(.c) void, .{ .name = "remox_yield_now" });
                remox_yield_now();
            }
            return 0;
        },
        SYS_SET_PARTITION => {
            const slot = core_stats[cid].cur_slot;
            if (slot < 4 or slot >= MAX_PROCS) return posix_vfs.EPERM;
            const part = rt.TimePartition.configure(a0, a1, a2, hw.nowUs()) orelse return posix_vfs.EINVAL;
            const fl = sched_lock.lockIrqSave();
            procs[slot].part = part;
            sched_lock.unlockIrqRestore(fl);
            return 0;
        },
        SYS_PULSE_SEND => {
            const slot = core_stats[cid].cur_slot;
            if (slot >= MAX_PROCS) return posix_vfs.EBADF;
            const target_pid: u32 = if (a0 == 0) procs[slot].pid else a0;
            var woke_higher = false;
            {
                const fl = sched_lock.lockIrqSave();
                defer sched_lock.unlockIrqRestore(fl);
                for (4..MAX_PROCS) |idx| {
                    if (procs[idx].pid == target_pid and procs[idx].state != .unused and procs[idx].state != .zombie and procs[idx].state != .sin_city) {
                        procs[idx].pulses.push(.{
                            .code = @truncate(a1),
                            .priority = pi_table.eff_prio[slot],
                            .value = a2,
                            .timestamp_us = hw.nowUs(),
                        });
                        if (procs[idx].state == .sleeping and pi_table.waiting_on[idx] < 0 and !procs[idx].part.isThrottled(hw.nowUs())) {
                            procs[idx].wake_us = 0;
                            procs[idx].state = .ready;
                            if (pi_table.eff_prio[idx] < pi_table.eff_prio[slot]) woke_higher = true;
                        }
                        break;
                    }
                } else return posix_vfs.ENOENT;
            }
            if (woke_higher and cid != 0 and hw.IS_ARMV7) {
                const remox_yield_now = @extern(*const fn () callconv(.c) void, .{ .name = "remox_yield_now" });
                remox_yield_now();
            }
            return 0;
        },
        SYS_PI_MUTEX => {
            const slot = core_stats[cid].cur_slot;
            if (slot < 4 or slot >= MAX_PROCS) return posix_vfs.EPERM;
            const mid: usize = a1;
            if (mid >= rt.MAX_PI_MUTEXES) return posix_vfs.EINVAL;
            switch (a0) {
                0 => { // lock (blocking with Priority Inheritance & atomic ownership handoff!)
                    var waited = false;
                    while (true) {
                        const fl = sched_lock.lockIrqSave();
                        if (waited and pi_table.mutexes[mid].owner_slot == @as(i16, @intCast(slot))) {
                            sched_lock.unlockIrqRestore(fl);
                            return 0;
                        }
                        const res = pi_table.tryLockOrBoost(slot, mid, true);
                        sched_lock.unlockIrqRestore(fl);
                        switch (res) {
                            .acquired => return 0,
                            .deadlock => return posix_vfs.EINVAL,
                            .invalid => return posix_vfs.EINVAL,
                            .would_block => {
                                waited = true;
                                if (cid != 0 and hw.IS_ARMV7) {
                                    const remox_yield_now = @extern(*const fn () callconv(.c) void, .{ .name = "remox_yield_now" });
                                    remox_yield_now();
                                } else return posix_vfs.EAGAIN;
                            },
                        }
                    }
                },
                1 => { // trylock
                    const fl = sched_lock.lockIrqSave();
                    const res = pi_table.tryLockOrBoost(slot, mid, false);
                    sched_lock.unlockIrqRestore(fl);
                    return switch (res) {
                        .acquired => 0,
                        .would_block, .deadlock => posix_vfs.EAGAIN,
                        .invalid => posix_vfs.EINVAL,
                    };
                },
                2 => { // unlock (restores priority & immediately preempts to higher-priority waiter!)
                    const fl = sched_lock.lockIrqSave();
                    const owner_ok = pi_table.mutexes[mid].owner_slot == @as(i16, @intCast(slot));
                    if (!owner_ok) {
                        sched_lock.unlockIrqRestore(fl);
                        return posix_vfs.EPERM;
                    }
                    var woke_higher = false;
                    if (pi_table.unlock(slot, mid)) |w| {
                        if (procs[w].state == .sleeping) {
                            procs[w].wake_us = 0;
                            procs[w].state = .ready;
                        }
                        if (pi_table.eff_prio[w] < pi_table.eff_prio[slot]) woke_higher = true;
                    }
                    sched_lock.unlockIrqRestore(fl);
                    if (woke_higher and cid != 0 and hw.IS_ARMV7) {
                        const remox_yield_now = @extern(*const fn () callconv(.c) void, .{ .name = "remox_yield_now" });
                        remox_yield_now();
                    }
                    return 0;
                },
                else => return posix_vfs.EINVAL,
            }
        },
        SYS_SHM_OPEN => {
            const slot = core_stats[cid].cur_slot;
            if (slot >= MAX_PROCS) return posix_vfs.EBADF;
            const p = &procs[slot];
            if ((p.caps & posix_vfs.CAP_SHM) == 0) return posix_vfs.EPERM;
            var name_buf: [64]u8 = undefined;
            const name = readUserCstr(p, a0, &name_buf) orelse return posix_vfs.EFAULT;
            const create = (a1 & 0x40) != 0; // O_CREAT = 0x40
            const fl = sched_lock.lockIrqSave();
            const shm_idx = shm_table.open(name, create) orelse {
                sched_lock.unlockIrqRestore(fl);
                return posix_vfs.ENOENT;
            };
            const fd = p.fds.allocFd() orelse {
                shm_table.release(shm_idx);
                sched_lock.unlockIrqRestore(fl);
                return posix_vfs.EMFILE;
            };
            p.fds.slots[fd] = .{
                .kind = .shm_obj,
                .rights = posix_vfs.RIGHT_READ | posix_vfs.RIGHT_WRITE | posix_vfs.RIGHT_STAT,
                .flags = a1,
                .file_size = posix_shm.SHM_STRIDE,
                .last_seq = @intCast(shm_idx),
            };
            sched_lock.unlockIrqRestore(fl);
            return @intCast(fd);
        },
        SYS_MMAP2 => {
            // mmap(fd, len, prot) -> strictly W^X (forbids PROT_EXEC!), enables hardware SHM Domain 9..12!
            const slot = core_stats[cid].cur_slot;
            if (slot >= MAX_PROCS) return posix_vfs.EBADF;
            const p = &procs[slot];
            if ((p.caps & posix_vfs.CAP_SHM) == 0) return posix_vfs.EPERM;
            if (!posix_shm.ShmTable.validateMmap(a2, a1)) return posix_vfs.EACCES;
            const entry = p.fds.get(@bitCast(a0)) orelse return posix_vfs.EBADF;
            if (entry.kind != .shm_obj or entry.last_seq >= posix_shm.MAX_SHM_REGIONS) return posix_vfs.EINVAL;
            const s: u3 = @intCast(entry.last_seq);
            const fl = sched_lock.lockIrqSave();
            if ((p.shm_domain_mask & (@as(u8, 1) << s)) == 0) {
                p.shm_domain_mask |= (@as(u8, 1) << s);
                shm_table.regions[s].ref_count +|= 1;
            }
            applyProcDacr(slot);
            sched_lock.unlockIrqRestore(fl);
            return @bitCast(@as(u32, @truncate(posix_shm.ShmTable.baseAddr(s))));
        },
        SYS_MUNMAP => {
            const slot = core_stats[cid].cur_slot;
            if (slot >= MAX_PROCS) return posix_vfs.EBADF;
            const p = &procs[slot];
            const s_idx = posix_shm.ShmTable.slotForAddr(a0) orelse return posix_vfs.EINVAL;
            const s: u3 = @intCast(s_idx);
            const fl = sched_lock.lockIrqSave();
            if ((p.shm_domain_mask & (@as(u8, 1) << s)) != 0) {
                p.shm_domain_mask &= ~(@as(u8, 1) << s);
                shm_table.release(s);
                applyProcDacr(slot);
            }
            sched_lock.unlockIrqRestore(fl);
            return 0;
        },
        SYS_POSIX_SPAWN => {
            const slot = core_stats[cid].cur_slot;
            if (slot >= MAX_PROCS) return posix_vfs.EBADF;
            const p = &procs[slot];
            if ((p.caps & posix_vfs.CAP_SPAWN) == 0) return posix_vfs.EPERM;
            var name_buf: [64]u8 = undefined;
            const query = readUserCstr(p, a0, &name_buf) orelse return posix_vfs.EFAULT;
            const app_loader = @import("app_loader.zig");
            const app_slot = app_loader.ensureInstalled(query) orelse return posix_vfs.ENOENT;
            const child_pid = app_loader.launchWithBudgetParent(app_slot, a1, null, a2, p.pid);
            if (child_pid == 0) return posix_vfs.EAGAIN;
            return @intCast(child_pid);
        },
        SYS_SET_PRIO => {
            // set_prio(prio 0..2, core_pin: 0=keep, 1=any, 2=core1, 3=core2)
            const slot = core_stats[cid].cur_slot;
            if (slot < 4 or slot >= MAX_PROCS) return posix_vfs.EPERM;
            if (a0 > 2 or a1 > 3) return posix_vfs.EINVAL;
            var need_migrate = false;
            {
                const fl = sched_lock.lockIrqSave();
                defer sched_lock.unlockIrqRestore(fl);
                procs[slot].priority = @truncate(a0);
                pi_table.base_prio[slot] = @truncate(a0);
                if (pi_table.eff_prio[slot] > @as(u8, @truncate(a0))) {
                    pi_table.eff_prio[slot] = @truncate(a0);
                }
                if (a1 == 1) {
                    procs[slot].core_affinity = -1;
                } else if (a1 == 2) {
                    procs[slot].core_affinity = 1;
                    if (cid != 1) need_migrate = true;
                } else if (a1 == 3) {
                    procs[slot].core_affinity = 2;
                    if (cid != 2) need_migrate = true;
                }
            }
            if (need_migrate and cid != 0 and hw.IS_ARMV7) {
                const remox_yield_now = @extern(*const fn () callconv(.c) void, .{ .name = "remox_yield_now" });
                remox_yield_now();
            }
            return 0;
        },
        SYS_TANDEM_VOTE => {
            // tandem_vote(seq, words_ptr, word_count) -> Dual-Core Lockstep Voter (Core 1 <-> Core 2)!
            const slot = core_stats[cid].cur_slot;
            if (slot >= MAX_PROCS) return posix_vfs.EBADF;
            const p = &procs[slot];
            const tandem = @import("tandem.zig");
            if (a2 == 0 or a2 > tandem.MAX_WORDS) return posix_vfs.EINVAL;
            if (!validateUserBuf(p, a1, a2 * @sizeOf(i32), false)) return posix_vfs.EFAULT;
            var words: [tandem.MAX_WORDS]i32 = @splat(0);
            const src: [*]const u8 = @ptrFromInt(a1);
            @memcpy(std.mem.asBytes(&words)[0 .. a2 * @sizeOf(i32)], src[0 .. a2 * @sizeOf(i32)]);
            return tandem.submitAndWait(cid, p.pid, a0, words);
        },
        SYS_WAITPID => {
            // waitpid(pid_or_neg1, status_ptr_or_0, options) — WNOHANG = 1
            const slot = core_stats[cid].cur_slot;
            if (slot >= MAX_PROCS) return posix_vfs.EBADF;
            const p = &procs[slot];
            const want_pid: i32 = @bitCast(a0);
            if (a1 != 0 and !validateUserBuf(p, a1, 4, true)) return posix_vfs.EFAULT;
            const nohang = (a2 & 1) != 0;

            while (true) {
                const fl = sched_lock.lockIrqSave();
                var has_child = false;
                for (4..MAX_PROCS) |idx| {
                    const ch = &procs[idx];
                    if (ch.state == .unused or ch.reaped or ch.parent_pid != p.pid) continue;
                    if (want_pid > 0 and ch.pid != @as(u32, @intCast(want_pid))) continue;
                    has_child = true;
                    if (ch.state == .zombie or ch.state == .sin_city) {
                        const cpid = ch.pid;
                        const wstatus: i32 = if (ch.state == .sin_city) 9 else (@as(i32, ch.exit_code & 0xFF) << 8);
                        ch.reaped = true;
                        ch.parent_pid = 0;
                        sched_lock.unlockIrqRestore(fl);
                        if (a1 != 0) {
                            const out_p: *align(1) i32 = @ptrFromInt(a1);
                            out_p.* = wstatus;
                        }
                        return @intCast(cpid);
                    }
                }
                sched_lock.unlockIrqRestore(fl);
                if (!has_child) return posix_vfs.ENOENT;
                if (nohang) return 0;
                sleepUntilUs(cid, hw.nowUs() + 500);
            }
        },
        SYS_EXIT => {
            exitCurrentProcess(@bitCast(a0));
        },
        else => return posix_vfs.ENOSYS,
    }
}

/// Hardware Security Fault Trap (called from remox_trap_common in start_v7.S on DABT/PABT/UNDEF!):
/// Records exact faulting PID, MMU Domain, DFSR, DFAR & PC, vaporizes ONLY the offending USR
/// process, and immediately returns the next safe process SP so the core keeps running at 100%!
export fn remoxSecurityTrap(kind: u32, fsr: u32, far: u32, fault_pc: u32) callconv(.c) usize {
    const cid = smp.coreId();
    const kname: []const u8 = switch (kind) {
        1 => "UNDEF",
        3 => "PABT",
        4 => "MMU-DABT",
        else => "FAULT",
    };

    const flags = sched_lock.lockIrqSave();
    const cur_slot = core_stats[cid].cur_slot;
    const pid: u32 = if (cur_slot < MAX_PROCS) procs[cur_slot].pid else 0;
    const dom: u8 = if (cur_slot < MAX_PROCS) procs[cur_slot].domain_id else 0;
    var pname_buf: [20]u8 = @splat(0);
    var pname_len: usize = 0;
    if (cur_slot < MAX_PROCS) {
        const s = procs[cur_slot].nameSlice();
        pname_len = s.len;
        @memcpy(pname_buf[0..s.len], s);
        if (cid != 0 and procs[cur_slot].pid != 0) {
            const crime: foundation.SinCityCrime = switch (kind) {
                1 => .illegal_instruction,
                3 => .prefetch_abort,
                else => .mmu_domain_fault,
            };
            banishToSinCityLocked(cur_slot, cid, crime, fault_pc, far, fsr & 0xFFFF);
        }
    }
    recordSecurityTrapLocked(kname, pid, pname_buf[0..pname_len], dom, fsr, far, fault_pc);

    // If Core 0 itself hit a fatal kernel fault, silence DMA audio immediately & wait for OS-3 live reincarnation!
    if (cid == 0) {
        hdmi_audio.emergencyMute();
        sched_lock.unlockIrqRestore(flags);
        multikernel.reportCore0Crash(kname, fault_pc, 0, 0, 0x13, fsr, far);
        smp.disableIrq();
        smp.disableCoreTimer(0);
        multikernel.waitForCore3Reincarnation();
    }

    // Pick next healthy task on this core and switch DACR!
    const next_slot = if (cid != 0) pickNextSlotLocked(cid, hw.nowUs()) else 0;
    procs[next_slot].state = .running;
    procs[next_slot].running_core = @truncate(cid);
    core_stats[cid].cur_slot = next_slot;
    const next_sp = procs[next_slot].sp;
    applyProcDacr(next_slot);
    sched_lock.unlockIrqRestore(flags);

    log_mod.logFmt("[SEC-TRAP] {s} BLOCKED! PID={d} ({s} USR/D{d}) addr=0x{X:0>8} fsr=0x{X:0>4} pc=0x{X:0>8} -> KILLED!", .{
        kname, pid, pname_buf[0..pname_len], dom, far, fsr & 0xFFFF, fault_pc,
    });
    return next_sp;
}

/// Format Dinosaur-Book `ps` + OSDI '26 Blink + Hardware Isolation Domain table (`./tools/remo.py ps`).
pub fn formatPs(out: []u8) []const u8 {
    var pos: usize = 0;
    const pol_name: []const u8 = if (isFair()) "fair_rr" else "prio_rr";
    const hdr = std.fmt.bufPrint(
        out[pos..],
        "REMOX SMP CORES={d}  QUANTUM={d}ms ({s})  SYSCALLS={d}  SEC_TRAPS={d}\n" ++
            "C0:{d: >3}%  C1:{d: >3}%  C2:{d: >3}%  C3:{d: >3}%  (ctx={d}/{d}/{d}/{d})\n" ++
            "PID  ST   RING    CPU CORE    RUN_MS  NAME\n",
        .{
            smp.online_core_count,
            smp.quantum_ms,
            pol_name,
            syscall_count,
            sec_faults_blocked,
            core_stats[0].load_pct,
            core_stats[1].load_pct,
            core_stats[2].load_pct,
            core_stats[3].load_pct,
            core_stats[0].ctx_switches,
            core_stats[1].ctx_switches,
            core_stats[2].ctx_switches,
            core_stats[3].ctx_switches,
        },
    ) catch return out[0..pos];
    pos += hdr.len;

    const flags = sched_lock.lockIrqSave();
    defer sched_lock.unlockIrqRestore(flags);

    for (&procs) |*p| {
        if (p.state == .unused) continue;
        const core_ch: u8 = if (p.running_core < 4) ('0' + p.running_core) else '-';
        var rbuf: [8]u8 = undefined;
        const ring = if (p.is_kernel) "KRN/D0" else (std.fmt.bufPrint(&rbuf, "USR/D{d}", .{p.domain_id}) catch "USR   ");
        const line = std.fmt.bufPrint(
            out[pos..],
            "{d: >3}  {s} {s:<6} {d: >3}%   {c}  {d: >8}  {s}\n",
            .{ p.pid, p.state.shortName(), ring, p.cpu_pct, core_ch, p.run_us_total / 1000, p.nameSlice() },
        ) catch break;
        pos += line.len;
    }
    return out[0..pos];
}

/// Format OSDI '26 kSTEP deterministic scheduler context-switch trace (`./tools/remo.py trace`).
pub fn formatTrace(out: []u8) []const u8 {
    const flags = sched_lock.lockIrqSave();
    defer sched_lock.unlockIrqRestore(flags);

    var pos: usize = 0;
    const hdr = std.fmt.bufPrint(out[pos..], "kSTEP SCHEDULER TRACE (total_events={d}, showing last 24)\nTIME_US       CORE  WHY     SWITCH\n", .{trace_seq}) catch return out[0..0];
    pos += hdr.len;

    const count: u32 = @min(trace_seq, 24);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const idx = (trace_seq - count + i) % TRACE_CAP;
        const ev = trace_ring[idx];
        const why: []const u8 = if (ev.reason == 0) "IRQ  " else "YIELD";
        const line = std.fmt.bufPrint(
            out[pos..],
            "{d: >12}    C{d}  {s}  PID {d: >2} -> PID {d: >2}\n",
            .{ ev.t_us, ev.core, why, ev.from_pid, ev.to_pid },
        ) catch break;
        pos += line.len;
    }
    return out[0..pos];
}

/// Format INTEGRITY Periodic Time Partitions, QNX Pulses & Priority Inheritance telemetry (`ssh ... "rt"`).
pub fn formatRt(out: []u8) []const u8 {
    const flags = sched_lock.lockIrqSave();
    defer sched_lock.unlockIrqRestore(flags);

    var pos: usize = 0;
    const hdr = std.fmt.bufPrint(
        out[pos..],
        "REMOX THE MATRIX // PHASE-B REAL-TIME PARTITIONS, PULSES & PRIORITY INHERITANCE\n" ++
            "  PI MUTEXES : {d} slots | total_boosts={d}\n",
        .{ rt.MAX_PI_MUTEXES, pi_table.total_boosts },
    ) catch return out[0..0];
    pos += hdr.len;

    for (0..rt.MAX_PI_MUTEXES) |m| {
        const mx = pi_table.mutexes[m];
        if (mx.lock_count == 0 and mx.owner_slot < 0) continue;
        const line = std.fmt.bufPrint(
            out[pos..],
            "    M{d}: owner_slot={d} locks={d} contentions={d} pi_boosts={d}\n",
            .{ m, mx.owner_slot, mx.lock_count, mx.contentions, mx.boosts },
        ) catch break;
        pos += line.len;
    }

    const th = std.fmt.bufPrint(
        out[pos..],
        "  PID  PRIO(B/E)  PERIOD_US  BUDGET_US  OVERRUNS  PULSES(DEL/DRP)  NAME\n",
        .{},
    ) catch return out[0..pos];
    pos += th.len;

    for (&procs, 0..) |*p, idx| {
        if (p.state == .unused) continue;
        const line = std.fmt.bufPrint(
            out[pos..],
            "  {d:<3}  {d}/{d}        {d:>9}  {d:>9}  {d:>8}  {d:>6}/{d:<8}  {s}\n",
            .{
                p.pid,
                pi_table.base_prio[idx],
                pi_table.eff_prio[idx],
                p.part.period_us,
                p.part.budget_us,
                p.part.overruns_total,
                p.pulses.delivered,
                p.pulses.dropped,
                p.nameSlice(),
            },
        ) catch break;
        pos += line.len;
    }
    return out[0..pos];
}

pub fn resetGauntletHw() void {
    const fl = sched_lock.lockIrqSave();
    defer sched_lock.unlockIrqRestore(fl);
    irq_lat_stats = @splat(.{});
    pi_table.mutexes[3].boosts = 0;
}

/// Hardware-level microkernel & interrupt latency report (`gauntlet-hw` shell command):
///   1. Real calibrated Cortex-A7 clock speed via ARMv7 PMU `PMCCNTR`
///   2. Exact PL1 -> PL2 Foundation `HVC` hypercall round-trip cycles (`1000 x callHvcAttest`)
///   3. Exact silicon Hardware Timer IRQ entry latency (`-CNTP_TVAL` in ns & cycles across Cores 0..3)
pub fn formatGauntletHw(out: []u8) []const u8 {
    if (!hw.IS_ARMV7) {
        return std.fmt.bufPrint(out, "GAUNTLET_HW armv7=0\n", .{}) catch out[0..0];
    }
    // 1. Calibrate real CPU clock frequency via PMCCNTR over 2 ms
    const c_cal0 = smp.readPmccntr();
    hw.delayUs(2000);
    const c_cal1 = smp.readPmccntr();
    const cpu_mhz: u32 = @max((c_cal1 -% c_cal0) / 2000, 1);

    // 2. Measure 1,000 x PL1 -> PL2 Foundation HVC hypercall round-trips in exact CPU cycles!
    const hyp_el2 = @import("hyp_el2.zig");
    var hvc_cyc: u32 = 0;
    if (hyp_el2.isActive()) {
        // Warm I-cache
        _ = hyp_el2.callHvcAttest();
        const h0 = smp.readPmccntr();
        var k: u32 = 0;
        while (k < 1000) : (k += 1) {
            _ = hyp_el2.callHvcAttest();
        }
        const h1 = smp.readPmccntr();
        hvc_cyc = (h1 -% h0) / 1000;
    }
    const hvc_ns: u32 = (hvc_cyc * 1000) / cpu_mhz;

    // 3. Report exact silicon Hardware Timer IRQ entry latency (-CNTP_TVAL) on Core 1 (RT worker) & Core 0
    const hz: u64 = if (smp.timer_freq_hz != 0) smp.timer_freq_hz else 19_200_000;
    const s1 = irq_lat_stats[1];
    const min_ns: u32 = if (s1.samples > 0) @intCast((@as(u64, s1.min_ticks) * 1_000_000_000) / hz) else 0;
    const avg_ns: u32 = if (s1.samples > 0) @intCast(((s1.sum_ticks / s1.samples) * 1_000_000_000) / hz) else 0;
    const max_ns: u32 = if (s1.samples > 0) @intCast((@as(u64, s1.max_ticks) * 1_000_000_000) / hz) else 0;
    const s2 = irq_lat_stats[2];
    const c2_min_ns: u32 = if (s2.samples > 0) @intCast((@as(u64, s2.min_ticks) * 1_000_000_000) / hz) else 0;
    const c2_avg_ns: u32 = if (s2.samples > 0) @intCast(((s2.sum_ticks / s2.samples) * 1_000_000_000) / hz) else 0;
    const c2_max_ns: u32 = if (s2.samples > 0) @intCast((@as(u64, s2.max_ticks) * 1_000_000_000) / hz) else 0;

    return std.fmt.bufPrint(
        out,
        "[GAUNTLET-HW] cpu_mhz={d} hvc_cyc={d} hvc_ns={d} irq_c1_min_ns={d} irq_c1_avg_ns={d} irq_c1_max_ns={d} irq_c1_samples={d} irq_c2_min_ns={d} irq_c2_avg_ns={d} irq_c2_max_ns={d} irq_c2_samples={d} pi_boosts={d}\n",
        .{
            cpu_mhz,
            hvc_cyc,
            hvc_ns,
            min_ns,
            avg_ns,
            max_ns,
            s1.samples,
            c2_min_ns,
            c2_avg_ns,
            c2_max_ns,
            s2.samples,
            pi_table.mutexes[3].boosts,
        },
    ) catch out[0..0];
}
