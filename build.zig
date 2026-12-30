const std = @import("std");

pub fn build(b: *std.Build) void {
    // Default to ReleaseFast (-O3) so bare-metal Pi 1 runs full-speed without extra flags.
    const debug_mode = b.option(bool, "debug", "Build unoptimized Debug kernels") orelse false;
    const optimize: std.builtin.OptimizeMode = if (debug_mode) .Debug else .ReleaseFast;
    const dev_lan = b.option(bool, "dev-lan", "Allow legacy unauthenticated control on an isolated LAN") orelse false;
    const with_nexus7 = b.option(bool, "nexus7", "Build optional Nexus 7 service (requires ../nexus7)") orelse hasNexus7(b);

    if (!(b.option(bool, "pi2-only", "Skip the legacy ARMv6 image and its embedded assets") orelse false)) {
        // kernel.img — Raspberry Pi 1 (A/B/A+/B+) & Pi Zero / Zero W (BCM2835, ARM1176JZF-S ARMv6 + VFPv2)
        const rpi1_target = b.resolveTargetQuery(.{
            .cpu_arch = .arm,
            .os_tag = .freestanding,
            .abi = .eabihf,
            .cpu_model = .{ .explicit = &std.Target.arm.cpu.arm1176jzf_s },
        });
        const rpi1_bin = addRpiKernel(b, .{
            .name = "kernel",
            .target = rpi1_target,
            .optimize = optimize,
            .start_asm = "src/start_v6.S",
            .is_armv7 = false,
            .periph_base = 0x2000_0000,
            .with_nexus7 = true,
            .dev_lan = dev_lan,
        });

        b.getInstallStep().dependOn(&b.addInstallBinFile(rpi1_bin, "kernel.img").step);
    }

    // kernel7.img — Raspberry Pi 2B & Pi 3B/3B+/3A+ (BCM2836/BCM2837, Cortex-A7 ARMv7-A + VFPv4 + NEON)
    const rpi2_target = b.resolveTargetQuery(.{
        .cpu_arch = .arm,
        .os_tag = .freestanding,
        .abi = .eabihf,
        .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_a7 },
    });
    const rpi2_bin = addRpiKernel(b, .{
        .name = "kernel7",
        .target = rpi2_target,
        .optimize = optimize,
        .start_asm = "src/start_v7.S",
        .is_armv7 = true,
        .periph_base = 0x3F00_0000,
        .with_nexus7 = with_nexus7,
        .dev_lan = dev_lan,
    });

    b.getInstallStep().dependOn(&b.addInstallBinFile(rpi2_bin, "kernel7.img").step);

    // Standalone independently hot-updatable REMOX `.rapp` applications (ARMv7 PIC)
    const rgb = addRappApp(b, rpi2_target, .ReleaseFast, "rgb4k", "apps/rgb4k.zig");
    const install_rgb = b.addInstallBinFile(rgb, "rgb4k.rapp");
    b.getInstallStep().dependOn(&install_rgb.step);
    b.step("rgb", "Build the independent UHD colour sweep").dependOn(&install_rgb.step);
    const torus = addRappApp(b, rpi2_target, .ReleaseFast, "torus4k", "apps/torus4k.zig");
    const install_torus = b.addInstallBinFile(torus, "torus4k.rapp");
    b.getInstallStep().dependOn(&install_torus.step);
    b.step("torus", "Build the independent UHD torus process").dependOn(&install_torus.step);
    b.getInstallStep().dependOn(&b.addInstallBinFile(b.path("apps/nexus_wide.rex"), "nexus_wide.rex").step);
    const wcet = addRappApp(b, rpi2_target, optimize, "wcet_hog", "apps/wcet_hog.zig");
    b.getInstallStep().dependOn(&b.addInstallBinFile(wcet, "wcet_hog.rapp").step);
    const hello_rapp = addRappApp(b, rpi2_target, optimize, "posix_hello", "apps/posix_hello.zig");
    const rtos_rapp = addRappApp(b, rpi2_target, optimize, "posix_rtos", "apps/posix_rtos.zig");
    const child_rapp = addRappApp(b, rpi2_target, optimize, "posix_child", "apps/posix_child.zig");
    const cert_rapp = addRappApp(b, rpi2_target, optimize, "rtos_cert", "apps/rtos_cert.zig");
    const gauntlet_rapp = addRappApp(b, rpi2_target, .ReleaseFast, "rtos_gauntlet", "apps/rtos_gauntlet.zig");
    const gwork_rapp = addRappApp(b, rpi2_target, .ReleaseFast, "gauntlet_worker", "apps/gauntlet_worker.zig");
    const ada_hello_rapp = addAdaRappApp(b, rpi2_target, optimize, "ada_hello", "apps/ada_hello.adb", "Ada 2012 Hello");
    const ada_nav_rapp = addAdaRappApp(b, rpi2_target, optimize, "ada_nav", "apps/ada_nav.adb", "Ada Tandem Nav");
    const stress_rapp = addRappApp(b, rpi2_target, optimize, "smp_stress", "apps/smp_stress.zig");
    const exploit_rapp = addRappApp(b, rpi2_target, optimize, "rogue_exploit", "apps/rogue_exploit.zig");
    b.getInstallStep().dependOn(&b.addInstallBinFile(hello_rapp, "posix_hello.rapp").step);
    b.getInstallStep().dependOn(&b.addInstallBinFile(rtos_rapp, "posix_rtos.rapp").step);
    b.getInstallStep().dependOn(&b.addInstallBinFile(child_rapp, "posix_child.rapp").step);
    b.getInstallStep().dependOn(&b.addInstallBinFile(cert_rapp, "rtos_cert.rapp").step);
    b.getInstallStep().dependOn(&b.addInstallBinFile(gauntlet_rapp, "rtos_gauntlet.rapp").step);
    b.getInstallStep().dependOn(&b.addInstallBinFile(gwork_rapp, "gauntlet_worker.rapp").step);
    b.getInstallStep().dependOn(&b.addInstallBinFile(ada_hello_rapp, "ada_hello.rapp").step);
    b.getInstallStep().dependOn(&b.addInstallBinFile(ada_nav_rapp, "ada_nav.rapp").step);
    b.getInstallStep().dependOn(&b.addInstallBinFile(stress_rapp, "smp_stress.rapp").step);
    b.getInstallStep().dependOn(&b.addInstallBinFile(exploit_rapp, "rogue_exploit.rapp").step);

    // Unified `zig build test` target: runs all host Zig unit tests + Python package tests!
    const test_step = b.step("test", "Run all Zig unit tests and Python package verification");
    const host_target = b.standardTargetOptions(.{});
    const host_cfg = b.addOptions();
    host_cfg.addOption(bool, "corridor", false);
    host_cfg.addOption([]const u8, "kernel_name", "kernel7");
    host_cfg.addOption(bool, "is_armv7", true);
    host_cfg.addOption(u32, "periph_base", 0x3F00_0000);
    const host_cfg_mod = host_cfg.createModule();

    const unit_test_files = [_][]const u8{
        "src/aac.zig",
        "src/control_auth.zig",
        "src/cta.zig",
        "src/display_profile.zig",
        "src/edge_preview.zig",
        "src/fat32.zig",
        "src/foundation_abi.zig",
        "src/foundation_crypto.zig",
        "src/foundation_policy.zig",
        "src/frame_times.zig",
        "src/io_queue.zig",
        "src/irq_latency.zig",
        "src/kernel_delta.zig",
        "src/mailbox_crc.zig",
        "src/map_format.zig",
        "src/outline.zig",
        "src/player_scene.zig",
        "src/pointer.zig",
        "src/posix_shm.zig",
        "src/posix_vfs.zig",
        "src/remoxfs.zig",
        "src/remoxfs3.zig",
        "src/rgb_pattern.zig",
        "src/rotation.zig",
        "src/rpg.zig",
        "src/rt_partition.zig",
        "src/service_image.zig",
        "src/sin_city.zig",
        "src/ssh.zig",
        "src/tandem.zig",
        "src/testcard.zig",
        "src/torus_scene.zig",
        "src/uhd.zig",
        "src/vector.zig",
    };
    inline for (unit_test_files) |src_path| {
        const tmod = b.createModule(.{
            .root_source_file = b.path(src_path),
            .target = host_target,
            .optimize = .Debug,
            .imports = &.{
                .{ .name = "build_config", .module = host_cfg_mod },
            },
        });
        const texe = b.addTest(.{ .root_module = tmod });
        const trun = b.addRunArtifact(texe);
        test_step.dependOn(&trun.step);
    }
    const python_tests = b.addSystemCommand(&.{ "python3", "-m", "unittest", "discover", "-s", "tools" });
    test_step.dependOn(&python_tests.step);
}

fn addAdaRappApp(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    ada_src: []const u8,
    desc: []const u8,
) std.Build.LazyPath {
    const adac = b.addSystemCommand(&.{"python3"});
    adac.addFileArg(b.path("tools/adac.py"));
    adac.addFileArg(b.path(ada_src));
    adac.addArg("-o");
    const zig_out = adac.addOutputFileArg(b.fmt("{s}.zig", .{name}));
    adac.addArgs(&.{ "--name", name, "--desc", desc });

    const mod = b.createModule(.{
        .root_source_file = zig_out,
        .target = target,
        .optimize = optimize,
        .pic = true,
        .single_threaded = false,
        .stack_check = false,
        .stack_protector = false,
        .sanitize_c = .off,
    });
    mod.addImport("remox_posix", b.createModule(.{
        .root_source_file = b.path("apps/remox_posix.zig"),
        .target = target,
        .optimize = optimize,
        .pic = true,
    }));
    const elf = b.addExecutable(.{
        .name = b.fmt("{s}.rapp.elf", .{name}),
        .root_module = mod,
        .linkage = .static,
    });
    elf.setLinkerScript(b.path("apps/rapp.ld"));
    elf.entry = .{ .symbol_name = "_rapp_entry" };
    return elf.addObjCopy(.{ .format = .binary }).getOutput();
}

fn addRappApp(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    root_src: []const u8,
) std.Build.LazyPath {
    const mod = b.createModule(.{
        .root_source_file = b.path(root_src),
        .target = target,
        .optimize = optimize,
        .pic = true,
        .single_threaded = false,
        .stack_check = false,
        .stack_protector = false,
        .sanitize_c = .off,
    });
    if (std.mem.eql(u8, name, "rgb4k")) {
        mod.addImport("pattern", b.createModule(.{
            .root_source_file = b.path("src/rgb_pattern.zig"),
            .target = target,
            .optimize = optimize,
            .pic = true,
        }));
    }
    if (std.mem.eql(u8, name, "torus4k")) {
        mod.addImport("geometry", b.createModule(.{
            .root_source_file = b.path("src/torus_scene.zig"),
            .target = target,
            .optimize = optimize,
            .pic = true,
        }));
    }
    const elf = b.addExecutable(.{
        .name = b.fmt("{s}.rapp.elf", .{name}),
        .root_module = mod,
        .linkage = .static,
    });
    elf.setLinkerScript(b.path("apps/rapp.ld"));
    elf.entry = .{ .symbol_name = "_rapp_entry" };
    const objcopy = elf.addObjCopy(.{ .format = .binary });
    return objcopy.getOutput();
}

const KernelSpec = struct {
    name: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    start_asm: []const u8,
    is_armv7: bool,
    periph_base: u32,
    with_nexus7: bool,
    dev_lan: bool,
};

fn hasNexus7(b: *std.Build) bool {
    b.root.root_dir.handle.access(b.graph.io, "../nexus7/src/engine/root.zig", .{}) catch return false;
    return true;
}

fn addRpiKernel(b: *std.Build, spec: KernelSpec) std.Build.LazyPath {
    const corridor = spec.is_armv7 and (b.option(bool, "corridor", "Build the P2D3 corridor from the sibling working tree") orelse false);
    const cfg_opts = b.addOptions();
    cfg_opts.addOption(bool, "dev_lan", spec.dev_lan);
    cfg_opts.addOption(bool, "corridor", corridor);
    cfg_opts.addOption([]const u8, "kernel_name", spec.name);
    cfg_opts.addOption(bool, "is_armv7", spec.is_armv7);
    cfg_opts.addOption(u32, "periph_base", spec.periph_base);

    const engine_mod: ?*std.Build.Module = if (!spec.is_armv7 or spec.with_nexus7) createNexus7EngineModule(b, spec) else null;

    const compact = spec.is_armv7 and spec.optimize != .debug and (b.option(bool, "compact", "Optimize the Pi 2 resident image for size") orelse true);
    const kernel_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = spec.target,
        .optimize = if (compact) .ReleaseSmall else spec.optimize,
        .strip = false,
        .imports = &.{
            .{ .name = "build_config", .module = cfg_opts.createModule() },
        },
        .single_threaded = false,
        .stack_check = false,
        .stack_protector = false,
        .sanitize_c = .off,
    });
    if (!spec.is_armv7) kernel_mod.addImport("engine", engine_mod.?);
    var corridor_module: ?*std.Build.Module = null;
    if (corridor) {
        const root = b.option([]const u8, "p2d3", "Path to the P2D3 working tree") orelse "../p2d3";
        const scene = b.createModule(.{
            .root_source_file = .{ .cwd_relative = b.pathJoin(&.{ root, "src/corridor.zig" }) },
            .target = spec.target,
            .optimize = spec.optimize,
        });
        corridor_module = scene;
    }
    kernel_mod.addAssemblyFile(b.path(spec.start_asm));

    if (spec.is_armv7) {
        const tool = b.path("tools/services.py");
        const identity = b.addSystemCommand(&.{"python3"});
        identity.addFileArg(tool);
        identity.addArg("public");
        identity.has_side_effects = true;
        const key = identity.addOutputFileArg("service.pub");
        kernel_mod.addAnonymousImport("service.pub", .{ .root_source_file = key });
        const services = b.step("services", "Build signed Matrix disk services");
        inline for (.{ "quickjs", "nexus7", "tvcal", "desktop", "scenes", "quake", "doom3" }) |name| {
            const is_nexus7 = comptime std.mem.eql(u8, name, "nexus7");
            if (!is_nexus7 or spec.with_nexus7) {
                const js = comptime std.mem.eql(u8, name, "quickjs");
                const qk = comptime std.mem.eql(u8, name, "quake");
                const module = b.createModule(.{
                    .root_source_file = b.path(if (js) "src/js_service.zig" else if (is_nexus7) "src/player_service.zig" else "src/" ++ name ++ "_service.zig"),
                    .target = spec.target,
                    .optimize = spec.optimize,
                    .single_threaded = false,
                    .stack_check = false,
                    .stack_protector = false,
                    .sanitize_c = .off,
                });
                module.addImport("build_config", cfg_opts.createModule());
                if (comptime std.mem.eql(u8, name, "scenes")) {
                    if (corridor_module) |scene| module.addImport("p2d3", scene);
                }
                if (js) addQuickJs(b, module) else if (qk) addQuake(b, module) else if (is_nexus7) module.addImport("engine", engine_mod.?);
                const service = b.addExecutable(.{ .name = name ++ ".elf", .root_module = module, .linkage = .static });
                service.entry = .{ .symbol_name = "service_api" };
                service.setLinkerScript(b.path("services/" ++ name ++ ".ld"));
                const sign = b.addSystemCommand(&.{"python3"});
                sign.addFileArg(tool);
                sign.addArgs(&.{ "sign", name });
                sign.addFileArg(service.getEmittedBin());
                sign.addFileArg(key);
                const install = b.addInstallBinFile(sign.addOutputFileArg(name ++ ".rms"), name ++ ".rms");
                services.dependOn(&install.step);
                b.getInstallStep().dependOn(&install.step);
            }
        }
    }

    const elf = b.addExecutable(.{
        .name = b.fmt("{s}.elf", .{spec.name}),
        .root_module = kernel_mod,
        .linkage = .static,
    });
    elf.setLinkerScript(b.path("linker.ld"));
    elf.entry = .{ .symbol_name = "_start" };
    b.installArtifact(elf);

    const objcopy = elf.addObjCopy(.{
        .format = .binary,
    });
    return objcopy.getOutput();
}

fn createNexus7EngineModule(
    b: *std.Build,
    spec: KernelSpec,
) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path("../nexus7/src/engine/root.zig"),
        .target = spec.target,
        .optimize = spec.optimize,
        .single_threaded = false,
        .stack_check = false,
        .stack_protector = false,
    });

    // Pi 2 reads the migrated pack at launch. Only the legacy Pi 1 needs
    // asset imports at compile time.
    if (!spec.is_armv7) {
        for (@import("src/nexus7_layout.zig").files) |entry| {
            mod.addAnonymousImport(entry.name, .{
                .root_source_file = b.path(b.pathJoin(&.{ "../nexus7/assets", entry.name })),
            });
        }
    }
    return mod;
}

fn addQuake(b: *std.Build, module: *std.Build.Module) void {
    module.addIncludePath(b.path("src/js_libc"));
    module.addIncludePath(b.path("third_party/quake"));
    module.addCSourceFiles(.{
        .files = &.{
            "src/quake_remox.c",
            "third_party/quake/cd_null.c",
            "third_party/quake/chase.c",
            "third_party/quake/cl_demo.c",
            "third_party/quake/cl_input.c",
            "third_party/quake/cl_main.c",
            "third_party/quake/cl_parse.c",
            "third_party/quake/cl_tent.c",
            "third_party/quake/cmd.c",
            "third_party/quake/common.c",
            "third_party/quake/console.c",
            "third_party/quake/crc.c",
            "third_party/quake/cvar.c",
            "third_party/quake/d_edge.c",
            "third_party/quake/d_fill.c",
            "third_party/quake/d_init.c",
            "third_party/quake/d_modech.c",
            "third_party/quake/d_part.c",
            "third_party/quake/d_polyse.c",
            "third_party/quake/d_scan.c",
            "third_party/quake/d_sky.c",
            "third_party/quake/d_sprite.c",
            "third_party/quake/d_surf.c",
            "third_party/quake/d_vars.c",
            "third_party/quake/d_zpoint.c",
            "third_party/quake/draw.c",
            "third_party/quake/host.c",
            "third_party/quake/host_cmd.c",
            "third_party/quake/keys.c",
            "third_party/quake/mathlib.c",
            "third_party/quake/menu.c",
            "third_party/quake/model.c",
            "third_party/quake/net_loop.c",
            "third_party/quake/net_main.c",
            "third_party/quake/net_none.c",
            "third_party/quake/net_vcr.c",
            "third_party/quake/nonintel.c",
            "third_party/quake/pr_cmds.c",
            "third_party/quake/pr_edict.c",
            "third_party/quake/pr_exec.c",
            "third_party/quake/r_aclip.c",
            "third_party/quake/r_alias.c",
            "third_party/quake/r_bsp.c",
            "third_party/quake/r_draw.c",
            "third_party/quake/r_edge.c",
            "third_party/quake/r_efrag.c",
            "third_party/quake/r_light.c",
            "third_party/quake/r_main.c",
            "third_party/quake/r_misc.c",
            "third_party/quake/r_part.c",
            "third_party/quake/r_sky.c",
            "third_party/quake/r_sprite.c",
            "third_party/quake/r_surf.c",
            "third_party/quake/r_vars.c",
            "third_party/quake/sbar.c",
            "third_party/quake/screen.c",
            "third_party/quake/snd_dma.c",
            "third_party/quake/snd_mem.c",
            "third_party/quake/snd_mix.c",
            "third_party/quake/sv_main.c",
            "third_party/quake/sv_move.c",
            "third_party/quake/sv_phys.c",
            "third_party/quake/sv_user.c",
            "third_party/quake/view.c",
            "third_party/quake/wad.c",
            "third_party/quake/world.c",
            "third_party/quake/zone.c",
        },
        .flags = &.{
            "-std=gnu99",
            "-fcommon",
            "-O3",
            "-ffast-math",
            "-DREMOX_QUAKE_BUILD=1",
            "-DNDEBUG",
            "-fno-stack-protector",
            "-Wno-date-time",
            "-Wno-implicit-function-declaration",
            "-Wno-unused-parameter",
            "-Wno-sign-compare",
            "-Wno-pointer-sign",
            "-Wno-array-bounds",
            "-Wno-format",
            "-Wno-dangling-else",
            "-Wno-parentheses",
            "-Wno-switch",
            "-Wno-tautological-compare",
            "-Wno-strict-aliasing",
            "-Wno-missing-braces",
        },
    });
}

fn addQuickJs(b: *std.Build, module: *std.Build.Module) void {
    module.addIncludePath(b.path("src/js_libc"));
    module.addIncludePath(b.path("third_party/quickjs"));
    module.addCSourceFiles(.{
        .files = &.{
            "third_party/quickjs/quickjs.c",
            "third_party/quickjs/cutils.c",
            "third_party/quickjs/dtoa.c",
            "third_party/quickjs/libregexp.c",
            "third_party/quickjs/libunicode.c",
            "src/js_bridge.c",
        },
        .flags = &.{
            "-std=gnu11",
            "-O2",
            "-DCONFIG_VERSION=\"2025-REMOX\"",
            "-D_GNU_SOURCE",
            "-DCONFIG_BIGNUM=0",
            "-DNDEBUG",
            "-fno-stack-protector",
            "-Wno-unused-parameter",
            "-Wno-sign-compare",
            "-Wno-implicit-fallthrough",
            "-Wno-array-bounds",
            "-Wno-format-truncation",
        },
    });
}
