//! Resident display lease. The disk service owns all widget state.
const abi = @import("desktop_api.zig");
const ui = @import("desktop.zig");
const api: *const abi.Api = @ptrFromInt(@import("service_abi.zig").Role.desktop.constants());
pub const Client = struct {
    fb: abi.Frame = undefined,
    page: u32 = 0,
    double_buf: bool = false,
    dirty: bool = true,
    recovered: bool = false,
    view: abi.View = .{},

    pub fn enter(self: *Client, cal: *const abi.Cal, native: bool) bool {
        self.fb = ui.allocate(native);
        if (!api.enter(&@import("desktop_host.zig").api, &self.fb, cal, self.recovered, &self.view)) return false;
        self.recovered = false;
        self.double_buf = self.fb.virt_height >= self.fb.height * 2;
        self.page = 0;
        self.dirty = true;
        if (native) @import("pointer.zig").start(self.view.x, self.view.y, .{
            cal.left, @as(i32, @intCast(self.fb.width)) - cal.right - 1,
            cal.top,  @as(i32, @intCast(self.fb.height)) - cal.bottom - 1,
        }, false, ui.Desktop.drawCursorAt);
        return true;
    }

    pub fn handleHid(self: *Client, input: abi.Event, cal: *const abi.Cal) ui.AppChoice {
        const choice = api.event(&input, cal, &self.view);
        self.dirty = self.dirty or self.view.dirty;
        return @fromBackingInt(choice);
    }

    pub fn render(self: *Client, info: *const ui.DesktopInfo, stats: *@import("net.zig").LiveStats) void {
        api.render(@bitCast(info.ip), &info.cal, &self.view);
        self.page = self.view.page;
        self.dirty = self.view.dirty;
        stats.ren_us = self.view.ren_us;
        stats.blt_us = self.view.blt_us;
        stats.fb_arm_addr = self.fb.arm_addr + self.page * self.fb.height * self.fb.pitch;
    }
};
