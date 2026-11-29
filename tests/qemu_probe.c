/* Private QEMU workspace and serial/QMP transports for guest probes. */
#define _GNU_SOURCE
#include "qemu_probe.h"

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/inotify.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define MAX_GUESTS 8

struct qp_serial {
    struct qp_guest *g;
    int fd;
    struct qp_str buf;
    bool capture;
    struct qp_str transcript;
};

struct qp_qmp {
    struct qp_guest *g;
    int fd;
    struct qp_str in;
};

struct qp_guest {
    char name[64];
    char workspace[PATH_MAX - 64];
    char disk[PATH_MAX];
    char log_path[PATH_MAX];
    struct qp_options opt;
    pid_t pid;
    int pidfd;
    bool running;
    struct qp_serial *serial;
    struct qp_qmp *qmp;
};

static struct qp_guest *live[MAX_GUESTS];
static bool failing;

/* ------------------------------------------------------------------ */
/* Utilities                                                           */

double qp_now(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

void qp_sleep(double seconds)
{
    if (seconds <= 0) return;
    struct timespec ts = {(time_t)seconds, (long)((seconds - (double)(time_t)seconds) * 1e9)};
    while (nanosleep(&ts, &ts) && errno == EINTR) {}
}

void *qp_alloc(size_t size)
{
    void *p = calloc(1, size ? size : 1);
    if (!p) qp_fail("probe: out of memory");
    return p;
}

static int ms_until(double deadline)
{
    double left = deadline - qp_now();
    if (left <= 0) return 0;
    return left > 1e6 ? 1000000000 : (int)(left * 1000.0) + 1;
}

void qp_str_put(struct qp_str *s, const void *data, size_t len)
{
    if (s->len + len + 1 > s->cap) {
        size_t cap = s->cap ? s->cap : 4096;
        while (cap < s->len + len + 1) cap *= 2;
        char *p = realloc(s->data, cap);
        if (!p) qp_fail("probe: out of memory");
        s->data = p;
        s->cap = cap;
    }
    if (len) memcpy(s->data + s->len, data, len);
    s->len += len;
    s->data[s->len] = 0;
}

void qp_str_printf(struct qp_str *s, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    int need = vsnprintf(NULL, 0, fmt, ap);
    va_end(ap);
    if (need < 0) qp_fail("probe: format failure");
    qp_str_put(s, "", 0);
    if (s->len + (size_t)need + 1 > s->cap) {
        size_t cap = s->cap;
        while (cap < s->len + (size_t)need + 1) cap *= 2;
        char *p = realloc(s->data, cap);
        if (!p) qp_fail("probe: out of memory");
        s->data = p;
        s->cap = cap;
    }
    va_start(ap, fmt);
    vsnprintf(s->data + s->len, (size_t)need + 1, fmt, ap);
    va_end(ap);
    s->len += (size_t)need;
}

void qp_str_clear(struct qp_str *s)
{
    s->len = 0;
    if (s->data) s->data[0] = 0;
}

const char *qp_find(const char *hay, size_t len, const void *needle, size_t needle_len)
{
    return memmem(hay, len, needle, needle_len);
}

bool qp_contains(const char *hay, size_t len, const char *needle)
{
    return qp_find(hay, len, needle, strlen(needle)) != NULL;
}

size_t qp_count(const char *hay, size_t len, const char *needle)
{
    size_t n = 0, nl = strlen(needle);
    const char *p = hay, *end = hay + len;
    while ((p = memmem(p, (size_t)(end - p), needle, nl))) {
        n++;
        p += nl;
    }
    return n;
}

const char *qp_tail(const char *data, size_t len, size_t max)
{
    static char out[4][8192];
    static int slot;
    char *o = out[slot = (slot + 1) % 4], *w = o;
    size_t start = len > max ? len - max : 0;
    for (size_t i = start; i < len && w < o + sizeof out[0] - 5; i++) {
        unsigned char c = (unsigned char)data[i];
        if (c == '\n' || c == '\t' || (c >= 0x20 && c < 0x7F)) *w++ = (char)c;
        else w += snprintf(w, 5, "\\x%02x", c);
    }
    *w = 0;
    return o;
}

/* ------------------------------------------------------------------ */
/* Workspace and process lifecycle                                    */

static void remove_workspace(struct qp_guest *g)
{
    DIR *d = opendir(g->workspace);
    if (!d) return;
    struct dirent *e;
    char path[PATH_MAX + 256];
    while ((e = readdir(d))) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        snprintf(path, sizeof path, "%s/%s", g->workspace, e->d_name);
        unlink(path);
    }
    closedir(d);
    rmdir(g->workspace);
}

static void forget(struct qp_guest *g)
{
    for (int i = 0; i < MAX_GUESTS; i++)
        if (live[i] == g) live[i] = NULL;
    if (g->serial) close(g->serial->fd);
    if (g->qmp) close(g->qmp->fd);
    if (g->pidfd >= 0) close(g->pidfd);
    remove_workspace(g);
}

static void kill_and_reap(struct qp_guest *g)
{
    if (!g->running) return;
    kill(g->pid, SIGKILL);
    while (waitpid(g->pid, NULL, 0) < 0 && errno == EINTR) {}
    g->running = false;
}

_Noreturn void qp_fail(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    va_end(ap);
    fputc('\n', stderr);
    if (!failing) {
        failing = true;
        for (int i = 0; i < MAX_GUESTS; i++) {
            struct qp_guest *g = live[i];
            if (!g) continue;
            kill_and_reap(g);
            size_t len = 0;
            FILE *f = fopen(g->log_path, "rb");
            if (f) {
                char chunk[65536];
                fprintf(stderr, "%s probe: QEMU output:\n", g->name);
                while ((len = fread(chunk, 1, sizeof chunk, f)) > 0) fwrite(chunk, 1, len, stderr);
                fclose(f);
            }
            forget(g);
        }
    }
    exit(1);
}

static void on_signal(int sig)
{
    for (int i = 0; i < MAX_GUESTS; i++)
        if (live[i] && live[i]->running) kill(live[i]->pid, SIGKILL);
    signal(sig, SIG_DFL);
    raise(sig);
}

static void copy_file(const char *from, const char *to)
{
    int in = open(from, O_RDONLY | O_CLOEXEC);
    if (in < 0) qp_fail("probe: cannot open %s: %s", from, strerror(errno));
    int out = open(to, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (out < 0) qp_fail("probe: cannot create %s: %s", to, strerror(errno));
    static char buf[1 << 20];
    for (;;) {
        ssize_t n = read(in, buf, sizeof buf);
        if (n < 0 && errno == EINTR) continue;
        if (n < 0) qp_fail("probe: read %s: %s", from, strerror(errno));
        if (n == 0) break;
        for (ssize_t off = 0; off < n; ) {
            ssize_t w = write(out, buf + off, (size_t)(n - off));
            if (w < 0 && errno == EINTR) continue;
            if (w < 0) qp_fail("probe: write %s: %s", to, strerror(errno));
            off += w;
        }
    }
    close(in);
    if (close(out)) qp_fail("probe: write %s: %s", to, strerror(errno));
}

struct qp_guest *qp_prepare(const char *name, const struct qp_options *opt)
{
    static bool handlers;
    if (!handlers) {
        handlers = true;
        signal(SIGINT, on_signal);
        signal(SIGTERM, on_signal);
        signal(SIGHUP, on_signal);
        signal(SIGPIPE, SIG_IGN);
    }
    struct qp_guest *g = qp_alloc(sizeof *g);
    int slot = 0;
    while (slot < MAX_GUESTS && live[slot]) slot++;
    if (slot == MAX_GUESTS) qp_fail("probe: too many guests");
    snprintf(g->name, sizeof g->name, "%s", name);
    if (opt) g->opt = *opt;
    if (!g->opt.startup_timeout) g->opt.startup_timeout = 25.0;
    g->pidfd = -1;
    const char *tmp = getenv("TMPDIR");
    snprintf(g->workspace, sizeof g->workspace, "%s/%s-XXXXXX", tmp && *tmp ? tmp : "/tmp", name);
    if (!mkdtemp(g->workspace)) qp_fail("probe: mkdtemp: %s", strerror(errno));
    live[slot] = g;
    snprintf(g->disk, sizeof g->disk, "%s/disk.img", g->workspace);
    snprintf(g->log_path, sizeof g->log_path, "%s/qemu.log", g->workspace);
    copy_file(g->opt.disk_source ? g->opt.disk_source : "disk.img", g->disk);
    return g;
}

const char *qp_workspace(const struct qp_guest *g) { return g->workspace; }
const char *qp_disk(const struct qp_guest *g) { return g->disk; }

static char *replace_disk(const char *arg, const char *disk)
{
    const char *key = "file=disk.img";
    const char *at = strstr(arg, key);
    size_t n = strlen(arg) + strlen(disk) + 8;
    char *out = qp_alloc(n);
    if (!at) {
        memcpy(out, arg, strlen(arg));
        return out;
    }
    snprintf(out, n, "%.*sfile=%s%s", (int)(at - arg), arg, disk, at + strlen(key));
    return out;
}

void qp_launch(struct qp_guest *g)
{
    const char *qemu = getenv("GUEST_QEMU");
    if (!qemu || !*qemu) qemu = "qemu-system-x86_64";
    const char *raw_env = getenv("GUEST_ARGS");
    char *raw = strdup(raw_env ? raw_env : "");
    if (!raw) qp_fail("probe: out of memory");
    size_t cap = 64, argc = 0;
    char **argv = qp_alloc(cap * sizeof *argv);
#define PUSH(x) do { if (argc + 2 > cap) { cap *= 2; argv = realloc(argv, cap * sizeof *argv); \
        if (!argv) qp_fail("probe: out of memory"); } argv[argc++] = (x); } while (0)
    PUSH((char *)qemu);
    char *words[1024];
    size_t nwords = 0;
    for (char *tok = strtok(raw, " \t\n"); tok; tok = strtok(NULL, " \t\n")) {
        if (nwords == 1024) qp_fail("probe: GUEST_ARGS has too many words");
        words[nwords++] = tok;
    }
    for (size_t i = 0; i < nwords; i++) {
        if (g->opt.no_multitouch && !strcmp(words[i], "-device") && i + 1 < nwords &&
            strstr(words[i + 1], "virtio-multitouch")) {
            i++;
            continue;
        }
        PUSH(replace_disk(words[i], g->disk));
    }
    for (const char *const *a = g->opt.extra_args; a && *a; a++) PUSH((char *)*a);
    char *serial = qp_alloc(PATH_MAX + 64), *qmp = qp_alloc(PATH_MAX + 64);
    snprintf(serial, PATH_MAX + 64, "unix:%s/serial.sock,server=on,wait=on", g->workspace);
    snprintf(qmp, PATH_MAX + 64, "unix:%s/qmp.sock,server=on,wait=off", g->workspace);
    PUSH("-serial");
    PUSH(serial);
    PUSH("-qmp");
    PUSH(qmp);
    if (!g->opt.persistent) PUSH("-snapshot");
    PUSH("-display");
    PUSH("none");
    for (const char *const *t = g->opt.trace; t && *t; t++) {
        char *ev = qp_alloc(strlen(*t) + 8);
        sprintf(ev, "enable=%s", *t);
        PUSH("-trace");
        PUSH(ev);
    }
    argv[argc] = NULL;
#undef PUSH

    int log = open(g->log_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (log < 0) qp_fail("probe: cannot create %s: %s", g->log_path, strerror(errno));
    pid_t parent = getpid();
    pid_t pid = fork();
    if (pid < 0) qp_fail("probe: fork: %s", strerror(errno));
    if (pid == 0) {
        prctl(PR_SET_PDEATHSIG, SIGKILL);
        if (getppid() != parent) _exit(127);
        int null = open("/dev/null", O_RDONLY);
        if (null < 0 || dup2(null, 0) < 0 || dup2(log, 1) < 0 || dup2(log, 2) < 0) _exit(127);
        signal(SIGPIPE, SIG_DFL);
        execvp(argv[0], argv);
        dprintf(2, "probe: exec %s: %s\n", argv[0], strerror(errno));
        _exit(127);
    }
    close(log);
    g->pid = pid;
    g->running = true;
    g->pidfd = (int)syscall(SYS_pidfd_open, pid, 0);
    if (g->pidfd < 0) qp_fail("probe: pidfd_open: %s", strerror(errno));
    free(raw);
}

struct qp_guest *qp_start(const char *name, const struct qp_options *opt)
{
    struct qp_guest *g = qp_prepare(name, opt);
    qp_launch(g);
    return g;
}

/* Reap QEMU if it has exited; returns true when it is still running. */
static bool still_running(struct qp_guest *g, int *status)
{
    if (!g->running) return false;
    pid_t r = waitpid(g->pid, status, WNOHANG);
    if (r == 0) return true;
    if (r < 0 && errno == EINTR) return true;
    g->running = false;
    return false;
}

static void describe_status(int status, char *out, size_t n)
{
    if (WIFEXITED(status)) snprintf(out, n, "exit status %d", WEXITSTATUS(status));
    else if (WIFSIGNALED(status)) snprintf(out, n, "signal %d", WTERMSIG(status));
    else snprintf(out, n, "wait status %d", status);
}

static void check_running(struct qp_guest *g)
{
    int status = 0;
    if (still_running(g, &status)) return;
    char why[64];
    describe_status(status, why, sizeof why);
    if (WIFEXITED(status) && WEXITSTATUS(status) == 0)
        qp_fail("%s probe: QEMU exited before the probe stopped it", g->name);
    qp_fail("%s probe: QEMU failed (%s)", g->name, why);
}

/* Wait for QEMU to exit until deadline; true if it exited. */
static bool wait_exit_until(struct qp_guest *g, double deadline, int *status)
{
    for (;;) {
        if (!still_running(g, status)) return true;
        int ms = ms_until(deadline);
        if (ms == 0) return false;
        struct pollfd p = {g->pidfd, POLLIN, 0};
        if (poll(&p, 1, ms) < 0 && errno != EINTR) qp_fail("probe: poll: %s", strerror(errno));
    }
}

void qp_stop(struct qp_guest *g)
{
    check_running(g);
    kill(g->pid, SIGTERM);
    int status = 0;
    if (!wait_exit_until(g, qp_now() + 5.0, &status))
        qp_fail("%s probe: QEMU did not exit within 5 s of SIGTERM", g->name);
    if (!(WIFEXITED(status) && WEXITSTATUS(status) == 0) &&
        !(WIFSIGNALED(status) && WTERMSIG(status) == SIGTERM)) {
        char why[64];
        describe_status(status, why, sizeof why);
        qp_fail("%s probe: QEMU failed on shutdown (%s)", g->name, why);
    }
    forget(g);
    free(g);
}

int qp_wait_exit(struct qp_guest *g, double timeout)
{
    int status = 0;
    if (!wait_exit_until(g, qp_now() + timeout, &status))
        qp_fail("%s probe: QEMU did not exit within %.0f s", g->name, timeout);
    if (!WIFEXITED(status)) {
        char why[64];
        describe_status(status, why, sizeof why);
        qp_fail("%s probe: QEMU terminated abnormally (%s)", g->name, why);
    }
    forget(g);
    free(g);
    return WEXITSTATUS(status);
}

char *qp_log(struct qp_guest *g, size_t *len)
{
    /* A separate open file description: never disturb QEMU's offset. */
    FILE *f = fopen(g->log_path, "rb");
    if (!f) qp_fail("%s probe: cannot read %s: %s", g->name, g->log_path, strerror(errno));
    struct qp_str s = {0};
    char chunk[65536];
    size_t n;
    qp_str_put(&s, "", 0);
    while ((n = fread(chunk, 1, sizeof chunk, f)) > 0) qp_str_put(&s, chunk, n);
    fclose(f);
    if (len) *len = s.len;
    return s.data;
}

/* ------------------------------------------------------------------ */
/* Sockets                                                             */

static int connect_socket(struct qp_guest *g, const char *leaf)
{
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    if ((size_t)snprintf(addr.sun_path, sizeof addr.sun_path, "%s/%s", g->workspace, leaf) >=
        sizeof addr.sun_path)
        qp_fail("probe: socket path too long");
    double deadline = qp_now() + g->opt.startup_timeout;
    for (;;) {
        check_running(g);
        int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
        if (fd < 0) qp_fail("probe: socket: %s", strerror(errno));
        if (!connect(fd, (struct sockaddr *)&addr, sizeof addr)) return fd;
        int err = errno;
        close(fd);
        if (err != ENOENT && err != ECONNREFUSED)
            qp_fail("probe: connect %s: %s", addr.sun_path, strerror(err));
        int ms = ms_until(deadline);
        if (ms == 0) qp_fail("%s probe: QEMU socket did not appear: %s", g->name, addr.sun_path);
        /* Sleep up to 50 ms, waking early if QEMU exits. */
        struct pollfd p = {g->pidfd, POLLIN, 0};
        poll(&p, 1, ms < 50 ? ms : 50);
    }
}

static void send_all(struct qp_guest *g, int fd, const void *data, size_t len)
{
    const char *p = data;
    double deadline = qp_now() + QP_IO_TIMEOUT;
    while (len) {
        struct pollfd pfd = {fd, POLLOUT, 0};
        int ms = ms_until(deadline);
        if (ms == 0) qp_fail("%s probe: send timed out", g->name);
        if (poll(&pfd, 1, ms) < 0) {
            if (errno == EINTR) continue;
            qp_fail("probe: poll: %s", strerror(errno));
        }
        if (!(pfd.revents & (POLLOUT | POLLERR | POLLHUP))) continue;
        ssize_t n = send(fd, p, len, MSG_NOSIGNAL);
        if (n < 0 && (errno == EINTR || errno == EAGAIN)) continue;
        if (n < 0) qp_fail("%s probe: send: %s", g->name, strerror(errno));
        p += n;
        len -= (size_t)n;
    }
}

/* Receive one chunk before deadline into out; false on timeout. */
static bool recv_chunk(struct qp_guest *g, int fd, double deadline, struct qp_str *out,
                       struct qp_str *copy, const char *what)
{
    for (;;) {
        struct pollfd p = {fd, POLLIN, 0};
        int ms = ms_until(deadline);
        int r = poll(&p, 1, ms);
        if (r < 0) {
            if (errno == EINTR) continue;
            qp_fail("probe: poll: %s", strerror(errno));
        }
        if (r == 0) return false;
        char chunk[65536];
        ssize_t n = recv(fd, chunk, sizeof chunk, 0);
        if (n < 0 && (errno == EINTR || errno == EAGAIN)) continue;
        if (n < 0) qp_fail("%s probe: %s recv: %s", g->name, what, strerror(errno));
        if (n == 0) {
            int status = 0;
            char why[64] = "still running";
            if (wait_exit_until(g, qp_now() + 1.0, &status)) describe_status(status, why, sizeof why);
            qp_fail("%s probe: QEMU %s closed (QEMU %s)", g->name, what, why);
        }
        qp_str_put(out, chunk, (size_t)n);
        if (copy) qp_str_put(copy, chunk, (size_t)n);
        return true;
    }
}

/* ------------------------------------------------------------------ */
/* Serial console                                                      */

struct qp_serial *qp_serial(struct qp_guest *g, bool capture)
{
    if (g->serial) qp_fail("%s probe: serial console already open", g->name);
    struct qp_serial *s = qp_alloc(sizeof *s);
    s->g = g;
    s->capture = capture;
    qp_str_put(&s->buf, "", 0);
    qp_str_put(&s->transcript, "", 0);
    s->fd = connect_socket(g, "serial.sock");
    g->serial = s;
    return s;
}

void qp_send(struct qp_serial *s, const void *data, size_t len)
{
    send_all(s->g, s->fd, data, len);
}

void qp_send_str(struct qp_serial *s, const char *text)
{
    qp_send(s, text, strlen(text));
}

const char *qp_buf(const struct qp_serial *s, size_t *len)
{
    if (len) *len = s->buf.len;
    return s->buf.data;
}

void qp_clear(struct qp_serial *s)
{
    qp_str_clear(&s->buf);
}

const char *qp_transcript(const struct qp_serial *s, size_t *len)
{
    if (!s->capture) qp_fail("%s probe: transcript requested without capture", s->g->name);
    if (len) *len = s->transcript.len;
    return s->transcript.data;
}

static bool serial_receive(struct qp_serial *s, double deadline)
{
    return recv_chunk(s->g, s->fd, deadline, &s->buf, s->capture ? &s->transcript : NULL,
                      "serial console");
}

bool qp_wait_for(struct qp_serial *s, double timeout,
                 bool (*done)(const char *buf, size_t len, void *ctx), void *ctx)
{
    double deadline = qp_now() + timeout;
    for (;;) {
        if (done(s->buf.data, s->buf.len, ctx)) return true;
        if (qp_now() >= deadline || !serial_receive(s, deadline)) return done(s->buf.data, s->buf.len, ctx);
    }
}

bool qp_wait(struct qp_serial *s, const char *text, double timeout, bool consume)
{
    size_t n = strlen(text);
    double deadline = qp_now() + timeout;
    for (;;) {
        const char *at = qp_find(s->buf.data, s->buf.len, text, n);
        if (at) {
            if (consume) {
                size_t drop = (size_t)(at - s->buf.data) + n;
                memmove(s->buf.data, s->buf.data + drop, s->buf.len - drop + 1);
                s->buf.len -= drop;
            }
            return true;
        }
        if (qp_now() >= deadline || !serial_receive(s, deadline)) return false;
    }
}

void qp_drain(struct qp_serial *s, double seconds)
{
    double deadline = qp_now() + seconds;
    while (qp_now() < deadline && serial_receive(s, deadline)) {}
}

struct echo_ctx {
    const char *cmd;
    size_t start;
};

static bool echo_then_prompt(const char *buf, size_t len, void *ctx)
{
    struct echo_ctx *e = ctx;
    size_t n = strlen(e->cmd);
    char *line = qp_alloc(n + 2);
    memcpy(line, e->cmd, n);
    line[n] = '\n';
    const char *echo = qp_find(buf, len, line, n + 1);
    free(line);
    if (!echo) return false;
    e->start = (size_t)(echo - buf);
    const char *after = echo + n + 1;
    return qp_find(after, len - (size_t)(after - buf), "$ ", 2) != NULL;
}

const char *qp_command(struct qp_serial *s, const char *cmd, double timeout, size_t *len)
{
    qp_clear(s);
    qp_send_str(s, cmd);
    qp_send_str(s, "\n");
    struct echo_ctx e = {cmd, 0};
    if (!qp_wait_for(s, timeout, echo_then_prompt, &e))
        qp_fail("%s probe: '%s' did not complete: %s", s->g->name, cmd,
                qp_tail(s->buf.data, s->buf.len, 600));
    if (len) *len = s->buf.len - e.start;
    return s->buf.data + e.start;
}

/* ------------------------------------------------------------------ */
/* JSON                                                                */

struct jp {
    const char *p, *e;
};

static void jp_ws(struct jp *j)
{
    while (j->p < j->e && (*j->p == ' ' || *j->p == '\t' || *j->p == '\n' || *j->p == '\r')) j->p++;
}

static bool jp_value(struct jp *j, struct qp_json *out);

static void put_utf8(struct qp_str *s, unsigned long cp)
{
    char b[4];
    size_t n;
    if (cp < 0x80) b[0] = (char)cp, n = 1;
    else if (cp < 0x800) b[0] = (char)(0xC0 | cp >> 6), b[1] = (char)(0x80 | (cp & 0x3F)), n = 2;
    else if (cp < 0x10000)
        b[0] = (char)(0xE0 | cp >> 12), b[1] = (char)(0x80 | ((cp >> 6) & 0x3F)),
        b[2] = (char)(0x80 | (cp & 0x3F)), n = 3;
    else
        b[0] = (char)(0xF0 | cp >> 18), b[1] = (char)(0x80 | ((cp >> 12) & 0x3F)),
        b[2] = (char)(0x80 | ((cp >> 6) & 0x3F)), b[3] = (char)(0x80 | (cp & 0x3F)), n = 4;
    qp_str_put(s, b, n);
}

static bool jp_hex4(struct jp *j, unsigned long *v)
{
    if (j->e - j->p < 4) return false;
    *v = 0;
    for (int i = 0; i < 4; i++) {
        int c = (unsigned char)*j->p++, d;
        if (c >= '0' && c <= '9') d = c - '0';
        else if (c >= 'a' && c <= 'f') d = c - 'a' + 10;
        else if (c >= 'A' && c <= 'F') d = c - 'A' + 10;
        else return false;
        *v = *v << 4 | (unsigned long)d;
    }
    return true;
}

static bool jp_string(struct jp *j, char **out)
{
    if (j->p >= j->e || *j->p != '"') return false;
    j->p++;
    struct qp_str s = {0};
    qp_str_put(&s, "", 0);
    while (j->p < j->e && *j->p != '"') {
        if ((unsigned char)*j->p < 0x20) goto bad;
        if (*j->p != '\\') {
            qp_str_put(&s, j->p++, 1);
            continue;
        }
        if (++j->p >= j->e) goto bad;
        char c = *j->p++;
        unsigned long cp;
        switch (c) {
        case '"': case '\\': case '/': qp_str_put(&s, &c, 1); break;
        case 'b': qp_str_put(&s, "\b", 1); break;
        case 'f': qp_str_put(&s, "\f", 1); break;
        case 'n': qp_str_put(&s, "\n", 1); break;
        case 'r': qp_str_put(&s, "\r", 1); break;
        case 't': qp_str_put(&s, "\t", 1); break;
        case 'u':
            if (!jp_hex4(j, &cp)) goto bad;
            if (cp >= 0xD800 && cp < 0xDC00) {
                unsigned long lo;
                if (j->e - j->p < 6 || j->p[0] != '\\' || j->p[1] != 'u') goto bad;
                j->p += 2;
                if (!jp_hex4(j, &lo) || lo < 0xDC00 || lo > 0xDFFF) goto bad;
                cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
            }
            put_utf8(&s, cp);
            break;
        default: goto bad;
        }
    }
    if (j->p >= j->e) goto bad;
    j->p++;
    *out = s.data;
    return true;
bad:
    free(s.data);
    return false;
}

static bool jp_value(struct jp *j, struct qp_json *out)
{
    memset(out, 0, sizeof *out);
    jp_ws(j);
    if (j->p >= j->e) return false;
    char c = *j->p;
    if (c == '{' || c == '[') {
        bool obj = c == '{';
        out->type = obj ? QJ_OBJECT : QJ_ARRAY;
        j->p++;
        size_t cap = 0;
        jp_ws(j);
        if (j->p < j->e && *j->p == (obj ? '}' : ']')) {
            j->p++;
            return true;
        }
        for (;;) {
            if (out->n == cap) {
                cap = cap ? cap * 2 : 8;
                out->items = realloc(out->items, cap * sizeof *out->items);
                if (obj) out->keys = realloc(out->keys, cap * sizeof *out->keys);
                if (!out->items || (obj && !out->keys)) qp_fail("probe: out of memory");
            }
            if (obj) {
                jp_ws(j);
                if (!jp_string(j, &out->keys[out->n])) return false;
                jp_ws(j);
                if (j->p >= j->e || *j->p != ':') return false;
                j->p++;
            }
            if (!jp_value(j, &out->items[out->n])) return false;
            out->n++;
            jp_ws(j);
            if (j->p < j->e && *j->p == ',') {
                j->p++;
                continue;
            }
            if (j->p < j->e && *j->p == (obj ? '}' : ']')) {
                j->p++;
                return true;
            }
            return false;
        }
    }
    if (c == '"') {
        out->type = QJ_STRING;
        return jp_string(j, &out->string);
    }
    if (j->e - j->p >= 4 && !strncmp(j->p, "true", 4)) {
        out->type = QJ_BOOL, out->boolean = true, j->p += 4;
        return true;
    }
    if (j->e - j->p >= 5 && !strncmp(j->p, "false", 5)) {
        out->type = QJ_BOOL, j->p += 5;
        return true;
    }
    if (j->e - j->p >= 4 && !strncmp(j->p, "null", 4)) {
        out->type = QJ_NULL, j->p += 4;
        return true;
    }
    if (c == '-' || isdigit((unsigned char)c)) {
        char num[64];
        size_t n = 0;
        while (j->p < j->e && n < sizeof num - 1 &&
               (isdigit((unsigned char)*j->p) || strchr("+-.eE", *j->p)))
            num[n++] = *j->p++;
        num[n] = 0;
        char *end;
        out->type = QJ_NUMBER;
        out->number = strtod(num, &end);
        return end == num + n;
    }
    return false;
}

const struct qp_json *qp_json_get(const struct qp_json *obj, const char *key)
{
    if (!obj || obj->type != QJ_OBJECT) return NULL;
    for (size_t i = 0; i < obj->n; i++)
        if (!strcmp(obj->keys[i], key)) return &obj->items[i];
    return NULL;
}

const char *qp_json_str(const struct qp_json *obj, const char *key)
{
    const struct qp_json *v = qp_json_get(obj, key);
    return v && v->type == QJ_STRING ? v->string : NULL;
}

static void json_release(struct qp_json *j)
{
    for (size_t i = 0; i < j->n; i++) {
        json_release(&j->items[i]);
        if (j->keys) free(j->keys[i]);
    }
    free(j->items);
    free(j->keys);
    free(j->string);
}

void qp_json_free(struct qp_json *j)
{
    if (!j) return;
    json_release(j);
    free(j);
}

/* ------------------------------------------------------------------ */
/* QMP                                                                 */

/* Read the next non-event QMP message. */
static struct qp_json *qmp_read(struct qp_qmp *q)
{
    for (;;) {
        char *nl;
        while (!(nl = memchr(q->in.data, '\n', q->in.len))) {
            /* Each receive must make progress within the I/O timeout. */
            if (!recv_chunk(q->g, q->fd, qp_now() + QP_IO_TIMEOUT, &q->in, NULL, "QMP connection"))
                qp_fail("%s probe: QMP reply timed out", q->g->name);
        }
        struct qp_json *msg = qp_alloc(sizeof *msg);
        struct jp j = {q->in.data, nl};
        bool ok = jp_value(&j, msg);
        jp_ws(&j);
        if (!ok || j.p != nl || msg->type != QJ_OBJECT)
            qp_fail("%s probe: invalid QMP message: %.*s", q->g->name, (int)(nl - q->in.data), q->in.data);
        size_t drop = (size_t)(nl - q->in.data) + 1;
        memmove(q->in.data, q->in.data + drop, q->in.len - drop + 1);
        q->in.len -= drop;
        if (!qp_json_get(msg, "event")) return msg;
        qp_json_free(msg);
    }
}

static struct qp_json *qmp_vcmd(struct qp_qmp *q, const char *fmt, va_list ap)
{
    struct qp_str req = {0};
    va_list cp;
    va_copy(cp, ap);
    int need = vsnprintf(NULL, 0, fmt, cp);
    va_end(cp);
    char *text = qp_alloc((size_t)need + 1);
    vsnprintf(text, (size_t)need + 1, fmt, ap);
    qp_str_printf(&req, "%s\n", text);
    send_all(q->g, q->fd, req.data, req.len);
    free(req.data);
    struct qp_json *reply = qmp_read(q);
    const struct qp_json *err = qp_json_get(reply, "error");
    if (err)
        qp_fail("%s probe: QMP %s: %s: %s", q->g->name, text,
                qp_json_str(err, "class") ? qp_json_str(err, "class") : "error",
                qp_json_str(err, "desc") ? qp_json_str(err, "desc") : "");
    for (size_t i = 0; i < reply->n; i++) {
        if (strcmp(reply->keys[i], "return")) continue;
        struct qp_json *ret = qp_alloc(sizeof *ret);
        *ret = reply->items[i];
        memset(&reply->items[i], 0, sizeof reply->items[i]);
        qp_json_free(reply);
        free(text);
        return ret;
    }
    qp_fail("%s probe: invalid QMP reply to %s", q->g->name, text);
}

struct qp_json *qp_qmp_cmd(struct qp_qmp *q, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    struct qp_json *r = qmp_vcmd(q, fmt, ap);
    va_end(ap);
    return r;
}

struct qp_qmp *qp_qmp(struct qp_guest *g)
{
    if (g->qmp) return g->qmp;
    struct qp_qmp *q = qp_alloc(sizeof *q);
    q->g = g;
    qp_str_put(&q->in, "", 0);
    q->fd = connect_socket(g, "qmp.sock");
    g->qmp = q;
    struct qp_json *greeting = qmp_read(q);
    if (!qp_json_get(greeting, "QMP")) qp_fail("%s probe: invalid QMP greeting", g->name);
    qp_json_free(greeting);
    qp_json_free(qp_qmp_cmd(q, "{\"execute\":\"qmp_capabilities\"}"));
    return q;
}

static void ev_begin(struct qp_events *e)
{
    qp_str_put(&e->json, ",", e->count++ ? 1 : 0);
}

void qp_ev_key(struct qp_events *e, const char *qcode, bool down)
{
    ev_begin(e);
    qp_str_printf(&e->json, "{\"type\":\"key\",\"data\":{\"down\":%s,\"key\":{\"type\":\"qcode\",\"data\":\"%s\"}}}",
                  down ? "true" : "false", qcode);
}

void qp_ev_press(struct qp_events *e, const char *qcode)
{
    qp_ev_key(e, qcode, true);
    qp_ev_key(e, qcode, false);
}

void qp_ev_abs(struct qp_events *e, const char *axis, long value)
{
    ev_begin(e);
    qp_str_printf(&e->json, "{\"type\":\"abs\",\"data\":{\"axis\":\"%s\",\"value\":%ld}}", axis, value);
}

void qp_ev_rel(struct qp_events *e, const char *axis, long value)
{
    ev_begin(e);
    qp_str_printf(&e->json, "{\"type\":\"rel\",\"data\":{\"axis\":\"%s\",\"value\":%ld}}", axis, value);
}

void qp_ev_btn(struct qp_events *e, const char *button, bool down)
{
    ev_begin(e);
    qp_str_printf(&e->json, "{\"type\":\"btn\",\"data\":{\"button\":\"%s\",\"down\":%s}}", button,
                  down ? "true" : "false");
}

void qp_ev_mtt(struct qp_events *e, const char *type, long slot, long tracking_id,
               const char *axis, long value)
{
    ev_begin(e);
    qp_str_printf(&e->json,
                  "{\"type\":\"mtt\",\"data\":{\"type\":\"%s\",\"slot\":%ld,\"tracking-id\":%ld,"
                  "\"axis\":\"%s\",\"value\":%ld}}",
                  type, slot, tracking_id, axis, value);
}

void qp_inject(struct qp_qmp *q, struct qp_events *e)
{
    qp_json_free(qp_qmp_cmd(q, "{\"execute\":\"input-send-event\",\"arguments\":{\"events\":[%s]}}",
                            e->json.data ? e->json.data : ""));
    qp_str_clear(&e->json);
    e->count = 0;
}

void qp_screendump(struct qp_qmp *q, const char *path)
{
    struct qp_str esc = {0};
    qp_str_put(&esc, "", 0);
    for (const char *p = path; *p; p++) {
        if (*p == '"' || *p == '\\') qp_str_put(&esc, "\\", 1);
        qp_str_put(&esc, p, 1);
    }
    qp_json_free(qp_qmp_cmd(q, "{\"execute\":\"screendump\",\"arguments\":{\"filename\":\"%s\"}}", esc.data));
    free(esc.data);
}

/* ------------------------------------------------------------------ */
/* Shared checks                                                       */

bool qp_frame_load(const char *path, struct qp_frame *f, const char **error)
{
    memset(f, 0, sizeof *f);
    FILE *in = fopen(path, "rb");
    if (!in) qp_fail("probe: cannot read %s: %s", path, strerror(errno));
    struct qp_str s = {0};
    char chunk[65536];
    size_t n;
    qp_str_put(&s, "", 0);
    while ((n = fread(chunk, 1, sizeof chunk, in)) > 0) qp_str_put(&s, chunk, n);
    fclose(in);
    f->data = s.data;
    /* magic \n dimensions \n depth \n pixels */
    char *a = memchr(s.data, '\n', s.len);
    char *b = a ? memchr(a + 1, '\n', s.len - (size_t)(a + 1 - s.data)) : NULL;
    char *c = b ? memchr(b + 1, '\n', s.len - (size_t)(b + 1 - s.data)) : NULL;
    if (!c || a - s.data != 2 || memcmp(s.data, "P6", 2) || c - b - 1 != 3 || memcmp(b + 1, "255", 3)) {
        *error = "bad PPM header";
        return false;
    }
    unsigned long w = 0, h = 0;
    char *p = a + 1;
    int fields = 0;
    while (p < b) {
        while (p < b && isspace((unsigned char)*p)) p++;
        if (p == b) break;
        char *start = p;
        unsigned long v = 0;
        while (p < b && !isspace((unsigned char)*p)) {
            if (!isdigit((unsigned char)*p)) {
                *error = "bad PPM dimensions";
                return false;
            }
            v = v * 10 + (unsigned long)(*p++ - '0');
            if (v > 1000000) {
                *error = "bad PPM dimensions";
                return false;
            }
        }
        if (p == start) break;
        if (fields == 0) w = v;
        else if (fields == 1) h = v;
        fields++;
    }
    if (fields != 2) {
        *error = "bad PPM dimensions";
        return false;
    }
    size_t payload = s.len - (size_t)(c + 1 - s.data);
    if (w == 0 || h == 0 || payload != (size_t)w * h * 3) {
        *error = "PPM payload does not match its dimensions";
        return false;
    }
    f->width = (unsigned)w;
    f->height = (unsigned)h;
    f->pixels = (unsigned char *)c + 1;
    return true;
}

void qp_frame_free(struct qp_frame *f)
{
    free(f->data);
    memset(f, 0, sizeof *f);
}

static int cmp_u32(const void *a, const void *b)
{
    uint32_t x = *(const uint32_t *)a, y = *(const uint32_t *)b;
    return (x > y) - (x < y);
}

bool qp_check_frame(const char *path, char *detail, size_t detail_size)
{
    struct qp_frame f;
    const char *error;
    if (!qp_frame_load(path, &f, &error)) {
        snprintf(detail, detail_size, "%s", error);
        qp_frame_free(&f);
        return false;
    }
    size_t len = (size_t)f.width * f.height * 3, limit = len < 1200000 ? len : 1200000;
    size_t n = 0, dark = 0;
    uint32_t *sample = qp_alloc((limit / (3 * 97) + 2) * sizeof *sample);
    bool all_black = true;
    for (size_t i = 0; i < limit; i += 3 * 97) {
        unsigned char r = f.pixels[i], g = f.pixels[i + 1], b = f.pixels[i + 2];
        sample[n++] = (uint32_t)r << 16 | (uint32_t)g << 8 | b;
        if (r | g | b) all_black = false;
        unsigned char m = r > g ? (r > b ? r : b) : (g > b ? g : b);
        if (m < 96) dark++;
    }
    qsort(sample, n, sizeof *sample, cmp_u32);
    size_t distinct = n ? 1 : 0;
    for (size_t i = 1; i < n; i++) distinct += sample[i] != sample[i - 1];
    free(sample);
    bool ok = false;
    if (all_black) snprintf(detail, detail_size, "frame is black");
    else if (distinct < 3) snprintf(detail, detail_size, "frame has no rendered content");
    else if (dark == 0) snprintf(detail, detail_size, "UI background missing");
    else {
        snprintf(detail, detail_size, "%ux%u, %zu distinct samples", f.width, f.height, distinct);
        ok = true;
    }
    qp_frame_free(&f);
    return ok;
}

/* Block until the QEMU log changes or deadline passes. */
static void log_wait(struct qp_guest *g, int *inotify_fd, double deadline)
{
    if (*inotify_fd < 0) {
        *inotify_fd = inotify_init1(IN_CLOEXEC | IN_NONBLOCK);
        if (*inotify_fd < 0 || inotify_add_watch(*inotify_fd, g->log_path, IN_MODIFY) < 0)
            qp_fail("probe: inotify on %s: %s", g->log_path, strerror(errno));
        return; /* re-check once after arming the watch */
    }
    struct pollfd p = {*inotify_fd, POLLIN, 0};
    if (poll(&p, 1, ms_until(deadline)) > 0) {
        char events[4096];
        while (read(*inotify_fd, events, sizeof events) > 0) {}
    }
}

size_t qp_wait_stable(struct qp_guest *g, const char *who, double timeout)
{
    double deadline = qp_now() + timeout;
    long previous = -1;
    int stable = 0;
    while (qp_now() < deadline) {
        size_t len;
        char *log = qp_log(g, &len);
        long current = (long)qp_count(log, len, "virtio_gpu_cmd_set_scanout");
        free(log);
        if (current == previous && current > 0) {
            if (++stable >= 3) return (size_t)current;
        } else {
            stable = 0;
        }
        previous = current;
        qp_sleep(0.4);
    }
    qp_fail("%s: scanout binds did not settle (last count %ld)", who, previous);
}

void qp_wait_trace_after(struct qp_guest *g, size_t (*count)(const char *, size_t),
                         size_t before, const char *who, const char *context, double timeout)
{
    double deadline = qp_now() + timeout;
    int fd = -1;
    for (;;) {
        size_t len;
        char *log = qp_log(g, &len);
        size_t now = count(log, len);
        free(log);
        if (now > before) break;
        if (qp_now() >= deadline) qp_fail("%s: no device progress %s", who, context);
        log_wait(g, &fd, deadline);
    }
    if (fd >= 0) close(fd);
}

static bool has_pass_line(const char *s, size_t len)
{
    size_t i = 0;
    while (i < len) {
        size_t j = i;
        while (j < len && s[j] != '\n' && s[j] != '\r') j++;
        if (j - i == 4 && !memcmp(s + i, "PASS", 4)) return true;
        if (j < len && s[j] == '\r' && j + 1 < len && s[j + 1] == '\n') j++;
        i = j + 1;
    }
    return false;
}

const char *qp_incomplete_probe(const char *transcript, size_t len,
                                const char *const *required, const char *end_marker,
                                const char *end_name)
{
    const char *previous = NULL;
    size_t start = 0;
    for (size_t k = 0;; k++) {
        const char *name = required[k];
        char anchor[256];
        if (name) snprintf(anchor, sizeof anchor, "%s self-test ", name);
        else snprintf(anchor, sizeof anchor, "%s", end_marker);
        size_t al = strlen(anchor);
        const char *at = qp_find(transcript + start, len - start, anchor, al);
        if (!at) return name ? name : end_name;
        size_t end = (size_t)(at - transcript);
        if (previous && !has_pass_line(transcript + start, end - start)) return previous;
        if (!name) return NULL;
        previous = name;
        start = end + al;
    }
}
