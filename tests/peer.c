/* peer.c - impairing relay and kernel-TCP endpoints for the guest stack.
 * See peer.h for the design, the profile semantics and the control protocol. */
#define _GNU_SOURCE
#include "peer.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <linux/if_tun.h>
#include <net/if.h>
#include <net/if_arp.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <openssl/evp.h>
#include <poll.h>
#include <sched.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>
#include <sys/ioctl.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

#define FRAME_MAX 65536
#define ETH_HDR 14
#define G2H 0 /* guest -> host (QEMU -> tap) */
#define H2G 1 /* host -> guest (tap -> QEMU) */
#define TCP_FLAG_SYN 0x02
#define TCP_FLAG_RST 0x04
#define PEER_QEMU_WRITE_MS 10000 /* QEMU stalled on our frames: fail, never hang */

static const uint8_t PEER_MAC[6] = {0x52, 0x55, 0x0a, 0x00, 0x02, 0x02};
static const uint8_t PEER_IP[4] = {10, 0, 2, 2};
static const uint8_t GUEST_IP[4] = {10, 0, 2, 15};
static const uint8_t MASK[4] = {255, 255, 255, 0};
static const uint8_t BCAST_IP[4] = {255, 255, 255, 255};

static const struct peer_profile *prof;

static _Noreturn void die(const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "%s: ", prof ? prof->name : "peer");
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
    exit(1);
}

static int64_t now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

uint64_t peer_splitmix64(uint64_t *state)
{
    uint64_t z = (*state += 0x9E3779B97F4A7C15ULL);
    z = (z ^ (z >> 30)) * 0xBF58476D1CE4E5B9ULL;
    z = (z ^ (z >> 27)) * 0x94D049BB133111EBULL;
    return z ^ (z >> 31);
}

void peer_gen(uint64_t *state, uint8_t *out, size_t len)
{
    for (size_t i = 0; i < len; i += 8) {
        uint64_t v = peer_splitmix64(state);
        for (int b = 0; b < 8; b++) out[i + (size_t)b] = (uint8_t)(v >> (8 * b));
    }
}

/* ------------------------------------------------------------ namespace --- */

static void write_file(const char *path, const char *text)
{
    int fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0) die("open %s: %s", path, strerror(errno));
    size_t n = strlen(text);
    if (write(fd, text, n) != (ssize_t)n) die("write %s: %s", path, strerror(errno));
    close(fd);
}

static void enter_namespace(void)
{
    uid_t uid = getuid();
    gid_t gid = getgid();
    if (unshare(CLONE_NEWUSER | CLONE_NEWNET) != 0)
        die("cannot create an unprivileged user and network namespace (%s); "
            "this peer needs user.max_user_namespaces > 0 and unprivileged user "
            "namespaces enabled (kernel.unprivileged_userns_clone=1 where present)",
            strerror(errno));
    char map[64];
    write_file("/proc/self/setgroups", "deny");
    snprintf(map, sizeof map, "%u %u 1\n", (unsigned)uid, (unsigned)uid);
    write_file("/proc/self/uid_map", map);
    snprintf(map, sizeof map, "%u %u 1\n", (unsigned)gid, (unsigned)gid);
    write_file("/proc/self/gid_map", map);
}

static void if_ioctl(int sock, unsigned long req, struct ifreq *ifr, const char *what)
{
    if (ioctl(sock, req, ifr) != 0) die("%s on %s: %s", what, ifr->ifr_name, strerror(errno));
}

static void if_up(int sock, const char *name)
{
    struct ifreq ifr = {0};
    snprintf(ifr.ifr_name, IFNAMSIZ, "%s", name);
    if_ioctl(sock, SIOCGIFFLAGS, &ifr, "SIOCGIFFLAGS");
    ifr.ifr_flags |= IFF_UP;
    if_ioctl(sock, SIOCSIFFLAGS, &ifr, "SIOCSIFFLAGS");
}

static void set_ipv4(int sock, unsigned long req, const uint8_t ip[4], const char *what)
{
    struct ifreq ifr = {0};
    snprintf(ifr.ifr_name, IFNAMSIZ, "aa0");
    struct sockaddr_in *a = (struct sockaddr_in *)&ifr.ifr_addr;
    a->sin_family = AF_INET;
    memcpy(&a->sin_addr, ip, 4);
    if_ioctl(sock, req, &ifr, what);
}

/* Tap aa0 with PEER_MAC and 10.0.2.2/24, up; lo up.  Returns the tap fd. */
static int tap_open(void)
{
    int fd = open("/dev/net/tun", O_RDWR | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) die("open /dev/net/tun: %s", strerror(errno));
    struct ifreq ifr = {0};
    ifr.ifr_flags = IFF_TAP | IFF_NO_PI;
    snprintf(ifr.ifr_name, IFNAMSIZ, "aa0");
    if_ioctl(fd, TUNSETIFF, &ifr, "TUNSETIFF");
    int sock = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    if (sock < 0) die("socket: %s", strerror(errno));
    memset(&ifr, 0, sizeof ifr);
    snprintf(ifr.ifr_name, IFNAMSIZ, "aa0");
    ifr.ifr_hwaddr.sa_family = ARPHRD_ETHER;
    memcpy(ifr.ifr_hwaddr.sa_data, PEER_MAC, 6);
    if_ioctl(sock, SIOCSIFHWADDR, &ifr, "SIOCSIFHWADDR");
    set_ipv4(sock, SIOCSIFADDR, PEER_IP, "SIOCSIFADDR");
    set_ipv4(sock, SIOCSIFNETMASK, MASK, "SIOCSIFNETMASK");
    if_up(sock, "aa0");
    if_up(sock, "lo");
    close(sock);
    return fd;
}

/* ---------------------------------------------------------- packet bytes --- */

static uint16_t rd16(const uint8_t *p) { return (uint16_t)(p[0] << 8 | p[1]); }

static void wr16(uint8_t *p, uint16_t v)
{
    p[0] = (uint8_t)(v >> 8);
    p[1] = (uint8_t)v;
}

static uint32_t csum_add(uint32_t sum, const uint8_t *p, size_t len)
{
    for (size_t i = 0; i + 1 < len; i += 2) sum += (uint32_t)p[i] << 8 | p[i + 1];
    if (len & 1) sum += (uint32_t)p[len - 1] << 8;
    return sum;
}

static uint16_t csum_fold(uint32_t sum)
{
    while (sum >> 16) sum = (sum & 0xFFFF) + (sum >> 16);
    return (uint16_t)~sum;
}

/* Offset of the IPv4 payload when frame is an unfragmented IPv4 packet of
 * protocol proto, else 0. */
static size_t ipv4_payload(const uint8_t *f, size_t len, uint8_t proto)
{
    if (len < ETH_HDR + 20 || rd16(f + 12) != 0x0800) return 0;
    const uint8_t *ip = f + ETH_HDR;
    size_t ihl = (size_t)(ip[0] & 15) * 4;
    if ((ip[0] >> 4) != 4 || ihl < 20 || ip[9] != proto) return 0;
    if (rd16(ip + 6) & 0x3FFF) return 0; /* MF or fragment offset */
    if (len < ETH_HDR + ihl + 8) return 0;
    return ETH_HDR + ihl;
}

static bool impairable(const uint8_t *f, size_t len)
{
    size_t t = ipv4_payload(f, len, 6);
    return t && len >= t + 20 && !(f[t + 13] & (TCP_FLAG_SYN | TCP_FLAG_RST));
}

/* --------------------------------------------------------------- relay --- */

struct link {
    uint64_t rng;
    uint64_t seen, dropped, reordered;
    uint8_t held[PEER_WINDOW_MAX][FRAME_MAX];
    size_t held_len[PEER_WINDOW_MAX];
    unsigned nheld;
    int64_t deadline; /* 0 when nothing is held */
};

static struct link links[2];
static int qemu_fd = -1, tap_fd = -1;

static void qemu_write(const uint8_t *frame, size_t len)
{
    uint8_t buf[4 + FRAME_MAX];
    buf[0] = (uint8_t)(len >> 24);
    buf[1] = (uint8_t)(len >> 16);
    buf[2] = (uint8_t)(len >> 8);
    buf[3] = (uint8_t)len;
    memcpy(buf + 4, frame, len);
    size_t off = 0, total = len + 4;
    while (off < total) {
        struct pollfd p = {qemu_fd, POLLOUT, 0};
        ssize_t w = send(qemu_fd, buf + off, total - off, MSG_NOSIGNAL);
        if (w > 0) {
            off += (size_t)w;
            continue;
        }
        if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) {
            if (poll(&p, 1, PEER_QEMU_WRITE_MS) == 0)
                die("QEMU accepted no frame data for %d ms", PEER_QEMU_WRITE_MS);
            continue;
        }
        if (w < 0 && (errno == EPIPE || errno == ECONNRESET)) exit(0); /* QEMU left */
        die("send to QEMU: %s", strerror(errno));
    }
}

static void emit(int dir, const uint8_t *frame, size_t len)
{
    if (dir == H2G) {
        qemu_write(frame, len);
        return;
    }
    ssize_t w = write(tap_fd, frame, len);
    if (w != (ssize_t)len) die("write to tap: %s", w < 0 ? strerror(errno) : "short write");
}

static uint32_t draw_ppm(struct link *l) { return (uint32_t)(peer_splitmix64(&l->rng) % 1000000); }

static void hold(struct link *l, const uint8_t *frame, size_t len)
{
    memcpy(l->held[l->nheld], frame, len);
    l->held_len[l->nheld++] = len;
}

/* Release the held window: a seeded non-identity permutation when full,
 * reversed when its hold time expired. */
static void release(int dir, bool full)
{
    struct link *l = &links[dir];
    unsigned n = l->nheld, order[PEER_WINDOW_MAX];
    for (unsigned i = 0; i < n; i++) order[i] = full ? i : n - 1 - i;
    if (full) {
        bool identity = true;
        while (identity) {
            for (unsigned i = n - 1; i > 0; i--) {
                unsigned j = (unsigned)(peer_splitmix64(&l->rng) % (i + 1));
                unsigned t = order[i];
                order[i] = order[j];
                order[j] = t;
            }
            identity = true;
            for (unsigned i = 0; i < n; i++) identity &= order[i] == i;
        }
    }
    for (unsigned i = 0; i < n; i++) {
        if (order[i] != i) l->reordered++;
        emit(dir, l->held[order[i]], l->held_len[order[i]]);
    }
    l->nheld = 0;
    l->deadline = 0;
}

static void impair(int dir, const uint8_t *frame, size_t len)
{
    struct link *l = &links[dir];
    if (!impairable(frame, len)) {
        emit(dir, frame, len);
        return;
    }
    l->seen++;
    if (prof->loss_ppm && draw_ppm(l) < prof->loss_ppm) {
        l->dropped++;
        return;
    }
    if (l->nheld) {
        hold(l, frame, len);
        if (l->nheld == prof->window) release(dir, true);
        return;
    }
    if (prof->reorder_ppm && draw_ppm(l) < prof->reorder_ppm) {
        hold(l, frame, len);
        l->deadline = now_ms() + PEER_HOLD_MS;
        return;
    }
    emit(dir, frame, len);
}

/* ---------------------------------------------------------------- DHCP --- */

/* Answer a guest BOOTP request (DISCOVER -> OFFER, REQUEST -> ACK). */
static void dhcp_answer(const uint8_t *f, size_t len, size_t udp)
{
    const uint8_t *req = f + udp + 8;
    size_t rlen = len - udp - 8;
    if (rlen < 240 || req[0] != 1 || rd16(req + 236) != 0x6382 || rd16(req + 238) != 0x5363) return;
    uint8_t kind = 0;
    for (size_t o = 240; o + 1 < rlen && req[o] != 255;) {
        if (req[o] == 0) {
            o++;
            continue;
        }
        if (req[o] == 53 && req[o + 1] == 1 && o + 2 < rlen) kind = req[o + 2];
        o += 2 + (size_t)req[o + 1];
    }
    if (kind != 1 && kind != 3) return;

    uint8_t out[ETH_HDR + 20 + 8 + 300] = {0};
    uint8_t *eth = out, *ip = out + ETH_HDR, *u = ip + 20, *b = u + 8;
    b[0] = 2;
    b[1] = 1;
    b[2] = 6;
    memcpy(b + 4, req + 4, 4); /* xid */
    b[10] = 0x80;              /* broadcast */
    memcpy(b + 16, GUEST_IP, 4);
    memcpy(b + 20, PEER_IP, 4);
    memcpy(b + 28, req + 28, 16); /* chaddr */
    b[236] = 0x63;
    b[237] = 0x82;
    b[238] = 0x53;
    b[239] = 0x63;
    size_t o = 240;
    const uint8_t lease[4] = {0, 0, 0x0e, 0x10};
    b[o++] = 53, b[o++] = 1, b[o++] = kind == 1 ? 2 : 5;
    b[o++] = 54, b[o++] = 4, memcpy(b + o, PEER_IP, 4), o += 4;
    b[o++] = 1, b[o++] = 4, memcpy(b + o, MASK, 4), o += 4;
    b[o++] = 3, b[o++] = 4, memcpy(b + o, PEER_IP, 4), o += 4;
    b[o++] = 6, b[o++] = 4, memcpy(b + o, PEER_IP, 4), o += 4; /* DNS: dns_answer */
    b[o++] = 51, b[o++] = 4, memcpy(b + o, lease, 4), o += 4;
    b[o++] = 255;

    wr16(u, 67);
    wr16(u + 2, 68);
    wr16(u + 4, 8 + 300);
    uint8_t pseudo[12] = {0};
    memcpy(pseudo, PEER_IP, 4);
    memcpy(pseudo + 4, BCAST_IP, 4);
    pseudo[9] = 17;
    wr16(pseudo + 10, 8 + 300);
    uint16_t c = csum_fold(csum_add(csum_add(0, pseudo, 12), u, 8 + 300));
    wr16(u + 6, c ? c : 0xFFFF);

    ip[0] = 0x45;
    wr16(ip + 2, 20 + 8 + 300);
    ip[8] = 64;
    ip[9] = 17;
    memcpy(ip + 12, PEER_IP, 4);
    memcpy(ip + 16, BCAST_IP, 4);
    wr16(ip + 10, csum_fold(csum_add(0, ip, 20)));

    memcpy(eth, f + 6, 6);
    memcpy(eth + 6, PEER_MAC, 6);
    wr16(eth + 12, 0x0800);
    qemu_write(out, sizeof out);
}

static void from_guest(const uint8_t *f, size_t len)
{
    size_t udp = ipv4_payload(f, len, 17);
    if (udp && rd16(f + udp + 2) == 67) {
        dhcp_answer(f, len, udp);
        return;
    }
    impair(G2H, f, len);
}

/* ------------------------------------------------------------ endpoints --- */

enum { EP_NONE, EP_SERVE, EP_SINK };

static struct {
    int kind;
    int listen_fd, fd;
    bool finished; /* report printed, sockets closed */
    bool shut;     /* serve: send side shut down */
    uint64_t want, done, gen;
    uint64_t mismatch; /* sink: first differing offset, UINT64_MAX none */
    EVP_MD_CTX *sha;
    uint8_t buf[65536]; /* serve: generated, unsent; sink: expected */
    size_t off, len;
} ep = {.listen_fd = -1, .fd = -1};

static void sha_hex(char out[65])
{
    unsigned char md[32];
    unsigned int n = 0;
    if (!EVP_DigestFinal_ex(ep.sha, md, &n) || n != 32) die("SHA-256 final failed");
    for (int i = 0; i < 32; i++) sprintf(out + 2 * i, "%02x", md[i]);
}

static void ep_listen(int kind, const char *args)
{
    unsigned port;
    uint64_t want, seed;
    if (sscanf(args, "%u %" SCNu64 " %" SCNu64, &port, &want, &seed) != 3 || !port || port > 65535)
        die("bad endpoint arguments '%s'", args);
    if (ep.kind != EP_NONE && !ep.finished) die("endpoint busy");
    if (ep.sha) EVP_MD_CTX_free(ep.sha);
    memset(&ep, 0, sizeof ep);
    ep.kind = kind;
    ep.fd = -1;
    ep.want = want;
    ep.gen = seed;
    ep.mismatch = UINT64_MAX;
    ep.sha = EVP_MD_CTX_new();
    if (!ep.sha || !EVP_DigestInit_ex(ep.sha, EVP_sha256(), NULL)) die("SHA-256 init failed");
    ep.listen_fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    int one = 1;
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons((uint16_t)port)};
    memcpy(&a.sin_addr, PEER_IP, 4);
    if (ep.listen_fd < 0 || setsockopt(ep.listen_fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one) ||
        bind(ep.listen_fd, (struct sockaddr *)&a, sizeof a) || listen(ep.listen_fd, 1))
        die("listen on 10.0.2.2:%u: %s", port, strerror(errno));
    printf("listening %u\n", port);
}

static void ep_accept(void)
{
    ep.fd = accept4(ep.listen_fd, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC);
    if (ep.fd < 0) {
        if (errno == EAGAIN || errno == EINTR) return;
        die("accept: %s", strerror(errno));
    }
    close(ep.listen_fd);
    ep.listen_fd = -1;
}

static void ep_finish(void)
{
    char hex[65];
    sha_hex(hex);
    if (ep.kind == EP_SERVE)
        printf("served %" PRIu64 " %s\n", ep.done, hex);
    else if (ep.mismatch == UINT64_MAX)
        printf("received %" PRIu64 " %s match\n", ep.done, hex);
    else
        printf("received %" PRIu64 " %s mismatch@%" PRIu64 "\n", ep.done, hex, ep.mismatch);
    close(ep.fd);
    ep.fd = -1;
    ep.finished = true;
}

static void serve_write(void)
{
    while (ep.done < ep.want) {
        if (ep.off == ep.len) {
            peer_gen(&ep.gen, ep.buf, sizeof ep.buf);
            ep.off = 0;
            ep.len = ep.want - ep.done < sizeof ep.buf ? (size_t)(ep.want - ep.done) : sizeof ep.buf;
        }
        ssize_t w = send(ep.fd, ep.buf + ep.off, ep.len - ep.off, MSG_NOSIGNAL);
        if (w < 0) {
            if (errno == EAGAIN || errno == EINTR) return;
            die("serve: send after %" PRIu64 " bytes: %s", ep.done, strerror(errno));
        }
        if (!EVP_DigestUpdate(ep.sha, ep.buf + ep.off, (size_t)w)) die("SHA-256 update failed");
        ep.off += (size_t)w;
        ep.done += (uint64_t)w;
    }
    if (!ep.shut) {
        if (shutdown(ep.fd, SHUT_WR)) die("serve: shutdown: %s", strerror(errno));
        ep.shut = true;
    }
}

static void ep_readable(void)
{
    uint8_t in[65536];
    for (;;) {
        ssize_t r = recv(ep.fd, in, sizeof in, 0);
        if (r < 0) {
            if (errno == EAGAIN || errno == EINTR) return;
            die("%s: receive after %" PRIu64 " bytes: %s", ep.kind == EP_SERVE ? "serve" : "sink",
                ep.done, strerror(errno));
        }
        if (r == 0) {
            if (ep.kind == EP_SERVE && ep.done < ep.want)
                die("serve: guest closed after %" PRIu64 " of %" PRIu64 " bytes", ep.done, ep.want);
            ep_finish();
            return;
        }
        if (ep.kind == EP_SERVE) die("serve: guest sent %zd unexpected bytes", r);
        if (!EVP_DigestUpdate(ep.sha, in, (size_t)r)) die("SHA-256 update failed");
        for (size_t i = 0; i < (size_t)r;) {
            if (ep.off == ep.len) {
                peer_gen(&ep.gen, ep.buf, sizeof ep.buf);
                ep.off = 0;
                ep.len = sizeof ep.buf;
            }
            size_t n = ep.len - ep.off < (size_t)r - i ? ep.len - ep.off : (size_t)r - i;
            if (ep.mismatch == UINT64_MAX && memcmp(in + i, ep.buf + ep.off, n))
                for (size_t k = 0; k < n; k++)
                    if (in[i + k] != ep.buf[ep.off + k]) {
                        ep.mismatch = ep.done + i + k;
                        break;
                    }
            ep.off += n;
            i += n;
        }
        ep.done += (uint64_t)r;
    }
}

static uint64_t ep_progress(void)
{
    if (ep.kind == EP_SERVE && ep.fd >= 0) {
        struct tcp_info ti;
        socklen_t n = sizeof ti;
        if (getsockopt(ep.fd, IPPROTO_TCP, TCP_INFO, &ti, &n)) die("TCP_INFO: %s", strerror(errno));
        return ti.tcpi_bytes_acked;
    }
    return ep.done;
}

/* ----------------------------------------------------------------- DNS --- */

#define DNS_LOG_MAX 64

static int dns_fd = -1;
static struct {
    unsigned id, port, qtype, rcode;
    char name[256];
} dns_log[DNS_LOG_MAX];
static unsigned dns_count;

static void dns_open(void)
{
    dns_fd = socket(AF_INET, SOCK_DGRAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    struct sockaddr_in a = {.sin_family = AF_INET, .sin_port = htons(53)};
    memcpy(&a.sin_addr, PEER_IP, 4);
    if (dns_fd < 0 || bind(dns_fd, (struct sockaddr *)&a, sizeof a))
        die("DNS socket on 10.0.2.2:53: %s", strerror(errno));
}

/* Answer one query: A 10.0.2.2 for peer.test, NOERROR without records for
 * its other types, NXDOMAIN for every other name.  Malformed queries are
 * logged with rcode 1 (FORMERR) and not answered. */
static void dns_answer(void)
{
    uint8_t q[512], r[512 + 16];
    struct sockaddr_in from;
    socklen_t flen = sizeof from;
    ssize_t n = recvfrom(dns_fd, q, sizeof q, 0, (struct sockaddr *)&from, &flen);
    if (n < 0) {
        if (errno == EAGAIN || errno == EINTR) return;
        die("DNS receive: %s", strerror(errno));
    }
    if (dns_count == DNS_LOG_MAX) die("more than %d DNS queries", DNS_LOG_MAX);
    unsigned slot = dns_count++;
    dns_log[slot].port = ntohs(from.sin_port);
    dns_log[slot].id = n >= 2 ? rd16(q) : 0;
    dns_log[slot].rcode = 1;
    snprintf(dns_log[slot].name, sizeof dns_log[slot].name, "-");
    if (n < 12 || (q[2] & 0x80) || rd16(q + 4) != 1) return;
    char name[256];
    size_t o = 12, nl = 0;
    while (o < (size_t)n && q[o]) {
        size_t len = q[o++];
        if (len > 63 || o + len > (size_t)n || nl + len + 1 >= sizeof name) return;
        if (nl) name[nl++] = '.';
        for (size_t k = 0; k < len; k++) {
            char c = (char)q[o + k];
            name[nl++] = c >= 'A' && c <= 'Z' ? (char)(c + 32) : c;
        }
        o += len;
    }
    if (o + 5 > (size_t)n) return;
    name[nl] = 0;
    o++;
    unsigned qtype = rd16(q + o), qclass = rd16(q + o + 2);
    o += 4;
    bool known = !strcmp(name, "peer.test");
    bool answer = known && qtype == 1 && qclass == 1;
    dns_log[slot].qtype = qtype;
    dns_log[slot].rcode = known ? 0 : 3;
    snprintf(dns_log[slot].name, sizeof dns_log[slot].name, "%s", nl ? name : ".");

    memcpy(r, q, o); /* header and question */
    r[2] = (uint8_t)(0x84 | (q[2] & 0x01)); /* QR, AA, RD copied */
    r[3] = (uint8_t)(0x80 | dns_log[slot].rcode); /* RA */
    wr16(r + 6, answer ? 1 : 0);
    wr16(r + 8, 0);
    wr16(r + 10, 0);
    size_t len = o;
    if (answer) {
        static const uint8_t rr[] = {0xC0, 0x0C, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4};
        memcpy(r + len, rr, sizeof rr);
        len += sizeof rr;
        memcpy(r + len, PEER_IP, 4);
        len += 4;
    }
    if (sendto(dns_fd, r, len, 0, (struct sockaddr *)&from, flen) != (ssize_t)len)
        die("DNS send: %s", strerror(errno));
}

/* -------------------------------------------- held guest connections --- */

/* A child process in the namespace holds kernel TCP connections to the
 * guest's echo port, so the relay loop keeps forwarding their frames while
 * the child waits on them.  It reads "open"/"echo"/"close" lines forwarded
 * by control_line and prints its reports on the shared stdout. */

#define CONNS_MAX 4096
enum { CS_CONNECTING, CS_AWAIT, CS_DONE, CS_FAILED };

static pid_t conns_pid;
static int conns_cmd = -1;

static struct {
    int fd[CONNS_MAX];
    uint8_t state[CONNS_MAX], have[CONNS_MAX], got[CONNS_MAX][2];
    unsigned opened;
    /* report of the current round */
    unsigned echoed, closed, silent;
    int first_closed, first_silent;
    char why[96];
} cs;

static void conns_token(unsigned i, unsigned round, uint8_t t[2])
{
    unsigned v = i * 2 + round;
    t[0] = (uint8_t)(v >> 8);
    t[1] = (uint8_t)v;
}

static void conns_fail(unsigned i, const char *why)
{
    cs.state[i] = CS_FAILED;
    if (!cs.closed++) {
        cs.first_closed = (int)i;
        snprintf(cs.why, sizeof cs.why, "%s", why);
    }
}

static void conns_send(unsigned i, unsigned round)
{
    uint8_t t[2];
    conns_token(i, round, t);
    ssize_t w = send(cs.fd[i], t, 2, MSG_NOSIGNAL);
    if (w == 2) {
        cs.state[i] = CS_AWAIT;
        cs.have[i] = 0;
    } else {
        conns_fail(i, w < 0 ? strerror(errno) : "short send");
    }
}

/* Progress connection i after poll reported revents; true when it left the
 * active set (echoed or failed). */
static bool conns_event(unsigned i, unsigned round, short revents)
{
    if (cs.state[i] == CS_CONNECTING) {
        int err = 0;
        socklen_t n = sizeof err;
        if (getsockopt(cs.fd[i], SOL_SOCKET, SO_ERROR, &err, &n)) err = errno;
        if (err) {
            conns_fail(i, strerror(err));
            return true;
        }
        if (!(revents & POLLOUT)) return false;
        conns_send(i, round);
        return cs.state[i] == CS_FAILED;
    }
    ssize_t r = recv(cs.fd[i], cs.got[i] + cs.have[i], (size_t)(2 - cs.have[i]), 0);
    if (r < 0 && (errno == EAGAIN || errno == EINTR)) return false;
    if (r <= 0) {
        conns_fail(i, r == 0 ? "end of stream" : strerror(errno));
        return true;
    }
    cs.have[i] = (uint8_t)(cs.have[i] + r);
    if (cs.have[i] < 2) return false;
    uint8_t t[2];
    conns_token(i, round, t);
    if (memcmp(cs.got[i], t, 2)) die("connection %u echoed the wrong bytes", i);
    cs.state[i] = CS_DONE;
    cs.echoed++;
    return true;
}

/* Drive the connections listed in act (n of them, launching up to `launch`
 * more from cs.opened while fewer than window are active and none failed)
 * until all finished or end_ms. */
static void conns_run(unsigned *act, unsigned n, unsigned launch, unsigned window, unsigned round, int64_t end_ms)
{
    static struct pollfd p[CONNS_MAX];
    struct sockaddr_in guest = {.sin_family = AF_INET, .sin_port = htons(7)};
    memcpy(&guest.sin_addr, GUEST_IP, 4);
    unsigned target = cs.opened + launch;
    for (;;) {
        while (!cs.closed && cs.opened < target && n < window) {
            unsigned i = cs.opened++;
            int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
            int one = 1;
            if (fd < 0 || setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one))
                die("socket for connection %u: %s", i, strerror(errno));
            cs.fd[i] = fd;
            cs.state[i] = CS_CONNECTING;
            act[n++] = i;
            if (connect(fd, (struct sockaddr *)&guest, sizeof guest) && errno != EINPROGRESS)
                conns_fail(i, strerror(errno));
        }
        if (!n) break;
        int64_t left = end_ms - now_ms();
        if (left <= 0) break;
        for (unsigned k = 0; k < n; k++)
            p[k] = (struct pollfd){cs.fd[act[k]], cs.state[act[k]] == CS_CONNECTING ? POLLOUT : POLLIN, 0};
        if (poll(p, n, (int)left) < 0 && errno != EINTR) die("poll: %s", strerror(errno));
        unsigned kept = 0;
        for (unsigned k = 0; k < n; k++) {
            unsigned i = act[k];
            bool gone = cs.state[i] == CS_FAILED || (p[k].revents && conns_event(i, round, p[k].revents));
            if (!gone) act[kept++] = i;
        }
        n = kept;
    }
    cs.silent = n;
    cs.first_silent = n ? (int)act[0] : -1;
}

static void conns_report(const char *what, int64_t start)
{
    printf("conns %s %u %u %u %d %d %" PRId64 " %s\n", what, cs.echoed, cs.closed, cs.silent, cs.first_closed,
           cs.first_silent, now_ms() - start, cs.closed ? cs.why : "-");
    fflush(stdout);
}

static void conns_child(int cmd)
{
    static unsigned act[CONNS_MAX];
    FILE *in = fdopen(cmd, "r");
    if (!in) die("fdopen: %s", strerror(errno));
    char line[128];
    while (fgets(line, sizeof line, in)) {
        unsigned want, window, secs;
        int64_t start = now_ms();
        cs.echoed = cs.closed = cs.silent = 0;
        cs.first_closed = cs.first_silent = -1;
        if (sscanf(line, "open %u %u %u", &want, &window, &secs) == 3) {
            if (cs.opened || !want || want > CONNS_MAX || !window || window > CONNS_MAX)
                die("bad conns open '%s'", line);
            conns_run(act, 0, want, window, 0, start + (int64_t)secs * 1000);
            conns_report("opened", start);
        } else if (sscanf(line, "echo %u", &secs) == 1) {
            unsigned n = 0;
            for (unsigned i = 0; i < cs.opened; i++)
                if (cs.state[i] == CS_DONE) {
                    conns_send(i, 1);
                    if (cs.state[i] == CS_AWAIT) act[n++] = i;
                }
            conns_run(act, n, 0, CONNS_MAX, 1, start + (int64_t)secs * 1000);
            conns_report("echoed", start);
        } else if (!strncmp(line, "close", 5)) {
            for (unsigned i = 0; i < cs.opened; i++) close(cs.fd[i]);
            printf("conns closed %u\n", cs.opened);
            fflush(stdout);
            exit(0);
        } else {
            die("bad conns command '%s'", line);
        }
    }
    exit(0);
}

/* "conns open <n> <window> <seconds>" starts the holder; "conns echo
 * <seconds>" and "conns close" go to it. */
static void conns_command(const char *args)
{
    if (!strncmp(args, "open ", 5)) {
        if (conns_pid) die("conns holder already running");
        int p[2];
        if (pipe2(p, O_CLOEXEC)) die("pipe: %s", strerror(errno));
        pid_t parent = getpid();
        conns_pid = fork();
        if (conns_pid < 0) die("fork: %s", strerror(errno));
        if (conns_pid == 0) {
            prctl(PR_SET_PDEATHSIG, SIGKILL);
            if (getppid() != parent) _exit(1);
            close(p[1]);
            conns_child(p[0]);
        }
        close(p[0]);
        conns_cmd = p[1];
    } else if (!conns_pid) {
        die("conns holder not running");
    }
    char line[128];
    int n = snprintf(line, sizeof line, "%s\n", args);
    if (n <= 0 || n >= (int)sizeof line || write(conns_cmd, line, (size_t)n) != n)
        die("conns command '%s': %s", args, strerror(errno));
    if (!strcmp(args, "close")) {
        close(conns_cmd);
        conns_cmd = -1;
        conns_pid = 0; /* reaped automatically: SIGCHLD is ignored */
    }
}

/* --------------------------------------------------------------- control --- */

static void control_line(char *line)
{
    if (!strncmp(line, "serve ", 6))
        ep_listen(EP_SERVE, line + 6);
    else if (!strncmp(line, "sink ", 5))
        ep_listen(EP_SINK, line + 5);
    else if (!strcmp(line, "stats"))
        printf("stats %" PRIu64 " %" PRIu64 " %" PRIu64 " %" PRIu64 " %" PRIu64 " %" PRIu64 " %" PRIu64 "\n",
               links[G2H].seen, links[G2H].dropped, links[G2H].reordered, links[H2G].seen,
               links[H2G].dropped, links[H2G].reordered, ep_progress());
    else if (!strcmp(line, "dns")) {
        printf("dns %u\n", dns_count);
        for (unsigned i = 0; i < dns_count; i++)
            printf("query %u %u %u %u %s\n", dns_log[i].id, dns_log[i].port, dns_log[i].qtype,
                   dns_log[i].rcode, dns_log[i].name);
    } else if (!strncmp(line, "conns ", 6))
        conns_command(line + 6);
    else
        die("unknown control command '%s'", line);
}

int peer_main(int argc, char **argv, const struct peer_profile *profile)
{
    prof = profile;
    if (argc != 3) die("usage: %s <unix-socket-path> <seed>", argv[0]);
    char *end;
    uint64_t seed = strtoull(argv[2], &end, 0);
    if (*end || end == argv[2]) die("bad seed '%s'", argv[2]);
    if (prof->reorder_ppm && (prof->window < 2 || prof->window > PEER_WINDOW_MAX))
        die("window must be 2..%d", PEER_WINDOW_MAX);
    links[G2H].rng = seed;
    links[H2G].rng = seed ^ 0xD1B54A32D192ED03ULL;
    setvbuf(stdout, NULL, _IOLBF, 0);
    signal(SIGCHLD, SIG_IGN); /* the conns holder is reaped automatically */

    enter_namespace();
    tap_fd = tap_open();
    dns_open();

    int srv = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    struct sockaddr_un sa = {.sun_family = AF_UNIX};
    if (strlen(argv[1]) >= sizeof sa.sun_path) die("socket path too long");
    strcpy(sa.sun_path, argv[1]);
    if (srv < 0 || bind(srv, (struct sockaddr *)&sa, sizeof sa) || listen(srv, 1))
        die("listen on %s: %s", argv[1], strerror(errno));
    printf("ready %s loss_ppm=%u reorder_ppm=%u window=%u\n", prof->name, prof->loss_ppm,
           prof->reorder_ppm, prof->window);

    static uint8_t qbuf[4 * FRAME_MAX], frame[FRAME_MAX];
    size_t qlen = 0;
    char ctl[256];
    size_t clen = 0;
    for (;;) {
        struct pollfd p[6];
        int n = 0, i_srv = -1, i_qemu = -1, i_tap = -1, i_ctl, i_dns, i_lis = -1, i_ep = -1;
        if (qemu_fd < 0) {
            i_srv = n;
            p[n++] = (struct pollfd){srv, POLLIN, 0};
        } else {
            i_qemu = n;
            p[n++] = (struct pollfd){qemu_fd, POLLIN, 0};
            i_tap = n;
            p[n++] = (struct pollfd){tap_fd, POLLIN, 0};
        }
        i_ctl = n;
        p[n++] = (struct pollfd){0, POLLIN, 0};
        i_dns = n;
        p[n++] = (struct pollfd){dns_fd, POLLIN, 0};
        if (ep.listen_fd >= 0) {
            i_lis = n;
            p[n++] = (struct pollfd){ep.listen_fd, POLLIN, 0};
        } else if (ep.fd >= 0) {
            i_ep = n;
            short ev = POLLIN;
            if (ep.kind == EP_SERVE && !ep.shut) ev |= POLLOUT;
            p[n++] = (struct pollfd){ep.fd, ev, 0};
        }
        int timeout = -1;
        for (int d = 0; d < 2; d++)
            if (links[d].deadline) {
                int64_t left = links[d].deadline - now_ms();
                int t = left < 0 ? 0 : (int)left;
                if (timeout < 0 || t < timeout) timeout = t;
            }
        if (poll(p, (nfds_t)n, timeout) < 0) {
            if (errno == EINTR) continue;
            die("poll: %s", strerror(errno));
        }

        if (i_srv >= 0 && p[i_srv].revents) {
            qemu_fd = accept4(srv, NULL, NULL, SOCK_NONBLOCK | SOCK_CLOEXEC);
            if (qemu_fd < 0) die("accept QEMU: %s", strerror(errno));
            close(srv);
        }
        if (i_qemu >= 0 && p[i_qemu].revents) {
            ssize_t r = recv(qemu_fd, qbuf + qlen, sizeof qbuf - qlen, 0);
            if (r == 0 || (r < 0 && errno == ECONNRESET)) return 0; /* QEMU left */
            if (r < 0 && errno != EAGAIN && errno != EINTR) die("receive from QEMU: %s", strerror(errno));
            if (r > 0) qlen += (size_t)r;
            size_t off = 0;
            while (qlen - off >= 4) {
                const uint8_t *h = qbuf + off;
                size_t flen = (size_t)h[0] << 24 | (size_t)h[1] << 16 | (size_t)h[2] << 8 | h[3];
                if (flen > FRAME_MAX) die("QEMU frame of %zu bytes", flen);
                if (qlen - off < 4 + flen) break;
                memcpy(frame, h + 4, flen);
                off += 4 + flen;
                from_guest(frame, flen);
            }
            memmove(qbuf, qbuf + off, qlen - off);
            qlen -= off;
        }
        if (i_tap >= 0 && p[i_tap].revents)
            for (;;) {
                ssize_t r = read(tap_fd, frame, sizeof frame);
                if (r < 0) {
                    if (errno == EAGAIN || errno == EINTR) break;
                    die("read tap: %s", strerror(errno));
                }
                impair(H2G, frame, (size_t)r);
            }
        if (p[i_ctl].revents) {
            ssize_t r = read(0, ctl + clen, sizeof ctl - 1 - clen);
            if (r == 0) return 0;
            if (r < 0 && errno != EINTR) die("read control: %s", strerror(errno));
            if (r > 0) clen += (size_t)r;
            char *nl;
            while ((nl = memchr(ctl, '\n', clen))) {
                *nl = 0;
                control_line(ctl);
                clen -= (size_t)(nl + 1 - ctl);
                memmove(ctl, nl + 1, clen);
            }
            if (clen == sizeof ctl - 1) die("control line too long");
        }
        if (p[i_dns].revents) dns_answer();
        if (i_lis >= 0 && p[i_lis].revents) ep_accept();
        if (i_ep >= 0 && p[i_ep].revents) {
            if (p[i_ep].revents & (POLLIN | POLLHUP | POLLERR)) ep_readable();
            if (ep.fd >= 0 && (p[i_ep].revents & POLLOUT)) serve_write();
        }
        int64_t t = now_ms();
        for (int d = 0; d < 2; d++)
            if (links[d].deadline && t >= links[d].deadline) release(d, false);
    }
}
