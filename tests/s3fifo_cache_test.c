/* s3fifo_cache_test.c - lib/containers/s3fifo_cache.asm against an
 * independent reference model of S3-FIFO (Yang et al., SOSP 2023) with the
 * documented pin extension.
 *
 * The model keeps S, M and G as plain arrays ordered head (newest) to tail
 * (oldest) and implements the policy directly from the paper; the library
 * uses linked records and hash indexes.  Every operation's result (slot,
 * victim key, absence) must match, and after every operation the library's
 * S, M and G queues are walked head to tail and compared with the model,
 * including each entry's frequency and pin.  The library buffer ends at a
 * PROT_NONE page, so any access past s3_bytes(capacity) faults.
 *
 * Published-behaviour cases: one-hit wonders leave through S into G while
 * re-used keys survive in M; a ghost hit is admitted into M; main
 * reinsertion spends one frequency unit; pinned entries are never evicted
 * and an all-pinned cache reports no reclaimable entry. */
#define _GNU_SOURCE
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

enum {
    S3E_KLO = 0, S3E_KHI = 8, S3E_PREV = 16, S3E_NEXT = 20, S3E_PIN = 24,
    S3E_FREQ = 28, S3E_QUEUE = 29, S3E_SIZE = 32,
    S3_ENTRIES = 0, S3_CAP = 16, S3_GCAP = 28, S3_STARGET = 32, S3_COUNT = 36,
    S3_SQ = 40, S3_MQ = 52, S3_GQ = 64, S3_EPOCH = 84, S3_SIZE = 88,
    Q_SMALL = 1, Q_MAIN = 2,
    S3_UNPIN = 0, S3_PIN_EPOCH = 1, S3_PIN_HOLD = 2,
};
#define S3_NONE 0xFFFFFFFFu
#define S3_EXISTS 0xFFFFFFFEu
#define S3_PIN_HELD 0xFFFFFFFFu

typedef struct { uint64_t lo, hi; } Key;

extern uint64_t s3_bytes(uint32_t cap);
extern uint32_t s3_init(void *ctx, void *buf, uint32_t cap);
extern uint32_t s3_get(void *ctx, uint64_t lo, uint64_t hi);
extern uint32_t s3_peek(void *ctx, uint64_t lo, uint64_t hi);
extern uint32_t s3_insert(void *ctx, uint64_t lo, uint64_t hi);
extern uint32_t s3_evict(void *ctx, Key *out);
extern uint32_t s3_remove(void *ctx, uint64_t lo, uint64_t hi);
extern uint32_t s3_pin(void *ctx, uint32_t slot, uint32_t mode);
extern void s3_epoch_advance(void *ctx);
extern uint32_t s3_count(void *ctx);

static int failures;
#define CHECK(c, ...) do { if (!(c)) { fprintf(stderr, "s3fifo_cache_test: " __VA_ARGS__); \
    fputc('\n', stderr); if (++failures > 20) exit(1); } } while (0)

static uint32_t rd32(const uint8_t *p, int off) { uint32_t v; memcpy(&v, p + off, 4); return v; }
static uint64_t rd64(const uint8_t *p, int off) { uint64_t v; memcpy(&v, p + off, 8); return v; }

/* ---------------------------------------------------------------- model -- */
typedef struct { Key k; uint32_t slot, pin; uint8_t freq; } MEnt;
typedef struct {
    uint32_t cap, starget, gcap, epoch;
    MEnt *s, *m;                    /* index 0 = head (newest) */
    uint32_t ns, nm;
    Key *g;
    uint32_t ng;
} Model;

static int keq(Key a, Key b) { return a.lo == b.lo && a.hi == b.hi; }

static void model_init(Model *md, uint32_t cap)
{
    free(md->s); free(md->m); free(md->g);
    memset(md, 0, sizeof *md);
    md->cap = cap;
    md->starget = (cap + 9) / 10;
    md->gcap = cap - md->starget;
    md->epoch = 1;
    md->s = calloc(cap, sizeof *md->s);
    md->m = calloc(cap, sizeof *md->m);
    md->g = calloc(md->gcap, sizeof *md->g);
}

static void push_head(MEnt *q, uint32_t *n, MEnt e)
{
    memmove(q + 1, q, *n * sizeof *q);
    q[0] = e;
    (*n)++;
}
static MEnt take(MEnt *q, uint32_t *n, uint32_t i)
{
    MEnt e = q[i];
    memmove(q + i, q + i + 1, (*n - i - 1) * sizeof *q);
    (*n)--;
    return e;
}
static MEnt *model_find(Model *md, Key k, MEnt **q, uint32_t **n, uint32_t *at)
{
    for (uint32_t i = 0; i < md->ns; i++)
        if (keq(md->s[i].k, k)) { if (q) { *q = md->s; *n = &md->ns; *at = i; } return &md->s[i]; }
    for (uint32_t i = 0; i < md->nm; i++)
        if (keq(md->m[i].k, k)) { if (q) { *q = md->m; *n = &md->nm; *at = i; } return &md->m[i]; }
    return NULL;
}
static int model_pinned(const Model *md, const MEnt *e)
{
    return e->pin == S3_PIN_HELD || (e->pin != 0 && e->pin == md->epoch);
}
static uint32_t model_count(const Model *md) { return md->ns + md->nm; }

static int model_scan_small(Model *md, MEnt *victim)
{
    for (uint32_t steps = md->ns; steps; steps--) {
        MEnt t = take(md->s, &md->ns, md->ns - 1);
        if (t.freq > 0) push_head(md->m, &md->nm, t);
        else if (model_pinned(md, &t)) push_head(md->s, &md->ns, t);
        else {
            if (md->ng == md->gcap) md->ng--;
            memmove(md->g + 1, md->g, md->ng * sizeof *md->g);
            md->g[0] = t.k;
            md->ng++;
            *victim = t;
            return 1;
        }
    }
    return 0;
}
static int model_scan_main(Model *md, MEnt *victim)
{
    for (uint32_t steps = 4 * md->nm; steps; steps--) {
        MEnt t = take(md->m, &md->nm, md->nm - 1);
        if (t.freq > 0) { t.freq--; push_head(md->m, &md->nm, t); }
        else if (model_pinned(md, &t)) push_head(md->m, &md->nm, t);
        else { *victim = t; return 1; }
    }
    return 0;
}
static int model_evict(Model *md, MEnt *victim)
{
    int scanned = 0;
    if (model_count(md) == 0) return 0;
    if (md->ns >= md->starget || md->nm == 0) {
        scanned = 1;
        if (model_scan_small(md, victim)) return 1;
    }
    if (model_scan_main(md, victim)) return 1;
    if (scanned) return 0;
    if (model_scan_small(md, victim)) return 1;
    return model_scan_main(md, victim);
}
static void model_insert(Model *md, Key k, uint32_t slot)
{
    MEnt e = { k, slot, 0, 0 };
    for (uint32_t i = 0; i < md->ng; i++)
        if (keq(md->g[i], k)) {
            memmove(md->g + i, md->g + i + 1, (md->ng - i - 1) * sizeof *md->g);
            md->ng--;
            push_head(md->m, &md->nm, e);
            return;
        }
    push_head(md->s, &md->ns, e);
}

/* --------------------------------------------------------------- harness -- */
typedef struct {
    uint8_t ctx[S3_SIZE] __attribute__((aligned(16)));
    uint8_t *buf, *map;
    size_t maplen;
    uint32_t cap;
    Model md;
} Rig;

static void rig_init(Rig *r, uint32_t cap)
{
    if (r->map) munmap(r->map, r->maplen);
    long page = sysconf(_SC_PAGESIZE);
    uint64_t bytes = s3_bytes(cap);
    CHECK(bytes != 0, "s3_bytes(%u) = 0", cap);
    size_t body = (bytes + page - 1) / page * page;
    r->maplen = body + page;
    r->map = mmap(NULL, r->maplen, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (r->map == MAP_FAILED) { perror("mmap"); exit(1); }
    mprotect(r->map + body, page, PROT_NONE);
    r->buf = r->map + body - bytes;     /* the buffer ends at the guard page */
    memset(r->buf, 0xA5, bytes);
    r->cap = cap;
    CHECK(s3_init(r->ctx, r->buf, cap) == 0, "s3_init(%u)", cap);
    model_init(&r->md, cap);
}

static void walk(Rig *r, int qoff, int ghost, const MEnt *mq, const Key *gq, uint32_t n, const char *name)
{
    uint8_t *recs = (uint8_t *)(uintptr_t)rd64(r->ctx, S3_ENTRIES);
    uint32_t count = rd32(r->ctx, qoff + 8);
    CHECK(count == n, "cap %u %s count %u, model %u", r->cap, name, count, n);
    uint32_t i = rd32(r->ctx, qoff), prev = S3_NONE, at = 0;
    while (i != S3_NONE && at < n) {
        uint8_t *e = recs + (size_t)i * S3E_SIZE;
        Key k = { rd64(e, S3E_KLO), rd64(e, S3E_KHI) };
        Key want = ghost ? gq[at] : mq[at].k;
        CHECK(keq(k, want), "cap %u %s[%u] key %lx:%lx, model %lx:%lx", r->cap, name, at,
              (unsigned long)k.hi, (unsigned long)k.lo, (unsigned long)want.hi, (unsigned long)want.lo);
        CHECK(rd32(e, S3E_PREV) == prev, "cap %u %s[%u] prev link", r->cap, name, at);
        if (!ghost) {
            CHECK(i == mq[at].slot, "cap %u %s[%u] slot %u, model %u", r->cap, name, at, i, mq[at].slot);
            CHECK(e[S3E_FREQ] == mq[at].freq, "cap %u %s[%u] freq %u, model %u", r->cap, name, at,
                  e[S3E_FREQ], mq[at].freq);
            CHECK(rd32(e, S3E_PIN) == mq[at].pin, "cap %u %s[%u] pin", r->cap, name, at);
            CHECK(e[S3E_QUEUE] == (qoff == S3_SQ ? Q_SMALL : Q_MAIN), "cap %u %s[%u] queue tag",
                  r->cap, name, at);
            CHECK(s3_peek(r->ctx, k.lo, k.hi) == i, "cap %u %s[%u] not indexed", r->cap, name, at);
        } else {
            CHECK(i >= r->cap && i < r->cap + rd32(r->ctx, S3_GCAP), "cap %u G[%u] record %u", r->cap, at, i);
            CHECK(s3_peek(r->ctx, k.lo, k.hi) == S3_NONE, "cap %u G[%u] key resident", r->cap, at);
        }
        prev = i;
        i = rd32(e, S3E_NEXT);
        at++;
    }
    CHECK(i == S3_NONE && at == n, "cap %u %s length", r->cap, name);
    CHECK(rd32(r->ctx, qoff + 4) == prev, "cap %u %s tail", r->cap, name);
}

static void compare(Rig *r)
{
    Model *md = &r->md;
    CHECK(s3_count(r->ctx) == model_count(md), "cap %u count %u, model %u", r->cap,
          s3_count(r->ctx), model_count(md));
    CHECK(rd32(r->ctx, S3_EPOCH) == md->epoch, "cap %u epoch", r->cap);
    walk(r, S3_SQ, 0, md->s, NULL, md->ns, "S");
    walk(r, S3_MQ, 0, md->m, NULL, md->nm, "M");
    walk(r, S3_GQ, 1, NULL, md->g, md->ng, "G");
}

/* Library and model operations side by side. */
static uint32_t op_get(Rig *r, Key k)
{
    uint32_t slot = s3_get(r->ctx, k.lo, k.hi);
    MEnt *e = model_find(&r->md, k, NULL, NULL, NULL);
    CHECK(slot == (e ? e->slot : S3_NONE), "cap %u get slot %u, model %u", r->cap, slot,
          e ? e->slot : S3_NONE);
    if (e && e->freq < 3) e->freq++;
    return slot;
}
static uint32_t op_evict(Rig *r, Key *out)
{
    Key got = { ~0ull, ~0ull };
    MEnt v;
    uint32_t slot = s3_evict(r->ctx, &got);
    int have = model_evict(&r->md, &v);
    CHECK(slot == (have ? v.slot : S3_NONE), "cap %u evict slot %u, model %u", r->cap, slot,
          have ? v.slot : S3_NONE);
    if (have) CHECK(keq(got, v.k), "cap %u evicted key %lx, model %lx", r->cap,
                    (unsigned long)got.lo, (unsigned long)v.k.lo);
    if (out) *out = got;
    return slot;
}
static uint32_t op_insert(Rig *r, Key k)
{
    uint32_t slot = s3_insert(r->ctx, k.lo, k.hi);
    if (model_find(&r->md, k, NULL, NULL, NULL)) {
        CHECK(slot == S3_EXISTS, "cap %u insert of resident key: %u", r->cap, slot);
        return slot;
    }
    if (model_count(&r->md) == r->cap) {
        CHECK(slot == S3_NONE, "cap %u insert into full cache: %u", r->cap, slot);
        return slot;
    }
    CHECK(slot < r->cap, "cap %u insert slot %u", r->cap, slot);
    model_insert(&r->md, k, slot);
    return slot;
}
static uint32_t op_remove(Rig *r, Key k)
{
    MEnt *q; uint32_t *n, at;
    uint32_t slot = s3_remove(r->ctx, k.lo, k.hi);
    MEnt *e = model_find(&r->md, k, &q, &n, &at);
    CHECK(slot == (e ? e->slot : S3_NONE), "cap %u remove slot %u", r->cap, slot);
    if (e) take(q, n, at);
    return slot;
}
static void op_pin(Rig *r, Key k, uint32_t mode)
{
    MEnt *e = model_find(&r->md, k, NULL, NULL, NULL);
    if (!e) return;
    CHECK(s3_pin(r->ctx, e->slot, mode) == 0, "cap %u pin", r->cap);
    e->pin = mode == S3_UNPIN ? 0 : mode == S3_PIN_EPOCH ? r->md.epoch : S3_PIN_HELD;
}
static void op_epoch(Rig *r)
{
    s3_epoch_advance(r->ctx);
    r->md.epoch++;
}
/* Miss path of a cache owner: evict when full, then insert. */
static void op_access(Rig *r, Key k)
{
    if (op_get(r, k) != S3_NONE) return;
    if (model_count(&r->md) == r->cap && op_evict(r, NULL) == S3_NONE) return;
    op_insert(r, k);
}

static uint64_t rng = 0x243F6A8885A308D3ull;
static uint64_t next(void)
{
    rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
    return rng;
}
static Key key(uint64_t lo, uint64_t hi) { Key k = { lo, hi }; return k; }

static void randomized(uint32_t cap, int ops)
{
    static Rig r;
    rig_init(&r, cap);
    uint32_t span = cap * 4 + 3;
    for (int i = 0; i < ops; i++) {
        uint64_t x = next();
        /* skewed keys: product of two uniforms; hi varies so 128-bit keys
         * that share key_lo stay distinct */
        uint64_t a = (x & 0xFFFF) * ((x >> 16) & 0xFFFF);
        Key k = key(a * span >> 32, (x >> 40) & 3);
        uint32_t c = (uint32_t)(x >> 48) % 100;
        if (c < 70) op_access(&r, k);
        else if (c < 76) { (void)s3_peek(r.ctx, k.lo, k.hi); }
        else if (c < 81) op_remove(&r, k);
        else if (c < 85) op_pin(&r, k, S3_PIN_HOLD);
        else if (c < 90) op_pin(&r, k, S3_UNPIN);
        else if (c < 94) op_pin(&r, k, S3_PIN_EPOCH);
        else if (c < 96) op_epoch(&r);
        else if (c < 98) op_evict(&r, NULL);
        else op_insert(&r, k);
        compare(&r);
        if (failures) {
            fprintf(stderr, "s3fifo_cache_test: randomized cap %u failed at op %d\n", cap, i);
            exit(1);
        }
    }
}

static void published_cases(void)
{
    static Rig r;
    Key out;

    /* Geometry: ceil(10%) small target, ghost as large as M, buffer size. */
    CHECK(s3_bytes(1) == 0 && s3_bytes((1u << 24) + 1) == 0, "out-of-range capacity accepted");
    CHECK(s3_bytes(128) == (128 + 115) * 32 + 512 * 8, "s3_bytes(128) = %lu",
          (unsigned long)s3_bytes(128));
    CHECK(s3_init(r.ctx, NULL, 8) == 1 && s3_init(r.ctx, r.ctx, 1) == 1, "invalid init accepted");
    rig_init(&r, 20);
    CHECK(rd32(r.ctx, S3_STARGET) == 2 && rd32(r.ctx, S3_GCAP) == 18, "cap 20 geometry");

    /* One-hit wonders leave through S into G; re-used keys reach M and stay. */
    for (uint64_t k = 1; k <= 18; k++) op_access(&r, key(k, 0));
    for (uint64_t k = 1; k <= 18; k++) op_access(&r, key(k, 0));
    for (uint64_t k = 100; k < 400; k++) op_access(&r, key(k, 0));
    compare(&r);
    for (uint64_t k = 1; k <= 18; k++) {
        uint32_t s = s3_peek(r.ctx, k, 0);
        CHECK(s != S3_NONE, "re-used key %lu evicted by one-hit wonders", (unsigned long)k);
        if (s != S3_NONE)
            CHECK(r.buf[(size_t)s * S3E_SIZE + S3E_QUEUE] == Q_MAIN, "re-used key %lu not in M",
                  (unsigned long)k);
    }
    CHECK(r.md.ng == 18 && keq(r.md.g[0], key(397, 0)), "ghost holds the newest one-hit keys");

    /* A ghost hit is admitted straight into M. */
    op_access(&r, key(390, 0));
    uint32_t s = s3_peek(r.ctx, 390, 0);
    CHECK(s != S3_NONE && r.buf[(size_t)s * S3E_SIZE + S3E_QUEUE] == Q_MAIN, "ghost hit not in M");
    compare(&r);
    /* A key never seen enters S. */
    op_access(&r, key(5000, 0));
    s = s3_peek(r.ctx, 5000, 0);
    CHECK(s != S3_NONE && r.buf[(size_t)s * S3E_SIZE + S3E_QUEUE] == Q_SMALL, "new key not in S");

    /* peek leaves the frequency alone; get caps it at 3. */
    uint8_t f0 = r.buf[(size_t)s * S3E_SIZE + S3E_FREQ];
    s3_peek(r.ctx, 5000, 0);
    CHECK(r.buf[(size_t)s * S3E_SIZE + S3E_FREQ] == f0, "peek changed frequency");
    for (int i = 0; i < 6; i++) op_get(&r, key(5000, 0));
    CHECK(r.buf[(size_t)s * S3E_SIZE + S3E_FREQ] == 3, "frequency not capped at 3");
    compare(&r);

    /* Main reinsertion spends one unit per pass: with cap 2 (S target 1),
     * a freq-3 M entry survives three evictions of newer keys. */
    rig_init(&r, 2);
    op_access(&r, key(1, 0));
    for (int i = 0; i < 3; i++) op_get(&r, key(1, 0));
    op_access(&r, key(2, 0));
    op_access(&r, key(3, 0));               /* S over target: 1 (freq 3) promoted */
    compare(&r);
    for (uint64_t k = 3; k < 9; k++) op_access(&r, key(k, 0));
    compare(&r);

    /* Pinned entries are never evicted; all pinned -> no reclaimable entry. */
    rig_init(&r, 16);
    for (uint64_t k = 1; k <= 16; k++) op_access(&r, key(k, 7));
    for (uint64_t k = 1; k <= 16; k += 2) op_pin(&r, key(k, 7), S3_PIN_HOLD);
    for (uint64_t k = 100; k < 600; k++) {
        op_access(&r, key(k, 7));
        if (k % 3 == 0) op_get(&r, key(k - 1, 7));
    }
    compare(&r);
    for (uint64_t k = 1; k <= 16; k += 2)
        CHECK(s3_peek(r.ctx, k, 7) != S3_NONE, "held key %lu evicted", (unsigned long)k);
    for (uint64_t k = 2; k <= 16; k += 2)
        CHECK(s3_peek(r.ctx, k, 7) == S3_NONE, "unpinned key %lu survived the churn", (unsigned long)k);
    rig_init(&r, 8);
    for (uint64_t k = 1; k <= 8; k++) {
        op_access(&r, key(k, 0));
        op_pin(&r, key(k, 0), k & 1 ? S3_PIN_HOLD : S3_PIN_EPOCH);
    }
    CHECK(op_evict(&r, &out) == S3_NONE, "evicted from an all-pinned cache");
    CHECK(op_insert(&r, key(99, 0)) == S3_NONE, "insert into a full cache succeeded");
    op_epoch(&r);                           /* epoch pins released */
    uint32_t v = op_evict(&r, &out);
    CHECK(v != S3_NONE && (out.lo & 1) == 0, "epoch pin not released (victim %lu)",
          (unsigned long)out.lo);
    compare(&r);
    CHECK(s3_pin(r.ctx, v, S3_PIN_HOLD) == 1 && s3_pin(r.ctx, 8, S3_PIN_HOLD) == 1,
          "pin of a free or out-of-range slot accepted");
    CHECK(s3_pin(r.ctx, s3_peek(r.ctx, 1, 0), 3) == 1, "unknown pin mode accepted");

    /* Remove is an invalidation: the key does not enter G. */
    rig_init(&r, 10);
    op_access(&r, key(1, 0));
    op_remove(&r, key(1, 0));
    CHECK(r.md.ng == 0 && rd32(r.ctx, S3_GQ + 8) == 0, "removed key entered G");
    CHECK(op_remove(&r, key(1, 0)) == S3_NONE, "second remove found the key");
    op_insert(&r, key(1, 0));
    CHECK(op_insert(&r, key(1, 0)) == S3_EXISTS, "duplicate insert accepted");
    compare(&r);

    /* Epoch wrap clears stale epoch pins and keeps held ones. */
    rig_init(&r, 4);
    op_access(&r, key(1, 0));
    op_access(&r, key(2, 0));
    op_pin(&r, key(1, 0), S3_PIN_EPOCH);
    op_pin(&r, key(2, 0), S3_PIN_HOLD);
    *(uint32_t *)(r.ctx + S3_EPOCH) = 0xFFFFFFFEu;
    r.md.epoch = 0xFFFFFFFEu;
    op_pin(&r, key(1, 0), S3_PIN_EPOCH);
    s3_epoch_advance(r.ctx);
    r.md.epoch = 1;
    r.md.s[0].pin = r.md.s[0].pin == S3_PIN_HELD ? S3_PIN_HELD : 0;
    r.md.s[1].pin = r.md.s[1].pin == S3_PIN_HELD ? S3_PIN_HELD : 0;
    compare(&r);

    /* Re-init empties the cache. */
    CHECK(s3_init(r.ctx, r.buf, 4) == 0 && s3_count(r.ctx) == 0 &&
          s3_peek(r.ctx, 2, 0) == S3_NONE, "re-init kept entries");
}

int main(void)
{
    published_cases();
    static const uint32_t caps[] = { 2, 3, 5, 10, 16, 64, 257 };
    for (size_t i = 0; i < sizeof caps / sizeof *caps; i++)
        randomized(caps[i], caps[i] < 64 ? 20000 : 60000);
    if (failures) {
        fprintf(stderr, "s3fifo_cache_test: %d failure(s)\n", failures);
        return 1;
    }
    printf("s3fifo_cache_test: ok\n");
    return 0;
}
