/* av2_entropy_test.c - host checks for lib/media/av2_entropy.asm.
 *
 *  - CDF init: av2_init_non_coeff_cdfs / av2_init_coeff_cdfs place every
 *    Default_*_Cdf of lib/media/av2_cdf_tables.inc (parsed from its text)
 *    at the spec-named context array, with the MV_CONTEXTS replication,
 *    the base_q_idx -> idx selection (6.17.2) and reduced_tx_part_set.
 *  - blend_cdfs, avg_cdf (exit_symbol with enable_avg_cdf/avg_cdf_type),
 *    the context_update_tile_id copy and frame_end_update_cdf (7.5):
 *    hand-computed rows and whole random contexts against a C
 *    transcription of the spec formulas.
 *  - Symbol decoder against a bit-by-bit C transcription of 8.2.2-8.2.6
 *    on random bytes (including reads past the end / padding).
 *  - Encoder/decoder round trips over random symbol sequences with random
 *    CDF sizes, rate indices, counters and disable_cdf_update, including
 *    the 8.2.4 trailing-bit/padding conformance and its failure cases.
 *  - Known answer: the first symbols of the first tile of
 *    assets/spec/av2-conformance/intra_64x64_10b.obu, located from the
 *    frame header size reported by av2_dec_parse_headers, against values
 *    and adapted CDFs logged by an instrumented AVM v1.0.0 decoder
 *    (tests/av2_entropy_kat.h, see its header).
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "av2_entropy_offsets.gen.h"

enum { AV2_OK, AV2_EINVAL, AV2_EBOUNDS, AV2_EFORMAT, AV2_EUNSUPPORTED, AV2_ENOMEM,
       AV2_ESTATE, AV2_ENOFRAME, AV2_ECORRUPT };

extern char av2_init_non_coeff_cdfs[], av2_init_coeff_cdfs[], av2_load_cdfs[],
    av2_blend_cdfs[], av2_frame_end_update_cdf[], av2_init_symbol[], av2_exit_symbol[],
    av2_read_symbol[], av2_read_bool[], av2_read_literal[];
extern const uint8_t av2_prob_inc[7][8];
extern const int8_t av2_para_adjustment_list[125][3];

void av2_se_init(void *se, uint8_t *buf, uint64_t cap, uint32_t disable_cdf_update);
void av2_se_symbol(void *se, uint16_t *cdf, uint32_t n, uint32_t symbol);
void av2_se_bool(void *se, uint32_t bit);
void av2_se_literal(void *se, uint32_t value, uint32_t n);
int av2_se_finish(void *se);

/* ent_call(ctx, fn, a, b, c): r15 = ctx, (rdi, rsi, rdx) = (a, b, c). */
uint64_t ent_call(void *ctx, void *fn, uint64_t a, uint64_t b, uint64_t c);
__asm__(".text\n"
        ".globl ent_call\n"
        "ent_call:\n"
        "  push %r15\n"
        "  mov %rdi, %r15\n"
        "  mov %rsi, %rax\n"
        "  mov %rdx, %rdi\n"
        "  mov %rcx, %rsi\n"
        "  mov %r8, %rdx\n"
        "  call *%rax\n"
        "  pop %r15\n"
        "  ret\n");

static int failures;
#define CHECK(c, ...)                                                          \
    do {                                                                       \
        if (!(c)) {                                                            \
            if (failures < 40) {                                               \
                fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);           \
                fprintf(stderr, __VA_ARGS__);                                  \
                fputc('\n', stderr);                                           \
            }                                                                  \
            failures++;                                                        \
        }                                                                      \
    } while (0)

static uint8_t *ctx;
#define CTX_U32(off) (*(uint32_t *)(ctx + (off)))
#define CTX_PTR(off) (*(uint16_t **)(ctx + (off)))

static uint64_t rng_state = 0x9E3779B97F4A7C15ull;
static uint32_t rnd(void)
{
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 7;
    rng_state ^= rng_state << 17;
    return (uint32_t)(rng_state >> 16);
}

/* ------------------------------------------------- default table parsing */

#define MAX_TABLES 200
typedef struct {
    char label[96];
    uint16_t *v;
    size_t count;
    size_t rowlen; /* last declared dimension */
} deftab;
static deftab tabs[MAX_TABLES];
static size_t ntabs;

static void parse_defaults(void)
{
    FILE *f = fopen("lib/media/av2_cdf_tables.inc", "r");
    if (!f) {
        perror("lib/media/av2_cdf_tables.inc");
        exit(2);
    }
    char line[4096];
    deftab *cur = NULL;
    size_t cap = 0;
    size_t lastdim = 0;
    while (fgets(line, sizeof line, f)) {
        char *dim = strstr(line, "_DIM");
        if (!strncmp(line, "AV2_CDF_", 8) && dim && sscanf(dim, "_DIM%*u = %zu", &cap) == 1) {
            lastdim = cap;
            continue;
        }
        if (!strncmp(line, "av2_cdf_", 8)) {
            cur = &tabs[ntabs++];
            sscanf(line, "%95[a-z0-9_]", cur->label);
            cur->v = malloc(65536 * 2);
            cur->count = 0;
            cur->rowlen = lastdim;
            if (!lastdim) {
                fprintf(stderr, "no dimensions before %s", line);
                exit(2);
            }
            lastdim = 0;
            continue;
        }
        if (cur && !strncmp(line, "    dw ", 7)) {
            char *p = line + 7;
            while (*p && *p != '\n') {
                cur->v[cur->count++] = (uint16_t)strtoul(p, &p, 10);
                if (*p == ',') p++;
            }
        }
    }
    fclose(f);
    CHECK(ntabs == 180, "parsed %zu default tables", ntabs);
}

static const deftab *deflookup(const char *label)
{
    for (size_t i = 0; i < ntabs; i++)
        if (!strcmp(tabs[i].label, label)) return &tabs[i];
    fprintf(stderr, "no default table %s\n", label);
    exit(2);
}

/* Context arrays in context order: offset, size, default label, kind
 * (0 copy, 1 MV_CONTEXTS replication, 2 [COEFF_CDF_Q_CTXS][...] set). */
typedef struct {
    const char *name;
    uint32_t off, size;
    const char *label;
    int kind;
} cdfarr;
#define CDF_ENTRY(n, l, k) {#n, CDF_##n, CDF_##n##_SIZE, l, k},
static const cdfarr arrs[] = {
#include "av2_entropy_cdf_list.h"
};
#undef CDF_ENTRY
#define NARRS (sizeof arrs / sizeof arrs[0])

static size_t rowlen_of(const cdfarr *a)
{
    return deflookup(a->label)->rowlen;
}

/* ------------------------------------------------------------ CDF init */

static void test_init(void)
{
    static const int qs[] = {0, 90, 91, 140, 141, 190, 191, 255};
    uint8_t *buf = malloc(AV2_CDF_CTX_BYTES);
    uint32_t covered = 0;
    for (size_t i = 0; i < NARRS; i++) {
        CHECK(arrs[i].off == covered, "%s not contiguous", arrs[i].name);
        covered += arrs[i].size;
    }
    CHECK(covered == CDF_END, "context arrays cover %u of %u bytes", covered, CDF_END);
    for (int red = 0; red < 2; red++)
        for (size_t qi = 0; qi < sizeof qs / sizeof qs[0]; qi++) {
            int q = qs[qi];
            int idx = q <= 90 ? 0 : q <= 140 ? 1 : q <= 190 ? 2 : 3;
            memset(buf, 0xA5, AV2_CDF_CTX_BYTES);
            CTX_U32(SEQ_reduced_tx_part_set) = red;
            CTX_U32(AV2D_base_q_idx) = q;
            ent_call(ctx, av2_init_non_coeff_cdfs, (uint64_t)buf, 0, 0);
            ent_call(ctx, av2_init_coeff_cdfs, (uint64_t)buf, 0, 0);
            for (size_t i = 0; i < NARRS; i++) {
                const cdfarr *a = &arrs[i];
                const char *label = a->label;
                if (red && !strcmp(a->name, "TxPartitionTypeCdf"))
                    label = "av2_cdf_tx_partition_type_reduced";
                const deftab *t = deflookup(label);
                const uint16_t *got = (const uint16_t *)(buf + a->off);
                size_t words = a->size / 2;
                const uint16_t *want = t->v;
                if (a->kind == 0) {
                    CHECK(t->count == words, "%s size", a->name);
                    CHECK(!memcmp(got, want, a->size), "%s init", a->name);
                } else if (a->kind == 1) {
                    CHECK(t->count * 2 == words, "%s size", a->name);
                    CHECK(!memcmp(got, want, t->count * 2) &&
                              !memcmp(got + t->count, want, t->count * 2),
                          "%s MV_CONTEXTS init", a->name);
                } else {
                    CHECK(t->count == words * 4, "%s size", a->name);
                    CHECK(!memcmp(got, want + idx * words, a->size), "%s idx %d init (q %d)",
                          a->name, idx, q);
                }
            }
        }
    free(buf);
}

/* ------------------------------------------------- row operations (ref) */

static void ref_blend_row(uint16_t *cdf, const uint16_t *saved, size_t sz)
{
    for (size_t i = 0; i + 2 < sz; i++)
        cdf[i] = (uint16_t)((1 << 15) -
                            (((1 << 15) - saved[i] + 7 * ((1 << 15) - cdf[i]) + 4) >> 3));
    cdf[sz - 1] = (uint16_t)((saved[sz - 1] + 7 * cdf[sz - 1] + 4) >> 3);
}

static void ref_avg_row(uint16_t *cdf, const uint16_t *tile, size_t sz, int tilenum, int nlog2)
{
    if (tilenum == 0) {
        for (size_t i = 0; i + 2 < sz; i++) cdf[i] = 1 << 15;
        cdf[sz - 2] = tile[sz - 2];
        cdf[sz - 1] = 0;
    }
    for (size_t i = 0; i + 2 < sz; i++) cdf[i] -= ((1 << 15) - tile[i]) >> nlog2;
    cdf[sz - 1] += tile[sz - 1] >> nlog2;
}

static void ref_frame_end_row(uint16_t *cdf, const uint16_t *saved, size_t sz)
{
    for (size_t i = 0; i < sz; i++) cdf[i] = saved[i];
    cdf[sz - 1] = (uint16_t)((3 * saved[sz - 1]) >> 2);
}

typedef enum { OP_BLEND, OP_AVG, OP_FRAME_END } rowop;
static void ref_apply(uint16_t *dst, const uint16_t *src, rowop op, int tilenum, int nlog2)
{
    for (size_t i = 0; i < NARRS; i++) {
        size_t sz = rowlen_of(&arrs[i]);
        for (size_t o = arrs[i].off / 2; o < (arrs[i].off + arrs[i].size) / 2; o += sz) {
            if (op == OP_BLEND) ref_blend_row(dst + o, src + o, sz);
            else if (op == OP_AVG) ref_avg_row(dst + o, src + o, sz, tilenum, nlog2);
            else ref_frame_end_row(dst + o, src + o, sz);
        }
    }
}

/* Random but well-formed context: per row increasing CDF values in
 * [1, 32767], rate index < 125, counter <= 32. */
static void random_ctx(uint16_t *c)
{
    for (size_t i = 0; i < NARRS; i++) {
        size_t sz = rowlen_of(&arrs[i]);
        for (size_t o = arrs[i].off / 2; o < (arrs[i].off + arrs[i].size) / 2; o += sz) {
            uint32_t v = 1;
            for (size_t k = 0; k + 2 < sz; k++) {
                v += rnd() % ((32767 - v) / (sz - k) + 1);
                c[o + k] = (uint16_t)v;
            }
            c[o + sz - 2] = (uint16_t)(rnd() % 125);
            c[o + sz - 1] = (uint16_t)(rnd() % 33);
        }
    }
}

static uint16_t *new_ctx(void)
{
    uint16_t *p = malloc(AV2_CDF_CTX_BYTES);
    memset(p, 0, AV2_CDF_CTX_BYTES);
    return p;
}

/* A one-byte tile with no symbols (0x80: the trailing bit only). */
static const uint8_t empty_tile[1] = {0x80};

static void test_rows(void)
{
    uint16_t *a = new_ctx(), *b = new_ctx(), *w = new_ctx(), *x = new_ctx();
    uint16_t *frame = CTX_PTR(AV2D_cdf_frame), *tile = CTX_PTR(AV2D_cdf_tile),
             *saved = CTX_PTR(AV2D_cdf_saved);
    size_t wm = CDF_WarpMvCdf / 2;

    /* Hand-computed blend of WarpMvCdf (N = 2, row {cdf, rate, count}):
     * 32768 - ((32768 - 8192 + 7 * (32768 - 16384) + 4) >> 3) = 15360,
     * count (4 + 7 * 20 + 4) >> 3 = 18, rate kept. */
    random_ctx(a);
    random_ctx(b);
    a[wm] = 16384, a[wm + 1] = 7, a[wm + 2] = 20;
    b[wm] = 8192, b[wm + 1] = 9, b[wm + 2] = 4;
    memcpy(w, a, AV2_CDF_CTX_BYTES);
    ent_call(ctx, av2_blend_cdfs, (uint64_t)a, (uint64_t)b, 0);
    CHECK(a[wm] == 15360 && a[wm + 1] == 7 && a[wm + 2] == 18, "blend hand row %u %u %u",
          a[wm], a[wm + 1], a[wm + 2]);
    ref_apply(w, b, OP_BLEND, 0, 0);
    CHECK(!memcmp(a, w, CDF_END), "blend whole context");

    /* load_cdfs is an exact copy. */
    ent_call(ctx, av2_load_cdfs, (uint64_t)x, (uint64_t)b, 0);
    CHECK(!memcmp(x, b, CDF_END), "load_cdfs copy");

    /* Hand-computed frame end update: count 21 -> (3 * 21) >> 2 = 15. */
    random_ctx(saved);
    saved[wm] = 1000, saved[wm + 1] = 3, saved[wm + 2] = 21;
    memcpy(w, saved, AV2_CDF_CTX_BYTES);
    ent_call(ctx, av2_frame_end_update_cdf, (uint64_t)a, 0, 0);
    CHECK(a[wm] == 1000 && a[wm + 1] == 3 && a[wm + 2] == 15, "frame end hand row");
    memcpy(x, saved, AV2_CDF_CTX_BYTES);
    ref_apply(x, w, OP_FRAME_END, 0, 0);
    CHECK(!memcmp(a, x, CDF_END), "frame end whole context");

    /* Tile averaging: 2x2 tiles -> numLog2 = 2.  Hand row: tiles with
     * WarpMvCdf {32000 - 4000 t, rate 5 + t, count 8 t}: cdf =
     * 32768 - sum((32768 - c_t) >> 2) = 32768 - (192+1192+2192+3192) = 26000,
     * rate 5 (tile 0), count sum(8t >> 2) = 0+2+4+6 = 12. */
    CTX_U32(SEQ_enable_avg_cdf) = 1;
    CTX_U32(SEQ_avg_cdf_type) = 1;
    CTX_U32(AV2D_TileCols) = 2;
    CTX_U32(AV2D_TileRows) = 2;
    memset(x, 0, AV2_CDF_CTX_BYTES);
    for (int t = 0; t < 4; t++) {
        CTX_U32(AV2D_TileNum) = t;
        CHECK(ent_call(ctx, av2_init_symbol, 0, (uint64_t)empty_tile, 1) == AV2_OK, "init");
        random_ctx(tile);
        tile[wm] = (uint16_t)(32000 - 4000 * t), tile[wm + 1] = (uint16_t)(5 + t),
        tile[wm + 2] = (uint16_t)(8 * t);
        ref_apply(x, tile, OP_AVG, t, 2);
        CHECK(ent_call(ctx, av2_exit_symbol, 0, 0, 0) == AV2_OK, "exit avg tile %d", t);
    }
    CHECK(saved[wm] == 26000 && saved[wm + 1] == 5 && saved[wm + 2] == 12,
          "avg hand row %u %u %u", saved[wm], saved[wm + 1], saved[wm + 2]);
    CHECK(!memcmp(saved, x, CDF_END), "avg whole context");

    /* 3x3 tiles: numLog2 = 3 -> 8 tiles averaged, the ninth is ignored. */
    CTX_U32(AV2D_TileCols) = 3;
    CTX_U32(AV2D_TileRows) = 3;
    for (int t = 0; t < 9; t++) {
        CTX_U32(AV2D_TileNum) = t;
        ent_call(ctx, av2_init_symbol, 0, (uint64_t)empty_tile, 1);
        random_ctx(tile);
        if (t < 8) ref_apply(x, tile, OP_AVG, t, 3);
        CHECK(ent_call(ctx, av2_exit_symbol, 0, 0, 0) == AV2_OK, "exit avg 3x3 tile %d", t);
    }
    CHECK(!memcmp(saved, x, CDF_END), "avg 3x3 whole context");

    /* Copy mode (enable_avg_cdf with avg_cdf_type 0, and avg disabled):
     * only TileNum == context_update_tile_id reaches cdf_saved. */
    for (int mode = 0; mode < 2; mode++) {
        CTX_U32(SEQ_enable_avg_cdf) = (uint32_t)mode;
        CTX_U32(SEQ_avg_cdf_type) = 0;
        CTX_U32(AV2D_context_update_tile_id) = 2;
        random_ctx(saved);
        for (int t = 0; t < 4; t++) {
            CTX_U32(AV2D_TileNum) = t;
            ent_call(ctx, av2_init_symbol, 0, (uint64_t)empty_tile, 1);
            random_ctx(tile);
            if (t == 2) memcpy(x, tile, AV2_CDF_CTX_BYTES);
            CHECK(ent_call(ctx, av2_exit_symbol, 0, 0, 0) == AV2_OK, "exit copy");
        }
        CHECK(!memcmp(saved, x, CDF_END), "context_update_tile_id copy (mode %d)", mode);
    }

    /* init_symbol copies cdf_frame into cdf_tile. */
    random_ctx(frame);
    ent_call(ctx, av2_init_symbol, 0, (uint64_t)empty_tile, 1);
    CHECK(!memcmp(tile, frame, CDF_END), "init_symbol Tile copy");
    free(a), free(b), free(w), free(x);
}

/* ------------------------------------------- spec reference decoder (C) */

typedef struct {
    const uint8_t *d;
    uint64_t sz, pos;
    int64_t maxbits;
    uint32_t val, rng;
} refsd;

static uint32_t ref_f(refsd *s, int n)
{
    uint32_t x = 0;
    for (int i = 0; i < n; i++, s->pos++)
        x = 2 * x + ((s->d[s->pos >> 3] >> (7 - (s->pos & 7))) & 1);
    return x;
}

static int floorlog2(uint32_t x)
{
    int r = -1;
    while (x) x >>= 1, r++;
    return r;
}

static void ref_init(refsd *s, const uint8_t *d, uint64_t sz)
{
    s->d = d, s->sz = sz, s->pos = 0;
    int nb = sz * 8 < 15 ? (int)sz * 8 : 15;
    uint32_t buf = ref_f(s, nb);
    s->val = ((1u << 15) - 1) ^ (buf << (15 - nb));
    s->rng = 1u << 15;
    s->maxbits = (int64_t)(8 * sz) - 15;
}

static int clip_bits(int bits, int64_t maxbits)
{
    return maxbits < 0 ? 0 : maxbits < bits ? (int)maxbits : bits;
}

static int ref_bool(refsd *s)
{
    uint32_t cur = s->rng >> 1;
    int sym = s->val < cur;
    if (!sym) s->val -= cur;
    int nb = clip_bits(1, s->maxbits);
    uint32_t nd = ref_f(s, nb);
    s->val = (s->val << 1) | ((nb ? nd : 0) ^ 1);
    s->maxbits--;
    return sym;
}

static void ref_adapt(uint16_t *cdf, int n, int sym)
{
    int ti = cdf[n] > 31 ? 2 : cdf[n] > 15 ? 1 : 0;
    int l2 = floorlog2((uint32_t)n);
    int rate = 3 + ti + (l2 < 2 ? l2 : 2) + av2_para_adjustment_list[cdf[n - 1]][ti];
    for (int i = 0; i < n - 1; i++) {
        if (i < sym) cdf[i] -= cdf[i] >> rate;
        else cdf[i] += ((1 << 15) - cdf[i]) >> rate;
    }
    cdf[n] += cdf[n] < 32;
}

static int ref_symbol(refsd *s, uint16_t *cdf, int n, int disable)
{
    uint32_t cur = s->rng, prev;
    int sym = -1;
    do {
        sym++;
        prev = cur;
        uint32_t f = sym == n - 1 ? 0 : (1u << 15) - cdf[sym];
        uint32_t pp = ((f >> 7) << 4) + av2_prob_inc[n - 2][sym];
        cur = (((s->rng >> 8) * pp) >> 7) << 3;
    } while (s->val < cur);
    uint32_t nr = prev - cur, nv = s->val - cur;
    int bits = 15 - floorlog2(nr);
    s->rng = nr << bits;
    int nb = clip_bits(bits, s->maxbits);
    uint32_t nd = ref_f(s, nb);
    uint32_t padded = nd << (bits - nb);
    uint32_t mask = (1u << bits) - 1;
    s->val = (nv << bits) | (padded ^ mask);
    s->maxbits -= bits;
    if (!disable) ref_adapt(cdf, n, sym);
    return sym;
}

/* Well-formed row (8.2.6 needs 1 <= cdf[i] <= 32767, nondecreasing, so that
 * every symbol has a nonempty interval): uniform, tiny or near-top CDFs,
 * random rate index and counter. */
static void random_row(uint16_t *row, int n)
{
    uint32_t v = 1;
    int mode = rnd() % 3;
    for (int k = 0; k < n - 1; k++) {
        if (mode == 0) v += rnd() % ((32767 - v) / (n - k) + 1);
        else if (mode == 1) v += rnd() % 8; /* tiny probabilities */
        else v = 32767 - (n - 2 - k) * 3 - rnd() % 3 * (k < n - 2); /* near the top */
        if (v > 32767) v = 32767;
        row[k] = (uint16_t)v;
    }
    row[n - 1] = (uint16_t)(rnd() % 125);
    row[n] = (uint16_t)(rnd() % 40 < 33 ? rnd() % 33 : 32);
}

static void test_reference_decoder(void)
{
    uint8_t data[64];
    for (int it = 0; it < 4000; it++) {
        uint64_t sz = 1 + rnd() % 40;
        for (uint64_t i = 0; i < sz; i++) data[i] = (uint8_t)rnd();
        int disable = rnd() % 4 == 0;
        CTX_U32(AV2D_disable_cdf_update) = (uint32_t)disable;
        refsd s;
        ref_init(&s, data, sz);
        ent_call(ctx, av2_init_symbol, 0, (uint64_t)data, sz);
        uint16_t rowa[10], rowb[10];
        int n = 2 + rnd() % 7;
        random_row(rowa, n);
        memcpy(rowb, rowa, sizeof rowa);
        for (int k = 0; k < 120; k++) {
            int kind = rnd() % 4;
            if (kind == 0) {
                n = 2 + rnd() % 7;
                random_row(rowa, n);
                memcpy(rowb, rowa, sizeof rowa);
            }
            if (kind == 1) {
                int bits = 1 + rnd() % 20, want = 0;
                for (int b = 0; b < bits; b++) want = 2 * want + ref_bool(&s);
                int got = (int)ent_call(ctx, av2_read_literal, (uint64_t)bits, 0, 0);
                CHECK(got == want, "literal(%d) %d != %d", bits, got, want);
            } else {
                int want = ref_symbol(&s, rowa, n, disable);
                int got = (int)ent_call(ctx, av2_read_symbol, (uint64_t)rowb, (uint64_t)n, 0);
                CHECK(got == want, "symbol %d != %d (N %d)", got, want, n);
                CHECK(!memcmp(rowa, rowb, (n + 1) * 2), "adapted row differs (N %d)", n);
            }
            if (failures) return;
        }
    }
}

/* ------------------------------------------------------- round trips */

typedef struct {
    int kind; /* 0 symbol, 1 literal, 2 bool */
    int row, n, value;
} ev;

static void test_round_trip(void)
{
    enum { ROWS = 24, MAXEV = 3000 };
    static ev evs[MAXEV];
    static uint8_t buf[1 << 16];
    uint8_t se[AV2SE_SIZE];
    uint16_t enc_rows[ROWS][10], dec_rows[ROWS][10], start_rows[ROWS][10];
    int rown[ROWS];
    for (int it = 0; it < 600; it++) {
        int disable = rnd() % 5 == 0;
        for (int r = 0; r < ROWS; r++) {
            rown[r] = 2 + rnd() % 7;
            random_row(start_rows[r], rown[r]);
        }
        memcpy(enc_rows, start_rows, sizeof enc_rows);
        int nev = it < 20 ? it : 1 + (int)(rnd() % MAXEV);
        uint32_t symbols = 0;
        av2_se_init(se, buf, sizeof buf, (uint32_t)disable);
        for (int e = 0; e < nev; e++) {
            ev *v = &evs[e];
            v->kind = rnd() % 5 == 0 ? 1 + rnd() % 2 : 0;
            if (v->kind == 0) {
                v->row = rnd() % ROWS;
                v->n = rown[v->row];
                /* draw from the row's distribution (or uniformly) */
                if (rnd() % 2) {
                    uint32_t u = rnd() % 32768;
                    int s = 0;
                    while (s < v->n - 1 && enc_rows[v->row][s] <= u) s++;
                    v->value = s;
                } else {
                    v->value = rnd() % v->n;
                }
                av2_se_symbol(se, enc_rows[v->row], (uint32_t)v->n, (uint32_t)v->value);
                symbols++;
            } else if (v->kind == 1) {
                v->n = 1 + rnd() % 32;
                v->value = (int)(v->n == 32 ? rnd() * 2654435761u : rnd() % (1u << v->n));
                av2_se_literal(se, (uint32_t)v->value, (uint32_t)v->n);
                symbols += (uint32_t)v->n;
            } else {
                v->value = rnd() & 1;
                av2_se_bool(se, (uint32_t)v->value);
            }
        }
        CHECK(av2_se_finish(se) == AV2_OK, "enc finish");
        uint64_t size = *(uint64_t *)(se + AV2SE_size);
        CHECK(size >= 1 && buf[size - 1] != 0, "tile ends with the trailing bit byte");
        /* decode, possibly with extra zero padding bytes */
        uint64_t pad = rnd() % 3;
        memset(buf + size, 0, pad);
        memcpy(dec_rows, start_rows, sizeof dec_rows);
        CTX_U32(AV2D_disable_cdf_update) = (uint32_t)disable;
        CTX_U32(AV2D_FrameSymbolCount) = 0;
        CTX_U32(SEQ_enable_avg_cdf) = 0;
        CTX_U32(AV2D_TileCols) = 1, CTX_U32(AV2D_TileRows) = 1;
        CTX_U32(AV2D_TileNum) = 0, CTX_U32(AV2D_context_update_tile_id) = 0;
        ent_call(ctx, av2_init_symbol, 0, (uint64_t)buf, size + pad);
        for (int e = 0; e < nev; e++) {
            ev *v = &evs[e];
            int got;
            if (v->kind == 0)
                got = (int)ent_call(ctx, av2_read_symbol, (uint64_t)dec_rows[v->row],
                                    (uint64_t)v->n, 0);
            else if (v->kind == 1)
                got = (int)ent_call(ctx, av2_read_literal, (uint64_t)v->n, 0, 0);
            else
                got = (int)ent_call(ctx, av2_read_bool, 0, 0, 0);
            CHECK(got == v->value, "round trip it %d ev %d kind %d: %d != %d", it, e, v->kind,
                  got, v->value);
            if (got != v->value) return;
        }
        CHECK(!memcmp(enc_rows, dec_rows, sizeof enc_rows), "encoder/decoder CDFs differ");
        CHECK(CTX_U32(AV2D_FrameSymbolCount) == symbols, "FrameSymbolCount %u != %u",
              CTX_U32(AV2D_FrameSymbolCount), symbols);
        CHECK(ent_call(ctx, av2_exit_symbol, 0, 0, 0) == AV2_OK, "exit_symbol conformance");
        /* a set padding bit or a cleared trailing bit is non-conforming */
        uint8_t keep = buf[size - 1];
        if (pad) {
            buf[size + pad - 1] = 1;
            ent_call(ctx, av2_init_symbol, 0, (uint64_t)buf, size + pad);
            for (int e = 0; e < nev; e++) {
                ev *v = &evs[e];
                if (v->kind == 0)
                    ent_call(ctx, av2_read_symbol, (uint64_t)start_rows[v->row],
                             (uint64_t)v->n, 0);
                else if (v->kind == 1)
                    ent_call(ctx, av2_read_literal, (uint64_t)v->n, 0, 0);
                else
                    ent_call(ctx, av2_read_bool, 0, 0, 0);
            }
            CHECK(ent_call(ctx, av2_exit_symbol, 0, 0, 0) == AV2_ECORRUPT, "padding bit set");
            buf[size + pad - 1] = 0;
        }
        (void)keep;
    }
    /* overflow is sticky ENOMEM */
    uint16_t row[3] = {16384, 0, 0};
    av2_se_init(se, buf, 2, 0);
    for (int i = 0; i < 100; i++) av2_se_literal(se, 0x5A5A, 16);
    av2_se_symbol(se, row, 2, 1);
    CHECK(av2_se_finish(se) == AV2_ENOMEM, "encoder overflow");
}

static void test_exit_conformance(void)
{
    /* No symbols: one byte 0x80 conforms; 0x40 misses the trailing bit
     * position (SymbolMaxBits = -7 -> trailing bit at position 0);
     * 0x81 sets a padding bit; a zero-sized tile has SymbolMaxBits -15. */
    static const uint8_t ok[1] = {0x80}, bad1[1] = {0x40}, bad2[1] = {0x81},
                         ok3[3] = {0x80, 0, 0}, bad3[3] = {0x80, 0, 2};
    CTX_U32(SEQ_enable_avg_cdf) = 0;
    CTX_U32(AV2D_TileCols) = 1, CTX_U32(AV2D_TileRows) = 1;
    struct {
        const uint8_t *d;
        uint64_t n;
        int rc;
    } c[] = {{ok, 1, AV2_OK}, {bad1, 1, AV2_ECORRUPT}, {bad2, 1, AV2_ECORRUPT},
             {ok3, 3, AV2_OK}, {bad3, 3, AV2_ECORRUPT}, {ok, 0, AV2_ECORRUPT}};
    for (size_t i = 0; i < sizeof c / sizeof c[0]; i++) {
        ent_call(ctx, av2_init_symbol, 0, (uint64_t)c[i].d, c[i].n);
        CHECK((int)ent_call(ctx, av2_exit_symbol, 0, 0, 0) == c[i].rc, "exit case %zu", i);
    }
}

/* ------------------------------------------------------------ known answer */

#include "av2_entropy_kat.h"

uint64_t av2_dec_work_size(uint32_t max_w, uint32_t max_h);
int av2_dec_init(void *work, uint64_t bytes, uint32_t max_w, uint32_t max_h);
int av2_dec_parse_headers(void *c, const uint8_t *data, uint64_t len);
void av2_dec_header_report(void *c, void *info, uint32_t cap);

static uint64_t leb128(const uint8_t *d, size_t *p)
{
    uint64_t v = 0;
    for (int i = 0; i < 8; i++) {
        uint8_t b = d[(*p)++];
        v |= (uint64_t)(b & 0x7f) << (7 * i);
        if (!(b & 0x80)) break;
    }
    return v;
}

static void test_kat(void)
{
    static const char path[] = "assets/spec/av2-conformance/intra_64x64_10b.obu";
    FILE *f = fopen(path, "rb");
    if (!f) {
        perror(path);
        failures++;
        return;
    }
    static uint8_t d[1 << 16];
    size_t n = fread(d, 1, sizeof d, f);
    fclose(f);

    /* Frame header size of the first frame from av2_dec_parse_headers. */
    uint64_t bytes = av2_dec_work_size(0, 0);
    void *hctx = aligned_alloc(64, bytes);
    CHECK(av2_dec_init(hctx, bytes, 0, 0) == AV2_OK, "av2_dec_init");
    static uint8_t info[32 * AV2_HDRINFO_SIZE];
    av2_dec_header_report(hctx, info, 32);
    CHECK(av2_dec_parse_headers(hctx, d, n) == AV2_OK, "av2_dec_parse_headers");
    free(hctx);
    uint32_t header_bits = *(uint32_t *)(info + HDRINFO_header_bits);
    CHECK(*(uint32_t *)(info + HDRINFO_tile_cols) == 1 && *(uint32_t *)(info + HDRINFO_tile_rows) == 1,
          "single-tile first frame");

    /* First OBU carrying a frame header (CLK, type 4): its payload is
     * tile_group_obu: is_first_tile_group f(1), frame_header, (one tile:
     * no tile_start_and_end_present_flag, no BRU) byte_alignment, then the
     * whole remaining payload is the tile (5.19, 5.20.1). */
    size_t p = 0, tile = 0;
    uint64_t tsize = 0;
    while (p < n) {
        uint64_t sz = leb128(d, &p);
        size_t obu = p;
        int type = (d[obu] >> 2) & 31;
        if (type == 4) {
            size_t payload = obu + 1 + ((d[obu] & 1) ? 1 : 0);
            size_t hdr = (1 + header_bits + 7) / 8;
            tile = payload + hdr;
            tsize = obu + sz - tile;
            break;
        }
        p = obu + sz;
    }
    CHECK(tile && tsize == KAT_TILE_SIZE, "tile size %llu (AVM %d)", (unsigned long long)tsize,
          KAT_TILE_SIZE);
    CHECK(!memcmp(d + tile, kat_tile_head, sizeof kat_tile_head), "tile bytes at %zu", tile);
    if (failures) return;

    ent_call(ctx, av2_init_symbol, 0, (uint64_t)(d + tile), tsize);
    size_t i = 0, nev = sizeof kat_events / sizeof kat_events[0], symbols = 0, literals = 0;
    int rates[3] = {0, 0, 0}, have_p = 0, allow = 0, cnt = 0;
    uint16_t row[10];
    while (i < nev) {
        int k = kat_events[i];
        if (k == 'P') {
            int nn = kat_events[i + 1];
            cnt = kat_events[i + 2];
            for (int t = 0; t < 3; t++) rates[t] = 2 + kat_events[i + 3 + t];
            allow = kat_events[i + 6];
            have_p = 1;
            (void)nn;
            i += 7;
        } else if (k == 'C') {
            int nn = kat_events[i + 1], sym = kat_events[i + 2];
            for (int j = 0; j < nn - 1; j++) row[j] = (uint16_t)(32768 - kat_events[i + 3 + j]);
            int idx = 0;
            if (have_p) {
                int l2 = floorlog2((uint32_t)nn);
                l2 = l2 < 2 ? l2 : 2;
                for (idx = 0; idx < 125; idx++) {
                    int t;
                    for (t = 0; t < 3; t++)
                        if (3 + t + l2 + av2_para_adjustment_list[idx][t] != rates[t]) break;
                    if (t == 3) break;
                }
                CHECK(idx < 125, "AVM rates %d %d %d have no Para_Adjustment_List row",
                      rates[0], rates[1], rates[2]);
            }
            row[nn - 1] = (uint16_t)idx;
            row[nn] = (uint16_t)(have_p ? cnt : 0);
            CTX_U32(AV2D_disable_cdf_update) = (uint32_t)!(have_p && allow);
            int got = (int)ent_call(ctx, av2_read_symbol, (uint64_t)row, (uint64_t)nn, 0);
            CHECK(got == sym, "KAT symbol %zu: %d != AVM %d (N %d)", symbols, got, sym, nn);
            symbols++;
            i += 3 + (size_t)(nn - 1);
            if (have_p) {
                CHECK(kat_events[i] == 'A', "KAT record order");
                if (allow) {
                    CHECK(row[nn] == kat_events[i + 1], "KAT counter after symbol %zu", symbols);
                    for (int j = 0; j < nn - 1; j++)
                        CHECK(32768 - row[j] == kat_events[i + 2 + j],
                              "KAT adapted cdf[%d] after symbol %zu", j, symbols);
                }
                i += 2 + (size_t)(nn - 1);
            }
            have_p = 0;
            if (failures) return;
        } else if (k == 'L') {
            int nb = kat_events[i + 1], v = kat_events[i + 2];
            int got = (int)ent_call(ctx, av2_read_literal, (uint64_t)nb, 0, 0);
            CHECK(got == v, "KAT literal(%d) %d != AVM %d", nb, got, v);
            literals++;
            i += 3;
        } else {
            CHECK(0, "KAT record %d", k);
            return;
        }
    }
    CHECK(symbols > 400 && literals > 0, "KAT coverage %zu symbols %zu literals", symbols,
          literals);
}

int main(void)
{
    ctx = calloc(1, AV2D_SIZE);
    CTX_PTR(AV2D_cdf_frame) = new_ctx();
    CTX_PTR(AV2D_cdf_tile) = new_ctx();
    CTX_PTR(AV2D_cdf_saved) = new_ctx();
    parse_defaults();
    test_init();
    test_rows();
    test_exit_conformance();
    test_reference_decoder();
    test_round_trip();
    test_kat();
    if (failures) {
        fprintf(stderr, "av2_entropy_test: %d failure(s)\n", failures);
        return 1;
    }
    printf("av2_entropy_test: ok\n");
    return 0;
}
