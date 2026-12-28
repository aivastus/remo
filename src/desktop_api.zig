//! Desktop ABI v1. The application owns the window tree and all text.
//! The Matrix supplies a bounded snapshot rather than scheduler pointers.
const std = @import("std");
pub const Box = @import("outline.zig").Box;
pub const Cal = @import("testcard.zig").CalibRect;
pub const Frame = @import("mailbox.zig").Framebuffer;
pub const Event = @import("usb_eth.zig").HidEvent;

pub const App = extern struct {
    used: bool = false,
    version: u32 = 0,
    name: [24]u8 = @splat(0),
    pub fn nameSlice(a: *const App) []const u8 {
        return std.mem.sliceTo(&a.name, 0);
    }
};
pub const Process = extern struct {
    pid: u32 = 0,
    running_core: u8 = 255,
    core_affinity: i8 = -1,
    cpu_pct: u8 = 0,
    domain_id: u8 = 0,
    is_kernel: bool = false,
    zombie: bool = false,
    status: [4]u8 = @splat(0),
    name: [20]u8 = @splat(0),
    pub fn nameSlice(p: *const Process) []const u8 {
        return std.mem.sliceTo(&p.name, 0);
    }
};

pub const Snapshot = extern struct {
    apps: [8]App = @splat(.{}),
    procs: [7]Process = @splat(.{}),
    quantum_ms: u32,
    syscall_count: u64,
    txg: u64,
    files: u64,
    online: [4]bool = @splat(false),
    load: [4]u8 = @splat(0),
    verdict: @import("foundation_policy.zig").Verdict,
    sins: u32,
    hyp: bool,
    stage2: bool,
    heartbeat: u32,
    heals: u32,
    crash: bool,
    reason: [160]u8 = @splat(0),
    pc: u32,
    lr: u32,
    sp: u32,
    cpsr: u32,
    dfsr: u32,
    dfar: u32,
    sec_faults_blocked: u32,
    sec_last_pid: u32,
    sec_last_addr: u32,
    sec_last_fsr: u32,
    sec_last_domain: u8,
    sec_last_kind: [12]u8 = @splat(0),
    sec_last_proc: [20]u8 = @splat(0),
};

pub const Host = extern struct {
    snapshot: *const fn (*Snapshot) callconv(.c) void,
    tail: *const fn ([*]u8, usize) callconv(.c) usize,
    save: *const fn ([*]const u8, usize) callconv(.c) bool,
    launch: *const fn (usize) callconv(.c) u32,
    probe: *const fn () callconv(.c) u32,
    outline: *const fn (?*const Box) callconv(.c) void,
    present: *const fn () callconv(.c) void,
    flip: *const fn (u32) callconv(.c) void,
};

pub const View = extern struct {
    dirty: bool = true,
    dragging: bool = false,
    x: i32 = 0,
    y: i32 = 0,
    page: u32 = 0,
    ren_us: u32 = 0,
    blt_us: u32 = 0,
};
pub const Api = extern struct {
    enter: *const fn (*const Host, *const Frame, *const Cal, bool, *View) callconv(.c) bool,
    event: *const fn (*const Event, *const Cal, *View) callconv(.c) u8,
    render: *const fn (u32, *const Cal, *View) callconv(.c) void,
};
