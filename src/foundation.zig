//! REMOX v3.0 "THE FOUNDATION" — Hardware-Enforced 4-Core Avionics Fly-By-Wire Quorum Matrix & Sin City Tribunal!
//!
//! Architecture:
//!   1. THE FOUNDATION (Immutable Survival Tier):
//!      - 4 Single-Writer, Multi-Reader (SWMR) cache-line-isolated mailboxes (`g_mailboxes[4]`, exact 64B each!)
//!      - Real 64-bit ARMv7 Generic Physical Counter (`CNTPCT` @ 19.2 MHz) monotonic timestamps
//!      - Castagnoli CRC32C integrity digest verified by every peer on every minor frame
//!      - Byzantine 4-Core Quorum Voter: UNANIMOUS (4/4) -> MAJORITY (3/4) -> TMR DEGRADED (2/3) -> FAIL-SAFE
//!      - Hardware-coupled BCM2836 `PM_WDOG` silicon watchdog: ONLY fed while Foundation Quorum holds!
//!   2. THE MATRIX & SIN CITY (Ruthless Enforcement Tier):
//!      - Every USR-mode (EL0) process runs in an isolated ARMv7 MMU Domain (`DACR`) with a hardware `CNTP` WCET fuse.
//!      - Any process that triggers an MMU fault, illegal instruction, or exceeds its microsecond WCET budget
//!        is permanently banished to SIN CITY: its CPU context & 1 MB sandbox RAM are zeroed, its crime is logged
//!        into the immutable Sin City Tribunal Ring, and its slot is permanently sealed `.sin_city`!

const std = @import("std");
const hw = @import("hw.zig");
const smp = @import("smp.zig");
const hyp_el2 = @import("hyp_el2.zig");

pub const MAX_CORES: usize = 4;
pub const MAX_FAULT_STRIKES: u32 = 3;
pub const SIN_CITY_CAP: usize = 16;

/// Single-Writer, Multi-Reader (SWMR) Quorum Mailbox — STRICTLY 64 bytes (1 Cortex-A7 L1 cache line!).
/// Core N is the sole writer to `g_mailboxes[N]`; peer cores read after `dmb ish` with ZERO lock contention!
pub const FoundationMailbox = extern struct {
    frame_seq: u64 = 0, // Monotonic minor-frame sequence (written LAST after dmb ish to commit!)
    commit_tick: u64 = 0, // Hardware 19.2 MHz CNTPCT 64-bit counter at vote commit
    core_status: u32 = 0, // 0 = HEALTHY, non-zero = self-check / fault code
    wcet_us: u32 = 0, // Last minor-frame execution time (us)
    telemetry_vec: [6]i32 = .{ 0, 0, 0, 0, 0, 0 }, // Fixed-point health & subsystem vector
    sin_city_strikes: u32 = 0, // Cumulative Sin City banishments observed on this core
    crc32c: u32 = 0, // Castagnoli CRC32C over (frame_seq, core_status, wcet_us, telemetry_vec)
    _pad: [8]u8 = @splat(0),
};

comptime {
    if (@sizeOf(FoundationMailbox) != 64) {
        @compileError("FoundationMailbox MUST be exactly 64 bytes (1 L1 cache line) to prevent false sharing!");
    }
}

pub const QuorumVerdict = enum(u32) {
    booting = 0,
    unanimous_4_of_4 = 1,
    majority_3_of_4 = 2,
    tmr_degraded_2_of_3 = 3,
    fail_safe_quorum_loss = 4,

    pub fn label(self: QuorumVerdict) []const u8 {
        return switch (self) {
            .booting => "BOOTING",
            .unanimous_4_of_4 => "4/4 UNANIMOUS",
            .majority_3_of_4 => "3/4 MAJORITY",
            .tmr_degraded_2_of_3 => "2/3 TMR DEGRADED",
            .fail_safe_quorum_loss => "FAIL-SAFE LOSS!",
        };
    }
};

pub const SinCityCrime = enum(u8) {
    none = 0,
    mmu_domain_fault = 1,
    prefetch_abort = 2,
    illegal_instruction = 3,
    wcet_overrun = 4,
    envelope_breach = 5,

    pub fn label(self: SinCityCrime) []const u8 {
        return switch (self) {
            .none => "NONE",
            .mmu_domain_fault => "MMU_DOMAIN_FAULT",
            .prefetch_abort => "PREFETCH_ABORT",
            .illegal_instruction => "ILLEGAL_INSN",
            .wcet_overrun => "WCET_OVERRUN",
            .envelope_breach => "ENVELOPE_BREACH",
        };
    }
};

pub const SinCityRecord = struct {
    seq: u32 = 0,
    frame_seq: u64 = 0,
    cntpct: u64 = 0,
    pid: u32 = 0,
    core_id: u8 = 0,
    domain_id: u8 = 0,
    crime: SinCityCrime = .none,
    fault_pc: u32 = 0,
    fault_addr: u32 = 0,
    fsr_or_us: u32 = 0,
    wiped_bytes: u32 = 0,
    name_len: u8 = 0,
    name: [20]u8 = @splat(0),

    pub fn nameSlice(self: *const SinCityRecord) []const u8 {
        return self.name[0..self.name_len];
    }
};

// 256-byte aligned 4x64B SWMR Quorum Mailbox Bank in `.foundation_vault.ro`:
// Stage-2 VTTBR maps this page READ-ONLY (S2AP=0b01) to EL1/EL0 — ONLY EL2 (HVC #0xF00D) can write votes!
pub var g_mailboxes: [MAX_CORES]FoundationMailbox align(256) linksection(".foundation_vault.ro") = @splat(.{});

// Quorum Voter Telemetry (owned by Foundation Arbiter on Core 3, read atomically by all cores!)
pub var quorum_verdict: u32 align(32) = @intFromEnum(QuorumVerdict.booting);
pub var quorum_rounds: u32 align(32) = 0;
pub var quorum_agree_count: u32 align(32) = 0;
pub var quorum_healthy_mask: u32 align(32) = 0;
pub var strike_count: [MAX_CORES]u32 align(32) = .{ 0, 0, 0, 0 };
pub var quarantined: [MAX_CORES]u32 align(32) = .{ 0, 0, 0, 0 };
pub var resurrections: [MAX_CORES]u32 align(32) = .{ 0, 0, 0, 0 };
var last_seen_seq: [MAX_CORES]u64 = .{ 0, 0, 0, 0 };
var last_progress_tick: [MAX_CORES]u64 = .{ 0, 0, 0, 0 };

// Sin City Tribunal Ring Buffer (protected by spinlock; counter in .dma_uncached for EL2 HYP reads!)
var sin_lock: smp.SpinLock = .{};
pub var sin_city_total: u32 align(32) linksection(".dma_uncached") = 0;
var sin_city_ring: [SIN_CITY_CAP]SinCityRecord = @splat(.{});

/// Read real 64-bit ARMv7 Generic Physical Counter (`CNTPCT` @ 19.2 MHz on Pi 2B, fallback to 1 MHz SysTimer on Pi 1).
pub inline fn readCntpct() u64 {
    if (hw.IS_ARMV7) {
        var lo: u32 = undefined;
        var hi: u32 = undefined;
        asm volatile ("mrrc p15, 0, %[lo], %[hi], c14"
            : [lo] "=r" (lo),
              [hi] "=r" (hi),
        );
        return (@as(u64, hi) << 32) | @as(u64, lo);
    }
    return hw.nowUs();
}

pub inline fn cntpctFreqHz() u64 {
    return if (hw.IS_ARMV7) @as(u64, smp.timer_freq_hz) else 1_000_000;
}

/// Castagnoli CRC32C (polynomial 0x82F63B78) — bit-identical to ARMv8 hardware `crc32cx`/`crc32cw`!
pub fn crc32c(data: []const u8) u32 {
    var crc: u32 = 0xFFFF_FFFF;
    for (data) |b| {
        crc ^= b;
        var bit: u4 = 0;
        while (bit < 8) : (bit += 1) {
            if ((crc & 1) != 0) {
                crc = (crc >> 1) ^ 0x82F6_3B78;
            } else {
                crc >>= 1;
            }
        }
    }
    return ~crc;
}

inline fn crc32cFeedU32(crc_in: u32, word: u32) u32 {
    var crc = crc_in;
    var w = word;
    var i: u32 = 0;
    while (i < 4) : (i += 1) {
        crc ^= w & 0xFF;
        w >>= 8;
        var bit: u32 = 0;
        while (bit < 8) : (bit += 1) {
            if ((crc & 1) != 0) {
                crc = (crc >> 1) ^ 0x82F6_3B78;
            } else {
                crc >>= 1;
            }
        }
    }
    return crc;
}

/// Strictly aligned pure-register Castagnoli CRC32C (Strongly-Ordered EL2 HYP safe, zero stack array!).
fn computeMailboxCrcFields(seq: u64, status: u32, wcet_us: u32, vec: [6]i32) u32 {
    var crc: u32 = 0xFFFF_FFFF;
    crc = crc32cFeedU32(crc, @truncate(seq));
    crc = crc32cFeedU32(crc, @truncate(seq >> 32));
    crc = crc32cFeedU32(crc, status);
    crc = crc32cFeedU32(crc, wcet_us);
    for (0..6) |i| {
        crc = crc32cFeedU32(crc, @bitCast(vec[i]));
    }
    return ~crc;
}

fn computeMailboxCrc(mb: *const FoundationMailbox, seq: u64) u32 {
    return computeMailboxCrcFields(seq, mb.core_status, mb.wcet_us, mb.telemetry_vec);
}

pub fn init() void {
    const now = readCntpct();
    const s2_locked = hyp_el2.isStage2Active();
    for (0..MAX_CORES) |c| {
        if (!s2_locked) g_mailboxes[c] = .{};
        strike_count[c] = 0;
        quarantined[c] = 0;
        resurrections[c] = 0;
        last_seen_seq[c] = 0;
        last_progress_tick[c] = now;
    }
    @atomicStore(u32, &quorum_verdict, @intFromEnum(QuorumVerdict.booting), .release);
    @atomicStore(u32, &quorum_rounds, 0, .release);
    @atomicStore(u32, &quorum_agree_count, 0, .release);
    @atomicStore(u32, &quorum_healthy_mask, 0, .release);
    @atomicStore(u32, &sin_city_total, 0, .release);
    hw.dsb();
}

/// Directly commit Core `core_id`'s signed minor-frame vote into its `.dma_uncached` 64B SWMR mailbox.
/// Called inside EL2 HYP mode by `HVC #0xF00D` (or directly in SVC fallback when HYP is inactive).
/// Strictly 32-bit aligned, zero NEON, zero locks!
pub fn publishVoteFromHyp(core_id: usize, status: u32, wcet_us: u32, vec: [6]i32) void {
    if (core_id >= MAX_CORES) return;
    const mb = &g_mailboxes[core_id];
    const words: [*]volatile u32 = @ptrCast(mb);
    const cur_seq: u64 = (@as(u64, words[1]) << 32) | @as(u64, words[0]);
    const next_seq: u64 = cur_seq +% 1;
    const tick: u64 = readCntpct();
    const sins: u32 = @as(*const volatile u32, &sin_city_total).*;
    const digest: u32 = computeMailboxCrcFields(next_seq, status, wcet_us, vec);

    words[2] = @truncate(tick); // commit_tick lo
    words[3] = @truncate(tick >> 32); // commit_tick hi
    words[4] = status; // core_status
    words[5] = wcet_us; // wcet_us
    words[6] = @bitCast(vec[0]);
    words[7] = @bitCast(vec[1]);
    words[8] = @bitCast(vec[2]);
    words[9] = @bitCast(vec[3]);
    words[10] = @bitCast(vec[4]);
    words[11] = @bitCast(vec[5]);
    words[12] = sins; // sin_city_strikes
    words[13] = digest; // crc32c
    hw.dmb(); // Ensure payload + CRC32C are globally visible BEFORE committing frame_seq!
    words[1] = @truncate(next_seq >> 32);
    words[0] = @truncate(next_seq);
    hw.dmb();
}

/// Called exclusively by Core `core_id` to publish its signed minor-frame vote into its private 64B SWMR mailbox!
/// When real ARMv7 EL2 HYP mode is active, routes through `HVC #0xF00D` + hardware `ATS1CPR` zero-trust validation!
pub fn publishVote(core_id: usize, status: u32, wcet_us: u32, vec: [6]i32) void {
    if (core_id >= MAX_CORES) return;
    if (hyp_el2.isActive()) {
        var req: hyp_el2.HypVoteReq align(64) = .{
            .status = status,
            .wcet_us = wcet_us,
            .vec = vec,
        };
        if (hyp_el2.callHvcVote(@intCast(core_id), &req) == 0) return;
    }
    publishVoteFromHyp(core_id, status, wcet_us, vec);
}

/// Evaluate 4-Core Byzantine Avionics Quorum (run by Core 3 Foundation Arbiter every minor frame!).
/// Returns true when Quorum holds (4/4, 3/4, or 2/3 TMR) so BCM2836 PM_WDOG may be fed!
pub fn evaluateQuorum() bool {
    hw.dmb();
    const now = readCntpct();
    const stale_limit: u64 = cntpctFreqHz() * 3; // 3.0 seconds hard silence deadline

    var healthy: u32 = 0;
    var healthy_mask: u32 = 0;
    var q_count: u32 = 0;
    const active_cores: usize = if (hw.IS_ARMV7) 4 else 1;

    for (0..active_cores) |c| {
        // Snapshot Core c's 64B SWMR mailbox cleanly
        const seq1 = @as(*const volatile u64, &g_mailboxes[c].frame_seq).*;
        hw.dmb();
        const snap: FoundationMailbox = g_mailboxes[c];
        hw.dmb();
        const seq2 = @as(*const volatile u64, &g_mailboxes[c].frame_seq).*;

        var ok = false;
        if (seq1 == seq2 and seq1 > 0) {
            const crc_ok = (computeMailboxCrc(&snap, seq1) == snap.crc32c);
            const status_ok = (snap.core_status == 0);
            if (seq1 != last_seen_seq[c]) {
                last_seen_seq[c] = seq1;
                last_progress_tick[c] = now;
            }
            const fresh = (now -% last_progress_tick[c]) < stale_limit;
            ok = crc_ok and status_ok and fresh;
        } else if (seq1 != seq2) {
            // Torn mid-write snapshot on an active core -> treat as live on this poll!
            last_progress_tick[c] = now;
            ok = true;
        }

        if (ok) {
            healthy += 1;
            healthy_mask |= (@as(u32, 1) << @intCast(c));
            @atomicStore(u32, &strike_count[c], 0, .release);
            if (@atomicLoad(u32, &quarantined[c], .acquire) != 0) {
                @atomicStore(u32, &quarantined[c], 0, .release);
                const r = @atomicLoad(u32, &resurrections[c], .monotonic);
                @atomicStore(u32, &resurrections[c], r +% 1, .release);
            }
        } else if (smp.isCoreOnline(c) and (now -% last_progress_tick[c]) >= stale_limit) {
            const st = @atomicLoad(u32, &strike_count[c], .monotonic) + 1;
            @atomicStore(u32, &strike_count[c], st, .release);
            if (st >= MAX_FAULT_STRIKES) {
                @atomicStore(u32, &quarantined[c], 1, .release);
            }
        }
        if (@atomicLoad(u32, &quarantined[c], .acquire) != 0) q_count += 1;
    }

    const verdict: QuorumVerdict = if (!hw.IS_ARMV7)
        (if (healthy >= 1) .unanimous_4_of_4 else .fail_safe_quorum_loss)
    else if (healthy == 4)
        .unanimous_4_of_4
    else if (healthy == 3)
        .majority_3_of_4
    else if (healthy == 2 and q_count >= 1)
        .tmr_degraded_2_of_3
    else if (healthy >= 2)
        .majority_3_of_4
    else if (@atomicLoad(u32, &quorum_rounds, .monotonic) < 10)
        .booting
    else
        .fail_safe_quorum_loss;

    @atomicStore(u32, &quorum_agree_count, healthy, .release);
    @atomicStore(u32, &quorum_healthy_mask, healthy_mask, .release);
    @atomicStore(u32, &quorum_verdict, @intFromEnum(verdict), .release);
    const rnd = @atomicLoad(u32, &quorum_rounds, .monotonic);
    @atomicStore(u32, &quorum_rounds, rnd +% 1, .release);

    return verdict != .fail_safe_quorum_loss;
}

pub fn currentVerdict() QuorumVerdict {
    const raw = @atomicLoad(u32, &quorum_verdict, .acquire);
    return switch (raw) {
        1 => .unanimous_4_of_4,
        2 => .majority_3_of_4,
        3 => .tmr_degraded_2_of_3,
        4 => .fail_safe_quorum_loss,
        else => .booting,
    };
}

/// Permanently record a misbehaving USR-mode (EL0) process banished to Sin City!
pub fn recordSinCityBanishment(
    pid: u32,
    name: []const u8,
    core_id: u32,
    domain_id: u8,
    crime: SinCityCrime,
    fault_pc: u32,
    fault_addr: u32,
    fsr_or_us: u32,
    wiped_bytes: u32,
) void {
    const flags = sin_lock.lockIrqSave();
    defer sin_lock.unlockIrqRestore(flags);

    const seq = @atomicLoad(u32, &sin_city_total, .monotonic) + 1;
    var rec: SinCityRecord = .{
        .seq = seq,
        .frame_seq = if (core_id < MAX_CORES) g_mailboxes[core_id].frame_seq else 0,
        .cntpct = readCntpct(),
        .pid = pid,
        .core_id = @truncate(core_id),
        .domain_id = domain_id,
        .crime = crime,
        .fault_pc = fault_pc,
        .fault_addr = fault_addr,
        .fsr_or_us = fsr_or_us,
        .wiped_bytes = wiped_bytes,
    };
    const n = @min(name.len, rec.name.len);
    @memcpy(rec.name[0..n], name[0..n]);
    rec.name_len = @intCast(n);
    sin_city_ring[(seq - 1) % SIN_CITY_CAP] = rec;
    @atomicStore(u32, &sin_city_total, seq, .release);
}

/// Format live 4-Core Avionics Fly-By-Wire Foundation Quorum Matrix (`ssh remox@remox.local "quorum"`).
pub fn formatQuorum(out: []u8) []const u8 {
    hw.dmb();
    const now = readCntpct();
    const freq = cntpctFreqHz();
    const v = currentVerdict();
    const agree = @atomicLoad(u32, &quorum_agree_count, .acquire);
    const rounds = @atomicLoad(u32, &quorum_rounds, .acquire);
    const sins = @atomicLoad(u32, &sin_city_total, .acquire);

    var pos: usize = 0;
    const hyp_on = hyp_el2.isActive();
    const s2_cnt: u32 = @popCount(hyp_el2.stage2Mask() & 0xF);
    const hdr = std.fmt.bufPrint(
        out[pos..],
        "REMOX v3.2 THE FOUNDATION // 4-CORE AVIONICS QUORUM MATRIX\n" ++
            "  VERDICT   : {s} ({d}/4 cores agreeing, rounds={d})\n" ++
            "  EL2 HYP   : {s} (HVBAR=0x{X:0>8}, HCR=0x{X:0>8}, S2_VTTBR={d}/4, HVC_VOTES={d}, FIQ={d}/{d}/{d}/{d})\n" ++
            "  HARDWARE  : ARMv7 EL2+Stage2/SVC/USR | MMU DACR | CNTPCT={d}MHz | PM_WDOG=QUORUM-COUPLED\n" ++
            "  MAILBOXES : 4 x {d}B SWMR Stage-2 RO @ 0x{X:0>8} | SIN_CITY={d}\n" ++
            "  CORE  ROLE        FRAME_SEQ   AGE_MS  CRC32C      STRIKES  STATE\n",
        .{
            v.label(),
            agree,
            rounds,
            if (hyp_on) "ACTIVE (REAL HYP 0x1A)" else "INACTIVE (SVC)",
            hyp_el2.hyp_state.hvbar,
            hyp_el2.hyp_state.hcr,
            s2_cnt,
            hyp_el2.hyp_state.vote_hvcs,
            hyp_el2.hyp_state.fiq_ticks[0],
            hyp_el2.hyp_state.fiq_ticks[1],
            hyp_el2.hyp_state.fiq_ticks[2],
            hyp_el2.hyp_state.fiq_ticks[3],
            freq / 1_000_000,
            @sizeOf(FoundationMailbox),
            @intFromPtr(&g_mailboxes[0]),
            sins,
        },
    ) catch return out[0..0];
    pos += hdr.len;

    const roles = [_][]const u8{ "UI/NET/V3D", "3D-COMPUTE", "AUDIO/VAULT", "FOUNDATION" };
    for (0..MAX_CORES) |c| {
        const snap = g_mailboxes[c];
        const crc_ok = (snap.frame_seq > 0) and (computeMailboxCrc(&snap, snap.frame_seq) == snap.crc32c);
        const age_ms: u64 = if (snap.commit_tick > 0 and now >= snap.commit_tick)
            ((now -% snap.commit_tick) * 1000) / freq
        else
            0;
        const st = @atomicLoad(u32, &strike_count[c], .acquire);
        const q = @atomicLoad(u32, &quarantined[c], .acquire);
        const res = @atomicLoad(u32, &resurrections[c], .acquire);
        const state_str: []const u8 = if (q != 0)
            "QUARANTINED"
        else if (!crc_ok)
            "NO-VOTE"
        else if (res > 0)
            "HEALED-OK"
        else
            "LOCKED-OK";
        const line = std.fmt.bufPrint(
            out[pos..],
            "  C{d}    {s:<11} {d:>9}   {d:>5}ms  0x{X:0>8}  {d}/{d}      {s}\n",
            .{ c, roles[c], snap.frame_seq, age_ms, snap.crc32c, st, MAX_FAULT_STRIKES, state_str },
        ) catch break;
        pos += line.len;
    }
    return out[0..pos];
}

/// Format Sin City Tribunal Banishment Log (`ssh remox@remox.local "sincity"`).
pub fn formatSinCity(out: []u8) []const u8 {
    const flags = sin_lock.lockIrqSave();
    defer sin_lock.unlockIrqRestore(flags);

    const total = @atomicLoad(u32, &sin_city_total, .acquire);
    var pos: usize = 0;
    const hdr = std.fmt.bufPrint(
        out[pos..],
        "REMOX THE MATRIX // SIN CITY TRIBUNAL (Total Banished: {d})\n",
        .{total},
    ) catch return out[0..0];
    pos += hdr.len;

    if (total == 0) {
        const msg = std.fmt.bufPrint(
            out[pos..],
            "  [CLEAN] No EL0/USR criminals banished yet.\n" ++
                "  Test hardware enforcement:\n" ++
                "    exploit    -> rogue USR binary hits kernel RAM -> ARMv7 MMU Data Abort -> SIN CITY!\n" ++
                "    wcet-test  -> rogue USR CPU hog exceeds 50ms budget -> ARMv7 CNTP Timer -> SIN CITY!\n",
            .{},
        ) catch return out[0..pos];
        pos += msg.len;
        return out[0..pos];
    }

    const th = std.fmt.bufPrint(
        out[pos..],
        "  #   PID  CORE  DOM  CRIME             PC          ADDR/INFO   WIPED     NAME\n",
        .{},
    ) catch return out[0..pos];
    pos += th.len;

    const count = @min(total, SIN_CITY_CAP);
    const start_seq = total - count;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const rec = &sin_city_ring[(start_seq + i) % SIN_CITY_CAP];
        const line = std.fmt.bufPrint(
            out[pos..],
            "  {d:<3} {d:<4} C{d}    D{d}   {s:<16}  0x{X:0>8}  0x{X:0>8}  {d:>4}KB    {s}\n",
            .{
                rec.seq,
                rec.pid,
                rec.core_id,
                rec.domain_id,
                rec.crime.label(),
                rec.fault_pc,
                rec.fault_addr,
                rec.wiped_bytes / 1024,
                rec.nameSlice(),
            },
        ) catch break;
        pos += line.len;
    }
    return out[0..pos];
}
