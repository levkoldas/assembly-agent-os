/* 16 MiB TCP transfers between the guest and the Linux kernel's TCP over an
 * impaired link, in both directions, with SHA-256 agreement, after a check of
 * the guest's DNS resolver against the peer's responder.
 *
 * Usage: net_transfer_probe <peer-program>   (tests/tcp_loss_peer or
 * tests/tcp_sack_peer; see tests/peer.h and tests/peer_probe.h).  The peer
 * owns a private user + network namespace whose tap aa0 is 10.0.2.2; QEMU
 * joins the peer's relay with -netdev stream, so every guest frame crosses
 * the peer's seeded impairment and the guest's TCP talks to the kernel's TCP
 * directly.
 *
 *   resolver: the guest runs `resolve peer.test`, which must print 10.0.2.2,
 *             and `resolve missing.test`, which must fail after the peer's
 *             single NXDOMAIN answer (one query, well inside the resolver's
 *             first 1 s retransmission).  Every two consecutive queries the
 *             peer logged, including the ones the transfers make for
 *             peer.test, must differ in both transaction ID and UDP source
 *             port (RFC 5452 section 9.2).
 *   download: the peer serves 16 MiB of its seeded stream on 10.0.2.2:5001;
 *             the guest runs transfer-receive peer.test and prints the
 *             SHA-256 of what it read, which must equal the peer's SHA-256
 *             of what it sent.
 *   upload:   the guest runs transfer-send peer.test, sending 16 MiB of the
 *             PEER_GUEST_SEED stream to 10.0.2.2:5002; the peer must receive
 *             exactly that stream, byte for byte, and the guest's and the
 *             peer's SHA-256 must agree.
 * Each transfer must see every impairment of the profile (loss, and
 * reordering when enabled) in both directions; the counts are printed.
 *
 * Every wait is bounded.  A transfer fails when its host-side progress
 * (bytes the guest acknowledged, or bytes the peer received) does not
 * advance for STALL_S seconds, when it runs longer than TRANSFER_S, or when
 * the whole probe passes PROBE_S; the failure names the byte count reached,
 * the relay counters and the guest console tail. */
#define _GNU_SOURCE
#include "peer.h"
#include "peer_probe.h"

#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define WHO "net transfer probe"
#define BYTES 16777216ULL
#define RELAY_SEED 20261124ULL
#define SERVE_SEED 0x5345525645ULL /* "SERVE" */
#define STALL_S 30.0
#define TRANSFER_S 120.0 /* >= 140 KB/s */
#define PROBE_S 280.0    /* the Makefile's timeout 300 is the outer bound */

static struct pp_profile prof;

struct stats {
    uint64_t seen[2], dropped[2], reordered[2], progress; /* [0] guest->host, [1] host->guest */
};

static struct stats peer_stats(void)
{
    char line[512];
    struct stats s;
    pp_cmd("stats");
    pp_line(line, sizeof line, 10.0, "stats", NULL);
    if (sscanf(line, "stats %" SCNu64 " %" SCNu64 " %" SCNu64 " %" SCNu64 " %" SCNu64 " %" SCNu64 " %" SCNu64,
               &s.seen[0], &s.dropped[0], &s.reordered[0], &s.seen[1], &s.dropped[1], &s.reordered[1],
               &s.progress) != 7)
        qp_fail(WHO ": bad peer stats '%s'", line);
    return s;
}

static void describe(char *out, size_t cap, const struct stats *a, const struct stats *b)
{
    snprintf(out, cap,
             "guest->host seen %" PRIu64 " dropped %" PRIu64 " reordered %" PRIu64
             ", host->guest seen %" PRIu64 " dropped %" PRIu64 " reordered %" PRIu64,
             b->seen[0] - a->seen[0], b->dropped[0] - a->dropped[0], b->reordered[0] - a->reordered[0],
             b->seen[1] - a->seen[1], b->dropped[1] - a->dropped[1], b->reordered[1] - a->reordered[1]);
}

static bool result_ready(const char *buf, size_t len, void *ctx)
{
    (void)ctx;
    const char *at = qp_find(buf, len, "transfer sha256 ", 16);
    if (!at) at = qp_find(buf, len, "transfer failed ", 16);
    return at && memchr(at, '\n', len - (size_t)(at - buf));
}

/* Run one guest transfer command and return the guest's SHA-256 hex. */
static void guest_transfer(struct qp_serial *s, const char *name, const char *cmd,
                           const struct stats *before, char sha[65])
{
    char text[256], relay[512];
    snprintf(text, sizeof text, "%s\n", cmd);
    qp_clear(s);
    qp_send_str(s, text);
    double start = qp_now(), moved_at = start;
    /* Leave 10 s of the overall budget for the failure report. */
    double end = start + TRANSFER_S < pp_deadline() - 10 ? start + TRANSFER_S : pp_deadline() - 10;
    uint64_t progress = 0;
    for (;;) {
        double left = end - qp_now();
        if (left > 0 && qp_wait_for(s, left < 5.0 ? left : 5.0, result_ready, NULL)) break;
        struct stats now = peer_stats();
        if (now.progress != progress) {
            progress = now.progress;
            moved_at = qp_now();
        }
        describe(relay, sizeof relay, before, &now);
        size_t len;
        const char *out = qp_buf(s, &len);
        if (qp_now() - moved_at > STALL_S)
            qp_fail(WHO ": %s %s stalled at %" PRIu64 " of %llu bytes (no progress for %.0f s); relay %s; guest: %s",
                    prof.name, name, progress, BYTES, STALL_S, relay, qp_tail(out, len, 1500));
        if (qp_now() >= end)
            qp_fail(WHO ": %s %s timed out after %.0f s at %" PRIu64 " of %llu bytes; relay %s; guest: %s",
                    prof.name, name, qp_now() - start, progress, BYTES, relay, qp_tail(out, len, 1500));
    }
    size_t len;
    const char *out = qp_buf(s, &len);
    const char *at = qp_find(out, len, "transfer sha256 ", 16);
    if (!at) {
        struct stats now = peer_stats();
        describe(relay, sizeof relay, before, &now);
        qp_fail(WHO ": %s %s failed (host progress %" PRIu64 " bytes); relay %s; guest: %s", prof.name, name,
                now.progress, relay, qp_tail(out, len, 1500));
    }
    at += 16;
    size_t n = 0;
    while (n < 64 && at + n < out + len && at[n] && strchr("0123456789abcdef", at[n])) n++;
    if (n != 64 || at[64] != '\n')
        qp_fail(WHO ": %s %s: malformed result: %s", prof.name, name, qp_tail(out, len, 400));
    memcpy(sha, at, 64);
    sha[64] = 0;
    printf(WHO ": %s %s took %.1f s\n", prof.name, name, qp_now() - start);
}

static void check_impairment(const char *name, const struct stats *a, const struct stats *b)
{
    char relay[512];
    describe(relay, sizeof relay, a, b);
    printf(WHO ": %s %s relay %s\n", prof.name, name, relay);
    for (int d = 0; d < 2; d++) {
        if (prof.loss_ppm && b->dropped[d] == a->dropped[d])
            qp_fail(WHO ": %s %s: the relay dropped no segment %s; %s", prof.name, name,
                    d ? "host->guest" : "guest->host", relay);
        if (prof.reorder_ppm && b->reordered[d] == a->reordered[d])
            qp_fail(WHO ": %s %s: the relay reordered no segment %s; %s", prof.name, name,
                    d ? "host->guest" : "guest->host", relay);
    }
}

struct dns_query {
    unsigned id, port, qtype, rcode;
    char name[256];
};

/* The peer's DNS query log; returns the count. */
static unsigned peer_dns(struct dns_query *q, unsigned cap)
{
    char line[512];
    unsigned n;
    pp_cmd("dns");
    pp_line(line, sizeof line, 10.0, "DNS log", NULL);
    if (sscanf(line, "dns %u", &n) != 1 || n > cap) qp_fail(WHO ": bad peer DNS log header '%s'", line);
    for (unsigned i = 0; i < n; i++) {
        pp_line(line, sizeof line, 10.0, "DNS log entry", NULL);
        if (sscanf(line, "query %u %u %u %u %255s", &q[i].id, &q[i].port, &q[i].qtype, &q[i].rcode,
                   q[i].name) != 5)
            qp_fail(WHO ": bad peer DNS log entry '%s'", line);
    }
    return n;
}

/* RFC 5452 section 9.2: consecutive queries differ in ID and source port. */
static void check_dns_randomized(const struct dns_query *q, unsigned n)
{
    for (unsigned i = 1; i < n; i++)
        if (q[i].id == q[i - 1].id || q[i].port == q[i - 1].port)
            qp_fail(WHO ": DNS queries %u (%s id %u port %u) and %u (%s id %u port %u) share an ID or source port",
                    i - 1, q[i - 1].name, q[i - 1].id, q[i - 1].port, i, q[i].name, q[i].id, q[i].port);
}

static void check_resolver(struct qp_serial *s)
{
    size_t len;
    const char *out = qp_command(s, "resolve peer.test", pp_budget(30.0, "resolve peer.test"), &len);
    if (!qp_contains(out, len, "\n10.0.2.2\n"))
        qp_fail(WHO ": resolve peer.test did not print 10.0.2.2: %s", qp_tail(out, len, 400));
    double t0 = qp_now();
    out = qp_command(s, "resolve missing.test", pp_budget(30.0, "resolve missing.test"), &len);
    double took = qp_now() - t0;
    if (!qp_contains(out, len, "\nresolve failed\n"))
        qp_fail(WHO ": resolve missing.test did not fail as a lookup failure: %s", qp_tail(out, len, 400));

    static struct dns_query q[64];
    unsigned n = peer_dns(q, 64), hits = 0, misses = 0;
    for (unsigned i = 0; i < n; i++) {
        printf(WHO ": DNS query %u: %s type %u id %u source port %u rcode %u\n", i, q[i].name, q[i].qtype,
               q[i].id, q[i].port, q[i].rcode);
        if (q[i].qtype != 1) qp_fail(WHO ": resolve sent a type %u query for %s", q[i].qtype, q[i].name);
        if (!strcmp(q[i].name, "peer.test") && q[i].rcode == 0) hits++;
        else if (!strcmp(q[i].name, "missing.test") && q[i].rcode == 3) misses++;
        else qp_fail(WHO ": unexpected DNS query %s rcode %u", q[i].name, q[i].rcode);
    }
    if (!hits) qp_fail(WHO ": the responder saw no query for peer.test");
    if (misses != 1 || took >= 1.0)
        qp_fail(WHO ": resolve missing.test sent %u queries and took %.2f s; one NXDOMAIN answer must end it "
                "before the first retransmission (1 s)", misses, took);
    check_dns_randomized(q, n);
    printf(WHO ": resolver PASS (peer.test -> 10.0.2.2, missing.test NXDOMAIN in %.2f s)\n", took);
}

int main(int argc, char **argv)
{
    if (argc != 2) qp_fail("usage: %s <peer-program>", argv[0]);
    pp_init(WHO, PROBE_S);
    struct qp_guest *g;
    struct qp_serial *s = pp_boot("net-transfer", argv[1], RELAY_SEED, &prof, &g);
    if (!prof.loss_ppm) qp_fail(WHO ": peer %s does not impair the link", prof.name);
    printf(WHO ": %s loss %u ppm, reorder %u ppm in windows of %u\n", prof.name, prof.loss_ppm,
           prof.reorder_ppm, prof.window);

    check_resolver(s);

    char line[512], cmd[128], guest_sha[65], host_sha[65], verdict[64];
    uint64_t n;

    /* host -> guest */
    pp_cmd("serve 5001 %llu %llu", BYTES, SERVE_SEED);
    pp_line(line, sizeof line, 10.0, "serve listener", NULL);
    if (strcmp(line, "listening 5001")) qp_fail(WHO ": peer: %s", line);
    struct stats a = peer_stats();
    snprintf(cmd, sizeof cmd, "transfer-receive peer.test 5001 %llu", BYTES);
    guest_transfer(s, "download", cmd, &a, guest_sha);
    pp_line(line, sizeof line, 60.0, "served report", NULL);
    if (sscanf(line, "served %" SCNu64 " %64s", &n, host_sha) != 2) qp_fail(WHO ": peer: %s", line);
    if (n != BYTES || strcmp(host_sha, guest_sha))
        qp_fail(WHO ": %s download: host sent %" PRIu64 " bytes sha256 %s, guest read sha256 %s", prof.name, n,
                host_sha, guest_sha);
    struct stats b = peer_stats();
    check_impairment("download", &a, &b);

    /* guest -> host */
    pp_cmd("sink 5002 %llu %llu", BYTES, (unsigned long long)PEER_GUEST_SEED);
    pp_line(line, sizeof line, 10.0, "sink listener", NULL);
    if (strcmp(line, "listening 5002")) qp_fail(WHO ": peer: %s", line);
    a = peer_stats();
    snprintf(cmd, sizeof cmd, "transfer-send peer.test 5002 %llu", BYTES);
    guest_transfer(s, "upload", cmd, &a, guest_sha);
    pp_line(line, sizeof line, 60.0, "received report", NULL);
    if (sscanf(line, "received %" SCNu64 " %64s %63s", &n, host_sha, verdict) != 3)
        qp_fail(WHO ": peer: %s", line);
    if (n != BYTES || strcmp(verdict, "match") || strcmp(host_sha, guest_sha))
        qp_fail(WHO ": %s upload: host received %" PRIu64 " bytes (%s) sha256 %s, guest sent %llu bytes sha256 %s",
                prof.name, n, verdict, host_sha, BYTES, guest_sha);
    b = peer_stats();
    check_impairment("upload", &a, &b);

    static struct dns_query q[64];
    check_dns_randomized(q, peer_dns(q, 64));

    qp_stop(g);
    pp_finish();
    printf(WHO ": %s PASS (2 x %llu bytes, sha256 match)\n", prof.name, BYTES);
    return 0;
}
