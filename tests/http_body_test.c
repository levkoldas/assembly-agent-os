// http_body_test.c - lib/web/http_body.asm, the single HTTP content decoder.
//
// Covers: identity as a borrowed span (no copy, no capacity); gzip, x-gzip
// and Brotli bodies; chunked framing alone; chunked+gzip inflated from chunk
// spans and chunked+Brotli decoded from chunk spans, each for every chunking
// of the coded stream from 1-byte to whole-stream chunks, with chunk
// extensions and trailer fields; malformed framing (bad CRLF, missing last chunk, bytes after the
// body, oversize chunk, bare LF) and malformed gzip; unsupported coding;
// output overflow; empty bodies.  Also round-trip cases (identity/gzip/
// Brotli, empty inputs, malformed Brotli, misaligned Brotli workspace,
// gzip workspace bounds)
// through http_body_decode, and the Brotli error classes (overflow on
// copies, dictionary words and stored bytes; malformed distances and
// commands past MLEN; truncation).

#include <stdint.h>
#include <stdio.h>
#include <string.h>

enum { HTTP_OK = 0, HTTP_EMALFORMED = 1, HTTP_EINVAL = 4, HTTP_EOVERFLOW = 5,
       HTTP_ECODING = 6 };
enum { HDR = 32, INFO_COUNT = 12, INFO_BODY = 16 };
enum { DEFLATE_DECODE_WORKSPACE = 11840 };   // lib/compression/deflate.inc

struct body_rec {
    const void *headers;
    uint64_t count;
    const uint8_t *data;
    uint64_t len;
    uint8_t *dst;
    uint64_t cap;
    const uint8_t *out_ptr;
    uint64_t out_len;
    uint8_t *work;
    uint64_t work_cap;
};
_Static_assert(sizeof(struct body_rec) == 80, "HTTP_BODY_SIZE");

uint32_t http_response_parse(const void *buf, uint64_t len, void *headers, uint64_t max, void *info);
uint32_t http_body_decode(struct body_rec *r);
uint32_t gzip_compress(const void *, uint64_t, void *, uint64_t, uint64_t *, void *);
uint32_t brotli_encode(const void *, uint64_t, void *, uint64_t, uint64_t *, void *);
uint32_t brotli_encode_store(const void *, uint64_t, void *, uint64_t, uint64_t *);

static int failures;
#define CHECK(c, what) do { if (!(c)) { fprintf(stderr, "http_body_test: %s (line %d)\n", what, __LINE__); failures++; } } while (0)

static uint8_t headers[16 * HDR];
static uint8_t info[32];
static _Alignas(16) uint8_t gz_work[1 << 20];
static _Alignas(16) uint8_t br_work[1 << 22];
static uint8_t out[1 << 16], framed[1 << 18], coded[1 << 16];

static struct body_rec rec(const char *head, const uint8_t *data, uint64_t len)
{
    size_t hl = strlen(head);
    struct body_rec r;
    memset(&r, 0, sizeof r);
    if (http_response_parse(head, hl, headers, 16, info) != HTTP_OK) {
        CHECK(0, "head parse");
        return r;
    }
    r.headers = headers;
    r.count = *(uint32_t *)(info + INFO_COUNT);
    r.data = data;
    r.len = len;
    r.dst = out;
    r.cap = sizeof out;
    r.out_len = 0xdead;
    r.work = br_work;
    r.work_cap = sizeof br_work;
    return r;
}

static const char H_ID[] = "HTTP/1.1 200 OK\r\n\r\n";
static const char H_GZ[] = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n\r\n";
static const char H_XGZ[] = "HTTP/1.1 200 OK\r\nContent-Encoding: x-gzip\r\n\r\n";
static const char H_BR[] = "HTTP/1.1 200 OK\r\nContent-Encoding: br\r\n\r\n";
static const char H_CH[] = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n";
static const char H_CHGZ[] = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Encoding: gzip\r\n\r\n";
static const char H_CHBR[] = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Encoding: br\r\n\r\n";
static const char H_BAD[] = "HTTP/1.1 200 OK\r\nContent-Encoding: compress\r\n\r\n";

// Frame src as chunks of size step (last smaller); ext adds an extension to
// each size line, trailer adds a trailer field.
static uint64_t frame(const uint8_t *src, uint64_t n, uint64_t step, int ext, int trailer)
{
    uint64_t o = 0;
    for (uint64_t i = 0; i < n; i += step) {
        uint64_t c = n - i < step ? n - i : step;
        o += (uint64_t)sprintf((char *)framed + o, "%llX%s\r\n", (unsigned long long)c, ext ? ";name=val" : "");
        memcpy(framed + o, src + i, c);
        o += c;
        framed[o++] = '\r';
        framed[o++] = '\n';
    }
    o += (uint64_t)sprintf((char *)framed + o, "0\r\n%s\r\n", trailer ? "X-Trailer: t\r\n" : "");
    return o;
}

static void expect(struct body_rec *r, uint32_t want, const uint8_t *plain, uint64_t n, const char *what)
{
    uint32_t st = http_body_decode(r);
    if (st != want) {
        fprintf(stderr, "http_body_test: %s: status %u want %u\n", what, st, want);
        failures++;
        return;
    }
    if (want != HTTP_OK) return;
    CHECK(r->out_len == n, what);
    CHECK(r->out_len != n || !memcmp(r->out_ptr, plain, n), what);
}

// Hand-built Brotli streams (one-symbol prefix codes; the reference decoder
// agrees on each), see tests/brotli_decode_test.asm.
static const uint8_t br_copy[] = {0xe2, 0x00, 0x00, 0x00, 0x44, 0x58, 0x88, 0x10, 0x00};      // "aaaa" + copy 4
static const uint8_t br_copy_long[] = {0xc2, 0x00, 0x00, 0x00, 0x44, 0x58, 0x88, 0x10, 0x00}; // copy past MLEN
static const uint8_t br_word[] = {0x62, 0x00, 0x00, 0x00, 0x44, 0x58, 0x08, 0x10, 0x00};      // dictionary "left"
static const uint8_t br_word_long[] = {0x42, 0x00, 0x00, 0x00, 0x44, 0x58, 0x08, 0x10, 0x00}; // word past MLEN
static const uint8_t br_bad_dist[] = {0x42, 0x00, 0x00, 0x00, 0x44, 0x58, 0x20, 0x10, 0x00};  // length-2 word
static const uint8_t br_stored[] = {0x0b, 0x02, 0x80, 'h', 'e', 'l', 'l', 'o', 0x03};         // uncompressed "hello"

// One Brotli body, contiguous and under chunked framing in 1-, 3- and
// 64-byte chunks, with capacity cap (dst NULL when cap is 0).
static void expect_br(const uint8_t *s, uint64_t n, uint64_t cap, uint32_t want,
                      const uint8_t *plain, uint64_t pn, const char *what)
{
    static const uint64_t steps[] = {0, 1, 3, 64};
    for (unsigned k = 0; k < sizeof steps / sizeof steps[0]; k++) {
        struct body_rec r = steps[k] ? rec(H_CHBR, framed, frame(s, n, steps[k], 0, 0))
                                     : rec(H_BR, s, n);
        r.cap = cap;
        if (!cap) r.dst = NULL;
        expect(&r, want, plain, pn, what);
    }
}

// Brotli error classes through http_body_decode: overflow on a backward
// copy, a dictionary word and stored bytes is HTTP_EOVERFLOW; malformed
// commands (past MLEN, invalid dictionary distance) and truncated streams
// are HTTP_EMALFORMED whatever the capacity.
static void brotli_classes(void)
{
    expect_br(br_copy, sizeof br_copy, sizeof out, HTTP_OK, (const uint8_t *)"aaaaaaaa", 8, "br copy");
    expect_br(br_word, sizeof br_word, sizeof out, HTTP_OK, (const uint8_t *)"left", 4, "br word");
    expect_br(br_stored, sizeof br_stored, sizeof out, HTTP_OK, (const uint8_t *)"hello", 5, "br stored");
    for (uint64_t cap = 4; cap < 8; cap++)
        expect_br(br_copy, sizeof br_copy, cap, HTTP_EOVERFLOW, NULL, 0, "br copy overflow");
    for (uint64_t cap = 0; cap < 4; cap++)
        expect_br(br_word, sizeof br_word, cap, HTTP_EOVERFLOW, NULL, 0, "br word overflow");
    for (uint64_t cap = 0; cap < 5; cap++)
        expect_br(br_stored, sizeof br_stored, cap, HTTP_EOVERFLOW, NULL, 0, "br stored overflow");
    expect_br(br_copy_long, sizeof br_copy_long, sizeof out, HTTP_EMALFORMED, NULL, 0, "br copy past MLEN");
    expect_br(br_copy_long, sizeof br_copy_long, 5, HTTP_EMALFORMED, NULL, 0, "br copy past MLEN, small cap");
    expect_br(br_word_long, sizeof br_word_long, sizeof out, HTTP_EMALFORMED, NULL, 0, "br word past MLEN");
    expect_br(br_word_long, sizeof br_word_long, 2, HTTP_EMALFORMED, NULL, 0, "br word past MLEN, small cap");
    expect_br(br_bad_dist, sizeof br_bad_dist, sizeof out, HTTP_EMALFORMED, NULL, 0, "br bad distance");
    expect_br(br_bad_dist, sizeof br_bad_dist, 1, HTTP_EMALFORMED, NULL, 0, "br bad distance, small cap");
    for (uint64_t n = 1; n < sizeof br_copy; n++)
        expect_br(br_copy, n, sizeof out, HTTP_EMALFORMED, NULL, 0, "br truncated copy stream");
    // Stored bytes: input ending before the output fills is truncation;
    // the output filling first is overflow.
    expect_br(br_stored, 4, 3, HTTP_EMALFORMED, NULL, 0, "br truncated stored bytes");
    expect_br(br_stored, 6, 2, HTTP_EOVERFLOW, NULL, 0, "br stored overflow before the cut");
}

int main(void)
{
    static uint8_t plain[20000];
    for (unsigned i = 0; i < sizeof plain; i++)
        plain[i] = (uint8_t)("content-coding-"[(i / 7) % 15] + (i % 3));
    uint64_t gzlen, brlen;
    CHECK(gzip_compress(plain, sizeof plain, coded, sizeof coded, &gzlen, gz_work) == 0, "gzip encode");
    static uint8_t gz[1 << 16];
    memcpy(gz, coded, gzlen);
    CHECK(brotli_encode(plain, sizeof plain, coded, sizeof coded, &brlen, br_work) == 0, "br encode");
    static uint8_t br[1 << 16];
    memcpy(br, coded, brlen);

    // Identity: the input span itself, even with no destination.
    struct body_rec r = rec(H_ID, (const uint8_t *)"hello", 5);
    r.dst = NULL;
    r.cap = 0;
    expect(&r, HTTP_OK, (const uint8_t *)"hello", 5, "identity");
    CHECK(r.out_ptr == r.data, "identity is borrowed");

    r = rec(H_GZ, gz, gzlen);
    expect(&r, HTTP_OK, plain, sizeof plain, "gzip");
    CHECK(r.out_ptr == out, "gzip into dst");
    r = rec(H_XGZ, gz, gzlen);
    expect(&r, HTTP_OK, plain, sizeof plain, "x-gzip");
    r = rec(H_BR, br, brlen);
    expect(&r, HTTP_OK, plain, sizeof plain, "brotli");

    // Chunked alone.
    uint64_t fl = frame(plain, 5000, 777, 1, 1);
    r = rec(H_CH, framed, fl);
    expect(&r, HTTP_OK, plain, 5000, "chunked");

    // chunked+gzip from chunk spans, every chunk size class.
    static const uint64_t steps[] = {1, 2, 3, 7, 8, 100, 1000, 4095, 65536};
    for (unsigned k = 0; k < sizeof steps / sizeof steps[0]; k++) {
        fl = frame(gz, gzlen, steps[k], k & 1, k & 2);
        r = rec(H_CHGZ, framed, fl);
        expect(&r, HTTP_OK, plain, sizeof plain, "chunked+gzip");
    }

    // chunked+Brotli from chunk spans, every chunk size class.
    for (unsigned k = 0; k < sizeof steps / sizeof steps[0]; k++) {
        fl = frame(br, brlen, steps[k], k & 1, k & 2);
        r = rec(H_CHBR, framed, fl);
        expect(&r, HTTP_OK, plain, sizeof plain, "chunked+br");
    }

    // Malformed framing, truncation and overflow under Brotli.
    {
        static uint8_t bad[1 << 18];
        fl = frame(br, brlen, 50, 0, 0);
        memcpy(bad, framed, fl);
        bad[4 + 50] = 'x';                 // "32\r\n" + data, then the broken CR
        r = rec(H_CHBR, bad, fl);
        expect(&r, HTTP_EMALFORMED, NULL, 0, "chunked+br bad chunk CRLF");
        r = rec(H_CHBR, framed, fl - 5);   // last chunk missing
        expect(&r, HTTP_EMALFORMED, NULL, 0, "chunked+br missing last chunk");
        memcpy(bad, framed, fl);
        bad[fl] = 'z';
        r = rec(H_CHBR, bad, fl + 1);
        expect(&r, HTTP_EMALFORMED, NULL, 0, "chunked+br bytes after the body");
        fl = frame(br, brlen - 1, 7, 0, 0); // stream cut short, framing intact
        r = rec(H_CHBR, framed, fl);
        expect(&r, HTTP_EMALFORMED, NULL, 0, "chunked+br truncated stream");
        memcpy(bad, br, brlen);
        bad[brlen] = 0;                    // a byte after the last meta-block
        fl = frame(bad, brlen + 1, 64, 0, 0);
        r = rec(H_CHBR, framed, fl);
        expect(&r, HTTP_EMALFORMED, NULL, 0, "chunked+br trailing stream byte");
        // Every capacity below the decoded length overflows, wherever the
        // output stops (literal, backward copy or dictionary word).
        static const uint64_t caps[] = {0, 1, 2, 100, 1000, 10000, sizeof plain - 1};
        for (unsigned c = 0; c < sizeof caps / sizeof caps[0]; c++) {
            r = rec(H_BR, br, brlen);
            r.cap = caps[c];
            expect(&r, HTTP_EOVERFLOW, NULL, 0, "br overflow");
            fl = frame(br, brlen, 64, 0, 0);
            r = rec(H_CHBR, framed, fl);
            r.cap = caps[c];
            expect(&r, HTTP_EOVERFLOW, NULL, 0, "chunked+br overflow");
        }
        fl = frame(br, brlen, 64, 0, 0);
        r = rec(H_CHBR, framed, fl);
        r.work = br_work + 1;
        expect(&r, HTTP_EINVAL, NULL, 0, "chunked+br misaligned workspace");
        r = rec(H_CHBR, framed, fl);
        r.work_cap = 4096;
        expect(&r, HTTP_EOVERFLOW, NULL, 0, "chunked+br small workspace");
    }

    brotli_classes();

    // Malformed framing under gzip.
    fl = frame(gz, gzlen, 50, 0, 0);
    static uint8_t bad[1 << 16];
    memcpy(bad, framed, fl);
    bad[4 + 50] = 'x';                 // "32\r\n" + data, then the broken CR
    r = rec(H_CHGZ, bad, fl);
    expect(&r, HTTP_EMALFORMED, NULL, 0, "bad chunk CRLF");
    r = rec(H_CHGZ, framed, fl - 5);   // last chunk missing
    expect(&r, HTTP_EMALFORMED, NULL, 0, "missing last chunk");
    memcpy(bad, framed, fl);
    bad[fl] = 'z';
    r = rec(H_CHGZ, bad, fl + 1);
    expect(&r, HTTP_EMALFORMED, NULL, 0, "bytes after the body");
    static const char big[] = "FFFF\r\nab\r\n0\r\n\r\n";
    r = rec(H_CHGZ, (const uint8_t *)big, sizeof big - 1);
    expect(&r, HTTP_EMALFORMED, NULL, 0, "chunk past the body");
    static const char lf[] = "2\nab\r\n0\r\n\r\n";
    r = rec(H_CHGZ, (const uint8_t *)lf, sizeof lf - 1);
    expect(&r, HTTP_EMALFORMED, NULL, 0, "bare LF");
    static const char toolong[] = "0000000000000001\r\na\r\n0\r\n\r\n";
    r = rec(H_CHGZ, (const uint8_t *)toolong, sizeof toolong - 1);
    expect(&r, HTTP_EMALFORMED, NULL, 0, "16-digit chunk size");
    fl = frame((const uint8_t *)"bad!", 4, 4, 0, 0);
    r = rec(H_CHGZ, framed, fl);
    expect(&r, HTTP_EMALFORMED, NULL, 0, "chunked malformed gzip");
    r = rec(H_GZ, (const uint8_t *)"bad!", 4);
    expect(&r, HTTP_EMALFORMED, NULL, 0, "malformed gzip");
    static const uint8_t badbr[] = {0xff, 0xff, 0xff, 0xff};
    r = rec(H_BR, badbr, sizeof badbr);
    expect(&r, HTTP_EMALFORMED, NULL, 0, "malformed brotli");
    r = rec(H_BR, br, brlen);
    r.work = br_work + 1;
    expect(&r, HTTP_EINVAL, NULL, 0, "misaligned brotli workspace");
    // gzip takes the same workspace: DEFLATE_DECODE_WORKSPACE bytes suffice.
    r = rec(H_GZ, gz, gzlen);
    r.work = gz_work;
    r.work_cap = DEFLATE_DECODE_WORKSPACE;
    expect(&r, HTTP_OK, plain, sizeof plain, "gzip exact workspace");
    fl = frame(gz, gzlen, 64, 0, 0);
    r = rec(H_CHGZ, framed, fl);
    r.work = gz_work;
    r.work_cap = DEFLATE_DECODE_WORKSPACE;
    expect(&r, HTTP_OK, plain, sizeof plain, "chunked+gzip exact workspace");
    r.work_cap = DEFLATE_DECODE_WORKSPACE - 1;
    expect(&r, HTTP_EOVERFLOW, NULL, 0, "chunked+gzip small workspace");
    r = rec(H_GZ, gz, gzlen);
    r.work_cap = DEFLATE_DECODE_WORKSPACE - 1;
    expect(&r, HTTP_EOVERFLOW, NULL, 0, "gzip small workspace");
    r = rec(H_GZ, gz, gzlen);
    r.work = NULL;
    expect(&r, HTTP_EINVAL, NULL, 0, "gzip without workspace");
    r = rec(H_BAD, (const uint8_t *)"x", 1);
    expect(&r, HTTP_ECODING, NULL, 0, "unsupported coding");

    // Overflow.
    r = rec(H_GZ, gz, gzlen);
    r.cap = 100;
    expect(&r, HTTP_EOVERFLOW, NULL, 0, "gzip overflow");
    fl = frame(gz, gzlen, 64, 0, 0);
    r = rec(H_CHGZ, framed, fl);
    r.cap = 100;
    expect(&r, HTTP_EOVERFLOW, NULL, 0, "chunked+gzip overflow");

    // Empty inputs: empty identity body and coded empty representations.
    r = rec(H_ID, NULL, 0);
    expect(&r, HTTP_OK, NULL, 0, "empty identity");
    uint64_t n;
    CHECK(gzip_compress(plain, 0, coded, sizeof coded, &n, gz_work) == 0, "gzip empty encode");
    r = rec(H_GZ, coded, n);
    expect(&r, HTTP_OK, NULL, 0, "gzip empty");
    CHECK(brotli_encode_store(plain, 0, coded, sizeof coded, &n) == 0, "br empty encode");
    r = rec(H_BR, coded, n);
    expect(&r, HTTP_OK, NULL, 0, "brotli empty");

    return failures ? 1 : 0;
}
