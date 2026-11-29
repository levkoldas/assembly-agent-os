include 'lu_f64.inc'

format ELF64
use64

section '.text' executable

public lu_f64
public lu_solve_f64
public lu_solve_transpose_f64

; lu_f64(rdi=a, rsi=lu, rdx=piv, ecx=n)
lu_f64:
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
    sub rsp, 64
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    test r15, r15
    jle .bad_out
    cmp r12, r13
    je .bad_out
    cmp r14, r12
    je .bad_out
    cmp r14, r13
    je .bad_out
    mov rbx, r15
    shl rbx, 3                      ; stride

    ; lu = a
    mov rdi, r13
    mov rsi, r12
    mov rcx, r15
    imul rcx, r15
    rep movsq

    xor r8d, r8d                    ; k
.k_loop:
    mov rax, r15
    dec rax
    cmp r8, rax
    jae .ok
    ; pivot search in column k
    mov r9, r8                      ; p
    mov rax, r8
    imul rax, rbx
    add rax, r13
    mov rcx, r8
    shl rcx, 3
    movsd xmm0, [rax + rcx]
    andpd xmm0, [luf_abs]
    lea r10, [r8 + 1]               ; i
.find:
    cmp r10, r15
    jae .found
    mov rax, r10
    imul rax, rbx
    add rax, r13
    movsd xmm1, [rax + rcx]
    andpd xmm1, [luf_abs]
    ucomisd xmm1, xmm0
    jbe .find_next
    movapd xmm0, xmm1
    mov r9, r10
.find_next:
    inc r10
    jmp .find
.found:
    xorpd xmm2, xmm2
    ucomisd xmm0, xmm2
    jbe .singular
    mov [r14 + r8*4], r9d
    cmp r9, r8
    je .no_swap
    ; swap rows k and p
    mov rax, r8
    imul rax, rbx
    add rax, r13                    ; row k
    mov rdx, r9
    imul rdx, rbx
    add rdx, r13                    ; row p
    mov rcx, r15
.swap:
    movsd xmm0, [rax]
    movsd xmm1, [rdx]
    movsd [rax], xmm1
    movsd [rdx], xmm0
    add rax, 8
    add rdx, 8
    dec rcx
    jnz .swap
.no_swap:
    ; pivot value and elimination
    mov rax, r8
    imul rax, rbx
    add rax, r13
    mov rcx, r8
    shl rcx, 3
    movsd xmm7, [rax + rcx]         ; pivot
    lea r9, [r8 + 1]                ; i
.elim:
    cmp r9, r15
    jae .next_k
    mov rax, r9
    imul rax, rbx
    add rax, r13                    ; row i
    mov rcx, r8
    shl rcx, 3
    movsd xmm0, [rax + rcx]
    divsd xmm0, xmm7                ; factor
    movsd [rax + rcx], xmm0
    ; row k pointer
    mov rdx, r8
    imul rdx, rbx
    add rdx, r13
    lea r10, [r8 + 1]               ; j
    mov rcx, r15
    sub rcx, r10                    ; remaining j count
    jz .next_i
    lea rsi, [rax + r10*8]
    lea rdi, [rdx + r10*8]
    movapd xmm1, xmm0
    unpcklpd xmm1, xmm1
    mov rdx, rcx
    shr rdx, 1
    jz .elim_tail
.elim2:
    movupd xmm2, [rdi]
    mulpd xmm2, xmm1
    movupd xmm3, [rsi]
    subpd xmm3, xmm2
    movupd [rsi], xmm3
    add rdi, 16
    add rsi, 16
    dec rdx
    jnz .elim2
.elim_tail:
    test rcx, 1
    jz .next_i
    movsd xmm2, [rdi]
    mulsd xmm2, xmm0
    movsd xmm3, [rsi]
    subsd xmm3, xmm2
    movsd [rsi], xmm3
.next_i:
    inc r9
    jmp .elim
.next_k:
    inc r8
    jmp .k_loop
.ok:
    ; The last diagonal is not visited by the elimination loop.
    mov rax, r15
    dec rax
    imul rax, rbx
    add rax, r13
    mov rcx, r15
    dec rcx
    shl rcx, 3
    movsd xmm0, [rax + rcx]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jp .singular
    je .singular
    mov eax, r15d
    dec eax
    mov [r14 + rax*4], eax
    xor eax, eax
    jmp .out
.singular:
    mov eax, LUF64_ESINGULAR
    jmp .out
.bad_out:
    mov eax, LUF64_EINVAL
.out:
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, LUF64_EINVAL
    ret

; lu_solve_f64(rdi=lu, rsi=piv, rdx=b, rcx=x, r8d=n)
lu_solve_f64:
    test rdi, rdi
    jz .sbad
    test rsi, rsi
    jz .sbad
    test rdx, rdx
    jz .sbad
    test rcx, rcx
    jz .sbad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi                    ; lu
    mov r13, rsi                    ; piv
    mov r14, rdx                    ; b
    mov r15, rcx                    ; x
    mov rbx, r8                     ; n
    test rbx, rbx
    jle .sbad_pop
    cmp r14, r15
    je .sbad_pop
    mov rbp, rbx
    shl rbp, 3
    ; x = b
    mov rdi, r15
    mov rsi, r14
    mov rcx, rbx
    rep movsq
    ; apply pivots
    xor r8d, r8d
.piv:
    cmp r8, rbx
    jae .forward
    mov eax, [r13 + r8*4]
    cmp rax, r8
    je .piv_next
    movsd xmm0, [r15 + r8*8]
    movsd xmm1, [r15 + rax*8]
    movsd [r15 + r8*8], xmm1
    movsd [r15 + rax*8], xmm0
.piv_next:
    inc r8
    jmp .piv
.forward:
    xor r8d, r8d                    ; i
.f_i:
    cmp r8, rbx
    jae .backward
    mov rax, r8
    imul rax, rbp
    add rax, r12                    ; row i
    movsd xmm0, [r15 + r8*8]        ; sum
    xor r9d, r9d                    ; j
.f_j:
    cmp r9, r8
    jae .f_store
    movsd xmm1, [rax + r9*8]
    mulsd xmm1, [r15 + r9*8]
    subsd xmm0, xmm1
    inc r9
    jmp .f_j
.f_store:
    movsd [r15 + r8*8], xmm0
    inc r8
    jmp .f_i
.backward:
    mov r8, rbx
    dec r8
.b_i:
    cmp r8, 0
    jl .sok
    mov rax, r8
    imul rax, rbp
    add rax, r12                    ; row i
    movsd xmm7, [rax + r8*8]        ; U[i][i]
    xorpd xmm2, xmm2
    ucomisd xmm7, xmm2
    jp .ssingular
    je .ssingular
    movsd xmm0, [r15 + r8*8]
    lea r9, [r8 + 1]
.b_j:
    cmp r9, rbx
    jae .b_store
    movsd xmm1, [rax + r9*8]
    mulsd xmm1, [r15 + r9*8]
    subsd xmm0, xmm1
    inc r9
    jmp .b_j
.b_store:
    divsd xmm0, xmm7
    movsd [r15 + r8*8], xmm0
    dec r8
    jmp .b_i
.sok:
    xor eax, eax
    jmp .sout
.ssingular:
    mov eax, LUF64_ESINGULAR
    jmp .sout
.sbad_pop:
    mov eax, LUF64_EINVAL
.sout:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.sbad:
    mov eax, LUF64_EINVAL
    ret

; lu_solve_transpose_f64(rdi=lu, rsi=piv, rdx=b, rcx=x, r8d=n) -> eax
lu_solve_transpose_f64:
    test rdi, rdi
    jz .tbad
    test rsi, rsi
    jz .tbad
    test rdx, rdx
    jz .tbad
    test rcx, rcx
    jz .tbad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbx, r8
    test rbx, rbx
    jle .tbad_pop
    cmp r14, r15
    je .tbad_pop
    mov rbp, rbx
    shl rbp, 3
    mov rdi, r15
    mov rsi, r14
    mov rcx, rbx
    rep movsq
    xor r8d, r8d
.tf_i:
    cmp r8, rbx
    jae .tback
    mov rax, r8
    imul rax, rbp
    add rax, r12
    movsd xmm7, [rax + r8*8]
    xorpd xmm2, xmm2
    ucomisd xmm7, xmm2
    jp .tsingular
    je .tsingular
    movsd xmm0, [r15 + r8*8]
    xor r9d, r9d
.tf_j:
    cmp r9, r8
    jae .tf_store
    mov rdx, r9
    imul rdx, rbp
    add rdx, r12
    movsd xmm1, [rdx + r8*8]
    mulsd xmm1, [r15 + r9*8]
    subsd xmm0, xmm1
    inc r9
    jmp .tf_j
.tf_store:
    divsd xmm0, xmm7
    movsd [r15 + r8*8], xmm0
    inc r8
    jmp .tf_i
.tback:
    mov r8, rbx
    dec r8
.tb_i:
    cmp r8, 0
    jl .tundo
    movsd xmm0, [r15 + r8*8]
    lea r9, [r8 + 1]
.tb_j:
    cmp r9, rbx
    jae .tb_store
    mov rdx, r9
    imul rdx, rbp
    add rdx, r12
    movsd xmm1, [rdx + r8*8]
    mulsd xmm1, [r15 + r9*8]
    subsd xmm0, xmm1
    inc r9
    jmp .tb_j
.tb_store:
    movsd [r15 + r8*8], xmm0
    dec r8
    jmp .tb_i
.tundo:
    mov r8, rbx
    dec r8
.tu_i:
    cmp r8, 0
    jl .tok
    mov eax, [r13 + r8*4]
    cmp rax, r8
    je .tu_next
    movsd xmm0, [r15 + r8*8]
    movsd xmm1, [r15 + rax*8]
    movsd [r15 + r8*8], xmm1
    movsd [r15 + rax*8], xmm0
.tu_next:
    dec r8
    jmp .tu_i
.tok:
    xor eax, eax
    jmp .tout
.tsingular:
    mov eax, LUF64_ESINGULAR
    jmp .tout
.tbad_pop:
    mov eax, LUF64_EINVAL
.tout:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.tbad:
    mov eax, LUF64_EINVAL
    ret

section '.rodata' align 16
luf_abs: dq 0x7FFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF
