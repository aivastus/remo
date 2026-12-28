//! Local desktop preview only. Physical arrow direction is independent
//! of the edge, so moving up increases the bottom inset.
const std = @import("std");

pub const Preview = struct {
    top: i32 = 0,
    bottom: i32 = 0,

    pub fn nudge(self: *Preview, key: u8, modifiers: u8, height: u32) bool {
        const dy: i32 = switch (key) {
            0x52 => -1,
            0x51 => 1,
            else => return false,
        };
        const limit: i32 = @intCast(height / 4);
        if (modifiers & 0x22 != 0) {
            self.top = std.math.clamp(self.top + dy, 0, limit);
        } else {
            self.bottom = std.math.clamp(self.bottom - dy, 0, limit);
        }
        return true;
    }
};

test "arrows move the selected physical edge one row without crossing the screen" {
    const t = std.testing;
    var lines: Preview = .{ .top = 7, .bottom = 5 };
    try t.expect(lines.nudge(0x52, 0, 2160));
    try t.expectEqualDeep(Preview{ .top = 7, .bottom = 6 }, lines);
    try t.expect(lines.nudge(0x51, 0, 2160));
    try t.expect(lines.nudge(0x51, 2, 2160));
    try t.expectEqualDeep(Preview{ .top = 8, .bottom = 5 }, lines);
    try t.expect(lines.nudge(0x52, 32, 2160));
    try t.expectEqualDeep(Preview{ .top = 7, .bottom = 5 }, lines);
    try t.expect(!lines.nudge(0x4f, 0, 2160));
    lines = .{};
    try t.expect(lines.nudge(0x51, 0, 2160));
    try t.expect(lines.nudge(0x52, 2, 2160));
    try t.expectEqualDeep(Preview{}, lines);
}
