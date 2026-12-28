//! Build a triangle list directly in a Matrix-owned VC4 buffer. Only the
//! disk service knows about the demo's art, palette and timeline.
const std = @import("std");
const abi = @import("service_abi.zig");

const Canvas = struct {
    dst: []volatile abi.Vertex,
    count: usize = 0,
    width: i32,
    height: i32,
    left: i32,

    fn emit(self: *Canvas, x: i32, y: i32, rgb: u32) void {
        if (self.count < self.dst.len) {
            self.dst[self.count] = .{
                .xs = @intCast(std.math.clamp(x, -32768, 32767)),
                .ys = @intCast(std.math.clamp(y, -32768, 32767)),
                .zs = 0.5,
                .inv_w = 1.0,
                .v0 = @as(f32, @floatFromInt(rgb & 255)) / 255,
                .v1 = @as(f32, @floatFromInt((rgb >> 8) & 255)) / 255,
                .v2 = @as(f32, @floatFromInt((rgb >> 16) & 255)) / 255,
            };
        }
        self.count += 1;
    }

    pub fn point(self: *Canvas, x: i32, y: i32, color: u32) void {
        self.emit(self.left + @divTrunc(x * self.width, 320), @divTrunc(y * self.height, 256), color);
    }

    // Sprite X coordinates use double the horizontal resolution of the mesh.
    fn rect(self: *Canvas, x: i32, y: i32, right: i32, bottom: i32, color: u32) void {
        if (x >= 640) return;
        const x0 = self.left + @divTrunc(x * self.width, 640);
        const x1 = self.left + @divTrunc(@min(640, right) * self.width, 640);
        const y0 = @divTrunc(y * self.height, 256);
        const y1 = @divTrunc(bottom * self.height, 256);
        self.emit(x0, y0, color);
        self.emit(x1, y0, color);
        self.emit(x1, y1, color);
        self.emit(x0, y0, color);
        self.emit(x1, y1, color);
        self.emit(x0, y1, color);
    }

    fn runs(self: *Canvas, pixels: []const u8, colors: []const u32, x: i32, y: i32, comptime stride: usize, comptime scale: i32, skip: u8) void {
        var row: usize = 0;
        while (row < pixels.len) : (row += stride) {
            const top = y + @as(i32, @intCast(row / stride));
            var i: usize = 0;
            while (i < stride) {
                const start = i;
                const index = pixels[row + i];
                i += 1;
                while (i < stride and pixels[row + i] == index) i += 1;
                if (index != skip) self.rect(x + @as(i32, @intCast(start)) * scale, top, x + @as(i32, @intCast(i)) * scale, top + 1, colors[index]);
            }
        }
    }

    pub fn background(self: *Canvas, pixels: []const u8, palette: []const u32) void {
        // Most of the nebula is index 2. One rectangle covers that base.
        self.rect(0, 0, 640, 256, palette[2]);
        self.runs(pixels, palette, 0, 0, 320, 2, 2);
    }

    pub fn title(self: *Canvas, x: i32, y: i32, pixels: []const u8, palette: []const u32) void {
        self.runs(pixels, palette[34..], x, y, 192, 1, 0);
    }
};

pub fn draw(part: anytype, dst: []volatile abi.Vertex, w: u32, h: u32) usize {
    if (w == 0 or h == 0 or w > 1920 or h > 1080 or w * 3 < h * 4) return 0;
    const width = h * 4 / 3;
    var canvas: Canvas = .{ .dst = dst, .width = @intCast(width * 16), .height = @intCast(h * 16), .left = @intCast((w - width) * 8) };
    part.drawScene(&canvas);
    return if (canvas.count <= dst.len) canvas.count else 0;
}

test "1080p scene centers a 4:3 viewport and rejects incomplete triangles" {
    const triangle = struct {
        pub fn drawScene(_: @This(), canvas: anytype) void {
            canvas.point(0, 0, 0xFF0000);
            canvas.point(320, 256, 0x00FF00);
            canvas.point(160, 128, 0x0000FF);
        }
    }{};
    const t = std.testing;
    var vertices: [3]abi.Vertex = undefined;
    try t.expectEqual(3, draw(triangle, &vertices, 1920, 1080));
    try t.expectEqual(240 * 16, vertices[0].xs);
    try t.expectEqual(1680 * 16, vertices[1].xs);
    try t.expectEqual(1080 * 16, vertices[1].ys);
    try t.expectEqual(960 * 16, vertices[2].xs);
    try t.expectEqual(540 * 16, vertices[2].ys);
    try t.expectEqual(1.0, vertices[0].v2);
    try t.expectEqual(0, draw(triangle, vertices[0..2], 1920, 1080));
    try t.expectEqual(0, draw(triangle, &vertices, 640, 720));
}
