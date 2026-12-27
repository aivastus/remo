# REMO / REMOX — Bare-Metal Multicore Zig Operating System for Raspberry Pi

> *"Remote T-Rex. Eats Raspberries."* 🦖🍓

A zero-Linux, zero-libc, freestanding **Zig** operating system for **Raspberry Pi 1 / Zero / 2 / 3** (BCM2835 / BCM2836 / BCM2837), built in one wild Sunday night hack to boot straight from silicon into:

- **Bare-Metal QuickJS ES2023 Engine** ([js_runtime.zig](src/js_runtime.zig), [js_libc.zig](src/js_libc.zig)) — Fabrice Bellard's full ES2023 JavaScript engine compiled freestanding into ARMv7 with a 32 MB coalescing heap and pure-Zig IEEE-754 `math.h` (zero Linux, zero glibc!), exposing `console.log`, `remox.*` (POSIX/SMP), and `gfx.*` (direct framebuffer) over live Ethernet (`./tools/remo.py js "..."`).
- **REX Language (`.rex`) & JavaScript EBT ("Early Before Translation") Native ARMv7 Compiler** ([tools/rexc.py](tools/rexc.py)) — Compiles `.rex` or `.js` programs ahead-of-time into ~1.4 KB position-independent Cortex-A7 `-O3` `.rapp` binaries with genuine `SVC #0` syscalls and hot-deploys them live in **17–18 ms** (`32.5×` single-core / `97.5×` 3-core SMP speedup vs interpreted QuickJS on `primes < 250k`!).
- **OSDI '26 Research Trio Built In** — **Blink** (exact 1 MHz microsecond CPU accounting with zero tick-sampling bias), **Xkernel** (live kernel tunability: `./tools/remo.py tune quantum_ms 2`), and **kSTEP** (deterministic 64-event multicore context-switch trace ring: `./tools/remo.py trace`).
- **4-Core BCM2836 SMP & Preemptive Process Scheduler (REMOX v1.0+)** — Wakes all 4 physical Cortex-A7 cores via BCM2836 Local Mailboxes, enables shared L1/L2 coherency (`ACTLR.SMP=1`), ARMv7 `LDREX`/`STREX` hardware spinlocks, and a **preemptive Round-Robin scheduler** saving full GPR + all 32 NEON (`d0..d31`) registers.
- **Genuine ARM EABI `SVC #0` POSIX Syscalls** — `write`, `getpid`, `sched_getcpu`, `usleep`, `sched_yield`, `clock_us`, and `exit` dispatched through a real `VBAR` ARMv7 exception vector table (with fault-isolation handlers for Data/Prefetch Abort & Undef).
- **Independent Live-Updatable `.rapp` Applications (~17 ms, Zero Reboot!)** — Position-independent ARMv7 `.rapp` binaries (`posix_hello.rapp`, `smp_stress.rapp`) upload over Ethernet UDP, verify CRC32, flush D/I caches (`DCCMVAC` + `ICIALLUIS`), register into the RAM App Registry, and spawn across Cores 1–3 as live scheduled processes without rebooting or dropping DHCP/USB/HDMI.
- **REMOX Desktop GUI** (`960×540` — 2×2 integer scale to 1080p, 4×4 to 4K) — Original Xerox PARC / HCI-inspired windowing system with a flicker-free cached-RAM compositor + 50 Hz VSync flip pacing, Fitts's Law infinite-edge top bar, draggable paper-white windows, 48×48 procedural pixel-art icons, clickable live `.rapp` launch chips, and a **Live 4-Core SMP CPU Meter & Process Table**.
- **Andromeda's *Nexus 7* (1994 Amiga AGA Demo)** — Powered by the sibling clean-room Zig engine (`../nexus7`), running at **locked 50.0 FPS** (`1080p50` PAL 1:1 refresh) with pure OLED-black 4:3 pillars and a **5-tap accidental-exit guard** (`5× ESC` or `5× L+R mouse click` returns cleanly to Desktop).
- **Direct Bare-Metal HDMI Audio** — No Linux, no ALSA, no VCHIQ! Drives BCM283x `HDMI` + `HD` MAI hardware registers, CEA-861 Audio InfoFrame, CRP `N/CTS` clock regeneration (`165,000` @ `148.5 MHz` pixel clock), IEC958 stereo framing, and 4-chunk cyclic BCM DMA (`DREQ 17`) at 44.1 kHz stereo.
- **Native `1920×1080` Broadcast TV Calibration Test Card** — Double-buffered Philips PM5544 / SMPTE-inspired calibration screen with a **1-pixel GREEN inner border**, **3 px OLED black isolation moat**, **FULL BRIGHT RED out-of-picture fill**, hover-glowing corner brackets, 2× morphing cursor, **live 8× Corner/Edge Pixel Zoom Loupe**, and `Arrows` (move) / `Shift+Arrows` (resize) / `Tab` (single-edge focus).
- **Full Bare-Metal USB 2.0 + Ethernet + DHCP + HID Stack** — Synopsys DWC2 Host Controller, LAN9514 5-port USB 2.0 Hub, SMSC9514 Ethernet (async non-blocking Channel 1 RX), DWC2 Split Transactions (`SSPLIT`/`CSPLIT`) for Low/Full-Speed USB HID Boot Keyboard & Mouse (with smooth auto-repeat), ARP responder, DHCP client, and UDP control.
- **REMO-NET "Mars Rover" Live OS Hot-Reload & Remote Debugging** — Push a freshly compiled `kernel7.img` over Ethernet (CRC32-verified, safe secondary-core high-RAM parking at `0x01F01000`, full `CLIDR` L1+L2 `DCCISW`/`DCISW` cache maintenance, high-RAM trampoline chainload at `0x8000`) protected by a **15-second BCM Hardware Watchdog** that auto-reboots back to the golden SD ROM if an experimental build ever crashes.

## Architecture

| File | Role |
| :--- | :--- |
| [build.zig](build.zig) & [linker.ld](linker.ld) | Universal freestanding ARMv6 (`kernel.img` — Pi 1/Zero) + ARMv7 (`kernel7.img` — Pi 2/3) + standalone PIC `.rapp` apps (`posix_hello.rapp`, `smp_stress.rapp`) |
| [src/start_v6.S](src/start_v6.S) & [src/start_v7.S](src/start_v7.S) | ARM boot stubs, secondary-core SMP entry, `VBAR` exception vectors (`SVC #0`, preemptive GPR+NEON IRQ switch), hot-reload trampoline & secondary parking stub |
| [src/smp.zig](src/smp.zig) | BCM2836 4-core bringup (`0x4000008C`), `LDREX`/`STREX` spinlocks, per-core 100 Hz ARM Generic Physical Timer, hot-reload core parking |
| [src/sched.zig](src/sched.zig) | 16-slot PCB table, Priority Round-Robin preemptive SMP scheduler, POSIX `SVC #0` syscall dispatcher, fault isolation & `ps` formatter |
| [src/app_loader.zig](src/app_loader.zig) & [apps/](apps/) | `.rapp` binary format loader, RAM App Registry, D/I cache sync (`DCCMVAC` + `ICIALLUIS`), and standalone POSIX SDK (`apps/remox_posix.zig`) |
| [src/mmu.zig](src/mmu.zig) | 16 KB 1:1 flat L1 Section MMU with full `CLIDR` L1+L2 invalidation and secondary-core SMP MMU bringup |
| [src/mailbox.zig](src/mailbox.zig) | VideoCore Property Mailbox (board/CPU/MAC/memory probes, bare-metal 1.0 GHz Turbo governor, dynamic framebuffer allocation) |
| [src/hdmi_audio.zig](src/hdmi_audio.zig) | Direct-register BCM283x HDMI MAI + CEA-861 Audio InfoFrame + IEC958 + cyclic DMA Channel 5 (`DREQ 17`) |
| [src/usb_eth.zig](src/usb_eth.zig) | Bare-metal DWC2 USB 2.0 Host + LAN9514 Hub + SMSC9514 Ethernet + Split-Transaction HID Keyboard & Mouse |
| [src/net.zig](src/net.zig) & [src/hotload.zig](src/hotload.zig) | Ethernet / ARP / IPv4 / UDP / DHCP + REMO-NET live control, remote screenshot, log streaming, `.rapp` installer, L1+L2 chainloader & watchdog |
| [src/desktop.zig](src/desktop.zig) | Xerox PARC / HCI-inspired bare-metal windowing desktop (`960×540`) with live 4-core SMP monitor & `.rapp` launcher |
| [src/testcard.zig](src/testcard.zig) | Native `1920×1080` Broadcast TV Calibration Test Card (1 px green / full red border, corner brackets, 8× pixel zoom loupe) |
| [tools/remo.py](tools/remo.py) | Mac/Linux Mars Rover CLI (`discover`, `status`, `ps`, `apps`, `install`, `run`, `kill`, `screen`, `log`, `bench`, `app`, `stage`, `testcard`, `cal`, `push`, `reboot`) |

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

### Test in QEMU (4-Core SMP!)

```bash
qemu-system-arm -M raspi2b -kernel zig-out/bin/kernel7.elf -serial stdio
qemu-system-arm -M raspi1ap -kernel zig-out/bin/kernel.elf -serial stdio
```

### Mars Rover CLI (`tools/remo.py`)

```bash
./tools/remo.py discover                           # Auto-find REMOX on local LAN
./tools/remo.py status                             # Live FPS, render/blit ms, HDMI, IP, TV calibration
./tools/remo.py js "console.log('1994 is back! 2**10=', 2**10)"  # Live ES2023 JS on bare-metal QuickJS
./tools/rexc.py examples/dino.rex --deploy 10.0.0.155           # Compile REX -> native ARMv7 & deploy in 17ms!
./tools/rexc.py examples/primes_ebt.js --deploy 10.0.0.155      # JS-EBT native ARMv7 (32.5x faster!)
./tools/remo.py tune quantum_ms 2                               # OSDI '26 Xkernel live scheduler tuning
./tools/remo.py trace                                           # OSDI '26 kSTEP 4-core preemption trace
./tools/remo.py ps                                              # OSDI '26 Blink exact microsecond CPU table
./tools/remo.py install zig-out/bin/posix_hello.rapp  # Hot-install .rapp app in ~18 ms (ZERO reboot!)
./tools/remo.py install zig-out/bin/smp_stress.rapp   # Hot-install SMP prime cruncher in ~17 ms
./tools/remo.py apps                               # List installed .rapp apps in RAM registry
./tools/remo.py run smp_stress                     # Spawn .rapp process across SMP Cores 1..3
./tools/remo.py kill 4                             # Terminate process by PID
./tools/remo.py screen shot.png                    # Capture live framebuffer screenshot over Ethernet
./tools/remo.py log                                # Stream 16 KB circular boot/runtime & POSIX stdout log
./tools/remo.py bench                              # Benchmark all 18 Nexus 7 stages live on hardware
./tools/remo.py app desktop|nexus7|testcard        # Switch active OS mode remotely
./tools/remo.py push zig-out/bin/kernel7.img       # Hot-reload full kernel over Ethernet (15s watchdog)
./tools/remo.py reboot                             # Hardware watchdog reboot to golden SD ROM
```

## Verified Real Hardware
- **Raspberry Pi 1 Model B+ (512 MB, BCM2835, ARM1176JZF-S @ 1.0 GHz)** — `kernel.img`, locked 50.0 FPS, direct HDMI audio on LG CX OLED
- **Raspberry Pi 2 Model B (1 GB, BCM2836, Quad-Core Cortex-A7 @ 1.0 GHz)** — `kernel7.img`, **4/4 cores ONLINE**, 100 Hz preemptive scheduler, ARM `SVC #0` POSIX syscalls, 17 ms `.rapp` live app installs, locked 50.0 FPS (`3.6 ms` render + `1.0 ms` blit), direct HDMI audio, LAN9514 Ethernet + DHCP, Logitech USB HID Keyboard & Mouse

## License

Released under the [Unlicense](LICENSE) (clean-room OS code only; *Nexus 7* original artwork, 3D geometry, animations, and music remain copyright of Andromeda and their respective authors).
