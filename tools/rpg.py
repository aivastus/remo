#!/usr/bin/env python3
"""Build and inspect indexed REMOX Packages. All offsets are little endian."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from itertools import islice
import lzma
import os
from pathlib import Path
import struct
import tempfile
import zlib

MAGIC = b"RMXRPG01"
HEADER = struct.Struct("<8sIIIIQQI20x")
FILE = struct.Struct("<112sQII")
CHUNK = struct.Struct("<QIIII")
BLOCK = 256 * 1024
MAX_FILES, MAX_CHUNKS = 4096, 65536


def check(ok, message):
    if not ok:
        raise ValueError(message)


def name_bytes(name):
    raw = name.encode("utf-8")
    check(0 < len(raw) < 112 and not any(c < 32 for c in raw)
          and "\\" not in name and not set(name.split("/")) & {"", ".", ".."},
          f"Invalid package path {name!r}")
    return raw


def sources(root, extras, exclude):
    check(root.is_dir(), f"Missing asset directory {root}")
    items = {}
    for p in root.rglob("*"):
        rel = p.relative_to(root)
        if rel.parts[0] in exclude:
            continue
        check(not p.is_symlink(), f"Refusing symlink {p}")
        if p.is_file():
            items[rel.as_posix()] = p
    for extra in extras:
        name, sep, path = extra.partition("=")
        check(sep and name not in items and Path(path).is_file(), f"Invalid extra {extra}")
        items[name] = Path(path)
    return dict(sorted(items.items()))


def compress(data):
    packed = lzma.compress(data, format=lzma.FORMAT_XZ, check=lzma.CHECK_CRC32,
                           filters=[{"id": lzma.FILTER_LZMA2, "preset": 3, "dict_size": BLOCK}])
    return packed if len(packed) < len(data) else data, len(data), zlib.crc32(data)


def blocks(items):
    for path in items.values():
        with path.open("rb") as f:
            while data := f.read(BLOCK):
                yield data


def pack(items, dest, jobs):
    check(0 < len(items) <= MAX_FILES, "Invalid file count")
    entries = bytearray()
    nchunks = total = 0
    for name, path in items.items():
        size = path.stat().st_size
        count = (size + BLOCK - 1) // BLOCK
        entries += FILE.pack(name_bytes(name), size, nchunks, count)
        total += size
        nchunks += count
    check(nchunks <= MAX_CHUNKS and 1 <= jobs <= 32, "Too many chunks or invalid jobs")
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=dest.parent, delete=False) as out:
        tmp = Path(out.name)
    try:
        with tmp.open("wb") as out, ThreadPoolExecutor(jobs) as pool:
            out.seek(HEADER.size + len(entries) + nchunks * CHUNK.size)
            stream = blocks(items)
            n = 0
            while batch := list(islice(stream, jobs * 4)):
                for stored, length, crc in pool.map(compress, batch):
                    entries += CHUNK.pack(out.tell(), len(stored), length, zlib.crc32(stored), crc)
                    out.write(stored)
                    n += 1
                if n % 512 < jobs * 4 or n == nchunks:
                    print(f"{n}/{nchunks} chunks, {out.tell():,} bytes", flush=True)
            check(n == nchunks, "Inputs changed during build")
            header = HEADER.pack(MAGIC, BLOCK, len(items), n, zlib.crc32(entries), total, out.tell(), 0)
            out.seek(0)
            out.write(header[:40] + struct.pack("<I", zlib.crc32(header[:40])) + header[44:])
            out.write(entries)
            out.flush()
            os.fsync(out.fileno())
        with tmp.open("rb") as f:
            index(f)
        os.replace(tmp, dest)
    finally:
        tmp.unlink(missing_ok=True)


def index(f):
    f.seek(0)
    header = f.read(HEADER.size)
    check(len(header) == HEADER.size, "Truncated RPG header")
    magic, block, nf, nc, crc, total, size, hcrc = HEADER.unpack(header)
    check(magic == MAGIC and block == BLOCK and 0 < nf <= MAX_FILES and nc <= MAX_CHUNKS
          and hcrc == zlib.crc32(header[:40]) and not any(header[44:]), "Invalid RPG header")
    check(size == os.fstat(f.fileno()).st_size, "RPG size mismatch")
    length = nf * FILE.size + nc * CHUNK.size
    data = f.read(length)
    check(len(data) == length and zlib.crc32(data) == crc, "Invalid RPG index")
    entries = {}
    next_chunk = logical = 0
    offset = f.tell()
    for i in range(nf):
        raw, n, first, count = FILE.unpack_from(data, i * FILE.size)
        name = raw.rstrip(b"\0").decode()
        name_bytes(name)
        check(name not in entries and first == next_chunk and count == (n + BLOCK - 1) // BLOCK
              and first + count <= nc, f"Bad entry {name}")
        chunks = []
        for j in range(count):
            record = CHUNK.unpack_from(data, nf * FILE.size + (first + j) * CHUNK.size)
            pos, stored, unpacked, _, _ = record
            check(pos == offset and 0 < stored <= unpacked == min(BLOCK, n - j * BLOCK),
                  f"Bad chunk {first+j}")
            offset += stored
            chunks.append(record)
        entries[name] = (n, chunks)
        logical += n
        next_chunk += count
    check(offset == size and logical == total and next_chunk == nc, "RPG totals mismatch")
    return entries


def decode(f, chunk):
    pos, stored, length, wire_crc, crc = chunk
    f.seek(pos)
    data = f.read(stored)
    check(len(data) == stored and zlib.crc32(data) == wire_crc, f"Stored CRC mismatch at {pos}")
    if stored < length:
        d = lzma.LZMADecompressor(format=lzma.FORMAT_XZ, memlimit=2 << 20)
        data = d.decompress(data, max_length=length + 1)
        check(d.eof and not d.unused_data and d.check == lzma.CHECK_CRC32, f"Bad XZ stream at {pos}")
    check(len(data) == length and zlib.crc32(data) == crc, f"Decoded CRC mismatch at {pos}")
    return data


def verify(f, entries, items=None):
    if items is not None:
        check(entries.keys() == items.keys(), "Source file list mismatch")
    for name, (size, chunks) in entries.items():
        src = items[name].open("rb") if items is not None else None
        try:
            for chunk in chunks:
                data = decode(f, chunk)
                if src:
                    check(src.read(len(data)) == data, f"Source mismatch in {name}")
            if src:
                check(not src.read(1), f"Source longer than {name}")
        finally:
            if src:
                src.close()
    print(f"Verified {len(entries)} files, {sum(e[0] for e in entries.values()):,} bytes")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd", required=True)
    for cmd in ("pack", "verify", "list", "get"):
        p = sub.add_parser(cmd)
        p.add_argument("archive", type=Path)
        if cmd in ("pack", "verify"):
            p.add_argument("--root", type=Path, required=cmd == "pack")
            p.add_argument("--add", action="append", default=[], metavar="NAME=FILE")
            p.add_argument("--exclude", action="append", default=[], metavar="TOP_LEVEL_NAME")
        if cmd == "pack":
            p.add_argument("-j", type=int, default=min(8, os.cpu_count() or 1))
        if cmd == "get":
            p.add_argument("name")
            p.add_argument("output", type=Path)
    args = parser.parse_args()
    items = sources(args.root, args.add, args.exclude) if getattr(args, "root", None) else None
    if args.cmd == "pack":
        check(not args.archive.resolve().is_relative_to(args.root.resolve()), "Write outside source tree")
        pack(items, args.archive, args.j)
        return
    with args.archive.open("rb") as f:
        entries = index(f)
        if args.cmd == "verify":
            verify(f, entries, items)
        elif args.cmd == "list":
            for name, (size, _) in entries.items():
                print(f"{size:12d} {name}")
        elif args.cmd == "get":
            _, chunks = entries[args.name]
            with args.output.open("xb") as out:
                for chunk in chunks:
                    out.write(decode(f, chunk))


if __name__ == "__main__":
    main()
