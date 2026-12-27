//! Circular 16 KB RAM log ring buffer for Mars Rover remote debugging over REMO-NET.

const std = @import("std");
const hw = @import("hw.zig");

pub const LOG_CAP: usize = 16384;

var ring: [LOG_CAP]u8 = undefined;
var write_pos: usize = 0; // Monotonic total bytes written

pub fn append(bytes: []const u8) void {
    for (bytes) |b| {
        ring[write_pos % LOG_CAP] = b;
        write_pos +%= 1;
    }
}

pub fn appendLine(bytes: []const u8) void {
    append(bytes);
    append("\n");
}

pub fn totalBytes() usize {
    return write_pos;
}

/// Copies up to `out.len` bytes starting at `tail_offset` from the end (or from start).
/// Returns number of bytes copied.
pub fn readChunk(offset_from_oldest: usize, out: []u8) struct { copied: usize, total: usize } {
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

pub fn logFmt(comptime fmt: []const u8, args: anytype) void {
    var buf: [192]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
    hw.uartPuts(s);
    hw.uartPuts("\n");
    appendLine(s);
}
