/* UI fit probe: every workspace screen lays out inside its chrome at
 * several display sizes.
 *
 * At each display size (the boot mode, then graphics-resize to 1024x768,
 * 640x400 and 1920x1080) the probe captures three screens: the notebook
 * after wrapped command output and a rendered Markdown document, the command
 * palette, and the editor on a code document with a line wider than the
 * column.  On each screendump it checks the layout rules of apps/ui.asm,
 * apps/notebook_view.asm and apps/command_palette.inc against the pixels:
 *   - top bar: the rows above and below the buttons, the left margin, the
 *     gap between the title and the notebook strip, the gaps between the
 *     strip's digit cells and between the strip and the right-hand buttons
 *     keep COL_TOP; every digit cell keeps its fill (COL_ACCENT for the
 *     shown notebook, COL_PANEL otherwise) on a 3-pixel frame, and so do
 *     Commands (or Save, Undo and Close in the editor), so no Inter label
 *     (13 px/em) reaches an edge;
 *   - status bar: its top and bottom 4 rows and both 12-pixel margins keep
 *     COL_TOP, so the key-hint label fits;
 *   - canvas: everything outside the centred content column (at most 920
 *     pixels, 24-pixel margins) is COL_BG, so no block, prompt or editor
 *     line spills; the palette overlay is excluded there and checked on its
 *     own: whole 1-pixel COL_BORDER frame, COL_PANEL padding above the
 *     title, right of the selection and below the last result row;
 *   - text lines: the column (or the palette panel) holds at least the
 *     expected number of separate ink bands, so lines wrap instead of
 *     overprinting.
 *
 * With UI_SHOTS_DIR set, every screendump is copied there as
 * <screen>-<W>x<H>.ppm.
 *
 * Fixed delays pace injected keys; every result is awaited on the serial
 * console, and each frame is taken once two screendumps agree. */
#define _GNU_SOURCE
#include "qemu_probe.h"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define WHO "ui fit probe"

/* apps/ui.asm, apps/notebook.inc, apps/command_palette.inc */
enum { TOP_H = 40, STATUS_H = 28, MARGIN = 24, COLUMN_MAX = 920, EDGE = 12, STRIP_X = 156, DIGIT_W = 26,
       DIGITS = 10, BUTTON_Y = 8, BUTTON_H = 24, COMMAND_W = 160, EDITOR_W = 60, EDITOR_STEP = 64,
       FRAME = 3, PALETTE_W = 640, PALETTE_Y = TOP_H + 8, PALETTE_H = 11 * 24 + 16, PALETTE_SHADOW = 6,
       PALETTE_LAST_ROW_END = 8 + 3 * 24 + 8 * 24 };
static const unsigned char COL_BG[3] = {0x10, 0x17, 0x21};
static const unsigned char COL_PANEL[3] = {0x1a, 0x26, 0x35};
static const unsigned char COL_TOP[3] = {0x11, 0x1e, 0x2d};
static const unsigned char COL_BORDER[3] = {0x34, 0x47, 0x5d};
static const unsigned char COL_ACCENT[3] = {0x72, 0xd9, 0xc6};

static struct qp_serial *ser;
static struct qp_qmp *q;
static struct qp_guest *g;
static int failures;

static void key_event(const char *name, bool down)
{
    struct qp_events e = {0};
    qp_ev_key(&e, name, down);
    qp_inject(q, &e);
}

static void combo(const char *name)
{
    key_event("ctrl", true);
    qp_sleep(0.05);
    key_event(name, true);
    qp_sleep(0.05);
    key_event(name, false);
    qp_sleep(0.05);
    key_event("ctrl", false);
}

static void press(const char *name)
{
    key_event(name, true);
    qp_sleep(0.05);
    key_event(name, false);
}

static void command(const char *cmd, const char *expect)
{
    qp_clear(ser);
    qp_send_str(ser, cmd);
    qp_send_str(ser, "\n");
    if (!qp_wait(ser, expect, 20.0, true)) {
        size_t len;
        const char *b = qp_buf(ser, &len);
        qp_fail(WHO ": '%s' did not produce '%s': %s", cmd, expect, qp_tail(b, len, 400));
    }
}

static const unsigned char *px(const struct qp_frame *f, unsigned x, unsigned y)
{
    return f->pixels + ((size_t)y * f->width + x) * 3;
}

/* Screendump until two consecutive frames agree (rendering settled). */
static void stable_frame(const char *name, struct qp_frame *f)
{
    char a[PATH_MAX], b[PATH_MAX];
    snprintf(a, sizeof a, "%s/%s-a.ppm", qp_workspace(g), name);
    snprintf(b, sizeof b, "%s/%s.ppm", qp_workspace(g), name);
    double deadline = qp_now() + 5;
    qp_screendump(q, a);
    for (;;) {
        qp_sleep(0.15);
        qp_screendump(q, b);
        struct qp_frame fa, fb;
        const char *error;
        if (!qp_frame_load(a, &fa, &error)) qp_fail(WHO ": %s: %s", name, error);
        if (!qp_frame_load(b, &fb, &error)) qp_fail(WHO ": %s: %s", name, error);
        bool same = fa.width == fb.width && fa.height == fb.height &&
                    !memcmp(fa.pixels, fb.pixels, (size_t)fa.width * fa.height * 3);
        qp_frame_free(&fa);
        if (same) {
            *f = fb;
            break;
        }
        qp_frame_free(&fb);
        if (qp_now() >= deadline) qp_fail(WHO ": %s: the frame did not settle", name);
        rename(b, a);
    }
    const char *dir = getenv("UI_SHOTS_DIR");
    if (dir && *dir) {
        char out[PATH_MAX];
        snprintf(out, sizeof out, "%s/%s-%ux%u.ppm", dir, name, f->width, f->height);
        FILE *o = fopen(out, "wb");
        if (!o) qp_fail(WHO ": cannot write %s", out);
        fprintf(o, "P6\n%u %u\n255\n", f->width, f->height);
        fwrite(f->pixels, 3, (size_t)f->width * f->height, o);
        fclose(o);
        printf("%s: %s\n", WHO, out);
    }
}

/* Excluded rectangle (the palette overlay with its shadow), empty when
 * ex_x1 == 0. */
static long ex_x0, ex_y0, ex_x1, ex_y1;

static bool excluded(long x, long y) { return x >= ex_x0 && x < ex_x1 && y >= ex_y0 && y < ex_y1; }

/* Every pixel of [x0,x1) x [y0,y1) inside the frame and outside the
 * excluded rectangle has colour c. */
static void require_fill(const struct qp_frame *f, const char *screen, const char *what, long x0, long y0,
                         long x1, long y1, const unsigned char c[3])
{
    for (long y = y0 < 0 ? 0 : y0; y < y1 && y < (long)f->height; y++)
        for (long x = x0 < 0 ? 0 : x0; x < x1 && x < (long)f->width; x++) {
            if (excluded(x, y)) continue;
            const unsigned char *p = px(f, (unsigned)x, (unsigned)y);
            if (memcmp(p, c, 3)) {
                printf("FAIL %s %ux%u: %s: pixel (%ld,%ld) is %02x%02x%02x, expected %02x%02x%02x\n", screen,
                       f->width, f->height, what, x, y, p[0], p[1], p[2], c[0], c[1], c[2]);
                failures++;
                return;
            }
        }
}

/* The 3-pixel frame of a button [x, x+w) x [BUTTON_Y, BUTTON_Y+BUTTON_H)
 * keeps the button's fill. */
static void require_button(const struct qp_frame *f, const char *screen, const char *what, long x, long w,
                           const unsigned char c[3])
{
    char label[96];
    snprintf(label, sizeof label, "%s top edge", what);
    require_fill(f, screen, label, x, BUTTON_Y, x + w, BUTTON_Y + FRAME, c);
    snprintf(label, sizeof label, "%s bottom edge", what);
    require_fill(f, screen, label, x, BUTTON_Y + BUTTON_H - FRAME, x + w, BUTTON_Y + BUTTON_H, c);
    snprintf(label, sizeof label, "%s left edge", what);
    require_fill(f, screen, label, x, BUTTON_Y, x + FRAME, BUTTON_Y + BUTTON_H, c);
    snprintf(label, sizeof label, "%s right edge", what);
    require_fill(f, screen, label, x + w - FRAME, BUTTON_Y, x + w, BUTTON_Y + BUTTON_H, c);
}

static bool ink(const unsigned char *p) { return p[0] > 0x80 || p[1] > 0x80 || p[2] > 0x80; }

/* Separate bands of pixel rows holding ink in [x0,x1) x [y0,y1). */
static unsigned ink_bands(const struct qp_frame *f, long x0, long y0, long x1, long y1)
{
    unsigned n = 0;
    bool in = false;
    for (long y = y0; y < y1; y++) {
        bool any = false;
        for (long x = x0; x < x1 && !any; x++) any = ink(px(f, (unsigned)x, (unsigned)y));
        if (any && !in) n++;
        in = any;
    }
    return n;
}

enum screen_kind { SCREEN_NOTEBOOK, SCREEN_PALETTE, SCREEN_EDITOR };

static void check_screen(const char *screen, enum screen_kind kind, const struct qp_frame *f, unsigned min_bands,
                         unsigned shown)
{
    long w = f->width, h = f->height;
    long colw = w - 2 * MARGIN < COLUMN_MAX ? w - 2 * MARGIN : COLUMN_MAX, colx = (w - colw) / 2;
    long palx = (w - PALETTE_W) / 2 < 0 ? 0 : (w - PALETTE_W) / 2;
    ex_x1 = 0;

    /* top bar */
    long right = kind == SCREEN_EDITOR ? w - EDGE - 3 * EDITOR_STEP : w - EDGE - COMMAND_W;
    require_fill(f, screen, "top bar above the buttons", 0, 0, w, BUTTON_Y, COL_TOP);
    require_fill(f, screen, "top bar below the buttons", 0, BUTTON_Y + BUTTON_H, w, TOP_H, COL_TOP);
    require_fill(f, screen, "top bar left margin", 0, BUTTON_Y, EDGE, BUTTON_Y + BUTTON_H, COL_TOP);
    require_fill(f, screen, "gap between the title and the strip", STRIP_X - 24, BUTTON_Y, STRIP_X,
                 BUTTON_Y + BUTTON_H, COL_TOP);
    for (unsigned d = 0; d < DIGITS; d++) {
        long x = STRIP_X + d * DIGIT_W;
        char what[32];
        snprintf(what, sizeof what, "notebook digit %u", d);
        require_button(f, screen, what, x, DIGIT_W - 4, d == shown ? COL_ACCENT : COL_PANEL);
        require_fill(f, screen, "gap between digit cells", x + DIGIT_W - 4, BUTTON_Y, x + DIGIT_W,
                     BUTTON_Y + BUTTON_H, COL_TOP);
    }
    require_fill(f, screen, "top bar between the strip and the buttons", STRIP_X + DIGITS * DIGIT_W, BUTTON_Y,
                 right, BUTTON_Y + BUTTON_H, COL_TOP);
    if (kind == SCREEN_EDITOR) {
        static const char *const names[] = {"Save", "Undo", "Close"};
        for (int i = 0; i < 3; i++) {
            long x = right + i * EDITOR_STEP;
            require_button(f, screen, names[i], x, EDITOR_W, COL_PANEL);
            require_fill(f, screen, "gap after an editor button", x + EDITOR_W, BUTTON_Y, x + EDITOR_STEP,
                         BUTTON_Y + BUTTON_H, COL_TOP);
        }
    } else {
        require_button(f, screen, "Commands", right, COMMAND_W, COL_PANEL);
    }
    require_fill(f, screen, "top bar right margin", w - EDGE, BUTTON_Y, w, BUTTON_Y + BUTTON_H, COL_TOP);

    /* status bar */
    require_fill(f, screen, "status bar above its label", 0, h - STATUS_H, w, h - STATUS_H + 4, COL_TOP);
    require_fill(f, screen, "status bar below its label", 0, h - 4, w, h, COL_TOP);
    require_fill(f, screen, "status bar left margin", 0, h - STATUS_H, EDGE, h, COL_TOP);
    require_fill(f, screen, "status bar right margin", w - EDGE, h - STATUS_H, w, h, COL_TOP);
    if (ink_bands(f, EDGE, h - STATUS_H, w - EDGE, h) != 1) {
        printf("FAIL %s %ldx%ld: the status label is not one line\n", screen, w, h);
        failures++;
    }

    /* canvas outside the content column */
    if (kind == SCREEN_PALETTE) {
        ex_x0 = palx - 1, ex_y0 = PALETTE_Y - 1;
        ex_x1 = palx + PALETTE_W + 1 + PALETTE_SHADOW, ex_y1 = PALETTE_Y + PALETTE_H + 1 + PALETTE_SHADOW;
    }
    require_fill(f, screen, "canvas left of the column", 0, TOP_H, colx, h - STATUS_H, COL_BG);
    require_fill(f, screen, "canvas right of the column", colx + colw, TOP_H, w, h - STATUS_H, COL_BG);
    ex_x1 = 0;

    unsigned bands;
    if (kind == SCREEN_PALETTE) {
        long py = PALETTE_Y, px1 = palx + PALETTE_W;
        require_fill(f, screen, "palette top border", palx - 1, py - 1, px1 + 1, py, COL_BORDER);
        require_fill(f, screen, "palette bottom border", palx - 1, py + PALETTE_H, px1 + 1, py + PALETTE_H + 1,
                     COL_BORDER);
        if (palx > 0) require_fill(f, screen, "palette left border", palx - 1, py, palx, py + PALETTE_H, COL_BORDER);
        if (px1 < w) require_fill(f, screen, "palette right border", px1, py, px1 + 1, py + PALETTE_H, COL_BORDER);
        require_fill(f, screen, "palette padding above the title", palx, py, px1, py + 8, COL_PANEL);
        require_fill(f, screen, "palette padding right of the rows", px1 - 4, py, px1, py + PALETTE_H, COL_PANEL);
        require_fill(f, screen, "palette padding below the rows", palx, py + PALETTE_LAST_ROW_END, px1,
                     py + PALETTE_H, COL_PANEL);
        bands = ink_bands(f, palx, py, px1, py + PALETTE_H);
    } else {
        bands = ink_bands(f, colx, TOP_H, colx + colw, h - STATUS_H);
    }
    printf("%s %ldx%ld: column x=%ld w=%ld, %u text bands\n", screen, w, h, colx, colw, bands);
    if (bands < min_bands) {
        printf("FAIL %s %ldx%ld: %u separate text bands, expected at least %u\n", screen, w, h, bands, min_bands);
        failures++;
    }
}

static void hex_arg(struct qp_str *s, const char *text)
{
    for (const char *c = text; *c; c++) qp_str_printf(s, "%02x", (unsigned char)*c);
}

/* The editor owns the top bar: Save, Undo and Close replace Commands.  The
 * gap between Undo and Close lies inside Commands, so it is COL_TOP only
 * while the editor is open (at every width, the strip never reaches it). */
static void editor_shown(bool open, const char *message)
{
    char path[PATH_MAX];
    snprintf(path, sizeof path, "%s/probe.ppm", qp_workspace(g));
    double deadline = qp_now() + 8;
    for (;;) {
        struct qp_frame f;
        const char *error;
        qp_screendump(q, path);
        if (!qp_frame_load(path, &f, &error)) qp_fail(WHO ": screendump: %s", error);
        bool done = !memcmp(px(&f, f.width - EDGE - EDITOR_STEP - 2, BUTTON_Y + 1), open ? COL_TOP : COL_PANEL, 3);
        qp_frame_free(&f);
        if (done) return;
        if (qp_now() >= deadline) qp_fail(WHO ": %s", message);
        qp_sleep(0.05);
    }
}

static void screens(void)
{
    struct qp_frame f;

    /* notebook: wrapped output, a one-line result, rendered Markdown */
    command("notebook-clear", "notebook-clear\n$ ");
    command("help", "\n$ ");
    command("system-overview", "ring 0");
    command("read-document /fixture.md", "\n$ ");
    stable_frame("notebook", &f);
    check_screen("notebook", SCREEN_NOTEBOOK, &f, 6, 1);
    qp_frame_free(&f);

    combo("p");
    if (!qp_wait(ser, "COMMAND PALETTE\n", 8.0, true)) qp_fail(WHO ": the palette did not open");
    stable_frame("palette", &f);
    /* title, key hints, search line, 8 result rows */
    check_screen("palette", SCREEN_PALETTE, &f, 11, 1);
    qp_frame_free(&f);
    press("esc");
    if (!qp_wait(ser, "$ ", 8.0, true)) qp_fail(WHO ": the palette did not close");

    qp_send_str(ser, "edit /fit.asm\n");
    if (!qp_wait(ser, "edit /fit.asm\n", 8.0, true)) qp_fail(WHO ": edit was not echoed");
    editor_shown(true, "the editor did not open");
    stable_frame("editor", &f);
    /* 10 source lines, the last one wrapping at every column width */
    check_screen("editor", SCREEN_EDITOR, &f, 11, 1);
    qp_frame_free(&f);
    combo("q");
    if (!qp_wait(ser, "$ ", 8.0, true)) qp_fail(WHO ": the editor did not close");
    editor_shown(false, "the editor toolbar stayed after closing");
}

int main(void)
{
    struct qp_options opt = {.startup_timeout = 30.0, .no_multitouch = true};
    g = qp_start("ui-fit", &opt);
    ser = qp_serial(g, false);
    if (!qp_wait(ser, "$ ok\n", 45.0, true)) qp_fail(WHO ": guest did not boot");
    q = qp_qmp(g);

    static const char code[] =
        "; fit.asm - styled source sample\n"
        "format ELF64\n"
        "section '.text' executable\n"
        "public start\n"
        "start:\n"
        "    lea rdi, [message]      ; -> \"caf\xc3\xa9 \xce\xbb \xd0\x96\"\n"
        "; mixed: caf\xc3\xa9 \xce\xb1\xce\xb2\xce\xb3 \xd0\x96\xd0\xb8\xd0\xb7\xd0\xbd\xd1\x8c e\xcc\x81 "
        "\xe4\xb8\x80 |\n"
        "    mov ecx, 0x1F           ; != <= >= =>\n"
        "    ret\n"
        "; a comment line wider than the widest column wraps inside it instead of running past the column "
        "edge into the canvas margin\n";
    struct qp_str cmd = {0};
    qp_str_put(&cmd, "import /fit.asm ", 16);
    hex_arg(&cmd, code);
    command(cmd.data, "imported\n$ ");

    static const unsigned sizes[][2] = {{0, 0}, {1024, 768}, {640, 400}, {1920, 1080}};
    for (size_t i = 0; i < sizeof sizes / sizeof *sizes; i++) {
        if (sizes[i][0]) {
            char line[64];
            snprintf(line, sizeof line, "graphics-resize %u %u", sizes[i][0], sizes[i][1]);
            command(line, "graphics resized\n$ ");
        }
        screens();
    }

    qp_stop(g);
    if (failures) qp_fail(WHO ": %d layout rule(s) violated", failures);
    puts("ui fit probe: PASS");
    return 0;
}
