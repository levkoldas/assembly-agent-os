/* render_bench.c - tile binning of runtime/render.asm on the host.
 *
 * Built once per tile size (-DTILE=16/32/64) against the matching
 * tests/render<TILE>.o variant (assembled with RENDER_BIN_EXPORT).
 *   check: 100 random scenes (random grids, damage maps, item boxes
 *          including negative, empty, oversized and 32-bit-wrapping ones)
 *          binned by render_prepare; every dirty tile's reference list must
 *          equal the brute-force O(tiles x items) list in source order, the
 *          dirty-tile list must be row-major, and render_prepare must report
 *          the reference budget exactly when the brute force exceeds it.
 *   bench: 2000 items at 1920x1080 with full damage; reports render_prepare
 *          cycles per frame (and the brute-force cycles for scale), then a
 *          full render_frame.
 *   scene: an SVG-like 1000-path scene at 1920x1080 with full damage:
 *          cubic blobs and polygons (solid and linear/radial gradient
 *          fills, radius 6..64 px), 200 strokes (round/miter/bevel joins, dashes), every 20
 *          paths inside a clip group and every 100 inside a layer of
 *          opacity 0.8.  Reports the paint (flatten/stroke) cycles and the
 *          best render_frame cycles of 8 (strip builds + tiles, sequential).
 *   video: a 1920x1080 BGRX frame drawn by paint_image_ex at scale 0.479
 *          (919x517, the 1080p notebook's letterboxed video) with each
 *          filter; best render_prepare + render_execute cycles of 6 per
 *          frame and per destination pixel (sequential).  AREA here takes
 *          image.asm's axis-aligned path (IMG_AREA_AXIS).
 *          No gate: the numbers track the scene renderer.
 * Usage: render_bench<TILE> [check]   (check only skips the timings) */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <x86intrin.h>

#ifndef TILE
#error "build with -DTILE=16, 32 or 64"
#endif

extern int render_init(uint32_t participants);
extern void render_begin(void);
extern void *paint_rect(int x, int y, int w, int h, uint32_t argb);
struct pseg { uint32_t verb, pad; float p[6]; };
struct pathrec { const struct pseg *segs; uint32_t count, pad; };
struct bs { uint32_t kind, color; const void *data; int32_t x, y; const uint8_t *cover; };
struct gradient { uint16_t lut[257][4]; float inv[6]; uint32_t extend, pad; float geom[6]; };
struct stop { float offset; uint32_t argb; };
struct style { float width; uint32_t join, cap; float miter, tolerance; uint32_t dash_count;
               float dash_offset; uint32_t pad; const float *dash; };
extern void *paint_fill(const struct pathrec *p, const float *xform, uint32_t rule, const struct bs *paint);
extern void *paint_stroke(const struct pathrec *p, const float *xform, const struct style *s,
                          const struct bs *paint);
struct clip_entry { const struct pathrec *path; const float *xform; uint32_t rule, pad; };
extern void *paint_push_clip(const struct clip_entry *entries, uint32_t count);
extern void *paint_pop_clip(void);
extern void *paint_push_layer(uint32_t opacity);
extern void *paint_pop_layer(void);
extern int gradient_build(struct gradient *g, const struct stop *stops, uint32_t count, uint32_t space);
extern int render_prepare(void *image, uint64_t *map, uint32_t tiles_x, uint32_t tiles_y);
extern int render_frame(void *image, uint64_t *map, uint32_t tiles_x, uint32_t tiles_y);
extern int render_execute(void);
extern int image_init_packed(void *image, void *base, uint32_t w, uint32_t h, uint32_t fmt,
                             uint32_t bytes);
struct image_draw { void *image; float xform[6]; uint32_t sx0, sy0, sx1, sy1, filter, opacity; };
_Static_assert(sizeof(struct image_draw) == 56, "ID_SIZE");
extern void *paint_image_ex(const struct image_draw *d);
extern uint32_t render_offsets[];
extern uint16_t render_refs[];
extern uint16_t render_tiles_list[];
extern uint32_t render_damage_count;

/* mirrored from runtime/render.asm and graphics.inc */
enum { MAX_ITEMS = 16384, MAX_TILES = 65536, MAX_REFS = 131072, IMG_SIZE = 96, IMG_FMT_BGRX = 2 };

struct box { int32_t x, y, w, h; };

static uint64_t rng_state = 0x9E3779B97F4A7C15ull;
static uint64_t next(void)
{
    /* splitmix64 (Steele, Lea, Flood, OOPSLA 2014) */
    uint64_t z = (rng_state += 0x9E3779B97F4A7C15ull);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ull;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBull;
    return z ^ (z >> 31);
}
static int32_t between(int32_t lo, int32_t hi) { return lo + (int32_t)(next() % (uint64_t)(hi - lo + 1)); }

static struct box items[MAX_ITEMS];
static uint64_t map[MAX_TILES / 64 + 1024];
static uint32_t want_offsets[MAX_TILES + 1];
static uint16_t want_refs[MAX_REFS];
static uint16_t want_tiles[MAX_TILES];

/* the tile-intersection rule render_prepare implements, with 32-bit sums */
static int covers(const struct box *b, uint32_t tx, uint32_t ty)
{
    int32_t x0 = (int32_t)(tx * TILE), y0 = (int32_t)(ty * TILE);
    int32_t xe = (int32_t)((uint32_t)b->x + (uint32_t)b->w);
    int32_t ye = (int32_t)((uint32_t)b->y + (uint32_t)b->h);
    return xe > x0 && b->x < x0 + TILE && ye > y0 && b->y < y0 + TILE;
}

static int dirty(uint32_t tiles_x, uint32_t tx, uint32_t ty)
{
    uint32_t row_words = (tiles_x + 63) / 64;
    return (map[ty * row_words + tx / 64] >> (tx % 64)) & 1;
}

/* -> 0 ok, 1 over budget; fills want_* */
static int brute(uint32_t tiles_x, uint32_t tiles_y, uint32_t n, uint32_t *dense)
{
    uint32_t refs = 0, d = 0;
    for (uint32_t ty = 0; ty < tiles_y; ty++)
        for (uint32_t tx = 0; tx < tiles_x; tx++) {
            if (!dirty(tiles_x, tx, ty)) continue;
            want_tiles[d] = (uint16_t)(ty * tiles_x + tx);
            want_offsets[d++] = refs;
            for (uint32_t i = 0; i < n; i++)
                if (covers(&items[i], tx, ty)) {
                    if (refs == MAX_REFS) return 1;
                    want_refs[refs++] = (uint16_t)i;
                }
        }
    want_offsets[d] = refs;
    *dense = d;
    return 0;
}

static void paint_items(uint32_t n)
{
    render_begin();
    for (uint32_t i = 0; i < n; i++)
        if (!paint_rect(items[i].x, items[i].y, items[i].w, items[i].h, 0x80406080u)) {
            fprintf(stderr, "render_bench: paint_rect %u refused\n", i);
            exit(1);
        }
}

static struct box random_box(uint32_t px_w, uint32_t px_h)
{
    struct box b;
    switch (next() % 16) {
    case 0: /* oversized, partly off-grid */
        b = (struct box){ between(-4000, 100), between(-4000, 100), between(0, 8000), between(0, 8000) };
        break;
    case 1: /* empty or negative extent */
        b = (struct box){ between(0, (int32_t)px_w), between(0, (int32_t)px_h), between(-50, 0), between(-50, 50) };
        break;
    case 2: /* 32-bit sum wraps: x + w < x */
        b = (struct box){ INT32_MAX - between(0, 64), between(-64, (int32_t)px_h), between(1, 256), between(1, 256) };
        break;
    case 3: /* far negative */
        b = (struct box){ INT32_MIN + between(0, 64), between(-64, (int32_t)px_h), INT32_MAX, between(1, 256) };
        break;
    default:
        b = (struct box){ between(-3 * TILE, (int32_t)px_w + TILE), between(-3 * TILE, (int32_t)px_h + TILE),
                          between(0, 5 * TILE), between(0, 5 * TILE) };
    }
    return b;
}

static int check_scenes(void)
{
    static uint8_t image[IMG_SIZE];
    int failures = 0;
    for (int scene = 0; scene < 100; scene++) {
        uint32_t tiles_x = (uint32_t)between(1, 160), tiles_y = (uint32_t)between(1, 120);
        while (tiles_x * tiles_y > MAX_TILES) tiles_y /= 2;
        uint32_t row_words = (tiles_x + 63) / 64;
        uint32_t density = (uint32_t)between(0, 4); /* 0 full, else 1 in 2^density */
        memset(map, 0, sizeof map);
        for (uint32_t ty = 0; ty < tiles_y; ty++)
            for (uint32_t tx = 0; tx < tiles_x; tx++)
                if (density == 0 || next() % (1u << density) == 0)
                    map[ty * row_words + tx / 64] |= 1ull << (tx % 64);
        /* row padding bits must be ignored */
        if (tiles_x % 64)
            for (uint32_t ty = 0; ty < tiles_y; ty++)
                map[ty * row_words + row_words - 1] |= ~0ull << (tiles_x % 64);
        uint32_t n = scene % 10 == 0 ? (uint32_t)between(0, 3) : (uint32_t)between(0, MAX_ITEMS);
        for (uint32_t i = 0; i < n; i++) items[i] = random_box(tiles_x * TILE, tiles_y * TILE);
        paint_items(n);
        uint32_t dense = 0;
        int want_budget = brute(tiles_x, tiles_y, n, &dense);
        int got = render_prepare(image, map, tiles_x, tiles_y);
        if (got != want_budget) {
            fprintf(stderr, "render_bench: scene %d: prepare %d, brute force %d\n", scene, got, want_budget);
            failures++;
            continue;
        }
        if (want_budget) continue;
        if (render_damage_count != dense ||
            memcmp(render_tiles_list, want_tiles, dense * sizeof want_tiles[0]) ||
            memcmp(render_offsets, want_offsets, (dense + 1) * sizeof want_offsets[0]) ||
            memcmp(render_refs, want_refs, want_offsets[dense] * sizeof want_refs[0])) {
            fprintf(stderr, "render_bench: scene %d (%ux%u tiles, %u items): bins differ\n",
                    scene, tiles_x, tiles_y, n);
            failures++;
        }
    }
    return failures;
}

static void bench(void)
{
    enum { W = 1920, H = 1080, TX = (W + TILE - 1) / TILE, TY = (H + TILE - 1) / TILE, N = 2000, REPS = 64 };
    static uint8_t image[IMG_SIZE];
    static uint32_t pixels[W * H];
    if (image_init_packed(image, pixels, W, H, IMG_FMT_BGRX, sizeof pixels) != 1) {
        fprintf(stderr, "render_bench: image init\n");
        exit(1);
    }
    for (uint32_t i = 0; i < N; i++)
        items[i] = (struct box){ between(-32, W), between(-32, H), between(8, 160), between(8, 64) };
    paint_items(N);
    uint32_t row_words = (TX + 63) / 64;
    memset(map, 0, sizeof map);
    for (uint32_t ty = 0; ty < TY; ty++)
        for (uint32_t tx = 0; tx < TX; tx++) map[ty * row_words + tx / 64] |= 1ull << (tx % 64);
    uint64_t best = ~0ull, best_brute = ~0ull;
    for (int r = 0; r < REPS; r++) {
        uint64_t t = __rdtsc();
        if (render_prepare(image, map, TX, TY)) { fprintf(stderr, "render_bench: budget\n"); exit(1); }
        t = __rdtsc() - t;
        if (t < best) best = t;
    }
    uint32_t refs = render_offsets[render_damage_count], dense;
    for (int r = 0; r < 4; r++) {
        uint64_t t = __rdtsc();
        brute(TX, TY, N, &dense);
        t = __rdtsc() - t;
        if (t < best_brute) best_brute = t;
    }
    uint64_t t = __rdtsc();
    if (render_frame(image, map, TX, TY)) { fprintf(stderr, "render_bench: frame budget\n"); exit(1); }
    t = __rdtsc() - t;
    printf("tile%d 1920x1080 %d items %u tiles %u refs: prepare %llu cycles (brute force %llu), frame %llu cycles\n",
           TILE, N, TX * TY, refs, (unsigned long long)best, (unsigned long long)best_brute,
           (unsigned long long)t);
}

enum { SCENE_PATHS = 1000, SEGS = 14 };
static struct pseg scene_segs[SCENE_PATHS][SEGS];
static struct pathrec scene_paths[SCENE_PATHS];
static struct gradient scene_grads[2];

/* a closed blob of four cubics, or a closed 3..12-gon */
static void scene_shape(int i, float cx, float cy, float r)
{
    struct pseg *s = scene_segs[i];
    uint32_t n = 0;
    if (i % 2) {
        static const float k = 0.5523f;
        float rx = r * (0.6f + (float)(next() % 80) / 100.0f), ry = r;
        s[n++] = (struct pseg){ 0, 0, { cx + rx, cy, 0, 0, 0, 0 } };
        s[n++] = (struct pseg){ 3, 0, { cx + rx, cy + k * ry, cx + k * rx, cy + ry, cx, cy + ry } };
        s[n++] = (struct pseg){ 3, 0, { cx - k * rx, cy + ry, cx - rx, cy + k * ry, cx - rx, cy } };
        s[n++] = (struct pseg){ 3, 0, { cx - rx, cy - k * ry, cx - k * rx, cy - ry, cx, cy - ry } };
        s[n++] = (struct pseg){ 3, 0, { cx + k * rx, cy - ry, cx + rx, cy - k * ry, cx + rx, cy } };
    } else {
        uint32_t m = 3 + (uint32_t)(next() % 10);
        for (uint32_t j = 0; j < m; j++)
            s[n++] = (struct pseg){ j ? 1u : 0u, 0,
                                    { cx + (float)between(-(int)r, (int)r), cy + (float)between(-(int)r, (int)r),
                                      0, 0, 0, 0 } };
    }
    s[n++] = (struct pseg){ 4, 0, { 0 } };
    scene_paths[i] = (struct pathrec){ s, n, 0 };
}

static void paint_scene(void)
{
    static const float dash[] = { 12, 6 };
    render_begin();
    paint_rect(0, 0, 1920, 1080, 0xFF202428u);
    for (int i = 0; i < SCENE_PATHS; i++) {
        if (i % 100 == 0) paint_push_layer(204);
        if (i % 20 == 0) {
            const struct clip_entry clip[2] = { { &scene_paths[(i + 7) % SCENE_PATHS], NULL, 0, 0 },
                                                { &scene_paths[(i + 13) % SCENE_PATHS], NULL, 1, 0 } };
            paint_push_clip(clip, i % 40 ? 1u : 2u);
        }
        struct bs paint = { 0, 0xC0000000u | (uint32_t)(i * 2654435761u >> 8), NULL, 0, 0, NULL };
        if (i % 5 == 1) paint = (struct bs){ 4 + (uint32_t)(i % 2), 0xFF000000u, &scene_grads[i % 2], 0, 0, NULL };
        if (i % 5 == 3) {
            struct style st = { 1.5f + (float)(i % 7), (uint32_t)(i % 3), (uint32_t)(i % 3), 4.0f, 0.25f,
                                i % 4 ? 0u : 2u, 0, 0, dash };
            paint_stroke(&scene_paths[i], NULL, &st, &paint);
        } else paint_fill(&scene_paths[i], NULL, (uint32_t)(i % 2), &paint);
        if (i % 20 == 19) paint_pop_clip();
        if (i % 100 == 99) paint_pop_layer();
    }
}

static void scene_bench(void)
{
    enum { W = 1920, H = 1080, TX = (W + TILE - 1) / TILE, TY = (H + TILE - 1) / TILE };
    static uint8_t image[IMG_SIZE];
    static uint32_t pixels[W * H];
    if (image_init_packed(image, pixels, W, H, IMG_FMT_BGRX, sizeof pixels) != 1) exit(1);
    static const struct stop stops[] = { { 0, 0xFF3060F0u }, { 0.5f, 0xC0F0C020u }, { 1, 0xFF20B070u } };
    for (int g = 0; g < 2; g++) {
        if (gradient_build(&scene_grads[g], stops, 3, 0)) { fprintf(stderr, "render_bench: gradient\n"); exit(1); }
        const float inv[6] = { 1, 0, 0, 1, 0, 0 };
        memcpy(scene_grads[g].inv, inv, sizeof inv);
        scene_grads[g].extend = 2;
        const float lin[6] = { 0, 0, 400, 300, 0, 0 }, rad[6] = { 960, 540, 0, 900, 500, 700 };
        memcpy(scene_grads[g].geom, g ? rad : lin, sizeof lin);
    }
    for (int i = 0; i < SCENE_PATHS; i++)
        scene_shape(i, (float)between(0, W), (float)between(0, H), (float)between(6, 64));
    uint32_t row_words = (TX + 63) / 64;
    memset(map, 0, sizeof map);
    for (uint32_t ty = 0; ty < TY; ty++)
        for (uint32_t tx = 0; tx < TX; tx++) map[ty * row_words + tx / 64] |= 1ull << (tx % 64);
    uint64_t best_paint = ~0ull, best_frame = ~0ull;
    for (int r = 0; r < 8; r++) {
        uint64_t t = __rdtsc();
        paint_scene();
        t = __rdtsc() - t;
        if (t < best_paint) best_paint = t;
        t = __rdtsc();
        if (render_prepare(image, map, TX, TY)) { fprintf(stderr, "render_bench: scene over the bin budget\n"); exit(1); }
        if (render_execute()) { fprintf(stderr, "render_bench: scene frame overflowed\n"); exit(1); }
        t = __rdtsc() - t;
        if (t < best_frame) best_frame = t;
    }
    printf("tile%d 1920x1080 %d-path scene (fills, strokes, gradients, clips, layers): paint %llu cycles, "
           "frame %llu cycles (sequential)\n", TILE, SCENE_PATHS, (unsigned long long)best_paint,
           (unsigned long long)best_frame);
}

static void video_bench(void)
{
    enum { W = 1920, H = 1080, TX = (W + TILE - 1) / TILE, TY = (H + TILE - 1) / TILE };
    static uint8_t image[IMG_SIZE], frame[IMG_SIZE];
    static uint32_t pixels[W * H], texels[W * H];
    static const char *names[3] = { "nearest", "bilinear", "area" };
    if (image_init_packed(image, pixels, W, H, IMG_FMT_BGRX, sizeof pixels) != 1 ||
        image_init_packed(frame, texels, W, H, IMG_FMT_BGRX, sizeof texels) != 1) exit(1);
    for (uint32_t i = 0; i < W * H; i++) texels[i] = (uint32_t)next();
    const float s = 0.479f, x0 = 500.25f, y0 = 262.5f;
    const int w = (int)(W * s), h = (int)(H * s);
    uint32_t row_words = (TX + 63) / 64;
    memset(map, 0, sizeof map);
    for (int ty = (int)y0 / TILE; ty <= ((int)y0 + h) / TILE; ty++)
        for (int tx = (int)x0 / TILE; tx <= ((int)x0 + w) / TILE; tx++)
            map[ty * row_words + tx / 64] |= 1ull << (tx % 64);
    for (uint32_t filter = 0; filter < 3; filter++) {
        uint64_t best = ~0ull;
        for (int r = 0; r < 6; r++) {
            render_begin();
            paint_rect(0, 0, W, H, 0xFF000000u);
            const struct image_draw d = { frame, { s, 0, 0, s, x0, y0 }, 0, 0, W, H, filter, 255 };
            if (!paint_image_ex(&d)) { fprintf(stderr, "render_bench: video paint\n"); exit(1); }
            uint64_t t = __rdtsc();
            if (render_prepare(image, map, TX, TY) || render_execute()) {
                fprintf(stderr, "render_bench: video frame failed\n");
                exit(1);
            }
            t = __rdtsc() - t;
            if (t < best) best = t;
        }
        printf("tile%d 1920x1080 BGRX frame at scale %.3f (%dx%d), %s: %llu cycles, %.1f per pixel\n", TILE,
               (double)s, w, h, names[filter], (unsigned long long)best, (double)best / ((double)w * h));
    }
}

int main(int argc, char **argv)
{
    if (render_init(1) != 0) { fprintf(stderr, "render_bench: render_init\n"); return 1; }
    int failures = check_scenes();
    if (failures) {
        fprintf(stderr, "render_bench: tile %d: %d scene(s) failed\n", TILE, failures);
        return 1;
    }
    if (argc > 1 && !strcmp(argv[1], "check")) return 0;
    bench();
    scene_bench();
    video_bench();
    return 0;
}
