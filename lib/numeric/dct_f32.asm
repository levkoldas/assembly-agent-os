; dct_f32.asm - direct DCT-II and DCT-III.

format ELF64
use64

include 'dct_f32.inc'

public dct2_init
public dct2_f32
public dct3_f32

section '.text' executable

dct2_init:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .bad
    cmp rsi, 4
    jb .bad
    test rsi, 3
    jnz .bad
    mov r8, rdx
    mov r9, rcx
    mov r10, rdi
    mov rax, rsi
    mul rsi
    test rdx, rdx
    jnz .bad
    cmp rax, r9
    ja .bad
    mov [r10 + DCT_N], esi
    mov [r10 + DCT_TABLE], r8
    mov [r10 + DCT_TABLECAP], r9d
    xor eax, eax
    ret
.bad:
    mov eax, DCT_EINVAL
    ret

dct2_f32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    mov eax, [rdi + DCT_N]
    cmp eax, 4
    jb .bad
    test eax, 3
    jnz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12d, eax
    mov r13, [rdi + DCT_TABLE]
    mov r14, rsi
    mov r15, rdx
    mov rdi, r15
    mov rcx, r12
    xor eax, eax
    rep stosd
    xor ebx, ebx
.time_loop:
    cmp ebx, r12d
    jae .done
    movss xmm7, [r14 + rbx*4]
    xorps xmm6, xmm6
    ucomiss xmm7, xmm6
    jp .process
    je .next_time
.process:
    shufps xmm7, xmm7, 0
    mov rax, rbx
    imul rax, r12
    shl rax, 2
    add rax, r13
    xor edx, edx
.freq_loop:
    movups xmm0, [rax + rdx*4]
    mulps xmm0, xmm7
    movups xmm1, [r15 + rdx*4]
    addps xmm0, xmm1
    movups [r15 + rdx*4], xmm0
    add edx, 4
    cmp edx, r12d
    jb .freq_loop
.next_time:
    inc ebx
    jmp .time_loop
.done:
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, DCT_EINVAL
    ret

dct3_f32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    mov eax, [rdi + DCT_N]
    cmp eax, 4
    jb .bad
    test eax, 3
    jnz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12d, eax
    mov r13, [rdi + DCT_TABLE]
    mov r14, rsi
    mov r15, rdx
    cvtsi2ss xmm7, r12d
    mov eax, 2
    cvtsi2ss xmm6, eax
    divss xmm6, xmm7               ; 2/n
    movss xmm5, [r14]
    divss xmm5, xmm7               ; X[0]/n
    xor ebx, ebx
.time_loop:
    cmp ebx, r12d
    jae .done
    mov rax, rbx
    imul rax, r12
    shl rax, 2
    add rax, r13
    xorps xmm0, xmm0
    xor edx, edx
.freq_loop:
    movups xmm1, [rax + rdx*4]
    movups xmm2, [r14 + rdx*4]
    mulps xmm1, xmm2
    addps xmm0, xmm1
    add edx, 4
    cmp edx, r12d
    jb .freq_loop
    movaps xmm1, xmm0
    shufps xmm1, xmm1, 0x4e
    addps xmm0, xmm1
    movaps xmm1, xmm0
    shufps xmm1, xmm1, 0xb1
    addss xmm0, xmm1
    mulss xmm0, xmm6
    subss xmm0, xmm5
    movss [r15 + rbx*4], xmm0
    inc ebx
    jmp .time_loop
.done:
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, DCT_EINVAL
    ret
