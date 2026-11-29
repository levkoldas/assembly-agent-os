include 'qr_householder_f64.inc'

format ELF64
use64

section '.text' executable

public qr_householder_f64
public qr_ls_f64
public qrp_f64

; qr_householder_f64(rdi=a, rsi=q, rdx=r, rcx=work, r8d=m, r9d=n)
; qrp_f64(rdi=a, rsi=q, rdx=r, rcx=work, r8d=m, r9d=n, [rsp+8]=piv)
qr_householder_f64:
    xor r11d, r11d
    jmp qr_core
qrp_f64:
    mov r11, [rsp + 8]
    test r11, r11
    jz qr_core.bad
qr_core:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    test rcx, rcx
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 128
    mov [rsp + 96], r11             ; pivot array or null
    mov r12, rcx                    ; work
    mov r13, rsi                    ; q
    mov r14, rdx                    ; r
    mov r15, r8                     ; m
    mov rbx, r9                     ; n
    mov [rsp + 16], rdi             ; a
    test r15, r15
    jle .bad_out
    test rbx, rbx
    jle .bad_out
    cmp r15, rbx
    jb .bad_out
    cmp r13, r12
    je .bad_out
    cmp r14, r12
    je .bad_out
    cmp r14, r13
    je .bad_out
    cmp rdi, r13
    je .bad_out
    cmp rdi, r14
    je .bad_out
    cmp rdi, r12
    je .bad_out
    mov rax, r15
    shl rax, 3
    mov [rsp + 0], rax              ; q stride
    mov rax, rbx
    shl rax, 3
    mov [rsp + 8], rax              ; work/r stride

    ; Initialize the optional column permutation.
    mov r11, [rsp + 96]
    test r11, r11
    jz .piv_init_done
    xor ecx, ecx
.piv_init:
    cmp rcx, rbx
    jae .piv_init_done
    mov [r11 + rcx*4], ecx
    inc rcx
    jmp .piv_init
.piv_init_done:

    ; q = identity
    mov rdi, r13
    mov rcx, r15
    imul rcx, r15
    xor eax, eax
    rep stosq
    xor r8d, r8d
.qid:
    cmp r8, r15
    jae .copy
    mov rax, r8
    imul rax, [rsp + 0]
    mov rdx, r8
    shl rdx, 3
    add rax, rdx
    movsd xmm0, [qrf_one]
    movsd [r13 + rax], xmm0
    inc r8
    jmp .qid
.copy:
    mov rdi, r12
    mov rsi, [rsp + 16]
    mov rcx, r15
    imul rcx, rbx
    rep movsq

    xor r9d, r9d                    ; k
.k_loop:
    cmp r9, rbx
    jae .build_r
    ; Optional column pivoting: choose the largest remaining column norm.
    mov r11, [rsp + 96]
    test r11, r11
    jz .after_pivot
    mov r10, r9                     ; best column
    xorpd xmm7, xmm7                ; best norm
    mov rdx, r9                     ; candidate j
.pivscan:
    cmp rdx, rbx
    jae .pivscan_done
    mov rax, r9
    imul rax, [rsp + 8]
    add rax, r12
    mov rcx, rdx
    shl rcx, 3
    add rax, rcx
    xorpd xmm0, xmm0
    mov rcx, r15
    sub rcx, r9
.pivnorm:
    movsd xmm1, [rax]
    mulsd xmm1, xmm1
    addsd xmm0, xmm1
    add rax, [rsp + 8]
    dec rcx
    jnz .pivnorm
    ucomisd xmm0, xmm7
    jbe .pivnext
    movapd xmm7, xmm0
    mov r10, rdx
.pivnext:
    inc rdx
    jmp .pivscan
.pivscan_done:
    cmp r10, r9
    je .after_pivot
    ; swap the identity entries with the matrix columns
    mov eax, [r11 + r9*4]
    mov ecx, [r11 + r10*4]
    mov [r11 + r9*4], ecx
    mov [r11 + r10*4], eax
    ; swap whole columns k and p
    mov rax, r12
    mov rcx, r9
    shl rcx, 3
    add rax, rcx
    mov rdx, r12
    mov rcx, r10
    shl rcx, 3
    add rdx, rcx
    mov rcx, r15
.swapcols:
    movsd xmm0, [rax]
    movsd xmm1, [rdx]
    movsd [rax], xmm1
    movsd [rdx], xmm0
    add rax, [rsp + 8]
    add rdx, [rsp + 8]
    dec rcx
    jnz .swapcols
.after_pivot:
    ; norm of work[k..m-1][k]
    mov rax, r9
    imul rax, [rsp + 8]
    add rax, r12
    mov rcx, r9
    shl rcx, 3
    add rax, rcx                    ; &work[k][k]
    mov r8, rax
    xorpd xmm0, xmm0
    mov rcx, r15
    sub rcx, r9
.norm:
    movsd xmm1, [r8]
    mulsd xmm1, xmm1
    addsd xmm0, xmm1
    add r8, [rsp + 8]
    dec rcx
    jnz .norm
    sqrtsd xmm0, xmm0
    xorpd xmm2, xmm2
    ucomisd xmm0, xmm2
    jbe .k_next
    movsd xmm1, [rax]
    ucomisd xmm1, xmm2
    jb .neg_x
    movapd xmm3, xmm0
    xorpd xmm2, xmm2
    subsd xmm2, xmm3                ; alpha
    jmp .alpha
.neg_x:
    movapd xmm2, xmm0
.alpha:
    movsd [rsp + 40], xmm2          ; alpha
    movapd xmm3, xmm1
    subsd xmm3, xmm2                ; v0
    movsd [rax], xmm3
    movapd xmm4, xmm3
    mulsd xmm4, xmm3                ; vtv
    mov r8, rax
    add r8, [rsp + 8]
    mov rcx, r15
    sub rcx, r9
    dec rcx
    jz .vtv_done
.vtv:
    movsd xmm1, [r8]
    mulsd xmm1, xmm1
    addsd xmm4, xmm1
    add r8, [rsp + 8]
    dec rcx
    jnz .vtv
.vtv_done:
    movsd xmm5, [qrf_two]
    divsd xmm5, xmm4
    movsd [rsp + 32], xmm5          ; tau

    ; left update of work columns k+1..n-1
    lea r10, [r9 + 1]               ; j
.lcol:
    cmp r10, rbx
    jae .q_update
    mov rdx, rax                    ; v pointer
    mov rsi, r9
    imul rsi, [rsp + 8]
    add rsi, r12
    mov rcx, r10
    shl rcx, 3
    add rsi, rcx                    ; &work[k][j]
    xorpd xmm0, xmm0
    mov rcx, r15
    sub rcx, r9
.ldot:
    movsd xmm1, [rdx]
    mulsd xmm1, [rsi]
    addsd xmm0, xmm1
    add rdx, [rsp + 8]
    add rsi, [rsp + 8]
    dec rcx
    jnz .ldot
    movsd xmm2, [rsp + 32]
    mulsd xmm2, xmm0
    mov rdx, rax
    mov rsi, r9
    imul rsi, [rsp + 8]
    add rsi, r12
    mov rcx, r10
    shl rcx, 3
    add rsi, rcx
    mov rcx, r15
    sub rcx, r9
.lupd:
    movsd xmm1, [rdx]
    mulsd xmm1, xmm2
    movsd xmm3, [rsi]
    subsd xmm3, xmm1
    movsd [rsi], xmm3
    add rdx, [rsp + 8]
    add rsi, [rsp + 8]
    dec rcx
    jnz .lupd
    inc r10
    jmp .lcol

.q_update:
    ; q = q * H: columns k..m-1, every row
    xor r8d, r8d                    ; row
.qrow:
    cmp r8, r15
    jae .finish_k
    mov rdi, r8
    imul rdi, [rsp + 0]
    add rdi, r13                    ; q row
    mov rcx, r9
    shl rcx, 3
    add rdi, rcx                    ; &q[row][k]
    mov rdx, rax                    ; v pointer
    mov rcx, r15
    sub rcx, r9
    xorpd xmm0, xmm0
.qdot:
    movsd xmm1, [rdi]
    mulsd xmm1, [rdx]
    addsd xmm0, xmm1
    add rdi, 8
    add rdx, [rsp + 8]
    dec rcx
    jnz .qdot
    movsd xmm2, [rsp + 32]
    mulsd xmm2, xmm0
    mov rsi, r8
    imul rsi, [rsp + 0]
    add rsi, r13
    mov rcx, r9
    shl rcx, 3
    add rsi, rcx
    mov rdx, rax
    mov rcx, r15
    sub rcx, r9
.qupd:
    movsd xmm1, [rdx]
    mulsd xmm1, xmm2
    movsd xmm3, [rsi]
    subsd xmm3, xmm1
    movsd [rsi], xmm3
    add rsi, 8
    add rdx, [rsp + 8]
    dec rcx
    jnz .qupd
    inc r8
    jmp .qrow
.finish_k:
    movsd xmm0, [rsp + 40]
    movsd [rax], xmm0               ; work[k][k] = alpha
    mov r8, rax
    add r8, [rsp + 8]
    mov rcx, r15
    sub rcx, r9
    dec rcx
    jz .k_next
.zcol:
    mov qword [r8], 0
    add r8, [rsp + 8]
    dec rcx
    jnz .zcol
.k_next:
    inc r9
    jmp .k_loop

.build_r:
    xor r8d, r8d                    ; i
.br_i:
    cmp r8, r15
    jae .ok
    xor r9d, r9d                    ; j
.br_j:
    cmp r9, rbx
    jae .br_next
    cmp r9, r8
    jb .br_zero
    mov rax, r8
    imul rax, [rsp + 8]
    add rax, r12
    mov rcx, r9
    shl rcx, 3
    movsd xmm0, [rax + rcx]
    mov rax, r8
    imul rax, [rsp + 8]
    add rax, r14
    movsd [rax + rcx], xmm0
    jmp .br_j_next
.br_zero:
    mov rax, r8
    imul rax, [rsp + 8]
    add rax, r14
    mov rcx, r9
    shl rcx, 3
    mov qword [rax + rcx], 0
.br_j_next:
    inc r9
    jmp .br_j
.br_next:
    inc r8
    jmp .br_i
.ok:
    xor eax, eax
    jmp .out
.bad_out:
    mov eax, QRF64_EINVAL
.out:
    add rsp, 128
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, QRF64_EINVAL
    ret

; qr_ls_f64(rdi=q, rsi=r, rdx=b, rcx=x, r8d=m, r9d=n)
qr_ls_f64:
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
    sub rsp, 32
    mov r12, rdi                    ; q
    mov r13, rsi                    ; r
    mov r14, rdx                    ; b
    mov r15, rcx                    ; x
    mov rbx, r8                     ; m
    mov rbp, r9                     ; n
    test rbx, rbx
    jle .sbad_out
    test rbp, rbp
    jle .sbad_out
    cmp rbx, rbp
    jb .sbad_out
    cmp r14, r15
    je .sbad_out
    mov rax, rbx
    shl rax, 3
    mov [rsp + 0], rax              ; q stride
    mov rax, rbp
    shl rax, 3
    mov [rsp + 8], rax              ; r stride
    ; x = q^T b, first n components
    xor r8d, r8d                    ; j
.qt:
    cmp r8, rbp
    jae .back
    mov rdx, r12
    mov rcx, r8
    shl rcx, 3
    add rdx, rcx                    ; &q[0][j]
    mov rsi, r14
    xorpd xmm0, xmm0
    mov rcx, rbx
.qsum:
    movsd xmm1, [rdx]
    mulsd xmm1, [rsi]
    addsd xmm0, xmm1
    add rdx, [rsp + 0]
    add rsi, 8
    dec rcx
    jnz .qsum
    movsd [r15 + r8*8], xmm0
    inc r8
    jmp .qt
.back:
    mov r8, rbp
    dec r8
.b_i:
    cmp r8, 0
    jl .sok
    mov rax, r8
    imul rax, [rsp + 8]
    add rax, r13                    ; r row i
    mov rcx, r8
    shl rcx, 3
    movsd xmm7, [rax + rcx]
    xorpd xmm2, xmm2
    ucomisd xmm7, xmm2
    jp .ssingular
    je .ssingular
    movsd xmm0, [r15 + r8*8]
    lea r9, [r8 + 1]
.b_j:
    cmp r9, rbp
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
    mov eax, QRF64_ESINGULAR
    jmp .sout
.sbad_out:
    mov eax, QRF64_EINVAL
.sout:
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.sbad:
    mov eax, QRF64_EINVAL
    ret

section '.rodata' align 16
qrf_one: dq 1.0
qrf_two: dq 2.0
