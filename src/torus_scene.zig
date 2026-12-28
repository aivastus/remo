//! Mesh generation shared by the legacy gyro and the user-space UHD app.
//! No bus addresses, GPU commands or hardware access.
const std = @import("std");
pub const NvVertex = @import("service_abi.zig").Vertex;
pub const uhd = @import("uhd.zig");
const Vec3 = struct { x: f32, y: f32, z: f32 };
const TriSort = struct { z_avg: f32, index: [3]u16 };

pub fn Geometry(comptime still: bool) type {
    return struct {
        const Self = @This();
        pub const capacity = if (still) 5200 else 1536;
        // A vertex belongs to four neighboring quads. Project and light it
        // once, then sort small indices instead of copying three vertices.
        vertices: [capacity]NvVertex = undefined,
        depths: [capacity]f32 = undefined,
        used: usize = 0,
        triangles: [capacity]TriSort = undefined,

        pub fn build(self: *Self, vdst: [*]volatile NvVertex, width: u32, height: u32, t_rad: f32) usize {
            const tri_buf = &self.triangles;
            self.used = 0;
            var tri_cnt: usize = 0;
            const live = still and width == uhd.live_size and height == uhd.live_size;
            const focal: f32 = @as(f32, @floatFromInt(if (live) @as(u32, uhd.height) else height)) * (if (still) @as(f32, 1.07) else @as(f32, 0.88));
            // A full-width absolute coordinate cannot fit in signed 12.4. Use
            // center-relative positions and move the viewport for each quadrant.
            const half_w: f32 = if (still and !live) 0 else @as(f32, @floatFromInt(width)) * 0.5;
            const half_h: f32 = if (still and !live) 0 else @as(f32, @floatFromInt(height)) * 0.5;

            // 1. Outer surgical-vermilion sculptural torus
            self.addTorus(tri_buf, &tri_cnt, if (live) 52 else if (still) 72 else 24, if (live) 24 else if (still) 36 else 16, 1.55, 0.44, t_rad * 0.9, t_rad * 1.2, t_rad * 0.4, 5.4, focal, half_w, half_h, 0.94, 0.34, 0.20);
            // 2. Inner sage-emerald interlocking gyro ring
            self.addTorus(tri_buf, &tri_cnt, if (live) 40 else if (still) 56 else 20, if (live) 18 else if (still) 24 else 12, 0.96, 0.21, -t_rad * 1.5, t_rad * 0.7, t_rad * 1.1, 5.4, focal, half_w, half_h, 0.36, 0.82, 0.62);
            // 3. Innermost warm-silver core ring (spins fast on orthogonal axis!)
            self.addTorus(tri_buf, &tri_cnt, if (live) 32 else if (still) 40 else 16, if (live) 16 else if (still) 20 else 10, 0.50, 0.13, t_rad * 2.1, -t_rad * 1.7, t_rad * 0.8, 5.4, focal, half_w, half_h, 0.90, 0.86, 0.74);

            // Back-to-front shell sort.
            var gap: usize = tri_cnt / 2;
            while (gap > 0) : (gap /= 2) {
                var i: usize = gap;
                while (i < tri_cnt) : (i += 1) {
                    const tmp = tri_buf[i];
                    var j = i;
                    while (j >= gap and tri_buf[j - gap].z_avg < tmp.z_avg) : (j -= gap) {
                        tri_buf[j] = tri_buf[j - gap];
                    }
                    tri_buf[j] = tmp;
                }
            }

            var vidx: usize = 0;
            for (tri_buf[0..tri_cnt]) |tr| {
                vdst[vidx] = self.vertices[tr.index[0]];
                vdst[vidx + 1] = self.vertices[tr.index[1]];
                vdst[vidx + 2] = self.vertices[tr.index[2]];
                vidx += 3;
            }

            return tri_cnt;
        }
        fn rotXYZ(p: Vec3, ax: f32, ay: f32, az: f32) Vec3 {
            const cx = @cos(ax);
            const sx = @sin(ax);
            const cy = @cos(ay);
            const sy = @sin(ay);
            const cz = @cos(az);
            const sz = @sin(az);
            // Rotate X
            const y1 = p.y * cx - p.z * sx;
            const z1 = p.y * sx + p.z * cx;
            // Rotate Y
            const x2 = p.x * cy + z1 * sy;
            const z2 = -p.x * sy + z1 * cy;
            // Rotate Z
            return .{
                .x = x2 * cz - y1 * sz,
                .y = x2 * sz + y1 * cz,
                .z = z2,
            };
        }

        fn addTorus(
            self: *Self,
            tris: []TriSort,
            tri_cnt: *usize,
            seg_u: usize,
            seg_v: usize,
            r_maj: f32,
            r_min: f32,
            ax: f32,
            ay: f32,
            az: f32,
            z_cam: f32,
            focal: f32,
            half_w: f32,
            half_h: f32,
            tint_r: f32,
            tint_g: f32,
            tint_b: f32,
        ) void {
            const base = self.used;
            self.used += seg_u * seg_v;
            std.debug.assert(self.used <= capacity);
            const two_pi: f32 = 2.0 * std.math.pi;
            var tube: [36]struct { c: f32, s: f32 } = undefined;
            for (tube[0..seg_v], 0..) |*pair, iv| {
                const v = two_pi * @as(f32, @floatFromInt(iv)) / @as(f32, @floatFromInt(seg_v));
                pair.* = .{ .c = @cos(v), .s = @sin(v) };
            }
            const lx: f32 = -0.45;
            const ly: f32 = -0.60;
            const lz: f32 = -0.66;
            for (0..seg_u) |iu| {
                const u = two_pi * @as(f32, @floatFromInt(iu)) / @as(f32, @floatFromInt(seg_u));
                const cu = @cos(u);
                const su = @sin(u);
                for (0..seg_v) |iv| {
                    const cv = tube[iv].c;
                    const sv = tube[iv].s;
                    const ring = r_maj + r_min * cv;
                    const p0: Vec3 = .{ .x = ring * cu, .y = ring * su, .z = r_min * sv };
                    const n0: Vec3 = .{ .x = cv * cu, .y = cv * su, .z = sv };
                    const p = rotXYZ(p0, ax, ay, az);
                    const normal = rotXYZ(n0, ax, ay, az);
                    const i = base + iu * seg_v + iv;
                    const z = p.z + z_cam;
                    const inv_z = 1.0 / @max(z, 0.5);
                    const sx = half_w + p.x * focal * inv_z;
                    const sy = half_h + p.y * focal * inv_z;
                    // Directional diffuse + specular highlight + rim glow
                    const ndl = @max(normal.x * lx + normal.y * ly + normal.z * lz, 0.0);
                    const rim = @max(1.0 - @abs(normal.z), 0.0);
                    const spec = ndl * ndl * ndl * ndl * ndl * ndl * 0.75;
                    const rr = std.math.clamp(0.08 * tint_r + ndl * tint_r + spec + rim * 0.25 * 0.90, 0.0, 1.0);
                    const gg = std.math.clamp(0.08 * tint_g + ndl * tint_g + spec + rim * 0.14 * 0.30, 0.0, 1.0);
                    const bb = std.math.clamp(0.10 * tint_b + ndl * tint_b + spec + rim * 0.22 * 0.95, 0.0, 1.0);
                    self.vertices[i] = .{
                        .xs = @intFromFloat(std.math.clamp(sx * 16.0, -32768.0, 32767.0)),
                        .ys = @intFromFloat(std.math.clamp(sy * 16.0, -32768.0, 32767.0)),
                        .zs = std.math.clamp(z * 0.08, 0.05, 0.99),
                        .inv_w = 1.0,
                        .v0 = bb, // BGR8888 byte 0 = Blue
                        .v1 = gg, // BGR8888 byte 1 = Green
                        .v2 = rr, // BGR8888 byte 2 = Red
                    };
                    self.depths[i] = z;
                }
            }

            for (0..seg_u) |iu| {
                const row = base + iu * seg_v;
                const next = base + ((iu + 1) % seg_u) * seg_v;
                for (0..seg_v) |iv| {
                    const iv1 = (iv + 1) % seg_v;
                    const corners = [_]usize{ row + iv, next + iv, next + iv1, row + iv1 };
                    for ([_][3]usize{ .{ 0, 1, 2 }, .{ 0, 2, 3 } }) |tp| {
                        if (tri_cnt.* >= tris.len) return;
                        const ia = corners[tp[0]];
                        const ib = corners[tp[1]];
                        const ic = corners[tp[2]];
                        const a = self.vertices[ia];
                        const b = self.vertices[ib];
                        const c = self.vertices[ic];
                        // 2D screen-space backface cull!
                        const cross = (@as(i32, b.xs) - @as(i32, a.xs)) * (@as(i32, c.ys) - @as(i32, a.ys)) -
                            (@as(i32, b.ys) - @as(i32, a.ys)) * (@as(i32, c.xs) - @as(i32, a.xs));
                        if (cross >= 0) continue;
                        tris[tri_cnt.*] = .{
                            .z_avg = (self.depths[ia] + self.depths[ib] + self.depths[ic]) * 0.3333,
                            .index = .{ @intCast(ia), @intCast(ib), @intCast(ic) },
                        };
                        tri_cnt.* += 1;
                    }
                }
            }
        }
    };
}

test "the disk scene spans four quadrants and fits the display ABI" {
    const t = std.testing;
    const G = Geometry(true);
    var mesh: G = .{};
    var dst: [G.capacity * 3]NvVertex = undefined;
    const n = mesh.build(&dst, uhd.width, uhd.height, 0.43);
    try t.expect(n > 0 and n < G.capacity and 3 * n <= uhd.max_vertices);
    var covered: [4]bool = @splat(false);
    for (dst[0 .. 3 * n]) |v| {
        try t.expect(uhd.validVertex(v));
        const x: usize = @intFromBool(v.xs > 0);
        const y: usize = @intFromBool(v.ys > 0);
        covered[2 * y + x] = true;
    }
    for (covered) |seen| try t.expect(seen);
}

test "the animated HD path keeps absolute screen coordinates" {
    const G = Geometry(false);
    var mesh: G = .{};
    var dst: [G.capacity * 3]NvVertex = undefined;
    const n = mesh.build(&dst, 1920, 1080, 0.43);
    try std.testing.expect(n > 0 and n < G.capacity);
    for (dst[0 .. 3 * n]) |v| try std.testing.expect(v.xs >= 0 and v.ys >= 0 and v.xs < 1920 * 16 and v.ys < 1080 * 16);
}

test "rotating 4K scene stays inside the native tile region" {
    const G = Geometry(true);
    var mesh: G = .{};
    var dst: [G.capacity * 3]NvVertex = undefined;
    for (0..32) |i| {
        const angle = @as(f32, @floatFromInt(i)) * 0.27;
        const n = mesh.build(&dst, uhd.live_size, uhd.live_size, angle);
        try std.testing.expect(n > 1000 and n < G.capacity);
        for (dst[0 .. 3 * n]) |v| try std.testing.expect(v.xs >= 0 and v.ys >= 0 and
            v.xs < uhd.live_size * 16 and v.ys < uhd.live_size * 16);
    }
}
