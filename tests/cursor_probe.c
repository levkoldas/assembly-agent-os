/* Assert virtio-gpu cursor commands always keep the cursor resource enabled.
 *
 * QEMU treats the resource_id field of UPDATE/MOVE_CURSOR as the hardware
 * cursor's on/off flag.  A move-only command with resource_id 0 hides the
 * pointer and forces a host console redraw.  This probe enables QEMU's cursor
 * trace, moves the pointer, waits for the resulting cursor command and rejects
 * any cursor command carrying resource 0. */
#include "qemu_probe.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static size_t cursor_count(const char *log, size_t len)
{
    return qp_count(log, len, "virtio_gpu_update_cursor");
}

int main(void)
{
    static const char *const trace[] = {"virtio_gpu_update_cursor", NULL};
    struct qp_options opt = {.trace = trace, .startup_timeout = 20.0};
    struct qp_guest *g = qp_start("cursor", &opt);
    struct qp_serial *s = qp_serial(g, false);
    if (!qp_wait(s, "assembly-agent native workspace", 20.0, true))
        qp_fail("cursor probe: workspace did not boot");
    struct qp_qmp *q = qp_qmp(g);
    size_t len;
    char *log = qp_log(g, &len);
    size_t before = cursor_count(log, len);
    free(log);
    struct qp_events ev = {0};
    qp_ev_abs(&ev, "x", 4000);
    qp_ev_abs(&ev, "y", 3000);
    qp_inject(q, &ev);
    qp_wait_trace_after(g, cursor_count, before, "cursor probe", "after pointer motion", 5.0);

    log = qp_log(g, &len);
    const char *bad = NULL;
    size_t bad_len = 0;
    for (char *line = log; line < log + len; ) {
        char *nl = memchr(line, '\n', (size_t)(log + len - line));
        size_t n = nl ? (size_t)(nl - line) : (size_t)(log + len - line);
        if (qp_find(line, n, "virtio_gpu_update_cursor", 24) && qp_find(line, n, "res 0x0", 7)) {
            bad = line;
            bad_len = n;
        }
        line += n + 1;
    }
    if (bad) qp_fail("cursor probe: cursor disabled by %.*s", (int)bad_len, bad);
    free(log);
    qp_stop(g);
    puts("cursor probe: PASS");
    return 0;
}
