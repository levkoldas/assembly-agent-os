/* Assert typing flushes the bound scanout without rebinding it.
 *
 * A per-keystroke SET_SCANOUT is what produced the transient blank frames in
 * the GTK 2D backend.  This probe drives enough edits to cross the old
 * periodic full-redraw boundary and checks that the scanout stays bound,
 * damage stays small, and the rendered UI and cursor remain visible.  It also
 * compares a synchronized redraw against the same scene on one vCPU. */
#define _GNU_SOURCE
#include "qemu_probe.h"

#include <ctype.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define WHO "presentation probe"

static size_t flush_count(const char *log, size_t len)
{
    return qp_count(log, len, "virtio_gpu_cmd_res_flush");
}

static void press(struct qp_qmp *q, const char *name)
{
    struct qp_events e = {0};
    qp_ev_press(&e, name);
    qp_inject(q, &e);
}

static void ctrl_p(struct qp_qmp *q)
{
    struct qp_events e = {0};
    qp_ev_key(&e, "ctrl", true);
    qp_ev_press(&e, "p");
    qp_ev_key(&e, "ctrl", false);
    qp_inject(q, &e);
}

static char *read_file(const char *path, size_t *len)
{
    FILE *f = fopen(path, "rb");
    if (!f) qp_fail(WHO ": cannot read %s", path);
    struct qp_str s = {0};
    char chunk[65536];
    size_t n;
    qp_str_put(&s, "", 0);
    while ((n = fread(chunk, 1, sizeof chunk, f)) > 0) qp_str_put(&s, chunk, n);
    fclose(f);
    *len = s.len;
    return s.data;
}

/* Reset the notebook to its heading, wait for the flush it causes, and
 * capture the frame. */
static char *cleared_frame(struct qp_guest *g, struct qp_serial *s, struct qp_qmp *q, size_t *len)
{
    size_t loglen;
    char *log = qp_log(g, &loglen);
    size_t before = flush_count(log, loglen);
    free(log);
    qp_send_str(s, "notebook-clear\n");
    if (!qp_wait(s, "notebook-clear\n$ ", 5, true))
        qp_fail(WHO ": notebook-clear did not return to the prompt");
    qp_wait_trace_after(g, flush_count, before, WHO, "after notebook-clear", 5.0);
    /* Flush tracing records command dispatch, before QEMU presents its pixels;
     * no guest or QEMU event marks presentation completion. */
    qp_sleep(0.4);
    char frame[PATH_MAX];
    snprintf(frame, sizeof frame, "%s/clear.ppm", qp_workspace(g));
    qp_screendump(q, frame);
    return read_file(frame, len);
}

/* Find "<prefix>(digits)<suffix>" in [s, s+len); returns the number or -1. */
static long number_after(const char *s, size_t len, const char *prefix, const char *suffix)
{
    size_t pl = strlen(prefix), sl = strlen(suffix);
    for (const char *p = s; (p = qp_find(p, len - (size_t)(p - s), prefix, pl)); p++) {
        const char *d = p + pl, *e = d;
        long v = 0;
        while (e < s + len && isdigit((unsigned char)*e)) v = v * 10 + (*e++ - '0');
        if (e > d && (size_t)(s + len - e) >= sl && !memcmp(e, suffix, sl)) return v;
    }
    return -1;
}

static void check_resized(struct qp_qmp *q, const char *ppm, const char *mode, const char *what)
{
    char detail[128], prefix[32];
    qp_screendump(q, ppm);
    bool ok = qp_check_frame(ppm, detail, sizeof detail);
    snprintf(prefix, sizeof prefix, "%s,", mode);
    if (!ok || strncmp(detail, prefix, strlen(prefix))) qp_fail(WHO ": %s scanout is %s", what, detail);
}

static void require(struct qp_serial *s, const char *cmd, const char *needle, const char *message)
{
    size_t len;
    const char *out = qp_command(s, cmd, 10.0, &len);
    if (!qp_contains(out, len, needle)) qp_fail(WHO ": %s: %s", message, qp_tail(out, len, 400));
}

int main(void)
{
    static const char *const trace[] = {"virtio_gpu_cmd_set_scanout", "virtio_gpu_cmd_res_flush",
                                        "virtio_gpu_update_cursor", NULL};
    struct qp_options opt = {.trace = trace};
    struct qp_guest *g = qp_start("presentation", &opt);
    struct qp_serial *s = qp_serial(g, false);
    if (!qp_wait(s, "$ ok\n", 45.0, true)) qp_fail(WHO ": guest did not finish booting");
    struct qp_qmp *q = qp_qmp(g);
    size_t binds_before = qp_wait_stable(g, WHO, 12.0);

    size_t before_len;
    char *before_text = qp_log(g, &before_len);
    /* Startup binds: no scanout may be rebound to the resource it already shows. */
    char bound[16][32] = {{0}};
    bool any = false;
    static const char bind[] = "virtio_gpu_cmd_set_scanout id ";
    for (const char *p = before_text; (p = qp_find(p, before_len - (size_t)(p - before_text), bind, strlen(bind))); p++) {
        char *end;
        unsigned long id = strtoul(p + strlen(bind), &end, 10);
        if (end == p + strlen(bind) || strncmp(end, ", res 0x", 8)) continue;
        const char *r = end + 6, *re = r + 2;
        while (isdigit((unsigned char)*re) || (*re >= 'a' && *re <= 'f')) re++;
        if (re == r + 2 || id >= 16 || re - r >= 32) continue;
        char resource[32];
        snprintf(resource, sizeof resource, "%.*s", (int)(re - r), r);
        if (strcmp(resource, "0x0") && !strcmp(bound[id], resource))
            qp_fail(WHO ": redundant startup bind %s", resource);
        snprintf(bound[id], sizeof bound[id], "%s", resource);
        any = true;
    }
    if (!any) qp_fail(WHO ": no startup scanout bind was traced");
    size_t flush_before = flush_count(before_text, before_len);

    const char *sequence[128];
    size_t n = 0;
    for (const char *c = "console-print "; *c; c++) {
        static char letters[64][2];
        if (*c == '-') sequence[n++] = "minus";
        else if (*c == ' ') sequence[n++] = "spc";
        else {
            letters[n][0] = *c;
            sequence[n] = letters[n];
            n++;
        }
    }
    static const char *const tail[] = {"v", "e", "r", "backspace", "a", "b", "c", "d", "h", "e",
                                       "l", "p", "backspace", "x", "y", "z", "m", "n", "o", "p"};
    for (size_t i = 0; i < sizeof tail / sizeof tail[0]; i++) sequence[n++] = tail[i];
    for (int i = 0; i < 25; i++) {
        sequence[n++] = "a";
        sequence[n++] = "backspace";
    }
    for (size_t i = 0; i < n; i++) {
        size_t len;
        char *log = qp_log(g, &len);
        size_t before = flush_count(log, len);
        free(log);
        press(q, sequence[i]);
        char context[64];
        snprintf(context, sizeof context, "after key '%s'", sequence[i]);
        qp_wait_trace_after(g, flush_count, before, WHO, context, 5.0);
    }

    size_t text_len;
    char *text = qp_log(g, &text_len);
    size_t binds_after = qp_count(text, text_len, "virtio_gpu_cmd_set_scanout");
    size_t flush_after = flush_count(text, text_len);
    if (binds_after != binds_before)
        qp_fail(WHO ": scanout rebound while typing (%zu -> %zu)", binds_before, binds_after);
    if (flush_after - flush_before < 60)
        qp_fail(WHO ": only %zu flushes while typing", flush_after - flush_before);
    /* Damage stays small: the last " w N, h M" of every new flush line. */
    long max_area = -1;
    for (const char *line = text + before_len; line < text + text_len; ) {
        const char *nl = memchr(line, '\n', (size_t)(text + text_len - line));
        size_t l = nl ? (size_t)(nl - line) : (size_t)(text + text_len - line);
        const char *flush = qp_find(line, l, "virtio_gpu_cmd_res_flush", 24);
        if (flush) {
            long area = -1;
            for (const char *p = flush; (p = qp_find(p, l - (size_t)(p - line), " w ", 3)); p++) {
                char *e1, *e2;
                long w = strtol(p + 3, &e1, 10);
                if (e1 == p + 3 || strncmp(e1, ", h ", 4)) continue;
                long h = strtol(e1 + 4, &e2, 10);
                if (e2 == e1 + 4) area = w * h;
            }
            if (area > max_area) max_area = area;
        }
        line += l + 1;
    }
    if (max_area > 500000) qp_fail(WHO ": oversized flush rect %ld pixels", max_area);
    const char *disabled = NULL;
    size_t disabled_len = 0;
    for (const char *line = text; line < text + text_len; ) {
        const char *nl = memchr(line, '\n', (size_t)(text + text_len - line));
        size_t l = nl ? (size_t)(nl - line) : (size_t)(text + text_len - line);
        if (qp_find(line, l, "virtio_gpu_update_cursor", 24) && qp_find(line, l, "res 0x0", 7))
            disabled = line, disabled_len = l;
        line += l + 1;
    }
    if (disabled) qp_fail(WHO ": cursor disabled by %.*s", (int)disabled_len, disabled);

    char ppm[PATH_MAX], detail[128];
    snprintf(ppm, sizeof ppm, "%s/frame.ppm", qp_workspace(g));
    qp_screendump(q, ppm);
    if (!qp_check_frame(ppm, detail, sizeof detail)) qp_fail(WHO ": %s", detail);

    press(q, "ret");
    if (!qp_wait(s, "console-print veabcdhelxyzmnop\nveabcdhelxyzmnop \n$ ", 5.0, true)) {
        size_t len;
        const char *b = qp_buf(s, &len);
        qp_fail(WHO ": keyboard edit mismatch: %s", qp_tail(b, len, 400));
    }
    size_t multi_len;
    char *multi_frame = cleared_frame(g, s, q, &multi_len);
    size_t stats_len;
    const char *stats = qp_command(s, "graphics-report", 10.0, &stats_len);
    /* tiles drawn by exec workers on CPUs other than the submitting ui_task's */
    long remote_tiles = number_after(stats, stats_len, " remote tiles ", "\n");
    if (remote_tiles < 1) qp_fail(WHO ": no tile drawn off the submitter's CPU: %s", qp_tail(stats, stats_len, 500));

    require(s, "find-operations graphics-", "graphics-resize", "graphics resize is not discoverable");
    require(s, "graphics-resize 1 640", "usage error", "resize accepted an unusable width");
    require(s, "graphics-resize 1024 640", "graphics resized\n", "resize failed");
    check_resized(q, ppm, "1024x640", "resized");

    ctrl_p(q);
    if (!qp_wait(s, "COMMAND PALETTE\n", 5.0, true)) qp_fail(WHO ": resize palette did not open");
    qp_send_str(s, "graphics-resize\n");
    if (!qp_wait(s, "$ ", 5.0, true)) qp_fail(WHO ": palette did not prepare resize");
    qp_send_str(s, "960 600\n");
    if (!qp_wait(s, "graphics-resize 960 600\ngraphics resized\n$ ", 5.0, true)) {
        size_t len;
        const char *b = qp_buf(s, &len);
        qp_fail(WHO ": palette resize failed: %s", qp_tail(b, len, 400));
    }
    check_resized(q, ppm, "960x600", "palette");

    require(s, "create-document /occupied.png keep-me", "created\n",
            "could not create the occupied destination");
    size_t rejected_len;
    const char *rejected = qp_command(s, "graphics-capture-png /occupied.png", 10.0, &rejected_len);
    if (!qp_contains(rejected, rejected_len, "screenshot failed\n$ ") ||
        qp_contains(rejected, rejected_len, "screenshot written"))
        qp_fail(WHO ": overwrite result was %s", qp_tail(rejected, rejected_len, 400));
    require(s, "read-document /occupied.png", "\nkeep-me$ ", "capture changed an existing document");

    /* At this width one scratch row alone exceeds the old fixed allowance. */
    require(s, "graphics-resize 2049 400", "graphics resized\n", "wide capture mode was not applied");
    require(s, "graphics-report", "graphics mode 2049x400\n", "report did not reflect the active geometry");
    ctrl_p(q);
    if (!qp_wait(s, "COMMAND PALETTE\n", 5.0, true)) qp_fail(WHO ": capture palette did not open");
    qp_send_str(s, "graphics-capture-png\n");
    if (!qp_wait(s, "$ ", 5.0, true)) qp_fail(WHO ": palette did not prepare PNG capture");
    qp_send_str(s, "/screen.png\n");
    if (!qp_wait(s, "graphics-capture-png /screen.png\nscreenshot written\n$ ", 8.0, true)) {
        size_t len;
        const char *b = qp_buf(s, &len);
        qp_fail(WHO ": palette capture failed: %s", qp_tail(b, len, 400));
    }
    size_t header_len;
    const char *header = qp_command(s, "read-document /screen.png 0 24", 10.0, &header_len);
    static const unsigned char png_header[] = {0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n',
                                               0, 0, 0, '\r', 'I', 'H', 'D', 'R',
                                               0, 0, 0x08, 0x01, 0, 0, 0x01, 0x90};
    if (!qp_find(header, header_len, png_header, sizeof png_header))
        qp_fail(WHO ": screenshot PNG header was %s", qp_tail(header, header_len < 200 ? header_len : 200, 200));
    qp_stop(g);

    static const char *const ref_trace[] = {"virtio_gpu_cmd_set_scanout", "virtio_gpu_cmd_res_flush", NULL};
    static const char *const ref_args[] = {"-smp", "1", NULL};
    struct qp_options ref_opt = {.trace = ref_trace, .extra_args = ref_args};
    struct qp_guest *ref = qp_start("presentation-reference", &ref_opt);
    struct qp_serial *rs = qp_serial(ref, false);
    if (!qp_wait(rs, "$ ok\n", 45, true)) qp_fail(WHO ": one-vCPU guest did not finish booting");
    qp_wait_stable(ref, WHO, 12.0);
    size_t ref_len;
    char *reference = cleared_frame(ref, rs, qp_qmp(ref), &ref_len);
    if (ref_len != multi_len || memcmp(reference, multi_frame, ref_len))
        qp_fail(WHO ": one- and four-vCPU redraws differ");
    qp_stop(ref);

    printf("presentation probe: PASS (%s, %zu flushes, %zu binds, %ld remote tiles)\n", detail,
           flush_after - flush_before, binds_after - binds_before, remote_tiles);
    return 0;
}
