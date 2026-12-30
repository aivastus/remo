//! Interactive & Non-Interactive REMOX OS Shell (`remox> `), served over SSH-2!
//! Connects directly to REMOXFS v1, FAT32 boot partition, 4-Core SMP Scheduler,
//! OSDI '26 kSTEP/Xkernel, QuickJS ES2023, .rapp loader, and HDMI registers.

const std = @import("std");
const hw = @import("hw.zig");
const smp = @import("smp.zig");
const sched = @import("sched.zig");
const app_loader = @import("app_loader.zig");
const js_runtime = @import("js_runtime.zig");
const rex_lang = @import("rex_lang.zig");
const v3d = @import("v3d.zig");
const vchiq = @import("vchiq.zig");
const mailbox = @import("mailbox.zig");
const fat32 = @import("fat32.zig");
const remoxfs = @import("remoxfs.zig");
const multikernel = @import("multikernel.zig");
const foundation = @import("foundation.zig");
const hyp_el2 = @import("hyp_el2.zig");
const log_mod = @import("log.zig");
const ipv6 = @import("ipv6.zig");

pub const ShellEffect = union(enum) {
    none,
    exit_session,
    reboot,
    crash_core0,
    set_app: u8,
};

pub const ShellCtx = struct {
    ip4: [4]u8,
    v6: *const ipv6.Ipv6State,
    arm_mhz: u32,
    fb_base_addr: usize,
    fb_arm_addr: usize,
    fb_width: u32,
    fb_height: u32,
    fb_virt_height: u32,
    fb_pitch: u32,
};

pub const ShellResult = struct {
    text: []const u8,
    effect: ShellEffect = .none,
};

pub fn banner(ctx: *const ShellCtx, out: []u8) []const u8 {
    var v6_buf: [48]u8 = undefined;
    const v6_str = ctx.v6.formatLinkLocal(&v6_buf);
    return std.fmt.bufPrint(
        out,
        "\x1b[1;36m=== REMOX OS v3.2 (The Foundation EL2 HYP + Stage-2 VTTBR | 4-Core Quorum | Sin City) ===\x1b[0m\r\n" ++
            "Host: \x1b[1;33mremox.local\x1b[0m  IPv4: {d}.{d}.{d}.{d}  IPv6: {s}  CPU: {d}MHz ({d} cores, EL2={s})\r\n" ++
            "Type \x1b[1;32mhyp\x1b[0m / \x1b[1;32mhyp-test\x1b[0m / \x1b[1;32ms2-test\x1b[0m / \x1b[1;32mquorum\x1b[0m / \x1b[1;32msincity\x1b[0m / \x1b[1;32mhelp\x1b[0m.\r\n",
        .{
            ctx.ip4[0],
            ctx.ip4[1],
            ctx.ip4[2],
            ctx.ip4[3],
            v6_str,
            ctx.arm_mhz,
            smp.online_core_count,
            if (hyp_el2.isStage2Active()) "HYP+S2" else if (hyp_el2.isActive()) "HYP-0x1A" else "SVC",
        },
    ) catch out[0..0];
}

pub fn execute(cmdline: []const u8, ctx: *const ShellCtx, out: []u8) ShellResult {
    const trimmed = std.mem.trim(u8, cmdline, " \t\r\n");
    if (trimmed.len == 0) return .{ .text = out[0..0] };

    // Split command word + remaining args
    var sp: usize = 0;
    while (sp < trimmed.len and trimmed[sp] != ' ' and trimmed[sp] != '\t') : (sp += 1) {}
    const cmd = trimmed[0..sp];
    const rest = std.mem.trimStart(u8, trimmed[sp..], " \t");

    if (std.mem.eql(u8, cmd, "help") or std.mem.eql(u8, cmd, "?")) {
        const txt =
            "REMOX Shell Commands:\r\n" ++
            "  uname             - OS, CPU, IPv4/IPv6 & mDNS info\r\n" ++
            "  ps / trace / rt   - 4-core SMP processes, kSTEP trace & RT partitions/PI\r\n" ++
            "  tune <ms|prio|fair> - OSDI '26 Xkernel live scheduler tuning\r\n" ++
            "  apps / run <name> / kill <pid> - Manage isolated USR-mode .rapp apps\r\n" ++
            "  hardware         - CPU, protection, GPU and codec counters\r\n" ++
            "  gollum [0..3]     - PL2 samples and last faults\r\n" ++
            "  quorum / sincity / rehab <name> - Foundation Quorum & Sin City Tribunal\r\n" ++
            "  hyp / hyp-test / s2-test - EL2 HYP + LPAE Stage-2 VTTBR hardware wall proofs!\r\n" ++
            "  exploit / wcet-test - Test hardware MMU Data Abort & CNTP WCET Sin City banishment!\r\n" ++
            "  cores / crashdump - Show 4-Core Multikernel status & Core 3 Debugger dump\r\n" ++
            "  crash0            - Intentionally panic Core 0 -> watch Core 3 seize control!\r\n" ++
            "  ls [dir] / tree / fs-init / cat <f> / write <f> <txt> / rm <f> - Unix REMOXFS v2\r\n" ++
            "  fs-run <f.rapp>   - Load & launch persistent .rapp from REMOXFS v1\r\n" ++
            "  sd-info / sd-ls / sd-cat <f> - Inspect EMMC & FAT32 boot partition\r\n" ++
            "  js <expr>         - Evaluate live ES2023 JavaScript (QuickJS + fs/gfx)\r\n" ++
            "  hdmi              - Inspect HVS / PixelValve2 / HDMI Packet RAM regs\r\n" ++
            "  app <desktop|nexus7|testcard> - Switch active TV display mode\r\n" ++
            "  log / reboot / exit\r\n";
        return .{ .text = copyOut(out, txt) };
    }

    if (std.mem.eql(u8, cmd, "exit") or std.mem.eql(u8, cmd, "quit") or std.mem.eql(u8, cmd, "logout")) {
        return .{ .text = copyOut(out, "Bye from REMOX! 🦖\r\n"), .effect = .exit_session };
    }

    if (std.mem.eql(u8, cmd, "reboot")) {
        return .{ .text = copyOut(out, "Triggering hardware watchdog reboot...\r\n"), .effect = .reboot };
    }

    if (std.mem.eql(u8, cmd, "cores") or std.mem.eql(u8, cmd, "crashdump")) {
        return .{ .text = multikernel.formatStatus(out) };
    }

    if (std.mem.eql(u8, cmd, "crash0")) {
        return .{ .text = copyOut(out, "Triggering intentional Core 0 panic -> OS-3 Immortal Debugger taking over!\r\n"), .effect = .crash_core0 };
    }

    if (std.mem.eql(u8, cmd, "uname")) {
        var v6_buf: [48]u8 = undefined;
        const v6_str = ctx.v6.formatLinkLocal(&v6_buf);
        const s = std.fmt.bufPrint(
            out,
            "REMOX 1.5.0 remox.local ARMv7 Cortex-A7 @ {d}MHz ({d} cores) IPv4={d}.{d}.{d}.{d} IPv6={s} uptime={d}s\n",
            .{
                ctx.arm_mhz, smp.online_core_count,
                ctx.ip4[0],  ctx.ip4[1],
                ctx.ip4[2],  ctx.ip4[3],
                v6_str,      hw.nowUs() / 1_000_000,
            },
        ) catch out[0..0];
        return .{ .text = s };
    }

    if (std.mem.eql(u8, cmd, "ps")) return .{ .text = sched.formatPs(out) };
    if (std.mem.eql(u8, cmd, "trace")) return .{ .text = sched.formatTrace(out) };
    if (std.mem.eql(u8, cmd, "rt")) return .{ .text = sched.formatRt(out) };
    if (std.mem.eql(u8, cmd, "apps")) return .{ .text = app_loader.formatAppList(out) };
    if (std.mem.eql(u8, cmd, "hdmi")) return .{ .text = mailbox.formatDisplayRegs(out) };
    if (std.mem.eql(u8, cmd, "sd-info")) return .{ .text = remoxfs.formatInfo(out) };
    if (std.mem.eql(u8, cmd, "sd-ls")) return .{ .text = fat32.listRoot(out) };
    if (std.mem.eql(u8, cmd, "ls") or std.mem.eql(u8, cmd, "fs-ls")) return .{ .text = remoxfs.formatLsDir(rest, out) };
    if (std.mem.eql(u8, cmd, "tree")) return .{ .text = remoxfs.formatTree(out) };
    if (std.mem.eql(u8, cmd, "fs-init")) {
        _ = remoxfs.seedUnixHierarchy();
        return .{ .text = remoxfs.formatTree(out) };
    }

    if (std.mem.eql(u8, cmd, "log")) {
        const res = log_mod.readChunk(0, out);
        return .{ .text = out[0..res.copied] };
    }

    if (std.mem.eql(u8, cmd, "cat") or std.mem.eql(u8, cmd, "fs-cat")) {
        if (rest.len == 0) return .{ .text = copyOut(out, "Usage: cat <filename>\n") };
        const n = remoxfs.readFile(rest, out) orelse return .{ .text = copyOut(out, "File not found or CRC error\n") };
        return .{ .text = out[0..n] };
    }

    if (std.mem.eql(u8, cmd, "sd-cat")) {
        if (rest.len == 0) return .{ .text = copyOut(out, "Usage: sd-cat <8.3-filename>\n") };
        const n = fat32.readFile(rest, out) orelse return .{ .text = copyOut(out, "FAT32 file not found\n") };
        return .{ .text = out[0..n] };
    }

    if (std.mem.eql(u8, cmd, "write")) {
        var k: usize = 0;
        while (k < rest.len and rest[k] != ' ' and rest[k] != '\t') : (k += 1) {}
        const fname = rest[0..k];
        const body = std.mem.trimStart(u8, rest[k..], " \t");
        if (fname.len == 0) return .{ .text = copyOut(out, "Usage: write <filename> <text>\n") };
        const ok = remoxfs.writeFile(fname, body, .text, "ssh-shell");
        if (!ok) return .{ .text = copyOut(out, "REMOXFS write failed (formatted?)\n") };
        const s = std.fmt.bufPrint(out, "Committed '{s}' ({d} B, txg=#{d}, CRC32 verified)\n", .{
            fname, body.len, remoxfs.currentTxg(),
        }) catch out[0..0];
        return .{ .text = s };
    }

    if (std.mem.eql(u8, cmd, "rm")) {
        if (rest.len == 0) return .{ .text = copyOut(out, "Usage: rm <filename>\n") };
        const ok = remoxfs.deleteFile(rest);
        return .{ .text = copyOut(out, if (ok) "Deleted (CoW committed)\n" else "Not found\n") };
    }

    if (std.mem.eql(u8, cmd, "exploit")) {
        const pid = app_loader.launchRogueExploitTest();
        if (pid == 0) return .{ .text = copyOut(out, "Could not load or launch bin/rogue_exploit.rapp\n") };
        const s = std.fmt.bufPrint(out, "Spawned rogue_exploit (PID {d}) in ARMv7 USR -> targeting kernel 0x00008000!\nCheck `ps` or `log` for hardware MMU Data Abort trap!\n", .{pid}) catch out[0..0];
        return .{ .text = s };
    }

    if (std.mem.eql(u8, cmd, "run")) {
        if (rest.len == 0) return .{ .text = copyOut(out, "Usage: run <app_name>\n") };
        const pid = app_loader.launchByName(rest);
        if (pid == 0) return .{ .text = copyOut(out, "App not found in RAM registry (try `apps` or `fs-run`)\n") };
        const s = std.fmt.bufPrint(out, "Spawned '{s}' -> PID {d} on SMP Cores 1..3\n", .{ rest, pid }) catch out[0..0];
        return .{ .text = s };
    }

    if (std.mem.eql(u8, cmd, "fs-run")) {
        if (rest.len == 0) return .{ .text = copyOut(out, "Usage: fs-run <file.rapp>\n") };
        const stage = fat32.stageSlice(app_loader.MAX_APP_SIZE);
        const sz = remoxfs.readFile(rest, stage) orelse return .{ .text = copyOut(out, "Not found on REMOXFS\n") };
        const slot = app_loader.installFromBytes(stage[0..sz]) orelse return .{ .text = copyOut(out, "Invalid .rapp binary\n") };
        const pid = app_loader.launchSlot(slot);
        const s = std.fmt.bufPrint(out, "Loaded '{s}' from REMOXFS -> PID {d} on Cores 1..3\n", .{ rest, pid }) catch out[0..0];
        return .{ .text = s };
    }

    if (std.mem.eql(u8, cmd, "kill")) {
        const pid = std.fmt.parseInt(u32, rest, 10) catch return .{ .text = copyOut(out, "Usage: kill <pid>\n") };
        const ok = sched.killPid(pid);
        return .{ .text = copyOut(out, if (ok) "Killed\n" else "PID not found / protected\n") };
    }

    if (std.mem.eql(u8, cmd, "tune")) {
        if (std.mem.eql(u8, rest, "fair") or std.mem.eql(u8, rest, "fair_rr")) {
            sched.setFair(true);
        } else if (std.mem.eql(u8, rest, "prio") or std.mem.eql(u8, rest, "prio_rr")) {
            sched.setFair(false);
        } else if (std.fmt.parseInt(u32, rest, 10)) |ms| {
            smp.setQuantumMs(ms);
        } else |_| {
            return .{ .text = copyOut(out, "Usage: tune <1..50 | prio | fair>\n") };
        }
        const s = std.fmt.bufPrint(out, "Xkernel tuned: quantum={d}ms policy={s}\n", .{
            smp.quantum_ms, if (sched.isFair()) "fair_rr" else "prio_rr",
        }) catch out[0..0];
        return .{ .text = s };
    }

    if (std.mem.eql(u8, cmd, "js")) {
        if (rest.len == 0) return .{ .text = copyOut(out, "Usage: js <es2023_code>\n") };
        js_runtime.bindFramebuffer(ctx.fb_base_addr, ctx.fb_arm_addr, ctx.fb_width, ctx.fb_height, ctx.fb_virt_height, ctx.fb_pitch);
        return .{ .text = js_runtime.eval(rest, out) };
    }

    if (std.mem.eql(u8, cmd, "app")) {
        if (std.mem.eql(u8, rest, "desktop")) return .{ .text = copyOut(out, "Switching to REMO Desktop\n"), .effect = .{ .set_app = 0 } };
        if (std.mem.eql(u8, rest, "nexus7")) return .{ .text = copyOut(out, "Launching Nexus 7 (Native Zig)\n"), .effect = .{ .set_app = 1 } };
        if (std.mem.eql(u8, rest, "testcard")) return .{ .text = copyOut(out, "Launching Broadcast Test Card\n"), .effect = .{ .set_app = 2 } };
        if (std.mem.eql(u8, rest, "js-nexus7") or std.mem.eql(u8, rest, "js")) return .{ .text = copyOut(out, "Launching Nexus 7 (ES2023 QuickJS 16:9 Widescreen!)\n"), .effect = .{ .set_app = 3 } };
        return .{ .text = copyOut(out, "Usage: app <desktop|nexus7|js-nexus7|testcard>\n") };
    }

    if (std.mem.eql(u8, cmd, "js-nexus7")) {
        return .{ .text = copyOut(out, "Launching Nexus 7 (ES2023 QuickJS 16:9 Widescreen!)\n"), .effect = .{ .set_app = 3 } };
    }

    if (std.mem.eql(u8, cmd, "rex-demo")) {
        return .{ .text = copyOut(out, "Compiling & launching REMOX-EBT (.rex -> ARMv7 Native 60 FPS 16:9)!\n"), .effect = .{ .set_app = 4 } };
    }

    if (std.mem.eql(u8, cmd, "v3d")) {
        return .{ .text = copyOut(out, "Launching Bare-Metal VideoCore IV 12-QPU Hardware 3D (1920x1080 @ 60 FPS)!\n"), .effect = .{ .set_app = 5 } };
    }

    if (std.mem.eql(u8, cmd, "audio-stat")) {
        const hdmi_audio = @import("hdmi_audio.zig");
        if (std.mem.eql(u8, rest, "reset")) {
            hdmi_audio.resetAudioQuality();
            return .{ .text = copyOut(out, "Audio quality counters reset.\n") };
        }
        return .{ .text = hdmi_audio.formatQuality(out) };
    }

    if (std.mem.eql(u8, cmd, "gamepad") or std.mem.eql(u8, cmd, "dualsense")) {
        const usb_eth = @import("usb_eth.zig");
        const dev = usb_eth.active_dev orelse return .{ .text = copyOut(out, "USB stack not initialized\n") };
        if (std.mem.eql(u8, rest, "rescan")) {
            _ = dev.rescanHidPorts();
            return .{ .text = dev.formatGamepadInfo(out) };
        }
        if (std.mem.eql(u8, rest, "test")) {
            dev.setDualSenseFeedback(.{
                .r = 185,
                .g = 20,
                .b = 255,
                .player_leds = 0x1B,
                .rumble_right = 180,
                .rumble_left = 140,
                .r2_mode = 0x02,
                .r2_p0 = 0x24,
                .r2_p1 = 0x62,
                .r2_p2 = 0xFF,
                .l2_mode = 0x01,
                .l2_p0 = 0x30,
                .l2_p1 = 0x50,
            }, 350);
            return .{ .text = copyOut(out, "Sent PS5 DualSense test: Violet Lightbar + 4-Season LEDs + 350ms Haptic Rumble + R2 Weapon Click-Wall!\n") };
        }
        return .{ .text = dev.formatGamepadInfo(out) };
    }

    if (std.mem.eql(u8, cmd, "doom3") or std.mem.eql(u8, cmd, "marshell")) {
        const d3 = @import("doom3.zig");
        d3.req_mode = .play;
        d3.req_skip_intro = (std.mem.indexOf(u8, rest, "nointro") != null);
        d3.req_width = 1280;
        d3.req_height = 720;
        d3.req_mt_qpu = (std.mem.indexOf(u8, rest, "st") == null);
        if (std.mem.indexOf(u8, rest, "demo") != null) {
            d3.req_mode = .demo;
            d3.req_skip_intro = true;
            const s = std.fmt.bufPrint(out, "Launching DOOM 3 LIVE TWO-ACT GAMEPLAY DEMO (1280x720->1080p60: Mars City Hangar + Tomiko Reactor Combat)!\n", .{}) catch out[0..0];
            return .{ .text = s, .effect = .{ .set_app = 13 } };
        }
        if (std.mem.indexOf(u8, rest, "intro") != null and !d3.req_skip_intro) {
            const is_b = (std.mem.indexOf(u8, rest, "bench") != null);
            d3.req_mode = if (is_b) .intro_bench else .intro;
            const s = std.fmt.bufPrint(out, "Launching DOOM 3 CINEMATIC INTRO (.RoQ 512x512 -> 4K HVS, bench={d})!\n", .{@intFromBool(is_b)}) catch out[0..0];
            return .{ .text = s, .effect = .{ .set_app = 13 } };
        }
        if (std.mem.indexOf(u8, rest, "4k") != null or std.mem.indexOf(u8, rest, "3840") != null) {
            d3.req_width = 3840;
            d3.req_height = 2160;
        } else if (std.mem.indexOf(u8, rest, "1080") != null) {
            d3.req_width = 1920;
            d3.req_height = 1080;
        } else if (std.mem.indexOf(u8, rest, "960") != null) {
            d3.req_width = 960;
            d3.req_height = 540;
        } else if (std.mem.indexOf(u8, rest, "720") != null) {
            d3.req_width = 1280;
            d3.req_height = 720;
        }
        d3.req_level = 2;
        if (std.mem.indexOf(u8, rest, "lvl=")) |pos| {
            var idx: u32 = 0;
            for (rest[pos + 4 ..]) |ch| {
                if (ch < '0' or ch > '9') break;
                idx = idx * 10 + (ch - '0');
            }
            if (idx <= 27) d3.req_level = @intCast(idx);
        }
        if (std.mem.indexOf(u8, rest, "cam ") != null) {
            // Exact id Tech 4 camera pose for NVIDIA FLIP validation: `doom3 cam <lvl> <x> <y> <z> <yaw_deg> <pitch_deg> [nohud]`
            const pos = std.mem.indexOf(u8, rest, "cam ").? + 4;
            var it = std.mem.tokenizeScalar(u8, rest[pos..], ' ');
            const lvl_s = it.next() orelse "27";
            const x_s = it.next() orelse "-1132";
            const y_s = it.next() orelse "396";
            const z_s = it.next() orelse "-264";
            const yaw_s = it.next() orelse "25";
            const pit_s = it.next() orelse "0";
            d3.req_level = @intCast(@min(std.fmt.parseInt(u32, lvl_s, 10) catch 27, 27));
            d3.req_cam_x = std.fmt.parseFloat(f32, x_s) catch 0.0;
            d3.req_cam_y = std.fmt.parseFloat(f32, y_s) catch 0.0;
            d3.req_cam_z = std.fmt.parseFloat(f32, z_s) catch 0.0;
            d3.req_cam_yaw = std.fmt.parseFloat(f32, yaw_s) catch 0.0;
            d3.req_cam_pitch = std.fmt.parseFloat(f32, pit_s) catch 0.0;
            d3.req_cam_nohud = (std.mem.indexOf(u8, rest, "nohud") != null);
            d3.req_mode = .cam;
            const s = std.fmt.bufPrint(out, "Launching DOOM 3 EXACT-POSE CAMERA (lvl={d} pos={s},{s},{s} yaw={s} pit={s} nohud={d})!\n", .{
                d3.req_level, x_s, y_s, z_s, yaw_s, pit_s, @intFromBool(d3.req_cam_nohud),
            }) catch out[0..0];
            return .{ .text = s, .effect = .{ .set_app = 13 } };
        }
        if (std.mem.indexOf(u8, rest, "playbench") != null) {
            const is_vsync = (std.mem.indexOf(u8, rest, "vsync") != null);
            d3.req_mode = if (is_vsync) .playbench_vsync else .playbench;
            const s = std.fmt.bufPrint(out, "Launching DOOM 3 REAL-GAMEPLAY timedemo benchmark ({d}x{d}->4K HVS, lvl={d}, vsync={d}, full AI+physics+weapons+HUD+audio)!\n", .{
                d3.req_width, d3.req_height, d3.req_level, @intFromBool(is_vsync),
            }) catch out[0..0];
            return .{ .text = s, .effect = .{ .set_app = 13 } };
        }
        if (std.mem.indexOf(u8, rest, "bench") != null) {
            d3.req_mode = .bench;
            const s = std.fmt.bufPrint(out, "Launching REMOX: MARS HELL (Doom 3 12-QPU Hardware 3D) UNCAPPED 600-frame benchmark ({d}x{d}->4K HVS, mt_qpu={d})!\n", .{
                d3.req_width, d3.req_height, @intFromBool(d3.req_mt_qpu),
            }) catch out[0..0];
            return .{ .text = s, .effect = .{ .set_app = 13 } };
        }
        const s = std.fmt.bufPrint(out, "Launching REMOX: MARS HELL (Doom 3 12-QPU HW-Z+EarlyZ, {d}x{d}->4K HVS, WASD/Mouse or PS5 DualSense, double-ESC/PS to exit)!\n", .{
            d3.req_width, d3.req_height,
        }) catch out[0..0];
        return .{ .text = s, .effect = .{ .set_app = 13 } };
    }

    if (std.mem.eql(u8, cmd, "quake")) {
        const qk = @import("quake_client.zig");
        qk.req_mode = .play;
        qk.req_width = 1280;
        qk.req_height = 720;
        qk.req_opt = 1;
        if (std.mem.indexOf(u8, rest, "320") != null) {
            qk.req_width = 320;
            qk.req_height = 240;
        } else if (std.mem.indexOf(u8, rest, "640") != null) {
            qk.req_width = 640;
            qk.req_height = 480;
        } else if (std.mem.indexOf(u8, rest, "800") != null) {
            qk.req_width = 800;
            qk.req_height = 600;
        } else if (std.mem.indexOf(u8, rest, "960") != null) {
            qk.req_width = 960;
            qk.req_height = 540;
        } else if (std.mem.indexOf(u8, rest, "720") != null) {
            qk.req_width = 1280;
            qk.req_height = 720;
        } else if (std.mem.indexOf(u8, rest, "1080") != null) {
            qk.req_width = 1920;
            qk.req_height = 1080;
        } else if (std.mem.indexOf(u8, rest, "4k") != null or std.mem.indexOf(u8, rest, "3840") != null) {
            qk.req_width = 3840;
            qk.req_height = 2160;
        }
        if (std.mem.startsWith(u8, rest, "bench")) {
            qk.req_mode = .bench_ab;
            const s = std.fmt.bufPrint(out, "Launching Quake 1 Shareware UNCAPPED A/B timedemo demo1 ({d}x{d}: Stock C vs ARMv7 NEON+3CORE+HVS)!\n", .{ qk.req_width, qk.req_height }) catch out[0..0];
            return .{ .text = s, .effect = .{ .set_app = 12 } };
        }
        if (std.mem.startsWith(u8, rest, "timedemo")) {
            qk.req_mode = .timedemo;
            if (std.mem.indexOf(u8, rest, "stock") != null) qk.req_opt = 0;
            const s = std.fmt.bufPrint(out, "Launching Quake 1 Shareware UNCAPPED timedemo demo1 ({d}x{d}, opt={d})!\n", .{ qk.req_width, qk.req_height, qk.req_opt }) catch out[0..0];
            return .{ .text = s, .effect = .{ .set_app = 12 } };
        }
        const s = std.fmt.bufPrint(out, "Launching Quake 1 Shareware ({d}x{d}, ARMv7 NEON+3CORE+HVS, double-ESC to exit)!\n", .{ qk.req_width, qk.req_height }) catch out[0..0];
        return .{ .text = s, .effect = .{ .set_app = 12 } };
    }

    if (std.mem.eql(u8, cmd, "v3d-info")) {
        return .{ .text = v3d.formatInfo(out) };
    }

    if (std.mem.eql(u8, cmd, "v3d-mode")) {
        const m: u8 = if (rest.len > 0 and rest[0] >= '0' and rest[0] <= '2') rest[0] - '0' else 0;
        v3d.setShaderMode(m);
        return .{ .text = v3d.formatInfo(out) };
    }

    if (std.mem.eql(u8, cmd, "v3d-tex")) {
        const m: u8 = if (rest.len > 0 and rest[0] >= '0' and rest[0] <= '3') rest[0] - '0' else 0;
        v3d.setTexMode(m);
        const s = std.fmt.bufPrint(out, "V3D TMU0 tex_mode={d} (0=RGBA32R, 1=T-format RGBA32, 2=P1/P0 swapped, 3=UV-test; applies on next doom3 launch)\n", .{m}) catch out[0..0];
        return .{ .text = s };
    }

    if (std.mem.eql(u8, cmd, "fs-gc") or std.mem.eql(u8, cmd, "fs-reclaim")) {
        return .{ .text = remoxfs.reclaimSpace(out) };
    }

    if (std.mem.eql(u8, cmd, "fs-rmsnap")) {
        if (rest.len == 0) return .{ .text = copyOut(out, "Usage: fs-rmsnap <snapshot-name>\n") };
        if (remoxfs.deleteSnapshot(rest)) {
            const s = std.fmt.bufPrint(out, "Deleted REMOXFS v3 snapshot '@{s}' (txg={d})\n", .{ rest, remoxfs.currentTxg() }) catch out[0..0];
            return .{ .text = s };
        }
        return .{ .text = copyOut(out, "Failed deleting snapshot (not found or pending transfer)\n") };
    }

    if (std.mem.eql(u8, cmd, "vchiq")) {
        _ = vchiq.probeAndOpenMmal();
        return .{ .text = vchiq.formatInfo(out) };
    }

    if (std.mem.eql(u8, cmd, "hardware")) return .{ .text = @import("board_status.zig").format(out) };
    if (std.mem.eql(u8, cmd, "gauntlet-hw")) {
        if (std.mem.eql(u8, rest, "reset")) {
            sched.resetGauntletHw();
            const timestamp = hw.nowUs();
            log_mod.logFmt("[GAUNTLET-START] t={d}", .{timestamp});
            return .{ .text = std.fmt.bufPrint(out, "[GAUNTLET-HW] counters reset t={d}\n", .{timestamp}) catch out[0..0] };
        }
        return .{ .text = sched.formatGauntletHw(out) };
    }
    if (std.mem.eql(u8, cmd, "gollum")) {
        const core: ?u2 = if (rest.len == 0) null else std.fmt.parseInt(u2, rest, 10) catch return .{ .text = copyOut(out, "gollum [0..3]\n") };
        return .{ .text = @import("gollum.zig").formatStatus(out, core) };
    }

    if (std.mem.eql(u8, cmd, "quorum") or std.mem.eql(u8, cmd, "foundation")) {
        return .{ .text = foundation.formatQuorum(out) };
    }

    if (std.mem.eql(u8, cmd, "tandem")) {
        const tandem = @import("tandem.zig");
        if (rest.len == 0 or std.mem.eql(u8, rest, "status")) {
            return .{ .text = tandem.formatStatus(out) };
        }
        if (std.mem.eql(u8, rest, "fault")) {
            return .{ .text = tandem.runLockstepTest("ada_nav", true, out) };
        }
        if (std.mem.eql(u8, rest, "upgrade")) {
            return .{ .text = tandem.runHitlessRollingUpgrade(out) };
        }
        if (std.mem.startsWith(u8, rest, "vote")) {
            const target = std.mem.trim(u8, rest[4..], " \t");
            return .{ .text = tandem.runLockstepTest(if (target.len > 0) target else "ada_nav", false, out) };
        }
        return .{ .text = copyOut(out, "Usage: tandem [status | vote [app] | fault | upgrade]\n") };
    }

    if (std.mem.eql(u8, cmd, "hyp") or std.mem.eql(u8, cmd, "el2")) {
        return .{ .text = hyp_el2.formatStatus(out) };
    }

    if (std.mem.eql(u8, cmd, "hyp-test") or std.mem.eql(u8, cmd, "el2-test")) {
        return .{ .text = hyp_el2.runHypSelfTest(out) };
    }

    if (std.mem.eql(u8, cmd, "s2-test") or std.mem.eql(u8, cmd, "stage2-test")) {
        return .{ .text = hyp_el2.runStage2SelfTest(out) };
    }

    if (std.mem.eql(u8, cmd, "sincity")) {
        return .{ .text = foundation.formatSinCity(out) };
    }

    if (std.mem.eql(u8, cmd, "rehab")) {
        if (rest.len == 0) return .{ .text = copyOut(out, "Usage: rehab <app-name>\n") };
        if (foundation.rehabilitateApp(rest)) {
            const s = std.fmt.bufPrint(out, "[SIN-CITY] '{s}' granted probation (tightened budget).\n", .{rest}) catch out[0..0];
            return .{ .text = s };
        }
        const s = std.fmt.bufPrint(out, "[SIN-CITY] '{s}' denied rehab (not on docket or security attacker requiring a fixed build).\n", .{rest}) catch out[0..0];
        return .{ .text = s };
    }

    if (std.mem.eql(u8, cmd, "wcet-test")) {
        const pid = app_loader.launchWcetHogTest();
        if (pid == 0) return .{ .text = copyOut(out, "Could not load or launch bin/wcet_hog.rapp\n") };
        const s = std.fmt.bufPrint(out, "Spawned rogue USR CPU hog (PID {d}, USR, 50ms hardware CNTP fuse) -> watch `sincity`!\n", .{pid}) catch out[0..0];
        return .{ .text = s };
    }

    if (std.mem.eql(u8, cmd, "h264-test")) {
        return .{ .text = vchiq.runEncoderTest(true, ctx.fb_arm_addr, ctx.fb_width, ctx.fb_height, ctx.fb_pitch / 4, out) };
    }

    if (std.mem.eql(u8, cmd, "dma-test")) {
        return .{ .text = vchiq.runDmaTest(@truncate(ctx.fb_base_addr), ctx.fb_arm_addr, ctx.fb_pitch * ctx.fb_height, out) };
    }

    if (std.mem.eql(u8, cmd, "jpeg-test")) {
        return .{ .text = vchiq.runEncoderTest(false, ctx.fb_arm_addr, ctx.fb_width, ctx.fb_height, ctx.fb_pitch / 4, out) };
    }

    if (std.mem.eql(u8, cmd, "fs-snap")) {
        if (rest.len == 0) return .{ .text = copyOut(out, "Usage: fs-snap <name>\n") };
        if (remoxfs.createSnapshot(rest)) {
            return .{ .text = remoxfs.formatSnaps(out) };
        }
        return .{ .text = copyOut(out, "Snapshot failed (full or not mounted)\n") };
    }

    if (std.mem.eql(u8, cmd, "fs-snaps")) {
        return .{ .text = remoxfs.formatSnaps(out) };
    }

    if (std.mem.eql(u8, cmd, "fs-rollback")) {
        if (rest.len == 0) return .{ .text = copyOut(out, "Usage: fs-rollback <name>\n") };
        if (remoxfs.rollbackSnapshot(rest)) {
            return .{ .text = remoxfs.formatLs(out) };
        }
        return .{ .text = copyOut(out, "Rollback failed (snapshot not found)\n") };
    }

    if (std.mem.eql(u8, cmd, "fs-scrub")) {
        if (remoxfs.live != null and std.mem.eql(u8, rest, "start")) return .{ .text = remoxfs.scrubV3(out, true) };
        return .{ .text = remoxfs.scrub(out) };
    }

    if (std.mem.eql(u8, cmd, "fs-rot")) {
        return .{ .text = copyOut(out, "REMOXFS v2 retired; use `fs-scrub start` on REMOXFS v3.\n") };
    }

    if (std.mem.eql(u8, cmd, "fs-claim")) {
        return .{ .text = remoxfs.claimFreePartition(out) };
    }

    if (std.mem.eql(u8, cmd, "rex")) {
        if (rest.len == 0) return .{ .text = copyOut(out, "Usage: rex <expr_or_fn>  (e.g. rex fn f(n){ let s=0; while(n>0){ s=s+n; n=n-1; } return s; })\n") };
        const cr = rex_lang.compile(rest);
        if (!cr.ok) {
            const s = std.fmt.bufPrint(out, "REX compile error: {s}\n", .{cr.errSlice()}) catch out[0..0];
            return .{ .text = s };
        }
        const entry = cr.entry.?;
        const t0 = hw.nowUs();
        const res = entry(20, 0, 0, 0, 0);
        const dt = hw.nowUs() -% t0;
        const s = std.fmt.bufPrint(out, "REX-EBT ARMv7: compiled {d} insns ({d} B) in {d} us -> res={d} (ran in {d} us!)\n", .{
            cr.insn_count, cr.insn_count * 4, cr.compile_us, res, dt,
        }) catch out[0..0];
        return .{ .text = s };
    }

    const s = std.fmt.bufPrint(out, "Unknown command '{s}' (try `help`)\n", .{cmd}) catch out[0..0];
    return .{ .text = s };
}

fn copyOut(out: []u8, s: []const u8) []const u8 {
    const n = @min(s.len, out.len);
    @memcpy(out[0..n], s[0..n]);
    return out[0..n];
}
