include 'toeplitz_mul_f32.inc'

format ELF64
use64

extrn fft_f32_pow2
extrn ifft_f32_pow2

section '.text' executable

public toeplitz_next_len
public toeplitz_work_bytes
public toeplitz_mul_f32

; toeplitz_next_len(rdi=n) -> rax
toeplitz_next_len:
    test rdi, rdi
    jz .bad
    mov rax, rdi
    shl rax, 1
    jc .bad
    dec rax
    mov rcx, 1
.loop:
    cmp rcx, rax
    jae .done
    shl rcx, 1
    jc .bad
    jmp .loop
.done:
    mov rax, rcx
    ret
.bad:
    xor eax, eax
    ret

; toeplitz_work_bytes(rdi=n) -> rax
toeplitz_work_bytes:
    sub rsp, 8
    call toeplitz_next_len
    add rsp, 8
    test rax, rax
    jz .bad
    shl rax, 4
    jc .bad
    ret
.bad:
    xor eax, eax
    ret

; toeplitz_mul_f32(rdi=ctx)
toeplitz_mul_f32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov r12, rdi
    test r12, r12
    jz .bad
    mov rax, [r12 + TOEP_COL]
    mov [rsp + 0], rax
    mov rax, [r12 + TOEP_ROW]
    mov [rsp + 8], rax
    mov r13, [r12 + TOEP_N]
    mov rax, [r12 + TOEP_X]
    mov [rsp + 16], rax
    mov rax, [r12 + TOEP_Y]
    mov [rsp + 24], rax
    mov rax, [r12 + TOEP_WORK_BYTES]
    mov [rsp + 32], rax
    mov r15, [r12 + TOEP_WORK]
    mov r14, [r12 + TOEP_L]
    mov rbp, [r12 + TOEP_TWIDDLES]
    cmp qword [rsp + 0], 0
    je .bad
    cmp qword [rsp + 8], 0
    je .bad
    cmp qword [rsp + 16], 0
    je .bad
    cmp qword [rsp + 24], 0
    je .bad
    test r15, r15
    jz .bad
    test rbp, rbp
    jz .bad
    test r13, r13
    jz .bad
    test r14, r14
    jz .bad
    lea rax, [r14 - 1]
    test rax, r14
    jnz .bad
    mov rax, r13
    shl rax, 1
    jc .bad
    dec rax
    cmp r14, rax
    jb .bad
    mov rax, r14
    shl rax, 4
    jc .bad
    cmp [rsp + 32], rax
    jb .work
    mov rbx, r15
    mov rax, r14
    shl rax, 3
    add rbx, rax
    mov rdi, r15
    mov rcx, r14
    shl rcx, 2
    xor eax, eax
    cld
    rep stosd
    xor r8d, r8d
.fill:
    cmp r8, r13
    jae .fill_rest
    mov rax, [rsp + 0]
    movss xmm0, [rax + r8*4]
    movss [r15 + r8*8], xmm0
    mov rax, [rsp + 16]
    movss xmm0, [rax + r8*4]
    movss [rbx + r8*8], xmm0
    inc r8
    jmp .fill
.fill_rest:
    mov r8, 1
.fill_row:
    cmp r8, r13
    jae .fft
    mov rax, r14
    sub rax, r8
    shl rax, 3
    mov rdx, [rsp + 8]
    movss xmm0, [rdx + r8*4]
    movss [r15 + rax], xmm0
    inc r8
    jmp .fill_row
.fft:
    mov rdi, r15
    mov rsi, r14
    mov rdx, rbp
    call fft_f32_pow2
    test eax, eax
    jnz .fftfail
    mov rdi, rbx
    mov rsi, r14
    mov rdx, rbp
    call fft_f32_pow2
    test eax, eax
    jnz .fftfail
    xor r8d, r8d
.mul:
    cmp r8, r14
    jae .inverse
    movss xmm0, [r15 + r8*8]
    movss xmm1, [r15 + r8*8 + 4]
    movss xmm2, [rbx + r8*8]
    movss xmm3, [rbx + r8*8 + 4]
    movaps xmm4, xmm0
    mulss xmm4, xmm2
    movaps xmm5, xmm1
    mulss xmm5, xmm3
    subss xmm4, xmm5
    mulss xmm0, xmm3
    mulss xmm1, xmm2
    addss xmm0, xmm1
    movss [r15 + r8*8], xmm4
    movss [r15 + r8*8 + 4], xmm0
    inc r8
    jmp .mul
.inverse:
    mov rdi, r15
    mov rsi, r14
    mov rdx, rbp
    call ifft_f32_pow2
    test eax, eax
    jnz .fftfail
    xor r8d, r8d
.copy:
    cmp r8, r13
    jae .ok
    movss xmm0, [r15 + r8*8]
    mov rax, [rsp + 24]
    movss [rax + r8*4], xmm0
    inc r8
    jmp .copy
.ok:
    xor eax, eax
    jmp .out
.work:
    mov eax, 2
    jmp .out
.fftfail:
    mov eax, 3
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
