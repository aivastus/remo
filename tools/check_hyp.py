#!/usr/bin/env python3
"""Check an ARM ELF for vector register use in the GPR-only Hyp handlers."""
import argparse
import re
import subprocess

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("elf")
parser.add_argument("--objdump", default="arm-none-eabi-objdump")
args = parser.parse_args()
sym = re.compile(r"^([0-9a-f]+) <(.+)>:$")
insn = re.compile(r"^\s*[0-9a-f]+:\s+[0-9a-f]+\s+(\S+)\s*(.*)")
branch = re.compile(r"^b(?:l|lx)?(?:eq|ne|cs|cc|mi|pl|vs|vc|hi|ls|ge|lt|gt|le)?$")
roots = {"remoxHypTrapDispatch", "remoxHypFiqHandler"}
functions = {}
work = []
current = None
with subprocess.Popen([args.objdump, "-d", args.elf], stdout=subprocess.PIPE, text=True) as proc:
    for line in proc.stdout:
        if m := sym.match(line):
            current = int(m[1], 16)
            functions[current] = (m[2], set(), [])
            if m[2] in roots:
                work.append(current)
            continue
        if current is None or not (m := insn.match(line)):
            continue
        name, calls, errors = functions[current]
        opcode, operand = m.groups()
        if opcode.startswith("v"):
            errors.append(line.strip())
        if branch.match(opcode):
            dest = operand.split()[0]
            if re.fullmatch("[0-9a-f]+", dest):
                calls.add(int(dest, 16))
            elif opcode.startswith("blx"):
                errors.append("indirect call " + line.strip())
    if proc.wait():
        raise SystemExit("objdump failed")
if len(work) != len(roots):
    raise SystemExit("Expected both ARMv7 Hyp handlers in the ELF")
seen = set()
bad = False
while work:
    addr = work.pop()
    if addr in seen or addr not in functions:
        continue
    seen.add(addr)
    name, calls, errors = functions[addr]
    work.extend(calls)
    for problem in errors:
        bad = True
        print(name, problem)
if bad:
    raise SystemExit("Hyp code needs inspection")
print(f"Checked {len(seen)} reachable Hyp functions, no VFP/NEON or indirect calls detected.")
