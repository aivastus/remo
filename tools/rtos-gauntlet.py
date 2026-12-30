#!/usr/bin/env python3
"""REMOX Real-Time Operating System Qualification & Benchmark Report Runner.

Executes four standard open-source RTOS evaluation suites on physical Raspberry Pi 2B
hardware (BCM2836 Quad-Core ARMv7-A Cortex-A7 @ 1000 MHz, PL2 HYP Stage-2 active):
  1. Eclipse Thread-Metric (7 standardized kernel service workloads, 30s normalized)
  2. rt-tests Torture Suite (cyclictest 500 Hz PRIO 0, pi_stress, hackbench)
  3. Microkernel Cycle-Accurate Profile (ARMv7 PMU PMCCNTR + PL2 HVC + -CNTP_TVAL IRQ)
  4. RT-Bench / TACLeBench Multi-Core WCET Interference Analysis (L2/DRAM contention)
"""
import argparse
import datetime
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
    return subprocess.run(
        [
            "ssh",
            "-o", "StrictHostKeyChecking=yes",
            "-o", "BatchMode=yes",
            "-o", "LogLevel=ERROR",
            f"remox@{ip}",
            remote_cmd,
        ],
        capture_output=True,
        text=True,
        check=True, timeout=20,
    ).stdout


def parse_kv(line: str) -> dict[str, str]:
    return dict(re.findall(r"([a-zA-Z0-9_]+)=([^\s]+)", line))


def current_run(log, timestamp):
    """Discard earlier reports, including any remaining after ring-buffer wrap."""
    _, marker, tail = log.partition(f"[GAUNTLET-START] t={timestamp}\n")
    if not marker or "[GAUNTLET-START]" in tail:
        raise ValueError("Missing or superseded run marker")
    result = {}
    for ln in tail.splitlines():
        match = re.search(r"\[GAUNTLET-[A-Z0-9]+\]", ln)
        if match:
            name = match.group()
            if name in result:
                raise ValueError(f"Duplicate report {name}")
            result[name] = ln
    return result


def timing_passes(cyc, wcet, hw, limit_us):
    """Require a full 500 Hz sample, a contending worker and both IRQ clocks."""
    try:
        percentiles = [int(cyc[k]) for k in ("min_us", "p50_us", "p99_us", "p999_us", "max_us")]
        return (cyc["valid"] == "1" and int(cyc["n"]) == 1000 and int(cyc["hz"]) == 500
                and cyc["core"] == "2" and cyc["prio"] == "0"
                and sorted(percentiles) == percentiles and 0 <= percentiles[0] <= int(cyc["avg_us"]) <= percentiles[-1] <= limit_us
                and int(wcet["frames"]) == 300 and int(wcet["misses"]) == 0
                and 0 < int(wcet["iso_wcet_us"]) <= 2000 and 0 < int(wcet["load_wcet_us"]) <= 2000
                and int(wcet["thrash_mb"]) > 0 and int(hw["timer_hz"]) > 0
                and all(int(hw[f"irq_c{i}_samples"]) > 0 and
                        0 <= int(hw[f"irq_c{i}_min_ns"]) <= int(hw[f"irq_c{i}_avg_ns"]) <= int(hw[f"irq_c{i}_max_ns"])
                        for i in (1, 2)))
    except (ValueError, KeyError):
        return False


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--ip", default="10.0.0.155")
    ap.add_argument("--load", choices=["desktop", "v3d", "nexus7"], default=None)
    ap.add_argument("--max-wakeup-us", type=int, default=1999,
                    help="Largest acceptable wakeup delay, below the 2000 us period")
    args = ap.parse_args()
    if not 0 <= args.max_wakeup_us < 2000:
        ap.error("--max-wakeup-us must be in 0..1999")

    profile = f"CONCURRENT_{args.load.upper()}" if args.load else "BASELINE_4K30_DESKTOP"
    ts = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    if args.load:
        run_cmd(REMO + ["--ip", args.ip, "app", args.load])
        time.sleep(0.6)

    # Reset steady-state hardware IRQ & PI-boost counters so boot artifacts are excluded
    reset = ssh_cmd(args.ip, "gauntlet-hw reset")
    marker = re.search(r"\[GAUNTLET-HW\] counters reset t=(\d+)", reset)
    if not marker:
        raise SystemExit("Hardware counters did not reset, check firmware and SSH access")

    run_cmd(REMO + ["--ip", args.ip, "install", str(ROOT / "zig-out/bin/gauntlet_worker.rapp")])
    run_cmd(REMO + ["--ip", args.ip, "install", str(ROOT / "zig-out/bin/rtos_gauntlet.rapp")])
    run_cmd(REMO + ["--ip", args.ip, "run", "rtos_gauntlet"])

    deadline = time.monotonic() + 35.0
    glines: dict[str, str] = {}
    while time.monotonic() < deadline:
        time.sleep(0.5)
        log = run_cmd(REMO + ["--ip", args.ip, "log"]).stdout
        glines = current_run(log, marker.group(1))
        if "[GAUNTLET-DONE]" in glines:
            break
    else:
        raise SystemExit(f"ERROR: rtos_gauntlet exceeded 35s timeout under profile={profile}")

    hw_line = ssh_cmd(args.ip, "gauntlet-hw").strip()
    sel4 = parse_kv(glines.get("[GAUNTLET-SEL4]", ""))
    tm = parse_kv(glines.get("[GAUNTLET-TM]", ""))
    cyc = parse_kv(glines.get("[GAUNTLET-CYCLIC]", ""))
    rtt = parse_kv(glines.get("[GAUNTLET-RTTESTS]", ""))
    wcet = parse_kv(glines.get("[GAUNTLET-WCET]", ""))
    hw = parse_kv(hw_line)

    mhz = int(sel4.get("cpu_mhz", hw.get("cpu_mhz", "1000")))
    pi_boosts = int(hw.get("pi_boosts", "0"))
    cyc_max = int(cyc.get("max_us", "999999"))
    misses = int(wcet.get("misses", "999"))
    ratio = int(wcet.get("ratio_x100", "100")) / 100.0
    done_ok = "ALL_4_SUITES_PASSED" in glines.get("[GAUNTLET-DONE]", "")

    sep = "=" * 86
    thin = "-" * 86
    print(sep)
    print("  REMOX RTOS ENGINEERING QUALIFICATION REPORT  (DOC-ID: RMX-QA-RTOS-004)")
    print(sep)
    print(f"  Timestamp (UTC)   : {ts}")
    print(f"  Target Hardware   : Raspberry Pi 2B (BCM2836 Quad-Core ARMv7-A Cortex-A7 @ {mhz} MHz)")
    print(f"  Isolation Posture : ARMv7 PL2 HYP Stage-2 Split-W^X + Per-App MMU Domains (Four Seasons)")
    print(f"  Workload Profile  : {profile}")
    print(f"  Clock Sources     : ARMv7 PMU PMCCNTR (1 ns), BCM2835 System Timer (1 us), CNTP (calibrated)")
    print(thin)

    print("  SECTION 1: ECLIPSE THREAD-METRIC KERNEL SERVICE THROUGHPUT (30s NORMALIZED)")
    print(f"    {'Workload':<34} {'30s Score (ops)':>16} {'Rate (ops/s)':>16} {'Status':>10}")
    print(f"    {'-'*34} {'-'*16} {'-'*16} {'-'*10}")
    tm_rows = [
        ("TM-1 Cooperative Scheduling", int(tm.get("coop_30s", 0))),
        ("TM-2 Preemptive Scheduling", int(tm.get("preempt_30s", 0))),
        ("TM-3/4 Interrupt Preemption", int(tm.get("irq_preempt_30s", 0))),
        ("TM-5 Message Processing (Pulse)", int(tm.get("msg_30s", 0))),
        ("TM-6 Synchronization (PI-Mutex)", int(tm.get("sync_30s", 0))),
        ("TM-7 Fixed-Block Pool Alloc/Free", int(tm.get("mem_30s", 0))),
    ]
    for name, val in tm_rows:
        print(f"    {name:<34} {val:>16,} {val // 30:>16,} {'PASS' if val > 0 else 'FAIL':>10}")

    print(thin)
    print("  SECTION 2: RT-TESTS DETERMINISM & PRIORITY INHERITANCE SUITE")
    print(
        f"    cyclictest (n={cyc.get('n')}, 500 Hz, PRIO 0, Core {cyc.get('core', '2')} [Isolated RT Core]):"
    )
    print(
        f"      Min={cyc.get('min_us')} us | P50={cyc.get('p50_us')} us | Avg={cyc.get('avg_us')} us | "
        f"P99={cyc.get('p99_us')} us | P99.9={cyc.get('p999_us')} us | Max={cyc_max} us"
    )
    print(f"      Wakeup budget={args.max_wakeup_us} us, one period=2000 us")
    print(
        f"    pi_stress (Mars Pathfinder, Core 2, Low=2/Med=1/High=0):"
    )
    print(
        f"      Inversions Resolved={rtt.get('pi_rounds')} | Avg={rtt.get('pi_avg_us')} us | "
        f"Max={rtt.get('pi_max_us')} us | Hardware PI Boosts={pi_boosts}"
    )
    print(
        f"    hackbench (4x PL0 Domains across Cores 1 & 2):"
    )
    print(
        f"      Delivered={rtt.get('hackbench_msgs')} pulses | Elapsed={rtt.get('hackbench_us')} us | "
        f"Throughput={int(rtt.get('hackbench_mps', 0)):,} msg/s"
    )

    print(thin)
    print(f"  SECTION 3: CYCLE-ACCURATE MICROKERNEL & INTERRUPT PROFILE (PMCCNTR @ {mhz} MHz)")
    print(f"    {'Primitive / Boundary':<42} {'Cycles':>10} {'Latency (ns)':>14} {'Notes':>14}")
    print(f"    {'-'*42} {'-'*10} {'-'*14} {'-'*14}")
    sel4_rows = [
        ("Null Syscall Trap (PL0 -> PL1 SVC #0)", int(sel4.get("svc_cyc", 0)), "getpid()"),
        ("Hypervisor Trap (PL1 -> PL2 HVC)", int(hw.get("hvc_cyc", 0)), "Foundation"),
        ("PI-Mutex Lock + Unlock", int(sel4.get("pimtx_cyc", 0)), "uncontended"),
        ("Kernel-Mediated IPC (QNX Pulse)", int(sel4.get("pulse_cyc", 0)), "send+read RTT"),
        ("Context Switch (sched_yield)", int(sel4.get("yield_cyc", 0)), "PL0->PL1->PL0"),
        ("Coherent Cross-Core SHM (1-way / RTT)", int(sel4.get("xcore_oneway_cyc", 0)), f"RTT={sel4.get('xcore_rtt_cyc')}c"),
    ]
    for name, cyc_v, note in sel4_rows:
        ns_v = (cyc_v * 1000) // mhz
        print(f"    {name:<42} {cyc_v:>10,} {ns_v:>14,} {note:>14}")
    print(
        f"    Silicon Timer IRQ Latency (-CNTP_TVAL hardware countdown, 0 ns = sub-1-tick):"
    )
    print(
        f"      Core 2 (Isolated RT, n={hw.get('irq_c2_samples')}): "
        f"Min={hw.get('irq_c2_min_ns')} ns | Avg={hw.get('irq_c2_avg_ns')} ns | Max={hw.get('irq_c2_max_ns')} ns"
    )
    print(
        f"      Core 1 (USB/LAN/V3D, n={hw.get('irq_c1_samples')}): "
        f"Min={hw.get('irq_c1_min_ns')} ns | Avg={hw.get('irq_c1_avg_ns')} ns | Max={hw.get('irq_c1_max_ns')} ns"
    )

    print(thin)
    print("  SECTION 4: RT-BENCH / TACLEBENCH MULTI-CORE WCET INTERFERENCE ANALYSIS")
    print(f"    Workload   : 300 frames (12x12 Q16 MatMul + 64-tap FIR + 4 KiB CRC32), 20-frame warmup")
    print(f"    Isolated   : Avg={wcet.get('iso_avg_us')} us | Observed max={wcet.get('iso_wcet_us')} us | Rate={int(wcet.get('fps', 0)):,} frames/s")
    print(f"    Contended  : Avg={wcet.get('load_avg_us')} us | Observed max={wcet.get('load_wcet_us')} us | Peer Bus Load={wcet.get('thrash_mb')} MiB L2/DRAM")
    print(f"    Result     : Interference Ratio={ratio:.2f}x | Hard Deadline Misses (2000 us)={misses}/300")

    pi_ok = (pi_boosts >= 15)
    timing_ok = timing_passes(cyc, wcet, hw, args.max_wakeup_us)
    throughput_ok = all(value > 0 for _, value in tm_rows)
    overall = done_ok and pi_ok and timing_ok and throughput_ok
    print(sep)
    print(
        f"  QUALIFICATION VERDICT ({profile}): "
        f"{'PASS (ALL ACCEPTANCE CRITERIA MET)' if overall else 'FAIL (SEE CRITERIA)'}"
    )
    print(f"    [Criteria: suites_ok={done_ok}, real_pi_boosts={pi_boosts}>=15, timing_ok={timing_ok}, wakeup_limit_us={args.max_wakeup_us}, throughput_ok={throughput_ok}]")
    print(sep)
    if not overall:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
