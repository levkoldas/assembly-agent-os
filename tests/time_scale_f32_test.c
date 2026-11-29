#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern size_t time_scale_f32_work_bytes(size_t in_len, size_t channels,
                                        int mode);
extern long phase_vocoder_f32(const float *in, size_t in_len, float *out,
                              size_t out_cap, float ratio, void *work,
                              int mode, int channels);
extern long wsola_f32(const float *in, size_t in_len, float *out, size_t out_cap,
                      float ratio, void *work, int channels);
extern float ts_wrap(float x);

enum { N = 256, PV = 0, PV_LOCKED = 1, WSOLA = 2 };
static const double PI = 3.14159265358979323846;

static int failures;
static void check(int c, const char *m) {
    if (!c) {
        printf("FAIL %s\n", m);
        failures++;
    }
}

static void *work_alloc(size_t bytes) {
    unsigned char *p = malloc(bytes + 64);
    if (!p) {
        printf("FAIL allocation\n");
        exit(1);
    }
    memset(p, 0xCD, bytes + 64);
    return p;
}

static int guard_ok(const void *p, size_t bytes) {
    const unsigned char *q = p;
    for (int i = 0; i < 64; i++)
        if (q[bytes + i] != 0xCD) return 0;
    return 1;
}

static int all_finite(const float *a, size_t n) {
    for (size_t i = 0; i < n; i++)
        if (!isfinite(a[i])) return 0;
    return 1;
}

static double rel_rms(const float *a, const float *b, size_t n) {
    double e = 0.0, s = 0.0;
    for (size_t i = 0; i < n; i++) {
        double d = (double)a[i] - (double)b[i];
        e += d * d;
        s += (double)b[i] * (double)b[i];
    }
    return sqrt(e / (s + 1e-30));
}

static double corr(const float *a, const float *b, size_t n) {
    double ab = 0.0, aa = 0.0, bb = 0.0;
    for (size_t i = 0; i < n; i++) {
        ab += (double)a[i] * (double)b[i];
        aa += (double)a[i] * (double)a[i];
        bb += (double)b[i] * (double)b[i];
    }
    return ab / sqrt(aa * bb + 1e-30);
}

static void hann_window(float *w) {
    for (int n = 0; n < N; n++)
        w[n] = 0.5f - 0.5f * (float)cos(2.0 * PI * (double)n / (double)N);
}

/* Naive overlap-add baseline with the same framing but no similarity search:
   every frame uses d = 0.  Used only to show the WSOLA objective is better. */
static void naive_scale(const float *in, int in_frames, float *out,
                        int out_frames, float ratio, const float *w) {
    double ha_d = 128.0 / (double)ratio;
    int ha = (int)ha_d;
    if (ha < 16) ha = 16;
    if (ha > 64) ha = 64;
    int hs = (int)((double)ha * (double)ratio + 0.5);
    if (hs < 1) hs = 1;
    if (hs > 128) hs = 128;
    float acc[N], norm[N];
    memset(acc, 0, sizeof(acc));
    memset(norm, 0, sizeof(norm));
    int m = 0, pos = 0;
    while (pos < out_frames) {
        int a = m * ha;
        int valid = a < in_frames ? in_frames - a : 0;
        if (valid > N) valid = N;
        for (int j = 0; j < valid; j++) {
            acc[j] += w[j] * in[a + j];
            norm[j] += w[j] * w[j];
        }
        int cnt = out_frames - pos < hs ? out_frames - pos : hs;
        for (int s = 0; s < cnt; s++)
            out[pos + s] = norm[s] > 0.0f ? acc[s] / norm[s] : 0.0f;
        pos += hs;
        m++;
        memmove(acc, acc + hs, (size_t)(N - hs) * sizeof(float));
        memmove(norm, norm + hs, (size_t)(N - hs) * sizeof(float));
        memset(acc + (N - hs), 0, (size_t)hs * sizeof(float));
        memset(norm + (N - hs), 0, (size_t)hs * sizeof(float));
    }
}

/* Fraction of energy concentrated in the expected tone (2*|DFT|^2/L/E). */
static double tone_fraction(const float *y, int n, double freq) {
    double cr = 0.0, ci = 0.0, e = 0.0;
    for (int i = 0; i < n; i++) {
        double p = 2.0 * PI * freq * (double)i;
        cr += (double)y[i] * cos(p);
        ci += (double)y[i] * sin(p);
        e += (double)y[i] * (double)y[i];
    }
    return 2.0 * (cr * cr + ci * ci) / ((double)n * e + 1e-30);
}

static void fill_sine(float *x, int frames, int ch, double freq, double ph) {
    for (int i = 0; i < frames; i++)
        for (int c = 0; c < ch; c++) {
            double p = 2.0 * PI * freq * (double)i + ph * (double)c;
            x[i * ch + c] = (float)sin(p);
        }
}

static void test_invalid(void) {
    float x[8] = {0}, y[8];
    float wsmall[16];
    check(time_scale_f32_work_bytes(0, 1, PV) == 0, "bytes: zero length");
    check(time_scale_f32_work_bytes(8, 0, PV) == 0, "bytes: zero channels");
    check(time_scale_f32_work_bytes(8, 9, PV) == 0, "bytes: channels too big");
    check(time_scale_f32_work_bytes(8, 1, 3) == 0, "bytes: bad mode");
    check(time_scale_f32_work_bytes(7, 2, PV) == 0, "bytes: not divisible");
    check(time_scale_f32_work_bytes(8, 1, PV) == 5120 + 2064,
          "bytes: PV mono");
    check(time_scale_f32_work_bytes(8, 2, PV_LOCKED) == 5120 + 2 * 2064 + 528,
          "bytes: locked stereo");
    check(time_scale_f32_work_bytes(8, 2, WSOLA) == 1024 * 4,
          "bytes: wsola stereo");

    const float bad_ratio[] = {0.0f, -1.0f, 0.1f, 4.5f, NAN, INFINITY};
    for (unsigned i = 0; i < sizeof(bad_ratio) / sizeof(bad_ratio[0]); i++) {
        check(phase_vocoder_f32(x, 8, y, 8, bad_ratio[i], wsmall, PV, 1) == -1,
              "pv: bad ratio");
        check(wsola_f32(x, 8, y, 8, bad_ratio[i], wsmall, 1) == -1,
              "wsola: bad ratio");
    }
    check(phase_vocoder_f32(NULL, 8, y, 8, 1.0f, wsmall, PV, 1) == -1,
          "pv: null in");
    check(phase_vocoder_f32(x, 8, NULL, 8, 1.0f, wsmall, PV, 1) == -1,
          "pv: null out");
    check(phase_vocoder_f32(x, 8, y, 8, 1.0f, NULL, PV, 1) == -1,
          "pv: null work");
    check(phase_vocoder_f32(x, 8, y, 0, 1.0f, wsmall, PV, 1) == -1,
          "pv: zero cap");
    check(phase_vocoder_f32(x, 8, y, 8, 1.0f, wsmall, 3, 1) == -1,
          "pv: bad mode");
    check(phase_vocoder_f32(x, 8, y, 8, 1.0f, wsmall, WSOLA, 1) == -1,
          "pv: wsola mode rejected");
    check(phase_vocoder_f32(x, 8, y, 8, 1.0f, wsmall, PV, 0) == -1,
          "pv: zero channels");
    check(phase_vocoder_f32(x, 8, y, 8, 1.0f, wsmall, PV, 9) == -1,
          "pv: channels too big");
    check(phase_vocoder_f32(x, 7, y, 8, 1.0f, wsmall, PV, 2) == -1,
          "pv: not divisible");
    check(wsola_f32(NULL, 8, y, 8, 1.0f, wsmall, 1) == -1, "wsola: null in");
    check(wsola_f32(x, 8, y, 0, 1.0f, wsmall, 1) == -1, "wsola: zero cap");
    check(wsola_f32(x, 8, y, 8, 1.0f, wsmall, 0) == -1,
          "wsola: zero channels");
    check(wsola_f32(x, 8, y, 8, 1.0f, wsmall, 9) == -1,
          "wsola: channels too big");
    check(wsola_f32(x, 7, y, 8, 1.0f, wsmall, 2) == -1,
          "wsola: not divisible");
}

int main(void) {
    const double pi = PI;
    const float ratios[] = {0.5f, 0.75f, 1.0f, 1.25f, 2.0f};

    test_invalid();

    /* Ratios, channel counts, both PV modes, exact length and finiteness. */
    for (unsigned r = 0; r < sizeof(ratios) / sizeof(ratios[0]); r++) {
        for (int ch = 1; ch <= 2; ch++) {
            int frames = 1200;
            size_t in_len = (size_t)frames * (size_t)ch;
            size_t out_cap = (size_t)((double)frames * (double)ratios[r]) + 4 * N;
            out_cap *= (size_t)ch;
            float *in = malloc(in_len * sizeof(float));
            float *out = malloc(out_cap * sizeof(float));
            fill_sine(in, frames, ch, 0.031, 0.3);

            for (int mode = PV; mode <= PV_LOCKED; mode++) {
                size_t bytes = time_scale_f32_work_bytes(in_len, (size_t)ch, mode);
                void *w = work_alloc(bytes);
                memset(out, 0x7F, out_cap * sizeof(float));
                long n = phase_vocoder_f32(in, in_len, out, out_cap, ratios[r],
                                           w, mode, ch);
                size_t want = (size_t)((double)frames * (double)ratios[r]) *
                              (size_t)ch;
                check(n >= 0, "pv: status");
                check((size_t)n <= out_cap, "pv: capacity respected");
                check((long)want == n, "pv: exact length");
                check(all_finite(out, (size_t)(n > 0 ? n : 0)), "pv: finite");
                check(guard_ok(w, bytes), "pv: work guard");
                free(w);
            }

            size_t wbytes = time_scale_f32_work_bytes(in_len, (size_t)ch, WSOLA);
            void *w = work_alloc(wbytes);
            long n = wsola_f32(in, in_len, out, out_cap, ratios[r], w, ch);
            size_t want = (size_t)((double)frames * (double)ratios[r]) *
                          (size_t)ch;
            check(n >= 0, "wsola: status");
            check((size_t)n <= out_cap, "wsola: capacity respected");
            check((long)want == n, "wsola: exact length");
            check(all_finite(out, (size_t)(n > 0 ? n : 0)), "wsola: finite");
            check(guard_ok(w, wbytes), "wsola: work guard");
            free(w);

            /* identical channels stay identical in both methods. */
            if (ch == 2) {
                fill_sine(in, frames, 2, 0.031, 0.0);
                for (int mode = PV; mode <= PV_LOCKED; mode++) {
                    size_t bytes =
                        time_scale_f32_work_bytes(in_len, 2, mode);
                    void *pw = work_alloc(bytes);
                    n = phase_vocoder_f32(in, in_len, out, out_cap, ratios[r],
                                          pw, mode, 2);
                    check(n > 0, "pv stereo: status");
                    double md = 0.0;
                    for (long i = 0; i < n / 2; i++) {
                        double d = fabs((double)out[2 * i] - (double)out[2 * i + 1]);
                        if (d > md) md = d;
                    }
                    check(md < 1e-5, "pv: identical channels");
                    free(pw);
                }
                w = work_alloc(wbytes);
                n = wsola_f32(in, in_len, out, out_cap, ratios[r], w, 2);
                check(n > 0, "wsola stereo: status");
                double md = 0.0;
                for (long i = 0; i < n / 2; i++) {
                    double d = fabs((double)out[2 * i] - (double)out[2 * i + 1]);
                    if (d > md) md = d;
                }
                check(md < 1e-5, "wsola: identical channels");
                free(w);
            }
            free(in);
            free(out);
        }
    }

    /* Silence in, silence out; impulse stays finite and bounded. */
    {
        int frames = 600;
        size_t in_len = (size_t)frames;
        size_t out_cap = 4096;
        float *in = calloc(in_len, sizeof(float));
        float *out = malloc(out_cap * sizeof(float));
        for (int mode = PV; mode <= PV_LOCKED; mode++) {
            size_t bytes = time_scale_f32_work_bytes(in_len, 1, mode);
            void *w = work_alloc(bytes);
            long n = phase_vocoder_f32(in, in_len, out, out_cap, 1.5f, w, mode, 1);
            check(n > 0, "pv silence: status");
            for (long i = 0; i < n; i++) check(out[i] == 0.0f, "pv silence: zero");
            free(w);
        }
        size_t wb = time_scale_f32_work_bytes(in_len, 1, WSOLA);
        void *w = work_alloc(wb);
        long n = wsola_f32(in, in_len, out, out_cap, 1.5f, w, 1);
        check(n > 0, "wsola silence: status");
        for (long i = 0; i < n; i++) check(out[i] == 0.0f, "wsola silence: zero");
        free(w);

        in[300] = 1.0f;
        for (int mode = PV; mode <= PV_LOCKED; mode++) {
            size_t bytes = time_scale_f32_work_bytes(in_len, 1, mode);
            w = work_alloc(bytes);
            n = phase_vocoder_f32(in, in_len, out, out_cap, 1.5f, w, mode, 1);
            check(n > 0 && all_finite(out, (size_t)n), "pv impulse: finite");
            free(w);
        }
        w = work_alloc(wb);
        n = wsola_f32(in, in_len, out, out_cap, 1.5f, w, 1);
        check(n > 0 && all_finite(out, (size_t)n), "wsola impulse: finite");
        free(w);
        free(in);
        free(out);
    }

    /* Ratio 1.0 reconstruction. */
    {
        int frames = 2048;
        size_t in_len = (size_t)frames;
        float *in = malloc(in_len * sizeof(float));
        float *out = malloc((in_len + 1024) * sizeof(float));
        fill_sine(in, frames, 1, 0.021, 0.7);
        for (int mode = PV; mode <= PV_LOCKED; mode++) {
            size_t bytes = time_scale_f32_work_bytes(in_len, 1, mode);
            void *w = work_alloc(bytes);
            long n = phase_vocoder_f32(in, in_len, out, frames + 1024, 1.0f,
                                       w, mode, 1);
            check(n == (long)frames, "pv ratio1: length");
            double e = rel_rms(out, in, in_len);
            if (e > 2e-2) printf("pv ratio1 rel_rms=%g\n", e);
            check(e <= 2e-2, "pv ratio1: close to input");
            free(w);
        }
        size_t wb = time_scale_f32_work_bytes(in_len, 1, WSOLA);
        void *w = work_alloc(wb);
        long n = wsola_f32(in, in_len, out, frames + 1024, 1.0f, w, 1);
        check(n == (long)frames, "wsola ratio1: length");
        double e = rel_rms(out, in, in_len);
        if (e > 5e-3) printf("wsola ratio1 rel_rms=%g\n", e);
        check(e <= 5e-3, "wsola ratio1: close to input");
        free(w);
        free(in);
        free(out);
    }

    /* Locked-phase stereo: channel 0 owns the shared deviation, so channel 0
       must be bit-identical to independent mode, and the 90 degree shift must
       not collapse into a correlated image.  Locked mode anchors every bin's
       inter-channel phase difference to frame 0, so the residual is small but
       not zero (windowed frame spectra at frame 0 are not an exact phase
       shift); independent mode tracks each channel and keeps it tighter. */
    {
        int frames = 1600;
        size_t in_len = (size_t)frames * 2;
        size_t out_cap = 4096 + in_len * 2;
        float *in = malloc(in_len * sizeof(float));
        float *out = malloc(out_cap * sizeof(float));
        float *outi = malloc(out_cap * sizeof(float));
        fill_sine(in, frames, 2, 0.027, 0.5 * pi);
        size_t bytes = time_scale_f32_work_bytes(in_len, 2, PV_LOCKED);
        void *w = work_alloc(bytes);
        void *wi = work_alloc(time_scale_f32_work_bytes(in_len, 2, PV));
        long n = phase_vocoder_f32(in, in_len, out, out_cap, 1.25f, w,
                                   PV_LOCKED, 2);
        long ni = phase_vocoder_f32(in, in_len, outi, out_cap, 1.25f, wi, PV, 2);
        check(n > 0 && n == ni, "locked stereo: status");
        int off = 400, cnt = (int)(n / 2) - 800;
        double cl = corr(out + 2 * off, out + 2 * off + 1, (size_t)cnt);
        double ci = corr(outi + 2 * off, outi + 2 * off + 1, (size_t)cnt);
        /* A 90 degree input shift must stay near orthogonal; windowed frame
           spectra are not an exact phase shift, so a few degrees of residual
           correlation (< 0.12) is expected from the phase vocoder itself. */
        if (!(cl < 0.12 && cl > -0.12)) printf("locked stereo corr=%g\n", cl);
        if (!(ci < 0.12 && ci > -0.12))
            printf("independent stereo corr=%g\n", ci);
        check(cl < 0.12 && cl > -0.12, "locked stereo: coherence kept");
        check(ci < 0.12 && ci > -0.12, "independent stereo: coherence kept");
        double md = 0.0;
        for (long i = 0; i < n / 2; i++) {
            double d = fabs((double)out[2 * i] - (double)outi[2 * i]);
            if (d > md) md = d;
        }
        check(md < 1e-6, "locked stereo: reference channel unchanged");
        double el = 0.0, ei = 0.0;
        for (long i = 0; i < n / 2; i++) {
            el += (double)out[2 * i + 1] * out[2 * i + 1];
            ei += (double)outi[2 * i + 1] * outi[2 * i + 1];
        }
        check(el > 0.5 * ei && el < 2.0 * ei, "locked stereo: energy kept");
        free(wi);
        free(w);
        free(outi);
        free(out);
        free(in);
    }

    /* Tiny inputs and capacity truncation. */
    {
        for (int frames = 1; frames <= 4; frames++) {
            for (int ch = 1; ch <= 2; ch++) {
                for (unsigned r = 0; r < 5; r++) {
                    size_t in_len = (size_t)frames * (size_t)ch;
                    size_t cap = 4096;
                    float *in = malloc(in_len * sizeof(float));
                    float *out = malloc(cap * sizeof(float));
                    fill_sine(in, frames, ch, 0.1, 0.2);
                    size_t want = (size_t)((double)frames *
                                           (double)ratios[r]) * (size_t)ch;
                    for (int mode = PV; mode <= PV_LOCKED; mode++) {
                        size_t bytes =
                            time_scale_f32_work_bytes(in_len, (size_t)ch, mode);
                        void *w = work_alloc(bytes);
                        long n = phase_vocoder_f32(in, in_len, out, cap,
                                                   ratios[r], w, mode, ch);
                        check(n >= 0 && (size_t)n <= cap, "pv tiny: bounds");
                        check((size_t)n <= want + (size_t)N * (size_t)ch,
                              "pv tiny: length");
                        check(all_finite(out, (size_t)(n > 0 ? n : 0)),
                              "pv tiny: finite");
                        free(w);
                    }
                    size_t wb =
                        time_scale_f32_work_bytes(in_len, (size_t)ch, WSOLA);
                    void *w = work_alloc(wb);
                    long n = wsola_f32(in, in_len, out, cap, ratios[r], w, ch);
                    check(n >= 0 && (size_t)n <= cap, "wsola tiny: bounds");
                    check((size_t)n <= want + (size_t)N * (size_t)ch,
                          "wsola tiny: length");
                    check(all_finite(out, (size_t)(n > 0 ? n : 0)),
                          "wsola tiny: finite");
                    free(w);
                    free(in);
                    free(out);
                }
            }
        }
    }
    {
        int frames = 1000, ch = 2;
        size_t in_len = (size_t)frames * 2;
        size_t full = (size_t)((double)frames * 1.5) * 2;
        size_t cap = full / 2 + 1; /* deliberately not frame aligned */
        float *in = malloc(in_len * sizeof(float));
        float *out = malloc((cap + 16) * sizeof(float));
        fill_sine(in, frames, ch, 0.017, 0.1);
        size_t expect = (cap / 2) * 2;
        for (int mode = PV; mode <= PV_LOCKED; mode++) {
            size_t bytes = time_scale_f32_work_bytes(in_len, 2, mode);
            void *w = work_alloc(bytes);
            long n = phase_vocoder_f32(in, in_len, out, cap, 1.5f, w, mode, 2);
            check(n >= 0 && (size_t)n <= cap, "pv trunc: bounds");
            check((size_t)n == expect, "pv trunc: whole frames");
            check(all_finite(out, (size_t)(n > 0 ? n : 0)), "pv trunc: finite");
            free(w);
        }
        size_t wb = time_scale_f32_work_bytes(in_len, 2, WSOLA);
        void *w = work_alloc(wb);
        long n = wsola_f32(in, in_len, out, cap, 1.5f, w, 2);
        check(n >= 0 && (size_t)n <= cap, "wsola trunc: bounds");
        check((size_t)n == expect, "wsola trunc: whole frames");
        check(all_finite(out, (size_t)(n > 0 ? n : 0)), "wsola trunc: finite");
        free(w);
        free(in);
        free(out);
    }

    /* Input and output boundary canaries: nothing outside in_len or out_cap
       may be touched, for either method. */
    {
        enum { PAD = 32 };
        int frames = 700;
        size_t in_len = (size_t)frames * 2;
        size_t cap = 2500;
        const float ratios2[] = {0.5f, 1.0f, 2.0f};
        float *inb = malloc((in_len + 2 * PAD) * sizeof(float));
        float *ob = malloc((cap + 2 * PAD) * sizeof(float));
        float *in = inb + PAD;
        float *out = ob + PAD;
        fill_sine(in, frames, 2, 0.019, 0.3);
        for (int i = 0; i < PAD; i++) {
            inb[i] = -12345.0f;
            inb[PAD + in_len + i] = 54321.0f;
        }
        for (unsigned r = 0; r < 3; r++) {
            for (int mode = PV; mode <= PV_LOCKED; mode++) {
                size_t bytes = time_scale_f32_work_bytes(in_len, 2, mode);
                void *w = work_alloc(bytes);
                for (int i = 0; i < PAD; i++) {
                    ob[i] = -777.0f;
                    ob[PAD + cap + i] = 888.0f;
                }
                long n = phase_vocoder_f32(in, in_len, out, cap, ratios2[r], w,
                                           mode, 2);
                check(n >= 0 && (size_t)n <= cap, "pv canary: bounds");
                for (int i = 0; i < PAD; i++) {
                    check(inb[i] == -12345.0f, "pv canary: input low");
                    check(inb[PAD + in_len + i] == 54321.0f,
                          "pv canary: input high");
                    check(ob[i] == -777.0f, "pv canary: output low");
                    check(ob[PAD + cap + i] == 888.0f, "pv canary: output high");
                }
                check(guard_ok(w, bytes), "pv canary: work");
                free(w);
            }
            size_t wb = time_scale_f32_work_bytes(in_len, 2, WSOLA);
            void *w = work_alloc(wb);
            for (int i = 0; i < PAD; i++) {
                ob[i] = -777.0f;
                ob[PAD + cap + i] = 888.0f;
            }
            long n = wsola_f32(in, in_len, out, cap, ratios2[r], w, 2);
            check(n >= 0 && (size_t)n <= cap, "wsola canary: bounds");
            for (int i = 0; i < PAD; i++) {
                check(inb[i] == -12345.0f, "wsola canary: input low");
                check(inb[PAD + in_len + i] == 54321.0f,
                      "wsola canary: input high");
                check(ob[i] == -777.0f, "wsola canary: output low");
                check(ob[PAD + cap + i] == 888.0f, "wsola canary: output high");
            }
            check(guard_ok(w, wb), "wsola canary: work");
            free(w);
        }
        free(inb);
        free(ob);
    }

    /* Every supported channel count maps its per-channel work state and
       interleaved output correctly. */
    {
        int frames = 400;
        for (int ch = 3; ch <= 8; ch++) {
            size_t in_len = (size_t)frames * (size_t)ch;
            size_t cap = in_len * 3 + 1024;
            float *in = malloc(in_len * sizeof(float));
            float *out = malloc(cap * sizeof(float));
            fill_sine(in, frames, ch, 0.011, 0.25);
            for (int mode = PV; mode <= PV_LOCKED; mode++) {
                size_t bytes = time_scale_f32_work_bytes(in_len, (size_t)ch,
                                                         mode);
                void *w = work_alloc(bytes);
                long n = phase_vocoder_f32(in, in_len, out, cap, 1.5f, w, mode,
                                           ch);
                check(n > 0 && (size_t)n % (size_t)ch == 0, "pv wide: length");
                check(all_finite(out, (size_t)(n > 0 ? n : 0)),
                      "pv wide: finite");
                check(guard_ok(w, bytes), "pv wide: work");
                free(w);
            }
            size_t wb = time_scale_f32_work_bytes(in_len, (size_t)ch, WSOLA);
            void *w = work_alloc(wb);
            long n = wsola_f32(in, in_len, out, cap, 1.5f, w, ch);
            check(n > 0 && (size_t)n % (size_t)ch == 0, "wsola wide: length");
            check(all_finite(out, (size_t)(n > 0 ? n : 0)), "wsola wide: finite");
            check(guard_ok(w, wb), "wsola wide: work");
            free(w);
            free(in);
            free(out);
        }
    }

    /* Two independent contexts are deterministic and stateless. */
    {
        int frames = 900;
        size_t in_len = (size_t)frames * 2;
        size_t cap = 6000;
        float *in = malloc(in_len * sizeof(float));
        float *o1 = malloc(cap * sizeof(float));
        float *o2 = malloc(cap * sizeof(float));
        fill_sine(in, frames, 2, 0.013, 0.4);
        for (int mode = PV; mode <= PV_LOCKED; mode++) {
            size_t bytes = time_scale_f32_work_bytes(in_len, 2, mode);
            void *w1 = work_alloc(bytes);
            void *w2 = work_alloc(bytes);
            long a = phase_vocoder_f32(in, in_len, o1, cap, 0.75f, w1, mode, 2);
            long b = phase_vocoder_f32(in, in_len, o2, cap, 0.75f, w2, mode, 2);
            check(a == b && a > 0, "pv two contexts: length");
            check(memcmp(o1, o2, (size_t)a * sizeof(float)) == 0,
                  "pv two contexts: deterministic");
            check(guard_ok(w1, bytes) && guard_ok(w2, bytes),
                  "pv two contexts: guards");
            free(w1);
            free(w2);
        }
        size_t wb = time_scale_f32_work_bytes(in_len, 2, WSOLA);
        void *w1 = work_alloc(wb);
        void *w2 = work_alloc(wb);
        long a = wsola_f32(in, in_len, o1, cap, 0.75f, w1, 2);
        long b = wsola_f32(in, in_len, o2, cap, 0.75f, w2, 2);
        check(a == b && a > 0, "wsola two contexts: length");
        check(memcmp(o1, o2, (size_t)a * sizeof(float)) == 0,
              "wsola two contexts: deterministic");
        free(w1);
        free(w2);
        free(in);
        free(o1);
        free(o2);
    }

    /* WSOLA similarity objective against a naive d=0 framing baseline.
       Objective: fraction of output energy concentrated at the input tone
       (time scaling preserves frequency in cycles/sample). */
    {
        int frames = 3000;
        size_t in_len = (size_t)frames;
        float *in = malloc(in_len * sizeof(float));
        size_t out_cap = 8192;
        float *out = malloc(out_cap * sizeof(float));
        float *naive = malloc(out_cap * sizeof(float));
        float w[N];
        hann_window(w);
        double f = 0.04;
        fill_sine(in, frames, 1, f, 0.0);
        float ratio = 1.25f;
        size_t wb = time_scale_f32_work_bytes(in_len, 1, WSOLA);
        void *work = work_alloc(wb);
        long n = wsola_f32(in, in_len, out, out_cap, ratio, work, 1);
        check(n > 0, "wsola objective: status");
        int of = (int)(n > 0 ? n : 0);
        int off = N, cnt = of - 2 * N;
        check(cnt > 1000, "wsola objective: window");
        double sw = tone_fraction(out + off, cnt, f);
        int naive_frames = (int)((double)frames * (double)ratio);
        if (naive_frames > (int)out_cap) naive_frames = (int)out_cap;
        naive_scale(in, frames, naive, naive_frames, ratio, w);
        double sn = tone_fraction(naive + off, cnt, f);
        printf("wsola tone fraction %.6f naive %.6f\n", sw, sn);
        check(sw > 0.9, "wsola objective: high tone fraction");
        check(sw > sn + 0.02, "wsola objective: beats naive baseline");
        free(work);
        free(in);
        free(out);
        free(naive);
    }

    {
        float nan = NAN;
        float inf = INFINITY;
        float v = ts_wrap(nan);
        check(isnan(v), "wrap NaN returns without spinning");
        v = ts_wrap(inf);
        check(isinf(v), "wrap infinity returns without spinning");
        v = ts_wrap(3.5f);
        check(v > -2.9f && v < -2.6f, "wrap above pi");
    }
    if (failures) {
        printf("%d failure(s)\n", failures);
        return 1;
    }
    printf("time_scale_f32: all checks passed\n");
    return 0;
}
