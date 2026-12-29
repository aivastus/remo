//! REMOX Phase B: INTEGRITY-178B Periodic Time Partitions, QNX Non-Blocking Pulses & Priority Inheritance Mutexes.
//! Architecture-independent, zero dynamic allocation, strictly bounded O(1)/O(N) operations.
const std = @import("std");

// ============================================================================
// 1. INTEGRITY-178B / ARINC 653 Periodic Time Partition
// ============================================================================

pub const ChargeAction = union(enum) {
    ok,
    throttle: u64, // Wake timestamp (start of next period) — prevents starving audio/VSync/HID!
    sin_city, // Chronic consecutive deadline overruns -> Judge Thread sends to Sin City!
};

pub const TimePartition = struct {
    enabled: bool = false,
    period_us: u64 = 0, // Repeating frame window (e.g. 20_000 us = 50 Hz)
    budget_us: u64 = 0, // Max CPU execution allowed per period (e.g. 10_000 us)
    window_start_us: u64 = 0,
    used_in_window_us: u64 = 0,
    throttled_until_us: u64 = 0,
    overruns_total: u32 = 0,
    consecutive_overruns: u32 = 0,
    max_consecutive_overruns: u32 = 5,

    pub fn configure(period_us: u64, budget_us: u64, max_overruns: u32, now_us: u64) ?TimePartition {
        if (period_us < 1_000 or period_us > 1_000_000) return null;
        if (budget_us < 500 or budget_us > period_us) return null;
        return .{
            .enabled = true,
            .period_us = period_us,
            .budget_us = budget_us,
            .window_start_us = now_us,
            .used_in_window_us = 0,
            .throttled_until_us = 0,
            .overruns_total = 0,
            .consecutive_overruns = 0,
            .max_consecutive_overruns = if (max_overruns == 0) 5 else @min(max_overruns, 100),
        };
    }

    /// Advance window boundary if `now_us` has crossed into a new period.
    pub fn refreshWindow(self: *TimePartition, now_us: u64) void {
        if (!self.enabled or self.period_us == 0) return;
        if (self.window_start_us == 0) {
            self.window_start_us = now_us;
            return;
        }
        if (now_us >= self.window_start_us + self.period_us) {
            const elapsed = now_us - self.window_start_us;
            const periods = elapsed / self.period_us;
            // If the task finished its last active period cleanly (not throttled), reset consecutive streak
            if (self.used_in_window_us < self.budget_us) {
                self.consecutive_overruns = 0;
            }
            self.window_start_us += periods * self.period_us;
            self.used_in_window_us = 0;
            if (now_us >= self.throttled_until_us) {
                self.throttled_until_us = 0;
            }
        }
    }

    pub fn isThrottled(self: *TimePartition, now_us: u64) bool {
        if (!self.enabled) return false;
        self.refreshWindow(now_us);
        return self.throttled_until_us > now_us;
    }

    /// Charge `dt_us` of CPU execution at `now_us`. Returns whether to continue, throttle until next period,
    /// or escalate to Sin City after exceeding `max_consecutive_overruns`.
    pub fn charge(self: *TimePartition, now_us: u64, dt_us: u64) ChargeAction {
        if (!self.enabled) return .ok;
        self.refreshWindow(now_us);
        self.used_in_window_us +|= dt_us;
        if (self.used_in_window_us >= self.budget_us) {
            self.overruns_total +%= 1;
            self.consecutive_overruns +|= 1;
            if (self.consecutive_overruns >= self.max_consecutive_overruns) {
                return .sin_city;
            }
            const next_window = self.window_start_us + self.period_us;
            self.throttled_until_us = if (next_window > now_us) next_window else now_us + self.period_us;
            return .{ .throttle = self.throttled_until_us };
        }
        return .ok;
    }
};

// ============================================================================
// 2. QNX Neutrino Non-Blocking Pulses (16-byte hardware/IPC notifications)
// ============================================================================

pub const PULSE_VSYNC: u16 = 1;
pub const PULSE_AUDIO: u16 = 2;
pub const PULSE_INPUT: u16 = 3;
pub const PULSE_USER: u16 = 4;

pub const Pulse = extern struct {
    code: u16 = 0,
    priority: u8 = 0,
    _pad: u8 = 0,
    value: u32 = 0,
    timestamp_us: u64 = 0,
};

pub const PULSE_CAP: usize = 16;

pub const PulseQueue = struct {
    ring: [PULSE_CAP]Pulse = @splat(.{}),
    head: u8 = 0,
    tail: u8 = 0,
    count: u8 = 0,
    subscribed_mask: u8 = 0, // Bitmask of hardware pulses (1<<PULSE_VSYNC, etc.)
    delivered: u32 = 0,
    dropped: u32 = 0,

    pub fn clear(self: *PulseQueue) void {
        self.head = 0;
        self.tail = 0;
        self.count = 0;
        self.subscribed_mask = 0;
    }

    /// O(1) non-blocking pulse delivery. Never blocks producers; drops oldest on overflow.
    pub fn push(self: *PulseQueue, p: Pulse) void {
        if (self.count == PULSE_CAP) {
            self.head = @intCast((@as(usize, self.head) + 1) % PULSE_CAP);
            self.count -= 1;
            self.dropped +%= 1;
        }
        self.ring[self.tail] = p;
        self.tail = @intCast((@as(usize, self.tail) + 1) % PULSE_CAP);
        self.count += 1;
        self.delivered +%= 1;
    }

    pub fn pop(self: *PulseQueue) ?Pulse {
        if (self.count == 0) return null;
        const p = self.ring[self.head];
        self.head = @intCast((@as(usize, self.head) + 1) % PULSE_CAP);
        self.count -= 1;
        return p;
    }

    pub fn isEmpty(self: *const PulseQueue) bool {
        return self.count == 0;
    }
};

// ============================================================================
// 3. Priority Inheritance Mutex Table (prevents priority inversion across tasks)
// ============================================================================

pub const MAX_PI_MUTEXES: usize = 8;
pub const MAX_SLOTS: usize = 16;

pub const PiOp = enum(u32) {
    lock = 0,
    trylock = 1,
    unlock = 2,
};

pub const PiMutex = struct {
    owner_slot: i16 = -1,
    lock_count: u32 = 0,
    contentions: u32 = 0,
    boosts: u32 = 0,
};

pub const PiLockResult = enum {
    acquired,
    would_block,
    deadlock,
    invalid,
};

pub const PiTable = struct {
    mutexes: [MAX_PI_MUTEXES]PiMutex = @splat(.{}),
    // Per-slot waiting mutex (-1 = not waiting) and priority tracking (0=highest, 3=idle)
    waiting_on: [MAX_SLOTS]i16 = @splat(-1),
    base_prio: [MAX_SLOTS]u8 = @splat(2),
    eff_prio: [MAX_SLOTS]u8 = @splat(2),
    total_boosts: u32 = 0,

    pub fn resetSlot(self: *PiTable, slot: usize, prio: u8) void {
        if (slot >= MAX_SLOTS) return;
        self.waiting_on[slot] = -1;
        self.base_prio[slot] = prio;
        self.eff_prio[slot] = prio;
    }

    fn recomputeEffPrio(self: *PiTable, owner: usize) void {
        var best = self.base_prio[owner];
        for (0..MAX_PI_MUTEXES) |m| {
            if (self.mutexes[m].owner_slot == @as(i16, @intCast(owner))) {
                for (0..MAX_SLOTS) |w| {
                    if (self.waiting_on[w] == @as(i16, @intCast(m))) {
                        if (self.eff_prio[w] < best) best = self.eff_prio[w];
                    }
                }
            }
        }
        self.eff_prio[owner] = best;
    }

    /// Attempt to acquire mutex `mid` for `slot`. If held by a lower-priority owner,
    /// immediately boosts the owner's `eff_prio` (Priority Inheritance!).
    pub fn tryLockOrBoost(self: *PiTable, slot: usize, mid: usize, block: bool) PiLockResult {
        if (slot >= MAX_SLOTS or mid >= MAX_PI_MUTEXES) return .invalid;
        const m = &self.mutexes[mid];
        if (m.owner_slot == -1) {
            m.owner_slot = @intCast(slot);
            m.lock_count +%= 1;
            self.waiting_on[slot] = -1;
            return .acquired;
        }
        if (m.owner_slot == @as(i16, @intCast(slot))) return .deadlock;
        m.contentions +%= 1;
        if (!block) return .would_block;

        self.waiting_on[slot] = @intCast(mid);
        // Propagate priority inheritance boost to the current owner!
        const owner: usize = @intCast(m.owner_slot);
        if (self.eff_prio[slot] < self.eff_prio[owner]) {
            self.eff_prio[owner] = self.eff_prio[slot];
            m.boosts +%= 1;
            self.total_boosts +%= 1;
        }
        return .would_block;
    }

    /// Release mutex `mid` owned by `slot`. Restores `slot`'s effective priority and returns
    /// the highest-priority waiting slot (which is atomically handed ownership), or null if none.
    pub fn unlock(self: *PiTable, slot: usize, mid: usize) ?usize {
        if (slot >= MAX_SLOTS or mid >= MAX_PI_MUTEXES) return null;
        const m = &self.mutexes[mid];
        if (m.owner_slot != @as(i16, @intCast(slot))) return null;

        // Pick highest-priority (lowest numeric eff_prio) waiter
        var best_waiter: ?usize = null;
        var best_p: u8 = 255;
        for (0..MAX_SLOTS) |w| {
            if (self.waiting_on[w] == @as(i16, @intCast(mid))) {
                if (self.eff_prio[w] < best_p) {
                    best_p = self.eff_prio[w];
                    best_waiter = w;
                }
            }
        }

        if (best_waiter) |w| {
            self.waiting_on[w] = -1;
            m.owner_slot = @intCast(w);
            m.lock_count +%= 1;
            self.recomputeEffPrio(w);
        } else {
            m.owner_slot = -1;
        }
        self.recomputeEffPrio(slot);
        return best_waiter;
    }

    /// Release every PI mutex owned by `slot` (called on process exit or Sin City banishment!)
    /// and populate `woken_out` with any unblocked waiters. Returns count of woken slots.
    pub fn releaseAllOwned(self: *PiTable, slot: usize, woken_out: *[MAX_PI_MUTEXES]usize) usize {
        if (slot >= MAX_SLOTS) return 0;
        self.waiting_on[slot] = -1;
        var n: usize = 0;
        for (0..MAX_PI_MUTEXES) |mid| {
            if (self.mutexes[mid].owner_slot == @as(i16, @intCast(slot))) {
                if (self.unlock(slot, mid)) |w| {
                    woken_out[n] = w;
                    n += 1;
                }
            }
        }
        return n;
    }
};

// ============================================================================
// Unit Tests
// ============================================================================

test "INTEGRITY periodic time partition throttles single overrun and escalates chronic misses" {
    const t = std.testing;
    var tp = TimePartition.configure(20_000, 10_000, 3, 100_000).?;
    try t.expectEqual(ChargeAction.ok, tp.charge(105_000, 5_000));
    try t.expect(!tp.isThrottled(105_000));

    // Exceed 10 ms budget inside period 1 -> throttled until 120_000 us (NOT killed!)
    switch (tp.charge(111_000, 6_000)) {
        .throttle => |wake| try t.expectEqual(@as(u64, 120_000), wake),
        else => return error.TestUnexpectedResult,
    }
    try t.expect(tp.isThrottled(115_000));
    try t.expect(!tp.isThrottled(120_000)); // Period 2 starts cleanly!

    // Overrun period 2 -> consecutive = 2 (still throttled)
    switch (tp.charge(131_000, 11_000)) {
        .throttle => |wake| try t.expectEqual(@as(u64, 140_000), wake),
        else => return error.TestUnexpectedResult,
    }
    // Overrun period 3 -> consecutive = 3 == max -> Sin City!
    try t.expectEqual(ChargeAction.sin_city, tp.charge(151_000, 11_000));
}

test "QNX PulseQueue delivers FIFO and drops oldest non-blockingly on overflow" {
    const t = std.testing;
    var q: PulseQueue = .{};
    try t.expect(q.isEmpty());
    for (0..PULSE_CAP + 2) |i| {
        q.push(.{ .code = PULSE_VSYNC, .value = @intCast(i), .timestamp_us = i * 1000 });
    }
    try t.expectEqual(@as(u32, 2), q.dropped);
    const first = q.pop().?;
    try t.expectEqual(@as(u32, 2), first.value); // 0 and 1 dropped
    try t.expectEqual(@as(u8, PULSE_CAP - 1), q.count);
}

test "Priority Inheritance boosts low-priority owner and restores priority on unlock" {
    const t = std.testing;
    var pi: PiTable = .{};
    pi.resetSlot(4, 2); // Low priority task L (prio=2)
    pi.resetSlot(5, 1); // High priority task H (prio=1)
    pi.resetSlot(6, 2); // Medium/normal waiter

    // L acquires mutex 0
    try t.expectEqual(PiLockResult.acquired, pi.tryLockOrBoost(4, 0, true));
    try t.expectEqual(@as(u8, 2), pi.eff_prio[4]);

    // H tries to lock mutex 0 -> blocks and immediately boosts L's eff_prio 2 -> 1!
    try t.expectEqual(PiLockResult.would_block, pi.tryLockOrBoost(5, 0, true));
    try t.expectEqual(@as(u8, 1), pi.eff_prio[4]);
    try t.expectEqual(@as(u32, 1), pi.total_boosts);

    // Normal task 6 also waits; when L unlocks, H (higher priority!) wakes first and L returns to prio 2!
    try t.expectEqual(PiLockResult.would_block, pi.tryLockOrBoost(6, 0, true));
    try t.expectEqual(@as(?usize, 5), pi.unlock(4, 0));
    try t.expectEqual(@as(u8, 2), pi.eff_prio[4]);
    try t.expectEqual(@as(i16, 5), pi.mutexes[0].owner_slot);

    // If H crashes/exits, releaseAllOwned hands mutex 0 cleanly to waiter 6!
    var woken: [MAX_PI_MUTEXES]usize = undefined;
    try t.expectEqual(@as(usize, 1), pi.releaseAllOwned(5, &woken));
    try t.expectEqual(@as(usize, 6), woken[0]);
    try t.expectEqual(@as(i16, 6), pi.mutexes[0].owner_slot);
}
