/* shape_render_test.c - production text paths against HarfBuzz.
 *
 * Runs the guest objects (runtime/render.o, runtime/glyph_cache.o, the
 * OpenType face reader, layout engine and shaper) on the host, with the
 * built-in faces embedded in runtime/text_faces.o (render.o's roles use the
 * regular face of each family), and compares:
 *   1. shape_text output for each role's face with hb_shape (glyph ids,
 *      clusters, advances, offsets), including Inter's kerning and contextual
 *      alternates and IBM Plex Serif's fi/ffl ligatures;
 *   2. the role records (runtime/render.asm RENDER_* sizes and baselines):
 *      every printable ASCII glyph of Victor Mono has one spacing advance,
 *      every glyph of the monospace subset outside the documented box/block
 *      range keeps its ink inside the 18-px monospace line, and Inter and
 *      Plex Serif Latin ink stays inside the label box and the 20-px prose
 *      line;
 *   3. the pixels of paint_utf8_label (sans and serif roles: a one-line
 *      lib/text/paragraph layout) + render_frame with a reference of
 *      hb-raster coverage (HarfBuzz's own glyph rasterizer, the library behind
 *      hb-view's raster output) at the origins of the same paragraph layout,
 *      whose pen positions equal HarfBuzz's to 1/64 px, with the baseline
 *      ROLE_BASELINE below the label top, and again for the repeated label
 *      (no TLSF allocation: the layout is frame-arena, the scratch the
 *      renderer's reused label buffer, masks hit the glyph cache);
 *   4. monospace text laid out by lib/text/paragraph (one Victor Mono run:
 *      ASCII with calt sequences, Latin-1, Greek, Cyrillic, a combining mark
 *      and box drawing): the LAYOUT glyph ids equal hb_shape's and its pen
 *      positions equal HarfBuzz's to 1/64 px, and the pixels of
 *      paint_glyph_run equal hb-raster glyphs at the LAYOUT origins under the
 *      same quarter-pixel rule, with and without a clip rect (a clipped line
 *      leaves no ink outside it);
 *   5. the Cozette fallback for a scalar the faces lack, in a label and in a
 *      monospace paragraph line (U+4E00, East Asian Wide);
 *   6. glyph storage exhaustion failing the frame (render_overflow).
 *
 * Tolerance for (3) and (4): the guest rasterizer samples four rows per
 * pixel with exact horizontal span overlap and flattens curves within 1/8
 * pixel.  A pixel's coverage can therefore differ from exact area coverage
 * by at most 1/8 per crossing edge from row sampling (two edges per pixel at
 * these sizes) plus 1/8 from curve flattening: |delta| <= 0.375.  Mean
 * absolute error over the inked pixels must stay below 0.03 (only edge
 * pixels differ).
 *
 * tlsf_alloc/tlsf_free are test doubles (the runtime allocator is not linked
 * on the host); they log calls and can be told to fail. */
#include <hb.h>
#include <hb-raster.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* guest interfaces (System V) */
extern int render_init(uint32_t participants);
extern void render_begin(void);
extern int paint_utf8_label(int x, int top, const void *utf8, uint32_t argb, uint64_t len, uint32_t role);
extern int paint_glyph_run(const void *layout, uint32_t line, int x, int y, void *const *faces);
extern void paint_clip_set(int x0, int y0, int x1, int y1);
extern void paint_clip_clear(void);
extern void *const *text_face_table(void);
extern int render_frame(void *image, void *map, uint32_t tiles_x, uint32_t tiles_y);
extern int image_init_packed(void *image, void *base, uint32_t w, uint32_t h, uint32_t fmt,
                             uint64_t bytes);
extern int shape_text(void *work, const void *face, const void *utf8, uint64_t len,
                      uint64_t flags, void *out, uint64_t capacity);
extern uint32_t font_glyph_index(const void *face, uint32_t codepoint);
extern int32_t font_advance(const void *face, uint32_t gid);
struct role { const void *face; uint32_t face_id, baseline, ppem, pad; };  /* ROLE_SIZE 24 */
extern struct role render_roles[3];

/* layouts mirrored from graphics.inc / shape.inc */
enum { IMG_SIZE = 96, IMG_FMT_BGRX = 2 };
enum { TEXT_ROLE_SANS = 0, TEXT_ROLE_SERIF = 1, TEXT_ROLE_MONO = 2 };
enum { SANS_PX = 13, SANS_BASELINE = 13, SERIF_PX = 16, SERIF_BASELINE = 16, SERIF_LINE = 20,
       MONO_PX = 14, MONO_BASELINE = 14, MONO_LINE = 18 };
struct shaped { uint32_t gid, cluster; int32_t xa, ya, xo, yo; };

/* lib/text/paragraph.inc */
enum { FACE_COZETTE = 255, PARA_GF_BITMAP = 1 };
static const uint32_t role_px[3] = { SANS_PX, SERIF_PX, MONO_PX };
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
_Static_assert(sizeof(para_in) == 72 && sizeof(lay_line) == 52 && sizeof(lay_glyph) == 24, "PARA");
extern int para_layout(const para_in *in, void *work, uint64_t bytes);
extern uint64_t para_work_bytes(uint64_t len);
extern uint64_t para_layout_bytes(uint64_t len, uint64_t nruns);

static const char *const role_file[3] = {
    "assets/fonts/inter-ui.otf",
    "assets/fonts/ibm-plex-serif-regular.otf",
    "assets/fonts/victor-mono-console.otf",
};
static const char *const role_name[3] = { "sans (Inter)", "serif (IBM Plex Serif)", "mono (Victor Mono)" };

static int failures;
#define CHECK(c, ...) do { if (!(c)) { fprintf(stderr, "shape_render_test: " __VA_ARGS__); \
    fputc('\n', stderr); failures++; } } while (0)

/* ---- TLSF test double ---- */
static long tlsf_live, tlsf_calls;
static int tlsf_fail;
void *tlsf_alloc(uint64_t n)
{
    tlsf_calls++;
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

/* ---- helpers ---- */
static double srgb_to_linear(unsigned v)
{
    double c = v / 255.0;
    return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4);
}

#define W 512
#define H 48
static uint32_t pixels[W * H];
static uint8_t image[IMG_SIZE];
static double ref[W * H];

static void clear_image(void)
{
    for (int i = 0; i < W * H; i++) pixels[i] = 0xFF000000u;
    memset(ref, 0, sizeof ref);
}

static int frame(void)
{
    /* one 64-bit damage word per tile row: W/32 = 16 tiles, two rows */
    uint64_t map[2] = { 0xFFFF, 0xFFFF };
    return render_frame(image, map, W / 32, (H + 31) / 32);
}

static hb_font_t *hb_role_font(int role)
{
    hb_blob_t *blob = hb_blob_create_from_file_or_fail(role_file[role]);
    if (!blob) { fprintf(stderr, "shape_render_test: cannot read %s\n", role_file[role]); exit(1); }
    hb_face_t *face = hb_face_create(blob, 0);
    unsigned upem = hb_face_get_upem(face);
    hb_font_t *font = hb_font_create(face);
    hb_font_set_scale(font, (int)upem, (int)upem);
    hb_face_destroy(face);
    hb_blob_destroy(blob);
    return font;
}

static unsigned hb_shape_text(hb_font_t *font, const char *s, struct shaped *out, unsigned cap)
{
    hb_buffer_t *b = hb_buffer_create();
    hb_buffer_add_utf8(b, s, -1, 0, -1);
    hb_buffer_guess_segment_properties(b);
    hb_shape(font, b, NULL, 0);
    unsigned n;
    hb_glyph_info_t *gi = hb_buffer_get_glyph_infos(b, &n);
    hb_glyph_position_t *gp = hb_buffer_get_glyph_positions(b, &n);
    if (n > cap) n = cap;
    for (unsigned i = 0; i < n; i++)
        out[i] = (struct shaped){ gi[i].codepoint, gi[i].cluster, gp[i].x_advance,
                                  gp[i].y_advance, gp[i].x_offset, gp[i].y_offset };
    hb_buffer_destroy(b);
    return n;
}

/* Composite one hb-raster glyph with its origin at (ox, oy) into ref,
 * limited to the half-open clip {x0, x1, y0, y1}. */
static void reference_glyph(hb_raster_draw_t *d, hb_font_t *font, unsigned gid, int ox, int oy,
                            const int clip[4])
{
    hb_raster_draw_glyph(d, font, gid);
    hb_raster_image_t *im = hb_raster_draw_render(d);
    hb_raster_extents_t e;
    hb_raster_image_get_extents(im, &e);
    const uint8_t *buf = hb_raster_image_get_buffer(im);
    for (unsigned r = 0; r < e.height; r++)
        for (unsigned c = 0; c < e.width; c++) {
            int dx = ox + e.x_origin + (int)c;
            int dy = oy - e.y_origin - (int)r - 1;  /* rows are bottom-up */
            if (dx < clip[0] || dx >= clip[1] || dy < clip[2] || dy >= clip[3]) continue;
            double a = buf[r * e.stride + c] / 255.0;
            ref[dy * W + dx] += a * (1.0 - ref[dy * W + dx]);
        }
    hb_raster_draw_recycle_image(d, im);
}

static hb_raster_draw_t *raster_at(uint32_t scale)
{
    hb_raster_draw_t *d = hb_raster_draw_create_or_fail();
    float px = (float)scale / 65536.0f;
    hb_raster_draw_set_transform(d, px, 0, 0, px, 0, 0);
    return d;
}

/* One left-aligned paragraph in the role's regular face and size (opaque
 * white) wide enough for one line; Cozette strike metrics as
 * graphics.inc COZETTE_*. */
static uint8_t *role_layout(int role, const char *s)
{
    uint32_t len = (uint32_t)strlen(s);
    static prun run;
    run = (prun){ len, (uint8_t)(role * 4), { 0 }, role_px[role] << 16, 0xFFFFFFFFu, 0 };
    uint64_t cap = para_layout_bytes(len, 1), wb = para_work_bytes(len);
    uint8_t *layout = aligned_alloc(16, (cap + 15) & ~15ull);
    void *work = aligned_alloc(16, (wb + 15) & ~15ull);
    para_in in = { s, len, 1, &run, text_face_table(), 4000 * 64, 0, 0, 6 * 64, 10 * 64, 3 * 64,
                   layout, (uint32_t)cap, 0 };
    int r = para_layout(&in, work, wb);
    free(work);
    if (r != 0) { fprintf(stderr, "shape_render_test: para_layout failed (%d)\n", r); exit(1); }
    return layout;
}

/* 16.16 pixels per font unit of a role, as the glyph cache derives it */
static uint32_t role_scale(hb_font_t *font, int role)
{
    unsigned upem = hb_face_get_upem(hb_font_get_face(font));
    return (uint32_t)((((uint64_t)role_px[role] << 16) + upem / 2) / upem);
}

/* The LAYOUT's single line equals HarfBuzz: same glyph ids in order, every
 * glyph's 26.6 pen + x offset within 1/64 px of HarfBuzz's. */
static void check_layout(hb_font_t *font, int role, const uint8_t *layout, const char *s)
{
    const lay_hdr *h = (const lay_hdr *)layout;
    const lay_glyph *gl = (const lay_glyph *)(layout + h->glyphs);
    struct shaped want[256];
    unsigned n = hb_shape_text(font, s, want, 256);
    CHECK(h->nlines == 1, "%s layout: %u lines, want 1", role_name[role], h->nlines);
    CHECK(h->nglyphs == n, "%s layout: %u glyphs, HarfBuzz %u", role_name[role], h->nglyphs, n);
    if (h->nglyphs != n) return;
    double k = (double)role_px[role] * 64.0 / hb_face_get_upem(hb_font_get_face(font));
    int64_t pen = 0;
    for (unsigned i = 0; i < n; i++) {
        CHECK(gl[i].face == role * 4 && gl[i].gid == want[i].gid,
              "%s glyph %u: face %u gid %u, HarfBuzz gid %u", role_name[role], i, gl[i].face, gl[i].gid,
              want[i].gid);
        double x = (pen + want[i].xo) * k;
        CHECK(fabs(gl[i].x - x) <= 1.0, "%s glyph %u: x %d/64 px, HarfBuzz %.2f/64", role_name[role], i,
              gl[i].x, x);
        pen += want[i].xa;
    }
}

/* Reference glyph run: hb-raster masks at the LAYOUT origins rounded as
 * paint_glyph_run does (26.6 pen to quarter pixels: whole pixel + outline
 * x offset; baseline to whole pixels), limited to clip. */
static void reference_layout(hb_font_t *font, int role, const uint8_t *layout, int x, int y,
                             const int clip[4])
{
    const lay_hdr *h = (const lay_hdr *)layout;
    const lay_line *ln = (const lay_line *)(layout + h->lines);
    const lay_glyph *gl = (const lay_glyph *)(layout + h->glyphs);
    uint32_t scale = role_scale(font, role);
    float k = (float)scale / 65536.0f;
    hb_raster_draw_t *d = raster_at(scale);
    for (uint32_t l = 0; l < h->nlines; l++)
        for (uint32_t g = ln[l].glyph; g < ln[l].glyph + ln[l].nglyphs; g++) {
            const lay_glyph *q = &gl[g];
            CHECK(q->face != FACE_COZETTE && !(q->flags & PARA_GF_BITMAP), "%s glyph %u fell back",
                  role_name[role], g);
            int32_t quarter = (x * 64 + q->x + 8) >> 4;
            hb_raster_draw_set_transform(d, k, 0, 0, k, (float)(quarter & 3) * 0.25f, 0);
            reference_glyph(d, font, q->gid, quarter >> 2, (y * 64 + q->y + 32) >> 6, clip);
        }
    hb_raster_draw_destroy(d);
}

static void compare_pixels(const char *what)
{
    double max = 0, sum = 0;
    int count = 0, worst = -1;
    for (int i = 0; i < W * H; i++) {
        double got = srgb_to_linear(pixels[i] & 0xFF);
        if (got == 0 && ref[i] == 0) continue;
        double d = fabs(got - ref[i]);
        if (d > max) { max = d; worst = i; }
        sum += d;
        count++;
    }
    double mean = count ? sum / count : 1;
    CHECK(count > 0, "%s: no ink", what);
    CHECK(max <= 0.375, "%s: max coverage error %.3f at (%d,%d)", what, max,
          worst % W, worst / W);
    CHECK(mean <= 0.03, "%s: mean coverage error %.4f over %d pixels", what, mean, count);
    printf("%s: %d inked pixels, max error %.3f, mean error %.4f\n", what, count, max, mean);
}

static uint8_t shape_work[1 << 20] __attribute__((aligned(16)));

static void check_shaping(int role, hb_font_t *font, const char *s, int expect_ligature)
{
    struct shaped want[256], got[256];
    unsigned n = hb_shape_text(font, s, want, 256);
    int m = shape_text(shape_work, render_roles[role].face, s, strlen(s), 0, got, 256);
    CHECK(m == (int)n, "%s '%s': %d glyphs, HarfBuzz %u", role_name[role], s, m, n);
    if (m != (int)n) return;
    for (unsigned i = 0; i < n; i++)
        CHECK(!memcmp(&got[i], &want[i], sizeof got[i]),
              "%s '%s' glyph %u: gid %u cl %u adv %d off %d,%d; HarfBuzz gid %u cl %u adv %d off %d,%d",
              role_name[role], s, i, got[i].gid, got[i].cluster, got[i].xa, got[i].xo, got[i].yo,
              want[i].gid, want[i].cluster, want[i].xa, want[i].xo, want[i].yo);
    if (expect_ligature)
        CHECK(n < strlen(s), "%s '%s': no ligature formed (%u glyphs)", role_name[role], s, n);
}

/* Ink extents (y up, font units) of the glyph of every scalar in [lo, hi]
 * the face maps, skipping [skip_lo, skip_hi]. */
static void ink_range(hb_font_t *font, uint32_t lo, uint32_t hi, uint32_t skip_lo, uint32_t skip_hi,
                      int *ymin, int *ymax)
{
    *ymin = 0, *ymax = 0;
    for (uint32_t cp = lo; cp <= hi; cp++) {
        hb_codepoint_t gid;
        hb_glyph_extents_t e;
        if (cp >= skip_lo && cp <= skip_hi) continue;
        if (!hb_font_get_nominal_glyph(font, cp, &gid) || !hb_font_get_glyph_extents(font, gid, &e)) continue;
        if (e.y_bearing > *ymax) *ymax = e.y_bearing;
        if (e.y_bearing + e.height < *ymin) *ymin = e.y_bearing + e.height;
    }
}

static void check_metrics(hb_font_t *const font[3])
{
    for (int r = 0; r < 3; r++)
        CHECK(render_roles[r].face != NULL, "%s: no face", role_name[r]);
    /* faces, sizes and baselines (runtime/render.asm RENDER_* constants) */
    for (int r = 0; r < 3; r++) {
        CHECK(render_roles[r].face_id == (uint32_t)r * 4, "%s face id %u", role_name[r], render_roles[r].face_id);
        CHECK(render_roles[r].ppem == role_px[r] << 16, "%s size %u", role_name[r], render_roles[r].ppem);
    }
    CHECK(render_roles[TEXT_ROLE_SANS].baseline == SANS_BASELINE, "sans baseline");
    CHECK(render_roles[TEXT_ROLE_SERIF].baseline == SERIF_BASELINE, "serif baseline");
    CHECK(render_roles[TEXT_ROLE_MONO].baseline == MONO_BASELINE, "mono baseline");

    /* monospace: every printable ASCII glyph has the spacing advance */
    const struct role *mono = &render_roles[TEXT_ROLE_MONO];
    int32_t adv = font_advance(mono->face, font_glyph_index(mono->face, ' '));
    for (uint32_t c = '!'; c <= '~'; c++)
        CHECK(font_advance(mono->face, font_glyph_index(mono->face, c)) == adv,
              "monospace '%c' advance differs from the space", (int)c);
    /* every monospace glyph except stacked-diacritic capitals and box/block/
     * geometric shapes (designed to bleed into the line gap) fits the line */
    double k = role_scale(font[TEXT_ROLE_MONO], TEXT_ROLE_MONO) / 65536.0;
    int lo, hi;
    ink_range(font[TEXT_ROLE_MONO], 0x21, 0x24FF, 0x1D5, 0x1DC, &lo, &hi);
    printf("monospace ink %d..%d units = %.2f..%.2f px (line: -%d..%d)\n", lo, hi, lo * k, hi * k,
           MONO_LINE - MONO_BASELINE, MONO_BASELINE);
    CHECK(hi * k <= MONO_BASELINE && -lo * k <= MONO_LINE - MONO_BASELINE,
          "monospace ink %d..%d units leaves the %d-px line", lo, hi, MONO_LINE);
    /* Inter Latin ink inside the label box above the 16-px label row */
    k = role_scale(font[TEXT_ROLE_SANS], TEXT_ROLE_SANS) / 65536.0;
    ink_range(font[TEXT_ROLE_SANS], 0x21, 0x17F, 1, 0, &lo, &hi);
    printf("label ink %d..%d units = %.2f..%.2f px (baseline %d)\n", lo, hi, lo * k, hi * k, SANS_BASELINE);
    CHECK(hi * k <= SANS_BASELINE + 0.05 && -lo * k <= 16 - SANS_BASELINE + 0.5,
          "label ink %d..%d units leaves the label box", lo, hi);
    /* Plex Serif Latin ink inside the prose line */
    k = role_scale(font[TEXT_ROLE_SERIF], TEXT_ROLE_SERIF) / 65536.0;
    ink_range(font[TEXT_ROLE_SERIF], 0x21, 0x17F, 1, 0, &lo, &hi);
    printf("prose ink %d..%d units = %.2f..%.2f px (line: -%d..%d)\n", lo, hi, lo * k, hi * k,
           SERIF_LINE - SERIF_BASELINE, SERIF_BASELINE);
    CHECK(hi * k <= SERIF_BASELINE && -lo * k <= SERIF_LINE - SERIF_BASELINE,
          "prose ink %d..%d units leaves the %d-px line", lo, hi, SERIF_LINE);
}

int main(void)
{
    CHECK(image_init_packed(image, pixels, W, H, IMG_FMT_BGRX, sizeof pixels) == 1, "image init");
    CHECK(render_init(1) == 0, "render_init rejected the built-in faces");
    hb_font_t *font[3];
    for (int r = 0; r < 3; r++) font[r] = hb_role_font(r);

    /* 1. shaping equals HarfBuzz: kerning, contextual alternates, ligatures */
    check_shaping(TEXT_ROLE_SANS, font[0], "Commands \xC2\xB7 Ctrl+P", 0);
    check_shaping(TEXT_ROLE_SANS, font[0], "AV To Wa \xC3\xA9 e\xCC\x81 a\xCC\x88\xCC\xA3 1/2 -> 12:30", 0);
    check_shaping(TEXT_ROLE_SANS, font[0], "Scratch editor  Documents  Connections  Devices", 0);
    check_shaping(TEXT_ROLE_SERIF, font[1], "office fifty ffl", 1);
    check_shaping(TEXT_ROLE_SERIF, font[1], "The quick brown fox \xE2\x80\x94 \xC3\xA9t\xC3\xA9 na\xC3\xAFve", 0);
    check_shaping(TEXT_ROLE_MONO, font[2], "a -> b => c != d <= e >= f :: g", 0);

    /* 2. role records: sizes, baselines and ink bands */
    check_metrics(font);

    /* 3. label pixels against the HarfBuzz reference, per proportional role */
    static const char *const label[2] = {
        "Commands \xC2\xB7 Ctrl+P  AV Wa \xC3\xA9 Scratch editor",
        "office fifty ffl \xE2\x80\x94 The quick brown fox \xC3\xA9",
    };
    static const int whole[4] = { 0, W, 0, H };
    int label_y[2];
    for (int r = TEXT_ROLE_SANS; r <= TEXT_ROLE_SERIF; r++) {
        char what[64];
        uint8_t *lay = role_layout(r, label[r]);
        check_layout(font[r], r, lay, label[r]);
        const lay_line *ln = (const lay_line *)(lay + ((const lay_hdr *)lay)->lines);
        label_y[r] = 8 + (int)render_roles[r].baseline - ((ln->baseline + 32) >> 6);
        clear_image();
        render_begin();
        CHECK(paint_utf8_label(4, 8, label[r], 0xFFFFFFFFu, strlen(label[r]), (uint32_t)r) == 0,
              "paint_utf8_label refused");
        CHECK(frame() == 0, "render_frame failed");
        reference_layout(font[r], r, lay, 4, label_y[r], whole);
        snprintf(what, sizeof what, "%s label", role_name[r]);
        compare_pixels(what);
        free(lay);
    }

    /* 3b. a repeated label allocates no storage (frame-arena layout, reused
     * label scratch, glyph cache hits) and its pixels are unchanged */
    long calls_before = tlsf_calls;
    clear_image();
    render_begin();
    paint_utf8_label(4, 8, label[1], 0xFFFFFFFFu, strlen(label[1]), TEXT_ROLE_SERIF);
    CHECK(frame() == 0, "render_frame (repeated label) failed");
    CHECK(tlsf_calls == calls_before, "repeated label allocated %ld block(s)", tlsf_calls - calls_before);
    {
        uint8_t *lay = role_layout(TEXT_ROLE_SERIF, label[1]);
        reference_layout(font[1], TEXT_ROLE_SERIF, lay, 4, label_y[1], whole);
        free(lay);
    }
    compare_pixels("repeated serif label");

    /* 4. monospace paragraph lines: ASCII with calt sequences, Latin-1,
     * Greek, Cyrillic, a combining mark and box drawing */
    static const char text[] =
        "fn x() -> 42 != y; \xC3\xA9\xC3\xBC \xCE\xBB\xD0\x96 e\xCC\x81 \xE2\x94\x82\xE2\x94\x80\xE2\x94\xBC|";
    uint8_t *mono = role_layout(TEXT_ROLE_MONO, text);
    check_layout(font[2], TEXT_ROLE_MONO, mono, text);
    clear_image();
    render_begin();
    CHECK(paint_glyph_run(mono, 0, 4, 14, text_face_table()) == 0, "paint_glyph_run refused");
    CHECK(frame() == 0, "render_frame (monospace) failed");
    reference_layout(font[2], TEXT_ROLE_MONO, mono, 4, 14, whole);
    compare_pixels("mono (Victor Mono) glyph run");
    /* the same line clipped to x 40..120, y 16..28: box drawing bleeds past
     * the clip rows, and nothing is drawn outside the rect */
    static const int clip[4] = { 40, 120, 16, 28 };
    clear_image();
    render_begin();
    paint_clip_set(clip[0], clip[2], clip[1], clip[3]);
    CHECK(paint_glyph_run(mono, 0, 4, 14, text_face_table()) == 0, "paint_glyph_run (clipped) refused");
    paint_clip_clear();
    CHECK(frame() == 0, "render_frame (clipped monospace) failed");
    reference_layout(font[2], TEXT_ROLE_MONO, mono, 4, 14, clip);
    compare_pixels("clipped mono glyph run");
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W; x++)
            if (x < clip[0] || x >= clip[1] || y < clip[2] || y >= clip[3])
                CHECK((pixels[y * W + x] & 0xFFFFFF) == 0, "clipped ink at (%d,%d)", x, y);
    free(mono);

    /* 5. a scalar outside every face uses the Cozette fallback face */
    clear_image();
    render_begin();
    paint_utf8_label(4, 8, "\xE4\xB8\x80", 0xFFFFFFFFu, 3, TEXT_ROLE_SANS);
    CHECK(frame() == 0, "render_frame (fallback) failed");
    int ink = 0;
    for (int i = 0; i < W * H; i++) ink += pixels[i] == 0xFFFFFFFFu;
    CHECK(ink >= 11, "Cozette label fallback drew %d opaque pixels", ink);
    static const char wide[] = "a\xE4\xB8\x80" "b";
    mono = role_layout(TEXT_ROLE_MONO, wide);
    {
        const lay_hdr *h = (const lay_hdr *)mono;
        const lay_glyph *gl = (const lay_glyph *)(mono + h->glyphs);
        CHECK(h->nglyphs == 3 && gl[1].face == FACE_COZETTE && (gl[1].flags & PARA_GF_BITMAP) &&
              gl[1].gid == 0x4E00, "U+4E00 in a monospace line is not a Cozette glyph");
    }
    clear_image();
    render_begin();
    CHECK(paint_glyph_run(mono, 0, 4, 8, text_face_table()) == 0, "paint_glyph_run (fallback) refused");
    CHECK(frame() == 0, "render_frame (monospace fallback) failed");
    ink = 0;
    for (int i = 0; i < W * H; i++) ink += pixels[i] == 0xFFFFFFFFu;
    CHECK(ink >= 11, "Cozette monospace fallback drew %d opaque pixels", ink);
    free(mono);

    /* 6. exhaustion reaches the frame result */
    clear_image();
    render_begin();
    tlsf_fail = 1;
    paint_utf8_label(4, 8, "QXZ", 0xFFFFFFFFu, 3, TEXT_ROLE_SANS);
    tlsf_fail = 0;
    CHECK(frame() != 0, "glyph storage exhaustion did not fail the frame");

    CHECK(tlsf_calls > 0, "glyph cache never allocated");
    for (int r = 0; r < 3; r++) hb_font_destroy(font[r]);

    if (failures) {
        fprintf(stderr, "shape_render_test: %d failure(s)\n", failures);
        return 1;
    }
    return 0;
}
