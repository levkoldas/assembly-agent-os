/* 1000 concurrent TCP connections admitted by the guest.
 *
 * Usage: net_conns_probe <peer-program>   (tests/net_peer, the unimpaired
 * link of tests/peer.h).  Direction: host -> guest.  The peer's holder
 * process, a kernel TCP client inside the peer's namespace, connects to the
 * guest's echo service 10.0.2.15:7 through the relay: admission is the
 * passive-open path the connection table's cap governs, the always-on echo
 * server needs no guest command, the kernel's connect() completes only on
 * the guest's own SYN-ACK, and an echo answer can only come from a live
 * guest connection record.
 *
 * The holder opens CONNS connections with non-blocking connects, at most
 * WINDOW of them connecting or awaiting their first echo at a time, and
 * never closes one.  Every connection must echo its token.  A second round
 * then sends a distinct token on every connection and requires every echo
 * again, so all CONNS are live in the guest at once, and the guest's own
 * connection-summary must report at least CONNS live connections.  The
 * guest console is drained throughout so its per-connection log lines never
 * stall it on a full serial socket.
 *
 * Bounds: OPEN_S for round 0, ECHO_S for round 1, PROBE_S overall (the
 * Makefile's timeout 300 is the outer bound).  A failure reports how many
 * connections echoed, how many the guest refused or closed (with the first
 * error) and how many were still unanswered. */
#define _GNU_SOURCE
#include "peer_probe.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define WHO "net conns probe"
#define CONNS 1000
#define WINDOW 32
#define OPEN_S 120
#define ECHO_S 30
#define PROBE_S 280.0

struct round {
    unsigned echoed, closed, silent;
    int first_closed, first_silent;
    long ms;
    char why[128];
};

static void await_round(struct qp_serial *s, const char *what, double timeout, struct round *r)
{
    char line[512], want[32];
    snprintf(want, sizeof want, "conns %s ", what);
    pp_line(line, sizeof line, timeout, want, s);
    int used = 0;
    if (strncmp(line, want, strlen(want)) ||
        sscanf(line + strlen(want), "%u %u %u %d %d %ld %n", &r->echoed, &r->closed, &r->silent,
               &r->first_closed, &r->first_silent, &r->ms, &used) != 6 || !used)
        qp_fail(WHO ": bad peer report '%s'", line);
    snprintf(r->why, sizeof r->why, "%s", line + strlen(want) + used);
}

static void fail_round(struct qp_serial *s, const char *what, const struct round *r)
{
    size_t len;
    const char *out = qp_command(s, "connection-summary", pp_budget(10.0, "connection-summary"), &len);
    qp_fail(WHO ": %s: %u of %d connections echoed in %.1f s; %u refused or closed by the guest (first: "
            "connection %d, %s); %u unanswered at the deadline (first: connection %d); guest: %s",
            what, r->echoed, CONNS, r->ms / 1000.0, r->closed, r->first_closed, r->why, r->silent,
            r->first_silent, qp_tail(out, len, 400));
}

int main(int argc, char **argv)
{
    if (argc != 2) qp_fail("usage: %s <peer-program>", argv[0]);
    pp_init(WHO, PROBE_S);
    struct qp_guest *g;
    struct pp_profile prof;
    struct qp_serial *s = pp_boot("net-conns", argv[1], 1, &prof, &g);
    if (prof.loss_ppm || prof.reorder_ppm) qp_fail(WHO ": peer %s impairs the link", prof.name);

    struct round r;
    pp_cmd("conns open %d %d %d", CONNS, WINDOW, OPEN_S);
    await_round(s, "opened", OPEN_S + 10, &r);
    if (r.echoed != CONNS) fail_round(s, "opening", &r);
    printf(WHO ": %d connections opened and echoed in %.1f s\n", CONNS, r.ms / 1000.0);

    pp_cmd("conns echo %d", ECHO_S);
    await_round(s, "echoed", ECHO_S + 10, &r);
    if (r.echoed != CONNS) fail_round(s, "second round on the held connections", &r);
    printf(WHO ": all %d held connections echoed again in %.1f s\n", CONNS, r.ms / 1000.0);

    size_t len;
    const char *out = qp_command(s, "connection-summary", pp_budget(10.0, "connection-summary"), &len);
    const char *at = qp_find(out, len, "tcp live/timewait ", 18);
    long live = at ? strtol(at + 18, NULL, 10) : -1;
    if (live < CONNS)
        qp_fail(WHO ": guest connection-summary reports %ld live connections, want >= %d: %s", live, CONNS,
                qp_tail(out, len, 400));
    printf(WHO ": guest reports %ld live connections\n", live);

    char line[128];
    pp_cmd("conns close");
    pp_line(line, sizeof line, 10.0, "conns closed", s);
    qp_stop(g);
    pp_finish();
    printf(WHO ": PASS (%d concurrent connections admitted)\n", CONNS);
    return 0;
}
