; expm_f64.inc - dense real matrix exponential by scaling and squaring
; with a degree-13 Padé approximant.
;
; expm_f64_work_bytes(rdi=n) -> RAX bytes, or 0 for an invalid/overflowing n.
;
; expm_f64(rdi=a, rsi=n, rdx=out, rcx=work, r8=work_bytes) -> EAX
;   0 success, 1 invalid argument, 2 work too small, 3 internal kernel
;   failure, 4 singular Padé denominator, 5 scaling limit exceeded.
;
; a and out are row-major n*n f64 arrays. Work is five n*n f64 matrices plus
; an n-entry pivot array; caller-owned and not retained. The scaling limit is
; 64 halvings, so matrices whose infinity norm cannot be brought below the
; degree-13 threshold return status 5 rather than attempting an overflowed
; exponential.

EXPM_F64_WORK_MATRICES = 5
EXPM_F64_MAX_HALVINGS = 64
