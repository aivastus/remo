//! Foundation per-core progress mailboxes. Core 3 checks fresh, intact
//! observations before renewing the hardware watchdog. CRC32C detects
//! accidental damage. These are health reports, not consensus on program state.

const std = @import("std");
const hw = @import("hw.zig");
const smp = @import("smp.zig");
const hyp_el2 = @import("hyp_el2.zig");
const sin_city = @import("sin_city.zig");

const policy = @import("foundation_policy.zig");
pub const MAX_CORES: usize = policy.cores;
pub const MAX_FAULT_STRIKES: u32 = policy.strikes_to_quarantine;
pub const SIN_CITY_CAP: usize = 16;

/// Single-Writer, Multi-Reader (SWMR) Quorum Mailbox — STRICTLY 64 bytes (1 Cortex-A7 L1 cache line!).
/// Core N is the sole writer to `g_mailboxes[N]`; peer cores read after `dmb ish` with ZERO lock contention!
pub const FoundationMailbox = extern struct {
    frame_seq: u64 = 0, // Monotonic publication sequence
    commit_tick: u64 = 0, // Hardware 19.2 MHz CNTPCT 64-bit counter at vote commit
    core_status: u32 = 0, // 0 = HEALTHY, non-zero = self-check / fault code
    wcet_us: u32 = 0, // Last minor-frame execution time (us)
    telemetry_vec: [6]i32 = .{ 0, 0, 0, 0, 0, 0 }, // Fixed-point health & subsystem vector
    sin_city_strikes: u32 = 0, // Cumulative Sin City banishments observed on this core
    crc32c: u32 = 0, // Castagnoli CRC32C over all fields preceding this word
    generation: u32 = 0, // Odd during a publication, even once complete.
    _pad: u32 = 0,
};

comptime {
    if (@sizeOf(FoundationMailbox) != 64) {
        @compileError("FoundationMailbox MUST be exactly 64 bytes (1 L1 cache line) to prevent false sharing!");
    }
}

pub const QuorumVerdict = policy.Verdict;

pub const SinCityCrime = sin_city.Crime;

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
pub var quorum_verdict: u32 align(32) linksection(".foundation_vault.ro") = @backingInt(QuorumVerdict.forming);
pub var quorum_rounds: u32 align(32) linksection(".foundation_vault.ro") = 0;
pub var quorum_agree_count: u32 align(32) linksection(".foundation_vault.ro") = 0;
pub var quorum_healthy_mask: u32 align(32) linksection(".foundation_vault.ro") = 0;
pub var strike_count: [MAX_CORES]u32 align(32) linksection(".foundation_vault.ro") = .{ 0, 0, 0, 0 };
pub var quarantined: [MAX_CORES]u32 align(32) linksection(".foundation_vault.ro") = .{ 0, 0, 0, 0 };
pub var resurrections: [MAX_CORES]u32 align(32) linksection(".foundation_vault.ro") = .{ 0, 0, 0, 0 };
var progress: [MAX_CORES]policy.Progress linksection(".foundation_vault.ro") = @splat(.{});

// Sin City Tribunal Ring Buffer & Rehab/Banish Docket (protected by spinlock; counter in .dma_uncached for EL2 HYP reads!)
var sin_lock: smp.SpinLock = .{};
pub var sin_city_total: u32 align(32) linksection(".dma_uncached") = 0;
var sin_city_ring: [SIN_CITY_CAP]SinCityRecord = @splat(.{});
var sin_tribunal: sin_city.Tribunal = .{};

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

const report_crc = @import("mailbox_crc.zig");
pub const crc32c = report_crc.hash;
const crc32cFeedU32 = report_crc.word;

fn computeMailboxCrcFields(seq: u64, tick: u64, sins: u32, status: u32, wcet_us: u32, vec: *const [6]i32) u32 {
    var crc: u32 = 0xFFFF_FFFF;
    crc = crc32cFeedU32(crc, @truncate(seq));
    crc = crc32cFeedU32(crc, @truncate(seq >> 32));
    crc = crc32cFeedU32(crc, @truncate(tick));
    crc = crc32cFeedU32(crc, @truncate(tick >> 32));
    crc = crc32cFeedU32(crc, sins);
    crc = crc32cFeedU32(crc, status);
    crc = crc32cFeedU32(crc, wcet_us);
    for (0..6) |i| {
        crc = crc32cFeedU32(crc, @bitCast(vec[i]));
    }
    return ~crc;
}

fn computeMailboxCrc(mb: *const FoundationMailbox, seq: u64) u32 {
    return computeMailboxCrcFields(seq, mb.commit_tick, mb.sin_city_strikes, mb.core_status, mb.wcet_us, &mb.telemetry_vec);
}

pub fn init() void {
    const now = readCntpct();
    if (hyp_el2.isStage2Active()) return;
    for (0..MAX_CORES) |c| {
        g_mailboxes[c] = .{};
        strike_count[c] = 0;
        quarantined[c] = 0;
        resurrections[c] = 0;
        progress[c] = .{ .tick = now };
    }
    @atomicStore(u32, &quorum_verdict, @backingInt(QuorumVerdict.forming), .release);
    @atomicStore(u32, &quorum_rounds, 0, .release);
    @atomicStore(u32, &quorum_agree_count, 0, .release);
    @atomicStore(u32, &quorum_healthy_mask, 0, .release);
    @atomicStore(u32, &sin_city_total, 0, .release);
    hw.dsb();
}

/// Directly commit Core `core_id`'s checksummed minor-frame vote into its `.dma_uncached` 64B SWMR mailbox.
/// Called inside EL2 HYP mode by `HVC #0xF00D` (or directly in SVC fallback when HYP is inactive).
/// Strictly 32-bit aligned, zero NEON, zero locks!
pub fn publishVoteFromHyp(core_id: usize, status: u32, wcet_us: u32, vec: *const [6]i32) void {
    if (core_id >= MAX_CORES) return;
    const mb = &g_mailboxes[core_id];
    const words: [*]volatile u32 = @ptrCast(mb);
    const cur_seq: u64 = (@as(u64, words[1]) << 32) | @as(u64, words[0]);
    const next_seq: u64 = cur_seq +% 1;
    const tick: u64 = readCntpct();
    const sins: u32 = @as(*const volatile u32, &sin_city_total).*;
    const digest: u32 = computeMailboxCrcFields(next_seq, tick, sins, status, wcet_us, vec);
    const gen = words[guard_word] | 1;
    words[guard_word] = gen;
    hw.dmb();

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
    words[guard_word] = gen +% 1;
    hw.dmb();
}

/// Called exclusively by Core `core_id` to publish its checksummed minor-frame vote into its private 64B SWMR mailbox!
/// When real ARMv7 EL2 HYP mode is active, routes through `HVC #0xF00D` + hardware `ATS1CPR` zero-trust validation!
pub fn publishVote(core_id: usize, status: u32, wcet_us: u32, vec: [6]i32) void {
    if (core_id >= MAX_CORES) return;
    if (hyp_el2.isActive()) {
        var req: hyp_el2.HypVoteReq align(64) = .{
            .status = status,
            .wcet_us = wcet_us,
            .vec = vec,
        };
        // A rejected vote must never fall back to writing a sealed page at EL1.
        _ = hyp_el2.callHvcVote(@intCast(core_id), &req);
        return;
    }
    publishVoteFromHyp(core_id, status, wcet_us, &vec);
    if (hw.IS_ARMV7) supervisorTick(core_id);
}

const guard_word = @offsetOf(FoundationMailbox, "generation") / @sizeOf(u32);
const max_read_attempts = 3;
fn sample(c: usize) ?FoundationMailbox {
    var copy: FoundationMailbox = .{};
    return if (readReport(c, &copy)) copy else null;
}
// Pass an output pointer. Returning an optional 64-byte structure by
// value makes LLVM use NEON on the Hyp stack, corrupting guest registers.
fn readReport(c: usize, copy: *FoundationMailbox) bool {
    const src: [*]const volatile u32 = @ptrCast(&g_mailboxes[c]);
    for (0..max_read_attempts) |_| {
        const before = src[guard_word];
        if (before & 1 != 0) continue;
        hw.dmb();
        const words: [*]volatile u32 = @ptrCast(copy);
        for (0..guard_word) |i| words[i] = src[i];
        hw.dmb();
        if (before == src[guard_word] and computeMailboxCrc(copy, copy.frame_seq) == copy.crc32c) return true;
    }
    return false;
}

// PL2 representatives write one word each, even if the corresponding PL1
// worker is stalled. A case expires as a unit, including all of its votes.
var enabled: u32 linksection(".foundation_vault.ro") = 0;
var proposal: u32 align(32) linksection(".foundation_vault.ro") = 0;
var ballots: [MAX_CORES]u32 align(32) linksection(".foundation_vault.ro") = @splat(0);
var last_decision: u32 align(32) linksection(".foundation_vault.ro") = 0;
var incident_seq: u32 linksection(".foundation_vault.ro") = 0;
var opened_us: u32 linksection(".foundation_vault.ro") = 0;
var recovery: policy.Recovery linksection(".foundation_vault.ro") = .{};
var acknowledged: u32 linksection(".foundation_vault.ro") = 0;
var supervisor_mode: u32 linksection(".foundation_vault.ro") = 0;
var renewal_count: u32 linksection(".foundation_vault.ro") = 0;
pub fn started() bool {
    return @atomicLoad(u32, &enabled, .acquire) != 0;
}
pub fn start() void {
    @atomicStore(u32, &enabled, 1, .release);
}
pub fn acknowledge() void {
    @atomicStore(u32, &acknowledged, lastDecision().id, .release);
}
pub fn isAcknowledged(id: u28) bool {
    return @atomicLoad(u32, &acknowledged, .acquire) == id;
}
pub fn currentIncident() policy.Incident {
    return policy.Incident.fromWord(@atomicLoad(u32, &proposal, .acquire));
}
pub fn lastDecision() policy.Incident {
    return policy.Incident.fromWord(@atomicLoad(u32, &last_decision, .acquire));
}
fn failed(c: u2) bool {
    var mb: FoundationMailbox = undefined;
    if (!readReport(c, &mb)) return @atomicLoad(u32, &strike_count[c], .acquire) >= MAX_FAULT_STRIKES;
    if (mb.core_status != 0) return true;
    const now = readCntpct();
    const timeout: u32 = if (c == 0) policy.worker_timeout_ms else policy.stale_ms;
    return mb.commit_tick > now or now - mb.commit_tick >= (cntpctFreqHz() / 1000) * timeout;
}

fn completeIncident(target: ?u2, now_us: u32) policy.Incident {
    var q = currentIncident();
    if (target == null) {
        @atomicStore(u32, &proposal, 0, .release);
        return .{};
    }
    if (q.id == 0 or q.target != target.? or now_us -% opened_us >= policy.ballot_timeout_ms * 1000) {
        incident_seq = (incident_seq + 1) & std.math.maxInt(u28);
        if (incident_seq == 0) incident_seq = 1;
        q = .{ .id = @intCast(incident_seq), .target = target.? };
        opened_us = now_us;
        @atomicStore(u32, &proposal, q.word(), .release);
        return .{};
    }
    var votes: [MAX_CORES]u32 = undefined;
    for (0..MAX_CORES) |c| votes[c] = @atomicLoad(u32, &ballots[c], .acquire);
    const result = q.decideVotes(votes);
    if (result == .abstain or result != policy.recommendation(q.target, failed(q.target))) return .{};
    q.action = result;
    if (result == .isolate) @atomicStore(u32, &quarantined[q.target], 1, .release);
    if (result == .restart and q.target == 0 and hyp_el2.isActive()) {
        // Zero-cooperation PL2 resurrection: Core 0's next un-maskable CNTHP FIQ
        // redirects ELR_hyp/SPSR_hyp straight to the latched recovery trampoline!
        hyp_el2.requestPl2Resurrect(q.id);
    }
    if (result == .keep and isIsolated(q.target)) {
        @atomicStore(u32, &quarantined[q.target], 0, .release);
        const prev = @atomicLoad(u32, &resurrections[q.target], .monotonic);
        @atomicStore(u32, &resurrections[q.target], prev +% 1, .release);
    }
    if (hyp_el2.isActive()) @import("gollum.zig").recordDecision(q);
    @atomicStore(u32, &last_decision, q.word(), .release);
    @atomicStore(u32, &proposal, 0, .release);
    return q;
}

/// Runs on each physical CPU's CNTHP FIQ. Only CPU 3 sequences incidents.
/// A timer interrupt can cast a ballot but cannot refresh a worker's report.
pub fn supervisorTick(cid: usize) void {
    if (!started()) return;
    const q = currentIncident();
    if (q.id != 0) {
        const action = policy.recommendation(q.target, failed(q.target));
        @atomicStore(u32, &ballots[cid], q.ballot(action), .release);
    }
    if (cid != 3) return;
    const mode = asm volatile ("mrs %[r], cpsr"
        : [r] "=r" (-> u32),
    );
    @atomicStore(u32, &supervisor_mode, mode & 0x1f, .release);
    const ok = evaluateQuorum();
    const now = hw.read32(hw.SYSTIMER_BASE + 4);
    const target: ?u2 = if (recovery.recovering or recovery.expired) null else if (failed(0)) 0 else if (needsVote(3)) 3 else if (needsVote(1)) 1 else if (needsVote(2)) 2 else null;
    const accepted = completeIncident(target, now);
    const ack = @atomicLoad(u32, &acknowledged, .acquire) == lastDecision().id;
    const allowed = recovery.update(now, accepted, ack and !failed(0));
    const hotload = @import("hotload.zig");
    if (allowed and ok and @atomicLoad(u32, &hotload.hw_wdog_armed, .acquire) != 0) {
        hotload.feedWatchdog(policy.watchdog_seconds);
        const count = @atomicLoad(u32, &renewal_count, .monotonic);
        @atomicStore(u32, &renewal_count, count +% 1, .release);
    }
}

pub fn isIsolated(c: usize) bool {
    return c < MAX_CORES and @atomicLoad(u32, &quarantined[c], .acquire) != 0;
}
fn needsVote(c: usize) bool {
    return isIsolated(c) != (@atomicLoad(u32, &strike_count[c], .acquire) >= MAX_FAULT_STRIKES);
}

fn evaluateQuorum() bool {
    hw.dmb();
    const stale_limit = cntpctFreqHz() * (policy.stale_ms / 1000);
    var healthy: u32 = 0;
    var healthy_mask: u32 = 0;
    var q_count: u32 = 0;
    const active_cores: usize = if (hw.IS_ARMV7) 4 else 1;

    for (0..active_cores) |c| {
        var vote: FoundationMailbox = undefined;
        const valid = readReport(c, &vote);
        const now = readCntpct();
        const ok = valid and progress[c].observe(vote.frame_seq, vote.commit_tick, now, stale_limit, vote.core_status == 0);

        const isolated = isIsolated(c);
        if (ok) {
            if (!isolated) {
                healthy += 1;
                healthy_mask |= @as(u32, 1) << @intCast(c);
            }
            @atomicStore(u32, &strike_count[c], 0, .release);
        } else if (smp.isCoreOnline(c) and now -% progress[c].tick >= stale_limit) {
            const st = @min(MAX_FAULT_STRIKES, @atomicLoad(u32, &strike_count[c], .monotonic) +| 1);
            @atomicStore(u32, &strike_count[c], st, .release);
        }
        if (isolated) q_count += 1;
    }

    const verdict = policy.decide(healthy, q_count, !hw.IS_ARMV7);

    @atomicStore(u32, &quorum_agree_count, healthy, .release);
    @atomicStore(u32, &quorum_healthy_mask, healthy_mask, .release);
    @atomicStore(u32, &quorum_verdict, @backingInt(verdict), .release);
    const rnd = @atomicLoad(u32, &quorum_rounds, .monotonic);
    @atomicStore(u32, &quorum_rounds, rnd +% 1, .release);

    return verdict.mayFeed();
}

pub fn currentVerdict() QuorumVerdict {
    const raw = @atomicLoad(u32, &quorum_verdict, .acquire);
    return switch (raw) {
        1 => .unanimous_4_of_4,
        2 => .majority_3_of_4,
        3 => .tmr_degraded_2_of_3,
        4 => .fail_safe_quorum_loss,
        5 => .single_core,
        else => .forming,
    };
}

/// Record a misbehaving USR-mode (EL0) process sent to Sin City and issue a Judge verdict
/// (Probation/Rehabilitation if willing & recoverable, or Permanent Banishment if attacker/repeat offender).
pub fn recordSinCityBanishment(
    pid: u32,
    name: []const u8,
    image_crc32: u32,
    core_id: u32,
    domain_id: u8,
    crime: SinCityCrime,
    fault_pc: u32,
    fault_addr: u32,
    fsr_or_us: u32,
    wiped_bytes: u32,
) sin_city.Verdict {
    const flags = sin_lock.lockIrqSave();
    defer sin_lock.unlockIrqRestore(flags);

    const seq = @atomicLoad(u32, &sin_city_total, .monotonic) + 1;
    var rec: SinCityRecord = .{
        .seq = seq,
        .frame_seq = if (core_id < MAX_CORES) (sample(core_id) orelse FoundationMailbox{}).frame_seq else 0,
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
    return sin_tribunal.sentence(name, image_crc32, pid, crime, fault_pc);
}

pub fn mayLaunchApp(name: []const u8, image_crc32: u32) bool {
    const flags = sin_lock.lockIrqSave();
    defer sin_lock.unlockIrqRestore(flags);
    return sin_tribunal.mayLaunch(name, image_crc32);
}

pub fn probationBudgetUs(name: []const u8, base_budget_us: u64) u64 {
    const flags = sin_lock.lockIrqSave();
    defer sin_lock.unlockIrqRestore(flags);
    return sin_tribunal.probationBudgetUs(name, base_budget_us);
}

pub fn onAppBuildInstalled(name: []const u8, new_crc32: u32) bool {
    const flags = sin_lock.lockIrqSave();
    defer sin_lock.unlockIrqRestore(flags);
    return sin_tribunal.onBuildInstalled(name, new_crc32);
}

pub fn rehabilitateApp(name: []const u8) bool {
    const flags = sin_lock.lockIrqSave();
    defer sin_lock.unlockIrqRestore(flags);
    return sin_tribunal.rehabilitate(name);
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
            "  VERDICT   : {s} ({d}/4 fresh votes, rounds={d})\n" ++
            "  EL2 HYP   : {s} (HVBAR=0x{X:0>8}, HCR=0x{X:0>8}, S2_VTTBR={d}/4, HVC_VOTES={d}, FIQ={d}/{d}/{d}/{d})\n" ++
            "  SUPERVISOR mode=0x{X} ticks/s={d} CNTFRQ={d} watchdog renewals={d}\n" ++
            "  MAILBOXES : 4 x {d}B SWMR Stage-2 RO @ 0x{X:0>8} | SIN_CITY={d}\n" ++
            "  CORE  SEASON  ROLE        FRAME_SEQ   AGE_MS  CRC32C      STRIKES  STATE\n",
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
            @atomicLoad(u32, &supervisor_mode, .acquire),
            freq,
            smp.advertised_hz,
            @atomicLoad(u32, &renewal_count, .acquire),
            @sizeOf(FoundationMailbox),
            @intFromPtr(&g_mailboxes[0]),
            sins,
        },
    ) catch return out[0..0];
    pos += hdr.len;

    const last = lastDecision();
    const open_case = currentIncident();
    const row = std.fmt.bufPrint(out[pos..], "  INCIDENT {d}, last decision #{d} on Matrix {d} = {s} (threshold {d}/4)\n", .{ open_case.id, last.id, last.target, @tagName(last.action), policy.required_votes }) catch return out[0..pos];
    pos += row.len;
    const roles = [_][]const u8{ "UI/NET/V3D", "3D-COMPUTE", "AUDIO/VAULT", "FOUNDATION" };
    for (0..MAX_CORES) |c| {
        const snap = sample(c) orelse FoundationMailbox{};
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
        else if (snap.core_status != 0 or age_ms >= policy.stale_ms)
            "UNHEALTHY"
        else if (res > 0)
            "HEALED-OK"
        else
            "LOCKED-OK";
        const line = std.fmt.bufPrint(
            out[pos..],
            "  C{d}    {s:<6}  {s:<11} {d:>9}   {d:>5}ms  0x{X:0>8}  {d}/{d}      {s}\n",
            .{ c, policy.coreSeason(c).name(), roles[c], snap.frame_seq, age_ms, snap.crc32c, st, MAX_FAULT_STRIKES, state_str },
        ) catch break;
        pos += line.len;
    }
    const docket = sin_tribunal.formatDocket(out[pos..]);
    pos += docket.len;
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
    const docket = sin_tribunal.formatDocket(out[pos..]);
    pos += docket.len;
    return out[0..pos];
}
