/* opus_compare.h - RFC 6716 section 6.1 decoder conformance metric.
 *
 * Reimplementation of the "Opus quality metric" computed by the RFC 6716
 * opus_compare.c tool for 48 kHz output: a 480-sample Hann-windowed DFT every
 * 120 samples, per-band (21 CELT-derived bands) energies with spectral and
 * temporal masking of the reference, an Itakura-Saito-style per-bin error
 * re - ln(re) - 1 between masked test and reference power, a L4/L2 frame and
 * L16 time pooling, and Q = 100 * (1 - 0.5 * ln(1 + err) / ln(1.13)).
 * Q >= 0 passes; 100 means identical.  Arithmetic follows the original's
 * float/double split and summation order so the reported Q matches the tool.
 */
#ifndef OPUS_COMPARE_H
#define OPUS_COMPARE_H

#include <stddef.h>
#include <stdint.h>

/* ref: interleaved 48 kHz stereo s16 reference (the .dec format), ref_frames
 * samples per channel.  test: interleaved s16 with `channels` (1 or 2)
 * channels and test_frames samples per channel.  For channels == 1 the
 * reference is downmixed to (L+R)/2 as the tool does.  Returns 0 and sets
 * *quality and *weighted_error, or -1 when the lengths differ or are shorter
 * than one analysis window. */
int opus_compare_48k(const int16_t *ref, size_t ref_frames, const int16_t *test,
                     size_t test_frames, int channels, double *quality,
                     double *weighted_error);

#endif
