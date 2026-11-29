/* Deterministic QEMU probe for virtio-multitouch intake and gestures.
 *
 * Boots the kernel with the keyboard/tablet/multitouch profile, injects evdev
 * frames over QMP, and asserts the driver's serial transition traces.  The
 * disk is opened with -snapshot so parallel checks cannot mutate it.  The
 * 20 ms gaps between frames are part of the gesture input (tap and drag
 * timing), not waits for guest output. */
#include "qemu_probe.h"

#include <stdio.h>
#include <string.h>

static struct qp_guest *g;
static struct qp_serial *s;
static struct qp_qmp *q;

static bool expect(const char *needle, double timeout)
{
    if (qp_wait(s, needle, timeout, true)) return true;
    size_t tlen, blen;
    const char *t = qp_transcript(s, &tlen);
    qp_buf(s, &blen);
    fprintf(stderr, "FAIL: wanted '%s' after byte offset %zu\n", needle, tlen - blen);
    /* Last 20 multitouch trace lines. */
    const char *lines[20];
    size_t lens[20], n = 0;
    for (const char *p = t; p < t + tlen; ) {
        const char *nl = memchr(p, '\n', (size_t)(t + tlen - p));
        size_t l = nl ? (size_t)(nl - p) : (size_t)(t + tlen - p);
        if (qp_find(p, l, "input: mt", 9)) {
            lines[n % 20] = p;
            lens[n % 20] = l;
            n++;
        }
        p += l + 1;
    }
    fputs("mt trace so far:\n", stderr);
    for (size_t i = n > 20 ? n - 20 : 0; i < n; i++)
        fprintf(stderr, "%.*s\n", (int)lens[i % 20], lines[i % 20]);
    fprintf(stderr, "%s\n", qp_tail(t, tlen, 2000));
    return false;
}

struct contact {
    long slot, tid, x, y;
};

static void begin(struct qp_events *e, const struct contact *c, size_t n)
{
    for (size_t i = 0; i < n; i++) {
        qp_ev_mtt(e, "begin", c[i].slot, c[i].tid, "x", 0);
        qp_ev_mtt(e, "data", c[i].slot, c[i].tid, "x", c[i].x);
        qp_ev_mtt(e, "data", c[i].slot, c[i].tid, "y", c[i].y);
    }
}

/* DATA events do not carry a slot selector in QEMU's virtio mapping; UPDATE
 * emits ABS_MT_SLOT + tracking id first. */
static void move(struct qp_events *e, const struct contact *c, size_t n)
{
    for (size_t i = 0; i < n; i++) {
        qp_ev_mtt(e, "update", c[i].slot, c[i].tid, "x", 0);
        qp_ev_mtt(e, "data", c[i].slot, c[i].tid, "x", c[i].x);
        qp_ev_mtt(e, "data", c[i].slot, c[i].tid, "y", c[i].y);
    }
}

static void begin1(long slot, long tid, long x, long y)
{
    struct qp_events e = {0};
    begin(&e, &(struct contact){slot, tid, x, y}, 1);
    qp_inject(q, &e);
}

static void move1(long slot, long tid, long x, long y)
{
    struct qp_events e = {0};
    move(&e, &(struct contact){slot, tid, x, y}, 1);
    qp_inject(q, &e);
}

static void end(long slot)
{
    struct qp_events e = {0};
    qp_ev_mtt(&e, "end", slot, -1, "x", 0);
    qp_inject(q, &e);
}

static bool expect_ev(unsigned kind, long slot, long tid, long x, long y, long x2, long y2, long ratio)
{
    char line[160];
    snprintf(line, sizeof line, "input: mt ev %08x %08x %08x %08x %08x %08x %08x %08x", kind,
             (unsigned)slot, (unsigned)tid, (unsigned)x, (unsigned)y, (unsigned)x2, (unsigned)y2,
             (unsigned)ratio);
    return expect(line, 6.0);
}

int main(void)
{
    g = qp_start("mt", NULL);
    s = qp_serial(g, true);
    bool ok = true;
    /* Boot markers: multitouch setup proves the event buffers are posted. */
    static const char *const markers[] = {
        "input: keyboard ready", "input: tablet ready", "input: multitouch ready",
        "input: mt state min 00000000 0000000a 00007fff 00007fff", "$ ok\n",
    };
    for (size_t i = 0; i < 5; i++) ok &= expect(markers[i], 45.0);
    if (!ok) qp_fail("mt probe: guest did not finish booting");
    q = qp_qmp(g);
    qp_sleep(0.2);

    /* tap: begin frame starts a candidate, release inside 250 ms */
    begin1(0, 0, 4000, 5000);
    ok &= expect("input: mt contacts 00000001", 6.0);
    qp_sleep(0.02);
    end(0);
    ok &= expect("input: mt contacts 00000000", 6.0);
    ok &= expect_ev(1, 0, 0, 4000, 5000, 4000, 5000, 0);

    /* drag: cross the 192-unit slop, then two sampled moves and end */
    begin1(0, 7, 1000, 1000);
    ok &= expect("input: mt contacts 00000001", 6.0);
    qp_sleep(0.02);
    move1(0, 7, 1300, 1000);
    ok &= expect_ev(2, 0, 7, 1000, 1000, 1300, 1000, 0);
    qp_sleep(0.02);
    move1(0, 7, 1500, 1000);
    ok &= expect_ev(3, 0, 7, 1500, 1000, 200, 0, 0);
    qp_sleep(0.02);
    end(0);
    ok &= expect("input: mt contacts 00000000", 6.0);
    ok &= expect_ev(4, 0, 7, 1500, 1000, 500, 0, 0);

    /* pinch: two contacts, doubled distance, one release ends it */
    struct qp_events e = {0};
    begin(&e, (struct contact[]){{0, 0, 1000, 1000}, {1, 1, 2000, 1000}}, 2);
    qp_inject(q, &e);
    ok &= expect("input: mt contacts 00000002", 6.0);
    ok &= expect_ev(5, 0, 0, 1500, 1000, 2000, 1000, 0x10000);
    qp_sleep(0.02);
    move(&e, (struct contact[]){{0, 0, 500, 1000}, {1, 1, 2500, 1000}}, 2);
    qp_inject(q, &e);
    ok &= expect_ev(6, 0, 0, 1500, 1000, 2500, 1000, 0x20000);
    qp_sleep(0.02);
    end(1);
    ok &= expect("input: mt contacts 00000001", 6.0);
    ok &= expect_ev(7, 0, 0, 1500, 1000, 0, 0, 0x20000);
    qp_sleep(0.02);
    end(0);
    ok &= expect("input: mt contacts 00000000", 6.0);

    /* overflow: a rejected slot sequence cannot touch slot 0 */
    begin1(0, 5, 100, 200);
    ok &= expect("input: mt contacts 00000001", 6.0);
    begin1(12, 99, 999, 999);
    ok &= expect("input: mt overflow 00000001", 6.0);
    qp_sleep(0.02);
    end(0);
    ok &= expect("input: mt contacts 00000000", 6.0);
    ok &= expect_ev(1, 0, 5, 100, 200, 100, 200, 0);

    /* keyboard path remains live in the same profile */
    static const char *const keys[] = {"h", "e", "l", "p", "ret"};
    for (size_t i = 0; i < 5; i++) qp_ev_press(&e, keys[i]);
    qp_inject(q, &e);
    ok &= expect("fetch-http", 8.0);

    if (!ok) qp_fail("mt probe: FAIL");
    qp_stop(g);
    puts("mt probe: PASS");
    return 0;
}
