#!/usr/bin/env python3
"""REMO-NET CLI — Discover, inspect, live-control, and hot-reload the bare-metal REMO OS over Ethernet."""

import argparse
import os
import socket
import struct
import sys
import time
import zlib

REMO_PORT = 7777
BEACON_PORT = 7778
MAGIC = b"REMO"
CHUNK_SIZE = 1360


def discover(timeout: float = 4.0) -> tuple[str, str]:
    """Listen for REMO UDP broadcast beacons or actively ping 10.0.0.255 / 255.255.255.255."""
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
    except OSError:
        pass
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    sock.bind(("", BEACON_PORT))
    sock.settimeout(0.5)

    # Also fire broadcast PINGs to port 7777 for instant discovery
    ping_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    ping_sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    ping_sock.settimeout(0.25)
    ping_pkt = MAGIC + struct.pack("<BHB", 0x01, 1, 0)

    deadline = time.time() + timeout
    while time.time() < deadline:
        for bcast in ("10.0.0.255", "255.255.255.255"):
            try:
                ping_sock.sendto(ping_pkt, (bcast, REMO_PORT))
            except OSError:
                pass
        try:
            data, (ip, _) = ping_sock.recvfrom(1024)
            if data.startswith(MAGIC) and len(data) >= 8 and data[4] == 0x81:
                return ip, data[8:].decode("utf-8", errors="replace")
        except socket.timeout:
            pass
        try:
            data, (ip, _) = sock.recvfrom(1024)
            if data.startswith(MAGIC) and len(data) >= 8 and data[4] == 0xB0:
                return ip, data[8:].decode("utf-8", errors="replace")
        except socket.timeout:
            pass

    raise RuntimeError("No REMO device found on local network (is Pi booted & Ethernet plugged in?)")


def send_cmd(ip: str, cmd: int, payload: bytes = b"", seq: int = 1, retries: int = 5, timeout: float = 0.25) -> bytes:
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(timeout)
    pkt = MAGIC + struct.pack("<BHB", cmd, seq & 0xFFFF, 0) + payload
    try:
        for _ in range(retries):
            sock.sendto(pkt, (ip, REMO_PORT))
            try:
                data, _ = sock.recvfrom(1500)
                if data.startswith(MAGIC) and len(data) >= 8:
                    return data
            except socket.timeout:
                continue
        raise TimeoutError(f"Timeout waiting for REMO reply from {ip} (cmd=0x{cmd:02X})")
    finally:
        sock.close()


def push_kernel(ip: str, image_path: str) -> None:
    data = open(image_path, "rb").read()
    total = len(data)
    crc = zlib.crc32(data) & 0xFFFF_FFFF
    print(f"Pushing {image_path} ({total / 1024:.1f} KB, CRC32=0x{crc:08X}) -> {ip}:{REMO_PORT}")

    t0 = time.time()
    # 1. UPLOAD_BEGIN
    resp = send_cmd(ip, 0x10, struct.pack("<II", total, crc), seq=1, retries=8, timeout=0.4)
    if resp[4] != 0x90:
        raise RuntimeError(f"UPLOAD_BEGIN rejected (reply=0x{resp[4]:02X})")

    # 2. Stream chunks with fast stop-and-wait ACK (zero packet loss)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(0.25)
    seq = 2
    offset = 0
    last_print = 0.0
    try:
        while offset < total:
            chunk = data[offset : offset + CHUNK_SIZE]
            pkt = MAGIC + struct.pack("<BHBI", 0x11, seq & 0xFFFF, 0, offset) + chunk
            acked = False
            for _ in range(12):
                sock.sendto(pkt, (ip, REMO_PORT))
                try:
                    r, _ = sock.recvfrom(256)
                    if r.startswith(MAGIC) and len(r) >= 12 and r[4] == 0x91:
                        ack_off = struct.unpack_from("<I", r, 8)[0]
                        if ack_off == offset:
                            acked = True
                            break
                except socket.timeout:
                    continue
            if not acked:
                raise TimeoutError(f"Chunk at offset {offset} failed after retries")
            offset += len(chunk)
            seq += 1
            now = time.time()
            if now - last_print > 0.15 or offset >= total:
                last_print = now
                pct = (offset * 100.0) / total
                rate = (offset / 1024.0) / max(now - t0, 0.001)
                print(f"\r  {offset / 1024:7.1f} / {total / 1024:.1f} KB ({pct:5.1f}%)  {rate:6.0f} KB/s", end="", flush=True)
    finally:
        sock.close()

    print()
    # 3. UPLOAD_EXEC (CRC32 verify + chainload!)
    resp = send_cmd(ip, 0x12, b"", seq=seq, retries=5, timeout=1.0)
    if resp[4] != 0x92:
        actual = struct.unpack_from("<I", resp, 8)[0] if len(resp) >= 12 else 0
        raise RuntimeError(f"CRC32 mismatch on Pi! expected=0x{crc:08X} actual=0x{actual:08X}")
    dt = time.time() - t0
    print(f"Verified & chainloading new OS live in {dt:.2f}s! 🎉")


def main() -> None:
    ap = argparse.ArgumentParser(description="REMO-NET bare-metal Raspberry Pi control & hot-reload tool")
    ap.add_argument("--ip", help="Target Pi IP (auto-discovers if omitted)")
    sub = ap.add_subparsers(dest="cmd", required=True)

    sub.add_parser("discover", help="Find REMO Pi on local Ethernet")
    sub.add_parser("status", help="Query live telemetry from running REMO OS")

    p_stage = sub.add_parser("stage", help="Jump live to Nexus 7 stage 1..18")
    p_stage.add_argument("num", type=int, choices=range(1, 19))

    p_mode = sub.add_parser("mode", help="Toggle aspect mode (4:3 or wide)")
    p_mode.add_argument("aspect", choices=["4:3", "wide"])

    p_hud = sub.add_parser("hud", help="Toggle top debug HUD (on or off)")
    p_hud.add_argument("state", choices=["on", "off"])

    p_pause = sub.add_parser("pause", help="Pause or resume playback")
    p_pause.add_argument("state", choices=["on", "off"])

    p_push = sub.add_parser("push", help="Hot-reload a new kernel.img live over Ethernet!")
    p_push.add_argument("image", nargs="?", default="zig-out/bin/kernel.img")

    args = ap.parse_args()

    if args.cmd == "discover":
        ip, info = discover()
        print(f"Found REMO at {ip}: {info}")
        return

    ip = args.ip
    if not ip:
        ip, _ = discover(timeout=3.5)

    if args.cmd == "status":
        r = send_cmd(ip, 0x01)
        print(f"[{ip}] {r[8:].decode('utf-8', errors='replace')}")
    elif args.cmd == "stage":
        send_cmd(ip, 0x02, bytes([args.num]))
        print(f"[{ip}] Jumped to stage {args.num}")
    elif args.cmd == "mode":
        wide = 1 if args.aspect == "wide" else 0
        send_cmd(ip, 0x03, bytes([0xFF, wide, 0xFF]))
        print(f"[{ip}] Aspect mode -> {args.aspect}")
    elif args.cmd == "hud":
        hud = 1 if args.state == "on" else 0
        send_cmd(ip, 0x03, bytes([hud, 0xFF, 0xFF]))
        print(f"[{ip}] HUD -> {args.state}")
    elif args.cmd == "pause":
        p = 1 if args.state == "on" else 0
        send_cmd(ip, 0x03, bytes([0xFF, 0xFF, p]))
        print(f"[{ip}] Pause -> {args.state}")
    elif args.cmd == "push":
        if not os.path.exists(args.image):
            sys.exit(f"File not found: {args.image}")
        push_kernel(ip, args.image)


if __name__ == "__main__":
    main()
