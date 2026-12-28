#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.12,<3.13"
# dependencies = ["flip-evaluator==1.7", "numpy==2.2.6", "pillow==11.3.0"]
# ///
"""Inspect one pre-aligned SDR frame pair. Supply final full-range sRGB PNGs."""

import argparse
import hashlib
import json
from pathlib import Path

import flip_evaluator as flip
import numpy as np
from PIL import Image


def read_png(path, mode):
    with Image.open(path) as image:
        if (image.format, image.mode, image.size) != ("PNG", mode, (1920, 1080)):
            raise ValueError(f"{path}: expected 1920x1080 {mode} PNG")
        if "transparency" in image.info or image.info.get("icc_profile"):
            raise ValueError(f"{path}: flatten alpha and convert to untagged sRGB first")
        return np.array(image)


def stats(values):
    return {
        "pixels": int(values.size),
        "mean": float(values.mean(dtype=np.float64)),
        "p95": float(np.percentile(values, 95)),
        "p99": float(np.percentile(values, 99)),
        "max": float(values.max()),
        "fraction_over_0.1": float(np.mean(values > 0.1)),
    }


def identify(path):
    return {"path": str(path), "sha256": hashlib.sha256(path.read_bytes()).hexdigest()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reference", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("output", type=Path, help="new directory for this pair")
    parser.add_argument("--ppd", type=float, required=True, help="pixels per degree")
    parser.add_argument("--mask", type=Path, action="append", default=[],
                        help="grayscale PNG with nonzero pixels selecting a region")
    args = parser.parse_args()
    if not np.isfinite(args.ppd) or args.ppd <= 0:
        parser.error("--ppd must be finite and positive")
    if args.output.exists():
        parser.error("output already exists, choose a new directory")
    try:
        ref, test = [read_png(p, "RGB").astype(np.float32) / 255.0
                     for p in (args.reference, args.candidate)]
        masks = [(p, read_png(p, "L") != 0) for p in args.mask]
    except (OSError, ValueError) as exc:
        parser.error(str(exc))
    for path, mask in masks:
        if not mask.any():
            parser.error(f"{path}: empty region")
    error, mean, params = flip.evaluate(
        ref, test, "LDR", inputsRGB=True, applyMagma=False,
        parameters={"ppd": args.ppd},
    )
    error = error.reshape(1080, 1920)
    if not np.isfinite(error).all() or not np.isfinite(mean):
        raise ValueError("Non-finite FLIP result")
    report = {
        "metric": "NVIDIA LDR-FLIP 1.7", "ppd": params["ppd"],
        "reference": identify(args.reference), "candidate": identify(args.candidate),
        "evaluator_mean": mean, "frame": stats(error),
        "regions": [{"mask": identify(p), **stats(error[m])} for p, m in masks],
    }
    text = json.dumps(report, indent=2, allow_nan=False)
    args.output.mkdir(parents=True)
    np.save(args.output / "error.npy", error)
    # White = high error. Keep one fixed visualization scale across frames.
    Image.fromarray(np.rint(np.clip(error, 0, 1) * 255).astype("uint8")).save(
        args.output / "error.png"
    )
    (args.output / "metrics.json").write_text(text + "\n")
    print(text)


if __name__ == "__main__":
    main()
