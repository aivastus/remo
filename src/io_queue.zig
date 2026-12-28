//! Single producer and single consumer. Each owns one monotonically
//! wrapping index. A slot stays private until its owner publishes it.
const std = @import("std");
pub fn Queue(comptime T: type, comptime n: u32) type {
    if (!std.math.isPowerOfTwo(n)) @compileError("queue length must be a power of two");
    return struct {
        const Self = @This();
        head: u32 align(64) = 0,
        tail: u32 align(64) = 0,
        cells: [n]T align(64) = undefined,
        pub fn reserve(q: *Self) ?*T {
            if (q.head -% @atomicLoad(u32, &q.tail, .acquire) == n) return null;
            return &q.cells[q.head & (n - 1)];
        }
        pub fn commit(q: *Self) void {
            @atomicStore(u32, &q.head, q.head +% 1, .release);
        }
        pub fn peek(q: *Self) ?*const T {
            if (@atomicLoad(u32, &q.head, .acquire) == q.tail) return null;
            return &q.cells[q.tail & (n - 1)];
        }
        pub fn consume(q: *Self) void {
            @atomicStore(u32, &q.tail, q.tail +% 1, .release);
        }
    };
}

test "full queue, backpressure and wraparound preserve ordering" {
    const t = std.testing;
    var q: Queue(u32, 4) = .{ .head = 0xfffffffe, .tail = 0xfffffffe };
    for (0..4) |i| {
        q.reserve().?.* = @intCast(i);
        try t.expect((i != 0) == (q.peek() != null));
        q.commit();
    }
    try t.expect(q.reserve() == null);
    for (0..4) |i| {
        try t.expectEqual(i, q.peek().?.*);
        q.consume();
    }
    try t.expect(q.peek() == null);
}
