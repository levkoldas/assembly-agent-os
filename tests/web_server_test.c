// web_server_test.c - host test of system/web_server.asm over a fake of the
// runtime/net/tcp borrowed-span API.
//
// Checks: web_server_init encodes every static body once (4 gzip + 4 Brotli
// encoder calls); two consecutive GETs of / with Accept-Encoding: gzip run
// no encoder and return a gzip body that decodes to the index page; a
// request that straddles the receive-ring wrap (peek reports more readable
// bytes than the contiguous span) is staged and answered; HEAD keeps
// Content-Length and sends no body; a ranged GET answers 206 with the
// identity slice; echo moves bytes span to span.
//
// The encoders are wrapped with ld --wrap, so web_server.o's calls are
// counted while the real lib/compression code runs.

#define _POSIX_C_SOURCE 200809L
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define FAIL(...) do { fprintf(stderr, "web_server_test: " __VA_ARGS__); fputc('\n', stderr); exit(1); } while (0)

int web_server_init(void);
void web_server_poll(void);
int __real_gzip_compress(const void *, uint64_t, void *, uint64_t, uint64_t *, void *);
int __real_brotli_encode(const void *, uint64_t, void *, uint64_t, uint64_t *, void *);
int gzip_decompress(const void *, uint64_t, void *, uint64_t, uint64_t *, void *);

enum { DEFLATE_DECODE_WORKSPACE = 11840 };   // lib/compression/deflate.inc

static int gzip_calls, brotli_calls;

int __wrap_gzip_compress(const void *s, uint64_t n, void *d, uint64_t c, uint64_t *o, void *w)
{
    gzip_calls++;
    return __real_gzip_compress(s, n, d, c, o, w);
}

int __wrap_brotli_encode(const void *s, uint64_t n, void *d, uint64_t c, uint64_t *o, void *w)
{
    brotli_calls++;
    return __real_brotli_encode(s, n, d, c, o, w);
}

// ---- runtime fakes --------------------------------------------------------
void serial_print(const char *s) { (void)s; }
void *slab_alloc(void *cache) { (void)cache; return calloc(1, 64); }
void slab_free(void *cache, void *p) { (void)cache; free(p); }
void *tlsf_alloc(uint64_t n) { void *p = NULL; return posix_memalign(&p, 16, n) ? NULL : p; }
void tlsf_free(void *p) { free(p); }
int rtc_wall_ns(uint64_t *out) { *out = 1700000000ull * 1000000000ull; return 0; }

// ---- TCP fake: one connection at a time ------------------------------------
enum { ESTABLISHED = 2, CLOSE_WAIT = 5, FREE = 0 };
#define RING 64
static int listening[2], pend_port, pend_id = -1;
static int conn_id, conn_state, closed;
static uint8_t rx[RING];                  // receive ring
static uint32_t rx_head, rx_len;
static uint8_t out[65536];                // everything committed / sent
static uint32_t out_len;
static uint8_t span[32768];               // send-ring span
static uint32_t span_cap = sizeof span;

int net_tcp_listen(int port) { if (port == 7) listening[0] = 1; if (port == 80) listening[1] = 1; return 0; }
int net_tcp_accept(int port)
{
    if (pend_id >= 0 && port == pend_port) { int id = pend_id; pend_id = -1; return id; }
    return -1;
}
// The lock contract (runtime/net/tcp.inc): span calls under net_tcp_lock,
// self-locking calls (state, send, close) outside it.
static int locked;
#define NEED_LOCK(what) do { if (!locked) FAIL("%s without the connection lock", what); } while (0)
#define NEED_UNLOCKED(what) do { if (locked) FAIL("%s under the connection lock", what); } while (0)
uint64_t net_tcp_lock(int id)
{
    (void)id;
    if (locked) FAIL("connection lock taken twice");
    locked = 1;
    return 0x246;
}
void net_tcp_unlock(int id, uint64_t token)
{
    (void)id;
    if (!locked || token != 0x246) FAIL("unlock without the lock or with a foreign token");
    locked = 0;
}
int net_tcp_state(int id) { NEED_UNLOCKED("state"); return id == conn_id && !closed ? conn_state : FREE; }
int net_tcp_close(int id, int how) { NEED_UNLOCKED("close"); (void)how; if (id == conn_id) closed = 1; return 0; }

struct span3 { uint8_t *p; uint64_t lens; };   // edx = contiguous, ecx = total
struct span3 fake_peek(int id)
{
    struct span3 r = {0, 0};
    NEED_LOCK("peek");
    if (id != conn_id || !rx_len) return r;
    uint32_t c = RING - rx_head;
    if (c > rx_len) c = rx_len;
    r.p = rx + rx_head;
    r.lens = c | (uint64_t)rx_len << 32;
    return r;
}
__asm__(".text\n.globl net_tcp_peek\nnet_tcp_peek:\n"
        "sub $8, %rsp\ncall fake_peek\nadd $8, %rsp\n"
        "mov %rdx, %rcx\nshr $32, %rcx\nmov %edx, %edx\nret\n");

int net_tcp_consume(int id, uint32_t n)
{
    NEED_LOCK("consume");
    if (id != conn_id || n > rx_len) FAIL("consume %u of %u", n, rx_len);
    rx_head = (rx_head + n) % RING;
    rx_len -= n;
    return 0;
}

struct span2 { uint8_t *p; int64_t len; };
struct span2 net_tcp_reserve(int id)
{
    struct span2 r = {0, -1};
    NEED_LOCK("reserve");
    if (id != conn_id || closed) return r;
    r.p = span;
    r.len = span_cap;
    return r;
}
int net_tcp_commit(int id, uint32_t n)
{
    NEED_LOCK("commit");
    if (id != conn_id || n > span_cap) FAIL("commit %u", n);
    memcpy(out + out_len, span, n);
    out_len += n;
    return 0;
}
int net_tcp_send(int id, const uint8_t *p, uint32_t n)
{
    NEED_UNLOCKED("send");
    if (id != conn_id || closed) return -1;
    memcpy(out + out_len, p, n);
    out_len += n;
    return (int)n;
}

static void poll_released(void)
{
    web_server_poll();
    if (locked) FAIL("web_server_poll returned holding a connection lock");
}

static void push_rx(const char *s, uint32_t n)
{
    for (uint32_t i = 0; i < n; i++) rx[(rx_head + rx_len + i) % RING] = (uint8_t)s[i];
    rx_len += n;
}

static void open_conn(int port, int id, uint32_t head)
{
    pend_port = port;
    pend_id = id;
    conn_id = id;
    conn_state = ESTABLISHED;
    closed = 0;
    rx_head = head;
    rx_len = 0;
    out_len = 0;
}

static const char *find(const char *hay, uint32_t n, const char *needle)
{
    size_t k = strlen(needle);
    for (uint32_t i = 0; i + k <= n; i++)
        if (!memcmp(hay + i, needle, k)) return hay + i;
    return NULL;
}

// Returns the body offset in out after validating the status line.
static uint32_t response(const char *status)
{
    out[out_len] = 0;
    if (out_len < 12 || memcmp(out, "HTTP/1.1 ", 9) || memcmp(out + 9, status, strlen(status)))
        FAIL("status: %.*s", (int)(out_len < 40 ? out_len : 40), out);
    const char *end = find((const char *)out, out_len, "\r\n\r\n");
    if (!end) FAIL("no header end");
    return (uint32_t)(end + 4 - (const char *)out);
}

static uint64_t clen(void)
{
    const char *c = find((const char *)out, out_len, "Content-Length: ");
    if (!c) FAIL("no Content-Length");
    return strtoull(c + 16, NULL, 10);
}

static const char get_gzip[] = "GET / HTTP/1.1\r\nHost: t\r\nAccept-Encoding: gzip\r\n\r\n";

static void get_index_gzip(int id)
{
    open_conn(80, id, 0);
    span_cap = sizeof span;
    poll_released();                       // accept, nothing readable yet
    if (out_len || closed) FAIL("answered an empty request");
    push_rx(get_gzip, sizeof get_gzip - 1);
    poll_released();
    if (!closed) FAIL("not closed after response");
    uint32_t body = response("200 OK");
    if (!find((const char *)out, body, "Content-Encoding: gzip\r\n")) FAIL("no gzip coding");
    if (clen() != out_len - body) FAIL("length mismatch");
    static uint8_t plain[8192], inflate_work[DEFLATE_DECODE_WORKSPACE];
    uint64_t n = 0;
    if (gzip_decompress(out + body, out_len - body, plain, sizeof plain, &n, inflate_work))
        FAIL("gzip body invalid");
    if (n < 15 || memcmp(plain, "<!doctype html>", 15)) FAIL("decoded body is not the index");
    if (rx_len) FAIL("request bytes left unconsumed");
}

int main(void)
{
    if (web_server_init()) FAIL("init");
    if (!listening[0] || !listening[1]) FAIL("listeners");
    if (gzip_calls != 4 || brotli_calls != 4) FAIL("init encoded %d gzip, %d br", gzip_calls, brotli_calls);
    gzip_calls = brotli_calls = 0;

    get_index_gzip(0x10001);
    get_index_gzip(0x10002);
    if (gzip_calls || brotli_calls) FAIL("serving ran the encoder %d+%d times", gzip_calls, brotli_calls);

    // A request straddling the ring wrap, arriving in two pieces.
    static const char req[] = "GET /status HTTP/1.1\r\nHost: t\r\n\r\n";
    open_conn(80, 0x10003, RING - 10);
    push_rx(req, 20);
    poll_released();
    if (out_len) FAIL("answered a partial request");
    push_rx(req + 20, sizeof req - 1 - 20);
    poll_released();
    uint32_t body = response("200 OK");
    if (out_len - body != 3 || memcmp(out + body, "ok\n", 3)) FAIL("status body");
    if (rx_len) FAIL("staged request left bytes");

    // HEAD: representation length, no body.
    static const char head[] = "HEAD / HTTP/1.1\r\nHost: t\r\n\r\n";
    open_conn(80, 0x10004, 0);
    push_rx(head, sizeof head - 1);
    poll_released();
    body = response("200 OK");
    if (out_len != body || clen() == 0) FAIL("HEAD");

    // Range: identity slice.
    static const char range[] = "GET /status HTTP/1.1\r\nHost: t\r\nRange: bytes=1-1\r\n\r\n";
    open_conn(80, 0x10005, 0);
    push_rx(range, sizeof range - 1);
    poll_released();
    body = response("206 Partial Content");
    if (out_len - body != 1 || out[body] != 'k') FAIL("range");

    // Echo: bytes wrap the ring and come back in order; FIN closes.
    open_conn(7, 0x10006, RING - 3);
    poll_released();
    push_rx("echo me", 7);
    poll_released();
    if (out_len != 7 || memcmp(out, "echo me", 7) || rx_len) FAIL("echo");
    conn_state = CLOSE_WAIT;
    poll_released();
    if (!closed) FAIL("echo close");

    if (gzip_calls || brotli_calls) FAIL("encoder ran while serving");
    return 0;
}
