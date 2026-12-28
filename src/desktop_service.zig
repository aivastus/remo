const abi = @import("desktop_api.zig");
const ui = @import("desktop.zig");
const uhd = @import("uhd.zig");

pub const disk_desktop = true;
var desk: ui.Desktop = .{};

export const service_api: abi.Api linksection(".service_api") = .{
    .enter = enter,
    .event = event,
    .render = render,
};
fn publish(out: *abi.View) void {
    out.dirty = desk.dirty;
    out.dragging = desk.dragging_win != null;
    out.x = desk.cursor_x;
    out.y = desk.cursor_y;
    out.page = desk.page;
}
fn enter(port: *const abi.Host, fb: *const abi.Frame, cal: *const abi.Cal, recovered: bool, out: *abi.View) callconv(.c) bool {
    ui.host = port;
    desk.fb = fb.*;
    if (!desk.enter(cal, fb.arm_addr == uhd.base)) return false;
    if (recovered) {
        desk.win_sys.visible = true;
        desk.openCrashdumpNotepad();
    }
    publish(out);
    return true;
}
fn event(input: *const abi.Event, cal: *const abi.Cal, out: *abi.View) callconv(.c) u8 {
    const choice = desk.handleHid(input.*, cal);
    if (desk.cursor_dirty and !desk.dirty) desk.fastUpdateCursor();
    publish(out);
    return @backingInt(choice);
}
fn render(ip: u32, cal: *const abi.Cal, out: *abi.View) callconv(.c) void {
    desk.render(&.{ .ip = @bitCast(ip), .cal = cal.* }, out);
    publish(out);
}
