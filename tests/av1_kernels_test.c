/*
 * av1_kernels_test.c - every AVX2 kernel of the AV1 decoder's kernel table
 * (lib/media/av1_kernels.asm) against the scalar kernel of the same slot,
 * bit-exact, on random blocks.
 *
 * The scalar kernels are the spec transcriptions; each has its own
 * independent-reference test (av1-pred/cdef/lr/lf/itx/intra/post-test).
 * This test compares the two implementations of every slot directly on
 * random inputs covering every block size, BitDepth 8 and 10 and the edge
 * cases each kernel special-cases:
 *   mc_prep / mc_put    every w, h in 2..128, every filter bank and phase,
 *                       blocks inside, across and far outside the reference
 *                       (edge copy), full-pel / phase-0 passes
 *   mc_scaled           xStep / yStep 64..2048 (the 7.11.3.3 range)
 *   mc_avg              average and distance weights, every width
 *   cdef_block parts    av1_cdef_direction / av1_cdef_filter: luma 8x8,
 *                       chroma 4x4 (4:2:0) and 8x8 (4:4:4), every direction,
 *                       strengths, damping, skip, frame-edge availability
 *   lr_block            NONE / Wiener / self-guided (all 16 sets), w and h
 *                       1..8, stripe boundaries, plane edges
 *   lf_run4             runs of 1..4 segments with independent sizes (0, 4,
 *                       8, 16) and strengths, luma / chroma, both directions, all
 *                       mask outcomes (random flatness / limits)
 *   itx2d               every TX_SIZES_ALL size and every valid type through
 *                       av1_reconstruct (dequant shared), lossless WHT
 *   intra_pred          every mode, w, h, angle delta, filter type, edge
 *                       filter setting, availability, block position and
 *                       maxX / maxY, filter intra modes (edge filter and
 *                       upsample inside)
 *   intra_cfl           every CFL size, alpha -16..16, |ac| < 2^13
 *   intra_cfl_ac        every CFL size and subsampling, MaxLumaW / MaxLumaH
 *                       clamps inside, at and before the block
 *   film_grain          random valid film_grain_params(), 8/10-bit, 4:2:0 /
 *                       monochrome, overlap, chroma from luma, odd widths
 * The inverse transform inputs are kept small (|Quant| <= 16 at low q): the
 * vector transform uses i32 products, exact for conforming streams (7.13.2.1
 * requires every T value to fit BitDepth + 8 bits), and these inputs satisfy
 * that bound.  Exit status 0 only when every comparison matched.
 */
#define _POSIX_C_SOURCE 200809L
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "av1_itx_offsets.gen.h"

static uint64_t rs = 0x243f6a8885a308d3ULL;
static uint32_t rnd(void)
{
    rs ^= rs << 13;
    rs ^= rs >> 7;
    rs ^= rs << 17;
    return (uint32_t)(rs >> 16);
}
static int rr(int lo, int hi) { return lo + (int)(rnd() % (uint32_t)(hi - lo + 1)); }

static long failures, compared;
#define CHECK(cond, ...)                                                       \
    do {                                                                       \
        compared++;                                                            \
        if (!(cond)) {                                                         \
            if (++failures <= 20) {                                            \
                printf("FAIL: ");                                              \
                printf(__VA_ARGS__);                                           \
                printf("\n");                                                  \
            }                                                                  \
        }                                                                      \
    } while (0)

/* ------------------------------------------------------------------ MC */
struct mck {
    const uint16_t *ref;
    uint32_t ref_stride;
    int32_t lastX, lastY, startX, startY, stepX, stepY;
    uint32_t w, h, round0, round1, pixMax;
    const int16_t *filtX, *filtY;
    void *dst;
    uint32_t dst_stride, pad;
    void *tmp;
};
_Static_assert(sizeof(struct mck) == 96, "MCK");
struct mca {
    uint16_t *dst;
    const int32_t *p0, *p1;
    uint32_t dst_stride, w, h, w0, w1, shift, pixMax, pad;
};
_Static_assert(sizeof(struct mca) == 56, "MCA");
extern void av1_mc_prep_scalar(struct mck *), av1_mc_put_scalar(struct mck *);
extern void av1_mc_prep_avx2(struct mck *), av1_mc_put_avx2(struct mck *);
extern void av1_mc_scaled_avx2(struct mck *);
extern void av1_mc_avg_scalar(struct mca *), av1_mc_avg_avx2(struct mca *);
extern const int16_t av_subpel_filters[6 * 16 * 8];

#define MC_TMP_BYTES (264 * 256 + 264 * 576)
enum { RW = 512, RH = 384, RPAD = 256 };

static void test_mc(void)
{
    /* reference with AV1_FRAME_PAD-like slack after the last row */
    uint16_t *refmem = calloc((size_t)RW * (RH + 2 * RPAD) + 4096, 2);
    uint16_t *ref = refmem + (size_t)RW * RPAD;
    void *tmp = aligned_alloc(64, MC_TMP_BYTES);
    static int32_t pa[128 * 128], pb[128 * 128];
    static uint16_t ua[128 * 128], ub[128 * 128];
    static const int sizes[] = { 2, 4, 8, 16, 32, 64, 128 };
    for (int it = 0; it < 6000; it++) {
        int bd = (it & 1) ? 10 : 8, mx = (1 << bd) - 1;
        int lastX = rr(40, RW - 160), lastY = rr(40, RH - 140);
        for (size_t i = 0; i < (size_t)RW * RH; i++)
            ref[i] = (uint16_t)(rnd() & mx);
        int w = sizes[rr(0, 6)], h = sizes[rr(0, 6)];
        int scaled = (it % 5) == 4;
        struct mck k = { 0 };
        k.ref = ref;
        k.ref_stride = RW * 2;
        k.lastX = lastX;
        k.lastY = lastY;
        int x = rr(-200, lastX + 60), y = rr(-200, lastY + 60);
        int sx = (it % 7) == 0 ? 0 : rr(0, 15), sy = (it % 11) == 0 ? 0 : rr(0, 15);
        k.startX = (x << 10) + (sx << 6) + (scaled ? rr(0, 63) : 0);
        k.startY = (y << 10) + (sy << 6) + (scaled ? rr(0, 63) : 0);
        k.stepX = scaled ? rr(64, 2048) : 1024;
        k.stepY = scaled ? rr(64, 2048) : 1024;
        k.w = w;
        k.h = h;
        k.round0 = 3;
        k.round1 = (it & 2) ? 7 : 11;
        k.pixMax = mx;
        k.filtX = av_subpel_filters + 128 * rr(0, 5);
        k.filtY = av_subpel_filters + 128 * rr(0, 5);
        k.tmp = tmp;
        int put = !scaled && (it & 4);
        if (put) {
            struct mck a = k, b = k;
            memset(ua, 0, sizeof ua);
            memset(ub, 0, sizeof ub);
            a.dst = ua;
            b.dst = ub;
            a.dst_stride = b.dst_stride = 256;
            av1_mc_put_scalar(&a);
            av1_mc_put_avx2(&b);
            CHECK(!memcmp(ua, ub, sizeof ua), "mc_put w%d h%d bd%d start %d,%d", w, h, bd,
                  k.startX, k.startY);
        } else {
            struct mck a = k, b = k;
            memset(pa, 0, sizeof pa);
            memset(pb, 0, sizeof pb);
            a.dst = pa;
            b.dst = pb;
            a.dst_stride = b.dst_stride = 512;
            av1_mc_prep_scalar(&a);
            if (scaled)
                av1_mc_scaled_avx2(&b);
            else
                av1_mc_prep_avx2(&b);
            CHECK(!memcmp(pa, pb, sizeof pa), "mc_%s w%d h%d bd%d step %d,%d", scaled ? "scaled" : "prep",
                  w, h, bd, k.stepX, k.stepY);
        }
    }
    /* compound write */
    for (int it = 0; it < 3000; it++) {
        int bd = (it & 1) ? 10 : 8, w = sizes[rr(0, 6)], h = sizes[rr(0, 6)];
        for (int i = 0; i < 128 * 128; i++) {
            pa[i] = rr(-(1 << 14), (1 << (bd + 7)) - 1);
            pb[i] = rr(-(1 << 14), (1 << (bd + 7)) - 1);
        }
        struct mca m = { 0 };
        m.p0 = pa;
        m.p1 = pb;
        m.dst_stride = 256;
        m.w = w;
        m.h = h;
        m.pixMax = (1u << bd) - 1;
        if (it & 2) {
            m.w0 = rr(1, 13);
            m.w1 = 16 - m.w0;
            m.shift = 4 + 4;
        } else {
            m.w0 = m.w1 = 1;
            m.shift = 4 + 1;
        }
        struct mca a = m, b = m;
        memset(ua, 0, sizeof ua);
        memset(ub, 0, sizeof ub);
        a.dst = ua;
        b.dst = ub;
        av1_mc_avg_scalar(&a);
        av1_mc_avg_avx2(&b);
        CHECK(!memcmp(ua, ub, sizeof ua), "mc_avg w%d h%d", w, h);
    }
    free(refmem);
    free(tmp);
}

/* ---------------------------------------------------------------- CDEF */
struct cdd {
    const uint16_t *src;
    uint32_t stride, x0, y0, bitdepth;
    uint32_t *dir, *var;
};
struct cdf {
    const uint16_t *src[3];
    uint16_t *dst[3];
    uint32_t stride[3], bitdepth, subx, suby, numplanes, r, c, dir;
    int32_t pri_y, sec_y, pri_uv, sec_uv, damp_y, damp_uv;
    uint32_t skip, col_start, row_start, col_end, row_end, ydir;
};
_Static_assert(sizeof(struct cdf) == 136, "CDF");
extern int av1_cdef_direction(struct cdd *), av1_cdef_direction_avx2(struct cdd *);
extern int av1_cdef_filter(struct cdf *), av1_cdef_filter_avx2(struct cdf *);

static void test_cdef(void)
{
    enum { CW = 96, CH = 80 };
    static uint16_t src[3][CW * CH], da[3][CW * CH], db[3][CW * CH];
    static const int secs[] = { 0, 1, 2, 4 };
    for (int it = 0; it < 20000; it++) {
        int bd = (it & 1) ? 10 : 8, mx = (1 << bd) - 1;
        int sub = (it % 3) != 0;                 /* 4:2:0 or 4:4:4 */
        for (int p = 0; p < 3; p++)
            for (int i = 0; i < CW * CH; i++) {
                /* smooth plus noise: directions and every mask branch */
                int v = (it % 4 == 0) ? (int)(rnd() & mx) : ((i % CW) * 7 + (i / CW) * 3 + rr(-20, 20));
                src[p][i] = (uint16_t)(v < 0 ? 0 : v > mx ? mx : v);
            }
        uint32_t d1, v1, d2, v2;
        struct cdd dr = { src[0], CW, (uint32_t)rr(0, 10) * 8, (uint32_t)rr(0, 8) * 8, (uint32_t)bd, &d1, &v1 };
        struct cdd dr2 = dr;
        dr2.dir = &d2;
        dr2.var = &v2;
        int ra = av1_cdef_direction(&dr), rb = av1_cdef_direction_avx2(&dr2);
        CHECK(ra == rb && d1 == d2 && v1 == v2, "cdef_dir %u/%u var %u/%u", d1, d2, v1, v2);
        struct cdf f = { 0 };
        for (int p = 0; p < 3; p++) {
            f.src[p] = src[p];
            f.stride[p] = CW;
        }
        f.bitdepth = bd;
        f.subx = f.suby = sub;
        f.numplanes = (it % 5) == 0 ? 1 : 3;
        int mic = sub ? 2 * CW / 4 : CW / 4, mir = sub ? 2 * CH / 4 : CH / 4;
        f.col_end = (uint32_t)rr(2, mic);
        f.row_end = (uint32_t)rr(2, mir);
        f.col_start = (uint32_t)rr(0, 1);
        f.row_start = (uint32_t)rr(0, 1);
        f.r = (uint32_t)rr(0, (int)f.row_end - 1) & ~1u;
        f.c = (uint32_t)rr(0, (int)f.col_end - 1) & ~1u;
        if (f.r < f.row_start)
            f.r = 0;
        f.dir = rr(0, 7);
        f.ydir = rr(0, 7);
        int cs = bd - 8;
        f.pri_y = rr(0, 15) << cs;
        f.sec_y = secs[rr(0, 3)] << cs;
        f.pri_uv = rr(0, 15) << cs;
        f.sec_uv = secs[rr(0, 3)] << cs;
        f.damp_y = rr(3, 6) + cs;
        f.damp_uv = f.damp_y - 1;
        f.skip = (it % 13) == 0;
        struct cdf a = f, b = f;
        memset(da, 0, sizeof da);
        memset(db, 0, sizeof db);
        for (int p = 0; p < 3; p++) {
            a.dst[p] = da[p];
            b.dst[p] = db[p];
        }
        ra = av1_cdef_filter(&a);
        rb = av1_cdef_filter_avx2(&b);
        int dp = -1, di = -1;
        for (int p = 0; p < 3 && dp < 0; p++)
            for (int i = 0; i < CW * CH; i++)
                if (da[p][i] != db[p][i]) {
                    dp = p;
                    di = i;
                    break;
                }
        CHECK(ra == rb && dp < 0, "cdef_filter bd%d sub%d r%u c%u np%u rows %u..%u cols %u..%u pri %d/%d sec %d/%d "
              "damp %d skip %u: rc %d/%d plane %d at %d,%d: %d vs %d (src %d)", bd, sub, f.r, f.c, f.numplanes,
              f.row_start, f.row_end, f.col_start, f.col_end, f.pri_y, f.pri_uv, f.sec_y, f.sec_uv, f.damp_y,
              f.skip, ra, rb, dp, di < 0 ? 0 : di % CW, di < 0 ? 0 : di / CW, dp < 0 ? 0 : da[dp][di],
              dp < 0 ? 0 : db[dp][di], dp < 0 ? 0 : src[dp][di]);
    }
}

/* ------------------------------------------------------------------ LR */
struct lrr {
    uint32_t plane, bitdepth, x, y, w, h, type, stride, pendx, pendy, sstart, send, sgrset, pad;
    const uint16_t *curr, *cdef;
    uint16_t *lr;
    const int32_t *wiener, *xqd;
    const uint16_t *curr_below;
};
_Static_assert(sizeof(struct lrr) == 104, "LR");
extern int av1_lr_block(struct lrr *), av1_lr_block_avx2(struct lrr *);

static void test_lr(void)
{
    enum { LW = 160, LH = 140 };
    static uint16_t cur[LW * LH], cdf[LW * LH], la[LW * LH], lb[LW * LH];
    for (int it = 0; it < 30000; it++) {
        int bd = (it & 1) ? 10 : 8, mx = (1 << bd) - 1;
        for (int i = 0; i < LW * LH; i++) {
            cur[i] = (uint16_t)(rnd() & mx);
            cdf[i] = (uint16_t)(rnd() & mx);
        }
        int32_t wien[6], xqd[2];
        static const int lo[3] = { -5, -23, -17 }, hi[3] = { 10, 8, 46 };
        for (int k = 0; k < 3; k++) {
            wien[k] = rr(lo[k], hi[k]);
            wien[3 + k] = rr(lo[k], hi[k]);
        }
        xqd[0] = rr(-96, 31);
        xqd[1] = rr(-32, 95);
        struct lrr r = { 0 };
        r.plane = rr(0, 2);
        r.bitdepth = bd;
        r.stride = LW;
        r.pendx = rr(20, LW - 4);
        r.pendy = rr(20, LH - 4);
        r.w = rr(1, 8);
        r.h = rr(1, 8);
        r.x = rr(0, (int)(r.pendx - r.w + 1));
        r.y = rr(0, (int)(r.pendy - r.h + 1));
        r.sstart = rr(0, (int)r.y);
        r.send = rr((int)(r.y + r.h - 1), (int)r.pendy);
        r.type = (it % 9) == 0 ? 0 : (it & 2) ? 2 : 3;
        r.sgrset = rr(0, 15);
        r.curr = cur;
        r.curr_below = cur + LW;            /* a different base: biased rows */
        r.cdef = cdf;
        r.wiener = wien;
        r.xqd = xqd;
        struct lrr a = r, b = r;
        memset(la, 0, sizeof la);
        memset(lb, 0, sizeof lb);
        a.lr = la;
        b.lr = lb;
        int ra = av1_lr_block(&a), rb = av1_lr_block_avx2(&b);
        CHECK(ra == rb && !memcmp(la, lb, sizeof la), "lr type %u set %u w%u h%u bd%d", r.type,
              r.sgrset, r.w, r.h, bd);
    }
}

/* ------------------------------------------------------------------ LF */
struct lfr {
    uint16_t *base;
    uint32_t stride, vert, plane, bitdepth, count;
    uint8_t size[4], limit[4], blimit[4], thresh[4];
    uint32_t pad;
};
_Static_assert(sizeof(struct lfr) == 48, "LFR");
extern int av1_lf_run4(struct lfr *), av1_lf_run4_avx2(struct lfr *);

/* Runs of 1..4 segments with independent sizes (0 = unfiltered, 4, 8, 16
 * luma / 4, 8 chroma) and strengths, both directions, 8/10-bit, smooth and
 * noisy content so every mask outcome (narrow, flat, flat2) occurs. */
static void test_lf(void)
{
    enum { FW = 64, FH = 64 };
    static uint16_t a[FW * FH], b[FW * FH];
    for (int it = 0; it < 60000; it++) {
        int bd = (it & 1) ? 10 : 8, mx = (1 << bd) - 1;
        int base = rr(0, mx), amp = (it % 3) == 0 ? mx : rr(0, 12) << (bd - 8);
        for (int i = 0; i < FW * FH; i++) {
            int v = base + rr(-amp, amp) + ((i % FW) >= 32 ? rr(-amp, amp) : 0);
            a[i] = (uint16_t)(v < 0 ? 0 : v > mx ? mx : v);
        }
        memcpy(b, a, sizeof a);
        struct lfr e = { 0 };
        e.stride = FW;
        e.vert = it & 2 ? 1 : 0;
        e.plane = rr(0, 2);
        e.bitdepth = bd;
        e.count = rr(1, 4);
        /* the largest size decides the q0 alignment the edge has */
        int big = 0;
        for (int k = 0; k < (int)e.count; k++) {
            static const int luma[4] = { 0, 4, 8, 16 }, chroma[3] = { 0, 4, 8 };
            e.size[k] = (uint8_t)(e.plane ? chroma[rr(0, 2)] : luma[rr(0, 3)]);
            if (e.size[k] > big)
                big = e.size[k];
            int lvl = rr(1, 63), shp = rr(0, 7);
            int shift = shp > 4 ? 2 : shp > 0 ? 1 : 0;
            int limit = shp > 0 ? lvl >> shift : lvl;
            if (shp > 0 && limit > 9 - shp)
                limit = 9 - shp;
            if (limit < 1)
                limit = 1;
            e.limit[k] = (uint8_t)limit;
            e.blimit[k] = (uint8_t)(2 * (lvl + 2) + limit);
            e.thresh[k] = (uint8_t)(lvl >> 4);
        }
        int q = big == 16 ? 16 + 16 * rr(0, 1) : 16 + 4 * rr(0, 7);
        int along = 16 + 4 * rr(0, 3);         /* line 0 of the run */
        int x = e.vert ? q : along, y = e.vert ? along : q;
        struct lfr ea = e, eb = e;
        ea.base = a + y * FW + x;
        eb.base = b + y * FW + x;
        int ra = av1_lf_run4(&ea), rb = av1_lf_run4_avx2(&eb);
        CHECK(ra == rb && !memcmp(a, b, sizeof a), "lf run vert %u plane %u count %u sizes %u/%u/%u/%u bd%d",
              e.vert, e.plane, e.count, e.size[0], e.size[1], e.size[2], e.size[3], bd);
    }
}

/* ----------------------------------------------------------------- ITX */
extern void av1_select_kernels(void *kt, uint32_t simd);
int itx_call(void *ctx, void *fn, int a, int b, int c, int d);
__asm__(".text\n"
        ".globl itx_call\n"
        "itx_call:\n"
        "  push %r15\n"
        "  mov %rdi, %r15\n"
        "  mov %rsi, %rax\n"
        "  mov %edx, %edi\n"
        "  mov %ecx, %esi\n"
        "  mov %r8d, %edx\n"
        "  mov %r9d, %ecx\n"
        "  call *%rax\n"
        "  pop %r15\n"
        "  ret\n");
extern char av1_reconstruct[];
static uint8_t *g_ctx;
/* get_qindex for av1_itx.asm: base_q_idx (no segmentation, no delta q). */
int av1_get_qidx(int ignoreDeltaQ, int segmentId)
{
    (void)ignoreDeltaQ;
    (void)segmentId;
    return *(int32_t *)(g_ctx + AV1D_base_q_idx);
}

static const int tx_w[19] = { 4, 8, 16, 32, 64, 4, 8, 8, 16, 16, 32, 32, 64, 4, 16, 8, 32, 16, 64 };
static const int tx_h[19] = { 4, 8, 16, 32, 64, 8, 4, 16, 8, 32, 16, 64, 32, 16, 4, 32, 8, 64, 16 };

/* 7.13.3: does the 1D kernel of kind k (0 DCT, 1 ADST, 2 IDTX) exist at n? */
static int kind_ok(int k, int n)
{
    return k == 0 ? 1 : k == 1 ? n <= 16 : n <= 32;
}

static void test_itx(void)
{
    static const int row_kind[16] = { 0, 0, 1, 1, 0, 1, 1, 1, 1, 2, 2, 0, 2, 1, 2, 1 };
    static const int col_kind[16] = { 0, 1, 0, 1, 1, 0, 1, 1, 1, 2, 0, 2, 1, 2, 1, 2 };
    g_ctx = aligned_alloc(64, (AV1D_SIZE + 63) & ~(size_t)63);
    memset(g_ctx, 0, AV1D_SIZE);
    uint8_t *fr = aligned_alloc(64, 4096);
    memset(fr, 0, 4096);
    enum { PW = 128, PH = 128 };
    static uint16_t pa[PW * PH], pb[PW * PH], orig[PW * PH];
    *(uint8_t **)(g_ctx + AV1D_cur) = fr;
    *(uint32_t *)(fr + FR_stride_y) = PW * 2;
    *(uint32_t *)(fr + FR_stride_uv) = PW * 2;
    int32_t *Quant = (int32_t *)(g_ctx + AV1D_Quant);
    for (int it = 0; it < 20000; it++) {
        int bd = (it & 1) ? 10 : 8, mx = (1 << bd) - 1;
        int tx = rr(0, 18), type, lossless = (it % 17) == 0;
        if (lossless) {
            tx = 0;
            type = 0;
        } else {
            do
                type = rr(0, 15);
            while (!kind_ok(row_kind[type], tx_w[tx]) || !kind_ok(col_kind[type], tx_h[tx]) ||
                   ((tx_w[tx] == 64 || tx_h[tx] == 64) && type != 0) ||
                   ((tx_w[tx] == 32 || tx_h[tx] == 32) && type != 0 && type != 9));
        }
        for (int i = 0; i < PW * PH; i++)
            orig[i] = (uint16_t)(rnd() & mx);
        memset(Quant, 0, 1024 * 4);
        int tw = tx_w[tx] > 32 ? 32 : tx_w[tx], th = tx_h[tx] > 32 ? 32 : tx_h[tx];
        int nz = rr(1, (it % 3) == 0 ? tw * th : 6);
        for (int k = 0; k < nz; k++)
            Quant[rr(0, tw * th - 1)] = rr(-16, 16);
        *(int32_t *)(g_ctx + AV1D_BitDepth) = bd;
        *(int32_t *)(g_ctx + AV1D_Lossless) = lossless;
        *(int32_t *)(g_ctx + AV1D_PlaneTxType) = type;
        *(int32_t *)(g_ctx + AV1D_base_q_idx) = lossless ? 0 : rr(1, 40);
        int plane = rr(0, 2);
        int x = rr(0, PW - tx_w[tx]) & ~3, y = rr(0, PH - tx_h[tx]) & ~3;
        int st[2];
        uint16_t *res[2] = { pa, pb };
        for (int s = 0; s < 2; s++) {
            memcpy(res[s], orig, sizeof orig);
            *(uint16_t **)(fr + FR_y) = res[s];
            *(uint16_t **)(fr + FR_u) = res[s];
            *(uint16_t **)(fr + FR_v) = res[s];
            av1_select_kernels(g_ctx + AV1D_kt, (uint32_t)s);
            st[s] = itx_call(g_ctx, av1_reconstruct, plane, x, y, tx);
        }
        CHECK(st[0] == st[1] && !memcmp(pa, pb, sizeof pa), "itx tx%d type%d bd%d lossless%d", tx, type,
              bd, lossless);
    }
    free(fr);
}

/* ---------------------------------------------------------- intra pred */
struct ipred {
    uint16_t *base;
    uint32_t stride;
    int32_t x, y;
    uint32_t w, h, bitdepth, mode;
    int32_t angle_delta;
    uint32_t plane, have_left, have_above, have_above_right, have_below_left;
    uint32_t max_x, max_y, enable_edge, filter_type, use_filter_intra, filter_intra_mode;
};
_Static_assert(sizeof(struct ipred) == 88, "AV1P");
extern int av1_intra_pred(struct ipred *), av1_intra_pred_avx2(struct ipred *);

static void test_intra_pred(void)
{
    enum { PW = 200, PH = 200 };
    static uint16_t pa[PW * PH], pb[PW * PH];
    for (int it = 0; it < 40000; it++) {
        int bd = (it & 1) ? 10 : 8, mx = (1 << bd) - 1;
        struct ipred e = { 0 };
        e.w = 4u << rr(0, 4);
        e.h = 4u << rr(0, 4);
        e.x = rr(0, PW - (int)e.w);
        e.y = rr(0, PH - (int)e.h);
        e.stride = PW;
        e.bitdepth = bd;
        e.mode = rr(0, 12);
        e.angle_delta = e.mode >= 1 && e.mode <= 8 ? rr(-3, 3) : 0;
        e.plane = rr(0, 2);
        e.have_left = e.x > 0 ? rr(0, 1) : 0;
        e.have_above = e.y > 0 ? rr(0, 1) : 0;
        e.have_above_right = e.have_above ? rr(0, 1) : 0;
        e.have_below_left = e.have_left ? rr(0, 1) : 0;
        e.max_x = e.x + rr(0, PW - 1 - e.x);
        e.max_y = e.y + rr(0, PH - 1 - e.y);
        e.enable_edge = rr(0, 1);
        e.filter_type = rr(0, 1);
        if (e.plane == 0 && rr(0, 5) == 0) {
            e.use_filter_intra = 1;
            e.filter_intra_mode = rr(0, 4);
        }
        for (int i = 0; i < PW * PH; i++)
            pa[i] = pb[i] = (uint16_t)(rnd() & mx);
        struct ipred a = e, b = e;
        a.base = pa;
        b.base = pb;
        int ra = av1_intra_pred(&a), rb = av1_intra_pred_avx2(&b);
        CHECK(ra == 0 && rb == 0 && !memcmp(pa, pb, sizeof pa),
              "intra_pred w%u h%u mode%u delta%d fi%u edge%u ft%u bd%d", e.w, e.h, e.mode,
              e.angle_delta, e.use_filter_intra, e.enable_edge, e.filter_type, bd);
    }
}

/* ----------------------------------------------------------- intra cfl */
struct icfl {
    uint16_t *dst;
    int32_t *ac;
    uint32_t stride, w, h;
    int32_t alpha;
    uint32_t bitdepth, pad;
};
_Static_assert(sizeof(struct icfl) == 40, "AV1C");
extern void av1_intra_cfl(struct icfl *), av1_intra_cfl_avx2(struct icfl *);

static void test_intra_cfl(void)
{
    enum { PW = 100, PH = 100 };
    static uint16_t pa[PW * PH], pb[PW * PH];
    static int32_t ac[32 * 32];
    for (int it = 0; it < 40000; it++) {
        int bd = (it & 1) ? 10 : 8, mx = (1 << bd) - 1;
        struct icfl e = { 0 };
        e.w = 4u << rr(0, 3);
        e.h = 4u << rr(0, 3);
        e.stride = PW;
        e.alpha = rr(-16, 16);
        e.bitdepth = bd;
        int x = rr(0, PW - (int)e.w), y = rr(0, PH - (int)e.h);
        for (int i = 0; i < PW * PH; i++)
            pa[i] = pb[i] = (uint16_t)(rnd() & mx);
        for (int i = 0; i < 32 * 32; i++)
            ac[i] = rr(-8191, 8191);
        struct icfl a = e, b = e;
        a.dst = pa + y * PW + x;
        b.dst = pb + y * PW + x;
        a.ac = b.ac = ac;
        av1_intra_cfl(&a);
        av1_intra_cfl_avx2(&b);
        CHECK(!memcmp(pa, pb, sizeof pa), "intra_cfl w%u h%u alpha%d bd%d", e.w, e.h, e.alpha, bd);
    }
}

/* -------------------------------------------------------- intra cfl ac */
struct icflac {
    uint16_t *luma;
    int32_t *out;
    uint32_t stride, x, y, w, h, subx, suby, max_x, max_y, pad;
};
_Static_assert(sizeof(struct icflac) == 56, "AV1L");
extern void av1_intra_cfl_ac(struct icflac *), av1_intra_cfl_ac_avx2(struct icflac *);

static void test_intra_cfl_ac(void)
{
    enum { PW = 160, PH = 160 };
    static const int subs[3][2] = { { 1, 1 }, { 1, 0 }, { 0, 0 } };
    static uint16_t luma[PW * PH];
    static int32_t oa[32 * 32], ob[32 * 32];
    for (int it = 0; it < 40000; it++) {
        int bd = (it & 1) ? 10 : 8, mx = (1 << bd) - 1, s = rr(0, 2);
        struct icflac e = { 0 };
        e.subx = subs[s][0];
        e.suby = subs[s][1];
        e.w = 4u << rr(0, 3);
        e.h = 4u << rr(0, 3);
        e.x = rr(0, (PW >> e.subx) - (int)e.w);
        e.y = rr(0, (PH >> e.suby) - (int)e.h);
        e.max_x = 4 * rr(1, PW / 4) - (1 << e.subx);
        e.max_y = 4 * rr(1, PH / 4) - (1 << e.suby);
        e.stride = PW;
        e.luma = luma;
        for (int i = 0; i < PW * PH; i++)
            luma[i] = (uint16_t)(rnd() & mx);
        memset(oa, 0x55, sizeof oa);
        memset(ob, 0x55, sizeof ob);
        struct icflac a = e, b = e;
        a.out = oa;
        b.out = ob;
        av1_intra_cfl_ac(&a);
        av1_intra_cfl_ac_avx2(&b);
        CHECK(!memcmp(oa, ob, sizeof oa), "intra_cfl_ac w%u h%u sub%u%u max %u,%u", e.w, e.h, e.subx,
              e.suby, e.max_x, e.max_y);
    }
}

/* ---------------------------------------------------------- film grain */
struct fgp {
    uint8_t apply_grain, update_grain, num_y_points, csfl, num_cb_points, num_cr_points;
    uint8_t grain_scaling_minus_8, ar_coeff_lag, ar_coeff_shift_minus_6, grain_scale_shift;
    uint8_t overlap_flag, clip_to_restricted_range, cb_mult, cb_luma_mult, cr_mult, cr_luma_mult;
    uint16_t grain_seed, cb_offset, cr_offset;
    uint8_t py_v[16], py_s[16], pcb_v[16], pcb_s[16], pcr_v[16], pcr_s[16];
    uint8_t ar_y[24], ar_cb[25], ar_cr[25];
};
_Static_assert(sizeof(struct fgp) == 192, "FGP raw record");
struct fgx {
    const struct fgp *params;
    const uint16_t *src[3];
    uint16_t *dst[3];
    uint32_t src_stride_y, src_stride_uv, dst_stride_y, dst_stride_uv;
    uint32_t w, h, bitdepth, subx, suby, mono, mc_identity, pad;
    void *work;
    uint64_t work_size;
};
_Static_assert(sizeof(struct fgx) == 120, "FGX");
extern uint64_t av1_film_grain_work_size16(uint32_t w, uint32_t subx, uint32_t suby);
extern int av1_film_grain_apply16(struct fgx *), av1_film_grain_apply16_avx2(struct fgx *);

static void points(uint8_t *v, uint8_t *s, int n)
{
    int x = rr(0, 20);
    for (int i = 0; i < n; i++) {
        v[i] = (uint8_t)x;
        s[i] = (uint8_t)rr(0, 255);
        x += rr(1, (255 - x) / (n - i + 1) > 1 ? (255 - x) / (n - i + 1) : 1);
        if (x > 255)
            x = 255;
    }
}

static void test_film_grain(void)
{
    enum { GW = 203, GH = 77 };
    static uint16_t src[3][GW * GH], da[3][GW * GH], db[3][GW * GH];
    for (int it = 0; it < 300; it++) {
        int bd = (it & 1) ? 10 : 8, mx = (1 << bd) - 1, mono = (it % 7) == 3;
        for (int p = 0; p < 3; p++)
            for (int i = 0; i < GW * GH; i++)
                src[p][i] = (uint16_t)(rnd() & mx);
        struct fgp g;
        memset(&g, 0, sizeof g);
        g.apply_grain = 1;
        g.num_y_points = (uint8_t)rr(0, 14);
        points(g.py_v, g.py_s, g.num_y_points);
        g.csfl = !mono && (it % 4) == 1;
        if (!mono && !g.csfl) {
            g.num_cb_points = (uint8_t)rr(0, 10);
            g.num_cr_points = (uint8_t)rr(0, 10);
            points(g.pcb_v, g.pcb_s, g.num_cb_points);
            points(g.pcr_v, g.pcr_s, g.num_cr_points);
        }
        g.grain_scaling_minus_8 = (uint8_t)rr(0, 3);
        g.ar_coeff_lag = (uint8_t)rr(0, 3);
        g.ar_coeff_shift_minus_6 = (uint8_t)rr(0, 3);
        g.grain_scale_shift = (uint8_t)rr(0, 3);
        g.overlap_flag = (uint8_t)rr(0, 1);
        g.clip_to_restricted_range = (uint8_t)rr(0, 1);
        g.cb_mult = (uint8_t)rr(0, 255);
        g.cb_luma_mult = (uint8_t)rr(0, 255);
        g.cr_mult = (uint8_t)rr(0, 255);
        g.cr_luma_mult = (uint8_t)rr(0, 255);
        g.cb_offset = (uint16_t)rr(0, 511);
        g.cr_offset = (uint16_t)rr(0, 511);
        g.grain_seed = (uint16_t)rnd();
        for (int i = 0; i < 24; i++)
            g.ar_y[i] = (uint8_t)rr(128 - 30, 128 + 30);
        for (int i = 0; i < 25; i++) {
            g.ar_cb[i] = (uint8_t)rr(128 - 30, 128 + 30);
            g.ar_cr[i] = (uint8_t)rr(128 - 30, 128 + 30);
        }
        struct fgx f;
        memset(&f, 0, sizeof f);
        f.params = &g;
        int w = rr(GW - 40, GW), h = rr(GH - 30, GH);
        for (int p = 0; p < 3; p++)
            f.src[p] = src[p];
        f.src_stride_y = f.src_stride_uv = f.dst_stride_y = f.dst_stride_uv = GW * 2;
        f.w = w;
        f.h = h;
        f.bitdepth = bd;
        f.subx = f.suby = 1;
        f.mono = mono;
        f.work_size = av1_film_grain_work_size16(w, 1, 1);
        f.work = aligned_alloc(64, (f.work_size + 4096) & ~(uint64_t)63);
        struct fgx a = f, b = f;
        memset(da, 0, sizeof da);
        memset(db, 0, sizeof db);
        for (int p = 0; p < 3; p++) {
            a.dst[p] = da[p];
            b.dst[p] = db[p];
        }
        int ra = av1_film_grain_apply16(&a), rb = av1_film_grain_apply16_avx2(&b);
        CHECK(ra == rb && !memcmp(da, db, sizeof da), "film_grain bd%d mono%d w%d status %d/%d", bd, mono,
              w, ra, rb);
        free(f.work);
    }
}

int main(void)
{
    __builtin_cpu_init();
    if (!__builtin_cpu_supports("avx2")) {
        printf("av1_kernels_test: the host has no AVX2; the AVX2 kernels cannot run\n");
        return 1;
    }
    test_mc();
    test_cdef();
    test_lr();
    test_lf();
    test_itx();
    test_intra_pred();
    test_intra_cfl();
    test_intra_cfl_ac();
    test_film_grain();
    if (failures) {
        printf("av1_kernels_test: %ld of %ld comparisons failed\n", failures, compared);
        return 1;
    }
    printf("av1_kernels_test: %ld comparisons, AVX2 == scalar\n", compared);
    return 0;
}
