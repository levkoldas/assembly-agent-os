/* Check the ring-0 TCP diagnostics, then the guest's echo (port 7) and HTTP
 * (port 80) services when a client's request data and FIN arrive together:
 * the client writes its request and immediately shuts down its send side,
 * and the guest must still deliver the whole echo / response before its own
 * FIN.  Host forwards are added through QMP on free loopback ports.  Each
 * exchange runs on its own thread while the main thread keeps draining the
 * serial console: the guest's prints block while QEMU cannot deliver them,
 * and the HTTP server prints before it closes. */
#define _POSIX_C_SOURCE 200809L

#include "qemu_probe.h"

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int free_port(void)
{
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    socklen_t len = sizeof a;
    if (fd < 0 || bind(fd, (struct sockaddr *)&a, sizeof a) < 0 ||
        getsockname(fd, (struct sockaddr *)&a, &len) < 0)
        qp_fail("net TCP probe: no free loopback port: %s", strerror(errno));
    close(fd);
    return ntohs(a.sin_port);
}

/* Connect to 127.0.0.1:port, send req, shut down the send side and read to
 * end of stream within timeout seconds.  Returns the byte count, -1 when the
 * connection could not be made or broke. */
static long exchange(int port, const char *req, char *out, size_t cap, double timeout)
{
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons((unsigned short)port),
                            .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    if (fd < 0) return -1;
    if (connect(fd, (struct sockaddr *)&a, sizeof a) < 0) {
        close(fd);
        return -1;
    }
    size_t len = strlen(req);
    if (write(fd, req, len) != (ssize_t)len || shutdown(fd, SHUT_WR) < 0) {
        close(fd);
        return -1;
    }
    size_t got = 0;
    double deadline = qp_now() + timeout;
    for (;;) {
        double left = deadline - qp_now();
        if (left <= 0) break;
        struct pollfd p = {.fd = fd, .events = POLLIN};
        if (poll(&p, 1, (int)(left * 1000) + 1) <= 0) break;
        ssize_t n = read(fd, out + got, cap - 1 - got);
        if (n <= 0) {
            close(fd);
            out[got] = 0;
            return n == 0 ? (long)got : -1;
        }
        got += (size_t)n;
        if (got == cap - 1) break;
    }
    close(fd);
    out[got] = 0;
    return -1; /* no end of stream in time */
}

struct exchange_job {
    int port;
    const char *req;
    char *out;
    size_t cap;
    long result;
    atomic_bool done;
};

/* Repeat the exchange until it returns a reply (the guest needs its DHCP
 * lease before the forward reaches it) or 30 s pass. */
static void *exchange_retry(void *arg)
{
    struct exchange_job *j = arg;
    double deadline = qp_now() + 30.0;
    do {
        j->result = exchange(j->port, j->req, j->out, j->cap, 10.0);
        if (j->result > 0) break;
        qp_sleep(0.5);
    } while (qp_now() < deadline);
    atomic_store(&j->done, true);
    return NULL;
}

static long exchange_draining(struct qp_serial *s, int port, const char *req, char *out, size_t cap)
{
    struct exchange_job j = {.port = port, .req = req, .out = out, .cap = cap, .result = -1};
    pthread_t t;
    out[0] = 0;
    atomic_init(&j.done, false);
    if (pthread_create(&t, NULL, exchange_retry, &j) != 0)
        qp_fail("net TCP probe: cannot start the client thread");
    while (!atomic_load(&j.done)) qp_drain(s, 0.2);
    pthread_join(t, NULL);
    return j.result;
}

int main(void)
{
    struct qp_guest *g = qp_start("net-tcp", NULL);
    struct qp_serial *s = qp_serial(g, true);
    bool ready = qp_wait(s, "$ ok\n", 45.0, true);
    size_t len;
    const char *t = qp_transcript(s, &len);
    static const char *const names[] = {"net cc self-test", "net: tcp scale self-test"};
    for (size_t i = 0; i < 2; i++) {
        char pass[64], fail[64];
        snprintf(pass, sizeof pass, "%s PASS\n", names[i]);
        snprintf(fail, sizeof fail, "%s FAIL", names[i]);
        if (!qp_contains(t, len, pass) || qp_contains(t, len, fail))
            qp_fail("net TCP probe: missing or failed %s: %s", names[i], qp_tail(t, len, 2400));
    }
    if (!ready) qp_fail("net TCP probe: workspace did not start: %s", qp_tail(t, len, 2400));

    int echo_port = free_port(), http_port = free_port();
    struct qp_qmp *q = qp_qmp(g);
    qp_json_free(qp_qmp_cmd(q, "{\"execute\":\"human-monitor-command\",\"arguments\":"
                               "{\"command-line\":\"hostfwd_add net0 tcp:127.0.0.1:%d-:7\"}}",
                            echo_port));
    qp_json_free(qp_qmp_cmd(q, "{\"execute\":\"human-monitor-command\",\"arguments\":"
                               "{\"command-line\":\"hostfwd_add net0 tcp:127.0.0.1:%d-:80\"}}",
                            http_port));

    static char reply[16384];
    static const char echo_req[] = "data and FIN together\n";
    long n = exchange_draining(s, echo_port, echo_req, reply, sizeof reply);
    if (n != (long)strlen(echo_req) || memcmp(reply, echo_req, (size_t)n) != 0) {
        t = qp_transcript(s, &len);
        qp_fail("net TCP probe: echo with data+FIN returned %ld (\"%s\"): %s", n, reply,
                qp_tail(t, len, 2400));
    }
    static const char http_req[] = "GET /status HTTP/1.1\r\nHost: guest\r\n\r\n";
    n = exchange_draining(s, http_port, http_req, reply, sizeof reply);
    if (n <= 0 || strncmp(reply, "HTTP/1.1 200", 12) != 0 || !strstr(reply, "\r\n\r\nok\n")) {
        t = qp_transcript(s, &len);
        qp_fail("net TCP probe: HTTP with data+FIN returned %ld (\"%s\"): %s", n, reply,
                qp_tail(t, len, 2400));
    }
    qp_stop(g);
    puts("net TCP probe: PASS");
    return 0;
}
