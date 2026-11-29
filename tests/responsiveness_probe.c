/* Key-echo latency while a 16 MiB TCP transfer runs (the workspace task split,
 * system/work_dispatch.asm).
 *
 * Usage: responsiveness_probe <peer-program>   (tests/net_peer: the
 * unimpaired link of tests/peer.h, so the transfer runs as fast as the guest
 * stack moves it).  The peer serves 16 MiB of its seeded stream on
 * 10.0.2.2:5001 and the guest runs `transfer-receive 10.0.2.2 5001 16777216`,
 * which stays pending in the shell while net_task receives and ui_task hashes
 * the borrowed spans.  Meanwhile the probe types keys and times their echo:
 * the shell's type-ahead echoes each printable key, and the erase of a
 * Backspace ("\b \b"), to the serial console as soon as ui_task takes it.
 * Keys alternate between the two input paths, each a full device-to-echo
 * path through input_task and ui_task:
 *   serial:   a byte on COM1 (IOAPIC receive interrupt -> input_task),
 *   keyboard: a virtio-keyboard press injected through QMP input-send-event
 *             (eventq interrupt -> input_task).
 * A sample is the time from just before the key is sent to the arrival of its
 * echo; each waits for its echo before the next is sent, so every echo is
 * attributed.  Keys are sent as 'x' / Backspace pairs, so the type-ahead the
 * shell replays after the transfer is empty.
 *
 * A key sent as the transfer ends is not a sample.
 *
 * Pass: at least MIN_SAMPLES samples during the transfer, p99 below 50 ms,
 * and the transfer's SHA-256 equal to the peer's.  The p50, p99 and maximum
 * per path and overall are printed.  Every wait is bounded (ECHO_S per echo,
 * TRANSFER_S for the transfer, PROBE_S overall). */
#define _GNU_SOURCE
#include "peer.h"
#include "peer_probe.h"

#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define WHO "responsiveness probe"
#define BYTES 16777216ULL
#define SERVE_SEED 0x4543484FULL /* "ECHO" */
#define P99_LIMIT_MS 50.0
#define MIN_SAMPLES 20
#define MAX_SAMPLES 100000
#define ECHO_S 2.0
#define TRANSFER_S 120.0
#define PROBE_S 280.0

struct echo_wait {
    size_t from;
    const char *needle;
    size_t needle_len;
};

static bool transfer_done(const char *buf, size_t len)
{
    const char *at = qp_find(buf, len, "transfer sha256 ", 16);
    if (!at) at = qp_find(buf, len, "transfer failed ", 16);
    return at && memchr(at, '\n', len - (size_t)(at - buf));
}

/* The key's echo arrived, or the transfer ended (keys then go to the line
 * editor, which echoes nothing to serial until Enter). */
static bool echoed(const char *buf, size_t len, void *ctx)
{
    const struct echo_wait *w = ctx;
    return (len > w->from && qp_find(buf + w->from, len - w->from, w->needle, w->needle_len)) ||
           transfer_done(buf, len);
}

static int cmp_double(const void *a, const void *b)
{
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : x > y;
}

struct series {
    const char *name;
    double *ms;
    size_t n;
};

static double quantile(double *sorted, size_t n, double q)
{
    size_t i = (size_t)(q * (double)(n - 1) + 0.999999);
    return sorted[i < n ? i : n - 1];
}

static void report(struct series *s)
{
    if (!s->n) {
        printf(WHO ": %s: no samples\n", s->name);
        return;
    }
    qsort(s->ms, s->n, sizeof *s->ms, cmp_double);
    printf(WHO ": %s: %zu echoes, p50 %.2f ms, p99 %.2f ms, max %.2f ms\n", s->name, s->n,
           quantile(s->ms, s->n, 0.50), quantile(s->ms, s->n, 0.99), s->ms[s->n - 1]);
}

int main(int argc, char **argv)
{
    if (argc != 2) qp_fail("usage: %s <peer-program>", argv[0]);
    pp_init(WHO, PROBE_S);
    struct qp_guest *g;
    struct pp_profile prof;
    struct qp_serial *s = pp_boot("responsiveness", argv[1], 1, &prof, &g);
    if (prof.loss_ppm || prof.reorder_ppm) qp_fail(WHO ": peer %s impairs the link", prof.name);
    struct qp_qmp *q = qp_qmp(g);

    char line[512], host_sha[65];
    pp_cmd("serve 5001 %llu %llu", BYTES, SERVE_SEED);
    pp_line(line, sizeof line, 10.0, "serve listener", NULL);
    if (strcmp(line, "listening 5001")) qp_fail(WHO ": peer: %s", line);

    static double all[MAX_SAMPLES], serial_ms[MAX_SAMPLES], kbd_ms[MAX_SAMPLES];
    struct series ser = {"serial", serial_ms, 0}, kbd = {"keyboard", kbd_ms, 0}, total = {"all", all, 0};

    char cmd[128];
    snprintf(cmd, sizeof cmd, "transfer-receive 10.0.2.2 5001 %llu\n", BYTES);
    qp_clear(s);
    qp_send_str(s, cmd);
    /* The shell prints the accepted line, then the command is pending. */
    if (!qp_wait(s, "transfer-receive 10.0.2.2 5001", pp_budget(10.0, "command echo"), false))
        qp_fail(WHO ": the shell did not accept the transfer command");
    double start = qp_now();
    size_t len;
    unsigned key = 0;
    for (;;) {
        const char *now_out = qp_buf(s, &len);
        if (transfer_done(now_out, len)) break;
        if (qp_now() - start > TRANSFER_S)
            qp_fail(WHO ": transfer still running after %.0f s; guest: %s", TRANSFER_S, qp_tail(qp_buf(s, &len), len, 600));
        if (total.n + 2 > MAX_SAMPLES) qp_fail(WHO ": sample buffer full");
        /* One 'x' / Backspace pair per path, alternating paths per pair. */
        bool keyboard = (key / 2) & 1;
        bool erase = key & 1;
        struct echo_wait w = {len, erase ? "\b \b" : "x", erase ? 3 : 1};
        double t0 = qp_now();
        if (keyboard) {
            struct qp_events e = {0};
            qp_ev_press(&e, erase ? "backspace" : "x");
            qp_inject(q, &e);
        } else {
            qp_send(s, erase ? "\x7f" : "x", 1);
        }
        if (!qp_wait_for(s, pp_budget(ECHO_S, "key echo"), echoed, &w))
            qp_fail(WHO ": no echo of a %s %s within %.0f s (%zu echoes so far); guest: %s",
                    keyboard ? "keyboard" : "serial", erase ? "Backspace" : "key", ECHO_S, total.n,
                    qp_tail(qp_buf(s, &len), len, 600));
        double ms = (qp_now() - t0) * 1000.0;
        const char *after = qp_buf(s, &len);
        if (!(len > w.from && qp_find(after + w.from, len - w.from, w.needle, w.needle_len))) break;
        all[total.n++] = ms;
        struct series *path = keyboard ? &kbd : &ser;
        path->ms[path->n++] = ms;
        key++;
    }
    double took = qp_now() - start;

    const char *out = qp_buf(s, &len);
    const char *at = qp_find(out, len, "transfer sha256 ", 16);
    if (!at) qp_fail(WHO ": transfer failed: %s", qp_tail(out, len, 600));
    at += 16;
    char guest_sha[65];
    size_t n = 0;
    while (n < 64 && at + n < out + len && strchr("0123456789abcdef", at[n])) n++;
    if (n != 64) qp_fail(WHO ": malformed transfer result: %s", qp_tail(out, len, 400));
    memcpy(guest_sha, at, 64);
    guest_sha[64] = 0;
    uint64_t served;
    pp_line(line, sizeof line, 30.0, "served report", s);
    if (sscanf(line, "served %" SCNu64 " %64s", &served, host_sha) != 2) qp_fail(WHO ": peer: %s", line);
    if (served != BYTES || strcmp(host_sha, guest_sha))
        qp_fail(WHO ": host sent %" PRIu64 " bytes sha256 %s, guest read sha256 %s", served, host_sha, guest_sha);
    printf(WHO ": 16 MiB transfer took %.1f s, sha256 match\n", took);

    report(&ser);
    report(&kbd);
    report(&total);
    if (total.n < MIN_SAMPLES)
        qp_fail(WHO ": only %zu echoes during the transfer, need %d", total.n, MIN_SAMPLES);
    double p99 = quantile(all, total.n, 0.99);
    if (p99 >= P99_LIMIT_MS) qp_fail(WHO ": key-echo p99 %.2f ms is not below %.0f ms", p99, P99_LIMIT_MS);

    qp_stop(g);
    pp_finish();
    printf(WHO ": PASS (key-echo p99 %.2f ms < %.0f ms over %zu echoes during a 16 MiB transfer)\n", p99,
           P99_LIMIT_MS, total.n);
    return 0;
}
