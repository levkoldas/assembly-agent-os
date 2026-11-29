/* av1_post_test.c - host test of lib/media/av1_post.asm (AV1 spec 7.14-7.18)
 * and of the u16 entry points it drives in superres.asm / film_grain.asm.
 *
 * Every expected result comes from a straightforward C transcription of the
 * specification text written here: the loop filter process (7.14), the
 * CDEF process (7.15), the upscaling process (7.16), the loop restoration
 * process (7.17, iterating the spec's 4x4 blocks literally) and the film
 * grain synthesis process (7.18.3, with the spec's full-frame noiseStripe /
 * noiseImage arrays).  Contract offsets come from tests/av1_post_offsets.gen.h
 * generated from lib/media/av1_dec.inc.  Gaussian_Sequence is read from the
 * generated lib/media/av1_grain.inc (verified against the spec by
 * `make spec-tables-verify`); all other tables are transcribed below. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "av1_post_offsets.gen.h"

/* av1_kernels.asm: fills a context's kernel table (AV1_SIMD_* flags). */
extern void av1_select_kernels(void *kt, uint32_t simd);

extern char av1_post_frame[], av1_output_frame[];
extern uint64_t av1_film_grain_work_size16(uint32_t w, uint32_t subx, uint32_t suby);
extern int av1_film_grain_apply16(void *record);

/* Decoder-internal routines take r15 = AV1D context.  post_call sets it,
 * passes one argument, and returns eax - or 0x7777 when the callee did not
 * preserve rbx, r12-r15 (rbp is checked through the frame restore). */
long post_call(void *context, void *fn, void *arg);
__asm__(".text\n"
        ".globl post_call\n"
        "post_call:\n"
        "    push %rbp\n"
        "    mov %rsp, %rbp\n"
        "    push %r15\n"
        "    push %rbx\n"
        "    push %r12\n"
        "    push %r13\n"
        "    push %r14\n"
        "    sub $8, %rsp\n"
        "    mov %rdi, (%rsp)\n"
        "    mov %rdi, %r15\n"
        "    mov %rsi, %r11\n"
        "    mov %rdx, %rdi\n"
        "    movabs $0x1111111111111111, %rbx\n"
        "    movabs $0x2222222222222222, %r12\n"
        "    movabs $0x3333333333333333, %r13\n"
        "    movabs $0x4444444444444444, %r14\n"
        "    call *%r11\n"
        "    cmp (%rsp), %r15\n"
        "    jne 1f\n"
        "    movabs $0x1111111111111111, %rcx\n"
        "    cmp %rcx, %rbx\n"
        "    jne 1f\n"
        "    movabs $0x2222222222222222, %rcx\n"
        "    cmp %rcx, %r12\n"
        "    jne 1f\n"
        "    movabs $0x3333333333333333, %rcx\n"
        "    cmp %rcx, %r13\n"
        "    jne 1f\n"
        "    movabs $0x4444444444444444, %rcx\n"
        "    cmp %rcx, %r14\n"
        "    je 2f\n"
        "1:  mov $0x7777, %eax\n"
        "2:  lea -40(%rbp), %rsp\n"
        "    pop %r14\n"
        "    pop %r13\n"
        "    pop %r12\n"
        "    pop %rbx\n"
        "    pop %r15\n"
        "    pop %rbp\n"
        "    ret\n");

static int failures;
/* reference-path coverage: narrow, wide log2 3, wide log2 4, CDEF blocks
 * filtered, Wiener blocks, self-guided blocks, superres planes, grain */
static long cov_narrow, cov_wide3, cov_wide4, cov_cdef, cov_wiener, cov_sgr, cov_upscale, cov_grain;
#define CHECK(c, ...) do { if (!(c)) { failures++; fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); } } while (0)

static uint32_t rng = 0x12345678u;
static uint32_t rnd(void)
{
    rng ^= rng << 13;
    rng ^= rng >> 17;
    rng ^= rng << 5;
    return rng;
}
static int rr(int lo, int hi) { return lo + (int)(rnd() % (uint32_t)(hi - lo + 1)); }

static int imin(int a, int b) { return a < b ? a : b; }
static int imax(int a, int b) { return a > b ? a : b; }
static int clip3(int lo, int hi, int v) { return v < lo ? lo : v > hi ? hi : v; }
static int iabs(int v) { return v < 0 ? -v : v; }
static int64_t round2(int64_t x, int n) { return n == 0 ? x : (x + ((int64_t)1 << (n - 1))) >> n; }
static int floor_log2(uint32_t x) { int s = 0; while (x > 1) { x >>= 1; s++; } return s; }

/* ---- spec tables (9.3, 7.15, 7.16, 7.17) ---- */
static const int Num_4x4_Blocks_Wide[22] = { 1, 1, 2, 2, 2, 4, 4, 4, 8, 8, 8,
    16, 16, 16, 32, 32, 1, 4, 2, 8, 4, 16 };
static const int Num_4x4_Blocks_High[22] = { 1, 2, 1, 2, 4, 2, 4, 8, 4, 8, 16,
    8, 16, 32, 16, 32, 4, 1, 8, 2, 16, 4 };
static const int Tx_Width[19] = { 4, 8, 16, 32, 64, 4, 8, 8, 16, 16, 32, 32, 64, 4, 16, 8, 32, 16, 64 };
static const int Tx_Height[19] = { 4, 8, 16, 32, 64, 8, 4, 16, 8, 32, 16, 64, 32, 16, 4, 32, 8, 64, 16 };
static const int Cdef_Uv_Dir[2][2][8] = {
  { {0, 1, 2, 3, 4, 5, 6, 7},
    {1, 2, 2, 2, 3, 4, 6, 0} },
  { {7, 0, 2, 4, 5, 6, 6, 6},
    {0, 1, 2, 3, 4, 5, 6, 7} }
};
static const int Div_Table[9] = { 0, 840, 420, 280, 210, 168, 140, 120, 105 };
static const int Cdef_Pri_Taps[2][2] = { { 4, 2 }, { 3, 3 } };
static const int Cdef_Sec_Taps[2][2] = { { 2, 1 }, { 2, 1 } };
static const int Cdef_Directions[8][2][2] = {
  { { -1, 1 }, { -2,  2 } },
  { {  0, 1 }, { -1,  2 } },
  { {  0, 1 }, {  0,  2 } },
  { {  0, 1 }, {  1,  2 } },
  { {  1, 1 }, {  2,  2 } },
  { {  1, 0 }, {  2,  1 } },
  { {  1, 0 }, {  2,  0 } },
  { {  1, 0 }, {  2, -1 } }
};
static const int Upscale_Filter[64][8] = {
  { 0, 0, 0, 128, 0, 0, 0, 0 },        { 0, 0, -1, 128, 2, -1, 0, 0 },
  { 0, 1, -3, 127, 4, -2, 1, 0 },      { 0, 1, -4, 127, 6, -3, 1, 0 },
  { 0, 2, -6, 126, 8, -3, 1, 0 },      { 0, 2, -7, 125, 11, -4, 1, 0 },
  { -1, 2, -8, 125, 13, -5, 2, 0 },    { -1, 3, -9, 124, 15, -6, 2, 0 },
  { -1, 3, -10, 123, 18, -6, 2, -1 },  { -1, 3, -11, 122, 20, -7, 3, -1 },
  { -1, 4, -12, 121, 22, -8, 3, -1 },  { -1, 4, -13, 120, 25, -9, 3, -1 },
  { -1, 4, -14, 118, 28, -9, 3, -1 },  { -1, 4, -15, 117, 30, -10, 4, -1 },
  { -1, 5, -16, 116, 32, -11, 4, -1 }, { -1, 5, -16, 114, 35, -12, 4, -1 },
  { -1, 5, -17, 112, 38, -12, 4, -1 }, { -1, 5, -18, 111, 40, -13, 5, -1 },
  { -1, 5, -18, 109, 43, -14, 5, -1 }, { -1, 6, -19, 107, 45, -14, 5, -1 },
  { -1, 6, -19, 105, 48, -15, 5, -1 }, { -1, 6, -19, 103, 51, -16, 5, -1 },
  { -1, 6, -20, 101, 53, -16, 6, -1 }, { -1, 6, -20, 99, 56, -17, 6, -1 },
  { -1, 6, -20, 97, 58, -17, 6, -1 },  { -1, 6, -20, 95, 61, -18, 6, -1 },
  { -2, 7, -20, 93, 64, -18, 6, -2 },  { -2, 7, -20, 91, 66, -19, 6, -1 },
  { -2, 7, -20, 88, 69, -19, 6, -1 },  { -2, 7, -20, 86, 71, -19, 6, -1 },
  { -2, 7, -20, 84, 74, -20, 7, -2 },  { -2, 7, -20, 81, 76, -20, 7, -1 },
  { -2, 7, -20, 79, 79, -20, 7, -2 },  { -1, 7, -20, 76, 81, -20, 7, -2 },
  { -2, 7, -20, 74, 84, -20, 7, -2 },  { -1, 6, -19, 71, 86, -20, 7, -2 },
  { -1, 6, -19, 69, 88, -20, 7, -2 },  { -1, 6, -19, 66, 91, -20, 7, -2 },
  { -2, 6, -18, 64, 93, -20, 7, -2 },  { -1, 6, -18, 61, 95, -20, 6, -1 },
  { -1, 6, -17, 58, 97, -20, 6, -1 },  { -1, 6, -17, 56, 99, -20, 6, -1 },
  { -1, 6, -16, 53, 101, -20, 6, -1 }, { -1, 5, -16, 51, 103, -19, 6, -1 },
  { -1, 5, -15, 48, 105, -19, 6, -1 }, { -1, 5, -14, 45, 107, -19, 6, -1 },
  { -1, 5, -14, 43, 109, -18, 5, -1 }, { -1, 5, -13, 40, 111, -18, 5, -1 },
  { -1, 4, -12, 38, 112, -17, 5, -1 }, { -1, 4, -12, 35, 114, -16, 5, -1 },
  { -1, 4, -11, 32, 116, -16, 5, -1 }, { -1, 4, -10, 30, 117, -15, 4, -1 },
  { -1, 3, -9, 28, 118, -14, 4, -1 },  { -1, 3, -9, 25, 120, -13, 4, -1 },
  { -1, 3, -8, 22, 121, -12, 4, -1 },  { -1, 3, -7, 20, 122, -11, 3, -1 },
  { -1, 2, -6, 18, 123, -10, 3, -1 },  { 0, 2, -6, 15, 124, -9, 3, -1 },
  { 0, 2, -5, 13, 125, -8, 2, -1 },    { 0, 1, -4, 11, 125, -7, 2, 0 },
  { 0, 1, -3, 8, 126, -6, 2, 0 },      { 0, 1, -3, 6, 127, -4, 1, 0 },
  { 0, 1, -2, 4, 127, -3, 1, 0 },      { 0, 0, -1, 2, 128, -1, 0, 0 },
};
static const int Sgr_Params[16][4] = {
  { 2, 12, 1, 4 },  { 2, 15, 1, 6 },  { 2, 18, 1, 8 },  { 2, 21, 1, 9 },
  { 2, 24, 1, 10 }, { 2, 29, 1, 11 }, { 2, 36, 1, 12 }, { 2, 45, 1, 13 },
  { 2, 56, 1, 14 }, { 2, 68, 1, 15 }, { 0, 0, 1, 5 },   { 0, 0, 1, 8 },
  { 0, 0, 1, 11 },  { 0, 0, 1, 14 },  { 2, 30, 0, 0 },  { 2, 75, 0, 0 }
};
static const int Wiener_Taps_Min[3] = { -5, -23, -17 };
static const int Wiener_Taps_Max[3] = { 10,   8,  46 };
static const int Sgrproj_Xqd_Min[2] = { -96, -32 };
static const int Sgrproj_Xqd_Max[2] = {  31,  95 };

/* block size enumerations by (width, height) in 4x4 units */
static int block_size(int w4, int h4)
{
    for (int b = 0; b < 22; b++)
        if (Num_4x4_Blocks_Wide[b] == w4 && Num_4x4_Blocks_High[b] == h4)
            return b;
    return -1;
}
static int tx_size(int w, int h)
{
    for (int t = 0; t < 19; t++)
        if (Tx_Width[t] == w && Tx_Height[t] == h)
            return t;
    return -1;
}

/* ---- context accessors ---- */
static void put8(void *b, size_t off, int v) { ((uint8_t *)b)[off] = (uint8_t)v; }
static void put16(void *b, size_t off, int v) { int16_t x = (int16_t)v; memcpy((char *)b + off, &x, 2); }
static void put32(void *b, size_t off, int v) { int32_t x = v; memcpy((char *)b + off, &x, 4); }
static void putp(void *b, size_t off, const void *p) { uint64_t x = (uintptr_t)p; memcpy((char *)b + off, &x, 8); }
static uint32_t get32(const void *b, size_t off) { uint32_t x; memcpy(&x, (const char *)b + off, 4); return x; }
static void *getp(const void *b, size_t off) { uint64_t x; memcpy(&x, (const char *)b + off, 8); return (void *)(uintptr_t)x; }

/* ---- frame state shared by the decoder context and the reference ---- */
typedef struct {
    int W, H, UW, bd, mono, np, subx, suby;
    int mi_cols, mi_rows, mi_stride, mi_rows_alloc;
    int plane_w, plane_h;
    int pw[3], ph[3];            /* allocated plane dims (samples) */
    uint16_t *cur[3];
    /* av1_post's only work memory: line buffers sized exactly as the pool
       carves them, so the in-place pipeline cannot hold a frame copy */
    uint16_t *lines[3], *gout[3], *gwork, *cdo[3];
    size_t line_rows;
    void *ctx, *fr;
    /* per-MI model (luma 4x4 units, stride mi_stride) */
    uint8_t *misize, *skip, *ymode, *seg, *txp[3];
    int8_t *ref0, *dlf;
    /* frame header values */
    int lvl[4], sharp, delta_en, ref_deltas[8], mode_deltas[2];
    int seg_en, feat_en[8][8], feat_data[8][8], delta_lf_multi;
    int cdef_damping, cdef_bits, cdef_ypri[8], cdef_ysec[8], cdef_uvpri[8], cdef_uvsec[8];
    int8_t *cdef_idx;
    int cdef_stride;
    int use_superres, denom;
    int lr_type[3], lr_size[3], uses_lr;
    int unit_rows[3], unit_cols[3], lr_stride[3];
    uint8_t *lru[3];
} Frame;

static void frame_free(Frame *f)
{
    for (int p = 0; p < 3; p++) {
        free(f->cur[p]);
        free(f->lines[p]);
        free(f->gout[p]);
        free(f->cdo[p]);
        free(f->txp[p]);
        free(f->lru[p]);
    }
    free(f->misize); free(f->skip); free(f->ymode); free(f->seg);
    free(f->ref0); free(f->dlf); free(f->cdef_idx);
    free(f->gwork);
    free(f->ctx); free(f->fr);
}

static void frame_new(Frame *f, int W, int H, int UW, int bd, int mono)
{
    memset(f, 0, sizeof *f);
    f->W = W; f->H = H; f->UW = UW; f->bd = bd; f->mono = mono;
    f->np = mono ? 1 : 3;
    f->subx = 1; f->suby = 1;
    f->mi_cols = 2 * ((W + 7) >> 3);
    f->mi_rows = 2 * ((H + 7) >> 3);
    f->mi_stride = f->mi_cols + 32;
    f->mi_rows_alloc = f->mi_rows + 32;
    f->plane_w = ((imax(W, UW) + 7) & ~7) + 160;
    f->plane_h = ((H + 7) & ~7) + 160;
    for (int p = 0; p < 3; p++) {
        f->pw[p] = p ? f->plane_w >> 1 : f->plane_w;
        f->ph[p] = p ? f->plane_h >> 1 : f->plane_h;
        size_t n = (size_t)f->pw[p] * f->ph[p];
        f->cur[p] = calloc(n, 2);
        f->line_rows = C_AV1_POST_LINE_FIXED + 4 * (((size_t)f->plane_h + 71) >> 6);
        f->lines[p] = malloc(f->line_rows * f->pw[p] * 2);
        memset(f->lines[p], 0xEE, f->line_rows * f->pw[p] * 2);
        f->cdo[p] = malloc(n * 2); /* CdefFrame planes (av1_post_cdef_band) */
        memset(f->cdo[p], 0xEE, n * 2);
        f->gout[p] = malloc(n * 2);
        memset(f->gout[p], 0xEE, n * 2);
        if (!p) {
            f->gwork = malloc(n * 2);
            memset(f->gwork, 0xEE, n * 2);
        }
        f->txp[p] = calloc((size_t)f->mi_stride * f->mi_rows_alloc, 1);
    }
    size_t nm = (size_t)f->mi_stride * f->mi_rows_alloc;
    f->misize = calloc(nm, 1); f->skip = calloc(nm, 1); f->ymode = calloc(nm, 1);
    f->seg = calloc(nm, 1); f->ref0 = calloc(nm, 1); f->dlf = calloc(nm * 4, 1);
    f->cdef_stride = (f->mi_cols + 15) / 16 + 1;
    f->cdef_idx = malloc((size_t)f->cdef_stride * ((f->mi_rows + 15) / 16));
    memset(f->cdef_idx, -1, (size_t)f->cdef_stride * ((f->mi_rows + 15) / 16));
    f->ctx = aligned_alloc(64, (AV1D_SIZE + 63) & ~(size_t)63);
    memset(f->ctx, 0, AV1D_SIZE);
    /* alternate the scalar and (host permitting) AVX2 kernel tables */
    static unsigned frames;
    __builtin_cpu_init();
    av1_select_kernels((uint8_t *)f->ctx + AV1D_kt,
                       __builtin_cpu_supports("avx2") ? (frames++ & 1) : 0);
    f->fr = aligned_alloc(64, FR_SIZE);
    memset(f->fr, 0, FR_SIZE);
}

/* ---- random content ---- */
static void fill_planes(Frame *f)
{
    int maxv = (1 << f->bd) - 1;
    for (int p = 0; p < f->np; p++) {
        int sx = p ? f->subx : 0, sy = p ? f->suby : 0;
        int w = ((f->mi_cols * 4) >> sx), h = ((f->mi_rows * 4) >> sy);
        int bs = 4 << rr(0, 3);
        for (int by = 0; by < h; by += bs)
            for (int bx = 0; bx < w; bx += bs) {
                int base = rr(0, maxv), gx = rr(-3, 3), gy = rr(-3, 3);
                int noise = rr(0, 3) == 0 ? (maxv >> 3) : rr(0, 2) << (f->bd - 8);
                for (int y = by; y < imin(h, by + bs); y++)
                    for (int x = bx; x < imin(w, bx + bs); x++) {
                        int v = base + gx * (x - bx) + gy * (y - by) + (noise ? rr(-noise, noise) : 0);
                        f->cur[p][y * f->pw[p] + x] = (uint16_t)clip3(0, maxv, v);
                    }
            }
    }
}

/* Random partition of the MI grid into blocks with transform sizes. */
static void place_block(Frame *f, int r, int c, int w4, int h4)
{
    int bs = block_size(w4, h4);
    int inter = rr(0, 1);
    int ref = inter ? rr(1, 7) : 0;
    int mode = inter ? rr(C_NEARESTMV, C_NEW_NEWMV) : rr(0, C_PAETH_PRED);
    if (inter && rr(0, 3) == 0)
        mode = rr(0, 1) ? C_GLOBALMV : C_GLOBAL_GLOBALMV;
    int skip = rr(0, 2) == 0;
    int sg = rr(0, 7);
    int dl[4];
    for (int i = 0; i < 4; i++)
        dl[i] = rr(0, 2) ? 0 : rr(-20, 20);
    /* luma transform: power-of-two divisor of the block, aspect <= 4 */
    int tw, th;
    do {
        tw = 4 << rr(0, 4);
        th = 4 << rr(0, 4);
    } while (tw > w4 * 4 || th > h4 * 4 || tx_size(tw, th) < 0);
    int txy = tx_size(tw, th);
    for (int y = r; y < r + h4 && y < f->mi_rows_alloc; y++)
        for (int x = c; x < c + w4 && x < f->mi_stride; x++) {
            size_t i = (size_t)y * f->mi_stride + x;
            f->misize[i] = (uint8_t)bs; f->skip[i] = (uint8_t)skip;
            f->ymode[i] = (uint8_t)mode; f->ref0[i] = (int8_t)ref;
            f->seg[i] = (uint8_t)sg;
            for (int k = 0; k < 4; k++)
                f->dlf[i * 4 + k] = (int8_t)dl[k];
            f->txp[0][i] = (uint8_t)txy;
        }
    /* chroma transform over the block's chroma area (4:2:0) */
    int cw = imax((w4 * 4) >> 1, 4), ch = imax((h4 * 4) >> 1, 4);
    int ctw, cth;
    do {
        ctw = 4 << rr(0, 3);
        cth = 4 << rr(0, 3);
    } while (ctw > cw || cth > ch || tx_size(ctw, cth) < 0);
    if (w4 == 1 || h4 == 1) { ctw = 4; cth = 4; }
    int ctx_ = tx_size(ctw, cth);
    for (int y = r >> 1; y < (r >> 1) + ch / 4 && y < f->mi_rows_alloc; y++)
        for (int x = c >> 1; x < (c >> 1) + cw / 4 && x < f->mi_stride; x++) {
            f->txp[1][(size_t)y * f->mi_stride + x] = (uint8_t)ctx_;
            f->txp[2][(size_t)y * f->mi_stride + x] = (uint8_t)ctx_;
        }
}

static void partition(Frame *f, int r, int c, int n4)
{
    if (r >= f->mi_rows || c >= f->mi_cols)
        return;
    if (n4 > 2 && rr(0, 9) < 6) {
        int h = n4 / 2;
        partition(f, r, c, h); partition(f, r, c + h, h);
        partition(f, r + h, c, h); partition(f, r + h, c + h, h);
        return;
    }
    int k = rr(0, 3);
    if (k == 0 || n4 == 1)
        place_block(f, r, c, n4, n4);
    else if (k == 1) {
        place_block(f, r, c, n4, n4 / 2);
        place_block(f, r + n4 / 2, c, n4, n4 / 2);
    } else if (k == 2) {
        place_block(f, r, c, n4 / 2, n4);
        place_block(f, r, c + n4 / 2, n4 / 2, n4);
    } else if (n4 == 2) {
        for (int i = 0; i < 4; i++)
            place_block(f, r + (i >> 1), c + (i & 1), 1, 1);
    } else
        place_block(f, r, c, n4, n4);
}

static void random_lf_params(Frame *f)
{
    for (int i = 0; i < 4; i++)
        f->lvl[i] = rr(0, 4) == 0 ? 0 : rr(1, 63);
    if (f->lvl[0] == 0 && f->lvl[1] == 0)
        f->lvl[rr(0, 1)] = rr(1, 63);
    f->sharp = rr(0, 7);
    f->delta_en = rr(0, 1);
    for (int i = 0; i < 8; i++)
        f->ref_deltas[i] = rr(0, 1) ? rr(-63, 63) : 0;
    f->mode_deltas[0] = rr(-63, 63);
    f->mode_deltas[1] = rr(-63, 63);
    f->seg_en = rr(0, 1);
    for (int s = 0; s < 8; s++)
        for (int k = 0; k < 8; k++) {
            f->feat_en[s][k] = rr(0, 2) == 0;
            f->feat_data[s][k] = rr(-63, 63);
        }
    f->delta_lf_multi = rr(0, 1);
}

static void random_cdef(Frame *f, int enabled)
{
    f->cdef_damping = rr(3, 6);
    f->cdef_bits = rr(0, 3);
    for (int i = 0; i < 8; i++) {
        static const int sec[4] = { 0, 1, 2, 4 };
        f->cdef_ypri[i] = rr(0, 3) == 0 ? 0 : rr(0, 15);
        f->cdef_ysec[i] = sec[rr(0, 3)];
        f->cdef_uvpri[i] = rr(0, 3) == 0 ? 0 : rr(0, 15);
        f->cdef_uvsec[i] = sec[rr(0, 3)];
    }
    for (int r = 0; r < (f->mi_rows + 15) / 16; r++)
        for (int c = 0; c < (f->mi_cols + 15) / 16; c++)
            f->cdef_idx[r * f->cdef_stride + c] =
                (int8_t)(enabled && rr(0, 4) ? rr(0, (1 << f->cdef_bits) - 1) : -1);
}

static int count_units(int unit, int size) { return imax((size + (unit >> 1)) / unit, 1); }

static void random_lr(Frame *f, int enabled)
{
    f->uses_lr = 0;
    int lsize = 64 << rr(0, 2);
    int uvshift = rr(0, 1);
    for (int p = 0; p < 3; p++) {
        f->lr_type[p] = (enabled && p < f->np) ? rr(0, 3) : 0;
        if (f->lr_type[p] == 3)     /* RESTORE_SWITCHABLE as a frame type */
            f->lr_type[p] = 3;
        f->lr_size[p] = p ? lsize >> uvshift : lsize;
        int sx = p ? f->subx : 0, sy = p ? f->suby : 0;
        f->unit_rows[p] = count_units(f->lr_size[p], (f->H + sy) >> sy);
        f->unit_cols[p] = count_units(f->lr_size[p], (f->UW + sx) >> sx);
        f->lr_stride[p] = f->unit_cols[p] + 2;
        free(f->lru[p]);
        f->lru[p] = calloc((size_t)f->lr_stride[p] * f->unit_rows[p], LRU_SIZE);
        if (f->lr_type[p] != 0)
            f->uses_lr = 1;
        for (int u = 0; u < f->lr_stride[p] * f->unit_rows[p]; u++) {
            uint8_t *e = f->lru[p] + (size_t)u * LRU_SIZE;
            int t = f->lr_type[p];
            int ut = t == 3 ? rr(0, 2) : t == 0 ? 0 : (rr(0, 4) ? t : 0);
            /* frame types 1 = WIENER, 2 = SGRPROJ, 3 = SWITCHABLE */
            put8(e, LRU_type, ut == 1 ? C_RESTORE_WIENER : ut == 2 ? C_RESTORE_SGRPROJ : C_RESTORE_NONE);
            for (int pass = 0; pass < 2; pass++)
                for (int j = 0; j < 3; j++)
                    put8(e, LRU_wiener + pass * 3 + j,
                         (p && j == 0) ? 0 : rr(Wiener_Taps_Min[j], Wiener_Taps_Max[j]));
            int set = rr(0, 15);
            put8(e, LRU_sgr_set, set);
            int x0 = Sgr_Params[set][0] ? rr(Sgrproj_Xqd_Min[0], Sgrproj_Xqd_Max[0]) : 0;
            int x1 = Sgr_Params[set][2] ? rr(Sgrproj_Xqd_Min[1], Sgrproj_Xqd_Max[1])
                                        : clip3(Sgrproj_Xqd_Min[1], Sgrproj_Xqd_Max[1], 128 - x0);
            put16(e, LRU_sgr_xqd, x0);
            put16(e, LRU_sgr_xqd + 2, x1);
        }
    }
    /* frame-level FrameRestorationType: switchable stays 3 */
}

/* Write the model into the AV1D context and MI records. */
static void sync_ctx(Frame *f, uint8_t *mi)
{
    void *c = f->ctx;
    put32(c, AV1D_BitDepth, f->bd);
    put32(c, AV1D_mono_chrome, f->mono);
    put32(c, AV1D_NumPlanes, f->np);
    put32(c, AV1D_subsampling_x, f->subx);
    put32(c, AV1D_subsampling_y, f->suby);
    put32(c, AV1D_FrameWidth, f->W);
    put32(c, AV1D_FrameHeight, f->H);
    put32(c, AV1D_UpscaledWidth, f->UW);
    put32(c, AV1D_use_superres, f->use_superres);
    put32(c, AV1D_SuperresDenom, f->denom);
    put32(c, AV1D_MiCols, f->mi_cols);
    put32(c, AV1D_MiRows, f->mi_rows);
    put32(c, AV1D_mi_stride, f->mi_stride);
    put32(c, AV1D_mi_rows_alloc, f->mi_rows_alloc);
    put32(c, AV1D_plane_w, f->plane_w);
    put32(c, AV1D_plane_h, f->plane_h);
    for (int i = 0; i < 4; i++)
        put32(c, AV1D_loop_filter_level + 4 * i, f->lvl[i]);
    put32(c, AV1D_loop_filter_sharpness, f->sharp);
    put32(c, AV1D_loop_filter_delta_enabled, f->delta_en);
    for (int i = 0; i < 8; i++)
        put8(c, AV1D_loop_filter_ref_deltas + i, f->ref_deltas[i]);
    put8(c, AV1D_loop_filter_mode_deltas, f->mode_deltas[0]);
    put8(c, AV1D_loop_filter_mode_deltas + 1, f->mode_deltas[1]);
    put32(c, AV1D_segmentation_enabled, f->seg_en);
    for (int s = 0; s < 8; s++)
        for (int k = 0; k < 8; k++) {
            put8(c, AV1D_FeatureEnabled + s * 8 + k, f->feat_en[s][k]);
            put16(c, AV1D_FeatureData + (s * 8 + k) * 2, f->feat_data[s][k]);
        }
    put32(c, AV1D_delta_lf_multi, f->delta_lf_multi);
    put32(c, AV1D_CdefDamping, f->cdef_damping);
    put32(c, AV1D_cdef_bits, f->cdef_bits);
    for (int i = 0; i < 8; i++) {
        put8(c, AV1D_cdef_y_pri_strength + i, f->cdef_ypri[i]);
        put8(c, AV1D_cdef_y_sec_strength + i, f->cdef_ysec[i]);
        put8(c, AV1D_cdef_uv_pri_strength + i, f->cdef_uvpri[i]);
        put8(c, AV1D_cdef_uv_sec_strength + i, f->cdef_uvsec[i]);
    }
    putp(c, AV1D_cdef_idx, f->cdef_idx);
    put32(c, AV1D_cdef_stride, f->cdef_stride);
    put32(c, AV1D_UsesLr, f->uses_lr);
    for (int p = 0; p < 3; p++) {
        int t = f->lr_type[p];
        put32(c, AV1D_FrameRestorationType + 4 * p,
              t == 0 ? C_RESTORE_NONE : t == 1 ? C_RESTORE_WIENER : t == 2 ? C_RESTORE_SGRPROJ : 3);
        put32(c, AV1D_LoopRestorationSize + 4 * p, f->lr_size[p]);
        put32(c, AV1D_lr_stride + 4 * p, f->lr_stride[p]);
        putp(c, AV1D_lr + 8 * p, f->lru[p]);
    }
    for (int p = 0; p < 3; p++) {
        putp(c, AV1D_post_lines + p * 8, f->lines[p]);
        putp(c, AV1D_grain_out + p * 8, f->gout[p]);
        putp(c, AV1D_cdef_out + p * 8, f->cdo[p]);
    }
    putp(c, AV1D_grain_work, f->gwork);
    putp(f->fr, FR_y, f->cur[0]);
    putp(f->fr, FR_u, f->cur[1]);
    putp(f->fr, FR_v, f->cur[2]);
    put32(f->fr, FR_stride_y, f->pw[0] * 2);
    put32(f->fr, FR_stride_uv, f->pw[1] * 2);
    putp(c, AV1D_cur, f->fr);
    putp(c, AV1D_mi, mi);
    for (int y = 0; mi && y < f->mi_rows_alloc; y++)
        for (int x = 0; x < f->mi_stride; x++) {
            size_t i = (size_t)y * f->mi_stride + x;
            uint8_t *m = mi + i * MI_SIZE_BYTES;
            memset(m, 0, MI_SIZE_BYTES);
            m[MI_size] = f->misize[i];
            m[MI_y_mode] = f->ymode[i];
            m[MI_is_inter] = f->ref0[i] > 0;
            m[MI_skip] = f->skip[i];
            m[MI_segment_id] = f->seg[i];
            m[MI_ref0] = (uint8_t)f->ref0[i];
            m[MI_lf_tx_y] = f->txp[0][i];
            m[MI_lf_tx_u] = f->txp[1][i];
            m[MI_lf_tx_v] = f->txp[2][i];
            for (int k = 0; k < 4; k++)
                m[MI_delta_lf + k] = (uint8_t)f->dlf[i * 4 + k];
        }
}

/* ====================== reference: 7.14 loop filter ====================== */
typedef struct { uint16_t *pl[3]; int stride[3]; } Planes;

static int ref_strength(const Frame *f, int row, int col, int plane, int pass,
                        int *limit, int *blimit, int *thresh)
{
    size_t i = (size_t)row * f->mi_stride + col;
    int segment = f->seg[i], ref = f->ref0[i], mode = f->ymode[i];
    int modeType = (mode >= C_NEARESTMV && mode != C_GLOBALMV && mode != C_GLOBAL_GLOBALMV) ? 1 : 0;
    int deltaLF = f->delta_lf_multi ? f->dlf[i * 4 + (plane == 0 ? pass : plane + 1)] : f->dlf[i * 4];
    /* 7.14.5 */
    int idx = plane == 0 ? pass : plane + 1;
    int base = clip3(0, 63, deltaLF + f->lvl[idx]);
    int lvlSeg = base;
    int feature = 1 + idx;
    if (f->seg_en && f->feat_en[segment][feature]) {
        lvlSeg = f->feat_data[segment][feature] + lvlSeg;
        lvlSeg = clip3(0, 63, lvlSeg);
    }
    if (f->delta_en) {
        int nShift = lvlSeg >> 5;
        if (ref == 0)
            lvlSeg = lvlSeg + (f->ref_deltas[0] * (1 << nShift));
        else
            lvlSeg = lvlSeg + (f->ref_deltas[ref] * (1 << nShift)) + (f->mode_deltas[modeType] * (1 << nShift));
        lvlSeg = clip3(0, 63, lvlSeg);
    }
    int lvl = lvlSeg;
    int shift = f->sharp > 4 ? 2 : f->sharp > 0 ? 1 : 0;
    *limit = f->sharp > 0 ? clip3(1, 9 - f->sharp, lvl >> shift) : imax(1, lvl >> shift);
    *blimit = 2 * (lvl + 2) + *limit;
    *thresh = lvl >> 4;
    return lvl;
}

static int f4clamp(int bd, int v) { return clip3(-(1 << (bd - 1)), (1 << (bd - 1)) - 1, v); }

static void ref_sample_filter(uint16_t *pl, int stride, int bd, int x, int y, int plane,
                              int limit, int blimit, int thresh, int dx, int dy, int filterSize)
{
#define S(k) ((int)pl[(y + dy * (k)) * stride + (x + dx * (k))])
    int q0 = S(0), q1 = S(1), p0 = S(-1), p1 = S(-2);
    int hevMask = 0;
    int threshBd = thresh << (bd - 8);
    hevMask |= (iabs(p1 - p0) > threshBd);
    hevMask |= (iabs(q1 - q0) > threshBd);
    int filterLen = filterSize == 4 ? 4 : plane != 0 ? 6 : filterSize == 8 ? 8 : 16;
    int limitBd = limit << (bd - 8), blimitBd = blimit << (bd - 8);
    int mask = 0;
    mask |= (iabs(p1 - p0) > limitBd);
    mask |= (iabs(q1 - q0) > limitBd);
    mask |= (iabs(p0 - q0) * 2 + iabs(p1 - q1) / 2 > blimitBd);
    if (filterLen >= 6) {
        mask |= (iabs(S(-3) - p1) > limitBd);
        mask |= (iabs(S(2) - q1) > limitBd);
    }
    if (filterLen >= 8) {
        mask |= (iabs(S(-4) - S(-3)) > limitBd);
        mask |= (iabs(S(3) - S(2)) > limitBd);
    }
    int filterMask = mask == 0;
    int thresholdBd = 1 << (bd - 8);
    int flatMask = 0, flatMask2 = 0;
    if (filterSize >= 8) {
        mask = 0;
        mask |= (iabs(p1 - p0) > thresholdBd);
        mask |= (iabs(q1 - q0) > thresholdBd);
        mask |= (iabs(S(-3) - p0) > thresholdBd);
        mask |= (iabs(S(2) - q0) > thresholdBd);
        if (filterLen >= 8) {
            mask |= (iabs(S(-4) - p0) > thresholdBd);
            mask |= (iabs(S(3) - q0) > thresholdBd);
        }
        flatMask = mask == 0;
    }
    if (filterSize >= 16) {
        mask = 0;
        mask |= (iabs(S(-7) - p0) > thresholdBd);
        mask |= (iabs(S(6) - q0) > thresholdBd);
        mask |= (iabs(S(-6) - p0) > thresholdBd);
        mask |= (iabs(S(5) - q0) > thresholdBd);
        mask |= (iabs(S(-5) - p0) > thresholdBd);
        mask |= (iabs(S(4) - q0) > thresholdBd);
        flatMask2 = mask == 0;
    }
    if (!filterMask)
        return;
    if (filterSize == 4 || !flatMask) {
        cov_narrow++;
        int half = 0x80 << (bd - 8);
        int ps1 = p1 - half, ps0 = p0 - half, qs0 = q0 - half, qs1 = q1 - half;
        int filter = hevMask ? f4clamp(bd, ps1 - qs1) : 0;
        filter = f4clamp(bd, filter + 3 * (qs0 - ps0));
        int filter1 = f4clamp(bd, filter + 4) >> 3;
        int filter2 = f4clamp(bd, filter + 3) >> 3;
        pl[y * stride + x] = (uint16_t)(f4clamp(bd, qs0 - filter1) + half);
        pl[(y - dy) * stride + x - dx] = (uint16_t)(f4clamp(bd, ps0 + filter2) + half);
        if (!hevMask) {
            filter = (int)round2(filter1, 1);
            pl[(y + dy) * stride + x + dx] = (uint16_t)(f4clamp(bd, qs1 - filter) + half);
            pl[(y - 2 * dy) * stride + x - 2 * dx] = (uint16_t)(f4clamp(bd, ps1 + filter) + half);
        }
        return;
    }
    int log2Size = (filterSize == 8 || !flatMask2) ? 3 : 4;
    if (log2Size == 3) cov_wide3++; else cov_wide4++;
    int n = log2Size == 4 ? 6 : plane == 0 ? 3 : 2;
    int n2 = (log2Size == 3 && plane == 0) ? 0 : 1;
    int F[16];
    for (int i = -n; i < n; i++) {
        int t = 0;
        for (int j = -n; j <= n; j++) {
            int p = clip3(-(n + 1), n, i + j);
            int tap = (iabs(j) <= n2) ? 2 : 1;
            t += S(p) * tap;
        }
        F[i + 8] = (int)round2(t, log2Size);
    }
    for (int i = -n; i < n; i++)
        pl[(y + i * dy) * stride + x + i * dx] = (uint16_t)F[i + 8];
#undef S
}

static void ref_edge(const Frame *f, Planes *cf, int plane, int pass, int row, int col)
{
    int subX = plane ? f->subx : 0, subY = plane ? f->suby : 0;
    int dx = pass == 0 ? 1 : 0, dy = pass == 0 ? 0 : 1;
    int x = col * 4, y = row * 4;
    row = row | subY;
    col = col | subX;
    int onScreen;
    if (x >= f->W) onScreen = 0;
    else if (y >= f->H) onScreen = 0;
    else if (pass == 0 && x == 0) onScreen = 0;
    else if (pass == 1 && y == 0) onScreen = 0;
    else onScreen = 1;
    if (!onScreen)
        return;
    int xP = x >> subX, yP = y >> subY;
    int prevRow = row - (dy << subY), prevCol = col - (dx << subX);
    size_t i = (size_t)row * f->mi_stride + col;
    int MiSize = f->misize[i];
    int txSz = f->txp[plane][(size_t)(row >> subY) * f->mi_stride + (col >> subX)];
    int bw = Num_4x4_Blocks_Wide[MiSize] * 4, bh = Num_4x4_Blocks_High[MiSize] * 4;
    int planeW = plane ? imax(bw >> subX, 4) : bw, planeH = plane ? imax(bh >> subY, 4) : bh;
    int skip = f->skip[i], isIntra = f->ref0[i] <= 0;
    int prevTxSz = f->txp[plane][(size_t)(prevRow >> subY) * f->mi_stride + (prevCol >> subX)];
    int isBlockEdge = pass == 0 ? (xP % planeW == 0) : (yP % planeH == 0);
    int isTxEdge = pass == 0 ? (xP % Tx_Width[txSz] == 0) : (yP % Tx_Height[txSz] == 0);
    int applyFilter = !isTxEdge ? 0 : (isBlockEdge || !skip || isIntra);
    int baseSize = pass == 0 ? imin(Tx_Width[prevTxSz], Tx_Width[txSz]) : imin(Tx_Height[prevTxSz], Tx_Height[txSz]);
    int filterSize = plane == 0 ? imin(16, baseSize) : imin(8, baseSize);
    int limit, blimit, thresh;
    int lvl = ref_strength(f, row, col, plane, pass, &limit, &blimit, &thresh);
    if (lvl == 0)
        lvl = ref_strength(f, prevRow, prevCol, plane, pass, &limit, &blimit, &thresh);
    for (int k = 0; k < 4; k++)
        if (applyFilter && lvl > 0)
            ref_sample_filter(cf->pl[plane], cf->stride[plane], f->bd, xP + dy * k, yP + dx * k,
                              plane, limit, blimit, thresh, dx, dy, filterSize);
}

static void ref_loop_filter(const Frame *f, Planes *cf)
{
    for (int plane = 0; plane < f->np; plane++)
        if (plane == 0 || f->lvl[1 + plane])
            for (int pass = 0; pass < 2; pass++) {
                int rowStep = plane == 0 ? 1 : (1 << f->suby);
                int colStep = plane == 0 ? 1 : (1 << f->subx);
                for (int row = 0; row < f->mi_rows; row += rowStep)
                    for (int col = 0; col < f->mi_cols; col += colStep)
                        ref_edge(f, cf, plane, pass, row, col);
            }
}

/* ========================== reference: 7.15 CDEF ========================== */
static void ref_cdef_direction(const Frame *f, const Planes *cf, int r, int c, int *yDir, int *var)
{
    int cost[8], partial[8][15];
    for (int i = 0; i < 8; i++) {
        cost[i] = 0;
        for (int j = 0; j < 15; j++)
            partial[i][j] = 0;
    }
    int bestCost = 0;
    *yDir = 0;
    int x0 = c << 2, y0 = r << 2;
    for (int i = 0; i < 8; i++)
        for (int j = 0; j < 8; j++) {
            int x = (cf->pl[0][(y0 + i) * cf->stride[0] + x0 + j] >> (f->bd - 8)) - 128;
            partial[0][i + j] += x;
            partial[1][i + j / 2] += x;
            partial[2][i] += x;
            partial[3][3 + i - j / 2] += x;
            partial[4][7 + i - j] += x;
            partial[5][3 - i / 2 + j] += x;
            partial[6][j] += x;
            partial[7][i / 2 + j] += x;
        }
    for (int i = 0; i < 8; i++) {
        cost[2] += partial[2][i] * partial[2][i];
        cost[6] += partial[6][i] * partial[6][i];
    }
    cost[2] *= Div_Table[8];
    cost[6] *= Div_Table[8];
    for (int i = 0; i < 7; i++) {
        cost[0] += (partial[0][i] * partial[0][i] + partial[0][14 - i] * partial[0][14 - i]) * Div_Table[i + 1];
        cost[4] += (partial[4][i] * partial[4][i] + partial[4][14 - i] * partial[4][14 - i]) * Div_Table[i + 1];
    }
    cost[0] += partial[0][7] * partial[0][7] * Div_Table[8];
    cost[4] += partial[4][7] * partial[4][7] * Div_Table[8];
    for (int i = 1; i < 8; i += 2) {
        for (int j = 0; j < 4 + 1; j++)
            cost[i] += partial[i][3 + j] * partial[i][3 + j];
        cost[i] *= Div_Table[8];
        for (int j = 0; j < 4 - 1; j++)
            cost[i] += (partial[i][j] * partial[i][j] + partial[i][10 - j] * partial[i][10 - j]) * Div_Table[2 * j + 2];
    }
    for (int i = 0; i < 8; i++)
        if (cost[i] > bestCost) {
            bestCost = cost[i];
            *yDir = i;
        }
    *var = (bestCost - cost[(*yDir + 4) & 7]) >> 10;
}

static int constrain(int diff, int threshold, int damping)
{
    if (!threshold)
        return 0;
    int dampingAdj = imax(0, damping - floor_log2((uint32_t)threshold));
    int sign = diff < 0 ? -1 : 1;
    return sign * clip3(0, iabs(diff), threshold - (iabs(diff) >> dampingAdj));
}

static void ref_cdef_filter(const Frame *f, const Planes *cf, Planes *out, int plane, int r, int c,
                            int priStr, int secStr, int damping, int dir)
{
    int coeffShift = f->bd - 8;
    int subX = plane > 0 ? f->subx : 0, subY = plane > 0 ? f->suby : 0;
    int x0 = (c * 4) >> subX, y0 = (r * 4) >> subY;
    int w = 8 >> subX, h = 8 >> subY;
    const uint16_t *src = cf->pl[plane];
    int st = cf->stride[plane];
    for (int i = 0; i < h; i++)
        for (int j = 0; j < w; j++) {
            int sum = 0;
            int x = src[(y0 + i) * st + x0 + j];
            int max = x, min = x;
            for (int k = 0; k < 2; k++)
                for (int sign = -1; sign <= 1; sign += 2) {
                    for (int pass = 0; pass < 3; pass++) {
                        int d = pass == 0 ? dir : pass == 1 ? ((dir - 2) & 7) : ((dir + 2) & 7);
                        int yy = y0 + i + sign * Cdef_Directions[d][k][0];
                        int xx = x0 + j + sign * Cdef_Directions[d][k][1];
                        int candidateR = (yy * (1 << subY)) >> 2;
                        int candidateC = (xx * (1 << subX)) >> 2;
                        if (!(candidateC >= 0 && candidateC < f->mi_cols && candidateR >= 0 && candidateR < f->mi_rows))
                            continue;
                        int p = src[yy * st + xx];
                        if (pass == 0)
                            sum += Cdef_Pri_Taps[(priStr >> coeffShift) & 1][k] * constrain(p - x, priStr, damping);
                        else
                            sum += Cdef_Sec_Taps[(priStr >> coeffShift) & 1][k] * constrain(p - x, secStr, damping);
                        max = imax(p, max);
                        min = imin(p, min);
                    }
                }
            out->pl[plane][(y0 + i) * out->stride[plane] + x0 + j] =
                (uint16_t)clip3(min, max, x + ((8 + sum - (sum < 0)) >> 4));
        }
}

static void ref_cdef(const Frame *f, const Planes *cf, Planes *out)
{
    for (int r = 0; r < f->mi_rows; r += 2)
        for (int c = 0; c < f->mi_cols; c += 2) {
            int idx = f->cdef_idx[(r >> 4) * f->cdef_stride + (c >> 4)];
            /* 7.15.1: copy */
            for (int p = 0; p < f->np; p++) {
                int sx = p ? f->subx : 0, sy = p ? f->suby : 0;
                for (int y = (r * 4) >> sy; y < ((r * 4) + 8) >> sy; y++)
                    for (int x = (c * 4) >> sx; x < ((c * 4) + 8) >> sx; x++)
                        out->pl[p][y * out->stride[p] + x] = cf->pl[p][y * cf->stride[p] + x];
            }
            if (idx == -1)
                continue;
            int coeffShift = f->bd - 8;
            size_t i0 = (size_t)r * f->mi_stride + c;
            int skip = f->skip[i0] && f->skip[i0 + f->mi_stride] && f->skip[i0 + 1] && f->skip[i0 + f->mi_stride + 1];
            if (skip)
                continue;
            int yDir, var;
            cov_cdef++;
            ref_cdef_direction(f, cf, r, c, &yDir, &var);
            int priStr = f->cdef_ypri[idx] << coeffShift;
            int secStr = f->cdef_ysec[idx] << coeffShift;
            int dir = priStr == 0 ? 0 : yDir;
            int varStr = (var >> 6) ? imin(floor_log2((uint32_t)(var >> 6)), 12) : 0;
            priStr = var ? (priStr * (4 + varStr) + 8) >> 4 : 0;
            int damping = f->cdef_damping + coeffShift;
            ref_cdef_filter(f, cf, out, 0, r, c, priStr, secStr, damping, dir);
            if (f->np == 1)
                continue;
            priStr = f->cdef_uvpri[idx] << coeffShift;
            secStr = f->cdef_uvsec[idx] << coeffShift;
            dir = priStr == 0 ? 0 : Cdef_Uv_Dir[f->subx][f->suby][yDir];
            damping = f->cdef_damping + coeffShift - 1;
            ref_cdef_filter(f, cf, out, 1, r, c, priStr, secStr, damping, dir);
            ref_cdef_filter(f, cf, out, 2, r, c, priStr, secStr, damping, dir);
        }
}

/* ======================== reference: 7.16 upscaling ======================= */
static void ref_upscale(const Frame *f, const Planes *in, Planes *out)
{
    for (int plane = 0; plane < f->np; plane++) {
        cov_upscale++;
        int subX = plane ? f->subx : 0, subY = plane ? f->suby : 0;
        int downscaledPlaneW = (int)round2(f->W, subX);
        int upscaledPlaneW = (int)round2(f->UW, subX);
        int planeH = (int)round2(f->H, subY);
        int stepX = ((downscaledPlaneW << 14) + (upscaledPlaneW / 2)) / upscaledPlaneW;
        int err = (upscaledPlaneW * stepX) - (downscaledPlaneW << 14);
        int initialSubpelX = (-((upscaledPlaneW - downscaledPlaneW) << (14 - 1)) + upscaledPlaneW / 2) / upscaledPlaneW +
                             (1 << (8 - 1)) - err / 2;
        initialSubpelX &= (1 << 14) - 1;
        int miW = f->mi_cols >> subX;
        int minX = 0, maxX = miW * 4 - 1;
        for (int y = 0; y < planeH; y++)
            for (int x = 0; x < upscaledPlaneW; x++) {
                int srcX = -(1 << 14) + initialSubpelX + x * stepX;
                int srcXPx = srcX >> 14;
                int srcXSubpel = (srcX & ((1 << 14) - 1)) >> 8;
                int sum = 0;
                for (int k = 0; k < 8; k++) {
                    int sampleX = clip3(minX, maxX, srcXPx + (k - 3));
                    sum += in->pl[plane][y * in->stride[plane] + sampleX] * Upscale_Filter[srcXSubpel][k];
                }
                out->pl[plane][y * out->stride[plane] + x] = (uint16_t)clip3(0, (1 << f->bd) - 1, (int)round2(sum, 7));
            }
    }
}

/* ===================== reference: 7.17 loop restoration ==================== */
typedef struct {
    const Frame *f;
    const Planes *ucur, *ucdef;
    Planes *lr;
    int StripeStartY, StripeEndY, PlaneEndX, PlaneEndY;
} LrState;

static int get_source_sample(const LrState *s, int plane, int x, int y)
{
    x = imin(s->PlaneEndX, x);
    x = imax(0, x);
    y = imin(s->PlaneEndY, y);
    y = imax(0, y);
    if (y < s->StripeStartY) {
        y = imax(s->StripeStartY - 2, y);
        return s->ucur->pl[plane][y * s->ucur->stride[plane] + x];
    } else if (y > s->StripeEndY) {
        y = imin(s->StripeEndY + 2, y);
        return s->ucur->pl[plane][y * s->ucur->stride[plane] + x];
    }
    return s->ucdef->pl[plane][y * s->ucdef->stride[plane] + x];
}

static void box_filter(const LrState *s, int plane, int x, int y, int w, int h, int set, int pass, int F[4][4])
{
    int bd = s->f->bd;
    int r = Sgr_Params[set][pass * 2 + 0];
    if (r == 0)
        return;
    int eps = Sgr_Params[set][pass * 2 + 1];
    int A[6][6], B[6][6];
    int n = (2 * r + 1) * (2 * r + 1);
    int n2e = n * n * eps;
    int sv = ((1 << 20) + n2e / 2) / n2e;
    for (int i = -1; i < h + 1; i++)
        for (int j = -1; j < w + 1; j++) {
            int64_t a = 0;
            int b = 0;
            for (int dy = -r; dy <= r; dy++)
                for (int dx = -r; dx <= r; dx++) {
                    int c = get_source_sample(s, plane, x + j + dx, y + i + dy);
                    a += c * c;
                    b += c;
                }
            a = round2(a, 2 * (bd - 8));
            int64_t d = round2(b, bd - 8);
            int64_t p = a * n - d * d;
            if (p < 0) p = 0;
            int64_t z = round2(p * sv, 20);
            int a2;
            if (z >= 255) a2 = 256;
            else if (z == 0) a2 = 1;
            else a2 = (int)(((z << 8) + (z / 2)) / (z + 1));
            int oneOverN = ((1 << 12) + (n / 2)) / n;
            int64_t b2 = (int64_t)((1 << 8) - a2) * b * oneOverN;
            A[i + 1][j + 1] = a2;
            B[i + 1][j + 1] = (int)round2(b2, 12);
        }
    for (int i = 0; i < h; i++) {
        int shift = 5;
        if (pass == 0 && (i & 1))
            shift = 4;
        for (int j = 0; j < w; j++) {
            int64_t a = 0, b = 0;
            for (int dy = -1; dy <= 1; dy++)
                for (int dx = -1; dx <= 1; dx++) {
                    int weight;
                    if (pass == 0)
                        weight = ((i + dy) & 1) ? (dx == 0 ? 6 : 5) : 0;
                    else
                        weight = (dx == 0 || dy == 0) ? 4 : 3;
                    a += weight * A[i + dy + 1][j + dx + 1];
                    b += weight * B[i + dy + 1][j + dx + 1];
                }
            int64_t v = a * s->ucdef->pl[plane][(y + i) * s->ucdef->stride[plane] + x + j] + b;
            F[i][j] = (int)round2(v, 8 + shift - 4);
        }
    }
}

static void ref_lr_block(LrState *s, int plane, int row, int col)
{
    const Frame *f = s->f;
    int lumaY = row * 4;
    int stripeNum = (lumaY + 8) / 64;
    int subX = plane ? f->subx : 0, subY = plane ? f->suby : 0;
    s->StripeStartY = ((-8 + stripeNum * 64) >> subY);
    s->StripeEndY = s->StripeStartY + (64 >> subY) - 1;
    int unitSize = f->lr_size[plane];
    int unitRows = count_units(unitSize, (int)round2(f->H, subY));
    int unitCols = count_units(unitSize, (int)round2(f->UW, subX));
    int unitRow = imin(unitRows - 1, ((row * 4 + 8) >> subY) / unitSize);
    int unitCol = imin(unitCols - 1, ((col * 4) >> subX) / unitSize);
    s->PlaneEndX = (int)round2(f->UW, subX) - 1;
    s->PlaneEndY = (int)round2(f->H, subY) - 1;
    int x = (col * 4 >> subX), y = (row * 4 >> subY);
    int w = imin(4 >> subX, s->PlaneEndX - x + 1);
    int h = imin(4 >> subY, s->PlaneEndY - y + 1);
    if (w <= 0 || h <= 0)
        return;
    const uint8_t *e = f->lru[plane] + ((size_t)unitRow * f->lr_stride[plane] + unitCol) * LRU_SIZE;
    int rType = e[LRU_type];
    uint16_t *out = s->lr->pl[plane];
    int ost = s->lr->stride[plane];
    int maxv = (1 << f->bd) - 1;
    if (rType == C_RESTORE_WIENER) {
        cov_wiener++;
        int InterRound0 = 3, InterRound1 = 11;
        int vfilter[7], hfilter[7];
        for (int pass = 0; pass < 2; pass++) {
            int *flt = pass == 0 ? vfilter : hfilter;
            flt[3] = 128;
            for (int i = 0; i < 3; i++) {
                int c = (int8_t)e[LRU_wiener + pass * 3 + i];
                flt[i] = c;
                flt[6 - i] = c;
                flt[3] -= 2 * c;
            }
        }
        int offset = 1 << (f->bd + 7 - InterRound0 - 1);
        int limit = (1 << (f->bd + 1 + 7 - InterRound0)) - 1;
        int inter[10][4];
        for (int r = 0; r < h + 6; r++)
            for (int c = 0; c < w; c++) {
                int sacc = 0;
                for (int t = 0; t < 7; t++)
                    sacc += hfilter[t] * get_source_sample(s, plane, x + c + t - 3, y + r - 3);
                int v = (int)round2(sacc, InterRound0);
                inter[r][c] = clip3(-offset, limit - offset, v);
            }
        for (int r = 0; r < h; r++)
            for (int c = 0; c < w; c++) {
                int sacc = 0;
                for (int t = 0; t < 7; t++)
                    sacc += vfilter[t] * inter[r + t][c];
                int v = (int)round2(sacc, InterRound1);
                out[(y + r) * ost + x + c] = (uint16_t)clip3(0, maxv, v);
            }
    } else if (rType == C_RESTORE_SGRPROJ) {
        cov_sgr++;
        int set = e[LRU_sgr_set];
        int16_t xq[2];
        memcpy(xq, e + LRU_sgr_xqd, 4);
        int flt0[4][4], flt1[4][4];
        box_filter(s, plane, x, y, w, h, set, 0, flt0);
        box_filter(s, plane, x, y, w, h, set, 1, flt1);
        int w0 = xq[0], w1 = xq[1], w2 = (1 << 7) - w0 - w1;
        int r0 = Sgr_Params[set][0], r1 = Sgr_Params[set][2];
        for (int i = 0; i < h; i++)
            for (int j = 0; j < w; j++) {
                int64_t u = (int64_t)s->ucdef->pl[plane][(y + i) * s->ucdef->stride[plane] + x + j] << 4;
                int64_t v = w1 * u;
                v += r0 ? (int64_t)w0 * flt0[i][j] : w0 * u;
                v += r1 ? (int64_t)w2 * flt1[i][j] : w2 * u;
                int sv = (int)round2(v, 4 + 7);
                out[(y + i) * ost + x + j] = (uint16_t)clip3(0, maxv, sv);
            }
    }
}

static void ref_lr(const Frame *f, const Planes *ucur, const Planes *ucdef, Planes *lr)
{
    LrState s = { f, ucur, ucdef, lr, 0, 0, 0, 0 };
    for (int y = 0; y < f->H; y += 4)
        for (int x = 0; x < f->UW; x += 4)
            for (int plane = 0; plane < f->np; plane++)
                if (f->lr_type[plane] != 0)
                    ref_lr_block(&s, plane, y >> 2, x >> 2);
}

/* ======================= whole post pipeline reference ===================== */
static void planes_alloc(const Frame *f, Planes *p, int copy)
{
    for (int i = 0; i < 3; i++) {
        size_t n = (size_t)f->pw[i] * f->ph[i];
        p->pl[i] = malloc(n * 2);
        p->stride[i] = f->pw[i];
        if (copy)
            memcpy(p->pl[i], f->cur[i], n * 2);
        else
            memset(p->pl[i], 0, n * 2);
    }
}
static void planes_copy(const Frame *f, Planes *dst, const Planes *src)
{
    for (int i = 0; i < 3; i++)
        memcpy(dst->pl[i], src->pl[i], (size_t)f->pw[i] * f->ph[i] * 2);
}
static void planes_free(Planes *p)
{
    for (int i = 0; i < 3; i++)
        free(p->pl[i]);
}

static void ref_post(const Frame *f, Planes *result)
{
    Planes curr, cdef, ucur, ucdef;
    planes_alloc(f, &curr, 1);
    if (f->lvl[0] || f->lvl[1])
        ref_loop_filter(f, &curr);
    planes_alloc(f, &cdef, 1);
    planes_copy(f, &cdef, &curr);
    ref_cdef(f, &curr, &cdef);
    planes_alloc(f, &ucur, 0);
    planes_alloc(f, &ucdef, 0);
    if (f->use_superres) {
        ref_upscale(f, &cdef, &ucdef);
        ref_upscale(f, &curr, &ucur);
    } else {
        planes_copy(f, &ucur, &curr);
        planes_copy(f, &ucdef, &cdef);
    }
    planes_copy(f, result, &ucdef);
    if (f->uses_lr)
        ref_lr(f, &ucur, &ucdef, result);
    planes_free(&curr);
    planes_free(&cdef);
    planes_free(&ucur);
    planes_free(&ucdef);
}

static int compare_output(const Frame *f, const Planes *ref, const char *name)
{
    for (int p = 0; p < f->np; p++) {
        int sx = p ? f->subx : 0, sy = p ? f->suby : 0;
        int w = (int)round2(f->UW, sx), h = (int)round2(f->H, sy);
        for (int y = 0; y < h; y++)
            for (int x = 0; x < w; x++) {
                int a = f->cur[p][y * f->pw[p] + x], b = ref->pl[p][y * ref->stride[p] + x];
                if (a != b) {
                    fprintf(stderr, "%s: plane %d (%d,%d) asm %d ref %d\n", name, p, x, y, a, b);
                    return 1;
                }
            }
    }
    return 0;
}

enum { T_LF = 1, T_CDEF = 2, T_SUPERRES = 4, T_LR = 8 };

static void run_post_case(const char *name, int W, int H, int bd, int mono, int tools, int denom)
{
    Frame f;
    int UW = W;
    if (tools & T_SUPERRES) {
        UW = W;
        W = (UW * 8 + denom / 2) / denom;   /* 5.9.8 superres_params / compute_image_size */
    }
    frame_new(&f, W, H, UW, bd, mono);
    f.use_superres = (tools & T_SUPERRES) != 0;
    f.denom = denom;
    fill_planes(&f);
    for (int r = 0; r < f.mi_rows; r += 16)
        for (int c = 0; c < f.mi_cols; c += 16)
            partition(&f, r, c, 16);
    if (tools & T_LF)
        random_lf_params(&f);
    random_cdef(&f, (tools & T_CDEF) != 0);
    random_lr(&f, (tools & T_LR) != 0);
    uint8_t *mi = aligned_alloc(64, (size_t)f.mi_stride * f.mi_rows_alloc * MI_SIZE_BYTES);
    sync_ctx(&f, mi);

    Planes ref;
    planes_alloc(&f, &ref, 0);
    ref_post(&f, &ref);
    long rc = post_call(f.ctx, av1_post_frame, NULL);
    CHECK(rc == C_AV1_OK, "%s: av1_post_frame rc=%ld", name, rc);
    if (rc == C_AV1_OK && compare_output(&f, &ref, name))
        failures++;
    planes_free(&ref);
    free(mi);
    frame_free(&f);
}

/* ===================== reference: 7.18.3 film grain ===================== */
static int16_t gaussian[2048];

static int load_gaussian(void)
{
    char path[1024];
    const char *file = __FILE__, *slash = strrchr(file, '/');
    size_t n = slash ? (size_t)(slash - file) : 0;
    if (n > sizeof path - 64)
        return -1;
    memcpy(path, file, n);
    strcpy(path + n, slash ? "/../lib/media/av1_grain.inc" : "lib/media/av1_grain.inc");
    FILE *fp = fopen(path, "r");
    if (!fp) {
        fprintf(stderr, "cannot open %s\n", path);
        return -1;
    }
    char line[4096];
    int found = 0, count = 0;
    while (fgets(line, sizeof line, fp) && count < 2048) {
        if (!found) {
            found = strstr(line, "av_gaussian_sequence:") != NULL;
            continue;
        }
        char *p = line;
        while (*p == ' ' || *p == '\t') p++;
        if (strncmp(p, "dw", 2) != 0)
            continue;
        p += 2;
        while (*p && count < 2048) {
            while (*p == ' ' || *p == '\t' || *p == ',') p++;
            if (!((*p >= '0' && *p <= '9') || *p == '-'))
                break;
            gaussian[count++] = (int16_t)strtol(p, &p, 10);
        }
    }
    fclose(fp);
    return count == 2048 ? 0 : -1;
}

typedef struct {
    int apply_grain, grain_seed, num_y_points, point_y_value[16], point_y_scaling[16];
    int chroma_scaling_from_luma, num_cb_points, point_cb_value[16], point_cb_scaling[16];
    int num_cr_points, point_cr_value[16], point_cr_scaling[16];
    int grain_scaling_minus_8, ar_coeff_lag, ar_coeffs_y_plus_128[24], ar_coeffs_cb_plus_128[25];
    int ar_coeffs_cr_plus_128[25], ar_coeff_shift_minus_6, grain_scale_shift;
    int cb_mult, cb_luma_mult, cb_offset, cr_mult, cr_luma_mult, cr_offset;
    int overlap_flag, clip_to_restricted_range;
} Grain;

static int RandomRegister;
static int get_random_number(int bits)
{
    int r = RandomRegister;
    int bit = ((r >> 0) ^ (r >> 1) ^ (r >> 3) ^ (r >> 12)) & 1;
    r = (r >> 1) | (bit << 15);
    int result = (r >> (16 - bits)) & ((1 << bits) - 1);
    RandomRegister = r;
    return result;
}

static int ScalingLut[3][256];
static int get_x(const Grain *g, int plane, int i)
{
    if (plane == 0 || g->chroma_scaling_from_luma) return g->point_y_value[i];
    if (plane == 1) return g->point_cb_value[i];
    return g->point_cr_value[i];
}
static int get_y(const Grain *g, int plane, int i)
{
    if (plane == 0 || g->chroma_scaling_from_luma) return g->point_y_scaling[i];
    if (plane == 1) return g->point_cb_scaling[i];
    return g->point_cr_scaling[i];
}
static int scale_lut(int bd, int plane, int index)
{
    int shift = bd - 8;
    int x = index >> shift;
    int rem = index - (x << shift);
    if (bd == 8 || x == 255)
        return ScalingLut[plane][x];
    int start = ScalingLut[plane][x], end = ScalingLut[plane][x + 1];
    return start + (int)round2((end - start) * rem, shift);
}

/* OutY/OutU/OutV modified in place (planes with the given strides). */
static void ref_film_grain(const Grain *g, int bd, int mono, int mc_identity, int w, int h,
                           int subX, int subY, uint16_t *OutY, uint16_t *OutU, uint16_t *OutV,
                           int sy, int sc)
{
    int NumPlanes = mono ? 1 : 3;
    int subsampling_x = subX, subsampling_y = subY;
    static int LumaGrain[73][82], CbGrain[73][82], CrGrain[73][82];
    RandomRegister = g->grain_seed;
    int GrainCenter = 128 << (bd - 8);
    int GrainMin = -GrainCenter;
    int GrainMax = (256 << (bd - 8)) - 1 - GrainCenter;
    /* 7.18.3.3 */
    int shift = 12 - bd + g->grain_scale_shift;
    for (int y = 0; y < 73; y++)
        for (int x = 0; x < 82; x++) {
            int gg = g->num_y_points > 0 ? gaussian[get_random_number(11)] : 0;
            LumaGrain[y][x] = (int)round2(gg, shift);
        }
    shift = g->ar_coeff_shift_minus_6 + 6;
    for (int y = 3; y < 73; y++)
        for (int x = 3; x < 82 - 3; x++) {
            int s = 0, pos = 0;
            for (int deltaRow = -g->ar_coeff_lag; deltaRow <= 0; deltaRow++) {
                for (int deltaCol = -g->ar_coeff_lag; deltaCol <= g->ar_coeff_lag; deltaCol++) {
                    if (deltaRow == 0 && deltaCol == 0)
                        break;
                    int c = g->ar_coeffs_y_plus_128[pos] - 128;
                    s += LumaGrain[y + deltaRow][x + deltaCol] * c;
                    pos++;
                }
            }
            LumaGrain[y][x] = clip3(GrainMin, GrainMax, LumaGrain[y][x] + (int)round2(s, shift));
        }
    if (!mono) {
        int chromaW = subsampling_x ? 44 : 82, chromaH = subsampling_y ? 38 : 73;
        shift = 12 - bd + g->grain_scale_shift;
        RandomRegister = g->grain_seed ^ 0xb524;
        for (int y = 0; y < chromaH; y++)
            for (int x = 0; x < chromaW; x++) {
                int gg = (g->num_cb_points > 0 || g->chroma_scaling_from_luma) ? gaussian[get_random_number(11)] : 0;
                CbGrain[y][x] = (int)round2(gg, shift);
            }
        RandomRegister = g->grain_seed ^ 0x49d8;
        for (int y = 0; y < chromaH; y++)
            for (int x = 0; x < chromaW; x++) {
                int gg = (g->num_cr_points > 0 || g->chroma_scaling_from_luma) ? gaussian[get_random_number(11)] : 0;
                CrGrain[y][x] = (int)round2(gg, shift);
            }
        shift = g->ar_coeff_shift_minus_6 + 6;
        for (int y = 3; y < chromaH; y++)
            for (int x = 3; x < chromaW - 3; x++) {
                int s0 = 0, s1 = 0, pos = 0;
                for (int deltaRow = -g->ar_coeff_lag; deltaRow <= 0; deltaRow++) {
                    for (int deltaCol = -g->ar_coeff_lag; deltaCol <= g->ar_coeff_lag; deltaCol++) {
                        int c0 = g->ar_coeffs_cb_plus_128[pos] - 128;
                        int c1 = g->ar_coeffs_cr_plus_128[pos] - 128;
                        if (deltaRow == 0 && deltaCol == 0) {
                            if (g->num_y_points > 0) {
                                int luma = 0;
                                int lumaX = ((x - 3) << subsampling_x) + 3;
                                int lumaY = ((y - 3) << subsampling_y) + 3;
                                for (int i = 0; i <= subsampling_y; i++)
                                    for (int j = 0; j <= subsampling_x; j++)
                                        luma += LumaGrain[lumaY + i][lumaX + j];
                                luma = (int)round2(luma, subsampling_x + subsampling_y);
                                s0 += luma * c0;
                                s1 += luma * c1;
                            }
                            break;
                        }
                        s0 += CbGrain[y + deltaRow][x + deltaCol] * c0;
                        s1 += CrGrain[y + deltaRow][x + deltaCol] * c1;
                        pos++;
                    }
                }
                CbGrain[y][x] = clip3(GrainMin, GrainMax, CbGrain[y][x] + (int)round2(s0, shift));
                CrGrain[y][x] = clip3(GrainMin, GrainMax, CrGrain[y][x] + (int)round2(s1, shift));
            }
    }
    /* 7.18.3.4 */
    for (int plane = 0; plane < NumPlanes; plane++) {
        int numPoints;
        if (plane == 0 || g->chroma_scaling_from_luma) numPoints = g->num_y_points;
        else if (plane == 1) numPoints = g->num_cb_points;
        else numPoints = g->num_cr_points;
        if (numPoints == 0) {
            for (int x = 0; x < 256; x++)
                ScalingLut[plane][x] = 0;
        } else {
            for (int x = 0; x < get_x(g, plane, 0); x++)
                ScalingLut[plane][x] = get_y(g, plane, 0);
            for (int i = 0; i < numPoints - 1; i++) {
                int deltaY = get_y(g, plane, i + 1) - get_y(g, plane, i);
                int deltaX = get_x(g, plane, i + 1) - get_x(g, plane, i);
                int delta = deltaY * ((65536 + (deltaX >> 1)) / deltaX);
                for (int x = 0; x < deltaX; x++) {
                    int v = get_y(g, plane, i) + ((x * delta + 32768) >> 16);
                    ScalingLut[plane][get_x(g, plane, i) + x] = v;
                }
            }
            for (int x = get_x(g, plane, numPoints - 1); x < 256; x++)
                ScalingLut[plane][x] = get_y(g, plane, numPoints - 1);
        }
    }
    /* 7.18.3.5 */
    int nStripes = ((h + 1) / 2 + 15) / 16;
    int sw = w + 64;
    int16_t *noiseStripe = calloc((size_t)nStripes * 3 * 34 * sw, 2);
#define NS(n, p, i, x) noiseStripe[(((size_t)(n) * 3 + (p)) * 34 + (i)) * sw + (x)]
    int lumaNum = 0;
    for (int y = 0; y < (h + 1) / 2; y += 16) {
        RandomRegister = g->grain_seed;
        RandomRegister ^= ((lumaNum * 37 + 178) & 255) << 8;
        RandomRegister ^= ((lumaNum * 173 + 105) & 255);
        for (int x = 0; x < (w + 1) / 2; x += 16) {
            int rand = get_random_number(8);
            int offsetX = rand >> 4, offsetY = rand & 15;
            for (int plane = 0; plane < NumPlanes; plane++) {
                int planeSubX = plane > 0 ? subX : 0, planeSubY = plane > 0 ? subY : 0;
                int planeOffsetX = planeSubX ? 6 + offsetX : 9 + offsetX * 2;
                int planeOffsetY = planeSubY ? 6 + offsetY : 9 + offsetY * 2;
                for (int i = 0; i < 34 >> planeSubY; i++)
                    for (int j = 0; j < 34 >> planeSubX; j++) {
                        int gg;
                        if (plane == 0) gg = LumaGrain[planeOffsetY + i][planeOffsetX + j];
                        else if (plane == 1) gg = CbGrain[planeOffsetY + i][planeOffsetX + j];
                        else gg = CrGrain[planeOffsetY + i][planeOffsetX + j];
                        if (planeSubX == 0) {
                            if (j < 2 && g->overlap_flag && x > 0) {
                                int old = NS(lumaNum, plane, i, x * 2 + j);
                                gg = j == 0 ? old * 27 + gg * 17 : old * 17 + gg * 27;
                                gg = clip3(GrainMin, GrainMax, (int)round2(gg, 5));
                            }
                            NS(lumaNum, plane, i, x * 2 + j) = (int16_t)gg;
                        } else {
                            if (j == 0 && g->overlap_flag && x > 0) {
                                int old = NS(lumaNum, plane, i, x + j);
                                gg = old * 23 + gg * 22;
                                gg = clip3(GrainMin, GrainMax, (int)round2(gg, 5));
                            }
                            NS(lumaNum, plane, i, x + j) = (int16_t)gg;
                        }
                    }
            }
        }
        lumaNum++;
    }
    int16_t *noiseImage[3];
    for (int plane = 0; plane < NumPlanes; plane++) {
        int planeSubX = plane > 0 ? subX : 0, planeSubY = plane > 0 ? subY : 0;
        int pw = (w + planeSubX) >> planeSubX, ph = (h + planeSubY) >> planeSubY;
        noiseImage[plane] = malloc((size_t)pw * ph * 2);
        for (int y = 0; y < ph; y++) {
            int ln = y >> (5 - planeSubY);
            int i = y - (ln << (5 - planeSubY));
            for (int x = 0; x < pw; x++) {
                int gg = NS(ln, plane, i, x);
                if (planeSubY == 0) {
                    if (i < 2 && ln > 0 && g->overlap_flag) {
                        int old = NS(ln - 1, plane, i + 32, x);
                        gg = i == 0 ? old * 27 + gg * 17 : old * 17 + gg * 27;
                        gg = clip3(GrainMin, GrainMax, (int)round2(gg, 5));
                    }
                } else {
                    if (i < 1 && ln > 0 && g->overlap_flag) {
                        int old = NS(ln - 1, plane, i + 16, x);
                        gg = old * 23 + gg * 22;
                        gg = clip3(GrainMin, GrainMax, (int)round2(gg, 5));
                    }
                }
                noiseImage[plane][(size_t)y * pw + x] = (int16_t)gg;
            }
        }
    }
#undef NS
    int minValue, maxLuma, maxChroma;
    if (g->clip_to_restricted_range) {
        minValue = 16 << (bd - 8);
        maxLuma = 235 << (bd - 8);
        maxChroma = mc_identity ? maxLuma : 240 << (bd - 8);
    } else {
        minValue = 0;
        maxLuma = (256 << (bd - 8)) - 1;
        maxChroma = maxLuma;
    }
    int ScalingShift = g->grain_scaling_minus_8 + 8;
    int cw = (w + subX) >> subX;
    if (!mono)
        for (int y = 0; y < ((h + subY) >> subY); y++)
            for (int x = 0; x < cw; x++) {
                int lumaX = x << subX, lumaY = y << subY;
                int lumaNextX = imin(lumaX + 1, w - 1);
                int averageLuma = subX ? (int)round2(OutY[lumaY * sy + lumaX] + OutY[lumaY * sy + lumaNextX], 1)
                                       : OutY[lumaY * sy + lumaX];
                if (g->num_cb_points > 0 || g->chroma_scaling_from_luma) {
                    int orig = OutU[y * sc + x], merged;
                    if (g->chroma_scaling_from_luma)
                        merged = averageLuma;
                    else {
                        int combined = averageLuma * (g->cb_luma_mult - 128) + orig * (g->cb_mult - 128);
                        merged = clip3(0, (1 << bd) - 1, (combined >> 6) + ((g->cb_offset - 256) * (1 << (bd - 8))));
                    }
                    int noise = noiseImage[1][(size_t)y * cw + x];
                    noise = (int)round2(scale_lut(bd, 1, merged) * noise, ScalingShift);
                    OutU[y * sc + x] = (uint16_t)clip3(minValue, maxChroma, orig + noise);
                }
                if (g->num_cr_points > 0 || g->chroma_scaling_from_luma) {
                    int orig = OutV[y * sc + x], merged;
                    if (g->chroma_scaling_from_luma)
                        merged = averageLuma;
                    else {
                        int combined = averageLuma * (g->cr_luma_mult - 128) + orig * (g->cr_mult - 128);
                        merged = clip3(0, (1 << bd) - 1, (combined >> 6) + ((g->cr_offset - 256) * (1 << (bd - 8))));
                    }
                    int noise = noiseImage[2][(size_t)y * cw + x];
                    noise = (int)round2(scale_lut(bd, 2, merged) * noise, ScalingShift);
                    OutV[y * sc + x] = (uint16_t)clip3(minValue, maxChroma, orig + noise);
                }
            }
    for (int y = 0; y < h; y++)
        for (int x = 0; x < w; x++) {
            int orig = OutY[y * sy + x];
            int noise = noiseImage[0][(size_t)y * w + x];
            noise = (int)round2(scale_lut(bd, 0, orig) * noise, ScalingShift);
            if (g->num_y_points > 0)
                OutY[y * sy + x] = (uint16_t)clip3(minValue, maxLuma, orig + noise);
        }
    for (int p = 0; p < NumPlanes; p++)
        free(noiseImage[p]);
    free(noiseStripe);
}

static void random_points(int *val, int *scl, int n)
{
    int x = rr(0, 255 - 16 * n > 0 ? 40 : 0);
    for (int i = 0; i < n; i++) {
        val[i] = x;
        scl[i] = rr(0, 255);
        x += rr(1, imax(1, (255 - x) / imax(1, n - i)));
        if (x > 255) x = 255;
    }
    /* keep strictly increasing inside 0..255 */
    for (int i = 1; i < n; i++)
        if (val[i] <= val[i - 1]) val[i] = val[i - 1] + 1;
}

static void random_grain(Grain *g, int mono, int force_csfl)
{
    memset(g, 0, sizeof *g);
    g->apply_grain = 1;
    g->grain_seed = rr(0, 65535);
    g->num_y_points = rr(0, 4) ? rr(1, 14) : 0;
    random_points(g->point_y_value, g->point_y_scaling, g->num_y_points);
    g->chroma_scaling_from_luma = mono ? 0 : (force_csfl ? 1 : rr(0, 3) == 0);
    if (mono || g->chroma_scaling_from_luma || g->num_y_points == 0) {
        g->num_cb_points = 0;
        g->num_cr_points = 0;
    } else {
        g->num_cb_points = rr(0, 10);
        g->num_cr_points = rr(0, 10);
    }
    random_points(g->point_cb_value, g->point_cb_scaling, g->num_cb_points);
    random_points(g->point_cr_value, g->point_cr_scaling, g->num_cr_points);
    g->grain_scaling_minus_8 = rr(0, 3);
    g->ar_coeff_lag = rr(0, 3);
    for (int i = 0; i < 24; i++) g->ar_coeffs_y_plus_128[i] = rr(96, 160);
    for (int i = 0; i < 25; i++) {
        g->ar_coeffs_cb_plus_128[i] = rr(96, 160);
        g->ar_coeffs_cr_plus_128[i] = rr(96, 160);
    }
    g->ar_coeff_shift_minus_6 = rr(0, 3);
    g->grain_scale_shift = rr(0, 3);
    g->cb_mult = rr(0, 255); g->cb_luma_mult = rr(0, 255); g->cb_offset = rr(0, 511);
    g->cr_mult = rr(0, 255); g->cr_luma_mult = rr(0, 255); g->cr_offset = rr(0, 511);
    g->overlap_flag = rr(0, 1);
    g->clip_to_restricted_range = rr(0, 1);
}

static void grain_to_fgp(const Grain *g, uint8_t *fgp)
{
    memset(fgp, 0, FGP_SIZE);
    put8(fgp, FGP_apply_grain, g->apply_grain);
    put8(fgp, FGP_num_y_points, g->num_y_points);
    put8(fgp, FGP_chroma_scaling_from_luma, g->chroma_scaling_from_luma);
    put8(fgp, FGP_num_cb_points, g->num_cb_points);
    put8(fgp, FGP_num_cr_points, g->num_cr_points);
    put8(fgp, FGP_grain_scaling_minus_8, g->grain_scaling_minus_8);
    put8(fgp, FGP_ar_coeff_lag, g->ar_coeff_lag);
    put8(fgp, FGP_ar_coeff_shift_minus_6, g->ar_coeff_shift_minus_6);
    put8(fgp, FGP_grain_scale_shift, g->grain_scale_shift);
    put8(fgp, FGP_overlap_flag, g->overlap_flag);
    put8(fgp, FGP_clip_to_restricted_range, g->clip_to_restricted_range);
    put8(fgp, FGP_cb_mult, g->cb_mult);
    put8(fgp, FGP_cb_luma_mult, g->cb_luma_mult);
    put8(fgp, FGP_cr_mult, g->cr_mult);
    put8(fgp, FGP_cr_luma_mult, g->cr_luma_mult);
    put16(fgp, FGP_grain_seed, g->grain_seed);
    put16(fgp, FGP_cb_offset, g->cb_offset);
    put16(fgp, FGP_cr_offset, g->cr_offset);
    for (int i = 0; i < 16; i++) {
        put8(fgp, FGP_point_y_value + i, g->point_y_value[i]);
        put8(fgp, FGP_point_y_scaling + i, g->point_y_scaling[i]);
        put8(fgp, FGP_point_cb_value + i, g->point_cb_value[i]);
        put8(fgp, FGP_point_cb_scaling + i, g->point_cb_scaling[i]);
        put8(fgp, FGP_point_cr_value + i, g->point_cr_value[i]);
        put8(fgp, FGP_point_cr_scaling + i, g->point_cr_scaling[i]);
    }
    for (int i = 0; i < 24; i++) put8(fgp, FGP_ar_coeffs_y_plus_128 + i, g->ar_coeffs_y_plus_128[i]);
    for (int i = 0; i < 25; i++) {
        put8(fgp, FGP_ar_coeffs_cb_plus_128 + i, g->ar_coeffs_cb_plus_128[i]);
        put8(fgp, FGP_ar_coeffs_cr_plus_128 + i, g->ar_coeffs_cr_plus_128[i]);
    }
}

static void run_grain_case(const char *name, int w, int h, int bd, int mono, int present, int apply,
                           int force_csfl, int mc)
{
    Frame f;
    frame_new(&f, w, h, w, bd, mono);
    int maxv = (1 << bd) - 1;
    for (int p = 0; p < f.np; p++)
        for (int y = 0; y < f.ph[p]; y++)
            for (int x = 0; x < f.pw[p]; x++)
                f.cur[p][y * f.pw[p] + x] = (uint16_t)(rr(0, 3) ? rr(0, maxv) : (rr(0, 1) ? 0 : maxv));
    Grain g;
    random_grain(&g, mono, force_csfl);
    g.apply_grain = apply;
    sync_ctx(&f, NULL);
    void *c = f.ctx;
    /* the sequence values the output queue entry carried */
    put32(c, AV1D_out_grain, present);
    put32(c, AV1D_out_matrix, mc);
    put32(c, AV1D_out_range, (uint32_t)(w & 1));
    put32(c, AV1D_out_mono, mono);
    put32(c, AV1D_out_show_existing, 1);
    putp(c, AV1D_out, f.fr);
    put32(f.fr, FR_upscaled_width, w);
    put32(f.fr, FR_frame_width, w);
    put32(f.fr, FR_frame_height, h);
    put32(f.fr, FR_render_width, w + 3);
    put32(f.fr, FR_render_height, h + 5);
    put32(f.fr, FR_subsampling_x, 1);
    put32(f.fr, FR_subsampling_y, 1);
    put32(f.fr, FR_bit_depth, bd);
    put32(f.fr, FR_frame_type, C_INTER_FRAME);
    grain_to_fgp(&g, (uint8_t *)f.fr + FR_grain);

    uint8_t desc[AV1_FRAME_SIZE];
    memset(desc, 0xCC, sizeof desc);
    long rc = post_call(c, av1_output_frame, desc);
    CHECK(rc == C_AV1_OK, "%s: av1_output_frame rc=%ld", name, rc);
    if (rc != C_AV1_OK) {
        frame_free(&f);
        return;
    }
    CHECK(get32(desc, AV1_FRAME_width) == (uint32_t)w && get32(desc, AV1_FRAME_height) == (uint32_t)h &&
          get32(desc, AV1_FRAME_render_width) == (uint32_t)w + 3 &&
          get32(desc, AV1_FRAME_render_height) == (uint32_t)h + 5 &&
          get32(desc, AV1_FRAME_bit_depth) == (uint32_t)bd &&
          get32(desc, AV1_FRAME_subsampling_x) == 1 && get32(desc, AV1_FRAME_subsampling_y) == 1 &&
          get32(desc, AV1_FRAME_mono_chrome) == (uint32_t)mono &&
          get32(desc, AV1_FRAME_frame_type) == C_INTER_FRAME &&
          get32(desc, AV1_FRAME_show_existing) == 1 &&
          get32(desc, AV1_FRAME_matrix) == (uint32_t)mc && get32(desc, AV1_FRAME_range) == (uint32_t)(w & 1) &&
          get32(desc, AV1_FRAME_stride_y) == (uint32_t)f.pw[0] * 2 &&
          get32(desc, AV1_FRAME_stride_uv) == (uint32_t)f.pw[1] * 2,
          "%s: descriptor fields", name);
    int grain_on = present && apply;
    uint16_t *dy = getp(desc, AV1_FRAME_y), *du = getp(desc, AV1_FRAME_u), *dv = getp(desc, AV1_FRAME_v);
    CHECK(dy == (grain_on ? f.gout[0] : f.cur[0]), "%s: luma plane pointer", name);
    if (mono)
        CHECK(du == NULL && dv == NULL, "%s: mono chroma pointers", name);
    else
        CHECK(du == (grain_on ? f.gout[1] : f.cur[1]) &&
              dv == (grain_on ? f.gout[2] : f.cur[2]),
              "%s: chroma plane pointers", name);
    /* expected output */
    uint16_t *ey = malloc((size_t)f.pw[0] * f.ph[0] * 2), *eu = malloc((size_t)f.pw[1] * f.ph[1] * 2),
             *ev = malloc((size_t)f.pw[2] * f.ph[2] * 2);
    memcpy(ey, f.cur[0], (size_t)f.pw[0] * f.ph[0] * 2);
    memcpy(eu, f.cur[1], (size_t)f.pw[1] * f.ph[1] * 2);
    memcpy(ev, f.cur[2], (size_t)f.pw[2] * f.ph[2] * 2);
    if (grain_on)
        cov_grain++;
    if (grain_on)
        ref_film_grain(&g, bd, mono, mc == C_MC_IDENTITY, w, h, 1, 1, ey, eu, ev, f.pw[0], f.pw[1]);
    int bad = 0;
    for (int y = 0; y < h && !bad; y++)
        for (int x = 0; x < w && !bad; x++)
            if (dy[y * f.pw[0] + x] != ey[y * f.pw[0] + x]) {
                fprintf(stderr, "%s: luma (%d,%d) asm %d ref %d\n", name, x, y, dy[y * f.pw[0] + x], ey[y * f.pw[0] + x]);
                bad = 1;
            }
    if (!mono)
        for (int y = 0; y < (h + 1) / 2 && !bad; y++)
            for (int x = 0; x < (w + 1) / 2 && !bad; x++) {
                size_t i = (size_t)y * f.pw[1] + x;
                if (du[i] != eu[i] || dv[i] != ev[i]) {
                    fprintf(stderr, "%s: chroma (%d,%d) asm %d/%d ref %d/%d\n", name, x, y, du[i], dv[i], eu[i], ev[i]);
                    bad = 1;
                }
            }
    failures += bad;
    free(ey); free(eu); free(ev);
    frame_free(&f);
}

/* av1_film_grain_apply16 directly: every subsampling, in-place operation and
 * the error contract. */
static void run_grain_direct(const char *name, int w, int h, int bd, int sx, int sy, int in_place)
{
    int cw = (w + sx) >> sx, ch = (h + sy) >> sy;
    int ys = w + 5, cs = cw + 3;
    int maxv = (1 << bd) - 1;
    uint16_t *src[3], *dst[3], *ref[3];
    for (int p = 0; p < 3; p++) {
        size_t n = p ? (size_t)cs * ch : (size_t)ys * h;
        src[p] = malloc(n * 2); dst[p] = malloc(n * 2); ref[p] = malloc(n * 2);
        for (size_t i = 0; i < n; i++)
            src[p][i] = (uint16_t)rr(0, maxv);
        memcpy(ref[p], src[p], n * 2);
        memset(dst[p], 0xAB, n * 2);
    }
    Grain g;
    random_grain(&g, 0, 0);
    uint8_t fgp[FGP_SIZE];
    grain_to_fgp(&g, fgp);
    uint64_t need = av1_film_grain_work_size16((uint32_t)w, (uint32_t)sx, (uint32_t)sy);
    uint8_t *work = malloc(need);
    uint8_t rec[FGX_SIZE];
    memset(rec, 0, sizeof rec);
    putp(rec, FGX_PARAMS, fgp);
    for (int p = 0; p < 3; p++) {
        putp(rec, FGX_SRC_Y + 8 * p, src[p]);
        putp(rec, FGX_DST_Y + 8 * p, in_place ? src[p] : dst[p]);
    }
    put32(rec, FGX_SRC_STRIDE_Y, ys * 2);
    put32(rec, FGX_DST_STRIDE_Y, ys * 2);
    put32(rec, FGX_SRC_STRIDE_UV, cs * 2);
    put32(rec, FGX_DST_STRIDE_UV, cs * 2);
    put32(rec, FGX_W, w);
    put32(rec, FGX_H, h);
    put32(rec, FGX_BITDEPTH, bd);
    put32(rec, FGX_SUBX, sx);
    put32(rec, FGX_SUBY, sy);
    putp(rec, FGX_WORK, work);
    uint64_t ws = need - 1;
    memcpy(rec + FGX_WORK_SIZE, &ws, 8);
    CHECK(av1_film_grain_apply16(rec) == FG_ERR_WORK, "%s: short work accepted", name);
    memcpy(rec + FGX_WORK_SIZE, &need, 8);
    put32(rec, FGX_BITDEPTH, 12);
    CHECK(av1_film_grain_apply16(rec) == FG_ERR_BITDEPTH, "%s: 12-bit accepted", name);
    put32(rec, FGX_BITDEPTH, bd);
    int rc = av1_film_grain_apply16(rec);
    CHECK(rc == FG_OK, "%s: apply16 rc=%d", name, rc);
    ref_film_grain(&g, bd, 0, 0, w, h, sx, sy, ref[0], ref[1], ref[2], ys, cs);
    for (int p = 0; p < 3 && rc == FG_OK; p++) {
        const uint16_t *out = in_place ? src[p] : dst[p];
        int pw = p ? cw : w, ph = p ? ch : h, st = p ? cs : ys;
        for (int y = 0; y < ph; y++)
            for (int x = 0; x < pw; x++)
                if (out[y * st + x] != ref[p][y * st + x]) {
                    fprintf(stderr, "%s: plane %d (%d,%d) asm %d ref %d\n", name, p, x, y,
                            out[y * st + x], ref[p][y * st + x]);
                    failures++;
                    p = 3;
                    y = ph;
                    break;
                }
    }
    for (int p = 0; p < 3; p++) {
        free(src[p]); free(dst[p]); free(ref[p]);
    }
    free(work);
}

int main(void)
{
    if (load_gaussian()) {
        fprintf(stderr, "Gaussian_Sequence not loaded\n");
        return 1;
    }
    char name[96];
    /* loop filter: random MI layouts, tx-size edges, skip/inter, deltas,
     * segmentation features, 8/10-bit, 4:2:0 and monochrome */
    static const int dims[][2] = { { 64, 64 }, { 72, 56 }, { 130, 66 }, { 33, 17 }, { 200, 136 }, { 8, 8 } };
    for (int n = 0; n < 48; n++) {
        int d = n % 6, bd = (n & 1) ? 10 : 8, mono = (n % 5) == 4;
        snprintf(name, sizeof name, "lf-%d %dx%d bd%d%s", n, dims[d][0], dims[d][1], bd, mono ? " mono" : "");
        run_post_case(name, dims[d][0], dims[d][1], bd, mono, T_LF, 8);
    }
    /* CDEF, alone and after the loop filter, with cdef_idx = -1 blocks */
    for (int n = 0; n < 40; n++) {
        int d = n % 6, bd = (n & 2) ? 10 : 8, mono = (n % 7) == 3;
        snprintf(name, sizeof name, "cdef-%d %dx%d bd%d%s", n, dims[d][0], dims[d][1], bd, mono ? " mono" : "");
        run_post_case(name, dims[d][0], dims[d][1], bd, mono, T_CDEF | ((n & 1) ? T_LF : 0), 8);
    }
    /* loop restoration over stripes, Wiener and self-guided units */
    for (int n = 0; n < 32; n++) {
        int d = n % 6, bd = (n & 1) ? 10 : 8, mono = (n % 9) == 5;
        snprintf(name, sizeof name, "lr-%d %dx%d bd%d%s", n, dims[d][0], dims[d][1], bd, mono ? " mono" : "");
        run_post_case(name, dims[d][0], dims[d][1], bd, mono, T_LR | ((n & 2) ? T_CDEF | T_LF : 0), 8);
    }
    /* superres for every denominator, with and without CDEF / LR */
    static const int sdims[][2] = { { 64, 32 }, { 100, 40 }, { 151, 23 }, { 256, 72 } };
    for (int n = 0; n < 40; n++) {
        int denom = 9 + (n % 8), d = (n / 8) % 4, bd = (n & 1) ? 10 : 8;
        int tools = T_SUPERRES | ((n % 3) ? T_CDEF : 0) | ((n % 4) >= 2 ? T_LR : 0) | ((n % 5) ? T_LF : 0);
        snprintf(name, sizeof name, "superres-%d denom%d %dx%d bd%d", n, denom, sdims[d][0], sdims[d][1], bd);
        run_post_case(name, sdims[d][0], sdims[d][1], bd, n == 13, tools, denom);
    }
    /* output process and film grain */
    static const int gdims[][2] = { { 64, 64 }, { 67, 45 }, { 1, 1 }, { 3, 2 }, { 130, 97 }, { 33, 65 } };
    for (int n = 0; n < 60; n++) {
        int d = n % 6, bd = (n & 1) ? 10 : 8, mono = (n % 5) == 2;
        snprintf(name, sizeof name, "grain-%d %dx%d bd%d%s", n, gdims[d][0], gdims[d][1], bd, mono ? " mono" : "");
        run_grain_case(name, gdims[d][0], gdims[d][1], bd, mono, 1, 1, (n % 7) == 1,
                       (n % 4) == 3 ? C_MC_IDENTITY : C_MC_UNSPECIFIED);
    }
    for (int n = 0; n < 24; n++) {
        static const int sub[3][2] = { { 0, 0 }, { 1, 0 }, { 1, 1 } };
        int w = rr(1, 150), h = rr(1, 100), bd = (n & 1) ? 10 : 8, k = n % 3;
        snprintf(name, sizeof name, "grain16-%d %dx%d bd%d sub%d%d%s", n, w, h, bd, sub[k][0], sub[k][1],
                 (n % 4) == 3 ? " in-place" : "");
        run_grain_direct(name, w, h, bd, sub[k][0], sub[k][1], (n % 4) == 3);
    }
    run_grain_case("grain-absent", 40, 30, 8, 0, 0, 1, 0, C_MC_UNSPECIFIED);
    run_grain_case("grain-apply-0", 40, 30, 10, 0, 1, 0, 0, C_MC_UNSPECIFIED);
    {
        /* point_y_value not increasing: the scaling LUT would divide by 0 */
        Frame f;
        frame_new(&f, 16, 16, 16, 10, 0);
        sync_ctx(&f, NULL);
        Grain g;
        random_grain(&g, 0, 0);
        g.num_y_points = 3;
        g.point_y_value[1] = g.point_y_value[0];
        put32(f.ctx, AV1D_out_grain, 1);
        putp(f.ctx, AV1D_out, f.fr);
        put32(f.fr, FR_upscaled_width, 16);
        put32(f.fr, FR_frame_height, 16);
        put32(f.fr, FR_subsampling_x, 1);
        put32(f.fr, FR_subsampling_y, 1);
        put32(f.fr, FR_bit_depth, 10);
        grain_to_fgp(&g, (uint8_t *)f.fr + FR_grain);
        uint8_t desc[AV1_FRAME_SIZE];
        long rc = post_call(f.ctx, av1_output_frame, desc);
        CHECK(rc == C_AV1_EFORMAT, "non-increasing grain points: rc=%ld", rc);
        frame_free(&f);
    }
    {
        Frame f;
        frame_new(&f, 16, 16, 16, 8, 0);
        uint8_t desc[AV1_FRAME_SIZE];
        long rc = post_call(f.ctx, av1_output_frame, desc);
        CHECK(rc == C_AV1_ENOFRAME, "no held frame: rc=%ld", rc);
        frame_free(&f);
    }
    printf("coverage: narrow %ld wide3 %ld wide4 %ld cdef %ld wiener %ld sgr %ld upscale %ld grain %ld\n",
           cov_narrow, cov_wide3, cov_wide4, cov_cdef, cov_wiener, cov_sgr, cov_upscale, cov_grain);
    CHECK(cov_narrow && cov_wide3 && cov_wide4 && cov_cdef && cov_wiener && cov_sgr && cov_upscale && cov_grain,
          "a reference path was never exercised");
    if (failures) {
        fprintf(stderr, "av1_post_test: %d failure(s)\n", failures);
        return 1;
    }
    puts("av1_post_test: passed");
    return 0;
}
