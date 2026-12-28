//! Keep a separate round-robin cursor per class. A periodic priority-zero
//! worker must not restart normal rotation at the slot after itself.
const std = @import("std");

pub const Rotation = struct {
    last: [4]usize = @splat(0),

    pub fn better(self: *const Rotation, rank: u8, slot: usize, best_rank: u8, best: usize) bool {
        if (rank != best_rank) return rank < best_rank;
        const cursor = self.last[rank];
        const wrapped = slot <= cursor;
        const best_wrapped = best <= cursor;
        if (wrapped != best_wrapped) return !wrapped;
        return slot < best;
    }
    pub fn selected(self: *Rotation, rank: u8, slot: usize) void {
        if (rank < self.last.len) self.last[rank] = slot;
    }
};

test "every normal peer runs despite a real-time wake on every tick" {
    var r: Rotation = .{};
    var counts: [3]usize = @splat(0);
    for (0..60) |_| {
        r.selected(0, 7);
        var best: usize = 1;
        var rank: u8 = 3;
        for ([_]usize{ 4, 8, 9 }) |slot| {
            if (r.better(2, slot, rank, best)) {
                rank = 2;
                best = slot;
            }
        }
        try std.testing.expect(r.better(0, 7, rank, best));
        counts[if (best == 4) 0 else best - 7] += 1;
        r.selected(rank, best);
    }
    try std.testing.expectEqual([_]usize{ 20, 20, 20 }, counts);
}
