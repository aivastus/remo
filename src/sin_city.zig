//! The Judge Thread's Sin City Jurisdiction: Quarantine -> Rehabilitation / Probation vs. Permanent Banishment.
//!
//! Ideology:
//!   - Misbehaving processes are immediately stripped of live outputs and sent to Sin City.
//!   - Recoverable faults (WCET overrun, missed deadline, envelope breach) below MAX_STRIKES enter
//!     `probation` (willing to be fixed — eligible for tightened-budget relaunch or live repair).
//!   - Security boundary violations (MMU domain fault, illegal instruction, prefetch abort, SVC pointer escape)
//!     or repeat offenders (`strikes >= MAX_STRIKES`) are `banished_forever`: their `(name, image_crc32)`
//!     is blacklisted from respawning until a repaired build with a new CRC32 replaces it (Redemption).
const std = @import("std");

pub const MAX_DOCKET: usize = 16;
pub const MAX_STRIKES: u8 = 3;

pub const Crime = enum(u8) {
    none = 0,
    mmu_domain_fault = 1,
    prefetch_abort = 2,
    illegal_instruction = 3,
    wcet_overrun = 4,
    envelope_breach = 5,
    svc_escape = 6,

    pub fn isSecurityViolation(self: Crime) bool {
        return switch (self) {
            .mmu_domain_fault, .prefetch_abort, .illegal_instruction, .svc_escape => true,
            .none, .wcet_overrun, .envelope_breach => false,
        };
    }

    pub fn label(self: Crime) []const u8 {
        return switch (self) {
            .none => "NONE",
            .mmu_domain_fault => "MMU_DOMAIN_FAULT",
            .prefetch_abort => "PREFETCH_ABORT",
            .illegal_instruction => "ILLEGAL_INSN",
            .wcet_overrun => "WCET_OVERRUN",
            .envelope_breach => "ENVELOPE_BREACH",
            .svc_escape => "SVC_ESCAPE",
        };
    }
};

pub const Status = enum(u8) {
    unused = 0,
    probation = 1, // Willing to be fixed: quarantined with strike, allowed tightened relaunch
    banished_forever = 2, // Refuses to be fixed or security attacker: image CRC32 locked out
    redeemed = 3, // Replaced with a new fixed build (different CRC32) -> clean slate
};

pub const DocketEntry = struct {
    status: Status = .unused,
    strikes: u8 = 0,
    redemptions: u16 = 0,
    last_crime: Crime = .none,
    image_crc32: u32 = 0,
    last_pid: u32 = 0,
    last_pc: u32 = 0,
    name_len: u8 = 0,
    name: [24]u8 = @splat(0),

    pub fn nameSlice(self: *const DocketEntry) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn setName(self: *DocketEntry, s: []const u8) void {
        const n = @min(s.len, self.name.len);
        @memcpy(self.name[0..n], s[0..n]);
        self.name_len = @intCast(n);
    }
};

pub const Verdict = struct {
    status: Status,
    strikes: u8,
    banished_permanently: bool,
};

pub const Tribunal = struct {
    entries: [MAX_DOCKET]DocketEntry = @splat(.{}),
    total_sentenced: u32 = 0,
    total_probations: u32 = 0,
    total_banished: u32 = 0,
    total_redeemed: u32 = 0,

    fn findOrAlloc(self: *Tribunal, name: []const u8) ?*DocketEntry {
        for (&self.entries) |*e| {
            if (e.status != .unused and std.mem.eql(u8, e.nameSlice(), name)) return e;
        }
        for (&self.entries) |*e| {
            if (e.status == .unused) {
                e.* = .{};
                e.setName(name);
                return e;
            }
        }
        // Reclaim an already-redeemed slot before dropping active banishments
        for (&self.entries) |*e| {
            if (e.status == .redeemed) {
                e.* = .{};
                e.setName(name);
                return e;
            }
        }
        return null;
    }

    /// Judge Thread sentences an offending process to Sin City (probation or permanent banishment).
    pub fn sentence(self: *Tribunal, name: []const u8, image_crc32: u32, pid: u32, crime: Crime, fault_pc: u32) Verdict {
        self.total_sentenced +%= 1;
        const e = self.findOrAlloc(name) orelse {
            self.total_banished +%= 1;
            return .{ .status = .banished_forever, .strikes = MAX_STRIKES, .banished_permanently = true };
        };

        // If the binary image changed since the last record, reset strike counter for the new build
        if (e.image_crc32 != 0 and image_crc32 != 0 and e.image_crc32 != image_crc32) {
            e.strikes = 0;
        }
        e.image_crc32 = image_crc32;
        e.last_pid = pid;
        e.last_crime = crime;
        e.last_pc = fault_pc;
        e.strikes = @min(MAX_STRIKES, e.strikes +| 1);

        if (crime.isSecurityViolation() or e.strikes >= MAX_STRIKES) {
            e.status = .banished_forever;
            self.total_banished +%= 1;
            return .{ .status = .banished_forever, .strikes = e.strikes, .banished_permanently = true };
        }

        e.status = .probation;
        self.total_probations +%= 1;
        return .{ .status = .probation, .strikes = e.strikes, .banished_permanently = false };
    }

    /// Check whether `(name, image_crc32)` is allowed to launch into The Matrix.
    /// Permanently banished builds cannot respawn until replaced by a fixed build (new CRC32).
    pub fn mayLaunch(self: *const Tribunal, name: []const u8, image_crc32: u32) bool {
        for (&self.entries) |*e| {
            if (e.status == .banished_forever and std.mem.eql(u8, e.nameSlice(), name)) {
                if (e.image_crc32 == 0 or image_crc32 == 0 or e.image_crc32 == image_crc32) {
                    return false;
                }
            }
        }
        return true;
    }

    /// Tightened WCET budget multiplier for processes re-entering on probation (halves budget per strike).
    pub fn probationBudgetUs(self: *const Tribunal, name: []const u8, base_budget_us: u64) u64 {
        if (base_budget_us == 0) return 0;
        for (&self.entries) |*e| {
            if (e.status == .probation and std.mem.eql(u8, e.nameSlice(), name) and e.strikes > 0) {
                const shift: u6 = @intCast(@min(e.strikes, 3));
                return @max(base_budget_us >> shift, 5_000);
            }
        }
        return base_budget_us;
    }

    /// Called when a live-patched binary is installed: a different CRC32 redeems the app cleanly!
    pub fn onBuildInstalled(self: *Tribunal, name: []const u8, new_crc32: u32) bool {
        for (&self.entries) |*e| {
            if (e.status != .unused and std.mem.eql(u8, e.nameSlice(), name)) {
                if (e.status == .banished_forever or e.status == .probation) {
                    if (new_crc32 != 0 and e.image_crc32 != new_crc32) {
                        e.status = .redeemed;
                        e.strikes = 0;
                        e.image_crc32 = new_crc32;
                        e.redemptions +%= 1;
                        self.total_redeemed +%= 1;
                        return true;
                    }
                }
            }
        }
        return false;
    }

    /// Explicit operator rehabilitation (`rehab <name>`): allows a quarantined process one clean probation chance.
    pub fn rehabilitate(self: *Tribunal, name: []const u8) bool {
        for (&self.entries) |*e| {
            if (e.status != .unused and std.mem.eql(u8, e.nameSlice(), name)) {
                if (e.status == .banished_forever and e.last_crime.isSecurityViolation()) {
                    // Security attackers must be fixed (new binary hash), never blindly pardoned!
                    return false;
                }
                e.status = .probation;
                e.strikes = @min(e.strikes, MAX_STRIKES - 1);
                return true;
            }
        }
        return false;
    }

    pub fn formatDocket(self: *const Tribunal, out: []u8) []const u8 {
        var pos: usize = 0;
        const hdr = std.fmt.bufPrint(
            out[pos..],
            "SIN CITY DOCKET (sentenced={d}, probation={d}, banished={d}, redeemed={d})\n",
            .{ self.total_sentenced, self.total_probations, self.total_banished, self.total_redeemed },
        ) catch return out[0..0];
        pos += hdr.len;

        var any = false;
        for (&self.entries) |*e| {
            if (e.status == .unused) continue;
            if (!any) {
                const th = std.fmt.bufPrint(out[pos..], "  STATUS    STRIKES  CRC32       CRIME             NAME\n", .{}) catch break;
                pos += th.len;
                any = true;
            }
            const st_str: []const u8 = switch (e.status) {
                .unused => "FREE    ",
                .probation => "PROBATN ",
                .banished_forever => "BANISHED",
                .redeemed => "REDEEMED",
            };
            const line = std.fmt.bufPrint(
                out[pos..],
                "  {s}  {d}/{d}      0x{X:0>8}  {s:<16}  {s}\n",
                .{ st_str, e.strikes, MAX_STRIKES, e.image_crc32, e.last_crime.label(), e.nameSlice() },
            ) catch break;
            pos += line.len;
        }
        return out[0..pos];
    }
};

test "recoverable WCET offenses enter probation until MAX_STRIKES, then permanent banishment" {
    const t = std.testing;
    var trib: Tribunal = .{};
    const crc_bad: u32 = 0x1111_2222;

    const v1 = trib.sentence("demo_hog", crc_bad, 10, .wcet_overrun, 0x0600_0040);
    try t.expectEqual(Status.probation, v1.status);
    try t.expectEqual(@as(u8, 1), v1.strikes);
    try t.expect(trib.mayLaunch("demo_hog", crc_bad));
    try t.expectEqual(@as(u64, 25_000), trib.probationBudgetUs("demo_hog", 50_000));

    const v2 = trib.sentence("demo_hog", crc_bad, 11, .wcet_overrun, 0x0600_0040);
    try t.expectEqual(Status.probation, v2.status);
    try t.expectEqual(@as(u8, 2), v2.strikes);
    try t.expect(trib.mayLaunch("demo_hog", crc_bad));

    const v3 = trib.sentence("demo_hog", crc_bad, 12, .wcet_overrun, 0x0600_0040);
    try t.expectEqual(Status.banished_forever, v3.status);
    try t.expect(v3.banished_permanently);
    try t.expect(!trib.mayLaunch("demo_hog", crc_bad));

    // Uploading a fixed build (new CRC32) redeems it cleanly!
    const crc_fixed: u32 = 0x3333_4444;
    try t.expect(trib.onBuildInstalled("demo_hog", crc_fixed));
    try t.expect(trib.mayLaunch("demo_hog", crc_fixed));
    try t.expectEqual(@as(u32, 1), trib.total_redeemed);
}

test "security attackers are immediately banished forever and cannot be blindly pardoned" {
    const t = std.testing;
    var trib: Tribunal = .{};
    const crc_atk: u32 = 0xDEAD_C0DE;

    const v = trib.sentence("rogue_exploit", crc_atk, 8, .mmu_domain_fault, 0x0610_0070);
    try t.expectEqual(Status.banished_forever, v.status);
    try t.expect(!trib.mayLaunch("rogue_exploit", crc_atk));
    try t.expect(!trib.rehabilitate("rogue_exploit")); // Must upload a genuinely fixed build!
    try t.expect(!trib.onBuildInstalled("rogue_exploit", crc_atk)); // Same broken hash rejected!
    try t.expect(trib.onBuildInstalled("rogue_exploit", 0xABCD_1234)); // New fixed build redeemed!
    try t.expect(trib.mayLaunch("rogue_exploit", 0xABCD_1234));
}
