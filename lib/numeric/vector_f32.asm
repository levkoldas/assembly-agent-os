; vector_f32.asm - SSE2 f32 dot/L2 kernels and packed Hamming distance.
;
; The f32 kernels use one fixed lane-sequential accumulation order. They are
; a reproducible baseline, not correctly rounded dot products: the declared
; error is ordinary binary32 rounding for the selected order. Callers that
; need a proven bound should use compensated or double accumulation.

format ELF64
use64

include 'vector_f32.inc'

public vec_f32_dot
public vec_f32_l2sq
public vec_hamming_bytes

section '.text' executable

; Horizontal sum of four f32 lanes in xmm0.
vec_hsum4:
    movaps xmm1, xmm0
    shufps xmm1, xmm1, 0x4E
    addps xmm0, xmm1
    movaps xmm1, xmm0
    shufps xmm1, xmm1, 0xB1
    addss xmm0, xmm1
    ret

; vec_f32_dot(rdi=a, rsi=b, edx=count) -> xmm0
vec_f32_dot:
    xorps xmm0, xmm0
    xorps xmm3, xmm3
    test edx, edx
    jz .done
    mov ecx, edx
    shr ecx, 2
    jz .tail
    xorps xmm2, xmm2
.vec:
    movups xmm1, [rdi]
    movups xmm4, [rsi]
    mulps xmm1, xmm4
    addps xmm2, xmm1
    add rdi, 16
    add rsi, 16
    dec ecx
    jnz .vec
    movaps xmm0, xmm2
    call vec_hsum4
    movaps xmm3, xmm0
.tail:
    and edx, 3
    jz .tail_done
    movss xmm0, xmm3
.tail_loop:
    movss xmm1, [rdi]
    mulss xmm1, [rsi]
    addss xmm0, xmm1
    add rdi, 4
    add rsi, 4
    dec edx
    jnz .tail_loop
    ret
.tail_done:
    movss xmm0, xmm3
.done:
    ret

; vec_f32_l2sq(rdi=a, rsi=b, edx=count) -> xmm0
vec_f32_l2sq:
    xorps xmm0, xmm0
    xorps xmm3, xmm3
    test edx, edx
    jz .done
    mov ecx, edx
    shr ecx, 2
    jz .tail
    xorps xmm2, xmm2
.vec:
    movups xmm1, [rdi]
    movups xmm4, [rsi]
    subps xmm1, xmm4
    mulps xmm1, xmm1
    addps xmm2, xmm1
    add rdi, 16
    add rsi, 16
    dec ecx
    jnz .vec
    movaps xmm0, xmm2
    call vec_hsum4
    movaps xmm3, xmm0
.tail:
    and edx, 3
    jz .tail_done
    movss xmm0, xmm3
.tail_loop:
    movss xmm1, [rdi]
    subss xmm1, [rsi]
    mulss xmm1, xmm1
    addss xmm0, xmm1
    add rdi, 4
    add rsi, 4
    dec edx
    jnz .tail_loop
    ret
.tail_done:
    movss xmm0, xmm3
.done:
    ret

; vec_hamming_bytes(rdi=a, rsi=b, edx=bytes) -> rax
vec_hamming_bytes:
    xor eax, eax
    test edx, edx
    jz .done
    mov ecx, edx
    shr ecx, 3
    jz .tail
.qword:
    mov r8, [rdi]
    xor r8, [rsi]
    popcnt r8, r8
    add rax, r8
    add rdi, 8
    add rsi, 8
    dec ecx
    jnz .qword
.tail:
    and edx, 7
    jz .done
.byte:
    movzx r8d, byte [rdi]
    movzx r9d, byte [rsi]
    xor r8d, r9d
    popcnt r8d, r8d
    add rax, r8
    inc rdi
    inc rsi
    dec edx
    jnz .byte
.done:
    ret
