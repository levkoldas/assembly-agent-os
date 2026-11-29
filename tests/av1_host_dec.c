/* av1_host_dec - the AV1 decoder's frame graphs on the host executor
 * (contract: av1_host_dec.h). */
#define _POSIX_C_SOURCE 200809L
#include "av1_host_dec.h"

#include <stdlib.h>
#include <string.h>

/* an ENT node's AV1_DEPS: its REC row waits for the listed nodes of the
 * graphs still decoding the frame's references, registered while the ENT
 * node runs (the REC row follows it; the decoder keeps those graphs'
 * contexts pinned until the frame's GATE node) */
static int run_node(struct exgraph *g, uint32_t node, uint8_t *scratch)
{
    struct av1_host_fc *f = (struct av1_host_fc *)(uintptr_t)g->ctx;
    struct av1_host_dec *h = f->owner;
    int st = av1_dec_node(h->dec, f->index, node, scratch);
    if (st != AV1_DEPS)
        return st;
    const uint32_t *e;
    uint32_t n = av1_dec_deps(h->dec, f->index, node, &e);
    for (uint32_t i = 0; i < n; i++, e += 3)
        if (exec_add_external_dep(&h->fc[e[0]].g, e[1], g, e[2]) == EXEC_E_CELLS)
            return EXEC_E_CELLS;
    return 0;
}

int av1_host_dec_init(struct av1_host_dec *h, void *dec, uint32_t n_fc, int workers)
{
    memset(h, 0, sizeof *h);
    h->dec = dec;
    h->n_fc = n_fc;
    h->part_bytes = av1_dec_tile_ctx_size(dec);
    if (posix_memalign((void **)&h->parts, 64, h->part_bytes * (size_t)workers))
        return -1;
    uint32_t max = av1_dec_graph_max(dec), cells = av1_dec_graph_cells(dec);
    for (uint32_t k = 0; k < n_fc; k++) {
        struct av1_host_fc *f = &h->fc[k];
        f->owner = h;
        f->index = k;
        f->remaining = malloc(sizeof *f->remaining * max);
        f->cont = malloc(sizeof *f->cont * max);
        if (!f->remaining || !f->cont || posix_memalign(&f->cells, 16, 16 * (size_t)cells + 16))
            return -1;
    }
    return 0;
}

void av1_host_dec_free(struct av1_host_dec *h)
{
    for (uint32_t k = 0; k < h->n_fc; k++) {
        free(h->fc[k].remaining);
        free(h->fc[k].cont);
        free(h->fc[k].cells);
    }
    free(h->parts);
}

/* the frame av1_dec_send submitted to frame context k as one graph */
static int submit(struct av1_host_dec *h, uint32_t k)
{
    struct av1_graph gr;
    if (av1_dec_graph(h->dec, k, &gr) != AV1_OK)
        return -1;
    struct av1_host_fc *f = &h->fc[k];
    f->g = (struct exgraph){
        .nodes = gr.nodes, .succ = gr.succ, .remaining = f->remaining, .n = gr.n,
        .scratch = h->parts, .stride = h->part_bytes, .run = run_node,
        .ctx = (uint64_t)(uintptr_t)f, .owner_kind = EXO_WAIT, .owner_ref = &f->w,
        .cont = f->cont, .cells = f->cells, .ncells = av1_dec_graph_cells(h->dec)};
    wait_prepare(&f->w);
    if (exec_prepare(&f->g) != 0)
        return -1;
    for (uint32_t i = 0; i < gr.ndeps; i++) {
        struct av1_host_fc *src = &h->fc[gr.deps[i].fc];
        if (exec_add_external_dep(&src->g, gr.deps[i].src, &f->g, gr.deps[i].dst) ==
            EXEC_E_CELLS)
            return -1;
    }
    exec_start(&f->g);
    f->busy = 1;
    f->seq = h->seq++;
    return 0;
}

/* the first failure of the decode; the decode goes on (later frames that
 * depend on a failed one fail in turn) */
static void failed(struct av1_host_dec *h, int st)
{
    if (!h->err)
        h->err = st;
}

/* retire frame context f once its graph completed (waiting for it when
 * block; a failed graph is recorded) -> 0, 1 not finished, -1 when the
 * decoder refused the retirement.  EXG_DONE is set before the executor
 * completes the owner WAIT (runtime/exec.inc), so a graph seen done is
 * still parked on: its WAIT is reused by the context's next graph only
 * after that completion. */
static int retire(struct av1_host_dec *h, struct av1_host_fc *f, int block)
{
    if (!block && !__atomic_load_n(&f->g.done, __ATOMIC_ACQUIRE))
        return 1;
    wait_park(&f->w, 0);
    uint32_t status = f->g.err == EXEC_OK ? 0 : (uint32_t)f->g.err;
    f->busy = 0;
    if (status)
        failed(h, (int)status);
    return av1_dec_retire(h->dec, f->index, status) == AV1_OK ? 0 : -1;
}

static struct av1_host_fc *oldest(struct av1_host_dec *h)
{
    struct av1_host_fc *o = NULL;
    for (uint32_t k = 0; k < h->n_fc; k++)
        if (h->fc[k].busy && (!o || h->fc[k].seq < o->seq))
            o = &h->fc[k];
    return o;
}

/* retire every finished graph -> 0, or -1 */
static int retire_done(struct av1_host_dec *h)
{
    for (uint32_t k = 0; k < h->n_fc; k++)
        if (h->fc[k].busy && retire(h, &h->fc[k], 0) < 0)
            return -1;
    return 0;
}

/* hand out the outputs whose frames are retired (a failed frame's output
 * is recorded and dropped) -> 0, or -1 when out stopped */
static int drain(struct av1_host_dec *h, av1_host_out out, void *arg, unsigned *taken)
{
    for (;;) {
        struct av1_frame fr;
        int st = av1_dec_frame(h->dec, &fr);
        if (st == AV1_ENOFRAME || st == AV1_EAGAIN)
            return 0;
        ++*taken;
        if (st != AV1_OK)
            failed(h, st);
        else if (out(arg, &fr))
            return -1;
    }
}

int av1_host_dec_unit(struct av1_host_dec *h, const uint8_t *data, uint64_t len, uint64_t tag,
                      av1_host_out out, void *arg)
{
    unsigned taken = 0;
    int st = av1_dec_send(h->dec, data, len, tag);
    for (;;) {
        if (st == AV1_JOBS) {
            if (submit(h, av1_dec_ready(h->dec)))
                return -1;
        } else if (st == AV1_WAIT) {
            /* room for the next frame: the oldest frame, then its outputs */
            struct av1_host_fc *o = oldest(h);
            unsigned before = taken;
            if (o && retire(h, o, 1))
                return -1;
            int r = drain(h, out, arg, &taken);
            if (r)
                return r;
            if (!o && taken == before)
                return AV1_ESTATE;
        } else
            break;
        st = av1_dec_send_continue(h->dec);
    }
    if (st != AV1_OK)
        return st;
    return retire_done(h) ? -1 : drain(h, out, arg, &taken);
}

int av1_host_dec_flush(struct av1_host_dec *h, av1_host_out out, void *arg)
{
    unsigned taken = 0;
    struct av1_host_fc *o;
    while ((o = oldest(h)))
        if (retire(h, o, 1) || drain(h, out, arg, &taken))
            return -1;
    if (drain(h, out, arg, &taken))
        return -1;
    struct av1_frame fr;
    int st = av1_dec_frame(h->dec, &fr);
    if (st != AV1_ENOFRAME)
        return st == AV1_OK ? -1 : st;
    return h->err;
}
