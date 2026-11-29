/*
 * exec_test.c - runtime/exec.asm on host threads.
 *
 * usage: exec_test <workers>
 *
 * Each worker is a pthread whose GS base addresses its own CPU record in
 * cpu_data (CPU_ID, CPU_SELF and the exec deques), running exec_worker;
 * WAIT is a futex double (wait_prepare/wait_park/wait_complete), media_submit
 * records its job.  Submitters are other threads with a host_cpu record.
 * The checks:
 *   - random DAGs (edges from lower to higher index) on several concurrent
 *     submitters: every node runs exactly once, after all its predecessors,
 *     on a scratch slot no concurrently running node shares;
 *   - a ladder of 1,000,002 nodes (A -> B, C -> next A), where every A
 *     completion leaves one bypass node and one queued node, so the owner's
 *     pop and the thieves' steal race for the last element each level;
 *   - a 1,000-way fan-out (beyond EXQ_CAP: the full deque runs inline);
 *   - failing nodes: EXG_ERR names a failing node that ran with no lower
 *     failing node that ran, and with its status;
 *   - 20,000 small sequential graphs with random sched_yield in nodes and in
 *     the WAIT double (lost-wakeup hunt; a hang trips the alarm);
 *   - external continuations: graph B's nodes wait on running graph A's
 *     nodes registered while A runs; each such B node starts only after its
 *     A node retired (or registration reported A's node already retired);
 *     the same with the registrations made by B's running root node, which
 *     precedes every other B node, while both graphs run;
 *   - an EXO_MEDIA owner is completed through media_submit;
 *   - a full graph table returns EXEC_E_BUSY and exec_run falls back to the
 *     serial index-order run.
 */
#define _GNU_SOURCE
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "host_exec.h"

int dag_check(const struct dag_node *, uint32_t, const uint32_t *, uint32_t, uint32_t *);

static int failures;
#define CHECK(c, ...)                                                                              \
    do {                                                                                           \
        if (!(c)) {                                                                                \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);                                   \
            fprintf(stderr, __VA_ARGS__);                                                          \
            fputc('\n', stderr);                                                                   \
            failures++;                                                                            \
        }                                                                                          \
    } while (0)

/* ---- a test graph: per-node run counters, predecessor lists, scratch */
struct tgraph {
    struct exgraph g;
    struct wait w;
    uint32_t n, ne;
    struct dag_node *nodes;
    uint32_t *succ, *remaining, *pred, *pred_off, *npred_list;
    _Atomic uint32_t *runs;
    _Atomic uint32_t *done;
    uint32_t *fail_status; /* 0 = succeed */
    uint64_t *cont;
    void *cells;
    int yield;
    struct tgraph *ext_src;         /* B's view of A */
    uint32_t *ext_of;               /* B node -> A node + 1 (0: none) */
    _Atomic uint32_t *ext_registered;
    int reg_in_root;                /* node 0 registers the ext_of edges */
};

static int tnode(struct exgraph *g, uint32_t node, uint8_t *scratch)
{
    struct tgraph *t = (struct tgraph *)g;
    if (t->yield && (rand() & 7) == 0)
        sched_yield();
    _Atomic uint64_t *slot = (_Atomic uint64_t *)scratch;
    uint64_t mark = ((uint64_t)(uintptr_t)t << 20) ^ node ^ 0x5A5A0000000000ull;
    uint64_t zero = 0;
    if (!atomic_compare_exchange_strong(slot, &zero, mark))
        CHECK(0, "scratch slot shared by concurrent nodes");
    for (uint32_t k = t->pred_off[node]; k < t->pred_off[node] + t->npred_list[node]; k++)
        CHECK(atomic_load(&t->done[t->pred[k]]), "node %u ran before predecessor %u", node,
              t->pred[k]);
    if (t->reg_in_root && node == 0)
        for (uint32_t v = 1; v < t->n; v++) {
            if (!t->ext_of[v])
                continue;
            uint32_t src = t->ext_of[v] - 1;
            int r = exec_add_external_dep(&t->ext_src->g, src, g, v);
            CHECK(r == 0 || r == 1, "add_external_dep from a node %d", r);
            if (r == 1)
                atomic_store(&t->ext_registered[v], 1);
            else
                CHECK(atomic_load(&t->ext_src->done[src]), "dep refused but source not retired");
            if ((rand() & 3) == 0)
                sched_yield();
        }
    if (t->ext_of && t->ext_of[node] && atomic_load(&t->ext_registered[node]))
        CHECK(atomic_load(&t->ext_src->done[t->ext_of[node] - 1]),
              "node %u ran before its external dependency", node);
    atomic_fetch_add(&t->runs[node], 1);
    atomic_store(&t->done[node], 1);
    atomic_store(slot, 0);
    return (int)t->fail_status[node];
}

static uint8_t *scratch_area;
static size_t scratch_per_graph;

static _Thread_local uint64_t rng = 0x2545F4914F6CDD1Dull;
static uint32_t rnd(uint32_t m)
{
    rng ^= rng << 13;
    rng ^= rng >> 7;
    rng ^= rng << 17;
    return m ? (uint32_t)(rng % m) : 0;
}

/* edges (from < to) -> grouped successor lists and predecessor lists */
static struct tgraph *tg_build(uint32_t n, uint32_t ne, const uint32_t (*e)[2], uint8_t *scratch)
{
    struct tgraph *t = calloc(1, sizeof *t);
    t->n = n;
    t->ne = ne;
    t->nodes = calloc(n ? n : 1, sizeof *t->nodes);
    t->succ = calloc(ne ? ne : 1, 4);
    t->pred = calloc(ne ? ne : 1, 4);
    t->remaining = calloc(n ? n : 1, 4);
    t->pred_off = calloc(n ? n : 1, 4);
    t->npred_list = calloc(n ? n : 1, 4);
    t->runs = calloc(n ? n : 1, 4);
    t->done = calloc(n ? n : 1, 4);
    t->fail_status = calloc(n ? n : 1, 4);
    uint32_t *cnt = calloc(n ? n : 1, 4);
    for (uint32_t k = 0; k < ne; k++)
        cnt[e[k][0]]++, t->npred_list[e[k][1]]++;
    uint32_t off = 0, poff = 0;
    for (uint32_t v = 0; v < n; v++) {
        t->nodes[v].succ_off = off;
        off += cnt[v];
        t->pred_off[v] = poff;
        poff += t->npred_list[v];
        t->nodes[v].npred = t->npred_list[v];
        cnt[v] = 0;
    }
    uint32_t *pc = calloc(n ? n : 1, 4);
    for (uint32_t k = 0; k < ne; k++) {
        uint32_t a = e[k][0], b = e[k][1];
        t->succ[t->nodes[a].succ_off + t->nodes[a].nsucc++] = b;
        t->pred[t->pred_off[b] + pc[b]++] = a;
    }
    free(cnt);
    free(pc);
    t->g.nodes = t->nodes;
    t->g.succ = t->succ;
    t->g.remaining = t->remaining;
    t->g.n = n;
    t->g.scratch = scratch;
    t->g.stride = 64;
    t->g.run = tnode;
    t->g.owner_kind = EXO_WAIT;
    t->g.owner_ref = &t->w;
    if (n) {
        uint32_t *work = malloc(8 * n);
        CHECK(dag_check(t->nodes, n, t->succ, ne, work) == 0, "test graph invalid");
        free(work);
    }
    return t;
}

static void tg_free(struct tgraph *t)
{
    free(t->nodes);
    free(t->succ);
    free(t->pred);
    free(t->remaining);
    free(t->pred_off);
    free(t->npred_list);
    free(t->runs);
    free(t->done);
    free(t->fail_status);
    free(t->cont);
    free(t->cells);
    free(t->ext_of);
    free(t->ext_registered);
    free(t);
}

static void tg_check_once(struct tgraph *t, const char *what)
{
    for (uint32_t v = 0; v < t->n; v++)
        CHECK(atomic_load(&t->runs[v]) == 1, "%s: node %u ran %u times", what, v,
              atomic_load(&t->runs[v]));
}

static struct tgraph *random_graph(uint32_t n, uint8_t *scratch)
{
    uint32_t (*e)[2] = malloc(sizeof *e * 4096);
    uint32_t ne = n > 1 ? rnd(4 * n < 4096 ? 4 * n : 4096) : 0, m = 0;
    for (uint32_t k = 0; k < ne; k++) {
        uint32_t a = rnd(n), b = rnd(n);
        if (a == b)
            continue;
        e[m][0] = a < b ? a : b;
        e[m][1] = a < b ? b : a;
        m++;
    }
    struct tgraph *t = tg_build(n, m, (const uint32_t (*)[2])e, scratch);
    free(e);
    return t;
}

/* ---- concurrent submitters of random graphs */
static void *submitter(void *arg)
{
    uintptr_t id = (uintptr_t)arg;
    host_cpu_bind_thread();
    rng ^= (id + 1) * 0x9E3779B97F4A7C15ull;
    uint8_t *scratch = scratch_area + id * scratch_per_graph;
    for (int it = 0; it < 300; it++) {
        struct tgraph *t = random_graph(1 + (uint32_t)((id * 7919 + it * 104729) % 200), scratch);
        t->yield = it & 1;
        uint64_t err = exec_run(&t->g);
        CHECK(err == EXEC_OK, "random graph error %llx", (unsigned long long)err);
        tg_check_once(t, "random graph");
        tg_free(t);
    }
    return NULL;
}

int main(int argc, char **argv)
{
    int workers = argc > 1 ? atoi(argv[1]) : 4;
    alarm(600);
    host_exec_start(workers);
    scratch_per_graph = (size_t)workers * 64;
    scratch_area = aligned_alloc(64, 16 * scratch_per_graph);
    memset(scratch_area, 0, 16 * scratch_per_graph);

    /* 1. random graphs from 4 concurrent submitters */
    pthread_t sub[4];
    for (uintptr_t i = 0; i < 4; i++)
        pthread_create(&sub[i], NULL, submitter, (void *)i);
    for (int i = 0; i < 4; i++)
        pthread_join(sub[i], NULL);

    uint8_t *scratch = scratch_area + 8 * scratch_per_graph;

    /* 2. ladder: A_i -> B_i, A_i -> C_i, B_i -> A_{i+1}, C_i -> A_{i+1} */
    {
        const uint32_t levels = 333334, n = 3 * levels;
        uint32_t (*e)[2] = malloc(sizeof *e * 4 * levels);
        uint32_t m = 0;
        for (uint32_t i = 0; i < levels; i++) {
            uint32_t a = 3 * i;
            e[m][0] = a, e[m++][1] = a + 1;
            e[m][0] = a, e[m++][1] = a + 2;
            if (i + 1 < levels) {
                e[m][0] = a + 1, e[m++][1] = a + 3;
                e[m][0] = a + 2, e[m++][1] = a + 3;
            }
        }
        struct tgraph *t = tg_build(n, m, (const uint32_t (*)[2])e, scratch);
        free(e);
        CHECK(exec_run(&t->g) == EXEC_OK, "ladder error");
        tg_check_once(t, "ladder");
        tg_free(t);
    }

    /* 3. fan-out beyond EXQ_CAP */
    {
        const uint32_t fan = 1000;
        uint32_t (*e)[2] = malloc(sizeof *e * fan);
        for (uint32_t i = 0; i < fan; i++)
            e[i][0] = 0, e[i][1] = i + 1;
        struct tgraph *t = tg_build(fan + 1, fan, (const uint32_t (*)[2])e, scratch);
        free(e);
        for (uint32_t v = 0; v <= fan; v++)
            t->nodes[v].flags = (uint16_t)(v & 1); /* both deques */
        CHECK(exec_run(&t->g) == EXEC_OK, "fan-out error");
        tg_check_once(t, "fan-out");
        tg_free(t);
    }

    /* 4. failures: lowest failing node that ran wins */
    for (int it = 0; it < 2000; it++) {
        struct tgraph *t = random_graph(2 + rnd(60), scratch);
        for (int k = 0; k < 3; k++)
            t->fail_status[rnd(t->n)] = 1 + rnd(100);
        uint64_t err = exec_run(&t->g);
        uint32_t low = UINT32_MAX;
        for (uint32_t v = 0; v < t->n; v++) {
            CHECK(atomic_load(&t->runs[v]) <= 1, "failure graph: node ran twice");
            if (t->fail_status[v] && atomic_load(&t->runs[v]) && v < low)
                low = v;
        }
        if (low == UINT32_MAX)
            CHECK(err == EXEC_OK, "no failing node ran, err %llx", (unsigned long long)err);
        else
            CHECK(err == ((uint64_t)low << 32 | t->fail_status[low]),
                  "err %llx, lowest failing node that ran %u", (unsigned long long)err, low);
        tg_free(t);
    }

    /* 5. many small sequential graphs, yields everywhere (lost wakeups) */
    atomic_store(&host_exec_yield, 1);
    for (int it = 0; it < 20000; it++) {
        struct tgraph *t = random_graph(1 + rnd(6), scratch);
        t->yield = 1;
        CHECK(exec_run(&t->g) == EXEC_OK, "small graph error");
        tg_check_once(t, "small graph");
        tg_free(t);
    }
    atomic_store(&host_exec_yield, 0);

    /* 6. external continuations racing completion */
    for (int it = 0; it < 3000; it++) {
        struct tgraph *a = random_graph(1 + rnd(40), scratch);
        struct tgraph *b = random_graph(1 + rnd(40), scratch_area + 9 * scratch_per_graph);
        a->cont = calloc(a->n, 8);
        a->g.cont = a->cont;
        b->cells = calloc(b->n, 16);
        b->g.cells = b->cells;
        b->g.ncells = b->n;
        b->ext_src = a;
        b->ext_of = calloc(b->n, 4);
        b->ext_registered = calloc(b->n, 4);
        a->yield = b->yield = 1;
        wait_prepare(&a->w);
        wait_prepare(&b->w);
        CHECK(exec_submit(&a->g) == 0, "submit A");
        CHECK(exec_prepare(&b->g) == 0, "prepare B");
        for (uint32_t v = 0; v < b->n; v++) {
            if (rnd(2))
                continue;
            uint32_t src = rnd(a->n);
            b->ext_of[v] = src + 1;
            int r = exec_add_external_dep(&a->g, src, &b->g, v);
            CHECK(r == 0 || r == 1, "add_external_dep %d", r);
            if (r == 1)
                atomic_store(&b->ext_registered[v], 1);
            else
                CHECK(atomic_load(&a->done[src]), "dep refused but source not retired");
        }
        exec_start(&b->g);
        wait_park(&a->w, UINT64_MAX);
        wait_park(&b->w, UINT64_MAX);
        CHECK(a->g.err == EXEC_OK && b->g.err == EXEC_OK, "continuation graph error");
        tg_check_once(a, "continuation A");
        tg_check_once(b, "continuation B");
        tg_free(a);
        tg_free(b);
    }

    /* 6b. continuations registered by B's running root node (it precedes
     * every other B node) while A and B both run */
    for (int it = 0; it < 3000; it++) {
        struct tgraph *a = random_graph(1 + rnd(40), scratch);
        uint32_t nb = 2 + rnd(40);
        uint32_t (*e)[2] = malloc(sizeof *e * nb);
        for (uint32_t v = 1; v < nb; v++)
            e[v - 1][0] = 0, e[v - 1][1] = v;
        struct tgraph *b = tg_build(nb, nb - 1, (const uint32_t (*)[2])e,
                                    scratch_area + 9 * scratch_per_graph);
        free(e);
        a->cont = calloc(a->n, 8);
        a->g.cont = a->cont;
        b->cells = calloc(b->n, 16);
        b->g.cells = b->cells;
        b->g.ncells = b->n;
        b->ext_src = a;
        b->ext_of = calloc(b->n, 4);
        b->ext_registered = calloc(b->n, 4);
        for (uint32_t v = 1; v < b->n; v++)
            if (rnd(2))
                b->ext_of[v] = 1 + rnd(a->n);
        b->reg_in_root = 1;
        a->yield = b->yield = 1;
        wait_prepare(&a->w);
        wait_prepare(&b->w);
        CHECK(exec_submit(&a->g) == 0, "submit A");
        CHECK(exec_submit(&b->g) == 0, "submit B");
        wait_park(&a->w, UINT64_MAX);
        wait_park(&b->w, UINT64_MAX);
        CHECK(a->g.err == EXEC_OK && b->g.err == EXEC_OK, "node-registered continuation error");
        tg_check_once(a, "node-registered continuation A");
        tg_check_once(b, "node-registered continuation B");
        tg_free(a);
        tg_free(b);
    }

    /* 7. EXO_MEDIA owner */
    {
        struct tgraph *t = random_graph(30, scratch);
        static char job[40];
        t->g.owner_kind = EXO_MEDIA;
        t->g.owner_ref = job;
        atomic_store(&host_exec_media_job, NULL);
        CHECK(exec_submit(&t->g) == 0, "media submit");
        while (atomic_load(&host_exec_media_job) == NULL)
            sched_yield();
        CHECK(atomic_load(&host_exec_media_job) == job, "media owner");
        tg_check_once(t, "media graph");
        tg_free(t);
    }

    /* 8. full table: EXEC_E_BUSY, exec_run falls back to the serial run */
    {
        struct tgraph *hold[EXEC_GRAPHS];
        uint32_t (*one)[2] = NULL;
        for (int i = 0; i < EXEC_GRAPHS; i++) {
            hold[i] = tg_build(1, 0, (const uint32_t (*)[2])one, scratch);
            CHECK(exec_prepare(&hold[i]->g) == 0, "prepare slot %d", i);
        }
        struct tgraph *t = random_graph(20, scratch);
        CHECK(exec_submit(&t->g) == EXEC_E_BUSY, "full table not busy");
        CHECK(exec_run(&t->g) == EXEC_OK, "serial fallback error");
        tg_check_once(t, "serial fallback");
        tg_free(t);
        for (int i = 0; i < EXEC_GRAPHS; i++) {
            wait_prepare(&hold[i]->w);
            exec_start(&hold[i]->g);
            wait_park(&hold[i]->w, UINT64_MAX);
            tg_check_once(hold[i], "held slot");
            tg_free(hold[i]);
        }
    }

    if (failures) {
        printf("exec_test: %d failures (%d workers)\n", failures, workers);
        return 1;
    }
    printf("exec_test: PASS (%d workers)\n", workers);
    return 0;
}
