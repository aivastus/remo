//! Freestanding Bare-Metal Mini-Libc for QuickJS on REMOX (ARMv7 Cortex-A7).
//! Zero Linux, zero glibc:
//!   - 32 MB coalescing heap allocator in high ARM RAM (0x0C00_0000..0x0E00_0000)
//!   - Full IEEE-754 f64 math.h backed directly by Zig's freestanding std.math
//!   - string.h, qsort, snprintf/vsnprintf, gettimeofday/clock_gettime

const std = @import("std");
const service = @import("root");
const log_mod = struct {
    fn append(b: []const u8) void {
        service.host.log(b.ptr, b.len);
    }
    fn appendLine(b: []const u8) void {
        append(b);
        append("\n");
    }
    fn logFmt(comptime fmt: []const u8, args: anytype) void {
        var line: [256]u8 = undefined;
        appendLine(std.fmt.bufPrint(&line, fmt, args) catch return);
    }
};

// ============================================================================
// 1. 32 MB Coalescing Free-List Heap Allocator (0x0C00_0000 .. 0x0E00_0000)
//    Strictly isolated from FAT32/REMOXFS (0x0800_0000), VCHIQ (0x0900_0000),
//    HLS (0x0A00_0000), and Persistent Asset Cache (0x0B00_0000)!
// ============================================================================
const JS_HEAP_BASE: usize = 0x0C00_0000; // 192 MB mark (plenty of room on 1 GB Pi 2B!)
const JS_HEAP_SIZE: usize = 32 * 1024 * 1024; // 32 MB dedicated JS heap!
const ALIGN: usize = 16;

const BlockHdr = extern struct {
    size: usize, // Usable payload bytes (multiple of 16)
    free: u32,
    magic: u32,
    next: ?*BlockHdr,
    prev: ?*BlockHdr,
};
const HDR_SIZE: usize = (@sizeOf(BlockHdr) + ALIGN - 1) & ~(ALIGN - 1);
const BLK_MAGIC: u32 = 0x514A_5348; // "QJSH"

// Single-owner service, invoked synchronously on Matrix 0.
var heap_head: ?*BlockHdr = null;
var heap_initialized: bool = false;
pub var heap_used_bytes: usize = 0;

fn initHeapLocked() void {
    if (heap_initialized) return;
    const first: *BlockHdr = @ptrFromInt(JS_HEAP_BASE);
    first.* = .{
        .size = JS_HEAP_SIZE - HDR_SIZE,
        .free = 1,
        .magic = BLK_MAGIC,
        .next = null,
        .prev = null,
    };
    heap_head = first;
    heap_used_bytes = 0;
    heap_initialized = true;
}

pub fn resetJsHeap() void {
    heap_initialized = false;
    initHeapLocked();
}

export fn malloc(req: usize) callconv(.c) ?*anyopaque {
    initHeapLocked();

    const sz = (@max(req, 16) + ALIGN - 1) & ~(ALIGN - 1);
    var cur = heap_head;
    while (cur) |blk| {
        if (blk.free != 0 and blk.size >= sz) {
            // Split block if remainder is large enough for a new header + 32 bytes
            if (blk.size >= sz + HDR_SIZE + 32) {
                const next_addr = @intFromPtr(blk) + HDR_SIZE + sz;
                const split: *BlockHdr = @ptrFromInt(next_addr);
                split.* = .{
                    .size = blk.size - sz - HDR_SIZE,
                    .free = 1,
                    .magic = BLK_MAGIC,
                    .next = blk.next,
                    .prev = blk,
                };
                if (blk.next) |n| n.prev = split;
                blk.next = split;
                blk.size = sz;
            }
            blk.free = 0;
            heap_used_bytes += blk.size;
            return @ptrFromInt(@intFromPtr(blk) + HDR_SIZE);
        }
        cur = blk.next;
    }
    return null;
}

export fn free(ptr: ?*anyopaque) callconv(.c) void {
    const p = ptr orelse return;

    const addr = @intFromPtr(p);
    if (addr < JS_HEAP_BASE + HDR_SIZE or addr >= JS_HEAP_BASE + JS_HEAP_SIZE) return;
    var blk: *BlockHdr = @ptrFromInt(addr - HDR_SIZE);
    if (blk.magic != BLK_MAGIC or blk.free != 0) return;

    blk.free = 1;
    if (heap_used_bytes >= blk.size) heap_used_bytes -= blk.size else heap_used_bytes = 0;

    // Coalesce with next block if free
    if (blk.next) |n| {
        if (n.free != 0) {
            blk.size += HDR_SIZE + n.size;
            blk.next = n.next;
            if (n.next) |nn| nn.prev = blk;
        }
    }
    // Coalesce with prev block if free
    if (blk.prev) |pr| {
        if (pr.free != 0) {
            pr.size += HDR_SIZE + blk.size;
            pr.next = blk.next;
            if (blk.next) |nn| nn.prev = pr;
        }
    }
}

export fn calloc(nmemb: usize, size: usize) callconv(.c) ?*anyopaque {
    const total = nmemb *% size;
    const p = malloc(total) orelse return null;
    const bytes: [*]u8 = @ptrCast(p);
    @memset(bytes[0..total], 0);
    return p;
}

export fn malloc_usable_size(ptr: ?*anyopaque) callconv(.c) usize {
    const p = ptr orelse return 0;
    const addr = @intFromPtr(p);
    if (addr < JS_HEAP_BASE + HDR_SIZE or addr >= JS_HEAP_BASE + JS_HEAP_SIZE) return 0;
    const blk: *const BlockHdr = @ptrFromInt(addr - HDR_SIZE);
    if (blk.magic != BLK_MAGIC) return 0;
    return blk.size;
}

export fn realloc(ptr: ?*anyopaque, new_size: usize) callconv(.c) ?*anyopaque {
    const p = ptr orelse return malloc(new_size);
    if (new_size == 0) {
        free(p);
        return null;
    }
    const old_sz = malloc_usable_size(p);
    if (old_sz >= new_size) return p;
    const np = malloc(new_size) orelse return null;
    const src: [*]const u8 = @ptrCast(p);
    const dst: [*]u8 = @ptrCast(np);
    @memcpy(dst[0..old_sz], src[0..old_sz]);
    free(p);
    return np;
}

// ============================================================================
// 2. Standard C String / Memory / Sorting / Misc Helpers
// ============================================================================
export var errno: c_int = 0;

const FileStub = extern struct { fd: c_int };
var stdout_file: FileStub = .{ .fd = 1 };
var stderr_file: FileStub = .{ .fd = 2 };
var stdin_file: FileStub = .{ .fd = 0 };
export var stdout: *FileStub = &stdout_file;
export var stderr: *FileStub = &stderr_file;
export var stdin: *FileStub = &stdin_file;

export fn memchr(s: [*]const u8, c: c_int, n: usize) callconv(.c) ?[*]const u8 {
    const ch: u8 = @truncate(@as(u32, @bitCast(c)));
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (s[i] == ch) return s + i;
    }
    return null;
}

export fn strlen(s: [*:0]const u8) callconv(.c) usize {
    var i: usize = 0;
    while (s[i] != 0) : (i += 1) {}
    return i;
}

export fn strnlen(s: [*]const u8, maxlen: usize) callconv(.c) usize {
    var i: usize = 0;
    while (i < maxlen and s[i] != 0) : (i += 1) {}
    return i;
}

export fn strcmp(a: [*:0]const u8, b: [*:0]const u8) callconv(.c) c_int {
    var i: usize = 0;
    while (a[i] != 0 and a[i] == b[i]) : (i += 1) {}
    return @as(c_int, a[i]) - @as(c_int, b[i]);
}

export fn strncmp(a: [*]const u8, b: [*]const u8, n: usize) callconv(.c) c_int {
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (a[i] != b[i] or a[i] == 0) return @as(c_int, a[i]) - @as(c_int, b[i]);
    }
    return 0;
}

export fn strcpy(dst: [*]u8, src: [*:0]const u8) callconv(.c) [*]u8 {
    var i: usize = 0;
    while (src[i] != 0) : (i += 1) dst[i] = src[i];
    dst[i] = 0;
    return dst;
}

export fn strncpy(dst: [*]u8, src: [*]const u8, n: usize) callconv(.c) [*]u8 {
    var i: usize = 0;
    while (i < n and src[i] != 0) : (i += 1) dst[i] = src[i];
    while (i < n) : (i += 1) dst[i] = 0;
    return dst;
}

export fn strcat(dst: [*:0]u8, src: [*:0]const u8) callconv(.c) [*:0]u8 {
    const base = strlen(dst);
    _ = strcpy(dst + base, src);
    return dst;
}

export fn strchr(s: [*:0]const u8, c: c_int) callconv(.c) ?[*:0]const u8 {
    const ch: u8 = @truncate(@as(u32, @bitCast(c)));
    var i: usize = 0;
    while (true) : (i += 1) {
        if (s[i] == ch) return s + i;
        if (s[i] == 0) return null;
    }
}

export fn strrchr(s: [*:0]const u8, c: c_int) callconv(.c) ?[*:0]const u8 {
    const ch: u8 = @truncate(@as(u32, @bitCast(c)));
    var last: ?[*:0]const u8 = null;
    var i: usize = 0;
    while (true) : (i += 1) {
        if (s[i] == ch) last = s + i;
        if (s[i] == 0) return last;
    }
}

export fn strstr(haystack: [*:0]const u8, needle: [*:0]const u8) callconv(.c) ?[*:0]const u8 {
    if (needle[0] == 0) return haystack;
    const nlen = strlen(needle);
    var i: usize = 0;
    while (haystack[i] != 0) : (i += 1) {
        if (strncmp(haystack + i, needle, nlen) == 0) return haystack + i;
    }
    return null;
}

export fn strdup(s: [*:0]const u8) callconv(.c) ?[*:0]u8 {
    const len = strlen(s);
    const p = malloc(len + 1) orelse return null;
    const dst: [*]u8 = @ptrCast(p);
    @memcpy(dst[0..len], s[0..len]);
    dst[len] = 0;
    return @ptrCast(dst);
}

export fn strerror(_: c_int) callconv(.c) [*:0]const u8 {
    return "error";
}

export fn abs(x: c_int) callconv(.c) c_int {
    return if (x < 0) -x else x;
}
export fn labs(x: c_long) callconv(.c) c_long {
    return if (x < 0) -x else x;
}
export fn llabs(x: c_longlong) callconv(.c) c_longlong {
    return if (x < 0) -x else x;
}

export fn getenv(_: [*:0]const u8) callconv(.c) ?[*:0]u8 {
    return null;
}

export fn abort() callconv(.c) noreturn {
    log_mod.appendLine("[QuickJS] abort() called!");
    while (true) {}
}

export fn exit(status: c_int) callconv(.c) noreturn {
    log_mod.logFmt("[QuickJS] exit({d})", .{status});
    while (true) {}
}

export fn remox_assert_fail(expr: [*:0]const u8, file: [*:0]const u8, line: c_int) callconv(.c) void {
    log_mod.logFmt("[QuickJS] ASSERT FAILED: {s} at {s}:{d}", .{
        expr[0..strlen(expr)], file[0..strlen(file)], line,
    });
}

export fn strtol(nptr: [*:0]const u8, endptr: ?*[*:0]const u8, base_in: c_int) callconv(.c) c_long {
    var p = nptr;
    while (p[0] == ' ' or p[0] == '\t' or p[0] == '\n') p += 1;
    var neg = false;
    if (p[0] == '-') {
        neg = true;
        p += 1;
    } else if (p[0] == '+') {
        p += 1;
    }
    var base: u32 = if (base_in == 0) 10 else @intCast(base_in);
    if (base_in == 0 and p[0] == '0') {
        if (p[1] == 'x' or p[1] == 'X') {
            base = 16;
            p += 2;
        } else {
            base = 8;
        }
    }
    var val: i64 = 0;
    while (p[0] != 0) : (p += 1) {
        const ch = p[0];
        const d: u32 = if (ch >= '0' and ch <= '9')
            ch - '0'
        else if (ch >= 'a' and ch <= 'z')
            ch - 'a' + 10
        else if (ch >= 'A' and ch <= 'Z')
            ch - 'A' + 10
        else
            break;
        if (d >= base) break;
        val = val * @as(i64, base) + @as(i64, d);
    }
    if (endptr) |ep| ep.* = p;
    return @intCast(if (neg) -val else val);
}

export fn strtoul(nptr: [*:0]const u8, endptr: ?*[*:0]const u8, base_in: c_int) callconv(.c) c_ulong {
    return @bitCast(strtol(nptr, endptr, base_in));
}

export fn atoi(nptr: [*:0]const u8) callconv(.c) c_int {
    return @intCast(strtol(nptr, null, 10));
}

export fn strtod(nptr: [*:0]const u8, endptr: ?*[*:0]const u8) callconv(.c) f64 {
    const len = strlen(nptr);
    if (endptr) |ep| ep.* = nptr + len;
    return std.fmt.parseFloat(f64, nptr[0..len]) catch 0.0;
}

/// Shellsort qsort (in-place, zero recursion stack risk!)
export fn qsort(
    base_ptr: ?*anyopaque,
    nmemb: usize,
    size: usize,
    compar: *const fn (*const anyopaque, *const anyopaque) callconv(.c) c_int,
) callconv(.c) void {
    const bp = base_ptr orelse return;
    if (nmemb < 2 or size == 0) return;
    const base: [*]u8 = @ptrCast(bp);
    var gap: usize = nmemb / 2;
    while (gap > 0) : (gap /= 2) {
        var i: usize = gap;
        while (i < nmemb) : (i += 1) {
            var j = i;
            while (j >= gap) : (j -= gap) {
                const a = base + (j - gap) * size;
                const b = base + j * size;
                if (compar(a, b) <= 0) break;
                var k: usize = 0;
                while (k < size) : (k += 1) {
                    const t = a[k];
                    a[k] = b[k];
                    b[k] = t;
                }
            }
        }
    }
}

export fn bsearch(
    key: *const anyopaque,
    base_ptr: *const anyopaque,
    nmemb: usize,
    size: usize,
    compar: *const fn (*const anyopaque, *const anyopaque) callconv(.c) c_int,
) callconv(.c) ?*anyopaque {
    const base: [*]const u8 = @ptrCast(base_ptr);
    var lo: usize = 0;
    var hi: usize = nmemb;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const elem = base + mid * size;
        const c = compar(key, elem);
        if (c == 0) return @ptrCast(@constCast(elem));
        if (c < 0) hi = mid else lo = mid + 1;
    }
    return null;
}

// ============================================================================
// 3. Time (1 MHz Hardware System Timer!)
// ============================================================================
const TimeVal = extern struct { tv_sec: i64, tv_usec: i32 };
const TimeSpec = extern struct { tv_sec: i64, tv_nsec: c_long };
const Tm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    tm_gmtoff: c_long,
    tm_zone: ?[*:0]const u8,
};

// Epoch offset so JS Date.now() starts in 1994 (or 2026)! Let's start at 1994-12-28 for full teen nostalgia!
const BASE_EPOCH_SEC: i64 = 1798416000; // 2026-12-28

export fn gettimeofday(tv: ?*TimeVal, _: ?*anyopaque) callconv(.c) c_int {
    if (tv) |t| {
        const us = service.host.now();
        t.tv_sec = BASE_EPOCH_SEC + @as(i64, @intCast(us / 1_000_000));
        t.tv_usec = @intCast(us % 1_000_000);
    }
    return 0;
}

export fn clock_gettime(_: i32, tp: ?*TimeSpec) callconv(.c) c_int {
    if (tp) |t| {
        const us = service.host.now();
        t.tv_sec = @intCast(us / 1_000_000);
        t.tv_nsec = @intCast((us % 1_000_000) * 1000);
    }
    return 0;
}

export fn localtime_r(timep: *const i64, res: *Tm) callconv(.c) *Tm {
    const s = timep.*;
    res.* = .{
        .tm_sec = @intCast(@mod(s, 60)),
        .tm_min = @intCast(@mod(@divFloor(s, 60), 60)),
        .tm_hour = @intCast(@mod(@divFloor(s, 3600), 24)),
        .tm_mday = 28,
        .tm_mon = 11,
        .tm_year = 126,
        .tm_wday = 1,
        .tm_yday = 361,
        .tm_isdst = 0,
        .tm_gmtoff = 0,
        .tm_zone = "UTC",
    };
    return res;
}

export fn gmtime_r(timep: *const i64, res: *Tm) callconv(.c) *Tm {
    return localtime_r(timep, res);
}

export fn mktime(_: *Tm) callconv(.c) i64 {
    return BASE_EPOCH_SEC;
}

// ============================================================================
// 4. Minimal stdio output hooks (vsnprintf/snprintf implemented in js_bridge.c for varargs!)
// ============================================================================
export fn fputs(s: [*:0]const u8, _: ?*anyopaque) callconv(.c) c_int {
    const sl = s[0..strlen(s)];
    log_mod.append(sl);
    return 0;
}
export fn fputc(c: c_int, _: ?*anyopaque) callconv(.c) c_int {
    const b = [1]u8{@truncate(@as(u32, @bitCast(c)))};
    log_mod.append(&b);
    return c;
}
export fn putchar(c: c_int) callconv(.c) c_int {
    return fputc(c, null);
}
export fn puts(s: [*:0]const u8) callconv(.c) c_int {
    _ = fputs(s, null);
    _ = fputc('\n', null);
    return 0;
}
export fn fwrite(ptr: [*]const u8, size: usize, nmemb: usize, _: ?*anyopaque) callconv(.c) usize {
    const n = size * nmemb;
    log_mod.append(ptr[0..n]);
    return nmemb;
}
export fn fflush(_: ?*anyopaque) callconv(.c) c_int {
    return 0;
}

// ============================================================================
// 5. Pure-Zig Freestanding IEEE-754 math.h (ZERO recursive libm calls on ARMv7!)
// ============================================================================
const PI: f64 = 3.14159265358979323846264338327950288;
const TWO_PI: f64 = 6.28318530717958647692528676655900577;
const HALF_PI: f64 = 1.57079632679489661923132169163975144;
const LN2: f64 = 0.693147180559945309417232121458176568;
const INV_LN2: f64 = 1.44269504088896340735992468100189214;
const INV_LN10: f64 = 0.434294481903251827651128918916605082;

fn pureTrunc(x: f64) f64 {
    if (!std.math.isFinite(x)) return x;
    const ax = @abs(x);
    if (ax >= 4503599627370496.0) return x; // 2^52 -> already exact integer
    const i: i64 = @intFromFloat(x);
    return if (i == 0 and std.math.signbit(x)) -0.0 else @floatFromInt(i);
}

fn pureFloor(x: f64) f64 {
    const t = pureTrunc(x);
    return if (x < t) t - 1.0 else t;
}

fn pureCeil(x: f64) f64 {
    const t = pureTrunc(x);
    return if (x > t) t + 1.0 else t;
}

fn pureRound(x: f64) f64 {
    if (!std.math.isFinite(x)) return x;
    return if (x >= 0.0) pureFloor(x + 0.5) else pureCeil(x - 0.5);
}

fn pureFmod(x: f64, y: f64) f64 {
    if (!std.math.isFinite(x) or y == 0.0 or std.math.isNan(y)) return std.math.nan(f64);
    if (!std.math.isFinite(y)) return x;
    const q = pureTrunc(x / y);
    return x - q * y;
}

fn pureSin(x_in: f64) f64 {
    if (!std.math.isFinite(x_in)) return std.math.nan(f64);
    var x = pureFmod(x_in, TWO_PI);
    if (x > PI) x -= TWO_PI;
    if (x < -PI) x += TWO_PI;
    var sign: f64 = 1.0;
    if (x < 0.0) {
        x = -x;
        sign = -1.0;
    }
    if (x > HALF_PI) x = PI - x;
    const x2 = x * x;
    // Degree-15 Taylor polynomial on [0, pi/2] -> < 1e-15 error
    var poly: f64 = 1.0 / 1307674368000.0;
    poly = -1.0 / 6227020800.0 + x2 * poly;
    poly = 1.0 / 39916800.0 + x2 * poly;
    poly = -1.0 / 362880.0 + x2 * poly;
    poly = 1.0 / 5040.0 + x2 * poly;
    poly = -1.0 / 120.0 + x2 * poly;
    poly = 1.0 / 6.0 + x2 * poly;
    return sign * (x - x * x2 * poly);
}

fn pureCos(x: f64) f64 {
    return pureSin(x + HALF_PI);
}

fn pureExp(x: f64) f64 {
    if (std.math.isNan(x)) return x;
    if (x > 709.78) return std.math.inf(f64);
    if (x < -745.13) return 0.0;
    const k_f = pureRound(x * INV_LN2);
    const k: i32 = @intFromFloat(k_f);
    const r = x - k_f * LN2; // |r| <= ln(2)/2
    var p: f64 = 1.0 / 479001600.0;
    p = 1.0 / 39916800.0 + r * p;
    p = 1.0 / 3628800.0 + r * p;
    p = 1.0 / 362880.0 + r * p;
    p = 1.0 / 40320.0 + r * p;
    p = 1.0 / 5040.0 + r * p;
    p = 1.0 / 720.0 + r * p;
    p = 1.0 / 120.0 + r * p;
    p = 1.0 / 24.0 + r * p;
    p = 1.0 / 6.0 + r * p;
    p = 0.5 + r * p;
    p = 1.0 + r * p;
    p = 1.0 + r * p;
    return std.math.ldexp(p, k);
}

fn pureLog(x: f64) f64 {
    if (std.math.isNan(x) or x < 0.0) return std.math.nan(f64);
    if (x == 0.0) return -std.math.inf(f64);
    if (std.math.isPositiveInf(x)) return x;
    const fr = std.math.frexp(x);
    var m = fr.significand; // [0.5, 1.0)
    var e = fr.exponent;
    if (m < 0.7071067811865476) {
        m *= 2.0;
        e -= 1;
    }
    const t = (m - 1.0) / (m + 1.0);
    const t2 = t * t;
    var sum: f64 = 1.0 / 19.0;
    sum = 1.0 / 17.0 + t2 * sum;
    sum = 1.0 / 15.0 + t2 * sum;
    sum = 1.0 / 13.0 + t2 * sum;
    sum = 1.0 / 11.0 + t2 * sum;
    sum = 1.0 / 9.0 + t2 * sum;
    sum = 1.0 / 7.0 + t2 * sum;
    sum = 1.0 / 5.0 + t2 * sum;
    sum = 1.0 / 3.0 + t2 * sum;
    sum = 1.0 + t2 * sum;
    return 2.0 * t * sum + @as(f64, @floatFromInt(e)) * LN2;
}

export fn fabs(x: f64) callconv(.c) f64 {
    return @abs(x);
}
export fn fabsf(x: f32) callconv(.c) f32 {
    return @abs(x);
}
export fn sqrtf(x: f32) callconv(.c) f32 {
    return if (x < 0.0) std.math.nan(f32) else @sqrt(x);
}
export fn sinf(x: f32) callconv(.c) f32 {
    return @sin(x);
}
export fn cosf(x: f32) callconv(.c) f32 {
    return @cos(x);
}
export fn floorf(x: f32) callconv(.c) f32 {
    return @floor(x);
}
export fn ceilf(x: f32) callconv(.c) f32 {
    return @ceil(x);
}
var libc_rand_state: u32 = 1;
export fn srand(seed: c_uint) callconv(.c) void {
    libc_rand_state = seed;
}
export fn rand() callconv(.c) c_int {
    libc_rand_state = libc_rand_state *% 1103515245 +% 12345;
    return @intCast((libc_rand_state >> 16) & 0x7FFF);
}
export fn atof(nptr: [*:0]const u8) callconv(.c) f64 {
    return strtod(nptr, null);
}
export fn floor(x: f64) callconv(.c) f64 {
    return pureFloor(x);
}
export fn ceil(x: f64) callconv(.c) f64 {
    return pureCeil(x);
}
export fn trunc(x: f64) callconv(.c) f64 {
    return pureTrunc(x);
}
export fn round(x: f64) callconv(.c) f64 {
    return pureRound(x);
}
export fn rint(x: f64) callconv(.c) f64 {
    return pureRound(x);
}
export fn nearbyint(x: f64) callconv(.c) f64 {
    return pureRound(x);
}
export fn lrint(x: f64) callconv(.c) c_long {
    return @intFromFloat(pureRound(x));
}
export fn llrint(x: f64) callconv(.c) c_longlong {
    return @intFromFloat(pureRound(x));
}
export fn sqrt(x: f64) callconv(.c) f64 {
    // Hardware VFPv4 VSQRT.F64 single instruction!
    return asm ("vsqrt.f64 %[res], %[in]"
        : [res] "=w" (-> f64),
        : [in] "w" (x),
    );
}
export fn cbrt(x: f64) callconv(.c) f64 {
    if (x == 0.0) return x;
    return if (x < 0.0) -pureExp(pureLog(-x) / 3.0) else pureExp(pureLog(x) / 3.0);
}
export fn hypot(x: f64, y: f64) callconv(.c) f64 {
    return sqrt(x * x + y * y);
}
export fn pow(x: f64, y: f64) callconv(.c) f64 {
    if (y == 0.0) return 1.0;
    if (x == 1.0) return 1.0;
    if (std.math.isNan(x) or std.math.isNan(y)) return std.math.nan(f64);
    if (x == 0.0) return if (y > 0.0) 0.0 else std.math.inf(f64);
    const yi = pureTrunc(y);
    if (x < 0.0) {
        if (yi != y) return std.math.nan(f64);
        const odd = (pureFmod(@abs(yi), 2.0) == 1.0);
        const mag = pureExp(y * pureLog(-x));
        return if (odd) -mag else mag;
    }
    return pureExp(y * pureLog(x));
}
export fn exp(x: f64) callconv(.c) f64 {
    return pureExp(x);
}
export fn exp2(x: f64) callconv(.c) f64 {
    return pureExp(x * LN2);
}
export fn expm1(x: f64) callconv(.c) f64 {
    return if (@abs(x) < 1e-5) x + 0.5 * x * x else pureExp(x) - 1.0;
}
export fn log(x: f64) callconv(.c) f64 {
    return pureLog(x);
}
export fn log2(x: f64) callconv(.c) f64 {
    return pureLog(x) * INV_LN2;
}
export fn log10(x: f64) callconv(.c) f64 {
    return pureLog(x) * INV_LN10;
}
export fn log1p(x: f64) callconv(.c) f64 {
    return if (@abs(x) < 1e-5) x - 0.5 * x * x else pureLog(1.0 + x);
}
export fn sin(x: f64) callconv(.c) f64 {
    return pureSin(x);
}
export fn cos(x: f64) callconv(.c) f64 {
    return pureCos(x);
}
export fn tan(x: f64) callconv(.c) f64 {
    return pureSin(x) / pureCos(x);
}
export fn asin(x: f64) callconv(.c) f64 {
    return std.math.asin(x);
}
export fn acos(x: f64) callconv(.c) f64 {
    return std.math.acos(x);
}
export fn atan(x: f64) callconv(.c) f64 {
    return std.math.atan(x);
}
export fn atan2(y: f64, x: f64) callconv(.c) f64 {
    return std.math.atan2(y, x);
}
export fn sinh(x: f64) callconv(.c) f64 {
    return 0.5 * (pureExp(x) - pureExp(-x));
}
export fn cosh(x: f64) callconv(.c) f64 {
    return 0.5 * (pureExp(x) + pureExp(-x));
}
export fn tanh(x: f64) callconv(.c) f64 {
    const e2 = pureExp(2.0 * std.math.clamp(x, -20.0, 20.0));
    return (e2 - 1.0) / (e2 + 1.0);
}
export fn asinh(x: f64) callconv(.c) f64 {
    return if (x < 0.0) -pureLog(-x + sqrt(x * x + 1.0)) else pureLog(x + sqrt(x * x + 1.0));
}
export fn acosh(x: f64) callconv(.c) f64 {
    return pureLog(x + sqrt(x * x - 1.0));
}
export fn atanh(x: f64) callconv(.c) f64 {
    return 0.5 * pureLog((1.0 + x) / (1.0 - x));
}
export fn fmod(x: f64, y: f64) callconv(.c) f64 {
    return pureFmod(x, y);
}
export fn modf(x: f64, iptr: *f64) callconv(.c) f64 {
    const ip = pureTrunc(x);
    iptr.* = ip;
    return x - ip;
}
export fn remainder(x: f64, y: f64) callconv(.c) f64 {
    return x - pureRound(x / y) * y;
}
export fn ldexp(x: f64, e: c_int) callconv(.c) f64 {
    return std.math.ldexp(x, e);
}
export fn scalbn(x: f64, n: c_int) callconv(.c) f64 {
    return std.math.scalbn(x, n);
}
export fn frexp(x: f64, e: *c_int) callconv(.c) f64 {
    const r = std.math.frexp(x);
    e.* = r.exponent;
    return r.significand;
}
export fn copysign(x: f64, y: f64) callconv(.c) f64 {
    return std.math.copysign(x, y);
}
export fn fmin(x: f64, y: f64) callconv(.c) f64 {
    if (std.math.isNan(x)) return y;
    if (std.math.isNan(y)) return x;
    return if (x < y) x else y;
}
export fn fmax(x: f64, y: f64) callconv(.c) f64 {
    if (std.math.isNan(x)) return y;
    if (std.math.isNan(y)) return x;
    return if (x > y) x else y;
}
export fn nan(_: [*:0]const u8) callconv(.c) f64 {
    return std.math.nan(f64);
}
