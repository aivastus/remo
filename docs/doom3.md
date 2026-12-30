# Bare-Metal Doom 3 on Raspberry Pi 2 (`sys/services/doom3.rms` + `doom3-data.rpg`)

REMOX runs a native, freestanding **Zig 0.17** Doom 3 engine directly on Raspberry Pi 2 bare metal — zero Linux, zero Mesa, zero OpenGL — driving all **4 Cortex-A7 cores** and all **12 VideoCore IV GPU QPUs (192 SIMD lanes @ 300 MHz)** straight to a **4K UHD (3840×2160) HDMI display**.

Commercial id Software game data is **never** stored in this repository. Users with a purchased copy of Classic Doom 3 (1.3.1 `base/pak000.pk4`..`pak004.pk4`) compile their local assets into two checksummed native REMOX Packages — **`doom3-data.rpg`** (core textures, 13 SFX/music clips, official logo/fonts, and 7 real posed `.md5mesh` 3D models) and **`doom3-campaign.rpg`** (all 27 single-player campaign `.proc` levels + `d3dm1` = 28 independently-streamed real levels) — and install them onto the Pi's REMOXFS v3 disk under `usr/share/`. Without the RPG packages installed, `doom3.rms` automatically falls back to its built-in procedural Mars Base corridor, textures, and procedural SFX.

---

## 1. Architecture & Memory Map

To keep `kernel7.img` nano-sized (`~589 KiB`) and the PL2 Foundation immutable (`9,936 B <= 16,384 B`), the entire Doom 3 engine lives in an **Ed25519-signed, Stage-2 W^X sealed, live-reloadable Matrix Service** (`sys/services/doom3.rms`, Role 6). Updating the renderer, AI, weapons, lighting, or `.proc` loader takes **< 0.3 seconds** over Ethernet with zero reboot and zero kernel reload.

| Region | Physical Address | Size | Purpose |
| --- | --- | ---: | --- |
| `doom3.rms` code (RX) | `0x2280_0000` (552 MiB) | 2 MiB | Signed engine executable code (Stage-2 W^X sealed by PL2 Hyp) |
| `doom3.rms` rodata (RO) | `0x22A0_0000` (554 MiB) | 2 MiB | Exported `service_api` (`abi.Doom3`) & read-only tables |
| `doom3.rms` data/bss (RW) | `0x22C0_0000` (556 MiB) | 2 MiB | Engine state, dynamic lights, enemies, barrels, particles, audio mixer |
| Unpacked `doom3.d3p` core | `0x2300_0000` (560 MiB) | 6 MiB | Zero-copy RAM cache unpacked once from `usr/share/doom3-data.rpg` |
| Active `.d3m` level buffer | `0x2360_0000` (566 MiB) | 28 MiB | On-demand streamed level (`maps/00.d3m`..`27.d3m`) from `doom3-hq.rpg` (`D3M5`) or `doom3-campaign.rpg` (`D3M4`) |
| XZ decompress scratch | `0x2520_0000` (594 MiB) | 4 MiB | Bounded workspace for `rpg.loadMember` (`std.compress.xz.Decompress`) |

### Multi-Core Execution Model

| Core / Unit | Role During Doom 3 |
| --- | --- |
| **Core 0 (`OS-0`)** | Simulation step, USB HID/DualSense input, V3D control-list submission, HVS plane flips, cache-coherent HUD, TCP/SSH/REMO-NET |
| **Core 1 (`OS-1`)** | `doom3-tl` (Priority 2, non-kernel, 32 KB canary-guarded stack): async 3D T&L for the first 50% of every `.proc` room's triangles, even `.md5mesh` monsters, and 1st-person weapon viewmodels into double-buffered V3D vertex buffers, cleanly round-robining with `lan9514-rx` (Priority 2) and `usb-hid` (Priority 0) |
| **Core 2 (`OS-2`)** | Dedicated 250 Hz real-time **44.1 kHz stereo HDMI MAI DMA audio** mixer (Priority 1, 92 ms ring buffer, `underruns=0`) **plus** `doom3-tl2` (Priority 3, idle-time harvesting): transforms the second 50% of every `.proc` room's triangles, odd `.md5mesh` monsters, barrels, projectiles & particles into a disjoint BSS vertex buffer during Core 2's ~98% idle cycles — preempted in ~2 µs whenever the 4 ms audio deadline fires |
| **Core 3 (`OS-3`)** | Live H.264/AAC HLS streamer, ~280 ms RLE16 remote snapshot server, and independent `OS-3 NET-GUARD` network recovery monitor |
| **VideoCore IV (12 QPUs)** | 24-thread interleaved (`THRSW`) QPU shader, TMU0 hardware bilinear native **T-Format** texturing, hardware 24-bit Z-buffer + Early-Z, zero-cost HVS scaling to 4K UHD (or 4-quadrant native 3840×2160) |

---

## 2. Native REMOX Package (`doom3-data.rpg`) & Asset Pipeline

`tools/doom3_pack.py` extracts authentic Classic Doom 3 1.3.1 assets from the user's local `base/pak00*.pk4` archives into two verified **`RMXRPG01`** REMOX Packages: **`doom3-data.rpg`** (`1.54 MiB` XZ / `2.51 MiB` unpacked) and **`doom3-campaign.rpg`** (`25.13 MiB` XZ / `113.17 MiB` unpacked across 467 verified XZ chunks):

1. **512×512 VideoCore IV T-Format Texture Atlas (`1,048,576 B`)**: 18 authentic id Software surfaces (`boxpanel_d.dds`, `diamond05rust_d.dds`, `a_pipevent_2_d.dds`, `dangertrim_d.dds`, `uac.dds`, `mars2.dds`, `bricks1a_d.dds`, `lava1.tga`, `a_imp_d08a.tga`, `marine.dds`, `shipping_crates.tga`, `a_reactorlight1_d1c.dds`, `dirtypipe01_d03_fin.dds`, `plasmagun_d.dds`, `pl_can_blue.dds`, cropped `exp_barrel2_red.tga`, and `hellsky2.dds`) pre-swizzled into VideoCore IV's 4 KB hierarchical T-Format layout for instant 2 ms GPU upload.
2. **13 Authentic Doom 3 Audio Clips (22.05 kHz Mono s16le PCM)**: Iconic Main Menu Theme (`sound/musical/d3theme.ogg`), UAC GUI menu click (`menuclickup.ogg`), Mars City Hangar arrival security officer voice (`sec_hangar_primary.ogg`), combat shotgun (`sgfire_01.wav`), plasma rifle (`2plasma_fire1.wav`), BFG-9000 (`bfg_fire.wav`), flesh impact (`1shot_thud_03.ogg`), player pain (`medpain_01.ogg`), fuel barrel explosion (`barexp_01a.wav`), Imp death roar (`imp_death_01.ogg`), pickup chime (`pickup_01.ogg`), metal footstep (`metalstep_test21.ogg`), and looping industrial ambience (`loop_flames_01.ogg`), mixed in real time by an **8-voice polyphonic linear-interpolated 22.05 kHz → 44.1 kHz mixer** with a soft limiter.
3. **Official Doom 3 UI Typography & Logo (`D3UI`, `211.4 KiB`)**: Real metallic `DOOM 3` title artwork (`guis/assets/mainmenu/doom3.tga`, `256×128` RGBA) plus anti-aliased **Bank Gothic 24pt & 48pt** bitmap fonts (`fonts/english/bank/fontImage_{24,48}.dat` + `fontimage_*_{24,48}.tga`) alpha-blended cleanly across the menu and HUD.
4. **7 Real Posed id Software `.md5mesh` + `.md5anim` 3D Models (`D3MD`, `6,501` tris, `123.0 KiB`)**: Skeletal-posed real Doom 3 models rendered with **vertex-cached T&L** (each unique vertex transformed once per frame): Z-Sec Shotgunner (`1,438` tris), Hell Imp (`808` tris), Cyber-Pinky (`1,226` tris), Cyber-Hellknight Boss (`1,129` tris), 1st-Person Combat Shotgun (`408` tris), 1st-Person Plasma Rifle (`643` tris), and 1st-Person BFG-9000 (`849` tris) — replacing all proxy boxes.
5. **All 27 Single-Player Campaign Levels + `d3dm1` (`doom3-campaign.rpg`, `D3M4`, `u128` 128-Area PVS)**: Every Doom 3 campaign map from **`01: MARS CITY`** (`mars_city1`) through **`03: MARS CITY 2`** (`mars_city2`, 104 areas, 58 real `.map` monsters), Alpha Labs 1–4, EnPro, Comm, Recycling, Monorail, Delta Labs 1–5 (`delta3` = 128 areas), Hell, CPU Complex, Site 3, Caverns 1–2, **`27: HELLHOLE`** (`hellhole`), plus **`28: TOMIKO REACTOR`** (`d3dm1`). Each level is compiled with pre-baked `.map` lights and real `.map` monster/barrel/pickup placements, and streamed on demand into the `8 MiB` level cache at `0x2360_0000` in `~2 s` via `rpg.loadMember(...)`.

### Pack, Verify & Install onto REMOX Disk

```sh
# 1. Compile local purchased Classic Doom 3 1.3.1 pk4s -> doom3-data.rpg + doom3-campaign.rpg
python3 tools/doom3_pack.py \
  --src /path/to/doom3/base \
  --out /tmp/doom3.d3p \
  --rpg /tmp/doom3-data.rpg \
  --campaign-rpg /tmp/doom3-campaign.rpg

# Inspect package contents
python3 tools/rpg.py list /tmp/doom3-data.rpg
python3 tools/rpg.py list /tmp/doom3-campaign.rpg

# 2. Install both packages onto Pi 2 REMOXFS v3 disk (CRC32-verified resumable bulk transfer)
python3 tools/fs3.py --ip "$PI" put /tmp/doom3-data.rpg usr/share/doom3-data.rpg
python3 tools/fs3.py --ip "$PI" put /tmp/doom3-campaign.rpg usr/share/doom3-campaign.rpg

# 3. Build & live-swap the signed Doom 3 Matrix Service (zero reboot, zero kernel reload!)
zig build services
python3 tools/services.py install --ip "$PI" --only doom3
```

On first launch, `src/doom3.zig` unpacks `usr/share/doom3-data.rpg` (`1.54 MiB` → `2.51 MiB`, verifying every 256 KiB chunk's stored + decoded CRC32 via `src/rpg.zig:loadMember`) into WBWA RAM at `0x2300_0000` in `~2.0 s`; subsequent launches reuse the RAM cache in **0 ms**. When selecting any of the 28 levels from the Title Menu (or pressing `N` in-game), `host.load_level` streams only that level (`maps/XX.d3m`) from `usr/share/doom3-campaign.rpg` into `0x2360_0000` (e.g., `4.66 MiB` `mars_city2` in `1.999 s`).

---

## 3. Running & Controls (Keyboard/Mouse + Sony PS5 DualSense)

Launch over SSH (`ssh remox@remox.local`):

```sh
doom3              # Interactive 1280x720 -> 4K UHD HVS
doom3 1080         # Interactive 1920x1080 -> 4K UHD HVS (recommended!)
doom3 4k           # Interactive 3840x2160 True 1:1 Native 4K UHD (4-quadrant 12-QPU)
doom3 playbench 720 lvl=2        # Real-gameplay timedemo (full AI + collision + weapons + HUD + audio + 1%-low FPS)
doom3 playbench 1080 lvl=2       # Real-gameplay timedemo @ 1920x1080 -> 4K HVS
doom3 playbench vsync 720 lvl=2  # VSync-locked live play stress test (240f = 8s, checks dropped frames & audio underruns)
doom3 playbench 4k lvl=2         # Real-gameplay timedemo @ Native 3840x2160
doom3 bench 720                  # Uncapped 600-frame flythrough benchmark @ 1280x720 -> 4K HVS
doom3 bench 1080   # Uncapped 600-frame benchmark @ 1920x1080 -> 4K HVS
doom3 bench 4k     # Uncapped 120-frame benchmark @ Native 3840x2160
gamepad rescan     # Hot-detect a newly plugged USB PS5 DualSense without rebooting
```

### Controls

| Action | Keyboard & Mouse | Sony PS5 DualSense (`054C:0CE6` USB) |
| --- | --- | --- |
| Move / Strafe | `W` `A` `S` `D` (6-key simultaneous) | Left Analog Stick |
| Look / Aim | Mouse (up to 12 HID reports/frame) | Right Analog Stick (non-linear curve) |
| Precision Gyro Aim | — | Hold `L2` + tilt controller (6-axis IMU) |
| Fire Weapon | Left Mouse Button or `Space` | `R2` trigger (or `SQUARE`) |
| Sprint | `Left Shift` | `CROSS` or `L3` |
| Switch Weapon | `1` Shotgun, `2` Plasma, `3` BFG-9000, `Q` / MMB cycle | `R1` next / `L1` previous |
| Flashlight Toggle | `F` or Right Mouse Button | `TRIANGLE` |
| Browse 28 Levels (Menu) | `A` / `D` or `Left` / `Right` | Left Stick Left/Right or `L1` / `R1` |
| Next Campaign Level (In-Game) | `N` | — |
| Return to Title Menu | `R` | `OPTIONS` |
| Exit to Desktop | Double-tap `ESC` | Double-tap `PS` button |
| Tactile Feedback | — | State-change-only USB OUT (calm idle/menu), crisp `R2` trigger break in-game, dual-motor rumble on gunfire/damage/blasts + RGB lightbar weapon/HP state |

---

## 4. Authentic Intro Cinematics (Zero-Tear `.RoQ`), Main Menu & Gameplay

- **Zero-Tear Bare-Metal `.RoQ` Cinematic Player (`src/roq.zig`, `196.3 FPS` uncapped / locked `30.0 Hz` VSync)**:
  - Plays **`video/idlogo.roq`** (the iconic mechanical id Software intro, `512×512 @ 30 FPS`, with real-time 22.05 kHz → 44.1 kHz linear-interpolated stereo RoQ DPCM audio) → **`video/intro/introid.RoQ`** (Mars orbital approach) automatically at startup (`doom3 intro` / `doom3 intro bench` / `doom3 nointro`).
  - **Bare-metal ARMv7 optimizations**: comptime integer YCbCr → XRGB8888 LUTs (0 floats), L1-resident `VQ2` (4 KB) + `VQ4` (16 KB) codebooks with generation-tagged lazy `VQ8` expansion, zero-pointer-table Z-order macroblock traversal, 64-bit `ldrd`/`strd` row bursts, **zero-copy direct HVS scanout** straight from WBWA L2-cached `688×512` pages via clean-only `DCCMVAC` (`381 µs` cache flush, `0.00 ms` CPU scaling to 4K `3840×2160` 4:3 pillarboxed), and tear-free VSync-latched `mailbox.flipUhdScaled`.
  - Extract from your local `pak000.pk4` and install to REMOXFS v3 (`usr/share/doom3-idlogo.roq`, `usr/share/doom3-introid.roq`, `usr/share/doom3-introloop.roq`); press `Space` / `Enter` / `ESC` / Mouse Click / DualSense `CROSS` to skip anytime.
- **Fully Functional Classic Doom 3 Main Menu & Authentic Progression (`doom3.rms`)**:
  - **Main Menu**: Centered sunlit 12-QPU 3D **Red Planet Mars** in starry black space inside the 4:3 UAC technical grid frame, official metallic **`DOOM³`** centerpiece logo, anti-aliased Bank Gothic fonts, looping **`sound/musical/d3theme.ogg`**, crisp arrow cursor, and slanted metallic-blue UAC trapezoidal controls: **`NEW GAME`** (difficulty `RECRUIT/MARINE/VETERAN/NIGHTMARE` + mission select), **`LOAD GAME`** (28-level interactive browser), **`MULTIPLAYER`** (instant Photoreal `D3M5` `d3dm1` / `mars_city2`), **`OPTIONS`** (live flashlight, look sensitivity, crosshair, replay intro), **`MODS`**, **`UPDATES`**, **`CREDITS`**, and **`EXIT`** to Desktop — all playable via Mouse, Keyboard, or Sony PS5 DualSense.
  - **Opening Arrival Sequence (`NEW GAME → START NEW GAME` on Mission 01)**: Plays the **UAC Corporate Briefing** (live looping **`introloop.RoQ`** holographic blue globe + letterbox + glowing cyan typewriter text) → **Traffic Monitoring Station** (`DATA NODE 21 - MCS UPLINK`, `INCOMING TRANSPORT DETECTED`, `DROPSHIP ID VERIFIED: TRANSPORT 4409 / CALLSIGN DARKSTAR`), skippable anytime via `Enter`/`Space`/`CROSS`/`Click`/`ESC`, before dropping straight into Mars City Hangar.
  - **Playable Mars City Hangar (`maps/game/mars_city1`, Photoreal `D3M5`)**: Spawns on the metal Hangar walkway (`info_player_teleport_1`) with holstered weapon (draw anytime via `1`/`2`/`3`/`Q`/`R1`/`L1`), walkable airlock doors (`jumbodoorfrm.lwo` preserved), minimal Classic Doom 3 bottom-left cyan-steel HUD (`[0 | 100]` + stamina rail + `MARS CITY HANGAR`), and interactive **Officer R. Cooper** (`.md5mesh` UAC Security Officer): approaching & looking at him switches the crosshair to the cyan **`R. COOPER / TALK`** reticle + shows the top-left translucent **`TIP`** dialog box, and pressing `[FIRE]` plays his Hangar welcome briefing (`sec_hangar_primary.ogg`) with subtitles.
- **Full Soundtrack Archive (`usr/share/doom3-music.rpg`)**: All 30 authentic Doom 3 `.ogg` music tracks from `pak003.pk4` (`3,254,381 B`, 34 verified `RMXRPG01` chunks) can also be stored alongside `usr/share/doom3-data.rpg` on REMOXFS v3.
- **3 Sculpted 3D Weapons**: 7-pellet Combat Shotgun (close-range knockback + instant barrel detonation), UAC Plasma Rifle (with a **3D diegetic glowing ammo bar** mounted on the rear receiver), and twin-pronged BFG-9000 Overdrive (4 m splash AoE).
- **4 Monster Archetypes**: Z-Sec Trooper (armored rifleman), weaving Hell Imp (fireball caster), Cyber-Pinky Charger (armored quadruped melee rusher with ivory tusks), and the Cyber-Hellknight Boss (with Boss HP bar & victory banner).
- **Interactive World**: Shootable chain-detonating explosive red fuel barrels, 64-particle 3D bouncing sparks/embers, camera screen shake, target-lock crosshair (amber when locked, red on hit), and 5-plane 3D Sutherland-Hodgman frustum clipping (Near/Left/Right/Top/Bottom) preventing VC4 `±2040` guard-band dropouts.

---

## 5. Unbreakable 4-Layer Remote Recoverability

REMOX guarantees that a heavy 3D game or rogue task can never jam remote SSH / REMO-NET recovery:

1. **Core 1 Priority Discipline**: `doom3-tl` runs at Priority 2 (`is_kernel = false`), round-robining fairly with `lan9514-rx` (Priority 2) while `usb-hid` stays Priority 0.
2. **Core 3 Independent `OS-3 NET-GUARD`** (`src/multikernel.zig`): Monitors `usb_eth.last_rx_worker_ms` independently from Core 3; if Core 1 RX stops beating for 4 s, Core 3 kills unprotected compute threads on Core 1 (`sched.killUnprotectedOnCore(1)`). If `lan9514-rx` stays dead across 3 consecutive 4 s windows (12 s), Core 3 halts so PL2 stops renewing the BCM2836 hardware watchdog and automatically reboots back onto Ethernet.
3. **Core 0 Bounded T&L Wait & Stack Canaries**: 32 KB thread stacks with 64-byte bottom canaries checked by The Judge on every tick (`src/sched.zig`), a 150 ms timeout on Core 1/2 T&L completion (`src/doom3.zig`), and Core 0 network deadman recovery (`net_mod.last_net_poll_ms`).
4. **PL2 Hardware Watchdog**: Un-maskable ARMv7 EL2 `CNTHP` FIQ (2.5 s) + BCM2836 PM hardware watchdog (15 s) guarantee automatic recovery even from hard faults.

---

## 6. Verified Real-Silicon Raspberry Pi 2 Model B Benchmarks

The table records earlier hardware runs. Current playbench runs use one warmup frame followed by the stated number of full frame intervals. Each interval includes network polling between completions. The reported 1% low is the reciprocal of the nearest-rank 99th-percentile interval. Compare runs using the same build, mode, assets and display timing.

Measured on a physical **Raspberry Pi 2 Model B** (Quad-Core Cortex-A7 @ 1.0 GHz, VideoCore IV 12-QPU @ 300 MHz, 4K30 LG CX OLED, `mt_qpu=1`):

| Scene / Asset Source | Resolution | Mode | Verified FPS | 1%-Low FPS | Core 1+2 T&L | 12-QPU GPU | Audio Quality |
| --- | --- | --- | ---: | ---: | ---: | ---: | --- |
| **Live 1080p60 Play: Mars City Hangar Photoreal `D3M5`** (`lvl=0`, auto-switched HDMI0 `1080p @ 60 Hz`, 254 `GL_REPEAT` textures + 39K `.lwo` props + ray-traced shadows) | `1280×720 → 1080p60 HVS` | 360f 60 Hz VSync live play | **51.5 FPS** | **29.6 FPS** | `6.62 ms` | `4.23 ms` | **CLEAN** (`148.5 MHz`) |
| **Live 1080p60 Play: Mars City Hangar Photoreal `D3M5`** (`lvl=0`, 2× integer scale to 1080p60) | `960×540 → 1080p60 HVS` | 360f 60 Hz VSync live play | **51.7 FPS** | **29.6 FPS** | `7.02 ms` | `2.72 ms` | **CLEAN** (`148.5 MHz`) |
| **Live 1080p60 Play: Mars City 2 Photoreal `D3M5`** (`lvl=2`, 104 areas + 16 live `.md5mesh` monsters + vertex-cached `.proc` T&L, full frame interval) | `1280×720 → 1080p60 HVS` | 360f 60 Hz VSync live play | **39.5 FPS** | **29.3 FPS** | `12.13 ms` | `7.36 ms` | **CLEAN** (`148.5 MHz`) |
| **Live 1080p60 Play: Mars City 2 Photoreal `D3M5`** (`lvl=2`, 2× integer scale to 1080p60) | `960×540 → 1080p60 HVS` | 360f 60 Hz VSync live play | **39.9 FPS** | **19.7 FPS** | `16.41 ms` | `3.45 ms` | **CLEAN** (`148.5 MHz`) |
| **Doom 3 Title Screen** (3D Mars + Official Logo + Bank Gothic + `d3theme.ogg`) | `1280×720 → 4K HVS` | Live interactive (HVS VSync) | **30.0 FPS** | **29.9 FPS** | Async C1 | 12-QPU | **CLEAN** (`underruns=0`) |
| **Real Gameplay: Mars City 2 Photoreal `D3M5`** (`lvl=2`, 254 real `128×128` `GL_REPEAT` textures + 44K `.lwo` props + ray-traced shadows) | `1280×720 → 4K HVS` | 360f real-gameplay timedemo | **81.4 FPS** | **34.9 FPS** (`drop30=0`) | `5.27 ms` | `3.40 ms` | Live mixed |
| **Real Gameplay: Mars City 2 Photoreal `D3M5`** (`lvl=2`, VSync-locked live play, 8 s combat) | `1280×720 → 4K HVS` | 240f VSync live play | **29.9 FPS** | **29.6 FPS** (`drop30=0`) | `8.45 ms` | `3.72 ms` | **CLEAN** (`underruns=0`) |
| **Real Gameplay: Tomiko Reactor (`d3dm1`) Photoreal `D3M5`** (`lvl=27`, 251 real `GL_REPEAT` textures + 22K `.lwo` props + ray-traced shadows) | `1280×720 → 4K HVS` | 360f real-gameplay timedemo | **47.9 FPS** | **22.7 FPS** | `14.46 ms` | `6.84 ms` | Live mixed |
| **Real Gameplay: Mars City 2 Invasion** (`lvl=2`, `D3M4` atlas, live AI + collision + weapons + HUD + audio + Core 2 idle-T&L) | `1280×720 → 4K HVS` | 360f real-gameplay timedemo | **82.0 FPS** | **31.5 FPS** (`drop30=0`) | `8.35 ms` | `3.72 ms` | Live mixed |
| **Real Gameplay: Mars City 2 Invasion** (`lvl=2`, live AI + collision + weapons + HUD + audio + Core 2 idle-T&L) | `1920×1080 → 4K HVS` | 360f real-gameplay timedemo | **69.6 FPS** | **31.4 FPS** (`drop30=0`) | `8.69 ms` | `7.60 ms` | Live mixed |
| **Real Gameplay: Mars City 2 Invasion** (`lvl=2`, VSync-locked live play, 8 s combat) | `1280×720 → 4K HVS` | 240f VSync live play | **29.9 FPS** | **29.6 FPS** (`drop30=0`) | `8.26 ms` | `3.84 ms` | **CLEAN** (`underruns=0`, `peak=19684`) |
| **Real Gameplay: Tomiko Reactor (`d3dm1`)** (`lvl=27`, VSync-locked live play) | `1280×720 → 4K HVS` | 240f VSync live play | **29.9 FPS** | **29.4 FPS** (`drop30=0`) | `3.34 ms` | `3.85 ms` | **CLEAN** (`underruns=0`) |
| **Real Gameplay: Hell (`hell1.proc`)** (`lvl=19`, live AI + collision + weapons + HUD + audio) | `1280×720 → 4K HVS` | 360f real-gameplay timedemo | **235.0 FPS** | **214.6 FPS** (`drop30=0`) | `0.80 ms` | `2.74 ms` | Live mixed |
| **Real Gameplay: Mars City 2 Invasion** (`lvl=2`, Native 4K UHD) | `3840×2160` True 1:1 4K | 120f real-gameplay timedemo | **11.3 FPS** | **7.4 FPS** | `10.98 ms` | `61.00 ms` | Live mixed |
| Mars City 2 Invasion flythrough (`mars_city2.proc`, 104 areas, `.md5mesh`) | `1280×720 → 4K HVS` | 600f uncapped flythrough | **113.1 FPS** | — | `8.75 ms` | `3.86 ms` | — |
| Mars City 2 Invasion flythrough (`mars_city2.proc`, 104 areas, `.md5mesh`) | `1920×1080 → 4K HVS` | 600f uncapped flythrough | **102.9 FPS** | — | `8.81 ms` | `7.67 ms` | — |

---

## 7. Photoreal `D3M5` Pipeline & Objective NVIDIA LDR-FLIP Verification

To close the perceptual gap against native OpenGL **Classic Doom 3 1.3.1** (`dhewm3 1.5.5` ARB2), REMOX adds the **`D3M5` Photoreal Level Pipeline** (`tools/doom3_hq_pack.py`, `src/v3d.zig:renderDirectTexturedBatched`, `src/doom3_service.zig`):

1. **Multi-Material VideoCore IV Hardware `GL_REPEAT` Batches (Up to 255 Unique Real Textures per Level)**: Parses all `6,477` `materials/*.mtr` shaders from the user's local `pak00*.pk4` archives, resolves each surface's true `diffusemap` + `specularmap` + additive `blend add` emissive glow, swizzles to 4 KB-aligned `128×128` VideoCore IV **T-Format BGRA32**, and preserves 100% original `.proc` UVs. At runtime, `svcMergeC2` performs an `O(N)` counting-sort by `mat_id` and `v3d.renderDirectTexturedBatched` emits per-material `OP_NV_SHADER_STATE` + `OP_VERTEX_ARRAY_PRIMS` (with per-batch vertex base pointers) zero-copy directly from the loaded `D3M5` buffer.
2. **Exact id Tech 4 Ray-Traced Shadow & Light Volume Baking**: Matches `tr_light.cpp` (`origin` = light volume box center with `light_radius` + `light_rotation`; `origin + light_center` = 3D emission point), samples real `lights/biground1.tga` / `lights/squarelight1.tga` 2D projection and `lights/squarelight1a.tga` 1D Z-falloff tables from `pak00*.pk4`, adaptively subdivides large triangles (`max_edge = 0.65 m`), and casts vectorized NumPy Möller-Trumbore shadow rays against all opaque `.proc` + `func_static` + `func_door` triangles at **0.00 ms runtime cost**.
3. **Real LightWave `LWO2` Static Map Props & Exact Hor+ 16:9 Projection**: Parses binary `.lwo` (`FORM`/`LWO2` `PNTS`/`POLS`/`VMAP`/`VMAD` `TXUV`) static props, crates, explosive barrels, and medkits directly into the level geometry, paired with exact `dhewm3` Hor+ 16:9 `g_fov 90` projection (`focal = h * 2/3`) and exact linear-clamped lighting (no fake ambient lift).

```sh
# Build photoreal D3M5 package (example: d3dm1 + Mars City 2) and install to REMOXFS v3
python3 tools/doom3_hq_pack.py --src /path/to/doom3/base --out-rpg /tmp/doom3-hq.rpg --levels 27,2
python3 tools/fs3.py --ip "$PI" put /tmp/doom3-hq.rpg usr/share/doom3-hq.rpg

# Lock Pi camera to any exact id Tech 4 `getviewpos` coordinate for pixel-locked FLIP verification:
ssh remox@remox.local "doom3 cam 27 -1132 396 -263.5 25 0 nohud"
```

### Official NVIDIA `flip-evaluator` (LDR-FLIP @ 67 PPD) — Native `dhewm3` OpenGL vs. Bare-Metal Pi 2B

Measured on lossless 24-bit framebuffer captures (`tools/remo.py screen --step 2`) from the physical Raspberry Pi 2B against native `dhewm3 1.5.5` OpenGL ARB2 (`r_customWidth 1280`, `r_customHeight 720`, `r_aspectRatio 1`, `g_fov 90`, `g_showHud 0`, `ui_showGun 0`):

| Scene / Level | Engine Revision | Mean LDR-FLIP (0 = identical) | Median LDR-FLIP | Ref Luma | Pi 2B Luma |
| --- | --- | ---: | ---: | ---: | ---: |
| Mars City 2 (initial baseline) | `D3M4` (18-tile atlas, unshadowed) | `0.7542` | `0.8345` | — | — |
| **Tomiko Reactor (`d3dm1`) — Spawn Hall** | **`D3M5` (251 `GL_REPEAT` + RT shadows + `LWO2`)** | **`0.0585`** | **`0.0338`** | `0.0211` | `0.0210` |
| **Tomiko Reactor (`d3dm1`) — Reactor View 2** | **`D3M5` (251 `GL_REPEAT` + RT shadows + `LWO2`)** | **`0.0628`** | **`0.0366`** | `0.0194` | `0.0221` |
| **Mars City 2 — UAC Main Lobby** | **`D3M5` (254 `GL_REPEAT` + RT shadows + `LWO2`)** | **`0.0802`** | **`0.0520`** | `0.0140` | `0.0272` |
| **3-Scene Multi-Level Average** | **`D3M5` Photoreal Bare-Metal** | **`0.0672`** (**11.2× better**) | **`0.0408`** | — | — |
