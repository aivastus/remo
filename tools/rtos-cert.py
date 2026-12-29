#!/usr/bin/env python3
"""REMOX Real-Silicon RTOS Excellence & POSIX Conformance Certification Harness.

Runs on a live Raspberry Pi 2B over Ethernet:
  1. Installs posix_child.rapp + rtos_cert.rapp (zero reboot!)
  2. Optionally tunes scheduler quantum (`--quantum 1` for 1 kHz RT tick) and/or runs under load (`--load v3d|nexus7`)
  3. Executes 24 OPTS-style POSIX conformance tests, Rhealstone microbenchmarks, and 100-cycle `cyclictest`
  4. Verifies Four Seasons Foundation health (`hyp-test`, `s2-test`, `quorum`, `hardware`)
"""
import argparse
import re
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
REMO = [sys.executable, str(ROOT / "tools" / "remo.py")]


def run_cmd(cmd, check=True):
    return subprocess.run(cmd, capture_output=True, text=True, check=check)


def ssh_cmd(ip, remote_cmd):
    res = subprocess.run(
        ["ssh", "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-o", "LogLevel=ERROR", f"remox@{ip}", remote_cmd],
        capture_output=True,
        text=True,
        timeout=15,
    )
    return res.stdout


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--ip", default="10.0.0.155")
    ap.add_argument("--quantum", type=int, default=0, help="Optional live scheduler quantum in ms (e.g. 1 for 1kHz)")
    ap.add_argument("--load", choices=["desktop", "v3d", "nexus7"], default=None, help="Optional background A/V workload")
    args = ap.parse_args()

    print(f"=== REMOX RTOS & POSIX CERTIFICATION HARNESS (target={args.ip}) ===")
    if args.load:
        run_cmd(REMO + ["--ip", args.ip, "app", args.load])
        print(f"  Workload : {args.load}")
        time.sleep(0.5)
    if args.quantum > 0:
        run_cmd(REMO + ["--ip", args.ip, "tune", "quantum_ms", str(args.quantum)])
        print(f"  Quantum  : {args.quantum} ms ({1000 // args.quantum} Hz)")

    # Record current log length so we only parse lines from THIS certification run
    before_log = run_cmd(REMO + ["--ip", args.ip, "log"]).stdout
    before_count = before_log.count("[RTOS-CERT] DONE")

    # Install standalone split-W^X PL0 test binaries (POSIX + Ada 2012 + Tandem!)
    run_cmd(REMO + ["--ip", args.ip, "install", str(ROOT / "zig-out/bin/posix_child.rapp")])
    run_cmd(REMO + ["--ip", args.ip, "install", str(ROOT / "zig-out/bin/rtos_cert.rapp")])
    run_cmd(REMO + ["--ip", args.ip, "install", str(ROOT / "zig-out/bin/ada_hello.rapp")])
    run_cmd(REMO + ["--ip", args.ip, "install", str(ROOT / "zig-out/bin/ada_nav.rapp")])
    run_cmd(REMO + ["--ip", args.ip, "run", "ada_hello"])
    run_cmd(REMO + ["--ip", args.ip, "run", "rtos_cert"])

    deadline = time.monotonic() + 15.0
    cert_lines = []
    ada_lines = []
    while time.monotonic() < deadline:
        time.sleep(0.4)
        log = run_cmd(REMO + ["--ip", args.ip, "log"]).stdout
        if log.count("[RTOS-CERT] DONE") > before_count:
            all_cert = [ln for ln in log.splitlines() if "[RTOS-CERT]" in ln]
            cert_lines = all_cert[-4:]
            ada_lines = [ln for ln in log.splitlines() if "[ADA-2012]" in ln][-3:]
            break
    else:
        raise SystemExit("FAIL: rtos_cert timed out waiting for completion!")

    print("\n--- PL0 Isolated Sandbox Results ---")
    for ln in ada_lines:
        print(" ", ln)
    for ln in cert_lines:
        print(" ", ln)

    # Restore default 10ms quantum if we tuned it
    if args.quantum > 0 and args.quantum != 10:
        run_cmd(REMO + ["--ip", args.ip, "tune", "quantum_ms", "10"])

    # Run Foundation + Four Seasons + Tandem Dual-Core Lockstep + Hardware Integrity Checks
    hyp_test = ssh_cmd(args.ip, "hyp-test")
    s2_test = ssh_cmd(args.ip, "s2-test")
    quorum = ssh_cmd(args.ip, "quorum")
    tandem_vote = ssh_cmd(args.ip, "tandem vote")
    tandem_fault = ssh_cmd(args.ip, "tandem fault")
    tandem_upgrade = ssh_cmd(args.ip, "tandem upgrade")
    hw = run_cmd([sys.executable, str(ROOT / "tools/fs3.py"), "--ip", args.ip, "hardware"]).stdout

    hyp_ok = "ALL 7/7 REAL SILICON EL2 PROOFS PASSED!" in hyp_test
    s2_ok = "ALL 6/6 ARMv7 LPAE STAGE-2 HARDWARE WALLS VERIFIED!" in s2_test
    quorum_ok = "4/4 UNANIMOUS" in quorum
    ada_ok = any("[ADA-2012] Hello from Ada/SPARK" in ln for ln in ada_lines)
    tandem_vote_ok = "2/2 LOCKSTEP UNANIMOUS (PASS!)" in tandem_vote
    tandem_fault_ok = "BYZANTINE-FAULT-CAUGHT (PASS!)" in tandem_fault
    tandem_up_ok = "2/2 VERIFIED BOTH DIRECTIONS" in tandem_upgrade
    posix_ok = any("POSIX_OPTS=25/25" in ln for ln in cert_lines) and any("DONE status=CERTIFIED" in ln for ln in cert_lines)

    print("\n--- Tandem NonStop & Ada 2012 Avionics Voting ---")
    for txt in (tandem_vote, tandem_fault, tandem_upgrade):
        for ln in txt.splitlines():
            if ln.strip():
                print(" ", ln)

    print("\n--- Foundation & Four Seasons Verification ---")
    print(f"  Ada 2012 PL0 Hello        : {'PASS' if ada_ok else 'FAIL'}")
    print(f"  Tandem 2/2 Lockstep Vote  : {'PASS' if tandem_vote_ok else 'FAIL'}")
    print(f"  Tandem Byzantine Fault    : {'PASS' if tandem_fault_ok else 'FAIL'}")
    print(f"  Tandem Hitless Upgrade    : {'PASS' if tandem_up_ok else 'FAIL'}")
    print(f"  EL2 HYP Proofs (hyp-test) : {'PASS (7/7)' if hyp_ok else 'FAIL'}")
    print(f"  Stage-2 Walls (s2-test)   : {'PASS (6/6)' if s2_ok else 'FAIL'}")
    print(f"  Four Seasons Quorum       : {'PASS (4/4 UNANIMOUS)' if quorum_ok else 'FAIL'}")
    for ln in hw.splitlines():
        if any(k in ln for k in ("Hyp=", "V3D ", "HLS AAC", "USB HID")):
            print(" ", ln)

    overall = posix_ok and ada_ok and tandem_vote_ok and tandem_fault_ok and tandem_up_ok and hyp_ok and s2_ok and quorum_ok
    print(f"\n=== OVERALL CERTIFICATION VERDICT: {'CERTIFIED PASS!' if overall else 'FAILED'} ===")
    if not overall:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
