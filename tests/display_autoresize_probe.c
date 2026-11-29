/* Assert the guest display follows host window-size hints.
 *
 * QEMU's VNC server turns an RFB SetDesktopSize (RFC 6143 ExtendedDesktopSize
 * extension) into a UI size hint, exactly as the GTK window does on every
 * configure.  The probe boots at the 1920x1080 default, drives hints through a
 * minimal RFB 3.8 client and checks the scanout follows each valid size, a
 * host hint overrides an earlier graphics-resize, and an invalid hint keeps
 * the current mode. */
#define _GNU_SOURCE
#include "qemu_probe.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#define WHO "display autoresize probe"

static void vnc_read(int fd, void *buf, size_t len)
{
    unsigned char *p = buf;
    double deadline = qp_now() + 10.0;
    while (len) {
        struct pollfd pfd = {.fd = fd, .events = POLLIN};
        int left = (int)((deadline - qp_now()) * 1000);
        if (left <= 0 || poll(&pfd, 1, left) <= 0) qp_fail(WHO ": VNC read timed out");
        ssize_t n = read(fd, p, len);
        if (n < 0 && (errno == EAGAIN || errno == EINTR)) continue;
        if (n <= 0) qp_fail(WHO ": VNC connection closed");
        p += n;
        len -= (size_t)n;
    }
}

static void vnc_write(int fd, const void *buf, size_t len)
{
    const unsigned char *p = buf;
    while (len) {
        ssize_t n = write(fd, p, len);
        if (n < 0 && (errno == EAGAIN || errno == EINTR)) {
            struct pollfd pfd = {.fd = fd, .events = POLLOUT};
            poll(&pfd, 1, 1000);
            continue;
        }
        if (n <= 0) qp_fail(WHO ": VNC write failed");
        p += n;
        len -= (size_t)n;
    }
}

/* Discard pending server messages so the server never blocks on our socket. */
static void vnc_drain(int fd)
{
    unsigned char buf[65536];
    for (;;) {
        ssize_t n = read(fd, buf, sizeof buf);
        if (n > 0) continue;
        if (n == 0) qp_fail(WHO ": VNC connection closed");
        if (errno == EINTR) continue;
        if (errno == EAGAIN) return;
        qp_fail(WHO ": VNC read failed: %s", strerror(errno));
    }
}

static uint32_t be32(const unsigned char *p)
{
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}

static unsigned char *put16(unsigned char *p, unsigned v)
{
    *p++ = (unsigned char)(v >> 8);
    *p++ = (unsigned char)v;
    return p;
}

static unsigned char *put32(unsigned char *p, uint32_t v)
{
    p = put16(p, v >> 16);
    return put16(p, v & 0xffff);
}

static int vnc_connect(const char *path)
{
    int fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) qp_fail(WHO ": socket: %s", strerror(errno));
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    if (strlen(path) >= sizeof addr.sun_path) qp_fail(WHO ": VNC path too long");
    strcpy(addr.sun_path, path);
    if (connect(fd, (struct sockaddr *)&addr, sizeof addr)) qp_fail(WHO ": VNC connect: %s", strerror(errno));

    unsigned char b[64];
    vnc_read(fd, b, 12);
    if (memcmp(b, "RFB 003.", 8)) qp_fail(WHO ": not an RFB server");
    vnc_write(fd, "RFB 003.008\n", 12);
    vnc_read(fd, b, 1);
    unsigned ntypes = b[0];
    if (!ntypes) qp_fail(WHO ": VNC refused the connection");
    unsigned char types[255];
    vnc_read(fd, types, ntypes);
    if (!memchr(types, 1, ntypes)) qp_fail(WHO ": VNC does not offer security type None");
    b[0] = 1;
    vnc_write(fd, b, 1);
    vnc_read(fd, b, 4);
    if (be32(b)) qp_fail(WHO ": VNC security handshake failed");
    b[0] = 1; /* ClientInit shared */
    vnc_write(fd, b, 1);
    vnc_read(fd, b, 24);
    uint32_t name_len = be32(b + 20);
    while (name_len) {
        size_t n = name_len < sizeof b ? name_len : sizeof b;
        vnc_read(fd, b, n);
        name_len -= (uint32_t)n;
    }

    unsigned char *p = b;
    *p++ = 2; /* SetEncodings */
    *p++ = 0;
    p = put16(p, 1);
    p = put32(p, (uint32_t)-308); /* ExtendedDesktopSize */
    vnc_write(fd, b, (size_t)(p - b));
    p = b;
    *p++ = 3; /* FramebufferUpdateRequest */
    *p++ = 0;
    p = put16(p, 0);
    p = put16(p, 0);
    p = put16(p, 1920);
    p = put16(p, 1080);
    vnc_write(fd, b, (size_t)(p - b));
    if (fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)) qp_fail(WHO ": fcntl: %s", strerror(errno));
    return fd;
}

static void set_desktop_size(int fd, unsigned w, unsigned h)
{
    unsigned char b[24], *p = b;
    vnc_drain(fd);
    *p++ = 251;
    *p++ = 0;
    p = put16(p, w);
    p = put16(p, h);
    *p++ = 1;
    *p++ = 0;
    p = put32(p, 0);
    p = put16(p, 0);
    p = put16(p, 0);
    p = put16(p, w);
    p = put16(p, h);
    p = put32(p, 0);
    vnc_write(fd, b, (size_t)(p - b));
}

static void frame_size(struct qp_qmp *q, const char *ppm, unsigned *w, unsigned *h)
{
    struct qp_frame f;
    const char *error;
    qp_screendump(q, ppm);
    if (!qp_frame_load(ppm, &f, &error)) qp_fail(WHO ": screendump: %s", error);
    *w = f.width;
    *h = f.height;
    qp_frame_free(&f);
}

static void expect_size(struct qp_qmp *q, int fd, const char *ppm, unsigned w, unsigned h, const char *what)
{
    unsigned fw = 0, fh = 0;
    double deadline = qp_now() + 5.0;
    for (;;) {
        if (fd >= 0) vnc_drain(fd);
        frame_size(q, ppm, &fw, &fh);
        if (fw == w && fh == h) break;
        if (qp_now() > deadline) qp_fail(WHO ": %s: frame is %ux%u, want %ux%u", what, fw, fh, w, h);
        qp_sleep(0.1);
    }
    char detail[128];
    if (!qp_check_frame(ppm, detail, sizeof detail)) qp_fail(WHO ": %s: %s", what, detail);
}

int main(void)
{
    static char vnc_arg[PATH_MAX + 8];
    static const char *args[] = {"-vnc", vnc_arg, NULL};
    struct qp_options opt = {.extra_args = args};
    struct qp_guest *g = qp_prepare("display-autoresize", &opt);
    char sock[PATH_MAX], ppm[PATH_MAX];
    snprintf(sock, sizeof sock, "%s/vnc.sock", qp_workspace(g));
    snprintf(ppm, sizeof ppm, "%s/frame.ppm", qp_workspace(g));
    snprintf(vnc_arg, sizeof vnc_arg, "unix:%s", sock);
    qp_launch(g);
    struct qp_serial *s = qp_serial(g, true);
    if (!qp_wait(s, "$ ok\n", 45.0, true)) qp_fail(WHO ": guest did not finish booting");
    struct qp_qmp *q = qp_qmp(g);

    expect_size(q, -1, ppm, 1920, 1080, "default mode");
    int fd = vnc_connect(sock);

    set_desktop_size(fd, 1600, 900);
    expect_size(q, fd, ppm, 1600, 900, "1600x900 hint");
    qp_send_str(s, "shell state\n");
    if (!qp_wait(s, "shell state len=", 2.0, true)) qp_fail(WHO ": UI did not answer after resize");

    set_desktop_size(fd, 1280, 720);
    expect_size(q, fd, ppm, 1280, 720, "1280x720 hint");

    size_t len;
    const char *out = qp_command(s, "graphics-resize 1024 640", 10.0, &len);
    if (!qp_contains(out, len, "graphics resized\n")) qp_fail(WHO ": graphics-resize: %s", qp_tail(out, len, 400));
    expect_size(q, fd, ppm, 1024, 640, "graphics-resize");
    set_desktop_size(fd, 1440, 900);
    expect_size(q, fd, ppm, 1440, 900, "hint after graphics-resize");

    qp_clear(s);
    set_desktop_size(fd, 8, 8);
    qp_sleep(1.0);
    vnc_drain(fd);
    unsigned fw, fh;
    frame_size(q, ppm, &fw, &fh);
    if (fw != 1440 || fh != 900) qp_fail(WHO ": invalid hint changed the frame to %ux%u", fw, fh);
    if (!qp_wait(s, "display: resize not applied\n", 2.0, true))
        qp_fail(WHO ": invalid hint did not report resize not applied");

    close(fd);
    printf(WHO ": PASS\n");
    qp_stop(g);
    return 0;
}
