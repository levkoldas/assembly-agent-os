// inflate_test.c - lib/compression/deflate.asm decoder against zlib.
//
// Raw DEFLATE streams from zlib (levels 0/1/6/9; default, filtered,
// Huffman-only, RLE and fixed strategies; memLevel 1 for many small blocks;
// windows 2^9..2^15; strategy switches inside one stream for fixed/dynamic
// block alternation) over corpora that reach every decoder path: random
// bytes, Markov text, Zipf-skewed bytes (codewords past the 11-bit main
// table, i.e. subtables), byte runs (offset 1) and short periods (offsets
// 2..15).  Each stream must decode byte-exact:
//   - contiguous, into a buffer of exactly the decoded size followed by a
//     canary that must survive the fast loop's word stores;
//   - every capacity up to 320 bytes short of that size (sampled for long
//     outputs): CODEC_EOVERFLOW with nothing written past the capacity;
//   - through random span splits (empty spans included), with the iterator
//     left exactly at the first byte after the stream;
//   - every truncation (all prefixes of small streams, 24 sampled prefixes
//     of large ones): CODEC_ETRUNC.
// Then corrupted streams (bit flips, byte overwrites) must agree with zlib:
// both accept with identical output, or both reject.

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>

enum { CODEC_OK = 0, CODEC_EOVERFLOW = 3, CODEC_ETRUNC = 2 };
enum { DEFLATE_DECODE_WORKSPACE = 11840 };   // lib/compression/deflate.inc

struct spans {
    const uint8_t *ptr, *end;
    uint32_t (*next)(struct spans *);
    const uint8_t *base;
    const uint32_t *cuts;   // span end offsets, ascending, last = total
    uint32_t ncuts, at;
};

uint32_t deflate_decode(const void *src, uint64_t len, void *dst, uint64_t cap, uint64_t *out_len, void *work);
uint32_t deflate_decode_spans(struct spans *it, void *dst, uint64_t cap, uint64_t *out_len, void *work);

static int failures;
#define CHECK(c, ...) do { if (!(c)) { fprintf(stderr, "inflate_test: " __VA_ARGS__); fputc('\n', stderr); \
    if (++failures > 20) exit(1); } } while (0)

static uint64_t rng = 0x9E3779B97F4A7C15ull;
static uint32_t rnd(void)
{
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return (uint32_t)(rng >> 16);
}

static _Alignas(64) uint8_t work[DEFLATE_DECODE_WORKSPACE];
static uint8_t *dbuf;               // decode buffer
static size_t dbuf_cap;

static uint32_t spans_next(struct spans *it)
{
    if (it->at >= it->ncuts) return 1;
    uint32_t start = it->at ? it->cuts[it->at - 1] : 0;
    it->ptr = it->base + start;
    it->end = it->base + it->cuts[it->at];
    it->at++;
    return 0;
}

static uint8_t *grow(size_t n)
{
    if (n > dbuf_cap) {
        free(dbuf);
        dbuf_cap = n;
        dbuf = malloc(n);
        if (!dbuf) exit(2);
    }
    return dbuf;
}

// Compress with zlib in raw mode; strat < 0 alternates fixed/default per
// 1500-byte piece, forcing a block boundary at each switch.
static size_t zcompress(const uint8_t *src, size_t n, uint8_t *dst, size_t cap,
                        int level, int strat, int mem, int wbits)
{
    z_stream z;
    memset(&z, 0, sizeof z);
    if (deflateInit2(&z, level, Z_DEFLATED, -wbits, mem, strat < 0 ? Z_DEFAULT_STRATEGY : strat) != Z_OK)
        exit(2);
    z.next_out = dst;
    z.avail_out = (uInt)cap;
    size_t pos = 0;
    int piece = 0;
    while (pos < n) {
        size_t c = strat < 0 ? 1500 : n - pos;
        if (c > n - pos) c = n - pos;
        z.next_in = (uint8_t *)src + pos;
        z.avail_in = (uInt)c;
        if (deflate(&z, Z_NO_FLUSH) != Z_OK) exit(2);
        pos += c;
        if (strat < 0 && pos < n) {
            piece++;
            if (deflateParams(&z, level, piece & 1 ? Z_FIXED : Z_DEFAULT_STRATEGY) != Z_OK) exit(2);
        }
    }
    if (deflate(&z, Z_FINISH) != Z_STREAM_END) exit(2);
    size_t out = z.total_out;
    deflateEnd(&z);
    return out;
}

// zlib's verdict on a raw stream: 1 and *out_len when it reaches the final
// block within cap bytes of output.
static int zinflate(const uint8_t *src, size_t n, uint8_t *dst, size_t cap, size_t *out_len)
{
    z_stream z;
    memset(&z, 0, sizeof z);
    if (inflateInit2(&z, -15) != Z_OK) exit(2);
    z.next_in = (uint8_t *)src;
    z.avail_in = (uInt)n;
    z.next_out = dst;
    z.avail_out = (uInt)cap;
    int r = inflate(&z, Z_FINISH);
    *out_len = z.total_out;
    inflateEnd(&z);
    return r == Z_STREAM_END;
}

static void check_stream(const uint8_t *src, size_t n, const uint8_t *comp, size_t clen, const char *what)
{
    uint64_t out = 0;
    uint8_t *d = grow(n + 64);

    // exact capacity, canary after it
    memset(d, 0xA5, n + 64);
    uint32_t st = deflate_decode(comp, clen, d, n, &out, work);
    CHECK(st == CODEC_OK && out == n && !memcmp(d, src, n), "%s: contiguous st=%u out=%llu n=%zu",
          what, st, (unsigned long long)out, n);
    for (size_t i = n; i < n + 64; i++)
        if (d[i] != 0xA5) { CHECK(0, "%s: wrote past dst_cap", what); break; }

    // every short capacity near the end (sampled for long outputs): the
    // overflow is reported and nothing lands past the capacity
    size_t lo = n > 320 ? n - 320 : 0;
    size_t cap_step = n <= 4096 ? 1 : n <= 70000 ? 3 : 37;
    for (size_t cap = lo; cap < n; cap += cap_step) {
        memset(d + cap, 0xA5, 64);
        st = deflate_decode(comp, clen, d, cap, &out, work);
        CHECK(st == CODEC_EOVERFLOW, "%s: dst %zu of %zu st=%u", what, cap, n, st);
        for (size_t i = cap; i < cap + 64; i++)
            if (d[i] != 0xA5) { CHECK(0, "%s: wrote past dst_cap %zu", what, cap); break; }
    }

    // random spans with empty ones, trailing bytes after the stream
    static uint8_t tail[1 << 21];
    static uint32_t cuts[1 << 16];
    if (clen + 8 > sizeof tail) exit(2);
    memcpy(tail, comp, clen);
    memcpy(tail + clen, "TRAILING", 8);
    for (int rep = 0; rep < 3; rep++) {
        uint32_t maxspan = rep == 0 ? 3 : rep == 1 ? 40 : 5000;
        uint32_t nc = 0, pos = 0;
        while (pos < clen + 8 && nc + 2 < sizeof cuts / sizeof cuts[0]) {
            uint32_t s = rnd() % (maxspan + 1);       // 0: an empty span
            pos = pos + s > clen + 8 ? (uint32_t)clen + 8 : pos + s;
            cuts[nc++] = pos;
        }
        cuts[nc - 1] = (uint32_t)clen + 8;
        struct spans it = { tail, tail, spans_next, tail, cuts, nc, 0 };
        memset(d, 0, n);
        st = deflate_decode_spans(&it, d, n, &out, work);
        CHECK(st == CODEC_OK && out == n && !memcmp(d, src, n), "%s: spans/%u st=%u", what, maxspan, st);
        CHECK(it.ptr == tail + clen, "%s: spans/%u stopped at %td of %zu", what, maxspan, it.ptr - tail, clen);
    }

    // truncations
    size_t step = clen < 400 ? 1 : clen / 23;
    for (size_t k = 0; k < clen; k += step) {
        st = deflate_decode(comp, k, d, n, &out, work);
        CHECK(st == CODEC_ETRUNC, "%s: prefix %zu of %zu st=%u", what, k, clen, st);
    }
}

static void fill(uint8_t *p, size_t n, int kind)
{
    switch (kind) {
    case 0:                                           // random
        for (size_t i = 0; i < n; i++) p[i] = (uint8_t)rnd();
        break;
    case 1: {                                         // Markov text
        static const char words[][10] = {"the ", "deflate ", "of ", "and ", "table ", "bits ",
                                        "huffman ", "code ", "\n", "x86 ", "stream ", "a "};
        size_t i = 0;
        while (i < n) {
            const char *w = words[rnd() % 12];
            for (size_t j = 0; w[j] && i < n; j++) p[i++] = (uint8_t)w[j];
        }
        break;
    }
    case 2:                                           // Zipf-skewed: long codewords
        for (size_t i = 0; i < n; i++) {
            uint32_t r = rnd() | 1;
            int z = __builtin_clz(r);                 // geometric 0..31
            p[i] = (uint8_t)(z * 8 + (rnd() & (z > 20 ? 255 : 7)));
        }
        break;
    case 3:                                           // runs: offset 1
        for (size_t i = 0; i < n;) {
            uint8_t b = (uint8_t)rnd();
            size_t r = 1 + rnd() % 600;
            while (r-- && i < n) p[i++] = b;
        }
        break;
    default: {                                        // short periods 2..15
        for (size_t i = 0; i < n;) {
            uint8_t pat[16];
            size_t per = 2 + rnd() % 14;
            for (size_t j = 0; j < per; j++) pat[j] = (uint8_t)rnd();
            size_t r = 8 + rnd() % 900;
            for (size_t j = 0; j < r && i < n; j++) p[i++] = pat[j % per];
            if (i < n) p[i++] = (uint8_t)rnd();
        }
        break;
    }
    }
}

int main(void)
{
    static const size_t sizes[] = {0, 1, 2, 3, 17, 258, 300, 1023, 4096, 70000, 1 << 20};
    static const int levels[] = {0, 1, 6, 9};
    static const int strats[] = {Z_DEFAULT_STRATEGY, Z_FILTERED, Z_HUFFMAN_ONLY, Z_RLE, Z_FIXED, -1};
    size_t maxn = 1 << 20;
    uint8_t *src = malloc(maxn), *comp = malloc(maxn * 2 + 1024), *zout = malloc(maxn + 64);
    if (!src || !comp || !zout) return 2;
    int streams = 0;

    for (int kind = 0; kind < 5; kind++)
        for (size_t si = 0; si < sizeof sizes / sizeof sizes[0]; si++) {
            size_t n = sizes[si];
            fill(src, n, kind);
            for (size_t li = 0; li < sizeof levels / sizeof levels[0]; li++)
                for (size_t ti = 0; ti < sizeof strats / sizeof strats[0]; ti++) {
                    if (n == 1 << 20 && (li == 0 || ti % 2)) continue;   // bound the run time
                    int mem = (ti + si) % 3 == 0 ? 1 : 8;
                    int wbits = 9 + (int)((si + li + ti) % 7);
                    char what[96];
                    snprintf(what, sizeof what, "kind %d n %zu level %d strat %d mem %d wbits %d",
                             kind, n, levels[li], strats[ti], mem, wbits);
                    size_t clen = zcompress(src, n, comp, maxn * 2 + 1024, levels[li], strats[ti], mem, wbits);
                    check_stream(src, n, comp, clen, what);
                    streams++;
                }
        }

    // corrupted streams: same verdict and output as zlib
    int fuzzed = 0;
    for (int iter = 0; iter < 6000; iter++) {
        size_t n = 1 + rnd() % 6000;
        fill(src, n, iter % 5);
        size_t clen = zcompress(src, n, comp, maxn, iter % 3 ? 6 : 1,
                                iter % 7 == 0 ? Z_FIXED : Z_DEFAULT_STRATEGY, 8, 15);
        int flips = 1 + (int)(rnd() % 4);
        for (int f = 0; f < flips; f++) {
            size_t at = rnd() % clen;
            if (rnd() & 1) comp[at] ^= (uint8_t)(1u << (rnd() % 8));
            else comp[at] = (uint8_t)rnd();
        }
        size_t cap = n * 3 + 4096, zlen = 0;
        uint8_t *d = grow(cap);
        uint64_t out = 0;
        uint32_t st = deflate_decode(comp, clen, d, cap, &out, work);
        int zok = zinflate(comp, clen, zout, cap, &zlen);
        CHECK((st == CODEC_OK) == zok, "fuzz %d: ours st=%u zlib ok=%d", iter, st, zok);
        if (st == CODEC_OK && zok)
            CHECK(out == zlen && !memcmp(d, zout, zlen), "fuzz %d: output differs from zlib", iter);
        fuzzed++;
    }

    if (failures) return 1;
    printf("inflate_test: %d zlib streams, %d corrupted streams agree\n", streams, fuzzed);
    return 0;
}
