/*
 * piece_tree_test - persistent piece tree (lib/text/piece_tree.asm) and the
 * span-walking regex (lib/text/text.asm) against flat reference models.
 *
 * Links tests/text_boot_checks.o (text.asm with its BOOT_DIAGNOSTICS self
 * test), lib/text/piece_tree.o, lib/bits/rank_bits.o, lib/bits/select_bits.o
 * and lib/text/utf8.o.  Prints nothing on success; any failure prints the
 * case and exits 1.
 *
 * (a) 10 MiB document, one edit at its end, undo, redo: SHA-256 over spans
 *     equals SHA-256 of a flat model at every step.
 * (b) randomized insert/delete/range delete against a flat model with byte
 *     and line totals, line starts and line-of checked after every operation;
 *     two independent documents with separate pools are interleaved.
 * (c) retained old roots stay byte-identical after later edits; releasing
 *     every root and sealing returns all nodes and chunks to the pool.
 * (d) line seek and the span cursor across piece and chunk boundaries,
 *     including a UTF-8 scalar split across two chunks.
 * (e) regex across pieces and chunks, malformed pattern rejection, and the
 *     text.asm built-in self test.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* piece_tree.inc */
enum { PT_OK = 0, PT_NEED_NODES = 1, PT_NEED_CHUNK = 2, PT_ERR_RANGE = 3 };
#define PTP_FREE_NODE_COUNT 8
#define PTP_LIVE_NODES 16
#define PTP_FREE_CHUNK_COUNT 32
#define PTP_LIVE_CHUNKS 40
#define PTP_SIZE 64
#define PTC_SIZE (32 + 16 * 16)
#define PTH_SIZE 40
#define PT_NODE_BYTES 512
#define PT_CHUNK_BYTES 65536
#define PT_CHUNK_SLOT (64 + 65536 + 8192 + 384)

struct status { long st; void *root; };
struct span { const unsigned char *p; uint64_t n; };
struct match { long start, end; };

extern void pt_pool_init(void *pool);
extern uint64_t pt_pool_add_nodes(void *pool, void *base, uint64_t bytes);
extern int pt_pool_add_chunk(void *pool, void *base, uint64_t bytes);
extern void *pt_pool_take_block(void *pool);
extern void pt_pool_seal(void *pool);
extern uint64_t pt_pool_bytes(void *pool);
struct tail { unsigned char *p; uint64_t n; };
extern struct tail pt_open_tail(void *pool);
extern void *pt_empty(void *pool);
extern void pt_retain(void *root);
extern void pt_release(void *pool, void *root);
extern uint64_t pt_bytes(void *root);
extern uint64_t pt_lines(void *root);
extern struct status pt_insert(void *pool, void *root, uint64_t off, const void *b, uint64_t n);
extern struct status pt_delete(void *pool, void *root, uint64_t off, uint64_t n);
extern long pt_seek(void *root, uint64_t off, void *cursor);
extern struct span pt_next_span(void *cursor);
extern long pt_read(void *root, uint64_t off, uint64_t n, void *dst);
extern long pt_line_start(void *root, uint64_t line);
extern uint64_t pt_line_of(void *root, uint64_t off);
extern void pt_history_init(void *h, void **entries, uint32_t cap, void *root, uint64_t budget,
                            void *pool);
extern void pt_history_commit(void *pool, void *h, void *root);
extern void *pt_history_undo(void *h);
extern void *pt_history_redo(void *h);
extern void *pt_history_current(void *h);
extern void pt_history_release(void *pool, void *h);
extern uint64_t text_regex_scratch_bytes(void);
extern struct match text_regex_search(void *root, const void *pat, uint64_t patlen, uint64_t start,
                                      void *scratch, uint64_t scratch_bytes);
extern int text_self_test(void *workspace);
extern uint64_t text_self_test_workspace_bytes(void);

static void die(const char *what, long a, long b)
{
    printf("piece_tree_test: FAIL %s (%ld, %ld)\n", what, a, b);
    exit(1);
}

static uint64_t pool_u64(const unsigned char *pool, int off)
{
    uint64_t v;
    memcpy(&v, pool + off, 8);
    return v;
}

/* ------------------------------------------------------------ pool feed --- */
/* The caller-owned allocator: every block comes from malloc and goes back
 * through pt_pool_take_block. */
static void feed(void *pool, long st, uint64_t need)
{
    unsigned char *p = pool;
    if (st == PT_NEED_NODES) {
        while (pool_u64(p, PTP_FREE_NODE_COUNT) < need) {
            size_t bytes = 64 * PT_NODE_BYTES + 128;
            void *b = malloc(bytes);
            if (!b || pt_pool_add_nodes(pool, b, bytes) != 64) die("add nodes", 0, 0);
        }
    } else if (st == PT_NEED_CHUNK) {
        while (pool_u64(p, PTP_FREE_CHUNK_COUNT) < need) {
            size_t bytes = PT_CHUNK_SLOT + 64;
            void *b = malloc(bytes);
            if (!b || !pt_pool_add_chunk(pool, b, bytes)) die("add chunk", 0, 0);
        }
    } else {
        die("unexpected status", st, (long)need);
    }
}

static void *ins(void *pool, void *root, uint64_t off, const void *b, uint64_t n)
{
    for (;;) {
        struct status s = pt_insert(pool, root, off, b, n);
        if (s.st == PT_OK) return s.root;
        feed(pool, s.st, (uint64_t)s.root);
    }
}

static void *del(void *pool, void *root, uint64_t off, uint64_t n)
{
    for (;;) {
        struct status s = pt_delete(pool, root, off, n);
        if (s.st == PT_OK) return s.root;
        feed(pool, s.st, (uint64_t)s.root);
    }
}

static void *empty(void *pool)
{
    void *r = pt_empty(pool);
    if (!r) {
        feed(pool, PT_NEED_NODES, 1);
        r = pt_empty(pool);
    }
    if (!r) die("empty root", 0, 0);
    return r;
}

static void pool_drain(void *pool)
{
    unsigned char *p = pool;
    pt_pool_seal(pool);
    if (pool_u64(p, PTP_LIVE_NODES) || pool_u64(p, PTP_LIVE_CHUNKS))
        die("pool still live", (long)pool_u64(p, PTP_LIVE_NODES), (long)pool_u64(p, PTP_LIVE_CHUNKS));
    void *b;
    while ((b = pt_pool_take_block(pool))) free(b);
}

/* --------------------------------------------------------------- SHA-256 -- */
struct sha { uint32_t h[8]; unsigned char buf[64]; uint64_t len; size_t n; };
static const uint32_t K[64] = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2};
#define ROR(x, n) (((x) >> (n)) | ((x) << (32 - (n))))
static void sha_block(struct sha *s, const unsigned char *b)
{
    uint32_t w[64], a[8];
    for (int i = 0; i < 16; i++)
        w[i] = (uint32_t)b[4 * i] << 24 | (uint32_t)b[4 * i + 1] << 16 | (uint32_t)b[4 * i + 2] << 8 |
               b[4 * i + 3];
    for (int i = 16; i < 64; i++) {
        uint32_t s0 = ROR(w[i - 15], 7) ^ ROR(w[i - 15], 18) ^ (w[i - 15] >> 3);
        uint32_t s1 = ROR(w[i - 2], 17) ^ ROR(w[i - 2], 19) ^ (w[i - 2] >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }
    memcpy(a, s->h, sizeof a);
    for (int i = 0; i < 64; i++) {
        uint32_t t1 = a[7] + (ROR(a[4], 6) ^ ROR(a[4], 11) ^ ROR(a[4], 25)) +
                      ((a[4] & a[5]) ^ (~a[4] & a[6])) + K[i] + w[i];
        uint32_t t2 = (ROR(a[0], 2) ^ ROR(a[0], 13) ^ ROR(a[0], 22)) +
                      ((a[0] & a[1]) ^ (a[0] & a[2]) ^ (a[1] & a[2]));
        memmove(a + 1, a, 7 * sizeof a[0]);
        a[4] += t1;
        a[0] = t1 + t2;
    }
    for (int i = 0; i < 8; i++) s->h[i] += a[i];
}
static void sha_init(struct sha *s)
{
    static const uint32_t h0[8] = {0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
                                   0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19};
    memcpy(s->h, h0, sizeof h0);
    s->len = 0;
    s->n = 0;
}
static void sha_update(struct sha *s, const unsigned char *p, size_t n)
{
    s->len += n;
    while (n) {
        size_t t = 64 - s->n < n ? 64 - s->n : n;
        memcpy(s->buf + s->n, p, t);
        s->n += t;
        p += t;
        n -= t;
        if (s->n == 64) {
            sha_block(s, s->buf);
            s->n = 0;
        }
    }
}
static void sha_final(struct sha *s, unsigned char out[32])
{
    uint64_t bits = s->len * 8;
    unsigned char pad = 0x80, z = 0, l[8];
    sha_update(s, &pad, 1);
    while (s->n != 56) sha_update(s, &z, 1);
    for (int i = 0; i < 8; i++) l[i] = (unsigned char)(bits >> (56 - 8 * i));
    sha_update(s, l, 8);
    for (int i = 0; i < 8; i++) {
        out[4 * i] = (unsigned char)(s->h[i] >> 24);
        out[4 * i + 1] = (unsigned char)(s->h[i] >> 16);
        out[4 * i + 2] = (unsigned char)(s->h[i] >> 8);
        out[4 * i + 3] = (unsigned char)s->h[i];
    }
}
static void sha_flat(const unsigned char *p, size_t n, unsigned char out[32])
{
    struct sha s;
    sha_init(&s);
    sha_update(&s, p, n);
    sha_final(&s, out);
}
static void sha_tree(void *root, unsigned char out[32])
{
    unsigned char cur[PTC_SIZE] __attribute__((aligned(16)));
    struct sha s;
    uint64_t total = 0;
    sha_init(&s);
    if (pt_seek(root, 0, cur) != PT_OK) die("seek 0", 0, 0);
    for (;;) {
        struct span sp = pt_next_span(cur);
        if (!sp.n) break;
        sha_update(&s, sp.p, sp.n);
        total += sp.n;
    }
    if (total != pt_bytes(root)) die("span total", (long)total, (long)pt_bytes(root));
    sha_final(&s, out);
}

/* ------------------------------------------------------- flat reference --- */
struct flat { unsigned char *p; size_t n, cap; };
static void flat_ins(struct flat *f, size_t off, const unsigned char *b, size_t n)
{
    if (f->n + n > f->cap) {
        f->cap = (f->n + n) * 2 + 64;
        f->p = realloc(f->p, f->cap);
        if (!f->p) die("realloc", 0, 0);
    }
    memmove(f->p + off + n, f->p + off, f->n - off);
    memcpy(f->p + off, b, n);
    f->n += n;
}
static void flat_del(struct flat *f, size_t off, size_t n)
{
    memmove(f->p + off, f->p + off + n, f->n - off - n);
    f->n -= n;
}

static uint64_t rng_state = 0x243F6A8885A308D3ull;
static uint64_t rnd(void)
{
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 7;
    rng_state ^= rng_state << 17;
    return rng_state;
}

static void check_content(void *root, const struct flat *f, const char *what)
{
    if (pt_bytes(root) != f->n) die(what, (long)pt_bytes(root), (long)f->n);
    unsigned char *buf = malloc(f->n + 1);
    if (!buf) die("malloc", 0, 0);
    if (pt_read(root, 0, f->n, buf) != (long)f->n) die(what, -1, 0);
    if (memcmp(buf, f->p, f->n)) die(what, -2, 0);
    free(buf);
}

static void check_lines(void *root, const struct flat *f, const char *what)
{
    uint64_t nl = 0;
    for (size_t i = 0; i < f->n; i++) nl += f->p[i] == '\n';
    if (pt_lines(root) != nl) die(what, (long)pt_lines(root), (long)nl);
    if (pt_line_start(root, nl + 1) != -1) die("line past end", 0, 0);
    /* Spot-check line starts and line-of at random points. */
    for (int k = 0; k < 4; k++) {
        uint64_t line = nl ? rnd() % (nl + 1) : 0, seen = 0;
        long want = 0;
        for (size_t i = 0; i < f->n && seen < line; i++)
            if (f->p[i] == '\n' && ++seen == line) want = (long)i + 1;
        long got = pt_line_start(root, line);
        if (got != want) die(what, got, want);
        size_t off = f->n ? rnd() % (f->n + 1) : 0;
        uint64_t before = 0;
        for (size_t i = 0; i < off; i++) before += f->p[i] == '\n';
        if (pt_line_of(root, off) != before) die(what, (long)pt_line_of(root, off), (long)before);
    }
}

/* -------------------------------------------------------------------- (a) */
static void test_large(void)
{
    enum { SIZE = 10 * 1024 * 1024, SLICE = 65536 };
    unsigned char pool[PTP_SIZE] __attribute__((aligned(16)));
    void *entries[8];
    unsigned char hist[PTH_SIZE] __attribute__((aligned(16)));
    unsigned char want[32], got[32];
    static const char edit[] = "\xe2\x82\xac edited tail\n";
    unsigned char *flat = malloc(SIZE + sizeof edit);
    if (!flat) die("malloc", 0, 0);
    for (size_t i = 0; i < SIZE; i++) {
        uint64_t r = rnd();
        flat[i] = (r & 63) == 0 ? '\n' : (unsigned char)(' ' + r % 95);
    }
    pt_pool_init(pool);
    void *root = empty(pool);
    for (size_t off = 0; off < SIZE; off += SLICE) root = ins(pool, root, off, flat + off, SLICE);
    pt_history_init(hist, entries, 8, root, 64ull << 20, pool);

    sha_flat(flat, SIZE, want);
    sha_tree(pt_history_current(hist), got);
    if (memcmp(want, got, 32)) die("10 MiB original digest", 0, 0);

    void *cur = pt_history_current(hist);
    pt_retain(cur);
    void *edited = ins(pool, cur, SIZE, edit, sizeof edit - 1);
    pt_history_commit(pool, hist, edited);
    memcpy(flat + SIZE, edit, sizeof edit - 1);
    unsigned char want_edit[32];
    sha_flat(flat, SIZE + sizeof edit - 1, want_edit);
    sha_tree(pt_history_current(hist), got);
    if (memcmp(want_edit, got, 32)) die("10 MiB edited digest", 0, 0);

    void *undone = pt_history_undo(hist);
    if (!undone) die("undo", 0, 0);
    sha_tree(undone, got);
    if (memcmp(want, got, 32)) die("10 MiB undone digest", 0, 0);

    void *redone = pt_history_redo(hist);
    if (redone != edited) die("redo root", 0, 0);
    sha_tree(redone, got);
    if (memcmp(want_edit, got, 32)) die("10 MiB redone digest", 0, 0);
    if (pt_history_redo(hist)) die("redo past newest", 0, 0);

    /* Sharing: the edit copied one path, not the document. */
    if (pt_pool_bytes(pool) > (uint64_t)(SIZE / PT_CHUNK_BYTES + 2) * PT_CHUNK_SLOT + 64 * 512)
        die("edit duplicated document storage", (long)pt_pool_bytes(pool), 0);

    pt_history_release(pool, hist);
    pool_drain(pool);
    free(flat);
}

/* --------------------------------------------------------------- (b), (c) */
struct doc { unsigned char pool[PTP_SIZE] __attribute__((aligned(16))); void *root; struct flat f; };

static void random_op(struct doc *d, int big)
{
    uint64_t r = rnd();
    int kind = (int)(r % 3);
    if (kind == 0 || d->f.n == 0) {
        size_t n = big ? 70000 + rnd() % 5000 : 1 + rnd() % 24;
        unsigned char *b = malloc(n);
        for (size_t i = 0; i < n; i++) {
            uint64_t x = rnd();
            b[i] = (x & 7) == 0 ? '\n' : (unsigned char)('a' + x % 26);
        }
        size_t off = rnd() % (d->f.n + 1);
        d->root = ins(d->pool, d->root, off, b, n);
        flat_ins(&d->f, off, b, n);
        free(b);
    } else {
        size_t off = rnd() % d->f.n;
        size_t max = d->f.n - off;
        size_t n = kind == 1 ? 1 + rnd() % (max < 4 ? max : 4) : 1 + rnd() % max;
        d->root = del(d->pool, d->root, off, n);
        flat_del(&d->f, off, n);
    }
}

static void test_random(void)
{
    struct doc a = {0}, b = {0};
    pt_pool_init(a.pool);
    pt_pool_init(b.pool);
    a.root = empty(a.pool);
    b.root = empty(b.pool);
    /* Retained old roots with their flat copies (immutability). */
    enum { KEEP = 24 };
    void *kept[KEEP];
    struct flat kf[KEEP] = {{0}};
    int nk = 0;
    for (int step = 0; step < 6000; step++) {
        struct doc *d = (rnd() & 1) ? &a : &b;
        random_op(d, step % 500 == 7);
        if (d->f.n > 400000) {
            d->root = del(d->pool, d->root, 0, d->f.n / 2);
            flat_del(&d->f, 0, d->f.n / 2);
        }
        if (pt_bytes(d->root) != d->f.n) die("random bytes", step, (long)d->f.n);
        check_lines(d->root, &d->f, "random lines");
        if (step % 50 == 0) {
            check_content(a.root, &a.f, "random content A");
            check_content(b.root, &b.f, "random content B");
        }
        if (d == &a && step % 250 == 3 && nk < KEEP) {
            pt_retain(a.root);
            kept[nk] = a.root;
            flat_ins(&kf[nk], 0, a.f.p, a.f.n);
            nk++;
        }
    }
    check_content(a.root, &a.f, "final A");
    check_content(b.root, &b.f, "final B");
    for (int i = 0; i < nk; i++) {
        unsigned char x[32], y[32];
        sha_flat(kf[i].p, kf[i].n, x);
        sha_tree(kept[i], y);
        if (memcmp(x, y, 32)) die("retained root changed", i, (long)kf[i].n);
        check_content(kept[i], &kf[i], "retained content");
        pt_release(a.pool, kept[i]);
        free(kf[i].p);
    }
    pt_release(a.pool, a.root);
    pt_release(b.pool, b.root);
    pool_drain(a.pool);
    pool_drain(b.pool);
    free(a.f.p);
    free(b.f.p);
}

/* -------------------------------------------------------------------- (d) */
static void test_edges(void)
{
    unsigned char pool[PTP_SIZE] __attribute__((aligned(16)));
    unsigned char cur[PTC_SIZE] __attribute__((aligned(16)));
    struct flat f = {0};
    pt_pool_init(pool);
    void *root = empty(pool);
    /* 65,534 bytes then a 4-byte scalar: its bytes straddle chunks 1 and 2. */
    unsigned char *fill = malloc(PT_CHUNK_BYTES);
    for (size_t i = 0; i < PT_CHUNK_BYTES; i++) fill[i] = (i % 100) == 99 ? '\n' : 'a';
    root = ins(pool, root, 0, fill, PT_CHUNK_BYTES - 2);
    flat_ins(&f, 0, fill, PT_CHUNK_BYTES - 2);
    static const unsigned char emoji[] = {0xF0, 0x9F, 0x98, 0x80, '\n', 'z'};
    root = ins(pool, root, f.n, emoji, sizeof emoji);
    flat_ins(&f, f.n, emoji, sizeof emoji);
    /* A middle insert splits a piece; a dense chunk takes the bitmap index. */
    unsigned char *dense = malloc(30000);
    for (size_t i = 0; i < 30000; i++) dense[i] = (i & 1) ? '\n' : 'q';
    root = ins(pool, root, 1000, dense, 30000);
    flat_ins(&f, 1000, dense, 30000);
    check_content(root, &f, "edge content");
    check_lines(root, &f, "edge lines");
    for (uint64_t line = 0; line <= pt_lines(root); line += 97) {
        uint64_t seen = 0;
        long want = 0;
        for (size_t i = 0; i < f.n && seen < line; i++)
            if (f.p[i] == '\n' && ++seen == line) want = (long)i + 1;
        if (pt_line_start(root, line) != want) die("line seek", (long)line, want);
    }
    /* The scalar crossing the chunk edge reads whole through spans. */
    size_t at = 30000 + PT_CHUNK_BYTES - 2;
    unsigned char got[6];
    if (pt_read(root, at, 6, got) != 6 || memcmp(got, emoji, 6)) die("cross-chunk scalar", 0, 0);
    if (pt_seek(root, at, cur) != PT_OK) die("seek at scalar", 0, 0);
    struct span s1 = pt_next_span(cur);
    struct span s2 = pt_next_span(cur);
    if (s1.n != 2 || s2.n < 4 || memcmp(s1.p, emoji, 2) || memcmp(s2.p, emoji + 2, 2))
        die("span split at chunk edge", (long)s1.n, (long)s2.n);
    /* Every start offset yields the same suffix through spans. */
    for (size_t off = 0; off <= f.n; off += 4093) {
        if (pt_seek(root, off, cur) != PT_OK) die("seek", (long)off, 0);
        size_t pos = off;
        for (;;) {
            struct span sp = pt_next_span(cur);
            if (!sp.n) break;
            if (pos + sp.n > f.n || memcmp(sp.p, f.p + pos, sp.n)) die("span content", (long)off, (long)pos);
            pos += sp.n;
        }
        if (pos != f.n) die("span end", (long)off, (long)pos);
    }
    if (pt_seek(root, f.n + 1, cur) != PT_ERR_RANGE) die("seek past end", 0, 0);
    if (pt_read(root, f.n - 1, 2, got) != -1) die("read past end", 0, 0);
    struct status bad = pt_delete(pool, root, f.n, 1);
    if (bad.st != PT_ERR_RANGE) die("delete past end", bad.st, 0);
    pt_release(pool, root);
    pool_drain(pool);
    free(fill);
    free(dense);
    free(f.p);
}

/* Loading through pt_open_tail: bytes written into the open chunk's tail are
 * indexed in place (no copy, no extra chunk) and read back exactly across
 * chunk edges, interleaved with an ordinary copying insert. */
static void test_open_tail(void)
{
    unsigned char pool[PTP_SIZE] __attribute__((aligned(16)));
    struct flat f = {0};
    pt_pool_init(pool);
    void *root = empty(pool);
    struct tail t = pt_open_tail(pool);
    if (t.p) die("tail without a chunk", (long)t.n, 0);
    size_t total = 3 * PT_CHUNK_BYTES + 777, done = 0;
    unsigned char *src = malloc(total);
    for (size_t i = 0; i < total; i++) src[i] = (rnd() % 7) == 0 ? '\n' : (unsigned char)('a' + i % 26);
    while (done < total) {
        t = pt_open_tail(pool);
        if (!t.p) {
            feed(pool, PT_NEED_CHUNK, 1);
            continue;
        }
        if (t.n == 0 || t.n > PT_CHUNK_BYTES) die("tail length", (long)t.n, 0);
        size_t n = total - done < t.n ? total - done : t.n;
        if (done == 0 && n > 5000) n = 5000;  /* leave a tail to share */
        memcpy(t.p, src + done, n);
        uint64_t chunks = pool_u64(pool, PTP_LIVE_CHUNKS);
        root = ins(pool, root, f.n, t.p, n);
        if (pool_u64(pool, PTP_LIVE_CHUNKS) != chunks) die("in-place insert took a chunk", (long)done, 0);
        flat_ins(&f, f.n, src + done, n);
        done += n;
        if (done == 5000) {
            /* An ordinary copying insert shares the same open chunk. */
            static const unsigned char mid[] = "copied\n";
            root = ins(pool, root, 17, mid, sizeof mid - 1);
            flat_ins(&f, 17, mid, sizeof mid - 1);
        }
    }
    if (pt_bytes(root) != f.n) die("tail bytes", (long)pt_bytes(root), (long)f.n);
    check_content(root, &f, "tail content");
    check_lines(root, &f, "tail lines");
    pt_release(pool, root);
    pool_drain(pool);
    free(src);
    free(f.p);
}

/* -------------------------------------------------------------------- (e) */
static void expect_match(void *root, const char *pat, uint64_t start, long s, long e, void *scr,
                         uint64_t sb)
{
    struct match m = text_regex_search(root, pat, strlen(pat), start, scr, sb);
    if (m.start != s || (s >= 0 && m.end != e)) {
        printf("piece_tree_test: FAIL regex '%s' got %ld..%ld want %ld..%ld\n", pat, m.start, m.end, s, e);
        exit(1);
    }
}

static void test_regex(void)
{
    unsigned char pool[PTP_SIZE] __attribute__((aligned(16)));
    uint64_t sb = text_regex_scratch_bytes();
    void *scr = malloc(sb);
    pt_pool_init(pool);
    void *root = empty(pool);
    root = ins(pool, root, 0, "hello world", 11);
    root = ins(pool, root, 5, ", brave", 7);       /* "hello, brave world": three pieces */
    root = del(pool, root, 0, 2);                  /* "llo, brave world" */
    expect_match(root, "o, b", 0, 2, 6, scr, sb);
    expect_match(root, "br[a-z]+e", 0, 5, 10, scr, sb);
    expect_match(root, "world$", 0, 11, 16, scr, sb);
    expect_match(root, "^llo", 1, -1, -1, scr, sb);
    expect_match(root, "(a", 0, -2, -2, scr, sb);
    /* A match spanning a chunk boundary. */
    unsigned char *fill = malloc(PT_CHUNK_BYTES);
    memset(fill, 'x', PT_CHUNK_BYTES);
    void *big = empty(pool);
    big = ins(pool, big, 0, fill, PT_CHUNK_BYTES - 3);
    big = ins(pool, big, PT_CHUNK_BYTES - 3, "needle", 6);
    expect_match(big, "ne+dle", 0, PT_CHUNK_BYTES - 3, PT_CHUNK_BYTES + 3, scr, sb);
    expect_match(big, "x+n", PT_CHUNK_BYTES - 10, PT_CHUNK_BYTES - 10, PT_CHUNK_BYTES - 2, scr, sb);
    pt_release(pool, root);
    pt_release(pool, big);
    pool_drain(pool);
    free(fill);
    free(scr);

    uint64_t wb = text_self_test_workspace_bytes();
    void *raw = malloc(wb + 64);
    void *ws = (void *)(((uintptr_t)raw + 63) & ~(uintptr_t)63);
    int st = text_self_test(ws);
    if (st) die("text_self_test", st, 0);
    free(raw);
}

/* FIPS 180-4 example: SHA-256("abc").  Validates the digest the 10 MiB
 * comparisons rely on. */
static void test_sha256(void)
{
    static const unsigned char want[32] = {
        0xba, 0x78, 0x16, 0xbf, 0x8f, 0x01, 0xcf, 0xea, 0x41, 0x41, 0x40, 0xde, 0x5d, 0xae, 0x22, 0x23,
        0xb0, 0x03, 0x61, 0xa3, 0x96, 0x17, 0x7a, 0x9c, 0xb4, 0x10, 0xff, 0x61, 0xf2, 0x00, 0x15, 0xad };
    unsigned char got[32];
    sha_flat((const unsigned char *)"abc", 3, got);
    if (memcmp(want, got, 32)) die("SHA-256 known answer", 0, 0);
}

int main(void)
{
    test_sha256();
    test_edges();
    test_open_tail();
    test_regex();
    test_random();
    test_large();
    return 0;
}
