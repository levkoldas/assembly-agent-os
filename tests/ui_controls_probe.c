/* Assert that the semantic controls (`access`) describe exactly what the
 * workspace shows, at several display sizes and scroll positions, and that
 * pointer, `access do` and Super+digit activation reach them.
 *
 *   - At each display size the listing holds the ten notebook digits at
 *     their strip cells, Commands at the right edge of the top bar and the
 *     run cell of the command just run, whose rectangle lies in the content
 *     column and shows the cell's panel; a press on Commands and
 *     `access do <handle>` of Commands both open the palette, and
 *     `access do` of a digit switches notebooks.
 *   - Scrolled by wheel detents through many run cells, every canvas
 *     control stays inside the canvas (no block control may cover the top
 *     or status bar) and a press on a digit still switches notebooks.
 *   - A press on the second visual row of a wrapped prompt line places the
 *     caret there.
 *   - Super+digit switches notebooks without inserting the digit, keeping
 *     the draft line.
 *
 * Fixed delays pace injected pointer and key input; results are awaited on
 * the serial console or in screendumps. */
#define _GNU_SOURCE
#include "qemu_probe.h"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define WHO "ui controls probe"

/* apps/ui.asm, apps/notebook.inc */
enum { TOP_H = 40, STATUS_H = 28, MARGIN = 24, COLUMN_MAX = 920, STRIP_X = 156, DIGIT_W = 26,
       BUTTON_Y = 8, BUTTON_H = 24, COMMAND_W = 160, EDGE = 12, PROMPT_PAD = 12, MAX_CTLS = 256 };
static const unsigned char ACCENT[3] = {0x72, 0xd9, 0xc6};
static const unsigned char PANEL[3] = {0x1a, 0x26, 0x35};

static struct qp_guest *g;
static struct qp_serial *ser;
static struct qp_qmp *q;
static long lo[5], hi[5];
static long W, H, colx, colw;
static char frame[PATH_MAX];

struct ctl {
    char label[96];
    long x, y, w, h, handle;
};
static struct ctl ctls[MAX_CTLS];
static size_t nctls;

static void inject_one(void (*add)(struct qp_events *, const char *, bool), const char *name, bool down)
{
    struct qp_events e = {0};
    add(&e, name, down);
    qp_inject(q, &e);
}

static void key(const char *name)
{
    struct qp_events e = {0};
    qp_ev_press(&e, name);
    qp_inject(q, &e);
    qp_sleep(0.08);
}

static void super_digit(const char *digit)
{
    inject_one(qp_ev_key, "meta_l", true);
    qp_sleep(0.08);
    key(digit);
    inject_one(qp_ev_key, "meta_l", false);
    qp_sleep(0.08);
}

static void wheel_up(void)
{
    struct qp_events e = {0};
    qp_ev_btn(&e, "wheel-up", true);
    qp_ev_btn(&e, "wheel-up", false);
    qp_inject(q, &e);
    qp_sleep(0.2);
}

static void expect(const char *text, const char *message)
{
    if (!qp_wait(ser, text, 8.0, true)) {
        size_t len;
        const char *b = qp_buf(ser, &len);
        qp_fail(WHO ": %s: %s", message, qp_tail(b, len, 400));
    }
}

static void pos(long x, long y, long out[5])
{
    struct qp_events e = {0};
    qp_ev_abs(&e, "x", x);
    qp_ev_abs(&e, "y", y);
    qp_inject(q, &e);
    qp_sleep(0.25);
    size_t len;
    const char *b = qp_command(ser, "input-pointer", 10.0, &len);
    const char *v = qp_find(b, len, "pointer kind/x/y/buttons/wheel ", 31);
    if (!v || sscanf(v + 31, "%ld %ld %ld %ld %ld", &out[0], &out[1], &out[2], &out[3], &out[4]) != 5 ||
        out[0] < 0 || out[1] < 0 || out[2] < 0 || out[3] < 0)
        qp_fail(WHO ": calibration failed: %s", qp_tail(b, len < 100 ? len : 100, 100));
}

/* Python round(): nearest, ties to even (non-negative operands). */
static long round_even(double v)
{
    long f = (long)v;
    double d = v - (double)f;
    if (d > 0.5 || (d == 0.5 && (f & 1))) f++;
    return f;
}

static void click(long px, long py)
{
    struct qp_events e = {0};
    qp_ev_abs(&e, "x", round_even((double)(px - lo[1]) * 32767.0 / (double)(hi[1] - lo[1])));
    qp_ev_abs(&e, "y", round_even((double)(py - lo[2]) * 32767.0 / (double)(hi[2] - lo[2])));
    qp_inject(q, &e);
    qp_sleep(0.2);
    inject_one(qp_ev_btn, "left", true);
    qp_sleep(0.1);
    inject_one(qp_ev_btn, "left", false);
}

static void grab(struct qp_frame *f)
{
    qp_screendump(q, frame);
    const char *error;
    if (!qp_frame_load(frame, f, &error)) qp_fail(WHO ": screendump: %s", error);
}

static const unsigned char *pix(const struct qp_frame *f, long x, long y)
{
    if (x < 0 || y < 0 || x >= (long)f->width || y >= (long)f->height)
        qp_fail(WHO ": sample (%ld,%ld) outside the frame", x, y);
    return f->pixels + ((size_t)y * f->width + (size_t)x) * 3;
}

static bool rgb_eq(const unsigned char *a, const unsigned char *b) { return !memcmp(a, b, 3); }

static void geometry(void)
{
    struct qp_frame f;
    grab(&f);
    W = f.width, H = f.height;
    qp_frame_free(&f);
    colw = W - 2 * MARGIN < COLUMN_MAX ? W - 2 * MARGIN : COLUMN_MAX;
    colx = (W - colw) / 2;
}

/* Run `access` and parse every "<label> role R state S bounds x,y,w,h
 * handle N" line into ctls. */
static void list_controls(void)
{
    size_t len;
    const char *out = qp_command(ser, "access", 10.0, &len);
    const char *rec = qp_find(out, len, "access records ", 15);
    if (!rec) qp_fail(WHO ": access printed no record count");
    long records = strtol(rec + 15, NULL, 10);
    nctls = 0;
    for (const char *line = out; line < out + len;) {
        const char *nl = memchr(line, '\n', (size_t)(out + len - line));
        size_t l = nl ? (size_t)(nl - line) : (size_t)(out + len - line);
        const char *role = qp_find(line, l, " role ", 6);
        const char *bounds = qp_find(line, l, " bounds ", 8);
        const char *handle = qp_find(line, l, " handle ", 8);
        if (role && bounds && handle) {
            if (nctls == MAX_CTLS) qp_fail(WHO ": more than %d controls", MAX_CTLS);
            struct ctl *c = &ctls[nctls++];
            size_t n = (size_t)(role - line) < sizeof c->label - 1 ? (size_t)(role - line) : sizeof c->label - 1;
            memcpy(c->label, line, n);
            c->label[n] = 0;
            if (sscanf(bounds, " bounds %ld,%ld,%ld,%ld", &c->x, &c->y, &c->w, &c->h) != 4 ||
                sscanf(handle, " handle %ld", &c->handle) != 1)
                qp_fail(WHO ": malformed access line %.*s", (int)l, line);
        }
        line += l + 1;
    }
    if ((long)nctls != records) qp_fail(WHO ": access announced %ld records but listed %zu", records, nctls);
}

static const struct ctl *control(const char *label)
{
    for (size_t i = 0; i < nctls; i++)
        if (!strcmp(ctls[i].label, label)) return &ctls[i];
    return NULL;
}

static bool top_bar_control(const struct ctl *c)
{
    return !strncmp(c->label, "Notebook ", 9) || !strncmp(c->label, "Commands", 8);
}

/* The listing holds the top bar at its painted places and every other
 * control inside the content column of the canvas. */
static void check_listing(const char *when)
{
    for (int d = 0; d < 10; d++) {
        char label[16];
        snprintf(label, sizeof label, "Notebook %d", d);
        const struct ctl *c = control(label);
        if (!c || c->x != STRIP_X + d * DIGIT_W || c->y != BUTTON_Y || c->w != DIGIT_W - 4 || c->h != BUTTON_H)
            qp_fail(WHO ": %s: %s is not listed at its strip cell", when, label);
    }
    const struct ctl *c = control("Commands \xc2\xb7 Ctrl+P");
    if (!c || c->x != W - EDGE - COMMAND_W || c->y != BUTTON_Y || c->w != COMMAND_W || c->h != BUTTON_H)
        qp_fail(WHO ": %s: Commands is not listed at the right edge of the top bar", when);
    for (size_t i = 0; i < nctls; i++) {
        c = &ctls[i];
        if (top_bar_control(c)) continue;
        if (c->w <= 0 || c->h <= 0 || c->x < colx || c->x + c->w > colx + colw || c->y < TOP_H ||
            c->y + c->h > H - STATUS_H)
            qp_fail(WHO ": %s: control '%s' at %ld,%ld,%ld,%ld leaves the canvas column [%ld,%ld) x [%d,%ld)",
                    when, c->label, c->x, c->y, c->w, c->h, colx, colx + colw, TOP_H, H - STATUS_H);
    }
}

/* `access do` reports the activation ("access action 0 <op> <handle>"),
 * returns to the prompt, then the shell performs the operation. */
static void access_do(const struct ctl *c, const char *reply, const char *message)
{
    char line[64];
    snprintf(line, sizeof line, "access do %ld\n", c->handle);
    qp_clear(ser);
    qp_send_str(ser, line);
    snprintf(line, sizeof line, " %ld\n$ ", c->handle);
    expect("access action 0 ", message);
    expect(line, message);
    expect(reply, message);
}

/* The caret: the tallest 2-pixel-wide vertical run of exact COL_ACCENT in
 * the column right of the "$ " glyphs. */
static bool caret(long *cx, long *cy)
{
    struct qp_frame f;
    grab(&f);
    long best = 0;
    for (long x = colx + PROMPT_PAD + 10; x + 1 < colx + colw; x++) {
        long run = 0;
        for (long y = TOP_H; y <= H - STATUS_H; y++) {
            if (y < H - STATUS_H && rgb_eq(pix(&f, x, y), ACCENT) && rgb_eq(pix(&f, x + 1, y), ACCENT) &&
                !rgb_eq(pix(&f, x - 1, y), ACCENT)) {
                run++;
                continue;
            }
            if (run > best) best = run, *cx = x, *cy = y - run / 2 - 1;
            run = 0;
        }
    }
    qp_frame_free(&f);
    return best >= 12;
}

/* The guest maps tablet axes onto the current display size. */
static void calibrate(void)
{
    pos(0, 0, lo);
    pos(32767, 32767, hi);
    if (hi[1] <= lo[1] || hi[2] <= lo[2]) qp_fail(WHO ": calibration failed: degenerate tablet range");
}

static void resize(long w, long h)
{
    char line[64];
    snprintf(line, sizeof line, "graphics-resize %ld %ld", w, h);
    size_t len;
    const char *out = qp_command(ser, line, 15.0, &len);
    if (!qp_contains(out, len, "graphics resized\n")) qp_fail(WHO ": %s was not applied", line);
    geometry();
    if (W != w || H != h) qp_fail(WHO ": display is %ldx%ld after %s", W, H, line);
    calibrate();
}

static void sized_checks(void)
{
    qp_command(ser, "notebook-clear", 10.0, NULL);
    qp_command(ser, "system-overview", 10.0, NULL);
    char when[64];
    snprintf(when, sizeof when, "%ldx%ld", W, H);
    /* The listing describes the frame before the output of `access` itself
     * (which may scroll the notebook): compare it with the settled frame
     * taken just before. */
    struct qp_frame before = {0};
    double deadline = qp_now() + 5;
    for (;;) {
        struct qp_frame f;
        grab(&f);
        bool same = before.data && !memcmp(before.pixels, f.pixels, (size_t)f.width * f.height * 3);
        qp_frame_free(&before);
        before = f;
        if (same) break;
        if (qp_now() >= deadline) qp_fail(WHO ": %s: the display did not settle", when);
        qp_sleep(0.1);
    }
    list_controls();
    check_listing(when);
    const struct ctl *cell = control("system-overview");
    if (!cell) qp_fail(WHO ": %s: the run cell is not listed", when);
    bool panel = rgb_eq(pix(&before, cell->x + cell->w / 2, cell->y + 2), PANEL);
    qp_frame_free(&before);
    if (!panel) qp_fail(WHO ": %s: no run cell panel at its listed bounds", when);
    printf("PASS %s: %zu controls listed where they are painted\n", when, nctls);

    click(W - EDGE - COMMAND_W / 2, BUTTON_Y + BUTTON_H / 2);
    expect("COMMAND PALETTE\n", "a press on Commands did not open the palette");
    key("esc");
    expect("$ ", "Esc did not close the palette");
    struct ctl commands = *control("Commands \xc2\xb7 Ctrl+P");
    access_do(&commands, "COMMAND PALETTE\n", "access do Commands did not open the palette");
    key("esc");
    expect("$ ", "Esc did not close the palette after access do");
    struct ctl four = *control("Notebook 4");
    access_do(&four, "notebook 4\n", "access do Notebook 4 did not switch notebooks");
    list_controls();
    struct ctl one = *control("Notebook 1");
    access_do(&one, "notebook 1\n", "access do Notebook 1 did not switch back");
    printf("PASS %s: pointer and access do activate Commands and the digits\n", when);
}

int main(void)
{
    struct qp_options opt = {.no_multitouch = true};
    g = qp_start("ui-controls", &opt);
    ser = qp_serial(g, false);
    snprintf(frame, sizeof frame, "%s/frame.ppm", qp_workspace(g));
    if (!qp_wait(ser, "$ ok", 45.0, true)) qp_fail(WHO ": guest not ready");
    q = qp_qmp(g);
    calibrate();
    geometry();

    long boot_w = W, boot_h = H;
    sized_checks();
    resize(1024, 768);
    sized_checks();
    resize(640, 400);
    sized_checks();
    resize(boot_w, boot_h);

    /* Many run cells, scrolled up one wheel detent at a time: each frame's
     * controls stay inside the canvas and the strip keeps its presses. */
    qp_command(ser, "notebook-clear", 10.0, NULL);
    for (int i = 0; i < 30; i++) qp_command(ser, "system-overview", 10.0, NULL);
    long first_y = -1;
    bool moved = false;
    for (int step = 1; step <= 12; step++) {
        wheel_up();
        char when[48];
        snprintf(when, sizeof when, "scrolled %d detents", step);
        list_controls();
        check_listing(when);
        for (size_t i = 0; i < nctls; i++)
            if (!top_bar_control(&ctls[i])) {
                if (first_y < 0) first_y = ctls[i].y;
                else if (ctls[i].y != first_y) moved = true;
                break;
            }
        click(STRIP_X + 2 * DIGIT_W + (DIGIT_W - 4) / 2, BUTTON_Y + BUTTON_H / 2);
        expect("notebook 2\n", "a digit press over a scrolled notebook did not switch notebooks");
        click(STRIP_X + 1 * DIGIT_W + (DIGIT_W - 4) / 2, BUTTON_Y + BUTTON_H / 2);
        expect("notebook 1\n", "a digit press did not switch back to the scrolled notebook");
    }
    if (!moved) qp_fail(WHO ": wheel detents did not scroll the notebook");
    puts("PASS scrolled controls stay inside the canvas");

    /* A wrapped prompt line: press its second visual row near the start.
     * The first row is where the caret stands after "$ shell " (too short
     * to wrap; past the empty prompt's caret, so no earlier frame matches);
     * the line then settles on a later row. */
    qp_command(ser, "notebook-clear", 10.0, NULL);
    qp_send_str(ser, "shell ");
    long cx = 0, cy = 0, row1 = -1;
    double deadline = qp_now() + 8;
    while (row1 < 0) {
        long x, y;
        if (caret(&x, &y) && x >= colx + PROMPT_PAD + 40) row1 = y;
        if (qp_now() >= deadline) qp_fail(WHO ": the prompt did not show the typed start");
        qp_sleep(0.05);
    }
    char line[200];
    memset(line, 'w', 180);
    line[180] = 0;
    qp_send_str(ser, line);
    deadline = qp_now() + 8;
    for (;;) {
        long x, y;
        if (caret(&x, &y)) {
            if (y > row1 + 10 && x == cx && y == cy) break; /* settled on a later visual row */
            cx = x, cy = y;
        }
        if (qp_now() >= deadline) qp_fail(WHO ": the wrapped prompt line did not settle");
        qp_sleep(0.15);
    }
    click(colx + PROMPT_PAD + 30, cy);
    qp_sleep(0.3);
    {
        long x, y;
        if (!caret(&x, &y) || y != cy || x > colx + PROMPT_PAD + 40)
            qp_fail(WHO ": the press did not move the caret to the second visual row");
    }
    qp_clear(ser);
    qp_send_str(ser, "\n");
    expect("shell state len=186 pos=", "the wrapped line was not submitted whole");
    if (!qp_wait(ser, "\n$ ", 8.0, false)) qp_fail(WHO ": shell state did not finish");
    {
        size_t len;
        const char *b = qp_buf(ser, &len);
        long caret_pos = strtol(b, NULL, 10);
        if (caret_pos <= 100 || caret_pos >= 186)
            qp_fail(WHO ": the second-row press put the caret at %ld", caret_pos);
        printf("PASS wrapped-line caret press: pos=%ld\n", caret_pos);
    }

    /* Super is a modifier: Super+3 switches notebooks and inserts nothing,
     * so "shell a<Super+3>b" is the 8-byte line "shell ab". */
    qp_clear(ser);
    static const char *const typed[] = {"s", "h", "e", "l", "l", "spc", "a"};
    for (size_t i = 0; i < sizeof typed / sizeof *typed; i++) key(typed[i]);
    super_digit("3");
    expect("notebook 3\n", "Super+3 did not switch notebooks");
    key("b");
    key("ret");
    expect("shell ab\nshell state len=8 ", "Super+3 changed the draft line");
    expect("\n$ ", "shell state did not finish");
    super_digit("1");
    expect("notebook 1\n", "Super+1 did not switch back");
    puts("PASS super+digit switches notebooks and keeps the draft");

    qp_stop(g);
    puts("ui controls probe: PASS");
    return 0;
}
