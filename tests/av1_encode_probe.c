/*
 * av1_encode_probe - host driver and self-check of the assembly AV1 encoder
 * (lib/media/av1_enc*.asm) against the assembly AV1 decoder.
 *
 * usage:
 *   av1_encode_probe -t [-w workers]
 *       Self-check over the built-in matrix (sizes that are not multiples
 *       of 8, 8/10 bit, monochrome, lossless and several base_q_idx, all-key
 *       and key+inter sequences, in-loop filters on/off, multi-tile frames):
 *       every temporal unit is decoded with av1_dec_decode and each decoded
 *       frame must be byte-identical to the encoder's reconstruction.  Each
 *       stream is encoded three times - by the serial driver av1_enc_frame,
 *       by the frame's job graph in a random topological order on one
 *       participant record, and by the job graph on `workers` (default 4)
 *       host executor threads (runtime/exec.asm, tests/host_exec.c, with
 *       yield injection) - and the three must give byte-identical temporal
 *       units and reconstructions.  One stream offers every frame a 24-byte
 *       buffer first, which must fail with AV1_ENOMEM and leave the encoder
 *       state unchanged.  Prints bits/frame and PSNR against the source per
 *       stream; exit 1 on any failure.
 *   av1_encode_probe -M dir
 *       The same matrix, self-checked, also written as dir/<name>.ivf and
 *       dir/<name>.yuv (the reconstruction in dav1d's raw layout: 8-bit
 *       samples at BitDepth 8, 16-bit little endian at 10, luma only for
 *       monochrome) - the input of tools/av1_external_test.sh.
 *   av1_encode_probe [-W w] [-H h] [-b bits] [-g] [-q qidx] [-k kf]
 *                    [-n frames] [-f flags] [-w workers] [-o out.ivf]
 *                    [-r recon.yuv] [-c]
 *       One stream of the synthetic content; -g monochrome, -f the AV1E_*
 *       flag mask, -c the self-check, -w the job graph on that many
 *       executor threads instead of the serial driver; prints the encode
 *       wall time.
 * The content is synthetic but natural-ish: a moving diagonal gradient, a
 * moving bright rectangle with sharp edges, a drifting sinusoid texture
 * and deterministic noise (xorshift); chroma partly follows the luma and
 * adds its own gradients.
 */
#define _POSIX_C_SOURCE 200809L
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "graph_drive.h"
#include "host_exec.h"

/* lib/media/av1_dec.inc layouts */
struct av1_frame {
    uint16_t *y, *u, *v;
    uint32_t stride_y, stride_uv;
    uint32_t width, height, render_width, render_height;
    uint32_t bit_depth, subsampling_x, subsampling_y, mono_chrome;
    uint32_t frame_type, show_existing, matrix, range;
    uint64_t tag;
};

struct av1e_params {
    uint32_t width, height, bit_depth, mono_chrome, base_q_idx, kf_interval, flags, pad;
};

enum {
    AV1_ENC_INTER = 1, AV1_ENC_DEBLOCK = 2, AV1_ENC_CDEF = 4, AV1_ENC_LR = 8,
    AV1_ENC_TX_SELECT = 16, AV1_ENC_EDGE_FILTER = 32, AV1_ENC_ALL = 63
};
enum { AV1_OK = 0, AV1_ENOMEM = 5 };

uint64_t av1_enc_work_size(const struct av1e_params *p);
int av1_enc_init(void *work, uint64_t bytes, const struct av1e_params *p, uint32_t simd);
/* AV1_ENC_OUT: the temporal unit inside dst */
struct av1e_out { const uint8_t *data; uint64_t len; };
int av1_enc_frame(void *ctx, const struct av1_frame *src, uint8_t *dst, uint64_t cap,
                  struct av1e_out *out, struct av1_frame *recon);
/* the job graph of one frame (AV1_ENC_GRAPH) */
struct av1e_graph { struct dag_node *nodes; uint32_t *succ; uint32_t nnodes, nsucc; };
int av1_enc_begin(void *ctx, const struct av1_frame *src, uint8_t *dst, uint64_t cap);
void av1_enc_graph(void *ctx, struct av1e_graph *g);
uint64_t av1_enc_part_size(void *ctx);
int av1_enc_node(void *ctx, uint32_t node, void *part);
int av1_enc_finish(void *ctx, int status, struct av1e_out *out, struct av1_frame *recon);
int dag_check(const struct dag_node *nodes, uint32_t n, const uint32_t *succ, uint32_t nsucc,
              uint32_t *work);
uint64_t av1_dec_work_size(uint32_t max_w, uint32_t max_h, uint32_t n_fc);
int av1_dec_init(void *work, uint64_t bytes, uint32_t max_w, uint32_t max_h, uint32_t n_fc,
                 uint32_t simd);

/* AV1_SIMD_* flags of av1_dec_init / av1_enc_init: AVX2 kernels when the
 * host supports them. */
static uint32_t simd_flags(void)
{
    __builtin_cpu_init();
    return __builtin_cpu_supports("avx2") ? 1u : 0u;
}
int av1_dec_decode(void *ctx, const uint8_t *data, uint64_t len);
int av1_dec_frame(void *ctx, struct av1_frame *out);

struct config {
    const char *name;
    uint32_t w, h, bd, mono, q, kf, frames, flags;
    int squeeze;    /* each frame first offered a 24-byte buffer: AV1_ENOMEM */
};

/* The matrix: every tool combination of the assignment appears at least
 * once; sizes 66x34 / 97x61 are not multiples of 8. */
static const struct config matrix[] = {
    { "66x34_8b_lossless_key",   66,  34,  8, 0,   0, 0, 2, AV1_ENC_ALL, 0 },
    { "66x34_8b_q100_inter",     66,  34,  8, 0, 100, 4, 4, AV1_ENC_ALL, 0 },
    { "66x34_10b_lossless_inter", 66, 34, 10, 0,   0, 3, 3, AV1_ENC_ALL, 0 },
    { "97x61_8b_q200_inter_nofilt", 97, 61, 8, 0, 200, 3, 3, AV1_ENC_INTER | AV1_ENC_EDGE_FILTER, 0 },
    { "176x144_8b_q60_key",     176, 144,  8, 0,  60, 0, 2, AV1_ENC_DEBLOCK | AV1_ENC_CDEF | AV1_ENC_EDGE_FILTER, 0 },
    { "176x144_10b_q120_inter", 176, 144, 10, 0, 120, 3, 4, AV1_ENC_ALL, 0 },
    { "176x144_8b_mono_q180_inter", 176, 144, 8, 1, 180, 3, 3, AV1_ENC_ALL, 0 },
    { "176x144_8b_q30_lr_txsel", 176, 144, 8, 0,  30, 2, 2, AV1_ENC_INTER | AV1_ENC_LR | AV1_ENC_TX_SELECT, 0 },
    { "352x288_8b_q140_inter",  352, 288,  8, 0, 140, 8, 3, AV1_ENC_ALL, 0 },
    { "352x288_10b_mono_q40_key", 352, 288, 10, 1, 40, 0, 1, AV1_ENC_ALL, 0 },
    { "66x34_8b_q90_enomem_retry", 66,  34,  8, 0,  90, 3, 4, AV1_ENC_ALL, 1 },
    /* tile grids min(4, ceil(w / 512)) x min(2, ceil(h / 512)): 3x1, 2x2 */
    { "1040x72_8b_q120_inter_3x1tiles", 1040, 72, 8, 0, 120, 2, 2, AV1_ENC_ALL, 0 },
    { "520x520_10b_q160_inter_2x2tiles", 520, 520, 10, 0, 160, 2, 2, AV1_ENC_ALL, 0 },
};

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
            /* chroma partly follows the co-located luma, as in natural
             * pictures (what chroma-from-luma prediction exploits) */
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
static void put_le(uint8_t *p, uint64_t v, int n)
{
    for (int i = 0; i < n; i++)
        p[i] = (uint8_t)(v >> (8 * i));
}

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
            if (bd > 8) {
                row[n++] = (uint8_t)r[i];
                row[n++] = (uint8_t)(r[i] >> 8);
            } else {
                row[n++] = (uint8_t)r[i];
            }
        }
        if (fwrite(row, 1, n, f) != n) {
            free(row);
            return -1;
        }
    }
    free(row);
    return 0;
}

/* ------------------------------------------------------------ one stream */
struct result {
    uint64_t bytes;
    double seconds;     /* encode wall time (every encoder of the stream) */
    double psnr[3];
    int ok;
};

static double psnr_of(double sse, double n, uint32_t bd)
{
    double maxv = (double)((1u << bd) - 1);
    if (sse <= 0.0)
        return INFINITY;
    return 10.0 * log10(maxv * maxv * n / sse);
}

/* Encoders of one stream: E_DRIVER is av1_enc_frame; the others run the
 * frame's job graph under a graph_drive.h schedule. */
enum { E_DRIVER = -1 };
struct encoder {
    int sched;              /* E_DRIVER, GD_PERMUTED or GD_THREADS */
    void *work;
    uint8_t *buf;
    uint8_t *parts;         /* participant records, zero-filled */
    uint64_t part_bytes;
};

static int node_fn(void *ctx, uint32_t node, void *part)
{
    return av1_enc_node(ctx, node, part);
}

static int encode_one(struct encoder *e, const struct av1_frame *src, uint64_t cap,
                      struct av1e_out *out, struct av1_frame *rec)
{
    if (e->sched == E_DRIVER)
        return av1_enc_frame(e->work, src, e->buf, cap, out, rec);
    int st = av1_enc_begin(e->work, src, e->buf, cap);
    if (st)
        return st;
    struct av1e_graph g;
    av1_enc_graph(e->work, &g);
    uint32_t *work = malloc(sizeof *work * 2 * (g.nnodes ? g.nnodes : 1));
    uint32_t *remain = malloc(sizeof *remain * (g.nnodes ? g.nnodes : 1));
    if (!work || !remain || dag_check(g.nodes, g.nnodes, g.succ, g.nsucc, work) != 0) {
        fprintf(stderr, "job graph of %u nodes rejected by dag_check\n", g.nnodes);
        abort();
    }
    st = gd_run((enum gd_sched)e->sched, node_fn, e->work, g.nodes, g.succ, remain, g.nnodes,
                e->parts, e->part_bytes);
    free(work);
    free(remain);
    return av1_enc_finish(e->work, st, out, rec);
}

static int same_recon(const struct av1_frame *a, const struct av1_frame *b, uint32_t w, uint32_t h,
                      int mono)
{
    uint32_t cw = (w + 1) >> 1, ch = (h + 1) >> 1;
    for (int pl = 0; pl < (mono ? 1 : 3); pl++) {
        const uint16_t *pa = pl == 0 ? a->y : pl == 1 ? a->u : a->v;
        const uint16_t *pb = pl == 0 ? b->y : pl == 1 ? b->u : b->v;
        size_t sa = pl ? a->stride_uv : a->stride_y, sb = pl ? b->stride_uv : b->stride_y;
        for (uint32_t j = 0; j < (pl ? ch : h); j++)
            if (memcmp((const uint8_t *)pa + j * sa, (const uint8_t *)pb + j * sb,
                       (size_t)(pl ? cw : w) * 2))
                return 0;
    }
    return 1;
}

static const char *sched_name(int sched)
{
    return sched == E_DRIVER ? "serial driver" : sched == GD_PERMUTED ? "permuted graph"
                                                                       : "threaded graph";
}

/* workers < 0: the serial driver alone; 0: the driver, checked against the
 * permuted and threaded graphs (matrix); > 0: the threaded graph alone. */
static int run_stream(const struct config *c, int check, const char *ivf_path,
                      const char *yuv_path, struct result *res, int workers, int nworkers)
{
    memset(res, 0, sizeof *res);
    struct av1e_params p = { c->w, c->h, c->bd, c->mono, c->q, c->kf, c->flags, 0 };
    uint64_t need = av1_enc_work_size(&p);
    if (!need) {
        fprintf(stderr, "%s: parameters rejected\n", c->name);
        return -1;
    }
    uint64_t cap = (uint64_t)c->w * c->h * 6 + 65536;
    struct encoder enc[3];
    int nenc = 0;
    if (workers <= 0)
        enc[nenc++] = (struct encoder){ .sched = E_DRIVER };
    if (workers == 0) {
        enc[nenc++] = (struct encoder){ .sched = GD_PERMUTED };
        enc[nenc++] = (struct encoder){ .sched = GD_THREADS };
    }
    if (workers > 0)
        enc[nenc++] = (struct encoder){ .sched = GD_THREADS };
    for (int k = 0; k < nenc; k++) {
        struct encoder *e = &enc[k];
        if (posix_memalign(&e->work, 64, need) || !(e->buf = malloc(cap))) {
            fprintf(stderr, "%s: out of memory\n", c->name);
            return -1;
        }
        int st = av1_enc_init(e->work, need, &p, simd_flags());
        if (st != AV1_OK) {
            fprintf(stderr, "%s: av1_enc_init %d\n", c->name, st);
            return -1;
        }
        if (e->sched != E_DRIVER) {
            int np = e->sched == GD_THREADS ? nworkers : 1;
            e->part_bytes = av1_enc_part_size(e->work);
            if (posix_memalign((void **)&e->parts, 64, e->part_bytes * (size_t)np)) {
                fprintf(stderr, "%s: out of memory\n", c->name);
                return -1;
            }
            memset(e->parts, 0, e->part_bytes * (size_t)np);
        }
    }
    void *dwork = NULL;
    uint64_t dneed = av1_dec_work_size(c->w, c->h, 1);
    if (check && (!dneed || posix_memalign(&dwork, 64, dneed) ||
                  av1_dec_init(dwork, dneed, c->w, c->h, 1, simd_flags()) != AV1_OK)) {
        fprintf(stderr, "%s: decoder init failed\n", c->name);
        return -1;
    }
    uint32_t cw = (c->w + 1) >> 1, ch = (c->h + 1) >> 1;
    uint16_t *sy = malloc((size_t)c->w * c->h * 2);
    uint16_t *su = malloc((size_t)cw * ch * 2);
    uint16_t *sv = malloc((size_t)cw * ch * 2);
    FILE *ivf = ivf_path ? fopen(ivf_path, "wb") : NULL;
    FILE *yuv = yuv_path ? fopen(yuv_path, "wb") : NULL;
    if (!sy || !su || !sv || (ivf_path && !ivf) || (yuv_path && !yuv)) {
        fprintf(stderr, "%s: allocation / open failed\n", c->name);
        return -1;
    }
    if (ivf) {
        uint8_t h[32] = { 'D', 'K', 'I', 'F' };
        put_le(h + 4, 0, 2);
        put_le(h + 6, 32, 2);
        memcpy(h + 8, "AV01", 4);
        put_le(h + 12, c->w, 2);
        put_le(h + 14, c->h, 2);
        put_le(h + 16, 30, 4);
        put_le(h + 20, 1, 4);
        put_le(h + 24, c->frames, 4);
        fwrite(h, 1, 32, ivf);
    }
    double sse[3] = { 0, 0, 0 };
    int ok = 1;
    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    for (uint32_t t = 0; t < c->frames && ok; t++) {
        make_frame(sy, su, sv, c->w, c->h, c->bd, (int)c->mono, t);
        struct av1_frame src = {
            sy, c->mono ? NULL : su, c->mono ? NULL : sv, c->w * 2, cw * 2,
            c->w, c->h, c->w, c->h, c->bd, 1, 1, c->mono, 0, 0, 0, 0 };
        struct av1_frame rec[3];
        struct av1e_out eo[3];
        for (int k = 0; k < nenc && ok; k++) {
            struct encoder *e = &enc[k];
            int st;
            eo[k] = (struct av1e_out){ 0, 0 };
            if (c->squeeze) {
                /* a frame that does not fit is dropped without changing the
                 * encoder's reference state; the retry must then match */
                st = encode_one(e, &src, 24, &eo[k], &rec[k]);
                if (st != AV1_ENOMEM) {
                    fprintf(stderr, "%s: frame %u (%s): 24-byte buffer gave %d, not AV1_ENOMEM\n",
                            c->name, t, sched_name(e->sched), st);
                    ok = 0;
                    break;
                }
            }
            st = encode_one(e, &src, cap, &eo[k], &rec[k]);
            if (st != AV1_OK) {
                fprintf(stderr, "%s: frame %u (%s): encode failed (%d)\n", c->name, t,
                        sched_name(e->sched), st);
                ok = 0;
                break;
            }
            if (eo[k].data < e->buf || eo[k].data + eo[k].len > e->buf + cap) {
                fprintf(stderr, "%s: frame %u (%s): unit outside dst\n", c->name, t,
                        sched_name(e->sched));
                ok = 0;
                break;
            }
            if (k && (eo[k].len != eo[0].len || memcmp(eo[k].data, eo[0].data, eo[0].len) ||
                      !same_recon(&rec[k], &rec[0], c->w, c->h, (int)c->mono))) {
                fprintf(stderr, "%s: frame %u: the %s differs from the %s\n", c->name, t,
                        sched_name(e->sched), sched_name(enc[0].sched));
                ok = 0;
            }
        }
        if (!ok)
            break;
        uint64_t len = eo[0].len;
        res->bytes += len;
        if (ivf) {
            uint8_t fh[12];
            put_le(fh, len, 4);
            put_le(fh + 4, t, 8);
            fwrite(fh, 1, 12, ivf);
            fwrite(eo[0].data, 1, len, ivf);
        }
        int np = c->mono ? 1 : 3;
        const uint16_t *srcp[3] = { sy, su, sv };
        for (int pl = 0; pl < np; pl++) {
            uint32_t pw = pl ? cw : c->w, ph = pl ? ch : c->h;
            const uint16_t *rp = pl == 0 ? rec[0].y : pl == 1 ? rec[0].u : rec[0].v;
            size_t rs = pl ? rec[0].stride_uv : rec[0].stride_y;
            for (uint32_t j = 0; j < ph; j++)
                for (uint32_t i = 0; i < pw; i++) {
                    double d = (double)((const uint16_t *)((const uint8_t *)rp + j * rs))[i] -
                               (double)srcp[pl][(size_t)j * pw + i];
                    sse[pl] += d * d;
                }
        }
        if (yuv) {
            if (write_plane(yuv, rec[0].y, rec[0].stride_y, c->w, c->h, c->bd) ||
                (!c->mono && (write_plane(yuv, rec[0].u, rec[0].stride_uv, cw, ch, c->bd) ||
                              write_plane(yuv, rec[0].v, rec[0].stride_uv, cw, ch, c->bd)))) {
                fprintf(stderr, "%s: write failed\n", c->name);
                ok = 0;
            }
        }
        if (check && ok) {
            int st = av1_dec_decode(dwork, eo[0].data, len);
            struct av1_frame dec;
            if (st != AV1_OK || av1_dec_frame(dwork, &dec) != AV1_OK) {
                fprintf(stderr, "%s: frame %u: decoder rejected the temporal unit (%d)\n",
                        c->name, t, st);
                ok = 0;
                break;
            }
            if (dec.width != c->w || dec.height != c->h || dec.bit_depth != c->bd ||
                dec.mono_chrome != c->mono) {
                fprintf(stderr, "%s: frame %u: decoded format differs\n", c->name, t);
                ok = 0;
                break;
            }
            for (int pl = 0; pl < np && ok; pl++) {
                uint32_t pw = pl ? cw : c->w, ph = pl ? ch : c->h;
                const uint16_t *a = pl == 0 ? rec[0].y : pl == 1 ? rec[0].u : rec[0].v;
                const uint16_t *b = pl == 0 ? dec.y : pl == 1 ? dec.u : dec.v;
                size_t as = pl ? rec[0].stride_uv : rec[0].stride_y;
                size_t bs = pl ? dec.stride_uv : dec.stride_y;
                for (uint32_t j = 0; j < ph && ok; j++)
                    if (memcmp((const uint8_t *)a + j * as, (const uint8_t *)b + j * bs,
                               (size_t)pw * 2)) {
                        const uint16_t *ra = (const uint16_t *)((const uint8_t *)a + j * as);
                        const uint16_t *rb = (const uint16_t *)((const uint8_t *)b + j * bs);
                        uint32_t i = 0;
                        while (ra[i] == rb[i])
                            i++;
                        fprintf(stderr, "%s: frame %u plane %d (%u,%u): decoded %u, "
                                "reconstruction %u\n", c->name, t, pl, i, j, rb[i], ra[i]);
                        ok = 0;
                    }
            }
        }
    }
    clock_gettime(CLOCK_MONOTONIC, &t1);
    res->seconds = (double)(t1.tv_sec - t0.tv_sec) + 1e-9 * (double)(t1.tv_nsec - t0.tv_nsec);
    res->psnr[0] = psnr_of(sse[0], (double)c->w * c->h * c->frames, c->bd);
    res->psnr[1] = c->mono ? 0 : psnr_of(sse[1], (double)cw * ch * c->frames, c->bd);
    res->psnr[2] = c->mono ? 0 : psnr_of(sse[2], (double)cw * ch * c->frames, c->bd);
    res->ok = ok;
    if (ivf)
        fclose(ivf);
    if (yuv)
        fclose(yuv);
    free(sy);
    free(su);
    free(sv);
    for (int k = 0; k < nenc; k++) {
        free(enc[k].buf);
        free(enc[k].work);
        free(enc[k].parts);
    }
    free(dwork);
    return ok ? 0 : -1;
}

static void report(const struct config *c, const struct result *r)
{
    char py[32], pu[32], pv[32];
    snprintf(py, sizeof py, isinf(r->psnr[0]) ? "inf" : "%.2f", r->psnr[0]);
    snprintf(pu, sizeof pu, isinf(r->psnr[1]) ? "inf" : "%.2f", r->psnr[1]);
    snprintf(pv, sizeof pv, isinf(r->psnr[2]) ? "inf" : "%.2f", r->psnr[2]);
    printf("%-30s %ux%u %2u-bit %s q%-3u kf%-2u frames %u flags %2u: %s, %8.0f bits/frame, "
           "PSNR Y %s", c->name, c->w, c->h, c->bd, c->mono ? "mono " : "4:2:0", c->q, c->kf,
           c->frames, c->flags, r->ok ? "PASS" : "FAIL",
           (double)r->bytes * 8.0 / c->frames, py);
    if (!c->mono)
        printf(" U %s V %s", pu, pv);
    printf("\n");
}

int main(int argc, char **argv)
{
    struct config one = { "stream", 176, 144, 8, 0, 100, 0, 3, AV1_ENC_ALL, 0 };
    const char *ivf = NULL, *yuv = NULL, *dir = NULL;
    int check = 0, matrix_mode = 0, workers = -1;
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        const char *v = i + 1 < argc ? argv[i + 1] : NULL;
        if (!strcmp(a, "-t"))
            matrix_mode = 1;
        else if (!strcmp(a, "-M") && v) {
            matrix_mode = 1;
            dir = v;
            i++;
        } else if (!strcmp(a, "-c"))
            check = 1;
        else if (!strcmp(a, "-g"))
            one.mono = 1;
        else if (v && !strcmp(a, "-W")) { one.w = (uint32_t)atoi(v); i++; }
        else if (v && !strcmp(a, "-H")) { one.h = (uint32_t)atoi(v); i++; }
        else if (v && !strcmp(a, "-b")) { one.bd = (uint32_t)atoi(v); i++; }
        else if (v && !strcmp(a, "-q")) { one.q = (uint32_t)atoi(v); i++; }
        else if (v && !strcmp(a, "-k")) { one.kf = (uint32_t)atoi(v); i++; }
        else if (v && !strcmp(a, "-n")) { one.frames = (uint32_t)atoi(v); i++; }
        else if (v && !strcmp(a, "-f")) { one.flags = (uint32_t)atoi(v); i++; }
        else if (v && !strcmp(a, "-w")) { workers = atoi(v); i++; }
        else if (v && !strcmp(a, "-o")) { ivf = v; i++; }
        else if (v && !strcmp(a, "-r")) { yuv = v; i++; }
        else {
            fprintf(stderr, "usage: %s -t [-w workers] | -M dir | [-W w] [-H h] [-b bits] [-g] "
                    "[-q qidx] [-k kf] [-n frames] [-f flags] [-w workers] [-o out.ivf] "
                    "[-r recon.yuv] [-c]\n", argv[0]);
            return 2;
        }
    }
    if (workers > HX_CPU_MAX || (matrix_mode && workers == 0)) {
        fprintf(stderr, "%s: -w takes 1..%d workers\n", argv[0], HX_CPU_MAX);
        return 2;
    }
    if (!matrix_mode) {
        if (workers > 0)
            host_exec_start(workers);
        struct result r;
        int rc = run_stream(&one, check, ivf, yuv, &r, workers, workers);
        report(&one, &r);
        printf("encode %.3f s (%s)\n", r.seconds, workers > 0 ? "threaded graph" : "serial driver");
        return rc ? 1 : 0;
    }
    if (workers < 0)
        workers = 4;
    host_exec_start(workers);
    host_exec_yield = 1;
    int fails = 0;
    size_t n = sizeof matrix / sizeof matrix[0];
    for (size_t i = 0; i < n; i++) {
        char ipath[4096], ypath[4096];
        if (dir) {
            snprintf(ipath, sizeof ipath, "%s/%s.ivf", dir, matrix[i].name);
            snprintf(ypath, sizeof ypath, "%s/%s.yuv", dir, matrix[i].name);
        }
        struct result r;
        if (run_stream(&matrix[i], 1, dir ? ipath : NULL, dir ? ypath : NULL, &r, 0, workers))
            fails++;
        report(&matrix[i], &r);
    }
    printf("av1 encode self-check: %zu streams (serial driver, permuted graph, %d-worker graph), "
           "%d failed\n", n, workers, fails);
    return fails ? 1 : 0;
}
