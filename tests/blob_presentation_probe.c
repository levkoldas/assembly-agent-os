/* Successive blob frames must bind alternating guest backing images. */
#define _GNU_SOURCE
#include "qemu_probe.h"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define WHO "blob presentation probe"

/* Resource ids bound by "virtio_gpu_cmd_set_scanout_blob id 0, res 0x..". */
struct binds {
    char (*res)[24];
    size_t n;
};

static struct binds parse_binds(const char *log, size_t len)
{
    static const char key[] = "virtio_gpu_cmd_set_scanout_blob id 0, res ";
    struct binds b = {qp_alloc((qp_count(log, len, key) + 1) * sizeof *b.res), 0};
    for (const char *p = log; (p = qp_find(p, len - (size_t)(p - log), key, strlen(key))); p++) {
        const char *r = p + strlen(key), *e = r + 2;
        if (strncmp(r, "0x", 2)) continue;
        while ((*e >= '0' && *e <= '9') || (*e >= 'a' && *e <= 'f')) e++;
        if (e == r + 2 || e - r >= 24) continue;
        snprintf(b.res[b.n++], sizeof b.res[0], "%.*s", (int)(e - r), r);
    }
    return b;
}

static size_t bind_count(const char *log, size_t len)
{
    struct binds b = parse_binds(log, len);
    free(b.res);
    return b.n;
}

static struct binds current_binds(struct qp_guest *g)
{
    size_t len;
    char *log = qp_log(g, &len);
    struct binds b = parse_binds(log, len);
    free(log);
    return b;
}

static bool member(const struct binds *b, size_t from, size_t to, const char *res)
{
    for (size_t i = from; i < to; i++)
        if (!strcmp(b->res[i], res)) return true;
    return false;
}

int main(void)
{
    static const char *const trace[] = {"virtio_gpu_cmd_set_scanout_blob", NULL};
    struct qp_options opt = {.trace = trace};
    struct qp_guest *g = qp_start("blob-presentation", &opt);
    struct qp_serial *s = qp_serial(g, true);
    if (!qp_wait(s, "display path blob\n", 45.0, true) || !qp_wait(s, "$ ok\n", 45.0, true))
        qp_fail(WHO ": blob guest did not finish booting");
    size_t tlen;
    const char *t = qp_transcript(s, &tlen);
    static const char *const required[] = {"display resize", NULL};
    const char *missing = qp_incomplete_probe(t, tlen, required, "display capture self-test ",
                                              "workspace readiness");
    if (missing) qp_fail(WHO ": boot check failed: %s", missing);
    struct qp_qmp *q = qp_qmp(g);
    qp_wait_stable(g, "presentation probe", 12.0);

    size_t initial = current_binds(g).n;
    static const char *const keys[] = {"s", "y", "s", "t", "e", "m", "minus",
                                       "m", "e", "m", "o", "r", "y"};
    const size_t nkeys = sizeof keys / sizeof keys[0];
    for (size_t i = 0; i < nkeys; i++) {
        size_t before = current_binds(g).n;
        struct qp_events e = {0};
        qp_ev_press(&e, keys[i]);
        qp_inject(q, &e);
        char context[64];
        snprintf(context, sizeof context, "after blob key '%s'", keys[i]);
        qp_wait_trace_after(g, bind_count, before, "presentation probe", context, 5.0);
    }
    struct binds all = current_binds(g);
    char (*resources)[24] = all.res + initial;
    size_t nres = all.n - initial;
    /* Caret or clock damage can legitimately submit additional frames. */
    size_t distinct = 0;
    bool repeat = false;
    for (size_t i = 0; i < nres; i++) {
        if (!member(&all, initial, initial + i, resources[i])) distinct++;
        if (i && !strcmp(resources[i], resources[i - 1])) repeat = true;
    }
    if (nres < nkeys || distinct != 2 || repeat) {
        struct qp_str list = {0};
        qp_str_put(&list, "", 0);
        for (size_t i = 0; i < nres; i++) qp_str_printf(&list, "%s%s", i ? ", " : "", resources[i]);
        qp_fail(WHO ": backing ownership did not alternate: [%s]", list.data);
    }
    struct qp_events e = {0};
    qp_ev_press(&e, "ret");
    qp_inject(q, &e);
    if (!qp_wait(s, "fs blocks ", 5.0, true)) qp_fail(WHO ": keyboard command did not complete");
    char frame[PATH_MAX], detail[128], resized[128];
    snprintf(frame, sizeof frame, "%s/frame.ppm", qp_workspace(g));
    qp_screendump(q, frame);
    if (!qp_check_frame(frame, detail, sizeof detail)) qp_fail(WHO ": %s", detail);

    size_t before = current_binds(g).n;
    size_t rlen;
    const char *response = qp_command(s, "graphics-resize 1024 640", 10.0, &rlen);
    if (!qp_contains(response, rlen, "graphics resized\n"))
        qp_fail(WHO ": resize failed: %s", qp_tail(response, rlen, 400));
    qp_screendump(q, frame);
    if (!qp_check_frame(frame, resized, sizeof resized) || strncmp(resized, "1024x640,", 9))
        qp_fail(WHO ": resized scanout is %s", resized);
    struct binds after = current_binds(g);
    size_t first_new = before;
    while (first_new < after.n && member(&all, initial, all.n, after.res[first_new])) first_new++;
    bool reused = false;
    for (size_t i = first_new; i < after.n; i++) reused |= member(&all, initial, all.n, after.res[i]);
    if (first_new == after.n || reused) {
        struct qp_str list = {0};
        qp_str_put(&list, "", 0);
        for (size_t i = before; i < after.n; i++) qp_str_printf(&list, "%s%s", i > before ? ", " : "", after.res[i]);
        qp_fail(WHO ": resize reused retired IDs: [%s]", list.data);
    }
    qp_stop(g);
    printf(WHO ": PASS (%s, alternating %s and %s)\n", detail, resources[0], resources[1]);
    return 0;
}
