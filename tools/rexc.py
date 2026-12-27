#!/usr/bin/env python3
"""
REXC — REMOX Native Language (.rex) & JavaScript EBT (Early-Before-Translation) Compiler!
Compiles `.rex` OR `.js` programs directly into position-independent native ARMv7-A `-O3`
`.rapp` binaries with genuine ARM `svc #0` POSIX syscalls — and optionally hot-installs
& runs them live on your Raspberry Pi 2B in ~18 ms with ZERO reboot!

Usage:
  ./tools/rexc.py examples/dino.rex --deploy 10.0.0.155
  ./tools/rexc.py examples/primes_ebt.js --deploy 10.0.0.155
"""

import argparse
import os
import re
import subprocess
import sys
import tempfile

TOKEN_SPEC = [
    ("COMMENT", r"//[^\n]*"),
    ("STR", r'"(?:[^"\\]|\\.)*"|\'(?:[^\'\\]|\\.)*\''),
    ("NUM", r"\d+"),
    ("OP", r"==|!=|<=|>=|&&|\|\||[+\-*/%<>=(){},;!]"),
    ("ID", r"[A-Za-z_][A-Za-z0-9_]*"),
    ("WS", r"\s+"),
]
TOK_RE = re.compile("|".join(f"(?P<{k}>{v})" for k, v in TOKEN_SPEC))


def tokenize(src: str) -> list[tuple[str, str]]:
    out = []
    for m in TOK_RE.finditer(src):
        k = m.lastgroup
        if k in ("WS", "COMMENT"):
            continue
        out.append((k, m.group()))
    return out


class Parser:
    def __init__(self, toks: list[tuple[str, str]]):
        self.toks = toks
        self.i = 0

    def peek(self, off: int = 0) -> tuple[str, str]:
        return self.toks[self.i + off] if self.i + off < len(self.toks) else ("EOF", "")

    def eat(self, val: str | None = None, kind: str | None = None) -> tuple[str, str]:
        t = self.peek()
        if val is not None and t[1] != val:
            raise SyntaxError(f"Expected '{val}', got {t}")
        if kind is not None and t[0] != kind:
            raise SyntaxError(f"Expected {kind}, got {t}")
        self.i += 1
        return t

    def parse_program(self):
        fns = []
        while self.peek()[0] != "EOF":
            fns.append(self.parse_fn())
        return fns

    def parse_fn(self):
        kw = self.eat(kind="ID")[1]
        if kw not in ("fn", "function"):
            raise SyntaxError(f"Expected 'fn' or 'function', got '{kw}'")
        name = self.eat(kind="ID")[1]
        self.eat("(")
        params = []
        if self.peek()[1] != ")":
            params.append(self.eat(kind="ID")[1])
            while self.peek()[1] == ",":
                self.eat(",")
                params.append(self.eat(kind="ID")[1])
        self.eat(")")
        body = self.parse_block()
        return ("fn", name, params, body)

    def parse_block(self):
        self.eat("{")
        stmts = []
        while self.peek()[1] != "}":
            stmts.append(self.parse_stmt())
        self.eat("}")
        return stmts

    def parse_stmt(self):
        t = self.peek()
        if t == ("ID", "let") or t == ("ID", "var") or t == ("ID", "const"):
            self.eat()
            name = self.eat(kind="ID")[1]
            self.eat("=")
            expr = self.parse_expr()
            self.eat(";")
            return ("let", name, expr)
        if t == ("ID", "if"):
            self.eat()
            self.eat("(")
            cond = self.parse_expr()
            self.eat(")")
            then_b = self.parse_block()
            else_b = []
            if self.peek() == ("ID", "else"):
                self.eat()
                else_b = self.parse_block()
            return ("if", cond, then_b, else_b)
        if t == ("ID", "while"):
            self.eat()
            self.eat("(")
            cond = self.parse_expr()
            self.eat(")")
            body = self.parse_block()
            return ("while", cond, body)
        if t == ("ID", "return"):
            self.eat()
            expr = None if self.peek()[1] == ";" else self.parse_expr()
            self.eat(";")
            return ("return", expr)
        if t[0] == "ID" and self.peek(1)[1] == "=":
            name = self.eat(kind="ID")[1]
            self.eat("=")
            expr = self.parse_expr()
            self.eat(";")
            return ("assign", name, expr)
        expr = self.parse_expr()
        self.eat(";")
        return ("expr", expr)

    def parse_expr(self):
        return self.parse_or()

    def parse_or(self):
        left = self.parse_and()
        while self.peek()[1] == "||":
            op = self.eat()[1]
            left = ("bin", op, left, self.parse_and())
        return left

    def parse_and(self):
        left = self.parse_cmp()
        while self.peek()[1] == "&&":
            op = self.eat()[1]
            left = ("bin", op, left, self.parse_cmp())
        return left

    def parse_cmp(self):
        left = self.parse_add()
        while self.peek()[1] in ("==", "!=", "<", "<=", ">", ">="):
            op = self.eat()[1]
            left = ("bin", op, left, self.parse_add())
        return left

    def parse_add(self):
        left = self.parse_mul()
        while self.peek()[1] in ("+", "-"):
            op = self.eat()[1]
            left = ("bin", op, left, self.parse_mul())
        return left

    def parse_mul(self):
        left = self.parse_unary()
        while self.peek()[1] in ("*", "/", "%"):
            op = self.eat()[1]
            left = ("bin", op, left, self.parse_unary())
        return left

    def parse_unary(self):
        if self.peek()[1] in ("-", "!"):
            op = self.eat()[1]
            return ("unary", op, self.parse_unary())
        return self.parse_primary()

    def parse_primary(self):
        t = self.peek()
        if t[0] == "NUM":
            self.eat()
            return ("num", int(t[1]))
        if t[0] == "STR":
            self.eat()
            return ("str", t[1][1:-1])
        if t[1] == "(":
            self.eat("(")
            e = self.parse_expr()
            self.eat(")")
            return e
        if t[0] == "ID":
            name = self.eat()[1]
            if self.peek()[1] == "(":
                self.eat("(")
                args = []
                if self.peek()[1] != ")":
                    args.append(self.parse_expr())
                    while self.peek()[1] == ",":
                        self.eat(",")
                        args.append(self.parse_expr())
                self.eat(")")
                return ("call", name, args)
            return ("var", name)
        raise SyntaxError(f"Unexpected token {t}")


def emit_zig_expr(e) -> str:
    k = e[0]
    if k == "num":
        return f"@as(i32, {e[1]})"
    if k == "var":
        return f"v_{e[1]}"
    if k == "unary":
        if e[1] == "-":
            return f"(-({emit_zig_expr(e[2])}))"
        return f"@as(i32, @intFromBool(({emit_zig_expr(e[2])}) == 0))"
    if k == "bin":
        op, a, b = e[1], emit_zig_expr(e[2]), emit_zig_expr(e[3])
        if op == "+":
            return f"({a} +% {b})"
        if op == "-":
            return f"({a} -% {b})"
        if op == "*":
            return f"({a} *% {b})"
        if op == "/":
            return f"@divTrunc({a}, {b})"
        if op == "%":
            return f"@rem({a}, {b})"
        if op in ("==", "!=", "<", "<=", ">", ">="):
            return f"@as(i32, @intFromBool({a} {op} {b}))"
        if op == "&&":
            return f"@as(i32, @intFromBool(({a} != 0) and ({b} != 0)))"
        if op == "||":
            return f"@as(i32, @intFromBool(({a} != 0) or ({b} != 0)))"
    if k == "call":
        name, args = e[1], e[2]
        if name == "pid":
            return "@as(i32, @intCast(posix.getpid()))"
        if name == "cpu":
            return "@as(i32, @intCast(posix.sched_getcpu()))"
        if name == "now_ms":
            return "@as(i32, @intCast(posix.clock_us() / 1000))"
        if name == "sleep":
            return f"blk: {{ posix.usleep(@as(u32, @intCast(@max({emit_zig_expr(args[0])}, 0))) * 1000); break :blk @as(i32, 0); }}"
        if name == "yield":
            return "blk: { posix.sched_yield(); break :blk @as(i32, 0); }"
        return f"fn_{name}(" + ", ".join(emit_zig_expr(a) for a in args) + ")"
    raise ValueError(f"Unsupported expr {e}")


def emit_zig_stmts(stmts, indent="    ") -> str:
    lines = []
    for s in stmts:
        k = s[0]
        if k == "let":
            lines.append(f"{indent}var v_{s[1]}: i32 = {emit_zig_expr(s[2])};")
            lines.append(f"{indent}_ = &v_{s[1]};")
        elif k == "assign":
            lines.append(f"{indent}v_{s[1]} = {emit_zig_expr(s[2])};")
        elif k == "if":
            lines.append(f"{indent}if (({emit_zig_expr(s[1])}) != 0) {{")
            lines.append(emit_zig_stmts(s[2], indent + "    "))
            if s[3]:
                lines.append(f"{indent}}} else {{")
                lines.append(emit_zig_stmts(s[3], indent + "    "))
            lines.append(f"{indent}}}")
        elif k == "while":
            lines.append(f"{indent}while (({emit_zig_expr(s[1])}) != 0) {{")
            lines.append(emit_zig_stmts(s[2], indent + "    "))
            lines.append(f"{indent}}}")
        elif k == "return":
            val = emit_zig_expr(s[1]) if s[1] is not None else "@as(i32, 0)"
            lines.append(f"{indent}return {val};")
        elif k == "expr":
            e = s[1]
            if e[0] == "call" and e[1] in ("print", "log"):
                lines.append(f"{indent}{{ var _mb: [160]u8 = undefined; var _mp: usize = 0;")
                for arg in e[2]:
                    if arg[0] == "str":
                        esc = arg[1].replace("\\", "\\\\").replace('"', '\\"')
                        lines.append(f'{indent}  putStr(&_mb, &_mp, "{esc}");')
                    else:
                        lines.append(f"{indent}  putI32(&_mb, &_mp, {emit_zig_expr(arg)});")
                lines.append(f'{indent}  putStr(&_mb, &_mp, "\\n"); _ = posix.write(1, _mb[0.._mp]); }}')
            else:
                lines.append(f"{indent}_ = {emit_zig_expr(e)};")
    return "\n".join(lines)


def compile_to_zig(src: str, app_name: str, desc: str) -> str:
    fns = Parser(tokenize(src)).parse_program()
    fn_code = []
    for _, name, params, body in fns:
        sig = ", ".join(f"v_{p}: i32" for p in params)
        tail = "" if (body and body[-1][0] == "return") else "\n    return 0;"
        fn_code.append(f"fn fn_{name}({sig}) i32 {{\n{emit_zig_stmts(body)}{tail}\n}}")

    return f"""// Auto-generated by REXC (REMOX .rex / JS-EBT Native ARMv7 Compiler!)
const std = @import("std");
const posix = @import("remox_posix");

export const rapp_header linksection(".rapp_header") = posix.RappHeader{{
    .name = posix.padName("{app_name[:22]}"),
    .desc = posix.padDesc("{desc[:14]}"),
}};

pub fn panic(_: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {{
    posix.exit(-1);
}}

fn putStr(buf: []u8, pos: *usize, s: []const u8) void {{
    for (s) |c| {{ if (pos.* < buf.len) {{ buf[pos.*] = c; pos.* += 1; }} }}
}}

fn putI32(buf: []u8, pos: *usize, val: i32) void {{
    var v: u32 = if (val < 0) blk: {{ putStr(buf, pos, "-"); break :blk @intCast(-val); }} else @intCast(val);
    var tmp: [12]u8 = undefined;
    var n: usize = 0;
    if (v == 0) {{ tmp[0] = '0'; n = 1; }} else {{ while (v > 0 and n < 12) : (n += 1) {{ tmp[n] = @intCast('0' + (v % 10)); v /= 10; }} }}
    while (n > 0) {{ n -= 1; if (pos.* < buf.len) {{ buf[pos.*] = tmp[n]; pos.* += 1; }} }}
}}

{chr(10).join(fn_code)}

export fn _rapp_entry(_: *const posix.RemoxApi) linksection(".text.entry") callconv(.c) void {{
    const rc = fn_main();
    posix.exit(rc);
}}
"""


def main() -> None:
    ap = argparse.ArgumentParser(description="REXC — REX & JavaScript-EBT Native ARMv7 .rapp Compiler")
    ap.add_argument("source", help="Input .rex or .js source file")
    ap.add_argument("-o", "--out", help="Output .rapp path")
    ap.add_argument("--deploy", help="Target Pi IP to live-install (~18ms) and spawn immediately!")
    args = ap.parse_args()

    repo = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    base = os.path.splitext(os.path.basename(args.source))[0]
    ext = os.path.splitext(args.source)[1].lower()
    desc = "JS-EBT native" if ext == ".js" else "REX native"
    out_rapp = args.out or os.path.join(repo, "zig-out", "bin", f"{base}.rapp")
    os.makedirs(os.path.dirname(out_rapp), exist_ok=True)

    src = open(args.source, "r", encoding="utf-8").read()
    zig_src = compile_to_zig(src, base, desc)

    with tempfile.TemporaryDirectory() as td:
        zig_file = os.path.join(td, f"{base}.zig")
        elf_file = os.path.join(td, f"{base}.elf")
        with open(zig_file, "w", encoding="utf-8") as f:
            f.write(zig_src)

        cmd = [
            "zig", "build-exe",
            "-target", "arm-freestanding-eabihf",
            "-mcpu", "cortex_a7",
            "-Ofast", "-fPIC", "-fno-stack-check", "-fno-stack-protector",
            "-fentry=_rapp_entry", "-static",
            "--script", os.path.join(repo, "apps", "rapp.ld"),
            "--dep", "remox_posix",
            f"-Mroot={zig_file}",
            f"-Mremox_posix={os.path.join(repo, 'apps', 'remox_posix.zig')}",
            f"-femit-bin={elf_file}",
        ]
        subprocess.run(cmd, check=True)
        subprocess.run(["zig", "objcopy", "-O", "binary", elf_file, out_rapp], check=True)

    sz = os.path.getsize(out_rapp)
    print(f"[REXC] Compiled {args.source} ({desc}) -> {out_rapp} ({sz} B native ARMv7 Cortex-A7!)")

    if args.deploy:
        remo = os.path.join(repo, "tools", "remo.py")
        subprocess.run([sys.executable, remo, "--ip", args.deploy, "install", out_rapp], check=True)
        subprocess.run([sys.executable, remo, "--ip", args.deploy, "run", base], check=True)


if __name__ == "__main__":
    main()
