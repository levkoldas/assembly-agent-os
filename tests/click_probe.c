/* Assert that tablet clicks on the notebook workspace activate the same
 * operations as typing.
 *
 * The guest maps tablet axes into display pixels itself, so the probe
 * calibrates the mapping from the endpoints before choosing click locations.
 * A press on the Commands button opens the palette, a press on a palette row
 * runs or prepares its operation, a press on a notebook digit switches
 * notebooks, a press on a run cell copies its line into the prompt, a press
 * on a link opens its destination and a press in the prompt or the editor
 * moves the caret.  QMP is the only input source; a GTK window could feed
 * competing host motion.
 *
 * Geometry follows apps/ui.asm (top bar, notebook strip, Commands and the
 * editor's Save/Undo/Close buttons), apps/command_palette.inc (palette rows)
 * and apps/notebook_view.asm (content column, prompt panel, caret).  Text
 * positions are not computed from font metrics: the Victor Mono advance is
 * measured from the prompt caret (a 2-pixel COL_ACCENT bar) as the shell
 * takes a known line, and every later text position derives from it.
 *
 * Fixed delays here pace injected input (typing, pointer motion before a
 * query); every result is awaited on the serial console or in screendumps. */
#define _GNU_SOURCE
#include "qemu_probe.h"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define WHO "click probe"

/* apps/ui.asm, apps/notebook.inc, apps/command_palette.inc */
enum { TOP_H = 40, STATUS_H = 28, MARGIN = 24, COLUMN_MAX = 920, STRIP_X = 156, DIGIT_W = 26,
       BUTTON_Y = 8, BUTTON_H = 24, COMMAND_W = 160, EDGE = 12, EDITOR_W = 60, EDITOR_STEP = 64,
       PROMPT_PAD = 12, PALETTE_W = 640, PALETTE_Y = TOP_H + 8, PALETTE_ROW_H = 24,
       PALETTE_ROWS_Y = PALETTE_Y + 8 + 3 * PALETTE_ROW_H };
static const unsigned char ACCENT[3] = {0x72, 0xd9, 0xc6};
static const unsigned char PANEL[3] = {0x1a, 0x26, 0x35};
static const unsigned char TOP[3] = {0x11, 0x1e, 0x2d};

static struct qp_guest *g;
static struct qp_serial *ser;
static struct qp_qmp *q;
static long lo[5], hi[5];
static char frame[PATH_MAX];
static long W, H, colx, colw;
static double adv; /* Victor Mono 14 px advance, measured */

static void press(const char *name)
{
    struct qp_events e = {0};
    qp_ev_press(&e, name);
    qp_inject(q, &e);
}

/* Ctrl+<name> as one input batch. */
static void combo(const char *name)
{
    struct qp_events e = {0};
    qp_ev_key(&e, "ctrl", true);
    qp_ev_press(&e, name);
    qp_ev_key(&e, "ctrl", false);
    qp_inject(q, &e);
}

/* Several presses as one input batch. */
static void presses(const char *const *names)
{
    struct qp_events e = {0};
    for (; *names; names++) qp_ev_press(&e, *names);
    qp_inject(q, &e);
}

static void typ(const char *text, double delay)
{
    for (const char *c = text; *c; c++) {
        char one[2] = {*c, 0};
        press(*c == ' ' ? "spc" : *c == '-' ? "minus" : *c == '/' ? "slash" : one);
        qp_sleep(delay);
    }
}

static void ptr(long x, long y, long out[5])
{
    struct qp_events e = {0};
    qp_ev_abs(&e, "x", x);
    qp_ev_abs(&e, "y", y);
    qp_inject(q, &e);
    qp_sleep(0.25);
    qp_send_str(ser, "input-pointer\n");
    if (!qp_wait(ser, "pointer kind/x/y/buttons/wheel ", 10.0, true))
        qp_fail(WHO ": pointer command did not respond");
    if (!qp_wait(ser, "\n$ ", 10.0, false)) qp_fail(WHO ": pointer response did not finish");
    size_t len;
    const char *b = qp_buf(ser, &len);
    int used = 0;
    if (sscanf(b, "%ld %ld %ld %ld %ld%n", &out[0], &out[1], &out[2], &out[3], &out[4], &used) != 5 ||
        b[used] != '\n' || out[0] < 0 || out[1] < 0 || out[2] < 0 || out[3] < 0)
        qp_fail(WHO ": malformed pointer output %s", qp_tail(b, len < 80 ? len : 80, 80));
    qp_clear(ser);
}

/* Python round(): nearest, ties to even (all operands are non-negative). */
static long round_even(double v)
{
    long f = (long)v;
    double d = v - (double)f;
    if (d > 0.5 || (d == 0.5 && (f & 1))) f++;
    return f;
}

static void click(long px, long py)
{
    long x = round_even((double)(px - lo[1]) * 32767.0 / (double)(hi[1] - lo[1]));
    long y = round_even((double)(py - lo[2]) * 32767.0 / (double)(hi[2] - lo[2]));
    struct qp_events e = {0};
    qp_ev_abs(&e, "x", x);
    qp_ev_abs(&e, "y", y);
    qp_ev_btn(&e, "left", true);
    qp_ev_btn(&e, "left", false);
    qp_inject(q, &e);
}

static void expect(const char *text, const char *message)
{
    if (!qp_wait(ser, text, 8.0, true)) {
        size_t len;
        const char *b = qp_buf(ser, &len);
        qp_fail(WHO ": %s: %s", message, qp_tail(b, len, 400));
    }
}

static void command_contains(const char *cmd, const void *needle, size_t needle_len, const char *message)
{
    size_t len;
    const char *out = qp_command(ser, cmd, 10.0, &len);
    if (!qp_find(out, len, needle, needle_len)) qp_fail(WHO ": %s: %s", message, qp_tail(out, len, 300));
}

static void grab(struct qp_frame *f)
{
    qp_screendump(q, frame);
    const char *error;
    if (!qp_frame_load(frame, f, &error)) qp_fail(WHO ": screendump: %s", error);
}

static const unsigned char *pix(const struct qp_frame *f, long x, long y)
{
    if (x < 0 || y < 0 || x >= (long)f->width || y >= (long)f->height) qp_fail(WHO ": sample (%ld,%ld) outside the frame", x, y);
    return f->pixels + ((size_t)y * f->width + (size_t)x) * 3;
}

static bool rgb_eq(const unsigned char *a, const unsigned char *b) { return !memcmp(a, b, 3); }

/* The caret: the tallest 2-pixel-wide vertical run of exact COL_ACCENT in
 * [x0,x1) x [y0,y1) (glyph ink is antialiased, the caret is a solid bar).
 * Returns false when no run of at least 12 pixels exists. */
static bool find_caret(const struct qp_frame *f, long x0, long x1, long y0, long y1, long *cx, long *cy0,
                       long *cy1)
{
    long best = 0;
    for (long x = x0; x + 1 < x1; x++) {
        long run = 0;
        for (long y = y0; y <= y1; y++) {
            bool on = y < y1 && rgb_eq(pix(f, x, y), ACCENT) && rgb_eq(pix(f, x + 1, y), ACCENT) &&
                      (x == 0 || !rgb_eq(pix(f, x - 1, y), ACCENT));
            if (on) {
                run++;
                continue;
            }
            if (run > best) best = run, *cx = x, *cy0 = y - run, *cy1 = y;
            run = 0;
        }
    }
    return best >= 12;
}

/* Prompt or editor caret in the canvas, right of the "$ " glyphs of run
 * cells and the prompt (min_x). */
static bool canvas_caret(long min_x, long *cx, long *cy0, long *cy1)
{
    struct qp_frame f;
    grab(&f);
    bool found = find_caret(&f, min_x, colx + colw, TOP_H, H - STATUS_H, cx, cy0, cy1);
    qp_frame_free(&f);
    return found;
}

/* Wait until the caret sits within tol pixels of x; returns its row centre. */
static long caret_at(double x, double tol, const char *message)
{
    double deadline = qp_now() + 6;
    long cx = -1, cy0 = 0, cy1 = 0;
    for (;;) {
        if (canvas_caret(colx + PROMPT_PAD + 10, &cx, &cy0, &cy1) && ((double)cx - x <= tol && x - (double)cx <= tol))
            return (cy0 + cy1) / 2;
        if (qp_now() >= deadline) qp_fail(WHO ": %s (caret at x=%ld, expected %.1f)", message, cx, x);
        qp_sleep(0.05);
    }
}

/* Wait until the caret stops moving at or right of min_x; -> its x. */
static long caret_settled(long min_x, const char *message)
{
    double deadline = qp_now() + 8;
    long last = -1, cx = -1, cy0, cy1;
    int same = 0;
    for (;;) {
        if (canvas_caret(colx + PROMPT_PAD + 10, &cx, &cy0, &cy1) && cx >= min_x) {
            same = cx == last ? same + 1 : 0;
            last = cx;
            if (same >= 3) return cx;
        }
        if (qp_now() >= deadline) qp_fail(WHO ": %s (caret at x=%ld)", message, cx);
        qp_sleep(0.1);
    }
}

/* The editor owns the top bar: Save, Undo and Close replace Commands.  The
 * gap between Undo and Close lies inside Commands, so it is COL_TOP only
 * while the editor is open (at every width, the strip never reaches it). */
static void editor_shown(bool open, const char *message)
{
    double deadline = qp_now() + 8;
    for (;;) {
        struct qp_frame f;
        grab(&f);
        const unsigned char *gap = pix(&f, W - EDGE - EDITOR_STEP - 2, BUTTON_Y + 1);
        bool done = rgb_eq(gap, open ? TOP : PANEL);
        qp_frame_free(&f);
        if (done) return;
        if (qp_now() >= deadline) qp_fail(WHO ": %s", message);
        qp_sleep(0.05);
    }
}

static void edit(const char *path)
{
    char line[160];
    snprintf(line, sizeof line, "edit %s\n", path);
    qp_clear(ser);
    qp_send_str(ser, line);
    line[strlen(line)] = 0;
    if (!qp_wait(ser, line, 8.0, true)) qp_fail(WHO ": %s was not echoed", path);
    snprintf(line, sizeof line, "the editor did not open %s", path);
    editor_shown(true, line);
}

static void editor_close(const char *message)
{
    combo("q");
    if (!qp_wait(ser, "$ ", 8.0, true)) qp_fail(WHO ": %s", message);
    editor_shown(false, message);
}

/* The bounds of the control whose `access` line starts with label.  The
 * guest takes typed input after a command only once a frame showing that
 * command's output was rendered (apps/app.asm app_input_held), so `access`
 * lists that frame. */
static bool control_bounds(const char *label, long b[4])
{
    size_t len;
    const char *out = qp_command(ser, "access", 10.0, &len);
    size_t ll = strlen(label);
    for (const char *line = out; line < out + len;) {
        const char *nl = memchr(line, '\n', (size_t)(out + len - line));
        size_t l = nl ? (size_t)(nl - line) : (size_t)(out + len - line);
        if (l > ll + 6 && !memcmp(line, label, ll) && !memcmp(line + ll, " role ", 6)) {
            const char *bounds = qp_find(line, l, " bounds ", 8);
            if (bounds && sscanf(bounds, " bounds %ld,%ld,%ld,%ld", &b[0], &b[1], &b[2], &b[3]) == 4) return true;
        }
        line += l + 1;
    }
    return false;
}

/* Wait until the view shows every input sent so far.  Keys and serial bytes
 * share the guest's intake queue, and input after a finished command is
 * taken only once a frame rendered after it was synced (apps/app.asm
 * app_input_held).  An empty line adds no cell and moves no scroll: the
 * first is taken after everything sent before it, the second only after a
 * frame that shows the first - and so those earlier inputs - was synced, so
 * a pointer press is then hit-tested against that frame. */
static void view_settled(void)
{
    qp_command(ser, "", 10.0, NULL);
    qp_command(ser, "", 10.0, NULL);
}

static void shell_action(const char *label, const char *message)
{
    char needle[128];
    snprintf(needle, sizeof needle, " action=%s\n", label);
    command_contains("shell state", needle, strlen(needle), message);
}

static void palette_open_by_click(const char *message)
{
    click(W - EDGE - COMMAND_W / 2, BUTTON_Y + BUTTON_H / 2);
    if (!qp_wait(ser, "COMMAND PALETTE\n", 8.0, true)) qp_fail(WHO ": %s", message);
}

static long palette_row_y(int row) { return PALETTE_ROWS_Y + row * PALETTE_ROW_H + PALETTE_ROW_H / 2; }

int main(void)
{
    struct qp_options opt = {.no_multitouch = true};
    g = qp_start("click", &opt);
    ser = qp_serial(g, false);
    snprintf(frame, sizeof frame, "%s/frame.ppm", qp_workspace(g));
    if (!qp_wait(ser, "$ ok", 45.0, true)) qp_fail(WHO ": guest prompt did not appear");
    q = qp_qmp(g);

    ptr(0, 0, lo);
    ptr(32767, 32767, hi);
    if (hi[1] <= lo[1] || hi[2] <= lo[2])
        qp_fail(WHO ": bad tablet calibration (%ld %ld) (%ld %ld)", lo[1], lo[2], hi[1], hi[2]);
    {
        struct qp_frame f;
        grab(&f);
        W = f.width, H = f.height;
        qp_frame_free(&f);
    }
    if (hi[1] - lo[1] + 1 != W || hi[2] - lo[2] + 1 != H)
        qp_fail(WHO ": tablet range %ldx%ld does not span the %ldx%ld display", hi[1] - lo[1] + 1,
                hi[2] - lo[2] + 1, W, H);
    colw = W - 2 * MARGIN < COLUMN_MAX ? W - 2 * MARGIN : COLUMN_MAX;
    colx = (W - colw) / 2;

    /* The prompt caret after "$ " on an empty notebook; the serial draft
     * "console-print draft" (19 bytes, Victor Mono: one advance each) moves
     * it 19 advances right.  Serial bytes reach the guest one at a time, so
     * the caret must stop moving before any pointer input follows. */
    command_contains("notebook-clear", "notebook-clear\n$ ", 17, "notebook-clear did not reset the notebook");
    long x_empty = caret_settled(colx + PROMPT_PAD + 10, "no caret on the empty prompt");
    qp_send_str(ser, "console-print draft");
    long x_draft = caret_settled(x_empty + 19 * 7, "the shell did not take the serial draft");
    adv = (double)(x_draft - x_empty) / 19.0;
    if (adv < 7.0 || adv > 10.0) qp_fail(WHO ": implausible Victor Mono 14 px advance %.2f", adv);

    /* Commands and Ctrl+P open the palette; Commands, Ctrl+P and Esc close
     * it; the draft survives. */
    palette_open_by_click("Commands did not open the palette over the draft");
    click(W - EDGE - COMMAND_W / 2, BUTTON_Y + BUTTON_H / 2);
    if (!qp_wait(ser, "$ ", 8.0, true)) qp_fail(WHO ": Commands did not close the palette");
    combo("p");
    if (!qp_wait(ser, "COMMAND PALETTE\n", 8.0, true)) qp_fail(WHO ": Ctrl+P did not reopen the palette");
    combo("p");
    if (!qp_wait(ser, "$ ", 8.0, true)) qp_fail(WHO ": Ctrl+P did not close the palette");
    combo("p");
    if (!qp_wait(ser, "COMMAND PALETTE\n", 8.0, true)) qp_fail(WHO ": Ctrl+P did not open the palette");
    press("esc");
    if (!qp_wait(ser, "$ ", 8.0, true)) qp_fail(WHO ": Esc did not return to the shell");
    caret_at((double)x_draft, 1.0, "closing the palette moved the draft caret");
    press("ret");
    expect("console-print draft\ndraft \n$ ", "closing the palette lost the draft");

    /* Palette rows: a command with arguments prepares the prompt, one
     * without runs. */
    palette_open_by_click("Commands control did not open the palette");
    typ("console-p", 0.08);
    click(W / 2, palette_row_y(0));
    if (!qp_wait(ser, "$ ", 8.0, true)) qp_fail(WHO ": palette click did not prepare a shell line");
    typ("palette", 0.08);
    press("ret");
    expect("console-print palette\npalette \n$ ", "prepared invocation produced");

    palette_open_by_click("could not reopen the palette");
    typ("system-o", 0.08);
    click(W / 2, palette_row_y(0));
    if (!qp_wait(ser, "ring 0", 8.0, true) || !qp_wait(ser, "\n$ ", 8.0, true))
        qp_fail(WHO ": argument-free palette action did not run");

    combo("p");
    if (!qp_wait(ser, "COMMAND PALETTE\n", 8.0, true))
        qp_fail(WHO ": Ctrl+P did not open storage operation discovery");
    presses((const char *const[]){"s", "t", "o", "r", "a", "g", "e", "down", "ret", NULL});
    expect("storage-reclaim\nstorage reclaimed\n$ ", "keyboard selection did not reclaim storage");

    combo("p");
    if (!qp_wait(ser, "COMMAND PALETTE\n", 8.0, true))
        qp_fail(WHO ": could not open palette for page navigation");
    static const char *const pages[] = {"pgdn", "pgdn", "pgup", "ret"};
    for (size_t i = 0; i < 4; i++) {
        press(pages[i]);
        qp_sleep(0.15);
    }
    expect("snapshot-create\nsnapshot created\n$ ", "page navigation picked the wrong command");

    /* Notebook digits switch notebooks and show the current one filled. */
    click(STRIP_X + 3 * DIGIT_W + (DIGIT_W - 4) / 2, BUTTON_Y + BUTTON_H / 2);
    expect("notebook 3\n", "clicking digit 3 did not switch notebooks");
    {
        double deadline = qp_now() + 5;
        for (;;) {
            struct qp_frame f;
            grab(&f);
            bool three = rgb_eq(pix(&f, STRIP_X + 3 * DIGIT_W + 1, BUTTON_Y + 1), ACCENT);
            bool one = rgb_eq(pix(&f, STRIP_X + 1 * DIGIT_W + 1, BUTTON_Y + 1), PANEL);
            qp_frame_free(&f);
            if (three && one) break;
            if (qp_now() >= deadline) qp_fail(WHO ": the strip did not highlight notebook 3");
            qp_sleep(0.05);
        }
    }
    shell_action("Notebook 3", "digit click did not record its activation label");
    click(STRIP_X + 1 * DIGIT_W + (DIGIT_W - 4) / 2, BUTTON_Y + BUTTON_H / 2);
    expect("notebook 1\n", "clicking digit 1 did not switch back");

    /* A run cell press copies its line into the prompt. */
    command_contains("notebook-clear", "notebook-clear\n$ ", 17, "could not clear before the run cell check");
    command_contains("system-overview", "ring 0", 6, "system-overview did not run");
    long b[4];
    if (!control_bounds("system-overview", b)) qp_fail(WHO ": the run cell is not a listed control");
    if (b[0] < colx || b[0] + b[2] > colx + colw || b[1] < TOP_H || b[1] + b[3] > H - STATUS_H)
        qp_fail(WHO ": run cell bounds %ld,%ld,%ld,%ld outside the content column", b[0], b[1], b[2], b[3]);
    click(b[0] + b[2] / 2, b[1] + b[3] / 2);
    caret_at((double)x_empty + 15 * adv, 1.5, "the run cell line did not reach the prompt");
    qp_clear(ser);
    press("ret");
    expect("system-overview\n", "the copied run cell line was not submitted");
    expect("ring 0", "the copied run cell did not run");
    expect("\n$ ", "the copied run cell did not finish");
    shell_action("system-overview", "run cell click did not record its activation label");

    /* A prompt press places the caret: "console-print xz", press between x
     * and z, type y. */
    command_contains("notebook-clear", "notebook-clear\n$ ", 17, "could not clear before the caret check");
    typ("console-print xz", 0.08);
    long row = caret_at((double)x_empty + 16 * adv, 1.5, "the typed line did not reach the prompt");
    click(round_even((double)x_empty + 15 * adv), row);
    caret_at((double)x_empty + 15 * adv, 1.5, "the prompt press did not move the caret");
    typ("y", 0.08);
    qp_clear(ser);
    press("ret");
    expect("console-print xyz\nxyz \n$ ", "the prompt press inserted elsewhere");

    /* A link press opens its destination: the documents table lists each
     * document as a link. */
    command_contains("notebook-clear", "notebook-clear\n$ ", 17, "could not clear before the link check");
    command_contains("create-document /linkdoc hello link", "created\n$ ", 10, "could not create the link fixture");
    command_contains("documents", "| [/linkdoc](</linkdoc>) | 10 | ", 31, "documents did not list the fixture");
    /* The listing describes the frame before its own output; scroll back to
     * the top, where that frame was. */
    if (!control_bounds("/linkdoc", b)) qp_fail(WHO ": the documents link is not a listed control");
    combo("home");
    view_settled();
    {
        double deadline = qp_now() + 5;
        for (;;) {
            struct qp_frame f;
            grab(&f);
            unsigned accent = 0;
            for (long y = b[1]; y < b[1] + b[3]; y++)
                for (long x = b[0]; x < b[0] + b[2]; x++) accent += rgb_eq(pix(&f, x, y), ACCENT);
            qp_frame_free(&f);
            if (accent >= 8) break;
            if (qp_now() >= deadline)
                qp_fail(WHO ": no link ink at its listed bounds %ld,%ld,%ld,%ld", b[0], b[1], b[2], b[3]);
            qp_sleep(0.05);
        }
    }
    qp_clear(ser);
    click(b[0] + b[2] / 2, b[1] + b[3] / 2);
    expect("open /linkdoc\nhello link", "the link press did not open the document");
    expect("$ ", "the opened link did not finish");
    shell_action("/linkdoc", "link click did not record its activation label");

    /* Editor toolbar: Save, Undo, Close. */
    command_contains("create-document /clickdoc", "created\n$ ", 10, "could not create the editor fixture");
    edit("/clickdoc");
    long save_x = W - EDGE - 3 * EDITOR_STEP + EDITOR_W / 2, ybtn = BUTTON_Y + BUTTON_H / 2;
    typ("x", 0.08);
    click(save_x, ybtn);
    if (!qp_wait(ser, "saved\n", 8.0, true)) qp_fail(WHO ": editor Save control did not persist text");
    typ("z", 0.08);
    click(save_x + EDITOR_STEP, ybtn);
    click(save_x, ybtn);
    if (!qp_wait(ser, "saved\n", 8.0, true)) qp_fail(WHO ": editor Save after Undo did not complete");
    click(save_x + 2 * EDITOR_STEP, ybtn);
    if (!qp_wait(ser, "$ ", 8.0, true)) qp_fail(WHO ": editor Close did not return to the shell");
    editor_shown(false, "editor Close left the editor toolbar");
    command_contains("read-document /clickdoc", "read-document /clickdoc\nx$ ", 26, "editor toolbar produced");

    /* Queued edits: keys of one batch apply in order against current bytes. */
    edit("/clickdoc");
    presses((const char *const[]){"y", "left", "right", "z", NULL});
    presses((const char *const[]){"end", "ret", "a", "b", "home", "right", "up", "u", "down", "d",
                                  "up", "v", NULL});
    {
        struct qp_events e = {0};
        qp_ev_press(&e, "home");
        qp_ev_press(&e, "right");
        qp_ev_key(&e, "shift", true);
        qp_ev_press(&e, "right");
        qp_ev_press(&e, "right");
        qp_ev_key(&e, "shift", false);
        qp_inject(q, &e);
    }
    {
        /* Line 0 starts at the canvas top; its first pixel row holds no
         * glyph ink, so it shows the selection tint of characters 1-2 and
         * the canvas under characters 0 and 3. */
        double deadline = qp_now() + 5;
        for (;;) {
            struct qp_frame f;
            grab(&f);
            unsigned char px[4][3];
            for (int i = 0; i < 4; i++) memcpy(px[i], pix(&f, colx + round_even((i + 0.5) * adv), TOP_H + 1), 3);
            qp_frame_free(&f);
            if (rgb_eq(px[1], px[2]) && rgb_eq(px[0], px[3]) && !rgb_eq(px[1], px[0])) break;
            if (qp_now() >= deadline)
                qp_fail(WHO ": selected characters did not appear in the guest frame: %02x%02x%02x %02x%02x%02x "
                        "%02x%02x%02x %02x%02x%02x", px[0][0], px[0][1], px[0][2], px[1][0], px[1][1],
                        px[1][2], px[2][0], px[2][1], px[2][2], px[3][0], px[3][1], px[3][2]);
            qp_sleep(0.05);
        }
    }
    press("backspace");
    {
        struct qp_events e = {0};
        qp_ev_key(&e, "shift", true);
        qp_ev_press(&e, "right");
        qp_ev_key(&e, "shift", false);
        qp_ev_press(&e, "w");
        qp_inject(q, &e);
    }
    combo("s");
    if (!qp_wait(ser, "saved\n", 8.0, true))
        qp_fail(WHO ": could not save after interleaved edits and cursor movement");
    editor_close("could not leave the queued-edit fixture");
    command_contains("read-document /clickdoc", "read-document /clickdoc\nywx\nabd$ ", 32,
                     "editor used stale bytes after a queued edit");

    /* A press lands on the clicked UTF-8 boundary: é is one advance, the
     * press over the left part of B puts the caret between them. */
    command_contains("import /unicode-edit c3a942", "imported\n$ ", 11, "could not import UTF-8 editor fixture");
    edit("/unicode-edit");
    click(colx + round_even(1.3 * adv), TOP_H + 10);
    {
        struct qp_events e = {0};
        qp_ev_press(&e, "x");
        qp_ev_key(&e, "ctrl", true);
        qp_ev_press(&e, "s");
        qp_ev_key(&e, "ctrl", false);
        qp_inject(q, &e);
    }
    if (!qp_wait(ser, "saved\n", 8.0, true)) qp_fail(WHO ": UTF-8 editor fixture was not saved");
    editor_close("UTF-8 editor did not close");
    command_contains("read-document /unicode-edit", "\n\xc3\xa9" "xB$ ", 7,
                     "pointer edit did not land on the clicked boundary");

    /* Down from after "A" keeps the column: after the one-advance é. */
    command_contains("import /unicode-vertical 410ac3a942", "imported\n$ ", 11,
                     "could not import vertical navigation fixture");
    edit("/unicode-vertical");
    {
        struct qp_events e = {0};
        qp_ev_press(&e, "right");
        qp_ev_press(&e, "down");
        qp_ev_press(&e, "x");
        qp_ev_key(&e, "ctrl", true);
        qp_ev_press(&e, "s");
        qp_ev_key(&e, "ctrl", false);
        qp_inject(q, &e);
    }
    if (!qp_wait(ser, "saved\n", 8.0, true)) qp_fail(WHO ": vertical navigation fixture was not saved");
    editor_close("vertical navigation fixture did not close");
    command_contains("read-document /unicode-vertical", "\nA\n\xc3\xa9" "xB$ ", 9,
                     "vertical motion did not keep the column");

    /* A document spanning several 64 KiB chunks opens whole; undo and redo
     * switch retained roots and the save streams every span. */
    command_contains("create-document /edit-big", "created\n$ ", 10, "could not create multi-chunk fixture");
    command_contains("resize-document /edit-big 200000", "document resized\n$ ", 19,
                     "could not size multi-chunk fixture");
    edit("/edit-big");
    typ("z", 0.08);
    combo("z");
    combo("y");
    combo("s");
    if (!qp_wait(ser, "saved\n", 20.0, true)) qp_fail(WHO ": multi-chunk document was not saved");
    combo("q");
    if (!qp_wait(ser, "$ ", 20.0, true)) qp_fail(WHO ": could not leave the multi-chunk fixture");
    command_contains("inspect-document /edit-big", " len=200001 ", 12,
                     "redo after undo did not restore the insertion before saving");
    command_contains("read-document /edit-big 0 1", "\nz$ ", 4, "saved bytes lost the redone insertion");

    qp_stop(g);
    printf("click probe: PASS (Victor Mono advance %.2f px)\n", adv);
    return 0;
}
