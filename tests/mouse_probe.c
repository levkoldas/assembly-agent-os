/* Deterministic QEMU probe for relative mouse intake and pointer state.
 *
 * Boots the mouse fixture (absolute tablet replaced by virtio-mouse), injects
 * relative motion and a left-button press over QMP, then asks the shell for
 * its pointer snapshot and checks the decoded state on the serial console. */
#include "qemu_probe.h"

#include <stdio.h>
#include <string.h>

struct state {
    long v[5]; /* kind, x, y, buttons, wheel */
};

static struct state snapshot(struct qp_serial *s)
{
    size_t len;
    const char *out = qp_command(s, "input-pointer", 5.0, &len);
    static const char label[] = "pointer kind/x/y/buttons/wheel ";
    const char *at = qp_find(out, len, label, strlen(label));
    struct state st;
    int used = 0;
    char line[256];
    if (at) {
        const char *nl = memchr(at, '\n', len - (size_t)(at - out));
        size_t n = nl ? (size_t)(nl - at) : 0;
        if (n && n < sizeof line) {
            memcpy(line, at, n);
            line[n] = 0;
            if (line[n - 1] == '\r') line[--n] = 0;
            if (sscanf(line + strlen(label), "%ld %ld %ld %ld %ld%n", &st.v[0], &st.v[1], &st.v[2],
                       &st.v[3], &st.v[4], &used) == 5 && line[strlen(label) + (size_t)used] == 0)
                return st;
        }
    }
    qp_fail("mouse probe: expected pointer snapshot, got %s", qp_tail(out, len, 400));
}

static void expect_state(struct qp_serial *s, struct state want)
{
    struct state got;
    for (int i = 0; i < 8; i++) {
        got = snapshot(s);
        if (!memcmp(&got, &want, sizeof got)) return;
    }
    qp_fail("mouse probe: expected (%ld, %ld, %ld, %ld, %ld), got (%ld, %ld, %ld, %ld, %ld)",
            want.v[0], want.v[1], want.v[2], want.v[3], want.v[4],
            got.v[0], got.v[1], got.v[2], got.v[3], got.v[4]);
}

int main(void)
{
    struct qp_guest *g = qp_start("mouse", NULL);
    struct qp_serial *s = qp_serial(g, false);
    if (!qp_wait(s, "input: mouse ready", 20.0, true) || !qp_wait(s, "$ ok", 45.0, true))
        qp_fail("mouse probe: mouse or workspace did not become ready");
    struct qp_qmp *q = qp_qmp(g);
    struct state st = snapshot(s);
    if (st.v[0] != 4 || st.v[3] != 0 || st.v[4] != 0)
        qp_fail("mouse probe: unexpected initial state (%ld, %ld, %ld, %ld, %ld)",
                st.v[0], st.v[1], st.v[2], st.v[3], st.v[4]);
    struct qp_events ev = {0};
    qp_ev_rel(&ev, "x", 17);
    qp_ev_rel(&ev, "y", -11);
    qp_ev_btn(&ev, "left", true);
    qp_inject(q, &ev);
    expect_state(s, (struct state){{4, st.v[1] + 17, st.v[2] - 11, 1, 0}});
    qp_ev_btn(&ev, "left", false);
    qp_inject(q, &ev);
    expect_state(s, (struct state){{4, st.v[1] + 17, st.v[2] - 11, 0, 0}});
    qp_stop(g);
    puts("mouse probe: PASS");
    return 0;
}
