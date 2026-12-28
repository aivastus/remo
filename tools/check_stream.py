#!/usr/bin/env python3
"""Check newly published REMOX HLS segments in memory and optionally QuickTime logs."""
import argparse
import json
import re
import subprocess
import sys
import time
from urllib.request import urlopen


def collect(ip, count):
    def get(path):
        with urlopen(f"http://{ip}{path}", timeout=5) as response:
            return response.read()

    last = None
    data = bytearray()
    received = 0
    deadline = time.monotonic() + 10 + 3 * count
    while time.monotonic() < deadline:
        playlist = get("/live.m3u8").decode()
        if not playlist.startswith("#EXTM3U"):
            raise ValueError("invalid HLS playlist")
        entries = []
        discontinuity = False
        for line in playlist.splitlines():
            if line == "#EXT-X-DISCONTINUITY":
                discontinuity = True
            match = re.fullmatch(r"/seg/(\d+)\.ts", line)
            if match:
                entries.append((int(match[1]), line, discontinuity))
                discontinuity = False
        if last is None and entries:
            # Exclude old segments left over from an earlier session.
            last = entries[-1][0]
        for seq, path, discontinuity in entries:
            if seq <= last:
                continue
            if seq != last + 1 or (received and discontinuity):
                raise ValueError(f"segment gap or discontinuity at {seq}")
            segment = get(path)
            if not segment or len(segment) % 188:
                raise ValueError(f"incomplete TS at {seq}")
            data.extend(segment)
            received += 1
            last = seq
            if received == count:
                print(f"Segments {seq-count+1}–{seq}")
                return data
        time.sleep(0.25)
    raise TimeoutError(f"received {received}/{count} segments")


def verify(data):
    def decode(args):
        result = subprocess.run(args, input=data, capture_output=True, timeout=60, check=True)
        if result.stderr:
            raise ValueError(result.stderr[:300].decode(errors="replace"))
        return result.stdout

    media = json.loads(decode([
        "ffprobe", "-v", "error", "-f", "mpegts", "-show_packets", "-show_streams",
        "-show_entries", "stream=codec_type,width,height:packet=codec_type,pts,dts,size",
        "-of", "json", "-i", "-",
    ]))
    video = [p["pts"] for p in media["packets"] if p["codec_type"] == "video"]
    audio = [p for p in media["packets"] if p["codec_type"] == "audio"]
    if min(len(video), len(audio)) < 2:
        raise ValueError("missing video or audio")
    stream = next(s for s in media["streams"] if s["codec_type"] == "video")
    steps = [b - a for a, b in zip(video, video[1:])]
    dts = [p["dts"] for p in media["packets"] if p["codec_type"] == "video"]
    if min(steps) <= 0 or any(b <= a for a, b in zip(dts, dts[1:])):
        raise ValueError("non-increasing video timestamps")
    fps = 90000 * len(steps) / sum(steps)
    print(f"{stream['width']}x{stream['height']}  {fps:.2f} fps  longest interval {max(steps)/90:.1f} ms")
    gaps = sum(b["pts"] - a["pts"] not in (2089, 2090) for a, b in zip(audio, audio[1:]))
    largest = max(int(p["size"]) for p in audio)
    print(f"{len(audio)} AAC frames  largest {largest} bytes  {gaps} timestamp gaps")
    if gaps or largest > 1280:
        raise ValueError("AAC continuity or packet budget violation")
    # Keep the 90 kHz source clock when the scene switches between frame
    # rates. The default null muxer rounds VFR frames to one nominal rate.
    decode([
        "ffmpeg", "-v", "error", "-xerror", "-f", "mpegts", "-i", "-",
        "-fps_mode:v", "passthrough", "-enc_time_base:v", "1/90000", "-f", "null", "-",
    ])


def check_quicktime(start):
    terms = ["enqueueAQBufferIntoAudioQueue", "abandoning segment", "error decoding audio", "underflow"]
    events = " OR ".join(f'eventMessage CONTAINS[c] "{term}"' for term in terms)
    log = subprocess.check_output([
        "/usr/bin/log", "show", "--start", start, "--style", "compact",
        "--predicate", f'process == "QuickTime Player" AND ({events})',
    ], text=True).lower()
    queued = log.count("enqueueing #")
    abandoned, errors, underflows = (log.count(term) for term in terms[1:])
    print(f"QuickTime Player  {queued} queued  {abandoned} abandoned  {errors} decoder errors  {underflows} underflows")
    if not queued or abandoned or errors or underflows:
        raise ValueError("QuickTime playback missing or impaired")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ip", required=True)
    parser.add_argument("--segments", type=int, default=6)
    parser.add_argument("--quicktime", action="store_true", help="check the running macOS player during capture")
    args = parser.parse_args()
    if not 2 <= args.segments <= 120:
        parser.error("--segments must be between 2 and 120")
    if args.quicktime and sys.platform != "darwin":
        parser.error("--quicktime requires macOS")
    start = time.strftime("%Y-%m-%d %H:%M:%S")
    verify(collect(args.ip, args.segments))
    if args.quicktime:
        check_quicktime(start)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f"Stream check failed: {error}")
