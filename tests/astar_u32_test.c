#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

typedef struct {
    uint64_t V;
    const uint64_t *offsets;
    const uint32_t *targets;
    const uint32_t *weights;
    const uint32_t *heur;
} AstarGraph;

typedef struct {
    uint64_t *dist;
    uint32_t *parent;
    uint8_t *closed;
    uint64_t *keys;
    uint32_t *nodes;
    uint32_t *pos;
    uint64_t gen;
    uint64_t path_len;
} AstarWork;

extern uint32_t astar_u32(const AstarGraph *, uint32_t, uint32_t, AstarWork *,
                          uint32_t *, uint64_t);

#define MAXV 40
#define MAXE 256

typedef struct {
    uint64_t V;
    uint64_t offsets[MAXV + 1];
    uint32_t targets[MAXE];
    uint32_t weights[MAXE];
    uint64_t E;
} GB;

typedef struct {
    uint64_t dist[MAXV];
    uint32_t parent[MAXV];
    uint8_t closed[MAXV];
    uint64_t keys[MAXV];
    uint32_t nodes[MAXV];
    uint32_t pos[MAXV];
    uint64_t gen, path_len;
} WB;

typedef struct {
    WB b;
    AstarWork w;
    uint32_t path[MAXV + 8];
} Ctx;

static unsigned failures;
#define CHECK(c, m) do { \
    if (!(c)) { fprintf(stderr, "FAIL: %s (line %d)\n", (m), __LINE__); failures++; } \
} while (0)

_Static_assert(sizeof(AstarGraph) == 40, "graph layout");
_Static_assert(sizeof(AstarWork) == 64, "work layout");
_Static_assert(offsetof(AstarWork, gen) == 48, "gen offset");
_Static_assert(offsetof(AstarWork, path_len) == 56, "path_len offset");

static void ctx_init(Ctx *c) {
    memset(c, 0, sizeof *c);
    c->w.dist = c->b.dist;
    c->w.parent = c->b.parent;
    c->w.closed = c->b.closed;
    c->w.keys = c->b.keys;
    c->w.nodes = c->b.nodes;
    c->w.pos = c->b.pos;
}

/* Precomputed heuristic tables, one u32 per vertex. */
static const uint32_t h_zero[MAXV];
static uint32_t h_max[MAXV];
static const uint32_t h_over[MAXV] = {100u};

static void gb_load(GB *g, uint64_t V, const uint64_t *off, const uint32_t *tgt,
                    const uint32_t *w, uint64_t E) {
    memset(g, 0, sizeof *g);
    g->V = V;
    g->E = E;
    memcpy(g->offsets, off, (size_t)(V + 1) * sizeof(uint64_t));
    memcpy(g->targets, tgt, (size_t)E * sizeof(uint32_t));
    memcpy(g->weights, w, (size_t)E * sizeof(uint32_t));
}

static uint32_t run(const GB *g, uint32_t s, uint32_t t, Ctx *c,
                    const uint32_t *h, uint64_t cap) {
    AstarGraph ag = {g->V, g->offsets, g->targets, g->weights, h};
    return astar_u32(&ag, s, t, &c->w, c->path, cap);
}

static void expect_path(Ctx *c, const uint32_t *want, uint64_t n, const char *msg) {
    CHECK(c->w.path_len == n, msg);
    for (uint64_t i = 0; i < n; i++)
        CHECK(c->path[i] == want[i], msg);
}

/* Minimum-weight edge u->v, for checking a returned path. */
static int pair_weight(const GB *g, uint32_t u, uint32_t v, uint32_t *out) {
    uint32_t best = UINT32_MAX;
    int found = 0;
    for (uint64_t e = g->offsets[u]; e < g->offsets[u + 1]; e++) {
        if (g->targets[e] == v) {
            found = 1;
            if (g->weights[e] < best) best = g->weights[e];
        }
    }
    if (found) *out = best;
    return found;
}

static int path_cost(const GB *g, const uint32_t *p, uint64_t n, uint64_t *cost) {
    uint64_t total = 0;
    for (uint64_t i = 0; i + 1 < n; i++) {
        uint32_t w;
        if (!pair_weight(g, p[i], p[i + 1], &w)) return 0;
        total += w;
    }
    *cost = total;
    return 1;
}

static uint64_t dijkstra_oracle(const GB *g, uint32_t s, uint32_t goal) {
    uint64_t d[MAXV];
    uint8_t done[MAXV];
    uint32_t V = (uint32_t)g->V;
    for (uint32_t i = 0; i < V; i++) { d[i] = UINT64_MAX; done[i] = 0; }
    d[s] = 0;
    for (uint32_t it = 0; it < V; it++) {
        uint64_t best = UINT64_MAX;
        int u = -1;
        for (uint32_t i = 0; i < V; i++)
            if (!done[i] && d[i] < best) { best = d[i]; u = (int)i; }
        if (u < 0) break;
        done[u] = 1;
        for (uint64_t e = g->offsets[u]; e < g->offsets[u + 1]; e++) {
            uint32_t v = g->targets[e];
            uint64_t nd = best + g->weights[e];
            if (nd < d[v]) d[v] = nd;
        }
    }
    return d[goal];
}

/* Exact distance from every vertex to goal (Bellman-Ford over reversed
   relaxation); UINT32_MAX marks vertices that cannot reach the goal. */
static void dist_to_goal(const GB *g, uint32_t goal, uint32_t *out) {
    uint32_t V = (uint32_t)g->V;
    uint64_t d[MAXV];
    for (uint32_t i = 0; i < V; i++) d[i] = UINT64_MAX;
    d[goal] = 0;
    for (uint32_t it = 0; it < V; it++) {
        for (uint32_t u = 0; u < V; u++) {
            for (uint64_t e = g->offsets[u]; e < g->offsets[u + 1]; e++) {
                uint32_t v = g->targets[e];
                if (d[v] == UINT64_MAX) continue;
                uint64_t nd = d[v] + g->weights[e];
                if (nd < d[u]) d[u] = nd;
            }
        }
    }
    for (uint32_t i = 0; i < V; i++)
        out[i] = d[i] > UINT32_MAX ? UINT32_MAX : (uint32_t)d[i];
}

/* h(u) <= w(u,v) + h(v) on every stored edge. */
static int h_consistent(const GB *g, const uint32_t *h) {
    for (uint32_t u = 0; u < g->V; u++)
        for (uint64_t e = g->offsets[u]; e < g->offsets[u + 1]; e++)
            if ((uint64_t)h[u] > (uint64_t)g->weights[e] + h[g->targets[e]])
                return 0;
    return 1;
}

/* h(u) <= true distance to goal for every vertex that reaches it. */
static int h_admissible(const GB *g, uint32_t goal, const uint32_t *h) {
    uint32_t d[MAXV];
    dist_to_goal(g, goal, d);
    for (uint32_t u = 0; u < g->V; u++)
        if (d[u] != UINT32_MAX && h[u] > d[u]) return 0;
    return 1;
}

static uint64_t rng = 0x9e3779b97f4a7c15ull;
static uint64_t rnd(void) {
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return rng;
}

static void test_line(void) {
    GB g;
    uint64_t off[] = {0, 1, 2, 3, 4, 4};
    uint32_t tgt[] = {1, 2, 3, 4};
    uint32_t w[] = {1, 1, 1, 1};
    gb_load(&g, 5, off, tgt, w, 4);
    Ctx c;
    ctx_init(&c);
    uint32_t st = run(&g, 0, 4, &c, h_zero, 8);
    CHECK(st == 0, "line status");
    uint32_t want[] = {0, 1, 2, 3, 4};
    expect_path(&c, want, 5, "line path");
    CHECK(c.w.gen == 1, "line gen");
}

static void test_diamond(void) {
    GB g;
    uint64_t off[] = {0, 2, 3, 4, 4};
    uint32_t tgt[] = {1, 2, 3, 3};
    uint32_t w[] = {1, 1, 1, 1};
    gb_load(&g, 4, off, tgt, w, 4);
    Ctx c;
    ctx_init(&c);
    uint32_t want[] = {0, 1, 3};
    for (int rep = 0; rep < 8; rep++) {
        uint32_t st = run(&g, 0, 3, &c, h_zero, 8);
        CHECK(st == 0, "diamond status");
        expect_path(&c, want, 3, "diamond deterministic tie");
        CHECK(c.w.gen == (uint64_t)rep + 1, "diamond gen");
    }
}

static void test_zero_weight(void) {
    GB g;
    uint64_t off[] = {0, 2, 3, 3};
    uint32_t tgt[] = {1, 2, 2};
    uint32_t w[] = {0, 5, 0};
    gb_load(&g, 3, off, tgt, w, 3);
    Ctx c;
    ctx_init(&c);
    uint32_t st = run(&g, 0, 2, &c, h_zero, 8);
    CHECK(st == 0, "zero weight status");
    uint32_t want[] = {0, 1, 2};
    expect_path(&c, want, 3, "zero weight path");
}

static void test_unreachable(void) {
    GB g;
    uint64_t off[] = {0, 1, 1, 1};
    uint32_t tgt[] = {1};
    uint32_t w[] = {1};
    gb_load(&g, 3, off, tgt, w, 1);
    Ctx c;
    ctx_init(&c);
    uint32_t st = run(&g, 0, 2, &c, h_zero, 8);
    CHECK(st == 3, "unreachable status");
    CHECK(c.w.path_len == 0, "unreachable length");
    CHECK(c.w.gen == 1, "unreachable gen");
}

static void test_start_goal(void) {
    GB g;
    uint64_t off[] = {0, 1, 1, 1};
    uint32_t tgt[] = {1};
    uint32_t w[] = {1};
    gb_load(&g, 3, off, tgt, w, 1);
    Ctx c;
    ctx_init(&c);
    uint32_t st = run(&g, 1, 1, &c, h_zero, 4);
    CHECK(st == 0, "start==goal status");
    CHECK(c.w.path_len == 1 && c.path[0] == 1, "start==goal path");

    st = run(&g, 1, 1, &c, h_zero, 0);
    CHECK(st == 2, "start==goal cap 0 status");
    CHECK(c.w.path_len == 1, "start==goal cap 0 length");

    AstarGraph ag = {g.V, g.offsets, g.targets, g.weights, h_zero};
    st = astar_u32(&ag, 1, 1, &c.w, NULL, 0);
    CHECK(st == 2 && c.w.path_len == 1, "start==goal null out cap 0");
}

static void test_truncation(void) {
    GB g;
    uint64_t off[] = {0, 1, 2, 3, 4, 4};
    uint32_t tgt[] = {1, 2, 3, 4};
    uint32_t w[] = {1, 1, 1, 1};
    gb_load(&g, 5, off, tgt, w, 4);
    Ctx c;
    ctx_init(&c);
    uint32_t st = run(&g, 0, 4, &c, h_zero, 2);
    CHECK(st == 2, "trunc status");
    CHECK(c.w.path_len == 5, "trunc required length");
    CHECK(c.path[0] == 0 && c.path[1] == 1, "trunc prefix");

    ctx_init(&c);
    st = run(&g, 0, 4, &c, h_zero, 1);
    CHECK(st == 2 && c.w.path_len == 5 && c.path[0] == 0, "trunc one");

    ctx_init(&c);
    AstarGraph ag = {g.V, g.offsets, g.targets, g.weights, h_zero};
    st = astar_u32(&ag, 0, 4, &c.w, NULL, 0);
    CHECK(st == 2 && c.w.path_len == 5, "trunc null out cap 0");
}

static void test_overflow_weights(void) {
    /* u64 accumulation must not wrap at 32 bits: the direct edge is cheaper
       than max + 2, whereas a u32 sum would make the two-hop path cheaper. */
    GB g;
    uint64_t off[] = {0, 2, 3, 3};
    uint32_t tgt[] = {1, 2, 2};
    uint32_t w[] = {0xFFFFFFFFu, 0xFFFFFFFEu, 2u};
    gb_load(&g, 3, off, tgt, w, 3);
    Ctx c;
    ctx_init(&c);
    uint32_t st = run(&g, 0, 2, &c, h_zero, 8);
    CHECK(st == 0, "overflow status");
    uint32_t want[] = {0, 2};
    expect_path(&c, want, 2, "overflow picks direct");

    uint64_t off2[] = {0, 1, 2, 3, 3};
    uint32_t tgt2[] = {1, 2, 3, 3};
    uint32_t w2[] = {0xFFFFFFFFu, 0xFFFFFFFFu, 5u, 1u};
    gb_load(&g, 4, off2, tgt2, w2, 3);
    ctx_init(&c);
    st = run(&g, 0, 3, &c, h_zero, 8);
    CHECK(st == 0, "overflow large sum status");
    uint32_t want2[] = {0, 1, 2, 3};
    expect_path(&c, want2, 4, "overflow large sum path");
}

static void test_inconsistent(void) {
    GB g;
    uint64_t off[] = {0, 2, 3, 3};
    uint32_t tgt[] = {1, 2, 2};
    uint32_t w[] = {1, 10, 1};
    gb_load(&g, 3, off, tgt, w, 3);
    Ctx c;
    ctx_init(&c);
    uint32_t st = run(&g, 0, 2, &c, h_over, 8);
    CHECK(st == 4, "overestimate heuristic status");
    CHECK(c.w.path_len == 0, "overestimate leaves no path");

    /* A constant non-zero heuristic is consistent and must still return the
       optimal path. */
    ctx_init(&c);
    st = run(&g, 0, 2, &c, h_max, 8);
    CHECK(st == 0, "constant heuristic status");
    uint32_t want[] = {0, 1, 2};
    expect_path(&c, want, 3, "constant heuristic path");

    /* Admissible but inconsistent: h(0) = 2 is the true distance, yet
       h(0) > w(0,1) + h(1).  The search never reopens closed vertices, so the
       contract requires consistency and the violation is reported. */
    uint32_t h_adm[MAXV] = {2u, 0u, 0u};
    CHECK(h_admissible(&g, 2, h_adm), "admissible table");
    CHECK(!h_consistent(&g, h_adm), "inconsistent table");
    ctx_init(&c);
    st = run(&g, 0, 2, &c, h_adm, 8);
    CHECK(st == 4, "admissible inconsistent status");
    CHECK(c.w.path_len == 0, "admissible inconsistent leaves no path");

    /* The exact distance table is consistent and admissible. */
    uint32_t h_exact[MAXV];
    dist_to_goal(&g, 2, h_exact);
    CHECK(h_consistent(&g, h_exact) && h_admissible(&g, 2, h_exact), "exact table");
    ctx_init(&c);
    st = run(&g, 0, 2, &c, h_exact, 8);
    CHECK(st == 0, "exact heuristic status");
    expect_path(&c, want, 3, "exact heuristic path");
}

static void test_invalid(void) {
    GB g;
    uint64_t off[] = {0, 1, 1};
    uint32_t tgt[] = {1};
    uint32_t w[] = {1};
    gb_load(&g, 2, off, tgt, w, 1);
    Ctx c;
    ctx_init(&c);
    AstarGraph ag = {g.V, g.offsets, g.targets, g.weights, h_zero};

    CHECK(astar_u32(NULL, 0, 1, &c.w, c.path, 8) == 1, "null graph");
    CHECK(astar_u32(&ag, 0, 1, NULL, c.path, 8) == 1, "null work");
    CHECK(astar_u32(&ag, 2, 1, &c.w, c.path, 8) == 1, "start out of range");
    CHECK(astar_u32(&ag, 0, 2, &c.w, c.path, 8) == 1, "goal out of range");
    CHECK(astar_u32(&ag, 0, 1, &c.w, NULL, 8) == 1, "null out with cap");

    AstarGraph bad = ag;
    bad.heur = NULL;
    CHECK(astar_u32(&bad, 0, 1, &c.w, c.path, 8) == 1, "null heuristic");

    bad = ag;
    bad.V = 0;
    CHECK(astar_u32(&bad, 0, 0, &c.w, c.path, 8) == 1, "zero vertices");

    AstarWork save = c.w;
    c.w.dist = NULL;
    CHECK(astar_u32(&ag, 0, 1, &c.w, c.path, 8) == 1, "null dist");
    c.w = save;

    GB tg;
    uint64_t off_t[] = {0, 1, 1};
    uint32_t tgt_t[] = {2};       /* target 2 >= V */
    uint32_t w_t[] = {1};
    gb_load(&tg, 2, off_t, tgt_t, w_t, 1);
    ctx_init(&c);
    CHECK(run(&tg, 0, 1, &c, h_zero, 8) == 1, "target out of range");

    GB mono;
    uint64_t off_m[] = {0, 2, 1};
    uint32_t tgt_m[] = {1, 0};
    uint32_t w_m[] = {1, 1};
    gb_load(&mono, 2, off_m, tgt_m, w_m, 1);
    ctx_init(&c);
    CHECK(run(&mono, 0, 1, &c, h_zero, 8) == 1, "row beyond E");

    GB rev;
    uint64_t off_r[] = {0, 1, 0, 1};
    uint32_t tgt_r[] = {0};
    uint32_t w_r[] = {1};
    gb_load(&rev, 3, off_r, tgt_r, w_r, 1);
    ctx_init(&c);
    CHECK(run(&rev, 1, 2, &c, h_zero, 8) == 1, "reversed row");

    GB base;
    uint64_t off_b[] = {1, 2, 2};
    uint32_t tgt_b[] = {0, 1};
    uint32_t w_b[] = {1, 1};
    gb_load(&base, 2, off_b, tgt_b, w_b, 2);
    ctx_init(&c);
    CHECK(run(&base, 0, 1, &c, h_zero, 8) == 1, "offsets[0] nonzero");
}

static void test_interleaved(void) {
    GB a, b;
    uint64_t offa[] = {0, 1, 2, 3};
    uint32_t tgta[] = {1, 2, 0};
    uint32_t wa[] = {2, 2, 2};
    gb_load(&a, 3, offa, tgta, wa, 3);
    uint64_t offb[] = {0, 2, 3, 4, 4};
    uint32_t tgtb[] = {1, 2, 3, 3};
    uint32_t wb[] = {1, 1, 1, 1};
    gb_load(&b, 4, offb, tgtb, wb, 4);

    Ctx ca, cb;
    ctx_init(&ca);
    ctx_init(&cb);
    uint32_t wanta[] = {0, 1, 2};
    uint32_t wantb[] = {0, 1, 3};
    for (int rep = 0; rep < 5; rep++) {
        CHECK(run(&a, 0, 2, &ca, h_zero, 8) == 0, "interleaved a status");
        CHECK(run(&b, 0, 3, &cb, h_zero, 8) == 0, "interleaved b status");
        expect_path(&ca, wanta, 3, "interleaved a path");
        expect_path(&cb, wantb, 3, "interleaved b path");
        CHECK(ca.w.gen == (uint64_t)rep + 1, "interleaved a gen");
        CHECK(cb.w.gen == (uint64_t)rep + 1, "interleaved b gen");
    }
}

static void test_random(void) {
    for (int t = 0; t < 1000; t++) {
        GB g;
        memset(&g, 0, sizeof g);
        uint32_t V = 2 + (uint32_t)(rnd() % 38);
        g.V = V;
        uint64_t idx = 0;
        for (uint32_t u = 0; u < V; u++) {
            g.offsets[u] = idx;
            uint32_t n = (uint32_t)(rnd() % 5);
            for (uint32_t j = 0; j < n; j++) {
                g.targets[idx] = (uint32_t)(rnd() % V);
                g.weights[idx] = (uint32_t)(rnd() % 21);
                idx++;
            }
        }
        g.offsets[V] = idx;
        g.E = idx;
        CHECK(idx <= MAXE, "random edge capacity");

        uint32_t s = (uint32_t)(rnd() % V);
        uint32_t goal = (uint32_t)(rnd() % V);
        uint64_t expected = dijkstra_oracle(&g, s, goal);

        /* Heuristic tables: zero, exact reverse distance, half of it. */
        uint32_t h_exact[MAXV], h_half[MAXV];
        dist_to_goal(&g, goal, h_exact);
        for (uint32_t i = 0; i < V; i++)
            h_half[i] = h_exact[i] == UINT32_MAX ? UINT32_MAX : h_exact[i] / 2;
        CHECK(h_consistent(&g, h_exact) && h_admissible(&g, goal, h_exact),
              "random exact table");
        CHECK(h_consistent(&g, h_half) && h_admissible(&g, goal, h_half),
              "random half table");
        const uint32_t *tables[] = {h_exact, h_half};
        for (int k = 0; k < 2; k++) {
            Ctx hc;
            ctx_init(&hc);
            uint32_t hst = run(&g, s, goal, &hc, tables[k], MAXV + 8);
            if (expected == UINT64_MAX) {
                CHECK(hst == 3, "random table unreachable");
            } else {
                uint64_t cost = 0;
                CHECK(hst == 0, "random table status");
                CHECK(hc.path[0] == s && hc.path[hc.w.path_len - 1] == goal,
                      "random table endpoints");
                CHECK(path_cost(&g, hc.path, hc.w.path_len, &cost) &&
                      cost == expected, "random table cost matches oracle");
            }
        }

        Ctx c;
        ctx_init(&c);
        uint32_t st = run(&g, s, goal, &c, h_zero, MAXV + 8);
        CHECK(c.w.gen == 1, "random gen");
        if (expected == UINT64_MAX) {
            CHECK(st == 3, "random unreachable status");
            CHECK(c.w.path_len == 0, "random unreachable length");
        } else {
            CHECK(st == 0, "random found status");
            uint64_t n = c.w.path_len;
            CHECK(n >= 1 && n <= V, "random path length");
            CHECK(n <= MAXV + 8, "random buffer bound");
            CHECK(c.path[0] == s && c.path[n - 1] == goal, "random endpoints");
            uint64_t cost = 0;
            int legal = path_cost(&g, c.path, n, &cost);
            CHECK(legal, "random path edges exist");
            CHECK(legal && cost == expected, "random path cost matches oracle");
        }

        /* Determinism: a second call on the same work reproduces the result. */
        uint32_t first_len = (uint32_t)c.w.path_len;
        uint32_t first[MAXV + 8];
        memcpy(first, c.path, sizeof first);
        uint32_t st2 = run(&g, s, goal, &c, h_zero, MAXV + 8);
        CHECK(st2 == st, "random repeat status");
        CHECK(c.w.path_len == first_len, "random repeat length");
        if (st == 0)
            CHECK(memcmp(first, c.path, (size_t)first_len * sizeof(uint32_t)) == 0,
                  "random repeat path");
        CHECK(c.w.gen == 2, "random repeat gen");
    }
}

int main(void) {
    memset(h_max, 0xFF, sizeof h_max);
    test_line();
    test_diamond();
    test_zero_weight();
    test_unreachable();
    test_start_goal();
    test_truncation();
    test_overflow_weights();
    test_inconsistent();
    test_invalid();
    test_interleaved();
    test_random();
    if (failures) {
        fprintf(stderr, "%u failure(s)\n", failures);
        return 1;
    }
    printf("astar_u32: all tests passed\n");
    return 0;
}
