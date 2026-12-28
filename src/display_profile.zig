//! A small text record per physical mode, in L R T B order. Saved only
//! on an explicit exit from calibration, never on a drag or timer tick.
const std = @import("std");
const Cal = @import("testcard.zig").CalibRect;
const fs = @import("remoxfs.zig");
const mode = @import("uhd.zig");

// The first native console is visible before REMOXFS mounts.
pub const startup_uhd: Cal = .{
    .fb_w = mode.width,
    .fb_h = mode.height,
    .left = 0,
    .right = 0,
    .top = 0,
    .bottom = 0,
};

pub const Profiles = struct {
    hd: Cal = .{},
    uhd: Cal = startup_uhd,

    // Keep unsaved adjustments in the physical mode they belong to.
    pub fn select(self: *Profiles, current: Cal, native: bool) Cal {
        if (current.fb_w == mode.width and current.fb_h == mode.height)
            self.uhd = current
        else
            self.hd = current;
        return if (native) self.uhd else self.hd;
    }
};

fn path(cal: Cal) ?[]const u8 {
    if (cal.fb_w == mode.width and cal.fb_h == mode.height) return "sys/display/3840x2160.cfg";
    if (cal.fb_w == mode.hd.w and cal.fb_h == mode.hd.h) return "sys/display/1920x1080.cfg";
    return null;
}

fn parse(cal: Cal, raw: []const u8) ?Cal {
    var fields = std.mem.tokenizeAny(u8, raw, " \t\r\n");
    var next = cal;
    for ([_]*i32{ &next.left, &next.right, &next.top, &next.bottom }) |v| {
        v.* = std.fmt.parseInt(u16, fields.next() orelse return null, 10) catch return null;
    }
    if (fields.next() != null) return null;
    // Leave room for the controls even with a corrupt or mistyped profile.
    if (next.activeW() < cal.fb_w / 2 or next.activeH() < cal.fb_h / 2) return null;
    return next;
}

pub fn load(cal: Cal) Cal {
    var buf: [64]u8 = undefined;
    const n = fs.readFile(path(cal) orelse return cal, &buf) orelse return cal;
    return parse(cal, buf[0..n]) orelse cal;
}

pub fn save(cal: Cal) bool {
    const name = path(cal) orelse return false;
    var buf: [64]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "{d} {d} {d} {d}\n", .{ cal.left, cal.right, cal.top, cal.bottom }) catch return false;
    _ = parse(cal, line) orelse return false;
    var before: [64]u8 = undefined;
    if (fs.readFile(name, &before)) |n| {
        if (std.mem.eql(u8, before[0..n], line)) return true;
    }
    return fs.writeFile(name, line, .cfg, "tvcal");
}

test "native startup fills the screen and HD applications keep their own calibration" {
    const t = std.testing;
    try t.expectEqual(3840, startup_uhd.activeW());
    try t.expectEqual(2160, startup_uhd.activeH());
    var profiles: Profiles = .{};
    profiles.hd = parse(profiles.hd, "0 0 0 0").?;
    var desktop = startup_uhd;
    desktop.top = 2;
    var demo = profiles.select(desktop, false);
    try t.expectEqual(1920, demo.activeW());
    try t.expectEqual(1080, demo.activeH());
    demo.bottom = 4;
    try t.expectEqualDeep(desktop, profiles.select(demo, true));
    try t.expectEqualDeep(demo, profiles.select(desktop, false));
}

test "each output has its own margins and rejects incomplete or unusable profiles" {
    const check = std.testing.expect;
    const hd: Cal = .{};
    const uhd = hd.resized(3840, 2160);
    try check(!std.mem.eql(u8, path(hd).?, path(uhd).?));
    const a = parse(uhd, "43 37 20 22\n").?;
    try check(a.activeW() == 3760 and a.activeH() == 2118);
    try check(parse(hd, "0 0 0 0").?.activeW() == 1920);
    for ([_][]const u8{ "1 2", "0 0 0 0 0", "0 -1 0 0", "9999 1 1 1", "abc" }) |bad| try check(parse(uhd, bad) == null);
}
