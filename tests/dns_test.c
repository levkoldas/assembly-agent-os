/* dns_test.c - host checks of the stub resolver in runtime/net/dns.asm.
 *
 * dns.o is linked against C stand-ins for everything it imports: a fake
 * clock, a scripted rng_bytes, malloc-backed TLSF and transmit blocks, and
 * ip_send/ip6_send/net_tcp_* doubles that record what the resolver sends.
 * lib/net/inet_csum.o is the real checksum code.  The checks:
 *   - no resolver: DNS_ENORESOLVER at once and nothing transmitted;
 *   - name and qtype validation (RFC 1035 section 2.3.4 limits);
 *   - two queries in flight carry distinct IDs and source ports, and a
 *     draw that collides with a live query is redrawn (RFC 5452 section 9.2);
 *   - responses that differ from the query in ID, destination port, source
 *     port, source address, address family, question name, qtype, QR or
 *     QDCOUNT are ignored (RFC 5452 sections 4 and 9); a case-changed
 *     question with a compressed CNAME chain is accepted (RFC 4343,
 *     RFC 1034 section 3.6.2);
 *   - compression pointers that loop or point forward are rejected
 *     (RFC 9267 section 2); NXDOMAIN and NODATA outcomes;
 *   - UDP retransmission at 1, 2 and 4 s with the same ID and port, then
 *     DNS_ETIMEDOUT; the 20 s lifetime enforced by dns_query_poll alone;
 *   - 16 records, DNS_EBUSY for the 17th, stale handles rejected;
 *   - truncation: the query is repeated over TCP with a two-byte length
 *     (RFC 7766), partial sends and split reads, abort on completion;
 *     connection loss, TCP timeout and a mismatched TCP answer fail;
 *   - AAAA over IPv6 with source checks, and DNS_ETRUNC there.
 * Every test ends with no heap block or TCP connection outstanding.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "dns_offsets.gen.h"

int64_t dns_query_start(const char *name, uint64_t len, uint32_t qtype);
int32_t dns_query_poll(int64_t handle, void *out);
int32_t dns_query_release(int64_t handle);
void dns_tick(void);
void dns_receive(const uint8_t *udp, uint32_t len, uint32_t family);
extern uint32_t net_dns;

static const char *ctx = "";
static void die(const char *what, int line)
{
    fprintf(stderr, "FAIL [%s] line %d: %s\n", ctx, line, what);
    exit(1);
}
#define CHECK(c) do { if (!(c)) die(#c, __LINE__); } while (0)

#define IP4(a, b, c, d) (((uint32_t)(a) << 24) | ((uint32_t)(b) << 16) | ((uint32_t)(c) << 8) | (d))
#define SEC 1000000000ull

/* ---- doubles for dns.o's imports ---------------------------------------- */
uint32_t net_ip;
uint32_t rx_ip_src;
uint8_t ip6_ll[16], ip6_global[16], ip6_dns[16], ip6_rx_src[16];

static uint64_t now_ns = 1000 * SEC;
uint64_t time_now_ns(void) { return now_ns; }

static int rng_fail;
static uint8_t rng_script[64];
static int rng_script_len, rng_script_pos;
static uint64_t rng_state = 0x9E3779B97F4A7C15ull;
int32_t rng_bytes(uint8_t *out, uint64_t len)
{
    if (rng_fail)
        return -1;
    for (uint64_t i = 0; i < len; i++) {
        if (rng_script_pos < rng_script_len) {
            out[i] = rng_script[rng_script_pos++];
            continue;
        }
        rng_state ^= rng_state << 13;
        rng_state ^= rng_state >> 7;
        rng_state ^= rng_state << 17;
        out[i] = (uint8_t)(rng_state >> 24);
    }
    return 0;
}
static void script_draw(uint16_t id_raw, uint16_t port)
{
    /* dns.asm stores the first two bytes as the ID and maps the next word
       to NET_ID_PORT_MIN + (raw & (span - 1)); 49152 + 0..16383 is identity
       on the low 14 bits. */
    uint16_t raw = (uint16_t)(port - 49152);
    memcpy(rng_script + rng_script_len, &id_raw, 2);
    memcpy(rng_script + rng_script_len + 2, &raw, 2);
    rng_script_len += 4;
}
static void script_reset(void) { rng_script_len = rng_script_pos = 0; }

static int heap_live;
void *tlsf_alloc(uint64_t n)
{
    if (!n)
        return NULL;
    heap_live++;
    return malloc(n);
}
void tlsf_free(void *p)
{
    if (p) {
        heap_live--;
        free(p);
    }
}

struct frame {
    int family;
    uint32_t dst4;
    uint8_t dst6[16];
    uint32_t len;
    uint8_t udp[600];
};
static struct frame frames[64];
static int nframes;

static uint32_t sum16(const uint8_t *p, size_t n, uint32_t s)
{
    for (size_t i = 0; i + 1 < n; i += 2)
        s += (uint32_t)p[i] << 8 | p[i + 1];
    if (n & 1)
        s += (uint32_t)p[n - 1] << 8;
    return s;
}
static uint16_t fold(uint32_t s)
{
    while (s >> 16)
        s = (s & 0xFFFF) + (s >> 16);
    return (uint16_t)s;
}

/* runtime/net/net.asm's checksum entry, modelled as a device with
 * VIRTIO_NET_F_CSUM: the resolver's pseudo-header sum is stored in the field
 * (as net_l4_checksum does on the offload path) and the "device" then sums
 * the transport bytes including it and stores the complement. */
void net_l4_checksum(uint8_t *blk, uint32_t off, uint32_t len, uint32_t pseudo,
                     uint32_t field, uint32_t max)
{
    uint8_t *p = blk + off;
    uint16_t ps = (uint16_t)pseudo;
    CHECK(len <= max);
    memcpy(p + field, &ps, 2);
    uint16_t c = (uint16_t)~fold(sum16(p, len, 0));
    if (!c)
        c = 0xFFFF;
    p[field] = c >> 8;
    p[field + 1] = (uint8_t)c;
}

void *ip4_tx_alloc(uint32_t len)
{
    heap_live++;
    return calloc(1, NET_L4_OFF4 + len);
}
void *ip6_tx_alloc(uint32_t len)
{
    heap_live++;
    return calloc(1, NET_L4_OFF6 + len);
}
static void take_frame(int family, const uint8_t *udp, uint32_t len)
{
    CHECK(nframes < 64);
    CHECK(len <= sizeof frames[0].udp);
    frames[nframes].family = family;
    frames[nframes].len = len;
    memcpy(frames[nframes].udp, udp, len);
}
uint32_t ip_send(uint8_t *blk, uint32_t len, uint32_t proto, uint32_t dst)
{
    const uint8_t *udp = blk + NET_L4_OFF4;
    uint8_t ph[12];
    CHECK(proto == 17);
    CHECK(((uint32_t)udp[4] << 8 | udp[5]) == len);
    ph[0] = net_ip >> 24; ph[1] = net_ip >> 16; ph[2] = net_ip >> 8; ph[3] = net_ip;
    ph[4] = dst >> 24; ph[5] = dst >> 16; ph[6] = dst >> 8; ph[7] = dst;
    ph[8] = 0; ph[9] = 17; ph[10] = len >> 8; ph[11] = len;
    CHECK(fold(sum16(udp, len, sum16(ph, 12, 0))) == 0xFFFF);
    take_frame(4, udp, len);
    frames[nframes++].dst4 = dst;
    heap_live--;
    free(blk);
    return 0;
}
uint32_t ip6_send(uint8_t *blk, uint32_t len, uint32_t proto, const uint8_t *dst)
{
    const uint8_t *udp = blk + NET_L4_OFF6;
    const uint8_t *src = ip6_global[0] ? ip6_global : ip6_ll;
    uint8_t ph[40] = {0};
    CHECK(proto == 17);
    memcpy(ph, src, 16);
    memcpy(ph + 16, dst, 16);
    ph[34] = len >> 8; ph[35] = len; ph[39] = 17;
    CHECK(fold(sum16(udp, len, sum16(ph, 40, 0))) == 0xFFFF);
    take_frame(6, udp, len);
    memcpy(frames[nframes++].dst6, dst, 16);
    heap_live--;
    free(blk);
    return 0;
}

/* One TCP connection double. */
#define TCP_ID 0x30007
static int tcp_refuse, tcp_open, tcp_connects, tcp_closes, tcp_close_flags;
static uint32_t tcp_state_val, tcp_peer_ip, tcp_peer_port;
static uint8_t tcp_sent[600];
static uint32_t tcp_sent_len, tcp_send_chunk;
static uint8_t tcp_rx[600];
static uint32_t tcp_rx_len, tcp_rx_pos, tcp_rx_avail;

int32_t net_tcp_connect(uint32_t ip, uint32_t port)
{
    tcp_connects++;
    if (tcp_refuse)
        return -2;
    CHECK(!tcp_open);
    tcp_open = 1;
    tcp_peer_ip = ip;
    tcp_peer_port = port;
    tcp_sent_len = 0;
    return TCP_ID;
}
uint32_t net_tcp_state(int32_t id)
{
    return id == TCP_ID && tcp_open ? tcp_state_val : 0;
}
int32_t net_tcp_send(int32_t id, const uint8_t *p, uint32_t n)
{
    CHECK(id == TCP_ID && tcp_open && tcp_state_val == NET_TCP_ESTABLISHED);
    if (n > tcp_send_chunk)
        n = tcp_send_chunk;
    CHECK(tcp_sent_len + n <= sizeof tcp_sent);
    memcpy(tcp_sent + tcp_sent_len, p, n);
    tcp_sent_len += n;
    return (int32_t)n;
}
int32_t net_tcp_read(int32_t id, uint8_t *p, uint32_t cap)
{
    uint32_t n = tcp_rx_avail - tcp_rx_pos;
    CHECK(id == TCP_ID && tcp_open);
    if (n > cap)
        n = cap;
    memcpy(p, tcp_rx + tcp_rx_pos, n);
    tcp_rx_pos += n;
    return (int32_t)n;
}
uint32_t net_tcp_close(int32_t id, uint32_t flags)
{
    CHECK(id == TCP_ID && tcp_open);
    tcp_open = 0;
    tcp_closes++;
    tcp_close_flags = (int)flags;
    return 0;
}

/* ---- DNS message construction ------------------------------------------- */
struct msg {
    uint8_t b[600];
    size_t n;
};
static void m_u8(struct msg *m, uint8_t v) { m->b[m->n++] = v; }
static void m_u16(struct msg *m, uint16_t v) { m_u8(m, v >> 8); m_u8(m, (uint8_t)v); }
static void m_u32(struct msg *m, uint32_t v) { m_u16(m, v >> 16); m_u16(m, (uint16_t)v); }
static void m_labels(struct msg *m, const char *dotted)
{
    while (*dotted) {
        const char *dot = strchr(dotted, '.');
        size_t n = dot ? (size_t)(dot - dotted) : strlen(dotted);
        m_u8(m, (uint8_t)n);
        memcpy(m->b + m->n, dotted, n);
        m->n += n;
        dotted += n + (dot != NULL);
    }
}
static void m_name(struct msg *m, const char *dotted) { m_labels(m, dotted); m_u8(m, 0); }
static void m_ptr(struct msg *m, uint16_t off) { m_u16(m, 0xC000 | off); }
static void m_hdr(struct msg *m, const uint8_t id[2], uint16_t flags, uint16_t qd, uint16_t an)
{
    m->n = 0;
    m_u8(m, id[0]);
    m_u8(m, id[1]);
    m_u16(m, flags);
    m_u16(m, qd);
    m_u16(m, an);
    m_u16(m, 0);
    m_u16(m, 0);
}
static void m_question(struct msg *m, const char *name, uint16_t qtype)
{
    m_name(m, name);
    m_u16(m, qtype);
    m_u16(m, 1);
}
/* Owner name already appended. */
static void m_rr(struct msg *m, uint16_t type, uint16_t class, const void *rdata, uint16_t rdlen)
{
    m_u16(m, type);
    m_u16(m, class);
    m_u32(m, 300);
    m_u16(m, rdlen);
    memcpy(m->b + m->n, rdata, rdlen);
    m->n += rdlen;
}

#define RESP 0x8180 /* QR, RD, RA, NOERROR */

static void deliver(const struct msg *m, uint16_t sport, uint16_t dport, int family)
{
    uint8_t udp[700];
    uint32_t len = (uint32_t)(8 + m->n);
    udp[0] = sport >> 8; udp[1] = (uint8_t)sport;
    udp[2] = dport >> 8; udp[3] = (uint8_t)dport;
    udp[4] = len >> 8; udp[5] = (uint8_t)len;
    udp[6] = udp[7] = 0;
    memcpy(udp + 8, m->b, m->n);
    dns_receive(udp, len, (uint32_t)family);
}
static void deliver4(const struct msg *m, uint32_t src, uint16_t sport, uint16_t dport)
{
    rx_ip_src = src;
    deliver(m, sport, dport, 4);
}

/* Fields of a captured query. */
static uint16_t f_port(const struct frame *f) { return (uint16_t)(f->udp[0] << 8 | f->udp[1]); }
static const uint8_t *f_id(const struct frame *f) { return f->udp + 8; }

static void check_query(const struct frame *f, const char *wire, size_t wire_len, uint16_t qtype)
{
    const uint8_t *d = f->udp + 8;
    CHECK(f->udp[2] == 0 && f->udp[3] == 53);
    CHECK(f_port(f) >= 49152);
    CHECK(f->len == 8 + 12 + wire_len + 4);
    CHECK(d[2] == 0x01 && d[3] == 0x00);                  /* RD */
    CHECK(d[4] == 0 && d[5] == 1);                        /* QDCOUNT 1 */
    CHECK(!d[6] && !d[7] && !d[8] && !d[9] && !d[10] && !d[11]);
    CHECK(memcmp(d + 12, wire, wire_len) == 0);
    CHECK(d[12 + wire_len] == qtype >> 8 && d[13 + wire_len] == (uint8_t)qtype);
    CHECK(d[14 + wire_len] == 0 && d[15 + wire_len] == 1);
}

static const uint32_t SERVER = IP4(10, 0, 2, 3);

static void reset(void)
{
    net_ip = IP4(10, 0, 2, 15);
    net_dns = SERVER;
    memset(ip6_dns, 0, 16);
    nframes = 0;
    rng_fail = 0;
    script_reset();
}
static void end_test(void)
{
    CHECK(heap_live == 0);
    CHECK(!tcp_open);
}

static int64_t start(const char *name, uint32_t qtype)
{
    return dns_query_start(name, strlen(name), qtype);
}

/* ---- tests -------------------------------------------------------------- */
static void test_no_resolver(void)
{
    ctx = "no resolver";
    reset();
    net_dns = 0;
    CHECK(start("example.com", DNS_QTYPE_A) == DNS_ENORESOLVER);
    CHECK(start("example.com", DNS_QTYPE_AAAA) == DNS_ENORESOLVER);
    dns_tick();
    CHECK(nframes == 0);
    end_test();
}

static void test_validation(void)
{
    char name[300];
    int64_t h;
    ctx = "validation";
    reset();
    CHECK(start("example.com", 15) == DNS_EINVAL);
    CHECK(dns_query_start(NULL, 3, DNS_QTYPE_A) == DNS_EINVAL);
    CHECK(start("", DNS_QTYPE_A) == DNS_EINVAL);
    CHECK(start(".", DNS_QTYPE_A) == DNS_EINVAL);
    CHECK(start("a..b", DNS_QTYPE_A) == DNS_EINVAL);
    CHECK(start(".a", DNS_QTYPE_A) == DNS_EINVAL);
    CHECK(start("a.b..", DNS_QTYPE_A) == DNS_EINVAL);
    CHECK(dns_query_start("a\0b", 3, DNS_QTYPE_A) == DNS_EINVAL);
    memset(name, 'x', 64);
    name[64] = 0;
    CHECK(start(name, DNS_QTYPE_A) == DNS_EINVAL);        /* 64-byte label */
    name[63] = 0;
    h = start(name, DNS_QTYPE_A);
    CHECK(h >= 0);
    CHECK(dns_query_release(h) == 0);
    /* 253 bytes of text = 255 wire bytes: the limit. */
    memset(name, 'y', 253);
    name[63] = name[127] = name[191] = '.';
    name[253] = 0;
    h = start(name, DNS_QTYPE_A);
    CHECK(h >= 0);
    CHECK(dns_query_release(h) == 0);
    name[253] = '.';
    name[254] = 0;                                         /* fully qualified */
    h = start(name, DNS_QTYPE_A);
    CHECK(h >= 0);
    CHECK(dns_query_release(h) == 0);
    name[253] = 'y';
    CHECK(start(name, DNS_QTYPE_A) == DNS_EINVAL);        /* 254 bytes */
    rng_fail = 1;
    CHECK(start("example.com", DNS_QTYPE_A) == DNS_ERNG);
    rng_fail = 0;
    dns_tick();
    CHECK(nframes == 0);
    end_test();
}

static void test_match(void)
{
    struct msg m;
    uint32_t addr = 0;
    uint8_t bad_id[2];
    uint16_t p1, p2, alias_off;
    const struct frame *f1, *f2;
    int64_t h1, h2;
    static const uint8_t a_rdata[4] = {93, 184, 216, 34};
    ctx = "two in flight, matching";
    reset();
    /* IPv4 is preferred; with an IPv6 resolver also known, only the address
       family tells a v6 datagram from the v4 server apart. */
    memcpy(ip6_dns, "\xfe\xc0\0\0\0\0\0\0\0\0\0\0\0\0\0\3", 16);
    h1 = start("Example.COM", DNS_QTYPE_A);
    h2 = start("tls.test.", DNS_QTYPE_A);
    CHECK(h1 >= 0 && h2 >= 0 && h1 != h2);
    CHECK(dns_query_poll(h1, &addr) == DNS_PENDING);
    dns_tick();
    CHECK(nframes == 2);
    f1 = &frames[0];
    f2 = &frames[1];
    CHECK(f1->family == 4 && f1->dst4 == SERVER && f2->dst4 == SERVER);
    check_query(f1, "\7Example\3COM", 13, DNS_QTYPE_A);
    check_query(f2, "\3tls\4test", 10, DNS_QTYPE_A);
    CHECK(memcmp(f_id(f1), f_id(f2), 2) != 0);
    p1 = f_port(f1);
    p2 = f_port(f2);
    CHECK(p1 != p2);
    dns_tick();
    CHECK(nframes == 2);                                   /* no early resend */

    /* Each of these differs from h1's query in one respect. */
    bad_id[0] = f_id(f1)[0] ^ 1;
    bad_id[1] = f_id(f1)[1];
    m_hdr(&m, bad_id, RESP, 1, 1);
    m_question(&m, "example.com", 1);
    m_ptr(&m, 12);
    m_rr(&m, 1, 1, a_rdata, 4);
    deliver4(&m, SERVER, 53, p1);                          /* ID */
    m_hdr(&m, f_id(f1), RESP, 1, 1);
    m_question(&m, "example.com", 1);
    m_ptr(&m, 12);
    m_rr(&m, 1, 1, a_rdata, 4);
    deliver4(&m, SERVER, 53, p2);                          /* port of h2 */
    deliver4(&m, SERVER, 53, (uint16_t)(p1 ^ 1));          /* port */
    deliver4(&m, SERVER, 5353, p1);                        /* source port */
    deliver4(&m, IP4(10, 0, 2, 4), 53, p1);                /* source address */
    memcpy(ip6_rx_src, "\xfe\xc0\0\0\0\0\0\0\0\0\0\0\0\0\0\3", 16);
    deliver(&m, 53, p1, 6);                                /* family */
    m_hdr(&m, f_id(f1), RESP, 1, 1);
    m_question(&m, "example.org", 1);
    m_ptr(&m, 12);
    m_rr(&m, 1, 1, a_rdata, 4);
    deliver4(&m, SERVER, 53, p1);                          /* question name */
    m_hdr(&m, f_id(f1), RESP, 1, 1);
    m_question(&m, "example.co", 1);
    m_ptr(&m, 12);
    m_rr(&m, 1, 1, a_rdata, 4);
    deliver4(&m, SERVER, 53, p1);                          /* shorter name */
    m_hdr(&m, f_id(f1), RESP, 1, 1);
    m_question(&m, "example.com", 28);
    m_ptr(&m, 12);
    m_rr(&m, 1, 1, a_rdata, 4);
    deliver4(&m, SERVER, 53, p1);                          /* qtype */
    m_hdr(&m, f_id(f1), 0x0100, 1, 1);
    m_question(&m, "example.com", 1);
    m_ptr(&m, 12);
    m_rr(&m, 1, 1, a_rdata, 4);
    deliver4(&m, SERVER, 53, p1);                          /* QR clear */
    m_hdr(&m, f_id(f1), RESP, 2, 1);
    m_question(&m, "example.com", 1);
    m_ptr(&m, 12);
    m_rr(&m, 1, 1, a_rdata, 4);
    deliver4(&m, SERVER, 53, p1);                          /* QDCOUNT */
    m_hdr(&m, f_id(f1), RESP, 1, 1);
    m_question(&m, "example.com", 1);
    m_ptr(&m, 12);
    m_rr(&m, 1, 1, a_rdata, 3);
    deliver4(&m, SERVER, 53, p1);                          /* short RDATA */
    m.n -= 1;
    deliver4(&m, SERVER, 53, p1);                          /* truncated RR */
    m_hdr(&m, f_id(f1), RESP, 1, 2);
    m_question(&m, "example.com", 1);
    m_ptr(&m, 12);
    m_rr(&m, 5, 1, "\5alias\xc0\x0c\0", 9);              /* CNAME + junk */
    m_name(&m, "alias.example.com");
    m_rr(&m, 1, 1, a_rdata, 4);
    deliver4(&m, SERVER, 53, p1);
    CHECK(dns_query_poll(h1, &addr) == DNS_PENDING);
    CHECK(dns_query_poll(h2, &addr) == DNS_PENDING);

    /* Accepted: question case differs; the answer follows a compressed
       CNAME chain, after an unrelated A record and a CH-class record. */
    m_hdr(&m, f_id(f1), RESP, 1, 4);
    m_question(&m, "eXAMPLE.com", 1);
    m_name(&m, "other.test");
    m_rr(&m, 1, 1, "\1\2\3\4", 4);
    m_ptr(&m, 12);
    m_rr(&m, 1, 3, "\5\6\7\10", 4);
    m_ptr(&m, 12);
    m_u16(&m, 5);
    m_u16(&m, 1);
    m_u32(&m, 300);
    m_u16(&m, 8);
    alias_off = (uint16_t)m.n;
    m_labels(&m, "alias");
    m_ptr(&m, 12 + 8);                                     /* "com" */
    m_ptr(&m, alias_off);
    m_rr(&m, 1, 1, a_rdata, 4);
    deliver4(&m, SERVER, 53, p1);
    CHECK(dns_query_poll(h1, &addr) == DNS_DONE);
    CHECK(addr == IP4(93, 184, 216, 34));
    CHECK(dns_query_poll(h2, &addr) == DNS_PENDING);

    m_hdr(&m, f_id(f2), 0x8183, 1, 0);                     /* NXDOMAIN */
    m_question(&m, "tls.test", 1);
    deliver4(&m, SERVER, 53, p2);
    CHECK(dns_query_poll(h2, &addr) == DNS_ENXDOMAIN);
    CHECK(dns_query_poll(h2, &addr) == DNS_ENXDOMAIN);    /* stable */

    CHECK(dns_query_release(h1) == 0);
    CHECK(dns_query_release(h2) == 0);
    CHECK(dns_query_release(h1) == DNS_EBADHANDLE);
    CHECK(dns_query_poll(h2, &addr) == DNS_EBADHANDLE);
    CHECK(dns_query_poll(-1, &addr) == DNS_EBADHANDLE);
    dns_tick();
    CHECK(nframes == 2);
    end_test();
}

static void test_unique_draws(void)
{
    uint16_t id1, port1, id2;
    int64_t h1, h2, h3;
    ctx = "unique draws";
    reset();
    h1 = start("a.test", DNS_QTYPE_A);
    CHECK(h1 >= 0);
    dns_tick();
    CHECK(nframes == 1);
    memcpy(&id1, f_id(&frames[0]), 2);
    port1 = f_port(&frames[0]);
    /* First draw repeats h1's ID, second its port: both are redrawn. */
    script_draw(id1, (uint16_t)(port1 == 50000 ? 50001 : 50000));
    script_draw((uint16_t)(id1 ^ 0x5555), port1);
    script_draw((uint16_t)(id1 ^ 0x00FF), (uint16_t)(port1 == 60000 ? 60001 : 60000));
    h2 = start("b.test", DNS_QTYPE_A);
    CHECK(h2 >= 0);
    CHECK(rng_script_pos == 12);
    dns_tick();
    CHECK(nframes == 2);
    memcpy(&id2, f_id(&frames[1]), 2);
    CHECK(id2 == (uint16_t)(id1 ^ 0x00FF));
    CHECK(f_port(&frames[1]) == (port1 == 60000 ? 60001 : 60000));
    /* Eight colliding draws in a row: DNS_EBUSY, nothing started. */
    script_reset();
    for (int i = 0; i < 8; i++)
        script_draw(id1, (uint16_t)(50000 + i));
    h3 = start("c.test", DNS_QTYPE_A);
    CHECK(h3 == DNS_EBUSY);
    dns_tick();
    CHECK(nframes == 2);
    CHECK(dns_query_release(h1) == 0);
    CHECK(dns_query_release(h2) == 0);
    end_test();
}

static void test_malformed(void)
{
    struct msg m;
    uint32_t addr;
    uint16_t port;
    int64_t h;
    ctx = "compression";
    reset();
    h = start("loop.test", DNS_QTYPE_A);
    dns_tick();
    port = f_port(&frames[0]);
    /* Answer owner pointing at itself. */
    m_hdr(&m, f_id(&frames[0]), RESP, 1, 1);
    m_question(&m, "loop.test", 1);
    m_ptr(&m, (uint16_t)m.n);
    m_rr(&m, 1, 1, "\1\2\3\4", 4);
    deliver4(&m, SERVER, 53, port);
    /* Owner pointing forward, into its own RDATA. */
    m_hdr(&m, f_id(&frames[0]), RESP, 1, 1);
    m_question(&m, "loop.test", 1);
    m_ptr(&m, (uint16_t)(m.n + 12));
    m_rr(&m, 1, 1, "\0\0\0\0", 4);
    deliver4(&m, SERVER, 53, port);
    /* A cycle: the RDATA of a record for another name holds "x" -> "y" ->
       "x"; the next owner enters it at "y", so the walk goes y, x, then
       back up to y, which is not below every offset visited. */
    m_hdr(&m, f_id(&frames[0]), RESP, 1, 2);
    m_question(&m, "loop.test", 1);
    m_name(&m, "pad.test");
    {
        uint16_t a = (uint16_t)(m.n + 10);
        uint8_t gadget[8] = {1, 'x', 0xC0, 0, 1, 'y', 0xC0, 0};
        gadget[3] = (uint8_t)(a + 4);
        gadget[7] = (uint8_t)a;
        m_rr(&m, 99, 1, gadget, 8);
        m_ptr(&m, (uint16_t)(a + 4));
    }
    m_rr(&m, 1, 1, "\1\2\3\4", 4);
    deliver4(&m, SERVER, 53, port);
    /* Reserved label type 0x40. */
    m_hdr(&m, f_id(&frames[0]), RESP, 1, 1);
    m_question(&m, "loop.test", 1);
    m_u8(&m, 0x41);
    m_u8(&m, 'x');
    m_u8(&m, 0);
    m_rr(&m, 1, 1, "\1\2\3\4", 4);
    deliver4(&m, SERVER, 53, port);
    CHECK(dns_query_poll(h, &addr) == DNS_PENDING);
    /* NOERROR with only a record for another name: NODATA. */
    m_hdr(&m, f_id(&frames[0]), RESP, 1, 1);
    m_question(&m, "loop.test", 1);
    m_name(&m, "elsewhere.test");
    m_rr(&m, 1, 1, "\1\2\3\4", 4);
    deliver4(&m, SERVER, 53, port);
    CHECK(dns_query_poll(h, &addr) == DNS_ENODATA);
    CHECK(dns_query_release(h) == 0);

    h = start("fail.test", DNS_QTYPE_A);
    dns_tick();
    m_hdr(&m, f_id(&frames[1]), 0x8182, 1, 0);             /* SERVFAIL */
    m_question(&m, "fail.test", 1);
    deliver4(&m, SERVER, 53, f_port(&frames[1]));
    CHECK(dns_query_poll(h, &addr) == DNS_ESERVER);
    CHECK(dns_query_release(h) == 0);

    /* Pointer chains: each pointer targets the one before it, so all are
       backward; the expansion stops at 128 pointers per name. */
    h = start("hops.test", DNS_QTYPE_A);
    dns_tick();
    for (int n = 128; n >= 127; n--) {
        uint8_t chain[256];
        uint16_t a;
        m_hdr(&m, f_id(&frames[2]), RESP, 1, 2);
        m_question(&m, "hops.test", 1);
        m_name(&m, "pad.test");
        a = (uint16_t)(m.n + 10);
        chain[0] = 0xC0;
        chain[1] = 12;
        for (int i = 1; i < n; i++) {
            chain[2 * i] = (uint8_t)(0xC0 | (a + 2 * (i - 1)) >> 8);
            chain[2 * i + 1] = (uint8_t)(a + 2 * (i - 1));
        }
        m_rr(&m, 99, 1, chain, (uint16_t)(2 * n));
        m_ptr(&m, (uint16_t)(a + 2 * (n - 1)));            /* n + 1 pointers */
        m_rr(&m, 1, 1, "\1\2\3\4", 4);
        deliver4(&m, SERVER, 53, f_port(&frames[2]));
        CHECK(dns_query_poll(h, &addr) == (n == 128 ? DNS_PENDING : DNS_DONE));
    }
    CHECK(addr == IP4(1, 2, 3, 4));
    CHECK(dns_query_release(h) == 0);
    end_test();
}

static void test_retransmit(void)
{
    uint32_t addr;
    uint64_t t0;
    int64_t h;
    ctx = "retransmit";
    reset();
    h = start("slow.test", DNS_QTYPE_A);
    t0 = now_ns;
    dns_tick();
    CHECK(nframes == 1);
    static const uint64_t sends[] = {1 * SEC, 3 * SEC, 7 * SEC};
    for (int i = 0; i < 3; i++) {
        now_ns = t0 + sends[i] - 1;
        dns_tick();
        CHECK(nframes == i + 1);
        now_ns = t0 + sends[i];
        dns_tick();
        CHECK(nframes == i + 2);
        CHECK(memcmp(f_id(&frames[i + 1]), f_id(&frames[0]), 2) == 0);
        CHECK(f_port(&frames[i + 1]) == f_port(&frames[0]));
    }
    now_ns = t0 + 15 * SEC - 1;
    dns_tick();
    CHECK(dns_query_poll(h, &addr) == DNS_PENDING);
    now_ns = t0 + 15 * SEC;
    dns_tick();
    CHECK(nframes == 4);
    CHECK(dns_query_poll(h, &addr) == DNS_ETIMEDOUT);
    CHECK(dns_query_release(h) == 0);

    /* With net_poll gated the timers never run; the lifetime still ends
       the query for a caller that polls. */
    h = start("gated.test", DNS_QTYPE_A);
    t0 = now_ns;
    now_ns = t0 + 20 * SEC - 1;
    CHECK(dns_query_poll(h, &addr) == DNS_PENDING);
    now_ns = t0 + 20 * SEC;
    CHECK(dns_query_poll(h, &addr) == DNS_ETIMEDOUT);
    CHECK(dns_query_release(h) == 0);
    end_test();
}

static void test_capacity(void)
{
    int64_t h[DNS_MAX_QUERIES + 1];
    char name[16];
    ctx = "capacity";
    reset();
    for (int i = 0; i < DNS_MAX_QUERIES; i++) {
        snprintf(name, sizeof name, "q%d.test", i);
        h[i] = start(name, DNS_QTYPE_A);
        CHECK(h[i] >= 0);
    }
    CHECK(start("extra.test", DNS_QTYPE_A) == DNS_EBUSY);
    dns_tick();
    CHECK(nframes == DNS_MAX_QUERIES);
    for (int i = 0; i < DNS_MAX_QUERIES; i++)
        for (int j = 0; j < i; j++) {
            CHECK(memcmp(f_id(&frames[i]), f_id(&frames[j]), 2) != 0);
            CHECK(f_port(&frames[i]) != f_port(&frames[j]));
        }
    CHECK(dns_query_release(h[5]) == 0);
    h[DNS_MAX_QUERIES] = start("extra.test", DNS_QTYPE_A);
    CHECK(h[DNS_MAX_QUERIES] >= 0);
    CHECK(h[DNS_MAX_QUERIES] != h[5]);                     /* new generation */
    CHECK(dns_query_poll(h[5], NULL) == DNS_EBADHANDLE);
    for (int i = 0; i <= DNS_MAX_QUERIES; i++)
        if (i != 5)
            CHECK(dns_query_release(h[i]) == 0);
    end_test();
}

/* Deliver a TC answer to the query in frames[idx]. */
static void truncate_reply(int idx, const char *name, uint16_t qtype, int family)
{
    struct msg m;
    m_hdr(&m, f_id(&frames[idx]), RESP | 0x0200, 1, 0);
    m_question(&m, name, qtype);
    if (family == 4)
        deliver4(&m, SERVER, 53, f_port(&frames[idx]));
    else
        deliver(&m, 53, f_port(&frames[idx]), 6);
}

static void test_tcp(void)
{
    struct msg m;
    uint32_t addr;
    int64_t h;
    ctx = "tcp fallback";
    reset();
    h = start("big.test", DNS_QTYPE_A);
    dns_tick();
    truncate_reply(0, "big.test", 1, 4);
    CHECK(dns_query_poll(h, &addr) == DNS_PENDING);
    truncate_reply(0, "big.test", 1, 4);                    /* now ignored */
    tcp_state_val = NET_TCP_SYN_SENT;
    tcp_refuse = 1;
    dns_tick();                                             /* admission fails */
    CHECK(tcp_connects == 1 && !tcp_open);
    tcp_refuse = 0;
    dns_tick();
    CHECK(tcp_connects == 2 && tcp_open);
    CHECK(tcp_peer_ip == SERVER && tcp_peer_port == 53);
    dns_tick();
    CHECK(tcp_sent_len == 0);
    tcp_state_val = NET_TCP_ESTABLISHED;
    tcp_send_chunk = 7;                                     /* partial sends */
    for (int i = 0; i < 8; i++)
        dns_tick();
    CHECK(tcp_sent_len == 2 + frames[0].len - 8);
    CHECK(tcp_sent[0] == 0 && tcp_sent[1] == frames[0].len - 8);
    CHECK(memcmp(tcp_sent + 2, frames[0].udp + 8, frames[0].len - 8) == 0);
    CHECK(nframes == 1);

    m_hdr(&m, f_id(&frames[0]), RESP, 1, 1);
    m_question(&m, "big.test", 1);
    m_ptr(&m, 12);
    m_rr(&m, 1, 1, "\xC0\x00\x02\x01", 4);
    tcp_rx[0] = (uint8_t)(m.n >> 8);
    tcp_rx[1] = (uint8_t)m.n;
    memcpy(tcp_rx + 2, m.b, m.n);
    tcp_rx_len = (uint32_t)(m.n + 2);
    tcp_rx_pos = 0;
    tcp_rx_avail = 1;                                       /* split prefix */
    dns_tick();
    CHECK(dns_query_poll(h, &addr) == DNS_PENDING);
    tcp_rx_avail = 9;
    dns_tick();
    CHECK(dns_query_poll(h, &addr) == DNS_PENDING);
    CHECK(heap_live == 1);                                  /* answer block */
    tcp_rx_avail = tcp_rx_len;
    dns_tick();
    CHECK(dns_query_poll(h, &addr) == DNS_DONE);
    CHECK(addr == IP4(192, 0, 2, 1));
    CHECK(tcp_closes == 1 && tcp_close_flags == NET_TCP_CLOSE_ABORT);
    CHECK(heap_live == 0);
    CHECK(dns_query_release(h) == 0);

    /* The connection drops before the answer. */
    h = start("drop.test", DNS_QTYPE_A);
    dns_tick();
    truncate_reply(1, "drop.test", 1, 4);
    dns_tick();
    CHECK(tcp_open);
    tcp_state_val = 0;
    dns_tick();
    CHECK(dns_query_poll(h, &addr) == DNS_ETCP);
    CHECK(!tcp_open && tcp_closes == 2);
    CHECK(dns_query_release(h) == 0);

    /* An answer for another ID over TCP fails the query. */
    h = start("wrong.test", DNS_QTYPE_A);
    dns_tick();
    truncate_reply(2, "wrong.test", 1, 4);
    tcp_state_val = NET_TCP_ESTABLISHED;
    tcp_send_chunk = 512;
    dns_tick();                                             /* connect */
    dns_tick();                                             /* send */
    m_hdr(&m, (const uint8_t *)"\0\0", RESP, 1, 1);
    m.b[0] = f_id(&frames[2])[0] ^ 0x80;
    m.b[1] = f_id(&frames[2])[1];
    m_question(&m, "wrong.test", 1);
    m_ptr(&m, 12);
    m_rr(&m, 1, 1, "\1\2\3\4", 4);
    tcp_rx[0] = 0;
    tcp_rx[1] = (uint8_t)m.n;
    memcpy(tcp_rx + 2, m.b, m.n);
    tcp_rx_pos = 0;
    tcp_rx_len = tcp_rx_avail = (uint32_t)(m.n + 2);
    dns_tick();
    CHECK(dns_query_poll(h, &addr) == DNS_ETCP);
    CHECK(heap_live == 0 && !tcp_open);
    CHECK(dns_query_release(h) == 0);

    /* No answer within the TCP deadline; release while connected. */
    h = start("quiet.test", DNS_QTYPE_A);
    dns_tick();
    truncate_reply(3, "quiet.test", 1, 4);
    tcp_rx_pos = tcp_rx_avail = 0;
    dns_tick();
    dns_tick();
    CHECK(tcp_open);
    now_ns += 5 * SEC;
    dns_tick();
    CHECK(dns_query_poll(h, &addr) == DNS_ETIMEDOUT);
    CHECK(!tcp_open);
    CHECK(dns_query_release(h) == 0);
    h = start("cancel.test", DNS_QTYPE_A);
    dns_tick();
    truncate_reply(4, "cancel.test", 1, 4);
    dns_tick();
    CHECK(tcp_open);
    CHECK(dns_query_release(h) == 0);
    CHECK(!tcp_open);
    end_test();
}

static void test_ipv6(void)
{
    static const uint8_t server6[16] = {0xfe, 0xc0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3};
    static const uint8_t aaaa[16] = {0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x42};
    struct msg m;
    uint8_t out[16];
    int64_t h;
    ctx = "ipv6";
    reset();
    net_dns = 0;
    memcpy(ip6_dns, server6, 16);
    memcpy(ip6_global, "\xfe\xc0\0\0\0\0\0\0\x50\x54\0\xff\xfe\x12\x34\x56", 16);
    h = start("v6.test", DNS_QTYPE_AAAA);
    CHECK(h >= 0);
    dns_tick();
    CHECK(nframes == 1 && frames[0].family == 6);
    CHECK(memcmp(frames[0].dst6, server6, 16) == 0);
    check_query(&frames[0], "\2v6\4test", 9, DNS_QTYPE_AAAA);
    m_hdr(&m, f_id(&frames[0]), RESP, 1, 1);
    m_question(&m, "v6.test", 28);
    m_ptr(&m, 12);
    m_rr(&m, 28, 1, aaaa, 16);
    memcpy(ip6_rx_src, server6, 16);
    ip6_rx_src[15] = 4;
    deliver(&m, 53, f_port(&frames[0]), 6);                 /* source */
    ip6_rx_src[15] = 3;
    rx_ip_src = SERVER;
    deliver(&m, 53, f_port(&frames[0]), 4);                 /* family */
    CHECK(dns_query_poll(h, out) == DNS_PENDING);
    deliver(&m, 53, f_port(&frames[0]), 6);
    CHECK(dns_query_poll(h, out) == DNS_DONE);
    CHECK(memcmp(out, aaaa, 16) == 0);
    CHECK(dns_query_release(h) == 0);

    h = start("big6.test", DNS_QTYPE_A);
    dns_tick();
    truncate_reply(1, "big6.test", 1, 6);
    CHECK(dns_query_poll(h, out) == DNS_ETRUNC);
    CHECK(tcp_connects == 0);
    CHECK(dns_query_release(h) == 0);
    memset(ip6_global, 0, 16);
    end_test();
}

int main(void)
{
    test_no_resolver();
    test_validation();
    test_match();
    test_unique_draws();
    test_malformed();
    test_retransmit();
    test_capacity();
    test_ipv6();
    test_tcp();
    printf("dns_test: ok\n");
    return 0;
}
