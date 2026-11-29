; filter_f32.asm - scalar direct FIR and biquad filters.
;
; FIR uses ordinary binary32 multiply/add in coefficient order. Biquad uses
; Direct Form I with caller-owned history in the context, so repeated calls
; form a continuous stream.

format ELF64
use64

include 'filter_f32.inc'

public fir_f32
public biquad_init
public biquad_f32

section '.text' executable

fir_f32:
    test r8, r8
    jz .bad
    test rcx, rcx
    jz .ok
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    xor r9, r9                      ; output index
.outer:
    cmp r9, rcx
    jae .ok
    xorps xmm0, xmm0
    xor r10, r10                    ; tap index
.inner:
    cmp r10, r8
    jae .store
    cmp r10, r9
    ja .next_tap
    mov rax, r9
    sub rax, r10
    movss xmm1, [rdi + rax*4]
    mulss xmm1, [rsi + r10*4]
    addss xmm0, xmm1
.next_tap:
    inc r10
    jmp .inner
.store:
    movss [rdx + r9*4], xmm0
    inc r9
    jmp .outer
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, FIR_EINVAL
    ret

biquad_init:
    test rdi, rdi
    jz .bad
    mov [rdi + BQ_B0], esi
    mov [rdi + BQ_B1], edx
    mov [rdi + BQ_B2], ecx
    mov [rdi + BQ_A1], r8d
    mov [rdi + BQ_A2], r9d
    mov dword [rdi + BQ_X1], 0
    mov dword [rdi + BQ_X2], 0
    mov dword [rdi + BQ_Y1], 0
    mov dword [rdi + BQ_Y2], 0
    xor eax, eax
    ret
.bad:
    mov eax, FIR_EINVAL
    ret

biquad_f32:
    test rdi, rdi
    jz .bad
    test rcx, rcx
    jz .ok
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    xor r8, r8
.loop:
    cmp r8, rcx
    jae .ok
    movss xmm0, [rsi + r8*4]        ; x
    movss xmm1, xmm0
    mulss xmm1, [rdi + BQ_B0]
    movss xmm3, [rdi + BQ_B1]
    mulss xmm3, [rdi + BQ_X1]
    addss xmm1, xmm3
    movss xmm3, [rdi + BQ_B2]
    mulss xmm3, [rdi + BQ_X2]
    addss xmm1, xmm3
    movss xmm3, [rdi + BQ_A1]
    mulss xmm3, [rdi + BQ_Y1]
    subss xmm1, xmm3
    movss xmm3, [rdi + BQ_A2]
    mulss xmm3, [rdi + BQ_Y2]
    subss xmm1, xmm3                ; y
    ; Shift history.
    movss xmm3, [rdi + BQ_X1]
    movss [rdi + BQ_X2], xmm3
    movss [rdi + BQ_X1], xmm0
    movss xmm3, [rdi + BQ_Y1]
    movss [rdi + BQ_Y2], xmm3
    movss [rdi + BQ_Y1], xmm1
    movss [rdx + r8*4], xmm1
    inc r8
    jmp .loop
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, FIR_EINVAL
    ret
