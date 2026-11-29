/* svg_test.c - the SVG compiler (lib/graphics/svg.asm) and its paint walker
 * (runtime/svg_paint.asm) through the real tile renderer, against librsvg.
 *
 * Fixtures: the 80 resvg test-suite files of assets/spec/svg (provenance and
 * selection rule in assets/spec/svg/SOURCE, pinned by SHA256SUMS), enumerated
 * as the sorted *.svg names of the fixture directory.
 *
 * Ours: svg_parse with the face table of runtime/text_faces.asm, then
 * svg_paint(tree, NULL) rendered by render_frame (tests/render32.o) into a
 * BGRX image of ceil(SVG_TREE_WIDTH) x ceil(SVG_TREE_HEIGHT) pre-filled
 * with white.
 *
 * Reference: rsvg-convert (librsvg 2.63.4) PNG at the intrinsic size on a
 * transparent background, composited per pixel over white in linear light:
 *   out = enc(dec(c) * a + (1 - a)),  a = alpha / 255,
 * with c the straight (unpremultiplied) RGBA value of the PNG as the libpng
 * simplified API returns it for 8-bit formats, and dec/enc the exact sRGB
 * transfer of IEC 61966-2-1.  Our renderer composites in linear light
 * (runtime/render.asm), librsvg composites sRGB-encoded values; a single
 * drawing over the white background therefore matches by construction, while
 * pixels where two drawings meet do not.  rsvg-convert sees only the fonts
 * the renderer embeds: a generated fonts.conf (temporary directory, own
 * cache) admits assets/fonts/{inter-ui*, ibm-plex-serif-*,
 * victor-mono-console*}.otf through <selectfont> (fonts-conf(5)), aliases
 * sans-serif -> Inter, serif -> IBM Plex Serif, monospace -> Victor Mono and
 * appends Inter to every family list, so unknown families ("Noto Sans")
 * resolve to Inter like the compiler's mapping (generic serif -> SERIF,
 * monospace -> MONO, everything else -> SANS).
 *
 * Reference overrides: assets/spec/svg/REFERENCE_RESVG lists
 * "<fixture-name> <reason>" lines for fixtures where librsvg deviates from
 * SVG 2 / CSS Masking (evidence in SOURCE).  Their reference is the resvg
 * suite's own PNG, <fixture-name>.png (300 px wide, 1.5x the intrinsic
 * size), composited over white exactly as above; ours is rendered at the
 * PNG's size under svg_paint transform diag(png_w / SVG_TREE_WIDTH,
 * png_h / SVG_TREE_HEIGHT), and the command coverages of the pixel classes
 * use the same scale.  The text-removal mask needs rsvg, so such a fixture
 * must contain neither a <text> element nor an SVG_CF_TEXT command.
 *
 * Pixel classes (coverage of a command = u8 alpha of path_flatten +
 * strip_build + strip_fill_a8 of its path under its transform; a stroke is
 * stroke_expand of the tree's STK record, dash array resolved from its tree
 * offset, transformed like paint_stroke; clips and layers are ignored, so the
 * classes are conservative):
 *   text  - union of the coverage > 0 of every FILL/STROKE command flagged
 *           SVG_CF_TEXT and of the pixels where rsvg's render differs from
 *           rsvg's render of the same document with every <text> element
 *           removed, dilated by 2 px (5x5 square).  Glyph rasterisation
 *           (hinting, outline flattening) is not part of this comparison:
 *           text pixels count in the mean, never in a max.
 *   mixed - pixels where >= 2 FILL/STROKE commands have coverage > 0, each
 *           coverage dilated by 1 px (3x3 square).  Here sRGB and linear
 *           source-over differ by construction; the largest single-blend
 *           difference
 *             B = max |enc(a dec(s) + (1-a) dec(d)) - round(a s + (1-a) d)|
 *           over a = k/255 and s, d in 0..255 is computed at startup
 *           (73 LSB, at a = 51/255, s = 255, d = 0).  Compared in linear
 *           light: ours as rendered over white against the reference
 *           composited over white as above.
 *   coverage-model - the renderer's analytic-coverage approximation
 *           (sparse strips of the flattened outline, lib/graphics/path.asm
 *           and the strip rasterizer): per FILL/STROKE command and per
 *           PUSH_CLIP entry (its PSEG path under SVG_CLIPX_LOCAL and the
 *           render scale, its CE_RULE) the model coverage (the u8 above)
 *           is compared with the exact coverage of the same outline lines:
 *           16 sample rows per pixel row, on each the crossings of the
 *           lines sorted by x give the spans whose winding number is
 *           nonzero / odd (the command's rule, strokes nonzero), and the
 *           span length inside each pixel is integrated exactly (error only
 *           from sampling y).  Pixels where |model - exact| * 255 > 2 for
 *           some command or clip entry (and not mixed) form this class;
 *           e = the largest |model - exact| there.  The model departs most
 *           where several edges meet inside one pixel (star vertices:
 *           more than 0.5 of coverage in the fixtures).
 *   pure  - everything else.
 * Pure and coverage-model pixels are compared in the coverage domain, where
 * the compositing spaces do not matter: ours is rendered twice, over black
 * (B) and over white (W); per pixel a = 1 - (lin(W) - lin(B)) (mean over
 * the channels) and the premultiplied linear colour lin(B) recover the
 * drawing exactly (inverse of linear source-over), its straight sRGB colour
 * c = enc(lin(B) / a) is composited over white in sRGB, out = c a +
 * 255 (1 - a), and so is the reference's straight RGBA.
 * |d| of a pixel = max over B, G, R of the absolute channel difference.
 *
 * Definition adjudication (as tests/stroke_test.c does): a pure non-text
 * pixel with |d| > 24 is decided against the true geometry.  Its owner is
 * the one FILL/STROKE command whose dilated coverage reaches it; the
 * definition alpha is paint alpha x cov_def(owner) x, for every enclosing
 * clip, the union 1 - prod(1 - cov_def(entry)) of its entries x every
 * enclosing layer's opacity, where cov_def integrates (as above, 64 rows)
 * the tree's PSEG path flattened here at 1/256 px (de Casteljau
 * subdivision until the control points lie within 1/256 px of the chord;
 * quadratics degree-elevated), or for strokes stroke_expand of the tree's
 * STK record at (1/256) / sigma (its dash phase uses exact arc length,
 * verified by stroke-test against an independent definition).  The pixel
 * is adjudicated (passes; the reference deviates) iff
 * |a_ours - a_def| * 255 <= 24, else it counts in the pure max.  Gradient
 * paints have no uniform paint alpha and are never adjudicated.  Known
 * reference deviations: cairo (librsvg) flattens at 0.1 px and measures
 * dash lengths on its flattened polyline (r = 70 circle: chord/arc deficit
 * theta^2/24 ~ 4.8e-4 per chord, ~0.2 px dash-end drift by the end of the
 * circle); the resvg suite PNGs hold only 16 alpha levels (0, 16, .. 240,
 * 255).
 *
 * Gates per fixture: max |d| over pure non-text pixels that are not
 * adjudicated <= 24; mean |d| over all pure pixels (text and adjudicated
 * included) <= 1.0; max |d| over mixed non-text pixels <= B + 24;
 * |d| <= 255 e + 24 on every coverage-model non-text pixel; svg_parse ==
 * SVG_OK with no unsupported element (the fixture set contains none),
 * svg_paint == 0, both render_frame calls == 0, both rsvg-convert runs
 * succeed and an rsvg reference has our intrinsic size.  Any violation
 * fails the run (exit 1).  Per fixture the line reports the pure max after
 * and before adjudication, the adjudicated count with the worst
 * |a_ours - a_def| * 255 and |a_ref - a_def| * 255 (the reference's own
 * deviation), and the coverage-model count, max |d| and worst excess
 * |d| - 255 e.
 *
 * Debug: with SVG_TEST_OUT set, <dir>/<name>-ours.png and <name>-ref.png
 * (the reference after compositing) are written.
 *
 * Usage: svg_test <fixture-dir> <font-dir> */
#define _XOPEN_SOURCE 700
#include <dirent.h>
#include <ftw.h>
#include <limits.h>
#include <math.h>
#include <png.h>
#include <spawn.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>

extern char **environ;

#ifndef TILE
#define TILE 32
#endif

/* ---- contracts mirrored from graphics.inc, stroke.inc, svg.inc ---------- */
enum {
    IMG_SIZE = 96, IMG_FMT_BGRX = 2, IMG_FMT_A8 = 100, PSEG_SIZE = 32, RULE_NONZERO = 0, RULE_EVENODD = 1, SW_SIZE = 128,
    GRADIENT_LUT_ENTRIES = 257, PSEG_MOVE = 0, PSEG_LINE = 1, PSEG_QUAD = 2, PSEG_CUBIC = 3, PSEG_CLOSE = 4,
    BLEND_SRC_SOLID = 0, SVG_MAX_GROUPS = 8,
    SVG_OK = 0, SVG_FILL = 1, SVG_STROKE = 2, SVG_PUSH_CLIP = 3, SVG_POP_CLIP = 4, SVG_PUSH_LAYER = 5,
    SVG_POP_LAYER = 6, SVG_CF_TEXT = 1,
};
struct pseg { uint32_t verb, pad; float p[6]; };
struct pathrec { const struct pseg *segs; uint32_t count, pad; };
struct line { float x0, y0, x1, y1; };
struct style { float width; uint32_t join, cap; float miter, tolerance; uint32_t dash_count;
               float dash_offset; uint32_t pad; const float *dash; };
struct stroke_work { struct line *lines; uint32_t capacity, count; };
struct gradient { uint16_t lut[GRADIENT_LUT_ENTRIES][4]; float inv[6]; uint32_t extend, pad; float geom[6]; };
struct clip_entry { const struct pathrec *path; const float *xform; uint32_t rule, pad; };
_Static_assert(sizeof(struct pseg) == PSEG_SIZE && sizeof(struct pathrec) == 16, "PSEG/PATHREC");
_Static_assert(sizeof(struct style) == 40 && offsetof(struct style, dash) == 32, "STK");
_Static_assert(sizeof(struct stroke_work) == 16 && sizeof(struct gradient) == 2112, "STW/GR");
_Static_assert(sizeof(struct clip_entry) == 24, "CE_SIZE");

struct svg_in { const char *src; uint32_t len, tree_cap; void *const *faces; void *tree; };
struct svg_tree { uint32_t bytes, ncmds, cmds, unsupported; float width, height; uint32_t pad[2]; };
struct svg_cmd {
    uint32_t kind, arg; float xform[6];
    uint32_t segs, nsegs, paint, color, grad, stroke, flags, pad;
};
struct svg_grad { struct gradient g; float xform[6]; uint8_t pad[8]; };
struct svg_clipx { struct pathrec path; uint32_t segs, flags; float local[6], dev[6]; };
_Static_assert(sizeof(struct svg_in) == 32 && offsetof(struct svg_in, faces) == 16 &&
               offsetof(struct svg_in, tree) == 24, "SVG_IN");
_Static_assert(sizeof(struct svg_tree) == 32 && offsetof(struct svg_tree, unsupported) == 12 &&
               offsetof(struct svg_tree, width) == 16 && offsetof(struct svg_tree, height) == 20, "SVG_TREE");
_Static_assert(sizeof(struct svg_cmd) == 64 && offsetof(struct svg_cmd, xform) == 8 &&
               offsetof(struct svg_cmd, segs) == 32 && offsetof(struct svg_cmd, nsegs) == 36 &&
               offsetof(struct svg_cmd, paint) == 40 && offsetof(struct svg_cmd, color) == 44 &&
               offsetof(struct svg_cmd, grad) == 48 && offsetof(struct svg_cmd, stroke) == 52 &&
               offsetof(struct svg_cmd, flags) == 56, "SVG_CMD");
_Static_assert(offsetof(struct svg_grad, xform) == sizeof(struct gradient) && sizeof(struct svg_grad) == 2144,
               "SVG_GRAD");
_Static_assert(sizeof(struct svg_clipx) == 72 && offsetof(struct svg_clipx, segs) == 16 &&
               offsetof(struct svg_clipx, flags) == 20 && offsetof(struct svg_clipx, local) == 24 &&
               offsetof(struct svg_clipx, dev) == 48, "SVG_CLIPX");

extern int svg_parse(const struct svg_in *in, void *scratch, uint64_t bytes);
extern int svg_paint(void *tree, const float *xform);
extern int render_init(uint32_t participants);
extern void render_begin(void);
extern int render_frame(void *image, uint64_t *map, uint32_t tx, uint32_t ty);
extern uint32_t render_overflow;
extern void *const *text_face_table(void);
extern int image_init_packed(void *image, void *base, uint32_t w, uint32_t h, uint32_t fmt, uint64_t bytes);
extern void strip_work_init(void *work, void *buf, uint64_t bytes);
extern int strip_build(void *work, const struct line *lines, uint64_t count, uint32_t rule, const int32_t *clip);
extern int strip_fill_a8(void *work, void *image);
typedef struct { uint64_t a, b; } pair;   /* rax, rdx */
extern pair path_flatten(const struct pathrec *p, const float *xform, struct line *out, uint64_t cap);
extern int stroke_expand(struct stroke_work *w, const struct pathrec *p, const struct style *s);

enum { SCRATCH_BYTES = 64 << 20, TREE_BYTES = 16 << 20, PURE_MAX = 24, MIXED_SLACK = 24, COVM_SLACK = 24 };
static const double COVM_THRESHOLD = 2.0;   /* |model - exact| * 255 */
static const double PURE_MEAN = 1.0;

/* ---- exact sRGB transfer (IEC 61966-2-1) ---------------------------------- */
static double dec_tab[256];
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

/* enc without the final rounding: 0..255 */
static double enc_cont(double l)
{
    if (l <= 0) return 0;
    if (l >= 1) return 255;
    return 255 * (l <= 0.0031308 ? l * 12.92 : 1.055 * pow(l, 1 / 2.4) - 0.055);
}

/* largest |linear-light blend - sRGB-space blend| of one source-over */
static int mixed_bound(void)
{
    int worst = 0;
    for (int k = 0; k <= 255; k++) {
        double a = k / 255.0;
        for (int s = 0; s < 256; s++)
            for (int d = 0; d < 256; d++) {
                int lin = enc(a * dec_tab[s] + (1 - a) * dec_tab[d]);
                int srgb = (int)floor(a * s + (1 - a) * d + 0.5);
                int diff = abs(lin - srgb);
                if (diff > worst) worst = diff;
            }
    }
    return worst;
}

/* ---- files and processes -------------------------------------------------- */
static char tmpdir[PATH_MAX];

/* dir/leaf into a PATH_MAX buffer; 1 when it does not fit */
static int mkpath(char *out, const char *dir, const char *leaf)
{
    int n = snprintf(out, PATH_MAX, "%s/%s", dir, leaf);
    return n < 0 || n >= PATH_MAX;
}

static int read_file(const char *path, char **data, size_t *len)
{
    FILE *f = fopen(path, "rb");
    if (!f) return 1;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return 1; }
    long n = ftell(f);
    if (n < 0 || fseek(f, 0, SEEK_SET) != 0) { fclose(f); return 1; }
    char *buf = malloc((size_t)n + 1);
    if (!buf) { fclose(f); return 1; }
    size_t got = fread(buf, 1, (size_t)n, f);
    fclose(f);
    if (got != (size_t)n) { free(buf); return 1; }
    buf[n] = 0;
    *data = buf;
    *len = (size_t)n;
    return 0;
}

static int write_file(const char *path, const char *data, size_t len)
{
    FILE *f = fopen(path, "wb");
    if (!f) return 1;
    size_t put = fwrite(data, 1, len, f);
    return (fclose(f) != 0) | (put != len);
}

static int write_fontconf(const char *fontdir)
{
    char conf[PATH_MAX];
    if (mkpath(conf, tmpdir, "fonts.conf")) return 1;
    FILE *f = fopen(conf, "w");
    if (!f) return 1;
    fprintf(f,
            "<?xml version=\"1.0\"?>\n"
            "<fontconfig>\n"
            "  <dir>%s</dir>\n"
            "  <cachedir>%s/cache</cachedir>\n"
            "  <selectfont>\n"
            "    <acceptfont>\n"
            "      <glob>%s/inter-ui*.otf</glob>\n"
            "      <glob>%s/ibm-plex-serif-*.otf</glob>\n"
            "      <glob>%s/victor-mono-console*.otf</glob>\n"
            "    </acceptfont>\n"
            "    <rejectfont><glob>%s/*</glob></rejectfont>\n"
            "  </selectfont>\n"
            "  <alias binding=\"same\"><family>sans-serif</family><prefer><family>Inter</family></prefer></alias>\n"
            "  <alias binding=\"same\"><family>serif</family><prefer><family>IBM Plex Serif</family></prefer></alias>\n"
            "  <alias binding=\"same\"><family>monospace</family><prefer><family>Victor Mono</family></prefer></alias>\n"
            "  <match target=\"pattern\"><edit name=\"family\" mode=\"append_last\"><string>Inter</string></edit></match>\n"
            "</fontconfig>\n",
            fontdir, tmpdir, fontdir, fontdir, fontdir, fontdir);
    if (fclose(f) != 0) return 1;
    return setenv("FONTCONFIG_FILE", conf, 1) != 0;
}

static int remove_entry(const char *path, const struct stat *st, int flag, struct FTW *ftw)
{
    (void)st, (void)flag, (void)ftw;
    return remove(path);
}

static void remove_tmpdir(void)
{
    if (tmpdir[0] && nftw(tmpdir, remove_entry, 16, FTW_DEPTH | FTW_PHYS) != 0)
        fprintf(stderr, "svg_test: cannot remove %s\n", tmpdir);
}

static int rsvg_convert(const char *in, const char *out)
{
    char *argv[] = { "rsvg-convert", "-f", "png", "-o", (char *)out, (char *)in, NULL };
    pid_t pid;
    int status;
    if (posix_spawnp(&pid, "rsvg-convert", NULL, NULL, argv, environ) != 0) return 1;
    if (waitpid(pid, &status, 0) != pid) return 1;
    return !(WIFEXITED(status) && WEXITSTATUS(status) == 0);
}

/* the document with every <text ...>...</text> or <text .../> removed */
static char *strip_text(const char *src, size_t len, size_t *out_len, int *found)
{
    char *out = malloc(len + 1);
    if (!out) return NULL;
    size_t o = 0, i = 0;
    *found = 0;
    while (i < len) {
        const char *t = strstr(src + i, "<text");
        if (!t) break;
        size_t at = (size_t)(t - src);
        char next = src[at + 5];
        if (next != '>' && next != '/' && next != ' ' && next != '\t' && next != '\n' && next != '\r') {
            memcpy(out + o, src + i, at + 5 - i);
            o += at + 5 - i;
            i = at + 5;
            continue;
        }
        const char *gt = strchr(t, '>');
        if (!gt) { free(out); return NULL; }
        size_t end;
        if (gt[-1] == '/') end = (size_t)(gt - src) + 1;
        else {
            const char *close = strstr(gt, "</text>");
            if (!close) { free(out); return NULL; }
            end = (size_t)(close - src) + 7;
        }
        memcpy(out + o, src + i, at - i);
        o += at - i;
        i = end;
        *found = 1;
    }
    memcpy(out + o, src + i, len - i);
    o += len - i;
    out[o] = 0;
    *out_len = o;
    return out;
}

static int read_png_rgba(const char *path, uint8_t **rgba, uint32_t *w, uint32_t *h)
{
    png_image img;
    memset(&img, 0, sizeof img);
    img.version = PNG_IMAGE_VERSION;
    if (!png_image_begin_read_from_file(&img, path)) return 1;
    img.format = PNG_FORMAT_RGBA;
    uint8_t *buf = malloc(PNG_IMAGE_SIZE(img));
    if (!buf) { png_image_free(&img); return 1; }
    if (!png_image_finish_read(&img, NULL, buf, 0, NULL)) { free(buf); return 1; }
    *rgba = buf;
    *w = img.width;
    *h = img.height;
    return 0;
}

static int write_png_rgb(const char *path, const uint8_t *rgb, uint32_t w, uint32_t h)
{
    png_image img;
    memset(&img, 0, sizeof img);
    img.version = PNG_IMAGE_VERSION;
    img.width = w;
    img.height = h;
    img.format = PNG_FORMAT_RGB;
    return !png_image_write_to_file(&img, path, 0, rgb, 0, NULL);
}

/* ---- coverage from the production rasterizer ------------------------------ */
static uint8_t strip_buf[64 << 20] __attribute__((aligned(16)));
static uint8_t strip_rec[SW_SIZE] __attribute__((aligned(16)));
enum { MAX_LINES = 1 << 18 };
static struct line lines[MAX_LINES];

static int coverage_lines(const struct line *l, uint64_t n, uint32_t rule, uint32_t w, uint32_t h, uint8_t *cov)
{
    static uint8_t a8[IMG_SIZE] __attribute__((aligned(16)));
    const int32_t clip[4] = { 0, 0, (int32_t)w, (int32_t)h };
    if (image_init_packed(a8, cov, w, h, IMG_FMT_A8, (uint64_t)w * h) != 1) return 1;
    strip_work_init(strip_rec, strip_buf, sizeof strip_buf);
    return strip_build(strip_rec, l, n, rule, clip) != 0 || strip_fill_a8(strip_rec, a8) != 0;
}

/* largest singular value of the linear part of xf */
static double sigma_of(const float *xf)
{
    double a = xf[0], b = xf[1], c = xf[2], d = xf[3];
    double det = a * d - b * c, q = (a * a + b * b) + (c * c + d * d);
    double disc = q * q - 4 * det * det;
    return sqrt((q + sqrt(disc > 0 ? disc : 0)) / 2);
}

/* the device-space outline of a STROKE command: stroke_expand of the tree's
 * STK record (dash array resolved from its tree offset) at tol / sigma path
 * units, transformed like paint_stroke (the stroke reference of
 * tests/scene_test.c) */
static int stroke_outline(uint8_t *tree, const struct svg_cmd *c, double tol, struct line *out, uint64_t cap,
                          uint64_t *n)
{
    struct pathrec path = { (const struct pseg *)(tree + c->segs), c->nsegs, 0 };
    struct style s;
    memcpy(&s, tree + c->stroke, sizeof s);
    uint64_t dash_off = (uint64_t)(uintptr_t)s.dash;
    s.dash = s.dash_count ? (const float *)(tree + dash_off) : NULL;
    const float *xf = c->xform;
    double sigma = sigma_of(xf);
    *n = 0;
    if (!(sigma > 0)) return 0;
    s.tolerance = (float)(tol / sigma);
    struct stroke_work sw = { out, (uint32_t)cap, 0 };
    if (stroke_expand(&sw, &path, &s) != 0) return 1;
    for (uint32_t i = 0; i < sw.count; i++) {
        float *p = &out[i].x0;
        for (int k = 0; k < 4; k += 2) {
            float x = p[k], y = p[k + 1];
            float xa = x * xf[0], yc = y * xf[2];
            float nx = xa + yc;
            nx = nx + xf[4];
            float xb = x * xf[1], yd = y * xf[3];
            float ny = xb + yd;
            ny = ny + xf[5];
            p[k] = nx;
            p[k + 1] = ny;
        }
    }
    *n = sw.count;
    return 0;
}

/* model coverage of one FILL or STROKE command (or of a clip entry posed as
 * a FILL), as paint_fill / paint_stroke / paint_push_clip see it; its
 * device-space outline stays in lines[0 .. *nlines) under *rule */
static int command_coverage(uint8_t *tree, const struct svg_cmd *c, uint32_t w, uint32_t h, uint8_t *cov,
                            uint64_t *nlines, uint32_t *rule)
{
    struct pathrec path = { (const struct pseg *)(tree + c->segs), c->nsegs, 0 };
    *nlines = 0;
    *rule = RULE_NONZERO;
    if (c->kind == SVG_FILL) {
        pair r = path_flatten(&path, c->xform, lines, MAX_LINES);
        if ((uint32_t)r.a) return 1;
        *nlines = r.b;
        *rule = c->arg;
        return coverage_lines(lines, r.b, c->arg, w, h, cov);
    }
    if (stroke_outline(tree, c, 0.09375, lines, MAX_LINES, nlines)) return 1;
    if (!*nlines) {
        memset(cov, 0, (size_t)w * h);
        return 0;
    }
    return coverage_lines(lines, *nlines, RULE_NONZERO, w, h, cov);
}

/* ---- exact coverage of an outline, per sample row ------------------------- */
struct crossing { double x; int dir; };
static struct crossing crossings[MAX_LINES];
static uint32_t row_lines[MAX_LINES];

static int cmp_crossing(const void *a, const void *b)
{
    double x = ((const struct crossing *)a)->x, y = ((const struct crossing *)b)->x;
    return (x > y) - (x < y);
}

static void add_span(float *row, uint32_t w, double a, double b, double weight)
{
    if (a < 0) a = 0;
    if (b > w) b = w;
    for (uint32_t x = (uint32_t)floor(a); b > a && x < w && x < b; x++) {
        double lo = a > x ? a : x, hi = b < x + 1.0 ? b : x + 1.0;
        if (hi > lo) row[x] += (float)((hi - lo) * weight);
    }
}

/* cov = coverage of the outline l[0 .. n) under rule: on each of `rows`
 * sample rows per pixel row (y + (t + 0.5) / rows) the crossings of the
 * lines (a line covers y0 <= y < y1 in its own direction) sorted by x give
 * the spans whose winding number is nonzero / odd; the length of each span
 * inside each pixel is integrated exactly, weighted 1 / rows.  The only
 * approximation is the sampling of y. */
static void span_coverage(const struct line *l, uint64_t n, uint32_t rule, uint32_t w, uint32_t h, int rows,
                          float *cov)
{
    memset(cov, 0, (size_t)w * h * sizeof *cov);
    for (uint32_t y = 0; y < h; y++) {
        uint32_t m = 0;
        for (uint64_t i = 0; i < n; i++)
            if (l[i].y0 != l[i].y1 && fmaxf(l[i].y0, l[i].y1) > (float)y && fminf(l[i].y0, l[i].y1) < (float)(y + 1))
                row_lines[m++] = (uint32_t)i;
        if (!m) continue;
        for (int t = 0; t < rows; t++) {
            double ys = y + (t + 0.5) / rows;
            uint32_t c = 0;
            for (uint32_t k = 0; k < m; k++) {
                const struct line *e = &l[row_lines[k]];
                double y0 = e->y0, y1 = e->y1;
                int dir = y1 > y0 ? 1 : -1;
                if (dir > 0 ? (ys < y0 || ys >= y1) : (ys < y1 || ys >= y0)) continue;
                crossings[c].x = e->x0 + (ys - y0) * ((double)e->x1 - e->x0) / (y1 - y0);
                crossings[c++].dir = dir;
            }
            if (!c) continue;
            qsort(crossings, c, sizeof *crossings, cmp_crossing);
            int wind = 0, inside = 0;
            double start = 0;
            for (uint32_t k = 0; k < c; k++) {
                wind += crossings[k].dir;
                int now = rule == RULE_EVENODD ? (wind & 1) : wind != 0;
                if (now && !inside) start = crossings[k].x;
                if (!now && inside) add_span(cov + (size_t)y * w, w, start, crossings[k].x, 1.0 / rows);
                inside = now;
            }
        }
    }
}

/* ---- definition outline: the tree's path flattened at 1/256 px ------------ */
enum { DEF_ROWS = 64, EXACT_ROWS = 16 };
static const double DEF_TOL = 1.0 / 256;
static struct line def_lines[MAX_LINES];

struct flat { struct line *out; uint64_t cap, n; int overflow; };

static void flat_line(struct flat *f, double x0, double y0, double x1, double y1)
{
    if (f->n == f->cap) { f->overflow = 1; return; }
    f->out[f->n++] = (struct line){ (float)x0, (float)y0, (float)x1, (float)y1 };
}

static double point_chord(const double *p, const double *a, const double *b)
{
    double dx = b[0] - a[0], dy = b[1] - a[1], len = hypot(dx, dy);
    if (len == 0) return hypot(p[0] - a[0], p[1] - a[1]);
    return fabs((p[0] - a[0]) * dy - (p[1] - a[1]) * dx) / len;
}

/* de Casteljau subdivision at t = 1/2 until the control polygon lies within
 * tol of the chord (the curve lies in the hull of its control points) */
static void flat_cubic(struct flat *f, const double p[4][2], double tol, int depth)
{
    if (depth == 0 || fmax(point_chord(p[1], p[0], p[3]), point_chord(p[2], p[0], p[3])) <= tol) {
        flat_line(f, p[0][0], p[0][1], p[3][0], p[3][1]);
        return;
    }
    double l[4][2], r[4][2], m01[2], m12[2], m23[2], a[2], b[2], c[2];
    for (int k = 0; k < 2; k++) {
        m01[k] = (p[0][k] + p[1][k]) / 2, m12[k] = (p[1][k] + p[2][k]) / 2, m23[k] = (p[2][k] + p[3][k]) / 2;
        a[k] = (m01[k] + m12[k]) / 2, b[k] = (m12[k] + m23[k]) / 2, c[k] = (a[k] + b[k]) / 2;
        l[0][k] = p[0][k], l[1][k] = m01[k], l[2][k] = a[k], l[3][k] = c[k];
        r[0][k] = c[k], r[1][k] = b[k], r[2][k] = m23[k], r[3][k] = p[3][k];
    }
    flat_cubic(f, l, tol, depth - 1);
    flat_cubic(f, r, tol, depth - 1);
}

/* the tree's PSEG path under m (path -> device), every subpath closed (fill
 * semantics), flattened to within tol */
static int flatten_definition(const struct pseg *s, uint32_t count, const float *m, double tol, struct flat *f)
{
    double cur[2] = { 0, 0 }, start[2] = { 0, 0 };
    int open = 0;
    for (uint32_t i = 0; i < count; i++) {
        double q[3][2];
        for (int k = 0; k < 3; k++) {
            double x = s[i].p[2 * k], y = s[i].p[2 * k + 1];
            q[k][0] = m[0] * x + m[2] * y + m[4];
            q[k][1] = m[1] * x + m[3] * y + m[5];
        }
        switch (s[i].verb) {
        case PSEG_MOVE:
            if (open) flat_line(f, cur[0], cur[1], start[0], start[1]);
            memcpy(cur, q[0], sizeof cur), memcpy(start, q[0], sizeof start);
            open = 1;
            break;
        case PSEG_LINE:
            flat_line(f, cur[0], cur[1], q[0][0], q[0][1]);
            memcpy(cur, q[0], sizeof cur);
            break;
        case PSEG_QUAD: {
            /* degree elevation: the same curve as a cubic */
            double c[4][2] = { { cur[0], cur[1] },
                               { cur[0] + 2.0 / 3 * (q[0][0] - cur[0]), cur[1] + 2.0 / 3 * (q[0][1] - cur[1]) },
                               { q[1][0] + 2.0 / 3 * (q[0][0] - q[1][0]), q[1][1] + 2.0 / 3 * (q[0][1] - q[1][1]) },
                               { q[1][0], q[1][1] } };
            flat_cubic(f, c, tol, 24);
            memcpy(cur, q[1], sizeof cur);
            break;
        }
        case PSEG_CUBIC: {
            double c[4][2] = { { cur[0], cur[1] }, { q[0][0], q[0][1] }, { q[1][0], q[1][1] }, { q[2][0], q[2][1] } };
            flat_cubic(f, c, tol, 24);
            memcpy(cur, q[2], sizeof cur);
            break;
        }
        case PSEG_CLOSE:
            if (open) flat_line(f, cur[0], cur[1], start[0], start[1]);
            memcpy(cur, start, sizeof cur);
            break;
        default:
            return 1;
        }
    }
    if (open) flat_line(f, cur[0], cur[1], start[0], start[1]);
    return f->overflow;
}

/* definition coverage of a FILL / STROKE command (clip entries pose as
 * FILLs): fills flattened from the tree's segments at DEF_TOL, strokes
 * stroke_expand at DEF_TOL device px, both integrated over DEF_ROWS rows */
static int definition_coverage(uint8_t *tree, const struct svg_cmd *c, uint32_t w, uint32_t h, float *cov)
{
    uint64_t n;
    uint32_t rule = RULE_NONZERO;
    if (c->kind == SVG_FILL) {
        struct flat f = { def_lines, MAX_LINES, 0, 0 };
        if (flatten_definition((const struct pseg *)(tree + c->segs), c->nsegs, c->xform, DEF_TOL, &f)) return 1;
        n = f.n;
        rule = c->arg;
    } else if (stroke_outline(tree, c, DEF_TOL, def_lines, MAX_LINES, &n)) {
        return 1;
    }
    span_coverage(def_lines, n, rule, w, h, DEF_ROWS, cov);
    return 0;
}

/* clip entry k of a PUSH_CLIP command posed as a FILL command */
static void clip_entry_command(uint8_t *tree, const struct svg_cmd *c, uint32_t k, struct svg_cmd *out)
{
    const struct clip_entry *ce = (const struct clip_entry *)(tree + c->segs) + k;
    const struct svg_clipx *cx = (const struct svg_clipx *)(tree + c->nsegs) + k;
    memset(out, 0, sizeof *out);
    out->kind = SVG_FILL;
    out->arg = ce->rule;
    memcpy(out->xform, cx->local, sizeof out->xform);
    out->segs = cx->segs;
    out->nsegs = cx->path.count;
}

/* square dilation of a 0/1 mask by r pixels (separable max) */
static void dilate(uint8_t *m, uint8_t *tmp, uint32_t w, uint32_t h, int r)
{
    for (uint32_t y = 0; y < h; y++)
        for (uint32_t x = 0; x < w; x++) {
            uint8_t v = 0;
            for (int k = -r; k <= r && !v; k++) {
                int64_t xx = (int64_t)x + k;
                if (xx >= 0 && xx < w) v = m[y * w + (uint32_t)xx];
            }
            tmp[y * w + x] = v;
        }
    for (uint32_t y = 0; y < h; y++)
        for (uint32_t x = 0; x < w; x++) {
            uint8_t v = 0;
            for (int k = -r; k <= r && !v; k++) {
                int64_t yy = (int64_t)y + k;
                if (yy >= 0 && yy < h) v = tmp[(uint32_t)yy * w + x];
            }
            m[y * w + x] = v;
        }
}

/* ---- one fixture ------------------------------------------------------------ */
struct result {
    double pure_mean, covm_excess, adj_ours, adj_ref;
    int pure_max, pure_raw_max, mixed_max, covm_max;
    uint32_t mixed, text, covm, adj;
};

static void *scratch, *tree_buf;
static void *const *faces;
static int bound;

/* the tree's path -> device transform of a command under the frame
 * transform diag(sx, sy) */
static void scaled_command(const struct svg_cmd *c, float sx, float sy, struct svg_cmd *out)
{
    *out = *c;
    out->xform[0] = c->xform[0] * sx, out->xform[2] = c->xform[2] * sx, out->xform[4] = c->xform[4] * sx;
    out->xform[1] = c->xform[1] * sy, out->xform[3] = c->xform[3] * sy, out->xform[5] = c->xform[5] * sy;
}

/* ours over a uniform background bg (BGRX) */
static int render_ours(const char *name, uint32_t *pixels, uint32_t bg, uint32_t w, uint32_t h, const float *xform,
                       uint64_t *map)
{
    static uint8_t image_rec[IMG_SIZE] __attribute__((aligned(16)));
    uint32_t n = w * h, tx = (w + TILE - 1) / TILE, ty = (h + TILE - 1) / TILE, words = (tx + 63) / 64;
    for (uint32_t i = 0; i < n; i++) pixels[i] = bg;
    if (image_init_packed(image_rec, pixels, w, h, IMG_FMT_BGRX, (uint64_t)n * 4) != 1) {
        fprintf(stderr, "svg_test: %s: image_init_packed\n", name);
        return 1;
    }
    render_begin();
    int rc = svg_paint(tree_buf, xform);
    if (rc != 0) {
        fprintf(stderr, "svg_test: %s: svg_paint %d (overflow %u)\n", name, rc, render_overflow);
        return 1;
    }
    memset(map, 0, (size_t)ty * words * sizeof *map);
    for (uint32_t y = 0; y < ty; y++)
        for (uint32_t x = 0; x < tx; x++) map[y * words + x / 64] |= 1ull << (x % 64);
    rc = render_frame(image_rec, map, tx, ty);
    if (rc != 0) {
        fprintf(stderr, "svg_test: %s: render_frame %d (overflow %u)\n", name, rc, render_overflow);
        return 1;
    }
    return 0;
}

/* ours in the coverage domain: alpha a = 1 - (lin(W) - lin(B)) (mean of
 * the three channels) and premultiplied linear colour lin(B) from the
 * renders over black (pb) and white (pw), the exact inverse of linear
 * source-over; the straight sRGB colour c composited over white in sRGB:
 * out = c a + 255 (1 - a), channels R, G, B */
static double ours_coverage_domain(uint32_t pb, uint32_t pw, double out[3])
{
    double lb[3], a = 0;
    for (int k = 0; k < 3; k++) {
        int shift = 8 * (2 - k);
        lb[k] = dec_tab[(pb >> shift) & 255];
        a += 1 - (dec_tab[(pw >> shift) & 255] - lb[k]);
    }
    a /= 3;
    a = a < 0 ? 0 : a > 1 ? 1 : a;
    for (int k = 0; k < 3; k++) {
        double c = a > 0 ? enc_cont(lb[k] / a) : 0;
        out[k] = c * a + 255 * (1 - a);
    }
    return a;
}

/* definition alpha of command c at every pixel (cache[c], computed on first
 * use): paint alpha x definition coverage x the union (1 - prod(1 - a)) of
 * the definition coverages of every enclosing clip's entries x every
 * enclosing layer's opacity; NULL when the paint alpha is not uniform
 * (gradients) or a definition outline overflows */
static const float *definition_alpha(uint8_t *tree, const struct svg_cmd *cmds, const int32_t *parent, int32_t c,
                                     float sx, float sy, uint32_t w, uint32_t h, float **cache, float *scratch_cov)
{
    size_t n = (size_t)w * h;
    if (cache[c]) return cache[c];
    if (cmds[c].kind != SVG_PUSH_LAYER && cmds[c].kind != SVG_PUSH_CLIP && cmds[c].paint != BLEND_SRC_SOLID)
        return NULL;
    float *out = malloc(n * sizeof *out);
    if (!out) return NULL;
    if (cmds[c].kind == SVG_PUSH_LAYER) {
        for (size_t i = 0; i < n; i++) out[i] = cmds[c].arg / 255.0f;
    } else if (cmds[c].kind == SVG_PUSH_CLIP) {
        for (size_t i = 0; i < n; i++) out[i] = 1;          /* prod(1 - a) */
        for (uint32_t k = 0; k < cmds[c].arg; k++) {
            struct svg_cmd e, scaled;
            clip_entry_command(tree, &cmds[c], k, &e);
            scaled_command(&e, sx, sy, &scaled);
            if (definition_coverage(tree, &scaled, w, h, scratch_cov)) { free(out); return NULL; }
            for (size_t i = 0; i < n; i++) out[i] *= 1 - scratch_cov[i];
        }
        for (size_t i = 0; i < n; i++) out[i] = 1 - out[i];
    } else {
        struct svg_cmd scaled;
        scaled_command(&cmds[c], sx, sy, &scaled);
        if (definition_coverage(tree, &scaled, w, h, out)) { free(out); return NULL; }
        float paint = (cmds[c].color >> 24) / 255.0f;
        for (size_t i = 0; i < n; i++) out[i] *= paint;
    }
    if (parent[c] >= 0) {
        const float *up = definition_alpha(tree, cmds, parent, parent[c], sx, sy, w, h, cache, scratch_cov);
        if (!up) { free(out); return NULL; }
        for (size_t i = 0; i < n; i++) out[i] *= up[i];
    }
    return cache[c] = out;
}

/* resvg: the reference is <name>.png of the resvg suite (REFERENCE_RESVG),
 * otherwise rsvg-convert of the document */
static int run_fixture(const char *dir, const char *file, int resvg, struct result *res)
{
    char path[PATH_MAX], ref_png[PATH_MAX], stripped_svg[PATH_MAX], notext_png[PATH_MAX];
    char name[NAME_MAX + 1], leaf[NAME_MAX + 16];
    snprintf(name, sizeof name, "%.*s", (int)(strlen(file) - 4), file);
    snprintf(leaf, sizeof leaf, "%s.png", name);
    memset(res, 0, sizeof *res);
    if (mkpath(path, dir, file) || (resvg ? mkpath(ref_png, dir, leaf) : mkpath(ref_png, tmpdir, "ref.png")) ||
        mkpath(stripped_svg, tmpdir, "notext.svg") || mkpath(notext_png, tmpdir, "notext.png")) {
        fprintf(stderr, "svg_test: %s: path too long\n", name);
        return 1;
    }

    char *src = NULL, *stripped = NULL;
    uint8_t *ref = NULL, *notext = NULL, *rgb_ours = NULL, *rgb_ref = NULL;
    uint8_t *cov = NULL, *mask = NULL, *tmp = NULL, *text = NULL, *count = NULL;
    float *exact = NULL, *err = NULL, **def_cache = NULL;
    int32_t *owner = NULL, *parent = NULL;
    uint32_t ncache = 0;
    uint32_t *pixels = NULL, *black = NULL;
    uint64_t *map = NULL;
    int fail = 1;
    size_t len, stripped_len;

    if (read_file(path, &src, &len)) { fprintf(stderr, "svg_test: %s: cannot read\n", name); goto out; }
    struct svg_in in = { src, (uint32_t)len, TREE_BYTES, faces, tree_buf };
    int rc = svg_parse(&in, scratch, SCRATCH_BYTES);
    if (rc != SVG_OK) { fprintf(stderr, "svg_test: %s: svg_parse error %d\n", name, rc); goto out; }
    uint8_t *tree = tree_buf;
    const struct svg_tree *th = tree_buf;
    const struct svg_cmd *cmds = (const struct svg_cmd *)(tree + th->cmds);
    if (!(th->width > 0 && th->height > 0 && th->width <= 16384 && th->height <= 16384)) {
        fprintf(stderr, "svg_test: %s: intrinsic size %g x %g\n", name, th->width, th->height);
        goto out;
    }
    int has_text;
    stripped = strip_text(src, len, &stripped_len, &has_text);
    if (!stripped) { fprintf(stderr, "svg_test: %s: unterminated <text> element\n", name); goto out; }

    /* reference: rsvg at the intrinsic size, or the resvg PNG at its own
     * size (ours is then rendered under diag(png size / intrinsic size)) */
    uint32_t w, h;
    if (!resvg && rsvg_convert(path, ref_png)) { fprintf(stderr, "svg_test: %s: rsvg-convert failed\n", name); goto out; }
    if (read_png_rgba(ref_png, &ref, &w, &h) || !w || !h || w > 16384 || h > 16384) {
        fprintf(stderr, "svg_test: %s: bad reference PNG %s\n", name, ref_png);
        goto out;
    }
    if (!resvg && (w != (uint32_t)ceilf(th->width) || h != (uint32_t)ceilf(th->height))) {
        fprintf(stderr, "svg_test: %s: reference %ux%u, ours %ux%u\n", name, w, h, (uint32_t)ceilf(th->width),
                (uint32_t)ceilf(th->height));
        goto out;
    }
    if (resvg && has_text) {
        fprintf(stderr, "svg_test: %s: a resvg-referenced fixture must not contain <text>\n", name);
        goto out;
    }
    float sx = resvg ? (float)w / th->width : 1, sy = resvg ? (float)h / th->height : 1;
    const float frame_xform[6] = { sx, 0, 0, sy, 0, 0 };

    /* ours, over white and over black */
    uint32_t n = w * h;
    uint32_t tx = (w + TILE - 1) / TILE, ty = (h + TILE - 1) / TILE, words = (tx + 63) / 64;
    pixels = malloc((size_t)n * 4), black = malloc((size_t)n * 4);
    map = calloc((size_t)ty * words, sizeof *map);
    cov = malloc(n), mask = malloc(n), tmp = malloc(n), text = calloc(n, 1), count = calloc(n, 1);
    exact = malloc((size_t)n * sizeof *exact), err = calloc(n, sizeof *err), owner = malloc((size_t)n * sizeof *owner);
    parent = malloc(((size_t)th->ncmds + 1) * sizeof *parent);
    def_cache = calloc((size_t)th->ncmds + 1, sizeof *def_cache);
    ncache = th->ncmds;
    rgb_ours = malloc((size_t)n * 3), rgb_ref = malloc((size_t)n * 3);
    if (!pixels || !black || !map || !cov || !mask || !tmp || !text || !count || !exact || !err || !owner ||
        !parent || !def_cache || !rgb_ours || !rgb_ref) {
        fprintf(stderr, "svg_test: out of memory\n");
        goto out;
    }
    const float *xform = resvg ? frame_xform : NULL;
    if (render_ours(name, pixels, 0xFFFFFFFFu, w, h, xform, map) || render_ours(name, black, 0xFF000000u, w, h, xform, map))
        goto out;

    /* classes from the tree (svg_paint wrote only GR_INV and clip pointers);
     * parent[c] = innermost group open at command c */
    for (uint32_t i = 0; i < n; i++) owner[i] = -1;
    int32_t open_groups[SVG_MAX_GROUPS + 1];
    int depth = 0;
    for (uint32_t c = 0; c < th->ncmds; c++) {
        uint32_t kind = cmds[c].kind;
        if (kind < SVG_FILL || kind > SVG_POP_LAYER) {
            fprintf(stderr, "svg_test: %s: command %u kind %u\n", name, c, kind);
            goto out;
        }
        parent[c] = depth ? open_groups[depth - 1] : -1;
        if (kind == SVG_POP_CLIP || kind == SVG_POP_LAYER) {
            if (!depth) { fprintf(stderr, "svg_test: %s: command %u pops no group\n", name, c); goto out; }
            depth--;
            continue;
        }
        if (kind == SVG_PUSH_LAYER) {
            if (depth == SVG_MAX_GROUPS) { fprintf(stderr, "svg_test: %s: groups too deep\n", name); goto out; }
            open_groups[depth++] = (int32_t)c;
            continue;
        }
        uint64_t nl;
        uint32_t rule;
        if (kind == SVG_PUSH_CLIP) {
            if (depth == SVG_MAX_GROUPS) { fprintf(stderr, "svg_test: %s: groups too deep\n", name); goto out; }
            open_groups[depth++] = (int32_t)c;
            for (uint32_t k = 0; k < cmds[c].arg; k++) {
                struct svg_cmd e, scaled;
                clip_entry_command(tree, &cmds[c], k, &e);
                scaled_command(&e, sx, sy, &scaled);
                if (command_coverage(tree, &scaled, w, h, cov, &nl, &rule)) {
                    fprintf(stderr, "svg_test: %s: coverage of clip %u entry %u failed\n", name, c, k);
                    goto out;
                }
                span_coverage(lines, nl, rule, w, h, EXACT_ROWS, exact);
                for (uint32_t i = 0; i < n; i++) {
                    float e2 = fabsf(cov[i] / 255.0f - exact[i]);
                    if (e2 > err[i]) err[i] = e2;
                }
            }
            continue;
        }
        if (resvg && (cmds[c].flags & SVG_CF_TEXT)) {
            fprintf(stderr, "svg_test: %s: text command %u in a resvg-referenced fixture\n", name, c);
            goto out;
        }
        struct svg_cmd scaled;
        scaled_command(&cmds[c], sx, sy, &scaled);
        if (command_coverage(tree, &scaled, w, h, cov, &nl, &rule)) {
            fprintf(stderr, "svg_test: %s: coverage of command %u failed\n", name, c);
            goto out;
        }
        span_coverage(lines, nl, rule, w, h, EXACT_ROWS, exact);
        for (uint32_t i = 0; i < n; i++) {
            float e = fabsf(cov[i] / 255.0f - exact[i]);
            if (e > err[i]) err[i] = e;
        }
        for (uint32_t i = 0; i < n; i++) mask[i] = cov[i] != 0;
        if (cmds[c].flags & SVG_CF_TEXT)
            for (uint32_t i = 0; i < n; i++) text[i] |= mask[i];
        dilate(mask, tmp, w, h, 1);
        for (uint32_t i = 0; i < n; i++)
            if (mask[i]) {
                count[i] += count[i] < 2;
                owner[i] = (int32_t)c;
            }
    }
    if (depth) { fprintf(stderr, "svg_test: %s: %d groups left open\n", name, depth); goto out; }

    /* text pixels of the rsvg reference */
    if (has_text) {
        uint32_t tw, th2;
        if (write_file(stripped_svg, stripped, stripped_len) || rsvg_convert(stripped_svg, notext_png) ||
            read_png_rgba(notext_png, &notext, &tw, &th2) || tw != w || th2 != h) {
            fprintf(stderr, "svg_test: %s: rsvg-convert of the text-free copy failed\n", name);
            goto out;
        }
        for (uint32_t i = 0; i < n; i++) text[i] |= memcmp(ref + 4 * i, notext + 4 * i, 4) != 0;
    }
    dilate(text, tmp, w, h, 2);

    /* compare: mixed pixels in linear light over white (ours as rendered),
     * the others in the coverage domain */
    double sum = 0;
    uint32_t pure = 0;
    res->covm_excess = -255;
    for (uint32_t i = 0; i < n; i++) {
        const uint8_t *r = ref + 4 * i;
        double a = r[3] / 255.0, cd[3];
        int d = 0, dc = 0;
        double a_ours = ours_coverage_domain(black[i], pixels[i], cd);
        for (int k = 0; k < 3; k++) {
            uint8_t want = enc(dec_tab[r[k]] * a + (1 - a));
            uint8_t got = (uint8_t)(pixels[i] >> (8 * (2 - k)));
            rgb_ref[3 * i + k] = want;
            rgb_ours[3 * i + k] = got;
            int diff = abs((int)got - (int)want);
            if (diff > d) d = diff;
            double want_c = r[k] * a + 255 * (1 - a);
            diff = abs((int)floor(cd[k] + 0.5) - (int)floor(want_c + 0.5));
            if (diff > dc) dc = diff;
        }
        res->text += text[i];
        if (count[i] >= 2) {
            res->mixed++;
            if (!text[i] && d > res->mixed_max) res->mixed_max = d;
        } else if (err[i] * 255 > COVM_THRESHOLD) {
            res->covm++;
            if (!text[i]) {
                if (dc > res->covm_max) res->covm_max = dc;
                double excess = dc - 255.0 * err[i];
                if (excess > res->covm_excess) res->covm_excess = excess;
            }
        } else {
            pure++;
            sum += dc;
            if (text[i]) continue;
            if (dc > res->pure_raw_max) res->pure_raw_max = dc;
            if (dc <= PURE_MAX) {
                if (dc > res->pure_max) res->pure_max = dc;
                continue;
            }
            /* definition adjudication: ours within the gate of the true
             * geometry means the reference deviates */
            double a_def = 0;
            int known = 1;
            if (owner[i] >= 0) {
                const float *da = definition_alpha(tree, cmds, parent, owner[i], sx, sy, w, h, def_cache, exact);
                if (da) a_def = da[i];
                else known = 0;
            }
            if (known && fabs(a_ours - a_def) * 255 <= PURE_MAX) {
                res->adj++;
                if (fabs(a_ours - a_def) * 255 > res->adj_ours) res->adj_ours = fabs(a_ours - a_def) * 255;
                if (fabs(a - a_def) * 255 > res->adj_ref) res->adj_ref = fabs(a - a_def) * 255;
            } else if (dc > res->pure_max) {
                res->pure_max = dc;
            }
        }
    }
    res->pure_mean = pure ? sum / pure : 0;

    const char *outdir = getenv("SVG_TEST_OUT");
    if (outdir && *outdir) {
        char o[PATH_MAX];
        snprintf(leaf, sizeof leaf, "%s-ours.png", name);
        int bad = mkpath(o, outdir, leaf) || write_png_rgb(o, rgb_ours, w, h);
        snprintf(leaf, sizeof leaf, "%s-ref.png", name);
        if (bad || mkpath(o, outdir, leaf) || write_png_rgb(o, rgb_ref, w, h)) {
            fprintf(stderr, "svg_test: %s: cannot write PNGs to %s\n", name, outdir);
            goto out;
        }
    }

    int ok = res->pure_max <= PURE_MAX && res->pure_mean <= PURE_MEAN && res->mixed_max <= bound + MIXED_SLACK &&
             res->covm_excess <= COVM_SLACK && th->unsupported == 0;
    printf("svg_test: %-58s ref=%-5s pure mean %.3f max %3d (raw %3d, adjudicated %4u: ours-def %4.1f ref-def "
           "%5.1f)  mixed %6u max %3d  covm %5u max %3d excess %6.1f  text %6u  cmds %4u  unsupported %u%s\n", name,
           resvg ? "resvg" : "rsvg", res->pure_mean, res->pure_max, res->pure_raw_max, res->adj, res->adj_ours,
           res->adj_ref, res->mixed, res->mixed_max, res->covm, res->covm_max, res->covm_excess, res->text,
           th->ncmds, th->unsupported, ok ? "" : "  FAIL");
    fail = !ok;
out:
    free(src), free(stripped), free(ref), free(notext), free(rgb_ours), free(rgb_ref);
    free(cov), free(mask), free(tmp), free(text), free(count), free(exact), free(err), free(owner), free(parent);
    for (uint32_t c = 0; def_cache && c < ncache; c++) free(def_cache[c]);
    free(def_cache), free(pixels), free(black), free(map);
    return fail;
}

static int cmp_names(const void *a, const void *b)
{
    return strcmp(*(char *const *)a, *(char *const *)b);
}

int main(int argc, char **argv)
{
    if (argc != 3) {
        fprintf(stderr, "usage: svg_test <fixture-dir> <font-dir>\n");
        return 1;
    }
    char fontdir[PATH_MAX];
    if (!realpath(argv[2], fontdir)) { fprintf(stderr, "svg_test: %s: no such directory\n", argv[2]); return 1; }

    DIR *d = opendir(argv[1]);
    if (!d) { fprintf(stderr, "svg_test: %s: cannot open\n", argv[1]); return 1; }
    char **files = NULL;
    size_t nfiles = 0, cap = 0;
    for (struct dirent *e; (e = readdir(d));) {
        size_t l = strlen(e->d_name);
        if (l <= 4 || strcmp(e->d_name + l - 4, ".svg")) continue;
        if (nfiles == cap) {
            cap = cap ? cap * 2 : 128;
            char **grown = realloc(files, cap * sizeof *files);
            if (!grown) { fprintf(stderr, "svg_test: out of memory\n"); return 1; }
            files = grown;
        }
        if (!(files[nfiles++] = strdup(e->d_name))) { fprintf(stderr, "svg_test: out of memory\n"); return 1; }
    }
    closedir(d);
    if (!nfiles) { fprintf(stderr, "svg_test: no *.svg in %s\n", argv[1]); return 1; }
    qsort(files, nfiles, sizeof *files, cmp_names);

    /* REFERENCE_RESVG: "<fixture-name> <reason>" per line */
    char *resvg_list = NULL, list_path[PATH_MAX];
    size_t resvg_len;
    if (mkpath(list_path, argv[1], "REFERENCE_RESVG") || read_file(list_path, &resvg_list, &resvg_len)) {
        fprintf(stderr, "svg_test: cannot read %s/REFERENCE_RESVG\n", argv[1]);
        return 1;
    }
    uint8_t *use_resvg = calloc(nfiles, 1);
    if (!use_resvg) { fprintf(stderr, "svg_test: out of memory\n"); return 1; }
    for (char *line = resvg_list, *next; *line; line = next) {
        char *nl = strchr(line, '\n');
        next = nl ? nl + 1 : line + strlen(line);
        if (nl) *nl = 0;
        if (!*line) continue;
        char *sp = strchr(line, ' ');
        if (!sp || !sp[1]) { fprintf(stderr, "svg_test: REFERENCE_RESVG: no reason in \"%s\"\n", line); return 1; }
        *sp = 0;
        size_t k = 0, l = strlen(line);
        while (k < nfiles && !(strncmp(files[k], line, l) == 0 && strcmp(files[k] + l, ".svg") == 0)) k++;
        if (k == nfiles || use_resvg[k]) {
            fprintf(stderr, "svg_test: REFERENCE_RESVG: %s is not a fixture or is listed twice\n", line);
            return 1;
        }
        use_resvg[k] = 1;
    }
    free(resvg_list);

    for (int i = 0; i < 256; i++) dec_tab[i] = dec((uint32_t)i);
    bound = mixed_bound();
    printf("svg_test: sRGB-vs-linear single-blend bound B = %d LSB; gates: pure max <= %d, pure mean <= %.1f, "
           "mixed max <= %d, coverage-model |d| <= 255 |model - exact| + %d\n", bound, PURE_MAX, PURE_MEAN,
           bound + MIXED_SLACK, COVM_SLACK);

    const char *t = getenv("TMPDIR");
    snprintf(tmpdir, sizeof tmpdir, "%s/svg_test.XXXXXX", t && *t ? t : "/tmp");
    if (!mkdtemp(tmpdir)) { tmpdir[0] = 0; fprintf(stderr, "svg_test: mkdtemp failed\n"); return 1; }
    int failed = 0;
    if (write_fontconf(fontdir)) { fprintf(stderr, "svg_test: cannot write fonts.conf\n"); failed = 1; goto done; }

    if (render_init(1) != 0) { fprintf(stderr, "svg_test: render_init\n"); failed = 1; goto done; }
    faces = text_face_table();
    scratch = aligned_alloc(16, SCRATCH_BYTES);
    tree_buf = aligned_alloc(16, TREE_BYTES);
    if (!scratch || !tree_buf) { fprintf(stderr, "svg_test: out of memory\n"); failed = 1; goto done; }

    double worst_mean = 0, worst_excess = -255, worst_adj_ours = 0, worst_adj_ref = 0;
    int worst_pure = 0, worst_mixed = 0, worst_covm = 0;
    uint64_t adjudicated = 0;
    for (size_t i = 0; i < nfiles; i++) {
        struct result r;
        failed += run_fixture(argv[1], files[i], use_resvg[i], &r);
        if (r.pure_mean > worst_mean) worst_mean = r.pure_mean;
        if (r.pure_max > worst_pure) worst_pure = r.pure_max;
        if (r.mixed_max > worst_mixed) worst_mixed = r.mixed_max;
        if (r.covm_max > worst_covm) worst_covm = r.covm_max;
        if (r.covm_excess > worst_excess) worst_excess = r.covm_excess;
        adjudicated += r.adj;
        if (r.adj_ours > worst_adj_ours) worst_adj_ours = r.adj_ours;
        if (r.adj_ref > worst_adj_ref) worst_adj_ref = r.adj_ref;
    }
    printf("svg_test: %zu/%zu fixtures passed; worst pure mean %.3f, worst pure max %d, worst mixed max %d "
           "(bound %d), worst coverage-model max %d, excess %.1f (bound %d); %llu pure pixels adjudicated "
           "(worst ours-def %.1f, worst ref-def %.1f)\n", nfiles - (size_t)failed, nfiles, worst_mean, worst_pure,
           worst_mixed, bound + MIXED_SLACK, worst_covm, worst_excess, COVM_SLACK, (unsigned long long)adjudicated,
           worst_adj_ours, worst_adj_ref);
done:
    remove_tmpdir();
    for (size_t i = 0; i < nfiles; i++) free(files[i]);
    free(files);
    free(use_resvg);
    free(scratch), free(tree_buf);
    return failed ? 1 : 0;
}
