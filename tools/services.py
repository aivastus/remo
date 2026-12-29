#!/usr/bin/env python3
"""Build and install local, signed ARMv7 Matrix services. Private keys stay on the host."""
import argparse
import os
from pathlib import Path
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
KEY = ROOT / ".remox" / "service-key.pem"
NAMES = ("quickjs", "nexus7", "tvcal", "desktop", "scenes", "quake", "doom3")
BLOCK = 2 << 20
BASE = 224 << 20
HEADER = struct.Struct("<8s6I")


def openssl(*args):
    return subprocess.check_output(["openssl", *args])


def public_key():
    KEY.parent.mkdir(mode=0o700, exist_ok=True)
    if not KEY.exists():
        # Two simultaneous builds must agree on one key. Only publish
        # complete files and never replace an existing signing identity.
        with tempfile.TemporaryDirectory(dir=KEY.parent) as tmp:
            candidate = Path(tmp) / "key"
            openssl("genpkey", "-algorithm", "Ed25519", "-out", candidate)
            candidate.chmod(0o600)
            try:
                os.link(candidate, KEY)
            except FileExistsError:
                pass
    if KEY.stat().st_mode & 0o077:
        raise PermissionError("Service key requires owner-only permissions")
    der = openssl("pkey", "-in", KEY, "-pubout", "-outform", "DER")
    if len(der) != 44 or der[:12].hex() != "302a300506032b6570032100":
        raise ValueError("Expected an Ed25519 service key")
    return der[-32:]


def bank(role, segment):
    if role < 2:
        return BASE + (2*segment + role)*BLOCK
    if role == 5:
        return (512 << 20) + segment*BLOCK
    if role == 6:
        return (552 << 20) + segment*BLOCK
    return (336 << 20) + ((role - 2)*3 + segment)*BLOCK


def package(elf, name, pub):
    if public_key() != pub.read_bytes():
        raise ValueError("Signing key changed during build")
    role = NAMES.index(name)
    raw = elf.read_bytes()
    if raw[:6] != b"\x7fELF\1\1" or struct.unpack_from("<HH", raw, 16) != (2, 40):
        raise ValueError("Expected ELF32 ARM executable")
    table = struct.unpack_from("<I", raw, 32)[0]
    size, count, strings = struct.unpack_from("<HHH", raw, 46)
    entries = [struct.unpack_from("<10I", raw, table + n*size) for n in range(count)]
    start, length = entries[strings][4:6]
    names = raw[start:start+length]
    segments = {}
    for offset, kind, flags, addr, pos, n, *_ in entries:
        if not flags & 2 or not n:
            continue
        label = names[offset:].split(b"\0")[0].decode()
        if label not in (".text", ".rodata", ".data", ".bss") or label in segments:
            raise ValueError(f"Unexpected allocated section {label}")
        segments[label] = (addr, n, b"" if kind == 8 else raw[pos:pos+n])
    parts = []
    for i, label in enumerate((".text", ".rodata", ".data")):
        base = bank(role, i)
        addr, n, content = segments.get(label, (base, 0, b""))
        if addr != base or len(content) != n or n > BLOCK or (i < 2 and n == 0):
            raise ValueError(f"Invalid {label} at {addr:#x} size {n}")
        parts.append(content)
    bss, length, _ = segments.get(".bss", (base + n, 0, None))
    mem = bss + length - base
    max_ws = (8 if role == 1 else 4 if role == 5 else 2) << 20
    if not n <= mem <= max_ws or bss < base + n:
        raise ValueError("Invalid service workspace")
    if struct.unpack_from("<I", raw, 24)[0] != bank(role, 1):
        raise ValueError("Entry table moved")
    data = HEADER.pack(b"RMXSVC01", 1, role, *map(len, parts), mem) + b"".join(parts)
    with tempfile.TemporaryDirectory() as work:
        message = Path(work)/"image"
        message.write_bytes(data)
        signature = openssl("pkeyutl", "-sign", "-rawin", "-inkey", KEY, "-in", message)
    if len(signature) != 64:
        raise ValueError("Invalid Ed25519 signature")
    return data + signature


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd", required=True)
    sub.add_parser("public").add_argument("out", type=Path)
    p = sub.add_parser("sign")
    p.add_argument("name", choices=NAMES)
    for k in ("elf", "pub", "out"):
        p.add_argument(k, type=Path)
    p = sub.add_parser("install")
    p.add_argument("--ip", required=True)
    p.add_argument("--bin", type=Path, default=ROOT/"zig-out/bin")
    p.add_argument("--only", choices=NAMES)
    args = parser.parse_args()
    if args.cmd == "public":
        args.out.write_bytes(public_key())
    elif args.cmd == "sign":
        args.out.write_bytes(package(args.elf, args.name, args.pub))
    else:
        from fs3 import Board
        client = Board(args.ip)
        for name in ([args.only] if args.only else NAMES):
            client.upload(args.bin/f"{name}.rms", f"sys/services/{name}.rms".encode(), 5_000_000)


if __name__ == "__main__":
    main()
