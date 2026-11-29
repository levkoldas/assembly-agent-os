include 'expm_f64.inc'

format ELF64
use64

extrn matmul_f64
extrn lu_f64
extrn lu_solve_f64

section '.text' executable

public expm_f64_work_bytes
public expm_f64

; expm_f64_work_bytes(rdi=n) -> RAX bytes or 0.
expm_f64_work_bytes:
    test rdi, rdi
    jz .bad
    mov rax, rdi
    shr rax, 32
    jnz .bad
    mov rax, rdi
    mul rdi
    test rdx, rdx
    jnz .bad
    mov rcx, rax
    mov rax, rcx
    mov edx, EXPM_F64_WORK_MATRICES
    mul rdx
    test rdx, rdx
    jnz .bad
    add rax, rdi
    jc .bad
    shl rax, 3
    jc .bad
    ret
.bad:
    xor eax, eax
    ret

; expm_f64(rdi=a, rsi=n, rdx=out, rcx=work, r8=work_bytes)
expm_f64:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 88
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbx, r8
    test r12, r12
    jz .bad
    test r13, r13
    jz .bad
    test r14, r14
    jz .bad
    test r15, r15
    jz .bad
    mov rax, r13
    shr rax, 32
    jnz .bad
    mov rax, r13
    mul r13
    test rdx, rdx
    jnz .bad
    mov [rsp + 0], rax
    mov rcx, rax
    mov rax, rcx
    mov edx, EXPM_F64_WORK_MATRICES
    mul rdx
    test rdx, rdx
    jnz .bad
    add rax, r13
    jc .bad
    shl rax, 3
    jc .bad
    cmp rbx, rax
    jb .small
    mov rcx, [rsp + 0]
    shl rcx, 3
    mov rax, r15
    mov rbx, rax
    lea rdi, [rax + rcx]
    mov [rsp + 8], rdi
    lea rdi, [rax + rcx*2]
    mov [rsp + 16], rdi
    lea rdi, [rax + rcx*4]
    mov [rsp + 32], rdi
    mov rsi, rdi
    sub rsi, rcx
    mov [rsp + 24], rsi
    mov rdi, rax
    lea rdi, [rdi + rcx*4]
    add rdi, rcx
    mov [rsp + 40], rdi
    cld

    ; P = I
    mov rdi, [rsp + 8]
    mov rcx, [rsp + 0]
    xor eax, eax
    rep stosq
    ; U = V = b0*I
    mov rdi, [rsp + 24]
    mov rcx, [rsp + 0]
    xor eax, eax
    rep stosq
    mov rdi, [rsp + 32]
    mov rcx, [rsp + 0]
    xor eax, eax
    rep stosq
    mov r9, [rsp + 8]
    mov r10, [rsp + 24]
    mov r11, [rsp + 32]
    movsd xmm0, [pade_b0]
    movsd xmm1, [pade_one]
    xor r8d, r8d
.diag:
    cmp r8, r13
    jae .diag_done
    mov rax, r8
    imul rax, r13
    add rax, r8
    shl rax, 3
    movsd [r9 + rax], xmm1
    movsd [r10 + rax], xmm0
    movsd [r11 + rax], xmm0
    inc r8
    jmp .diag
.diag_done:

    ; infinity norm of A
    xor r8d, r8d
    pxor xmm7, xmm7
.row:
    cmp r8, r13
    jae .norm_done
    pxor xmm1, xmm1
    mov r10, r8
    imul r10, r13
    xor r9d, r9d
.col:
    cmp r9, r13
    jae .row_done
    mov rax, r10
    add rax, r9
    shl rax, 3
    movsd xmm0, [r12 + rax]
    movq rdx, xmm0
    shl rdx, 1
    shr rdx, 1
    movq xmm0, rdx
    addsd xmm1, xmm0
    inc r9
    jmp .col
.row_done:
    ucomisd xmm1, xmm7
    jbe .row_next
    movapd xmm7, xmm1
.row_next:
    inc r8
    jmp .row
.norm_done:
    movsd [rsp + 56], xmm7
    movsd xmm0, [pade_one]
    movsd [rsp + 64], xmm0
    mov qword [rsp + 48], 0
.scale_loop:
    movsd xmm0, [rsp + 56]
    mulsd xmm0, [rsp + 64]
    ucomisd xmm0, [pade_theta]
    jbe .scale_done
    cmp qword [rsp + 48], EXPM_F64_MAX_HALVINGS
    jae .overflow
    movsd xmm1, [rsp + 64]
    mulsd xmm1, [pade_half]
    movsd [rsp + 64], xmm1
    inc qword [rsp + 48]
    jmp .scale_loop
.scale_done:

    ; M = A * scale
    xor r8d, r8d
.build:
    cmp r8, [rsp + 0]
    jae .build_done
    movsd xmm0, [r12 + r8*8]
    mulsd xmm0, [rsp + 64]
    movsd [rbx + r8*8], xmm0
    inc r8
    jmp .build
.build_done:

    ; P = M^k; U += b_k P; V += (-1)^k b_k P
    mov r12, 1
.pade_loop:
    cmp r12, 14
    jae .pade_done
    mov rdi, [rsp + 8]
    mov rsi, rbx
    mov rdx, [rsp + 16]
    mov rcx, r13
    mov r8, r13
    mov r9, r13
    call matmul_f64
    test eax, eax
    jnz .kernel
    mov rax, [rsp + 8]
    mov rdx, [rsp + 16]
    mov [rsp + 8], rdx
    mov [rsp + 16], rax
    lea rax, [pade_b]
    movsd xmm3, [rax + r12*8]
    mov r9, [rsp + 8]
    mov r10, [rsp + 24]
    mov r11, [rsp + 32]
    xor r8d, r8d
.acc:
    cmp r8, [rsp + 0]
    jae .acc_done
    movsd xmm0, [r9 + r8*8]
    mulsd xmm0, xmm3
    movsd xmm1, [r10 + r8*8]
    addsd xmm1, xmm0
    movsd [r10 + r8*8], xmm1
    movsd xmm1, [r11 + r8*8]
    test r12, 1
    jz .even
    subsd xmm1, xmm0
    jmp .store_v
.even:
    addsd xmm1, xmm0
.store_v:
    movsd [r11 + r8*8], xmm1
    inc r8
    jmp .acc
.acc_done:
    inc r12
    jmp .pade_loop
.pade_done:

    ; LU factor V and solve V*X = U one column at a time.
    mov rdi, [rsp + 32]
    mov rsi, [rsp + 16]
    mov rdx, [rsp + 40]
    mov ecx, r13d
    call lu_f64
    test eax, eax
    jnz .singular
    xor ebp, ebp
.col_loop:
    cmp rbp, r13
    jae .solve_done
    mov r10, [rsp + 24]
    xor r8d, r8d
.copy_col:
    cmp r8, r13
    jae .copy_done
    mov rax, r8
    imul rax, r13
    add rax, rbp
    shl rax, 3
    movsd xmm0, [r10 + rax]
    movsd [rbx + r8*8], xmm0
    inc r8
    jmp .copy_col
.copy_done:
    mov rdi, [rsp + 16]
    mov rsi, [rsp + 40]
    mov rdx, rbx
    mov rcx, [rsp + 8]
    mov r8d, r13d
    call lu_solve_f64
    test eax, eax
    jnz .singular
    mov r9, [rsp + 8]
    mov r10, [rsp + 24]
    xor r8d, r8d
.store_col:
    cmp r8, r13
    jae .store_done
    mov rax, r8
    imul rax, r13
    add rax, rbp
    shl rax, 3
    movsd xmm0, [r9 + r8*8]
    movsd [r10 + rax], xmm0
    inc r8
    jmp .store_col
.store_done:
    inc rbp
    jmp .col_loop
.solve_done:

    ; Repeated squaring.
    mov rcx, [rsp + 48]
.square_loop:
    test rcx, rcx
    jz .square_done
    mov [rsp + 80], rcx
    mov rdi, [rsp + 24]
    mov rsi, rdi
    mov rdx, [rsp + 16]
    mov rcx, r13
    mov r8, r13
    mov r9, r13
    call matmul_f64
    test eax, eax
    jnz .kernel
    mov rax, [rsp + 24]
    mov rdx, [rsp + 16]
    mov [rsp + 24], rdx
    mov [rsp + 16], rax
    mov rcx, [rsp + 80]
    dec rcx
    jmp .square_loop
.square_done:

    mov rdi, r14
    mov rsi, [rsp + 24]
    mov rcx, [rsp + 0]
    rep movsq
    xor eax, eax
    add rsp, 88
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.kernel:
    mov eax, 3
    jmp .out
.singular:
    mov eax, 4
    jmp .out
.overflow:
    mov eax, 5
    jmp .out
.small:
    mov eax, 2
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, 88
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
pade_b:
    dq 64764752532480000.0
    dq 32382376266240000.0
    dq 7771770303897600.0
    dq 1187353796428800.0
    dq 129060195264000.0
    dq 10559470521600.0
    dq 670442572800.0
    dq 33522128640.0
    dq 1323241920.0
    dq 40840800.0
    dq 960960.0
    dq 16380.0
    dq 182.0
    dq 1.0
pade_b0:    dq 64764752532480000.0
pade_one:   dq 1.0
pade_half:  dq 0.5
pade_theta: dq 5.371920351148152
