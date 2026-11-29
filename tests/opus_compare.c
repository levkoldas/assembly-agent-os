/* opus_compare.c - RFC 6716 section 6.1 conformance metric at 48 kHz.
 *
 * Independent C11 reimplementation of the computation performed by the RFC
 * 6716 reference tool opus_compare.c (see opus_compare.h for the metric).
 * The DFT is evaluated directly (O(frames * 200 * 480) per channel) with the
 * same float accumulation order as the tool, so the quality figures agree
 * with it to the printed precision.
 */
#include "opus_compare.h"

#include <math.h>
#include <stdlib.h>

#define CMP_PI 3.14159265F
#define CMP_NBANDS 21
#define CMP_NFREQS 240
#define CMP_WIN 480
#define CMP_STEP 120
/* Band edges in DFT bins (100 Hz each at 48 kHz / 480): CELT bands. */
static const int cmp_bands[CMP_NBANDS + 1] = {0,  2,  4,  6,  8,  10, 12, 14,  16,  20,  24,
                                              28, 32, 40, 48, 56, 68, 80, 96, 120, 156, 200};

/* Per-frame, per-bin power spectrum (+ a 100000 floor) of `in` and, when
 * `band_out` is non-null, the mean power of each band.  The tool's table
 * walk c[(bin*k) mod 480] is expanded once into per-bin basis rows, and four
 * bins are accumulated per pass (independent accumulators, each summed in
 * the tool's order); band sums are formed afterwards in bin order.  Every
 * value is therefore bit-identical to the tool's sequential loop. */
static int spectrum(float *band_out, float *ps, const float *in, int nchannels,
                    size_t nframes)
{
    const size_t nch = (size_t)nchannels;
    const int nbins = cmp_bands[CMP_NBANDS];
    float *window = malloc(sizeof(float) * (size_t)CMP_WIN * (3 + nch + 2 * (size_t)nbins));
    if (!window)
        return -1;
    float *c = window + CMP_WIN;
    float *s = c + CMP_WIN;
    float *x = s + CMP_WIN;
    float *bc = x + CMP_WIN * nch;
    float *bs = bc + (size_t)CMP_WIN * (size_t)nbins;
    for (int k = 0; k < CMP_WIN; k++) {
        window[k] = 0.5F - 0.5F * (float)cos((2 * CMP_PI / (CMP_WIN - 1)) * k);
        c[k] = (float)cos((2 * CMP_PI / CMP_WIN) * k);
        s[k] = (float)sin((2 * CMP_PI / CMP_WIN) * k);
    }
    for (int bin = 0; bin < nbins; bin++)
        for (int k = 0; k < CMP_WIN; k++) {
            int t = (int)(((long)bin * k) % CMP_WIN);
            bc[(size_t)bin * CMP_WIN + (size_t)k] = c[t];
            bs[(size_t)bin * CMP_WIN + (size_t)k] = s[t];
        }
    for (size_t f = 0; f < nframes; f++) {
        float *pf = ps + f * (CMP_WIN / 2) * nch;
        for (size_t ch = 0; ch < nch; ch++)
            for (int k = 0; k < CMP_WIN; k++)
                x[ch * CMP_WIN + (size_t)k] = window[k] * in[(f * CMP_STEP + (size_t)k) * nch + ch];
        for (size_t ch = 0; ch < nch; ch++) {
            const float *xc = x + ch * CMP_WIN;
            for (int bin = 0; bin < nbins; bin += 4) {
                const float *c0 = bc + (size_t)bin * CMP_WIN, *c1 = c0 + CMP_WIN;
                const float *c2 = c1 + CMP_WIN, *c3 = c2 + CMP_WIN;
                const float *s0 = bs + (size_t)bin * CMP_WIN, *s1 = s0 + CMP_WIN;
                const float *s2 = s1 + CMP_WIN, *s3 = s2 + CMP_WIN;
                float re0 = 0, re1 = 0, re2 = 0, re3 = 0, im0 = 0, im1 = 0, im2 = 0, im3 = 0;
                for (int k = 0; k < CMP_WIN; k++) {
                    const float xk = xc[k];
                    re0 += c0[k] * xk;
                    im0 -= s0[k] * xk;
                    re1 += c1[k] * xk;
                    im1 -= s1[k] * xk;
                    re2 += c2[k] * xk;
                    im2 -= s2[k] * xk;
                    re3 += c3[k] * xk;
                    im3 -= s3[k] * xk;
                }
                pf[(size_t)bin * nch + ch] = re0 * re0 + im0 * im0 + 100000;
                pf[(size_t)(bin + 1) * nch + ch] = re1 * re1 + im1 * im1 + 100000;
                pf[(size_t)(bin + 2) * nch + ch] = re2 * re2 + im2 * im2 + 100000;
                pf[(size_t)(bin + 3) * nch + ch] = re3 * re3 + im3 * im3 + 100000;
            }
        }
        if (band_out) {
            for (int b = 0; b < CMP_NBANDS; b++)
                for (size_t ch = 0; ch < nch; ch++) {
                    float acc = 0;
                    for (int bin = cmp_bands[b]; bin < cmp_bands[b + 1]; bin++)
                        acc += pf[(size_t)bin * nch + ch];
                    band_out[(f * CMP_NBANDS + (size_t)b) * nch + ch] =
                        acc / (float)(cmp_bands[b + 1] - cmp_bands[b]);
                }
        }
    }
    free(window);
    return 0;
}

static float *to_float(const int16_t *pcm, size_t frames, int in_channels, int out_channels)
{
    float *out = malloc(sizeof(float) * frames * (size_t)out_channels);
    if (!out)
        return NULL;
    if (in_channels == out_channels) {
        for (size_t i = 0; i < frames * (size_t)out_channels; i++)
            out[i] = pcm[i];
    } else {
        /* Stereo reference viewed in mono: x = .5 * (L + R) as the tool. */
        for (size_t i = 0; i < frames; i++) {
            float l = pcm[2 * i], r = pcm[2 * i + 1];
            out[i] = (float)(.5 * (l + r));
        }
    }
    return out;
}

int opus_compare_48k(const int16_t *ref, size_t ref_frames, const int16_t *test,
                     size_t test_frames, int channels, double *quality,
                     double *weighted_error)
{
    if ((channels != 1 && channels != 2) || ref_frames != test_frames || ref_frames < CMP_WIN)
        return -1;
    const size_t nch = (size_t)channels;
    const size_t nframes = (ref_frames - CMP_WIN + CMP_STEP) / CMP_STEP;
    float *x = to_float(ref, ref_frames, 2, channels);
    float *y = to_float(test, test_frames, channels, channels);
    float *xb = malloc(sizeof(float) * nframes * CMP_NBANDS * nch);
    float *X = malloc(sizeof(float) * nframes * CMP_NFREQS * nch);
    float *Y = malloc(sizeof(float) * nframes * CMP_NFREQS * nch);
    int rc = -1;
    if (!x || !y || !xb || !X || !Y)
        goto out;
    if (spectrum(xb, X, x, channels, nframes) || spectrum(NULL, Y, y, channels, nframes))
        goto out;

#define XB(f, b, ch) xb[((f) * CMP_NBANDS + (size_t)(b)) * nch + (size_t)(ch)]
#define XS(f, j, ch) X[((f) * CMP_NFREQS + (size_t)(j)) * nch + (size_t)(ch)]
#define YS(f, j, ch) Y[((f) * CMP_NFREQS + (size_t)(j)) * nch + (size_t)(ch)]
    for (size_t f = 0; f < nframes; f++) {
        /* Spectral masking: +10 dB/Bark upward, +15 dB/Bark downward. */
        for (int b = 1; b < CMP_NBANDS; b++)
            for (int ch = 0; ch < channels; ch++)
                XB(f, b, ch) += 0.1F * XB(f, b - 1, ch);
        for (int b = CMP_NBANDS - 1; b-- > 0;)
            for (int ch = 0; ch < channels; ch++)
                XB(f, b, ch) += 0.03F * XB(f, b + 1, ch);
        /* Temporal masking: -3 dB per 2.5 ms. */
        if (f > 0)
            for (int b = 0; b < CMP_NBANDS; b++)
                for (int ch = 0; ch < channels; ch++)
                    XB(f, b, ch) += 0.5F * XB(f - 1, b, ch);
        /* Cross-talk allowance between stereo channels. */
        if (channels == 2)
            for (int b = 0; b < CMP_NBANDS; b++) {
                float l = XB(f, b, 0), r = XB(f, b, 1);
                XB(f, b, 0) += 0.01F * r;
                XB(f, b, 1) += 0.01F * l;
            }
        for (int b = 0; b < CMP_NBANDS; b++)
            for (int j = cmp_bands[b]; j < cmp_bands[b + 1]; j++)
                for (int ch = 0; ch < channels; ch++) {
                    XS(f, j, ch) += 0.1F * XB(f, b, ch);
                    YS(f, j, ch) += 0.1F * XB(f, b, ch);
                }
    }
    /* Each frame's spectrum accumulates its predecessor's (pre-sum) value. */
    for (int b = 0; b < CMP_NBANDS; b++)
        for (int j = cmp_bands[b]; j < cmp_bands[b + 1]; j++)
            for (int ch = 0; ch < channels; ch++) {
                float xprev = XS(0, j, ch), yprev = YS(0, j, ch);
                for (size_t f = 1; f < nframes; f++) {
                    float xcur = XS(f, j, ch), ycur = YS(f, j, ch);
                    XS(f, j, ch) += xprev;
                    YS(f, j, ch) += yprev;
                    xprev = xcur;
                    yprev = ycur;
                }
            }
    double err = 0;
    for (size_t f = 0; f < nframes; f++) {
        double ef = 0;
        for (int b = 0; b < CMP_NBANDS; b++) {
            double eb = 0;
            for (int j = cmp_bands[b]; j < cmp_bands[b + 1]; j++)
                for (int ch = 0; ch < channels; ch++) {
                    float ratio = YS(f, j, ch) / XS(f, j, ch);
                    float e = (float)(ratio - log(ratio) - 1);
                    /* Desensitise the SILK/CELT cross-over (bins 79..81). */
                    if (j >= 79 && j <= 81)
                        e *= 0.1F;
                    if (j == 80)
                        e *= 0.1F;
                    eb += e;
                }
            eb /= (cmp_bands[b + 1] - cmp_bands[b]) * channels;
            ef += eb * eb;
        }
        ef /= CMP_NBANDS;
        ef *= ef;
        err += ef * ef;
    }
#undef XB
#undef XS
#undef YS
    err = pow(err / (double)nframes, 1.0 / 16);
    *weighted_error = err;
    *quality = 100 * (1 - 0.5 * log(1 + err) / log(1.13));
    rc = 0;
out:
    free(x);
    free(y);
    free(xb);
    free(X);
    free(Y);
    return rc;
}
