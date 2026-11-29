/* AV1 encode/decode cost gate.
 *
 * Measures a complete key-frame encode (lib/media/av1_enc*.asm,
 * av1_enc_frame) and its decode (the lib/media/av1_dec.inc module set,
 * av1_dec_decode + av1_dec_frame) at 256x256 and 512x512, with the in-loop
 * filter searches (deblocking, CDEF, loop restoration) enabled and, at
 * 512x512, disabled.  Every iteration verifies that the decoded frame is
 * byte-identical to the encoder's reconstruction.  Reports bytes, the median
 * of 3 encode and decode times, throughput, and fails when the median
 * encode + decode time exceeds MEDIAN_CEIL_MS (an encode-cost regression
 * gate for the RD encoder on the reference host; see the report line).
 * One process, caller-owned buffers, no external decoder.
 */
#define _POSIX_C_SOURCE 200809L
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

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

enum { AV1_ENC_DEBLOCK = 2, AV1_ENC_CDEF = 4, AV1_ENC_LR = 8, AV1_ENC_TX_SELECT = 16, AV1_ENC_EDGE_FILTER = 32 };

uint64_t av1_enc_work_size(const struct av1e_params *p);
int av1_enc_init(void *work, uint64_t bytes, const struct av1e_params *p, uint32_t simd);
struct av1e_out { const uint8_t *data; uint64_t len; };
int av1_enc_frame(void *ctx, const struct av1_frame *src, uint8_t *dst, uint64_t cap,
                  struct av1e_out *out, struct av1_frame *recon);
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

#define ITER 3
#define QINDEX 100
#define MEDIAN_CEIL_MS 30000.0
#define FILTERS (AV1_ENC_DEBLOCK | AV1_ENC_CDEF | AV1_ENC_LR)
#define BASE (AV1_ENC_TX_SELECT | AV1_ENC_EDGE_FILTER)

static double now_ms(void)
{
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)t.tv_sec * 1e3 + (double)t.tv_nsec / 1e6;
}

/* Gradients, an edge-bounded rectangle, a sinusoid texture and noise. */
static void fill(uint16_t *y, uint16_t *u, uint16_t *v, uint32_t w, uint32_t h)
{
    uint32_t r = 12345;
    for (uint32_t j = 0; j < h; j++)
        for (uint32_t i = 0; i < w; i++) {
            r = r * 1103515245u + 12345u;
            double g = 30.0 + 150.0 * i / w + 50.0 * j / h + 20.0 * sin(0.3 * i + 0.17 * j);
            if (i > w / 4 && i < w / 2 && j > h / 3 && j < (2 * h) / 3)
                g = 0.5 * g + 100.0;
            g += (double)((r >> 16) % 7) - 3.0;
            y[(size_t)j * w + i] = (uint16_t)(g < 0 ? 0 : g > 255 ? 255 : g);
        }
    for (uint32_t j = 0; j < h / 2; j++)
        for (uint32_t i = 0; i < w / 2; i++) {
            u[(size_t)j * (w / 2) + i] = (uint16_t)(110 + (i * 37 / w) + (j * 11 / h));
            v[(size_t)j * (w / 2) + i] = (uint16_t)(150 - (i * 29 / w));
        }
}

static void sort3(double *a)
{
    for (int i = 0; i < ITER; i++)
        for (int j = i + 1; j < ITER; j++)
            if (a[j] < a[i]) {
                double t = a[i];
                a[i] = a[j];
                a[j] = t;
            }
}

static int run(uint32_t w, uint32_t h, uint32_t flags, const char *tag)
{
    struct av1e_params p = { w, h, 8, 0, QINDEX, 0, BASE | flags, 0 };
    uint64_t ework_n = av1_enc_work_size(&p), dwork_n = av1_dec_work_size(w, h, 1);
    void *ework = NULL, *dwork = NULL;
    uint16_t *y = malloc((size_t)w * h * 2), *u = malloc((size_t)w * h / 2),
             *v = malloc((size_t)w * h / 2);
    uint64_t cap = (uint64_t)w * h * 4 + 65536;
    uint8_t *stream = malloc(cap);
    if (!ework_n || !dwork_n || posix_memalign(&ework, 64, ework_n) ||
        posix_memalign(&dwork, 64, dwork_n) || !y || !u || !v || !stream) {
        printf("video_bench: allocation failed\n");
        return 1;
    }
    fill(y, u, v, w, h);
    struct av1_frame src = { y, u, v, w * 2, w, w, h, w, h, 8, 1, 1, 0, 0, 0, 0, 0 };
    double enc[ITER], dec[ITER];
    uint64_t written = 0;
    for (int it = 0; it < ITER; it++) {
        if (av1_enc_init(ework, ework_n, &p, simd_flags()) ||
            av1_dec_init(dwork, dwork_n, w, h, 1, simd_flags())) {
            printf("video_bench: init failed\n");
            return 1;
        }
        struct av1_frame rec, out;
        struct av1e_out eo = { 0, 0 };
        double t0 = now_ms();
        int e = av1_enc_frame(ework, &src, stream, cap, &eo, &rec);
        uint64_t n = eo.len;
        double t1 = now_ms();
        if (e || !n) {
            printf("video_bench: encode failed %d\n", e);
            return 1;
        }
        int d = av1_dec_decode(dwork, eo.data, n);
        if (!d)
            d = av1_dec_frame(dwork, &out);
        double t2 = now_ms();
        if (d) {
            printf("video_bench: decode failed %d\n", d);
            return 1;
        }
        for (uint32_t pl = 0; pl < 3; pl++) {
            uint32_t pw = pl ? w / 2 : w, ph = pl ? h / 2 : h;
            const uint8_t *a = (const uint8_t *)(pl == 0 ? rec.y : pl == 1 ? rec.u : rec.v);
            const uint8_t *b = (const uint8_t *)(pl == 0 ? out.y : pl == 1 ? out.u : out.v);
            size_t as = pl ? rec.stride_uv : rec.stride_y, bs = pl ? out.stride_uv : out.stride_y;
            for (uint32_t j = 0; j < ph; j++)
                if (memcmp(a + j * as, b + j * bs, (size_t)pw * 2)) {
                    printf("video_bench: decoded frame differs from the reconstruction\n");
                    return 1;
                }
        }
        enc[it] = t1 - t0;
        dec[it] = t2 - t1;
        written = n;
    }
    sort3(enc);
    sort3(dec);
    double med = enc[ITER / 2] + dec[ITER / 2];
    double mpix = (double)w * h / 1e6;
    printf("video%s %ux%u q%u bytes=%llu enc=%.2f ms dec=%.2f ms total=%.2f ms "
           "enc %.3f Mpix/s dec %.1f Mpix/s (ceiling %.0f ms) %s\n", tag, w, h, QINDEX,
           (unsigned long long)written, enc[ITER / 2], dec[ITER / 2], med,
           mpix / (enc[ITER / 2] / 1e3), mpix / (dec[ITER / 2] / 1e3), MEDIAN_CEIL_MS,
           med <= MEDIAN_CEIL_MS ? "PASS" : "FAIL");
    free(y);
    free(u);
    free(v);
    free(stream);
    free(ework);
    free(dwork);
    return med <= MEDIAN_CEIL_MS ? 0 : 1;
}

int main(void)
{
    if (run(256, 256, FILTERS, ""))
        return 1;
    if (run(512, 512, 0, "-nofilter"))
        return 1;
    if (run(512, 512, FILTERS, ""))
        return 1;
    puts("video_bench: PASS");
    return 0;
}
