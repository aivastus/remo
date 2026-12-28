//! TV calibration runs from a signed Matrix service. The host owns the
//! display lease, pointer and page flip. Only a borrowed frame crosses it.
const abi = @import("service_abi.zig");
const State = @import("testcard.zig").TestCardState;
const Event = @import("usb_eth.zig").HidEvent;

export const service_api: abi.TvCal linksection(".service_api") = .{
    .render = render,
    .event = event,
};

fn render(ctx: *anyopaque, ip: u32, arm: u32) callconv(.c) void {
    const state: *State = @ptrCast(@alignCast(ctx));
    state.render(@bitCast(ip), arm);
}

fn event(ctx: *anyopaque, input: *const anyopaque) callconv(.c) bool {
    const state: *State = @ptrCast(@alignCast(ctx));
    const ev: *const Event = @ptrCast(@alignCast(input));
    return state.handleHid(ev.*);
}
