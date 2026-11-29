; spectral_summary_f32.inc - spectral windows, magnitude summaries and the
; real cepstrum.
;
; All routines are scalar f32/SSE2, allocate nothing and keep no global
; state.  Status is 0 on success and 1 for an invalid argument; on error no
; output element is written.
;
; window_generate_f32(rdi=kind, rsi=n, rdx=out, rcx=cap) -> eax 0/1
;   Writes out[0..n-1].  kind is 0 Hann, 1 Hamming, 2 Blackman and 3
;   rectangular.  The windows are periodic (DFT-even) and use the period n:
;       Hann      w[j] = 0.5 - 0.5*cos(2*pi*j/n)
;       Hamming   w[j] = 0.54 - 0.46*cos(2*pi*j/n)
;       Blackman  w[j] = 0.42 - 0.5*cos(2*pi*j/n)
;                        + 0.08*cos(4*pi*j/n)
;       rect      w[j] = 1
;   The symmetric variants replace n with n-1 in the denominators; they are
;   not selected by this API.  n == 0 succeeds without touching out.  For
;   n > 0, out must be non-null and cap >= n.
;
; spectral_summary_f32(rdi=mag, rsi=bins, rdx=out, rcx=out_cap) -> eax 0/1
;   mag holds non-negative magnitude bins.  The record is four f32 values:
;       out[0] centroid    = sum(i*mag[i]) / sum(mag[i]), or 0 if the sum is 0
;       out[1] rolloff85   = smallest k with sum(mag[0..k]) >= 0.85*total,
;                            or 0 when total is 0
;       out[2] flatness    = geometric_mean(mag^2) / arithmetic_mean(mag^2),
;                            or 0 if any bin is 0 or the mean is 0
;       out[3] total_energy= sum(mag[i]^2)
;   Centroid and rolloff are in bin units.  Accumulation is double precision
;   and the four results are rounded to f32.  bins == 0 succeeds with an
;   all-zero record.  out must be non-null and out_cap >= 4.  mag and out
;   must not overlap.  NaN, infinity and negative bins are rejected without
;   writing out.
;
; cepstrum_f32(rdi=power_spectrum, rsi=bins, rdx=out, rcx=out_cap,
;              r8=work) -> eax 0/1
;   Real cepstrum of a full real power spectrum of length bins, which must be
;   a power of two and at least 1.  The routine forms
;       logmag[k] = 0.5*ln(max(power_spectrum[k], FLT_MIN))
;   then applies the inverse FFT from fft_f32.inc and writes the real part:
;       out[q] = (1/bins) * sum(k, logmag[k] * exp(+2*pi*i*k*q/bins))
;   The FLT_MIN floor makes zero bins finite; it does not alter positive
;   normal bins.  Work is caller-owned scratch of f32[3*bins]: 2*bins
;   interleaved complex values followed by bins floats holding bins/2
;   complex forward twiddles.  out must be non-null with out_cap >= bins.
;   NaN, infinity and negative power bins are rejected before any output is
;   written.  Input is never modified; power_spectrum, out and work must not
;   overlap.

WINDOW_HANN        = 0
WINDOW_HAMMING     = 1
WINDOW_BLACKMAN    = 2
WINDOW_RECTANGULAR = 3

SPECTRAL_CENTROID    = 0
SPECTRAL_ROLLOFF85   = 4
SPECTRAL_FLATNESS    = 8
SPECTRAL_ENERGY      = 12
SPECTRAL_RECORD_F32  = 16
SPECTRAL_RECORD_WORDS = 4

SPECTRAL_OK    = 0
SPECTRAL_EINVAL = 1
