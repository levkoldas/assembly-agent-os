; winograd_f64.asm - Winograd 2x2 fast matrix multiplication for f64.

format ELF64
use64

include 'winograd_f64.inc'

public winograd_f64_work_bytes
public winograd_f64

section '.text' executable

; winograd_f64_work_bytes(rdi=n) -> RAX bytes or 0.
winograd_f64_work_bytes:
    test rdi, rdi
    jz .bad
    mov rax, rdi
    shr rax, 32
    jnz .bad
    mov rax, rdi
    mul rdi
    test rdx, rdx
    jnz .bad
    mov ecx, 24
    mul rcx
    test rdx, rdx
    jnz .bad
    ret
.bad:
    xor eax, eax
    ret

; Local slots of the public wrapper (frame remains 16-byte call aligned).
W_PUB_N     = 0
W_PUB_BLOCK = 8
W_PUB_WORK  = 16
W_PUB_FRAME = 72

; winograd_f64(rdi=A, rsi=lda, rdx=B, rcx=ldb, r8=C, r9=ldc,
;              stack: n, block, work)
winograd_f64:
    mov r10, [rsp + 8]              ; n
    mov r11, [rsp + 16]             ; block
    mov rax, [rsp + 24]             ; work
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, W_PUB_FRAME
    mov [rsp + W_PUB_N], r10
    mov [rsp + W_PUB_BLOCK], r11
    mov [rsp + W_PUB_WORK], rax
    mov rbx, rdi                    ; A
    mov rbp, rsi                    ; lda
    mov r12, rdx                    ; B
    mov r13, rcx                    ; ldb
    mov r14, r8                     ; C
    mov r15, r9                     ; ldc

    test rbx, rbx
    jz .einval
    test r12, r12
    jz .einval
    test r14, r14
    jz .einval
    mov rax, [rsp + W_PUB_WORK]
    test rax, rax
    jz .enospc
    mov rcx, [rsp + W_PUB_N]
    test rcx, rcx
    jz .einval
    cmp rbp, rcx
    jb .einval
    cmp r13, rcx
    jb .einval
    cmp r15, rcx
    jb .einval

    mov rax, [rsp + W_PUB_BLOCK]
    cmp rax, WIN_F64_BLOCK_MIN
    jb .einval
    cmp rax, WIN_F64_BLOCK_MAX
    ja .einval
    test rax, 1
    jnz .einval

    mov rdi, rcx
    call winograd_f64_work_bytes
    test rax, rax
    jz .enospc

    cmp r14, rbx
    je .einval
    cmp r14, r12
    je .einval
    mov rax, [rsp + W_PUB_WORK]
    cmp rax, rbx
    je .einval
    cmp rax, r12
    je .einval
    cmp rax, r14
    je .einval

    mov rdi, rbx
    mov rsi, rbp
    mov rdx, r12
    mov rcx, r13
    mov r8, r14
    mov r9, r15
    mov rax, [rsp + W_PUB_N]
    mov r10, [rsp + W_PUB_BLOCK]
    mov r11, [rsp + W_PUB_WORK]
    sub rsp, 32
    mov [rsp], rax
    mov [rsp + 8], r10
    mov [rsp + 16], r11
    call wino_rec
    add rsp, 32
    jmp .out
.einval:
    mov eax, WIN_F64_EINVAL
    jmp .out
.enospc:
    mov eax, WIN_F64_ENOSPC
.out:
    add rsp, W_PUB_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Local slots of the recursive kernel. The frame is 16-byte call aligned.
R_S     = 0
R_BLOCK = 8
R_WORK  = 16
R_H     = 24
R_HH8   = 32
R_CHILD = 40
R_X     = 48
R_Y     = 56
R_A11   = 64
R_A12   = 72
R_A21   = 80
R_A22   = 88
R_B11   = 96
R_B12   = 104
R_B21   = 112
R_B22   = 120
R_C11   = 128
R_C12   = 136
R_C21   = 144
R_C22   = 152
R_P1    = 160
R_P2    = 168
R_P3    = 176
R_P4    = 184
R_P5    = 192
R_P6    = 200
R_P7    = 208
R_FRAME = 232

; wino_rec(rdi=A, rsi=lda, rdx=B, rcx=ldb, r8=C, r9=ldc,
;          stack: s, block, work) -> eax 0.
wino_rec:
    mov r10, [rsp + 8]              ; s
    mov r11, [rsp + 16]             ; block
    mov rax, [rsp + 24]             ; work
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, R_FRAME
    mov [rsp + R_S], r10
    mov [rsp + R_BLOCK], r11
    mov [rsp + R_WORK], rax
    mov rbx, rdi                    ; A
    mov rbp, rsi                    ; lda
    mov r12, rdx                    ; B
    mov r13, rcx                    ; ldb
    mov r14, r8                     ; C
    mov r15, r9                     ; ldc

    mov rax, [rsp + R_S]
    test rax, 1
    jnz .leaf
    cmp rax, [rsp + R_BLOCK]
    jbe .leaf

    shr rax, 1
    mov [rsp + R_H], rax            ; h = s/2
    imul rax, rax
    shl rax, 3
    mov [rsp + R_HH8], rax          ; h*h*8

    ; X = work + 7*hh8, Y = work + 8*hh8, child = work + 9*hh8.
    mov rax, [rsp + R_WORK]
    mov rcx, [rsp + R_HH8]
    lea rdx, [rax + rcx*8]
    mov [rsp + R_Y], rdx
    sub rdx, rcx
    mov [rsp + R_X], rdx
    lea rdx, [rax + rcx*8]
    add rdx, rcx
    mov [rsp + R_CHILD], rdx

    ; Seven product destinations P1..P7.
    mov rax, [rsp + R_WORK]
    mov rcx, [rsp + R_HH8]
    mov [rsp + R_P1], rax
    add rax, rcx
    mov [rsp + R_P2], rax
    add rax, rcx
    mov [rsp + R_P3], rax
    add rax, rcx
    mov [rsp + R_P4], rax
    add rax, rcx
    mov [rsp + R_P5], rax
    add rax, rcx
    mov [rsp + R_P6], rax
    add rax, rcx
    mov [rsp + R_P7], rax

    ; Quadrant base pointers.
    mov rcx, [rsp + R_H]
    shl rcx, 3                     ; h*8
    mov [rsp + R_A11], rbx
    lea rax, [rbx + rcx]
    mov [rsp + R_A12], rax
    mov rax, [rsp + R_H]
    imul rax, rbp
    shl rax, 3
    add rax, rbx
    mov [rsp + R_A21], rax
    lea rdx, [rax + rcx]
    mov [rsp + R_A22], rdx

    mov [rsp + R_B11], r12
    lea rax, [r12 + rcx]
    mov [rsp + R_B12], rax
    mov rax, [rsp + R_H]
    imul rax, r13
    shl rax, 3
    add rax, r12
    mov [rsp + R_B21], rax
    lea rdx, [rax + rcx]
    mov [rsp + R_B22], rdx

    mov [rsp + R_C11], r14
    lea rax, [r14 + rcx]
    mov [rsp + R_C12], rax
    mov rax, [rsp + R_H]
    imul rax, r15
    shl rax, 3
    add rax, r14
    mov [rsp + R_C21], rax
    lea rdx, [rax + rcx]
    mov [rsp + R_C22], rdx

    ; P1 = (A12 + A22)(B12 + B22).
    mov rdi, [rsp + R_X]
    mov rsi, [rsp + R_A12]
    mov rdx, rbp
    mov rcx, [rsp + R_A22]
    mov r8, rbp
    mov r9, [rsp + R_H]
    sub rsp, 16
    mov qword [rsp], 1
    call wino_comb
    add rsp, 16
    mov rdi, [rsp + R_Y]
    mov rsi, [rsp + R_B12]
    mov rdx, r13
    mov rcx, [rsp + R_B22]
    mov r8, r13
    mov r9, [rsp + R_H]
    sub rsp, 16
    mov qword [rsp], 1
    call wino_comb
    add rsp, 16
    mov rdi, [rsp + R_X]
    mov rsi, [rsp + R_H]
    mov rdx, [rsp + R_Y]
    mov rcx, [rsp + R_H]
    mov r8, [rsp + R_P1]
    mov r9, [rsp + R_H]
    mov rax, [rsp + R_H]
    mov r10, [rsp + R_BLOCK]
    mov r11, [rsp + R_CHILD]
    sub rsp, 32
    mov [rsp], rax
    mov [rsp + 8], r10
    mov [rsp + 16], r11
    call wino_rec
    add rsp, 32

    ; S = X - A21, T = Y - B21; P3 = S*T.
    mov rdi, [rsp + R_X]
    mov rsi, [rsp + R_A21]
    mov rdx, rbp
    mov rcx, [rsp + R_H]
    call wino_sub_src
    mov rdi, [rsp + R_Y]
    mov rsi, [rsp + R_B21]
    mov rdx, r13
    mov rcx, [rsp + R_H]
    call wino_sub_src
    mov rdi, [rsp + R_X]
    mov rsi, [rsp + R_H]
    mov rdx, [rsp + R_Y]
    mov rcx, [rsp + R_H]
    mov r8, [rsp + R_P3]
    mov r9, [rsp + R_H]
    mov rax, [rsp + R_H]
    mov r10, [rsp + R_BLOCK]
    mov r11, [rsp + R_CHILD]
    sub rsp, 32
    mov [rsp], rax
    mov [rsp + 8], r10
    mov [rsp + 16], r11
    call wino_rec
    add rsp, 32

    ; P4 = (S - A11) B12.
    mov rdi, [rsp + R_X]
    mov rsi, [rsp + R_A11]
    mov rdx, rbp
    mov rcx, [rsp + R_H]
    call wino_sub_src
    mov rdi, [rsp + R_X]
    mov rsi, [rsp + R_H]
    mov rdx, [rsp + R_B12]
    mov rcx, r13
    mov r8, [rsp + R_P4]
    mov r9, [rsp + R_H]
    mov rax, [rsp + R_H]
    mov r10, [rsp + R_BLOCK]
    mov r11, [rsp + R_CHILD]
    sub rsp, 32
    mov [rsp], rax
    mov [rsp + 8], r10
    mov [rsp + 16], r11
    call wino_rec
    add rsp, 32

    ; P6 = A21 (T - B11).
    mov rdi, [rsp + R_Y]
    mov rsi, [rsp + R_B11]
    mov rdx, r13
    mov rcx, [rsp + R_H]
    call wino_sub_src
    mov rdi, [rsp + R_A21]
    mov rsi, rbp
    mov rdx, [rsp + R_Y]
    mov rcx, [rsp + R_H]
    mov r8, [rsp + R_P6]
    mov r9, [rsp + R_H]
    mov rax, [rsp + R_H]
    mov r10, [rsp + R_BLOCK]
    mov r11, [rsp + R_CHILD]
    sub rsp, 32
    mov [rsp], rax
    mov [rsp + 8], r10
    mov [rsp + 16], r11
    call wino_rec
    add rsp, 32

    ; P2 = (A22 - A21)(B22 - B21).
    mov rdi, [rsp + R_X]
    mov rsi, [rsp + R_A22]
    mov rdx, rbp
    mov rcx, [rsp + R_A21]
    mov r8, rbp
    mov r9, [rsp + R_H]
    sub rsp, 16
    mov qword [rsp], 2
    call wino_comb
    add rsp, 16
    mov rdi, [rsp + R_Y]
    mov rsi, [rsp + R_B22]
    mov rdx, r13
    mov rcx, [rsp + R_B21]
    mov r8, r13
    mov r9, [rsp + R_H]
    sub rsp, 16
    mov qword [rsp], 2
    call wino_comb
    add rsp, 16
    mov rdi, [rsp + R_X]
    mov rsi, [rsp + R_H]
    mov rdx, [rsp + R_Y]
    mov rcx, [rsp + R_H]
    mov r8, [rsp + R_P2]
    mov r9, [rsp + R_H]
    mov rax, [rsp + R_H]
    mov r10, [rsp + R_BLOCK]
    mov r11, [rsp + R_CHILD]
    sub rsp, 32
    mov [rsp], rax
    mov [rsp + 8], r10
    mov [rsp + 16], r11
    call wino_rec
    add rsp, 32

    ; P5 = A12 B21.
    mov rdi, [rsp + R_A12]
    mov rsi, rbp
    mov rdx, [rsp + R_B21]
    mov rcx, r13
    mov r8, [rsp + R_P5]
    mov r9, [rsp + R_H]
    mov rax, [rsp + R_H]
    mov r10, [rsp + R_BLOCK]
    mov r11, [rsp + R_CHILD]
    sub rsp, 32
    mov [rsp], rax
    mov [rsp + 8], r10
    mov [rsp + 16], r11
    call wino_rec
    add rsp, 32

    ; P7 = A11 B11.
    mov rdi, [rsp + R_A11]
    mov rsi, rbp
    mov rdx, [rsp + R_B11]
    mov rcx, r13
    mov r8, [rsp + R_P7]
    mov r9, [rsp + R_H]
    mov rax, [rsp + R_H]
    mov r10, [rsp + R_BLOCK]
    mov r11, [rsp + R_CHILD]
    sub rsp, 32
    mov [rsp], rax
    mov [rsp + 8], r10
    mov [rsp + 16], r11
    call wino_rec
    add rsp, 32

    ; U = P3 + P5 in X, W = P1 - U in Y. The 7 result additions.
    mov rdi, [rsp + R_X]
    mov rsi, [rsp + R_H]
    mov rdx, [rsp + R_P3]
    mov rcx, [rsp + R_H]
    call wino_copy
    mov rdi, [rsp + R_X]
    mov rsi, [rsp + R_H]
    mov rdx, [rsp + R_P5]
    mov rcx, [rsp + R_H]
    xor r8d, r8d
    call wino_acc

    mov rdi, [rsp + R_Y]
    mov rsi, [rsp + R_H]
    mov rdx, [rsp + R_P1]
    mov rcx, [rsp + R_H]
    call wino_copy
    mov rdi, [rsp + R_Y]
    mov rsi, [rsp + R_H]
    mov rdx, [rsp + R_X]
    mov rcx, [rsp + R_H]
    mov r8d, 1
    call wino_acc

    ; C11 = P5 + P7.
    mov rdi, [rsp + R_C11]
    mov rsi, r15
    mov rdx, [rsp + R_P5]
    mov rcx, [rsp + R_H]
    call wino_copy
    mov rdi, [rsp + R_C11]
    mov rsi, r15
    mov rdx, [rsp + R_P7]
    mov rcx, [rsp + R_H]
    xor r8d, r8d
    call wino_acc

    ; C12 = U - P4 - P2.
    mov rdi, [rsp + R_C12]
    mov rsi, r15
    mov rdx, [rsp + R_X]
    mov rcx, [rsp + R_H]
    call wino_copy
    mov rdi, [rsp + R_C12]
    mov rsi, r15
    mov rdx, [rsp + R_P4]
    mov rcx, [rsp + R_H]
    mov r8d, 1
    call wino_acc
    mov rdi, [rsp + R_C12]
    mov rsi, r15
    mov rdx, [rsp + R_P2]
    mov rcx, [rsp + R_H]
    mov r8d, 1
    call wino_acc

    ; C21 = W - P6.
    mov rdi, [rsp + R_C21]
    mov rsi, r15
    mov rdx, [rsp + R_Y]
    mov rcx, [rsp + R_H]
    call wino_copy
    mov rdi, [rsp + R_C21]
    mov rsi, r15
    mov rdx, [rsp + R_P6]
    mov rcx, [rsp + R_H]
    mov r8d, 1
    call wino_acc

    ; C22 = W + P2.
    mov rdi, [rsp + R_C22]
    mov rsi, r15
    mov rdx, [rsp + R_Y]
    mov rcx, [rsp + R_H]
    call wino_copy
    mov rdi, [rsp + R_C22]
    mov rsi, r15
    mov rdx, [rsp + R_P2]
    mov rcx, [rsp + R_H]
    xor r8d, r8d
    call wino_acc

    xor eax, eax
    jmp .out

.leaf:
    mov rdi, rbx
    mov rsi, rbp
    mov rdx, r12
    mov rcx, r13
    mov r8, r14
    mov r9, r15
    mov rax, [rsp + R_S]
    sub rsp, 16
    mov [rsp], rax
    call wino_school
    add rsp, 16
    xor eax, eax
.out:
    add rsp, R_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; wino_school(rdi=A, rsi=lda, rdx=B, rcx=ldb, r8=C, r9=ldc,
;             stack: s) - ascending-l dense square schoolbook product.
wino_school:
    mov r10, [rsp + 8]              ; s
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi                    ; A
    mov r13, rsi                    ; lda
    mov r14, rdx                    ; B
    mov r15, rcx                    ; ldb
    mov rbx, r8                     ; C
    mov rbp, r9                     ; ldc
    xor r11d, r11d                  ; i
.row:
    cmp r11, r10
    jae .done
    mov rax, r11
    imul rax, r13
    lea r8, [r12 + rax*8]           ; A row
    mov rax, r11
    imul rax, rbp
    lea r9, [rbx + rax*8]           ; C row
    xor esi, esi                    ; j
.col:
    cmp rsi, r10
    jae .next_row
    xorps xmm0, xmm0
    lea rdx, [r14 + rsi*8]          ; B[0][j]
    mov rdi, r8                     ; A[i][l]
    mov rcx, r10                    ; l count
.sum:
    movsd xmm1, [rdi]
    mulsd xmm1, [rdx]
    addsd xmm0, xmm1
    add rdi, 8
    lea rdx, [rdx + r15*8]
    dec rcx
    jnz .sum
    movsd [r9 + rsi*8], xmm0
    inc rsi
    jmp .col
.next_row:
    inc r11
    jmp .row
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; wino_comb(rdi=dst, rsi=s1, rdx=ld1, rcx=s2, r8=ld2, r9=h,
;           stack: mode) - contiguous h*h dst:
;   1: dst = s1 + s2; 2: dst = s1 - s2.
wino_comb:
    mov r10, [rsp + 8]              ; mode
    mov r11, r9                     ; rows
.row:
    test r11, r11
    jz .done
    mov rax, r9                     ; cols
.col:
    movsd xmm0, [rsi]
    movsd xmm1, [rcx]
    cmp r10d, 1
    je .add
    subsd xmm0, xmm1
    jmp .store
.add:
    addsd xmm0, xmm1
.store:
    movsd [rdi], xmm0
    add rsi, 8
    add rcx, 8
    add rdi, 8
    dec rax
    jnz .col
    mov rax, rdx
    sub rax, r9
    lea rsi, [rsi + rax*8]
    mov rax, r8
    sub rax, r9
    lea rcx, [rcx + rax*8]
    dec r11
    jnz .row
.done:
    ret

; wino_sub_src(rdi=dst contiguous h*h, rsi=src, rdx=ld, rcx=h)
;   dst = dst - src.
wino_sub_src:
    mov r8, rcx                     ; rows
.row:
    mov r9, rcx                     ; cols
.col:
    movsd xmm0, [rdi]
    subsd xmm0, [rsi]
    movsd [rdi], xmm0
    add rdi, 8
    add rsi, 8
    dec r9
    jnz .col
    mov rax, rdx
    sub rax, rcx
    lea rsi, [rsi + rax*8]
    dec r8
    jnz .row
    ret

; wino_copy(rdi=dst, rsi=ldc, rdx=src contiguous h*h, rcx=h)
;   dst = src.
wino_copy:
    mov r8, rcx                     ; rows
.row:
    mov r9, rcx                     ; cols
.col:
    mov rax, [rdx]
    mov [rdi], rax
    add rdx, 8
    add rdi, 8
    dec r9
    jnz .col
    mov rax, rsi
    sub rax, rcx
    lea rdi, [rdi + rax*8]
    dec r8
    jnz .row
    ret

; wino_acc(rdi=dst, rsi=ldc, rdx=src contiguous h*h, rcx=h, r8=sign)
;   dst = dst + src if sign=0, dst - src if sign=1.
wino_acc:
    mov r9, rcx                     ; rows
.row:
    mov r10, rcx                    ; cols
.col:
    movsd xmm0, [rdi]
    movsd xmm1, [rdx]
    test r8, r8
    jnz .sub
    addsd xmm0, xmm1
    jmp .store
.sub:
    subsd xmm0, xmm1
.store:
    movsd [rdi], xmm0
    add rdi, 8
    add rdx, 8
    dec r10
    jnz .col
    mov rax, rsi
    sub rax, rcx
    lea rdi, [rdi + rax*8]
    dec r9
    jnz .row
    ret
