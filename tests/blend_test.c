/* blend_test.c - image.asm blend span instances and the 1:1 blit paths
 * against a double-precision source-over reference.
 *
 * Every (destination format x source kind) instance of BLEND_SPAN is driven
 * through image_blend_span for all 256 source alpha values with 4096 random
 * pixels each, in spans of random length and offset so the SSE2 quad body
 * and the staged tail both run.  Reference: IEC 61966-2-1 decode of the
 * destination, out = src + dst * (1 - a) in double precision on linear
 * premultiplied values, nearest sRGB code (color) / nearest alpha byte.
 * Gates: every 8-bit output channel within 1 LSB; zero-coverage pixels and
 * bytes outside the span are bit-exact; the BGRX padding byte is preserved.
 * The blit section checks the 1:1 paths: the opaque same-format row copy is
 * exact and the premultiplied-row blend matches the reference.
 */
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define IMG_FMT_BGRA 1
#define IMG_FMT_BGRX 2
#define IMG_FMT_RGBA 67
#define IMG_FMT_A8 100
#define IMG_SIZE 96

enum { SRC_SOLID, SRC_A8, SRC_PREMUL = 3 };

struct bs {                     /* graphics.inc BS_* */
    uint32_t kind;
    uint32_t color;             /* straight ARGB */
    const void *data;
    int32_t x, y;               /* paint kinds only (tests/paint_test.c) */
    const uint8_t *cover;
};

struct blit {                   /* graphics.inc BL_* */
    void *dst, *src;
    int32_t dx, dy;
    uint32_t dw, dh, sx0, sy0, sx1, sy1;
    int32_t cx0, cy0, cx1, cy1;
};

extern int image_blend_span(void *dst, int count, uint32_t fmt, const struct bs *src);
extern int image_init_packed(void *image, void *base, uint32_t w, uint32_t h, uint32_t fmt,
                             uint64_t bytes);
extern int image_blit(const struct blit *req);

#define CHECK(c, ...) do { if (!(c)) { fprintf(stderr, "blend_test: " __VA_ARGS__); \
    fputc('\n', stderr); exit(1); } } while (0)

static uint64_t rng = 0x9E3779B97F4A7C15ull;
static uint32_t rnd(void)
{
    rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
    return (uint32_t)(rng >> 16);
}

static double dec[256];         /* exact sRGB decode */
static double enc_edge[256];    /* linear value where code k-1 rounds up to k */

static double srgb_to_linear(double c)
{
    return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4);
}

static void init_tables(void)
{
    for (int i = 0; i < 256; i++) dec[i] = srgb_to_linear(i / 255.0);
    for (int k = 1; k < 256; k++) enc_edge[k] = srgb_to_linear((k - 0.5) / 255.0);
}

static int enc(double l)
{
    int lo = 0, hi = 255;
    while (lo < hi) {           /* largest k with enc_edge[k] <= l */
        int mid = (lo + hi + 1) / 2;
        if (enc_edge[mid] <= l) lo = mid; else hi = mid - 1;
    }
    return lo;
}

static int alpha_byte(double a)
{
    double r = floor(a * 255.0 + 0.5);
    return r < 0 ? 0 : r > 255 ? 255 : (int)r;
}

static const uint32_t formats[4] = { IMG_FMT_BGRX, IMG_FMT_BGRA, IMG_FMT_RGBA, IMG_FMT_A8 };
static const char *fmt_name(uint32_t f)
{
    return f == IMG_FMT_BGRX ? "BGRX" : f == IMG_FMT_BGRA ? "BGRA" : f == IMG_FMT_RGBA ? "RGBA" : "A8";
}
static const char *kind_name[4] = { "solid", "a8", NULL, "premul" };

/* Byte offsets of linear channels B, G, R in a 4-byte pixel. */
static void channel_offsets(uint32_t fmt, int off[3])
{
    if (fmt == IMG_FMT_RGBA) { off[0] = 2; off[1] = 1; off[2] = 0; }
    else { off[0] = 0; off[1] = 1; off[2] = 2; }
}

/* Source for one pixel: linear premultiplied B,G,R and alpha; zero = exact
 * identity expected. */
struct src_px { double c[3], a; int zero; };

static void check_pixel(uint32_t fmt, const uint8_t *before, const uint8_t *after,
                        const struct src_px *s, const char *what)
{
    int bpp = fmt == IMG_FMT_A8 ? 1 : 4;
    if (s->zero) {
        CHECK(!memcmp(before, after, bpp), "%s: zero-coverage pixel changed", what);
        return;
    }
    if (fmt == IMG_FMT_A8) {
        int want = alpha_byte(s->a + before[0] / 255.0 * (1 - s->a));
        CHECK(abs(after[0] - want) <= 1, "%s: A8 got %d want %d", what, after[0], want);
        return;
    }
    int off[3];
    channel_offsets(fmt, off);
    for (int c = 0; c < 3; c++) {
        double d = dec[before[off[c]]];
        int want = enc(s->c[c] + d * (1 - s->a));
        CHECK(abs(after[off[c]] - want) <= 1, "%s: channel %d got %d want %d (dst %d, src %.6f a %.6f)",
              what, c, after[off[c]], want, before[off[c]], s->c[c], s->a);
    }
    if (fmt == IMG_FMT_BGRX) {
        CHECK(after[3] == before[3], "%s: BGRX padding byte changed", what);
    } else {
        int want = alpha_byte(s->a + before[3] / 255.0 * (1 - s->a));
        CHECK(abs(after[3] - want) <= 1, "%s: alpha got %d want %d", what, after[3], want);
    }
}

#define SPAN_MAX 64
#define GUARD 16

static void test_instance(uint32_t fmt, int kind)
{
    int bpp = fmt == IMG_FMT_A8 ? 1 : 4;
    uint8_t buf[GUARD + SPAN_MAX * 4 + GUARD], before[sizeof buf];
    uint8_t mask[SPAN_MAX];
    uint16_t premul[SPAN_MAX * 4];
    struct src_px px[SPAN_MAX];
    char what[96];
    uint64_t pixels = 0;

    for (int alpha = 0; alpha < 256; alpha++) {
        int done = 0;
        while (done < 4096) {
            int len = 1 + (int)(rnd() % SPAN_MAX);
            uint32_t color = (uint32_t)alpha << 24 | (rnd() & 0xFFFFFF);
            for (size_t i = 0; i < sizeof buf; i++) buf[i] = (uint8_t)rnd();
            memcpy(before, buf, sizeof buf);
            struct bs src = { (uint32_t)kind, color, NULL, 0, 0, NULL };
            double base[3] = { dec[color & 255], dec[color >> 8 & 255], dec[color >> 16 & 255] };
            double a8 = alpha / 255.0;
            for (int i = 0; i < len; i++) {
                double cv = 1.0;
                switch (kind) {
                case SRC_A8:
                    mask[i] = (rnd() % 4 == 0) ? 0 : (rnd() % 4 == 0) ? 255 : (uint8_t)rnd();
                    cv = mask[i] / 255.0;
                    break;
                case SRC_PREMUL: {
                    /* alpha sweeps the source alpha; colors are any
                     * premultiplied values <= alpha */
                    uint32_t a16 = (uint32_t)alpha * 257;
                    if (rnd() % 8 == 0) a16 = 0;
                    for (int c = 0; c < 3; c++)
                        premul[i * 4 + c] = a16 ? (uint16_t)(rnd() % (a16 + 1)) : 0;
                    premul[i * 4 + 3] = (uint16_t)a16;
                    px[i].a = a16 / 65535.0;
                    for (int c = 0; c < 3; c++) px[i].c[c] = premul[i * 4 + c] / 65535.0;
                    px[i].zero = a16 == 0;
                    break;
                }
                }
                if (kind != SRC_PREMUL) {
                    px[i].a = a8 * cv;
                    for (int c = 0; c < 3; c++) px[i].c[c] = base[c] * px[i].a;
                    px[i].zero = px[i].a == 0;
                }
            }
            src.data = kind == SRC_A8 ? (const void *)mask
                     : kind == SRC_PREMUL ? (const void *)premul : NULL;
            CHECK(image_blend_span(buf + GUARD, len, fmt, &src) == 1, "%s/%s rejected",
                  fmt_name(fmt), kind_name[kind]);
            CHECK(!memcmp(buf, before, GUARD), "%s/%s wrote before the span", fmt_name(fmt), kind_name[kind]);
            CHECK(!memcmp(buf + GUARD + len * bpp, before + GUARD + len * bpp,
                          sizeof buf - GUARD - (size_t)len * bpp),
                  "%s/%s wrote past the span (len %d)", fmt_name(fmt), kind_name[kind], len);
            for (int i = 0; i < len; i++) {
                snprintf(what, sizeof what, "%s/%s alpha %d pixel %d of %d", fmt_name(fmt),
                         kind_name[kind], alpha, i, len);
                check_pixel(fmt, before + GUARD + i * bpp, buf + GUARD + i * bpp, &px[i], what);
            }
            done += len;
        }
        pixels += (uint64_t)done;
    }
    printf("%s/%s: %llu pixels within 1 LSB\n", fmt_name(fmt), kind_name[kind],
           (unsigned long long)pixels);
}

static void test_dispatch_errors(void)
{
    uint32_t px = 0x11223344;
    struct bs bad_kind = { 8, 0xFF000000, NULL, 0, 0, NULL }, solid = { SRC_SOLID, 0x80FFFFFF, NULL, 0, 0, NULL };
    CHECK(image_blend_span(&px, 1, IMG_FMT_BGRA, &bad_kind) == 0, "bad kind accepted");
    bad_kind.kind = 2;                  /* unassigned between A8 and PREMUL */
    CHECK(image_blend_span(&px, 1, IMG_FMT_BGRA, &bad_kind) == 0, "unassigned kind accepted");
    CHECK(image_blend_span(&px, 1, 7, &solid) == 0, "bad format accepted");
    CHECK(px == 0x11223344, "rejected span wrote");
    CHECK(image_blend_span(&px, 0, IMG_FMT_BGRA, &solid) == 1 && px == 0x11223344, "empty span");
}

/* 1:1 blits: opaque same-format copy and premultiplied-row blend, with a
 * clipped, offset destination to check the texel mapping. */
static void test_unit_blit(void)
{
    enum { SW = 23, SH = 9, DW = 31, DH = 13 };
    static uint32_t spx[SW * SH], dpx[DW * DH], before[DW * DH];
    uint8_t simg[IMG_SIZE] __attribute__((aligned(16))), dimg[IMG_SIZE] __attribute__((aligned(16)));
    static const uint32_t src_fmts[3] = { IMG_FMT_BGRX, IMG_FMT_BGRA, IMG_FMT_RGBA };
    char what[96];

    for (int round = 0; round < 300; round++) {
        uint32_t sf = src_fmts[round % 3], df = formats[(round / 3) % 3];
        for (int i = 0; i < SW * SH; i++) spx[i] = rnd();
        for (int i = 0; i < DW * DH; i++) before[i] = dpx[i] = rnd();
        CHECK(image_init_packed(simg, spx, SW, SH, sf, sizeof spx) == 1, "src init");
        CHECK(image_init_packed(dimg, dpx, DW, DH, df, sizeof dpx) == 1, "dst init");
        int sx0 = (int)(rnd() % 5), sy0 = (int)(rnd() % 3);
        int w = 1 + (int)(rnd() % (SW - sx0)), h = 1 + (int)(rnd() % (SH - sy0));
        struct blit req = { dimg, simg, (int)(rnd() % 20) - 6, (int)(rnd() % 10) - 3,
                            (uint32_t)w, (uint32_t)h, (uint32_t)sx0, (uint32_t)sy0,
                            (uint32_t)(sx0 + w), (uint32_t)(sy0 + h),
                            (int)(rnd() % 4), (int)(rnd() % 3), DW - (int)(rnd() % 4), DH - (int)(rnd() % 3) };
        CHECK(image_blit(&req) == 1, "unit blit failed");
        int opaque_copy = sf == df && sf == IMG_FMT_BGRX;
        for (int y = 0; y < DH; y++)
            for (int x = 0; x < DW; x++) {
                const uint8_t *b = (const uint8_t *)&before[y * DW + x];
                const uint8_t *a = (const uint8_t *)&dpx[y * DW + x];
                int inside = x >= req.dx && x < req.dx + w && y >= req.dy && y < req.dy + h &&
                             x >= req.cx0 && x < req.cx1 && y >= req.cy0 && y < req.cy1;
                snprintf(what, sizeof what, "blit %s->%s (%d,%d)", fmt_name(sf), fmt_name(df), x, y);
                if (!inside) {
                    CHECK(!memcmp(a, b, 4), "%s: outside pixel changed", what);
                    continue;
                }
                uint32_t s = spx[(sy0 + y - req.dy) * SW + sx0 + x - req.dx];
                if (opaque_copy) {
                    CHECK(dpx[y * DW + x] == s, "%s: opaque copy %08x != %08x", what,
                          dpx[y * DW + x], s);
                    continue;
                }
                const uint8_t *sb = (const uint8_t *)&s;
                int soff[3];
                channel_offsets(sf, soff);
                double alpha = sf == IMG_FMT_BGRX ? 1.0 : sb[3] / 255.0;
                struct src_px p = { { dec[sb[soff[0]]] * alpha, dec[sb[soff[1]]] * alpha,
                                      dec[sb[soff[2]]] * alpha }, alpha, alpha == 0 };
                check_pixel(df, b, a, &p, what);
            }
    }
    printf("unit blit: 300 clipped blits checked\n");
}

int main(void)
{
    init_tables();
    test_dispatch_errors();
    for (int f = 0; f < 4; f++)
        for (int k = SRC_SOLID; k <= SRC_PREMUL; k += k == SRC_A8 ? 2 : 1) test_instance(formats[f], k);
    test_unit_blit();
    return 0;
}
