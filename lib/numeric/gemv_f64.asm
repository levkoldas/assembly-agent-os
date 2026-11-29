include 'gemv_f64.inc'

format ELF64
use64

section '.text' executable

public gemv_f64
public gemv_trans_f64

; gemv_f64(rdi=a, rsi=x, rdx=y, ecx=m, r8d=n)
gemv_f64:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    test rcx, rcx
    jz .bad
    test r8, r8
    jz .bad
    cmp rdx, rsi
    je .bad
    cmp rdx, rdi
    je .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi                    ; a
    mov r13, rsi                    ; x
    mov r14, rdx                    ; y
    mov r15, rcx                    ; m
    mov rbx, r8                     ; n
    mov rbp, rbx
    shl rbp, 3                      ; row stride
    mov r8, r12                     ; a row
    xor r9d, r9d                    ; i
.row:
    cmp r9, r15
    jae .ok
    xorpd xmm0, xmm0                ; two partial sums
    mov rdx, r8
    mov rsi, r13
    mov rcx, rbx
    shr rcx, 1
    jz .tail
.v2:
    movupd xmm1, [rdx]
    mulpd xmm1, [rsi]
    addpd xmm0, xmm1
    add rdx, 16
    add rsi, 16
    dec rcx
    jnz .v2
.tail:
    movapd xmm2, xmm0
    unpckhpd xmm2, xmm2
    addsd xmm0, xmm2
    test rbx, 1
    jz .store
    movsd xmm1, [rdx]
    mulsd xmm1, [rsi]
    addsd xmm0, xmm1
.store:
    movsd [r14 + r9*8], xmm0
    add r8, rbp
    inc r9
    jmp .row
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, GEMVF64_EINVAL
    jmp .ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
.ret:
    ret

; gemv_trans_f64(rdi=a, rsi=x, rdx=y, ecx=m, r8d=n)
gemv_trans_f64:
    test rdi, rdi
    jz .tbad
    test rsi, rsi
    jz .tbad
    test rdx, rdx
    jz .tbad
    test rcx, rcx
    jz .tbad
    test r8, r8
    jz .tbad
    cmp rdx, rsi
    je .tbad
    cmp rdx, rdi
    je .tbad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi                    ; a
    mov r13, rsi                    ; x
    mov r14, rdx                    ; y
    mov r15, rcx                    ; m
    mov rbx, r8                     ; n
    mov rbp, rbx
    shl rbp, 3                      ; row stride
    xor r9d, r9d                    ; j
.col:
    cmp r9, rbx
    jae .tok
    mov rdx, r12
    mov rcx, r9
    shl rcx, 3
    add rdx, rcx                    ; &a[0][j]
    mov rsi, r13                    ; &x[0]
    xorpd xmm0, xmm0
    mov rcx, r15
.sum:
    movsd xmm1, [rdx]
    mulsd xmm1, [rsi]
    addsd xmm0, xmm1
    add rdx, rbp
    add rsi, 8
    dec rcx
    jnz .sum
    movsd [r14 + r9*8], xmm0
    inc r9
    jmp .col
.tok:
    xor eax, eax
    jmp .tout
.tbad:
    mov eax, GEMVF64_EINVAL
    jmp .tret
.tout:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
.tret:
    ret
