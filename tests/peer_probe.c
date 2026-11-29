/* peer_probe.c - QEMU probe side of a tests/peer.h network peer. */
#define _GNU_SOURCE
#include "peer_probe.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/wait.h>
#include <unistd.h>

static const char *who = "peer probe";
static double probe_seconds, probe_end;
static pid_t peer_pid;
static int peer_in = -1, peer_out = -1;
static char peer_buf[65536];
static size_t peer_len;

static void peer_kill(void)
{
    if (peer_pid > 0) {
        kill(peer_pid, SIGKILL);
        waitpid(peer_pid, NULL, 0);
        peer_pid = 0;
    }
}

void pp_init(const char *name, double seconds)
{
    who = name;
    probe_seconds = seconds;
    probe_end = qp_now() + seconds;
    setvbuf(stdout, NULL, _IOLBF, 0);
    signal(SIGPIPE, SIG_IGN);
    atexit(peer_kill);
}

double pp_deadline(void) { return probe_end; }

double pp_budget(double want, const char *what)
{
    double left = probe_end - qp_now();
    if (left <= 0) qp_fail("%s: overall deadline of %.0f s passed while waiting for %s", who, probe_seconds, what);
    return want < left ? want : left;
}

static void peer_start(const char *prog, const char *sock, unsigned long long seed)
{
    int in[2], out[2];
    if (pipe2(in, O_CLOEXEC) || pipe2(out, O_CLOEXEC)) qp_fail("%s: pipe: %s", who, strerror(errno));
    pid_t parent = getpid();
    peer_pid = fork();
    if (peer_pid < 0) qp_fail("%s: fork: %s", who, strerror(errno));
    if (peer_pid == 0) {
        prctl(PR_SET_PDEATHSIG, SIGKILL);
        if (getppid() != parent) _exit(127);
        if (dup2(in[0], 0) < 0 || dup2(out[1], 1) < 0) _exit(127);
        char s[32];
        snprintf(s, sizeof s, "%llu", seed);
        execl(prog, prog, sock, s, (char *)NULL);
        dprintf(2, "%s: exec %s: %s\n", who, prog, strerror(errno));
        _exit(127);
    }
    close(in[0]);
    close(out[1]);
    peer_in = in[1];
    peer_out = out[0];
}

void pp_line(char *line, size_t cap, double timeout, const char *what, struct qp_serial *drain)
{
    timeout = pp_budget(timeout, what);
    double deadline = qp_now() + timeout;
    for (;;) {
        char *nl = memchr(peer_buf, '\n', peer_len);
        if (nl) {
            size_t n = (size_t)(nl - peer_buf);
            if (n >= cap) qp_fail("%s: peer line too long", who);
            memcpy(line, peer_buf, n);
            line[n] = 0;
            peer_len -= n + 1;
            memmove(peer_buf, nl + 1, peer_len);
            return;
        }
        double left = deadline - qp_now();
        if (left <= 0) qp_fail("%s: peer gave no %s within %.0f s", who, what, timeout);
        struct pollfd p = {peer_out, POLLIN, 0};
        int ms = drain ? 0 : (int)(left * 1000) + 1;
        if (poll(&p, 1, ms) < 0 && errno != EINTR) qp_fail("%s: poll: %s", who, strerror(errno));
        if (!p.revents) {
            if (drain) {
                qp_drain(drain, left < 0.05 ? left : 0.05);
                qp_clear(drain);
            }
            continue;
        }
        if (peer_len == sizeof peer_buf) qp_fail("%s: peer output overflow", who);
        ssize_t r = read(peer_out, peer_buf + peer_len, sizeof peer_buf - peer_len);
        if (r > 0) {
            peer_len += (size_t)r;
            continue;
        }
        qp_fail("%s: peer closed its output (exited) while %s was awaited; see its message above", who, what);
    }
}

void pp_cmd(const char *fmt, ...)
{
    char cmd[256];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(cmd, sizeof cmd - 1, fmt, ap);
    va_end(ap);
    if (n < 0 || n >= (int)sizeof cmd - 1) qp_fail("%s: control line too long", who);
    cmd[n++] = '\n';
    if (write(peer_in, cmd, (size_t)n) != n) qp_fail("%s: write to peer: %s", who, strerror(errno));
}

struct qp_serial *pp_boot(const char *name, const char *peer_prog, unsigned long long seed,
                          struct pp_profile *profile, struct qp_guest **guest)
{
    static char netdev[PATH_MAX + 128];
    static const char *extra[] = {"-netdev", netdev, NULL};
    struct qp_options opt = {.extra_args = extra};
    struct qp_guest *g = qp_prepare(name, &opt);
    char sock[PATH_MAX];
    snprintf(sock, sizeof sock, "%s/link.sock", qp_workspace(g));
    snprintf(netdev, sizeof netdev, "stream,id=net0,server=off,addr.type=unix,addr.path=%s", sock);

    peer_start(peer_prog, sock, seed);
    char line[512];
    pp_line(line, sizeof line, 10.0, "ready line", NULL);
    if (sscanf(line, "ready %63s loss_ppm=%u reorder_ppm=%u window=%u", profile->name, &profile->loss_ppm,
               &profile->reorder_ppm, &profile->window) != 4)
        qp_fail("%s: bad peer ready line '%s'", who, line);

    qp_launch(g);
    struct qp_serial *s = qp_serial(g, false);
    if (!qp_wait(s, "net: DHCP 10.0.2.15", pp_budget(45.0, "the DHCP lease"), false) ||
        !qp_wait(s, "$ ok\n", pp_budget(45.0, "the workspace"), true)) {
        size_t len;
        const char *b = qp_buf(s, &len);
        qp_fail("%s: guest did not get its lease and start the workspace: %s", who, qp_tail(b, len, 1500));
    }
    *guest = g;
    return s;
}

void pp_finish(void)
{
    close(peer_in);
    int status = 0;
    double end = qp_now() + pp_budget(5.0, "the peer to exit");
    pid_t r;
    while ((r = waitpid(peer_pid, &status, WNOHANG)) == 0 && qp_now() < end) qp_sleep(0.05);
    if (r != peer_pid || !WIFEXITED(status) || WEXITSTATUS(status))
        qp_fail("%s: peer did not exit cleanly within 5 s (status %d)", who, status);
    peer_pid = 0;
}
