const std = @import("std");
const abi = @import("desktop_api.zig");
const hyp = @import("hyp_el2.zig");
const smp = @import("smp.zig");
const sched = @import("sched.zig");
const loader = @import("app_loader.zig");
const fs = @import("remoxfs.zig");
const mk = @import("multikernel.zig");
const foundation = @import("foundation.zig");
const uhd = @import("uhd.zig");
const pointer = @import("pointer.zig");

fn copy(dst: []u8, src: []const u8) void {
    const n = @min(src.len, dst.len);
    @memcpy(dst[0..n], src[0..n]);
}

fn snapshot(s: *abi.Snapshot) callconv(.c) void {
    s.* = .{
        .quantum_ms = smp.quantum_ms,
        .syscall_count = sched.syscall_count,
        .txg = fs.currentTxg(),
        .files = fs.fileCount(),
        .hyp = hyp.isActive(),
        .stage2 = hyp.isStage2Active(),
        .verdict = foundation.currentVerdict(),
        .sins = @atomicLoad(u32, &foundation.sin_city_total, .acquire),
        .heartbeat = @atomicLoad(u32, &mk.core_ticks[3], .acquire),
        .heals = @atomicLoad(u32, &mk.core0_reincarnate_count, .acquire),
        .crash = @atomicLoad(u32, &mk.crash.active, .acquire) != 0,
        .pc = mk.last_heal_pc,
        .lr = mk.last_heal_lr,
        .sp = mk.last_heal_sp,
        .cpsr = mk.last_heal_cpsr,
        .dfsr = mk.last_heal_dfsr,
        .dfar = mk.last_heal_dfar,
        .sec_faults_blocked = sched.sec_faults_blocked,
        .sec_last_pid = sched.sec_last_pid,
        .sec_last_addr = sched.sec_last_addr,
        .sec_last_fsr = sched.sec_last_fsr,
        .sec_last_domain = sched.sec_last_domain,
    };
    if (mk.last_heal_reason_len != 0) copy(&s.reason, mk.last_heal_reason[0..mk.last_heal_reason_len]) else if (s.crash) copy(&s.reason, mk.crash.reason[0..mk.crash.reason_len]);
    copy(&s.sec_last_kind, sched.sec_last_kind[0..sched.sec_last_kind_len]);
    copy(&s.sec_last_proc, sched.sec_last_proc[0..sched.sec_last_proc_len]);
    for (0..4) |i| {
        s.online[i] = smp.isCoreOnline(i);
        s.load[i] = sched.core_stats[i].load_pct;
    }
    for (&loader.apps, &s.apps) |*app, *out| {
        if (!app.used) continue;
        out.used = true;
        out.version = app.version;
        copy(&out.name, app.nameSlice());
    }
    var i: usize = 0;
    for (&sched.procs) |*p| {
        if (p.state == .unused or p.pid == 0) continue;
        const out = &s.procs[i];
        out.* = .{ .pid = p.pid, .running_core = p.running_core, .core_affinity = p.core_affinity, .cpu_pct = p.cpu_pct, .domain_id = p.domain_id, .is_kernel = p.is_kernel, .zombie = p.state == .zombie };
        copy(&out.name, p.nameSlice());
        copy(&out.status, p.state.shortName());
        i += 1;
        if (i == s.procs.len) break;
    }
}
fn tail(ptr: [*]u8, n: usize) callconv(.c) usize {
    return @import("log.zig").readTail(ptr[0..n]);
}
fn save(ptr: [*]const u8, n: usize) callconv(.c) bool {
    return fs.writeFile("notepad.txt", ptr[0..n], .text, "notepad");
}
fn launch(i: usize) callconv(.c) u32 {
    return loader.launchSlot(i);
}
fn probe() callconv(.c) u32 {
    return loader.launchRogueExploitTest();
}
fn outline(box: ?*const abi.Box) callconv(.c) void {
    if (@import("hw.zig").IS_ARMV7) pointer.outline(if (box) |b| b.* else null);
}
fn present() callconv(.c) void {
    if (@import("hw.zig").IS_ARMV7) pointer.present(@ptrFromInt(uhd.base), @ptrFromInt(uhd.canvas));
}
fn flip(y: u32) callconv(.c) void {
    _ = @import("mailbox.zig").setVirtualOffset(0, y);
}
pub const api: abi.Host = .{ .snapshot = snapshot, .tail = tail, .save = save, .launch = launch, .probe = probe, .outline = outline, .present = present, .flip = flip };
