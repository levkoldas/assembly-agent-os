; lu_f32.asm - partial-pivoting LU factorization and solve.

format ELF64
use64

include 'lu_f32.inc'

public lu_f32
public lu_solve_f32
public lu_inverse_f32
public lu_det_f32

section '.text' executable

lu_f32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    cmp rdi, rsi
    je .bad
    test ecx, ecx
    jz .bad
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

    ; Copy A into LU.
    mov rdi, rbp
    mov rsi, rbx
    mov ecx, r13d
    imul ecx, r13d
    rep movsd

    xor r14d, r14d                  ; k
.step:
    cmp r14d, r13d
    jae .ok
    ; Pivot search on column k.
    mov r11d, r14d                  ; pivot row
    xorps xmm1, xmm1                ; max abs
    mov r15d, r14d                  ; r
.pivot_scan:
    cmp r15d, r13d
    jae .pivot_found
    mov eax, r15d
    imul rax, r13
    add rax, r14
    movss xmm0, [rbp + rax*4]
    andps xmm0, [lu_abs_mask]
    ucomiss xmm0, xmm1
    jbe .pivot_next
    movaps xmm1, xmm0
    mov r11d, r15d
.pivot_next:
    inc r15d
    jmp .pivot_scan
.pivot_found:
    xorps xmm0, xmm0
    ucomiss xmm1, xmm0
    je .bad_pop
    mov [r12 + r14*4], r11d
    cmp r11d, r14d
    je .swapped
    ; Swap rows k and pivot.
    mov eax, r14d
    imul rax, r13
    lea r9, [rbp + rax*4]
    mov eax, r11d
    imul rax, r13
    lea r10, [rbp + rax*4]
    xor r8d, r8d
.swap:
    cmp r8d, r13d
    jae .swapped
    movss xmm0, [r9 + r8*4]
    movss xmm1, [r10 + r8*4]
    movss [r9 + r8*4], xmm1
    movss [r10 + r8*4], xmm0
    inc r8d
    jmp .swap
.swapped:
    mov eax, r14d
    imul rax, r13
    lea r9, [rbp + rax*4]           ; row k
    add rax, r14
    movss xmm2, [rbp + rax*4]       ; pivot
    lea r15d, [r14d + 1]            ; i
.eliminate:
    cmp r15d, r13d
    jae .next_step
    mov eax, r15d
    imul rax, r13
    lea r10, [rbp + rax*4]          ; row i
    add rax, r14
    movss xmm0, [rbp + rax*4]
    divss xmm0, xmm2
    movss [rbp + rax*4], xmm0       ; L(i,k)
    lea r8d, [r14d + 1]             ; j
.inner:
    cmp r8d, r13d
    jae .next_row
    movss xmm1, [r9 + r8*4]
    mulss xmm1, xmm0
    movss xmm3, [r10 + r8*4]
    subss xmm3, xmm1
    movss [r10 + r8*4], xmm3
    inc r8d
    jmp .inner
.next_row:
    inc r15d
    jmp .eliminate
.next_step:
    inc r14d
    jmp .step
.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, 1
    jmp .out
.bad:
    mov eax, 1
    ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; lu_solve_f32(rdi=lu, rsi=piv, rdx=b, rcx=x, r8d=n)
lu_solve_f32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    test rcx, rcx
    jz .bad
    cmp rdx, rcx
    je .bad
    test r8d, r8d
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi                    ; lu
    mov rbp, rsi                    ; piv
    mov r12, rdx                    ; b
    mov r13, rcx                    ; x
    mov r14d, r8d                   ; n

    ; Copy b to x and apply row swaps.
    xor ecx, ecx
.copy:
    cmp ecx, r14d
    jae .swap_rows
    mov eax, [r12 + rcx*4]
    mov [r13 + rcx*4], eax
    inc ecx
    jmp .copy
.swap_rows:
    xor r15d, r15d
.swap_loop:
    cmp r15d, r14d
    jae .forward_start
    mov eax, [rbp + r15*4]
    cmp eax, r15d
    je .swap_next
    mov ecx, [r13 + r15*4]
    mov edx, [r13 + rax*4]
    mov [r13 + r15*4], edx
    mov [r13 + rax*4], ecx
.swap_next:
    inc r15d
    jmp .swap_loop

.forward_start:
    xor r15d, r15d                  ; i
.forward:
    cmp r15d, r14d
    jae .back_start
    movss xmm0, [r13 + r15*4]
    xor ecx, ecx                    ; k
.fsum:
    cmp ecx, r15d
    jae .fstore
    mov eax, r15d
    imul rax, r14
    add rax, rcx
    movss xmm1, [rbx + rax*4]
    mulss xmm1, [r13 + rcx*4]
    subss xmm0, xmm1
    inc ecx
    jmp .fsum
.fstore:
    movss [r13 + r15*4], xmm0
    inc r15d
    jmp .forward

.back_start:
    mov r15d, r14d
    dec r15d
.back:
    test r15d, r15d
    js .ok
    movss xmm0, [r13 + r15*4]
    lea ecx, [r15d + 1]
.bsum:
    cmp ecx, r14d
    jae .bdiv
    mov eax, r15d
    imul rax, r14
    add rax, rcx
    movss xmm1, [rbx + rax*4]
    mulss xmm1, [r13 + rcx*4]
    subss xmm0, xmm1
    inc ecx
    jmp .bsum
.bdiv:
    mov eax, r15d
    imul rax, r14
    add rax, r15
    movss xmm1, [rbx + rax*4]
    ucomiss xmm1, [lu_zero]
    je .bad_pop
    divss xmm0, xmm1
    movss [r13 + r15*4], xmm0
    dec r15d
    jmp .back
.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, 1
    jmp .out
.bad:
    mov eax, 1
    ret
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; lu_inverse_f32(rdi=lu, rsi=piv, rdx=inv, rcx=work2n, r8d=n)
lu_inverse_f32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    test rcx, rcx
    jz .bad
    test r8d, r8d
    jz .bad
    cmp rdi, rdx
    je .bad
    cmp rdi, rcx
    je .bad
    cmp rdx, rcx
    je .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov rbx, rdi                    ; lu
    mov rbp, rsi                    ; piv
    mov r12, rdx                    ; inv
    mov r13, rcx                    ; work b
    mov r15d, r8d                   ; n
    mov eax, r15d
    imul rax, 4
    lea r14, [r13 + rax]            ; work x
    mov qword [rsp], 0              ; column j

.column:
    mov r8, [rsp]
    cmp r8, r15
    jae .ok
    ; work_b = e_j
    mov rdi, r13
    xor eax, eax
    mov rcx, r15
    rep stosd
    mov r8, [rsp]
    mov dword [r13 + r8*4], 0x3F800000
    mov rdi, rbx
    mov rsi, rbp
    mov rdx, r13
    mov rcx, r14
    mov r8d, r15d
    call lu_solve_f32
    test eax, eax
    jnz .bad_pop

    ; Copy the solution into column j of inv.
    xor ecx, ecx
.copy_col:
    cmp ecx, r15d
    jae .next_col
    mov eax, ecx
    imul rax, r15
    mov rdx, [rsp]
    add rax, rdx
    mov edx, [r14 + rcx*4]
    mov [r12 + rax*4], edx
    inc ecx
    jmp .copy_col
.next_col:
    inc qword [rsp]
    jmp .column

.ok:
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, 1
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

; lu_det_f32(rdi=lu, rsi=piv, rdx=out, ecx=n)
lu_det_f32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    test ecx, ecx
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13d, ecx
    mov eax, 0x3F800000
    movd xmm0, eax                 ; determinant = 1.0
    xor ecx, ecx
.loop:
    cmp ecx, r13d
    jae .store
    mov eax, ecx
    imul rax, r13
    add rax, rcx
    mulss xmm0, [rbx + rax*4]
    mov eax, [rbp + rcx*4]
    cmp eax, ecx
    je .next
    mov eax, 0x80000000
    movd xmm1, eax
    xorps xmm0, xmm1
.next:
    inc ecx
    jmp .loop
.store:
    movss [r12], xmm0
    xor eax, eax
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

section '.rodata' align 16
lu_abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF
lu_zero: dd 0.0
