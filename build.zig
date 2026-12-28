const std = @import("std");

pub fn build(b: *std.Build) void {
    // Default to ReleaseFast (-O3) so bare-metal Pi 1 runs full-speed without extra flags.
    const debug_mode = b.option(bool, "debug", "Build unoptimized Debug kernels") orelse false;
    const optimize: std.builtin.OptimizeMode = if (debug_mode) .Debug else .ReleaseFast;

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
    });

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
    });

    b.getInstallStep().dependOn(&b.addInstallBinFile(rpi1_bin, "kernel.img").step);
    b.getInstallStep().dependOn(&b.addInstallBinFile(rpi2_bin, "kernel7.img").step);

    // Standalone independently hot-updatable REMOX `.rapp` applications (ARMv7 PIC)
    const hello_rapp = addRappApp(b, rpi2_target, optimize, "posix_hello", "apps/posix_hello.zig");
    const stress_rapp = addRappApp(b, rpi2_target, optimize, "smp_stress", "apps/smp_stress.zig");
    const exploit_rapp = addRappApp(b, rpi2_target, optimize, "rogue_exploit", "apps/rogue_exploit.zig");
    b.getInstallStep().dependOn(&b.addInstallBinFile(hello_rapp, "posix_hello.rapp").step);
    b.getInstallStep().dependOn(&b.addInstallBinFile(stress_rapp, "smp_stress.rapp").step);
    b.getInstallStep().dependOn(&b.addInstallBinFile(exploit_rapp, "rogue_exploit.rapp").step);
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
};

fn addRpiKernel(b: *std.Build, spec: KernelSpec) std.Build.LazyPath {
    const cfg_opts = b.addOptions();
    cfg_opts.addOption([]const u8, "kernel_name", spec.name);
    cfg_opts.addOption(bool, "is_armv7", spec.is_armv7);
    cfg_opts.addOption(u32, "periph_base", spec.periph_base);

    const engine_mod = createNexus7EngineModule(b, spec.target, spec.optimize);
    const n7_assets_mod = createNexus7AssetsModule(b, spec.target, spec.optimize);

    const kernel_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = spec.target,
        .optimize = spec.optimize,
        .imports = &.{
            .{ .name = "build_config", .module = cfg_opts.createModule() },
            .{ .name = "engine", .module = engine_mod },
            .{ .name = "n7_assets", .module = n7_assets_mod },
        },
        .single_threaded = false,
        .stack_check = false,
        .stack_protector = false,
        .sanitize_c = .off,
    });
    kernel_mod.addAssemblyFile(b.path(spec.start_asm));

    // Embed Fabrice Bellard's QuickJS ES2023 engine into ARMv7 REMOX (zero Linux, zero glibc!)
    if (spec.is_armv7) {
        kernel_mod.addIncludePath(b.path("src/js_libc"));
        kernel_mod.addIncludePath(b.path("third_party/quickjs"));
        kernel_mod.addCSourceFiles(.{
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
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path("../nexus7/src/engine/root.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = false,
        .stack_check = false,
        .stack_protector = false,
    });

    const asset_files = .{
        .{ "nexus7.mod", "../nexus7/assets/nexus7.mod" },
        .{ "sin_lut.bin", "../nexus7/assets/sin_lut.bin" },
        .{ "part01_init.bin", "../nexus7/assets/part01_init.bin" },
        .{ "part01_dlta.bin", "../nexus7/assets/part01_dlta.bin" },
        .{ "part01_font.bin", "../nexus7/assets/part01_font.bin" },
        .{ "part01_fade_curve.bin", "../nexus7/assets/part01_fade_curve.bin" },
        .{ "part01_palettes.bin", "../nexus7/assets/part01_palettes.bin" },
        .{ "part02_voxel_map.bin", "../nexus7/assets/part02_voxel_map.bin" },
        .{ "part02_logo.bin", "../nexus7/assets/part02_logo.bin" },
        .{ "part02_sin4k.bin", "../nexus7/assets/part02_sin4k.bin" },
        .{ "part02_palette.bin", "../nexus7/assets/part02_palette.bin" },
        .{ "part03_title_pixels.bin", "../nexus7/assets/part03_title_pixels.bin" },
        .{ "part03_palette.bin", "../nexus7/assets/part03_palette.bin" },
        .{ "part04_bg.bin", "../nexus7/assets/part04_bg.bin" },
        .{ "part04_sphere_shade.bin", "../nexus7/assets/part04_sphere_shade.bin" },
        .{ "part04_palette.bin", "../nexus7/assets/part04_palette.bin" },
        .{ "part05_mesh1_verts.bin", "../nexus7/assets/part05_mesh1_verts.bin" },
        .{ "part05_mesh1_faces.bin", "../nexus7/assets/part05_mesh1_faces.bin" },
        .{ "part05_mesh2_verts.bin", "../nexus7/assets/part05_mesh2_verts.bin" },
        .{ "part05_mesh2_faces.bin", "../nexus7/assets/part05_mesh2_faces.bin" },
        .{ "part05_palette.bin", "../nexus7/assets/part05_palette.bin" },
        .{ "part05_sprites.bin", "../nexus7/assets/part05_sprites.bin" },
        .{ "part06_palette.bin", "../nexus7/assets/part06_palette.bin" },
        .{ "part07_palette.bin", "../nexus7/assets/part07_palette.bin" },
        .{ "part08_palettes.bin", "../nexus7/assets/part08_palettes.bin" },
        .{ "part08_bg.bin", "../nexus7/assets/part08_bg.bin" },
        .{ "part08_caption.bin", "../nexus7/assets/part08_caption.bin" },
        .{ "part08_phaseb_font.bin", "../nexus7/assets/part08_phaseb_font.bin" },
        .{ "part08_phaseb_widths.bin", "../nexus7/assets/part08_phaseb_widths.bin" },
        .{ "part09_texture.bin", "../nexus7/assets/part09_texture.bin" },
        .{ "part09_sprites.bin", "../nexus7/assets/part09_sprites.bin" },
        .{ "part10_center.bin", "../nexus7/assets/part10_center.bin" },
        .{ "part10_top.bin", "../nexus7/assets/part10_top.bin" },
        .{ "part10_bot.bin", "../nexus7/assets/part10_bot.bin" },
        .{ "part10_palettes.bin", "../nexus7/assets/part10_palettes.bin" },
        .{ "part11a_palette.bin", "../nexus7/assets/part11a_palette.bin" },
        .{ "part11a_data.bin", "../nexus7/assets/part11a_data.bin" },
        .{ "part11b_texture.bin", "../nexus7/assets/part11b_texture.bin" },
        .{ "part11b_bg.bin", "../nexus7/assets/part11b_bg.bin" },
        .{ "part11b_palettes.bin", "../nexus7/assets/part11b_palettes.bin" },
        .{ "part11b_sphere.bin", "../nexus7/assets/part11b_sphere.bin" },
        .{ "part11b_uv.bin", "../nexus7/assets/part11b_uv.bin" },
        .{ "part11b_env.bin", "../nexus7/assets/part11b_env.bin" },
        .{ "part12_ramps.bin", "../nexus7/assets/part12_ramps.bin" },
        .{ "part12_sprites.bin", "../nexus7/assets/part12_sprites.bin" },
        .{ "part13_palette.bin", "../nexus7/assets/part13_palette.bin" },
        .{ "part13_frames.bin", "../nexus7/assets/part13_frames.bin" },
        .{ "part13_vfont.bin", "../nexus7/assets/part13_vfont.bin" },
        .{ "part13_widths.bin", "../nexus7/assets/part13_widths.bin" },
        .{ "part13_scrolltext.bin", "../nexus7/assets/part13_scrolltext.bin" },
        .{ "part14_font.bin", "../nexus7/assets/part14_font.bin" },
        .{ "part14_widths.bin", "../nexus7/assets/part14_widths.bin" },
        .{ "part14_palette.bin", "../nexus7/assets/part14_palette.bin" },
        .{ "part14_triangle.bin", "../nexus7/assets/part14_triangle.bin" },
        .{ "part14_fly_ramp.bin", "../nexus7/assets/part14_fly_ramp.bin" },
        .{ "part14_fly_verts.bin", "../nexus7/assets/part14_fly_verts.bin" },
    };

    inline for (asset_files) |entry| {
        mod.addAnonymousImport(entry[0], .{
            .root_source_file = b.path(entry[1]),
        });
    }
    return mod;
}

fn createNexus7AssetsModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/nexus7_assets.zig"),
        .target = target,
        .optimize = optimize,
        .single_threaded = false,
        .stack_check = false,
        .stack_protector = false,
    });
    mod.addAnonymousImport("nexus7_engine.js", .{
        .root_source_file = b.path("assets/nexus7_engine.js"),
    });
    const asset_files = .{
        .{ "nexus7.mod", "../nexus7/assets/nexus7.mod" },
        .{ "sin_lut.bin", "../nexus7/assets/sin_lut.bin" },
        .{ "part01_init.bin", "../nexus7/assets/part01_init.bin" },
        .{ "part01_dlta.bin", "../nexus7/assets/part01_dlta.bin" },
        .{ "part01_font.bin", "../nexus7/assets/part01_font.bin" },
        .{ "part01_fade_curve.bin", "../nexus7/assets/part01_fade_curve.bin" },
        .{ "part01_palettes.bin", "../nexus7/assets/part01_palettes.bin" },
        .{ "part02_voxel_map.bin", "../nexus7/assets/part02_voxel_map.bin" },
        .{ "part02_logo.bin", "../nexus7/assets/part02_logo.bin" },
        .{ "part02_sin4k.bin", "../nexus7/assets/part02_sin4k.bin" },
        .{ "part02_palette.bin", "../nexus7/assets/part02_palette.bin" },
        .{ "part03_title_pixels.bin", "../nexus7/assets/part03_title_pixels.bin" },
        .{ "part03_palette.bin", "../nexus7/assets/part03_palette.bin" },
        .{ "part04_bg.bin", "../nexus7/assets/part04_bg.bin" },
        .{ "part04_sphere_shade.bin", "../nexus7/assets/part04_sphere_shade.bin" },
        .{ "part04_palette.bin", "../nexus7/assets/part04_palette.bin" },
        .{ "part05_mesh1_verts.bin", "../nexus7/assets/part05_mesh1_verts.bin" },
        .{ "part05_mesh1_faces.bin", "../nexus7/assets/part05_mesh1_faces.bin" },
        .{ "part05_mesh2_verts.bin", "../nexus7/assets/part05_mesh2_verts.bin" },
        .{ "part05_mesh2_faces.bin", "../nexus7/assets/part05_mesh2_faces.bin" },
        .{ "part05_palette.bin", "../nexus7/assets/part05_palette.bin" },
        .{ "part05_sprites.bin", "../nexus7/assets/part05_sprites.bin" },
        .{ "part06_palette.bin", "../nexus7/assets/part06_palette.bin" },
        .{ "part07_palette.bin", "../nexus7/assets/part07_palette.bin" },
        .{ "part08_palettes.bin", "../nexus7/assets/part08_palettes.bin" },
        .{ "part08_bg.bin", "../nexus7/assets/part08_bg.bin" },
        .{ "part08_caption.bin", "../nexus7/assets/part08_caption.bin" },
        .{ "part08_phaseb_font.bin", "../nexus7/assets/part08_phaseb_font.bin" },
        .{ "part08_phaseb_widths.bin", "../nexus7/assets/part08_phaseb_widths.bin" },
        .{ "part09_texture.bin", "../nexus7/assets/part09_texture.bin" },
        .{ "part09_sprites.bin", "../nexus7/assets/part09_sprites.bin" },
        .{ "part10_center.bin", "../nexus7/assets/part10_center.bin" },
        .{ "part10_top.bin", "../nexus7/assets/part10_top.bin" },
        .{ "part10_bot.bin", "../nexus7/assets/part10_bot.bin" },
        .{ "part10_palettes.bin", "../nexus7/assets/part10_palettes.bin" },
        .{ "part11a_palette.bin", "../nexus7/assets/part11a_palette.bin" },
        .{ "part11a_data.bin", "../nexus7/assets/part11a_data.bin" },
        .{ "part11b_texture.bin", "../nexus7/assets/part11b_texture.bin" },
        .{ "part11b_bg.bin", "../nexus7/assets/part11b_bg.bin" },
        .{ "part11b_palettes.bin", "../nexus7/assets/part11b_palettes.bin" },
        .{ "part11b_sphere.bin", "../nexus7/assets/part11b_sphere.bin" },
        .{ "part11b_uv.bin", "../nexus7/assets/part11b_uv.bin" },
        .{ "part11b_env.bin", "../nexus7/assets/part11b_env.bin" },
        .{ "part12_ramps.bin", "../nexus7/assets/part12_ramps.bin" },
        .{ "part12_sprites.bin", "../nexus7/assets/part12_sprites.bin" },
        .{ "part13_palette.bin", "../nexus7/assets/part13_palette.bin" },
        .{ "part13_frames.bin", "../nexus7/assets/part13_frames.bin" },
        .{ "part13_vfont.bin", "../nexus7/assets/part13_vfont.bin" },
        .{ "part13_widths.bin", "../nexus7/assets/part13_widths.bin" },
        .{ "part13_scrolltext.bin", "../nexus7/assets/part13_scrolltext.bin" },
        .{ "part14_font.bin", "../nexus7/assets/part14_font.bin" },
        .{ "part14_widths.bin", "../nexus7/assets/part14_widths.bin" },
        .{ "part14_palette.bin", "../nexus7/assets/part14_palette.bin" },
        .{ "part14_triangle.bin", "../nexus7/assets/part14_triangle.bin" },
        .{ "part14_fly_ramp.bin", "../nexus7/assets/part14_fly_ramp.bin" },
        .{ "part14_fly_verts.bin", "../nexus7/assets/part14_fly_verts.bin" },
    };
    inline for (asset_files) |entry| {
        mod.addAnonymousImport(entry[0], .{
            .root_source_file = b.path(entry[1]),
        });
    }
    return mod;
}
