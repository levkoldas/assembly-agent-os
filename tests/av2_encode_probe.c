/*
 * av2_encode_probe - host driver and check of the assembly AV2 encoder
 * (lib/media/av2_enc*.asm).
 *
 * usage:
 *   av2_encode_probe -t
 *       Check over the built-in matrix (8/10 bit, monochrome, sizes that
 *       are not multiples of 8, several base_q_idx, in-loop filters on and
 *       off, one-tile and multi-tile frames: 3x1 tiles with explicit tile
 *       sizes, 2x1, 1x2 and 2x2 with uniform spacing).  Every stream is
 *       encoded by the serial driver (av2_enc_frame) and decoded by the
 *       repository AV2 decoder (av2_dec_decode / av2_dec_frame, in a child
 *       process); each decoded frame must be byte-identical to the
 *       encoder's reconstruction.  Where the repository decoder cannot
 *       decode a stream (an error status or a fault), the stream is
 *       verified with the AVM reference decoder instead (environment
 *       AVMDEC = path of avmdec): its output must equal the reconstruction.
 *       A stream that neither decoder verifies fails.  The same stream is
 *       then encoded through the job graph (av2_enc_begin / av2_enc_node /
 *       av2_enc_finish, lib/containers/dag.inc nodes checked by dag_check)
 *       in a random topological order, on runtime/exec.asm host workers
 *       (tests/host_exec.c, sched_yield injected) with 1, 2, 4 and 8
 *       workers, and frame-parallel (three encoder contexts, each frame's
 *       graph submitted concurrently on 4 workers, units emitted in order;
 *       av2_enc_set_frame_number): every bitstream and reconstruction must
 *       be byte-identical to the serial driver's.  One stream offers every
 *       frame a 24-byte buffer first, which must fail with AV2_ENOMEM and
 *       leave the encoder usable.  Prints bits/frame and PSNR per stream;
 *       exit 1 on any failure.
 *   av2_encode_probe -M dir
 *       The matrix written as dir/<name>.obu (Annex B, the avmdec input)
 *       and dir/<name>.yuv (the reconstruction in avmdec's --rawvideo
 *       layout: 8-bit samples at BitDepth 8, 16-bit little endian at 10,
 *       luma only for monochrome) - the input of tools/av2_external_test.sh.
 *       No decoder runs.
 *   av2_encode_probe [-W w] [-H h] [-b bits] [-g] [-q qidx] [-n frames]
 *                    [-f flags] [-w workers] [-o out.obu] [-r recon.yuv]
 *       One stream of the synthetic content; -g monochrome, -f the
 *       AV2_ENC_* flag mask, -w the job graph on that many host workers
 *       (else the serial driver); prints the encode wall time.
 * The content is synthetic but natural-ish: a moving diagonal gradient, a
 * moving bright rectangle with sharp edges, a drifting sinusoid texture
 * and deterministic noise (xorshift); chroma partly follows the luma.
 */
#define _POSIX_C_SOURCE 200809L
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/wait.h>

#include "graph_drive.h"
#include "host_exec.h"

/* lib/media/av2_dec.inc layouts */
struct av2_frame {
    uint16_t *y, *u, *v;
    uint32_t stride_y, stride_uv;
    uint32_t width, height, bit_depth, subsampling_x, subsampling_y, num_planes;
    uint32_t order_hint, show_existing, matrix, range;
};

struct av2e_params {
    uint32_t width, height, bit_depth, mono_chrome, base_q_idx, flags;
};

enum { AV2_ENC_FILTERS = 1 };
enum { AV2_OK = 0, AV2_ENOMEM = 5 };

uint64_t av2_enc_work_size(const struct av2e_params *p);
int av2_enc_init(void *work, uint64_t bytes, const struct av2e_params *p);
struct av2e_out { const uint8_t *data; uint64_t len; }; /* AV2_ENC_OUT */
int av2_enc_frame(void *ctx, const struct av2_frame *src, uint8_t *dst, uint64_t cap,
                  struct av2e_out *out, struct av2_frame *recon);
/* the job graph of one frame (AV2_ENC_GRAPH) */
struct av2e_graph { struct dag_node *nodes; uint32_t *succ; uint32_t nnodes, nsucc; };
int av2_enc_begin(void *ctx, const struct av2_frame *src, uint8_t *dst, uint64_t cap);
void av2_enc_graph(void *ctx, struct av2e_graph *g);
uint64_t av2_enc_part_size(void *ctx);
int av2_enc_node(void *ctx, uint32_t node, void *part);
int av2_enc_finish(void *ctx, int status, struct av2e_out *out, struct av2_frame *recon);
int av2_enc_set_frame_number(void *ctx, uint64_t n);
int dag_check(const struct dag_node *nodes, uint32_t n, const uint32_t *succ, uint32_t nsucc,
              uint32_t *work);
uint64_t av2_dec_work_size(uint32_t max_w, uint32_t max_h);
int av2_dec_init(void *work, uint64_t bytes, uint32_t max_w, uint32_t max_h);
int av2_dec_decode(void *ctx, const uint8_t *data, uint64_t len);
int av2_dec_frame(void *ctx, struct av2_frame *out);

struct config {
    const char *name;
    uint32_t w, h, bd, mono, q, frames, flags;
    int squeeze;    /* each frame first offered a 24-byte buffer: AV2_ENOMEM */
};

/* The matrix: 66x34 / 97x61 are not multiples of 8.  Tile grids (min(4,
 * ceil(w / 512)) x min(2, ceil(h / 512))): 1040x40 3x1 (explicit tile
 * sizes), 600x72 2x1, 72x560 1x2, 520x520 2x2; the others one tile. */
static const struct config matrix[] = {
    { "66x34_8b_q60_filt",          66,  34,  8, 0,  60, 2, AV2_ENC_FILTERS, 0 },
    { "66x34_10b_q120_nofilt",      66,  34, 10, 0, 120, 2, 0, 0 },
    { "97x61_8b_q200_nofilt",       97,  61,  8, 0, 200, 2, 0, 0 },
    { "97x61_10b_q40_filt",         97,  61, 10, 0,  40, 2, AV2_ENC_FILTERS, 0 },
    { "176x144_8b_q100_filt",      176, 144,  8, 0, 100, 2, AV2_ENC_FILTERS, 0 },
    { "176x144_10b_q160_filt",     176, 144, 10, 0, 160, 2, AV2_ENC_FILTERS, 0 },
    { "176x144_8b_mono_q140_filt", 176, 144,  8, 1, 140, 2, AV2_ENC_FILTERS, 0 },
    { "176x144_10b_mono_q250_nofilt", 176, 144, 10, 1, 250, 2, 0, 0 },
    { "352x288_8b_q20_filt",       352, 288,  8, 0,  20, 1, AV2_ENC_FILTERS, 0 },
    { "352x288_10b_q300_nofilt",   352, 288, 10, 0, 300, 1, 0, 0 },
    { "66x34_8b_q90_enomem_retry",  66,  34,  8, 0,  90, 2, AV2_ENC_FILTERS, 1 },
    { "128x64_8b_q110_filt_5f",    128,  64,  8, 0, 110, 5, AV2_ENC_FILTERS, 0 },
    { "1040x40_8b_q120_filt_3x1", 1040,  40,  8, 0, 120, 2, AV2_ENC_FILTERS, 0 },
    { "600x72_10b_q90_nofilt_2x1", 600,  72, 10, 0,  90, 2, 0, 0 },
    { "72x560_8b_mono_q130_filt_1x2", 72, 560, 8, 1, 130, 1, AV2_ENC_FILTERS, 0 },
    { "520x520_8b_q180_filt_2x2",  520, 520,  8, 0, 180, 1, AV2_ENC_FILTERS, 0 },
};

/* the job-graph schedules of the -t check (graph_drive.h) */
static const int thread_counts[] = { 1, 2, 4, 8 };
enum { FP_CONTEXTS = 3, FP_WORKERS = 4 };

/* ------------------------------------------------------------ content */
static uint32_t rng_state;
static uint32_t xorshift(void)
{
    uint32_t x = rng_state;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    return rng_state = x;
}

static void make_frame(uint16_t *y, uint16_t *u, uint16_t *v, uint32_t w, uint32_t h,
                       uint32_t bd, int mono, unsigned t)
{
    double maxv = (double)((1u << bd) - 1);
    double scale = maxv / 255.0;
    rng_state = 0x9E3779B9u ^ (t * 2654435761u);
    int rx = (int)(w / 5 + 3 * t), ry = (int)(h / 4 + 2 * t);
    int rw = (int)(w / 3 + 1), rh = (int)(h / 3 + 1);
    for (uint32_t j = 0; j < h; j++)
        for (uint32_t i = 0; i < w; i++) {
            double g = 40.0 + 120.0 * (double)(i + 2 * t) / (double)(w + 8) +
                       60.0 * (double)(j + t) / (double)(h + 8);
            g += 18.0 * sin(0.35 * i + 0.21 * j + 0.4 * t);
            if ((int)i >= rx && (int)i < rx + rw && (int)j >= ry && (int)j < ry + rh)
                g = 0.6 * g + 90.0;
            g += (double)(xorshift() % 9) - 4.0;
            double s = g * scale;
            if (s < 0) s = 0;
            if (s > maxv) s = maxv;
            y[(size_t)j * w + i] = (uint16_t)(s + 0.5);
        }
    if (mono)
        return;
    uint32_t cw = (w + 1) >> 1, ch = (h + 1) >> 1;
    for (uint32_t j = 0; j < ch; j++)
        for (uint32_t i = 0; i < cw; i++) {
            uint32_t ly = 2 * j < h ? 2 * j : h - 1, lx = 2 * i < w ? 2 * i : w - 1;
            double l = (double)y[(size_t)ly * w + lx] / scale - 128.0;
            double a = 128.0 + 0.45 * l + 30.0 * sin(0.09 * (i + t)) + 20.0 * (double)j / (ch + 1);
            double b = 128.0 - 0.35 * l - 30.0 * (double)(i + j + t) / (double)(cw + ch + 4) +
                       (double)(xorshift() % 5) - 2.0;
            double sa = a * scale, sb = b * scale;
            if (sa < 0) sa = 0;
            if (sa > maxv) sa = maxv;
            if (sb < 0) sb = 0;
            if (sb > maxv) sb = maxv;
            u[(size_t)j * cw + i] = (uint16_t)(sa + 0.5);
            v[(size_t)j * cw + i] = (uint16_t)(sb + 0.5);
        }
}

/* ------------------------------------------------------------ output */
/* one plane in avmdec's --rawvideo layout */
static int write_plane(FILE *f, const uint16_t *p, size_t stride_bytes, uint32_t w,
                       uint32_t h, uint32_t bd)
{
    uint8_t *row = malloc((size_t)w * 2);
    if (!row)
        return -1;
    for (uint32_t j = 0; j < h; j++) {
        const uint16_t *r = (const uint16_t *)((const uint8_t *)p + j * stride_bytes);
        size_t n = 0;
        for (uint32_t i = 0; i < w; i++) {
            row[n++] = (uint8_t)r[i];
            if (bd > 8)
                row[n++] = (uint8_t)(r[i] >> 8);
        }
        if (fwrite(row, 1, n, f) != n) {
            free(row);
            return -1;
        }
    }
    free(row);
    return 0;
}

static int write_frame(FILE *f, const struct av2_frame *fr, const struct config *c)
{
    uint32_t cw = (c->w + 1) >> 1, ch = (c->h + 1) >> 1;
    if (write_plane(f, fr->y, fr->stride_y, c->w, c->h, c->bd))
        return -1;
    if (c->mono)
        return 0;
    if (write_plane(f, fr->u, fr->stride_uv, cw, ch, c->bd) ||
        write_plane(f, fr->v, fr->stride_uv, cw, ch, c->bd))
        return -1;
    return 0;
}

/* ------------------------------------------------------------ encoders */
/* How a stream is encoded: the serial driver, the job graph of each frame
 * under a graph_drive.h schedule, or frame-parallel contexts. */
enum { E_DRIVER = -1, E_FRAMES = -2 };

struct encoder {
    void *work;
    uint8_t *buf;
    uint8_t *parts;         /* participant records, zero-filled */
    uint64_t part_bytes;
    uint16_t *sy, *su, *sv; /* source planes */
    struct av2_frame src;
    struct exgraph g;       /* E_FRAMES: the frame's graph on the executor */
    struct wait w;
    uint32_t *remain;
    int status;
};

static double now_seconds(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + ts.tv_nsec * 1e-9;
}

static int node_fn(void *ctx, uint32_t node, void *part)
{
    return av2_enc_node(ctx, node, part);
}

static int exec_node(struct exgraph *g, uint32_t node, uint8_t *scratch)
{
    return av2_enc_node((void *)(uintptr_t)g->ctx, node, scratch);
}

/* the open frame's graph, validated by dag_check; remain sized for it */
static void frame_graph(void *work, struct av2e_graph *g, uint32_t **remain)
{
    av2_enc_graph(work, g);
    uint32_t n = g->nnodes ? g->nnodes : 1;
    uint32_t *chk = malloc(sizeof *chk * 2 * n);
    *remain = malloc(sizeof **remain * n);
    if (!chk || !*remain || dag_check(g->nodes, g->nnodes, g->succ, g->nsucc, chk) != 0) {
        fprintf(stderr, "job graph of %u nodes rejected by dag_check\n", g->nnodes);
        abort();
    }
    free(chk);
}

static int encoder_open(struct encoder *e, const struct config *c, const struct av2e_params *p,
                        uint64_t need, uint64_t cap, int nparts)
{
    memset(e, 0, sizeof *e);
    uint32_t cw = (c->w + 1) >> 1, ch = (c->h + 1) >> 1;
    if (posix_memalign(&e->work, 64, need) || !(e->buf = malloc(cap)) ||
        !(e->sy = malloc((size_t)c->w * c->h * 2)) || !(e->su = malloc((size_t)cw * ch * 2)) ||
        !(e->sv = malloc((size_t)cw * ch * 2))) {
        fprintf(stderr, "%s: out of memory\n", c->name);
        return -1;
    }
    int st = av2_enc_init(e->work, need, p);
    if (st != AV2_OK) {
        fprintf(stderr, "%s: av2_enc_init %d\n", c->name, st);
        return -1;
    }
    if (nparts) {
        e->part_bytes = av2_enc_part_size(e->work);
        if (posix_memalign((void **)&e->parts, 64, e->part_bytes * (size_t)nparts)) {
            fprintf(stderr, "%s: out of memory\n", c->name);
            return -1;
        }
        memset(e->parts, 0, e->part_bytes * (size_t)nparts);
    }
    e->src = (struct av2_frame){
        e->sy, c->mono ? NULL : e->su, c->mono ? NULL : e->sv, c->w * 2, cw * 2,
        c->w, c->h, c->bd, c->mono ? 0 : 1, c->mono ? 0 : 1, c->mono ? 1 : 3, 0, 0, 0, 0 };
    return 0;
}

static void encoder_close(struct encoder *e)
{
    free(e->work);
    free(e->buf);
    free(e->parts);
    free(e->sy);
    free(e->su);
    free(e->sv);
    free(e->remain);
}

/* frame through the serial driver or the job graph under sched */
static int encode_one(struct encoder *e, int sched, uint64_t cap, struct av2e_out *out,
                      struct av2_frame *rec)
{
    if (sched == E_DRIVER)
        return av2_enc_frame(e->work, &e->src, e->buf, cap, out, rec);
    int st = av2_enc_begin(e->work, &e->src, e->buf, cap);
    if (st)
        return st;
    struct av2e_graph g;
    uint32_t *remain;
    frame_graph(e->work, &g, &remain);
    st = gd_run((enum gd_sched)sched, node_fn, e->work, g.nodes, g.succ, remain, g.nnodes,
                e->parts, e->part_bytes);
    free(remain);
    return av2_enc_finish(e->work, st, out, rec);
}

struct sink {
    FILE *obu, *yuv;
    const struct config *c;
    const uint16_t *src[3];
    double sse[3];
    uint64_t bytes;
};

/* one encoded frame into the files and the statistics */
static int emit(struct sink *k, const struct av2e_out *eo, const uint8_t *buf, uint64_t cap,
                const struct av2_frame *rec, unsigned t)
{
    const struct config *c = k->c;
    if (eo->data < buf || eo->data + eo->len > buf + cap) {
        fprintf(stderr, "%s: frame %u: unit outside dst\n", c->name, t);
        return -1;
    }
    k->bytes += eo->len;
    if (k->obu && fwrite(eo->data, 1, eo->len, k->obu) != eo->len)
        return -1;
    uint32_t cw = (c->w + 1) >> 1, ch = (c->h + 1) >> 1;
    for (int pl = 0; pl < (c->mono ? 1 : 3); pl++) {
        uint32_t pw = pl ? cw : c->w, ph = pl ? ch : c->h;
        const uint16_t *rp = pl == 0 ? rec->y : pl == 1 ? rec->u : rec->v;
        size_t rs = pl ? rec->stride_uv : rec->stride_y;
        for (uint32_t j = 0; j < ph; j++)
            for (uint32_t i = 0; i < pw; i++) {
                double d = (double)((const uint16_t *)((const uint8_t *)rp + j * rs))[i] -
                           (double)k->src[pl][(size_t)j * pw + i];
                k->sse[pl] += d * d;
            }
    }
    if (k->yuv && write_frame(k->yuv, rec, c)) {
        fprintf(stderr, "%s: write failed\n", c->name);
        return -1;
    }
    return 0;
}

/* the squeeze probe: a 24-byte buffer must give AV2_ENOMEM */
static int squeeze_check(struct encoder *e, int sched, const struct config *c, unsigned t)
{
    struct av2e_out eo = { 0, 0 };
    struct av2_frame rec;
    int st = sched == E_DRIVER ? av2_enc_frame(e->work, &e->src, e->buf, 24, &eo, &rec)
                               : av2_enc_begin(e->work, &e->src, e->buf, 24);
    if (st != AV2_ENOMEM) {
        fprintf(stderr, "%s: frame %u: 24-byte buffer gave %d, not AV2_ENOMEM\n", c->name, t, st);
        return -1;
    }
    return 0;
}

/* Encode the stream into obu_path / yuv_path: sched E_DRIVER, GD_PERMUTED,
 * GD_THREADS (nworkers participants) or E_FRAMES (FP_CONTEXTS contexts,
 * nworkers participants each).  sse / bytes / seconds into the outputs. */
static int encode_stream(const struct config *c, int sched, int nworkers, const char *obu_path,
                         const char *yuv_path, double sse[3], uint64_t *bytes, double *seconds)
{
    struct av2e_params p = { c->w, c->h, c->bd, c->mono, c->q, c->flags };
    uint64_t need = av2_enc_work_size(&p);
    if (!need) {
        fprintf(stderr, "%s: parameters rejected\n", c->name);
        return -1;
    }
    uint64_t cap = (uint64_t)c->w * c->h * 6 + 65536;
    int nenc = sched == E_FRAMES ? FP_CONTEXTS : 1;
    int nparts = sched == E_DRIVER ? 0 : sched == GD_PERMUTED ? 1 : nworkers;
    struct encoder enc[FP_CONTEXTS];
    for (int i = 0; i < nenc; i++)
        if (encoder_open(&enc[i], c, &p, need, cap, nparts))
            return -1;
    struct sink k = { obu_path ? fopen(obu_path, "wb") : NULL,
                      yuv_path ? fopen(yuv_path, "wb") : NULL, c,
                      { enc[0].sy, enc[0].su, enc[0].sv }, { 0, 0, 0 }, 0 };
    if ((obu_path && !k.obu) || (yuv_path && !k.yuv)) {
        fprintf(stderr, "%s: open failed\n", c->name);
        return -1;
    }
    int ok = 1;
    double t0 = now_seconds();
    for (uint32_t t = 0; t < c->frames && ok; t += (uint32_t)nenc) {
        uint32_t n = c->frames - t < (uint32_t)nenc ? c->frames - t : (uint32_t)nenc;
        for (uint32_t i = 0; i < n && ok; i++) {
            struct encoder *e = &enc[i];
            make_frame(e->sy, e->su, e->sv, c->w, c->h, c->bd, (int)c->mono, t + i);
            if (c->squeeze && squeeze_check(e, sched == E_DRIVER ? E_DRIVER : GD_SERIAL, c, t + i))
                ok = 0;
        }
        if (!ok)
            break;
        if (sched != E_FRAMES) {
            struct av2e_out eo = { 0, 0 };
            struct av2_frame rec;
            int st = encode_one(&enc[0], sched, cap, &eo, &rec);
            if (st != AV2_OK) {
                fprintf(stderr, "%s: frame %u: encode failed (%d)\n", c->name, t, st);
                ok = 0;
            } else if (emit(&k, &eo, enc[0].buf, cap, &rec, t))
                ok = 0;
            continue;
        }
        /* frame-parallel: the n frames' graphs in flight together, numbered
         * with their stream positions, finished and emitted in order */
        for (uint32_t i = 0; i < n && ok; i++) {
            struct encoder *e = &enc[i];
            int st = av2_enc_set_frame_number(e->work, t + i);
            if (st == AV2_OK)
                st = av2_enc_begin(e->work, &e->src, e->buf, cap);
            if (st != AV2_OK) {
                fprintf(stderr, "%s: frame %u: av2_enc_begin failed (%d)\n", c->name, t + i, st);
                ok = 0;
                break;
            }
            struct av2e_graph g;
            free(e->remain);
            frame_graph(e->work, &g, &e->remain);
            memset(&e->g, 0, sizeof e->g);
            e->g.nodes = g.nodes;
            e->g.succ = g.succ;
            e->g.remaining = e->remain;
            e->g.n = g.nnodes;
            e->g.scratch = e->parts;
            e->g.stride = e->part_bytes;
            e->g.run = exec_node;
            e->g.ctx = (uint64_t)(uintptr_t)e->work;
            e->g.owner_kind = EXO_WAIT;
            e->g.owner_ref = &e->w;
            wait_prepare(&e->w);
            if (exec_submit(&e->g) != 0) {
                fprintf(stderr, "%s: exec_submit failed\n", c->name);
                abort();
            }
        }
        for (uint32_t i = 0; i < n; i++) {
            struct encoder *e = &enc[i];
            wait_park(&e->w, UINT64_MAX);
            int st = e->g.err == EXEC_OK ? 0 : (int)(uint32_t)e->g.err;
            struct av2e_out eo = { 0, 0 };
            struct av2_frame rec;
            st = av2_enc_finish(e->work, st, &eo, &rec);
            if (st != AV2_OK) {
                fprintf(stderr, "%s: frame %u: encode failed (%d)\n", c->name, t + i, st);
                ok = 0;
                continue;
            }
            k.src[0] = e->sy;
            k.src[1] = e->su;
            k.src[2] = e->sv;
            if (ok && emit(&k, &eo, e->buf, cap, &rec, t + i))
                ok = 0;
        }
    }
    if (seconds)
        *seconds = now_seconds() - t0;
    if (k.obu)
        fclose(k.obu);
    if (k.yuv)
        fclose(k.yuv);
    for (int i = 0; i < nenc; i++)
        encoder_close(&enc[i]);
    if (sse)
        memcpy(sse, k.sse, sizeof k.sse);
    if (bytes)
        *bytes = k.bytes;
    return ok ? 0 : -1;
}

/* ------------------------------------------------------------ checks */
struct result {
    uint64_t bytes;
    double psnr[3];
    double seconds;
    int ok;
    const char *verified;   /* "repo decoder", "avmdec" */
};

static double psnr_of(double sse, double n, uint32_t bd)
{
    double maxv = (double)((1u << bd) - 1);
    if (sse <= 0.0)
        return INFINITY;
    return 10.0 * log10(maxv * maxv * n / sse);
}

/* avmdec --codec=av2 --rawvideo -o out in; 0 on success */
static int run_avmdec(const char *avmdec, const char *in, const char *out)
{
    pid_t pid = fork();
    if (pid < 0)
        return -1;
    if (pid == 0) {
        execl(avmdec, avmdec, "--codec=av2", "--rawvideo", "-o", out, in, (char *)NULL);
        _exit(127);
    }
    int status = 0;
    if (waitpid(pid, &status, 0) < 0)
        return -1;
    return WIFEXITED(status) && WEXITSTATUS(status) == 0 ? 0 : -1;
}

/* byte comparison of file a (reference) and file b; what names b */
static int files_equal(const char *a, const char *b, const char *name, const char *what)
{
    FILE *fa = fopen(a, "rb"), *fb = fopen(b, "rb");
    int eq = fa && fb;
    long pos = 0;
    while (eq) {
        int ca = fgetc(fa), cb = fgetc(fb);
        if (ca != cb) {
            fprintf(stderr, "%s: %s differs at byte %ld\n", name, what, pos);
            eq = 0;
        }
        if (ca == EOF || cb == EOF)
            break;
        pos++;
    }
    if (fa)
        fclose(fa);
    if (fb)
        fclose(fb);
    return eq;
}

/* The repository decoder over the whole stream file, run in a child process
 * so that a decoder fault cannot take the check down: writes the output
 * frames to out in the --rawvideo layout.  0 = decoded, else the status
 * (or 256 + signal). */
static int repo_decode(const struct config *c, const char *in, const char *out)
{
    fflush(NULL);
    pid_t pid = fork();
    if (pid < 0)
        return -1;
    if (pid == 0) {
        FILE *f = fopen(in, "rb");
        if (!f)
            _exit(100);
        fseek(f, 0, SEEK_END);
        long n = ftell(f);
        fseek(f, 0, SEEK_SET);
        uint8_t *data = malloc((size_t)n + 1);
        if (!data || fread(data, 1, (size_t)n, f) != (size_t)n)
            _exit(100);
        fclose(f);
        uint64_t dneed = av2_dec_work_size(c->w, c->h);
        void *dwork = NULL;
        if (!dneed || posix_memalign(&dwork, 64, dneed) ||
            av2_dec_init(dwork, dneed, c->w, c->h) != AV2_OK)
            _exit(101);
        FILE *o = fopen(out, "wb");
        if (!o)
            _exit(100);
        int st = av2_dec_decode(dwork, data, (uint64_t)n);
        if (st == AV2_OK)
            st = av2_dec_decode(dwork, NULL, 0);
        if (st != AV2_OK)
            _exit(st & 63);
        struct av2_frame dec;
        unsigned frames = 0;
        while (av2_dec_frame(dwork, &dec) == AV2_OK) {
            if (dec.width != c->w || dec.height != c->h || dec.bit_depth != c->bd ||
                dec.num_planes != (c->mono ? 1u : 3u) || write_frame(o, &dec, c))
                _exit(102);
            frames++;
        }
        fclose(o);
        _exit(frames == c->frames ? 0 : 103);
    }
    int status = 0;
    if (waitpid(pid, &status, 0) < 0)
        return -1;
    if (WIFSIGNALED(status))
        return 256 + WTERMSIG(status);
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

/* the decoded stream equals the reconstruction (repository decoder, else
 * avmdec) */
static int verify_decode(const struct config *c, const char *obu, const char *yuv,
                         const char *dec, struct result *res)
{
    int rs = repo_decode(c, obu, dec);
    if (rs == 0) {
        if (!files_equal(yuv, dec, c->name, "decoded output vs the reconstruction"))
            return -1;
        res->verified = "repo decoder";
        return 0;
    }
    const char *avmdec = getenv("AVMDEC");
    if (!avmdec || !*avmdec || access(avmdec, X_OK)) {
        fprintf(stderr, "%s: the repository AV2 decoder cannot decode the stream (status %d) "
                "and no avmdec is available (set AVMDEC): the reconstruction is "
                "unverified\n", c->name, rs);
        return -1;
    }
    if (run_avmdec(avmdec, obu, dec)) {
        fprintf(stderr, "%s: avmdec rejected the stream\n", c->name);
        return -1;
    }
    if (!files_equal(yuv, dec, c->name, "avmdec output vs the reconstruction"))
        return -1;
    res->verified = "avmdec";
    fprintf(stderr, "%s: repository decoder status %d; verified with avmdec\n", c->name, rs);
    return 0;
}

/* -t: the serial driver's stream verified by a decoder; the permuted graph
 * in this process, the threaded graphs and the frame-parallel contexts in
 * child processes (host workers per child), all byte-compared with it. */
static int check_stream(const struct config *c, struct result *res)
{
    char dir[] = "/tmp/av2encXXXXXX";
    if (!mkdtemp(dir)) {
        fprintf(stderr, "%s: mkdtemp failed\n", c->name);
        return -1;
    }
    char sobu[4096], syuv[4096], dec[4096];
    snprintf(sobu, sizeof sobu, "%s/s.obu", dir);
    snprintf(syuv, sizeof syuv, "%s/s.yuv", dir);
    snprintf(dec, sizeof dec, "%s/d.yuv", dir);
    double sse[3];
    int ok = encode_stream(c, E_DRIVER, 0, sobu, syuv, sse, &res->bytes, &res->seconds) == 0;
    uint32_t cw = (c->w + 1) >> 1, ch = (c->h + 1) >> 1;
    res->psnr[0] = psnr_of(sse[0], (double)c->w * c->h * c->frames, c->bd);
    res->psnr[1] = c->mono ? 0 : psnr_of(sse[1], (double)cw * ch * c->frames, c->bd);
    res->psnr[2] = c->mono ? 0 : psnr_of(sse[2], (double)cw * ch * c->frames, c->bd);
    if (ok && verify_decode(c, sobu, syuv, dec, res))
        ok = 0;
    /* variants: 0 permuted, 1.. threads, last frame-parallel */
    enum { NT = sizeof thread_counts / sizeof thread_counts[0], NV = 2 + NT };
    char vobu[NV][4096], vyuv[NV][4096], what[NV][64];
    pid_t pid[NV];
    for (int v = 0; v < NV; v++) {
        snprintf(vobu[v], sizeof vobu[v], "%s/v%d.obu", dir, v);
        snprintf(vyuv[v], sizeof vyuv[v], "%s/v%d.yuv", dir, v);
        pid[v] = -1;
    }
    snprintf(what[0], sizeof what[0], "permuted graph");
    for (int v = 1; v <= NT; v++)
        snprintf(what[v], sizeof what[v], "%d-worker graph", thread_counts[v - 1]);
    snprintf(what[NV - 1], sizeof what[NV - 1], "frame-parallel (%d contexts, %d workers)",
             FP_CONTEXTS, FP_WORKERS);
    int vok[NV];
    for (int v = 0; v < NV; v++)
        vok[v] = 0;
    if (ok) {
        fflush(NULL);
        for (int v = 1; v < NV; v++) {
            pid[v] = fork();
            if (pid[v] == 0) {
                int fp = v == NV - 1;
                host_exec_start(fp ? FP_WORKERS : thread_counts[v - 1]);
                host_exec_yield = 1;
                int rc = encode_stream(c, fp ? E_FRAMES : GD_THREADS,
                                       fp ? FP_WORKERS : thread_counts[v - 1], vobu[v], vyuv[v],
                                       NULL, NULL, NULL);
                fflush(NULL);
                _exit(rc ? 1 : 0);
            }
        }
        vok[0] = encode_stream(c, GD_PERMUTED, 1, vobu[0], vyuv[0], NULL, NULL, NULL) == 0;
        for (int v = 1; v < NV; v++) {
            int status = 0;
            vok[v] = pid[v] > 0 && waitpid(pid[v], &status, 0) == pid[v] && WIFEXITED(status) &&
                     WEXITSTATUS(status) == 0;
        }
        for (int v = 0; v < NV; v++) {
            char wb[96], wr[96];
            snprintf(wb, sizeof wb, "%.63s bitstream", what[v]);
            snprintf(wr, sizeof wr, "%.63s reconstruction", what[v]);
            if (!vok[v])
                fprintf(stderr, "%s: %s failed\n", c->name, what[v]);
            if (!vok[v] || !files_equal(sobu, vobu[v], c->name, wb) ||
                !files_equal(syuv, vyuv[v], c->name, wr))
                ok = 0;
        }
    }
    unlink(sobu);
    unlink(syuv);
    unlink(dec);
    for (int v = 0; v < NV; v++) {
        unlink(vobu[v]);
        unlink(vyuv[v]);
    }
    rmdir(dir);
    res->ok = ok;
    return ok ? 0 : -1;
}

static void report(const struct config *c, const struct result *r)
{
    char py[32], pu[32], pv[32];
    snprintf(py, sizeof py, isinf(r->psnr[0]) ? "inf" : "%.2f", r->psnr[0]);
    snprintf(pu, sizeof pu, isinf(r->psnr[1]) ? "inf" : "%.2f", r->psnr[1]);
    snprintf(pv, sizeof pv, isinf(r->psnr[2]) ? "inf" : "%.2f", r->psnr[2]);
    printf("%-30s %ux%u %2u-bit %s q%-3u frames %u flags %u: %s%s%s, %8.0f bits/frame, "
           "PSNR Y %s", c->name, c->w, c->h, c->bd, c->mono ? "mono " : "4:2:0", c->q,
           c->frames, c->flags, r->ok ? "PASS" : "FAIL",
           r->verified ? " via " : "", r->verified ? r->verified : "",
           (double)r->bytes * 8.0 / c->frames, py);
    if (!c->mono)
        printf(" U %s V %s", pu, pv);
    printf("\n");
}

/* -M / single stream: one encode into the given files, no decoder */
static int run_stream(const struct config *c, int sched, int nworkers, const char *obu,
                      const char *yuv, struct result *r)
{
    memset(r, 0, sizeof *r);
    double sse[3] = { 0, 0, 0 };
    int rc = encode_stream(c, sched, nworkers, obu, yuv, sse, &r->bytes, &r->seconds);
    uint32_t cw = (c->w + 1) >> 1, ch = (c->h + 1) >> 1;
    r->psnr[0] = psnr_of(sse[0], (double)c->w * c->h * c->frames, c->bd);
    r->psnr[1] = c->mono ? 0 : psnr_of(sse[1], (double)cw * ch * c->frames, c->bd);
    r->psnr[2] = c->mono ? 0 : psnr_of(sse[2], (double)cw * ch * c->frames, c->bd);
    r->ok = rc == 0;
    return rc;
}

int main(int argc, char **argv)
{
    struct config one = { "stream", 176, 144, 8, 0, 100, 3, AV2_ENC_FILTERS, 0 };
    const char *obu = NULL, *yuv = NULL, *dir = NULL;
    int matrix_mode = 0, check = 0, workers = 0;
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        const char *v = i + 1 < argc ? argv[i + 1] : NULL;
        if (!strcmp(a, "-t")) {
            matrix_mode = 1;
            check = 1;
        } else if (!strcmp(a, "-M") && v) {
            matrix_mode = 1;
            dir = v;
            i++;
        } else if (!strcmp(a, "-g"))
            one.mono = 1;
        else if (v && !strcmp(a, "-W")) { one.w = (uint32_t)atoi(v); i++; }
        else if (v && !strcmp(a, "-H")) { one.h = (uint32_t)atoi(v); i++; }
        else if (v && !strcmp(a, "-b")) { one.bd = (uint32_t)atoi(v); i++; }
        else if (v && !strcmp(a, "-q")) { one.q = (uint32_t)atoi(v); i++; }
        else if (v && !strcmp(a, "-n")) { one.frames = (uint32_t)atoi(v); i++; }
        else if (v && !strcmp(a, "-f")) { one.flags = (uint32_t)atoi(v); i++; }
        else if (v && !strcmp(a, "-w")) { workers = atoi(v); i++; }
        else if (v && !strcmp(a, "-o")) { obu = v; i++; }
        else if (v && !strcmp(a, "-r")) { yuv = v; i++; }
        else {
            fprintf(stderr, "usage: %s -t | -M dir | [-W w] [-H h] [-b bits] [-g] [-q qidx] "
                    "[-n frames] [-f flags] [-w workers] [-o out.obu] [-r recon.yuv]\n", argv[0]);
            return 2;
        }
    }
    if (workers < 0 || workers > HX_CPU_MAX) {
        fprintf(stderr, "%s: -w takes 1..%d workers\n", argv[0], HX_CPU_MAX);
        return 2;
    }
    if (!matrix_mode) {
        if (workers > 0)
            host_exec_start(workers);
        struct result r;
        int rc = run_stream(&one, workers > 0 ? GD_THREADS : E_DRIVER, workers, obu, yuv, &r);
        report(&one, &r);
        printf("encode %.3f s (%s)\n", r.seconds,
               workers > 0 ? "job graph on host workers" : "serial driver");
        return rc ? 1 : 0;
    }
    int fails = 0;
    size_t n = sizeof matrix / sizeof matrix[0];
    for (size_t i = 0; i < n; i++) {
        struct result r;
        int rc;
        if (check)
            rc = check_stream(&matrix[i], &r);
        else {
            char opath[4096], ypath[4096];
            snprintf(opath, sizeof opath, "%s/%s.obu", dir, matrix[i].name);
            snprintf(ypath, sizeof ypath, "%s/%s.yuv", dir, matrix[i].name);
            rc = run_stream(&matrix[i], E_DRIVER, 0, opath, ypath, &r);
        }
        if (rc)
            fails++;
        report(&matrix[i], &r);
    }
    if (check)
        printf("av2 encode check: %zu streams (serial driver, permuted graph, 1/2/4/8-worker "
               "graphs, %d frame-parallel contexts), %d failed\n", n, FP_CONTEXTS, fails);
    else
        printf("av2 encode matrix: %zu streams, %d failed\n", n, fails);
    return fails ? 1 : 0;
}
