#!/usr/bin/env python3
"""REMOXFS v3 migration and streaming client for a specific REMO-NET board."""
import argparse
import os
from pathlib import Path
import re
import secrets
import subprocess
import socket
import struct
import time
import zlib

from remo import MAGIC, REMO_PORT

MIGRATE, BEGIN, DATA, FLUSH, FINISH, STAT, CANCEL, SNAPS, READ, HEALTH, GOLLUM, SCRUB, HARDWARE = range(0x40, 0x4d)
RECORD = 256 * 1024
FRAGMENT = 1400
BITMAP = ((RECORD + FRAGMENT - 1) // FRAGMENT + 7) // 8
PROGRESS = struct.Struct("<QI")


class Board:
    def __init__(self, ip):
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.connect((ip, REMO_PORT))
        self.seq = secrets.randbits(16)

    def call(self, cmd, payload=b"", timeout=0.4, attempts=8):
        self.seq = (self.seq + 1) & 0xffff
        header = MAGIC + struct.pack("<BHB", cmd, self.seq, 0)
        expected = MAGIC + struct.pack("<BH", cmd | 0x80, self.seq)
        for _ in range(attempts):
            self.sock.send(header + payload)
            until = time.monotonic() + timeout
            while (left := until - time.monotonic()) > 0:
                self.sock.settimeout(left)
                try:
                    r = self.sock.recv(1500)
                except socket.timeout:
                    break
                if len(r) >= 8 and r[:7] == expected:
                    if r[7]:
                        raise RuntimeError(r[8:].decode(errors="replace"))
                    return r[8:]
        raise TimeoutError(f"No response to command 0x{cmd:02x}")

    def stat(self, name):
        return PROGRESS.unpack(self.call(STAT, name))

    def samples_match(self, name, f, size):
        for off in ([0] if size <= 1024 else [0, size // 2, size-1024]):
            f.seek(off)
            block = f.read(1024)
            if self.call(READ, struct.pack("<QH", off, len(block)) + name) != block:
                return False
        return True

    def upload(self, path, name, rate):
        token = secrets.randbelow(0xffffffff) + 1
        with path.open("rb") as f:
            size = os.fstat(f.fileno()).st_size
            crc = 0
            while data := f.read(4 << 20):
                crc = zlib.crc32(data, crc)
            print(f"{path} -> /{name.decode()} {size:,} bytes CRC32={crc:08x}", flush=True)
            try:
                # PRGs end in their own CRC, so distinct descriptors can have
                # identical size and whole-file CRC. Compare the bytes as well.
                if self.stat(name) == (size, crc) and self.samples_match(name, f, size):
                    print("Already installed, sample reads match")
                    return
            except RuntimeError as err:
                if str(err) != "NotFound":
                    raise
            progress = self.call(BEGIN, struct.pack("<IQI", token, size, crc) + name)
            off, want = PROGRESS.unpack(progress)
            if off > size:
                raise RuntimeError("Invalid resume offset")
            f.seek(0)
            prefix = 0
            while f.tell() < off:
                block = f.read(min(off - f.tell(), 4 << 20))
                if not block:
                    raise RuntimeError("Source truncated")
                prefix = zlib.crc32(block, prefix)
            if prefix != want:
                raise RuntimeError("Resume CRC differs from source")
            print(f"Starting at {off:,}", flush=True)
            start, t0, last = off, time.monotonic(), 0
            wire = MAGIC + struct.pack("<BHB", DATA, 0, 0)
            while off < size:
                raw = f.read(min(RECORD, size-off))
                if not raw:
                    raise RuntimeError("Source truncated")
                base = struct.pack("<IQ", token, off)
                packets = [wire + base + struct.pack("<H", i//FRAGMENT) + raw[i:i+FRAGMENT]
                           for i in range(0, len(raw), FRAGMENT)]
                todo = list(range(len(packets)))
                expected = zlib.crc32(raw)
                for attempt in range(24):
                    t = time.monotonic()
                    for i, j in enumerate(todo):
                        if i % 4 == 0:
                            delay = t + i * FRAGMENT / rate - time.monotonic()
                            if delay > 0:
                                time.sleep(delay)
                        self.sock.send(packets[j])
                    try:
                        reply = self.call(FLUSH, base + struct.pack("<I", expected), timeout=0.25, attempts=24)
                    except RuntimeError as err:
                        if str(err) not in ("BadCRC", "DataIO"):
                            raise
                        todo = list(range(len(packets)))
                        continue
                    if len(reply) == PROGRESS.size:
                        new, check = PROGRESS.unpack(reply)
                        prefix = zlib.crc32(raw, prefix)
                        if new != off + len(raw) or check != prefix:
                            raise RuntimeError(f"CRC or position mismatch at {off}")
                        off = new
                        break
                    if len(reply) != BITMAP:
                        raise RuntimeError("Bad receipt")
                    todo = [i for i in range(len(packets)) if not reply[i//8] & (1 << (i%8))]
                else:
                    raise TimeoutError(f"Excessive losses at {off}")
                now = time.monotonic()
                if now-last >= 10 or off == size:
                    speed = (off-start)/(now-t0)
                    print(f"{off:,}/{size:,} ({100*off/size:.2f}%) {speed/1e6:.2f} MB/s, "
                          f"remaining {(size-off)/speed/60:.1f} min, last retries={attempt}", flush=True)
                    last = now
            try:
                self.call(FINISH, struct.pack("<I", token), timeout=2)
            except (RuntimeError, TimeoutError):
                if self.stat(name) != (size, crc):
                    raise
            if self.stat(name) != (size, crc):
                raise RuntimeError("Catalog mismatch")
            if not self.samples_match(name, f, size):
                raise RuntimeError("Readback differs after commit")
            print("Committed. Verified full transfer CRC and first/middle/last reads.", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ip", required=True)
    sub = parser.add_subparsers(dest="cmd", required=True)
    sub.add_parser("health")
    sub.add_parser("hardware")
    sub.add_parser("scrub", help="Verify current files and snapshots on the desktop")
    trace = sub.add_parser("gollum")
    trace.add_argument("--core", type=int, choices=range(4))
    trace.add_argument("--elf", type=Path, help="Local kernel ELF matching the running image")
    sub.add_parser("snapshots")
    sub.add_parser("migrate").add_argument("--txg", required=True, type=int)
    sub.add_parser("stat").add_argument("name")
    cancel = sub.add_parser("cancel")
    cancel.add_argument("name")
    cancel.add_argument("crc", type=lambda s: int(s,16))
    put = sub.add_parser("put")
    put.add_argument("file", type=Path)
    put.add_argument("name")
    put.add_argument("--rate", type=int, default=5_000_000, help="UDP pacing in bytes/s")
    args = parser.parse_args()
    client = Board(args.ip)
    if args.cmd == "migrate":
        print(client.call(MIGRATE,b"MIGRATE3"+struct.pack("<Q",args.txg),timeout=45,attempts=1).decode())
    elif args.cmd == "hardware":
        print(client.call(HARDWARE).decode())
    elif args.cmd == "health":
        print(client.call(HEALTH).decode())
    elif args.cmd == "scrub":
        report = client.call(SCRUB, bytes([1]))
        while report.startswith(b"SCANNING "):
            print(report.decode().strip(), flush=True)
            time.sleep(3)
            report = client.call(SCRUB, bytes([0]))
        if not report.startswith(b"OK "):
            raise RuntimeError(report.decode().strip())
        print(report.decode().strip())
    elif args.cmd == "gollum":
        report = client.call(GOLLUM, b"" if args.core is None else bytes([args.core])).decode()
        print(report, end="", flush=True)
        if args.elf:
            pcs = list(dict.fromkeys(re.findall(r"^  t=\d+us PC=(0x[0-9A-Fa-f]+)", report, re.M)))
            if pcs:
                subprocess.run(["arm-none-eabi-addr2line", "-a", "-f", "-e", str(args.elf), *pcs], check=True)
    elif args.cmd == "snapshots":
        print(client.call(SNAPS).decode())
    elif args.cmd == "stat":
        n, crc = client.stat(args.name.encode())
        print(f"{n} bytes CRC32={crc:08x}")
    elif args.cmd == "cancel":
        client.call(CANCEL,struct.pack("<I",args.crc)+args.name.encode())
    else:
        if not 100_000 <= args.rate <= 12_000_000:
            parser.error("Use a rate between 100,000 and 12,000,000 bytes/s")
        client.upload(args.file, args.name.strip("/").encode(), args.rate)


if __name__ == "__main__":
    main()
