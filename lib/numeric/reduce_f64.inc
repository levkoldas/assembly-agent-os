; reduce_f64.inc - compensated scalar reductions over f64 spans.
;
; Each function returns the IEEE-754 binary64 bit pattern in RAX. Empty
; inputs return positive zero. The reduction uses Neumaier compensated addition
; in input order, not pairwise summation.

; reduce_sum_f64(rdi=values, rsi=count) -> rax bits
; reduce_dot_f64(rdi=a, rsi=b, rdx=count) -> rax bits
; reduce_norm_f64(rdi=values, rsi=count) -> rax bits (Euclidean norm)

REDUCE_OK = 0
