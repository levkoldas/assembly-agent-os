; matrix_f32.asm - scalar row-major dense matrix multiply.
;
; Accumulation order is k=0..K-1 for each output element. Callers that need
; a different numerical rule should use a distinct kernel.

format ELF64
use64

include 'matrix_f32.inc'

public matmul_f32

section '.text' executable

matmul_f32:
    test rcx, rcx
    jz .ok
    test r8, r8
    jz .ok
    test r9, r9
    jz .ok
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rcx                    ; M
    mov r13, r8                     ; N
    mov r14, r9                     ; K
    xor r15, r15                    ; i
.rows:
    cmp r15, r12
    jae .done
    xor rbp, rbp                    ; j
.cols:
    cmp rbp, r13
    jae .next_row
    xorps xmm0, xmm0
    xor rbx, rbx                    ; k
.inner:
    cmp rbx, r14
    jae .store
    ; A[i*K+k]
    mov rax, r15
    imul rax, r14
    add rax, rbx
    movss xmm1, [rdi + rax*4]
    ; B[k*N+j]
    mov rax, rbx
    imul rax, r13
    add rax, rbp
    mulss xmm1, [rsi + rax*4]
    addss xmm0, xmm1
    inc rbx
    jmp .inner
.store:
    mov rax, r15
    imul rax, r13
    add rax, rbp
    movss [rdx + rax*4], xmm0
    inc rbp
    jmp .cols
.next_row:
    inc r15
    jmp .rows
.done:
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, MAT_EINVAL
    ret
