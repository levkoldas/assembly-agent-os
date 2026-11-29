/* parts_harness.h - host driver for the lib/base/parts.inc contract.
 *
 * parts_drive() runs an already planned operation (PT header first, PT_SHARED
 * bound by the caller) phase by phase until merge returns 0 or an error:
 *   PARTS_SERIAL    parts in index order on the calling thread;
 *   PARTS_PERMUTED  parts in a seeded random order on the calling thread;
 *   PARTS_THREADS   `threads` pthreads claim parts from a shared counter
 *                   in a seeded random order, yielding at random points.
 * Part work is poisoned before every part so a part cannot depend on what an
 * earlier part left there; threads reuse one buffer each across parts, as an
 * executor participant reuses its scratch.  The lowest-index failing part's
 * status is returned and the phase's merge is skipped, as the contract says.
 */
#ifndef PARTS_HARNESS_H
#define PARTS_HARNESS_H

#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define PARTS_MORE 0x7FFFFFFF

typedef struct {
    uint32_t parts;
    uint32_t phase;
    uint64_t part_work;
    uint64_t shared_work;
    void *shared;
} PartsHeader;

typedef int (*parts_part_fn)(void *ctx, uint32_t part, void *work);
typedef int (*parts_merge_fn)(void *ctx);

enum { PARTS_SERIAL, PARTS_PERMUTED, PARTS_THREADS };

static uint64_t parts_rng(uint64_t *s)
{
    uint64_t z = (*s += 0x9e3779b97f4a7c15ULL);
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ULL;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebULL;
    return z ^ (z >> 31);
}

typedef struct {
    void *ctx;
    parts_part_fn part;
    const uint32_t *order;
    uint32_t nparts;
    uint64_t work_bytes;
    _Atomic uint32_t next;
    int *status;
} PartsPhase;

typedef struct {
    PartsPhase *ph;
    uint64_t seed;
} PartsThread;

static void parts_poison(void *work, uint64_t bytes, uint64_t *seed)
{
    memset(work, (int)(parts_rng(seed) & 0xff), bytes);
}

static void *parts_thread(void *arg)
{
    PartsThread *pt = arg;
    PartsPhase *ph = pt->ph;
    uint64_t seed = pt->seed;
    void *work = malloc(ph->work_bytes ? ph->work_bytes : 1);
    if (!work)
        abort();
    for (;;) {
        if ((parts_rng(&seed) & 3) == 0)
            sched_yield();
        uint32_t i = atomic_fetch_add(&ph->next, 1);
        if (i >= ph->nparts)
            break;
        uint32_t p = ph->order[i];
        parts_poison(work, ph->work_bytes, &seed);
        ph->status[p] = ph->part(ph->ctx, p, work);
    }
    free(work);
    return NULL;
}

static int parts_drive(void *ctx, parts_part_fn part, parts_merge_fn merge,
                       int mode, unsigned threads, uint64_t seed)
{
    PartsHeader *h = ctx;
    for (;;) {
        uint32_t n = h->parts;
        uint32_t *order = malloc((n ? n : 1) * sizeof *order);
        int *status = malloc((n ? n : 1) * sizeof *status);
        if (!order || !status)
            abort();
        for (uint32_t i = 0; i < n; i++)
            order[i] = i;
        if (mode != PARTS_SERIAL)
            for (uint32_t i = n; i > 1; i--) {
                uint32_t j = (uint32_t)(parts_rng(&seed) % i);
                uint32_t t = order[i - 1];
                order[i - 1] = order[j];
                order[j] = t;
            }
        if (mode == PARTS_THREADS) {
            PartsPhase ph = { ctx, part, order, n, h->part_work, 0, status };
            pthread_t tid[64];
            PartsThread pt[64];
            unsigned w = threads > 64 ? 64 : threads;
            for (unsigned t = 0; t < w; t++) {
                pt[t].ph = &ph;
                pt[t].seed = parts_rng(&seed);
                if (pthread_create(&tid[t], NULL, parts_thread, &pt[t]))
                    abort();
            }
            for (unsigned t = 0; t < w; t++)
                pthread_join(tid[t], NULL);
        } else {
            void *work = malloc(h->part_work ? h->part_work : 1);
            if (!work)
                abort();
            for (uint32_t i = 0; i < n; i++) {
                parts_poison(work, h->part_work, &seed);
                status[order[i]] = part(ctx, order[i], work);
            }
            free(work);
        }
        int rc = 0;
        for (uint32_t i = 0; i < n && !rc; i++)
            rc = status[i];
        free(order);
        free(status);
        if (rc)
            return rc;
        rc = merge(ctx);
        if (rc != PARTS_MORE)
            return rc;
        seed = parts_rng(&seed);
    }
}

#endif
