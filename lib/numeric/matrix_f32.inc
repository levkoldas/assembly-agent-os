; matrix_f32.inc - dense row-major f32 matrix multiply.
;
; matmul_f32(rdi=A, rsi=B, rdx=C, rcx=M, r8=N, r9=K) -> eax 0/1
; A is MxK, B is KxN, C is MxN. C must not overlap A or B.

MAT_OK = 0
MAT_EINVAL = 1
