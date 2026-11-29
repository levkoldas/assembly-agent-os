/* Observe a native lifecycle reboot and shutdown from the emulator side. */
#include "qemu_probe.h"

#include <stdio.h>
#include <string.h>

static const char *tail(struct qp_serial *s)
{
    size_t len;
    const char *t = qp_transcript(s, &len);
    return qp_tail(t, len, 1200);
}

int main(void)
{
    struct qp_guest *g = qp_start("power", NULL);
    struct qp_serial *s = qp_serial(g, true);
    if (!qp_wait(s, "$ ok\n", 45.0, true))
        qp_fail("power probe: workspace did not start: %s", tail(s));
    /* Workspace startup must never delete this ordinary document. */
    qp_send_str(s, "save-document /edtest retained-through-reboot\n");
    if (!qp_wait(s, "\nsaved\n", 10.0, true))
        qp_fail("power probe: test document was not saved: %s", tail(s));
    qp_send_str(s, "lifecycle request reboot\n");
    if (!qp_wait(s, "\naccepted\n", 10.0, true) || !qp_wait(s, "$ ok\n", 45.0, true))
        qp_fail("power probe: guest did not reboot: %s", tail(s));
    qp_send_str(s, "read-document /edtest\n");
    if (!qp_wait(s, "retained-through-reboot", 10.0, true))
        qp_fail("power probe: reboot lost the document: %s", tail(s));
    struct qp_qmp *q = qp_qmp(g);
    qp_send_str(s, "lifecycle request shutdown\n");
    if (!qp_wait(s, "\naccepted\n", 10.0, true))
        qp_fail("power probe: request not accepted: %s", tail(s));
    double deadline = qp_now() + 10.0;
    for (;;) {
        struct qp_json *r = qp_qmp_cmd(q, "{\"execute\":\"query-status\"}");
        const char *status = qp_json_str(r, "status");
        if (!status) qp_fail("power probe: query-status returned no status");
        if (!strcmp(status, "shutdown")) {
            qp_json_free(r);
            break;
        }
        if (qp_now() >= deadline)
            qp_fail("power probe: guest remained %s: %s", status, tail(s));
        qp_json_free(r);
        qp_sleep(0.05);
    }
    qp_stop(g);
    puts("power probe: PASS (document retained across reboot; guest reached QEMU shutdown)");
    return 0;
}
