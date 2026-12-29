//! REMOX Phase A: Unified Capability-Bearing POSIX FD Table & QNX-Style `/dev/*` Resource Managers.
//! Zero dynamic heap allocation. All path normalization, capability checks, and stat/poll layouts
//! are architecture-independent and unit-tested.
const std = @import("std");

pub const MAX_FDS: usize = 16;

// POSIX open(2) flags
pub const O_RDONLY: u32 = 0;
pub const O_WRONLY: u32 = 1;
pub const O_RDWR: u32 = 2;
pub const O_ACCMODE: u32 = 3;
pub const O_NONBLOCK: u32 = 0x800;

// POSIX lseek(2) whence
pub const SEEK_SET: u32 = 0;
pub const SEEK_CUR: u32 = 1;
pub const SEEK_END: u32 = 2;

// POSIX clock IDs & clock_nanosleep flags
pub const CLOCK_REALTIME: u32 = 0;
pub const CLOCK_MONOTONIC: u32 = 1;
pub const TIMER_ABSTIME: u32 = 1;

// POSIX poll(2) events
pub const POLLIN: i16 = 0x0001;
pub const POLLOUT: i16 = 0x0004;
pub const POLLERR: i16 = 0x0008;
pub const POLLHUP: i16 = 0x0010;
pub const POLLNVAL: i16 = 0x0020;

// POSIX st_mode file types
pub const S_IFCHR: u32 = 0o020000;
pub const S_IFREG: u32 = 0o100000;

// Negative POSIX errno values returned by ARMv7 EABI `svc #0`
pub const EPERM: i32 = -1;
pub const ENOENT: i32 = -2;
pub const EBADF: i32 = -9;
pub const EAGAIN: i32 = -11;
pub const ENOMEM: i32 = -12;
pub const EACCES: i32 = -13;
pub const EFAULT: i32 = -14;
pub const EINVAL: i32 = -22;
pub const EMFILE: i32 = -24;
pub const ESPIPE: i32 = -29;
pub const ENOSYS: i32 = -38;

// Per-FD Capsicum/INTEGRITY capability rights
pub const RIGHT_READ: u32 = 1 << 0;
pub const RIGHT_WRITE: u32 = 1 << 1;
pub const RIGHT_SEEK: u32 = 1 << 2;
pub const RIGHT_STAT: u32 = 1 << 3;
pub const RIGHT_POLL: u32 = 1 << 4;

// Process-level capability bits (shared with sched.zig)
pub const CAP_STDOUT: u32 = 1 << 0;
pub const CAP_CLOCK: u32 = 1 << 1;
pub const CAP_SLEEP: u32 = 1 << 2;
pub const CAP_FS_READ: u32 = 1 << 3;
pub const CAP_DEV_VSYNC: u32 = 1 << 4;
pub const CAP_DEV_INPUT: u32 = 1 << 5;
pub const CAP_DEV_DISPLAY: u32 = 1 << 6;
pub const CAP_DEV_AUDIO: u32 = 1 << 7;
pub const CAP_DEV_V3D: u32 = 1 << 8;
pub const CAP_SPAWN: u32 = 1 << 9;
pub const CAP_SHM: u32 = 1 << 10;
pub const CAP_DEFAULT_USER: u32 = CAP_STDOUT | CAP_CLOCK | CAP_SLEEP | CAP_FS_READ | CAP_DEV_VSYNC | CAP_DEV_INPUT | CAP_DEV_AUDIO | CAP_DEV_V3D | CAP_SPAWN | CAP_SHM;
pub const CAP_ALL: u32 = 0xFFFF_FFFF;

/// Clean POSIX 64-bit Timespec (16 bytes, strictly aligned).
pub const Timespec = extern struct {
    tv_sec: i64 = 0,
    tv_nsec: i32 = 0,
    _pad: i32 = 0,

    pub fn fromUs(us: u64) Timespec {
        return .{
            .tv_sec = @intCast(us / 1_000_000),
            .tv_nsec = @intCast((us % 1_000_000) * 1000),
        };
    }

    pub fn toUs(self: Timespec) ?u64 {
        if (self.tv_sec < 0 or self.tv_nsec < 0 or self.tv_nsec >= 1_000_000_000) return null;
        return @as(u64, @intCast(self.tv_sec)) * 1_000_000 + @as(u64, @intCast(self.tv_nsec)) / 1000;
    }
};

/// Clean POSIX PollFd (8 bytes, matches standard `struct pollfd`).
pub const PollFd = extern struct {
    fd: i32 = -1,
    events: i16 = 0,
    revents: i16 = 0,
};

/// Clean POSIX fstat structure (32 bytes, zero padding ambiguity).
pub const RemoxStat = extern struct {
    st_mode: u32 = 0,
    st_ino: u32 = 0,
    st_size: u64 = 0,
    st_blksize: u32 = 4096,
    st_blocks: u32 = 0,
    st_rights: u32 = 0,
    st_dev_kind: u32 = 0,
};

/// Structured 16-byte event returned by `read("/dev/vsync")`.
pub const VsyncEvent = extern struct {
    seq: u32 = 0,
    width: u16 = 0,
    height: u16 = 0,
    timestamp_us: u64 = 0,
};

/// Structured 16-byte event returned by `read("/dev/input0")`.
pub const InputEvent = extern struct {
    seq: u32 = 0,
    mouse_x: i16 = 0,
    mouse_y: i16 = 0,
    buttons: u8 = 0,
    key_ascii: u8 = 0,
    key_code: u16 = 0,
    timestamp_us: u32 = 0,
};

/// Structured 24-byte hardware telemetry returned by `read("/dev/v3d0")`.
pub const V3dInfo = extern struct {
    ready: u32 = 0,
    qpus: u32 = 0,
    gpu_mhz: u32 = 0,
    frames: u32 = 0,
    triangles: u32 = 0,
    render_us: u32 = 0,
};

pub const FdKind = enum(u8) {
    unused = 0,
    dev_null = 1,
    dev_zero = 2,
    dev_console = 3,
    dev_vsync = 4,
    dev_clock = 5,
    dev_urandom = 6,
    dev_input = 7,
    dev_display = 8,
    fs_file = 9,
    dev_pulse = 10,
    dev_audio = 11,
    dev_v3d = 12,
    shm_obj = 13,
};

pub const FdEntry = struct {
    kind: FdKind = .unused,
    rights: u32 = 0,
    flags: u32 = 0,
    offset: u64 = 0,
    file_size: u32 = 0,
    last_seq: u32 = 0,
    path_len: u8 = 0,
    path: [64]u8 = @splat(0),

    pub fn pathSlice(self: *const FdEntry) []const u8 {
        return self.path[0..self.path_len];
    }

    pub fn setPath(self: *FdEntry, s: []const u8) void {
        const n = @min(s.len, self.path.len);
        @memcpy(self.path[0..n], s[0..n]);
        self.path_len = @intCast(n);
    }
};

pub const FdTable = struct {
    slots: [MAX_FDS]FdEntry = @splat(.{}),

    /// Initialize standard POSIX fds 0 (/dev/null), 1 (/dev/console), 2 (/dev/console).
    pub fn initStdio(self: *FdTable, proc_caps: u32) void {
        for (&self.slots) |*s| s.* = .{};
        self.slots[0] = .{
            .kind = .dev_null,
            .rights = RIGHT_READ | RIGHT_STAT | RIGHT_POLL,
            .flags = O_RDONLY,
        };
        const out_rights: u32 = RIGHT_STAT | RIGHT_POLL | (if ((proc_caps & CAP_STDOUT) != 0) RIGHT_WRITE else 0);
        self.slots[1] = .{ .kind = .dev_console, .rights = out_rights, .flags = O_WRONLY };
        self.slots[2] = .{ .kind = .dev_console, .rights = out_rights, .flags = O_WRONLY };
    }

    pub fn allocFd(self: *FdTable) ?usize {
        var i: usize = 3;
        while (i < MAX_FDS) : (i += 1) {
            if (self.slots[i].kind == .unused) return i;
        }
        return null;
    }

    pub fn get(self: *FdTable, fd: i32) ?*FdEntry {
        if (fd < 0 or fd >= MAX_FDS) return null;
        const entry = &self.slots[@intCast(fd)];
        if (entry.kind == .unused) return null;
        return entry;
    }

    pub fn close(self: *FdTable, fd: i32) i32 {
        const entry = self.get(fd) orelse return EBADF;
        entry.* = .{};
        return 0;
    }
};

pub const ResolvedPath = union(enum) {
    device: FdKind,
    fs_rel: []const u8,
    invalid,
};

/// Resolve a POSIX path into either a QNX-style `/dev/*` resource manager or a safe REMOXFS relative path.
/// Rejects empty paths, control characters, and any `..` traversal component (EACCES).
pub fn resolvePath(raw: []const u8) ResolvedPath {
    if (raw.len == 0 or raw.len > 64) return .invalid;
    for (raw) |c| {
        if (c < 0x20 or c == 0x7F or c == '\\') return .invalid;
    }
    if (std.mem.eql(u8, raw, "/dev/null")) return .{ .device = .dev_null };
    if (std.mem.eql(u8, raw, "/dev/zero")) return .{ .device = .dev_zero };
    if (std.mem.eql(u8, raw, "/dev/console")) return .{ .device = .dev_console };
    if (std.mem.eql(u8, raw, "/dev/vsync")) return .{ .device = .dev_vsync };
    if (std.mem.eql(u8, raw, "/dev/clock")) return .{ .device = .dev_clock };
    if (std.mem.eql(u8, raw, "/dev/urandom")) return .{ .device = .dev_urandom };
    if (std.mem.eql(u8, raw, "/dev/input0")) return .{ .device = .dev_input };
    if (std.mem.eql(u8, raw, "/dev/display0")) return .{ .device = .dev_display };
    if (std.mem.eql(u8, raw, "/dev/pulse")) return .{ .device = .dev_pulse };
    if (std.mem.eql(u8, raw, "/dev/audio0")) return .{ .device = .dev_audio };
    if (std.mem.eql(u8, raw, "/dev/v3d0")) return .{ .device = .dev_v3d };
    if (std.mem.startsWith(u8, raw, "/dev/")) return .invalid;

    // Strip leading slashes for REMOXFS relative path
    var start: usize = 0;
    while (start < raw.len and raw[start] == '/') : (start += 1) {}
    const rel = raw[start..];
    if (rel.len == 0) return .invalid;

    // Strictly reject any `.` or `..` path traversal segment or empty segment `//`
    var seg_start: usize = 0;
    var i: usize = 0;
    while (i <= rel.len) : (i += 1) {
        if (i == rel.len or rel[i] == '/') {
            const seg = rel[seg_start..i];
            if (seg.len == 0 or std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) {
                return .invalid;
            }
            seg_start = i + 1;
        }
    }
    return .{ .fs_rel = rel };
}

/// Compute granted capability rights for opening a device/file under `proc_caps` and `open_flags`.
pub fn openRights(kind: FdKind, proc_caps: u32, flags: u32) ?u32 {
    const acc = flags & O_ACCMODE;
    const want_r = (acc == O_RDONLY or acc == O_RDWR);
    const want_w = (acc == O_WRONLY or acc == O_RDWR);
    return switch (kind) {
        .unused => null,
        .dev_null, .dev_zero => RIGHT_STAT | RIGHT_POLL | (if (want_r) RIGHT_READ else 0) | (if (want_w) RIGHT_WRITE else 0),
        .dev_console => blk: {
            if (want_w and (proc_caps & CAP_STDOUT) == 0) break :blk null;
            break :blk RIGHT_STAT | RIGHT_POLL | (if (want_w) RIGHT_WRITE else 0);
        },
        .dev_vsync => blk: {
            if (want_w or (proc_caps & CAP_DEV_VSYNC) == 0) break :blk null;
            break :blk RIGHT_READ | RIGHT_STAT | RIGHT_POLL;
        },
        .dev_clock => blk: {
            if (want_w or (proc_caps & CAP_CLOCK) == 0) break :blk null;
            break :blk RIGHT_READ | RIGHT_STAT | RIGHT_POLL;
        },
        .dev_urandom => blk: {
            if (want_w) break :blk null;
            break :blk RIGHT_READ | RIGHT_STAT | RIGHT_POLL;
        },
        .dev_input => blk: {
            if (want_w or (proc_caps & CAP_DEV_INPUT) == 0) break :blk null;
            break :blk RIGHT_READ | RIGHT_STAT | RIGHT_POLL;
        },
        .dev_display => blk: {
            if (want_w and (proc_caps & CAP_DEV_DISPLAY) == 0) break :blk null;
            break :blk RIGHT_READ | RIGHT_STAT | RIGHT_POLL | (if (want_w) RIGHT_WRITE else 0);
        },
        .dev_pulse => blk: {
            if (want_w) break :blk null;
            break :blk RIGHT_READ | RIGHT_STAT | RIGHT_POLL;
        },
        .dev_audio => blk: {
            if ((proc_caps & CAP_DEV_AUDIO) == 0) break :blk null;
            break :blk RIGHT_STAT | RIGHT_POLL | (if (want_w) RIGHT_WRITE else 0);
        },
        .dev_v3d => blk: {
            if (want_w or (proc_caps & CAP_DEV_V3D) == 0) break :blk null;
            break :blk RIGHT_READ | RIGHT_STAT | RIGHT_POLL;
        },
        .shm_obj => blk: {
            if ((proc_caps & CAP_SHM) == 0) break :blk null;
            break :blk RIGHT_READ | RIGHT_WRITE | RIGHT_STAT;
        },
        .fs_file => blk: {
            if (want_w) break :blk null; // Phase A REMOXFS POSIX access is read-only for PL0 sandboxes
            if ((proc_caps & CAP_FS_READ) == 0) break :blk null;
            break :blk RIGHT_READ | RIGHT_SEEK | RIGHT_STAT | RIGHT_POLL;
        },
    };
}

/// Apply POSIX `lseek` semantics to a seekable file entry.
pub fn seekEntry(entry: *FdEntry, offset: i32, whence: u32) i32 {
    if ((entry.rights & RIGHT_SEEK) == 0 or entry.kind != .fs_file) return ESPIPE;
    const base: i64 = switch (whence) {
        SEEK_SET => 0,
        SEEK_CUR => @intCast(entry.offset),
        SEEK_END => @intCast(entry.file_size),
        else => return EINVAL,
    };
    const next = base + @as(i64, offset);
    if (next < 0 or next > 0x7FFF_FFFF) return EINVAL;
    entry.offset = @intCast(next);
    return @intCast(next);
}

test "path resolution maps /dev/* resource managers and blocks traversal attacks" {
    const t = std.testing;
    try t.expectEqual(ResolvedPath{ .device = .dev_vsync }, resolvePath("/dev/vsync"));
    try t.expectEqual(ResolvedPath{ .device = .dev_null }, resolvePath("/dev/null"));
    try t.expectEqual(ResolvedPath{ .device = .dev_urandom }, resolvePath("/dev/urandom"));
    try t.expectEqual(ResolvedPath{ .device = .dev_input }, resolvePath("/dev/input0"));
    try t.expectEqual(ResolvedPath.invalid, resolvePath("/dev/kmem"));
    try t.expectEqual(ResolvedPath.invalid, resolvePath("/../secret"));
    try t.expectEqual(ResolvedPath.invalid, resolvePath("etc/../boot/kernel7.img"));
    try t.expectEqual(ResolvedPath.invalid, resolvePath("etc//motd"));
    try t.expectEqual(ResolvedPath.invalid, resolvePath(""));
    switch (resolvePath("/etc/motd")) {
        .fs_rel => |rel| try t.expectEqualStrings("etc/motd", rel),
        else => return error.TestUnexpectedResult,
    }
}

test "FD table, capability rights, Timespec conversion, and lseek semantics" {
    const t = std.testing;
    var fds: FdTable = .{};
    fds.initStdio(CAP_DEFAULT_USER);
    try t.expectEqual(FdKind.dev_console, fds.get(1).?.kind);
    try t.expect((fds.get(1).?.rights & RIGHT_WRITE) != 0);

    const fd = fds.allocFd().?;
    try t.expectEqual(@as(usize, 3), fd);
    fds.slots[fd] = .{
        .kind = .fs_file,
        .rights = openRights(.fs_file, CAP_DEFAULT_USER, O_RDONLY).?,
        .file_size = 100,
    };
    try t.expectEqual(@as(i32, 40), seekEntry(&fds.slots[fd], 40, SEEK_SET));
    try t.expectEqual(@as(i32, 55), seekEntry(&fds.slots[fd], 15, SEEK_CUR));
    try t.expectEqual(@as(i32, 90), seekEntry(&fds.slots[fd], -10, SEEK_END));
    try t.expectEqual(EINVAL, seekEntry(&fds.slots[fd], -1, SEEK_SET));
    try t.expectEqual(ESPIPE, seekEntry(fds.get(1).?, 0, SEEK_SET));
    try t.expectEqual(@as(i32, 0), fds.close(@intCast(fd)));
    try t.expectEqual(EBADF, fds.close(@intCast(fd)));

    // Capability enforcement: PL0 cannot open REMOXFS writable or /dev/vsync without cap
    try t.expectEqual(@as(?u32, null), openRights(.fs_file, CAP_DEFAULT_USER, O_WRONLY));
    try t.expectEqual(@as(?u32, null), openRights(.dev_vsync, CAP_STDOUT, O_RDONLY));

    // Timespec round-trip & invalid rejection
    const ts = Timespec.fromUs(2_500_123);
    try t.expectEqual(@as(i64, 2), ts.tv_sec);
    try t.expectEqual(@as(i32, 500_123_000), ts.tv_nsec);
    try t.expectEqual(@as(?u64, 2_500_123), ts.toUs());
    try t.expectEqual(@as(?u64, null), (Timespec{ .tv_sec = -1, .tv_nsec = 0 }).toUs());
    try t.expectEqual(@as(?u64, null), (Timespec{ .tv_sec = 0, .tv_nsec = 1_000_000_000 }).toUs());
}
