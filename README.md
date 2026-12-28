# REMO / REMOX — Bare-Metal 16-Core Zig Operating System for Raspberry Pi

> *"Remote T-Rex. Eats Raspberries."* 🦖🍓

A zero-Linux, zero-libc, zero-OpenGL, freestanding **Zig (0.17)** operating system for **Raspberry Pi 1 / Zero / 2 / 3** (BCM2835 / BCM2836 / BCM2837), driving all **4 ARM Cortex-A7 CPU cores + 12 VideoCore IV 3D GPU QPU cores (192 SIMD lanes) + Hardware Video Scaler (HVS) + BCM DMA** directly from bare metal:

### Highlights (`v2.5.0`)
- **Bare-Metal Broadcom VideoCore IV 12-QPU Hardware 3D GPU Driver (`1920×1080 @ 60.0 FPS`)** ([v3d.zig](src/v3d.zig)) — Zero Linux, zero Mesa, zero OpenGL, zero DRM! Powers up all **3 slices × 4 QPUs = 12 QPUs (192 SIMD lanes) @ 300 MHz**, builds raw Tile Binning (`CT0`) & Tile Rendering (`CT1`) Control Lists in coherent GPU RAM, runs hand-encoded **64-bit QPU Gouraud fragment shader machine code** directly on the GPU, and renders a specular-lit triple-interlocking 3D torus gyro at **`1920×1080 @ 60.0 FPS`** (`bin=146 µs`, `ren=3.00 ms`), double-buffered and **locked to the BCM2836 HVS hardware VSync beam** (zero tearing!) with an automatic 30 ms GPU stall watchdog.
- **16-Core Split-Architecture Parallelism** — Every hardware unit runs its own dedicated role simultaneously:
  - **Core 0 (`OS-0: UI/GFX/NET`)**: V3D control-list submission, native 1080p SVG Vector GUI, HVS VSync, 500 Hz USB HID mouse/keyboard, Ethernet/TCP/IPv6/SSH-2/mDNS.
  - **Core 1 (`OS-1: 3D-COMPUTE`)**: Asynchronous 3D geometry transforms, diffuse/specular/rim lighting & painter sort into double-buffered coherent GPU vertex ping-pong buffers (`frames == c1_frames`) in parallel with V3D rasterization — plus isolated ARMv7 USR-mode `.rapp` sandbox execution.
  - **Core 2 (`OS-2: AUDIO-DSP`)**: Dedicated 250 Hz real-time **44.1 kHz HDMI MAI Audio** synthesizer/DMA mixer (zero audio jamming even during heavy CPU/JS workloads!).
  - **Core 3 (`OS-3: DBG+STREAM`)**: **Immortal Self-Healing Watchdog** + **Live Video Streamer** downscaling the active HDMI framebuffer to `320×180` 16:9 RGB565 in parallel and serving live browser video (`./tools/remo.py stream` -> `http://127.0.0.1:8080/`).
  - **VideoCore IV (`12 QPUs`)**: Hardware tile-binning & pixel-shading directly into `1920×1080` HDMI scanout RAM.
- **OS-3 → OS-0 Live Self-Healing Multikernel (Zero-Reboot Crash Recovery)** ([multikernel.zig](src/multikernel.zig)) — Inspired by Barrelfish & Minix 3. On Core 0 panic, data abort, or >4.5 s hang, Core 3 immediately mutes HDMI DMA audio (`emergencyMute()`), snapshots Core 0's live 100 Hz sampled `PC/LR/SP/CPSR`, resurrects Core 0 live onto a fresh stack back into the 1080p Desktop (keeping SSH & Cores 1–2 alive!), and auto-opens the on-screen **`NOTEPAD // CRASHDUMP`** window with the full post-mortem.
- **Native `1920×1080` Minimalist SVG Vector Desktop & Custom Scalable Sans-Serif Font** ([vector.zig](src/vector.zig), [desktop.zig](src/desktop.zig)) — Pure true-OLED `#000000` black + exact 1 px `#777777` Full HD window frames, zero Win95 `[X]` buttons (minimal hollow 1 px dismiss square), pure SDF anti-aliased SVG vector icons & pointer, custom geometric Sans-Serif vector font (proportional for UI, fixed-width strictly for tabular registers), **500 Hz USB mouse** + **0.04 ms dirty-rect cursor compositor**, and an interactive **`NOTEPAD // CRASHDUMP`** window that saves directly to `REMOXFS`.
- **Full Bare-Metal Network Stack: IPv4 + IPv6 + mDNS (`remox.local`) + TCP + SSH-2** ([net.zig](src/net.zig), [ipv6.zig](src/ipv6.zig), [mdns.zig](src/mdns.zig), [tcp.zig](src/tcp.zig), [ssh.zig](src/ssh.zig), [shell.zig](src/shell.zig)) — Connect directly via `ssh remox@remox.local` using bare-metal Curve25519 + Ed25519 + ChaCha20-Poly1305 (`chacha20-poly1305@openssh.com`) with zero OpenSSL/OpenSSH!
- **Bare-Metal EMMC SD Driver + FAT32 + Custom `REMOXFS v1` CoW Filesystem** ([emmc.zig](src/emmc.zig), [fat32.zig](src/fat32.zig), [remoxfs.zig](src/remoxfs.zig)) — Remote CRC32-verified Copy-on-Write SD card flashing (`./tools/remo.py sd-put`) and our own transactional CoW filesystem (`REMOXFS v1`) with dual alternating superblocks, transaction groups (`txg`), versioning, and author provenance.
- **On-Device RPL / REX-EBT Native ARMv7-A JIT Compiler + Bare-Metal QuickJS ES2023** ([rex_lang.zig](src/rex_lang.zig), [js_runtime.zig](src/js_runtime.zig)) — Compiles `.rex` / RPL directly on the Raspberry Pi into native 32-bit ARMv7-A machine code in microseconds (`DCCMVAU`/`ICIALLU` cache coherent), alongside freestanding QuickJS ES2023 running the live 16:9 widescreen JavaScript *Nexus 7* demo with zero-copy ROM assets.
- **Hardware Raster-Beam VSync (`HVS_DISPSTAT1`) & Experimental AMD FreeSync over HDMI 1.4** ([mailbox.zig](src/mailbox.zig)) — Direct BCM283x HVS + PixelValve2 + HDMI Packet RAM SPD InfoFrame control.
- **4-Core SMP Preemptive Scheduler, Hardware MMU Domain Isolation & OSDI '26 Research Trio** ([smp.zig](src/smp.zig), [sched.zig](src/sched.zig), [mmu.zig](src/mmu.zig)) — Full GPR+NEON (`d0..d31`) preemption, ARM EABI `SVC #0` POSIX syscalls, 1 MB per-app MMU Domain isolation (`USR` mode), live ~17 ms `.rapp` hot-installs, plus **Blink** (exact microsecond accounting), **Xkernel** (live scheduler knob tuning), and **kSTEP** (deterministic 4-core trace ring).
- **Direct Bare-Metal HDMI Audio** ([hdmi_audio.zig](src/hdmi_audio.zig)) — Drives BCM283x `HDMI` + `HD` MAI hardware registers, CEA-861 Audio InfoFrame, CRP `N/CTS` regeneration (`165,000` @ `148.5 MHz`), IEC958 framing, and cyclic BCM DMA Ch 5 (`DREQ 17`) at 44.1 kHz stereo.
- **Native `1920×1080` Broadcast TV Calibration Test Card** ([testcard.zig](src/testcard.zig)) — 1 px green inner border, 3 px black moat, full red overscan fill, hover-glowing corner brackets, live 8× pixel zoom loupe, keyboard & mouse control.
- **REMO-NET Live Kernel Hot-Reload (~320 KB/s, 15s Hardware Watchdog)** ([hotload.zig](src/hotload.zig)) — Push a freshly built `kernel7.img` over Ethernet with safe SMP secondary-core parking, full `CLIDR` L1+L2 cache clean/invalidate, and automatic hardware watchdog fallback to the golden SD ROM.

## Architecture

| File | Role |
| :--- | :--- |
| [build.zig](build.zig) & [linker.ld](linker.ld) | Universal freestanding ARMv6 (`kernel.img`) + ARMv7 (`kernel7.img`) + standalone PIC `.rapp` apps |
| [src/v3d.zig](src/v3d.zig) | Bare-metal Broadcom VideoCore IV 12-QPU 3D GPU driver, 64-bit QPU shaders, Core 1 ↔ V3D ping-pong vertex pipeline |
| [src/multikernel.zig](src/multikernel.zig) | 4-Core Barrelfish-style coordinator, OS-3 → OS-0 Live Self-Healing Reincarnation Server & Core 3 Live Video Streamer |
| [src/vector.zig](src/vector.zig) & [src/desktop.zig](src/desktop.zig) | Native `1920×1080` SVG path SDF rasterizer, custom geometric Sans-Serif vector font, OLED Bento Desktop & Notepad // Crashdump |
| [src/rex_lang.zig](src/rex_lang.zig) & [src/js_runtime.zig](src/js_runtime.zig) | On-device RPL/REX-EBT ARMv7-A JIT compiler + freestanding QuickJS ES2023 runtime |
| [src/smp.zig](src/smp.zig), [src/sched.zig](src/sched.zig) & [src/mmu.zig](src/mmu.zig) | 4-core BCM2836 bringup, GPR+NEON preemptive scheduler, POSIX `SVC #0`, ARMv7 MMU Domain sandboxing & L1/L2 cache maintenance |
| [src/ssh.zig](src/ssh.zig), [src/tcp.zig](src/tcp.zig), [src/ipv6.zig](src/ipv6.zig), [src/mdns.zig](src/mdns.zig) | Clean-room bare-metal SSH-2 (Curve25519/Ed25519/ChaCha20-Poly1305), TCP, IPv6 SLAAC/NDP, mDNS (`remox.local`) |
| [src/emmc.zig](src/emmc.zig), [src/fat32.zig](src/fat32.zig), [src/remoxfs.zig](src/remoxfs.zig) | Bare-metal SDHC/SDSC EMMC driver, CoW-safe FAT32 boot flasher, custom transactional `REMOXFS v1` CoW filesystem |
| [src/hdmi_audio.zig](src/hdmi_audio.zig) & [src/mailbox.zig](src/mailbox.zig) | Direct BCM283x HDMI MAI DMA audio, VideoCore Mailbox, HVS raster-beam VSync & experimental HDMI 1.4 FreeSync |
| [src/usb_eth.zig](src/usb_eth.zig) & [src/net.zig](src/net.zig) | DWC2 USB 2.0 Host, LAN9514 Hub, SMSC9514 Ethernet, 500 Hz Split-Transaction HID Mouse/Keyboard & REMO-NET UDP protocol |
| [tools/remo.py](tools/remo.py) | Mars Rover CLI (`stream`, `push`, `status`, `ps`, `apps`, `install`, `run`, `sd-put`, `fs-*`, `screen`, `app`, `js`, `tune`, `trace`, `reboot`) |

## Optional P2D3 renderer

The [P2D3 project](https://github.com/aivastus/p2d3) contains the DOOM 3 BFG scene renderer, Mac capture tools and engineering plan. Run `tools/build-pi.sh` from the P2D3 checkout to compile it together with this working tree. A standard `zig build` has no P2D3 dependency.

## Build & Boot

Requirements: **Zig 0.17.x** and the sibling [`../nexus7`](../nexus7) engine repository.

```bash
# Compile kernel.img (Pi 1/Zero), kernel7.img (Pi 2/3), and standalone .rapp apps in ReleaseFast (-O3)
zig build
```

Copy these 6 files onto a FAT32-formatted SD card:
1. Official Raspberry Pi GPU firmware (`bootcode.bin`, `start.elf`, `fixup.dat` from `raspberrypi/firmware/boot/`)
2. `firmware/config.txt`
3. `zig-out/bin/kernel.img` and `zig-out/bin/kernel7.img`

### Test in QEMU (4-Core SMP)

```bash
qemu-system-arm -M raspi2b -kernel zig-out/bin/kernel7.elf -serial stdio
qemu-system-arm -M raspi1ap -kernel zig-out/bin/kernel.elf -serial stdio
```

### Mars Rover CLI & Live SSH (`tools/remo.py`)

```bash
ssh remox@remox.local                              # Bare-metal SSH-2 shell (v3d-info, ps, rex, js, crash0, reboot...)
./tools/remo.py stream                             # Core 3 Live Video Streamer -> open http://127.0.0.1:8080/
./tools/remo.py stream --once shot.png             # Instant ~120 ms Core 3 frame capture
./tools/remo.py app v3d                            # Launch 16-core 1920x1080 @ 60 FPS VideoCore IV 3D donuts!
./tools/remo.py app desktop|nexus7|js|rex|testcard # Switch live OS modes over Ethernet
./tools/remo.py status                             # Live FPS, GPU/render us, HDMI, IP, TV calibration
./tools/remo.py ps                                 # Live 4-core SMP utilization & process table
./tools/remo.py push zig-out/bin/kernel7.img       # Hot-reload full kernel live (~320 KB/s, 15s watchdog)
./tools/remo.py sd-put zig-out/bin/kernel7.img     # Remotely CoW-flash SD card over Ethernet (CRC32 verified!)
./tools/remo.py fs-ls                              # List transactional CoW files in REMOXFS v1
./tools/remo.py install zig-out/bin/smp_stress.rapp && ./tools/remo.py run smp_stress
```

## Verified Real Hardware
- **Raspberry Pi 2 Model B (1 GB, BCM2836, Quad-Core Cortex-A7 @ 1.0 GHz + VideoCore IV 12-QPU @ 300 MHz)** — `kernel7.img`, **4/4 ARM cores + 12/12 GPU QPUs ONLINE**, `1920×1080 @ 60.0 FPS` tear-free VSync hardware 3D (`3.0 ms` GPU, `3.3 ms` Core 1 geometry), 44.1 kHz Core 2 HDMI audio, Core 3 live video streaming + zero-reboot OS-0 self-healing, `remox.local` SSH-2 + IPv6, 500 Hz Logitech USB HID mouse/keyboard on an **LG CX 65" OLED**.
- **Raspberry Pi 1 Model B+ (512 MB, BCM2835, ARM1176JZF-S @ 1.0 GHz)** — `kernel.img`, locked 50.0 FPS, direct HDMI audio.

## License

Released under the [Unlicense](LICENSE) (clean-room OS code only; *Nexus 7* original artwork, 3D geometry, animations, and music remain copyright of Andromeda and their respective authors).
