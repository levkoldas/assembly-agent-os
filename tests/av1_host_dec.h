/* av1_host_dec - the AV1 decoder's frame graphs on the host executor.
 *
 * Host harness of lib/media/codec_video.asm frame threading (av1_dec.inc
 * "frame threading"): av1_dec_send parses each temporal unit on the
 * caller; every frame it submits (AV1_JOBS) becomes one task graph on the
 * runtime/exec.asm workers (tests/host_exec.c), with the external
 * dependencies av1_dec_graph lists (SETUP after the SAVE node, RCHK after
 * the WRAP node of every graph still decoding one of its references)
 * registered by exec_add_external_dep before the graph starts, and the
 * row dependencies an ENT node reports for its REC row (AV1_DEPS:
 * av1_dec_deps) registered by that node's runner before it retires;
 * finished graphs are retired (av1_dec_retire) and
 * the outputs taken in output order (av1_dec_frame).  Used by
 * tests/av1_decode_probe.c and tests/av1_speed.c.
 */
#ifndef AV1_HOST_DEC_H
#define AV1_HOST_DEC_H

#include <stdint.h>

#include "host_exec.h"

/* lib/media/av1_dec.inc AV1_FRAME layout. */
struct av1_frame {
    uint16_t *y, *u, *v;
    uint32_t stride_y, stride_uv;
    uint32_t width, height, render_width, render_height;
    uint32_t bit_depth, subsampling_x, subsampling_y, mono_chrome;
    uint32_t frame_type, show_existing, matrix, range;
    uint64_t tag;
};
_Static_assert(sizeof(struct av1_frame) == 88, "AV1_FRAME_SIZE");

/* lib/media/av1_dec.inc AV1_GRAPH layout: ndeps external dependencies
 * {frame context, node of its graph, node of this graph}. */
enum { AV1_GRAPH_DEPS = 14 };
struct av1_graph {
    struct dag_node *nodes;
    uint32_t *succ;
    uint32_t n, nsucc, ndeps;
    struct {
        uint32_t fc, src, dst;
    } deps[AV1_GRAPH_DEPS];
    uint32_t pad;
};
_Static_assert(sizeof(struct av1_graph) == 200, "AV1_GRAPH_SIZE");

enum {
    AV1_OK = 0, AV1_ESTATE = 6, AV1_ENOFRAME = 7, AV1_JOBS = 9, AV1_EAGAIN = 10,
    AV1_WAIT = 11, AV1_DEPS = 12, AV1_SIMD_AVX2 = 1, AV1_MAX_FC = 8
};

uint64_t av1_dec_work_size(uint32_t max_w, uint32_t max_h, uint32_t n_fc);
int av1_dec_init(void *work, uint64_t bytes, uint32_t max_w, uint32_t max_h, uint32_t n_fc,
                 uint32_t simd);
uint32_t av1_dec_frame_contexts(uint32_t participants);
int av1_dec_set_output(void *ctx, uint32_t mode);
int av1_dec_decode(void *ctx, const uint8_t *data, uint64_t len);
int av1_dec_send(void *ctx, const uint8_t *data, uint64_t len, uint64_t tag);
int av1_dec_send_continue(void *ctx);
uint32_t av1_dec_ready(void *ctx);
int av1_dec_graph(void *ctx, uint32_t fc, struct av1_graph *g);
uint32_t av1_dec_graph_max(void *ctx);
uint32_t av1_dec_graph_cells(void *ctx);
uint32_t av1_dec_deps(void *ctx, uint32_t fc, uint32_t node, const uint32_t **edges);
int av1_dec_node(void *ctx, uint32_t fc, uint32_t node, void *part);
int av1_dec_retire(void *ctx, uint32_t fc, uint32_t status);
uint64_t av1_dec_tile_ctx_size(void *ctx);
int av1_dec_frame(void *ctx, struct av1_frame *out);

struct av1_host_dec;
struct av1_host_fc {
    struct exgraph g;
    struct wait w;
    struct av1_host_dec *owner;
    uint32_t index, busy;
    uint64_t seq;
    uint32_t *remaining;
    uint64_t *cont;
    void *cells; /* av1_dec_graph_cells EXC_SIZE cells */
};

struct av1_host_dec {
    void *dec;
    uint32_t n_fc;
    uint64_t seq;
    uint8_t *parts;
    uint64_t part_bytes;
    int err; /* the first failed frame's status */
    struct av1_host_fc fc[AV1_MAX_FC];
};

/* each output frame in output order; nonzero stops the decode */
typedef int (*av1_host_out)(void *arg, const struct av1_frame *fr);

/* dec: an initialised decoder with n_fc frame contexts; workers: the
 * host_exec_start worker count (participant contexts) -> 0 or -1 */
int av1_host_dec_init(struct av1_host_dec *h, void *dec, uint32_t n_fc, int workers);
/* one temporal unit: parse, submit its frames, retire finished graphs and
 * hand out every finished output -> AV1_OK, the unit's parse error or -1.
 * A failed frame does not stop the decode: its output is dropped and the
 * frames depending on it fail in turn (the decoder's FRAME_ERROR rule);
 * the first such status is av1_host_dec_flush's result. */
int av1_host_dec_unit(struct av1_host_dec *h, const uint8_t *data, uint64_t len, uint64_t tag,
                      av1_host_out out, void *arg);
/* every frame still decoding, then the remaining outputs -> AV1_OK, the
 * first failed frame's status, or -1 */
int av1_host_dec_flush(struct av1_host_dec *h, av1_host_out out, void *arg);
void av1_host_dec_free(struct av1_host_dec *h);

#endif
