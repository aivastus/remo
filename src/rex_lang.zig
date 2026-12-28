//! REMOX-EBT (Early-Before-Translation) Native Programming Language Compiler (.rex -> ARMv7-A)!
//! Zero LLVM, zero external assembler, zero libc:
//!   Compiles JS-like `.rex` source code ON-DEVICE in <0.5 ms directly into native 32-bit
//!   ARMv7-A machine code, flushes L1/L2 D-cache + I-cache, and executes at full 1.0 GHz!
//!
//! Syntax:
//!   fn render(fb, w, h, tick, sinlut) {
//!     let y = 0;
//!     while (y < h) {
//!       fb[y * w + x] = (r << 16) | (g << 8) | b;
//!       let s = i16(sinlut, (x + tick) & 2047);
//!     }
//!     return w * h;
//!   }

const std = @import("std");
const hw = @import("hw.zig");

// Executable 64 KB JIT/EBT native code arena in cached WBWA kernel RAM (Domain 0, executable!)
const MAX_INSNS: usize = 16384;
var jit_code: [MAX_INSNS]u32 align(64) = undefined;

pub const CompiledFn5 = *const fn (u32, u32, u32, u32, u32) callconv(.c) i32;

pub const CompileResult = struct {
    ok: bool = false,
    entry: ?CompiledFn5 = null,
    insn_count: usize = 0,
    compile_us: u32 = 0,
    err_len: usize = 0,
    err: [128]u8 = @splat(0),

    pub fn errSlice(self: *const CompileResult) []const u8 {
        return self.err[0..self.err_len];
    }
};

const TokKind = enum {
    eof,
    ident,
    number,
    kw_fn,
    kw_let,
    kw_if,
    kw_else,
    kw_while,
    kw_return,
    lparen,
    rparen,
    lbrace,
    rbrace,
    lbrack,
    rbrack,
    comma,
    semi,
    assign,
    plus,
    minus,
    star,
    slash,
    amp,
    pipe,
    caret,
    tilde,
    shl,
    shr,
    ushr,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
};

const Token = struct {
    kind: TokKind,
    text: []const u8,
    num: u32 = 0,
};

const Local = struct {
    name: []const u8,
    fp_off: u32, // Negative offset from fp (r11): 4, 8, 12, ...
};

const Compiler = struct {
    src: []const u8,
    pos: usize = 0,
    tok: Token = .{ .kind = .eof, .text = "" },
    pc: usize = 0,
    locals: [32]Local = undefined,
    local_count: usize = 0,
    had_err: bool = false,
    err_buf: [128]u8 = @splat(0),
    err_len: usize = 0,

    fn fail(self: *Compiler, msg: []const u8) void {
        if (self.had_err) return;
        self.had_err = true;
        const n = @min(msg.len, self.err_buf.len);
        @memcpy(self.err_buf[0..n], msg[0..n]);
        self.err_len = n;
    }

    fn emit(self: *Compiler, insn: u32) void {
        if (self.had_err) return;
        if (self.pc >= MAX_INSNS) {
            self.fail("REX code buffer overflow");
            return;
        }
        jit_code[self.pc] = insn;
        self.pc += 1;
    }

    fn skipWs(self: *Compiler) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.pos += 1;
            } else if (c == '/' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '/') {
                self.pos += 2;
                while (self.pos < self.src.len and self.src[self.pos] != '\n') : (self.pos += 1) {}
            } else if (c == '/' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '*') {
                self.pos += 2;
                while (self.pos + 1 < self.src.len and !(self.src[self.pos] == '*' and self.src[self.pos + 1] == '/')) : (self.pos += 1) {}
                if (self.pos + 1 < self.src.len) self.pos += 2;
            } else break;
        }
    }

    fn nextTok(self: *Compiler) void {
        self.skipWs();
        if (self.pos >= self.src.len) {
            self.tok = .{ .kind = .eof, .text = "" };
            return;
        }
        const start = self.pos;
        const c = self.src[self.pos];

        // Identifier / keyword
        if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_') {
            while (self.pos < self.src.len) {
                const ch = self.src[self.pos];
                if ((ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_') {
                    self.pos += 1;
                } else break;
            }
            const t = self.src[start..self.pos];
            const k: TokKind = if (std.mem.eql(u8, t, "fn") or std.mem.eql(u8, t, "function")) .kw_fn else if (std.mem.eql(u8, t, "let") or std.mem.eql(u8, t, "var") or std.mem.eql(u8, t, "const")) .kw_let else if (std.mem.eql(u8, t, "if")) .kw_if else if (std.mem.eql(u8, t, "else")) .kw_else else if (std.mem.eql(u8, t, "while")) .kw_while else if (std.mem.eql(u8, t, "return")) .kw_return else .ident;
            self.tok = .{ .kind = k, .text = t };
            return;
        }

        // Number (decimal or 0x hex)
        if (c >= '0' and c <= '9') {
            var val: u32 = 0;
            if (c == '0' and self.pos + 1 < self.src.len and (self.src[self.pos + 1] == 'x' or self.src[self.pos + 1] == 'X')) {
                self.pos += 2;
                while (self.pos < self.src.len) {
                    const ch = self.src[self.pos];
                    if (ch >= '0' and ch <= '9') {
                        val = (val << 4) | (ch - '0');
                    } else if (ch >= 'a' and ch <= 'f') {
                        val = (val << 4) | (ch - 'a' + 10);
                    } else if (ch >= 'A' and ch <= 'F') {
                        val = (val << 4) | (ch - 'A' + 10);
                    } else break;
                    self.pos += 1;
                }
            } else {
                while (self.pos < self.src.len and self.src[self.pos] >= '0' and self.src[self.pos] <= '9') {
                    val = val *% 10 +% (self.src[self.pos] - '0');
                    self.pos += 1;
                }
            }
            self.tok = .{ .kind = .number, .text = self.src[start..self.pos], .num = val };
            return;
        }

        // Multi-char operators
        self.pos += 1;
        const n1: u8 = if (self.pos < self.src.len) self.src[self.pos] else 0;
        const n2: u8 = if (self.pos + 1 < self.src.len) self.src[self.pos + 1] else 0;

        if (c == '=' and n1 == '=') {
            self.pos += 1;
            self.tok = .{ .kind = .eq, .text = "==" };
            return;
        }
        if (c == '!' and n1 == '=') {
            self.pos += 1;
            self.tok = .{ .kind = .ne, .text = "!=" };
            return;
        }
        if (c == '<' and n1 == '<') {
            self.pos += 1;
            self.tok = .{ .kind = .shl, .text = "<<" };
            return;
        }
        if (c == '<' and n1 == '=') {
            self.pos += 1;
            self.tok = .{ .kind = .le, .text = "<=" };
            return;
        }
        if (c == '>' and n1 == '>' and n2 == '>') {
            self.pos += 2;
            self.tok = .{ .kind = .ushr, .text = ">>>" };
            return;
        }
        if (c == '>' and n1 == '>') {
            self.pos += 1;
            self.tok = .{ .kind = .shr, .text = ">>" };
            return;
        }
        if (c == '>' and n1 == '=') {
            self.pos += 1;
            self.tok = .{ .kind = .ge, .text = ">=" };
            return;
        }

        const k: TokKind = switch (c) {
            '(' => .lparen,
            ')' => .rparen,
            '{' => .lbrace,
            '}' => .rbrace,
            '[' => .lbrack,
            ']' => .rbrack,
            ',' => .comma,
            ';' => .semi,
            '=' => .assign,
            '+' => .plus,
            '-' => .minus,
            '*' => .star,
            '/' => .slash,
            '&' => .amp,
            '|' => .pipe,
            '^' => .caret,
            '~' => .tilde,
            '<' => .lt,
            '>' => .gt,
            else => {
                self.fail("Unexpected character in .rex source");
                return;
            },
        };
        self.tok = .{ .kind = k, .text = self.src[start..self.pos] };
    }

    fn expect(self: *Compiler, k: TokKind, msg: []const u8) void {
        if (self.tok.kind != k) {
            self.fail(msg);
            return;
        }
        self.nextTok();
    }

    fn findLocal(self: *const Compiler, name: []const u8) ?u32 {
        for (self.locals[0..self.local_count]) |loc| {
            if (std.mem.eql(u8, loc.name, name)) return loc.fp_off;
        }
        return null;
    }

    fn addLocal(self: *Compiler, name: []const u8) u32 {
        if (self.findLocal(name)) |off| return off;
        if (self.local_count >= self.locals.len) {
            self.fail("Too many locals (max 32)");
            return 4;
        }
        const off: u32 = @intCast((self.local_count + 1) * 4);
        self.locals[self.local_count] = .{ .name = name, .fp_off = off };
        self.local_count += 1;
        return off;
    }

    // ---- ARMv7-A Instruction Helpers ----

    fn emitLoadImm(self: *Compiler, rd: u32, val: u32) void {
        const lo: u32 = val & 0xFFFF;
        const hi: u32 = (val >> 16) & 0xFFFF;
        // MOVW rd, #lo
        self.emit(0xE300_0000 | ((lo >> 12) << 16) | (rd << 12) | (lo & 0xFFF));
        if (hi != 0) {
            // MOVT rd, #hi
            self.emit(0xE340_0000 | ((hi >> 12) << 16) | (rd << 12) | (hi & 0xFFF));
        }
    }

    fn emitPushR0(self: *Compiler) void {
        self.emit(0xE52D_0004); // STR r0, [sp, #-4]!
    }

    fn emitPopR1(self: *Compiler) void {
        self.emit(0xE49D_1004); // LDR r1, [sp], #4
    }

    fn emitPopR2(self: *Compiler) void {
        self.emit(0xE49D_2004); // LDR r2, [sp], #4
    }

    fn emitLoadLocal(self: *Compiler, off: u32) void {
        self.emit(0xE51B_0000 | (off & 0xFFF)); // LDR r0, [fp, #-off]
    }

    fn emitStoreLocal(self: *Compiler, off: u32) void {
        self.emit(0xE50B_0000 | (off & 0xFFF)); // STR r0, [fp, #-off]
    }

    fn patchBranch(self: *Compiler, idx: usize, cond: u32, target: usize) void {
        _ = self;
        const rel: i32 = @as(i32, @intCast(target)) - (@as(i32, @intCast(idx)) + 2);
        const imm24: u32 = @as(u32, @bitCast(rel)) & 0x00FF_FFFF;
        jit_code[idx] = (cond << 28) | 0x0A00_0000 | imm24;
    }

    fn emitEpilogue(self: *Compiler) void {
        self.emit(0xE1A0_D00B); // MOV sp, fp
        self.emit(0xE8BD_9FF0); // POP {r4-r11, r12, pc}
    }

    // ---- Expression Parser (result always lands in r0!) ----

    fn parseExpr(self: *Compiler) void {
        self.parseBitOr();
    }

    fn parseBitOr(self: *Compiler) void {
        self.parseBitXor();
        while (!self.had_err and self.tok.kind == .pipe) {
            self.nextTok();
            self.emitPushR0();
            self.parseBitXor();
            self.emitPopR1();
            self.emit(0xE181_0000); // ORR r0, r1, r0
        }
    }

    fn parseBitXor(self: *Compiler) void {
        self.parseBitAnd();
        while (!self.had_err and self.tok.kind == .caret) {
            self.nextTok();
            self.emitPushR0();
            self.parseBitAnd();
            self.emitPopR1();
            self.emit(0xE021_0000); // EOR r0, r1, r0
        }
    }

    fn parseBitAnd(self: *Compiler) void {
        self.parseCmp();
        while (!self.had_err and self.tok.kind == .amp) {
            self.nextTok();
            self.emitPushR0();
            self.parseCmp();
            self.emitPopR1();
            self.emit(0xE001_0000); // AND r0, r1, r0
        }
    }

    fn parseCmp(self: *Compiler) void {
        self.parseShift();
        while (!self.had_err) {
            const cond: ?u32 = switch (self.tok.kind) {
                .eq => 0x0, // EQ
                .ne => 0x1, // NE
                .lt => 0xB, // LT
                .le => 0xD, // LE
                .gt => 0xC, // GT
                .ge => 0xA, // GE
                else => null,
            };
            const c = cond orelse break;
            self.nextTok();
            self.emitPushR0();
            self.parseShift();
            self.emitPopR1();
            self.emit(0xE151_0000); // CMP r1, r0
            self.emit(0xE3A0_0000); // MOV r0, #0
            self.emit((c << 28) | 0x03A0_0001); // MOV<cond> r0, #1
        }
    }

    fn parseShift(self: *Compiler) void {
        self.parseAdd();
        while (!self.had_err) {
            const op: ?u32 = switch (self.tok.kind) {
                .shl => 0xE1A0_0011, // MOV r0, r1, LSL r0
                .ushr => 0xE1A0_0031, // MOV r0, r1, LSR r0
                .shr => 0xE1A0_0051, // MOV r0, r1, ASR r0
                else => null,
            };
            const insn = op orelse break;
            self.nextTok();
            self.emitPushR0();
            self.parseAdd();
            self.emitPopR1();
            self.emit(insn);
        }
    }

    fn parseAdd(self: *Compiler) void {
        self.parseMul();
        while (!self.had_err and (self.tok.kind == .plus or self.tok.kind == .minus)) {
            const is_add = (self.tok.kind == .plus);
            self.nextTok();
            self.emitPushR0();
            self.parseMul();
            self.emitPopR1();
            self.emit(if (is_add) 0xE081_0000 else 0xE041_0000); // ADD / SUB r0, r1, r0
        }
    }

    fn parseMul(self: *Compiler) void {
        self.parseUnary();
        while (!self.had_err and (self.tok.kind == .star or self.tok.kind == .slash)) {
            const is_mul = (self.tok.kind == .star);
            self.nextTok();
            self.emitPushR0();
            self.parseUnary();
            self.emitPopR1();
            if (is_mul) {
                self.emit(0xE002_0091); // MUL r2, r1, r0 (Rd!=Rm safe!)
                self.emit(0xE1A0_0002); // MOV r0, r2
            } else {
                // Safe hardware ARMv7VE SDIV with divide-by-zero guard
                self.emit(0xE350_0000); // CMP r0, #0
                self.emit(0x03A0_0001); // MOVEQ r0, #1
                self.emit(0xE710_F011); // SDIV r0, r1, r0
            }
        }
    }

    fn parseUnary(self: *Compiler) void {
        if (self.tok.kind == .minus) {
            self.nextTok();
            self.parseUnary();
            self.emit(0xE260_0000); // RSB r0, r0, #0
            return;
        }
        if (self.tok.kind == .tilde) {
            self.nextTok();
            self.parseUnary();
            self.emit(0xE1E0_0000); // MVN r0, r0
            return;
        }
        self.parsePrimary();
    }

    fn parsePrimary(self: *Compiler) void {
        if (self.had_err) return;
        switch (self.tok.kind) {
            .number => {
                const v = self.tok.num;
                self.nextTok();
                self.emitLoadImm(0, v);
            },
            .lparen => {
                self.nextTok();
                self.parseExpr();
                self.expect(.rparen, "Expected ')'");
            },
            .ident => {
                const name = self.tok.text;
                self.nextTok();
                // Built-in intrinsics: i16(ptr, idx) for signed 16-bit LUT reads, abs(x)!
                if (self.tok.kind == .lparen) {
                    if (std.mem.eql(u8, name, "i16")) {
                        self.nextTok();
                        self.parseExpr(); // base ptr -> r0
                        self.emitPushR0();
                        self.expect(.comma, "Expected ',' in i16(ptr, idx)");
                        self.parseExpr(); // idx -> r0
                        self.expect(.rparen, "Expected ')' after i16(...)");
                        self.emitPopR1(); // r1 = base
                        self.emit(0xE081_1080); // ADD r1, r1, r0, LSL #1
                        self.emit(0xE1D1_00F0); // LDRSH r0, [r1, #0]
                        return;
                    }
                    if (std.mem.eql(u8, name, "abs")) {
                        self.nextTok();
                        self.parseExpr();
                        self.expect(.rparen, "Expected ')' after abs(...)");
                        self.emit(0xE350_0000); // CMP r0, #0
                        self.emit(0xB260_0000); // RSBLT r0, r0, #0
                        return;
                    }
                    self.fail("Unknown builtin function (supported: i16, abs)");
                    return;
                }
                const off = self.findLocal(name) orelse {
                    self.fail("Undefined variable in .rex");
                    return;
                };
                self.emitLoadLocal(off);
                // 32-bit array element read: arr[idx]
                if (self.tok.kind == .lbrack) {
                    self.nextTok();
                    self.emitPushR0(); // base ptr
                    self.parseExpr(); // idx -> r0
                    self.expect(.rbrack, "Expected ']'");
                    self.emitPopR1(); // base ptr -> r1
                    self.emit(0xE791_0100); // LDR r0, [r1, r0, LSL #2]
                }
            },
            else => self.fail("Expected expression"),
        }
    }

    // ---- Statement Parser ----

    fn parseBlock(self: *Compiler) void {
        self.expect(.lbrace, "Expected '{'");
        while (!self.had_err and self.tok.kind != .rbrace and self.tok.kind != .eof) {
            self.parseStmt();
        }
        self.expect(.rbrace, "Expected '}'");
    }

    fn parseStmt(self: *Compiler) void {
        if (self.had_err) return;
        switch (self.tok.kind) {
            .kw_let => {
                self.nextTok();
                if (self.tok.kind != .ident) {
                    self.fail("Expected variable name after let");
                    return;
                }
                const off = self.addLocal(self.tok.text);
                self.nextTok();
                self.expect(.assign, "Expected '=' in let declaration");
                self.parseExpr();
                self.emitStoreLocal(off);
                if (self.tok.kind == .semi) self.nextTok();
            },
            .kw_return => {
                self.nextTok();
                if (self.tok.kind != .semi and self.tok.kind != .rbrace) {
                    self.parseExpr();
                } else {
                    self.emitLoadImm(0, 0);
                }
                if (self.tok.kind == .semi) self.nextTok();
                self.emitEpilogue();
            },
            .kw_if => {
                self.nextTok();
                self.expect(.lparen, "Expected '(' after if");
                self.parseExpr();
                self.expect(.rparen, "Expected ')' after if condition");
                self.emit(0xE350_0000); // CMP r0, #0
                const br_false = self.pc;
                self.emit(0); // Placeholder BEQ else/end
                self.parseBlock();
                if (self.tok.kind == .kw_else) {
                    self.nextTok();
                    const br_end = self.pc;
                    self.emit(0); // Placeholder B end
                    self.patchBranch(br_false, 0x0, self.pc); // BEQ else
                    self.parseBlock();
                    self.patchBranch(br_end, 0xE, self.pc); // B end
                } else {
                    self.patchBranch(br_false, 0x0, self.pc); // BEQ end
                }
            },
            .kw_while => {
                self.nextTok();
                const loop_top = self.pc;
                self.expect(.lparen, "Expected '(' after while");
                self.parseExpr();
                self.expect(.rparen, "Expected ')' after while condition");
                self.emit(0xE350_0000); // CMP r0, #0
                const br_exit = self.pc;
                self.emit(0); // Placeholder BEQ exit
                self.parseBlock();
                const br_back = self.pc;
                self.emit(0);
                self.patchBranch(br_back, 0xE, loop_top); // B loop_top
                self.patchBranch(br_exit, 0x0, self.pc); // BEQ exit
            },
            .ident => {
                const name = self.tok.text;
                self.nextTok();
                const off = self.findLocal(name) orelse {
                    self.fail("Undefined assignment target");
                    return;
                };
                if (self.tok.kind == .lbrack) {
                    // Array store: arr[idx] = val;
                    self.nextTok();
                    self.emitLoadLocal(off);
                    self.emitPushR0(); // base
                    self.parseExpr(); // idx -> r0
                    self.expect(.rbrack, "Expected ']'");
                    self.emitPushR0(); // idx
                    self.expect(.assign, "Expected '=' after arr[idx]");
                    self.parseExpr(); // val -> r0
                    self.emitPopR1(); // idx -> r1
                    self.emitPopR2(); // base -> r2
                    self.emit(0xE782_0101); // STR r0, [r2, r1, LSL #2]
                } else {
                    self.expect(.assign, "Expected '='");
                    self.parseExpr();
                    self.emitStoreLocal(off);
                }
                if (self.tok.kind == .semi) self.nextTok();
            },
            .semi => self.nextTok(),
            else => self.fail("Unexpected token in statement"),
        }
    }

    fn compileFunction(self: *Compiler) void {
        self.nextTok();
        if (self.tok.kind == .kw_fn) {
            self.nextTok();
            if (self.tok.kind == .ident) self.nextTok(); // optional fn name
            self.expect(.lparen, "Expected '(' after fn");
            var params: [5]u32 = undefined;
            var pcnt: usize = 0;
            while (!self.had_err and self.tok.kind != .rparen and self.tok.kind != .eof) {
                if (self.tok.kind != .ident) {
                    self.fail("Expected parameter name");
                    return;
                }
                if (pcnt < 5) {
                    params[pcnt] = self.addLocal(self.tok.text);
                    pcnt += 1;
                }
                self.nextTok();
                if (self.tok.kind == .comma) self.nextTok();
            }
            self.expect(.rparen, "Expected ')' after params");

            // ARMv7 AAPCS Prologue (10 regs pushed = 40 bytes -> 8-byte aligned!)
            self.emit(0xE92D_5FF0); // PUSH {r4-r11, r12, lr}
            self.emit(0xE1A0_B00D); // MOV fp, sp
            self.emit(0xE24D_D080); // SUB sp, sp, #128 (32 local slots!)

            // Spill r0..r3 (and 5th stack arg at [fp, #40]) into local slots
            if (pcnt > 0) self.emit(0xE50B_0000 | params[0]); // STR r0, [fp, #-off0]
            if (pcnt > 1) self.emit(0xE50B_1000 | params[1]); // STR r1, [fp, #-off1]
            if (pcnt > 2) self.emit(0xE50B_2000 | params[2]); // STR r2, [fp, #-off2]
            if (pcnt > 3) self.emit(0xE50B_3000 | params[3]); // STR r3, [fp, #-off3]
            if (pcnt > 4) {
                self.emit(0xE59B_0028); // LDR r0, [fp, #40]
                self.emit(0xE50B_0000 | params[4]); // STR r0, [fp, #-off4]
            }

            self.parseBlock();
            // Implicit `return 0;` fallback
            self.emitLoadImm(0, 0);
            self.emitEpilogue();
        } else {
            // Expression/statement shorthand (auto-wrapped as `fn main() { ... }`)
            self.emit(0xE92D_5FF0);
            self.emit(0xE1A0_B00D);
            self.emit(0xE24D_D080);
            self.parseExpr();
            self.emitEpilogue();
        }
    }
};

/// Clean D-cache to PoU & invalidate I-cache so Cortex-A7 executes fresh JIT ARMv7 instructions!
fn flushJitCaches(insn_count: usize) void {
    if (!hw.IS_ARMV7) return;
    const start = @intFromPtr(&jit_code[0]) & ~@as(usize, 31);
    const end = @intFromPtr(&jit_code[0]) + insn_count * 4 + 64;
    var a = start;
    while (a < end) : (a += 32) {
        asm volatile ("mcr p15, 0, %[addr], c7, c11, 1" // DCCMVAU
            :
            : [addr] "r" (@as(u32, @truncate(a))),
            : .{ .memory = true }
        );
    }
    hw.dsb();
    asm volatile ("mcr p15, 0, %[z], c7, c5, 0" // ICIALLU
        :
        : [z] "r" (@as(u32, 0)),
        : .{ .memory = true }
    );
    asm volatile ("mcr p15, 0, %[z], c7, c5, 6" // BPIALL
        :
        : [z] "r" (@as(u32, 0)),
        : .{ .memory = true }
    );
    hw.dsb();
    hw.isb();
}

/// Compile `.rex` source code live ON-DEVICE into native ARMv7-A machine code!
pub fn compile(src: []const u8) CompileResult {
    var out: CompileResult = .{};
    if (!hw.IS_ARMV7) {
        const msg = "REX-EBT native ARMv7 compiler requires Pi 2/3";
        @memcpy(out.err[0..msg.len], msg);
        out.err_len = msg.len;
        return out;
    }
    const t0 = hw.nowUs();
    var c: Compiler = .{ .src = src };
    c.compileFunction();
    const dt: u32 = @intCast(hw.nowUs() -% t0);

    if (c.had_err) {
        @memcpy(out.err[0..c.err_len], c.err_buf[0..c.err_len]);
        out.err_len = c.err_len;
        return out;
    }

    flushJitCaches(c.pc);
    out.ok = true;
    out.entry = @ptrFromInt(@intFromPtr(&jit_code[0]));
    out.insn_count = c.pc;
    out.compile_us = dt;
    return out;
}

/// Built-in 60 FPS 16:9 Widescreen Demo Shader written 100% in REMOX `.rex` source code!
/// Compiled live ON THE RASPBERRY PI into bare-metal ARMv7 machine code in <0.5 ms!
pub const DEMO_SHADER_REX: []const u8 =
    \\// REMOX Native Language (.rex) -> Compiled ON-DEVICE to ARMv7-A Machine Code!
    \\// 16:9 Widescreen (424x256) Amiga Copper Plasma + Interference Tunnel @ 60 FPS!
    \\fn render(fb, w, h, tick, sinlut) {
    \\  let y = 0;
    \\  let t1 = tick * 9;
    \\  let t2 = tick * 13;
    \\  let t3 = tick * 5;
    \\  let cx = w >> 1;
    \\  let cy = h >> 1;
    \\  while (y < h) {
    \\    let dy = y - cy;
    \\    let dy2 = dy * dy;
    \\    let sy = i16(sinlut, (y * 11 + t1) & 2047);
    \\    let row = y * w;
    \\    let x = 0;
    \\    while (x < w) {
    \\      let dx = x - cx;
    \\      let dist = (dx * dx + dy2) >> 4;
    \\      let s1 = i16(sinlut, (x * 7 - t2) & 2047);
    \\      let s2 = i16(sinlut, (dist * 3 - t1 * 2) & 2047);
    \\      let s3 = i16(sinlut, ((x + y) * 5 + t3) & 2047);
    \\      let v = (s1 + sy + s2 + s3) >> 4;
    \\      let r = (i16(sinlut, (v * 3 + t3) & 2047) + 256) >> 1;
    \\      let g = (i16(sinlut, (v * 3 + 680 + t3) & 2047) + 256) >> 1;
    \\      let b = (i16(sinlut, (v * 3 + 1360 + t3) & 2047) + 256) >> 1;
    \\      if (r < 0) { r = 0; }
    \\      if (r > 255) { r = 255; }
    \\      if (g < 0) { g = 0; }
    \\      if (g > 255) { g = 255; }
    \\      if (b < 0) { b = 0; }
    \\      if (b > 255) { b = 255; }
    \\      fb[row + x] = 0xFF000000 | (r << 16) | (g << 8) | b;
    \\      x = x + 1;
    \\    }
    \\    y = y + 1;
    \\  }
    \\  return w * h;
    \\}
;
