; vector_f32.inc - exact-lane f32 similarity kernels and packed Hamming.

; vec_f32_dot(rdi=a, rsi=b, edx=count) -> xmm0
; vec_f32_l2sq(rdi=a, rsi=b, edx=count) -> xmm0
; vec_hamming_bytes(rdi=a, rsi=b, edx=bytes) -> rax
