/* host_exec_model.c - synchronous model of runtime/exec.asm for host tests
 * that drive a media job step by step (tests/video_player_test.c,
 * tests/image_cache_test.c).  exec_submit (and exec_prepare + exec_start)
 * runs the graph at once in node index order (as exec_run_serial: lowest
 * failing node wins, nodes after a failure retire without running), sets
 * EXG_DONE and completes the owner; a graph another depends on has thus
 * always retired when exec_add_external_dep registers on it (0):
 * EXO_MEDIA through media_submit (the test's or runtime/media_task's; weak
 * like wait_complete),
 * EXO_WAIT through the test's wait_complete (weak: tests without EXO_WAIT
 * graphs need not define it).  exec_run (runtime/parts.asm's EXO_WAIT
 * callers) runs the graph serially and returns EXG_ERR. */
#include <stdlib.h>

#include "host_exec.h"

int media_submit(void *job) __attribute__((weak));
void wait_complete(struct wait *w, uint64_t result) __attribute__((weak));

uint64_t exec_run_serial(struct exgraph *g)
{
    g->err = EXEC_OK;
    for (uint32_t i = 0; i < g->n && g->err == EXEC_OK; i++) {
        int st = g->run(g, i, g->scratch);
        if (st)
            g->err = (uint64_t)i << 32 | (uint32_t)st;
    }
    return g->err;
}

/* exec_run: the EXO_WAIT caller parks until completion; here it is the
 * serial run itself. */
uint64_t exec_run(struct exgraph *g)
{
    g->done = 0;
    exec_run_serial(g);
    g->done = 1;
    return g->err;
}

int exec_prepare(struct exgraph *g)
{
    g->done = 0;
    return 0;
}

int exec_add_external_dep(struct exgraph *src, uint32_t sn, struct exgraph *dst, uint32_t dn)
{
    (void)sn;
    (void)dst;
    (void)dn;
    if (!src->done)
        abort();
    return 0;
}

void exec_start(struct exgraph *g)
{
    exec_submit(g);
}

int exec_submit(struct exgraph *g)
{
    g->done = 0;
    exec_run_serial(g);
    g->done = 1;
    if (g->owner_kind == EXO_MEDIA && media_submit)
        media_submit(g->owner_ref);
    else if (g->owner_kind == EXO_WAIT && wait_complete)
        wait_complete(g->owner_ref, g->err);
    else
        abort();
    return 0;
}
