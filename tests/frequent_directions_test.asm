; Independent Frequent Directions sketch tests.

format ELF64
use64
include '../lib/numeric/frequent_directions_f32.inc'
extrn fd_init
extrn fd_update
extrn fd_covariance

section '.text' executable
public _start
_start:
    cld

    ; Rank-one stream: width 2 must retain the exact covariance direction.
    lea rdi, [ctx2]
    call fd_init
    cmp eax, FD_OK
    jne fail1
    mov dword [exact_a], 0
    xor r12d, r12d
.rank1:
    cmp r12d, 32
    jae .rank1_done
    mov eax, r12d
    imul eax, 7
    xor edx, edx
    mov ecx, 11
    div ecx
    sub edx, 5
    cvtsi2ss xmm0, edx
    mulss xmm0, [quarter]
    movss [rowbuf], xmm0
    mov dword [rowbuf + 4], 0
    mov dword [rowbuf + 8], 0
    mov dword [rowbuf + 12], 0
    movaps xmm1, xmm0
    mulss xmm1, xmm1
    addss xmm1, [exact_a]
    movss [exact_a], xmm1
    lea rdi, [ctx2]
    lea rsi, [rowbuf]
    call fd_update
    cmp eax, FD_OK
    jne fail2
    inc r12d
    jmp .rank1
.rank1_done:
    lea rdi, [ctx2]
    lea rsi, [covout]
    call fd_covariance
    cmp eax, FD_OK
    jne fail2
    movss xmm0, [covout]
    movss xmm1, [exact_a]
    call close_abs
    test eax, eax
    jnz fail2
    movss xmm0, [covout + 20]
    xorps xmm1, xmm1
    call close_abs
    test eax, eax
    jnz fail2
    movss xmm0, [covout + 4]
    xorps xmm1, xmm1
    call close_abs
    test eax, eax
    jnz fail2

    ; Rank-two stream: width 3 retains both directions and leaves the rest small.
    lea rdi, [ctx3]
    call fd_init
    cmp eax, FD_OK
    jne fail3
    mov dword [exact_a], 0
    mov dword [exact_b], 0
    xor r12d, r12d
.rank2:
    cmp r12d, 48
    jae .rank2_done
    mov eax, r12d
    imul eax, 7
    xor edx, edx
    mov ecx, 11
    div ecx
    sub edx, 5
    cvtsi2ss xmm0, edx
    mulss xmm0, [fifth]
    movss [rowbuf], xmm0
    movaps xmm1, xmm0
    mulss xmm1, xmm1
    addss xmm1, [exact_a]
    movss [exact_a], xmm1
    mov eax, r12d
    imul eax, 5
    xor edx, edx
    mov ecx, 13
    div ecx
    sub edx, 6
    cvtsi2ss xmm0, edx
    mulss xmm0, [tenth]
    movss [rowbuf + 4], xmm0
    movaps xmm1, xmm0
    mulss xmm1, xmm1
    addss xmm1, [exact_b]
    movss [exact_b], xmm1
    mov dword [rowbuf + 8], 0
    mov dword [rowbuf + 12], 0
    lea rdi, [ctx3]
    lea rsi, [rowbuf]
    call fd_update
    cmp eax, FD_OK
    jne fail4
    inc r12d
    jmp .rank2
.rank2_done:
    lea rdi, [ctx3]
    lea rsi, [covout]
    call fd_covariance
    cmp eax, FD_OK
    jne fail4
    movss xmm0, [covout]
    movss xmm1, [exact_a]
    call close_abs
    test eax, eax
    jnz fail4
    movss xmm0, [covout + 20]
    movss xmm1, [exact_b]
    call close_abs
    test eax, eax
    jnz fail4
    movss xmm0, [covout + 40]
    xorps xmm1, xmm1
    call close_abs
    test eax, eax
    jnz fail4

    ; Three independent directions with width 2: the sketch trace shrinks.
    lea rdi, [ctx2]
    call fd_init
    cmp eax, FD_OK
    jne fail5
    mov dword [exact_trace], 0
    xor r12d, r12d
.three:
    cmp r12d, 30
    jae .three_done
    mov eax, r12d
    xor edx, edx
    mov ecx, 3
    div ecx
    mov dword [rowbuf], 0
    mov dword [rowbuf + 4], 0
    mov dword [rowbuf + 8], 0
    mov dword [rowbuf + 12], 0
    movss xmm0, [weights + rdx*4]
    movss [rowbuf + rdx*4], xmm0
    movaps xmm1, xmm0
    mulss xmm1, xmm1
    addss xmm1, [exact_trace]
    movss [exact_trace], xmm1
    lea rdi, [ctx2]
    lea rsi, [rowbuf]
    call fd_update
    cmp eax, FD_OK
    jne fail5
    inc r12d
    jmp .three
.three_done:
    lea rdi, [ctx2]
    lea rsi, [covout]
    call fd_covariance
    cmp eax, FD_OK
    jne fail5
    movss xmm0, [covout]
    addss xmm0, [covout + 20]
    addss xmm0, [covout + 40]
    addss xmm0, [covout + 60]
    movss xmm1, [exact_trace]
    comiss xmm0, xmm1
    ja fail5
    xorps xmm1, xmm1
    comiss xmm0, xmm1
    jbe fail5

    ; Non-finite input is rejected without consuming a row.
    mov eax, [ctx2 + FD_COUNT]
    mov [count_before], eax
    mov dword [rowbuf], 0x7FC00000
    lea rdi, [ctx2]
    lea rsi, [rowbuf]
    call fd_update
    cmp eax, -1
    jne fail6
    cmp dword [ctx2 + FD_STATUS], FD_ENAN
    jne fail6
    mov eax, [ctx2 + FD_COUNT]
    cmp eax, [count_before]
    jne fail6

    ; Invalid widths and zero dimension.
    lea rdi, [badctx]
    call fd_init
    cmp eax, FD_EINVAL
    jne fail7

    xor edi, edi
    mov eax, 60
    syscall

; Absolute error check: xmm0 vs xmm1, tolerance 0.002.
close_abs:
    subss xmm0, xmm1
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja .bad
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

fail1:  mov eax, 1
        jmp fail
fail2:  mov eax, 2
        jmp fail
fail3:  mov eax, 3
        jmp fail
fail4:  mov eax, 4
        jmp fail
fail5:  mov eax, 5
        jmp fail
fail6:  mov eax, 6
        jmp fail
fail7:  mov eax, 7
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
quarter:  dd 0.25
fifth:    dd 0.2
tenth:    dd 0.1
one:      dd 1.0
weights:  dd 1.0, 0.5, 0.25
tol:      dd 0.002
align 16
abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF

section '.data' writeable align 16
ctx2:
    dd 4
    dd 2
    dq sketch2
    dq work2
    dq cov2
    dq eigv2
    dq eval2
    dq ework2
    dq 0
    dd 0
    dd 0

ctx3:
    dd 4
    dd 3
    dq sketch3
    dq work3
    dq cov3
    dq eigv3
    dq eval3
    dq ework3
    dq 0
    dd 0
    dd 0

badctx:
    dd 0
    dd 2
    dq sketch2
    dq work2
    dq cov2
    dq eigv2
    dq eval2
    dq ework2
    dq 0
    dd 0
    dd 0

rowbuf:      rd 4
covout:      rd 16
exact_a:     dd 0
exact_b:     dd 0
exact_trace: dd 0
count_before: dd 0

section '.bss' writeable align 16
sketch2: rb 8*4
work2:   rb 8*4
cov2:    rb 9*4
eigv2:   rb 9*4
eval2:   rb 3*4
ework2:  rb 9*4

sketch3: rb 12*4
work3:   rb 12*4
cov3:    rb 16*4
eigv3:   rb 16*4
eval3:   rb 4*4
ework3:  rb 16*4
