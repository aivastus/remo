#!/usr/bin/env python3
"""REMOX Ada 2012 / SPARK-Subset Compiler Frontend (`adac.py`).

Compiles genuine Ada 2012 `.adb` programs (packages, `subtype ... range Lo .. Hi`
with runtime `Constraint_Error` bounds checks, `for .. in Lo .. Hi loop`, `if/elsif/else`,
and `Remox_POSIX` avionics/Tandem syscalls) to freestanding Zig source targeting
ARMv7 PL0 split-W^X `.rapp` binaries!
"""
import argparse
import re
import sys
from pathlib import Path


def strip_comment(line: str) -> str:
    in_str = False
    i = 0
    while i < len(line):
        if line[i] == '"':
            in_str = not in_str
        elif not in_str and line[i : i + 2] == "--":
            return line[:i]
        i += 1
    return line


def translate_expr(expr: str) -> str:
    expr = expr.strip()
    # Built-in Remox_POSIX functions
    expr = re.sub(r"\bGet_Cpu\b", "@as(i32, @intCast(posix.sched_getcpu()))", expr)
    expr = re.sub(r"\bGet_Pid\b", "@as(i32, @intCast(posix.getpid()))", expr)
    expr = re.sub(r"\bGet_Arg\b", "@as(i32, @intCast(rapp_arg))", expr)

    # Tandem_Vote (Frame, W0, W1, W2, W3)
    m = re.match(r"^Tandem_Vote\s*\((.*)\)$", expr)
    if m:
        parts = [translate_expr(p) for p in split_args(m.group(1))]
        if len(parts) != 5:
            raise ValueError(f"Tandem_Vote expects 5 args, got {len(parts)}: {expr}")
        return f"adaTandemVote({parts[0]}, {parts[1]}, {parts[2]}, {parts[3]}, {parts[4]})"

    # Ada `mod` -> `@mod`
    m_mod = re.match(r"^(.*)\s+mod\s+([^\s)]+)$", expr)
    if m_mod:
        lhs = translate_expr(m_mod.group(1))
        rhs = translate_expr(m_mod.group(2))
        return f"@mod({lhs}, {rhs})"

    # Ada boolean / comparison operators
    expr = re.sub(r"(?<![<>:/=])=(?![=>])", "==", expr)
    expr = expr.replace("/=", "!=")
    return expr


def split_args(arg_str: str) -> list[str]:
    out, cur, depth, in_str = [], [], 0, False
    for ch in arg_str:
        if ch == '"':
            in_str = not in_str
            cur.append(ch)
        elif not in_str:
            if ch == "(":
                depth += 1
                cur.append(ch)
            elif ch == ")":
                depth -= 1
                cur.append(ch)
            elif ch == "," and depth == 0:
                out.append("".join(cur).strip())
                cur = []
            else:
                cur.append(ch)
        else:
            cur.append(ch)
    if cur:
        out.append("".join(cur).strip())
    return out


def compile_ada_to_zig(src: str, rapp_name: str, desc: str) -> str:
    raw_lines = [strip_comment(ln).strip() for ln in src.splitlines()]
    lines = [ln for ln in raw_lines if ln]

    subtypes: dict[str, tuple[int, int]] = {}
    var_types: dict[str, str] = {}
    decls_zig: list[str] = []
    body_zig: list[str] = []

    proc_name = None
    in_body = False
    indent = 1

    def emit(line: str, target: list[str]):
        target.append("    " * indent + line)

    def check_wrap(tname: str, expr_z: str, var_name: str) -> str:
        if tname in subtypes:
            lo, hi = subtypes[tname]
            return f'adaRangeCheck("{tname}", "{var_name}", {expr_z}, {lo}, {hi})'
        return expr_z

    # Pre-scan body to see which Ada variables are mutated (`Var := ...`)
    mutated: set[str] = set()
    scan_body = False
    for ln in lines:
        if ln.lower() == "begin":
            scan_body = True
            continue
        if scan_body:
            ma = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)\s*:=", ln)
            if ma:
                mutated.add(ma.group(1))

    for ln in lines:
        low = ln.lower()
        if low.startswith("with ") or low.startswith("use "):
            continue
        m_proc = re.match(r"^procedure\s+([A-Za-z_][A-Za-z0-9_]*)\s+is$", ln, re.I)
        if m_proc:
            proc_name = m_proc.group(1)
            continue
        if low == "begin":
            in_body = True
            continue
        if proc_name and low == f"end {proc_name.lower()};":
            break

        if not in_body:
            # subtype Name is Integer range Lo .. Hi;
            m_sub = re.match(
                r"^subtype\s+([A-Za-z_][A-Za-z0-9_]*)\s+is\s+Integer\s+range\s+(-?\d+)\s*\.\.\s*(-?\d+)\s*;$",
                ln,
                re.I,
            )
            if m_sub:
                subtypes[m_sub.group(1)] = (int(m_sub.group(2)), int(m_sub.group(3)))
                continue
            # Var : Type := Expr;
            m_var = re.match(
                r"^([A-Za-z_][A-Za-z0-9_]*)\s*:\s*([A-Za-z_][A-Za-z0-9_]*)\s*:=\s*(.+);$",
                ln,
            )
            if m_var:
                vname, tname, expr = m_var.group(1), m_var.group(2), m_var.group(3)
                var_types[vname] = tname
                zexpr = check_wrap(tname, translate_expr(expr), vname)
                kw = "var" if vname in mutated else "const"
                emit(f"{kw} {vname}: i32 = {zexpr};", decls_zig)
                continue
            raise ValueError(f"Unsupported Ada declaration: {ln}")

        # Inside procedure body
        m_for = re.match(
            r"^for\s+([A-Za-z_][A-Za-z0-9_]*)\s+in\s+(-?\d+)\s*\.\.\s*(-?\d+)\s+loop$",
            ln,
            re.I,
        )
        if m_for:
            v, lo, hi = m_for.group(1), int(m_for.group(2)), int(m_for.group(3))
            emit(f"{{ var {v}: i32 = {lo}; while ({v} <= {hi}) : ({v} += 1) {{", body_zig)
            indent += 1
            continue
        if low == "end loop;":
            indent -= 1
            emit("} }", body_zig)
            continue

        m_if = re.match(r"^if\s+(.+)\s+then$", ln, re.I)
        if m_if:
            emit(f"if ({translate_expr(m_if.group(1))}) {{", body_zig)
            indent += 1
            continue
        m_elsif = re.match(r"^elsif\s+(.+)\s+then$", ln, re.I)
        if m_elsif:
            indent -= 1
            emit(f"}} else if ({translate_expr(m_elsif.group(1))}) {{", body_zig)
            indent += 1
            continue
        if low == "else":
            indent -= 1
            emit("} else {", body_zig)
            indent += 1
            continue
        if low == "end if;":
            indent -= 1
            emit("}", body_zig)
            continue

        # Assignment: Var := Expr;
        m_assign = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)\s*:=\s*(.+);$", ln)
        if m_assign:
            vname, expr = m_assign.group(1), m_assign.group(2)
            tname = var_types.get(vname, "Integer")
            zexpr = check_wrap(tname, translate_expr(expr), vname)
            emit(f"{vname} = {zexpr};", body_zig)
            continue

        # Procedure calls
        m_put = re.match(r'^Put_Line\s*\(\s*"(.*)"\s*\)\s*;$', ln)
        if m_put:
            emit(f'_ = posix.write(1, "{m_put.group(1)}\\n");', body_zig)
            continue
        m_puti = re.match(r'^Put_Line_Int\s*\(\s*"(.*)"\s*,\s*(.+)\)\s*;$', ln)
        if m_puti:
            emit(f'adaPutLineInt("{m_puti.group(1)}", {translate_expr(m_puti.group(2))});', body_zig)
            continue
        m_exit = re.match(r"^Exit_Process\s*\((.+)\)\s*;$", ln)
        if m_exit:
            emit(f"posix.exit({translate_expr(m_exit.group(1))});", body_zig)
            continue

        raise ValueError(f"Unsupported Ada statement: {ln}")

    if not proc_name:
        raise ValueError("Missing Ada `procedure <Name> is` header")

    header = f"""// Auto-generated by REMOX Ada 2012 / SPARK compiler (`tools/adac.py`) from `{proc_name}`
const std = @import("std");
const posix = @import("remox_posix");

export const rapp_header linksection(".rapp_header") = posix.RappHeader{{
    .name = posix.padName("{rapp_name}"),
    .desc = posix.padDesc("{desc}"),
}};

pub fn panic(_: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {{
    posix.exit(-42);
}}

fn adaPutLineInt(prefix: []const u8, val: i32) void {{
    var buf: [160]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{{s}}{{d}}\\n", .{{ prefix, val }}) catch return;
    _ = posix.write(1, s);
}}

fn adaRangeCheck(comptime tname: []const u8, comptime vname: []const u8, val: i32, comptime lo: i32, comptime hi: i32) i32 {{
    if (val < lo or val > hi) {{
        var buf: [160]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "[ADA-CONSTRAINT_ERROR] {{s}} ({{s}})={{d}} outside {{d}}..{{d}}\\n", .{{ vname, tname, val, lo, hi }}) catch "";
        _ = posix.write(1, s);
        posix.exit(-42);
    }}
    return val;
}}

fn adaTandemVote(seq: i32, w0: i32, w1: i32, w2: i32, w3: i32) i32 {{
    const words = [4]i32{{ w0, w1, w2, w3 }};
    return posix.tandem_vote(@intCast(seq), &words);
}}

export fn _rapp_entry(rapp_arg: usize) linksection(".text.entry") callconv(.c) void {{
    _ = &rapp_arg;
"""
    footer = """    posix.exit(0);
}
"""
    return header + "\n".join(decls_zig) + "\n" + "\n".join(body_zig) + "\n" + footer


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("input", type=Path, help="Input Ada 2012 .adb file")
    ap.add_argument("-o", "--output", type=Path, required=True, help="Output freestanding .zig file")
    ap.add_argument("--name", required=True, help="RAPP binary name (<= 23 chars)")
    ap.add_argument("--desc", default="Ada 2012 app", help="RAPP description (<= 15 chars)")
    args = ap.parse_args()

    src = args.input.read_text(encoding="utf-8")
    zig_src = compile_ada_to_zig(src, args.name, args.desc)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(zig_src, encoding="utf-8")


if __name__ == "__main__":
    main()
