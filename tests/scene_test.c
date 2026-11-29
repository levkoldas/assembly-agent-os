/* scene_test.c - scene commands of runtime/render.asm through the real tile
 * renderer, against a double-precision reference compositor.
 *
 * Built once per tile size (-DTILE=16/32/64) against tests/render<TILE>.o.
 *
 * Reference model (the renderer's contract, evaluated in double):
 *   - coverage of every path is the u8 alpha of the sparse-strip rasterizer
 *     (path_flatten + strip_build + strip_fill_a8 over the whole image; the
 *     rasterizer itself is checked against exact area coverage by
 *     strip-test), so this test isolates composition;
 *   - a clip's mask is the union of its entries' coverages, joined in u8
 *     as 255 - round((255 - c) * (255 - a) / 255) entry by entry; clip
 *     masks intersect in u8, round(a * b / 255), within one layer level; a layer's clip level starts empty and the clips open at its push
 *     scale it once when it composites;
 *   - item alpha = colour alpha * coverage; source-over in linear
 *     premultiplied light; the image is 8-bit sRGB rounded after every
 *     image-level operation (exact sRGB transfer, IEC 61966-2-1); layers stay
 *     unrounded; a layer composites as layer * opacity * clip coverage.
 * Gate: every channel within 1 LSB of the reference.
 *
 * Cases:
 *   1. 60 random scenes on 240x168 BGRX: polygon fills (nonzero and even-odd,
 *      self-intersecting, 3..12 vertices, and 300-vertex stars that exceed
 *      RENDER_PARALLEL_LINES), rect fills and blends, nested clip and layer
 *      groups (depth <= 6; clips are unions of 1..3 entries with their own
 *      rules and transforms) inside one top-level layer.  Each scene renders
 *      sequentially (render_frame) and as the render_graph task graph on
 *      three host exec workers (tests/host_exec.c: build nodes, the join
 *      and 8-tile runs); both results must be byte-identical and within
 *      the gate.
 *   2. Equivalences (byte-exact): a gradient fill, a transformed image and a
 *      paragraph line drawn directly equal the same items inside a layer of
 *      opacity 255 and inside a clip covering the image.
 *   3. paint_image_ex: nearest-filtered integer translations and 2x scales
 *      of an RGBA image against direct texel source-over.
 *   4. paint_glyph_run: a two-style LAYOUT line against glyph cache masks
 *      composited at the quarter-pixel rule (whole pixel + subpixel bin).
 *   5. paint_stroke: strokes (all joins/caps, a dash, a scale transform)
 *      against stroke_expand outlines filled in the reference.
 *   6. Errors: pop without push, mismatched pop, depth 9, an open group at
 *      render_prepare, a clip without entries, an invalid rule (fill or clip
 *      entry) and paint -> render_overflow.
 * Usage: scene_test<TILE> */
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "host_exec.h"

#ifndef TILE
#error "build with -DTILE=16, 32 or 64"
#endif

/* ---- contracts mirrored from graphics.inc, path.inc, stroke.inc --------- */
enum {
    IMG_SIZE = 96, IMG_FMT_BGRX = 2, IMG_FMT_RGBA = 67, IMG_FMT_A8 = 100,
    PSEG_MOVE = 0, PSEG_LINE = 1, PSEG_QUAD = 2, PSEG_CUBIC = 3, PSEG_CLOSE = 4,
    RULE_NONZERO = 0, RULE_EVENODD = 1,
    BLEND_SRC_SOLID = 0, BLEND_SRC_LINEAR = 4, BLEND_SRC_IMAGE = 7,
    PAINT_FILTER_NEAREST = 0, PAINT_FILTER_BILINEAR = 1, PAINT_EXTEND_PAD = 0,
    JOIN_MITER = 0, JOIN_ROUND = 1, JOIN_BEVEL = 2, CAP_BUTT = 0, CAP_ROUND = 1, CAP_SQUARE = 2,
    SW_SIZE = 128, FACE_SLOTS = 12, FACE_COZETTE = 255, PARA_GF_BITMAP = 1,
};
struct pseg { uint32_t verb, pad; float p[6]; };
struct pathrec { const struct pseg *segs; uint32_t count, pad; };
struct line { float x0, y0, x1, y1; };
struct bs { uint32_t kind, color; const void *data; int32_t x, y; const uint8_t *cover; };
struct gradient { uint16_t lut[257][4]; float inv[6]; uint32_t extend, pad; float geom[6]; };
struct stop { float offset; uint32_t argb; };
struct style { float width; uint32_t join, cap; float miter, tolerance; uint32_t dash_count;
               float dash_offset; uint32_t pad; const float *dash; };
struct stroke_work { struct line *lines; uint32_t capacity, count; };
struct image_draw { void *image; float xform[6]; uint32_t sx0, sy0, sx1, sy1, filter, opacity; };
typedef struct { uint32_t end; uint8_t face, pad[3]; uint32_t size, argb, flags; } prun;
typedef struct {
    const char *text; uint32_t len, nruns; const prun *runs; void *const *faces;
    int32_t width; uint32_t align, dir, bm_adv, bm_asc, bm_desc;
    void *layout; uint32_t layout_cap, pad;
} para_in;
typedef struct {
    uint32_t bytes, text_len, nlines, nglyphs, nboxes, nruns, lines, glyphs, boxes, runs;
    int32_t width, height;
} lay_hdr;
typedef struct {
    uint32_t start, end, next, glyph, nglyphs, box, nboxes;
    int32_t top, height, baseline, x, width; uint32_t level;
} lay_line;
typedef struct { uint32_t gid, cluster; int32_t x, y, adv; uint8_t face, flags; uint16_t run; } lay_glyph;
struct gentry { uint8_t mask[IMG_SIZE]; void *pixels; int32_t x, y; uint32_t bytes; };
_Static_assert(sizeof(struct pseg) == 32 && sizeof(struct pathrec) == 16, "PSEG/PATHREC");
_Static_assert(sizeof(struct bs) == 32 && sizeof(struct gradient) == 2112, "BS/GR");
_Static_assert(sizeof(struct style) == 40 && sizeof(struct stroke_work) == 16, "STK/STW");
_Static_assert(sizeof(struct image_draw) == 56, "ID_SIZE");
_Static_assert(sizeof(para_in) == 72 && sizeof(lay_line) == 52 && sizeof(lay_glyph) == 24, "PARA");
_Static_assert(offsetof(struct gentry, x) == 104, "GE_X");

extern int render_init(uint32_t participants);
extern void render_begin(void);
extern int render_frame(void *image, uint64_t *map, uint32_t tx, uint32_t ty);
extern int render_prepare(void *image, uint64_t *map, uint32_t tx, uint32_t ty);
extern int render_execute(void);
extern struct exgraph *render_graph(void);
extern int render_finish(void);
extern void *paint_rect(int x, int y, int w, int h, uint32_t color);
extern void *paint_blend(int x, int y, int w, int h, uint32_t argb);
extern void *paint_fill(const struct pathrec *p, const float *xform, uint32_t rule, const struct bs *paint);
extern void *paint_stroke(const struct pathrec *p, const float *xform, const struct style *s,
                          const struct bs *paint);
struct clip_entry { const struct pathrec *path; const float *xform; uint32_t rule, pad; };
_Static_assert(sizeof(struct clip_entry) == 24, "CE_SIZE");
extern void *paint_push_clip(const struct clip_entry *entries, uint32_t count);
extern void *paint_pop_clip(void);
extern void *paint_push_layer(uint32_t opacity);
extern void *paint_pop_layer(void);
extern void *paint_image_ex(const struct image_draw *d);
extern int paint_glyph_run(const void *layout, uint32_t line, int x, int y, void *const *faces);
extern uint32_t render_overflow;
extern uint64_t render_remote_tiles;
extern int image_init_packed(void *image, void *base, uint32_t w, uint32_t h, uint32_t fmt, uint64_t bytes);
extern void strip_work_init(void *work, void *buf, uint64_t bytes);
extern int strip_build(void *work, const struct line *lines, uint64_t count, uint32_t rule, const int32_t *clip);
extern int strip_fill_a8(void *work, void *image);
typedef struct { uint64_t a, b; } pair;   /* rax, rdx */
extern pair path_flatten(const struct pathrec *p, const float *xform, struct line *out, uint64_t cap);
extern int stroke_expand(struct stroke_work *w, const struct pathrec *p, const struct style *s);
extern int gradient_build(struct gradient *g, const struct stop *stops, uint32_t count, uint32_t space);
extern void *glyph_cache_get(void *face, uint32_t gid, uint32_t ppem, uint32_t xbin);
extern int glyph_cache_flush(void);
extern void *const *text_face_table(void);
extern int para_layout(const para_in *in, void *work, uint64_t bytes);
extern uint64_t para_work_bytes(uint64_t len);
extern uint64_t para_layout_bytes(uint64_t len, uint64_t nruns);

enum { W = 240, H = 168, TX = (W + TILE - 1) / TILE, TY = (H + TILE - 1) / TILE };
static uint8_t image_rec[IMG_SIZE];
static uint32_t pixels[W * H];
static uint64_t map[TY * ((TX + 63) / 64)];
static int failures;
#define CHECK(c, ...) do { if (!(c)) { fprintf(stderr, "scene_test%d: ", TILE); \
    fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); failures++; } } while (0)

static uint64_t rng_state = 0x243F6A8885A308D3ull;
static uint64_t next(void)
{
    /* splitmix64 (Steele, Lea, Flood, OOPSLA 2014) */
    uint64_t z = (rng_state += 0x9E3779B97F4A7C15ull);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
    return z ^ (z >> 31);
}
static uint32_t rnd(uint32_t n) { return (uint32_t)(next() % n); }
static double frnd(double lo, double hi) { return lo + (hi - lo) * (double)(next() >> 11) / 9007199254740992.0; }

/* ---- exact sRGB transfer ------------------------------------------------- */
static double dec(uint32_t b)
{
    double c = b / 255.0;
    return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4);
}
static uint8_t enc(double l)
{
    if (l <= 0) return 0;
    if (l >= 1) return 255;
    double c = l <= 0.0031308 ? l * 12.92 : 1.055 * pow(l, 1 / 2.4) - 0.055;
    return (uint8_t)floor(c * 255 + 0.5);
}
static uint8_t mul8(uint32_t a, uint32_t b) { return (uint8_t)((a * b + 127) / 255); }

/* ---- reference compositor ------------------------------------------------- */
enum { MAXD = 8 };
struct px { double c[4]; };                     /* premultiplied B, G, R, A */
static uint8_t ref_img[W * H * 4];
static struct px layer_buf[MAXD + 1][W * H];
static uint8_t clip_buf[2 * MAXD + 1][W * H];
static int layers;                              /* open layers */
static int clips;                               /* open clips, all levels */
static int layer_clip_base[MAXD + 1];           /* clips open when each layer opened */
static uint32_t layer_op[MAXD + 1];

/* u8 coverage of the open clip of the current layer level, or NULL */
static const uint8_t *level_clip(void)
{
    int base = layers ? layer_clip_base[layers] : 0;
    return clips > base ? clip_buf[clips - 1] : NULL;
}

/* source-over of premultiplied s at pixel i into the current level */
static void over(int i, const struct px *s)
{
    double a = s->c[3];
    if (layers) {
        struct px *d = &layer_buf[layers][i];
        for (int k = 0; k < 4; k++) d->c[k] = s->c[k] + d->c[k] * (1 - a);
    } else {
        uint8_t *d = &ref_img[i * 4];
        for (int k = 0; k < 3; k++) d[k] = enc(s->c[k] + dec(d[k]) * (1 - a));
    }
}

/* solid straight ARGB through u8 coverage cov (NULL = full) */
static void ref_solid(const uint8_t *cov, uint32_t argb, int x0, int y0, int x1, int y1)
{
    const uint8_t *clip = level_clip();
    double lin[3] = { dec(argb & 255), dec((argb >> 8) & 255), dec((argb >> 16) & 255) };
    for (int y = y0 < 0 ? 0 : y0; y < (y1 > H ? H : y1); y++)
        for (int x = x0 < 0 ? 0 : x0; x < (x1 > W ? W : x1); x++) {
            int i = y * W + x;
            uint32_t c = cov ? cov[i] : 255;
            if (clip) c = mul8(c, clip[i]);
            double a = (argb >> 24) / 255.0 * c / 255.0;
            if (a == 0) continue;
            struct px s = { { lin[0] * a, lin[1] * a, lin[2] * a, a } };
            over(i, &s);
        }
}

static void ref_push_layer(uint32_t op)
{
    layers++;
    layer_clip_base[layers] = clips;
    layer_op[layers] = op;
    memset(layer_buf[layers], 0, sizeof layer_buf[0]);
}

static void ref_pop_layer(void)
{
    int l = layers--;
    const uint8_t *clip = level_clip();
    for (int i = 0; i < W * H; i++) {
        double k = layer_op[l] / 255.0 * (clip ? clip[i] / 255.0 : 1.0);
        struct px s = layer_buf[l][i];
        if (s.c[3] == 0 && s.c[0] == 0 && s.c[1] == 0 && s.c[2] == 0) continue;
        for (int c = 0; c < 4; c++) s.c[c] *= k;
        over(i, &s);
    }
}

static void ref_push_clip(const uint8_t *cov)
{
    const uint8_t *prev = level_clip();
    uint8_t *m = clip_buf[clips];
    for (int i = 0; i < W * H; i++) m[i] = prev ? mul8(cov[i], prev[i]) : cov[i];
    clips++;
}

/* ---- coverage from the production rasterizer ------------------------------ */
static uint8_t strip_buf[64 << 20] __attribute__((aligned(16)));
static uint8_t strip_rec[SW_SIZE] __attribute__((aligned(16)));
static struct line lines[1 << 17];

static void coverage_lines(const struct line *l, uint32_t n, uint32_t rule, uint8_t *cov)
{
    static uint8_t a8[IMG_SIZE];
    static const int32_t clip[4] = { 0, 0, W, H };
    if (image_init_packed(a8, cov, W, H, IMG_FMT_A8, W * H) != 1) { fprintf(stderr, "a8 init\n"); exit(1); }
    strip_work_init(strip_rec, strip_buf, sizeof strip_buf);
    if (strip_build(strip_rec, l, n, rule, clip) != 0 || strip_fill_a8(strip_rec, a8) != 0) {
        fprintf(stderr, "scene_test: reference strip_build failed\n");
        exit(1);
    }
}

static void coverage(const struct pathrec *p, const float *xform, uint32_t rule, uint8_t *cov)
{
    pair r = path_flatten(p, xform, lines, sizeof lines / sizeof lines[0]);
    if ((uint32_t)r.a) { fprintf(stderr, "scene_test: path_flatten %u\n", (uint32_t)r.a); exit(1); }
    coverage_lines(lines, (uint32_t)r.b, rule, cov);
}

/* ---- renderer driving ---------------------------------------------------- */
static int graph_frames;

static void full_damage(void)
{
    uint32_t words = (TX + 63) / 64;
    memset(map, 0, sizeof map);
    for (uint32_t ty = 0; ty < TY; ty++)
        for (uint32_t tx = 0; tx < TX; tx++) map[ty * words + tx / 64] |= 1ull << (tx % 64);
}

/* a scene is replayed by a callback so it can be painted more than once */
typedef void (*scene_fn)(int reference);

static int run_sequential(scene_fn f, const uint32_t *start)
{
    memcpy(pixels, start, sizeof pixels);
    render_begin();
    f(0);
    full_damage();
    return render_frame(image_rec, map, TX, TY);
}

static int run_parallel(scene_fn f, const uint32_t *start)
{
    memcpy(pixels, start, sizeof pixels);
    render_begin();
    f(0);
    full_damage();
    if (render_prepare(image_rec, map, TX, TY)) return 1;
    struct exgraph *g = render_graph();
    if (!g) return render_execute();
    graph_frames++;
    if (exec_run(g) != EXEC_OK) return 1;
    return render_finish();
}

static int compare_ref(const char *what, int scene)
{
    int worst = 0, bad = 0;
    for (int i = 0; i < W * H; i++)
        for (int k = 0; k < 3; k++) {
            int d = abs((int)((pixels[i] >> (8 * k)) & 255) - (int)ref_img[i * 4 + k]);
            if (d > worst) worst = d;
            if (d > 1 && bad++ < 3)
                fprintf(stderr, "scene_test%d: %s %d: pixel (%d,%d) channel %d got %u want %u\n", TILE, what,
                        scene, i % W, i / W, k, (pixels[i] >> (8 * k)) & 255, ref_img[i * 4 + k]);
        }
    CHECK(worst <= 1, "%s %d: max |d| %d LSB", what, scene, worst);
    return worst;
}

/* ---- 1. random scenes ----------------------------------------------------- */
enum { MAX_OPS = 400, MAX_PTS = 320 };
enum { UNION_MAX = 3, UNION_PTS = 14 };
struct op {
    int kind;                   /* 0 fill, 1 rect, 2 blend, 3 push clip, 4 pop clip, 5 push layer, 6 pop layer */
    uint32_t color, rule;
    int x, y, w, h;
    struct pseg segs[MAX_PTS + 2];
    struct pathrec path;
    int entries;                /* push clip: 1 + extra union entries */
    struct pseg esegs[UNION_MAX - 1][UNION_PTS];
    struct pathrec epath[UNION_MAX - 1];
    uint32_t erule[UNION_MAX - 1];
    float exform[UNION_MAX - 1][6];
};
static struct op ops[MAX_OPS];
static int nops;

static void random_path(struct op *o)
{
    int n;
    if (rnd(6) == 0) {                          /* star past RENDER_PARALLEL_LINES */
        n = 300 + (int)rnd(20);
        double cx = frnd(40, W - 40), cy = frnd(40, H - 40), r0 = frnd(10, 40), r1 = frnd(20, 70);
        for (int i = 0; i < n; i++) {
            double t = 6.283185307179586 * i / n, r = (i & 1) ? r0 : r1;
            double x = cx + r * cos(t), y = cy + r * sin(t);
            if (x < 0) x = 0;
            if (x > W) x = W;
            if (y < 0) y = 0;
            if (y > H) y = H;
            o->segs[i] = (struct pseg){ i ? PSEG_LINE : PSEG_MOVE, 0, { (float)x, (float)y, 0, 0, 0, 0 } };
        }
    } else {
        n = 3 + (int)rnd(10);
        double cx = frnd(0, W), cy = frnd(0, H), r = frnd(4, 120);
        for (int i = 0; i < n; i++) {
            double x = cx + frnd(-r, r), y = cy + frnd(-r, r);
            if (x < 0) x = 0;
            if (x > W) x = W;
            if (y < 0) y = 0;
            if (y > H) y = H;
            o->segs[i] = (struct pseg){ i ? PSEG_LINE : PSEG_MOVE, 0, { (float)x, (float)y, 0, 0, 0, 0 } };
        }
    }
    o->segs[n] = (struct pseg){ PSEG_CLOSE, 0, { 0 } };
    o->path = (struct pathrec){ o->segs, (uint32_t)n + 1, 0 };
    o->rule = rnd(2);
}

/* extra clip union entries: small polygons, some under a transform */
static void random_union(struct op *o)
{
    o->entries = 1 + (rnd(3) == 0 ? 0 : (int)rnd(UNION_MAX));
    for (int e = 0; e < o->entries - 1; e++) {
        int n = 3 + (int)rnd(UNION_PTS - 4);
        double cx = frnd(0, W), cy = frnd(0, H), r = frnd(4, 90);
        for (int i = 0; i < n; i++)
            o->esegs[e][i] = (struct pseg){ i ? PSEG_LINE : PSEG_MOVE, 0,
                                            { (float)(cx + frnd(-r, r)), (float)(cy + frnd(-r, r)), 0, 0, 0, 0 } };
        o->esegs[e][n] = (struct pseg){ PSEG_CLOSE, 0, { 0 } };
        o->epath[e] = (struct pathrec){ o->esegs[e], (uint32_t)n + 1, 0 };
        o->erule[e] = rnd(2);
        float a = (float)frnd(0.7, 1.2), b = (float)frnd(-0.3, 0.3);
        float xf[6] = { a, b, -b, a, (float)frnd(-20, 20), (float)frnd(-20, 20) };
        memcpy(o->exform[e], xf, sizeof xf);
    }
}

static void gen_group(int depth)
{
    int n = 1 + (int)rnd(depth < 2 ? 8 : 4);
    for (int i = 0; i < n && nops < MAX_OPS - 8; i++) {
        uint32_t r = rnd(100);
        struct op *o = &ops[nops];
        if (r < 55) {
            o->kind = 0;
            random_path(o);
            o->color = (40 + rnd(216)) << 24 | rnd(1u << 24);
            nops++;
        } else if (r < 65) {
            o->kind = 1 + (int)rnd(2);
            o->x = (int)rnd(W) - 20;
            o->y = (int)rnd(H) - 20;
            o->w = (int)rnd(120);
            o->h = (int)rnd(90);
            o->color = o->kind == 1 ? 0xFF000000u | rnd(1u << 24) : (20 + rnd(236)) << 24 | rnd(1u << 24);
            nops++;
        } else if (depth < 6) {
            int clip = r < 82;
            o->kind = clip ? 3 : 5;
            if (clip) {
                random_path(o);
                random_union(o);
            }
            o->color = rnd(4) ? 128 + rnd(128) : rnd(256);
            nops++;
            gen_group(depth + 1);
            ops[nops++].kind = clip ? 4 : 6;
        }
    }
}

static uint8_t cov_tmp[W * H];
static void play(int reference)
{
    for (int i = 0; i < nops; i++) {
        struct op *o = &ops[i];
        struct bs paint = { BLEND_SRC_SOLID, o->color, NULL, 0, 0, NULL };
        switch (o->kind) {
        case 0:
            if (reference) {
                coverage(&o->path, NULL, o->rule, cov_tmp);
                ref_solid(cov_tmp, o->color, 0, 0, W, H);
            } else paint_fill(&o->path, NULL, o->rule, &paint);
            break;
        case 1:
        case 2:
            if (reference) ref_solid(NULL, o->kind == 1 ? (o->color | 0xFF000000u) : o->color, o->x, o->y,
                                     o->x + o->w, o->y + o->h);
            else if (o->kind == 1) paint_rect(o->x, o->y, o->w, o->h, o->color);
            else paint_blend(o->x, o->y, o->w, o->h, o->color);
            break;
        case 3:
            if (reference) {
                static uint8_t cov_e[W * H];
                coverage(&o->path, NULL, o->rule, cov_tmp);
                for (int e = 0; e < o->entries - 1; e++) {
                    coverage(&o->epath[e], e & 1 ? NULL : o->exform[e], o->erule[e], cov_e);
                    for (int i = 0; i < W * H; i++) cov_tmp[i] = 255 - mul8(255 - cov_tmp[i], 255 - cov_e[i]);
                }
                ref_push_clip(cov_tmp);
            } else {
                struct clip_entry ce[UNION_MAX] = { { &o->path, NULL, o->rule, 0 } };
                for (int e = 0; e < o->entries - 1; e++)
                    ce[e + 1] = (struct clip_entry){ &o->epath[e], e & 1 ? NULL : o->exform[e], o->erule[e], 0 };
                paint_push_clip(ce, (uint32_t)o->entries);
            }
            break;
        case 4:
            if (reference) clips--;
            else paint_pop_clip();
            break;
        case 5:
            if (reference) ref_push_layer(o->color);
            else paint_push_layer(o->color);
            break;
        case 6:
            if (reference) ref_pop_layer();
            else paint_pop_layer();
            break;
        }
    }
}

static uint32_t start_pixels[W * H];
static uint32_t seq_pixels[W * H];

static void reference_from(const uint32_t *start, scene_fn f)
{
    for (int i = 0; i < W * H; i++)
        for (int k = 0; k < 4; k++) ref_img[i * 4 + k] = (uint8_t)(start[i] >> (8 * k));
    layers = clips = 0;
    f(1);
}

static void random_scenes(void)
{
    int worst = 0, parallel_builds = 0;
    for (int scene = 0; scene < 60; scene++) {
        for (int i = 0; i < W * H; i++)
            start_pixels[i] = 0xFF000000u | (uint32_t)((i * 37) & 255) << 16 | (uint32_t)((i / W * 3) & 255) << 8 |
                              (uint32_t)(scene * 41 & 255);
        nops = 0;
        /* one direct fill, then everything inside a top-level layer */
        ops[nops].kind = 0;
        random_path(&ops[nops]);
        ops[nops++].color = 0xFF000000u | rnd(1u << 24);
        ops[nops++] = (struct op){ .kind = 5, .color = 160 + rnd(96) };
        gen_group(1);
        ops[nops++].kind = 6;
        for (int i = 0; i < nops; i++) parallel_builds += ops[i].kind == 0 && ops[i].path.count > 257;
        CHECK(run_sequential(play, start_pixels) == 0, "scene %d: sequential frame failed (overflow %u)", scene,
              render_overflow);
        memcpy(seq_pixels, pixels, sizeof pixels);
        CHECK(run_parallel(play, start_pixels) == 0, "scene %d: parallel frame failed", scene);
        CHECK(!memcmp(seq_pixels, pixels, sizeof pixels), "scene %d: parallel result differs from sequential",
              scene);
        reference_from(start_pixels, play);
        int w = compare_ref("scene", scene);
        if (w > worst) worst = w;
    }
    CHECK(graph_frames > 0, "no scene ran as a task graph");
    CHECK(render_remote_tiles > 0, "no tile was drawn off the submitting thread's CPU");
    printf("scene_test%d: 60 random scenes (%d long-path fills, %d task graphs), max |d| %d LSB, "
           "parallel == sequential (%llu tiles drawn off the submitter)\n",
           TILE, parallel_builds, graph_frames, worst, (unsigned long long)render_remote_tiles);
}

/* ---- 2. equivalences ------------------------------------------------------ */
static struct gradient grad;
static struct pseg rect_segs[5];
static struct pathrec rect_path = { rect_segs, 5, 0 };
static struct pseg full_segs[5];
static struct pathrec full_path = { full_segs, 5, 0 };
static uint32_t src_rgba[37 * 23];
static uint8_t src_image[IMG_SIZE];
static void *const *faces;
static uint8_t *layout;
static int wrap_mode;                           /* 0 direct, 1 layer 255, 2 full clip */

static void set_rect(struct pseg *s, float x0, float y0, float x1, float y1)
{
    s[0] = (struct pseg){ PSEG_MOVE, 0, { x0, y0, 0, 0, 0, 0 } };
    s[1] = (struct pseg){ PSEG_LINE, 0, { x1, y0, 0, 0, 0, 0 } };
    s[2] = (struct pseg){ PSEG_LINE, 0, { x1, y1, 0, 0, 0, 0 } };
    s[3] = (struct pseg){ PSEG_LINE, 0, { x0, y1, 0, 0, 0, 0 } };
    s[4] = (struct pseg){ PSEG_CLOSE, 0, { 0 } };
}

static void wrap_open(void)
{
    if (wrap_mode == 1) paint_push_layer(255);
    static const struct clip_entry full = { &full_path, NULL, RULE_NONZERO, 0 };
    if (wrap_mode == 2) paint_push_clip(&full, 1);
}
static void wrap_close(void)
{
    if (wrap_mode == 1) paint_pop_layer();
    if (wrap_mode == 2) paint_pop_clip();
}

static void scene_gradient(int reference)
{
    (void)reference;
    struct bs paint = { BLEND_SRC_LINEAR, 0xC0000000u, &grad, 0, 0, NULL };
    wrap_open();
    paint_fill(&rect_path, NULL, RULE_NONZERO, &paint);
    wrap_close();
}

static void scene_image(int reference)
{
    (void)reference;
    struct image_draw d = { src_image, { 1.5f, 0.4f, -0.3f, 1.2f, 61.25f, 17.5f }, 2, 1, 35, 22,
                            PAINT_FILTER_BILINEAR, 200 };
    wrap_open();
    paint_image_ex(&d);
    wrap_close();
}

static void scene_text(int reference)
{
    (void)reference;
    wrap_open();
    const lay_hdr *h = (const lay_hdr *)layout;
    for (uint32_t l = 0; l < h->nlines; l++) paint_glyph_run(layout, l, 9, 13, faces);
    wrap_close();
}

static void equivalences(void)
{
    static uint32_t direct[W * H];
    scene_fn fns[] = { scene_gradient, scene_image, scene_text };
    const char *names[] = { "gradient fill", "transformed image", "glyph run" };
    for (int f = 0; f < 3; f++) {
        wrap_mode = 0;
        CHECK(run_sequential(fns[f], start_pixels) == 0, "%s: direct frame failed", names[f]);
        memcpy(direct, pixels, sizeof pixels);
        CHECK(memcmp(direct, start_pixels, sizeof pixels), "%s drew nothing", names[f]);
        for (wrap_mode = 1; wrap_mode <= 2; wrap_mode++) {
            CHECK(run_sequential(fns[f], start_pixels) == 0, "%s: wrapped frame failed", names[f]);
            CHECK(!memcmp(direct, pixels, sizeof pixels), "%s: %s differs from direct", names[f],
                  wrap_mode == 1 ? "layer 255" : "full clip");
            CHECK(run_parallel(fns[f], start_pixels) == 0, "%s: parallel frame failed", names[f]);
            CHECK(!memcmp(direct, pixels, sizeof pixels), "%s: parallel %s differs from direct", names[f],
                  wrap_mode == 1 ? "layer 255" : "full clip");
        }
    }
    wrap_mode = 0;
    printf("scene_test%d: gradient fill, transformed image and glyph run equal inside layer 255 and full clip\n",
           TILE);
}

/* ---- 3. paint_image_ex against texel source-over ----------------------------- */
static int img_scale, img_dx, img_dy;
static void scene_image_nearest(int reference)
{
    if (!reference) {
        float s = (float)img_scale;
        struct image_draw d = { src_image, { s, 0, 0, s, (float)img_dx, (float)img_dy }, 3, 2, 30, 20,
                                PAINT_FILTER_NEAREST, 255 };
        paint_image_ex(&d);
        return;
    }
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W; x++) {
            int u = (int)floor((x + 0.5 - img_dx) / img_scale), v = (int)floor((y + 0.5 - img_dy) / img_scale);
            if (u < 3 || u >= 30 || v < 2 || v >= 20) continue;
            uint32_t t = src_rgba[v * 37 + u];          /* RGBA bytes: R, G, B, A */
            double a = (t >> 24) / 255.0;
            struct px s = { { dec((t >> 16) & 255) * a, dec((t >> 8) & 255) * a, dec(t & 255) * a, a } };
            over(y * W + x, &s);
        }
}

static void image_tests(void)
{
    int worst = 0, cases = 0;
    for (img_scale = 1; img_scale <= 2; img_scale++)
        for (int k = 0; k < 4; k++, cases++) {
            img_dx = (int)rnd(150) - 20;
            img_dy = (int)rnd(110) - 20;
            CHECK(run_sequential(scene_image_nearest, start_pixels) == 0, "image_ex frame failed");
            reference_from(start_pixels, scene_image_nearest);
            int w = compare_ref("image_ex", cases);
            if (w > worst) worst = w;
        }
    printf("scene_test%d: paint_image_ex nearest, %d translations/scales, max |d| %d LSB\n", TILE, cases, worst);
}

/* ---- 4. paint_glyph_run against glyph cache masks ------------------------ */
static void scene_text_ref(int reference)
{
    if (!reference) {
        scene_text(0);
        return;
    }
    const lay_hdr *h = (const lay_hdr *)layout;
    const lay_line *ln = (const lay_line *)(layout + h->lines);
    const lay_glyph *gl = (const lay_glyph *)(layout + h->glyphs);
    const prun *runs = (const prun *)(layout + h->runs);
    for (uint32_t l = 0; l < h->nlines; l++)
        for (uint32_t g = ln[l].glyph; g < ln[l].glyph + ln[l].nglyphs; g++) {
            const lay_glyph *q = &gl[g];
            CHECK(q->face != FACE_COZETTE && !(q->flags & PARA_GF_BITMAP), "glyph %u fell back to Cozette", g);
            int32_t pen = 9 * 64 + q->x;
            int32_t quarter = (pen + 8) >> 4;
            int baseline = (13 * 64 + q->y + 32) >> 6;
            const struct gentry *e = glyph_cache_get(faces[q->face], q->gid, runs[q->run].size,
                                                     (uint32_t)(quarter & 3));
            CHECK(e != NULL, "glyph_cache_get failed for gid %u", q->gid);
            CHECK(glyph_cache_flush() == 0, "glyph raster failed for gid %u", q->gid);
            if (!e || !e->bytes) continue;
            uint32_t mw, mh, pitch;
            memcpy(&mw, e->mask + 4, 4);
            memcpy(&mh, e->mask + 8, 4);
            const uint8_t *const *planes;
            memcpy(&planes, e->mask + 24, 8);
            const uint8_t *base = planes[0];
            memcpy(&pitch, (const uint8_t *)planes + 16, 4);
            static uint8_t cov[W * H];
            memset(cov, 0, sizeof cov);
            int x0 = (quarter >> 2) + e->x, y0 = baseline + e->y;
            for (uint32_t y = 0; y < mh; y++)
                for (uint32_t x = 0; x < mw; x++) {
                    int px = x0 + (int)x, py = y0 + (int)y;
                    if (px >= 0 && px < W && py >= 0 && py < H) cov[py * W + px] = base[y * pitch + x];
                }
            ref_solid(cov, runs[q->run].argb, x0, y0, x0 + (int)mw, y0 + (int)mh);
        }
}

static void text_setup(void)
{
    static const char text[] = "Scene glyph runs: Hamburgefonstiv, \xC3\x9C" "bung 0123 and bold serif lines.";
    static prun runs[2];
    uint32_t len = (uint32_t)strlen(text);
    runs[0] = (prun){ 24, 0 * 4 + 0, { 0 }, (17u << 16) + 0x4000, 0xE01020F0u, 0 };
    runs[1] = (prun){ len, 1 * 4 + 1, { 0 }, 20u << 16, 0xFFF04010u, 0 };
    faces = text_face_table();
    uint64_t cap = para_layout_bytes(len, 2), wb = para_work_bytes(len);
    layout = aligned_alloc(16, (cap + 15) & ~15ull);
    void *work = aligned_alloc(16, (wb + 15) & ~15ull);
    para_in in = { text, len, 2, runs, faces, 200 * 64, 0, 0, 6 * 64, 10 * 64, 3 * 64, layout, (uint32_t)cap, 0 };
    if (para_layout(&in, work, wb) != 0) { fprintf(stderr, "scene_test: para_layout failed\n"); exit(1); }
    free(work);
}

static void text_test(void)
{
    CHECK(run_sequential(scene_text_ref, start_pixels) == 0, "glyph run frame failed");
    reference_from(start_pixels, scene_text_ref);
    int w = compare_ref("glyph run", 0);
    printf("scene_test%d: paint_glyph_run %u lines, max |d| %d LSB\n", TILE, ((const lay_hdr *)layout)->nlines, w);
}

/* ---- 5. strokes ----------------------------------------------------------- */
static struct pseg stroke_segs[8];
static struct pathrec stroke_path = { stroke_segs, 0, 0 };
static struct style stroke_style;
static float stroke_xform[6];
static const float *stroke_xf;
static uint32_t stroke_color;
static struct line stroke_lines[1 << 16];

static void scene_stroke(int reference)
{
    struct bs paint = { BLEND_SRC_SOLID, stroke_color, NULL, 0, 0, NULL };
    if (!reference) {
        paint_stroke(&stroke_path, stroke_xf, &stroke_style, &paint);
        return;
    }
    struct style s = stroke_style;
    double sigma = 1;
    if (stroke_xf) {
        double a = stroke_xf[0], b = stroke_xf[1], c = stroke_xf[2], d = stroke_xf[3];
        double det = a * d - b * c, q = (a * a + b * b) + (c * c + d * d);
        double disc = q * q - 4 * det * det;
        sigma = sqrt((q + sqrt(disc > 0 ? disc : 0)) / 2);
    }
    s.tolerance = (float)(0.09375 / sigma);
    struct stroke_work w = { stroke_lines, sizeof stroke_lines / sizeof stroke_lines[0], 0 };
    CHECK(stroke_expand(&w, &stroke_path, &s) == 0, "reference stroke_expand failed");
    if (stroke_xf)
        for (uint32_t i = 0; i < w.count; i++) {
            float *p = &stroke_lines[i].x0;
            for (int k = 0; k < 4; k += 2) {
                float x = p[k], y = p[k + 1];
                float xa = x * stroke_xf[0], yc = y * stroke_xf[2];
                float nx = xa + yc;
                nx = nx + stroke_xf[4];
                float xb = x * stroke_xf[1], yd = y * stroke_xf[3];
                float ny = xb + yd;
                ny = ny + stroke_xf[5];
                p[k] = nx;
                p[k + 1] = ny;
            }
        }
    coverage_lines(stroke_lines, w.count, RULE_NONZERO, cov_tmp);
    ref_solid(cov_tmp, stroke_color, 0, 0, W, H);
}

static void stroke_tests(void)
{
    static const float dash[] = { 9, 4, 2, 4 };
    int worst = 0, cases = 0;
    for (int join = 0; join < 3; join++)
        for (int cap = 0; cap < 3; cap++)
            for (int xf = 0; xf < 2; xf++, cases++) {
                int n = 4 + (int)rnd(3);
                for (int i = 0; i < n; i++)
                    stroke_segs[i] = (struct pseg){ i ? PSEG_LINE : PSEG_MOVE, 0,
                                                    { (float)frnd(30, 110), (float)frnd(25, 80), 0, 0, 0, 0 } };
                stroke_segs[n] = (struct pseg){ PSEG_CUBIC, 0, { 20, 20, 120, 40, 60, 75 } };
                stroke_path.count = (uint32_t)n + 1;
                stroke_style = (struct style){ (float)frnd(1, 9), (uint32_t)join, (uint32_t)cap, 3.0f, 0.25f,
                                               cases % 4 == 3 ? 4u : 0u, 1.5f, 0, dash };
                stroke_xf = NULL;
                if (xf) {
                    float s = (float)frnd(0.6, 1.9);
                    stroke_xform[0] = s, stroke_xform[1] = 0.2f, stroke_xform[2] = -0.1f, stroke_xform[3] = s;
                    stroke_xform[4] = 7.5f, stroke_xform[5] = 3.25f;
                    stroke_xf = stroke_xform;
                }
                stroke_color = (100 + rnd(156)) << 24 | rnd(1u << 24);
                CHECK(run_sequential(scene_stroke, start_pixels) == 0, "stroke frame failed (overflow %u)",
                      render_overflow);
                reference_from(start_pixels, scene_stroke);
                int w = compare_ref("stroke", cases);
                if (w > worst) worst = w;
            }
    printf("scene_test%d: paint_stroke %d join/cap/dash/transform cases, max |d| %d LSB\n", TILE, cases, worst);
}

/* ---- 6. errors -------------------------------------------------------------- */
static void error_tests(void)
{
    struct bs bad = { 1, 0xFF000000u, NULL, 0, 0, NULL };
    struct bs solid = { BLEND_SRC_SOLID, 0xFF000000u, NULL, 0, 0, NULL };
    render_begin();
    CHECK(paint_pop_clip() == NULL && render_overflow, "pop without push accepted");
    render_begin();
    paint_push_layer(255);
    CHECK(paint_pop_clip() == NULL && render_overflow, "pop_clip closing a layer accepted");
    render_begin();
    for (int i = 0; i < 8; i++) paint_push_layer(200);
    CHECK(!render_overflow, "depth 8 rejected");
    CHECK(paint_push_layer(200) == NULL && render_overflow, "depth 9 accepted");
    render_begin();
    const struct clip_entry rect_clip = { &rect_path, NULL, RULE_NONZERO, 0 };
    paint_push_clip(&rect_clip, 1);
    full_damage();
    CHECK(render_prepare(image_rec, map, TX, TY) != 0 && render_overflow, "open group at render_prepare accepted");
    render_begin();
    CHECK(paint_push_clip(&rect_clip, 0) == NULL && render_overflow, "clip with no entries accepted");
    render_begin();
    const struct clip_entry bad_clip[2] = { { &rect_path, NULL, RULE_NONZERO, 0 }, { &rect_path, NULL, 2, 0 } };
    CHECK(paint_push_clip(bad_clip, 2) == NULL && render_overflow, "clip entry rule 2 accepted");
    render_begin();
    CHECK(paint_fill(&rect_path, NULL, 2, &solid) == NULL && render_overflow, "rule 2 accepted");
    render_begin();
    CHECK(paint_fill(&rect_path, NULL, RULE_NONZERO, &bad) == NULL && render_overflow, "A8 paint accepted");
    render_begin();
    CHECK(paint_push_layer(256) == NULL && render_overflow, "opacity 256 accepted");
    render_begin();
    printf("scene_test%d: group misuse, invalid rule/paint/opacity set render_overflow\n", TILE);
}

int main(void)
{
    host_exec_start(3);
    if (render_init(3) != 0) { fprintf(stderr, "scene_test: render_init\n"); return 1; }
    if (image_init_packed(image_rec, pixels, W, H, IMG_FMT_BGRX, sizeof pixels) != 1) return 1;

    random_scenes();

    /* shared fixtures for the remaining cases */
    for (int i = 0; i < W * H; i++)
        start_pixels[i] = 0xFF000000u | (uint32_t)((i * 7) & 255) << 16 | (uint32_t)((i / W * 5) & 255) << 8 | 0x40;
    set_rect(rect_segs, 12.5f, 9.25f, 201.75f, 140.5f);
    set_rect(full_segs, 0, 0, W, H);
    static const struct stop stops[] = { { 0, 0xFF2040F0u }, { 0.4f, 0x80F0E010u }, { 1, 0xFF10C060u } };
    CHECK(gradient_build(&grad, stops, 3, 0) == 0, "gradient_build");
    const float ginv[6] = { 1, 0, 0, 1, 0, 0 };
    memcpy(grad.inv, ginv, sizeof ginv);
    grad.extend = 2;
    grad.geom[0] = 30, grad.geom[1] = 20, grad.geom[2] = 150, grad.geom[3] = 110;
    for (int i = 0; i < 37 * 23; i++) src_rgba[i] = (uint32_t)(next() & 0xFFFFFFFFu) | (i % 5 ? 0xFF000000u : 0);
    if (image_init_packed(src_image, src_rgba, 37, 23, IMG_FMT_RGBA, sizeof src_rgba) != 1) return 1;
    text_setup();

    equivalences();
    image_tests();
    text_test();
    stroke_tests();
    error_tests();

    if (failures) {
        fprintf(stderr, "scene_test%d: %d failure(s)\n", TILE, failures);
        return 1;
    }
    printf("scene_test%d: ok\n", TILE);
    return 0;
}
