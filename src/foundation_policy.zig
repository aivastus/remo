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
