/* Host known-answer tests for lib/media/dsp_audio.asm: the float32 stereo
 * mixer (gain, ramps, mute, NaN/Inf sanitising, soft-knee limiter) and the
 * polyphase resampler (identity, FIR convolution across ring wrap, linear
 * interpolation on a ramp, windowed-sinc DC/sine, bounded ratio slewing and
 * push/pull flow control) and the Kaiser-windowed sinc table design.  Expected values are derived from the documented
 * closed forms in double precision, never from the implementation. */
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define PI 3.14159265358979323846

extern long mix_init(void *state, void *streams, uint32_t count, uint32_t limit_bits);
extern long mix_stream_init(void *stream, const float *src, uint64_t frames, uint32_t gain_bits);
extern long mix_stream_set_gain(void *stream, uint32_t target_bits, uint32_t ramp);
extern long mix_stream_set_mute(void *stream, uint32_t mute, uint32_t ramp);
extern long mix_process(void *state, float *out, uint64_t frames);
extern long rs_init(void *state, const float *coef, float *hist, uint32_t phases,
                    uint32_t taps, uint32_t cap);
extern uint64_t rs_push(void *state, const float *src, uint64_t frames);
extern uint64_t rs_pull(void *state, float *dst, uint64_t max_frames);
extern long rs_set_ratio(void *state, uint32_t target_bits, uint32_t maxcorr_bits);
extern long rs_design_kaiser(float *coef, uint32_t phases, uint32_t taps, double cutoff,
                             double beta);

typedef struct {
    const float *src;
    uint64_t left;
    float gain, target, step;
    uint32_t ramp, flags, reserved;
    uint64_t done;
} stream_t;
typedef struct {
    stream_t *streams;
    uint32_t count;
    float limit;
    uint64_t frames;
} mixer_t;
typedef struct {
    const float *coef;
    float *hist;
    uint32_t cap, phases, taps;
    float ratio, target, maxcorr;
    uint64_t pos, incount, outcount;
    uint32_t flags, reserved;
} rs_t;
_Static_assert(sizeof(stream_t) == 48, "stream record");
_Static_assert(sizeof(mixer_t) == 24, "mixer record");
_Static_assert(sizeof(rs_t) == 72, "resampler record");

static uint32_t fbits(float f) { uint32_t b; memcpy(&b, &f, 4); return b; }

static int fail(int id, const char *what) {
    printf("dsp_audio_test: %d %s\n", id, what);
    return id;
}

/* Documented limiter: knee = 0.75*limit; above it u = (|x|-knee)/(limit-knee)
 * capped at 8, y = knee + (limit-knee)*u(27+u^2)/(27+9u^2), clamped to limit;
 * non-finite sums become 0. */
static double limiter_ref(double x, double limit) {
    if (!isfinite(x)) return 0;
    double a = fabs(x), knee = 0.75 * limit;
    if (a <= knee) return x;
    double u = (a - knee) / (limit - knee);
    if (u > 8) u = 8;
    double y = knee + (limit - knee) * u * (27 + u * u) / (27 + 9 * u * u);
    if (y > limit) y = limit;
    return x < 0 ? -y : y;
}

static int test_mixer(void) {
    mixer_t m;
    stream_t s[3];
    float out[64];

    if (mix_init(NULL, s, 1, 0) != 1) return fail(1, "mix_init null state");
    if (mix_init(&m, NULL, 1, 0) != 1) return fail(1, "mix_init null streams");

    /* 1: no contributing stream -> exact silence over vector and tail. */
    memset(s, 0, sizeof s);
    if (mix_init(&m, s, 0, 0) != 0) return fail(1, "init");
    for (int i = 0; i < 64; i++) out[i] = 123.0f;
    if (mix_process(&m, out, 7) != 0) return fail(1, "process");
    for (int i = 0; i < 14; i++) if (out[i] != 0.0f) return fail(1, "silence");
    if (out[14] != 123.0f) return fail(1, "wrote past frames");
    if (m.frames != 7 || m.limit != 1.0f) return fail(1, "state");

    /* 2: weighted sum below the knee is exact; short stream stops early and
     * a disabled stream is inert. */
    static const float a[10] = {0.5f, -0.5f, 0.25f, 0.125f, -0.25f, 0.375f, 0.0f, 1.0f, -1.0f, 0.5f};
    static const float b[6] = {1.0f, 0.5f, -1.0f, 0.25f, 0.75f, -0.75f};
    static const float c[2] = {9.0f, 9.0f};
    mix_init(&m, s, 3, 0);
    mix_stream_init(&s[0], a, 5, fbits(0.5f));
    mix_stream_init(&s[1], b, 3, fbits(0.25f));
    mix_stream_init(&s[2], c, 1, fbits(1.0f));
    s[2].flags = 0;
    if (mix_process(&m, out, 5) != 0) return fail(2, "process");
    for (int f = 0; f < 5; f++) {
        for (int ch = 0; ch < 2; ch++) {
            double want = 0.5 * a[f * 2 + ch] + (f < 3 ? 0.25 * b[f * 2 + ch] : 0.0);
            if (out[f * 2 + ch] != (float)want) return fail(2, "sum");
        }
    }
    if (s[0].left != 0 || s[0].done != 5 || s[0].src != a + 10) return fail(2, "stream0 accounting");
    if (s[1].left != 0 || s[1].done != 3 || s[1].src != b + 6) return fail(2, "stream1 accounting");
    if (s[2].left != 1 || s[2].done != 0 || s[2].src != c) return fail(2, "disabled stream consumed");
    if (m.frames != 5) return fail(2, "frames");

    /* 3: soft-knee limiter against the closed form, two limits; values sit
     * in both the 4-wide and the scalar tail paths. */
    static const float lim_in[10] = {0.75f, 0.9f, 1.0f, 2.0f, 100.0f, -0.9f, -5.0f, 0.3f, 1e30f, -0.76f};
    static const float limits[2] = {1.0f, 0.5f};
    for (int li = 0; li < 2; li++) {
        mix_init(&m, s, 1, fbits(limits[li]));
        if (m.limit != limits[li]) return fail(3, "limit stored");
        mix_stream_init(&s[0], lim_in, 5, fbits(1.0f));
        mix_process(&m, out, 5);
        for (int i = 0; i < 10; i++) {
            double want = limiter_ref(lim_in[i], limits[li]);
            if (fabs(out[i] - want) > 2e-6 * limits[li]) return fail(3, "limiter");
            if (fabs(out[i]) > limits[li]) return fail(3, "limiter exceeds ceiling");
        }
    }
    /* Invalid ceilings fall back to 1.0. */
    static const float bad_limits[4] = {NAN, INFINITY, -1.0f, 17.0f};
    for (int i = 0; i < 4; i++) {
        mix_init(&m, s, 1, fbits(bad_limits[i]));
        if (m.limit != 1.0f) return fail(3, "default limit");
    }

    /* 4: non-finite sums are zeroed in vector and tail positions. */
    float nf[10] = {NAN, 0.5f, INFINITY, -INFINITY, 0.25f, 0.125f, 0.0f, 0.0f, -NAN, INFINITY};
    mix_init(&m, s, 1, 0);
    mix_stream_init(&s[0], nf, 5, fbits(1.0f));
    mix_process(&m, out, 5);
    static const float nf_want[10] = {0, 0.5f, 0, 0, 0.25f, 0.125f, 0, 0, 0, 0};
    for (int i = 0; i < 10; i++) if (out[i] != nf_want[i]) return fail(4, "nan/inf");

    /* 5: linear gain ramp from a genuine zero gain: frame k of an R-frame
     * ramp uses g0 + k*(target-g0)/R, then the target exactly. */
    float half[32];
    for (int i = 0; i < 32; i++) half[i] = 0.5f;
    mix_init(&m, s, 1, 0);
    mix_stream_init(&s[0], half, 16, 0);
    mix_process(&m, out, 2);
    if (out[0] != 0.0f || out[3] != 0.0f) return fail(5, "zero gain is not a default");
    mix_stream_set_gain(&s[0], fbits(1.0f), 4);
    /* Split the ramp across two calls; it must continue seamlessly. */
    mix_process(&m, out, 2);
    mix_process(&m, out + 4, 4);
    static const float ramp_want[6] = {0.0f, 0.125f, 0.25f, 0.375f, 0.5f, 0.5f};
    for (int f = 0; f < 6; f++)
        if (out[f * 2] != ramp_want[f] || out[f * 2 + 1] != ramp_want[f]) return fail(5, "ramp");
    /* Immediate mute, then unmute with a two-frame ramp back to the target. */
    mix_stream_set_mute(&s[0], 1, 0);
    mix_process(&m, out, 1);
    if (out[0] != 0.0f || out[1] != 0.0f) return fail(5, "immediate mute");
    mix_stream_set_mute(&s[0], 0, 2);
    mix_process(&m, out, 3);
    if (out[0] != 0.0f || out[2] != 0.25f || out[4] != 0.5f) return fail(5, "unmute ramp");
    /* Gain changes while muted are remembered but stay silent. */
    mix_stream_set_mute(&s[0], 1, 0);
    mix_stream_set_gain(&s[0], fbits(0.5f), 0);
    mix_process(&m, out, 1);
    if (out[0] != 0.0f) return fail(5, "gain while muted");
    mix_stream_set_mute(&s[0], 0, 0);
    mix_process(&m, out, 1);
    if (out[0] != 0.25f) return fail(5, "target after unmute");
    /* Non-finite and negative targets become zero; huge targets clamp to 16. */
    mix_stream_set_gain(&s[0], fbits(NAN), 0);
    if (s[0].target != 0.0f) return fail(5, "nan target");
    mix_stream_set_gain(&s[0], fbits(-2.0f), 0);
    if (s[0].target != 0.0f) return fail(5, "negative target");
    mix_stream_set_gain(&s[0], fbits(100.0f), 0);
    if (s[0].target != 16.0f) return fail(5, "huge target");
    return 0;
}

/* Pulls everything currently producible into out[*n]. */
static void pull_all(rs_t *st, float *out, size_t *n, size_t cap) {
    for (;;) {
        uint64_t got = rs_pull(st, out + *n, cap - *n);
        *n += got;
        if (got == 0 || *n == cap) return;
    }
}

/* Streams src through st in varying chunk sizes, exercising ring wrap. */
static size_t stream_all(rs_t *st, const float *src, size_t len, float *out, size_t cap) {
    size_t in = 0, n = 0, chunk = 1;
    while (in < len) {
        size_t want = len - in < chunk ? len - in : chunk;
        in += rs_push(st, src + in, want);
        pull_all(st, out, &n, cap);
        chunk = chunk % 5 + 1;
    }
    pull_all(st, out, &n, cap);
    return n;
}

/* Table per the documented convention c[p][j] = h(j - d_p), d_p = T/2 - p/P,
 * rows normalised to unity DC gain. */
static void design_table(float *coef, int phases, int taps, int sinc) {
    for (int p = 0; p < phases; p++) {
        double d = taps / 2.0 - (double)p / phases, sum = 0, row[64];
        for (int j = 0; j < taps; j++) {
            double t = j - d, h;
            if (sinc) {
                const double fc = 0.45;
                double s = t == 0 ? 2 * fc : sin(2 * PI * fc * t) / (PI * t);
                double w = fabs(t) >= taps / 2.0 ? 0 : 0.5 + 0.5 * cos(PI * t / (taps / 2.0));
                h = s * w;
            } else {
                h = fabs(t) < 1 ? 1 - fabs(t) : 0;
            }
            row[j] = h;
            sum += h;
        }
        for (int j = 0; j < taps; j++) coef[p * taps + j] = (float)(row[j] / sum);
    }
}

static int test_resampler(void) {
    rs_t st;
    float hist[64], out[2048], src[1024];
    static float coef[16 * 16];

    /* Argument validation and ratio clamping. */
    if (rs_init(&st, coef, hist, 1, 4, 3) != 1) return fail(10, "cap < taps");
    if (rs_init(&st, coef, hist, 1, 0, 3) != 1) return fail(10, "taps 0");
    if (rs_init(&st, coef, hist, 0, 1, 3) != 1) return fail(10, "phases 0");
    if (rs_init(&st, NULL, hist, 1, 1, 3) != 1) return fail(10, "null coef");
    coef[0] = 1.0f;
    if (rs_init(&st, coef, hist, 1, 1, 8) != 0) return fail(10, "init");
    if (st.ratio != 1.0f || st.pos != 0) return fail(10, "initial state");
    if (rs_set_ratio(&st, fbits(-1.0f), 0) != 1) return fail(10, "negative ratio");
    if (rs_set_ratio(&st, fbits(NAN), 0) != 1) return fail(10, "nan ratio");
    if (rs_set_ratio(&st, 0, 0) != 1) return fail(10, "zero ratio");
    if (rs_set_ratio(&st, fbits(1.0f), fbits(-0.5f)) != 1) return fail(10, "negative maxcorr");
    if (rs_set_ratio(&st, fbits(1000.0f), fbits(4.0f)) != 0) return fail(10, "clamp call");
    if (st.target != 256.0f || st.maxcorr != 1.0f) return fail(10, "clamp values");
    if (rs_set_ratio(&st, fbits(1e-6f), fbits(1e-9f)) != 0) return fail(10, "clamp call");
    if (st.target != 1.0f / 256.0f || st.maxcorr != 1.0f / 65536.0f) return fail(10, "clamp low");

    uint32_t seed = 1;
    for (int i = 0; i < 1024; i++) {
        seed = seed * 1103515245u + 12345u;
        src[i] = (float)((int)(seed >> 16 & 0x7fff) - 16384) / 16384.0f;
    }

    /* 11: T=1, P=1 identity is an exact copy through a small ring. */
    rs_init(&st, coef, hist, 1, 1, 3);
    size_t n = stream_all(&st, src, 300, out, 2048);
    if (n != 300) return fail(11, "identity count");
    for (size_t i = 0; i < n; i++) if (out[i] != src[i]) return fail(11, "identity");

    /* 12: 3-tap FIR through a 5-sample ring vs direct convolution:
     * y[n] = sum_j c[j] x[n+2-j]. */
    static const float fir[3] = {0.25f, 0.5f, 0.125f};
    rs_init(&st, fir, hist, 1, 3, 5);
    n = stream_all(&st, src, 500, out, 2048);
    if (n != 498) return fail(12, "fir count");
    for (size_t i = 0; i < n; i++) {
        double want = 0.25 * src[i + 2] + 0.5 * src[i + 1] + 0.125 * src[i];
        if (fabs(out[i] - want) > 1e-6) return fail(12, "fir");
    }

    /* 13: linear interpolation (T=2, P=4) on a ramp x[k]=k at ratio 0.75.
     * The first output is at position T-1 = 1; with maxcorr 1 the ratio
     * reaches 0.75 after it, so pos_n = 1 + 0.75n and the documented group
     * delay T/2 = 1 gives y_n = pos_n - 1 = 0.75n exactly. */
    float lin[4 * 2], ramp[64];
    design_table(lin, 4, 2, 0);
    for (int i = 0; i < 64; i++) ramp[i] = (float)i;
    rs_init(&st, lin, hist, 4, 2, 16);
    rs_set_ratio(&st, fbits(0.75f), fbits(1.0f));
    n = stream_all(&st, ramp, 64, out, 2048);
    /* Outputs exist while floor(1 + 0.75n) < 64, i.e. n <= 83. */
    if (n != 84) return fail(13, "linear count");
    for (size_t i = 0; i < n; i++) if (out[i] != 0.75f * (float)i) return fail(13, "linear ramp");

    /* 14: bounded slewing, T=1 identity, target 2 with maxcorr 0.25:
     * ratios 1.25, 1.5, 1.75, 2, ... give positions 0, 1.25, 2.75, 4.5,
     * 6.5, 8.5 and outputs x[floor(pos)]. */
    rs_init(&st, coef, hist, 1, 1, 32);
    rs_set_ratio(&st, fbits(2.0f), fbits(0.25f));
    if (rs_push(&st, ramp, 32) != 32) return fail(14, "push");
    n = rs_pull(&st, out, 6);
    static const float slew_want[6] = {0, 1, 2, 4, 6, 8};
    if (n != 6) return fail(14, "count");
    for (int i = 0; i < 6; i++) if (out[i] != slew_want[i]) return fail(14, "slew");
    if (st.ratio != 2.0f || st.outcount != 6) return fail(14, "state");

    /* 15: flow control.  cap=4, T=2: the first output (index 1) needs
     * x[0..1], so the ring accepts x[0..3]; after outputs at 1, 2, 3 the next
     * needs x[3..4] and exactly three more frames fit. */
    rs_init(&st, lin, hist, 4, 2, 4);
    if (rs_push(&st, ramp, 10) != 4) return fail(15, "first push");
    if (rs_push(&st, ramp + 4, 6) != 0) return fail(15, "full ring");
    if (rs_pull(&st, out, 10) != 3) return fail(15, "pull");
    if (rs_push(&st, ramp + 4, 6) != 3) return fail(15, "refill");
    if (out[0] != 0.0f || out[1] != 1.0f || out[2] != 2.0f) return fail(15, "values");

    /* 16: 16-phase, 16-tap Hann-windowed sinc (cutoff 0.45) at ratio 1.37:
     * DC passes at unity, and a low-frequency sine matches
     * sin(w (pos - T/2)) at the phase-quantised position. */
    design_table(coef, 16, 16, 1);
    for (int i = 0; i < 1024; i++) src[i] = 0.6f;
    rs_init(&st, coef, hist, 16, 16, 40);
    rs_set_ratio(&st, fbits(1.37f), fbits(1.0f));
    n = stream_all(&st, src, 1024, out, 2048);
    if (n < 700) return fail(16, "dc count");
    for (size_t i = 0; i < n; i++) if (fabs(out[i] - 0.6) > 1e-5) return fail(16, "dc");

    const double w = 2 * PI * 0.01;
    for (int i = 0; i < 1024; i++) src[i] = (float)sin(w * i);
    rs_init(&st, coef, hist, 16, 16, 40);
    rs_set_ratio(&st, fbits(1.37f), fbits(1.0f));
    n = stream_all(&st, src, 1024, out, 2048);
    uint64_t pos = (uint64_t)15 << 32, inc = (uint64_t)llrint((double)1.37f * 4294967296.0);
    double maxerr = 0;
    for (size_t i = 0; i < n; i++) {
        double ip = (double)(pos >> 32);
        double ph = floor((double)(uint32_t)pos * 16 / 4294967296.0) / 16;
        double e = fabs(out[i] - sin(w * (ip + ph - 8)));
        if (e > maxerr) maxerr = e;
        pos += inc;
    }
    /* Windowed-sinc passband error at 0.01 cycles/sample is far below this
     * bound; position is modelled exactly, so the bound checks the kernel. */
    if (maxerr > 1e-3) { printf("sine maxerr %g\n", maxerr); return fail(16, "sine"); }
    return 0;
}

/* Modified Bessel function I0 by its power series, in long double. */
static long double bessel_i0(long double x) {
    long double q = x * x / 4, term = 1, sum = 1;
    for (int k = 1; k < 200 && term > sum * 1e-21L; k++) {
        term *= q / ((long double)k * k);
        sum += term;
    }
    return sum;
}

/* rs_design_kaiser against the documented formula evaluated in long double:
 * h(t) = sinc(fc t) I0(beta sqrt(1 - (2t/T)^2)), t = j - (T/2 - p/P), rows
 * normalised to unit sum. */
static int test_design(void) {
    static float coef[256 * 64];
    if (rs_design_kaiser(NULL, 4, 4, 0.5, 5) != 1) return fail(20, "null table");
    if (rs_design_kaiser(coef, 0, 4, 0.5, 5) != 1) return fail(20, "zero phases");
    if (rs_design_kaiser(coef, 4, 0, 0.5, 5) != 1) return fail(20, "zero taps");
    if (rs_design_kaiser(coef, 4, 4, 0, 5) != 1) return fail(20, "zero cutoff");
    if (rs_design_kaiser(coef, 4, 4, 1.5, 5) != 1) return fail(20, "cutoff above 1");
    if (rs_design_kaiser(coef, 4, 4, NAN, 5) != 1) return fail(20, "nan cutoff");
    if (rs_design_kaiser(coef, 4, 4, 0.5, -1) != 1) return fail(20, "negative beta");
    static const struct { int phases, taps; double fc, beta; } cases[] = {
        {256, 64, 0.9137, 8.6}, {256, 64, 0.4137, 8.6}, {16, 16, 0.5, 5.0}, {3, 7, 1.0, 0.0},
    };
    for (size_t c = 0; c < sizeof cases / sizeof cases[0]; c++) {
        int P = cases[c].phases, T = cases[c].taps;
        if (rs_design_kaiser(coef, P, T, cases[c].fc, cases[c].beta) != 0) return fail(21, "design");
        for (int p = 0; p < P; p++) {
            long double row[64], sum = 0, d = T / 2.0L - (long double)p / P;
            for (int j = 0; j < T; j++) {
                long double t = j - d, r = 2 * t / T, h = 0;
                if (1 - r * r > 0) {
                    long double x = PI * cases[c].fc * t;
                    h = (x == 0 ? 1 : sinl(x) / x) * bessel_i0(cases[c].beta * sqrtl(1 - r * r));
                }
                row[j] = h;
                sum += h;
            }
            double rowsum = 0;
            for (int j = 0; j < T; j++) {
                double want = (double)(row[j] / sum), got = coef[p * T + j];
                rowsum += got;
                if (fabs(got - want) > 1.2e-7 * fmax(1.0, fabs(want)))
                    return fail(22, "coefficient");
            }
            if (fabs(rowsum - 1.0) > 1e-5) return fail(22, "row sum");
        }
    }

    /* 23: 44.1 kHz -> 48 kHz with the engine's table (P 256, T 64): a
     * 1 kHz sine is reproduced at the phase-quantised position. */
    rs_t st;
    static float hist[1024], src[4096], out[8192];
    rs_design_kaiser(coef, 256, 64, 0.9137, 8.6);
    const double w = 2 * PI * 1000.0 / 44100.0;
    for (int i = 0; i < 4096; i++) src[i] = (float)(0.5 * sin(w * i));
    rs_init(&st, coef, hist, 256, 64, 1024);
    float ratio = 44100.0f / 48000.0f;
    rs_set_ratio(&st, fbits(ratio), fbits(1.0f));
    size_t n = stream_all(&st, src, 4096, out, 8192);
    if (n < 4000) return fail(23, "count");
    uint64_t pos = (uint64_t)63 << 32, inc = (uint64_t)llrint((double)ratio * 4294967296.0);
    double maxerr = 0;
    for (size_t i = 0; i < n; i++) {
        double ip = (double)(pos >> 32);
        double ph = floor((double)(uint32_t)pos * 256 / 4294967296.0) / 256;
        double e = fabs(out[i] - 0.5 * sin(w * (ip + ph - 32)));
        if (e > maxerr) maxerr = e;
        pos += inc;
    }
    if (maxerr > 1e-3) { printf("kaiser sine maxerr %g\n", maxerr); return fail(23, "sine"); }
    return 0;
}

int main(void) {
    int r = test_mixer();
    if (r) return r;
    r = test_resampler();
    if (r) return r;
    r = test_design();
    if (r) return r;
    puts("dsp_audio_test: passed");
    return 0;
}
