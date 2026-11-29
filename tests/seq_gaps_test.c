/* seq_gaps_test.c - lib/net/seq_gaps against a byte-coverage reference.
 *
 * The reference keeps, for a ring of sequence positions around the base, a
 * covered flag and the time of the last insert that covered each byte. After
 * every operation the test walks the node layout of seq_gaps.inc and checks:
 * red-black invariants (CLRS ch. 13: black root, no red-red edge, equal black
 * height, parent links), BST order by serial offset from base, disjoint
 * non-adjacent ranges equal to the reference's maximal covered runs, the
 * recency list and free list partitioning the node array, and SACK output
 * (RFC 2018 section 4: most recent range first, then descending recency).
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct sg_node {
    uint32_t left, right, parent, newer, older, start, end;
    uint8_t color, pad[3];
};
struct sg_hdr {
    uint8_t *nodes;
    uint32_t root, free, count, cap;
};
_Static_assert(sizeof(struct sg_node) == 32, "SGN_SIZE");
_Static_assert(sizeof(struct sg_hdr) == 24, "SG_HDR_SIZE");

enum { SG_OK = 0, SG_ENOMEM = 1, SG_EINVAL = 2 };
enum { SG_BLACK = 0, SG_RED = 1 };
#define SG_CAP_MAX (0xFFFFFFFFu / 32 - 1)

uint32_t seq_gaps_init(struct sg_hdr *h, void *nodes, uint32_t cap);
uint32_t seq_gaps_insert(struct sg_hdr *h, uint32_t base, uint32_t start, uint32_t end);
struct sg_node *seq_gaps_first(struct sg_hdr *h);
void seq_gaps_remove_below(struct sg_hdr *h, uint32_t seq);
uint32_t seq_gaps_sack(struct sg_hdr *h, uint32_t *out, uint32_t max);
uint32_t seq_gaps_count(struct sg_hdr *h);
void seq_gaps_clear(struct sg_hdr *h);

static const char *ctx = "";
static long op_no;

static void die(const char *what)
{
    fprintf(stderr, "FAIL [%s] op %ld: %s\n", ctx, op_no, what);
    exit(1);
}
#define CHECK(c, what) do { if (!(c)) die(what); } while (0)

static uint64_t rng_state;
static uint32_t rnd(void)
{
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 7;
    rng_state ^= rng_state << 17;
    return (uint32_t)(rng_state >> 16);
}
static uint32_t rnd_below(uint32_t n) { return (uint32_t)(((uint64_t)rnd() * n) >> 32); }

/* ---- reference ---------------------------------------------------------- */

#define RING (1u << 16)
#define RMASK (RING - 1)
static uint8_t cov[RING];
static uint32_t rec[RING];
static uint32_t mbase, mtime, window;

struct run { uint32_t start, end, recency; };
static struct run runs[RING];
static uint32_t nruns;

static void model_runs(void)
{
    nruns = 0;
    for (uint32_t i = 0; i <= window;) {
        uint32_t p = (mbase + i) & RMASK;
        if (!cov[p]) { i++; continue; }
        uint32_t j = i, r = 0;
        while (j <= window && cov[(mbase + j) & RMASK]) {
            if (rec[(mbase + j) & RMASK] > r) r = rec[(mbase + j) & RMASK];
            j++;
        }
        runs[nruns++] = (struct run){mbase + i, mbase + j, r};
        i = j;
    }
}

static int touches(int64_t rs, int64_t re)
{
    for (int64_t i = rs - 1; i <= re; i++)
        if (i >= 0 && cov[(mbase + (uint32_t)i) & RMASK]) return 1;
    return 0;
}

/* Expected status of insert, applying it to the reference on success. */
static uint32_t model_insert(uint32_t start, uint32_t end, uint32_t count, uint32_t cap)
{
    uint32_t len = end - start;
    if (len == 0 || len >= 0x80000000u) return SG_EINVAL;
    int64_t rs = (int32_t)(start - mbase);
    int64_t re = rs + len;
    if (re <= 0) return SG_OK;
    if (re > 0x7FFFFFFF) return SG_EINVAL;
    if (rs < 0) rs = 0;
    if (re > window) die("generator exceeded the reference window");
    if (!touches(rs, re) && count == cap) return SG_ENOMEM;
    mtime++;
    for (int64_t i = rs; i < re; i++) {
        cov[(mbase + (uint32_t)i) & RMASK] = 1;
        rec[(mbase + (uint32_t)i) & RMASK] = mtime;
    }
    return SG_OK;
}

static void model_advance(uint32_t seq)
{
    uint32_t d = seq - mbase;
    if (d >= RING) {
        memset(cov, 0, sizeof cov);
        memset(rec, 0, sizeof rec);
    } else {
        /* A range straddling seq is trimmed, not replaced: it keeps the
         * recency of every segment merged into it, including trimmed bytes. */
        if (d && cov[seq & RMASK]) {
            uint32_t r = rec[seq & RMASK];
            for (uint32_t i = d; i-- && cov[(mbase + i) & RMASK];)
                if (rec[(mbase + i) & RMASK] > r) r = rec[(mbase + i) & RMASK];
            rec[seq & RMASK] = r;
        }
        for (uint32_t i = 0; i < d; i++) {
            cov[(mbase + i) & RMASK] = 0;
            rec[(mbase + i) & RMASK] = 0;
        }
    }
    mbase = seq;
}

/* ---- structural validation ---------------------------------------------- */

static struct sg_hdr hdr;
static uint8_t *mark;       /* per slot: 1 tree, 2 free */
static struct run walk[RING];
static uint32_t nwalk;

static struct sg_node *N(uint32_t off) { return (struct sg_node *)(hdr.nodes + off); }

static int slot_ok(uint32_t off)
{
    return off != 0 && off % 32 == 0 && off / 32 <= hdr.cap;
}

/* Returns black height; appends ranges in order. */
static int walk_tree(uint32_t n, uint32_t parent, int depth)
{
    if (n == 0) return 1;
    CHECK(depth < 128, "tree too deep");
    CHECK(slot_ok(n), "tree link out of range");
    CHECK(mark[n / 32] == 0, "tree node reached twice");
    mark[n / 32] = 1;
    struct sg_node *x = N(n);
    CHECK(x->parent == parent, "parent link");
    CHECK(x->color == SG_BLACK || x->color == SG_RED, "color value");
    if (x->color == SG_RED) {
        CHECK(N(x->left)->color == SG_BLACK || x->left == 0, "red left child");
        CHECK(x->right == 0 || N(x->right)->color == SG_BLACK, "red right child");
    }
    int bl = walk_tree(x->left, n, depth + 1);
    uint32_t rs = x->start - mbase, re = x->end - mbase;
    CHECK(rs < re, "empty or inverted range");
    CHECK(re <= 0x7FFFFFFFu, "range beyond the serial window");
    if (nwalk) CHECK(walk[nwalk - 1].end - mbase < rs, "ranges overlap or touch");
    walk[nwalk++] = (struct run){x->start, x->end, 0};
    int br = walk_tree(x->right, n, depth + 1);
    CHECK(bl == br, "black height");
    return bl + (x->color == SG_BLACK);
}

static void validate(uint32_t cap)
{
    memset(mark, 0, cap + 1);
    nwalk = 0;
    struct sg_node *s = N(0);
    CHECK(hdr.cap == cap, "cap changed");
    CHECK(s->color == SG_BLACK, "sentinel color");
    CHECK(s->left == 0 && s->right == 0, "sentinel children written");
    if (hdr.root) CHECK(N(hdr.root)->color == SG_BLACK, "red root");
    walk_tree(hdr.root, 0, 0);
    CHECK(nwalk == hdr.count, "count != tree size");
    CHECK(seq_gaps_count(&hdr) == hdr.count, "seq_gaps_count");

    /* recency list: circular through the sentinel, exactly the tree nodes */
    uint32_t prev = 0, seen = 0;
    for (uint32_t n = s->older; n; n = N(n)->older) {
        CHECK(slot_ok(n) && mark[n / 32] == 1, "recency list holds a non-tree node");
        CHECK(N(n)->newer == prev, "recency newer link");
        mark[n / 32] = 3;
        prev = n;
        CHECK(++seen <= hdr.count, "recency list too long");
    }
    CHECK(seen == hdr.count, "recency list misses a node");
    CHECK(s->newer == prev, "recency tail");

    /* free list: every other slot exactly once */
    uint32_t nfree = 0;
    for (uint32_t n = hdr.free; n; n = N(n)->older) {
        CHECK(slot_ok(n) && mark[n / 32] == 0, "free list holds a live or repeated node");
        mark[n / 32] = 2;
        CHECK(++nfree <= cap, "free list too long");
    }
    CHECK(nfree + hdr.count == cap, "nodes leaked");

    /* contents against the reference */
    model_runs();
    CHECK(nruns == nwalk, "range count differs from reference");
    for (uint32_t i = 0; i < nruns; i++)
        CHECK(runs[i].start == walk[i].start && runs[i].end == walk[i].end,
              "range differs from reference");

    struct sg_node *f = seq_gaps_first(&hdr);
    if (nruns == 0) CHECK(f == NULL, "first on empty set");
    else CHECK(f && f->start == runs[0].start && f->end == runs[0].end, "first");

    /* SACK: descending recency (the reference's last-covering insert time) */
    static struct run order[RING];
    memcpy(order, runs, nruns * sizeof *runs);
    for (uint32_t i = 1; i < nruns; i++) {
        struct run t = order[i];
        uint32_t j = i;
        while (j && order[j - 1].recency < t.recency) { order[j] = order[j - 1]; j--; }
        order[j] = t;
    }
    for (uint32_t i = 1; i < nruns; i++)
        CHECK(order[i - 1].recency != order[i].recency, "reference recency tie");
    uint32_t max = rnd_below(6);
    if (rnd_below(8) == 0) max = nruns + 2;
    static uint32_t out[2 * RING + 4];
    uint32_t canary = 0xA5A5A5A5u;
    for (uint32_t i = 0; i < 2 * max + 2; i++) out[i] = canary;
    uint32_t got = seq_gaps_sack(&hdr, out, max);
    uint32_t want = nruns < max ? nruns : max;
    CHECK(got == want, "sack block count");
    for (uint32_t i = 0; i < want; i++)
        CHECK(out[2 * i] == order[i].start && out[2 * i + 1] == order[i].end, "sack block order");
    CHECK(out[2 * want] == canary && out[2 * want + 1] == canary, "sack wrote past its blocks");
}

/* ---- randomized runs ---------------------------------------------------- */

struct config {
    const char *name;
    uint32_t cap, window, base, maxlen, ops;
    int must_wrap;
};

static void run_config(const struct config *c, uint64_t seed)
{
    ctx = c->name;
    rng_state = seed;
    window = c->window;
    mbase = c->base;
    mtime = 0;
    memset(cov, 0, sizeof cov);
    memset(rec, 0, sizeof rec);
    uint8_t *nodes = malloc((size_t)(c->cap + 1) * 32);
    mark = malloc(c->cap + 1);
    CHECK(nodes && mark, "malloc");
    memset(nodes, 0x5C, (size_t)(c->cap + 1) * 32);  /* init must not rely on zeroed memory */
    CHECK(seq_gaps_init(&hdr, nodes, c->cap) == SG_OK, "init");
    validate(c->cap);

    uint64_t travel = 0;
    long nomem = 0, merges = 0, inserts = 0, wraps = 0;
    uint32_t peak = 0;
    for (op_no = 0; op_no < c->ops; op_no++) {
        uint32_t k = rnd_below(1000);
        uint32_t old_base = mbase;
        if (k < 700) {
            /* segment starting up to 64 bytes below base, ending inside the window */
            int32_t rs = (int32_t)rnd_below(window + 64) - 64;
            uint32_t len = 1 + rnd_below(c->maxlen);
            if ((int64_t)rs + len > window) len = (uint32_t)(window - rs);
            if (len == 0) continue;
            uint32_t start = mbase + (uint32_t)rs, end = start + len;
            uint32_t before = hdr.count;
            uint32_t want = model_insert(start, end, hdr.count, c->cap);
            uint32_t got = seq_gaps_insert(&hdr, mbase, start, end);
            CHECK(got == want, "insert status");
            nomem += got == SG_ENOMEM;
            inserts += got == SG_OK;
            merges += got == SG_OK && hdr.count < before;
        } else if (k < 850) {
            /* deliver the in-order prefix */
            struct sg_node *f = seq_gaps_first(&hdr);
            if (f && f->start == mbase) {
                uint32_t e = f->end;
                travel += e - mbase;
                seq_gaps_remove_below(&hdr, e);
                model_advance(e);
            }
        } else if (k < 968) {
            uint32_t d = rnd_below(c->maxlen * 4 + 1);
            travel += d;
            seq_gaps_remove_below(&hdr, mbase + d);
            model_advance(mbase + d);
        } else if (k < 970) {
            /* a jump past everything stored (any serial distance below 2^31);
             * when it can, land just below 2^32 so later small steps wrap */
            uint32_t d = window + 1 + rnd_below(0x7FFFFFFFu - window - 1);
            uint32_t near_wrap = (0u - 1 - rnd_below(256)) - mbase;
            if (near_wrap > window && near_wrap < 0x80000000u) d = near_wrap;
            travel += d;
            seq_gaps_remove_below(&hdr, mbase + d);
            model_advance(mbase + d);
        } else if (k < 990) {
            /* wholly delivered duplicate: accepted, changes nothing */
            uint32_t len = 1 + rnd_below(c->maxlen);
            uint32_t back = len + rnd_below(1000);
            CHECK(seq_gaps_insert(&hdr, mbase, mbase - back, mbase - back + len) == SG_OK,
                  "delivered duplicate");
        } else if (k < 993) {
            seq_gaps_clear(&hdr);
            memset(cov, 0, sizeof cov);
            memset(rec, 0, sizeof rec);
        }
        /* wraparound by small steps (not jumps), so ranges straddle 2^32 */
        if (mbase < old_base && !(k >= 968 && k < 970)) wraps++;
        if (hdr.count > peak) peak = hdr.count;
        validate(c->cap);
    }
    if (c->must_wrap) CHECK(wraps > 0, "run did not cross 2^32 in small steps");
    CHECK(inserts > c->ops / 20, "too few successful inserts");
    if (c->cap > 1) CHECK(merges > 0, "no insert merged ranges");
    if (c->cap <= 16) CHECK(nomem > 0, "exhaustion never reached");
    fprintf(stdout, "%s: %ld inserts, %ld merges, %ld ENOMEM, peak %u ranges, %ld small-step wraps, travel %llu\n",
            c->name, inserts, merges, nomem, peak, wraps, (unsigned long long)travel);
    free(nodes);
    free(mark);
}

/* ---- deterministic cases ------------------------------------------------ */

static void fresh(uint32_t cap, uint32_t base, uint32_t win)
{
    static uint8_t nodes[(4096 + 1) * 32];
    static uint8_t marks[4096 + 1];
    mark = marks;
    window = win;
    mbase = base;
    mtime = 0;
    memset(cov, 0, sizeof cov);
    memset(rec, 0, sizeof rec);
    CHECK(seq_gaps_init(&hdr, nodes, cap) == SG_OK, "init");
}

static void ins(uint32_t cap, uint32_t s, uint32_t e, uint32_t want)
{
    uint32_t m = model_insert(s, e, hdr.count, cap);
    CHECK(m == want, "deterministic case: reference disagrees with the expected status");
    CHECK(seq_gaps_insert(&hdr, mbase, s, e) == want, "deterministic insert status");
    validate(cap);
}

static void expect_sack(const uint32_t *pairs, uint32_t n)
{
    uint32_t out[16];
    CHECK(seq_gaps_sack(&hdr, out, 4) == n, "sack count");
    for (uint32_t i = 0; i < 2 * n; i++) CHECK(out[i] == pairs[i], "sack contents");
}

static void deterministic(void)
{
    static uint8_t probe[64];
    ctx = "init";
    op_no = 0;
    CHECK(seq_gaps_init(&hdr, probe, 0) == SG_EINVAL, "cap 0 accepted");
    CHECK(seq_gaps_init(&hdr, NULL, 4) == SG_EINVAL, "null nodes accepted");
    CHECK(seq_gaps_init(&hdr, probe, SG_CAP_MAX + 1) == SG_EINVAL, "cap above SG_CAP_MAX accepted");

    /* SACK order and merging across 2^32. */
    ctx = "sack-order";
    uint32_t b = 0xFFFFFF00u;
    fresh(8, b, 1024);
    ins(8, b + 100, b + 200, SG_OK);               /* A: 0xFFFFFF64..0x00000008 */
    ins(8, b + 300, b + 400, SG_OK);               /* B */
    ins(8, b + 500, b + 600, SG_OK);               /* C */
    {
        uint32_t w[] = {b + 500, b + 600, b + 300, b + 400, b + 100, b + 200};
        expect_sack(w, 3);
    }
    ins(8, b + 150, b + 160, SG_OK);               /* duplicate inside A: A most recent */
    {
        uint32_t w[] = {b + 100, b + 200, b + 500, b + 600, b + 300, b + 400};
        expect_sack(w, 3);
    }
    ins(8, b + 400, b + 500, SG_OK);               /* bridge B..C exactly (both adjacent) */
    CHECK(hdr.count == 2, "adjacent bridge did not merge");
    {
        uint32_t w[] = {b + 300, b + 600, b + 100, b + 200};
        expect_sack(w, 2);
    }
    ins(8, b + 50, b + 700, SG_OK);                /* swallow everything */
    CHECK(hdr.count == 1, "covering insert did not absorb all");
    {
        uint32_t w[] = {b + 50, b + 700};
        expect_sack(w, 1);
    }
    CHECK(seq_gaps_sack(&hdr, NULL, 0) == 0, "sack max 0");
    seq_gaps_remove_below(&hdr, b + 300);           /* trim a straddling range */
    model_advance(b + 300);
    validate(8);
    CHECK(seq_gaps_first(&hdr)->start == b + 300, "trim start");

    /* Exhaustion: a full set refuses only inserts that need a node. */
    ctx = "exhaustion";
    fresh(4, 0x7FFFFFF0u, 1024);
    b = mbase;
    for (uint32_t i = 0; i < 4; i++) ins(4, b + 10 + 20 * i, b + 15 + 20 * i, SG_OK);
    CHECK(hdr.free == 0, "free list not empty at capacity");
    ins(4, b + 100, b + 101, SG_ENOMEM);           /* isolated: refused, set unchanged */
    ins(4, b + 0, b + 5, SG_ENOMEM);
    ins(4, b + 15, b + 17, SG_OK);                 /* adjacent to a range: merges */
    ins(4, b + 12, b + 13, SG_OK);                 /* covered duplicate */
    ins(4, b + 17, b + 30, SG_OK);                 /* bridges two ranges: frees a node */
    CHECK(hdr.count == 3, "bridge at capacity");
    ins(4, b + 100, b + 101, SG_OK);               /* the freed node is reusable */
    ins(4, b + 200, b + 201, SG_ENOMEM);
    seq_gaps_clear(&hdr);
    memset(cov, 0, sizeof cov);
    memset(rec, 0, sizeof rec);
    validate(4);
    for (uint32_t i = 0; i < 4; i++) ins(4, b + 300 + 3 * i, b + 301 + 3 * i, SG_OK);
    ins(4, b + 400, b + 401, SG_ENOMEM);

    /* Contract bounds of the serial window. */
    ctx = "bounds";
    fresh(8, 0xFFFFFFF0u, 1024);
    b = mbase;
    CHECK(seq_gaps_insert(&hdr, b, b + 5, b + 5) == SG_EINVAL, "empty range");
    CHECK(seq_gaps_insert(&hdr, b, b, b + 0x80000000u) == SG_EINVAL, "length 2^31");
    CHECK(seq_gaps_insert(&hdr, b, b + 10, b + 5) == SG_EINVAL, "inverted range");
    CHECK(seq_gaps_insert(&hdr, b, b + 0x7FFFFF00u, b + 0x80000000u) == SG_EINVAL,
          "end at base + 2^31");
    CHECK(seq_gaps_insert(&hdr, b, b - 100, b) == SG_OK, "delivered range");
    CHECK(hdr.count == 0, "delivered range stored");
    CHECK(seq_gaps_insert(&hdr, b, b + 0x7FFFFF00u, b + 0x7FFFFFFFu) == SG_OK, "window edge");
    CHECK(seq_gaps_insert(&hdr, b, b - 20, b + 10) == SG_OK, "clipped range");
    CHECK(hdr.count == 2 && seq_gaps_first(&hdr)->start == b, "clip to base");
    {
        uint32_t w[] = {b, b + 10, b + 0x7FFFFF00u, b + 0x7FFFFFFFu};
        expect_sack(w, 2);
    }
    seq_gaps_remove_below(&hdr, b + 0x7FFFFFFEu);
    CHECK(hdr.count == 1 && seq_gaps_first(&hdr)->start == b + 0x7FFFFFFEu, "far trim");
    seq_gaps_remove_below(&hdr, b + 0x7FFFFFFFu);
    CHECK(hdr.count == 0 && seq_gaps_first(&hdr) == NULL, "remove to window edge");

    /* Many single-byte gaps: a deep tree, then ascending and descending removal. */
    ctx = "deep";
    fresh(4096, 0xFFFFE000u, 8200);
    b = mbase;
    for (uint32_t i = 0; i < 4096; i++) {
        uint32_t s = b + 2 * ((i * 2654435761u) % 4096) + 1;   /* odd offsets, shuffled */
        CHECK(model_insert(s, s + 1, hdr.count, 4096) == SG_OK, "deep reference");
        CHECK(seq_gaps_insert(&hdr, mbase, s, s + 1) == SG_OK, "deep insert");
        if ((i & 63) == 0) validate(4096);
    }
    validate(4096);
    CHECK(hdr.count == 4096 && hdr.free == 0, "deep count");
    ins(4096, b + 8193, b + 8194, SG_ENOMEM);
    ins(4096, b + 2, b + 3, SG_OK);                /* fills one hole: merges two ranges */
    for (uint32_t d = 0; d < 8200; d += 37) {
        seq_gaps_remove_below(&hdr, b + d);
        model_advance(b + d);
        validate(4096);
    }
}

int main(void)
{
    deterministic();
    static const struct config cfgs[] = {
        {"wrap-mixed", 512, 2048, 0xFFFFF000u, 48, 60000, 1},
        {"wrap-small-gaps", 1024, 4096, 0xFFFFFF00u, 4, 30000, 1},
        {"exhaust-8", 8, 1024, 0x7FFFFF80u, 24, 60000, 0},
        {"exhaust-1", 1, 256, 0xFFFFFFFFu, 16, 30000, 0},
        {"zero-base", 64, 1024, 0, 64, 60000, 0},
        {"deep-window", 2048, 16384, 0xFFFFFC00u, 3, 15000, 1},
    };
    for (size_t i = 0; i < sizeof cfgs / sizeof cfgs[0]; i++)
        run_config(&cfgs[i], 0x9E3779B97F4A7C15ull ^ (i * 0x2545F4914F6CDD1Dull));
    printf("seq_gaps: ok\n");
    return 0;
}
