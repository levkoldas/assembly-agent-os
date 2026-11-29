/* host_exec.h - runtime/exec.asm on host threads (tests/host_exec.c).
 *
 * Provides the kernel symbols the executor imports: cpu_data (one CPU
 * record per worker, GS-addressed), cpu_count, the WAIT protocol as a futex
 * double (runtime/wait.inc layout: W_STATE dword at 0, W_RESULT at 8) and a
 * media_submit double that records its job.  host_exec_start(n) binds the
 * calling thread to a host CPU record and starts n worker threads, each
 * running exec_worker on cpu_data[i]; they run until the process exits.
 */
#ifndef HOST_EXEC_H
#define HOST_EXEC_H
#include <stdatomic.h>
#include <stdint.h>

#include "host_cpu.h"

/* defs.inc / runtime/exec.inc / lib/containers/dag.inc */
enum { HX_CPU_ID = 24, HX_CPU_SELF = 32, HX_CPU_RECORD = 4928, HX_CPU_MAX = 64 };
enum { EXO_WAIT = 0, EXO_MEDIA = 1, EXEC_E_BUSY = 16, EXEC_E_CELLS = 17, EXEC_GRAPHS = 64 };
#define EXEC_OK UINT64_MAX

struct dag_node {
    uint16_t kind, flags;
    uint32_t npred, succ_off, nsucc;
    uint64_t arg0, arg1;
};

struct exgraph {
    struct dag_node *nodes;
    uint32_t *succ, *remaining;
    uint32_t n, index;
    uint64_t pending, err;
    uint8_t *scratch;
    uint64_t stride;
    int (*run)(struct exgraph *g, uint32_t node, uint8_t *scratch);
    uint64_t ctx;
    uint32_t owner_kind, pad;
    void *owner_ref;
    uint64_t *cont;
    void *cells;
    uint32_t ncells, cell_next;
    uint32_t done, pad2;
};
_Static_assert(sizeof(struct exgraph) == 128, "EXG_SIZE");

struct wait {
    _Atomic uint32_t state;
    uint32_t pad;
    uint64_t result;
    uint8_t rest[48];
};
_Static_assert(sizeof(struct wait) == 64, "W_SIZE");

int exec_prepare(struct exgraph *g);
int exec_add_external_dep(struct exgraph *src, uint32_t sn, struct exgraph *dst, uint32_t dn);
void exec_start(struct exgraph *g);
int exec_submit(struct exgraph *g);
uint64_t exec_run(struct exgraph *g);
uint64_t exec_run_serial(struct exgraph *g);
void exec_worker(void);

void wait_prepare(struct wait *w);
int wait_park(struct wait *w, uint64_t deadline);
void wait_complete(struct wait *w, uint64_t result);

/* nonzero: the WAIT double yields at random points (lost-wakeup hunting) */
extern _Atomic int host_exec_yield;
/* sched_started() result, 1 unless a test models the boot context, where
 * callers run graphs serially instead of parking */
extern int host_exec_sched_started;
/* the last job media_submit received */
extern _Atomic(void *) host_exec_media_job;

/* bind the caller, start `workers` exec_worker threads (1..HX_CPU_MAX) */
void host_exec_start(int workers);
#endif
