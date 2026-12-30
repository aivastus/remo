//! Circular 16 KB RAM log ring buffer for Mars Rover remote debugging over REMO-NET.

const std = @import("std");
const hw = @import("hw.zig");
const smp = @import("smp.zig");

pub const LOG_CAP: usize = 16384;

var log_lock: smp.SpinLock = .{};
var ring: [LOG_CAP]u8 = undefined;
var write_pos: usize = 0; // Monotonic total bytes written

pub fn append(bytes: []const u8) void {
    const flags = log_lock.lockIrqSave();
    defer log_lock.unlockIrqRestore(flags);
    for (bytes) |b| {
        ring[write_pos % LOG_CAP] = b;
        write_pos +%= 1;
    }
}

pub fn appendLine(bytes: []const u8) void {
    const flags = log_lock.lockIrqSave();
    defer log_lock.unlockIrqRestore(flags);
    for (bytes) |b| {
        ring[write_pos % LOG_CAP] = b;
        write_pos +%= 1;
    }
    ring[write_pos % LOG_CAP] = '\n';
    write_pos +%= 1;
}

pub fn totalBytes() usize {
    return write_pos;
}

/// Copies up to `out.len` bytes starting at `offset_from_oldest`.
pub fn readChunk(offset_from_oldest: usize, out: []u8) struct { copied: usize, total: usize } {
    const flags = log_lock.lockIrqSave();
    defer log_lock.unlockIrqRestore(flags);
    const avail = @min(write_pos, LOG_CAP);
    if (offset_from_oldest >= avail) return .{ .copied = 0, .total = avail };

    const oldest_pos = write_pos - avail;
    const to_copy = @min(avail - offset_from_oldest, out.len);
    var i: usize = 0;
    while (i < to_copy) : (i += 1) {
        out[i] = ring[(oldest_pos + offset_from_oldest + i) % LOG_CAP];
    }
    return .{ .copied = to_copy, .total = avail };
}

/// Copies the newest `min(avail, out.len)` bytes from the circular kernel log ring.
pub fn readTail(out: []u8) usize {
    const flags = log_lock.lockIrqSave();
    defer log_lock.unlockIrqRestore(flags);
    const avail = @min(write_pos, LOG_CAP);
    const to_copy = @min(avail, out.len);
    const start_pos = write_pos - to_copy;
    var i: usize = 0;
    while (i < to_copy) : (i += 1) {
        out[i] = ring[(start_pos + i) % LOG_CAP];
    }
    return to_copy;
}

pub fn logFmt(comptime fmt: []const u8, args: anytype) void {
    // Long benchmark summaries include timing, frame counts and audio quality.
    var buf: [if (fmt.len > 144) 512 else 192]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
    hw.uartPuts(s);
    hw.uartPuts("\n");
    appendLine(s);
}
