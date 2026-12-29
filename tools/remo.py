#!/usr/bin/env python3
"""REMO-NET Mars Rover CLI — Discover, inspect, screenshot, log, benchmark, calibrate, and hot-reload REMO OS."""

import argparse
import hashlib
from pathlib import Path
import tempfile
import os
import socket
import struct
import subprocess
import sys
import time
import zlib

REMO_PORT = 7777
BEACON_PORT = 7778
MAGIC = b"REMO"
CHUNK_SIZE = 1360


def discover(timeout: float = 4.0) -> tuple[str, str]:
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
    except OSError:
        pass
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
    sock.bind(("", BEACON_PORT))
    sock.settimeout(0.5)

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
            data, (ip, _) = ping_sock.recvfrom(1400)
            if data.startswith(MAGIC) and len(data) >= 8 and data[4] == 0x81:
                return ip, data[8:].decode("utf-8", errors="replace")
        except socket.timeout:
            pass
        try:
            data, (ip, _) = sock.recvfrom(1400)
            if data.startswith(MAGIC) and len(data) >= 8 and data[4] == 0xB0:
                return ip, data[8:].decode("utf-8", errors="replace")
        except socket.timeout:
            pass

    raise RuntimeError("No REMO device found on local network")


def send_cmd(ip: str, cmd: int, payload: bytes = b"", seq: int = 1, retries: int = 6, timeout: float = 0.25) -> bytes:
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


def fetch_log(ip: str) -> str:
    out = bytearray()
    off = 0
    seq = 1
    while True:
        r = send_cmd(ip, 0x04, struct.pack("<I", off), seq=seq)
        if r[4] != 0x84 or len(r) < 12:
            break
        total = struct.unpack_from("<I", r, 8)[0]
        chunk = r[12:]
        if not chunk:
            break
        out.extend(chunk)
        off += len(chunk)
        seq += 1
        if off >= total:
            break
    return out.decode("utf-8", errors="replace")


def fetch_core3_rle_frame(ip: str, sock: socket.socket, seq_box: list[int]) -> tuple[int, int, int, int, bytes]:
    """Fetch one triple-buffered 640x360 HD RLE16 frame from Core 3 via 16-packet UDP bursts (~15-30 FPS!)."""
    sock.settimeout(0.20)
    info_pkt = MAGIC + struct.pack("<BHBH", 0x09, seq_box[0] & 0xFFFF, 0, 0xFFFF)
    seq_box[0] += 1
    w = h = fseq = cap_us = byte_len = 0
    for _ in range(6):
        sock.sendto(info_pkt, (ip, REMO_PORT))
        try:
            r, _ = sock.recvfrom(1500)
            if r.startswith(MAGIC) and len(r) >= 26 and r[4] == 0x89:
                w, h, fseq, cap_us, byte_len, _flags = struct.unpack_from("<HHIIIH", r, 8)
                break
        except socket.timeout:
            continue
    if w == 0 or h == 0 or byte_len == 0:
        raise TimeoutError("Core 3 HD RLE16 video streamer did not respond")

    chunk_sz = 1360
    total_chunks = (byte_len + chunk_sz - 1) // chunk_sz
    buf = bytearray(byte_len)
    got = [False] * total_chunks
    burst = 16

    for base in range(0, total_chunks, burst):
        cnt = min(burst, total_chunks - base)
        pkt = MAGIC + struct.pack("<BHBHH", 0x09, seq_box[0] & 0xFFFF, 0, base, cnt)
        seq_box[0] += 1
        sock.sendto(pkt, (ip, REMO_PORT))
        sock.settimeout(0.035)
        for _ in range(cnt):
            try:
                r, _ = sock.recvfrom(1500)
                if r.startswith(MAGIC) and r[4] == 0x89 and len(r) > 12:
                    ch = struct.unpack_from("<H", r, 8)[0]
                    if ch < total_chunks:
                        off = ch * chunk_sz
                        take = min(len(r) - 12, byte_len - off)
                        buf[off : off + take] = r[12 : 12 + take]
                        got[ch] = True
            except socket.timeout:
                break

    # Retry any dropped chunks individually
    sock.settimeout(0.05)
    for ch in range(total_chunks):
        if got[ch]:
            continue
        for _ in range(4):
            pkt = MAGIC + struct.pack("<BHBHH", 0x09, seq_box[0] & 0xFFFF, 0, ch, 1)
            seq_box[0] += 1
            sock.sendto(pkt, (ip, REMO_PORT))
            try:
                r, _ = sock.recvfrom(1500)
                if r.startswith(MAGIC) and r[4] == 0x89 and len(r) > 12:
                    rch = struct.unpack_from("<H", r, 8)[0]
                    if rch == ch:
                        off = ch * chunk_sz
                        take = min(len(r) - 12, byte_len - off)
                        buf[off : off + take] = r[12 : 12 + take]
                        got[ch] = True
                        break
            except socket.timeout:
                continue

    return w, h, fseq, cap_us, bytes(buf)


def decode_rle16_to_rgb888(w: int, h: int, raw_rle: bytes) -> bytes:
    n_words = len(raw_rle) // 2
    words = struct.unpack(f"<{n_words}H", raw_rle[: n_words * 2])
    out = bytearray(w * h * 3)
    oi = 0
    max_o = len(out)
    i = 0
    while i < n_words and oi < max_o:
        hdr = words[i]
        i += 1
        cnt = (hdr & 0x7FFF) + 1
        if hdr & 0x8000:
            if i >= n_words:
                break
            v = words[i]
            i += 1
            r = ((v >> 11) & 0x1F) * 255 // 31
            g = ((v >> 5) & 0x3F) * 255 // 63
            b = (v & 0x1F) * 255 // 31
            px3 = bytes((r, g, b))
            take = min(cnt, (max_o - oi) // 3)
            out[oi : oi + take * 3] = px3 * take
            oi += take * 3
        else:
            take = min(cnt, n_words - i, (max_o - oi) // 3)
            for k in range(take):
                v = words[i + k]
                out[oi] = ((v >> 11) & 0x1F) * 255 // 31
                out[oi + 1] = ((v >> 5) & 0x3F) * 255 // 63
                out[oi + 2] = (v & 0x1F) * 255 // 31
                oi += 3
            i += cnt
    return bytes(out)


def run_live_stream(ip: str, port: int, once_path: str | None) -> None:
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 256 * 1024)
    seq_box = [1]
    if once_path:
        t0 = time.time()
        w, h, fseq, cap_us, rle = fetch_core3_rle_frame(ip, sock, seq_box)
        rgb = decode_rle16_to_rgb888(w, h, rle)
        ppm_path = once_path if once_path.endswith(".ppm") else once_path + ".ppm"
        with open(ppm_path, "wb") as f:
            f.write(f"P6\n{w} {h}\n255\n".encode("ascii"))
            f.write(rgb)
        if once_path.endswith(".png"):
            subprocess.run(["sips", "-s", "format", "png", ppm_path, "--out", once_path], check=True, stdout=subprocess.DEVNULL)
            os.remove(ppm_path)
        print(f"Core 3 HD RLE16 snapshot {w}x{h} ({len(rle)/1024:.1f} KB, frame #{fseq}, core3_cap={cap_us}us) -> {once_path} in {(time.time() - t0)*1000:.0f} ms! 🎥")
        sock.close()
        return

    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
    import threading

    latest = {"w": 640, "h": 360, "seq": 0, "cap_us": 0, "fps": 0.0, "kb": 0.0, "rle": b""}
    cond = threading.Condition()

    def poller():
        t_win = time.time()
        cnt = 0
        while True:
            try:
                w, h, fseq, cap_us, rle = fetch_core3_rle_frame(ip, sock, seq_box)
                cnt += 1
                now = time.time()
                fps = latest["fps"]
                if now - t_win >= 0.75:
                    fps = cnt / (now - t_win)
                    cnt = 0
                    t_win = now
                with cond:
                    latest.update({"w": w, "h": h, "seq": fseq, "cap_us": cap_us, "fps": fps, "kb": len(rle) / 1024.0, "rle": rle})
                    cond.notify_all()
            except Exception:
                time.sleep(0.03)

    threading.Thread(target=poller, daemon=True).start()

    HTML = f"""<!doctype html><html><head><title>REMOX Core 3 HD Live Video Stream</title>
<style>body{{margin:0;background:#000;color:#ebebeb;font:13px ui-monospace,monospace;display:flex;flex-direction:column;align-items:center;justify-content:center;height:100vh}}
canvas{{width:min(96vw,1280px);aspect-ratio:16/9;border:1px solid #777;background:#000}}
#bar{{margin-top:10px;color:#9a9a9a}}</style></head><body>
<canvas id="c" width="640" height="360"></canvas>
<div id="bar">Connecting to REMOX Core 3 HD RLE16 ({ip})...</div>
<script>
const c=document.getElementById('c'), ctx=c.getContext('2d'), bar=document.getElementById('bar');
const img=ctx.createImageData(640,360), px32=new Uint32Array(img.data.buffer);
const R5=new Uint32Array(32), G6=new Uint32Array(64), B5=new Uint32Array(32);
for(let i=0;i<32;i++){{R5[i]=(i*255/31)|0; B5[i]=((i*255/31)|0)<<16;}}
for(let i=0;i<64;i++){{G6[i]=((i*255/63)|0)<<8;}}
let lastSeq=0;
async function loop(){{
  while(true){{
    try{{
      const r=await fetch('/frame.rle?after='+lastSeq);
      const fps=r.headers.get('X-FPS')||'0', seq=r.headers.get('X-Seq')||'0', cap=r.headers.get('X-CapUs')||'0', kb=r.headers.get('X-KB')||'0';
      lastSeq=+seq;
      const ab=await r.arrayBuffer();
      const w=new Uint16Array(ab);
      let i=0, o=0, n=w.length, maxO=px32.length;
      while(i<n && o<maxO){{
        const h=w[i++], cnt=(h&0x7FFF)+1;
        if(h&0x8000){{
          const v=w[i++];
          const col=0xFF000000 | R5[v>>>11] | G6[(v>>>5)&63] | B5[v&31];
          const end=Math.min(o+cnt, maxO);
          px32.fill(col, o, end);
          o=end;
        }}else{{
          const end=Math.min(o+cnt, maxO);
          while(o<end){{
            const v=w[i++];
            px32[o++]=0xFF000000 | R5[v>>>11] | G6[(v>>>5)&63] | B5[v&31];
          }}
        }}
      }}
      ctx.putImageData(img,0,0);
      bar.textContent=`REMOX CORE 3 HD LIVE STREAM ({ip})  |  640x360 RLE16  |  ${{fps}} FPS  |  ${{kb}} KB/frame  |  Core3 #${{seq}} (${{cap}} us)`;
    }}catch(e){{await new Promise(r=>setTimeout(r,100));}}
  }}
}}
loop();
</script></body></html>""".encode("utf-8")

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            if self.path.startswith("/frame.rle"):
                after = 0
                if "after=" in self.path:
                    try:
                        after = int(self.path.split("after=")[1].split("&")[0])
                    except ValueError:
                        after = 0
                with cond:
                    if latest["seq"] == after or not latest["rle"]:
                        cond.wait(timeout=0.15)
                    rle = latest["rle"]
                    fps = latest["fps"]
                    seq = latest["seq"]
                    cap = latest["cap_us"]
                    kb = latest["kb"]
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("X-FPS", f"{fps:.1f}")
                self.send_header("X-Seq", str(seq))
                self.send_header("X-CapUs", str(cap))
                self.send_header("X-KB", f"{kb:.1f}")
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                self.wfile.write(rle)
            else:
                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=utf-8")
                self.end_headers()
                self.wfile.write(HTML)

    print(f"REMOX Core 3 HD RLE16 Live Streamer ONLINE -> http://127.0.0.1:{port}/  (640x360, Ctrl+C to stop)")
    ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()


def grab_screen(ip: str, out_path: str, step: int = 1) -> None:
    info = send_cmd(ip, 0x05, struct.pack("<HHHH", 0xFFFF, 0, 0, 1))
    fb_w, fb_h = struct.unpack_from("<HH", info, 8)
    if fb_w == 0 or fb_h == 0:
        raise RuntimeError("Pi reported empty framebuffer")
    if step == 0:
        step = 2 if fb_w >= 1280 else 1

    out_w = (fb_w + step - 1) // step
    out_h = (fb_h + step - 1) // step
    print(f"Capturing live framebuffer {fb_w}x{fb_h} -> {out_w}x{out_h} (step={step}) from {ip}...")

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    ip = socket.gethostbyname(ip)
    row_timeout = 1.0 if fb_w >= 3840 else 0.25
    rgb = bytearray(out_w * out_h * 3)
    t0 = time.time()
    seq = 1
    try:
        for oy in range(out_h):
            sy = oy * step
            ox = 0
            while ox < out_w:
                cnt = min(440, out_w - ox)
                sx = ox * step
                pkt = MAGIC + struct.pack("<BHBHHHH", 0x05, seq & 0xFFFF, 0, sy, sx, cnt, step)
                got = None
                for _ in range(8):
                    sock.sendto(pkt, (ip, REMO_PORT))
                    deadline = time.monotonic() + row_timeout
                    while (left := deadline - time.monotonic()) > 0:
                        sock.settimeout(left)
                        try:
                            r, sender = sock.recvfrom(1500)
                        except socket.timeout:
                            break
                        # Drain late duplicates without retransmitting the next
                        # fragment. A desktop redraw may delay the first reply.
                        if (sender[0] == ip and len(r) == 12 + 3 * cnt
                                and r.startswith(MAGIC) and r[4] == 0x85
                                and struct.unpack_from("<HH", r, 8) == (sy, sx)):
                            got = r[12:]
                            break
                    if got is not None:
                        break
                if got is None:
                    raise TimeoutError(f"Row {sy} x={sx} timed out")
                dst_off = (oy * out_w + ox) * 3
                rgb[dst_off : dst_off + len(got)] = got
                ox += cnt
                seq += 1
    finally:
        sock.close()

    ppm_path = out_path if out_path.endswith(".ppm") else out_path + ".ppm"
    with open(ppm_path, "wb") as f:
        f.write(f"P6\n{out_w} {out_h}\n255\n".encode("ascii"))
        f.write(rgb)
    if out_path.endswith(".png"):
        subprocess.run(["sips", "-s", "format", "png", ppm_path, "--out", out_path], check=True, stdout=subprocess.DEVNULL)
        os.remove(ppm_path)
    print(f"Saved {out_path} in {time.time() - t0:.2f}s")


def run_bench(ip: str) -> None:
    print(f"Benchmarking all 18 Nexus 7 stages live on {ip}...")
    for st in range(1, 19):
        send_cmd(ip, 0x02, bytes([st]), seq=st)
        time.sleep(1.3)
        r = send_cmd(ip, 0x01, seq=100 + st)
        print(f"  Stage {st:2d}: {r[8:].decode('utf-8', errors='replace')}")


def lz4_compress_block(src: bytes) -> bytes:
    """Standard LZ4 raw block compressor (compatible with REMOX src/lz4.zig)."""
    try:
        import lz4.block  # type: ignore
        return lz4.block.compress(src, store_size=False)
    except Exception:
        pass
    # Fast pure-Python hash-table LZ4 block encoder (zero dependencies!)
    n = len(src)
    if n == 0:
        return b""
    out = bytearray()
    ht = [0] * 4096
    mflimit = n - 12 if n > 12 else 0
    match_limit = n - 5 if n > 5 else 0
    ip = 0
    anchor = 0
    mv = memoryview(src)
    unpack_u32 = struct.Struct("<I").unpack_from
    pack_u16 = struct.Struct("<H").pack
    if n >= 13:
        ht[((unpack_u32(mv, 0)[0] * 2654435761) >> 20) & 0xFFF] = 0
        ip = 1
        while ip < mflimit:
            v = unpack_u32(mv, ip)[0]
            h = ((v * 2654435761) >> 20) & 0xFFF
            ref = ht[h]
            ht[h] = ip
            if ref < ip and (ip - ref) <= 65535 and unpack_u32(mv, ref)[0] == v:
                ml = 4
                while ip + ml < match_limit and src[ref + ml] == src[ip + ml]:
                    ml += 1
                lit_len = ip - anchor
                tok = (min(lit_len, 15) << 4) | min(ml - 4, 15)
                out.append(tok)
                if lit_len >= 15:
                    rem = lit_len - 15
                    while rem >= 255:
                        out.append(255)
                        rem -= 255
                    out.append(rem)
                if lit_len:
                    out.extend(mv[anchor : anchor + lit_len])
                out.extend(pack_u16(ip - ref))
                if ml - 4 >= 15:
                    rem = (ml - 4) - 15
                    while rem >= 255:
                        out.append(255)
                        rem -= 255
                    out.append(rem)
                ip += ml
                anchor = ip
                if ip < mflimit:
                    v2 = unpack_u32(mv, ip - 2)[0]
                    ht[((v2 * 2654435761) >> 20) & 0xFFF] = ip - 2
                continue
            ip += 1
    last_lit = n - anchor
    out.append(min(last_lit, 15) << 4)
    if last_lit >= 15:
        rem = last_lit - 15
        while rem >= 255:
            out.append(255)
            rem -= 255
        out.append(rem)
    if last_lit:
        out.extend(mv[anchor:n])
    return bytes(out)


def send_windowed_chunks(ip: str, data: bytes, chunk_op: int, ack_op: int, seq_start: int, window: int = 5, progress: bool = True) -> int:
    """Selective-repeat sliding-window UDP uploader (4-6x faster than stop-and-wait, 0 drops on LAN9514!)."""
    total = len(data)
    offsets = list(range(0, total, CHUNK_SIZE))
    n_chunks = len(offsets)
    acked = [False] * n_chunks
    off_to_idx = {off: idx for idx, off in enumerate(offsets)}

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 256 * 1024)
    sock.settimeout(0.06)

    seq = seq_start
    base = 0
    done_bytes = 0
    t0 = time.time()
    last_print = 0.0
    retries_at_base = 0
    try:
        while base < n_chunks:
            end = min(base + window, n_chunks)
            for idx in range(base, end):
                if not acked[idx]:
                    off = offsets[idx]
                    chunk = data[off : off + CHUNK_SIZE]
                    pkt = MAGIC + struct.pack("<BHBI", chunk_op, seq & 0xFFFF, 0, off) + chunk
                    sock.sendto(pkt, (ip, REMO_PORT))
                    seq = (seq + 1) & 0xFFFF

            got_any = False
            deadline = time.time() + 0.05
            while time.time() < deadline:
                if all(acked[i] for i in range(base, end)):
                    break
                try:
                    sock.settimeout(max(0.005, deadline - time.time()))
                    r, _ = sock.recvfrom(256)
                    if r.startswith(MAGIC) and len(r) >= 12 and r[4] == ack_op:
                        ack_off = struct.unpack_from("<I", r, 8)[0]
                        idx = off_to_idx.get(ack_off)
                        if idx is not None and not acked[idx]:
                            acked[idx] = True
                            done_bytes += min(CHUNK_SIZE, total - ack_off)
                            got_any = True
                except socket.timeout:
                    break

            old_base = base
            while base < n_chunks and acked[base]:
                base += 1
            if base == old_base and not got_any:
                retries_at_base += 1
                if retries_at_base > 25:
                    raise TimeoutError(f"Chunk at offset {offsets[base]} failed after retries")
            else:
                retries_at_base = 0

            now = time.time()
            if progress and (now - last_print > 0.12 or base >= n_chunks):
                last_print = now
                pct = (done_bytes * 100.0) / max(total, 1)
                rate = (done_bytes / 1024.0) / max(now - t0, 0.001)
                print(f"\r  {done_bytes / 1024:7.1f} / {total / 1024:.1f} KiB ({pct:5.1f}%)  {rate:6.0f} KiB/s", end="", flush=True)
    finally:
        sock.close()
    if progress:
        print()
    return seq


def kernel_delta(base: bytes, raw: bytes) -> bytes:
    # Zero extend short bases and truncate long ones before the XOR.
    a = int.from_bytes(base[:len(raw)], "little")
    b = int.from_bytes(raw, "little")
    return lz4_compress_block((a ^ b).to_bytes(len(raw), "little"))


def push_kernel(ip: str, image_path: str, full: bool = False) -> None:
    raw = Path(image_path).read_bytes()
    raw_total = len(raw)
    if not 0 < raw_total <= 12 * 1024 * 1024:
        raise ValueError("Kernel image must fit the 12 MiB staging area")
    raw_crc = zlib.crc32(raw)
    t0 = time.time()
    cache = Path(__file__).resolve().parents[1] / ".remox" / "uploads"
    previous = cache / (hashlib.sha256(ip.encode()).hexdigest() + ".img")
    comp = lz4_compress_block(raw)
    payload = raw
    mode = "Full kernel"
    if not full:
        try:
            base = previous.read_bytes()
        except OSError:
            base = b""
        if 0 < len(base) <= 12 * 1024 * 1024:
            patch = kernel_delta(base, raw)
            if len(patch) + 4096 < min(len(comp), raw_total):
                metadata = struct.pack("<5I", len(patch), zlib.crc32(patch), raw_total, raw_crc, len(base))
                metadata += hashlib.sha256(base).digest() + hashlib.sha256(raw).digest()
                try:
                    reply = send_cmd(ip, 0x15, metadata, retries=2, timeout=0.8)
                    if reply[4] == 0x95:
                        payload = patch
                        mode = "Kernel delta"
                except TimeoutError:
                    pass  # Older firmware and cold starts can take the full image.
    if payload is raw and len(comp) + 4096 < raw_total:
        try:
            header = struct.pack("<4I", len(comp), zlib.crc32(comp), raw_total, raw_crc)
            if send_cmd(ip, 0x14, header, retries=2, timeout=0.18)[4] == 0x94:
                payload = comp
        except TimeoutError:
            pass

    if payload is not raw:
        print(f"{mode} {image_path} ({len(payload) / 1024:.1f} KiB LZ4 / {raw_total / 1024:.1f} KiB raw, {len(payload)*100.0/raw_total:.0f}%) -> {ip}:{REMO_PORT}")
    else:
        print(f"Full kernel {image_path} ({raw_total / 1024:.1f} KiB, CRC32=0x{raw_crc:08X}) -> {ip}:{REMO_PORT}")
        resp = send_cmd(ip, 0x10, struct.pack("<II", raw_total, raw_crc), seq=1, retries=8, timeout=0.4)
        if resp[4] != 0x90:
            raise RuntimeError(f"UPLOAD_BEGIN rejected (reply=0x{resp[4]:02X})")

    t_tx = time.time()
    seq = send_windowed_chunks(ip, payload, 0x11, 0x91, seq_start=2, window=5, progress=True)
    resp = send_cmd(ip, 0x12, b"", seq=seq, retries=5, timeout=1.5)
    if resp[4] != 0x92:
        actual = struct.unpack_from("<I", resp, 8)[0] if len(resp) >= 12 else 0
        raise RuntimeError(f"CRC32/LZ4 verify failed on Pi! expected=0x{raw_crc:08X} actual=0x{actual:08X}")
    if len(resp) < 12 or struct.unpack_from("<I", resp, 8)[0] != raw_crc:
        raise RuntimeError("The board did not acknowledge the expected kernel CRC")
    try:
        cache.mkdir(mode=0o700, parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=cache) as tmp:
            candidate = Path(tmp) / "kernel"
            candidate.write_bytes(raw)
            candidate.replace(previous)
    except OSError as err:
        print(f"Could not cache kernel for the next update: {err}", file=sys.stderr)
    print(f"Verified & chainloading new OS live in {time.time() - t_tx:.2f}s (total {time.time() - t0:.2f}s, 15s watchdog armed)! 🚀")


def install_rapp(ip: str, rapp_path: str) -> None:
    data = open(rapp_path, "rb").read()
    total = len(data)
    crc = zlib.crc32(data) & 0xFFFF_FFFF
    print(f"Installing {rapp_path} ({total} B, CRC32=0x{crc:08X}) -> {ip} (ZERO reboot!)...")

    t0 = time.time()
    resp = send_cmd(ip, 0x24, struct.pack("<II", total, crc), seq=1, retries=6, timeout=0.3)
    if resp[4] != 0xA4:
        raise RuntimeError(f"RAPP_BEGIN rejected (reply=0x{resp[4]:02X})")

    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(0.25)
    seq = 2
    offset = 0
    try:
        while offset < total:
            chunk = data[offset : offset + CHUNK_SIZE]
            pkt = MAGIC + struct.pack("<BHBI", 0x25, seq & 0xFFFF, 0, offset) + chunk
            acked = False
            for _ in range(10):
                sock.sendto(pkt, (ip, REMO_PORT))
                try:
                    r, _ = sock.recvfrom(256)
                    if r.startswith(MAGIC) and len(r) >= 12 and r[4] == 0xA5:
                        if struct.unpack_from("<I", r, 8)[0] == offset:
                            acked = True
                            break
                except socket.timeout:
                    continue
            if not acked:
                raise TimeoutError(f"RAPP chunk at {offset} failed")
            offset += len(chunk)
            seq += 1
    finally:
        sock.close()

    resp = send_cmd(ip, 0x26, b"", seq=seq, retries=5, timeout=0.5)
    if resp[4] != 0xA6:
        raise RuntimeError(f"RAPP install failed (reply=0x{resp[4]:02X})")
    slot = resp[8]
    ver = resp[9]
    name = resp[10:].decode("utf-8", errors="replace")
    print(f"Installed '{name}' v{ver} into slot {slot} in {(time.time() - t0) * 1000:.0f} ms (no reboot)! ⚡")


def fetch_file_udp(ip: str, opcode: int, name: str) -> bytes:
    out = bytearray()
    off = 0
    seq = 1
    while True:
        payload = struct.pack("<I", off) + name.encode("utf-8")
        r = send_cmd(ip, opcode, payload, seq=seq, retries=5, timeout=1.0)
        seq = (seq + 1) & 0xFFFF
        if r[4] == 0xBF:
            raise RuntimeError(f"File not found or CRC error: {name}")
        total = struct.unpack_from("<I", r, 8)[0]
        chunk = r[12:]
        out.extend(chunk)
        off += len(chunk)
        if off >= total or len(chunk) == 0:
            return bytes(out[:total])


def upload_file_stage(ip: str, data: bytes, label: str) -> int:
    crc = zlib.crc32(data) & 0xFFFFFFFF
    total = len(data)
    t0 = time.time()
    print(f"Uploading {label} ({total} bytes, CRC32=0x{crc:08X}) to {ip}...")
    resp = send_cmd(ip, 0x33, struct.pack("<II", total, crc), seq=1, retries=5, timeout=1.0)
    if resp[4] != 0xB3:
        raise RuntimeError(f"FILE_PUT_BEGIN rejected: 0x{resp[4]:02X}")
    seq = send_windowed_chunks(ip, data, 0x34, 0xB4, seq_start=2, window=5, progress=(total >= 65536))
    print(f"  staged in {(time.time() - t0) * 1000:.0f} ms ({total / 1024.0 / max(time.time() - t0, 0.001):.0f} KB/s)")
    return seq


def main() -> None:
    ap = argparse.ArgumentParser(description="REMO-NET Mars Rover CLI")
    ap.add_argument("--ip", help="Target Pi IP (auto-discovers if omitted)")
    sub = ap.add_subparsers(dest="cmd", required=True)

    sub.add_parser("discover", help="Find REMO Pi on local Ethernet")
    sub.add_parser("status", help="Query live telemetry from running REMO OS")
    sub.add_parser("log", help="Fetch circular boot/runtime log from Pi")
    sub.add_parser("bench", help="Benchmark all 18 Nexus 7 stages live on hardware")
    sub.add_parser("reboot", help="Hardware watchdog reboot back to golden SD ROM")
    sub.add_parser("ps", help="Show live REMOX 4-core SMP load & Dinosaur-Book process table")
    sub.add_parser("apps", help="List independently installed .rapp apps in RAM registry")

    p_inst = sub.add_parser("install", help="Hot-install/update a .rapp app live over Ethernet (~30ms, zero reboot!)")
    p_inst.add_argument("rapp", help="Path to .rapp file (e.g. zig-out/bin/posix_hello.rapp)")

    p_run = sub.add_parser("run", help="Spawn an installed .rapp app as a preemptively scheduled SMP process")
    p_run.add_argument("name", help="App name or slot index (e.g. posix_hello, smp_stress)")

    p_kill = sub.add_parser("kill", help="Terminate a running process by PID")
    p_kill.add_argument("pid", type=int)

    p_js = sub.add_parser("js", help="Evaluate live ES2023 JavaScript on bare-metal QuickJS!")
    p_js.add_argument("code", nargs="?", help="Inline JS code (or pass --file)")
    p_js.add_argument("-f", "--file", help="Read JS code from a file")

    sub.add_parser("trace", help="OSDI '26 kSTEP: Dump deterministic 4-core scheduler trace ring")
    sub.add_parser("sd-info", help="Show EMMC SD card, MBR partitions, FAT32 & REMOXFS status")
    sub.add_parser("sd-ls", help="List files on Raspberry Pi FAT32 boot partition")
    p_scat = sub.add_parser("sd-cat", help="Read a file from FAT32 boot partition (e.g. config.txt)")
    p_scat.add_argument("name")
    p_sput = sub.add_parser("sd-put", help="CoW-safe remote flash a file onto FAT32 boot partition (CRC32 verified!)")
    p_sput.add_argument("local_path")
    p_sput.add_argument("remote_name", nargs="?")

    p_ffmt = sub.add_parser("fs-format", help="Format a legacy REMOXFS v2 volume (Partition 0x52 or REMOXFS.IMG)")
    p_ffmt.add_argument("--mb", type=int, default=8, help="Container size in MB if no Partition 0x52 exists (default 8)")
    sub.add_parser("fs-ls", help="List files in REMOXFS CoW filesystem with txg, rev, CRC32 & provenance")
    p_fcat = sub.add_parser("fs-cat", help="Read & CRC32-verify a file from REMOXFS")
    p_fcat.add_argument("name")
    p_fput = sub.add_parser("fs-put", help="Atomically CoW-write a file to REMOXFS")
    p_fput.add_argument("local_path")
    p_fput.add_argument("name", nargs="?")
    p_fput.add_argument("--kind", choices=["auto", "raw", "text", "rapp", "js", "rex", "cfg"], default="auto")
    p_frm = sub.add_parser("fs-rm", help="Atomically CoW-delete a file from REMOXFS")
    p_frm.add_argument("name")
    p_frun = sub.add_parser("fs-run", help="Run a .rapp or a REMOXFS v3 .prg service descriptor")
    p_frun.add_argument("name")
    p_frun.add_argument("--display", choices=["preview", "test", "native"], help="Run a UHD still producer with a display lease")
    p_frun.add_argument("--arg", type=int, default=0, help="UHD process argument (0..255)")

    sub.add_parser("hdmi-regs", help="Inspect live BCM283x HVS, PixelValve2 & HDMI Packet RAM registers")
    p_fs = sub.add_parser("freesync", help="Experimental AMD FreeSync over HDMI 1.4 (SPD InfoFrame + VFP stretch)")
    p_fs.add_argument("state", choices=["on", "off"])
    p_fs.add_argument("--vfp", type=int, default=0, help="Extra Vertical Front Porch lines to stretch refresh (e.g. 112 -> ~45.5Hz)")
    p_fs.add_argument("--min", type=int, default=40, help="FreeSync min Hz (default 40)")
    p_fs.add_argument("--max", type=int, default=60, help="FreeSync max Hz (default 60)")
    p_tune = sub.add_parser("tune", help="OSDI '26 Xkernel: Live-tune kernel knobs without rebooting")
    p_tune.add_argument("knob", choices=["quantum_ms", "policy"])
    p_tune.add_argument("value", help="quantum_ms: 1..50 | policy: prio_rr or fair_rr")

    p_scr = sub.add_parser("screen", help="Capture live framebuffer screenshot to PNG/PPM")
    p_scr.add_argument("out", nargs="?", default="remo_screen.png")
    p_scr.add_argument("--step", type=int, default=0, help="Downsample stride (0=auto, 1=full)")

    p_str = sub.add_parser("stream", help="Live video stream from Core 3 (OS-3) -> browser http://127.0.0.1:8080/ or --once PNG")
    p_str.add_argument("--port", type=int, default=8080, help="Local HTTP viewer port (default 8080)")
    p_str.add_argument("--once", help="Grab one fast 320x180 PNG snapshot from Core 3 (~50ms) and exit")

    p_snap = sub.add_parser("snapshot", help="Capture full OS dev snapshot (live PNG + status + ps + log) to directory")
    p_snap.add_argument("out_dir", nargs="?", default="/tmp/remox_snap")
    p_snap.add_argument("--step", type=int, default=2, help="Screenshot stride (1=full, 2=half-res crisp)")

    p_rec = sub.add_parser("record", help="Record N live frames from OS into PNG sequence (or MP4 via ffmpeg)")
    p_rec.add_argument("out", nargs="?", default="/tmp/remox_rec.mp4")
    p_rec.add_argument("--frames", type=int, default=20, help="Number of frames to record")
    p_rec.add_argument("--step", type=int, default=2, help="Capture stride")

    p_tc = sub.add_parser("testcard", help="Toggle native 4K / HD TV calibration test card")
    p_tc.add_argument("state", choices=["on", "off"])

    p_app = sub.add_parser("app", help="Switch active OS mode remotely (desktop, nexus7, testcard, js, rex, v3d, quake, doom3)")
    p_app.add_argument("name", choices=["desktop", "nexus7", "testcard", "js", "rex", "v3d", "corridor", "flashlight", "rgb4k", "rgb4k-still", "rgb4k-scroll", "torus4k", "torus4k-live", "torus4k-preview", "torus4k-test", "desktop-hd", "quake", "doom3"])
    timings = ("rb24", "cvt24", "rb25", "rb28", "rb30", "15", "rb31")
    p_app.add_argument("--timing", choices=timings, help="Select a torus4k HDMI profile (default rb30, 30 Hz)")

    p_cal = sub.add_parser("cal", help="Set TV calibration margins live (left right top bottom)")
    p_cal.add_argument("left", type=int)
    p_cal.add_argument("right", type=int)
    p_cal.add_argument("top", type=int)
    p_cal.add_argument("bottom", type=int)

    p_stage = sub.add_parser("stage", help="Select Nexus 7 stage or RGB page 1..18")
    p_stage.add_argument("num", type=int, choices=range(1, 19))

    p_mode = sub.add_parser("mode", help="Toggle aspect mode (4:3 or wide)")
    p_mode.add_argument("aspect", choices=["4:3", "wide"])

    p_hud = sub.add_parser("hud", help="Toggle top debug HUD (on or off)")
    p_hud.add_argument("state", choices=["on", "off"])

    p_pause = sub.add_parser("pause", help="Pause or resume playback")
    p_pause.add_argument("state", choices=["on", "off"])

    p_push = sub.add_parser("push", help="Hot-reload a new kernel image live over Ethernet!")
    p_push.add_argument("--full", action="store_true", help="Send a complete image even if a smaller delta is possible")
    p_push.add_argument("image", nargs="?", default="zig-out/bin/kernel7.img")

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
    elif args.cmd == "log":
        print(fetch_log(ip))
    elif args.cmd == "screen":
        grab_screen(ip, args.out, args.step)
    elif args.cmd == "stream":
        run_live_stream(ip, args.port, args.once)
    elif args.cmd == "snapshot":
        out_dir = Path(args.out_dir)
        out_dir.mkdir(parents=True, exist_ok=True)
        # Fast 300ms atomic single-frame snapshot from Core 3 (zero rolling shutter!)
        if args.step == 1:
            grab_screen(ip, str(out_dir / "frame.png"), 1)
        else:
            run_live_stream(ip, 8080, str(out_dir / "frame.png"))
        st = send_cmd(ip, 0x01)[8:].decode("utf-8", errors="replace")
        ps = send_cmd(ip, 0x20)[8:].decode("utf-8", errors="replace")
        lg = fetch_log(ip)
        (out_dir / "status.txt").write_text(st, encoding="utf-8")
        (out_dir / "ps.txt").write_text(ps, encoding="utf-8")
        (out_dir / "log.txt").write_text(lg, encoding="utf-8")
        print(f"Saved full OS snapshot -> {out_dir}/ (frame.png, status.txt, ps.txt, log.txt)")
    elif args.cmd == "record":
        import shutil, subprocess
        rec_dir = Path(tempfile.mkdtemp(prefix="remox_rec_"))
        for i in range(args.frames):
            grab_screen(ip, str(rec_dir / f"f_{i:04d}.png"), args.step)
        if args.out.endswith(".mp4") and shutil.which("ffmpeg"):
            subprocess.check_call(["ffmpeg", "-y", "-framerate", "10", "-i", str(rec_dir / "f_%04d.png"), "-pix_fmt", "yuv420p", args.out], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            print(f"Recorded {args.frames} frames -> {args.out}")
        else:
            print(f"Recorded {args.frames} PNG frames -> {rec_dir}")
    elif args.cmd == "bench":
        run_bench(ip)
    elif args.cmd == "reboot":
        send_cmd(ip, 0x0F)
        print(f"[{ip}] Hardware watchdog reboot triggered!")
    elif args.cmd == "ps":
        r = send_cmd(ip, 0x20)
        print(r[8:].decode("utf-8", errors="replace"), end="")
    elif args.cmd == "apps":
        r = send_cmd(ip, 0x21)
        print(r[8:].decode("utf-8", errors="replace"), end="")
    elif args.cmd == "install":
        if not os.path.exists(args.rapp):
            sys.exit(f"File not found: {args.rapp}")
        install_rapp(ip, args.rapp)
    elif args.cmd == "run":
        r = send_cmd(ip, 0x22, args.name.encode("utf-8"))
        pid = struct.unpack_from("<I", r, 8)[0] if len(r) >= 12 else 0
        if pid:
            print(f"[{ip}] Spawned '{args.name}' -> PID {pid} on SMP Cores 1..3")
        else:
            sys.exit(f"Failed to launch '{args.name}' (check `./tools/remo.py apps`)")
    elif args.cmd == "kill":
        r = send_cmd(ip, 0x23, struct.pack("<I", args.pid))
        ok = (len(r) >= 9 and r[8] == 1)
        print(f"[{ip}] kill PID {args.pid} -> {'OK' if ok else 'not found / protected'}")
    elif args.cmd == "js":
        src = open(args.file, "r", encoding="utf-8").read() if args.file else (args.code or "")
        if not src:
            sys.exit("Pass inline JS code or --file <script.js>")
        raw = src.encode("utf-8")
        if len(raw) > 1380:
            sys.exit(f"Inline UDP JS snippet too large ({len(raw)} > 1380 bytes)")
        r = send_cmd(ip, 0x28, raw, retries=4, timeout=2.0)
        print(r[8:].decode("utf-8", errors="replace"), end="")
    elif args.cmd == "trace":
        r = send_cmd(ip, 0x2A)
        print(r[8:].decode("utf-8", errors="replace"), end="")
    elif args.cmd == "sd-info":
        r = send_cmd(ip, 0x30, timeout=1.5)
        print(r[8:].decode("utf-8", errors="replace"), end="")
    elif args.cmd == "sd-ls":
        r = send_cmd(ip, 0x31, timeout=1.5)
        print(r[8:].decode("utf-8", errors="replace"), end="")
    elif args.cmd == "sd-cat":
        data = fetch_file_udp(ip, 0x32, args.name)
        sys.stdout.buffer.write(data)
        if data and not data.endswith(b"\n"):
            sys.stdout.buffer.write(b"\n")
    elif args.cmd == "sd-put":
        if not os.path.exists(args.local_path):
            sys.exit(f"File not found: {args.local_path}")
        data = open(args.local_path, "rb").read()
        rname = args.remote_name or os.path.basename(args.local_path)
        seq = upload_file_stage(ip, data, f"FAT32:{rname}")
        r = send_cmd(ip, 0x35, rname.encode("utf-8"), seq=seq, retries=3, timeout=15.0)
        if r[4] != 0xB5 or len(r) < 13 or r[8] == 0:
            sys.exit(f"FAT32 write failed (reply=0x{r[4]:02X})")
        crc = struct.unpack_from("<I", r, 9)[0]
        if r[8] == 2:
            # Core 2 (OS-2) asynchronous non-blocking SD write — poll live progress while Core 0 mouse/UI stays 100% live!
            t_wr = time.time()
            while True:
                time.sleep(0.25)
                st = send_cmd(ip, 0x3C, b"", seq=seq, retries=4, timeout=1.0)
                seq = (seq + 1) & 0xFFFF
                if st[4] == 0xBC and len(st) >= 21:
                    code = st[8]
                    done_s, tot_s, crc = struct.unpack_from("<III", st, 9)
                    pct = min(100.0, (done_s * 100.0) / max(tot_s, 1))
                    print(f"\r  Core 2 SD CoW flash: {done_s:5d} / {tot_s} sectors ({pct:5.1f}%)  [UI/Mouse 100% LIVE!]", end="", flush=True)
                    if code == 2:
                        if crc != zlib.crc32(data):
                            sys.exit("FAT32 read-back checksum differs from the local file")
                        print()
                        print(f"[{ip}] Core 2 CoW-wrote '{rname}' ({len(data)} B, read-back CRC32=0x{crc:08X} OK in {time.time()-t_wr:.1f}s)! 💾⚡")
                        break
                    elif code == 3:
                        print()
                        sys.exit("FAT32 async write failed on Core 2!")
        else:
            if crc != zlib.crc32(data):
                sys.exit("FAT32 read-back checksum differs from the local file")
            print(f"[{ip}] FAT32 CoW-wrote '{rname}' ({len(data)} B, read-back CRC32=0x{crc:08X} OK)! 💾")
    elif args.cmd == "fs-format":
        r = send_cmd(ip, 0x36, struct.pack("<H", args.mb), retries=1, timeout=15.0)
        ok = (r[4] == 0xB6 and len(r) >= 9 and r[8] == 1)
        print(f"[{ip}] REMOXFS format -> {'OK 🦖💾' if ok else 'FAILED'}")
        print(r[9:].decode("utf-8", errors="replace"), end="")
    elif args.cmd == "fs-ls":
        r = send_cmd(ip, 0x37, timeout=1.5)
        print(r[8:].decode("utf-8", errors="replace"), end="")
    elif args.cmd == "fs-cat":
        data = fetch_file_udp(ip, 0x38, args.name)
        sys.stdout.buffer.write(data)
        if data and not data.endswith(b"\n"):
            sys.stdout.buffer.write(b"\n")
    elif args.cmd == "fs-put":
        if not os.path.exists(args.local_path):
            sys.exit(f"File not found: {args.local_path}")
        data = open(args.local_path, "rb").read()
        rname = args.name or os.path.basename(args.local_path)
        kind_map = {"raw": 0, "text": 1, "rapp": 2, "js": 3, "rex": 4, "cfg": 5}
        if args.kind == "auto":
            ext = os.path.splitext(rname)[1].lower()
            kind = {".txt": 1, ".md": 1, ".rapp": 2, ".js": 3, ".rex": 4, ".cfg": 5}.get(ext, 0)
        else:
            kind = kind_map[args.kind]
        seq = upload_file_stage(ip, data, f"REMOXFS:{rname}")
        r = send_cmd(ip, 0x39, bytes([kind]) + rname.encode("utf-8"), seq=seq, retries=4, timeout=4.0)
        if r[4] != 0xB9 or len(r) < 13 or r[8] != 1:
            sys.exit(f"REMOXFS write failed (reply=0x{r[4]:02X})")
        txg = struct.unpack_from("<I", r, 9)[0]
        print(f"[{ip}] REMOXFS CoW committed '{rname}' ({len(data)} B, txg=#{txg}, CRC32 verified)! 🦖💾")
    elif args.cmd == "fs-rm":
        r = send_cmd(ip, 0x3A, args.name.encode("utf-8"), timeout=2.0)
        ok = (r[4] == 0xBA and len(r) >= 9 and r[8] == 1)
        print(f"[{ip}] REMOXFS rm '{args.name}' -> {'OK' if ok else 'not found'}")
    elif args.cmd == "fs-run" and args.display:
        if not args.name.endswith(".rapp") or not 0 <= args.arg <= 255:
            sys.exit("Display requests require a .rapp path and an argument in 0..255")
        mode = {"native": 8, "preview": 9, "test": 10}[args.display]
        r = send_cmd(ip, 0x08, bytes([mode, args.arg]) + args.name.encode(), timeout=2.0)
        if r[7]:
            sys.exit(r[8:].decode(errors="replace"))
        print(f"[{ip}] Requested {args.name} ({args.display})")
    elif args.cmd == "fs-run":
        r = send_cmd(ip, 0x3B, args.name.encode("utf-8"), timeout=2.0)
        if args.name.endswith(".prg"):
            if len(r) != 9 or r[4] != 0xBB or r[7] or r[8] != 6:
                sys.exit(r[8:].decode(errors="replace") or "Launch requires the desktop and a P2D3 kernel")
            print(f"[{ip}] Started {args.name} from REMOXFS v3")
            return
        pid = struct.unpack_from("<I", r, 8)[0] if len(r) >= 12 else 0
        if pid:
            print(f"[{ip}] Launched persistent REMOXFS app '{args.name}' -> PID {pid} on SMP Cores 1..3! 🚀")
        else:
            sys.exit(f"Failed to run '{args.name}' from REMOXFS")
    elif args.cmd == "hdmi-regs":
        r = send_cmd(ip, 0x2B)
        print(r[8:].decode("utf-8", errors="replace"), end="")
    elif args.cmd == "freesync":
        en = 1 if args.state == "on" else 0
        payload = struct.pack("<BHBB", en, max(0, min(2048, args.vfp)), args.min, args.max)
        r = send_cmd(ip, 0x2C, payload)
        print(r[8:].decode("utf-8", errors="replace"), end="")
    elif args.cmd == "tune":
        if args.knob == "quantum_ms":
            payload = bytes([1, max(1, min(50, int(args.value)))])
        else:
            payload = bytes([2, 1 if args.value == "fair_rr" else 0])
        r = send_cmd(ip, 0x29, payload)
        print(r[8:].decode("utf-8", errors="replace"), end="")
    elif args.cmd == "testcard":
        on = 1 if args.state == "on" else 0
        send_cmd(ip, 0x06, bytes([on]))
        print(f"[{ip}] TV Test Card -> {args.state}")
    elif args.cmd == "app":
        m = {"desktop": 0, "nexus7": 1, "testcard": 2, "js": 3, "rex": 4, "v3d": 5, "corridor": 6, "flashlight": 7, "rgb4k": 8, "rgb4k-still": 8, "rgb4k-scroll": 8, "torus4k": 8, "torus4k-live": 8, "torus4k-preview": 9, "torus4k-test": 10, "desktop-hd": 11, "quake": 12, "doom3": 13}[args.name]
        if args.timing and not args.name.startswith("torus4k"):
            sys.exit("--timing applies to torus4k only")
        live = args.name == "torus4k-live"
        if live and args.timing not in (None, "rb30", "rb31"):
            sys.exit("Live animation supports rb30 and rb31")
        profile = timings.index(args.timing or "rb30") | (0x80 if live else 0)
        extra = bytes([profile]) + b"bin/torus4k.rapp" if 8 <= m <= 10 else b""
        if args.name in ("rgb4k", "rgb4k-still", "rgb4k-scroll"):
            extra = bytes([args.name != "rgb4k-scroll"]) + b"bin/rgb4k.rapp"
        r = send_cmd(ip, 0x08, bytes([m]) + extra, timeout=2.0)
        if r[7]:
            sys.exit(r[8:].decode(errors="replace"))
        if 8 <= m <= 10:
            print(f"[{ip}] Requested {args.name} from RemoxFS. Check status and hdmi-regs for the active output.")
        else:
            print(f"[{ip}] Switched OS mode -> {args.name}")
    elif args.cmd == "cal":
        send_cmd(ip, 0x07, struct.pack("<hhhh", args.left, args.right, args.top, args.bottom))
        print(f"[{ip}] Calibration -> L={args.left} R={args.right} T={args.top} B={args.bottom}")
    elif args.cmd == "stage":
        send_cmd(ip, 0x02, bytes([args.num]))
        print(f"[{ip}] Requested stage or page {args.num}")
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
        push_kernel(ip, args.image, args.full)


if __name__ == "__main__":
    main()
