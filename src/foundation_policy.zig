//! Hardware-independent liveness policy. Only validated worker progress
//! counts as a vote. IRQ activity alone does not demonstrate progress.
const std = @import("std");

pub const cores = 4;
pub const vote_interval_ms = 10;
pub const poll_interval_ms = 25;
pub const stale_ms = 3000;
pub const worker_timeout_ms = 4500;
pub const recovery_timeout_ms = 1500;
pub const watchdog_seconds = 12;
pub const park_timeout_us = 250_000;
pub const hotload_watchdog_seconds = 15;
pub const strikes_to_quarantine = 3;
pub const js_budget_ms = 1800;
// The first player launch compiles the bundle and constructs all 14 parts.
// Only this operation has a longer deadline, checked inside the interpreter.
pub const js_startup_budget_ms = 6000;
pub const geometry_timeout_us = 100_000;
comptime {
    if (!(js_budget_ms < stale_ms and js_startup_budget_ms < watchdog_seconds * 1000 and stale_ms < worker_timeout_ms and
        worker_timeout_ms + recovery_timeout_ms < watchdog_seconds * 1000)) @compileError("inconsistent watchdog deadlines");
}

pub const Verdict = enum(u32) {
    forming = 0,
    unanimous_4_of_4 = 1,
    majority_3_of_4 = 2,
    tmr_degraded_2_of_3 = 3,
    fail_safe_quorum_loss = 4,
    single_core = 5,
    pub fn label(v: Verdict) []const u8 {
        return switch (v) {
            .forming => "FORMING QUORUM",
            .unanimous_4_of_4 => "4/4 UNANIMOUS",
            .majority_3_of_4 => "3/4 MAJORITY",
            .tmr_degraded_2_of_3 => "2/3 DEGRADED",
            .fail_safe_quorum_loss => "QUORUM LOST",
            .single_core => "1/1 SINGLE CORE",
        };
    }
    pub fn mayFeed(v: Verdict) bool {
        return switch (v) {
            .unanimous_4_of_4, .majority_3_of_4, .tmr_degraded_2_of_3, .single_core => true,
            .forming, .fail_safe_quorum_loss => false,
        };
    }
};

pub fn decide(healthy: u32, excluded: u32, uniprocessor: bool) Verdict {
    if (uniprocessor) return if (healthy == 1 and excluded == 0) .single_core else .fail_safe_quorum_loss;
    if (healthy > cores or excluded > cores - healthy) return .fail_safe_quorum_loss;
    return switch (healthy) {
        4 => .unanimous_4_of_4,
        3 => .majority_3_of_4,
        2 => if (excluded == 1) .tmr_degraded_2_of_3 else .fail_safe_quorum_loss,
        else => .fail_safe_quorum_loss,
    };
}

pub const Progress = struct {
    seq: u64 = 0,
    tick: u64 = 0,
    pub fn observe(p: *Progress, seq: u64, tick: u64, now: u64, limit: u64, valid: bool) bool {
        if (!valid or seq == 0 or tick == 0 or tick > now or now - tick >= limit) return false;
        if (p.seq != 0 and (seq < p.seq or tick < p.tick or (seq == p.seq and tick != p.tick))) return false;
        p.* = .{ .seq = seq, .tick = tick };
        return true;
    }
};

test "quorum, including all combinations of excluded and healthy workers" {
    for (0..5) |good| for (0..5) |excluded| {
        const v = decide(@intCast(good), @intCast(excluded), false);
        const permitted = good + excluded <= cores and (good >= 3 or (good == 2 and excluded == 1));
        try std.testing.expectEqual(permitted, v.mayFeed());
        if (v == .majority_3_of_4) try std.testing.expectEqual(3, good);
    };
    try std.testing.expect(!Verdict.forming.mayFeed());
    try std.testing.expectEqual(Verdict.single_core, decide(1, 0, true));
}
test "only verified fresh progress resets the deadline" {
    var p: Progress = .{};
    try std.testing.expect(p.observe(1, 100, 101, 10, true));
    try std.testing.expect(!p.observe(2, 104, 104, 10, false));
    try std.testing.expect(!p.observe(1, 105, 106, 10, true));
    try std.testing.expect(!p.observe(2, 107, 106, 10, true));
    try std.testing.expect(p.observe(1, 100, 109, 10, true));
    try std.testing.expect(!p.observe(1, 100, 110, 10, true));
    try std.testing.expect(p.observe(3, 112, 112, 10, true));
    try std.testing.expect(!p.observe(2, 113, 113, 10, true));
}

// Each PL2 representative owns a single aligned word in the sealed vault.
// Layout: [28-bit incident ID | 2-bit Matrix ID | 2-bit recommendation].
pub const Action = enum(u2) { abstain, keep, isolate, restart };
pub const required_votes = cores / 2 + 1;
pub const ballot_timeout_ms = 250;

pub const Incident = packed struct(u32) {
    action: Action = .abstain,
    target: u2 = 0,
    id: u28 = 0,

    pub fn fromWord(raw: u32) Incident {
        return @bitCast(raw);
    }
    pub fn word(q: Incident) u32 {
        return @bitCast(q);
    }
    pub fn ballot(q: Incident, a: Action) u32 {
        var b = q;
        b.action = a;
        return b.word();
    }
    pub fn decideVotes(q: Incident, ballots: [cores]u32) Action {
        if (q.id == 0) return .abstain;
        var counts: [4]u8 = @splat(0);
        // Array index is the publishing CPU, including the subject itself.
        for (ballots) |raw| {
            const vote = fromWord(raw);
            if (vote.id != q.id or vote.target != q.target or vote.action == .abstain) continue;
            const idx = @backingInt(vote.action);
            counts[idx] += 1;
            if (counts[idx] >= required_votes) return vote.action;
        }
        return .abstain;
    }
};
test "one vote per core including a decisive subject vote, dissent, tie, stale or wrong case" {
    const q: Incident = .{ .id = 42, .target = 0 };
    const yes = q.ballot(.restart);
    const no = q.ballot(.keep);
    try std.testing.expectEqual(Action.restart, q.decideVotes(.{ yes, yes, yes, no }));
    try std.testing.expectEqual(Action.restart, q.decideVotes(.{ no, yes, yes, yes }));
    try std.testing.expectEqual(Action.keep, q.decideVotes(.{ yes, no, no, no }));
    try std.testing.expectEqual(Action.abstain, q.decideVotes(.{ yes, no, no, yes }));
    const old: Incident = .{ .id = 41, .target = 0 };
    const other: Incident = .{ .id = 42, .target = 1 };
    try std.testing.expectEqual(Action.abstain, q.decideVotes(.{ yes, yes, old.ballot(.restart), other.ballot(.restart) }));
    try std.testing.expectEqual(Action.isolate, q.decideVotes(.{ 0, q.ballot(.isolate), q.ballot(.isolate), q.ballot(.isolate) }));
}

// A Matrix may choose fair rotation within normal classes. The Foundation
// reserves priority zero and retains a separate idle class in either policy.
pub fn rank(priority: u8, fair: bool) u8 {
    return if (fair and priority > 0 and priority < 3) 1 else priority;
}
test "fair rotation preserves real-time and idle priority boundaries" {
    try std.testing.expect(rank(0, true) < rank(1, true));
    try std.testing.expectEqual(rank(1, true), rank(2, true));
    try std.testing.expect(rank(2, true) < rank(3, true));
    try std.testing.expect(rank(1, false) < rank(2, false));
}

pub const supervisor_hz = 50;
pub const calibration_us = 10_000;
pub const default_counter_hz = 19_200_000;
/// Some firmware leaves CNTFRQ unset or reports the input clock ahead of
/// the local prescaler. Prefer the advertised value only within 1% of the
/// BCM system-timer observation. Discard implausible samples.
pub fn counterHz(advertised: u32, ticks: u64, us: u64) u32 {
    const nominal = if (advertised == 0) default_counter_hz else advertised;
    if (us == 0 or ticks > 1_000_000_000) return nominal;
    const measured = ticks * 1_000_000 / us;
    if (measured < 500_000 or measured > 250_000_000) return nominal;
    const diff = @max(measured, nominal) - @min(measured, nominal);
    return if (diff <= nominal / 100) nominal else @intCast(measured);
}

test "counter calibration handles the Pi prescaler, QEMU, and unavailable samples" {
    try std.testing.expectEqual(1_000_000, counterHz(19_200_000, 10_000, 10_000));
    try std.testing.expectEqual(1_000_000, counterHz(0, 10_000, 10_000));
    try std.testing.expectEqual(62_500_000, counterHz(62_500_000, 625_041, 10_000));
    try std.testing.expectEqual(default_counter_hz, counterHz(0, 0, 0));
}

pub fn recommendation(target: u2, failed: bool) Action {
    if (!failed) return .keep;
    return switch (target) {
        0, 3 => .restart,
        1, 2 => .isolate,
    };
}

// PL2 grants one recovery interval per accepted restart. Loss of the
// recovery worker or a missed deadline latches the watchdog off until reset.
pub const Recovery = struct {
    since_us: u32 = 0,
    recovering: bool = false,
    expired: bool = false,
    pub fn update(r: *Recovery, now_us: u32, accepted: Incident, recovered: bool) bool {
        if (r.expired) return false;
        if (r.recovering) {
            if (now_us -% r.since_us >= recovery_timeout_ms * 1000) r.expired = true else if (recovered) r.recovering = false;
        } else if (accepted.action == .restart) {
            if (accepted.target == 0) {
                r.recovering = true;
                r.since_us = now_us;
            } else r.expired = true;
        }
        return !r.expired;
    }
};
test "a late heartbeat cannot resurrect an expired watchdog lease, even across timer rollover" {
    var r: Recovery = .{};
    const restart: Incident = .{ .target = 0, .id = 6, .action = .restart };
    try std.testing.expect(r.update(0xfffffffe, restart, false));
    try std.testing.expect(r.update(25, .{}, true));
    try std.testing.expect(!r.recovering);
    try std.testing.expect(r.update(100, restart, false));
    try std.testing.expect(!r.update(100 + recovery_timeout_ms * 1000, .{}, true));
    try std.testing.expect(!r.update(101 + recovery_timeout_ms * 1000, .{}, true));
    r = .{};
    try std.testing.expect(!r.update(0, .{ .target = 3, .action = .restart }, false));
}

// ============================================================================
// The Four Seasons — Stage-2 Per-Core VMID (1..4) & Hardware MMIO Ownership
// ============================================================================

/// The Four Seasons: each physical Cortex-A7 core runs inside its own hardware
/// Stage-2 VMID (1..4) with dedicated peripheral ownership.
pub const Season = enum(u8) {
    spring = 1, // Core 0: UI / HVS / V3D / Net
    summer = 2, // Core 1: 3D Compute / USB HID & Net-RX / PL0 Apps
    autumn = 3, // Core 2: Audio DSP / REMOXFS Storage
    winter = 4, // Core 3: Recovery / Live Stream / Quorum Coordinator

    pub fn name(self: Season) []const u8 {
        return switch (self) {
            .spring => "SPRING",
            .summer => "SUMMER",
            .autumn => "AUTUMN",
            .winter => "WINTER",
        };
    }
};

/// Map physical core ID (0..3) to its Season (VMID 1..4).
pub fn coreSeason(cid: usize) Season {
    return switch (cid & 3) {
        0 => .spring,
        1 => .summer,
        2 => .autumn,
        else => .winter,
    };
}

/// Each physical core receives its own distinct hardware Stage-2 VMID (1..4).
pub fn coreVmid(cid: usize) u8 {
    return @intFromEnum(coreSeason(cid));
}

pub const MmioPerm = enum(u2) {
    none = 0, // Stage-2 S2AP=0b00 (inaccessible to EL1/EL0)
    ro = 1, // Stage-2 S2AP=0b01 (read-only telemetry; writes trap to PL2!)
    rw = 3, // Stage-2 S2AP=0b11 (sole hardware owner!)
};

/// Hardware-independent MMIO peripheral page policy for BCM2836 offsets (addr - PERIPH_BASE).
/// - Power Manager / Watchdog (0x100000): PL2-exclusive -> RO on ALL 4 cores!
/// - Hardware RNG (0x104000): Core 0 / PL2 only -> RO on Cores 1..3!
/// - HVS Display Scaler (0x400000..0x405FFF): Core 0 owns scanout -> RO on Cores 1..3!
/// - PixelValve2 (0x807000): Core 0 owns HDMI timing -> RO on Cores 1..3!
/// - DWC2 USB / LAN9514 (0x980000..0x99FFFF): Cores 0 & 1 own USB/HID/Eth -> RO on Cores 2..3!
/// - VideoCore IV V3D (0xC00000..0xC00FFF): Core 0 submits GPU control lists -> RO on Cores 1..3!
pub fn mmioPagePerm(cid: usize, periph_offset: u32) MmioPerm {
    const page = periph_offset & ~@as(u32, 0xFFF);
    if (page == 0x0010_0000) return .ro; // PM_BASE (PM_WDOG / PM_RSTC) -> PL2-ONLY!
    if (page == 0x0010_4000) return if (cid == 0) .rw else .ro; // Hardware RNG
    if (page >= 0x0040_0000 and page < 0x0040_6000) return if (cid == 0) .rw else .ro; // HVS
    if (page == 0x0080_7000) return if (cid == 0) .rw else .ro; // PixelValve2
    if (page >= 0x0098_0000 and page < 0x009A_0000) return if (cid <= 1) .rw else .ro; // DWC2 USB
    if (page == 0x00C0_0000) return if (cid == 0) .rw else .ro; // V3D 12-QPU GPU
    return .rw;
}

/// Validates a PL0 `.rapp` split-W^X page partition inside a 1 MiB (256 x 4 KiB) sandbox slot.
/// Page 255 is reserved for the immutable RX USR-mode exit trampoline.
/// `code_pages == 0` unlocks the slot to RW+XN for installation; `1..128` seals `[0..code_pages)` as RX
/// and `[code_pages..255)` as RW+XN.
pub fn validAppCodePages(code_pages: u32) bool {
    return code_pages <= 128; // <= 512 KiB max code, leaving >= 508 KiB RW+XN data/stack + 4 KiB RX trampoline
}

test "Four Seasons VMIDs and MMIO ownership fences protect watchdog, display, GPU, RNG, and USB" {
    const t = std.testing;
    const expected_seasons = [_]Season{ .spring, .summer, .autumn, .winter };
    for (0..4) |c| {
        try t.expectEqual(expected_seasons[c], coreSeason(c));
        try t.expectEqual(@as(u8, @intCast(c + 1)), coreVmid(c));
        // PM_WDOG is NEVER writable by any PL1 core
        try t.expectEqual(MmioPerm.ro, mmioPagePerm(c, 0x0010_0000));
    }
    // Core 0 owns HVS, PV2, V3D, RNG; Cores 1..3 are fenced RO
    try t.expectEqual(MmioPerm.rw, mmioPagePerm(0, 0x0040_0000));
    try t.expectEqual(MmioPerm.ro, mmioPagePerm(1, 0x0040_0000));
    try t.expectEqual(MmioPerm.ro, mmioPagePerm(2, 0x0080_7000));
    try t.expectEqual(MmioPerm.ro, mmioPagePerm(3, 0x00C0_0000));
    try t.expectEqual(MmioPerm.ro, mmioPagePerm(2, 0x0010_4000));
    // USB is RW for Core 0 & Core 1 (HID/Net workers), RO for Core 2 (Audio) & Core 3 (Recovery/Stream)
    try t.expectEqual(MmioPerm.rw, mmioPagePerm(0, 0x0098_0000));
    try t.expectEqual(MmioPerm.rw, mmioPagePerm(1, 0x0098_0000));
    try t.expectEqual(MmioPerm.ro, mmioPagePerm(2, 0x0098_0000));
    try t.expectEqual(MmioPerm.ro, mmioPagePerm(3, 0x0098_0000));
    // App W^X page count limits
    try t.expect(validAppCodePages(0));
    try t.expect(validAppCodePages(1));
    try t.expect(validAppCodePages(128));
    try t.expect(!validAppCodePages(129));
    try t.expect(!validAppCodePages(256));
}
