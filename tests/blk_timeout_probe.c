/* A virtio-blk request that misses its deadline must be abandoned with its
 * buffers and the device reset. Every other outstanding request then settles
 * either as completed (the device may finish it while draining for the reset,
 * virtio v1.2 section 2.4) or as BLK_ECANCELED (retired by the reset); only
 * after the reset is the abandoned request released, and the queue must then
 * serve requests again. Deterministic retirement of unfinished requests is
 * covered by tests/ring_probe.
 *
 * The boot-check kernel runs with "blk-timeout" on its command line against
 * a QEMU null-co block backend whose every request takes 2 s, longer than
 * the 100 ms deadline of the diagnostic (drivers/blk.asm
 * blk_timeout_self_test). */
#include "qemu_probe.h"

#include <stdio.h>
#include <string.h>

static const char *const ORDER[] = {
    "blk timeout self-test ",
    "virtio-blk: request timed out; resetting the device\n",
    "virtio-blk: device reset complete; abandoned request released\n",
    "virtio-blk: other requests settled by the reset; retired ",
    "PASS\n",
    NULL,
};

int main(void)
{
    struct qp_guest *g = qp_start("blk-timeout", NULL);
    struct qp_serial *s = qp_serial(g, true);
    bool done = qp_wait(s, "blk timeout self-test ", 45.0, false) &&
                qp_wait(s, "\n", 1.0, false);
    size_t len;
    const char *t = qp_transcript(s, &len);
    /* The result line follows the anchor; wait for PASS or FAIL. */
    double deadline = qp_now() + 30.0;
    while (done && qp_now() < deadline) {
        t = qp_transcript(s, &len);
        const char *a = qp_find(t, len, ORDER[0], strlen(ORDER[0]));
        if (a && (qp_find(a, len - (size_t)(a - t), "PASS\n", 5) ||
                  qp_find(a, len - (size_t)(a - t), "FAIL", 4)))
            break;
        qp_drain(s, 0.5);
    }
    t = qp_transcript(s, &len);
    const char *at = t;
    for (size_t i = 0; ORDER[i]; i++) {
        const char *p = qp_find(at, len - (size_t)(at - t), ORDER[i], strlen(ORDER[i]));
        if (!p)
            qp_fail("blk timeout probe: missing (in order) \"%s\": %s", ORDER[i], qp_tail(t, len, 2400));
        at = p + strlen(ORDER[i]);
    }
    if (qp_contains(t, len, "FAIL"))
        qp_fail("blk timeout probe: FAIL: %s", qp_tail(t, len, 2400));
    qp_stop(g);
    puts("blk timeout probe: PASS (timeout -> reset -> retired -> released, queue recovered)");
    return 0;
}
