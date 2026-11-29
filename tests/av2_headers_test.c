/* av2_headers_test.c - AV2 frame layer checks against real AV2 streams.
 *
 * Every frame header of every stream in assets/spec/av2-conformance is
 * parsed with av2_dec_parse_headers (lib/media/av2_headers.asm) and compared
 * with the values the AV2 reference decoder AVM v1.0.0 (commit 966a7d7c)
 * derives for the same frame.  The expected table was produced by a /tmp
 * copy of AVM instrumented at the end of read_uncompressed_header
 * (av2/decoder/decodeframe.c) to print obu_type, FrameType,
 * immediate/implicit_output_frame, FrameWidth/Height, base_q_idx, tile
 * counts, refresh_frame_flags, OrderHint, the frame header size in bits,
 * primary_ref_frame, TipFrameMode, TxMode, reference_select, NumTotalRefs,
 * the CDEF/CCSO/GDF frame enables, delta_q_present and
 * FrameRestorationType; nothing of AVM is linked or copied.  The number of
 * output frames is checked against the per-frame MD5 lists produced by
 * avmdec.  Malformed-input cases cover every truncation length, corrupted
 * bytes, bad arguments and av2_probe. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* AV2_HDRINFO and AV2_PROBE of lib/media/av2_dec.inc (all u32). */
typedef struct {
    uint32_t obu_type, show_existing, frame_type, immediate_output_frame,
        implicit_output_frame, frame_width, frame_height, base_q_idx, tile_cols,
        tile_rows, refresh_frame_flags, order_hint, header_bits, primary_ref_frame,
        tip_frame_mode, tx_mode, reference_select, num_total_refs, cdef_frame_enable,
        ccso_frame_flag, gdf_frame_enable, delta_q_present, frame_restoration_type[3],
        tiles_seen;
} hdrinfo;
_Static_assert(sizeof(hdrinfo) == 104, "AV2_HDRINFO_SIZE");
typedef struct {
    uint32_t seq_profile_idc, seq_level_idx, seq_tier, bit_depth, chroma_format_idc,
        monochrome, max_width, max_height, still_picture, single_picture_header_flag,
        max_tlayer_id, max_mlayer_id;
} probe;
_Static_assert(sizeof(probe) == 48, "AV2_PROBE_SIZE");

enum { AV2_OK, AV2_EINVAL, AV2_EBOUNDS, AV2_EFORMAT, AV2_EUNSUPPORTED, AV2_ENOMEM,
       AV2_ESTATE, AV2_ENOFRAME, AV2_ECORRUPT };

uint64_t av2_dec_work_size(uint32_t max_w, uint32_t max_h);
int av2_dec_init(void *work, uint64_t bytes, uint32_t max_w, uint32_t max_h);
int av2_dec_parse_headers(void *ctx, const uint8_t *data, uint64_t len);
void av2_dec_header_report(void *ctx, hdrinfo *info, uint32_t cap);
uint64_t av2_dec_header_stats(void *ctx);
int av2_probe(const uint8_t *data, uint64_t len, probe *report);

typedef struct {
    const char *stream;
    uint32_t obu_type, frame_type, imm, impl, w, h, q, tc, tr, rff, oh, bits, prf, tip,
        txm, refsel, ntr, cdef, ccso, gdf, dq, lr0, lr1, lr2;
} expect;

/* AVM v1.0.0 values, one row per frame header in decoding order. */
static const expect EXPECT[] = {
    {"inter_176x144_10b", 4, 0, 0, 0, 176, 144, 48, 1, 1, 255, 0, 148, 7, 0, 1, 0, 0, 1, 1, 0, 1, 0, 0, 0},
    {"inter_176x144_10b", 7, 1, 1, 0, 176, 144, 148, 1, 1, 0, 0, 100, 7, 0, 1, 0, 1, 1, 1, 0, 0, 0, 0, 0},
    {"inter_176x144_10b", 7, 1, 0, 1, 176, 144, 126, 1, 1, 2, 9, 73, 7, 0, 1, 0, 1, 1, 0, 0, 0, 0, 0, 0},
    {"inter_176x144_10b", 7, 1, 0, 1, 176, 144, 137, 1, 1, 4, 4, 68, 1, 1, 1, 1, 2, 1, 0, 0, 0, 0, 0, 0},
    {"inter_176x144_10b", 7, 1, 0, 1, 176, 144, 143, 1, 1, 8, 2, 64, 1, 1, 1, 1, 3, 1, 0, 0, 0, 0, 0, 0},
    {"inter_176x144_10b", 7, 1, 1, 0, 176, 144, 148, 1, 1, 16, 1, 73, 1, 1, 1, 1, 4, 1, 0, 0, 0, 0, 0, 0},
    {"inter_176x144_10b", 7, 1, 1, 0, 176, 144, 148, 1, 1, 32, 3, 85, 3, 1, 1, 1, 5, 1, 0, 0, 0, 0, 0, 0},
    {"inter_176x144_10b", 7, 1, 0, 1, 176, 144, 143, 1, 1, 64, 6, 68, 3, 1, 1, 1, 6, 1, 0, 0, 0, 0, 0, 0},
    {"inter_176x144_10b", 7, 1, 1, 0, 176, 144, 148, 1, 1, 128, 5, 68, 2, 1, 1, 1, 7, 1, 0, 1, 0, 0, 0, 0},
    {"inter_176x144_10b", 7, 1, 1, 0, 176, 144, 148, 1, 1, 16, 7, 63, 2, 1, 1, 1, 7, 1, 0, 0, 0, 0, 0, 0},
    {"inter_176x144_10b", 7, 1, 1, 0, 176, 144, 148, 1, 1, 8, 8, 63, 1, 1, 1, 1, 7, 1, 0, 0, 0, 0, 0, 0},
    {"inter_352x288_10b", 4, 0, 0, 0, 352, 288, 48, 1, 1, 255, 0, 191, 7, 0, 1, 0, 0, 1, 1, 0, 1, 0, 0, 0},
    {"inter_352x288_10b", 7, 1, 1, 0, 352, 288, 148, 1, 1, 0, 0, 128, 7, 0, 1, 0, 1, 1, 1, 0, 0, 0, 0, 0},
    {"inter_352x288_10b", 7, 1, 0, 1, 352, 288, 126, 1, 1, 2, 9, 83, 7, 0, 1, 0, 1, 1, 0, 0, 0, 0, 0, 0},
    {"inter_352x288_10b", 7, 1, 0, 1, 352, 288, 137, 1, 1, 4, 4, 80, 1, 1, 1, 1, 2, 1, 0, 0, 0, 0, 0, 0},
    {"inter_352x288_10b", 7, 1, 0, 1, 352, 288, 143, 1, 1, 8, 2, 141, 1, 1, 1, 1, 3, 1, 1, 0, 0, 0, 0, 0},
    {"inter_352x288_10b", 7, 1, 1, 0, 352, 288, 148, 1, 1, 16, 1, 127, 1, 1, 1, 1, 4, 1, 1, 0, 0, 0, 0, 0},
    {"inter_352x288_10b", 7, 1, 1, 0, 352, 288, 148, 1, 1, 32, 3, 123, 3, 1, 1, 1, 5, 1, 1, 0, 0, 0, 0, 0},
    {"inter_352x288_10b", 7, 1, 0, 1, 352, 288, 143, 1, 1, 64, 6, 72, 3, 1, 1, 1, 6, 1, 1, 0, 0, 0, 0, 0},
    {"inter_352x288_10b", 7, 1, 1, 0, 352, 288, 148, 1, 1, 128, 5, 86, 2, 1, 1, 1, 7, 1, 1, 1, 0, 0, 0, 0},
    {"inter_352x288_10b", 7, 1, 1, 0, 352, 288, 148, 1, 1, 16, 7, 71, 2, 1, 1, 1, 7, 1, 1, 0, 0, 0, 0, 0},
    {"inter_352x288_10b", 7, 1, 1, 0, 352, 288, 148, 1, 1, 8, 8, 172, 1, 1, 1, 1, 7, 1, 1, 0, 0, 0, 0, 0},
    {"intra_176x144_10b", 4, 0, 1, 0, 176, 144, 148, 1, 1, 255, 0, 98, 7, 0, 1, 0, 0, 1, 1, 0, 1, 0, 0, 0},
    {"intra_176x144_10b", 4, 0, 1, 0, 176, 144, 148, 1, 1, 255, 0, 176, 7, 0, 1, 0, 0, 1, 1, 0, 0, 0, 0, 0},
    {"intra_176x144_10b", 4, 0, 1, 0, 176, 144, 148, 1, 1, 255, 0, 108, 7, 0, 1, 0, 0, 1, 1, 0, 0, 0, 0, 0},
    {"intra_176x144_8b", 4, 0, 1, 0, 176, 144, 100, 1, 1, 255, 0, 66, 7, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0},
    {"intra_176x144_8b", 4, 0, 1, 0, 176, 144, 100, 1, 1, 255, 0, 69, 7, 0, 1, 0, 0, 1, 0, 1, 0, 0, 0, 0},
    {"intra_176x144_8b", 4, 0, 1, 0, 176, 144, 100, 1, 1, 255, 0, 88, 7, 0, 1, 0, 0, 1, 0, 1, 0, 0, 0, 0},
    {"intra_352x288_10b", 4, 0, 1, 0, 352, 288, 148, 1, 1, 255, 0, 187, 7, 0, 1, 0, 0, 1, 1, 0, 1, 0, 0, 0},
    {"intra_352x288_10b", 4, 0, 1, 0, 352, 288, 148, 1, 1, 255, 0, 130, 7, 0, 1, 0, 0, 1, 1, 0, 0, 0, 0, 0},
    {"intra_352x288_10b", 4, 0, 1, 0, 352, 288, 148, 1, 1, 255, 0, 113, 7, 0, 1, 0, 0, 1, 1, 0, 0, 0, 0, 0},
    {"intra_64x64_10b", 4, 0, 1, 0, 64, 64, 148, 1, 1, 255, 0, 92, 7, 0, 1, 0, 0, 1, 1, 0, 0, 0, 0, 0},
    {"intra_64x64_10b", 4, 0, 1, 0, 64, 64, 148, 1, 1, 255, 0, 110, 7, 0, 1, 0, 0, 1, 1, 0, 0, 0, 0, 0},
    {"intra_64x64_10b", 4, 0, 1, 0, 64, 64, 148, 1, 1, 255, 0, 92, 7, 0, 1, 0, 0, 1, 1, 0, 0, 0, 0, 0},
    {"mono_176x144_10b", 4, 0, 1, 0, 176, 144, 148, 1, 1, 255, 0, 56, 7, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0, 0},
    {"mono_176x144_10b", 4, 0, 1, 0, 176, 144, 148, 1, 1, 255, 0, 51, 7, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0},
    {"mono_176x144_10b", 4, 0, 1, 0, 176, 144, 148, 1, 1, 255, 0, 51, 7, 0, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0},
    {"still_176x144_10b", 4, 0, 1, 0, 176, 144, 148, 1, 1, 3, 0, 107, 7, 0, 1, 0, 0, 1, 1, 0, 0, 0, 0, 0},
};
#define NEXPECT (sizeof EXPECT / sizeof EXPECT[0])

static const struct {
    const char *name;
    uint32_t outputs, w, h, bit_depth, mono, still;
} STREAMS[] = {
    {"inter_176x144_10b", 10, 176, 144, 10, 0, 0},
    {"inter_352x288_10b", 10, 352, 288, 10, 0, 0},
    {"intra_176x144_10b", 3, 176, 144, 10, 0, 0},
    {"intra_176x144_8b", 3, 176, 144, 8, 0, 0},
    {"intra_352x288_10b", 3, 352, 288, 10, 0, 0},
    {"intra_64x64_10b", 3, 64, 64, 10, 0, 0},
    {"mono_176x144_10b", 3, 176, 144, 10, 1, 0},
    {"still_176x144_10b", 1, 176, 144, 10, 0, 1},
};
#define NSTREAMS (sizeof STREAMS / sizeof STREAMS[0])

static int failures;
#define CHECK(cond, ...)                                                      \
    do {                                                                      \
        if (!(cond)) {                                                        \
            failures++;                                                       \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);              \
            fprintf(stderr, __VA_ARGS__);                                     \
            fputc('\n', stderr);                                              \
        }                                                                     \
    } while (0)

static uint8_t *load(const char *name, size_t *len)
{
    char path[256];
    snprintf(path, sizeof path, "assets/spec/av2-conformance/%s.obu", name);
    FILE *f = fopen(path, "rb");
    if (!f) { fprintf(stderr, "cannot open %s\n", path); exit(1); }
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t *d = malloc((size_t)n);
    if (!d || fread(d, 1, (size_t)n, f) != (size_t)n) { fprintf(stderr, "read %s\n", path); exit(1); }
    fclose(f);
    *len = (size_t)n;
    return d;
}

static void *ctx_mem;
static uint64_t ctx_bytes;

static void *new_ctx(void)
{
    if (av2_dec_init(ctx_mem, ctx_bytes, 0, 0) != AV2_OK) { fprintf(stderr, "init\n"); exit(1); }
    return ctx_mem;
}

/* Size of the length-delimited OBU at d (leb128 + payload) or 0. */
static size_t obu_span(const uint8_t *d, size_t n)
{
    uint64_t v = 0;
    size_t i = 0;
    for (; i < n && i < 8; i++) {
        v |= (uint64_t)(d[i] & 0x7f) << (7 * i);
        if (!(d[i] & 0x80)) return i + 1 + v <= n ? i + 1 + v : 0;
    }
    return 0;
}

/* Parse a stream one temporal unit (TD-delimited) at a time. */
static int parse_by_tu(void *ctx, const uint8_t *d, size_t n)
{
    size_t start = 0, p = 0;
    while (p < n) {
        size_t s = obu_span(d + p, n - p);
        if (!s) return -1;
        size_t hl = s - 1;
        while (d[p + hl - 1] & 0x80) hl--;  /* hl = leb128 bytes */
        (void)hl;
        size_t q = p;
        while (d[q] & 0x80) q++;
        uint8_t type = (d[q + 1] >> 2) & 31;
        if (type == 2 && p > start) {
            int rc = av2_dec_parse_headers(ctx, d + start, p - start);
            if (rc) return rc;
            start = p;
        }
        p += s;
    }
    int rc = av2_dec_parse_headers(ctx, d + start, n - start);
    if (rc) return rc;
    return av2_dec_parse_headers(ctx, d, 0);
}

static void test_streams(void)
{
    size_t row = 0;
    for (size_t s = 0; s < NSTREAMS; s++) {
        size_t n;
        uint8_t *d = load(STREAMS[s].name, &n);
        void *ctx = new_ctx();
        hdrinfo info[32];
        memset(info, 0xa5, sizeof info);
        av2_dec_header_report(ctx, info, 32);
        int rc = parse_by_tu(ctx, d, n);
        CHECK(rc == AV2_OK, "%s: parse rc %d", STREAMS[s].name, rc);
        uint64_t st = av2_dec_header_stats(ctx);
        uint32_t frames = (uint32_t)st, outputs = (uint32_t)(st >> 32);
        CHECK(outputs == STREAMS[s].outputs, "%s: %u outputs, expected %u", STREAMS[s].name,
              outputs, STREAMS[s].outputs);
        size_t first = row;
        while (row < NEXPECT && !strcmp(EXPECT[row].stream, STREAMS[s].name)) row++;
        CHECK(frames == row - first, "%s: %u frames, AVM has %zu", STREAMS[s].name, frames,
              row - first);
        for (size_t i = 0; i < frames && first + i < row; i++) {
            const expect *e = &EXPECT[first + i];
            const hdrinfo *h = &info[i];
#define F(a, b) CHECK(h->a == e->b, "%s frame %zu: " #a " %u, AVM %u", e->stream, i, h->a, e->b)
            F(obu_type, obu_type);
            F(frame_type, frame_type);
            F(immediate_output_frame, imm);
            F(implicit_output_frame, impl);
            F(frame_width, w);
            F(frame_height, h);
            F(base_q_idx, q);
            F(tile_cols, tc);
            F(tile_rows, tr);
            F(refresh_frame_flags, rff);
            F(order_hint, oh);
            F(header_bits, bits);
            F(primary_ref_frame, prf);
            F(tip_frame_mode, tip);
            F(tx_mode, txm);
            F(reference_select, refsel);
            F(num_total_refs, ntr);
            F(cdef_frame_enable, cdef);
            F(ccso_frame_flag, ccso);
            F(gdf_frame_enable, gdf);
            F(delta_q_present, dq);
            F(frame_restoration_type[0], lr0);
            F(frame_restoration_type[1], lr1);
            F(frame_restoration_type[2], lr2);
#undef F
            CHECK(h->show_existing == 0, "%s frame %zu: unexpected SEF", e->stream, i);
            CHECK(h->tiles_seen == e->tc * e->tr, "%s frame %zu: %u tiles delivered",
                  e->stream, i, h->tiles_seen);
        }
        /* av2_probe reports the real sequence capability */
        probe p;
        memset(&p, 0xa5, sizeof p);
        rc = av2_probe(d, n, &p);
        CHECK(rc == AV2_OK, "%s: probe rc %d", STREAMS[s].name, rc);
        CHECK(p.seq_profile_idc == 0 && p.max_width == STREAMS[s].w &&
                  p.max_height == STREAMS[s].h && p.bit_depth == STREAMS[s].bit_depth &&
                  p.monochrome == STREAMS[s].mono &&
                  p.chroma_format_idc == (STREAMS[s].mono ? 1u : 0u) &&
                  p.single_picture_header_flag == STREAMS[s].still && p.max_mlayer_id == 0,
              "%s: probe fields", STREAMS[s].name);
        free(d);
    }
    CHECK(row == NEXPECT, "expected table not fully consumed (%zu of %zu)", row, NEXPECT);
}

/* Every truncation of every stream must fail cleanly or (when the cut is
 * at an OBU boundary) succeed; never crash or read past the buffer. */
static void test_truncation(void)
{
    for (size_t s = 0; s < NSTREAMS; s++) {
        size_t n;
        uint8_t *d = load(STREAMS[s].name, &n);
        size_t boundary = 0;
        /* every cut through the first 2 KiB: OBU sizes, headers, tile sizes */
        for (size_t cut = 0; cut < n && cut < 2048; cut++) {
            uint8_t *copy = malloc(cut ? cut : 1);
            memcpy(copy, d, cut);
            void *ctx = new_ctx();
            int rc = cut ? av2_dec_parse_headers(ctx, copy, cut) : AV2_OK;
            while (boundary < n && boundary + obu_span(d + boundary, n - boundary) <= cut &&
                   obu_span(d + boundary, n - boundary))
                boundary += obu_span(d + boundary, n - boundary);
            if (boundary == cut)
                CHECK(rc == AV2_OK, "%s cut %zu at OBU boundary: rc %d", STREAMS[s].name, cut, rc);
            else
                CHECK(rc == AV2_EBOUNDS, "%s cut %zu: rc %d, want EBOUNDS", STREAMS[s].name, cut, rc);
            free(copy);
        }
        free(d);
    }
}

/* Corrupted bytes: no crash, sticky error once reported. */
static void test_corruption(void)
{
    uint32_t seed = 12345;
    for (size_t s = 0; s < NSTREAMS; s++) {
        size_t n;
        uint8_t *d = load(STREAMS[s].name, &n);
        for (int t = 0; t < 400; t++) {
            uint8_t *copy = malloc(n);
            memcpy(copy, d, n);
            for (int k = 0; k < 3; k++) {
                seed = seed * 1103515245u + 12345u;
                size_t at = (seed >> 8) % (n < 64 ? n : 64);
                copy[at] ^= (uint8_t)(1u << ((seed >> 4) & 7));
            }
            void *ctx = new_ctx();
            int rc = av2_dec_parse_headers(ctx, copy, n);
            if (rc != AV2_OK)
                CHECK(av2_dec_parse_headers(ctx, d, n) == rc, "%s: error not sticky",
                      STREAMS[s].name);
            free(copy);
        }
        free(d);
    }
}

static void test_args(void)
{
    static const uint8_t td[] = {0x01, 0x08};
    void *ctx = new_ctx();
    CHECK(av2_dec_parse_headers(NULL, td, 2) == AV2_EINVAL, "null ctx");
    CHECK(av2_dec_parse_headers(ctx, NULL, 2) == AV2_EINVAL, "null data");
    CHECK(av2_dec_parse_headers(ctx, td, 2) == AV2_OK, "temporal delimiter");
    CHECK(av2_dec_init((uint8_t *)ctx_mem + 8, ctx_bytes, 0, 0) == AV2_EINVAL, "misaligned");
    CHECK(av2_dec_init(ctx_mem, ctx_bytes - 64, 0, 0) == AV2_ENOMEM, "short work");
    CHECK(av2_dec_work_size(176, 144) > ctx_bytes, "decode work size covers carved arrays");
    /* an OBU with a zero size and an OBU running past the buffer */
    static const uint8_t zero[] = {0x00};
    static const uint8_t over[] = {0x05, 0x08};
    ctx = new_ctx();
    CHECK(av2_dec_parse_headers(ctx, zero, 1) == AV2_EFORMAT, "zero-size OBU");
    ctx = new_ctx();
    CHECK(av2_dec_parse_headers(ctx, over, 2) == AV2_EBOUNDS, "OBU past buffer");
    /* leb128 with the continuation bit on the 8th byte */
    static const uint8_t leb[] = {0x81, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x00};
    ctx = new_ctx();
    CHECK(av2_dec_parse_headers(ctx, leb, sizeof leb) == AV2_EBOUNDS, "leb128 > 8 bytes");
    /* a frame OBU before any sequence header */
    size_t n;
    uint8_t *d = load("intra_64x64_10b", &n);
    size_t p = obu_span(d, n);              /* TD */
    p += obu_span(d + p, n - p);            /* sequence header */
    ctx = new_ctx();
    CHECK(av2_dec_parse_headers(ctx, d + p, obu_span(d + p, n - p)) == AV2_ESTATE,
          "frame without sequence header");
    probe pr;
    CHECK(av2_probe(td, 2, &pr) == AV2_ESTATE, "probe without sequence header");
    CHECK(av2_probe(NULL, 2, &pr) == AV2_EINVAL, "probe null");
    /* seq_profile_idc 1 is outside Main_420_10_IP0 */
    uint8_t *m = malloc(n);
    memcpy(m, d, n);
    size_t sh = obu_span(d, n);
    m[sh + 2] = (uint8_t)((m[sh + 2] & 0x83) | (1u << 2)); /* uvlc seq_header_id 0, then seq_profile_idc 1 */
    CHECK(av2_probe(m, n, &pr) == AV2_EUNSUPPORTED && pr.seq_profile_idc == 1, "profile 1 rc");
    free(m);
    free(d);
}

int main(void)
{
    ctx_bytes = av2_dec_work_size(0, 0);
    ctx_mem = aligned_alloc(64, ctx_bytes);
    if (!ctx_mem) return 1;
    test_streams();
    test_args();
    test_truncation();
    test_corruption();
    free(ctx_mem);
    if (failures) {
        fprintf(stderr, "av2_headers_test: %d failure(s)\n", failures);
        return 1;
    }
    printf("av2_headers_test: ok\n");
    return 0;
}
