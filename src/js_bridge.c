// REMOX-JS Bridge: QuickJS ES2023 + minimal C vsnprintf/snprintf + native REMOX bindings!
#include <stdarg.h>
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include "quickjs.h"

// ============================================================================
// 1. Minimal freestanding vsnprintf / snprintf / printf for QuickJS internals
// ============================================================================
static void out_ch(char *buf, size_t size, size_t *pos, char c) {
    if (*pos + 1 < size) buf[*pos] = c;
    (*pos)++;
}

static void out_str(char *buf, size_t size, size_t *pos, const char *s, int width, int prec, int left, char pad) {
    if (!s) s = "(null)";
    size_t len = strlen(s);
    if (prec >= 0 && (size_t)prec < len) len = (size_t)prec;
    if (!left) {
        for (int i = (int)len; i < width; i++) out_ch(buf, size, pos, pad);
    }
    for (size_t i = 0; i < len; i++) out_ch(buf, size, pos, s[i]);
    if (left) {
        for (int i = (int)len; i < width; i++) out_ch(buf, size, pos, ' ');
    }
}

static void out_uint(char *buf, size_t size, size_t *pos, uint64_t v, int base, int upper, int neg, int width, int left, char pad) {
    const char *digs = upper ? "0123456789ABCDEF" : "0123456789abcdef";
    char tmp[32];
    int n = 0;
    if (v == 0) tmp[n++] = '0';
    else while (v > 0 && n < 31) { tmp[n++] = digs[v % (uint64_t)base]; v /= (uint64_t)base; }
    int total = n + (neg ? 1 : 0);
    if (!left && pad == ' ') {
        for (int i = total; i < width; i++) out_ch(buf, size, pos, ' ');
    }
    if (neg) out_ch(buf, size, pos, '-');
    if (!left && pad == '0') {
        for (int i = total; i < width; i++) out_ch(buf, size, pos, '0');
    }
    while (n > 0) out_ch(buf, size, pos, tmp[--n]);
    if (left) {
        for (int i = total; i < width; i++) out_ch(buf, size, pos, ' ');
    }
}

int vsnprintf(char *buf, size_t size, const char *fmt, va_list ap) {
    size_t pos = 0;
    for (; *fmt; fmt++) {
        if (*fmt != '%') { out_ch(buf, size, &pos, *fmt); continue; }
        fmt++;
        int left = 0, width = 0, prec = -1, lng = 0;
        char pad = ' ';
        while (*fmt == '-' || *fmt == '0' || *fmt == '+' || *fmt == ' ' || *fmt == '#') {
            if (*fmt == '-') left = 1;
            else if (*fmt == '0') pad = '0';
            fmt++;
        }
        if (*fmt == '*') { width = va_arg(ap, int); fmt++; }
        else while (*fmt >= '0' && *fmt <= '9') { width = width * 10 + (*fmt - '0'); fmt++; }
        if (*fmt == '.') {
            fmt++;
            prec = 0;
            if (*fmt == '*') { prec = va_arg(ap, int); fmt++; }
            else while (*fmt >= '0' && *fmt <= '9') { prec = prec * 10 + (*fmt - '0'); fmt++; }
        }
        while (*fmt == 'l' || *fmt == 'h' || *fmt == 'z') {
            if (*fmt == 'l') lng++;
            fmt++;
        }
        switch (*fmt) {
            case 's': out_str(buf, size, &pos, va_arg(ap, const char *), width, prec, left, ' '); break;
            case 'c': out_ch(buf, size, &pos, (char)va_arg(ap, int)); break;
            case 'd': case 'i': {
                int64_t v = (lng >= 2) ? va_arg(ap, long long) : (lng == 1 ? va_arg(ap, long) : va_arg(ap, int));
                uint64_t uv = v < 0 ? (uint64_t)(-v) : (uint64_t)v;
                out_uint(buf, size, &pos, uv, 10, 0, v < 0, width, left, pad);
                break;
            }
            case 'u': {
                uint64_t v = (lng >= 2) ? va_arg(ap, unsigned long long) : (lng == 1 ? va_arg(ap, unsigned long) : va_arg(ap, unsigned int));
                out_uint(buf, size, &pos, v, 10, 0, 0, width, left, pad);
                break;
            }
            case 'x': case 'X': {
                uint64_t v = (lng >= 2) ? va_arg(ap, unsigned long long) : (lng == 1 ? va_arg(ap, unsigned long) : va_arg(ap, unsigned int));
                out_uint(buf, size, &pos, v, 16, (*fmt == 'X'), 0, width, left, pad);
                break;
            }
            case 'p': {
                uintptr_t v = (uintptr_t)va_arg(ap, void *);
                out_str(buf, size, &pos, "0x", 0, -1, 0, ' ');
                out_uint(buf, size, &pos, (uint64_t)v, 16, 0, 0, 8, 0, '0');
                break;
            }
            case 'f': case 'g': case 'e': {
                double d = va_arg(ap, double);
                int neg = d < 0.0;
                if (neg) d = -d;
                int64_t ip = (int64_t)d;
                int64_t fp = (int64_t)((d - (double)ip) * 1000.0 + 0.5);
                if (fp >= 1000) { ip++; fp -= 1000; }
                out_uint(buf, size, &pos, (uint64_t)ip, 10, 0, neg, 0, 0, ' ');
                if (fp > 0 || *fmt == 'f') {
                    out_ch(buf, size, &pos, '.');
                    out_uint(buf, size, &pos, (uint64_t)fp, 10, 0, 0, 3, 0, '0');
                }
                break;
            }
            case '%': out_ch(buf, size, &pos, '%'); break;
            default: out_ch(buf, size, &pos, '%'); out_ch(buf, size, &pos, *fmt); break;
        }
    }
    if (size > 0) buf[pos < size ? pos : size - 1] = '\0';
    return (int)pos;
}

int snprintf(char *buf, size_t size, const char *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    int r = vsnprintf(buf, size, fmt, ap);
    va_end(ap);
    return r;
}

int sprintf(char *buf, const char *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    int r = vsnprintf(buf, 4096, fmt, ap);
    va_end(ap);
    return r;
}

int printf(const char *fmt, ...) {
    char tmp[256];
    va_list ap; va_start(ap, fmt);
    int r = vsnprintf(tmp, sizeof(tmp), fmt, ap);
    va_end(ap);
    fputs(tmp, stdout);
    return r;
}

int fprintf(FILE *s, const char *fmt, ...) {
    char tmp[256];
    va_list ap; va_start(ap, fmt);
    int r = vsnprintf(tmp, sizeof(tmp), fmt, ap);
    va_end(ap);
    fputs(tmp, s);
    return r;
}

int sscanf(const char *str, const char *fmt, ...) {
    (void)str; (void)fmt; return 0;
}

// ============================================================================
// 2. REMOX Native Bindings (implemented in Zig `src/js_runtime.zig`)
// ============================================================================
extern void remox_js_log_out(const char *ptr, uint32_t len);
extern uint32_t remox_js_getpid(void);
extern uint32_t remox_js_getcpu(void);
extern uint32_t remox_js_now_ms(void);
extern void remox_js_sleep_ms(uint32_t ms);
extern void remox_js_gfx_clear(uint32_t rgb);
extern void remox_js_gfx_rect(int32_t x, int32_t y, int32_t w, int32_t h, uint32_t rgb);
extern void remox_js_gfx_text(int32_t x, int32_t y, const char *ptr, uint32_t len, uint32_t rgb);
extern void remox_js_gfx_flip(void);
extern uint32_t remox_js_gfx_width(void);
extern uint32_t remox_js_gfx_height(void);
extern int32_t remox_js_fs_ls(char *buf, uint32_t cap);
extern int32_t remox_js_fs_read(const char *name, uint32_t name_len, char *buf, uint32_t cap);
extern int32_t remox_js_fs_write(const char *name, uint32_t name_len, const char *data, uint32_t data_len);
extern int32_t remox_js_fs_rm(const char *name, uint32_t name_len);

static JSValue js_console_log(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    for (int i = 0; i < argc; i++) {
        if (i > 0) remox_js_log_out(" ", 1);
        size_t len = 0;
        const char *str = JS_ToCStringLen(ctx, &len, argv[i]);
        if (str) {
            remox_js_log_out(str, (uint32_t)len);
            JS_FreeCString(ctx, str);
        }
    }
    remox_js_log_out("\n", 1);
    return JS_UNDEFINED;
}

static JSValue js_remox_pid(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val; (void)argc; (void)argv;
    return JS_NewUint32(ctx, remox_js_getpid());
}

static JSValue js_remox_cpu(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val; (void)argc; (void)argv;
    return JS_NewUint32(ctx, remox_js_getcpu());
}

static JSValue js_remox_now_ms(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val; (void)argc; (void)argv;
    return JS_NewUint32(ctx, remox_js_now_ms());
}

static JSValue js_remox_sleep(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    uint32_t ms = 0;
    if (argc >= 1) JS_ToUint32(ctx, &ms, argv[0]);
    remox_js_sleep_ms(ms);
    return JS_UNDEFINED;
}

static JSValue js_gfx_clear(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    uint32_t col = 0;
    if (argc >= 1) JS_ToUint32(ctx, &col, argv[0]);
    remox_js_gfx_clear(col);
    return JS_UNDEFINED;
}

static JSValue js_gfx_rect(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    int32_t x = 0, y = 0, w = 0, h = 0;
    uint32_t col = 0xFFFFFF;
    if (argc >= 5) {
        JS_ToInt32(ctx, &x, argv[0]);
        JS_ToInt32(ctx, &y, argv[1]);
        JS_ToInt32(ctx, &w, argv[2]);
        JS_ToInt32(ctx, &h, argv[3]);
        JS_ToUint32(ctx, &col, argv[4]);
    }
    remox_js_gfx_rect(x, y, w, h, col);
    return JS_UNDEFINED;
}

static JSValue js_gfx_text(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    if (argc < 3) return JS_UNDEFINED;
    int32_t x = 0, y = 0;
    uint32_t col = 0xFFFFFF;
    JS_ToInt32(ctx, &x, argv[0]);
    JS_ToInt32(ctx, &y, argv[1]);
    if (argc >= 4) JS_ToUint32(ctx, &col, argv[3]);
    size_t len = 0;
    const char *s = JS_ToCStringLen(ctx, &len, argv[2]);
    if (s) {
        remox_js_gfx_text(x, y, s, (uint32_t)len, col);
        JS_FreeCString(ctx, s);
    }
    return JS_UNDEFINED;
}

static JSValue js_gfx_flip(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)ctx; (void)this_val; (void)argc; (void)argv;
    remox_js_gfx_flip();
    return JS_UNDEFINED;
}

static JSValue js_fs_ls(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val; (void)argc; (void)argv;
    char *buf = (char *)malloc(2048);
    if (!buf) return JS_NULL;
    int32_t n = remox_js_fs_ls(buf, 2048);
    JSValue res = (n >= 0) ? JS_NewStringLen(ctx, buf, (size_t)n) : JS_NULL;
    free(buf);
    return res;
}

static JSValue js_fs_read(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    if (argc < 1) return JS_NULL;
    size_t nlen = 0;
    const char *name = JS_ToCStringLen(ctx, &nlen, argv[0]);
    if (!name) return JS_NULL;
    char *buf = (char *)malloc(65536);
    if (!buf) { JS_FreeCString(ctx, name); return JS_NULL; }
    int32_t n = remox_js_fs_read(name, (uint32_t)nlen, buf, 65536);
    JS_FreeCString(ctx, name);
    JSValue res = (n >= 0) ? JS_NewStringLen(ctx, buf, (size_t)n) : JS_NULL;
    free(buf);
    return res;
}

static JSValue js_fs_write(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    if (argc < 2) return JS_FALSE;
    size_t nlen = 0, dlen = 0;
    const char *name = JS_ToCStringLen(ctx, &nlen, argv[0]);
    const char *data = JS_ToCStringLen(ctx, &dlen, argv[1]);
    int32_t ok = 0;
    if (name && data) ok = remox_js_fs_write(name, (uint32_t)nlen, data, (uint32_t)dlen);
    if (name) JS_FreeCString(ctx, name);
    if (data) JS_FreeCString(ctx, data);
    return JS_NewBool(ctx, ok != 0);
}

static JSValue js_fs_rm(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    if (argc < 1) return JS_FALSE;
    size_t nlen = 0;
    const char *name = JS_ToCStringLen(ctx, &nlen, argv[0]);
    int32_t ok = 0;
    if (name) {
        ok = remox_js_fs_rm(name, (uint32_t)nlen);
        JS_FreeCString(ctx, name);
    }
    return JS_NewBool(ctx, ok != 0);
}

// Persistent QuickJS Runtime & Context (created lazily on first eval!)
static JSRuntime *g_rt = NULL;
static JSContext *g_ctx = NULL;

int remox_qjs_init(void) {
    if (g_ctx) return 1;
    g_rt = JS_NewRuntime();
    if (!g_rt) return 0;
    JS_SetMemoryLimit(g_rt, 24 * 1024 * 1024);
    JS_SetMaxStackSize(g_rt, 256 * 1024);

    g_ctx = JS_NewContext(g_rt);
    if (!g_ctx) return 0;

    JSValue global = JS_GetGlobalObject(g_ctx);

    // console.log(...)
    JSValue con = JS_NewObject(g_ctx);
    JS_SetPropertyStr(g_ctx, con, "log", JS_NewCFunction(g_ctx, js_console_log, "log", 1));
    JS_SetPropertyStr(g_ctx, global, "console", con);

    // remox.* POSIX/SMP host object
    JSValue rx = JS_NewObject(g_ctx);
    JS_SetPropertyStr(g_ctx, rx, "pid", JS_NewCFunction(g_ctx, js_remox_pid, "pid", 0));
    JS_SetPropertyStr(g_ctx, rx, "cpu", JS_NewCFunction(g_ctx, js_remox_cpu, "cpu", 0));
    JS_SetPropertyStr(g_ctx, rx, "nowMs", JS_NewCFunction(g_ctx, js_remox_now_ms, "nowMs", 0));
    JS_SetPropertyStr(g_ctx, rx, "sleep", JS_NewCFunction(g_ctx, js_remox_sleep, "sleep", 1));
    JS_SetPropertyStr(g_ctx, global, "remox", rx);

    // gfx.* direct bare-metal framebuffer graphics!
    JSValue gfx = JS_NewObject(g_ctx);
    JS_SetPropertyStr(g_ctx, gfx, "clear", JS_NewCFunction(g_ctx, js_gfx_clear, "clear", 1));
    JS_SetPropertyStr(g_ctx, gfx, "rect", JS_NewCFunction(g_ctx, js_gfx_rect, "rect", 5));
    JS_SetPropertyStr(g_ctx, gfx, "text", JS_NewCFunction(g_ctx, js_gfx_text, "text", 4));
    JS_SetPropertyStr(g_ctx, gfx, "flip", JS_NewCFunction(g_ctx, js_gfx_flip, "flip", 0));
    JS_SetPropertyStr(g_ctx, gfx, "width", JS_NewUint32(g_ctx, remox_js_gfx_width()));
    JS_SetPropertyStr(g_ctx, gfx, "height", JS_NewUint32(g_ctx, remox_js_gfx_height()));
    JS_SetPropertyStr(g_ctx, global, "gfx", gfx);

    // fs.* direct bare-metal REMOXFS v1 Copy-on-Write filesystem!
    JSValue fs_obj = JS_NewObject(g_ctx);
    JS_SetPropertyStr(g_ctx, fs_obj, "ls", JS_NewCFunction(g_ctx, js_fs_ls, "ls", 0));
    JS_SetPropertyStr(g_ctx, fs_obj, "read", JS_NewCFunction(g_ctx, js_fs_read, "read", 1));
    JS_SetPropertyStr(g_ctx, fs_obj, "write", JS_NewCFunction(g_ctx, js_fs_write, "write", 2));
    JS_SetPropertyStr(g_ctx, fs_obj, "rm", JS_NewCFunction(g_ctx, js_fs_rm, "rm", 1));
    JS_SetPropertyStr(g_ctx, global, "fs", fs_obj);

    JS_FreeValue(g_ctx, global);
    return 1;
}

/// Evaluate a JS snippet (automatically NUL-terminated!) and write result/exception into out_buf!
int remox_qjs_eval(const char *code, uint32_t code_len, char *out_buf, uint32_t out_cap) {
    if (!remox_qjs_init()) {
        snprintf(out_buf, out_cap, "ERR: QuickJS init failed");
        return -1;
    }
    char *copy = (char *)malloc((size_t)code_len + 1);
    if (!copy) {
        snprintf(out_buf, out_cap, "ERR: JS OOM");
        return -1;
    }
    memcpy(copy, code, code_len);
    copy[code_len] = '\0';

    JSValue val = JS_Eval(g_ctx, copy, (size_t)code_len, "<remox>", JS_EVAL_TYPE_GLOBAL);
    free(copy);
    int rc = 0;
    if (JS_IsException(val)) {
        rc = -1;
        JSValue exc = JS_GetException(g_ctx);
        const char *es = JS_ToCString(g_ctx, exc);
        snprintf(out_buf, out_cap, "JS Exception: %s", es ? es : "(unknown)");
        if (es) JS_FreeCString(g_ctx, es);
        JS_FreeValue(g_ctx, exc);
    } else if (!JS_IsUndefined(val)) {
        const char *rs = JS_ToCString(g_ctx, val);
        snprintf(out_buf, out_cap, "%s", rs ? rs : "");
        if (rs) JS_FreeCString(g_ctx, rs);
    } else {
        if (out_cap > 0) out_buf[0] = '\0';
    }
    JS_FreeValue(g_ctx, val);
    return rc;
}
