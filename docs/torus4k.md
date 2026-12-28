# Pi 2 desktop and 4K calibration

The Pi 2 firmware starts with HDMI in CEA 16 for recovery. REMOX checks the board, ARM memory, EDID VIC 95, HDMI timing, HVS layer and measured frame period before using a native 3840 × 2160 startup console. The startup console uses zero margins on the full 3840 × 2160 plane before the disk mounts. The desktop and calibration share that same plane. The Pi 2 and LG CX tested here produced a 33,337 µs scan period with a 266.61 MHz pixel clock, 4000 total columns and 2222 total lines. This exceeds the board's reported 162 MHz limit. Other displays may reject it. The initial firmware signal and early fallback remain HD.

The Matrix temporarily raises the HDMI state-machine clock for this mode. It restores the divider on exit. The desktop uses one visible UHD surface and a separate cached canvas. The ARM cores draw vectors and use NEON for copies. HVS scans out the result. VC4 V3D handles the 3D surfaces. A 30 Hz output does not imply 30 full desktop repaints per second.

The high-priority USB input worker on Core 1 updates a small cursor patch. Ethernet receive runs separately on the same core. At 4K, drag a title bar to preview the new position. Release to place the window or press Escape to cancel. The compositor suspends full redraws during the drag and restores the previous outline from the cached canvas.

Check **Pelkkä haku** (Just Scan) on the TV at both 4K30 and 1080p60. The two signals can show different cropping. REMOX keeps independent margins for each. The 1080p demos use the HD profile even when launched from the 4K desktop.

The `hdmi-regs` command reports the advertised ALLM and refresh ranges from the first CTA extension. A zero range means no range was found. The experimental `freesync` control sends an SPD packet and applies a fixed vertical blanking adjustment. Its status reflects the sender only. There is no per-frame adaptive refresh controller.

## Install on REMOXFS v3

Use the [signed services guide](matrix-services.md) first. From the REMOX tree, set PI to the board address. The torus application is a separate PL0 program. It requests display timing and supplies the instrumentation. The signed scenes service supplies live geometry.

```sh
python3 tools/fs3.py --ip "$PI" put zig-out/bin/torus4k.rapp bin/torus4k.rapp
python3 tools/fs3.py --ip "$PI" put zig-out/bin/rgb4k.rapp bin/rgb4k.rapp
python3 tools/remo.py --ip "$PI" app torus4k-live
python3 tools/remo.py --ip "$PI" hdmi-regs
python3 tools/remo.py --ip "$PI" app desktop
python3 tools/remo.py --ip "$PI" app testcard
```

## Live torus

Run `app torus4k-live` for 30 Hz or add `--timing rb31` for the experimental 31 Hz timing. Press Space to pause or continue, or use `pause on` and `pause off` from the CLI. Escape or `app desktop` returns to the configured desktop. The separate `app torus4k` still renders four quadrants and retains its HD preview.

The live renderer uses two native 3840 × 2160 pages. VC4 updates a 1920 × 1920 square containing every moving pixel at 1:1, with a 15,360-byte stride. No scaling or full-frame CPU copy is required. Core 1 projects shared vertices and sorts indices while the GPU shades the previous pose. The Matrix confirms that the HVS frame and scanout address have changed before recycling the old page. It builds the instrument panel one line per refresh and copies the completed panel to each hidden page. The live path leaves HLS preview capture idle.

Compare the changes in `vbl` (hardware scans) and `flips` (confirmed page changes) in `status` during continuous playback. They matched over 1,639 refreshes at 30 Hz on the test Pi 2. These counters measure the source. They cannot detect processing inside a TV.

## RGB pages and continuous sweep

Run `app rgb4k` to hold the first page at 3840 × 2160 and 30 Hz. The [disk program](../apps/rgb4k.zig) fills all 8,294,400 pixels without a border, cursor or overlay. Each click or key press turns one page.

| Action | Keyboard | Mouse |
| --- | --- | --- |
| Next page | Right, Down, Page Down or Space | Left click |
| Previous page | Left, Up or Page Up | Right click |
| First page | Home | |
| Desktop | Escape | |

The counter runs down each column, then across to the next column. The first pixel of the next page follows the preceding page’s bottom-right pixel. Each pixel is `((page * 3840 + x) * 2160 + y) mod 16777216`, with page, x and y counted from zero. The first page starts at `#000000` and (0,2) is `#000002`. The CLI uses one-based page numbers. For example, `stage 2` selects the second page.

| CLI | (0,0) | (3839,2159) |
| --- | --- | --- |
| `stage 1` | `#000000` | `#7E8FFF` |
| `stage 2` | `#7E9000` | `#FD1FFF` |
| `stage 3` | `#FD2000` | `#7BAFFF` |
| `stage 4` | `#7BB000` | `#FA3FFF` |

On page three, (87,495) is white and (87,496) is black. The sequence continues through the rest of the page. Stepping back once from page one puts white in the bottom-right corner.

The app sleeps between requests. The display service accepts one row at a time from the owning process. Only after all 2160 rows arrive does it switch to the hidden buffer and verify the HVS address. Page changes keep the HDMI timing and the same process.

Run `app rgb4k-scroll` for the continuous test. Space pauses or continues and Home holds the origin. Here the app submits a 7,768-column strip and exits. A 46,464-byte pitch includes the repeated section needed for horizontal scanout across the wrap. HVS advances by 32 columns per refresh. The TV can apply its own colour processing. Use `zig test src/rgb_pattern.zig -O ReleaseSafe` to check the full sequence, page boundaries and input mapping.

## TV Calib

TV Calib displays a green two-pixel frame on black. Both pixels lie inside the selected rectangle. The 4K desktop starts with the frame hidden. Press **F8** to show or hide a single-pixel test frame without changing your margins. Changing live margins shows this preview. Setting all four to zero brings up the full-raster edge test instead. While it is visible, tap **Up / Down** to move the bottom line or **Shift + Up / Down** to move the top line. Each press moves the line one physical pixel in the arrow direction. The center readout shows the preview offsets. These keyboard adjustments affect only the test frame. They leave the window layout and saved profile alone. Use **Out 1** or **In 1** on one row, or use **All edges** to adjust the four sides together. Tab selects a row. Minus moves outward, plus moves inward. Check the actual television because framebuffer captures precede any TV cropping. Use capture step 1 or 2 to see every edge. Larger sampling steps can miss thin lines entirely.

Press **F9** on the 4K desktop to test the full raster independently of margins. Read the first visible one-pixel white dash on each side. The number beside each dash is its distance in pixels from that physical edge. Zero indicates the very first or last row or column. A visible but uneven dash counts as visible for cropping. Use the separate F8 preview to judge uniformity. F9 or Escape closes the edge test. Neither test writes the saved profile.

In TV Calib, Save and Exit or Escape writes the four pixel margins in left, right, top, bottom order to `sys/display/3840x2160.cfg` or `sys/display/1920x1080.cfg`. Profiles apply after the volume mounts. The network command `cal L R T B` previews a change in memory. Selecting `app desktop-hd` switches to HD, and `app desktop` requests the normal desktop again. The optional `app torus4k-test --timing rb31` runs a timed trial and leaves the startup timing unchanged.
