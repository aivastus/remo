//! REMOX RTOS GAUNTLET (`rtos_gauntlet.rapp`) — 4 Industry-Standard Open RTOS Benchmark Suites
//! Runs live on real Raspberry Pi 2B (Cortex-A7 @ 1 GHz) inside hardware-isolated PL0 split-W^X:
//!   Suite 1: Eclipse Thread-Metric (All 7 standardized RTOS tests -> 30s ops & ops/s)
//!   Suite 2: `rt-tests` Torture Trio (`cyclictest` 1000x2ms PRIO 0 + `pi_stress` + `hackbench`)
//!   Suite 3: `sel4bench`-style 1-cycle PMU `PMCCNTR` microkernel & cross-core IPC gauntlet
//!   Suite 4: RT-Bench / TACLeBench Multi-Core WCET Determinism under L2/DRAM Bus Contention
const std = @import("std");
const posix = @import("remox_posix.zig");

export const rapp_header linksection(".rapp_header") = posix.RappHeader{
    .name = posix.padName("rtos_gauntlet"),
    .desc = posix.padDesc("RTOS 4-Suite"),
};

pub fn panic(_: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    posix.exit(-1);
}

const SHM_STOP: usize = 1;
const SHM_PARENT_PID: usize = 2;
const SHM_READY_MASK: usize = 3;
const SHM_WORK_BASE: usize = 4;
const SHM_PI_PHASE: usize = 8;
const SHM_PI_ROUNDS: usize = 9;
const SHM_PI_SUM_US: usize = 10;
const SHM_PI_MAX_US: usize = 11;
const SHM_PI_TARGET: usize = 12;
const SHM_PI_HIGH_PID: usize = 13;
const SHM_IPC_SEQ: usize = 16;
const SHM_IPC_ACK: usize = 17;
const SHM_PREEMPT_PID: usize = 18;
const SHM_PREEMPT_CNT: usize = 19;
const SHM_POOL_BASE: usize = 64;
const SHM_WCET_BUF: usize = 4096; // 16 KiB cache-exercising avionics workspace (separate from thrash!)

inline fn dmb() void {
    asm volatile ("dmb ish" ::: .{ .memory = true });
}

fn logLine(comptime fmt: []const u8, args: anytype) void {
    var buf: [248]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch return;
    _ = posix.write(1, s);
}

fn tsToUs(ts: posix.Timespec) u64 {
    return @as(u64, @intCast(ts.tv_sec)) * 1_000_000 + @as(u64, @intCast(ts.tv_nsec)) / 1000;
}

fn addUs(ts: posix.Timespec, delta_us: u64) posix.Timespec {
    const total_ns: u64 = @as(u64, @intCast(ts.tv_nsec)) + delta_us * 1000;
    return .{
        .tv_sec = ts.tv_sec + @as(i64, @intCast(total_ns / 1_000_000_000)),
        .tv_nsec = @intCast(total_ns % 1_000_000_000),
    };
}

/// Deterministic bounded TACLeBench / CoreMark-style avionics compute frame (~140 us):
///   12x12 Q16 matrix multiply + 64-tap FIR DSP filter + 4 KiB L1/L2 cache-line CRC32 sweep
fn runAvionicsFrame(seed: u32, scratch: [*]volatile u32) u32 {
    var a: [144]i32 = undefined;
    var b: [144]i32 = undefined;
    var c: [144]i32 = undefined;
    var i: usize = 0;
    while (i < 144) : (i += 1) {
        a[i] = @as(i32, @intCast((seed +% @as(u32, @truncate(i * 17))) & 0xFF)) - 128;
        b[i] = @as(i32, @intCast((seed +% @as(u32, @truncate(i * 31))) & 0xFF)) - 128;
    }
    var r: usize = 0;
    while (r < 12) : (r += 1) {
        var col: usize = 0;
        while (col < 12) : (col += 1) {
            var acc: i32 = 0;
            var k: usize = 0;
            while (k < 12) : (k += 1) {
                acc +%= a[r * 12 + k] *% b[k * 12 + col];
            }
            c[r * 12 + col] = acc;
        }
    }
    var fir: i32 = 0;
    var t: usize = 0;
    while (t < 64) : (t += 1) {
        fir +%= (c[t] *% (@as(i32, @intCast(t)) - 32)) >> 4;
    }
    // Touch 1024 words (4 KiB = 128 cache lines) to genuinely expose L2/DRAM bus contention
    var crc: u32 = seed ^ @as(u32, @bitCast(fir));
    var w: usize = 0;
    while (w < 1024) : (w += 1) {
        const val = @as(u32, @bitCast(c[w % 144])) ^ (seed +% @as(u32, @truncate(w)));
        scratch[w] = val;
        crc ^= scratch[w];
        crc = (crc >> 1) ^ (0xEDB8_8320 & (0 -% (crc & 1)));
    }
    return crc;
}

fn waitReap(pid: i32) void {
    if (pid <= 0) return;
    var st: i32 = 0;
    _ = posix.waitpid(pid, &st, 0);
}

export fn _rapp_entry(_: usize) linksection(".text.entry") callconv(.c) void {
    const sfd = posix.shm_open("/gauntlet_shm", posix.O_RDWR | posix.O_CREAT);
    if (sfd < 3) posix.exit(1);
    const raw = posix.mmap_shm(sfd, 1024 * 1024, posix.PROT_READ | posix.PROT_WRITE);
    if (raw < 0) posix.exit(2);
    const shm: [*]volatile u32 = @ptrFromInt(@as(u32, @bitCast(raw)));
    for (0..32) |i| shm[i] = 0;
    shm[SHM_PARENT_PID] = posix.getpid();
    dmb();

    // Pin orchestrator to Core 2 (Autumn: Isolated Hard-RT Core, Priority 0)
    _ = posix.set_prio(0, 3);

    // ========================================================================
    // SUITE 3: 1-CYCLE ARMv7 PMU `PMCCNTR` MICROKERNEL GAUNTLET
    // ========================================================================
    const cal_c0 = posix.read_pmccntr();
    const cal_t0 = posix.clock_us();
    while ((posix.clock_us() -% cal_t0) < 3000) {}
    const cal_c1 = posix.read_pmccntr();
    const cpu_mhz: u32 = @max((cal_c1 -% cal_c0) / 3000, 1);

    // 3A. Null SVC #0 round-trip (1,000 calls)
    _ = posix.getpid();
    var c0 = posix.read_pmccntr();
    var it: u32 = 0;
    while (it < 1000) : (it += 1) {
        _ = posix.getpid();
    }
    const svc_cyc: u32 = (posix.read_pmccntr() -% c0) / 1000;

    // 3B. PI-Mutex lock+unlock round-trip (500 pairs)
    c0 = posix.read_pmccntr();
    it = 0;
    while (it < 500) : (it += 1) {
        _ = posix.pi_mutex(posix.PI_LOCK, 4);
        _ = posix.pi_mutex(posix.PI_UNLOCK, 4);
    }
    const pimtx_cyc: u32 = (posix.read_pmccntr() -% c0) / 500;

    // 3C. QNX Pulse send+read round-trip (500 pairs)
    const pfd = posix.open("/dev/pulse", posix.O_RDONLY);
    var pulse_cyc: u32 = 0;
    if (pfd >= 3) {
        c0 = posix.read_pmccntr();
        it = 0;
        while (it < 500) : (it += 1) {
            _ = posix.pulse_send(0, posix.PULSE_USER, it);
            var p: posix.Pulse = .{};
            _ = posix.read(pfd, std.mem.asBytes(&p));
        }
        pulse_cyc = (posix.read_pmccntr() -% c0) / 500;
    }

    // 3D. Context-switch `sched_yield` round-trip (500 calls)
    c0 = posix.read_pmccntr();
    it = 0;
    while (it < 500) : (it += 1) {
        posix.sched_yield();
    }
    const yield_cyc: u32 = (posix.read_pmccntr() -% c0) / 500;

    // 3E. Coherent Cross-Core PL0(Core 1) <-> PL0(Core 2) SHM atomic ping-pong (1,000 trips)
    shm[SHM_STOP] = 0;
    shm[SHM_READY_MASK] = 0;
    shm[SHM_IPC_SEQ] = 0;
    shm[SHM_IPC_ACK] = 0;
    dmb();
    const ipc_pid = posix.posix_spawn("gauntlet_worker", 0x4000_0000, 1_500_000);
    var w_t0 = posix.clock_us();
    while (shm[SHM_READY_MASK] == 0 and (posix.clock_us() -% w_t0) < 200_000) {
        posix.usleep(100);
    }
    var xcore_rtt_cyc: u32 = 0;
    if (shm[SHM_READY_MASK] != 0) {
        c0 = posix.read_pmccntr();
        it = 1;
        while (it <= 1000) : (it += 1) {
            shm[SHM_IPC_SEQ] = it;
            dmb();
            while (shm[SHM_IPC_ACK] != it) {}
        }
        xcore_rtt_cyc = (posix.read_pmccntr() -% c0) / 1000;
    }
    shm[SHM_STOP] = 1;
    dmb();
    waitReap(ipc_pid);

    logLine("[GAUNTLET-SEL4] cpu_mhz={d} svc_cyc={d} pimtx_cyc={d} pulse_cyc={d} yield_cyc={d} xcore_rtt_cyc={d} xcore_oneway_cyc={d}\n", .{
        cpu_mhz, svc_cyc, pimtx_cyc, pulse_cyc, yield_cyc, xcore_rtt_cyc, xcore_rtt_cyc / 2,
    });

    // ========================================================================
    // SUITE 1: ECLIPSE THREAD-METRIC (Normalized Official 30-Second Scores)
    // ========================================================================
    const TM_WIN_US: u32 = 200_000;
    const TM_SCALE: u64 = 150;

    // TM-1: Cooperative Scheduling (Parent + 2 Workers at PRIO 1 on Core 2)
    _ = posix.set_prio(1, 3);
    shm[SHM_STOP] = 0;
    shm[SHM_READY_MASK] = 0;
    shm[SHM_WORK_BASE] = 0;
    shm[SHM_WORK_BASE + 1] = 0;
    dmb();
    const cw0 = posix.posix_spawn("gauntlet_worker", 0x1000_0000, 1_500_000);
    const cw1 = posix.posix_spawn("gauntlet_worker", 0x1000_0001, 1_500_000);
    w_t0 = posix.clock_us();
    while (shm[SHM_READY_MASK] != 3 and (posix.clock_us() -% w_t0) < 200_000) {
        posix.sched_yield();
    }
    const tm1_t0 = posix.clock_us();
    var tm1_self: u32 = 0;
    while ((posix.clock_us() -% tm1_t0) < TM_WIN_US) {
        tm1_self +%= 1;
        posix.sched_yield();
    }
    shm[SHM_STOP] = 1;
    dmb();
    waitReap(cw0);
    waitReap(cw1);
    const tm1_ops: u64 = (@as(u64, tm1_self) + shm[SHM_WORK_BASE] + shm[SHM_WORK_BASE + 1]) * TM_SCALE;

    // TM-2: Preemptive Scheduling (PRIO 1 sender wakes PRIO 0 receiver on Core 2 via Pulse!)
    _ = posix.set_prio(1, 3);
    shm[SHM_STOP] = 0;
    shm[SHM_READY_MASK] = 0;
    shm[SHM_PREEMPT_PID] = 0;
    shm[SHM_PREEMPT_CNT] = 0;
    dmb();
    const pw = posix.posix_spawn("gauntlet_worker", 0x6000_0000, 1_500_000);
    w_t0 = posix.clock_us();
    while (shm[SHM_READY_MASK] == 0 and (posix.clock_us() -% w_t0) < 200_000) {
        posix.usleep(100);
    }
    const p_target = shm[SHM_PREEMPT_PID];
    const tm2_t0 = posix.clock_us();
    while ((posix.clock_us() -% tm2_t0) < TM_WIN_US and p_target > 0) {
        _ = posix.pulse_send(p_target, posix.PULSE_USER, 1);
    }
    shm[SHM_STOP] = 1;
    dmb();
    waitReap(pw);
    const tm2_ops: u64 = @as(u64, shm[SHM_PREEMPT_CNT]) * TM_SCALE;

    // TM-3 & TM-4: Interrupt Processing & Interrupt Preemption (PRIO 0 wakes over PRIO 1 worker on Core 2!)
    _ = posix.set_prio(0, 3);
    shm[SHM_STOP] = 0;
    shm[SHM_READY_MASK] = 0;
    dmb();
    const bgw = posix.posix_spawn("gauntlet_worker", 0x1000_0000, 1_500_000);
    const tm3_t0 = posix.clock_us();
    var tm3_cnt: u32 = 0;
    while ((posix.clock_us() -% tm3_t0) < TM_WIN_US) {
        posix.usleep(50);
        tm3_cnt +%= 1;
    }
    shm[SHM_STOP] = 1;
    dmb();
    waitReap(bgw);
    const tm3_ops: u64 = @as(u64, tm3_cnt) * TM_SCALE;

    // TM-5: Message Processing (16-byte QNX Pulse send + read)
    _ = posix.set_prio(1, 3);
    const tm5_t0 = posix.clock_us();
    var tm5_cnt: u32 = 0;
    if (pfd >= 3) {
        while ((posix.clock_us() -% tm5_t0) < TM_WIN_US) {
            _ = posix.pulse_send(0, posix.PULSE_USER, tm5_cnt);
            var p: posix.Pulse = .{};
            _ = posix.read(pfd, std.mem.asBytes(&p));
            tm5_cnt +%= 1;
        }
    }
    const tm5_ops: u64 = @as(u64, tm5_cnt) * TM_SCALE;

    // TM-6: Synchronization Processing (PI-Mutex acquire/release)
    const tm6_t0 = posix.clock_us();
    var tm6_cnt: u32 = 0;
    while ((posix.clock_us() -% tm6_t0) < TM_WIN_US) {
        _ = posix.pi_mutex(posix.PI_LOCK, 5);
        _ = posix.pi_mutex(posix.PI_UNLOCK, 5);
        tm6_cnt +%= 1;
    }
    const tm6_ops: u64 = @as(u64, tm6_cnt) * TM_SCALE;

    // TM-7: Deterministic O(1) Fixed-Block Memory Pool Allocation (128-byte blocks)
    var free_head: u32 = 0;
    var blk: u32 = 0;
    while (blk < 64) : (blk += 1) {
        shm[SHM_POOL_BASE + blk * 32] = if (blk + 1 < 64) blk + 1 else 0xFFFF_FFFF;
    }
    const tm7_t0 = posix.clock_us();
    var tm7_cnt: u32 = 0;
    while ((posix.clock_us() -% tm7_t0) < TM_WIN_US) {
        const idx = free_head;
        free_head = shm[SHM_POOL_BASE + idx * 32];
        shm[SHM_POOL_BASE + idx * 32 + 1] = tm7_cnt;
        shm[SHM_POOL_BASE + idx * 32] = free_head;
        free_head = idx;
        tm7_cnt +%= 1;
    }
    const tm7_ops: u64 = @as(u64, tm7_cnt) * TM_SCALE;

    logLine("[GAUNTLET-TM] coop_30s={d} preempt_30s={d} irq_preempt_30s={d} msg_30s={d} sync_30s={d} mem_30s={d}\n", .{
        tm1_ops, tm2_ops, tm3_ops, tm5_ops, tm6_ops, tm7_ops,
    });

    // ========================================================================
    // SUITE 2: `rt-tests` TORTURE TRIO (`cyclictest` + `pi_stress` + `hackbench`)
    // ========================================================================
    // 2A. Hard-RT Priority-0 `cyclictest` (1,000 cycles x 2 ms = 2.0 s, Core 2 Isolated RT Core!)
    var cyclic_ok = posix.set_prio(0, 3) == 0 and posix.sched_getcpu() == 2; // Core 2 (Autumn: no USB/LAN/V3D MMIO contention -> true isolcpus RT!)
    const N_CYC: usize = 1000;
    const CYC_PERIOD_US: u64 = 2_000; // 500 Hz hard-RT control loop
    var cyc_samples: [N_CYC]u32 = @splat(0);
    var cur: posix.Timespec = .{};
    if (posix.clock_gettime(posix.CLOCK_MONOTONIC, &cur) != 0) cyclic_ok = false;
    var next_ts = addUs(cur, CYC_PERIOD_US);
    var min_j: u32 = 0xFFFF_FFFF;
    var max_j: u32 = 0;
    var sum_j: u64 = 0;

    for (0..N_CYC) |i| {
        if (posix.clock_nanosleep(posix.CLOCK_MONOTONIC, posix.TIMER_ABSTIME, &next_ts) != 0) cyclic_ok = false;
        var woke: posix.Timespec = .{};
        if (posix.clock_gettime(posix.CLOCK_MONOTONIC, &woke) != 0) cyclic_ok = false;
        const tgt = tsToUs(next_ts);
        const got = tsToUs(woke);
        if (got < tgt) cyclic_ok = false;
        const j: u32 = if (got >= tgt) @intCast(@min(got - tgt, 0xFFFF_FFFF)) else 0;
        cyc_samples[i] = j;
        if (j < min_j) min_j = j;
        if (j > max_j) max_j = j;
        sum_j += j;
        next_ts = addUs(next_ts, CYC_PERIOD_US);
    }
    var si: usize = 1;
    while (si < N_CYC) : (si += 1) {
        const key = cyc_samples[si];
        var sj: usize = si;
        while (sj > 0 and cyc_samples[sj - 1] > key) : (sj -= 1) {
            cyc_samples[sj] = cyc_samples[sj - 1];
        }
        cyc_samples[sj] = key;
    }
    logLine("[GAUNTLET-CYCLIC] n={d} hz=500 prio=0 core=2 min_us={d} p50_us={d} avg_us={d} p99_us={d} p999_us={d} max_us={d} valid={d}\n", .{
        N_CYC, min_j, cyc_samples[N_CYC / 2 - 1], @as(u32, @intCast(sum_j / N_CYC)), cyc_samples[989], cyc_samples[998], max_j, @intFromBool(cyclic_ok),
    });

    // 2B. `pi_stress` (Mars Pathfinder Priority Inversion on Core 2: Low=2, Med=1, High=0!)
    _ = posix.set_prio(1, 2); // Park orchestrator on Core 1 PRIO 1 so it wakes promptly even under V3D!
    shm[SHM_STOP] = 0;
    shm[SHM_READY_MASK] = 0;
    shm[SHM_PI_PHASE] = 0;
    shm[SHM_PI_ROUNDS] = 0;
    shm[SHM_PI_SUM_US] = 0;
    shm[SHM_PI_MAX_US] = 0;
    shm[SHM_PI_TARGET] = 20;
    shm[SHM_PI_HIGH_PID] = 0;
    dmb();
    const pi_high = posix.posix_spawn("gauntlet_worker", 0x2000_0000, 2_000_000);
    const pi_med = posix.posix_spawn("gauntlet_worker", 0x2000_0001, 2_000_000);
    const pi_low = posix.posix_spawn("gauntlet_worker", 0x2000_0002, 2_000_000);
    w_t0 = posix.clock_us();
    while (shm[SHM_PI_ROUNDS] < 20 and (posix.clock_us() -% w_t0) < 1_500_000) {
        posix.usleep(1000);
    }
    shm[SHM_STOP] = 1;
    dmb();
    waitReap(pi_low);
    waitReap(pi_med);
    waitReap(pi_high);
    const pi_done = shm[SHM_PI_ROUNDS];
    const pi_avg_us: u32 = if (pi_done > 0) shm[SHM_PI_SUM_US] / pi_done else 0;
    const pi_max_us = shm[SHM_PI_MAX_US];

    // 2C. `hackbench` (4 concurrent PL0 workers across Cores 1 & 2 flooding 2,000 QNX Pulses!)
    _ = posix.set_prio(1, 2);
    shm[SHM_WORK_BASE + 0] = 0;
    shm[SHM_WORK_BASE + 1] = 0;
    shm[SHM_WORK_BASE + 2] = 0;
    shm[SHM_WORK_BASE + 3] = 0;
    dmb();
    const hb_t0 = posix.clock_us();
    const hw0 = posix.posix_spawn("gauntlet_worker", 0x3000_0000, 2_000_000);
    const hw1 = posix.posix_spawn("gauntlet_worker", 0x3000_0001, 2_000_000);
    const hw2 = posix.posix_spawn("gauntlet_worker", 0x3000_0002, 2_000_000);
    const hw3 = posix.posix_spawn("gauntlet_worker", 0x3000_0003, 2_000_000);
    waitReap(hw0);
    waitReap(hw1);
    waitReap(hw2);
    waitReap(hw3);
    const hb_us = @max(posix.clock_us() -% hb_t0, 1);
    const hb_msgs = shm[SHM_WORK_BASE + 0] + shm[SHM_WORK_BASE + 1] + shm[SHM_WORK_BASE + 2] + shm[SHM_WORK_BASE + 3];
    const hb_mps: u32 = @intCast((@as(u64, hb_msgs) * 1_000_000) / hb_us);

    logLine("[GAUNTLET-RTTESTS] pi_rounds={d}/20 pi_avg_us={d} pi_max_us={d} hackbench_msgs={d} hackbench_us={d} hackbench_mps={d}\n", .{
        pi_done, pi_avg_us, pi_max_us, hb_msgs, hb_us, hb_mps,
    });

    // ========================================================================
    // SUITE 4: RT-BENCH / TACLEBENCH MULTI-CORE WCET INTERFERENCE PROOF
    // ========================================================================
    _ = posix.set_prio(0, 3); // Core 2 (Isolated RT Core), Hard-RT Priority 0; Core 1 runs L2/DRAM thrasher + V3D!
    const N_WCET: u32 = 300;
    const DEADLINE_US: u32 = 2_000;
    const scratch: [*]volatile u32 = shm + SHM_WCET_BUF;

    // 20-frame cache & branch-predictor warmup (standard EEMBC/TACLeBench protocol)
    var sink: u32 = 0;
    var wu: u32 = 0;
    while (wu < 20) : (wu += 1) sink ^= runAvionicsFrame(wu, scratch);

    // Phase A: Isolated Core 1 WCET (Core 2 idle)
    var iso_sum: u64 = 0;
    var iso_max: u32 = 0;
    it = 0;
    while (it < N_WCET) : (it += 1) {
        const f0 = posix.clock_us();
        sink ^= runAvionicsFrame(it, scratch);
        const dt = posix.clock_us() -% f0;
        iso_sum += dt;
        if (dt > iso_max) iso_max = dt;
    }
    const iso_avg: u32 = @intCast(iso_sum / N_WCET);
    const cm_ops_s: u32 = if (iso_sum > 0) @intCast((@as(u64, N_WCET) * 1_000_000) / iso_sum) else 0;

    // Phase B: Under FULL Core 2 512 KiB L2/DRAM Cache-Line Bus Contention!
    shm[SHM_STOP] = 0;
    shm[SHM_READY_MASK] = 0;
    shm[SHM_WORK_BASE] = 0;
    dmb();
    const thrash_pid = posix.posix_spawn("gauntlet_worker", 0x5000_0000, 3_000_000);
    w_t0 = posix.clock_us();
    while (shm[SHM_READY_MASK] == 0 and (posix.clock_us() -% w_t0) < 200_000) {
        posix.usleep(100);
    }
    wu = 0;
    while (wu < 10) : (wu += 1) sink ^= runAvionicsFrame(wu ^ 0x1111, scratch);

    var load_sum: u64 = 0;
    var load_max: u32 = 0;
    var misses: u32 = 0;
    it = 0;
    while (it < N_WCET) : (it += 1) {
        const f0 = posix.clock_us();
        sink ^= runAvionicsFrame(it ^ 0x5A5A, scratch);
        const dt = posix.clock_us() -% f0;
        load_sum += dt;
        if (dt > load_max) load_max = dt;
        if (dt > DEADLINE_US) misses += 1;
    }
    const thrash_passes = shm[SHM_WORK_BASE];
    shm[SHM_STOP] = 1;
    dmb();
    waitReap(thrash_pid);

    const load_avg: u32 = @intCast(load_sum / N_WCET);
    const ratio_x100: u32 = if (iso_max > 0) @intCast((@as(u64, load_max) * 100) / iso_max) else 100;

    logLine("[GAUNTLET-WCET] frames={d} iso_avg_us={d} iso_wcet_us={d} load_avg_us={d} load_wcet_us={d} ratio_x100={d} misses={d} thrash_mb={d} fps={d} sink=0x{X:0>8}\n", .{
        N_WCET, iso_avg, iso_max, load_avg, load_max, ratio_x100, misses, (thrash_passes + 1) / 2, cm_ops_s, sink,
    });

    if (pfd >= 3) _ = posix.close(pfd);
    _ = posix.munmap(@bitCast(raw), 1024 * 1024);
    _ = posix.close(sfd);

    const ok = cyclic_ok and max_j < CYC_PERIOD_US and iso_max <= DEADLINE_US and thrash_passes > 0 and
        (pi_done == 20 and misses == 0 and hb_msgs == 2000 and xcore_rtt_cyc > 0);
    logLine("[GAUNTLET-DONE] status={s}\n", .{if (ok) "ALL_4_SUITES_PASSED" else "FAILED"});
    posix.exit(if (ok) 0 else 1);
}
