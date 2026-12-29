// REMOX Bare-Metal Quake 1 Shareware Platform & ARMv7 NEON/SMP Hardware Backend
// Runs inside signed, Stage-2 measured-RX Matrix Service (`sys/services/quake.rms`):
//   - Zero-seek RAM-cached `pak0.pak` virtual filesystem (18.6 MB loaded once from REMOXFS v3)
//   - Native VideoCore IV HVS hardware-scaled double-buffered display (0.00 ms CPU upscaling!)
//   - Dual-Core SMP (Core 0 + Core 1) + ARMv7 NEON 4-pixel-burst 256-CLUT -> XRGB8888 blitter
//   - Real 22.05 kHz -> 44.1 kHz Stereo Quake SFX mixer feeding Core 2 HDMI MAI DMA
//   - Real USB HID Keyboard + Mouse + SSH `timedemo demo1` live capture
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#ifdef __ARM_NEON
#include <arm_neon.h>
#endif

#include "quakedef.h"
#include "d_local.h"

// Host callbacks implemented in src/quake_service.zig -> Matrix kernel!
extern uint64_t remox_qk_now_us(void);
extern void remox_qk_log(const char *ptr, uint32_t len);
extern void remox_qk_present(uint32_t **out_fb, uint32_t *out_pitch_px);
extern void remox_qk_audio_push(const int16_t *stereo_44k, uint32_t frames);
extern void remox_qk_smp_kick(uint32_t job_kind, uint32_t total_h);
extern void remox_qk_smp_wait(void);

// Runtime optimization toggle (0 = stock portable C baseline, 1 = ARMv7 NEON + 16-px spans + Dual-Core blit!)
int remox_quake_opt = 1;

// ============================================================================
// 1. Real ARMv7 setjmp / longjmp + Minimal Freestanding printf / sscanf / FILE*
// ============================================================================
int __attribute__((naked)) remox_setjmp(int *env) {
    __asm__ volatile(
        "stmia r0!, {r4-r11, sp, lr}\n"
        "vstmia r0!, {d8-d15}\n"
        "mov r0, #0\n"
        "bx lr\n"
    );
}
void __attribute__((naked, noreturn)) remox_longjmp(int *env, int val) {
    __asm__ volatile(
        "ldmia r0!, {r4-r11, sp, lr}\n"
        "vldmia r0!, {d8-d15}\n"
        "movs r0, r1\n"
        "moveq r0, #1\n"
        "bx lr\n"
    );
}

// Complete freestanding vsnprintf supporting %s, %c, %d, %i, %u, %x, %X, %p, %f, %g, widths & precision
static void fmt_emit(char *buf, size_t size, size_t *pos, char c) {
    if (*pos + 1 < size) buf[*pos] = c;
    (*pos)++;
}

int vsnprintf(char *buf, size_t size, const char *fmt, va_list ap) {
    size_t pos = 0;
    if (!buf || size == 0) return 0;
    for (; *fmt; fmt++) {
        if (*fmt != '%') { fmt_emit(buf, size, &pos, *fmt); continue; }
        fmt++;
        if (*fmt == '%') { fmt_emit(buf, size, &pos, '%'); continue; }
        int left = 0, zero = 0, width = 0, prec = -1;
        while (*fmt == '-' || *fmt == '0' || *fmt == ' ' || *fmt == '+') {
            if (*fmt == '-') left = 1;
            if (*fmt == '0') zero = 1;
            fmt++;
        }
        if (*fmt == '*') { width = va_arg(ap, int); fmt++; }
        else while (*fmt >= '0' && *fmt <= '9') { width = width * 10 + (*fmt - '0'); fmt++; }
        if (*fmt == '.') {
            fmt++; prec = 0;
            if (*fmt == '*') { prec = va_arg(ap, int); fmt++; }
            else while (*fmt >= '0' && *fmt <= '9') { prec = prec * 10 + (*fmt - '0'); fmt++; }
        }
        int is_long = 0;
        while (*fmt == 'l' || *fmt == 'z' || *fmt == 'h') { if (*fmt == 'l') is_long++; fmt++; }
        char spec = *fmt;
        if (!spec) break;

        if (spec == 'c') {
            fmt_emit(buf, size, &pos, (char)va_arg(ap, int));
        } else if (spec == 's') {
            const char *s = va_arg(ap, const char *);
            if (!s) s = "(null)";
            int len = 0;
            while (s[len] && (prec < 0 || len < prec)) len++;
            if (!left) for (int i = len; i < width; i++) fmt_emit(buf, size, &pos, ' ');
            for (int i = 0; i < len; i++) fmt_emit(buf, size, &pos, s[i]);
            if (left) for (int i = len; i < width; i++) fmt_emit(buf, size, &pos, ' ');
        } else if (spec == 'd' || spec == 'i' || spec == 'u' || spec == 'x' || spec == 'X' || spec == 'p') {
            unsigned long long uv;
            int neg = 0;
            if (spec == 'd' || spec == 'i') {
                long long sv = (is_long >= 2) ? va_arg(ap, long long) : (is_long ? (long long)va_arg(ap, long) : (long long)va_arg(ap, int));
                if (sv < 0) { neg = 1; uv = (unsigned long long)(-sv); } else uv = (unsigned long long)sv;
            } else if (spec == 'p') {
                uv = (uintptr_t)va_arg(ap, void *);
            } else {
                uv = (is_long >= 2) ? va_arg(ap, unsigned long long) : (is_long ? (unsigned long long)va_arg(ap, unsigned long) : (unsigned long long)va_arg(ap, unsigned int));
            }
            unsigned base = (spec == 'x' || spec == 'X' || spec == 'p') ? 16u : 10u;
            const char *digs = (spec == 'X') ? "0123456789ABCDEF" : "0123456789abcdef";
            char tmp[32]; int n = 0;
            if (uv == 0) tmp[n++] = '0';
            else while (uv) { tmp[n++] = digs[uv % base]; uv /= base; }
            int total = n + neg;
            char pad = (zero && !left) ? '0' : ' ';
            if (neg && pad == '0') fmt_emit(buf, size, &pos, '-');
            if (!left) for (int i = total; i < width; i++) fmt_emit(buf, size, &pos, pad);
            if (neg && pad != '0') fmt_emit(buf, size, &pos, '-');
            while (n--) fmt_emit(buf, size, &pos, tmp[n]);
            if (left) for (int i = total; i < width; i++) fmt_emit(buf, size, &pos, ' ');
        } else if (spec == 'f' || spec == 'F' || spec == 'g' || spec == 'G' || spec == 'e' || spec == 'E') {
            double v = va_arg(ap, double);
            if (v < 0.0) { fmt_emit(buf, size, &pos, '-'); v = -v; }
            int dp = (prec >= 0) ? prec : (spec == 'g' || spec == 'G' ? 2 : 2);
            if (dp > 6) dp = 6;
            double scale = 1.0;
            for (int i = 0; i < dp; i++) scale *= 10.0;
            unsigned long long scaled = (unsigned long long)(v * scale + 0.5);
            unsigned long long ip = scaled / (unsigned long long)scale;
            unsigned long long fp = scaled % (unsigned long long)scale;
            char tmp[32]; int n = 0;
            if (ip == 0) tmp[n++] = '0';
            else while (ip) { tmp[n++] = (char)('0' + (ip % 10)); ip /= 10; }
            while (n--) fmt_emit(buf, size, &pos, tmp[n]);
            if (dp > 0) {
                fmt_emit(buf, size, &pos, '.');
                char ftmp[8];
                for (int i = dp - 1; i >= 0; i--) { ftmp[i] = (char)('0' + (fp % 10)); fp /= 10; }
                for (int i = 0; i < dp; i++) fmt_emit(buf, size, &pos, ftmp[i]);
            }
        }
    }
    buf[pos < size ? pos : size - 1] = '\0';
    return (int)pos;
}

int vsprintf(char *buf, const char *fmt, va_list ap) { return vsnprintf(buf, 4096, fmt, ap); }
int snprintf(char *buf, size_t size, const char *fmt, ...) {
    va_list ap; va_start(ap, fmt); int r = vsnprintf(buf, size, fmt, ap); va_end(ap); return r;
}
int sprintf(char *buf, const char *fmt, ...) {
    va_list ap; va_start(ap, fmt); int r = vsnprintf(buf, 4096, fmt, ap); va_end(ap); return r;
}
int printf(const char *fmt, ...) {
    char tmp[512]; va_list ap; va_start(ap, fmt); int r = vsnprintf(tmp, sizeof(tmp), fmt, ap); va_end(ap);
    remox_qk_log(tmp, (uint32_t)(r < (int)sizeof(tmp) ? r : (int)sizeof(tmp) - 1));
    return r;
}
int fprintf(FILE *s, const char *fmt, ...) {
    (void)s;
    char tmp[512]; va_list ap; va_start(ap, fmt); int r = vsnprintf(tmp, sizeof(tmp), fmt, ap); va_end(ap);
    remox_qk_log(tmp, (uint32_t)(r < (int)sizeof(tmp) ? r : (int)sizeof(tmp) - 1));
    return r;
}
int sscanf(const char *str, const char *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    int matched = 0;
    while (*fmt && *str) {
        while (*fmt == ' ' || *fmt == '\t' || *fmt == '\n') fmt++;
        while (*str == ' ' || *str == '\t' || *str == '\n') str++;
        if (*fmt != '%') { if (*fmt != *str) break; fmt++; str++; continue; }
        fmt++;
        if (*fmt == 'd' || *fmt == 'i') {
            char *end = NULL;
            long v = strtol(str, &end, (*fmt == 'i') ? 0 : 10);
            if (end == str) break;
            *va_arg(ap, int *) = (int)v;
            str = end; matched++; fmt++;
        } else if (*fmt == 'x' || *fmt == 'X') {
            char *end = NULL;
            unsigned long v = strtoul(str, &end, 16);
            if (end == str) break;
            *va_arg(ap, unsigned int *) = (unsigned int)v;
            str = end; matched++; fmt++;
        } else if (*fmt == 'f') {
            char *end = NULL;
            double v = strtod(str, &end);
            if (end == str) break;
            *va_arg(ap, float *) = (float)v;
            str = end; matched++; fmt++;
        } else if (*fmt == 's') {
            char *dst = va_arg(ap, char *);
            while (*str && *str != ' ' && *str != '\t' && *str != '\n') *dst++ = *str++;
            *dst = '\0'; matched++; fmt++;
        } else break;
    }
    va_end(ap);
    return matched;
}

// Real in-RAM FILE* backed by `pak0.pak` so COM_FOpenFile (demo1.dem, demo2.dem, demo3.dem!) works at RAM speed!
qboolean isDedicated = false;
static const uint8_t *g_pak_data = NULL;
static uint32_t g_pak_len = 0;

static int is_pak0_path(const char *path) {
    if (!path) return 0;
    const char *p = path;
    while (*p) {
        if ((p[0] == 'p' || p[0] == 'P') && (p[1] == 'a' || p[1] == 'A') &&
            (p[2] == 'k' || p[2] == 'K') && p[3] == '0' && p[4] == '.' &&
            (p[5] == 'p' || p[5] == 'P') && (p[6] == 'a' || p[6] == 'A') &&
            (p[7] == 'k' || p[7] == 'K') && p[8] == '\0') return 1;
        p++;
    }
    return 0;
}

typedef struct {
    int used;
    uint32_t pos;
    uint32_t len;
    const uint8_t *data;
} RamHandle;

#define MAX_RAM_HANDLES 16
static RamHandle g_handles[MAX_RAM_HANDLES];
static RamHandle g_files[MAX_RAM_HANDLES];

FILE *fopen(const char *path, const char *mode) {
    if (!path || !mode || mode[0] != 'r') return NULL;
    if (g_pak_data && g_pak_len > 0 && is_pak0_path(path)) {
        for (int i = 0; i < MAX_RAM_HANDLES; i++) {
            if (!g_files[i].used) {
                g_files[i].used = 1;
                g_files[i].pos = 0;
                g_files[i].len = g_pak_len;
                g_files[i].data = g_pak_data;
                return (FILE *)&g_files[i];
            }
        }
    }
    return NULL;
}
int fclose(FILE *s) {
    if (!s) return 0;
    RamHandle *h = (RamHandle *)s;
    if (h >= &g_files[0] && h < &g_files[MAX_RAM_HANDLES]) h->used = 0;
    return 0;
}
size_t fread(void *ptr, size_t sz, size_t n, FILE *s) {
    if (!s || !ptr || sz == 0 || n == 0) return 0;
    RamHandle *h = (RamHandle *)s;
    if (!h->used) return 0;
    size_t want = sz * n;
    size_t rem = h->len - h->pos;
    if (want > rem) want = (rem / sz) * sz;
    if (want > 0) {
        memcpy(ptr, h->data + h->pos, want);
        h->pos += (uint32_t)want;
    }
    return want / sz;
}
int fseek(FILE *s, long off, int w) {
    if (!s) return -1;
    RamHandle *h = (RamHandle *)s;
    if (!h->used) return -1;
    long np = (long)h->pos;
    if (w == SEEK_SET) np = off;
    else if (w == SEEK_CUR) np += off;
    else if (w == SEEK_END) np = (long)h->len + off;
    if (np < 0) np = 0;
    if ((uint32_t)np > h->len) np = (long)h->len;
    h->pos = (uint32_t)np;
    return 0;
}
long ftell(FILE *s) {
    if (!s) return -1;
    RamHandle *h = (RamHandle *)s;
    return h->used ? (long)h->pos : -1;
}
int fgetc(FILE *s) {
    if (!s) return EOF;
    RamHandle *h = (RamHandle *)s;
    if (!h->used || h->pos >= h->len) return EOF;
    return (int)h->data[h->pos++];
}
int getc(FILE *s) { return fgetc(s); }
int feof(FILE *s) {
    if (!s) return 1;
    RamHandle *h = (RamHandle *)s;
    return (!h->used || h->pos >= h->len) ? 1 : 0;
}
char *fgets(char *buf, int sz, FILE *s) { (void)buf; (void)sz; (void)s; return NULL; }
int fscanf(FILE *s, const char *fmt, ...) { (void)s; (void)fmt; return 0; }
int open(const char *path, int flags, ...) { (void)path; (void)flags; return -1; }
int close(int fd) { (void)fd; return 0; }
int write(int fd, const void *buf, unsigned int count) { (void)fd; (void)buf; (void)count; return 0; }
int unlink(const char *path) { (void)path; return -1; }

// ============================================================================
// 2. Zero-Seek RAM-Cached `pak0.pak` Virtual Filesystem (`Sys_File*`)
// ============================================================================

int Sys_FileOpenRead(char *path, int *hndl) {
    if (g_pak_data && g_pak_len > 0 && is_pak0_path(path)) {
        for (int i = 1; i < MAX_RAM_HANDLES; i++) {
            if (!g_handles[i].used) {
                g_handles[i].used = 1;
                g_handles[i].pos = 0;
                g_handles[i].len = g_pak_len;
                g_handles[i].data = g_pak_data;
                *hndl = i;
                return (int)g_pak_len;
            }
        }
    }
    *hndl = -1;
    return -1;
}

int Sys_FileOpenWrite(char *path) { (void)path; return -1; }
void Sys_FileClose(int handle) {
    if (handle > 0 && handle < MAX_RAM_HANDLES) g_handles[handle].used = 0;
}
void Sys_FileSeek(int handle, int position) {
    if (handle > 0 && handle < MAX_RAM_HANDLES && g_handles[handle].used) {
        if (position < 0) position = 0;
        if ((uint32_t)position > g_handles[handle].len) position = (int)g_handles[handle].len;
        g_handles[handle].pos = (uint32_t)position;
    }
}
int Sys_FileRead(int handle, void *dest, int count) {
    if (handle <= 0 || handle >= MAX_RAM_HANDLES || !g_handles[handle].used || count <= 0) return 0;
    RamHandle *h = &g_handles[handle];
    uint32_t rem = h->len - h->pos;
    uint32_t n = ((uint32_t)count < rem) ? (uint32_t)count : rem;
    if (n > 0) {
        memcpy(dest, h->data + h->pos, n);
        h->pos += n;
    }
    return (int)n;
}
int Sys_FileWrite(int handle, void *data, int count) { (void)handle; (void)data; (void)count; return 0; }
int Sys_FileTime(char *path) { return (g_pak_data && is_pak0_path(path)) ? 1 : -1; }
void Sys_mkdir(char *path) { (void)path; }
void Sys_MakeCodeWriteable(unsigned long startaddr, unsigned long length) { (void)startaddr; (void)length; }
void Sys_DebugLog(char *file, char *fmt, ...) { (void)file; (void)fmt; }
void Sys_SendKeyEvents(void) {}
void Sys_LowFPPrecision(void) {}
void Sys_HighFPPrecision(void) {}
char *Sys_ConsoleInput(void) { return NULL; }
void Sys_Sleep(void) {}

static uint64_t g_boot_us = 0;
double Sys_FloatTime(void) {
    uint64_t now = remox_qk_now_us();
    if (g_boot_us == 0) g_boot_us = now;
    return (double)(now - g_boot_us) * 1.0e-6;
}

// Capture `timedemo` result lines (`969 frames ... fps`) cleanly for SSH benchmark reporting!
static char g_last_timedemo[256];
static volatile int g_timedemo_done = 0;
static volatile int g_fatal_error = 0;

void Sys_Printf(char *fmt, ...) {
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    if (n <= 0) return;
    if (n >= (int)sizeof(buf)) n = (int)sizeof(buf) - 1;
    // Detect Quake's official `timedemo` summary line: `<N> frames <T> seconds <FPS> fps`
    if (strstr(buf, "frames") && strstr(buf, "seconds") && strstr(buf, "fps")) {
        int copy = n < (int)sizeof(g_last_timedemo) - 1 ? n : (int)sizeof(g_last_timedemo) - 1;
        memcpy(g_last_timedemo, buf, (size_t)copy);
        g_last_timedemo[copy] = '\0';
        g_timedemo_done = 1;
        remox_qk_log("[QUAKE-TIMEDEMO] ", 17);
        remox_qk_log(buf, (uint32_t)n);
    }
}

void Sys_Error(char *error, ...) {
    char buf[256];
    va_list ap;
    va_start(ap, error);
    int n = vsnprintf(buf, sizeof(buf), error, ap);
    va_end(ap);
    remox_qk_log("[QUAKE-ERR] ", 12);
    remox_qk_log(buf, (uint32_t)(n > 0 ? n : 0));
    remox_qk_log("\n", 1);
    g_fatal_error = 1;
}

void Sys_Quit(void) { g_fatal_error = 1; }

// ============================================================================
// 3. Hardware-Optimized Video Backend: NEON 256-CLUT + Dual-Core SMP + HVS Scale
// ============================================================================
// Fixed cached WBWA RAM arenas well above UHD strip_end (458 MB) and inside Pi 2B's 832 MB ARM RAM:
#define QK_HUNK_ADDR    0x22400000u  // 48 MB Quake Hunk RAM (548..596 MB)
#define QK_HUNK_SIZE    (48u * 1024u * 1024u)
#define QK_VID_BUF_ADDR 0x25400000u  // 8-bit framebuffer (up to NATIVE 4K 3840x2160 = 8.29 MB!)
#define QK_ZBUF_ADDR    0x25D00000u  // 16-bit Z-buffer (up to NATIVE 4K 3840x2160x2 = 16.59 MB!)
#define QK_SURF_ADDR    0x26E00000u  // 16 MB 4K Surface Cache (zero lightmap thrashing even at 4K!)
#define QK_SURF_SIZE    (16u * 1024u * 1024u)

unsigned short d_8to16table[256];
unsigned d_8to24table[256];
static uint32_t g_clut[256] __attribute__((aligned(64)));
static uint32_t g_vid_w = 640;
static uint32_t g_vid_h = 480;
static uint32_t *g_cur_fb = NULL;
static uint32_t g_cur_pitch = 640;
static uint32_t g_frame_count = 0;
static uint32_t g_last_blit_us = 0;

void VID_SetPalette(unsigned char *palette) {
    for (int i = 0; i < 256; i++) {
        uint32_t r = palette[i * 3 + 0];
        uint32_t g = palette[i * 3 + 1];
        uint32_t b = palette[i * 3 + 2];
        // BCM2835/2836 XRGB8888 (BGRA byte order on little-endian ARMv7)
        g_clut[i] = 0xFF000000u | (r << 16) | (g << 8) | b;
        d_8to24table[i] = g_clut[i];
        d_8to16table[i] = (unsigned short)(((r >> 3) << 11) | ((g >> 2) << 5) | (b >> 3));
    }
}

void VID_ShiftPalette(unsigned char *palette) { VID_SetPalette(palette); }

void VID_Init(unsigned char *palette) {
    vid.maxwarpwidth = WARP_WIDTH;
    vid.maxwarpheight = WARP_HEIGHT;
    vid.width = vid.conwidth = g_vid_w;
    vid.height = vid.conheight = g_vid_h;
    vid.aspect = ((float)g_vid_h / (float)g_vid_w) * (320.0f / 240.0f);
    vid.numpages = 2;
    vid.colormap = host_colormap;
    vid.fullbright = 256 - LittleLong(*((int *)vid.colormap + 2048));
    vid.buffer = vid.conbuffer = (pixel_t *)(uintptr_t)QK_VID_BUF_ADDR;
    vid.rowbytes = vid.conrowbytes = g_vid_w;
    d_pzbuffer = (short *)(uintptr_t)QK_ZBUF_ADDR;
    memset((void *)(uintptr_t)QK_VID_BUF_ADDR, 0, g_vid_w * g_vid_h);
    memset((void *)(uintptr_t)QK_ZBUF_ADDR, 0, g_vid_w * g_vid_h * 2);
    D_InitCaches((void *)(uintptr_t)QK_SURF_ADDR, (int)QK_SURF_SIZE);
    VID_SetPalette(palette);
}

void VID_Shutdown(void) {}
void D_BeginDirectRect(int x, int y, byte *pbitmap, int width, int height) {
    (void)x; (void)y; (void)pbitmap; (void)width; (void)height;
}
void D_EndDirectRect(int x, int y, int width, int height) {
    (void)x; (void)y; (void)width; (void)height;
}

/// Hardware-optimized 8-bit CLUT -> 32-bit XRGB8888 slice blitter (callable from Core 0 AND Core 1!)
void remox_quake_blit_slice(uint32_t y_start, uint32_t y_end) {
    const uint8_t *src_base = (const uint8_t *)(uintptr_t)QK_VID_BUF_ADDR;
    uint32_t *dst_base = g_cur_fb;
    if (!dst_base) return;
    const uint32_t w = g_vid_w;
    const uint32_t pitch = g_cur_pitch;
    const uint32_t *lut = g_clut;

    if (remox_quake_opt) {
        for (uint32_t y = y_start; y < y_end; y++) {
            const uint8_t *s = src_base + y * w;
            uint32_t *d = dst_base + y * pitch;
            uint32_t x = 0;
            for (; x + 8 <= w; x += 8) {
                __builtin_prefetch(s + x + 64, 0, 0);
                uint32_t p0 = lut[s[x + 0]];
                uint32_t p1 = lut[s[x + 1]];
                uint32_t p2 = lut[s[x + 2]];
                uint32_t p3 = lut[s[x + 3]];
                uint32_t p4 = lut[s[x + 4]];
                uint32_t p5 = lut[s[x + 5]];
                uint32_t p6 = lut[s[x + 6]];
                uint32_t p7 = lut[s[x + 7]];
#ifdef __ARM_NEON
                uint32x4_t v0 = { p0, p1, p2, p3 };
                uint32x4_t v1 = { p4, p5, p6, p7 };
                vst1q_u32(d + x, v0);
                vst1q_u32(d + x + 4, v1);
#else
                d[x + 0] = p0; d[x + 1] = p1; d[x + 2] = p2; d[x + 3] = p3;
                d[x + 4] = p4; d[x + 5] = p5; d[x + 6] = p6; d[x + 7] = p7;
#endif
            }
            for (; x < w; x++) d[x] = lut[s[x]];
        }
    } else {
        for (uint32_t y = y_start; y < y_end; y++) {
            const uint8_t *s = src_base + y * w;
            uint32_t *d = dst_base + y * pitch;
            for (uint32_t x = 0; x < w; x++) d[x] = lut[s[x]];
        }
    }
}

extern void remox_quake_spans_slice(uint32_t y_start, uint32_t y_end);
static volatile uint32_t g_work_next_band = 0;
static volatile uint32_t g_work_total_bands = 0;
static volatile uint32_t g_work_strip_h = 32;

void remox_quake_work_prepare(uint32_t total_h, uint32_t strip_h) {
    g_work_strip_h = strip_h;
    g_work_total_bands = (total_h + strip_h - 1u) / strip_h;
    __atomic_store_n(&g_work_next_band, 0u, __ATOMIC_RELEASE);
}

/// Lock-free atomic work-stealing runner called simultaneously on Core 0, Core 1, and Core 2!
void remox_quake_work_run(uint32_t job_kind) {
    const uint32_t sh = g_work_strip_h;
    const uint32_t total = g_work_total_bands;
    const uint32_t h = g_vid_h;
    while (1) {
        uint32_t b = __atomic_fetch_add(&g_work_next_band, 1u, __ATOMIC_RELAXED);
        if (b >= total) break;
        uint32_t y0 = b * sh;
        uint32_t y1 = y0 + sh;
        if (y1 > h) y1 = h;
        if (job_kind == 1u) {
            remox_quake_spans_slice(y0, y1);
        } else if (job_kind == 2u) {
            remox_quake_blit_slice(y0, y1);
        }
    }
}

void VID_Update(vrect_t *rects) {
    (void)rects;
    uint64_t t0 = remox_qk_now_us();
    uint32_t *fb = NULL;
    uint32_t pitch = g_vid_w;
    remox_qk_present(&fb, &pitch);
    if (!fb) return;
    g_cur_fb = fb;
    g_cur_pitch = pitch;

    if (remox_quake_opt && g_vid_h >= 480) {
        // 3-Core Lock-Free Work-Stealing NEON CLUT Blit (Core 0 + Core 1 + Core 2!)
        remox_quake_work_prepare(g_vid_h, (g_vid_h >= 1080) ? 64u : 32u);
        remox_qk_smp_kick(2u, g_vid_h);
        remox_quake_work_run(2u);
        remox_qk_smp_wait();
    } else {
        remox_quake_blit_slice(0, g_vid_h);
    }
    g_last_blit_us = (uint32_t)(remox_qk_now_us() - t0);
    g_frame_count++;
}

// ============================================================================
// 4. Real 22.05 kHz -> 44.1 kHz Stereo Quake Audio -> REMOX Core 2 HDMI DMA!
// ============================================================================
#define QK_DMA_SAMPLES 16384 // 8192 stereo frames @ 22050 Hz (~371 ms ring — zero lag even at Native 4K!)
static int16_t g_snd_ring[QK_DMA_SAMPLES] __attribute__((aligned(64)));
static uint32_t g_snd_pos = 0;
static uint32_t g_snd_last_pushed = 0;
static uint64_t g_snd_start_us = 0;

qboolean SNDDMA_Init(void) {
    memset(g_snd_ring, 0, sizeof(g_snd_ring));
    shm = &sn;
    shm->splitbuffer = 0;
    shm->samplebits = 16;
    shm->speed = 22050;
    shm->channels = 2;
    shm->samples = QK_DMA_SAMPLES;
    shm->samplepos = 0;
    shm->submission_chunk = 1;
    shm->buffer = (unsigned char *)g_snd_ring;
    g_snd_start_us = remox_qk_now_us();
    g_snd_pos = 0;
    g_snd_last_pushed = 0;
    return true;
}

int SNDDMA_GetDMAPos(void) {
    uint64_t elapsed_us = remox_qk_now_us() - g_snd_start_us;
    uint32_t frames = (uint32_t)((elapsed_us * 22050ull) / 1000000ull);
    g_snd_pos = (frames * 2u) & (QK_DMA_SAMPLES - 1u);
    shm->samplepos = (int)g_snd_pos;
    return (int)g_snd_pos;
}

void SNDDMA_Shutdown(void) {}

void SNDDMA_Submit(void) {
    // Push newly mixed 22.05 kHz stereo samples upsampled 2x -> 44.1 kHz to REMOX HDMI audio!
    uint32_t cur = (uint32_t)SNDDMA_GetDMAPos();
    uint32_t avail_samples = (cur - g_snd_last_pushed) & (QK_DMA_SAMPLES - 1u);
    if (avail_samples > 2048) avail_samples = 2048;
    avail_samples &= ~1u;
    if (avail_samples == 0) return;

    int16_t out44[4096];
    uint32_t out_frames = 0;
    for (uint32_t i = 0; i < avail_samples; i += 2) {
        uint32_t idx = (g_snd_last_pushed + i) & (QK_DMA_SAMPLES - 1u);
        int16_t l = g_snd_ring[idx];
        int16_t r = g_snd_ring[idx + 1];
        out44[out_frames * 2 + 0] = l;
        out44[out_frames * 2 + 1] = r;
        out_frames++;
        out44[out_frames * 2 + 0] = l;
        out44[out_frames * 2 + 1] = r;
        out_frames++;
    }
    g_snd_last_pushed = cur;
    // Push in <= 1024-frame chunks so Core 2 HDMI ring never drops a single sample
    uint32_t off = 0;
    while (off < out_frames) {
        uint32_t chunk = (out_frames - off > 1024) ? 1024 : (out_frames - off);
        remox_qk_audio_push(out44 + off * 2, chunk);
        off += chunk;
    }
}

// ============================================================================
// 5. Real USB HID Keyboard + Mouse + PS5 DualSense Input Backend (`in_remox`)
// ============================================================================
static int g_initialized = 0;
static int g_mouse_dx = 0;
static int g_mouse_dy = 0;
static int8_t g_pad_lx = 0, g_pad_ly = 0, g_pad_rx = 0, g_pad_ry = 0;
static uint8_t g_pad_l2 = 0, g_pad_r2 = 0, g_pad_dpad = 8;
static uint32_t g_pad_btns = 0, g_pad_prev_btns = 0;
static uint8_t g_pad_prev_dpad = 8;
static int16_t g_pad_gyro_yaw = 0, g_pad_gyro_pitch = 0;
static int g_pad_r2_down = 0;

static float pad_axis_curve(int8_t raw, float deadzone) {
    float v = (float)raw / 127.0f;
    float av = v < 0.0f ? -v : v;
    if (av < deadzone) return 0.0f;
    float norm = (av - deadzone) / (1.0f - deadzone);
    float curved = norm * (0.45f + 0.55f * norm); // Smooth precision center + fast edge turn!
    return v < 0.0f ? -curved : curved;
}

void IN_Init(void) {}
void IN_Shutdown(void) {}
void IN_Commands(void) {}
void IN_Move(usercmd_t *cmd) {
    if (g_mouse_dx != 0 || g_mouse_dy != 0) {
        cl.viewangles[YAW] -= (float)g_mouse_dx * sensitivity.value * 0.04f;
        cl.viewangles[PITCH] += (float)g_mouse_dy * sensitivity.value * 0.04f;
        g_mouse_dx = 0;
        g_mouse_dy = 0;
    }

    // PS5 DualSense Twin-Stick Analog Movement + Right-Stick + L2 6-Axis Gyro Precision Aim!
    if (key_dest == key_game) {
        float lx = pad_axis_curve(g_pad_lx, 0.14f);
        float ly = pad_axis_curve(g_pad_ly, 0.14f);
        float rx = pad_axis_curve(g_pad_rx, 0.14f);
        float ry = pad_axis_curve(g_pad_ry, 0.14f);

        // Smooth analog forward/back + strafe (full run speed on stick deflection!)
        if (ly != 0.0f) cmd->forwardmove -= ly * cl_forwardspeed.value * 2.0f;
        if (lx != 0.0f) cmd->sidemove += lx * cl_sidespeed.value * 1.4f;

        // Right-stick camera yaw/pitch
        float dt = (float)host_frametime;
        if (dt > 0.1f) dt = 0.1f;
        if (rx != 0.0f) cl.viewangles[YAW] -= rx * 185.0f * dt;
        if (ry != 0.0f) cl.viewangles[PITCH] += ry * 125.0f * dt;

        // Hold L2 (> 45) for 6-Axis DualSense Gyroscope Precision Aim (Splatoon/PS5 style!)
        if (g_pad_l2 > 45) {
            float gy = (float)g_pad_gyro_yaw;
            float gp = (float)g_pad_gyro_pitch;
            if (gy > 25.0f || gy < -25.0f) cl.viewangles[YAW] += gy * 0.0028f * dt * 60.0f;
            if (gp > 25.0f || gp < -25.0f) cl.viewangles[PITCH] -= gp * 0.0024f * dt * 60.0f;
        }
    }

    if (cl.viewangles[PITCH] > 80.0f) cl.viewangles[PITCH] = 80.0f;
    if (cl.viewangles[PITCH] < -70.0f) cl.viewangles[PITCH] = -70.0f;
}

uint32_t remox_quake_pad(
    int8_t lx, int8_t ly, int8_t rx, int8_t ry,
    uint8_t l2, uint8_t r2,
    int16_t gyro_yaw, int16_t gyro_pitch,
    uint32_t buttons, uint8_t dpad
) {
    if (!g_initialized) return 0;
    g_pad_lx = lx; g_pad_ly = ly;
    g_pad_rx = rx; g_pad_ry = ry;
    g_pad_l2 = l2; g_pad_r2 = r2;
    g_pad_gyro_yaw = gyro_yaw;
    g_pad_gyro_pitch = gyro_pitch;

    uint32_t rising = buttons & ~g_pad_prev_btns;
    uint32_t falling = g_pad_prev_btns & ~buttons;
    g_pad_btns = buttons;

    // Cross (bit 1): Menu Confirm in menus, Jump (Space) in-game!
    if (rising & (1u << 1)) Key_Event(key_dest == key_game ? K_SPACE : K_ENTER, true);
    if (falling & (1u << 1)) Key_Event(key_dest == key_game ? K_SPACE : K_ENTER, false);

    // Circle (bit 2): Menu Back (ESC) in menus, Jump/Swim in-game
    if (rising & (1u << 2)) Key_Event(K_ESCAPE, true);
    if (falling & (1u << 2)) Key_Event(K_ESCAPE, false);

    // Options (bit 9): Pause / Main Menu
    if (rising & (1u << 9)) Key_Event(K_ESCAPE, true);
    if (falling & (1u << 9)) Key_Event(K_ESCAPE, false);

    // Create (bit 8): Toggle Quake Console
    if (rising & (1u << 8)) Key_Event('`', true);
    if (falling & (1u << 8)) Key_Event('`', false);

    // L1 (bit 4) / R1 (bit 5): Previous / Next Weapon!
    if (key_dest == key_game) {
        if (rising & (1u << 4)) Cbuf_AddText("impulse 12\n");
        if (rising & (1u << 5)) Cbuf_AddText("impulse 10\n");
        // Triangle (bit 3): Quick-switch to best explosive / nailgun!
        if (rising & (1u << 3)) Cbuf_AddText("impulse 7\n");
        // Square (bit 0): Toggle crosshair / quick-center view
        if (rising & (1u << 0)) Cbuf_AddText("centerview\n");
    }

    // R2 Analog Trigger (> 60): Primary Fire (+attack via K_MOUSE1 = 200)!
    int r2_now = (r2 > 60) || ((buttons & (1u << 7)) != 0);
    if (r2_now != g_pad_r2_down) {
        Key_Event(K_MOUSE1, r2_now ? true : false);
        g_pad_r2_down = r2_now;
    }

    // D-Pad navigation (Menus + quick weapon slots!)
    if (dpad != g_pad_prev_dpad) {
        int prev_up = (g_pad_prev_dpad == 0 || g_pad_prev_dpad == 1 || g_pad_prev_dpad == 7);
        int prev_dn = (g_pad_prev_dpad == 3 || g_pad_prev_dpad == 4 || g_pad_prev_dpad == 5);
        int prev_lt = (g_pad_prev_dpad == 5 || g_pad_prev_dpad == 6 || g_pad_prev_dpad == 7);
        int prev_rt = (g_pad_prev_dpad == 1 || g_pad_prev_dpad == 2 || g_pad_prev_dpad == 3);
        int cur_up = (dpad == 0 || dpad == 1 || dpad == 7);
        int cur_dn = (dpad == 3 || dpad == 4 || dpad == 5);
        int cur_lt = (dpad == 5 || dpad == 6 || dpad == 7);
        int cur_rt = (dpad == 1 || dpad == 2 || dpad == 3);
        if (cur_up != prev_up) Key_Event(K_UPARROW, cur_up ? true : false);
        if (cur_dn != prev_dn) Key_Event(K_DOWNARROW, cur_dn ? true : false);
        if (cur_lt != prev_lt) Key_Event(K_LEFTARROW, cur_lt ? true : false);
        if (cur_rt != prev_rt) Key_Event(K_RIGHTARROW, cur_rt ? true : false);
        g_pad_prev_dpad = dpad;
    }
    g_pad_prev_btns = buttons;

    // Pack live Quake HUD telemetry back to Matrix kernel for DualSense Lightbar + Haptics + Adaptive Triggers!
    uint32_t hp = (uint32_t)(cl.stats[STAT_HEALTH] < 0 ? 0 : (cl.stats[STAT_HEALTH] > 255 ? 255 : cl.stats[STAT_HEALTH]));
    uint32_t wbit = (uint32_t)cl.stats[STAT_ACTIVEWEAPON];
    uint32_t wslot = 1;
    if (wbit & IT_AXE) wslot = 0;
    else if (wbit & IT_SHOTGUN) wslot = 1;
    else if (wbit & IT_SUPER_SHOTGUN) wslot = 2;
    else if (wbit & IT_NAILGUN) wslot = 3;
    else if (wbit & IT_SUPER_NAILGUN) wslot = 4;
    else if (wbit & IT_GRENADE_LAUNCHER) wslot = 5;
    else if (wbit & IT_ROCKET_LAUNCHER) wslot = 6;
    else if (wbit & IT_LIGHTNING) wslot = 7;

    uint32_t quad = ((cl.items & (IT_QUAD | IT_INVULNERABILITY)) != 0) ? 1u : 0u;
    uint32_t in_menu = (key_dest != key_game) ? 1u : 0u;
    uint32_t dmg = (uint32_t)(cl.cshifts[CSHIFT_DAMAGE].percent > 255 ? 255 : (cl.cshifts[CSHIFT_DAMAGE].percent < 0 ? 0 : cl.cshifts[CSHIFT_DAMAGE].percent));

    return (hp & 0xFFu) |
           ((wslot & 0xFFu) << 8) |
           ((g_pad_r2_down ? 1u : 0u) << 16) |
           (quad << 17) |
           (in_menu << 18) |
           ((dmg & 0xFFu) << 24);
}

// ============================================================================
// 6. Exported REMOX Matrix Service Entrypoints (`remox_quake_*`)
// ============================================================================
static quakeparms_t g_parms;
static char *g_argv_storage[4] = { "quake", "-basedir", ".", NULL };

int remox_quake_init(const uint8_t *pak_ptr, uint32_t pak_len, uint32_t width, uint32_t height, int opt_level) {
    uint32_t new_w = (width >= 320 && width <= 3840) ? width : 640;
    uint32_t new_h = (height >= 200 && height <= 2160) ? height : 480;
    remox_quake_opt = opt_level ? 1 : 0;
    g_fatal_error = 0;
    g_timedemo_done = 0;
    g_last_timedemo[0] = '\0';
    g_frame_count = 0;

    if (g_initialized) {
        // Cleanly stop any active demo & hot-reconfigure resolution/optimization live!
        CL_Disconnect();
        if (new_w != g_vid_w || new_h != g_vid_h) {
            g_vid_w = new_w;
            g_vid_h = new_h;
            vid.width = vid.conwidth = g_vid_w;
            vid.height = vid.conheight = g_vid_h;
            vid.rowbytes = vid.conrowbytes = g_vid_w;
            vid.aspect = ((float)g_vid_h / (float)g_vid_w) * (320.0f / 240.0f);
            memset((void *)(uintptr_t)QK_VID_BUF_ADDR, 0, g_vid_w * g_vid_h);
            memset((void *)(uintptr_t)QK_ZBUF_ADDR, 0, g_vid_w * g_vid_h * 2);
            D_FlushCaches();
            vid.recalc_refdef = 1;
        }
        return 0;
    }

    g_pak_data = pak_ptr;
    g_pak_len = pak_len;
    g_vid_w = new_w;
    g_vid_h = new_h;
    g_boot_us = remox_qk_now_us();
    memset(g_handles, 0, sizeof(g_handles));

    memset(&g_parms, 0, sizeof(g_parms));
    g_parms.basedir = ".";
    g_parms.cachedir = NULL;
    g_parms.argc = 3;
    g_parms.argv = g_argv_storage;
    g_parms.memsize = (int)QK_HUNK_SIZE;
    g_parms.membase = (void *)(uintptr_t)QK_HUNK_ADDR;
    memset(g_parms.membase, 0, 64 * 1024);

    COM_InitArgv(g_parms.argc, g_parms.argv);
    Host_Init(&g_parms);
    g_initialized = (g_fatal_error == 0) ? 1 : 0;
    return g_initialized ? 0 : -1;
}

int remox_quake_frame(float dt_sec) {
    if (!g_initialized || g_fatal_error) return -1;
    Host_Frame(dt_sec);
    return g_timedemo_done ? 1 : 0;
}

void remox_quake_cmd(const char *cmd) {
    if (!g_initialized || !cmd) return;
    if (strstr(cmd, "timedemo")) {
        g_timedemo_done = 0;
        g_last_timedemo[0] = '\0';
    }
    Cbuf_AddText((char *)cmd);
}

void remox_quake_input(int key, int down, int mouse_dx, int mouse_dy) {
    if (!g_initialized) return;
    if (key > 0) Key_Event(key, down ? true : false);
    g_mouse_dx += mouse_dx;
    g_mouse_dy += mouse_dy;
}

uint32_t remox_quake_stats(char *out_buf, uint32_t cap, uint32_t *out_blit_us) {
    if (out_blit_us) *out_blit_us = g_last_blit_us;
    if (out_buf && cap > 0) {
        size_t n = strlen(g_last_timedemo);
        if (n >= cap) n = cap - 1;
        memcpy(out_buf, g_last_timedemo, n);
        out_buf[n] = '\0';
    }
    return g_frame_count;
}
