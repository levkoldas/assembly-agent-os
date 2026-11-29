/* graph_drive.h - run a library's task graphs (lib/containers/dag.inc
 * layout, emitted into its work memory) in host tests under three
 * schedules that every such library must treat alike:
 *   GD_SERIAL    node index order (the executor's exec_run_serial order);
 *   GD_PERMUTED  a random topological order (Kahn's algorithm with a random
 *                pick among ready nodes);
 *   GD_THREADS   runtime/exec.asm on host_exec worker threads (exec_run).
 * Each stops at the first failing node and returns its status (0 when every
 * node succeeded).  Participant work: GD_SERIAL and GD_PERMUTED use block 0;
 * GD_THREADS block p for the worker on host CPU p (EXG_SCRATCH + p *
 * EXG_STRIDE).  host_exec_start must have run before GD_THREADS. */
#ifndef GRAPH_DRIVE_H
#define GRAPH_DRIVE_H
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "host_exec.h"

enum gd_sched { GD_SERIAL, GD_PERMUTED, GD_THREADS };

typedef int (*gd_node_fn)(void *ctx, uint32_t node, void *part);

struct gd_call {
    gd_node_fn fn;
    void *ctx;
};

static uint64_t gd_rng = 0x2545F4914F6CDD1Dull;

static inline uint32_t gd_rand(void)
{
    gd_rng ^= gd_rng << 13;
    gd_rng ^= gd_rng >> 7;
    gd_rng ^= gd_rng << 17;
    return (uint32_t)(gd_rng >> 32);
}

static int gd_exec_node(struct exgraph *g, uint32_t node, uint8_t *scratch)
{
    struct gd_call *c = (struct gd_call *)(uintptr_t)g->ctx;
    return c->fn(c->ctx, node, scratch);
}

static inline int gd_run(enum gd_sched sched, gd_node_fn fn, void *ctx, struct dag_node *nodes, uint32_t *succ,
                         uint32_t *remain, uint32_t n, uint8_t *parts, uint64_t stride)
{
    if (sched == GD_SERIAL) {
        for (uint32_t i = 0; i < n; i++) {
            int st = fn(ctx, i, parts);
            if (st)
                return st;
        }
        return 0;
    }
    if (sched == GD_PERMUTED) {
        uint32_t *ready = malloc(sizeof *ready * (n ? n : 1));
        uint32_t nready = 0, done = 0;
        for (uint32_t i = 0; i < n; i++) {
            remain[i] = nodes[i].npred;
            if (!remain[i])
                ready[nready++] = i;
        }
        int st = 0;
        while (nready && !st) {
            uint32_t k = gd_rand() % nready, v = ready[k];
            ready[k] = ready[--nready];
            st = fn(ctx, v, parts);
            done++;
            for (uint32_t e = 0; e < nodes[v].nsucc; e++) {
                uint32_t s = succ[nodes[v].succ_off + e];
                if (--remain[s] == 0)
                    ready[nready++] = s;
            }
        }
        free(ready);
        if (!st && done != n)
            abort(); /* not a DAG: the library broke its contract */
        return st;
    }
    struct gd_call call = {fn, ctx};
    struct exgraph g;
    struct wait w;
    memset(&g, 0, sizeof g);
    memset(&w, 0, sizeof w);
    g.nodes = nodes;
    g.succ = succ;
    g.remaining = remain;
    g.n = n;
    g.scratch = parts;
    g.stride = stride;
    g.run = gd_exec_node;
    g.ctx = (uint64_t)(uintptr_t)&call;
    g.owner_kind = EXO_WAIT;
    g.owner_ref = &w;
    uint64_t err = exec_run(&g);
    return err == EXEC_OK ? 0 : (int)(uint32_t)err;
}
#endif
