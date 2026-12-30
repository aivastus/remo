#!/usr/bin/env python3
"""Exercise the Pi 2 Hyp handoff in QEMU without an SD image or network."""
import argparse
from pathlib import Path
import re
import subprocess
import tempfile
import time

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("elf", type=Path, nargs="?", default=Path("zig-out/bin/kernel7.elf"))
args = parser.parse_args()
tools = Path(__file__).resolve().parent
symbols = {}
for row in subprocess.check_output(["arm-none-eabi-nm", args.elf], text=True).splitlines():
    fields = row.split()
    if len(fields) == 3:
        symbols[fields[2]] = int(fields[0], 16)

with tempfile.TemporaryDirectory() as tmp:
    work = Path(tmp)
    serial = work / "serial"
    kernel = work / "kernel"
    handoff = work / "handoff"
    subprocess.run(["arm-none-eabi-as", "-o", work / "boot.o", tools / "qemu-hyp.S"], check=True)
    subprocess.run(["arm-none-eabi-objcopy", "-O", "binary", work / "boot.o", handoff], check=True)
    subprocess.run(["arm-none-eabi-objcopy", "-O", "binary", args.elf, kernel], check=True)
    cmd = ["qemu-system-arm", "-M", "raspi2b", "-display", "none", "-serial", f"file:{serial}",
           "-monitor", "stdio", "-no-reboot", "-device", f"loader,file={kernel},addr=0x8000,force-raw=on",
           "-device", f"loader,file={handoff},addr=0x1000,force-raw=on"]
    for i in range(4):
        cmd.extend(["-device", f"loader,addr=0x1000,cpu-num={i}"])
    names = ["supervisor_mode", "quorum_rounds", "quorum_agree_count", "last_decision", "renewal_count"]
    query = "".join(f'xp /1wx 0x{symbols["foundation."+n]:x}\n' for n in names)
    # Read descriptors through the emulator monitor, independently of the
    # guest. Check the actual L3 permission fields after the REX smoke test.
    def page(table, pa, bank=0):
        return symbols["hyp_el2.s2_l3_" + table] + bank*4096 + ((pa >> 12) & 511)*8

    if symbols["__hyp_vault_start"] != 0x01000000 or symbols["__gollum_start"] != 0x011ff000:
        raise SystemExit("Foundation warm reload addresses changed")
    ftext_start = symbols["__foundation_text_start"]
    ftext_end = symbols["__foundation_text_end"]
    if ftext_end <= ftext_start or (ftext_end - ftext_start) > 32768:
        raise SystemExit(f"Unexpected .foundation_text bounds 0x{ftext_start:x}..0x{ftext_end:x}")
    image_end = symbols["__image_ro_end"]
    boundary_blocks = [symbols["__kernel_start"] >> 21, (symbols["__image_text_end"]-1) >> 21,
                       (image_end-1) >> 21]
    data_bank = boundary_blocks.index(image_end >> 21)
    ftext_bank = boundary_blocks.index(ftext_start >> 21)
    checks = {
        "code": (page("image", symbols["__kernel_start"]), 1, 0),
        "foundation_code": (page("image", ftext_start, ftext_bank), 0, 1),
        "data": (page("image", image_end, data_bank), 3, 1),
        "jit": (page("jit", symbols["__jit_begin"]), 1, 0),
        "app0_default_wx": (page("apps", 0x06000000), 3, 1),
        "gollum": (page("vault", symbols["__gollum_start"]), 1, 1),
        "watchdog": (page("peripherals", 0x3f100000), 1, 1),
        "sec_rng_fence": (page("periph_sec_pm", 0x3f104000), 1, 1),
        "sec_hvs_fence": (page("periph_sec_hvs", 0x3f400000), 1, 1),
        "c1_pv2_fence": (page("periph_c1_usb", 0x3f807000), 1, 1),
        "c1_usb_owner": (page("periph_c1_usb", 0x3f980000), 3, 1),
        "c23_usb_fence": (page("periph_c23_usb", 0x3f980000), 1, 1),
        "sec_v3d_fence": (page("periph_sec_v3d", 0x3fc00000), 1, 1),
        "hyp stack": (page("vault", symbols["__hyp_vault_start"]), 0, 1),
    }
    manifest = symbols["hyp_el2.hyp_manifest"]
    manifest_fields = [
        ("abi_version", 8),
        ("features", 12),
        ("vmid0", 24),
        ("vmid1", 28),
        ("vmid2", 32),
        ("vmid3", 36),
        ("resurrect_entry", 40),
        ("resurrect_latched", 44),
        ("vault_key_sealed", 56),
        ("vault_attest_count", 64),
    ]
    query += "".join(f"xp /1wx 0x{manifest + off:x}\n" for _, off in manifest_fields)
    query += "".join(f"xp /1gx 0x{addr:x}\n" for addr, _, _ in checks.values())
    with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as proc:
        try:
            end = time.monotonic() + 30
            while proc.poll() is None and time.monotonic() < end:
                if serial.exists() and any(s in serial.read_bytes() for s in (b"Entered REMO Desktop", b"Matrix recovery / install sys/services/desktop.rms")):
                    break
                time.sleep(0.25)
            if proc.poll() is None:
                time.sleep(2)
            early_exit = proc.poll() is not None
            result = proc.communicate((query+"quit\n").encode(), timeout=4)[0].decode(errors="replace")
            rc = proc.returncode
        finally:
            if proc.poll() is None:
                proc.kill()
    log = serial.read_text(errors="replace") if serial.exists() else ""
    print(log[-1600:])
    if "REMO-NET: disabled" not in log:
        raise SystemExit("Expected the default image to disable UDP control without a boot card")
    values = [int(x, 16) for x in re.findall(r"(?m)^[0-9a-f]+: (?:0x)?([0-9a-f]+)", result)]
    print(dict(zip(names, values)))
    if not all(token in log for token in ("mask=0x0F", "4/4 cores ONLINE", "fib(20)=6765")) or not any(
            s in log for s in ("Entered REMO Desktop", "Matrix recovery / install sys/services/desktop.rms")):
        if early_exit:
            print(f"QEMU exited early (rc={rc}); note: QEMU >= 11.2 is required for BCM2835 PM_WDOG timer emulation.")
        if result.strip():
            print(result[-800:])
        raise SystemExit("Hyp boot failed")
    expected_len = len(names) + len(manifest_fields) + len(checks)
    if len(values) != expected_len or values[0] != 0x1a or values[1] < 2 or values[2:4] != [4, 0] or values[4] < 2:
        raise SystemExit("PL2 progress check failed")
    mvals = dict(zip((k for k, _ in manifest_fields), values[len(names):len(names)+len(manifest_fields)]))
    print("manifest:", {k: hex(v) for k, v in mvals.items()})
    if (mvals["abi_version"] != 2 or mvals["features"] != 0xff or
            [mvals["vmid0"], mvals["vmid1"], mvals["vmid2"], mvals["vmid3"]] != [1, 2, 3, 4] or
            mvals["resurrect_entry"] != symbols["remox_core0_reincarnate"] or
            mvals["resurrect_latched"] != 1 or mvals["vault_key_sealed"] != 1 or mvals["vault_attest_count"] < 1):
        raise SystemExit(f"Foundation VaultManifest check failed: {mvals}")
    for (name, (_, ap, xn)), desc in zip(checks.items(), values[len(names)+len(manifest_fields):]):
        if desc & 3 != 3 or (desc >> 6) & 3 != ap or (desc >> 54) & 1 != xn:
            raise SystemExit(f"Unexpected {name} descriptor 0x{desc:016x}")
        print(f"{name} S2AP={ap} XN={xn}")
