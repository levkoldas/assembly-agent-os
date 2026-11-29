/*
 * av1_speed.c - host decode speed of the assembly AV1 decoder.
 *
 * usage: av1_speed [-n repeats] [-f frames] [-t threads [--fc n]] [--stages] stream.ivf
 *
 * Decodes every temporal unit of an IVF stream with av1_dec_decode and takes
 * each output frame with av1_dec_frame, once with the scalar kernel table
 * and once with the AVX2 table (when the host supports AVX2), and prints
 * per table the best wall time over the repeats, ms per frame and frames
 * per second.  The decoder context is created and sized (header-only pass,
 * av1_dec_peak_size) before timing; the timed loop covers decoding and
 * output only.  Single-threaded; there is no pass/fail gate (the result
 * depends on the host and its load).  Exit status 0 when every unit
 * decoded.
 *
 * -f limits the run to the first that many temporal units.
 * -t N (N > 1) decodes with the AVX2 table frame-threaded on N host exec
 * workers (runtime/exec.asm, tests/host_exec.c) through
 * tests/av1_host_dec.c, with --fc frame contexts (default
 * av1_dec_frame_contexts(N)), and prints for the run with the best wall
 * time over the repeats: ms per frame, frames per second, the largest
 * latency of a temporal unit (av1_dec_send of the unit to its output frame
 * in hand) and the largest gap between two consecutive outputs.  --stages
 * decodes once more with the
 * AVX2 table (scalar without AVX2) and prints, per AV1_STAGE_PROFILE stage
 * (lib/media/av1_dec.inc AV1_PROF_*), the per-temporal-unit average and
 * maximum in microseconds and the share of the decode time:
 *   stage <name> avg_us <n> max_us <n> share <pct>
 * plus the yuv420u16_to_bgrx conversion of every output frame (the player's
 * presentation step), timed separately and shared against decode + yuv.
 * Built as tests/av1_speed_split (AV1_SPLIT_PROFILE), --stages also prints
 * the share of tile_decode spent in av1_ec_read_symbol + av1_cdf_adapt.
 */
#define _POSIX_C_SOURCE 200809L
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <x86intrin.h>

#include "av1_host_dec.h"

int av1_dec_parse_headers(void *ctx, const uint8_t *data, uint64_t len);
int av1_dec_peak_size(void *ctx, uint32_t wh[2]);
void av1_dec_set_profile(void *ctx, uint64_t *prof);
#ifdef AV1_SPLIT_PROFILE
extern uint64_t av1_ec_prof[2]; /* read_symbol ticks (incl. cdf_adapt), calls */
#endif
int yuv420u16_to_bgrx(uint8_t *dst, uint64_t dst_stride, const uint16_t *y, uint64_t y_stride,
                      const uint16_t *u, const uint16_t *v, uint64_t c_stride, uint32_t width,
                      uint32_t height, uint32_t bit_depth, uint32_t matrix, uint32_t range,
                      uint32_t simd, uint32_t y0, uint32_t y1);

/* lib/media/av1_dec.inc AV1_PROF_* order; NSTAGE holds the yuv step */
enum { NPROF = 16, NSTAGE = 11 };
static const char *const stage_name[NSTAGE + 1] = {
    "header", "cdf_setup", "motion_field", "mi_reset", "tile_decode", "loop_filter",
    "cdef", "superres", "lr", "output_grain", "wrapup", "yuv_bgrx"};

struct tu {
    const uint8_t *p;
    uint32_t n;
};

static double now(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec + (double)t.tv_nsec * 1e-9;
}

/* one timed decode of the whole stream -> seconds, frames in *frames, or
 * a negative value on a decoder error */
static double run(const struct tu *tus, size_t ntus, uint32_t w, uint32_t h, uint32_t simd,
                  unsigned *frames)
{
    uint64_t need = av1_dec_work_size(w, h, 1);
    void *work = NULL;
    if (!need || posix_memalign(&work, 64, need))
        return -1;
    if (av1_dec_init(work, need, w, h, 1, simd) != AV1_OK) {
        free(work);
        return -1;
    }
    unsigned n = 0;
    double t0 = now();
    for (size_t i = 0; i < ntus; i++) {
        if (av1_dec_decode(work, tus[i].p, tus[i].n) != AV1_OK) {
            free(work);
            return -1;
        }
        struct av1_frame fr;
        int st;
        while ((st = av1_dec_frame(work, &fr)) == AV1_OK)
            n++;
        if (st != AV1_ENOFRAME) {
            free(work);
            return -1;
        }
    }
    double t = now() - t0;
    free(work);
    *frames = n;
    return t;
}

/* -t: frame-threaded; per output: the unit's latency and the gap to the
 * previous output */
struct timing {
    const double *sent;
    double last, worst_latency, worst_gap;
    unsigned frames;
};

static int took(void *arg, const struct av1_frame *fr)
{
    struct timing *t = arg;
    double n = now();
    if (n - t->sent[fr->tag] > t->worst_latency)
        t->worst_latency = n - t->sent[fr->tag];
    if (t->frames && n - t->last > t->worst_gap)
        t->worst_gap = n - t->last;
    t->last = n;
    t->frames++;
    return 0;
}

/* one timed frame-threaded decode -> seconds, or a negative value on an
 * error */
static double run_threaded(const struct tu *tus, size_t ntus, uint32_t w, uint32_t h,
                           int threads, uint32_t n_fc, struct timing *t)
{
    uint64_t need = av1_dec_work_size(w, h, n_fc);
    void *work = NULL;
    double *sent = malloc(sizeof *sent * ntus);
    struct av1_host_dec hd;
    if (!need || !sent || posix_memalign(&work, 64, need) ||
        av1_dec_init(work, need, w, h, n_fc, AV1_SIMD_AVX2) != AV1_OK ||
        av1_host_dec_init(&hd, work, n_fc, threads))
        return -1;
    *t = (struct timing){.sent = sent};
    double t0 = now();
    for (size_t i = 0; i < ntus; i++) {
        sent[i] = now();
        if (av1_host_dec_unit(&hd, tus[i].p, tus[i].n, i, took, t) != AV1_OK)
            return -1;
    }
    if (av1_host_dec_flush(&hd, took, t) != AV1_OK)
        return -1;
    double s = now() - t0;
    av1_host_dec_free(&hd);
    free(work);
    free(sent);
    return s;
}

/* --stages: one profiled AVX2 decode; per-TU stage ticks -> avg/max/share */
static int stages(const struct tu *tus, size_t ntus, uint32_t w, uint32_t h, uint32_t simd)
{
    uint64_t need = av1_dec_work_size(w, h, 1);
    void *work = NULL;
    uint8_t *bgrx = malloc((size_t)w * h * 4);
    if (!need || !bgrx || posix_memalign(&work, 64, need) ||
        av1_dec_init(work, need, w, h, 1, simd) != AV1_OK)
        return -1;
    uint64_t prof[NPROF] = {0}, prev[NPROF] = {0};
    uint64_t sum[NSTAGE + 1] = {0}, max[NSTAGE + 1] = {0}, total = 0;
    av1_dec_set_profile(work, prof);
    /* TSC frequency against CLOCK_MONOTONIC over the whole run */
    double t0 = now();
    uint64_t c0 = __rdtsc();
    for (size_t i = 0; i < ntus; i++) {
        uint64_t u0 = __rdtsc();
        if (av1_dec_decode(work, tus[i].p, tus[i].n) != AV1_OK)
            return -1;
        struct av1_frame fr;
        int st;
        uint64_t yuv = 0;
        while ((st = av1_dec_frame(work, &fr)) == AV1_OK) {
            uint64_t y0 = __rdtsc();
            if (yuv420u16_to_bgrx(bgrx, (uint64_t)w * 4, fr.y, fr.stride_y, fr.u, fr.v,
                                  fr.stride_uv, fr.width, fr.height, fr.bit_depth, 1, 0,
                                  simd, 0, fr.height) != 0)
                return -1;
            yuv += __rdtsc() - y0;
        }
        if (st != AV1_ENOFRAME)
            return -1;
        total += __rdtsc() - u0;
        for (int k = 0; k < NSTAGE; k++) {
            uint64_t d = prof[k] - prev[k];
            prev[k] = prof[k];
            sum[k] += d;
            if (d > max[k])
                max[k] = d;
        }
        sum[NSTAGE] += yuv;
        if (yuv > max[NSTAGE])
            max[NSTAGE] = yuv;
    }
    double ghz = (double)(__rdtsc() - c0) / (now() - t0) * 1e-9;
    double us = 1.0 / (ghz * 1e3);
    for (int k = 0; k <= NSTAGE; k++)
        printf("stage %-13s avg_us %8.1f max_us %8.1f share %5.1f\n", stage_name[k],
               sum[k] * us / ntus, max[k] * us, 100.0 * sum[k] / total);
    printf("stage %-13s avg_us %8.1f (%.2f GHz TSC, %zu units)\n", "unit_total",
           total * us / ntus, ghz, ntus);
#ifdef AV1_SPLIT_PROFILE
    /* the probe's own cost: one back-to-back rdtsc pair per call */
    uint64_t best = UINT64_MAX;
    for (int i = 0; i < 1000000; i++) {
        uint64_t a = __rdtsc(), b = __rdtsc();
        if (b - a < best)
            best = b - a;
    }
    double ent = (double)av1_ec_prof[0] - (double)best * av1_ec_prof[1];
    printf("entropy read_symbol+cdf_adapt calls %llu avg_us %8.1f share_of_tile %5.1f "
           "(probe cost %llu ticks/call removed; tile time includes the residual probe cost)\n",
           (unsigned long long)av1_ec_prof[1], ent * us / ntus, 100.0 * ent / sum[4],
           (unsigned long long)best);
#endif
    free(work);
    free(bgrx);
    return 0;
}

int main(int argc, char **argv)
{
    const char *path = NULL;
    int repeats = 3, threads = 1, want_stages = 0, n_fc = 0;
    long max_frames = -1;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "-n") && i + 1 < argc)
            repeats = atoi(argv[++i]);
        else if (!strcmp(argv[i], "-f") && i + 1 < argc)
            max_frames = atol(argv[++i]);
        else if (!strcmp(argv[i], "-t") && i + 1 < argc)
            threads = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--fc") && i + 1 < argc)
            n_fc = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--stages"))
            want_stages = 1;
        else
            path = argv[i];
    }
    if (!path || repeats < 1 || max_frames == 0) {
        fprintf(stderr, "usage: %s [-n repeats] [-f frames] [-t threads [--fc n]] [--stages] "
                "stream.ivf\n",
                argv[0]);
        return 2;
    }
    if (threads < 1 || threads > HX_CPU_MAX - 1 || n_fc < 0 || n_fc > AV1_MAX_FC) {
        fprintf(stderr, "%s: -t %d --fc %d: 1..%d participants, 1..%d frame contexts\n",
                argv[0], threads, n_fc, HX_CPU_MAX - 1, AV1_MAX_FC);
        return 2;
    }
    if (!n_fc)
        n_fc = (int)av1_dec_frame_contexts((uint32_t)threads);
    FILE *f = fopen(path, "rb");
    if (!f) {
        perror(path);
        return 2;
    }
    fseek(f, 0, SEEK_END);
    long size = ftell(f);
    fseek(f, 0, SEEK_SET);
    uint8_t *data = malloc((size_t)size);
    if (!data || fread(data, 1, (size_t)size, f) != (size_t)size || size < 32 ||
        memcmp(data, "DKIF", 4)) {
        fprintf(stderr, "%s: not an IVF file\n", path);
        return 2;
    }
    fclose(f);
    size_t ntus = 0, cap = 1024;
    struct tu *tus = malloc(cap * sizeof *tus);
    size_t off = data[6] | data[7] << 8;
    while (off + 12 <= (size_t)size) {
        uint32_t len = data[off] | data[off + 1] << 8 | data[off + 2] << 16 | (uint32_t)data[off + 3] << 24;
        if (off + 12 + len > (size_t)size)
            break;
        if (max_frames > 0 && ntus == (size_t)max_frames)
            break;
        if (ntus == cap)
            tus = realloc(tus, (cap *= 2) * sizeof *tus);
        tus[ntus].p = data + off + 12;
        tus[ntus].n = len;
        ntus++;
        off += 12 + len;
    }
    /* size the decoder from the frames the stream codes */
    uint64_t sb = av1_dec_work_size(16, 16, 1);
    void *hctx = NULL;
    uint32_t wh[2];
    if (posix_memalign(&hctx, 64, sb) || av1_dec_init(hctx, sb, 16, 16, 1, 0) != AV1_OK)
        return 1;
    for (size_t i = 0; i < ntus; i++)
        if (av1_dec_parse_headers(hctx, tus[i].p, tus[i].n) != AV1_OK) {
            fprintf(stderr, "%s: header pass failed at unit %zu\n", path, i);
            return 1;
        }
    if (av1_dec_peak_size(hctx, wh) != AV1_OK)
        return 1;
    free(hctx);
    __builtin_cpu_init();
    int tables = __builtin_cpu_supports("avx2") ? 2 : 1;
    printf("%s: %zu temporal units, %ux%u\n", path, ntus, wh[0], wh[1]);
    if (threads > 1) {
        if (tables < 2) {
            fprintf(stderr, "%s: -t needs AVX2\n", path);
            return 2;
        }
        host_exec_start(threads);
        double best = 0;
        struct timing bt = {0};
        for (int r = 0; r < repeats; r++) {
            struct timing t;
            double sec = run_threaded(tus, ntus, wh[0], wh[1], threads, (uint32_t)n_fc, &t);
            if (sec < 0) {
                fprintf(stderr, "%s: decode failed\n", path);
                return 1;
            }
            if (r == 0 || sec < best) {
                best = sec;
                bt = t;
            }
        }
        printf("  avx2 -t %d --fc %d %u frames  %.3f s  %.2f ms/frame  %.1f fps  "
               "worst unit latency %.1f ms  worst output gap %.1f ms\n",
               threads, n_fc, bt.frames, best, 1e3 * best / bt.frames, bt.frames / best,
               1e3 * bt.worst_latency, 1e3 * bt.worst_gap);
        return 0;
    }
    if (want_stages) {
        if (stages(tus, ntus, wh[0], wh[1], tables == 2 ? AV1_SIMD_AVX2 : 0) < 0) {
            fprintf(stderr, "%s: decode failed\n", path);
            return 1;
        }
        return 0;
    }
    for (int t = 0; t < tables; t++) {
        double best = 0;
        unsigned frames = 0;
        for (int r = 0; r < repeats; r++) {
            double s = run(tus, ntus, wh[0], wh[1], t ? AV1_SIMD_AVX2 : 0, &frames);
            if (s < 0) {
                fprintf(stderr, "%s: decode failed\n", path);
                return 1;
            }
            if (r == 0 || s < best)
                best = s;
        }
        printf("  %-6s %u frames  %.3f s  %.2f ms/frame  %.1f fps\n", t ? "avx2" : "scalar", frames,
               best, 1e3 * best / frames, frames / best);
    }
    free(tus);
    free(data);
    return 0;
}
