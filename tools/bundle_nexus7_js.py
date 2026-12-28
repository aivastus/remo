#!/usr/bin/env python3
"""
Bundle the 17 pure-ES2023 Nexus 7 engine modules from `../nexus7/web/js/engine/`
into a single self-contained JS file (`assets/nexus7_engine.js`) for REMOX QuickJS!
Zero duplicate assets (REMOX exposes all 56 ROM assets zero-copy via `remox.asset(name)`).
"""

import importlib.util
import re
import shutil
import subprocess
import sys
from pathlib import Path

REMO_ROOT = Path(__file__).resolve().parent.parent
N7_ROOT = REMO_ROOT.parent / "nexus7"
WEB_JS_DIR = N7_ROOT / "web" / "js"
OUT_JS = REMO_ROOT / "assets" / "nexus7_engine.js"

# Import Nexus 7's own battle-tested ES module -> lexical IIFE transformer!
spec = importlib.util.spec_from_file_location("n7_bundler", N7_ROOT / "tools" / "build_web_bundle.py")
n7_bundler = importlib.util.module_from_spec(spec)
spec.loader.exec_module(n7_bundler)

ENGINE_MODULES = [
    "engine/fixed.js",
    "engine/wide_bg_wings.js",
    "engine/mod_player.js",
    "engine/part01_intro.js",
    "engine/part02_voxel.js",
    "engine/part03_title.js",
    "engine/part04_sphere.js",
    "engine/part05_gouraud.js",
    "engine/part06_crack.js",
    "engine/part07_beams.js",
    "engine/part08_void.js",
    "engine/part09_warper.js",
    "engine/part10_flash.js",
    "engine/part11_morph.js",
    "engine/part12_plasma.js",
    "engine/part13_scroller.js",
    "engine/part14_end.js",
    "engine/demo.js",
]

# Strip block & full-line comments to keep kernel7.img compact & QuickJS parse blazing fast
RE_BLOCK_COMMENT = re.compile(r"/\*[\s\S]*?\*/")
RE_LINE_COMMENT = re.compile(r"(?m)^[ \t]*//[^\n]*\n?")


def strip_comments_safe(code: str) -> str:
    # Only strip pure comment blocks and full-line comments (never touches strings!)
    code = RE_BLOCK_COMMENT.sub("", code)
    code = RE_LINE_COMMENT.sub("", code)
    lines = [ln.rstrip() for ln in code.splitlines() if ln.strip()]
    return "\n".join(lines)


def main() -> None:
    already_bound: set[str] = set()
    blocks: list[str] = []
    for idx, rel in enumerate(ENGINE_MODULES):
        src = (WEB_JS_DIR / rel).read_text(encoding="utf-8")
        wrapped, _ = n7_bundler.transform_es_module(idx, rel, src, already_bound)
        blocks.append(strip_comments_safe(wrapped))

    bundle = (
        "(function () {\n"
        "'use strict';\n"
        "var __root = globalThis;\n"
        + "\n".join(blocks)
        + "\n__root.Nexus7Engine = { DemoEngine: DemoEngine, ActiveStage: ActiveStage, STAGE_MENU: STAGE_MENU };\n"
        + "})();\n"
    )

    OUT_JS.parent.mkdir(parents=True, exist_ok=True)
    OUT_JS.write_text(bundle, encoding="utf-8")
    print(f"Wrote {OUT_JS} ({len(bundle):,} bytes / {len(bundle)/1024:.1f} KB)")

    node = shutil.which("node")
    if node:
        res = subprocess.run([node, "--check", str(OUT_JS)], capture_output=True, text=True)
        if res.returncode != 0:
            print(res.stderr, file=sys.stderr)
            sys.exit(1)
        # Smoke-test instantiating DemoEngine & rendering widescreen 424x256 in Node!
        smoke = f"""
const fs = require('fs');
const path = require('path');
eval(fs.readFileSync({str(OUT_JS)!r}, 'utf8'));
const assetsDir = {str(N7_ROOT / 'assets')!r};
const assets = {{}};
for (const f of fs.readdirSync(assetsDir)) {{
  if (f.endsWith('.bin') || f.endsWith('.mod')) {{
    assets[f] = new Uint8Array(fs.readFileSync(path.join(assetsDir, f)));
  }}
}}
const eng = new globalThis.Nexus7Engine.DemoEngine(assets, 44100);
eng.setWidescreenHint(true);
const fb = new Uint32Array(424 * 256);
eng.stepVbl(0x0500); // Part 03 Voxel Landscape 16:9 widescreen!
eng.render(fb, 424, 256, 0);
let nonBlack = 0;
for (let i = 0; i < fb.length; i++) if ((fb[i] & 0x00FFFFFF) !== 0) nonBlack++;
console.log('NODE SMOKE OK: stage=' + eng.activePartLabel() + ' widePixels=' + nonBlack + '/' + fb.length);
if (nonBlack < 1000) process.exit(2);
"""
        r2 = subprocess.run([node, "-e", smoke], capture_output=True, text=True)
        print(r2.stdout.strip())
        if r2.returncode != 0:
            print(r2.stderr, file=sys.stderr)
            sys.exit(1)


if __name__ == "__main__":
    main()
