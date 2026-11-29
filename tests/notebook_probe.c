/* Notebook probe: Markdown rendering, notebook switching and persistence.
 *
 * Boots the workspace on a persistent private disk and checks the notebook
 * view of apps/notebook_view.asm and apps/notebook_layout.asm against the
 * pixels.  Elements are located by their ink, not by fixed rows:
 *   - `open /fixture.md` (tests/notebook/fixture.md) renders into notebook
 *     1 after its run cell.  The panels (COL_PANEL at the right edge of the
 *     content column) are, from the bottom: the prompt, the fenced code
 *     block and the run cell; the first ink band below the run cell is the
 *     H1 (Inter Bold 30 px: ink at least 20 px tall), the next one the
 *     paragraph.  Its words are split at blank column gaps; the bold span
 *     "bold words here" must carry more than 1.25 x the ink per word-box
 *     area of the regular sample "Regular words" (light ink on COL_BG).
 *     Between the paragraph and the code block the table grid (COL_BORDER)
 *     has 4 one-pixel vertical rules spanning the table and 4 one-pixel
 *     horizontal rules spanning its width (3 rows plus the bottom).
 *   - Super+2 prints "notebook 2": the strip's digit-2 cell is accent
 *     filled, digit 1 is not, and the canvas starts with the "Notebook 2"
 *     H1 and holds only the prompt panel.
 *   - Super+1 brings back the fixture: the canvas above the prompt matches
 *     the first screen pixel for pixel.
 *   - After the debounced save, the guest is paused (QEMU drains and
 *     flushes the disk), a second guest is prepared on a copy of the first
 *     guest's disk, the first is stopped and the second booted: notebook 1
 *     shows the same canvas again, so /notebook-1.md persisted.
 *   - Notebook 3 opens the disk's images, SVG, audio and video; every
 *     command prints its embed line.  With UI_SHOTS_DIR set the screens
 *     (fixture, notebook 2, after reboot and the media notebook from top to
 *     bottom, one per PgDn) are written there as PPM files.
 *
 * Every result is awaited on the serial console; each checked frame is taken
 * once two screendumps agree. */
#define _GNU_SOURCE
#include "qemu_probe.h"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define WHO "notebook probe"

/* apps/notebook.inc and apps/ui.asm geometry and colours */
enum { TOP_H = 40, STATUS_H = 28, MARGIN = 24, COLUMN_MAX = 920, STRIP_X = 156, STRIP_STEP = 26,
       STRIP_Y = 8, STRIP_W = 22, STRIP_H = 24, MAX_SPANS = 64 };
static const unsigned char COL_BG[3] = {0x10, 0x17, 0x21};
static const unsigned char COL_PANEL[3] = {0x1a, 0x26, 0x35};
static const unsigned char COL_ACCENT[3] = {0x72, 0xd9, 0xc6};
static const unsigned char COL_TEXT[3] = {0xe6, 0xed, 0xf4};
static const unsigned char COL_BORDER[3] = {0x34, 0x47, 0x5d};

/* Thresholds: the H1 ink height, the bold/regular ink ratio, the column
 * ink (in text-ink units) that starts a word, the blank columns that end
 * one. */
#define H1_MIN_INK 20
#define BOLD_RATIO 1.25
#define WORD_COLUMN_INK 0.08
#define WORD_GAP 4

static struct qp_guest *g;
static struct qp_serial *ser;
static struct qp_qmp *q;
static unsigned frame_w, frame_h; /* the first checked frame's mode */
static unsigned shot_seq;

static void key_event(const char *name, bool down)
{
    struct qp_events e = {0};
    qp_ev_key(&e, name, down);
    qp_inject(q, &e);
}

static void chord(const char *modifier, const char *name)
{
    key_event(modifier, true);
    qp_sleep(0.05);
    key_event(name, true);
    qp_sleep(0.05);
    key_event(name, false);
    qp_sleep(0.05);
    key_event(modifier, false);
}

static void press(const char *name)
{
    key_event(name, true);
    qp_sleep(0.05);
    key_event(name, false);
}

static void switch_notebook(unsigned digit)
{
    char key[2] = {(char)('0' + digit), 0}, line[16];
    snprintf(line, sizeof line, "notebook %u\n", digit);
    qp_clear(ser);
    chord("meta_l", key);
    if (!qp_wait(ser, line, 8.0, true)) {
        size_t len;
        const char *b = qp_buf(ser, &len);
        qp_fail(WHO ": Super+%u did not print '%.*s': %s", digit, (int)strlen(line) - 1, line,
                qp_tail(b, len, 400));
    }
}

static void save_frame(const char *name, const struct qp_frame *f)
{
    const char *dir = getenv("UI_SHOTS_DIR");
    if (!dir || !*dir) return;
    char out[PATH_MAX];
    snprintf(out, sizeof out, "%s/notebook-%02u-%s.ppm", dir, ++shot_seq, name);
    FILE *o = fopen(out, "wb");
    if (!o) qp_fail(WHO ": cannot write %s", out);
    fprintf(o, "P6\n%u %u\n255\n", f->width, f->height);
    if (fwrite(f->pixels, 3, (size_t)f->width * f->height, o) != (size_t)f->width * f->height || fclose(o))
        qp_fail(WHO ": cannot write %s", out);
    printf("%s: %s\n", WHO, out);
}

static void load_frame(const char *path, const char *name, struct qp_frame *f)
{
    const char *error;
    if (!qp_frame_load(path, f, &error)) qp_fail(WHO ": %s: %s", name, error);
}

/* Screendump until two consecutive frames in the workspace mode agree. */
static void stable_frame(const char *name, struct qp_frame *f)
{
    char a[PATH_MAX], b[PATH_MAX];
    snprintf(a, sizeof a, "%s/%s-a.ppm", qp_workspace(g), name);
    snprintf(b, sizeof b, "%s/%s.ppm", qp_workspace(g), name);
    double deadline = qp_now() + 10;
    qp_screendump(q, a);
    for (;;) {
        qp_sleep(0.15);
        qp_screendump(q, b);
        struct qp_frame fa, fb;
        load_frame(a, name, &fa);
        load_frame(b, name, &fb);
        bool mode = !frame_w || (fb.width == frame_w && fb.height == frame_h);
        bool same = fa.width == fb.width && fa.height == fb.height &&
                    !memcmp(fa.pixels, fb.pixels, (size_t)fa.width * fa.height * 3);
        qp_frame_free(&fa);
        if (same && mode) {
            *f = fb;
            break;
        }
        qp_frame_free(&fb);
        if (qp_now() >= deadline)
            qp_fail(WHO ": %s: the frame did not settle in the workspace mode", name);
        rename(b, a);
    }
    if (!frame_w) {
        frame_w = f->width;
        frame_h = f->height;
        if (frame_w < 2 * MARGIN + 400 || frame_h < TOP_H + STATUS_H + 400)
            qp_fail(WHO ": %ux%u is too small for the probe", frame_w, frame_h);
    }
    save_frame(name, f);
}

static const unsigned char *px(const struct qp_frame *f, unsigned x, unsigned y)
{
    return f->pixels + ((size_t)y * f->width + x) * 3;
}

static bool is(const struct qp_frame *f, unsigned x, unsigned y, const unsigned char c[3])
{
    return !memcmp(px(f, x, y), c, 3);
}

static double luma(const unsigned char *p) { return (2.0 * p[0] + 5.0 * p[1] + p[2]) / 8.0; }

/* Ink of a pixel in units of COL_TEXT drawn over COL_BG. */
static double ink(const struct qp_frame *f, unsigned x, unsigned y)
{
    double v = (luma(px(f, x, y)) - luma(COL_BG)) / (luma(COL_TEXT) - luma(COL_BG));
    return v < 0 ? 0 : v > 1 ? 1 : v;
}

struct span {
    unsigned a, b; /* [a, b) */
};

/* The content column, the panel runs at its right edge and the rows
 * holding text ink (a pixel brighter than mid-grey) inside it. */
struct view {
    unsigned x0, cw;
    unsigned npanels, nbands;
    struct span panels[MAX_SPANS], bands[MAX_SPANS];
};

static void add_span(struct span *list, unsigned *n, unsigned a, unsigned b, const char *what)
{
    if (*n == MAX_SPANS) qp_fail(WHO ": more than %d %s", MAX_SPANS, what);
    list[(*n)++] = (struct span){a, b};
}

static void scan_view(const struct qp_frame *f, struct view *v)
{
    memset(v, 0, sizeof *v);
    v->cw = f->width - 2 * MARGIN < COLUMN_MAX ? f->width - 2 * MARGIN : COLUMN_MAX;
    v->x0 = (f->width - v->cw) / 2;
    unsigned top = TOP_H, bottom = f->height - STATUS_H;
    unsigned ps = 0, bs = 0;
    bool in_panel = false, in_band = false;
    for (unsigned y = top; y <= bottom; y++) {
        bool panel = y < bottom && is(f, v->x0 + v->cw - 2, y, COL_PANEL);
        bool band = false;
        for (unsigned x = v->x0; y < bottom && x < v->x0 + v->cw && !band; x++)
            band = luma(px(f, x, y)) > 128;
        if (panel && !in_panel) ps = y;
        if (!panel && in_panel) add_span(v->panels, &v->npanels, ps, y, "panels");
        if (band && !in_band) bs = y;
        if (!band && in_band) add_span(v->bands, &v->nbands, bs, y, "ink bands");
        in_panel = panel;
        in_band = band;
    }
}

/* First ink band starting at or below y. */
static const struct span *band_from(const struct view *v, unsigned y, const char *what)
{
    for (unsigned i = 0; i < v->nbands; i++)
        if (v->bands[i].a >= y) return &v->bands[i];
    qp_fail(WHO ": no ink band for %s below y=%u", what, y);
}

struct fixture {
    struct view v;
    struct span run, code, prompt, heading, para;
    double regular, bold;
    unsigned vrules, hrules, table_w, table_h;
};

/* Ink per area over the word boxes [first, last] of the band. */
static double word_density(const struct qp_frame *f, struct span band, const struct span *words, unsigned first,
                           unsigned last)
{
    double sum = 0;
    unsigned area = 0;
    for (unsigned i = first; i <= last; i++) {
        for (unsigned y = band.a; y < band.b; y++)
            for (unsigned x = words[i].a; x < words[i].b; x++) sum += ink(f, x, y);
        area += (words[i].b - words[i].a) * (band.b - band.a);
    }
    return sum / area;
}

static void check_fixture(const char *screen, const struct qp_frame *f, struct fixture *r)
{
    struct view *v = &r->v;
    scan_view(f, v);
    if (v->npanels < 3)
        qp_fail(WHO ": %s: %u panels in the content column, expected the run cell, the code block and the "
                "prompt",
                screen, v->npanels);
    r->run = v->panels[v->npanels - 3];
    r->code = v->panels[v->npanels - 2];
    r->prompt = v->panels[v->npanels - 1];

    /* H1 */
    r->heading = *band_from(v, r->run.b, "the H1");
    unsigned hh = r->heading.b - r->heading.a;
    if (hh < H1_MIN_INK)
        qp_fail(WHO ": %s: H1 ink is %u px tall (y %u-%u), expected at least %u", screen, hh, r->heading.a,
                r->heading.b, H1_MIN_INK);

    /* paragraph words: Regular words then **bold words here** and *italic
     * words* and `code`. */
    r->para = *band_from(v, r->heading.b, "the paragraph");
    if (r->para.b > r->code.a) qp_fail(WHO ": %s: the paragraph band is not above the code block", screen);
    struct span words[MAX_SPANS];
    unsigned nwords = 0, gap = 0;
    bool in_word = false;
    for (unsigned x = v->x0; x < v->x0 + v->cw; x++) {
        double col = 0;
        for (unsigned y = r->para.a; y < r->para.b; y++) col += ink(f, x, y);
        if (col > WORD_COLUMN_INK) {
            if (!in_word) add_span(words, &nwords, x, x + 1, "words");
            words[nwords - 1].b = x + 1;
            in_word = true;
            gap = 0;
        } else if (in_word && ++gap >= WORD_GAP) {
            in_word = false;
        }
    }
    if (nwords != 11) {
        printf("%s: paragraph words:", screen);
        for (unsigned i = 0; i < nwords; i++) printf(" %u-%u", words[i].a, words[i].b);
        printf("\n");
        qp_fail(WHO ": %s: the paragraph (y %u-%u) splits into %u words, expected 11", screen, r->para.a,
                r->para.b, nwords);
    }
    r->regular = word_density(f, r->para, words, 0, 1);
    r->bold = word_density(f, r->para, words, 3, 5);
    if (!(r->bold > BOLD_RATIO * r->regular))
        qp_fail(WHO ": %s: bold ink %.3f per px is not more than %.2f x the regular %.3f", screen, r->bold,
                BOLD_RATIO, r->regular);

    /* table grid between the paragraph and the code block */
    unsigned tx0 = UINT_MAX, tx1 = 0, ty0 = UINT_MAX, ty1 = 0;
    for (unsigned y = r->para.b; y < r->code.a; y++)
        for (unsigned x = v->x0; x < v->x0 + v->cw; x++)
            if (is(f, x, y, COL_BORDER)) {
                if (x < tx0) tx0 = x;
                if (x > tx1) tx1 = x;
                if (y < ty0) ty0 = y;
                if (y > ty1) ty1 = y;
            }
    if (tx0 == UINT_MAX) qp_fail(WHO ": %s: no table grid between the paragraph and the code block", screen);
    r->table_w = tx1 + 1 - tx0;
    r->table_h = ty1 + 1 - ty0;
    unsigned last = 0;
    r->vrules = r->hrules = 0;
    for (unsigned x = tx0; x <= tx1; x++) {
        bool rule = true;
        for (unsigned y = ty0; y <= ty1 && rule; y++) rule = is(f, x, y, COL_BORDER);
        if (!rule) continue;
        if (r->vrules && x == last + 1)
            qp_fail(WHO ": %s: vertical table rules at x=%u and x=%u: wider than 1 px", screen, last, x);
        r->vrules++;
        last = x;
    }
    for (unsigned y = ty0; y <= ty1; y++) {
        bool rule = true;
        for (unsigned x = tx0; x <= tx1 && rule; x++) rule = is(f, x, y, COL_BORDER);
        if (!rule) continue;
        if (r->hrules && y == last + 1)
            qp_fail(WHO ": %s: horizontal table rules at y=%u and y=%u: wider than 1 px", screen, last, y);
        r->hrules++;
        last = y;
    }
    if (r->vrules != 4 || r->hrules != 4)
        qp_fail(WHO ": %s: table %ux%u at (%u,%u) has %u vertical and %u horizontal 1 px rules, expected 4 and 4",
                screen, r->table_w, r->table_h, tx0, ty0, r->vrules, r->hrules);
    if (tx0 != v->x0) qp_fail(WHO ": %s: the table starts at x=%u, not the column edge %u", screen, tx0, v->x0);
    printf("%s: column %u+%u, H1 ink y %u-%u (%u px), bold %.3f / regular %.3f ink per px = %.2f, table %ux%u "
           "with %u+%u rules\n",
           screen, v->x0, v->cw, r->heading.a, r->heading.b, hh, r->bold, r->regular, r->bold / r->regular,
           r->table_w, r->table_h, r->vrules, r->hrules);
}

/* The canvas rows [TOP_H, until) of two frames agree. */
static void require_same_canvas(const char *screen, const struct qp_frame *f, const struct qp_frame *ref,
                                unsigned until)
{
    unsigned differ = 0, fx = 0, fy = 0;
    for (unsigned y = TOP_H; y < until; y++)
        for (unsigned x = 0; x < f->width; x++)
            if (memcmp(px(f, x, y), px(ref, x, y), 3) && !differ++) fx = x, fy = y;
    if (differ)
        qp_fail(WHO ": %s: %u canvas pixels above y=%u differ from the fixture screen (first at %u,%u)", screen,
                differ, until, fx, fy);
}

/* Pixels of colour c in the strip cell of digit d. */
static unsigned strip_count(const struct qp_frame *f, unsigned d, const unsigned char c[3])
{
    unsigned n = 0, x0 = STRIP_X + STRIP_STEP * d;
    for (unsigned y = STRIP_Y; y < STRIP_Y + STRIP_H; y++)
        for (unsigned x = x0; x < x0 + STRIP_W; x++) n += is(f, x, y, c);
    return n;
}

static unsigned require_current(const char *screen, const struct qp_frame *f, unsigned digit)
{
    unsigned area = STRIP_W * STRIP_H, filled = strip_count(f, digit, COL_ACCENT);
    if (filled * 2 < area)
        qp_fail(WHO ": %s: digit-%u strip cell has %u of %u accent pixels, expected it filled", screen, digit,
                filled, area);
    for (unsigned d = 0; d < 10; d++) {
        if (d == digit) continue;
        unsigned other = strip_count(f, d, COL_ACCENT);
        if (other) qp_fail(WHO ": %s: digit-%u strip cell has %u accent pixels but is not current", screen, d, other);
    }
    return filled;
}

static void open_fixture_checked(void)
{
    size_t len;
    const char *out = qp_command(ser, "open /fixture.md", 15.0, &len);
    if (!qp_contains(out, len, "# Fixture Heading\n"))
        qp_fail(WHO ": open /fixture.md did not print the document: %s", qp_tail(out, len, 400));
}

static void media_command(const char *cmd, const char *embed)
{
    size_t len;
    const char *out = qp_command(ser, cmd, 30.0, &len);
    if (!qp_contains(out, len, embed))
        qp_fail(WHO ": '%s' did not print '%s': %s", cmd, embed, qp_tail(out, len, 400));
}

static bool same_panels(const struct view *a, const struct view *b)
{
    return a->npanels == b->npanels && !memcmp(a->panels, b->panels, a->npanels * sizeof *a->panels);
}

/* Notebook 3: images, SVG, audio and video; shots from the top, one per
 * PgDn until the panels stop moving.  Returns the number of shots. */
static unsigned media_notebook(void)
{
    switch_notebook(3);
    media_command("open /photo.jpg", "![image](/photo.jpg)\n");
    media_command("open /photo.webp", "![image](/photo.webp)\n");
    media_command("open /anim.gif", "![image](/anim.gif)\n");
    media_command("open /drawing.svg", "![svg](/drawing.svg)\n");
    media_command("play /tone.wav", "![audio](/tone.wav)\n");
    media_command("play /bbb.webm", "![video](/bbb.webm)\n");
    qp_sleep(3.0);
    chord("ctrl", "home");
    qp_sleep(0.6);
    struct view prev = {0}, cur;
    unsigned shots = 0;
    for (; shots < 16; shots++) {
        char path[PATH_MAX], name[32];
        snprintf(path, sizeof path, "%s/media.ppm", qp_workspace(g));
        snprintf(name, sizeof name, "media-%u", shots);
        qp_screendump(q, path);
        struct qp_frame f;
        load_frame(path, name, &f);
        if (f.width != frame_w || f.height != frame_h)
            qp_fail(WHO ": %s: %ux%u frame, expected %ux%u", name, f.width, f.height, frame_w, frame_h);
        scan_view(&f, &cur);
        if (shots && same_panels(&prev, &cur)) {
            qp_frame_free(&f);
            break;
        }
        save_frame(name, &f);
        qp_frame_free(&f);
        prev = cur;
        press("pgdn");
        qp_sleep(0.6);
    }
    if (shots < 2) qp_fail(WHO ": the media notebook did not scroll (%u screens)", shots);
    return shots;
}

static void boot(const char *name, const struct qp_options *opt, bool launch_only)
{
    if (!launch_only) g = qp_start(name, opt);
    ser = qp_serial(g, false);
    if (!qp_wait(ser, "$ ok\n", 45.0, true)) qp_fail(WHO ": %s: guest did not boot", name);
    q = qp_qmp(g);
}

int main(void)
{
    struct qp_options opt = {.startup_timeout = 30.0, .no_multitouch = true, .persistent = true};
    boot("notebook", &opt, false);
    struct qp_frame fixture_frame, f;
    struct fixture fx, again;

    /* notebook 1: the fixture rendered after its run cell */
    open_fixture_checked();
    stable_frame("fixture", &fixture_frame);
    check_fixture("fixture", &fixture_frame, &fx);
    unsigned accent1 = require_current("fixture", &fixture_frame, 1);

    /* notebook 2: a fresh notebook with its heading */
    switch_notebook(2);
    stable_frame("notebook-2", &f);
    unsigned accent2 = require_current("notebook-2", &f, 2);
    struct view v2;
    scan_view(&f, &v2);
    if (!v2.nbands || v2.bands[0].a >= TOP_H + 40 || v2.bands[0].b - v2.bands[0].a < H1_MIN_INK)
        qp_fail(WHO ": notebook-2: no H1 ink of at least %u px near the canvas top (first band y %u-%u)",
                H1_MIN_INK, v2.nbands ? v2.bands[0].a : 0, v2.nbands ? v2.bands[0].b : 0);
    if (v2.npanels != 1)
        qp_fail(WHO ": notebook-2: %u panels, expected only the prompt", v2.npanels);
    printf("notebook-2: H1 ink y %u-%u, strip digit 2 has %u accent pixels\n", v2.bands[0].a, v2.bands[0].b,
           accent2);
    qp_frame_free(&f);

    /* back to notebook 1 */
    switch_notebook(1);
    stable_frame("notebook-1", &f);
    require_current("notebook-1", &f, 1);
    check_fixture("notebook-1", &f, &again);
    require_same_canvas("notebook-1", &f, &fixture_frame, fx.prompt.a);
    qp_frame_free(&f);

    /* reboot on the same disk once the debounced save is due */
    qp_sleep(1.5);
    qp_json_free(qp_qmp_cmd(q, "{\"execute\":\"stop\"}"));
    struct qp_options again_opt = opt;
    again_opt.disk_source = qp_disk(g);
    struct qp_guest *first = g;
    g = qp_prepare("notebook-reboot", &again_opt);
    qp_stop(first);
    qp_launch(g);
    boot("notebook-reboot", &again_opt, true);
    stable_frame("reboot", &f);
    require_current("reboot", &f, 1);
    check_fixture("reboot", &f, &again);
    require_same_canvas("reboot", &f, &fixture_frame, fx.prompt.a);
    qp_frame_free(&f);

    unsigned media = media_notebook();
    qp_stop(g);

    printf("%s: PASS H1 %u px, bold/regular ink %.3f/%.3f = %.2f, table %ux%u with %u+%u 1 px rules, strip "
           "accent %u/%u px, notebook 1 restored after switch and reboot, %u media screens\n",
           WHO, fx.heading.b - fx.heading.a, fx.bold, fx.regular, fx.bold / fx.regular, fx.table_w, fx.table_h,
           fx.vrules, fx.hrules, accent1, accent2, media);
    qp_frame_free(&fixture_frame);
    return 0;
}
