/* host_exec.c - host threads running runtime/exec.asm (host_exec.h). */
#define _GNU_SOURCE
#include "host_exec.h"

#include <linux/futex.h>
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/syscall.h>
#include <unistd.h>

uint8_t cpu_data[HX_CPU_MAX * HX_CPU_RECORD] __attribute__((aligned(64)));
uint32_t cpu_count;
_Atomic int host_exec_yield;
_Atomic(void *) host_exec_media_job;

static void maybe_yield(void)
{
    if (atomic_load_explicit(&host_exec_yield, memory_order_relaxed) && (rand() & 3) == 0)
        sched_yield();
}

int host_exec_sched_started = 1;

/* runtime/sched.asm: host threads are scheduled tasks unless a test models
 * the boot context (host_exec_sched_started = 0) */
int sched_started(void)
{
    return host_exec_sched_started;
}

void wait_prepare(struct wait *w)
{
    atomic_store(&w->state, 1);
}

int wait_park(struct wait *w, uint64_t deadline)
{
    (void)deadline;
    maybe_yield();
    while (atomic_load(&w->state) == 1)
        syscall(SYS_futex, &w->state, FUTEX_WAIT_PRIVATE, 1, NULL, NULL, 0);
    return 0;
}

void wait_complete(struct wait *w, uint64_t result)
{
    w->result = result;
    maybe_yield();
    uint32_t one = 1;
    if (atomic_compare_exchange_strong(&w->state, &one, 2))
        syscall(SYS_futex, &w->state, FUTEX_WAKE_PRIVATE, 1, NULL, NULL, 0);
}

void media_submit(void *job)
{
    atomic_store(&host_exec_media_job, job);
}

static void *worker_main(void *p)
{
    if (host_cpu_bind(p) != 0)
        abort();
    exec_worker();
    return NULL;
}

void host_exec_start(int workers)
{
    if (workers < 1 || workers > HX_CPU_MAX || host_cpu_record_bytes != HX_CPU_RECORD) {
        fprintf(stderr, "host_exec: %d workers, CPU_SIZE %u (harness %u)\n", workers,
                host_cpu_record_bytes, HX_CPU_RECORD);
        exit(2);
    }
    host_cpu_bind_thread();
    cpu_count = (uint32_t)workers;
    for (int c = 0; c < workers; c++) {
        uint8_t *rec = cpu_data + (size_t)c * HX_CPU_RECORD;
        *(uint32_t *)(rec + HX_CPU_ID) = (uint32_t)c;
        *(uint64_t *)(rec + HX_CPU_SELF) = (uint64_t)(uintptr_t)rec;
        pthread_t th;
        if (pthread_create(&th, NULL, worker_main, rec) != 0)
            abort();
        pthread_detach(th);
    }
}
