; trace_f64.inc - dense trace and Hutchinson trace estimation.
;
; trace_dense_f64(rdi=a, rsi=n) -> EAX 0/1, XMM0 trace.
; a is row-major n*n f64. n must be nonzero.
;
; trace_hutchinson_f64(rdi=context) -> EAX
;   0 success, 1 invalid argument, 2 work too small.
; Context fields are TRACE_H_* below. a is row-major n*n f64; work provides
; two n-element f64 vectors; rng is a caller-owned splitmix64 state. Output:
;   out[0] = mean trace estimate
;   out[1] = unbiased sample variance (0 for one sample)
;   out[2] = standard error of the mean
; The estimator uses uniform Rademacher probes. It is stochastic: callers
; choose the sample count and interpret the reported standard error.

TRACE_H_A          = 0
TRACE_H_N          = 8
TRACE_H_SAMPLES    = 16
TRACE_H_OUT        = 24
TRACE_H_WORK       = 32
TRACE_H_WORK_BYTES = 40
TRACE_H_RNG        = 48
TRACE_H_SIZE       = 56

assert TRACE_H_SIZE = 56
