/* font_outline_test.c - host verification of lib/graphics/font.asm against
 * HarfBuzz (reference equipment only; never linked into the guest).
 *
 * For every glyph of every fixture: font_outline_work segments must equal
 * hb_font_draw_glyph at scale = upem (same kinds, points within 1/64 unit);
 * font_advance must equal hb_font_get_glyph_h_advance; font_glyph_extents
 * must equal hb_font_get_glyph_extents; font_glyph_index must equal
 * hb_font_get_nominal_glyph for every Unicode scalar.  The CFF2 variable
 * fixture is checked at its default and two non-default wght instances,
 * including the normalized coordinates.  Synthetic fonts built here exercise
 * composite single SCALE, X/Y scale, 2x2, scaled offsets, point matching and
 * cycles; patched charstrings exercise subroutine recursion and stack
 * overflow; truncated and corrupted fonts placed against a guard page must
 * fail cleanly without out-of-bounds reads.
 */
#define _DEFAULT_SOURCE
#include <hb.h>
#include <hb-ot.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

/* Contract mirrored from lib/graphics/font.inc. */
enum {
    FONT_RECSIZE = 288,
    FONT_COORDS = 256,
    FONT_ERR_GID = 3,
    FONT_ERR_CYCLE = 5,
    FONT_ERR_DEPTH = 6,
    FONT_ERR_STACK = 7,
    FT_MAX_REGIONS = 64,
    FT_CFF_STACK = 513,
    FT_MAX_RAW = 4096,
    FT_MAX_RAW_ENDS = 1024,
    FT_SEEN_BYTES = 8192,
    FT_MAX_SEGS = 4096,
    FT_MAX_POINTS = 16384,
    FT_MAX_END = 1024,
    FT_CURVE_POINTS = 1024,
    FONT_SEG_SIZE = 32,
    FONT_WORK_POINT_COUNT = 4,
    FONT_WORK_CONTOUR_COUNT = 8,
    FONT_WORK_ERROR = 12,
    FONT_WORK_SCALARS = 160,
    FONT_WORK_STACK = FONT_WORK_SCALARS + FT_MAX_REGIONS * 8,
    FONT_WORK_RAW_X = FONT_WORK_STACK + FT_CFF_STACK * 8,
    FONT_WORK_RAW_Y = FONT_WORK_RAW_X + FT_MAX_RAW * 4,
    FONT_WORK_RAW_ENDS = FONT_WORK_RAW_Y + FT_MAX_RAW * 4,
    FONT_WORK_RAW_FLAGS = FONT_WORK_RAW_ENDS + FT_MAX_RAW_ENDS * 4,
    FONT_WORK_SEEN = FONT_WORK_RAW_FLAGS + FT_MAX_RAW,
    FONT_WORK_SEGS = FONT_WORK_SEEN + FT_SEEN_BYTES,
    FONT_WORK_POINTS_X = FONT_WORK_SEGS + FT_MAX_SEGS * FONT_SEG_SIZE,
    FONT_WORK_POINTS_Y = FONT_WORK_POINTS_X + FT_MAX_POINTS * 4,
    FONT_WORK_CONTOUR_ENDS = FONT_WORK_POINTS_Y + FT_MAX_POINTS * 4,
    FONT_WORK_CURVE_PTS = FONT_WORK_CONTOUR_ENDS + FT_MAX_END * 4,
    FONT_WORK_SIZE = FONT_WORK_CURVE_PTS + FT_CURVE_POINTS * 8,
};
enum { SEG_MOVE = 1, SEG_LINE, SEG_QUAD, SEG_CUBIC, SEG_CLOSE };

int font_work_init(void *work, size_t bytes);
int font_init(const void *data, size_t size, void *face);
unsigned font_glyph_index(const void *face, uint32_t cp);
int font_advance(const void *face, uint32_t gid);
int font_set_variation(void *face, const int32_t *user, uint32_t count);
int64_t font_ivs_delta(const void *face, const void *ivs, size_t len, uint32_t outer, uint32_t inner);
int font_outline_work(void *work, const void *face, uint32_t gid);
int font_flatten_work(void *work, const void *face, uint32_t gid, uint32_t scale);
int font_glyph_extents(void *work, const void *face, uint32_t gid, int32_t out[4]);

static unsigned char *work;
static int failures;

#define FAIL(...) do { fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); failures++; } while (0)

/* ------------------------------------------------------------ reference */
typedef struct { int kind; float p[6]; } seg_t;
typedef struct { seg_t *s; size_t n, cap; } segs_t;

static void push(segs_t *v, int kind, const float *p, int np)
{
    if (v->n == v->cap) {
        v->cap = v->cap ? v->cap * 2 : 256;
        v->s = realloc(v->s, v->cap * sizeof *v->s);
    }
    seg_t *s = &v->s[v->n++];
    s->kind = kind;
    memset(s->p, 0, sizeof s->p);
    memcpy(s->p, p, np * sizeof(float));
}
static void hb_mv(hb_draw_funcs_t *f, void *d, hb_draw_state_t *st, float x, float y, void *u)
{ (void)f; (void)st; (void)u; float p[2] = {x, y}; push(d, SEG_MOVE, p, 2); }
static void hb_ln(hb_draw_funcs_t *f, void *d, hb_draw_state_t *st, float x, float y, void *u)
{ (void)f; (void)st; (void)u; float p[2] = {x, y}; push(d, SEG_LINE, p, 2); }
static void hb_qd(hb_draw_funcs_t *f, void *d, hb_draw_state_t *st, float a, float b, float x, float y, void *u)
{ (void)f; (void)st; (void)u; float p[4] = {a, b, x, y}; push(d, SEG_QUAD, p, 4); }
static void hb_cb(hb_draw_funcs_t *f, void *d, hb_draw_state_t *st, float a, float b, float c, float e, float x, float y, void *u)
{ (void)f; (void)st; (void)u; float p[6] = {a, b, c, e, x, y}; push(d, SEG_CUBIC, p, 6); }
static void hb_cl(hb_draw_funcs_t *f, void *d, hb_draw_state_t *st, void *u)
{ (void)f; (void)st; (void)u; push(d, SEG_CLOSE, NULL, 0); }

static hb_draw_funcs_t *draw_funcs(void)
{
    static hb_draw_funcs_t *f;
    if (!f) {
        f = hb_draw_funcs_create();
        hb_draw_funcs_set_move_to_func(f, hb_mv, NULL, NULL);
        hb_draw_funcs_set_line_to_func(f, hb_ln, NULL, NULL);
        hb_draw_funcs_set_quadratic_to_func(f, hb_qd, NULL, NULL);
        hb_draw_funcs_set_cubic_to_func(f, hb_cb, NULL, NULL);
        hb_draw_funcs_set_close_path_func(f, hb_cl, NULL, NULL);
        hb_draw_funcs_make_immutable(f);
    }
    return f;
}

static int npoints(int kind) { return kind == SEG_QUAD ? 2 : kind == SEG_CUBIC ? 3 : kind == SEG_CLOSE ? 0 : 1; }

/* Compares our segments with HarfBuzz's for one glyph. */
static int compare_glyph(const char *name, const char *inst, hb_font_t *font, const void *face, unsigned gid)
{
    segs_t ref = {0};
    hb_bool_t ok = hb_font_draw_glyph_or_fail(font, gid, draw_funcs(), &ref);
    int n = font_outline_work(work, face, gid);
    int bad = 0;
    if (!ok && ref.n == 0 && n == 0) {
        /* HarfBuzz reports failure for some empty glyphs; both are empty. */
    } else if (!ok) {
        FAIL("%s%s gid %u: HarfBuzz could not draw (ours %d)", name, inst, gid, n);
        bad = 1;
    } else if (n < 0) {
        FAIL("%s%s gid %u: font_outline_work error %u", name, inst, gid,
             *(uint32_t *)(work + FONT_WORK_ERROR));
        bad = 1;
    } else if ((size_t)n != ref.n) {
        FAIL("%s%s gid %u: %d segments, HarfBuzz %zu", name, inst, gid, n, ref.n);
        bad = 1;
    } else {
        for (int i = 0; i < n && !bad; i++) {
            const int32_t *s = (const int32_t *)(work + FONT_WORK_SEGS + i * FONT_SEG_SIZE);
            if (s[0] != ref.s[i].kind) {
                FAIL("%s%s gid %u seg %d: kind %d, HarfBuzz %d", name, inst, gid, i, s[0], ref.s[i].kind);
                bad = 1;
                break;
            }
            for (int k = 0; k < 2 * npoints(s[0]); k++) {
                double ours = s[1 + k] / 65536.0;
                if (fabs(ours - ref.s[i].p[k]) > 1.0 / 64) {
                    FAIL("%s%s gid %u seg %d coord %d: %.5f, HarfBuzz %.5f", name, inst, gid, i, k,
                         ours, ref.s[i].p[k]);
                    bad = 1;
                    break;
                }
            }
        }
    }
    free(ref.s);
    return bad;
}

static void check_metrics(const char *name, const char *inst, hb_font_t *font, const void *face, unsigned gid)
{
    int adv = font_advance(face, gid);
    int ref = hb_font_get_glyph_h_advance(font, gid);
    if (adv != ref)
        FAIL("%s%s gid %u: advance %d, HarfBuzz %d", name, inst, gid, adv, ref);
    hb_glyph_extents_t e;
    int32_t ours[4];
    hb_bool_t have = hb_font_get_glyph_extents(font, gid, &e);
    int r = font_glyph_extents(work, face, gid, ours);
    if (!have) memset(&e, 0, sizeof e);
    if (r != 0 || ours[0] != e.x_bearing || ours[1] != e.y_bearing || ours[2] != e.width || ours[3] != e.height)
        FAIL("%s%s gid %u: extents r=%d {%d %d %d %d}, HarfBuzz {%d %d %d %d}", name, inst, gid, r,
             ours[0], ours[1], ours[2], ours[3], e.x_bearing, e.y_bearing, e.width, e.height);
}

/* Flattened polylines stay inside the scaled outline control hull. */
static void check_flatten(const char *name, const void *face, unsigned gid, int upem)
{
    int nseg = font_outline_work(work, face, gid);
    if (nseg < 0) return;
    double minx = 1e9, miny = 1e9, maxx = -1e9, maxy = -1e9;
    for (int i = 0; i < nseg; i++) {
        const int32_t *s = (const int32_t *)(work + FONT_WORK_SEGS + i * FONT_SEG_SIZE);
        for (int k = 0; k < npoints(s[0]); k++) {
            double x = s[1 + 2 * k] / 65536.0, y = s[2 + 2 * k] / 65536.0;
            if (x < minx) minx = x;
            if (x > maxx) maxx = x;
            if (y < miny) miny = y;
            if (y > maxy) maxy = y;
        }
    }
    uint32_t scale = (uint32_t)(48.0 * 65536 / upem);
    int n = font_flatten_work(work, face, gid, scale);
    if (n < 0) {
        FAIL("%s gid %u: flatten error %u", name, gid, *(uint32_t *)(work + FONT_WORK_ERROR));
        return;
    }
    if ((n == 0) != (nseg == 0) && nseg > 2) {
        /* a glyph whose contours all degenerate may flatten to nothing */
        int drawn = 0;
        for (int i = 0; i < nseg; i++)
            drawn |= ((const int32_t *)(work + FONT_WORK_SEGS + i * FONT_SEG_SIZE))[0] != SEG_CLOSE;
        if (drawn && n == 0) FAIL("%s gid %u: segments but no flattened points", name, gid);
    }
    double f = scale / 65536.0 * 256;
    const int32_t *xs = (const int32_t *)(work + FONT_WORK_POINTS_X);
    const int32_t *ys = (const int32_t *)(work + FONT_WORK_POINTS_Y);
    for (int i = 0; i < n; i++)
        if (xs[i] < minx * f - 2 || xs[i] > maxx * f + 2 || ys[i] < miny * f - 2 || ys[i] > maxy * f + 2) {
            FAIL("%s gid %u: flattened point %d outside the control hull", name, gid, i);
            break;
        }
    uint32_t contours = *(uint32_t *)(work + FONT_WORK_CONTOUR_COUNT);
    const uint32_t *ends = (const uint32_t *)(work + FONT_WORK_CONTOUR_ENDS);
    if (n > 0 && (contours == 0 || ends[contours - 1] != (uint32_t)n))
        FAIL("%s gid %u: contour ends do not cover the points", name, gid);
}

/* -------------------------------------------------------------- fixtures */
static unsigned char *load(const char *path, size_t *size)
{
    FILE *f = fopen(path, "rb");
    if (!f) { perror(path); exit(2); }
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fseek(f, 0, SEEK_SET);
    unsigned char *p = malloc(n);
    if (fread(p, 1, n, f) != (size_t)n) { perror(path); exit(2); }
    fclose(f);
    *size = n;
    return p;
}

static hb_font_t *hb_open(const unsigned char *data, size_t size)
{
    hb_blob_t *blob = hb_blob_create((const char *)data, size, HB_MEMORY_MODE_READONLY, NULL, NULL);
    hb_face_t *hf = hb_face_create(blob, 0);
    hb_font_t *font = hb_font_create(hf);
    unsigned upem = hb_face_get_upem(hf);
    hb_font_set_scale(font, upem, upem);
    hb_face_destroy(hf);
    hb_blob_destroy(blob);
    return font;
}

static void check_font(const char *name, const unsigned char *data, size_t size, const char *inst, hb_font_t *font,
                       const void *face, int full)
{
    unsigned n = hb_face_get_glyph_count(hb_font_get_face(font));
    int bad = 0;
    for (unsigned gid = 0; gid < n; gid++) {
        bad += compare_glyph(name, inst, font, face, gid);
        check_metrics(name, inst, font, face, gid);
        if (full) check_flatten(name, face, gid, hb_face_get_upem(hb_font_get_face(font)));
        if (bad > 10) { FAIL("%s%s: stopping after 10 outline mismatches", name, inst); break; }
    }
    if (full) {
        for (uint32_t cp = 0; cp <= 0x10FFFF; cp++) {
            hb_codepoint_t g = 0;
            if (!hb_font_get_nominal_glyph(font, cp, &g)) g = 0;
            unsigned ours = font_glyph_index(face, cp);
            if (ours != g) { FAIL("%s: U+%04X -> %u, HarfBuzz %u", name, cp, ours, g); break; }
        }
        if (font_outline_work(work, face, n) != -1 || *(uint32_t *)(work + FONT_WORK_ERROR) != FONT_ERR_GID)
            FAIL("%s: out-of-range glyph id accepted", name);
    }
    (void)data; (void)size;
}

static void check_variations(const char *name, const unsigned char *data, size_t size, unsigned char *face)
{
    static const float wght[] = {100, 250, 600, 800, 400};
    for (size_t i = 0; i < sizeof wght / sizeof wght[0]; i++) {
        hb_font_t *font = hb_open(data, size);
        hb_variation_t v = {HB_TAG('w', 'g', 'h', 't'), wght[i]};
        hb_font_set_variations(font, &v, 1);
        int32_t user = (int32_t)(wght[i] * 65536);
        if (font_set_variation(face, &user, 1) != 0) { FAIL("%s: font_set_variation failed", name); return; }
        unsigned len = 0;
        const int *coords = hb_font_get_var_coords_normalized(font, &len);
        int16_t ours = *(int16_t *)(face + FONT_COORDS);
        if (len < 1 || coords[0] != ours)
            FAIL("%s wght %g: normalized %d, HarfBuzz %d", name, wght[i], ours, len ? coords[0] : 0);
        char inst[32];
        snprintf(inst, sizeof inst, " wght=%g", wght[i]);
        check_font(name, data, size, inst, font, face, 0);
        hb_font_destroy(font);
    }
    int32_t too_many[2] = {0, 0};
    if (font_set_variation(face, too_many, 2) == 0) FAIL("%s: excess axis count accepted", name);
}

/* --------------------------------------------------------- sfnt editing */
static uint32_t be32(const unsigned char *p) { return (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3]; }
static uint16_t be16(const unsigned char *p) { return p[0] << 8 | p[1]; }
static void put16(unsigned char *p, unsigned v) { p[0] = v >> 8; p[1] = v; }
static void put32(unsigned char *p, uint32_t v) { p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = v; }

static unsigned char *table(unsigned char *font, const char *tag, uint32_t *len)
{
    unsigned n = be16(font + 4);
    for (unsigned i = 0; i < n; i++) {
        unsigned char *r = font + 12 + 16 * i;
        if (!memcmp(r, tag, 4)) {
            if (len) *len = be32(r + 12);
            return font + be32(r + 8);
        }
    }
    return NULL;
}
static unsigned char *dir_entry(unsigned char *font, const char *tag)
{
    unsigned n = be16(font + 4);
    for (unsigned i = 0; i < n; i++)
        if (!memcmp(font + 12 + 16 * i, tag, 4)) return font + 12 + 16 * i;
    return NULL;
}

/* Rebuilds glyf/loca of a TrueType font with replacement glyph records.
 * repl[g] (length rlen[g]) replaces glyph g when non-NULL.  Returns a new
 * font with long loca appended at the end. */
static unsigned char *rebuild_glyf(const unsigned char *src, size_t size, unsigned nglyphs,
                                   unsigned char **repl, size_t *rlen, size_t *out_size)
{
    unsigned char *tmp = malloc(size);
    memcpy(tmp, src, size);
    uint32_t glen;
    unsigned char *glyf = table(tmp, "glyf", &glen);
    unsigned char *loca = table(tmp, "loca", NULL);
    int longloca = be16(table(tmp, "head", NULL) + 50);
    size_t cap = glen + 65536;
    unsigned char *ng = calloc(1, cap);
    uint32_t *offs = calloc(nglyphs + 1, 4);
    size_t pos = 0;
    for (unsigned g = 0; g < nglyphs; g++) {
        offs[g] = pos;
        const unsigned char *d;
        size_t l;
        if (repl[g]) {
            d = repl[g];
            l = rlen[g];
        } else {
            uint32_t a = longloca ? be32(loca + 4 * g) : 2u * be16(loca + 2 * g);
            uint32_t b = longloca ? be32(loca + 4 * g + 4) : 2u * be16(loca + 2 * g + 2);
            d = glyf + a;
            l = b - a;
        }
        memcpy(ng + pos, d, l);
        pos += (l + 3) & ~3u;
    }
    offs[nglyphs] = pos;
    size_t loca_len = 4 * (nglyphs + 1);
    size_t total = ((size + 3) & ~3u) + pos + loca_len;
    unsigned char *out = calloc(1, total);
    memcpy(out, tmp, size);
    size_t gpos = (size + 3) & ~3u;
    memcpy(out + gpos, ng, pos);
    size_t lpos = gpos + pos;
    for (unsigned g = 0; g <= nglyphs; g++) put32(out + lpos + 4 * g, offs[g]);
    unsigned char *e = dir_entry(out, "glyf");
    put32(e + 8, gpos);
    put32(e + 12, pos);
    e = dir_entry(out, "loca");
    put32(e + 8, lpos);
    put32(e + 12, loca_len);
    put16(table(out, "head", NULL) + 50, 1);
    free(tmp);
    free(ng);
    free(offs);
    *out_size = total;
    return out;
}

/* Builds a composite glyph record from component records. */
typedef struct { unsigned flags, gid; int a1, a2; int m[4]; } comp_t;
static size_t composite(unsigned char *out, const comp_t *c, int n)
{
    unsigned char *p = out;
    put16(p, 0xFFFF);
    memset(p + 2, 0, 8);   /* bbox: unused by outline drawing */
    p += 10;
    for (int i = 0; i < n; i++) {
        unsigned f = c[i].flags | (i + 1 < n ? 0x20 : 0);
        put16(p, f);
        put16(p + 2, c[i].gid);
        p += 4;
        if (f & 1) { put16(p, (uint16_t)c[i].a1); put16(p + 2, (uint16_t)c[i].a2); p += 4; }
        else { p[0] = (uint8_t)c[i].a1; p[1] = (uint8_t)c[i].a2; p += 2; }
        if (f & 0x8) { put16(p, (uint16_t)c[i].m[0]); p += 2; }
        else if (f & 0x40) { put16(p, (uint16_t)c[i].m[0]); put16(p + 2, (uint16_t)c[i].m[3]); p += 4; }
        else if (f & 0x80) { for (int k = 0; k < 4; k++) put16(p + 2 * k, (uint16_t)c[i].m[k]); p += 8; }
    }
    return p - out;
}

static void check_synthetic_composites(void)
{
    size_t size;
    unsigned char *src = load("assets/fonts/open-sans-latin.ttf", &size);
    unsigned char face[FONT_RECSIZE];
    if (font_init(src, size, face)) { FAIL("open sans: font_init"); return; }
    unsigned nglyphs = be16(table(src, "maxp", NULL) + 4);
    unsigned A = font_glyph_index(face, 'A'), O = font_glyph_index(face, 'O');
    unsigned dot = font_glyph_index(face, 0x307);   /* combining dot above */
    unsigned acute = font_glyph_index(face, 0x301);
    unsigned char *repl[4096] = {0};
    size_t rlen[4096] = {0};
    static unsigned char rec[16][128];
    /* Replace glyphs 1..10 (any simple or composite glyphs) with tests. */
    unsigned base = 1;
    comp_t c1[] = {{0x0001 | 0x0002 | 0x0008, A, 100, -50, {12288, 0, 0, 12288}}};
    comp_t c2[] = {{0x0001 | 0x0002 | 0x0040, O, -30, 20, {20000, 0, 0, 9000}}};
    comp_t c3[] = {{0x0001 | 0x0002 | 0x0080 | 0x0800, A, 40, 10, {16384, 3000, -4000, 15000}}};
    comp_t c4[] = {{0x0001 | 0x0002 | 0x0080 | 0x1000, A, 40, 10, {16384, 3000, -4000, 15000}}};
    comp_t c5[] = {{0x0002, O, 0, 0, {16384, 0, 0, 16384}},
                   {0x0000, dot, 5, 0, {16384, 0, 0, 16384}}};               /* point matching */
    comp_t c6[] = {{0x0002, A, 0, 0, {16384, 0, 0, 16384}},
                   {0x0001 | 0x0008, acute, 3, 2, {11000, 0, 0, 11000}}};    /* match + scale */
    comp_t c7[] = {{0x0001 | 0x0002 | 0x0040 | 0x0800, base + 0, 10, 20, {8192, 0, 0, 20000}},
                   {0x0001 | 0x0002 | 0x0200, base + 2, -60, 0, {16384, 0, 0, 16384}}}; /* nested, USE_MY_METRICS */
    comp_t c8[] = {{0x0002, base + 7, 0, 0, {16384, 0, 0, 16384}}};          /* self cycle */
    comp_t c9[] = {{0x0002, base + 9, 0, 0, {16384, 0, 0, 16384}}};          /* 9 -> 10 -> 9 */
    comp_t c10[] = {{0x0002, base + 8, 0, 0, {16384, 0, 0, 16384}}};
    struct { comp_t *c; int n; } t[] = {{c1, 1}, {c2, 1}, {c3, 1}, {c4, 1}, {c5, 2}, {c6, 2}, {c7, 2},
                                        {c8, 1}, {c9, 1}, {c10, 1}};
    int nt = sizeof t / sizeof t[0];
    for (int i = 0; i < nt; i++) {
        rlen[base + i] = composite(rec[i], t[i].c, t[i].n);
        repl[base + i] = rec[i];
    }
    size_t fsize;
    unsigned char *font = rebuild_glyf(src, size, nglyphs, repl, rlen, &fsize);
    unsigned char face2[FONT_RECSIZE];
    if (font_init(font, fsize, face2)) { FAIL("synthetic: font_init"); return; }
    hb_font_t *hb = hb_open(font, fsize);
    for (int i = 0; i < 7; i++) {
        if (compare_glyph("synthetic", "", hb, face2, base + i)) continue;
        if (font_outline_work(work, face2, base + i) <= 0) FAIL("synthetic gid %u: empty", base + i);
    }
    for (int i = 7; i < 10; i++)
        if (font_outline_work(work, face2, base + i) != -1 ||
            *(uint32_t *)(work + FONT_WORK_ERROR) != FONT_ERR_CYCLE)
            FAIL("synthetic gid %u: cycle not rejected (error %u)", base + i,
                 *(uint32_t *)(work + FONT_WORK_ERROR));
    /* The bitset must be clean after failures: a valid glyph still works. */
    if (compare_glyph("synthetic-after-cycle", "", hb, face2, base)) FAIL("state leaked after cycle");
    /* Depth: a chain of nested composites deeper than FT_DEPTH fails. */
    for (int i = 0; i < 12; i++) {
        comp_t c = {0x0002, base + i + 1, 0, 0, {16384, 0, 0, 16384}};
        rlen[base + i] = composite(rec[i], &c, 1);
        repl[base + i] = rec[i];
    }
    free(font);
    font = rebuild_glyf(src, size, nglyphs, repl, rlen, &fsize);
    if (font_init(font, fsize, face2)) FAIL("synthetic depth: font_init");
    else if (font_outline_work(work, face2, base) != -1 || *(uint32_t *)(work + FONT_WORK_ERROR) != FONT_ERR_DEPTH)
        FAIL("composite depth not limited (error %u)", *(uint32_t *)(work + FONT_WORK_ERROR));
    hb_font_destroy(hb);
    free(font);
    free(src);
}

/* ------------------------------------------------------------ CFF edits */
static unsigned char *cff_index(unsigned char *p, int cff2, unsigned i, unsigned *len, unsigned *count)
{
    unsigned n = cff2 ? be32(p) : be16(p);
    p += cff2 ? 4 : 2;
    if (count) *count = n;
    unsigned os = *p++;
    uint32_t a = 0, b = 0;
    for (unsigned k = 0; k < os; k++) a = a << 8 | p[i * os + k];
    for (unsigned k = 0; k < os; k++) b = b << 8 | p[(i + 1) * os + k];
    *len = b - a;
    return p + (n + 1) * os - 1 + a;
}
static unsigned char *cff_skip(unsigned char *p)
{
    unsigned n = be16(p);
    if (!n) return p + 2;
    unsigned os = p[2], len;
    unsigned char *last = cff_index(p, 0, n - 1, &len, NULL);
    (void)os;
    return last + len;
}
/* Locates geist's CharStrings and global Subrs INDEX (offsets known from the
 * Top DICT op 17 parsed simply: last integer before operator 17). */
static unsigned char *dict_int(unsigned char *d, unsigned len, int op, long *val, long *prev)
{
    long stack[48];
    int sp = 0;
    for (unsigned char *p = d; p < d + len;) {
        int b = *p;
        if (b >= 32 && b <= 246) { stack[sp++] = b - 139; p++; }
        else if (b >= 247 && b <= 250) { stack[sp++] = (b - 247) * 256 + p[1] + 108; p += 2; }
        else if (b >= 251 && b <= 254) { stack[sp++] = -(b - 251) * 256 - p[1] - 108; p += 2; }
        else if (b == 28) { stack[sp++] = (int16_t)be16(p + 1); p += 3; }
        else if (b == 29) { stack[sp++] = (int32_t)be32(p + 1); p += 5; }
        else if (b == 30) { p++; while ((*p & 15) != 15 && (*p >> 4) != 15) p++; p++; stack[sp++] = 0; }
        else { int o = b == 12 ? 0x100 | p[1] : b; p += b == 12 ? 2 : 1; if (o == op) { *val = stack[sp - 1]; if (prev) *prev = sp > 1 ? stack[sp - 2] : 0; return d; } sp = 0; }
    }
    return NULL;
}

/* Positions/widths of the two operands before DICT operator op. */
static int dict_operands(unsigned char *d, unsigned len, int op, long *p0, long *w0, long *p1, long *w1)
{
    long pos[48], wid[48];
    int sp = 0;
    for (unsigned char *p = d; p < d + len;) {
        int b = *p, w;
        if (b >= 32 && b <= 246) w = 1;
        else if (b >= 247 && b <= 254) w = 2;
        else if (b == 28) w = 3;
        else if (b == 29) w = 5;
        else if (b == 30) { unsigned char *q = p + 1; while ((*q & 15) != 15 && (*q >> 4) != 15) q++; w = q + 1 - p; }
        else {
            int o = b == 12 ? 0x100 | p[1] : b;
            p += b == 12 ? 2 : 1;
            if (o == op && sp >= 2) {
                *p0 = pos[sp - 2]; *w0 = wid[sp - 2]; *p1 = pos[sp - 1]; *w1 = wid[sp - 1];
                return 1;
            }
            sp = 0;
            continue;
        }
        pos[sp] = p - d; wid[sp] = w; sp++;
        p += w;
    }
    return 0;
}
/* Encodes v as a DICT integer of exactly width w; 0 when it does not fit. */
static int encode_int(unsigned char *p, long w, long v)
{
    if (w == 1 && v >= -107 && v <= 107) { p[0] = v + 139; return 1; }
    if (w == 2 && v >= 108 && v <= 1131) { v -= 108; p[0] = 247 + v / 256; p[1] = v % 256; return 1; }
    if (w == 2 && v <= -108 && v >= -1131) { v = -v - 108; p[0] = 251 + v / 256; p[1] = v % 256; return 1; }
    if (w == 3 && v >= -32768 && v <= 32767) { p[0] = 28; put16(p + 1, (uint16_t)v); return 1; }
    if (w == 5) { p[0] = 29; put32(p + 1, (uint32_t)v); return 1; }
    return 0;
}

static void check_cff_failures(void)
{
    size_t size;
    unsigned char *src = load("assets/fonts/geist-cff.otf", &size);
    unsigned char *f = malloc(size);
    unsigned char face[FONT_RECSIZE];
    uint32_t clen;
    memcpy(f, src, size);
    unsigned char *cff = table(f, "CFF ", &clen);
    unsigned char *name_idx = cff + cff[2];
    unsigned char *top_idx = cff_skip(name_idx);
    unsigned tlen;
    unsigned char *top = cff_index(top_idx, 0, 0, &tlen, NULL);
    unsigned char *str_idx = cff_skip(top_idx);
    unsigned char *gsub_idx = cff_skip(str_idx);
    long cs_off = 0;
    dict_int(top, tlen, 17, &cs_off, NULL);
    long priv_off = 0, priv_len = 0, subrs_off = 0;
    dict_int(top, tlen, 18, &priv_off, &priv_len);
    unsigned char *lsub_idx = dict_int(cff + priv_off, priv_len, 19, &subrs_off, NULL) ? cff + priv_off + subrs_off : NULL;
    unsigned ncs;
    unsigned len;
    cff_index(cff + cs_off, 0, 0, &len, &ncs);
    /* longest charstring for the stack test */
    unsigned best = 0, best_len = 0;
    for (unsigned g = 0; g < ncs; g++) {
        cff_index(cff + cs_off, 0, g, &len, NULL);
        if (len > best_len) { best_len = len; best = g; }
    }
    /* A subroutine that calls itself ("-107 callsubr", bias 107).  The
     * fixture has no subroutines, so the Top DICT's Private operands are
     * re-pointed (same operand widths) at another glyph's charstring bytes,
     * rewritten as a Private DICT "7 Subrs" plus a one-entry Subrs INDEX. */
    (void)gsub_idx;
    (void)lsub_idx;
    long sz_pos, sz_w, off_pos, off_w;
    if (dict_operands(top, tlen, 18, &sz_pos, &sz_w, &off_pos, &off_w)) {
        static const unsigned char priv[14] = {146, 19, 139, 139, 139, 139, 139,
                                               0, 1, 1, 1, 3, 32, 10};
        int done = 0;
        for (unsigned g = 0; g < ncs && !done; g++) {
            unsigned glen;
            unsigned char *vict = cff_index(cff + cs_off, 0, g, &glen, NULL);
            long voff = vict - cff;
            if (g == best || glen < 14) continue;
            if (!encode_int(top + off_pos, off_w, voff) || !encode_int(top + sz_pos, sz_w, 14)) {
                memcpy(f, src, size);
                continue;
            }
            memcpy(vict, priv, sizeof priv);
            done = 1;
        }
        unsigned char *cs = cff_index(cff + cs_off, 0, best, &len, NULL);
        cs[0] = 32;
        cs[1] = 10;
        if (!done) FAIL("geist: no charstring can host the Private DICT");
        else if (font_init(f, size, face)) FAIL("geist recursion: font_init");
        else if (font_outline_work(work, face, best) != -1 ||
                 *(uint32_t *)(work + FONT_WORK_ERROR) != FONT_ERR_DEPTH)
            FAIL("geist: subroutine recursion not rejected (error %u)", *(uint32_t *)(work + FONT_WORK_ERROR));
    } else FAIL("geist: Top DICT has no Private operator");
    memcpy(f, src, size);
    {
        unsigned char *cs = cff_index(cff + cs_off, 0, best, &len, NULL);
        if (len >= 50) {
            memset(cs, 139, 49);              /* 49 zero operands > 48 */
            if (font_init(f, size, face)) FAIL("geist stack: font_init");
            else if (font_outline_work(work, face, best) != -1 ||
                     *(uint32_t *)(work + FONT_WORK_ERROR) != FONT_ERR_STACK)
                FAIL("geist: stack overflow not rejected (error %u)", *(uint32_t *)(work + FONT_WORK_ERROR));
        } else FAIL("geist: longest charstring only %u bytes", len);
    }
    free(f);
    free(src);
}

/* ------------------------------------------------- truncation and fuzzing */
/* Places bytes so they end exactly at a PROT_NONE guard page. */
static unsigned char *guarded(const unsigned char *data, size_t size, void **map, size_t *maplen)
{
    size_t pg = (size_t)sysconf(_SC_PAGESIZE);
    size_t body = (size + pg - 1) / pg * pg;
    *maplen = body + pg;
    unsigned char *m = mmap(NULL, *maplen, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (m == MAP_FAILED) { perror("mmap"); exit(2); }
    mprotect(m + body, pg, PROT_NONE);
    unsigned char *p = m + body - size;
    memcpy(p, data, size);
    *map = m;
    return p;
}

static void exercise(const unsigned char *data, size_t size)
{
    unsigned char face[FONT_RECSIZE];
    if (font_init(data, size, face)) return;
    unsigned n = *(uint16_t *)(face + 98);
    int32_t user = 700 << 16;
    font_set_variation(face, &user, 1);
    for (unsigned g = 0; g < n; g++) {
        int32_t e[4];
        font_outline_work(work, face, g);
        font_flatten_work(work, face, g, 65536 / 20);
        font_glyph_extents(work, face, g, e);
        font_advance(face, g);
    }
    for (uint32_t cp = 0; cp < 0x3000; cp += 7) font_glyph_index(face, cp);
}

static void check_malformed(const char *path)
{
    size_t size;
    unsigned char *src = load(path, &size);
    void *map;
    size_t maplen;
    /* truncation: every prefix length on a coarse grid plus the header */
    for (size_t cut = 0; cut < size; cut += (cut < 512 ? 1 : 97)) {
        unsigned char *p = guarded(src, cut, &map, &maplen);
        unsigned char face[FONT_RECSIZE];
        if (font_init(p, cut, face) == 0) exercise(p, cut);
        munmap(map, maplen);
    }
    /* corruption: deterministic byte flips anywhere in the file */
    uint64_t rng = 0x9E3779B97F4A7C15ull ^ size;
    unsigned char *copy = malloc(size);
    for (int it = 0; it < 300; it++) {
        memcpy(copy, src, size);
        int flips = 1 + it % 8;
        for (int k = 0; k < flips; k++) {
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
            copy[(rng >> 8) % size] = (unsigned char)rng;
        }
        unsigned char *p = guarded(copy, size, &map, &maplen);
        exercise(p, size);
        munmap(map, maplen);
    }
    free(copy);
    free(src);
}

/* Without arguments: every tracked fixture plus the synthetic, CFF failure
 * and malformed-input checks.  With font paths (for example the full upstream
 * files behind the production subsets): outline, metric, flatten and cmap
 * checks of those fonts only. */
int main(int argc, char **argv)
{
    static const char *fixtures[] = {
        "assets/testfont.ttf",
        "assets/fonts/noto-sans-arabic.ttf",
        "assets/fonts/open-sans-latin.ttf",
        "assets/fonts/fantasque-sans-mono.ttf",
        "assets/fonts/geist-cff.otf",
        "assets/fonts/cantarell-cff2.otf",
        "assets/fonts/inter-ui.otf",
        "assets/fonts/victor-mono-console.otf",
        "assets/fonts/ibm-plex-serif-regular.otf",
    };
    const char *const *paths = fixtures;
    size_t count = sizeof fixtures / sizeof fixtures[0];
    if (argc > 1) {
        paths = (const char *const *)argv + 1;
        count = (size_t)argc - 1;
    }
    work = aligned_alloc(64, FONT_WORK_SIZE);
    if (font_work_init(work, FONT_WORK_SIZE - 1) == 0) FAIL("font_work_init accepted a short record");
    if (font_work_init(work, FONT_WORK_SIZE) != 0) FAIL("font_work_init rejected FONT_WORK_SIZE");
    for (size_t i = 0; i < count; i++) {
        size_t size;
        unsigned char *data = load(paths[i], &size);
        unsigned char face[FONT_RECSIZE];
        int r = font_init(data, size, face);
        if (r) { FAIL("%s: font_init %d", paths[i], r); continue; }
        hb_font_t *font = hb_open(data, size);
        int before = failures;
        check_font(paths[i], data, size, "", font, face, 1);
        if (hb_ot_var_has_data(hb_font_get_face(font))) check_variations(paths[i], data, size, face);
        if (argc > 1 && failures == before)
            printf("%s: %u glyphs match HarfBuzz\n", paths[i], hb_face_get_glyph_count(hb_font_get_face(font)));
        hb_font_destroy(font);
        free(data);
    }
    if (argc == 1) {
        check_synthetic_composites();
        check_cff_failures();
        for (size_t i = 0; i < count; i++) check_malformed(paths[i]);
    }
    if (failures) {
        fprintf(stderr, "font-outline-test: %d failure(s)\n", failures);
        return 1;
    }
    return 0;
}
