; mdct_f32.asm - direct MDCT and inverse MDCT.

format ELF64
use64

include 'mdct_f32.inc'

public mdct_init
public mdct_f32
public imdct_f32

section '.text' executable

mdct_init:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .bad
    cmp rsi, 4
    jb .bad
    test rsi, 3
    jnz .bad
    mov r8, rdx                    ; table
    mov r9, rcx                    ; table capacity
    mov r10, rdi                   ; context
    mov rax, rsi
    mul rsi
    test rdx, rdx
    jnz .bad
    shl rax, 1
    jc .bad
    cmp rax, r9
    ja .bad
    mov [r10 + MDCT_N], esi
    mov [r10 + MDCT_TABLE], r8
    mov [r10 + MDCT_TABLECAP], r9d
    xor eax, eax
    ret
.bad:
    mov eax, MDCT_EINVAL
    ret

mdct_f32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    mov eax, [rdi + MDCT_N]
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
    mov r12d, eax                  ; n
    mov r13, [rdi + MDCT_TABLE]
    mov r14, rsi                   ; input
    mov r15, rdx                   ; output
    mov rdi, r15
    mov rcx, r12
    xor eax, eax
    rep stosd
    xor ebx, ebx                   ; time index
.time_loop:
    mov rax, r12
    add rax, r12
    cmp rbx, rax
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
    add rax, r13                   ; table row
    xor edx, edx                   ; k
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
    inc rbx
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
    mov eax, MDCT_EINVAL
    ret

imdct_f32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    mov eax, [rdi + MDCT_N]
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
    mov r13, [rdi + MDCT_TABLE]
    mov r14, rsi                   ; coefficients
    mov r15, rdx                   ; output
    cvtsi2ss xmm7, r12d
    mov eax, 2
    cvtsi2ss xmm6, eax
    divss xmm6, xmm7               ; 2/n scale
    xor ebx, ebx
.time_loop:
    mov rax, r12
    add rax, r12
    cmp rbx, rax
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
    movss [r15 + rbx*4], xmm0
    inc rbx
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
    mov eax, MDCT_EINVAL
    ret
