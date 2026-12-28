# DOOM 3 BFG on REMOX at 1920 × 1080 and 60 Hz

**First deliverable** — Boot a retail BFG map on the Mac, capture a repeatable camera path and measure its lighting workload. **First Pi decision** — Can the BCM2836 finish the same scene within one refresh, including the moving flashlight and a shadow caster? Answer that with a frame replay before porting the game.

This is an engineering plan against REMOX `5ff4d95` (Pi 2 Model B, Cortex-A7, 1 GiB, VideoCore IV). The Mac helper scripts exist. The Pi port, trace format, benchmarks, quality thresholds and timing allocations below are proposed work. There are no measured BFG frame rates on this Pi.

## 1. Get the Mac reference running

Use [RBDOOM-3-BFG v1.4.0](https://github.com/RobertBeckebans/RBDOOM-3-BFG/tree/v1.4.0) at `f81a8c1dd9b762774a233ba071837b2c7a374751` for the first native Apple Silicon run. This version has an OpenGL backend and render demos. Keep the engine checkout, game data and captures outside the kernel repository.

From the REMOX root, with Xcode, Git, CMake, Ninja, SDL2, libpng, OpenAL Soft and rsync available, run

```sh
tools/bfg/build-mac.sh
tools/bfg/run-mac.sh "/path/to/DOOM 3 BFG Edition/base"
```

- The [builder](../tools/bfg/build-mac.sh) creates `../doom3-bfg-mac/{engine,build,run}`. Set `BFG_WORK` to an absolute path to relocate it. It disables SSE, stale precompiled headers and FFmpeg, selects Bink decoding and uses system PNG and zlib. It builds for this Mac and links local libraries. Use Homebrew’s `openal-soft` or set `OPENAL_ROOT` to its install prefix. Apple’s OpenAL initialized but failed to upload a sound buffer in Mars City Underground.
- The [launcher](../tools/bfg/run-mac.sh) reads a BFG Edition `base` directory with its original `.resources` files. It also accepts `BFG_BASE` or defaults to `$BFG_WORK/game/base`. Keep the retail tree intact. Writable saves, configs and port-specific shader overrides go under `run/base`. The source release omits the retail content. Original 2004 DOOM 3 packs are incompatible.
- The launcher requests a 1920 × 1080 window, stencil shadows, no AA, no SSAO and no filmic postprocessing. Read the actual drawable size, viewport and effective cvars back from the engine. Retina scaling, a smaller desktop and archived settings can alter them. Use a fixed offscreen target for capture if needed.

### GOG offline installers on macOS

For a fresh setup, keep the BFG `.exe` and both matching `.bin` parts together. The complete GOG 62122 installer already includes that revision. Leave the separate patch and original 2004 installer alone. With `innoextract` installed, run the following from the REMOX root. Use an empty target directory. Skip extraction if the game data is already in place.

```sh
innoextract --extract --include base --output-dir "${BFG_WORK:-../doom3-bfg-mac}/game" \
  "$HOME/doom3/setup_doom3_bfg_edition_1.14_20230201_(62122).exe"
tools/bfg/run-mac.sh
```

The extracted data contains 69 `.resources` archives and `base/wads/{DOOM,DOOM2,NERVE}.WAD`. Keep them out of source control. The engine’s `screenshot` command appends `.png` and can write under the game’s `base` directory. Use a writable copy for capture.

### M1 Pro checkpoint

The [small source patch](../tools/bfg/mac-reference.patch) selects integer OpenAL loop controls, frees samples before the audio context closes and initializes the local controller for command-line demos. The builder applies it to the pinned checkout and leaves unrelated sources alone.

Both `game/mars_city1` and `game/mc_underground` loaded with OpenAL Soft enabled and spawned a player. A short render demo recorded in Mars City Underground produced identical 1920 × 1080 PNGs on two launches at the same capture point. The whole-frame maximum LDR-FLIP error was 0 at 58 PPD. This tests Mac repeatability at one frame only. Interactive input, save restoration and Pi rendering still require separate testing. The port logs warnings about missing optional environment probes and the unsupported macOS gamma ramp. Check lighting and display calibration before using this as a visual baseline.

To reproduce that check locally with the recorded demo, from the REMOX root run the following. Choose fresh screenshot names for subsequent tests.

```sh
tools/bfg/run-mac.sh +set in_nograb 1 +playDemo first_corridor +wait 20 +screenshot screenshots/repeat1 +wait 90 +quit
tools/bfg/run-mac.sh +set in_nograb 1 +playDemo first_corridor +wait 20 +screenshot screenshots/repeat2 +wait 90 +quit
w=${BFG_WORK:-../doom3-bfg-mac}
tools/bfg/inspect-flip.py "$w/game/base/screenshots/repeat1.png" "$w/game/base/screenshots/repeat2.png" "$w/results/repeat" --ppd 58
```

### Decide which image is authoritative

The requested engine is [id Software's BFG source](https://github.com/id-Software/DOOM-3-BFG/tree/8aef31523b2b259a28e1cfeb4b27481d4b40a289). Use that revision for the target game semantics, material stages and [interaction equations](https://github.com/id-Software/DOOM-3-BFG/blob/master/base/renderprogs/interaction.pixel). RBDOOM adds PBR and HDR. In its [renderer configuration](https://github.com/RobertBeckebans/RBDOOM-3-BFG/blob/v1.4.0/neo/renderer/RenderSystem_init.cpp), some choices are read-only. Switching off postprocessing does not restore id's renderer.

1. Label initial Mac captures `rb140-gl`. Use them for gameplay, workload discovery, tooling and repeatability.
2. Build an `id-bfg` reference on the Mac by replaying the captured surfaces through a small OpenGL backend implementing id's original shaders, draw order, color transforms and shadow rules. Validate representative frames against the original BFG renderer on a supported host when available. Label this path provisional until checked. Keep the two image sets distinct.
3. Produce a third set, `vc4-model`, with the exact packed textures, shader variants and precision choices proposed for the Pi. Compare it to `id-bfg` to isolate deliberate approximations. Compare Pi output to `vc4-model` for driver and asset bugs, and to `id-bfg` for accumulated visual loss.

### Capture a replay that survives a change of CPU and renderer

Start with `recordDemo corridor`, `stopRecording`, `playDemo corridor` and `timeDemo corridor` in the [Mac console](https://github.com/RobertBeckebans/RBDOOM-3-BFG/blob/v1.4.0/neo/framework/Common_demos.cpp). Check which effects replay correctly. A render demo tests rendering. Record inputs, fixed game ticks, saves and state checksums separately to test AI, collisions and simulation cost.

Instrument the renderer after visibility and material evaluation, before platform draw calls. Export an immutable resource dictionary plus a little-endian, versioned stream of views and draws. Include matrices, projection convention, viewport, light scissor, surface and index ranges, vertex streams, pose, shader parameters, textures, animation time, random seeds, stencil ops, blend state, subview dependencies and pass order. Use numeric IDs and explicit widths. Reject unknown versions, oversized counts and out-of-range offsets. Never serialize host pointers or GL names.

Record at least these sequences, with fixed camera paths and identical warm-up. Keep one map and one combat sequence out of tuning.

| Sequence | What it must catch |
| --- | --- |
| Empty corridor, static camera then slow pan | Texture shimmer, gamma, depth errors, bandwidth floor |
| Flashlight crossing a doorway and a moving character | Penumbra appearance, hard shadow boundaries, stencil leaks and near-plane clipping |
| Door opens onto several overlapping lights | Portal visibility, interaction count, asset residency spikes |
| Combat, muzzle flashes, smoke and moving enemies | Animation, AI, audio, particles and worst-frame time |
| Glass, heat haze, monitor, mirror and PDA | Framebuffer dependencies, transparency order, subviews, readable text |

For each frame save the scene ID, tick, view ID, content hashes, effective settings, CPU/GPU build IDs and final image. Ensure a no-change replay produces the same transforms and draw counts. If the camera diverges, fix playback before interpreting a pixel difference.

## 2. Define what 60 means

| Reported mode | World rendering | Presentation |
| --- | --- | --- |
| **Native 1080p60** | Full 1920 × 1080 visibility and shading for every view, every refresh | 60 new world frames/s |
| **Reconstructed 1080p60** | Lower or variable shading resolution, cached lighting or temporal reconstruction, with a new camera sample every refresh | 60 new world frames/s, 1080p HUD and output |
| **1080p60 output, 30 fps game** | New world frame every other refresh | 60 Hz HDMI with repeated frames |

Pursue native first. Label scaled, checkerboard, reprojected and repeated frames separately. A 60 Hz HUD over a 30 fps world counts as 30 fps. Report internal resolution and the proportion of newly shaded pixels. Use the actual measured refresh period for 59.94 Hz displays.

At exactly 60 Hz, each interval is **16.667 ms**. At 1 GHz this is 16.67 million cycles per ARM core before OS work. At the requested 300 MHz, the 12 QPUs each execute four physical lanes per cycle. The ideal ceiling is 240 million lane-instruction slots per frame, about **116 slots per native output pixel** across all geometry, overdraw and shader passes. A slot can issue paired operations under scheduling constraints. Stalls, partial quads and vertex work reduce the budget. See the [Broadcom guide, pp. 14–16](https://docs.broadcom.com/doc/12358545#page=14).

| World size | 64 × 64 tiles, 1× sampling | Pixels each second | Ideal lane slots per pixel | Five lookups × three full-screen light equivalents per second |
| --- | ---: | ---: | ---: | ---: |
| 1920 × 1080 | 510 | 124.42 M | 116 | 1,866 M |
| 1280 × 720 | 240 | 55.30 M | 260 | 829 M |
| 960 × 540 | 135 | 31.10 M | 463 | 467 M |
| 640 × 360 | 60 | 13.82 M | 1,042 | 207 M |

The last column is a workload example. Measure the sum of shaded light footprints divided by screen area in each replay. At three equivalents the entire native budget would be at most 39 slots per interaction before other work. **Reducing repeated shading is the first optimization to test.** A faster command submitter alone cannot remove those lookups.

One tightly packed RGBA8 full-HD color write plus one scanout read costs about **995 MB/s** at 60 Hz. A full-screen read/write post-effect adds another 995 MB/s before any texture filtering, cache reuse, padding or compression. Measure sustainable traffic with scanout and audio active. Avoid full-screen copies and external depth stores.

### Initial deadlines to test on hardware

Pipeline the CPU preparation of frame N+1 with GPU work on N. Allow one prepared frame ahead. Tag every buffer with the originating input and game tick. Track input-to-display latency separately from throughput.

| Concurrent stage | Starting allocation per refresh |
| --- | ---: |
| CPU critical path, including input, game, visibility, job waits and command construction | ≤ 12.0 ms |
| GPU coordinate processing and binning | 2.0 ms |
| GPU depth and stencil volumes | 3.0 ms |
| GPU light interactions | 6.0 ms |
| GPU ambient, transparency, effects, HUD and store | 3.0 ms |
| Margin after 14 ms GPU work for jitter, submission and display latch | 2.67 ms |

CPU and GPU deadlines overlap. Measure GPU pass costs with paired replays that selectively omit work, keeping dependencies valid. Splitting every pass into its own GPU job would change tile traffic. Report whole-frame results alongside deltas. If a single opaque, unlit view already misses budget, fix geometry, submission or memory first.

## 3. Turn the REMOX demo into a measurable renderer

Keep the existing torus as the smoke test. [v3d.zig](../src/v3d.zig) currently uses pretransformed vertices, a CPU painter sort, a 1,536-triangle staging array, a 2 MiB GPU arena and a single non-indexed draw. Its nine-instruction Gouraud shader does no texture sampling. The measured torus time cannot predict a BFG frame.

### First three changes, in order

1. **Add diagnostics before changing rendering.** Extend [the V3D driver](../src/v3d.zig), [shell](../src/shell.zig) and [host CLI](../tools/remo.py) with a proposed `v3d-profile` dump. Sample CT0 start/end, CT1 start/end, CPU submit time, binner pool high-water mark, actual clocks, error registers, draw and triangle counts. Use the 16 hardware counters, with a rotating second group on the same replay. Start with IDs 13–19 (idle, vertex, fragment, instructions, TMU, scoreboard and varying stalls), 24–25 (texture quads and misses), 28–29 (L2 hits and misses), then early-Z and clipped primitives. See [Broadcom table 82](https://docs.broadcom.com/doc/12358545#page=97). Record raw modulo deltas and counter set IDs. Calibrate units with a known draw before computing utilization.
2. **Replace only the geometry path.** Factor checked control-list writers, typed GPU ranges and per-frame arenas out of the demo. Support indexed batches, coordinate and vertex shaders, perspective division, clipping, back-face culling and hardware Z. Re-render the torus and compare coverage and winding. Test near-plane triangles, reversed faces, offscreen primitives, index limits, arena overflow and the last partial tile row. Split meshes into local 16-bit index batches. Grow tile-list storage from measured bin demand, with a bounded overflow path. Never let a list run into shader or vertex memory.
3. **Build a small controlled benchmark.** Draw a textured room with one moving light and one moving caster. Add the BFG normal, projected light, falloff, diffuse and specular maps in separate steps. Sweep 0, 1, 2 and 4 lights at fixed coverage, then vary coverage with the light count fixed. Vary triangle count at fixed pixels. Run at each size in §2. Measure warm and cold texture sets. Use the same machinery to replay actual Mac draws as soon as available.

**First decision.** Plot time against lit pixels, visible triangles and draw count. If 1080p is slow with a flat shader, optimize geometry and traffic. If only the full interaction is slow, optimize light overlap and TMU use. If all resolutions take similar time, inspect CPU jobs, submission waits and binning. Repeat on the held-out sequence before dismissing a path.

### Keep the opaque view inside tile memory

Preserve the order in [id's backend](https://github.com/id-Software/DOOM-3-BFG/blob/master/neo/renderer/tr_backend_draw.cpp), including the distinction between local and global shadows. Submit compatible work for one view into one binning job and let CT1 walk the per-tile lists. Do not iterate over 510 tiles and resubmit the scene from ARM.

```text
Depth fill, with alpha testing for perforated surfaces
For each affecting light, clipped to its screen rectangle
    Reset stencil to the correct reference within the affected area
    Global shadow volumes → local interactions
    Local shadow volumes  → global interactions
    Translucent interactions using their own depth and stencil rules
Remaining material stages → fog and blend lights → final tile color store
Explicit resolve and dependent passes only where an effect samples the result
```

- Validate two-sided increment/decrement, masks, wrap, reference value, cap geometry and behavior with the eye inside a volume. Use a scissored stencil-only draw between lights if necessary. Compare z-pass and z-fail only where they are equivalent. Do not assume early-Z will reject fragments when stencil updates or shader depth writes are required.
- Benchmark a depth prepass against front-to-back single-pass opaque shading for simple rooms. Keep cutout coverage identical in depth and light passes. Preserve blending order. Resolve a mirror or monitor before sampling it. Measure the cost of the scene-color copy for refraction and heat haze separately.
- Start with one owner for CT0/CT1. Replace blocking polls with completion fences and a bounded queue. Treat binning completion and rendering completion as different events. Overlap binning N+1 and rendering N only after proving disjoint resources and a net benefit. Avoid routine cache resets while jobs are active. On timeout, record the offending list and counters, retire or reset safely, and retain the last complete page.

### Reduce cost while protecting the appearance

Apply optimizations individually behind switches. Keep a conservative shader variant to bisect regressions.

| Measured problem | First experiment | More aggressive experiment and likely defect |
| --- | --- | --- |
| Too many light/surface pairs | Preserve [portal visibility](https://github.com/id-Software/DOOM-3-BFG/blob/master/neo/renderer/RenderWorld_portals.cpp), tighten light scissors, reject empty intersections and cache static pairs | Bake only static contributions into directional lightmaps. Remove the corresponding live contribution. Test switchable lights, dynamic occluders and double lighting |
| Repeated lighting fetches | Group compatible unshadowed lights sharing UVs and material stages. Fetch normal and diffuse once | Pack specular intensity with compatible material data. Approximate smooth falloff analytically. Check colored specular and projected patterns |
| QPU or TMU stalls | Specialize depth, shadow, one-light, flashlight, alpha-test and UI shaders offline. Issue texture requests early, interleave independent ALU work, schedule paired add/multiply and compare thread modes | Reduce varyings, reconstruct tangent frames or use polynomial/LUT math. Validate grazing angles, dark gradients and seams |
| Geometry and command cost | Cache static indexed meshes, uniforms and draw templates. Stream only changes. Share skinned positions across lights and shadow jobs | Compare NEON skinning once per pose against repeat QPU vertex work. Apply silhouette-aware LOD with hysteresis. Check doorway popping |
| Texture traffic | Cook mips and VC4 T/LT layouts offline. Decode DXT/YCoCg and packed normals correctly. Use ETC1 for opaque color and separate alpha where needed | Bias mips per material, quantize normals or reduce distant texture size. Check grates, text, highlights and normal orientation |
| Shadow fill | Reuse precomputed static volumes. Scissor, cull redundant casters and cache topology with light/door/pose invalidation | Reduce updates for low-impact lights only. Always update the player flashlight and nearby moving actors. Inspect contact shadows frame by frame |
| Large translucent and post passes | Bound particle quads, merge compatible particles, fuse final color operations into the last eligible pass | Lower-resolution smoke, capped mirror updates and simplified heat haze. Inspect glass edges, ghosting and depth bleed |

Test repeated squaring for the original exponent of ten, preserving input domain and edge behavior. Never use global fast-math to change physics or replay determinism. Measure extra shader variants against instruction-cache pressure. Avoid a conventional external multi-target G-buffer unless an A/B test shows a win.

## 4. Engineer a game profile in the OS

### Ownership and scheduling

Add an opt-in ARMv7 replay mode beside `runV3dDemoLoop` in [main.zig](../src/main.zig). Keep the ARMv6 build and current desktop usable. Move from replay to a full game only after the hardware tests. Use per-core queues, cache-line-separated indices, release/acquire publication and event wakeups with a predicate recheck. Keep one writer for each hardware queue.

| Owner | Work and change | Failure guard |
| --- | --- | --- |
| Core 0 | Timestamp HID, advance a fixed 60 Hz simulation, run AI and game logic, publish immutable render state. Bound USB/network polling | Preserve gameplay ticks and audio time when rendering falls behind. Record backlog, input age and missed presentations |
| Core 1 | Replace the [400 µs polling delay](../src/sched.zig) in game mode with a signaled worker. Traverse portals, prepare light lists, build command buffers and submit | Give this core exclusive access to GPU submission. Reuse resources only after fences |
| Core 2 | Retain [HDMI audio](../src/hdmi_audio.zig) priority. Mix/resample into the DMA ring and run short NEON jobs only when slack permits | Track minimum buffered samples, worst service interval and underruns. Never block audio on storage or a frame barrier |
| Core 3 | Retain [recovery and quorum](../src/multikernel.zig). Suspend live HLS/preview capture in performance runs. Use bounded background work for prefetch/decompression | Keep watchdog service independent of SD latency. Use interruptible reads or a separate worker. Test a stalled card and a hung GPU |
| HVS and DMA | Present the completed world and HUD. Reserve audio DMA and arbitrate snapshot and upload channels | Quiesce captured pages, encoder, DMA and V3D before changing modes or entering [hotload](../src/hotload.zig) |

The existing 100 Hz scheduler tick cannot pace 60 Hz video. Tie presentation to display events and timestamp everything with the monotonic timer. Do not wait for VSync while holding a render lock. A fixed-step accumulator must distinguish 60.00 simulation ticks from 59.94 display refreshes.

### Verify what actually reaches HDMI

[mailbox.zig](../src/mailbox.zig) exposes a six-bit HVS frame counter and virtual offsets. Extend the counter modulo 64, detect long gaps using elapsed time and mark ambiguous samples invalid. A counter increment proves a refresh, while a property-call return proves the request completed. Verify the page that actually latched, using an encoded world-frame ID in a test strip and a lossless external capture when possible.

1. Begin with two pages. Move each through `free → rendering → ready → scanning → free`. Publish only complete pages. On a miss keep scanning the previous page and count it. Test for tearing at the top and bottom. Add a third page only if queue depth stays bounded and latency improves.
2. For scaled modes, implement and validate a dedicated [HVS display list](https://docs.kernel.org/gpu/vc4.html#hvs) with a world plane and a native-resolution, damage-tracked HUD plane. The current virtual offset call alone cannot configure both. Coordinate ownership with firmware, save and restore state, and check line-buffer capacity, stride, alignment, scaling phase, color range and underflow. Start with scaling test patterns.
3. Avoid an ARM full-screen copy. If direct HVS programming fails, use a measured GPU composite and include its bandwidth and time in the results. Keep input hit testing and the UI aligned to the output viewport. Disable desktop overscan compensation for reference captures.

### Fit the engine without destabilizing the kernel

Current constraints are a 512 KiB [application image](../src/app_loader.zig), 1 MiB [user slots](../src/mmu.zig), a 12 MiB kernel upload and reserved physical ranges. A full engine needs a different loading path.

- Add a large game address space with a dedicated ARM EABI hard-float executable, section permissions, guarded stacks and bounded service calls. Keep the existing app ABI intact. Boot a small C++ test first. Verify static initialization, allocation, thread-local data, floating-point state across context switches, clocks and clean shutdown. Compile out tools and unsupported subsystems deliberately. Audit RTTI, exceptions and unwind requirements before changing compiler flags.
- Generate one reservation map from [linker symbols](../linker.ld), board RAM and live allocations. Check the EL2 vault, trampoline, upload buffers, sandbox slots, FAT staging, VCHIQ, HLS, persistent Nexus 7 assets and QuickJS heap. Never infer free space from the end of BSS alone.
- With [192 MiB assigned to firmware](../firmware/config.txt), start with these **caps for new work**, in MiB. Verify the reported split and allocation high-water marks at boot. Shrink the resident texture pool first if needed.

| Pool | Initial cap | Placement |
| --- | ---: | --- |
| Game code, stacks, simulation and level state | 192 | ARM |
| CPU geometry, pose and job scratch | 64 | ARM |
| Cooked texture staging and read cache | 96 | ARM |
| Audio, streaming, replay and telemetry | 48 | ARM |
| Scanout and HUD | 32 | Firmware/GPU |
| Resident textures | 64 | Firmware/GPU |
| GPU geometry, lists, uniforms and bins | 32 | Firmware/GPU |

The 400 MiB ARM and 128 MiB GPU caps leave space for existing reservations and firmware, subject to fragmentation. Do not count the same bytes twice. Replace [BFG's default geometry cache](https://github.com/id-Software/DOOM-3-BFG/blob/master/neo/renderer/VertexCache.h) with measured static and rotating per-frame allocations. Its original vertex, index and joint budgets add up to 186.5 MiB.

Use opaque handles for assets and validated draw packets. The kernel owns QPU binaries, patches bus addresses, checks lengths, indices and strides, and rejects commands outside the assigned ranges. Distinguish CPU pointers, physical addresses and GPU bus aliases. Prove coherence by alternating known patterns between CPU, GPU and DMA, including cache-line boundaries. For noncoherent buffers clean dirty CPU ranges before device reads and invalidate after completed device writes. Fence each transition and avoid conflicting memory aliases.

### Port the game and stream assets

- Keep the C++ game, portal traversal, material evaluation, AI and physics. Replace [platform services](https://github.com/id-Software/DOOM-3-BFG/blob/master/neo/sys/sys_public.h) with a versioned C ABI to Zig. Port [job lists](https://github.com/id-Software/DOOM-3-BFG/blob/master/neo/idlib/ParallelJobList.cpp), input, save games, sound voices and cinematics. Start with generic SIMD implementations, then validate NEON versions against scalar results. Remove Windows, desktop GL and x86-only dependencies from the target build. Use a separate [build.zig](../build.zig) step and keep retail assets external.
- Reuse the frame-replay backend for real draws. Have each game build emit one matching frame trace in debug mode. Compare counts, transforms, animations, stencil phases, audio timing and game-state hashes with the Mac.
- Extend [REMOXFS](../src/remoxfs.zig) beyond whole-file reads. The current catalog has 31 slots, sizes are 32-bit and [network staging](../src/net.zig) is limited to 16 MiB for file uploads. Use a small set of indexed archive shards, 64-bit logical offsets, bounds-checked `readAt`, independently verified chunks and resumable writes to a new generation. Publish only after verifying the complete index and all chunks. Preserve rollback and account for duplicate copies when planning capacity.
- Preconvert assets on the Mac. Start with aligned 64–256 KiB independently compressed chunks, skipping LZ4 on incompressible data. Coalesce [multi-block reads](../src/emmc.zig), prefetch adjacent portal areas, pin a usable mip and current sound bank, and evict only after GPU fences. Stream into preallocated buffers. Inject slow reads, a corrupt chunk and a rapid door reversal. A cold read must never hold the display or audio lock.

## 5. Use NVIDIA FLIP for each rendering decision

Run [NVIDIA FLIP](https://github.com/NVlabs/flip) on the Mac. The [inspection helper](../tools/bfg/inspect-flip.py) pins the CPU Python package and dependencies through [uv](https://docs.astral.sh/uv/). It uses the [scalar LDR error map](https://github.com/NVlabs/flip/blob/main/src/flip_evaluator/flip_python_api.py) for statistics. It accepts a single pair and any number of grayscale masks.

```sh
tools/bfg/inspect-flip.py captures/id-bfg/0120.png captures/pi/0120.png \
    results/corridor-0120-v1 --ppd 58 \
    --mask masks/flashlight-0120.png --mask masks/hud.png
```

Use a new output directory per pair. Omit masks for a first whole-frame check. Outputs are `metrics.json` with file hashes, `error.npy` with raw errors and `error.png` with a fixed black-to-white scale. Brighter means more error. The helper records NVIDIA's pooled mean and a float64 mean of the raw map. Use the latter consistently for the comparisons below. It also reports unweighted pixel p95, p99, maximum and fraction over 0.1. Masks select nonzero pixels **after** the full-frame evaluation so neighborhoods at mask edges remain valid.

### Capture protocol

1. Compare final 1920 × 1080 opaque RGB8 PNGs in full-range sRGB, with alpha composed and color profiles normalized before export. The helper checks dimensions and mode. It cannot infer an incorrect transfer function. Use LDR-FLIP on display-referred SDR frames even if the Mac internally renders HDR. Use HDR-FLIP only in a separate linear HDR experiment.
2. Use the same camera, tick, FOV, UI state, time, RNG, exposure, gamma, output range and temporal warm-up. Check a grayscale ramp, primaries, a one-pixel grid and black-level steps first. Disable debug overlays. Capture the Mac framebuffer after final composition and before swap, correcting OpenGL row orientation. Treat the observed macOS gamma-ramp warning as a reason to verify the transfer function.
3. On Pi, capture the completed page losslessly with the real pitch and channel order. Readbacks belong in a separate deterministic replay. The existing RGB565 preview, H.264 stream and JPEG snapshots discard information. When HVS scales or composites, a raw world page omits part of the final image. Use verified lossless post-HVS output or reproduce the measured filter, phase and plane blend on the host. Label emulated composites and validate against HDMI before claiming end-to-end fidelity.
4. Calculate viewing geometry once per setup. For an image spanning width `W` metres at distance `D`, central pixels/degree ≈ `1920 × D × π / (180 × W)`. A 65-inch 16:9 panel about 1.44 m wide viewed at **an assumed 2.5 m** gives about 58 PPD at the 1080p input grid. Replace the assumed distance with the measured one. Use the same PPD for every candidate in a comparison.
5. Freeze a corpus of frames at light transitions, disocclusions, camera turns and texture changes. Measure the warm-up sequence too. Inspect masks for text, faces, thin railings, specular highlights, shadow boundaries and dark corners. Review the worst frames and real-time clips. FLIP scores individual images and cannot establish smooth motion, absence of ghost trails or input latency.

### Acceptance rule

First collect repeat-vs-repeat noise and human-reviewed examples of acceptable and unacceptable losses. Freeze a per-scene baseline before sweeping variants. The following are **initial regression triggers**, not NVIDIA perceptual thresholds.

- An identical PNG must give zero error. A small introduced high-contrast patch must be visible in the error map and its mask. A missing, shifted or unmatched frame invalidates the run.
- Compare each candidate and the last accepted build to the same fixed reference. Flag a rise greater than 0.002 in whole-frame mean or 0.01 in any critical mask's p95, or greater than three times the respective repeatability noise if larger. Also track the absolute score against the original reference so small regressions do not accumulate. Establish absolute per-scene limits from the reviewed examples before release.
- Reject missing casters, incorrect light switches, unreadable UI, clipped geometry, visible flicker and persistent trails even if the pooled score improves. Examine the worst frames, rather than averaging them away. Report results separately for every sequence.
- Repeat the timing run without readbacks. Keep a variant only if it improves the measured bottleneck beyond run-to-run variation or improves quality at equal cost. Store the feature switches, trace, paired images, map, regional statistics and timing data together. Re-test combinations and the held-out scenes.

## 6. If native 60 misses the deadline

Use the cheapest change that fits both time and quality limits. Keep all modes selectable for comparisons.

1. First reduce duplicated shading while preserving per-pixel coverage. Compare static surface lighting caches, grouped lights and a fast path for the most common material. Limit shadow caching to valid light/caster pairs. Profile the cost of invalidation during combat.
2. If GPU pixel work dominates, compare native opaque shading with reduced-resolution particles, then fixed-size world buffers at 1600 × 900, 1280 × 720, 960 × 540 and 640 × 360. Verify HVS scaling before investing in reconstruction. Keep HUD and text at native size. Preserve world-space projection and adjust texture derivatives, viewport and light scissors.
3. Measure a simple dynamic resolution controller against fixed tiers, taking cues from [BFG's resolution scaling](https://github.com/id-Software/DOOM-3-BFG/blob/master/neo/renderer/ResolutionScale.cpp). Preallocate targets. Initially step down after two GPU jobs above 14 ms in eight frames and up after 120 below 11 ms. Predict heavy portal openings from the light list. Add hysteresis and log each switch. Suppress resolution changes for CPU-bound misses. A controller cannot recover an already missed refresh.
4. Prototype alternating samples or temporal reconstruction only if the measured cost of velocity, history reads, rejection and resolve is lower than fresh shading. Reject history on depth disagreement, silhouettes, flashes, camera cuts and disocclusion. Reset on a resolution change. Compare against simple HVS scaling at equal time and inspect motion at full speed.
5. If CPU time dominates, optimize visibility, animation, job waits and command reuse. Preserve fixed game rules. If no approved 60 fps path meets the constraints, present a separately measured 30 fps mode with even two-refresh pacing and report the remaining 60 fps deficit in milliseconds.

## 7. Milestones and release evidence

| Order | Deliverable | Exit condition |
| --- | --- | --- |
| M0 | Mac engine, retail boot and replay | Build repeats. Map loads. Input, audio, save and replay pass. Aligned reference frames exist |
| M1 | Pi profiler and display test | Known workload validates counters, world-page IDs, cache transitions, audio and tear-free scanout |
| M2 | Textured room and BFG trace player | Depth, stencil, clipping and light order match the reference. Resolution and light sweeps identify a bottleneck |
| M3 | One complete level on ARMv7 | Real game ticks, streaming, collisions, UI, sound, save/load, timeout recovery and exit to desktop all work |
| M4 | Optimize the worst scenes | Native and fallback timings, fidelity and input latency are reported separately. Select the highest-quality passing mode |
| M5 | Campaign and stress coverage | Replay held-out scenes, play through level transitions, stress storage, then validate thermal stability and recovery |

For each hardware mode, record board revision, firmware, clocks, temperature, throttling, memory split, display timings, compiler flags and hashes. Use three repeat runs per scene after warm-up and a 30-minute continuous mixed workload. Test cold loads separately and include in-play streaming stalls. QEMU is useful for parsing, allocation, scheduler and recovery tests. Only physical hardware establishes V3D performance and display behavior.

Log one record per refresh with extended HVS count, actual world ID, simulation tick, input time, CPU critical path, CT0/CT1 times, latch time, resolution, shaded coverage, cache counters, minimum audio fill, thermal status and miss reason. Dump buffered telemetry after each run. Report median, p95, p99, maximum, misses, longest repeat streak, latency and the worst scene. Correlate spikes to FLIP frames by scene and tick.

Reserve **locked 60** for a test interval with one new world frame at every refresh, zero unexpected repeats, no tearing, underruns, GPU resets or throttling. Document the duration and workload. A 30-minute 60.00 Hz run has 108,000 refreshes. If it misses, publish the actual count and worst contiguous miss, even if average FPS rounds to 60.

**Next experiment:** capture the doorway flashlight sequence on the Mac, replay its geometry without lights on the Pi, then add stencil and the five-lookup shader one at a time. That comparison tells us whether the next engineering effort belongs in geometry, shadow volumes, materials or reconstruction.

## First Pi experiment — static Underground view

Run from the repo root after installing the retail assets as above. The default kernel omits game data. Keep the optional image and all intermediate files local.

```sh
tools/bfg/build-mac.sh
mkdir -p zig-out
REMOX_TRACE="$PWD/zig-out/open.clip" tools/bfg/run-mac.sh +set in_nograb 1 +devmap game/mc_underground +wait 420 +screenshot screenshots/open +wait 5 +quit
ref="${BFG_WORK:-../doom3-bfg-mac}/game/base/screenshots/open.png"
tools/bfg/pack-view.py zig-out/open.clip "$ref" zig-out/corridor.bin
zig build -Dcorridor=true -p zig-out/bfg
# With the target Pi on the desktop, hotload the test kernel into RAM.
python3 tools/remo.py push zig-out/bfg/bin/kernel7.img
# Wait for the desktop to return before switching modes.
python3 tools/remo.py app corridor
python3 tools/remo.py screen zig-out/hw.png --step 1
tools/bfg/inspect-flip.py "$ref" zig-out/hw.png zig-out/flip-check --ppd 58
python3 tools/remo.py app flashlight
python3 tools/remo.py app desktop
```

The exporter captures opaque, unskinned main-view triangles. The host clips, subdivides and resolves visibility, then fits RGB at the vertices from the same reference used for inspection. FLIP therefore measures reconstruction loss for this one view. Core 1 projects geometry and optionally animates a cone of light. V3D bins and shades triangles using the existing Gouraud path. There is no free camera, texture sampling, dynamic shadowing or ARM game simulation yet.

The first on-board run used 4,765 triangles from 7,905 source triangles. The static loop reported about 60 fps with roughly 5.7 ms combined binning and rendering. The animated loop also showed samples around 49 fps. The first sampled-color version measured 0.2222 mean LDR-FLIP at 58 PPD. Re-measure after the subsequent least-squares fitting change. These samples do not establish locked 60 fps.
