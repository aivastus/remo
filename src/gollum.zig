//! Gollum. The only writers are PL2 on each core and the one-time setup
//! on CPU 0. The final vault page is outside the startup zeroing range.
//! Diagnostics can survive a warm image replacement with the same layout.
const std = @import("std");
const hw = @import("hw.zig");
const policy = @import("foundation_policy.zig");
const magic: u32 = 0x474f4c31; // GOL1
const depth = 16;
const Sample = extern struct { seq: u32, at_us: u32, pc: u32, cpsr: u32 };
const Trace = extern struct {
    committed: u32,
    mode: u32,
    previous_pc: u32,
    fault_pc: u32,
    syndrome: u32,
    address: u32,
    samples: [depth]Sample,
};
const Page = extern struct {
    signature: u32,
    epoch: u32,
    check: u32,
    incident: u32,
    incident_pc: u32,
    traces: [policy.cores]Trace,
};
comptime {
    if (@sizeOf(Page) > 4096) @compileError("Gollum exceeds the reserved page");
}
extern var __gollum_start: Page;
const page: *volatile Page = &__gollum_start;

fn valid() bool {
    return page.signature == magic and page.epoch != 0 and page.check == ~page.epoch;
}

pub fn begin() void {
    const warm = valid();
    const epoch = if (warm) page.epoch +% 1 else 1;
    page.signature = 0;
    for (0..policy.cores) |cid| {
        const t = &page.traces[cid];
        const seq = t.committed;
        const s = &t.samples[seq % depth];
        t.previous_pc = if (warm and seq != 0 and s.seq == seq) s.pc else 0;
        t.mode = 0;
        t.committed = 0;
        if (!warm) {
            t.fault_pc = 0;
            t.syndrome = 0;
            t.address = 0;
        }
    }
    if (!warm) {
        page.incident = 0;
        page.incident_pc = 0;
    }
    page.epoch = @max(1, epoch);
    page.check = ~page.epoch;
    hw.dmb();
    page.signature = magic;
}

pub fn capture(cid: usize, pc: u32, cpsr: u32) void {
    const t = &page.traces[cid];
    const next = @max(1, t.committed +% 1);
    const s = &t.samples[next % depth];
    const mode = asm volatile ("mrs %[r], cpsr"
        : [r] "=r" (-> u32),
    );
    t.mode = mode & 0x1f;
    s.seq = 0;
    hw.dmb();
    s.at_us = hw.read32(hw.SYSTIMER_BASE + 4);
    s.pc = pc;
    s.cpsr = cpsr;
    hw.dmb();
    s.seq = next;
    t.committed = next;
}

pub fn recordFault(cid: usize, pc: u32, syndrome: u32, address: u32) void {
    const t = &page.traces[cid];
    t.syndrome = syndrome;
    t.address = address;
    hw.dmb();
    t.fault_pc = pc;
}

pub fn recordDecision(q: policy.Incident) void {
    const t = &page.traces[q.target];
    const seq = t.committed;
    page.incident_pc = if (seq == 0) 0 else t.samples[seq % depth].pc;
    hw.dmb();
    page.incident = q.word();
}

pub fn formatStatus(out: []u8, core: ?u2) []const u8 {
    if (!@import("hyp_el2.zig").isActive() or !valid()) return std.fmt.bufPrint(out, "Gollum inactive\n", .{}) catch out[0..0];
    const incident = policy.Incident.fromWord(page.incident);
    const hdr = std.fmt.bufPrint(out, "Gollum PL2 epoch={d} last=#{d} Matrix {d} {s} PC=0x{X:0>8}\n", .{
        page.epoch, incident.id, incident.target, @tagName(incident.action), page.incident_pc,
    }) catch return out[0..0];
    var n = hdr.len;
    for (0..policy.cores) |c| {
        if (core != null and core.? != c) continue;
        const t = &page.traces[c];
        const seq = t.committed;
        const head = std.fmt.bufPrint(out[n..], "C{d} mode=0x{X} ticks={d} previous=0x{X:0>8} fault=0x{X:0>8} HSR=0x{X:0>8} addr=0x{X:0>8}\n", .{
            c, t.mode, seq, t.previous_pc, t.fault_pc, t.syndrome, t.address,
        }) catch break;
        n += head.len;
        for (0..@min(seq, if (core != null) @as(u32, depth) else 1)) |i| {
            const id = seq - i;
            const s = &t.samples[id % depth];
            if (s.seq != id) continue;
            hw.dmb();
            const pc = s.pc;
            const cpsr = s.cpsr;
            const time = s.at_us;
            hw.dmb();
            if (s.seq != id) continue;
            const row = std.fmt.bufPrint(out[n..], "  t={d}us PC=0x{X:0>8} CPSR=0x{X:0>8}\n", .{ time, pc, cpsr }) catch break;
            n += row.len;
        }
    }
    return out[0..n];
}
