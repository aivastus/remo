//! CPU geometry generators. The VC4 submission driver stays in the Matrix.
const abi = @import("service_abi.zig");
const corridor = @import("build_config").corridor;
var gyro: @import("torus_scene.zig").Geometry(false) = .{};
export const service_api: abi.Scenes linksection(".service_api") = .{
    .validate = validate,
    .draw = draw,
};
fn validate(ptr: [*]const u8, n: usize, capacity: usize) callconv(.c) bool {
    return corridor and @import("p2d3").validate(ptr[0..n], capacity);
}
fn draw(out: [*]volatile abi.Vertex, w: u32, h: u32, angle: f32, mode: u32, ptr: [*]const u8, n: usize) callconv(.c) u32 {
    if (mode == 0) return @intCast(gyro.build(out, w, h, angle));
    if (corridor) return @import("p2d3").draw(abi.Vertex, ptr[0..n], out, w, h, angle, mode);
    return 0;
}
