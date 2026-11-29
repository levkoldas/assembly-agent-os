/* Regression probe for notebook output wrapping, shell line editing and
 * editor control shortcuts.
 *
 * Long command output must wrap into separate text lines of its output block
 * (not overwrite one line or spill out of the content column), history
 * recall and completion must keep the line intact, and the editor's Ctrl+S /
 * Ctrl+Q shortcuts must be recognized from input_modifiers rather than raw
 * control codes that the keyboard driver never emits.
 *
 * Fixed delays pace keyboard input; results are awaited on the serial
 * console or by polling screendumps. */
#define _GNU_SOURCE
#include "qemu_probe.h"

#include <limits.h>
#include <stdio.h>
#include <string.h>

#define WHO "ui regression probe"

/* apps/ui.asm, apps/notebook.inc */
enum { TOP_H = 40, STATUS_H = 28, MARGIN = 24, COLUMN_MAX = 920, BUTTON_Y = 8, EDGE = 12,
       EDITOR_STEP = 64 };
static const unsigned char PANEL[3] = {0x1a, 0x26, 0x35};
static const unsigned char TOP[3] = {0x11, 0x1e, 0x2d};
static const unsigned char BG[3] = {0x10, 0x17, 0x21};

static struct qp_guest *g;
static struct qp_serial *ser;
static struct qp_qmp *q;
static char frame[PATH_MAX];

static void set_key(const char *name, bool down)
{
    struct qp_events e = {0};
    qp_ev_key(&e, name, down);
    qp_inject(q, &e);
}

static void key(const char *name)
{
    set_key(name, true);
    qp_sleep(0.05);
    set_key(name, false);
}

static void combo(const char *name)
{
    set_key("ctrl", true);
    qp_sleep(0.05);
    key(name);
    qp_sleep(0.05);
    set_key("ctrl", false);
}

static void type_text(const char *text)
{
    for (const char *c = text; *c; c++) {
        char one[2] = {*c, 0};
        key(*c == ' ' ? "spc" : *c == '/' ? "slash" : *c == '-' ? "minus" : one);
        qp_sleep(0.1);
    }
}

static void need(const char *text, double timeout, const char *message)
{
    if (!qp_wait(ser, text, timeout, false)) {
        size_t len;
        const char *b = qp_buf(ser, &len);
        qp_fail(WHO ": %s: %s", message, qp_tail(b, len, 400));
    }
}

/* Screendump until two consecutive frames agree (rendering settled). */
static void settled_frame(struct qp_frame *out, const char *what)
{
    struct qp_frame previous = {0}, current;
    const char *error;
    double deadline = qp_now() + 5.0;
    for (;;) {
        qp_screendump(q, frame);
        if (!qp_frame_load(frame, &current, &error)) qp_fail(WHO ": screendump: %s", error);
        bool settled = previous.data && previous.width == current.width && previous.height == current.height &&
                       !memcmp(previous.pixels, current.pixels, (size_t)current.width * current.height * 3);
        qp_frame_free(&previous);
        previous = current;
        if (settled) break;
        if (qp_now() >= deadline) qp_fail(WHO ": display did not settle after %s", what);
        qp_sleep(0.1);
    }
    *out = previous;
}

static const unsigned char *px(const struct qp_frame *f, unsigned x, unsigned y)
{
    return f->pixels + ((size_t)y * f->width + x) * 3;
}

/* Text ink: a channel well above every fill of the workspace palette. */
static bool ink(const unsigned char *p) { return p[0] > 0x80 || p[1] > 0x80 || p[2] > 0x80; }

/* Bands of consecutive canvas pixel rows holding ink inside the content
 * column, from the canvas top down to y1.  Each band is one text line (or
 * the heading); their heights go to heights[] (at most max entries). */
static unsigned ink_bands(const struct qp_frame *f, unsigned x0, unsigned x1, unsigned y1, unsigned *heights,
                          unsigned max)
{
    unsigned n = 0, run = 0;
    for (unsigned y = TOP_H; y <= y1; y++) {
        bool any = false;
        for (unsigned x = x0; y < y1 && x < x1 && !any; x++) any = ink(px(f, x, y));
        if (any) {
            run++;
            continue;
        }
        if (run) {
            if (n < max) heights[n] = run;
            n++;
        }
        run = 0;
    }
    return n;
}

static bool both_candidates(const char *buf, size_t len, void *ctx)
{
    (void)ctx;
    return qp_contains(buf, len, "connection-list") && qp_contains(buf, len, "connection-close");
}

/* The editor owns the top bar: Save, Undo and Close replace Commands.  The
 * gap between Undo and Close lies inside Commands, so it is COL_TOP only
 * while the editor is open (at every width, the strip never reaches it). */
static void editor_shown(bool open, const char *message)
{
    double deadline = qp_now() + 8;
    for (;;) {
        struct qp_frame f;
        const char *error;
        qp_screendump(q, frame);
        if (!qp_frame_load(frame, &f, &error)) qp_fail(WHO ": screendump: %s", error);
        const unsigned char *p = px(&f, f.width - EDGE - EDITOR_STEP - 2, BUTTON_Y + 1);
        bool done = !memcmp(p, open ? TOP : PANEL, 3);
        qp_frame_free(&f);
        if (done) return;
        if (qp_now() >= deadline) qp_fail(WHO ": %s", message);
        qp_sleep(0.05);
    }
}

int main(void)
{
    struct qp_options opt = {.startup_timeout = 30.0};
    g = qp_start("ui-regression", &opt);
    ser = qp_serial(g, false);
    snprintf(frame, sizeof frame, "%s/frame.ppm", qp_workspace(g));
    if (!qp_wait(ser, "$ ok\n", 45.0, true)) qp_fail(WHO ": guest did not boot");
    q = qp_qmp(g);

    /* The heading, the help run cell, its wrapped output, the prompt. */
    qp_command(ser, "notebook-clear", 10.0, NULL);
    qp_clear(ser);
    type_text("help");
    key("ret");
    need("fetch-http", 5.0, "help command did not run");
    need("\n$ ", 5.0, "help command did not finish");
    struct qp_frame f;
    settled_frame(&f, "help");
    unsigned w = f.width, h = f.height;
    unsigned colw = w - 2 * MARGIN < COLUMN_MAX ? w - 2 * MARGIN : COLUMN_MAX, colx = (w - colw) / 2;
    /* nothing outside the content column */
    for (unsigned y = TOP_H; y < h - STATUS_H; y++)
        for (unsigned x = 0; x < w; x++) {
            if (x == colx) x = colx + colw;
            if (x < w && memcmp(px(&f, x, y), BG, 3))
                qp_fail(WHO ": pixel (%u,%u) outside the content column is not the canvas colour", x, y);
        }
    unsigned heights[64];
    unsigned bands = ink_bands(&f, colx, colx + colw, h - STATUS_H, heights, 64);
    qp_frame_free(&f);
    /* bands: heading, run cell, output lines, prompt ("$ " and the caret) */
    if (bands < 6) qp_fail(WHO ": help output did not wrap (%u ink bands in the column)", bands);
    for (unsigned i = 1; i < bands && i < 64; i++)
        if (heights[i] > 20) qp_fail(WHO ": text line %u is %u px tall: lines overlap", i, heights[i]);
    unsigned lines = bands - 3;

    /* History recall must copy the stored line with the right length. */
    qp_clear(ser);
    type_text("system-overview");
    key("ret");
    need("ring 0", 5.0, "system-overview did not run");
    qp_clear(ser);
    key("up");
    key("ret");
    need("system-overview\n", 5.0, "history recall did not restore the line");
    need("ring 0", 5.0, "history recall did not run system-overview");

    /* Multi-match completion must print candidate names, not stale strings. */
    qp_clear(ser);
    type_text("connec");
    key("tab");
    if (!qp_wait_for(ser, 5.0, both_candidates, NULL)) qp_fail(WHO ": completion candidates missing");
    combo("u");
    qp_sleep(0.3);

    /* Completion inside a line keeps the arguments after the caret. */
    qp_clear(ser);
    static const char prefix[] = "console-p";
    type_text("console-p token");
    key("home");
    for (size_t i = 0; i < strlen(prefix); i++) key("right");
    key("tab");
    key("ret");
    if (!qp_wait(ser, "console-print token\ntoken \n$ ", 8.0, true)) {
        size_t len;
        const char *b = qp_buf(ser, &len);
        qp_fail(WHO ": completion lost arguments: %s", qp_tail(b, len, 400));
    }

    /* Editor shortcuts come from input_modifiers. */
    qp_clear(ser);
    type_text("edit /wrapfile");
    key("ret");
    need("edit /wrapfile\n", 5.0, "edit was not submitted");
    editor_shown(true, "editor did not open");
    qp_clear(ser);
    type_text("one");
    qp_send_str(ser, "\n");
    qp_sleep(0.25);
    type_text("two");
    combo("s");
    need("saved\n", 5.0, "multiline editor save failed");
    qp_clear(ser);
    combo("q");
    need("$ ", 5.0, "Ctrl+Q did not leave the editor");
    editor_shown(false, "Ctrl+Q left the editor toolbar");
    size_t len;
    const char *out = qp_command(ser, "read-document /wrapfile", 10.0, &len);
    if (!qp_contains(out, len, "read-document /wrapfile\none\ntwo$ "))
        qp_fail(WHO ": editor saved the wrong bytes: %s", qp_tail(out, len, 200));
    out = qp_command(ser, "shell state", 10.0, &len);
    if (!qp_contains(out, len, "shell state len=")) qp_fail(WHO ": the shell did not take input after the editor");
    qp_stop(g);
    printf("ui regression probe: PASS (%u wrapped output lines)\n", lines);
    return 0;
}
