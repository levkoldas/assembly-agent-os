/* glyph_cache_test.c - runtime/glyph_cache.o on the host.
 *
 * 1. Coverage masks for every glyph mapped from U+0021..U+024F and
 *    U+2500..U+257F of a TrueType fixture (Open Sans subset), a CFF fixture
 *    (Geist subset), the role sizes of the regular faces (Inter 13 px, IBM
 *    Plex Serif 16 px, Victor Mono at the 9-pixel cell scale, 16.5 px) and
 *    all twelve built-in faces of runtime/text_faces.o at 14, 17 and 30 px
 *    in each of the four horizontal subpixel bins are compared with
 *    HarfBuzz's hb-raster coverage for the same outline, scale and xbin / 4
 *    px x offset.  Each mask edge must match HarfBuzz's within one pixel
 *    (both are floor/ceil of flattened extremes, and the flatteners' chord
 *    points differ); over the union of both boxes per-pixel coverage may
 *    differ by at most 0.375 and the mean absolute difference over inked
 *    pixels must stay below 0.03.  Both sides are analytic area
 *    coverage (sparse strips here, hb-raster there), so the difference is
 *    curve flattening (1/8 px tolerance, 24.8 rounding) and the
 *    rasterizers' f32 arithmetic; measured maxima are about 0.12.
 * 2. text_faces: every FACE_ID resolves, the face table matches text_face,
 *    and text_fallback follows own face -> other families' same style in
 *    SANS, SERIF, MONO order -> FACE_COZETTE, against a C model over the
 *    faces' cmaps.
 * 3. Exact-key hits (size and xbin are part of the key), S3-FIFO eviction
 *    across many frames, frame pins (capacity pinned entries make the next
 *    admission fail), argument rejection and allocation failure.
 *
 * tlsf_alloc/tlsf_free are test doubles: they log calls and can fail. */
#include <hb.h>
#include <hb-raster.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern int font_init(const void *data, uint64_t size, void *face);
extern uint32_t font_glyph_index(const void *face, uint32_t codepoint);
extern void glyph_cache_init(void *strip_scratch, uint64_t bytes);
extern int glyph_cache_flush(void);
static uint8_t strip_scratch[4u << 20] __attribute__((aligned(16)));
extern uint8_t *glyph_cache_get(const void *face, uint32_t gid, uint32_t size, uint32_t xbin);
extern void glyph_cache_retire_frame(void);
extern int text_faces_init(void);
extern const void *text_face(uint32_t face_id);
extern const void *const *text_face_table(void);
extern uint32_t text_fallback(uint32_t face_id, uint32_t codepoint);

/* runtime/glyph_cache.inc and graphics.inc layouts */
enum { IMG_SIZE = 96, IMG_W = 4, IMG_H = 8 };
enum { GE_PIXELS = IMG_SIZE, GE_X = IMG_SIZE + 8, GE_Y = IMG_SIZE + 12,
       GE_BYTES = IMG_SIZE + 16 };
enum { GLYPH_CAPACITY = 16384, GLYPH_XBINS = 4, FONT_UPEM = 96, FACE_BYTES = 4096 };
/* lib/text/paragraph.inc */
enum { FACE_SLOTS = 12, FACE_COZETTE = 255 };

/* runtime/text_faces.asm embeds these files in FACE_ID order */
static const char *const face_file[FACE_SLOTS] = {
    "assets/fonts/inter-ui.otf", "assets/fonts/inter-ui-bold.otf",
    "assets/fonts/inter-ui-italic.otf", "assets/fonts/inter-ui-bold-italic.otf",
    "assets/fonts/ibm-plex-serif-regular.otf", "assets/fonts/ibm-plex-serif-bold.otf",
    "assets/fonts/ibm-plex-serif-italic.otf", "assets/fonts/ibm-plex-serif-bold-italic.otf",
    "assets/fonts/victor-mono-console.otf", "assets/fonts/victor-mono-console-bold.otf",
    "assets/fonts/victor-mono-console-italic.otf", "assets/fonts/victor-mono-console-bold-italic.otf",
};

static int failures;
#define CHECK(c, ...) do { if (!(c)) { fprintf(stderr, "glyph_cache_test: " __VA_ARGS__); \
    fputc('\n', stderr); failures++; } } while (0)

static long tlsf_live, tlsf_allocs;
static int tlsf_fail;
void *tlsf_alloc(uint64_t n)
{
    tlsf_allocs++;
    if (tlsf_fail || n == 0) return NULL;
    void *p = aligned_alloc(16, (n + 15) & ~(uint64_t)15);
    if (p) tlsf_live++;
    return p;
}
void tlsf_free(void *p)
{
    if (!p) return;
    tlsf_live--;
    free(p);
}

static uint32_t u32(const uint8_t *e, int off) { uint32_t v; memcpy(&v, e + off, 4); return v; }
static int32_t i32(const uint8_t *e, int off) { int32_t v; memcpy(&v, e + off, 4); return v; }

static uint8_t *load(const char *path, size_t *len)
{
    FILE *f = fopen(path, "rb");
    if (!f) { fprintf(stderr, "glyph_cache_test: cannot open %s\n", path); exit(1); }
    fseek(f, 0, SEEK_END);
    *len = (size_t)ftell(f);
    rewind(f);
    uint8_t *d = malloc(*len);
    if (!d || fread(d, 1, *len, f) != *len) { fprintf(stderr, "glyph_cache_test: read %s\n", path); exit(1); }
    fclose(f);
    return d;
}

/* ppem: pixels per em in 16.16 (the cache key size); the outline scale is
 * round(ppem / unitsPerEm).  face: a parsed record of path's bytes, or NULL
 * to parse path into the test's own record. */
static void compare_font(const char *path, const void *face, uint32_t ppem, uint32_t xbin)
{
    double px = ppem / 65536.0;
    /* Entries are keyed by face address and this test reuses one face
     * record for several fonts: start from an empty cache (the abandoned
     * masks are not counted as live). */
    glyph_cache_init(strip_scratch, sizeof strip_scratch);
    tlsf_live = 0;
    size_t len;
    uint8_t *data = load(path, &len);
    if (!face) {
        static uint8_t own[FACE_BYTES] __attribute__((aligned(16)));
        memset(own, 0, sizeof own);
        CHECK(font_init(data, len, own) == 0, "%s: font_init failed", path);
        face = own;
    }
    uint16_t upem;
    memcpy(&upem, (const uint8_t *)face + FONT_UPEM, 2);
    uint32_t scale = (uint32_t)((ppem + upem / 2) / upem);

    hb_blob_t *blob = hb_blob_create(( const char *)data, (unsigned)len, HB_MEMORY_MODE_READONLY, NULL, NULL);
    hb_face_t *hface = hb_face_create(blob, 0);
    hb_font_t *font = hb_font_create(hface);
    hb_font_set_scale(font, upem, upem);
    hb_raster_draw_t *draw = hb_raster_draw_create_or_fail();
    float k = (float)scale / 65536.0f;
    hb_raster_draw_set_transform(draw, k, 0, 0, k, xbin * 0.25f, 0);

    double worst = 0, sum = 0;
    long inked = 0, boxes = 0, exact = 0;
    for (uint32_t cp = 0x21; cp < 0x2580; cp++) {
        if (cp == 0x250) cp = 0x2500;
        uint32_t gid = font_glyph_index(face, cp);
        hb_codepoint_t hgid = 0;
        hb_font_get_nominal_glyph(font, cp, &hgid);
        CHECK(gid == hgid, "%s U+%04X: gid %u, HarfBuzz %u", path, cp, gid, hgid);
        if (!gid) continue;
        glyph_cache_retire_frame();
        uint8_t *e = glyph_cache_get(face, gid, ppem, xbin);
        CHECK(e != NULL, "%s U+%04X: no cache entry", path, cp);
        CHECK(glyph_cache_flush() == 0, "%s U+%04X: raster failed", path, cp);
        if (!e) continue;
        hb_raster_draw_glyph(draw, font, gid);
        hb_raster_image_t *im = hb_raster_draw_render(draw);
        hb_raster_extents_t ex;
        hb_raster_image_get_extents(im, &ex);
        const uint8_t *rb = hb_raster_image_get_buffer(im);
        uint32_t w = u32(e, IMG_W), h = u32(e, IMG_H);
        if (u32(e, GE_BYTES)) {
            /* Device boxes, y down: hb rows are bottom-up with y_origin at
             * the bottom edge.  Both boxes are floor/ceil of the flattened
             * outline's extremes, and the two flatteners place their chord
             * points differently, so an extreme within flattening distance
             * of a pixel boundary may round one pixel apart: each edge may
             * differ by one pixel, the extra row/column is compared as zero
             * coverage on the other side (the per-pixel bound applies). */
            int gx0 = i32(e, GE_X), gy0 = i32(e, GE_Y);
            int hx0 = ex.x_origin, hy0 = -(ex.y_origin + (int)ex.height);
            int gx1 = gx0 + (int)w, gy1 = gy0 + (int)h;
            int hx1 = hx0 + (int)ex.width, hy1 = hy0 + (int)ex.height;
            CHECK(abs(gx0 - hx0) <= 1 && abs(gy0 - hy0) <= 1 && abs(gx1 - hx1) <= 1 && abs(gy1 - hy1) <= 1,
                  "%s U+%04X %.2fpx bin %u: mask %ux%u at %d,%d; HarfBuzz %ux%u at %d,%d", path, cp, px, xbin,
                  w, h, gx0, gy0, ex.width, ex.height, hx0, hy0);
            boxes++;
            exact += gx0 == hx0 && gy0 == hy0 && gx1 == hx1 && gy1 == hy1;
            uint8_t *mask;
            memcpy(&mask, e + GE_PIXELS, sizeof mask);
            int ux0 = gx0 < hx0 ? gx0 : hx0, uy0 = gy0 < hy0 ? gy0 : hy0;
            int ux1 = gx1 > hx1 ? gx1 : hx1, uy1 = gy1 > hy1 ? gy1 : hy1;
            for (int y = uy0; y < uy1; y++)
                for (int x = ux0; x < ux1; x++) {
                    double a = x >= gx0 && x < gx1 && y >= gy0 && y < gy1
                                   ? mask[(y - gy0) * (int)w + (x - gx0)] / 255.0 : 0;
                    double r = x >= hx0 && x < hx1 && y >= hy0 && y < hy1
                                   ? rb[(hy1 - 1 - y) * (int)ex.stride + (x - hx0)] / 255.0 : 0;
                    if (a == 0 && r == 0) continue;
                    double d = a > r ? a - r : r - a;
                    if (d > worst) worst = d;
                    sum += d;
                    inked++;
                }
        } else {
            CHECK(ex.width == 0 || ex.height == 0, "%s U+%04X: empty mask, HarfBuzz %ux%u",
                  path, cp, ex.width, ex.height);
        }
        hb_raster_draw_recycle_image(draw, im);
    }
    double mean = inked ? sum / inked : 1;
    CHECK(worst <= 0.375, "%s %.2fpx bin %u: max coverage difference %.3f", path, px, xbin, worst);
    CHECK(mean <= 0.03, "%s %.2fpx bin %u: mean coverage difference %.4f", path, px, xbin, mean);
    printf("%s %.2fpx bin %u: %ld inked pixels, max %.3f, mean %.4f, %ld of %ld boxes exact\n", path, px,
           xbin, inked, worst, mean, exact, boxes);
    hb_raster_draw_destroy(draw);
    hb_font_destroy(font);
    hb_face_destroy(hface);
    hb_blob_destroy(blob);
}

/* text_faces: records, table, and the fallback chain against a C model */
static void face_checks(void)
{
    const void *const *table = text_face_table();
    for (uint32_t id = 0; id < FACE_SLOTS; id++) {
        CHECK(text_face(id) != NULL && table[id] == text_face(id), "FACE_ID %u: record/table mismatch", id);
        size_t len;
        uint8_t *data = load(face_file[id], &len);
        static uint8_t own[FACE_BYTES] __attribute__((aligned(16)));
        memset(own, 0, sizeof own);
        CHECK(font_init(data, len, own) == 0, "%s: font_init failed", face_file[id]);
        /* the embedded bytes are this file: same cmap over the BMP */
        for (uint32_t cp = 0x20; cp < 0x10000; cp++)
            if (font_glyph_index(text_face(id), cp) != font_glyph_index(own, cp)) {
                CHECK(0, "FACE_ID %u is not %s (U+%04X)", id, face_file[id], cp);
                break;
            }
        free(data);
    }
    CHECK(text_face(FACE_COZETTE) == NULL && text_face(FACE_SLOTS) == NULL, "text_face out of range");
    static const uint32_t probe[] = { 'A', 0xE9, 0x2192, 0x2500, 0x2588, 0x3B1, 0x416, 0x5D0, 0x627,
                                      0x4E00, 0x1F600, 0xFB01, 0x2116, 0x2423 };
    long cozette = 0, other = 0;
    for (uint32_t id = 0; id < FACE_SLOTS; id++)
        for (size_t i = 0; i < sizeof probe / sizeof probe[0]; i++) {
            uint32_t cp = probe[i], style = id & 3, want = FACE_COZETTE;
            if (font_glyph_index(text_face(id), cp)) want = id;
            for (uint32_t fam = 0; fam < 3 && want == FACE_COZETTE; fam++)
                if (fam != id >> 2 && font_glyph_index(text_face(fam * 4 + style), cp)) want = fam * 4 + style;
            uint32_t got = text_fallback(id, cp);
            CHECK(got == want, "text_fallback(%u, U+%04X) = %u, want %u", id, cp, got, want);
            cozette += want == FACE_COZETTE;
            other += want != FACE_COZETTE && want != id;
        }
    CHECK(cozette > 0 && other > 0, "fallback probes exercise neither another family (%ld) nor Cozette (%ld)",
          other, cozette);
    CHECK(text_fallback(FACE_COZETTE, 'A') == FACE_COZETTE, "text_fallback(FACE_COZETTE)");
    printf("text_faces: %d faces, fallback %ld other-family and %ld Cozette resolutions\n", FACE_SLOTS, other,
           cozette);
}

static void policy_checks(void)
{
    const void *face = text_face(0);
    /* '.' keeps capacity-many pinned masks inside the byte budget */
    uint32_t gid = font_glyph_index(face, '.');

    glyph_cache_retire_frame();
    uint8_t *a = glyph_cache_get(face, gid, 13 << 16, 0);
    CHECK(a && glyph_cache_get(face, gid, 13 << 16, 0) == a, "repeated lookup returned another entry");
    /* every bin is its own entry, shifted a quarter pixel each */
    uint8_t *bin[GLYPH_XBINS];
    for (uint32_t b = 0; b < GLYPH_XBINS; b++) {
        bin[b] = glyph_cache_get(face, gid, 13 << 16, b);
        CHECK(bin[b] != NULL, "bin %u: no entry", b);
        for (uint32_t c = 0; c < b; c++) CHECK(bin[c] != bin[b], "bins %u and %u share an entry", c, b);
    }
    CHECK(bin[0] == a, "bin 0 is not the xbin 0 entry");
    CHECK(glyph_cache_get(face, gid, 13 << 16, GLYPH_XBINS) == NULL, "xbin %d accepted", GLYPH_XBINS);
    CHECK(glyph_cache_get(face, 0x10000, 13 << 16, 0) == NULL, "gid 65536 accepted");
    CHECK(glyph_cache_get(face, gid, 14 << 16, 0) != a, "size is not part of the key");

    /* every capacity slot pinned in one frame: the next admission fails
     * (sizes from 1 px/em up: a size that scales to 0 is unusable) */
    glyph_cache_init(strip_scratch, sizeof strip_scratch);
    tlsf_live = 0;
    glyph_cache_retire_frame();
    int pinned = 0;
    for (uint32_t s = 0; s < GLYPH_CAPACITY; s++)
        pinned += glyph_cache_get(face, gid, (1u << 16) + s, 0) != NULL;
    CHECK(pinned == GLYPH_CAPACITY, "pinned %d of %d", pinned, GLYPH_CAPACITY);
    CHECK(glyph_cache_get(face, gid, (1u << 16) + GLYPH_CAPACITY, 0) == NULL,
          "admission succeeded with every entry pinned");
    /* a pinned entry stays resident while others churn; every key maps to
     * its own entry (distinct within a frame, stable on re-lookup) whose
     * mask matches the one first built for that key */
    uint8_t *keep = glyph_cache_get(face, gid, 1u << 16, 0);
    static uint32_t width_of[3000], height_of[3000];
    for (int f = 0; f < 200; f++) {
        glyph_cache_retire_frame();
        CHECK(glyph_cache_get(face, gid, 1u << 16, 0) == keep, "frame %d: reused entry moved", f);
        uint8_t *seen[48];
        for (uint32_t k = 0; k < 48; k++) {
            uint32_t i = (uint32_t)((f * 37 + k * 101) % 3000), s = (2000 + i) << 6;
            uint8_t *e = glyph_cache_get(face, gid, s, i & 3);
            seen[k] = e;
            CHECK(e != NULL, "frame %d key %u: missing entry", f, s);
            if (!e) continue;
            if (!width_of[i]) { width_of[i] = u32(e, IMG_W); height_of[i] = u32(e, IMG_H); }
            CHECK(u32(e, IMG_W) == width_of[i] && u32(e, IMG_H) == height_of[i],
                  "frame %d key %u: mask of another key", f, s);
            for (uint32_t j = 0; j < k; j++)
                CHECK(seen[j] != e, "frame %d key %u shares an entry", f, s);
        }
        for (uint32_t k = 0; k < 48; k++) {
            uint32_t i = (uint32_t)((f * 37 + k * 101) % 3000), s = (2000 + i) << 6;
            CHECK(glyph_cache_get(face, gid, s, i & 3) == seen[k], "frame %d key %u moved", f, s);
        }
    }
    CHECK(tlsf_live <= GLYPH_CAPACITY, "%ld live masks exceed capacity", tlsf_live);
    glyph_cache_retire_frame();
    tlsf_fail = 1;
    CHECK(glyph_cache_get(face, gid, 99991 << 4, 1) == NULL, "admission succeeded without memory");
    tlsf_fail = 0;
}

int main(void)
{
    CHECK(text_faces_init() == 0, "text_faces_init rejected the built-in faces");
    face_checks();
    compare_font("assets/fonts/open-sans-latin.ttf", NULL, 12 << 16, 0);
    compare_font("assets/fonts/open-sans-latin.ttf", NULL, 24 << 16, 0);
    compare_font("assets/fonts/geist-cff.otf", NULL, 12 << 16, 0);
    compare_font("assets/fonts/geist-cff.otf", NULL, 24 << 16, 0);
    /* production roles (runtime/render.asm): Inter labels at 13 px/em, Plex
     * Serif prose at 16 px/em, Victor Mono at 9 px per 600-unit advance
     * (size = cell scale * unitsPerEm 1100) */
    compare_font(face_file[0], text_face(0), 13 << 16, 0);
    compare_font(face_file[4], text_face(4), 16 << 16, 0);
    compare_font(face_file[8], text_face(8), ((9u << 16) + 300) / 600 * 1100, 0);
    /* every built-in face at the notebook sizes, every subpixel bin */
    static const uint32_t px[] = { 14, 17, 30 };
    for (uint32_t id = 0; id < FACE_SLOTS; id++)
        for (size_t p = 0; p < sizeof px / sizeof px[0]; p++)
            for (uint32_t b = 0; b < GLYPH_XBINS; b++)
                compare_font(face_file[id], text_face(id), px[p] << 16, b);
    glyph_cache_init(strip_scratch, sizeof strip_scratch);
    tlsf_live = 0;
    policy_checks();
    if (failures) {
        fprintf(stderr, "glyph_cache_test: %d failure(s)\n", failures);
        return 1;
    }
    return 0;
}
