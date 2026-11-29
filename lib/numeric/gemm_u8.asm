; gemm_u8.asm - unsigned-byte matrix products and affine dequantization.

format ELF64
use64

include 'gemm_u8.inc'

public gemm_u8_i32
public gemm_u8_affine_f32

section '.text' executable

; eax=0/1.  rdi=a, rsi=b, rdx=c, ecx=m, r8d=n, r9d=k.
gemm_u8_i32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13d, ecx
    mov r14d, r8d
    mov r15d, r9d
    test rbx, rbx
    jz .bad
    test rbp, rbp
    jz .bad
    test r12, r12
    jz .bad
    test r13d, r13d
    jz .bad
    test r14d, r14d
    jz .bad
    test r15d, r15d
    jz .bad
    cmp r15d, GEM_U8_KMAX
    ja .ek
    xor r8d, r8d                   ; i
.row:
    cmp r8d, r13d
    jae .ok
    mov eax, r8d
    imul rax, r15
    add rax, rbx
    mov rdi, rax                   ; row A
    xor r9d, r9d                   ; j
.col:
    cmp r9d, r14d
    jae .next_row
    xor r11d, r11d                 ; accumulator
    xor r10d, r10d                 ; t
.dot:
    cmp r10d, r15d
    jae .store
    movzx edx, byte [rdi + r10]
    mov eax, r10d
    imul rax, r14
    add rax, r9
    movzx ecx, byte [rbp + rax]
    imul edx, ecx
    add r11d, edx
    inc r10d
    jmp .dot
.store:
    mov eax, r8d
    imul rax, r14
    add rax, r9
    mov [r12 + rax*4], r11d
    inc r9d
    jmp .col
.next_row:
    inc r8d
    jmp .row
.ok:
    xor eax, eax
    jmp .out
.ek:
    mov eax, GEM_U8_EK
    jmp .out
.bad:
    mov eax, GEM_U8_EINVAL
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; eax=0/1.  rdi=affine context.
gemm_u8_affine_f32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 72
    mov rbx, rdi
    test rbx, rbx
    jz .bad
    mov rbp, [rbx + GEM_U8_A]
    mov r12, [rbx + GEM_U8_B]
    mov r13, [rbx + GEM_U8_C]
    test rbp, rbp
    jz .bad
    test r12, r12
    jz .bad
    test r13, r13
    jz .bad
    mov rax, [rbx + GEM_U8_ZA]
    mov [rsp + 8], rax
    mov rax, [rbx + GEM_U8_ZB]
    mov [rsp + 16], rax
    mov rax, [rbx + GEM_U8_SA]
    mov [rsp + 24], rax
    mov rax, [rbx + GEM_U8_SB]
    mov [rsp + 32], rax
    mov rax, [rbx + GEM_U8_ROWSUM]
    mov [rsp + 40], rax
    mov rax, [rbx + GEM_U8_COLSUM]
    mov [rsp + 48], rax
    cmp qword [rsp + 8], 0
    je .bad
    cmp qword [rsp + 16], 0
    je .bad
    cmp qword [rsp + 24], 0
    je .bad
    cmp qword [rsp + 32], 0
    je .bad
    cmp qword [rsp + 40], 0
    je .bad
    cmp qword [rsp + 48], 0
    je .bad
    mov r14d, [rbx + GEM_U8_M]
    mov r15d, [rbx + GEM_U8_N]
    mov eax, [rbx + GEM_U8_K]
    mov [rsp + 0], eax
    test r14d, r14d
    jz .bad
    test r15d, r15d
    jz .bad
    test eax, eax
    jz .bad
    cmp eax, GEM_U8_KMAX
    ja .ek
    ; Row sums of A.
    xor r8d, r8d
.rs_row:
    cmp r8d, r14d
    jae .rs_done
    mov eax, r8d
    mov ecx, [rsp + 0]
    imul rax, rcx
    add rax, rbp
    mov rdi, rax
    xor r11d, r11d
    xor r10d, r10d
.rs_loop:
    cmp r10d, [rsp + 0]
    jae .rs_store
    movzx eax, byte [rdi + r10]
    add r11d, eax
    inc r10d
    jmp .rs_loop
.rs_store:
    mov rax, [rsp + 40]
    mov [rax + r8*4], r11d
    inc r8d
    jmp .rs_row
.rs_done:
    ; Column sums of B.
    xor r8d, r8d
.cs_col:
    cmp r8d, r15d
    jae .cs_done
    xor r11d, r11d
    xor r10d, r10d
.cs_loop:
    cmp r10d, [rsp + 0]
    jae .cs_store
    mov eax, r10d
    imul rax, r15
    add rax, r8
    movzx eax, byte [r12 + rax]
    add r11d, eax
    inc r10d
    jmp .cs_loop
.cs_store:
    mov rax, [rsp + 48]
    mov [rax + r8*4], r11d
    inc r8d
    jmp .cs_col
.cs_done:
    ; Centered affine output.
    xor r8d, r8d                   ; i
.out_row:
    cmp r8d, r14d
    jae .ok
    mov eax, r8d
    mov ecx, [rsp + 0]
    imul rax, rcx
    add rax, rbp
    mov [rsp + 56], rax            ; row A pointer
    xor r9d, r9d                   ; j
.out_col:
    cmp r9d, r15d
    jae .out_next_row
    xor r11d, r11d                 ; raw accumulator
    xor r10d, r10d
.dot:
    cmp r10d, [rsp + 0]
    jae .dot_done
    mov rax, [rsp + 56]
    movzx edx, byte [rax + r10]
    mov eax, r10d
    imul rax, r15
    add rax, r9
    movzx ecx, byte [r12 + rax]
    imul edx, ecx
    add r11d, edx
    inc r10d
    jmp .dot
.dot_done:
    ; centered = raw - za*colsum - zb*rowsum + k*za*zb
    movsxd rax, r11d
    mov rdx, [rsp + 8]
    movsxd rcx, dword [rdx + r8*4]
    mov rdx, [rsp + 48]
    movsxd rdx, dword [rdx + r9*4]
    imul rcx, rdx
    sub rax, rcx
    mov rdx, [rsp + 16]
    movsxd rcx, dword [rdx + r9*4]
    mov rdx, [rsp + 40]
    movsxd rdx, dword [rdx + r8*4]
    imul rcx, rdx
    sub rax, rcx
    mov rdx, [rsp + 8]
    movsxd rcx, dword [rdx + r8*4]
    mov rdx, [rsp + 16]
    movsxd rdx, dword [rdx + r9*4]
    imul rcx, rdx
    mov edx, [rsp + 0]
    movsxd rdx, edx
    imul rcx, rdx
    add rax, rcx
    cvtsi2ss xmm0, rax
    mov rdx, [rsp + 24]
    movss xmm1, [rdx + r8*4]
    mulss xmm0, xmm1
    mov rdx, [rsp + 32]
    movss xmm1, [rdx + r9*4]
    mulss xmm0, xmm1
    mov eax, r8d
    imul rax, r15
    add rax, r9
    movss [r13 + rax*4], xmm0
    inc r9d
    jmp .out_col
.out_next_row:
    inc r8d
    jmp .out_row
.ok:
    xor eax, eax
    jmp .out
.ek:
    mov eax, GEM_U8_EK
    jmp .out
.bad:
    mov eax, GEM_U8_EINVAL
.out:
    add rsp, 72
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
