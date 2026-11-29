/*
 * dag_test.c - lib/containers/dag.asm against an independent reference.
 *
 * Random graphs over n = 0..64 nodes with arbitrary edges (self loops and
 * repeated edges included) are classified by dag_check and by a recursive
 * three-colour DFS cycle search; acyclic graphs built from a random
 * topological order must pass.  Fixed cases cover each error: a successor
 * index >= n, a successor range past nsucc_total, an npred that differs
 * from the in-degree, a self loop and a two-node cycle.  dag_reset must copy
 * npred into remaining exactly for n nodes and touch nothing past them.
 */
#include <stdint.h>
#include <stdio.h>
#include <string.h>

struct dag_node {
    uint16_t kind, flags;
    uint32_t npred, succ_off, nsucc;
    uint64_t arg0, arg1;
};
_Static_assert(sizeof(struct dag_node) == 32, "DAG_NODE_SIZE");

int dag_check(const struct dag_node *nodes, uint32_t n, const uint32_t *succ, uint32_t nsucc_total,
              uint32_t *work);
void dag_reset(const struct dag_node *nodes, uint32_t n, uint32_t *remaining);
enum { DAG_OK = 0, DAG_E_CYCLE = 1, DAG_E_RANGE = 2, DAG_E_PRED = 3 };

#define MAXN 64
#define MAXE 512

static uint64_t rng = 0x9E3779B97F4A7C15ull;
static uint32_t rnd(uint32_t m)
{
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return m ? (uint32_t)(rng % m) : 0;
}

static int failures;
static void check(int cond, const char *what, int iter)
{
    if (!cond) {
        fprintf(stderr, "FAIL %s (iteration %d)\n", what, iter);
        failures++;
    }
}

struct graph {
    struct dag_node nodes[MAXN];
    uint32_t succ[MAXE];
    uint32_t n, ne;
};

/* edges[i] = (from, to): grouped by source into succ[] with exact npred */
static void build(struct graph *g, uint32_t n, uint32_t ne, const uint32_t (*e)[2])
{
    memset(g, 0, sizeof *g);
    g->n = n;
    for (uint32_t v = 0; v < n; v++) {
        g->nodes[v].succ_off = g->ne;
        for (uint32_t k = 0; k < ne; k++)
            if (e[k][0] == v) {
                g->succ[g->ne++] = e[k][1];
                g->nodes[e[k][1]].npred++;
            }
        g->nodes[v].nsucc = g->ne - g->nodes[v].succ_off;
        g->nodes[v].kind = (uint16_t)v;
    }
}

static int colour[MAXN];
static int dfs_cycle(const struct graph *g, uint32_t v)
{
    colour[v] = 1;
    const struct dag_node *d = &g->nodes[v];
    for (uint32_t k = 0; k < d->nsucc; k++) {
        uint32_t s = g->succ[d->succ_off + k];
        if (colour[s] == 1 || (colour[s] == 0 && dfs_cycle(g, s)))
            return 1;
    }
    colour[v] = 2;
    return 0;
}

static int ref_cyclic(const struct graph *g)
{
    memset(colour, 0, sizeof colour);
    for (uint32_t v = 0; v < g->n; v++)
        if (colour[v] == 0 && dfs_cycle(g, v))
            return 1;
    return 0;
}

static int run(const struct graph *g)
{
    uint32_t work[2 * MAXN + 1];
    work[2 * g->n] = 0xA5A5A5A5u;
    int r = dag_check(g->nodes, g->n, g->succ, g->ne, work);
    check(work[2 * g->n] == 0xA5A5A5A5u, "work bound", -1);
    return r;
}

int main(void)
{
    static uint32_t e[MAXE][2];
    struct graph g;
    for (int it = 0; it < 20000; it++) {
        uint32_t n = rnd(MAXN + 1);
        uint32_t ne = n ? rnd(MAXE / 2) : 0;
        if (it & 1) {
            /* acyclic: edges follow a random topological order */
            uint32_t ord[MAXN];
            for (uint32_t i = 0; i < n; i++)
                ord[i] = i;
            for (uint32_t i = n; i > 1; i--) {
                uint32_t j = rnd(i), t = ord[i - 1];
                ord[i - 1] = ord[j];
                ord[j] = t;
            }
            uint32_t m = 0;
            for (uint32_t k = 0; k < ne && n > 1; k++) {
                uint32_t a = rnd(n), b = rnd(n);
                if (a == b)
                    continue;
                if (a > b) {
                    uint32_t t = a;
                    a = b;
                    b = t;
                }
                e[m][0] = ord[a];
                e[m][1] = ord[b];
                m++;
            }
            build(&g, n, m, (const uint32_t (*)[2])e);
            check(run(&g) == DAG_OK, "acyclic accepted", it);
        } else {
            for (uint32_t k = 0; k < ne; k++) {
                e[k][0] = rnd(n);
                e[k][1] = rnd(n);
            }
            build(&g, n, ne, (const uint32_t (*)[2])e);
            int want = ref_cyclic(&g) ? DAG_E_CYCLE : DAG_OK;
            check(run(&g) == want, "matches DFS reference", it);
        }
        uint32_t rem[MAXN + 1];
        rem[n] = 0xDEADBEEFu;
        dag_reset(g.nodes, n, rem);
        for (uint32_t v = 0; v < n; v++)
            check(rem[v] == g.nodes[v].npred, "reset copies npred", it);
        check(rem[n] == 0xDEADBEEFu, "reset bound", it);
    }

    /* fixed error cases on a 3-node chain 0 -> 1 -> 2 */
    static const uint32_t chain[2][2] = {{0, 1}, {1, 2}};
    build(&g, 3, 2, chain);
    check(run(&g) == DAG_OK, "chain", 0);
    g.succ[1] = 3;
    check(run(&g) == DAG_E_RANGE, "successor index >= n", 0);
    build(&g, 3, 2, chain);
    g.nodes[2].nsucc = 1; /* succ[2] is past nsucc_total = 2 */
    g.nodes[2].succ_off = 2;
    check(run(&g) == DAG_E_RANGE, "range past nsucc_total", 0);
    build(&g, 3, 2, chain);
    g.nodes[1].succ_off = 0xFFFFFFFFu; /* off + nsucc wraps 32 bits */
    check(run(&g) == DAG_E_RANGE, "range wrap", 0);
    build(&g, 3, 2, chain);
    g.nodes[2].npred = 2;
    check(run(&g) == DAG_E_PRED, "npred above in-degree", 0);
    build(&g, 3, 2, chain);
    g.nodes[1].npred = 0;
    check(run(&g) == DAG_E_PRED, "npred below in-degree", 0);
    static const uint32_t self[1][2] = {{1, 1}};
    build(&g, 2, 1, self);
    check(run(&g) == DAG_E_CYCLE, "self loop", 0);
    static const uint32_t two[2][2] = {{0, 1}, {1, 0}};
    build(&g, 3, 2, two);
    check(run(&g) == DAG_E_CYCLE, "two-node cycle", 0);

    if (failures) {
        printf("dag_test: %d failures\n", failures);
        return 1;
    }
    printf("dag_test: PASS\n");
    return 0;
}
