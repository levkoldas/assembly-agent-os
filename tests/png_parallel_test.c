// png_parallel_test.c - parallel PNG encode/decode, chunked gzip and the
// checksum combines, against libpng and zlib, through the parts harness.
//
//   - adler32_combine / crc32_combine equal zlib's on random splits and on
//     lengths past 2^32.
//   - gzip_compress_plan/part/merge (serial, permuted, 1..8 threads) is
//     byte-identical to gzip_compress, and zlib inflates it.
//   - png_encode_plan/part/merge is byte-identical to png_encode for every
//     schedule; libpng decodes the result to the source pixels; png_decode
//     and png_decode_plan/part/merge decode it (and libpng's own,
//     index-less encoding) to the same pixels.
//   - Corrupted segment indexes are CODEC_EFORMAT: wrong counts or rows,
//     shifted, unordered or out-of-range offsets, an index after IDAT, a
//     duplicate index, and an index grafted onto a libpng stream whose
//     segments are not independent.

#define _LARGEFILE64_SOURCE 1
#include <png.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>

#include "parts_harness.h"

enum { CODEC_EFORMAT = 4, CODEC_EBUDGET = 7 };
// lib/compression/deflate.inc, lib/media/codec_png.inc
enum { DEFLATE_DECODE_WORKSPACE = 11840, DEFLATE_ENCODE_WORKSPACE = 109540 };

typedef struct {
    PartsHeader h;
    const void *src;
    uint64_t len;
    void *dst;
    uint64_t cap;
    uint64_t out_len;
    uint32_t nchunk, pad;
} GzipPar;

typedef struct {
    PartsHeader h;
    const void *src;
    uint64_t stride;
    void *dst;
    uint64_t cap;
    uint64_t out_len;
    uint32_t width, height, format;
    uint8_t priv[96 - 52];
} PngEnc;

typedef struct {
    PartsHeader h;
    const void *src;
    uint64_t len;
    void *dst;
    uint64_t cap;
    void *info;
    uint8_t priv[456];
} PngDec;

typedef struct {
    uint32_t width, height, stride, format;
    uint64_t work;
} PngInfo;

_Static_assert(sizeof(GzipPar) == 32 + 48, "GZP_SIZE");
_Static_assert(sizeof(PngEnc) == 32 + 96, "PNGE_SIZE");
_Static_assert(sizeof(PngDec) == 32 + 40 + 456, "PNGD_SIZE");

// lib/base/checksum.asm exports zlib's names with its own conventions; the
// Makefile links the library objects renamed to cs_* (tests/png_parallel_lib.o).
uint32_t cs_adler32_combine(uint32_t, uint32_t, uint64_t);
uint32_t cs_crc32_combine(uint32_t, uint32_t, uint64_t);
int gzip_compress(const void *, uint64_t, void *, uint64_t, uint64_t *, void *);
int gzip_compress_plan(void *, uint32_t);
int gzip_compress_part(void *, uint32_t, void *);
int gzip_compress_merge(void *);
int png_encode(const void *, uint64_t, uint64_t, uint64_t, void *, uint64_t, uint64_t *,
               uint64_t, void *, uint64_t);
int png_encode_plan(void *, uint32_t);
int png_encode_part(void *, uint32_t, void *);
int png_encode_merge(void *);
int png_decode(const void *, uint64_t, void *, uint64_t, void *, void *, uint64_t);
int png_decode_plan(void *, uint32_t);
int png_decode_part(void *, uint32_t, void *);
int png_decode_merge(void *);

static int failures;
#define CHECK(c, ...) do { if (!(c)) { fprintf(stderr, "png_parallel_test: " __VA_ARGS__); \
    fputc('\n', stderr); if (++failures > 20) exit(1); } } while (0)

static uint64_t seed = 0x2545F4914F6CDD1Dull;
static uint32_t rnd(void) { return (uint32_t)(parts_rng(&seed) >> 32); }

static void *xmalloc(size_t n)
{
    void *p = malloc(n ? n : 1);
    if (!p) abort();
    return p;
}

struct sched { int mode; unsigned threads; };
static const struct sched scheds[] = {
    {PARTS_SERIAL, 1}, {PARTS_PERMUTED, 1}, {PARTS_THREADS, 1}, {PARTS_THREADS, 2},
    {PARTS_THREADS, 3}, {PARTS_THREADS, 8},
};
static const uint32_t plan_parts[] = {1, 3, 8, 64};

// ---------------------------------------------------------------- combine
static void test_combine(void)
{
    static uint8_t buf[70000];
    for (size_t i = 0; i < sizeof buf; i++) buf[i] = (uint8_t)rnd();
    for (int it = 0; it < 2000; it++) {
        size_t n = rnd() % sizeof buf, k = n ? rnd() % (n + 1) : 0;
        uint32_t a1 = (uint32_t)adler32(1, buf, (uInt)k), a2 = (uint32_t)adler32(1, buf + k, (uInt)(n - k));
        uint32_t c1 = (uint32_t)crc32(0, buf, (uInt)k), c2 = (uint32_t)crc32(0, buf + k, (uInt)(n - k));
        CHECK(cs_adler32_combine(a1, a2, n - k) == (uint32_t)adler32(1, buf, (uInt)n), "adler32_combine %zu/%zu", k, n);
        CHECK(cs_crc32_combine(c1, c2, n - k) == (uint32_t)crc32(0, buf, (uInt)n), "crc32_combine %zu/%zu", k, n);
    }
    for (int it = 0; it < 200; it++) {
        uint32_t a = rnd(), b = rnd();
        a = (a % 65521) | ((a >> 16) % 65521) << 16;
        b = (b % 65521) | ((b >> 16) % 65521) << 16;
        uint64_t len = ((uint64_t)rnd() << 32) | rnd();
        CHECK(cs_crc32_combine(a, b, len >> 1) == (uint32_t)crc32_combine64(a, b, (z_off64_t)(len >> 1)),
              "crc32_combine large %llu", (unsigned long long)(len >> 1));
        CHECK(cs_adler32_combine(a, b, len >> 1) == (uint32_t)adler32_combine64(a, b, (z_off64_t)(len >> 1)),
              "adler32_combine large %llu", (unsigned long long)(len >> 1));
    }
}

// ------------------------------------------------------------------- gzip
static void test_gzip(void)
{
    static const size_t sizes[] = {0, 1, 1000, 131072, 131073, 300000, (1 << 20) + 5};
    uint8_t *ws = xmalloc(DEFLATE_ENCODE_WORKSPACE);
    for (size_t si = 0; si < sizeof sizes / sizeof sizes[0]; si++) {
        size_t n = sizes[si];
        uint8_t *src = xmalloc(n);
        for (size_t i = 0; i < n; i++) src[i] = (uint8_t)("gzip chunk "[(i / 3) % 11] + (rnd() % 5 == 0));
        size_t cap = n + n / 64 + 4096;
        uint8_t *serial = xmalloc(cap), *par = xmalloc(cap), *back = xmalloc(n + 1);
        uint64_t slen = 0;
        CHECK(gzip_compress(src, n, serial, cap, &slen, ws) == 0, "gzip_compress %zu", n);
        z_stream z;
        memset(&z, 0, sizeof z);
        inflateInit2(&z, 31);
        z.next_in = serial;
        z.avail_in = (uInt)slen;
        z.next_out = back;
        z.avail_out = (uInt)n + 1;
        CHECK(inflate(&z, Z_FINISH) == Z_STREAM_END && z.total_out == n && !memcmp(back, src, n),
              "zlib inflate of gzip %zu", n);
        inflateEnd(&z);
        for (size_t pi = 0; pi < sizeof plan_parts / sizeof plan_parts[0]; pi++)
            for (size_t k = 0; k < sizeof scheds / sizeof scheds[0]; k++) {
                GzipPar g;
                memset(&g, 0, sizeof g);
                g.src = src; g.len = n; g.dst = par; g.cap = cap;
                CHECK(gzip_compress_plan(&g, plan_parts[pi]) == 0, "gzip plan");
                g.h.shared = xmalloc(g.h.shared_work);
                memset(par, 0xEE, cap);
                int rc = parts_drive(&g, gzip_compress_part, gzip_compress_merge, scheds[k].mode,
                                     scheds[k].threads, seed + k);
                CHECK(rc == 0 && g.out_len == slen && !memcmp(par, serial, slen),
                      "parallel gzip %zu parts %u sched %zu rc %d", n, plan_parts[pi], k, rc);
                free(g.h.shared);
            }
        free(src); free(serial); free(par); free(back);
    }
    free(ws);
}

// -------------------------------------------------------------------- PNG
static uint8_t *png_serial(const uint8_t *img, uint32_t w, uint32_t h, uint32_t fmt, uint64_t *len)
{
    uint64_t rb = (uint64_t)w * (3 + fmt);
    uint64_t work_bytes = DEFLATE_ENCODE_WORKSPACE + (rb + 1) * h + rb;
    uint64_t cap = (rb + 1) * h + (rb + 1) * h / 64 + 65536;
    uint8_t *work = xmalloc(work_bytes), *out = xmalloc(cap);
    CHECK(png_encode(img, w, h, rb, out, cap, len, fmt, work, work_bytes - 1) == CODEC_EBUDGET,
          "png_encode short work");
    int rc = png_encode(img, w, h, rb, out, cap, len, fmt, work, work_bytes);
    CHECK(rc == 0, "png_encode %ux%u fmt %u rc %d", w, h, fmt, rc);
    free(work);
    return out;
}

static void expect_rgba(const uint8_t *rgba, const uint8_t *img, uint32_t w, uint32_t h, uint32_t fmt,
                        const char *what)
{
    uint32_t bpp = 3 + fmt;
    for (uint64_t p = 0; p < (uint64_t)w * h; p++) {
        int ok = rgba[p * 4] == img[p * bpp] && rgba[p * 4 + 1] == img[p * bpp + 1] &&
                 rgba[p * 4 + 2] == img[p * bpp + 2] && rgba[p * 4 + 3] == (fmt ? img[p * bpp + 3] : 255);
        if (!ok) {
            CHECK(0, "%s: pixel %llu differs (%ux%u fmt %u)", what, (unsigned long long)p, w, h, fmt);
            return;
        }
    }
}

// Decodes with png_decode and with every parallel schedule; returns the
// status (all must agree) and leaves the pixels in *rgba.
static int our_decode(const uint8_t *png, uint64_t len, uint8_t **rgba, PngInfo *info)
{
    memset(info, 0, sizeof *info);
    int q = png_decode(png, len, NULL, 0, info, NULL, 0);
    if (q != CODEC_EBUDGET) {
        *rgba = NULL;
        return q;
    }
    uint64_t dcap = (uint64_t)info->stride * info->height;
    uint8_t *dst = xmalloc(dcap), *work = xmalloc(info->work);
    CHECK(png_decode(png, len, dst, dcap, info, work, info->work - 1) == CODEC_EBUDGET, "decode short work");
    int rc = png_decode(png, len, dst, dcap, info, work, info->work);
    free(work);
    uint8_t *pdst = xmalloc(dcap);
    for (size_t pi = 0; pi < sizeof plan_parts / sizeof plan_parts[0]; pi++)
        for (size_t k = 0; k < sizeof scheds / sizeof scheds[0]; k += 2) {
            PngDec d;
            PngInfo pinfo;
            memset(&d, 0, sizeof d);
            d.src = png; d.len = len; d.dst = pdst; d.cap = dcap; d.info = &pinfo;
            int prc = png_decode_plan(&d, plan_parts[pi]);
            if (prc == 0) {
                CHECK(d.h.part_work == DEFLATE_DECODE_WORKSPACE &&
                      d.h.shared_work + DEFLATE_DECODE_WORKSPACE == info->work, "decode plan sizes");
                d.h.shared = xmalloc(d.h.shared_work);
                prc = parts_drive(&d, png_decode_part, png_decode_merge, scheds[k].mode, scheds[k].threads,
                                  seed + k);
                free(d.h.shared);
            }
            CHECK(prc == rc, "parallel decode status %d, serial %d", prc, rc);
            if (prc == 0 && rc == 0)
                CHECK(!memcmp(pdst, dst, dcap), "parallel decode pixels (parts %u sched %zu)",
                      plan_parts[pi], k);
        }
    free(pdst);
    *rgba = dst;
    return rc;
}

static uint32_t be32(const uint8_t *p) { return (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3]; }
static void put_be32(uint8_t *p, uint32_t v) { p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = v; }

// The index chunk sits right after IHDR in our encoding.
enum { IDX_AT = 33 };

static void fix_crc(uint8_t *chunk)
{
    uint32_t n = be32(chunk);
    put_be32(chunk + 8 + n, (uint32_t)crc32(0, chunk + 4, n + 4));
}

static void expect_format(const uint8_t *png, uint64_t len, const char *what)
{
    PngInfo info;
    uint8_t *rgba = NULL;
    int rc = our_decode(png, len, &rgba, &info);
    CHECK(rc == CODEC_EFORMAT, "%s: status %d", what, rc);
    free(rgba);
}

static void test_bad_index(const uint8_t *png, uint64_t len)
{
    uint8_t *b = xmalloc(2 * len + 64);
    const uint8_t *idx = png + IDX_AT;
    if (memcmp(idx + 4, "piDX", 4)) {
        CHECK(0, "no index chunk after IHDR");
        free(b);
        return;
    }
    uint32_t ilen = be32(idx), s = be32(idx + 8);
    struct { int field; int64_t delta; const char *what; } muts[] = {
        {0, 1, "segment count + 1"}, {0, -1, "segment count - 1"}, {1, 1, "rows + 1"},
        {1, -1, "rows - 1"}, {2, 1, "first offset"},
    };
    for (size_t m = 0; m < sizeof muts / sizeof muts[0]; m++) {
        memcpy(b, png, len);
        uint8_t *f = b + IDX_AT + 8 + 4 * muts[m].field;
        uint32_t v = be32(f) + (uint32_t)muts[m].delta;
        if (muts[m].field == 1 && v == 0) continue;
        if (muts[m].field == 1 && s == 1 && muts[m].delta > 0) continue;   // still one segment
        put_be32(f, v);
        fix_crc(b + IDX_AT);
        expect_format(b, len, muts[m].what);
    }
    for (uint32_t k = 1; k < s; k++)
        for (int d = -2; d <= 2; d++) {
            if (!d) continue;
            memcpy(b, png, len);
            uint8_t *f = b + IDX_AT + 16 + 4 * k;
            put_be32(f, be32(f) + (uint32_t)d);
            fix_crc(b + IDX_AT);
            expect_format(b, len, "shifted offset");
        }
    // last offset at or past the trailer
    memcpy(b, png, len);
    put_be32(b + IDX_AT + 16 + 4 * (s - 1), 0x7FFFFFF0);
    fix_crc(b + IDX_AT);
    expect_format(b, len, "offset past the stream");
    // index moved after IDAT: IHDR, IDAT..., index, IEND
    uint32_t ichunk = 12 + ilen;
    uint64_t rest = len - IDX_AT - ichunk - 12;
    memcpy(b, png, IDX_AT);
    memcpy(b + IDX_AT, png + IDX_AT + ichunk, rest);
    memcpy(b + IDX_AT + rest, png + IDX_AT, ichunk);
    memcpy(b + IDX_AT + rest + ichunk, png + len - 12, 12);
    expect_format(b, len, "index after IDAT");
    // duplicate index
    memcpy(b, png, IDX_AT + ichunk);
    memcpy(b + IDX_AT + ichunk, png + IDX_AT, ichunk);
    memcpy(b + IDX_AT + 2 * ichunk, png + IDX_AT + ichunk, len - IDX_AT - ichunk);
    expect_format(b, len + ichunk, "duplicate index");
    free(b);
}

// An index grafted onto a libpng (single-stream) encoding: two segments at
// an arbitrary offset cannot decode independently.
static void test_grafted_index(const uint8_t *libpng, uint64_t len, uint32_t h)
{
    if (h < 2) return;
    uint8_t *b = xmalloc(len + 32);
    memcpy(b, libpng, IDX_AT);
    uint8_t *c = b + IDX_AT;
    put_be32(c, 16);
    memcpy(c + 4, "piDX", 4);
    put_be32(c + 8, 2);
    put_be32(c + 12, (h + 1) / 2);
    put_be32(c + 16, 2);
    // the IDAT data length of the first IDAT chunk bounds the graft offset
    uint32_t idat = be32(libpng + IDX_AT);
    put_be32(c + 20, idat > 40 ? idat / 2 : 3);
    fix_crc(c);
    memcpy(c + 28, libpng + IDX_AT, len - IDX_AT);
    expect_format(b, len + 28, "grafted index");
    free(b);
}

static void test_png(uint32_t w, uint32_t h, uint32_t fmt, int pattern)
{
    uint32_t bpp = 3 + fmt;
    uint64_t rb = (uint64_t)w * bpp;
    uint8_t *img = xmalloc(rb * h);
    for (uint32_t y = 0; y < h; y++)
        for (uint64_t x = 0; x < rb; x++) {
            uint8_t v;
            switch (pattern) {
            case 0: v = (uint8_t)(x * 3 + y * 5); break;
            case 1: v = (uint8_t)rnd(); break;
            default: v = (uint8_t)(((x / 40 + y / 30) & 1) ? 200 : (x ^ y) & 7); break;
            }
            img[y * rb + x] = v;
        }
    char what[64];
    snprintf(what, sizeof what, "%ux%u fmt %u pattern %d", w, h, fmt, pattern);
    uint64_t slen = 0;
    uint8_t *serial = png_serial(img, w, h, fmt, &slen);

    for (size_t pi = 0; pi < sizeof plan_parts / sizeof plan_parts[0]; pi++)
        for (size_t k = 0; k < sizeof scheds / sizeof scheds[0]; k++) {
            uint64_t cap = slen + 64;
            uint8_t *par = xmalloc(cap);
            PngEnc e;
            memset(&e, 0, sizeof e);
            e.src = img; e.stride = rb; e.dst = par; e.cap = cap;
            e.width = w; e.height = h; e.format = fmt;
            CHECK(png_encode_plan(&e, plan_parts[pi]) == 0, "encode plan");
            e.h.shared = xmalloc(e.h.shared_work);
            int rc = parts_drive(&e, png_encode_part, png_encode_merge, scheds[k].mode, scheds[k].threads,
                                 seed + k);
            CHECK(rc == 0 && e.out_len == slen && !memcmp(par, serial, slen),
                  "%s: parallel encode parts %u sched %zu rc %d", what, plan_parts[pi], k, rc);
            free(e.h.shared);
            free(par);
        }

    // libpng reads our output
    png_image im;
    memset(&im, 0, sizeof im);
    im.version = PNG_IMAGE_VERSION;
    CHECK(png_image_begin_read_from_memory(&im, serial, slen), "%s: libpng header: %s", what, im.message);
    im.format = PNG_FORMAT_RGBA;
    uint8_t *lp = xmalloc(PNG_IMAGE_SIZE(im));
    CHECK(png_image_finish_read(&im, NULL, lp, 0, NULL), "%s: libpng decode: %s", what, im.message);
    expect_rgba(lp, img, w, h, fmt, "libpng decode");

    PngInfo info;
    uint8_t *ours = NULL;
    CHECK(our_decode(serial, slen, &ours, &info) == 0, "%s: our decode", what);
    if (ours) expect_rgba(ours, img, w, h, fmt, "our decode");
    free(ours);

    // libpng's own encoding (no index) through the same decoders
    png_image wi;
    memset(&wi, 0, sizeof wi);
    wi.version = PNG_IMAGE_VERSION;
    wi.width = w;
    wi.height = h;
    wi.format = fmt ? PNG_FORMAT_RGBA : PNG_FORMAT_RGB;
    png_alloc_size_t mlen = 0;
    png_image_write_to_memory(&wi, NULL, &mlen, 0, img, (png_int_32)rb, NULL);
    uint8_t *mem = xmalloc(mlen);
    CHECK(png_image_write_to_memory(&wi, mem, &mlen, 0, img, (png_int_32)rb, NULL), "libpng encode");
    CHECK(our_decode(mem, mlen, &ours, &info) == 0, "%s: decode of libpng output", what);
    if (ours) expect_rgba(ours, img, w, h, fmt, "decode of libpng output");
    free(ours);

    if (pattern == 0) {
        test_bad_index(serial, slen);
        test_grafted_index(mem, mlen, h);
    }
    free(mem);
    free(lp);
    free(serial);
    free(img);
}

int main(void)
{
    test_combine();
    test_gzip();
    static const struct { uint32_t w, h, fmt; } dims[] = {
        {1, 1, 0}, {17, 9, 1}, {64, 64, 1}, {600, 500, 0}, {1000, 700, 1}, {3000, 200, 0},
        {1, 3000, 1}, {140000, 3, 1},
    };
    for (size_t d = 0; d < sizeof dims / sizeof dims[0]; d++)
        for (int pattern = 0; pattern < 3; pattern++)
            test_png(dims[d].w, dims[d].h, dims[d].fmt, pattern);
    if (failures) return 1;
    printf("png_parallel_test: PASS\n");
    return 0;
}
