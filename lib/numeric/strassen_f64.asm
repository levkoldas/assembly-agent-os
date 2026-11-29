include 'strassen_f64.inc'

format ELF64
use64

section '.text' executable

public strassen_f64
public strassen_f64_work_bytes

; ---------------------------------------------------------------------------
; unsigned long strassen_f64_work_bytes(long n)
;
; W(n) = 0 for n <= 16 or odd n, else 72*h*h + W(h) with h = n/2.
; ---------------------------------------------------------------------------
strassen_f64_work_bytes:
    xor r10d, r10d
.loop:
    cmp rdi, STRASSE_F64_BASE
    jbe .done
    test dil, 1
    jnz .done
    shr rdi, 1                      ; h
    mov rax, rdi
    mul rdi                         ; h*h
    test rdx, rdx
    jnz .overflow
    mov r8, rax
    mov rax, 72
    mul r8
    test rdx, rdx
    jnz .overflow
    add r10, rax
    jc .overflow
    jmp .loop
.done:
    mov rax, r10
    ret
.overflow:
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
; Block helpers. All blocks are h x h.
;
;   strassen_f64_add/sub(rdi=dst, rsi=dst_stride_elems,
;                        rdx=s1, rcx=s1_stride_elems,
;                        r8 =s2, r9 =s2_stride_elems, stack: h)
;
; Only caller-saved registers are touched.
; ---------------------------------------------------------------------------
strassen_f64_add:
    mov rax, [rsp + 8]              ; h
    shl rsi, 3
    shl rcx, 3
    shl r9, 3
    xor r10d, r10d                  ; row
.rows:
    cmp r10, rax
    jae .done
    xor r11d, r11d                  ; col
.cols:
    cmp r11, rax
    jae .next_row
    movsd xmm0, [rdx + r11*8]
    addsd xmm0, [r8 + r11*8]
    movsd [rdi + r11*8], xmm0
    inc r11
    jmp .cols
.next_row:
    add rdi, rsi
    add rdx, rcx
    add r8, r9
    inc r10
    jmp .rows
.done:
    ret

strassen_f64_sub:
    mov rax, [rsp + 8]              ; h
    shl rsi, 3
    shl rcx, 3
    shl r9, 3
    xor r10d, r10d
.rows:
    cmp r10, rax
    jae .done
    xor r11d, r11d
.cols:
    cmp r11, rax
    jae .next_row
    movsd xmm0, [rdx + r11*8]
    subsd xmm0, [r8 + r11*8]
    movsd [rdi + r11*8], xmm0
    inc r11
    jmp .cols
.next_row:
    add rdi, rsi
    add rdx, rcx
    add r8, r9
    inc r10
    jmp .rows
.done:
    ret

; ---------------------------------------------------------------------------
; Schoolbook base case.
;
;   strassen_f64_school(rdi=a, rsi=lda, rdx=b, rcx=ldb, r8=c, r9=ldc,
;                       stack: n)
;
; c[i][j] = sum over l of a[i][l]*b[l][j] in ascending l order.
; ---------------------------------------------------------------------------
strassen_f64_school:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    mov r12, rdi                    ; a
    mov r13, rdx                    ; b
    mov r14, r8                     ; c
    mov rbx, [rbp + 16]             ; n
    mov rax, rsi
    shl rax, 3
    mov [rbp - 48], rax             ; a stride bytes
    mov rax, rcx
    shl rax, 3
    mov [rbp - 56], rax             ; b stride bytes
    mov rax, r9
    shl rax, 3
    mov [rbp - 64], rax             ; c stride bytes
    xor r8d, r8d                    ; i
.row:
    cmp r8, rbx
    jae .done
    mov rax, r8
    imul rax, [rbp - 64]
    lea r11, [r14 + rax]            ; c row
    xor r10d, r10d
.zero:
    cmp r10, rbx
    jae .zero_done
    mov qword [r11 + r10*8], 0
    inc r10
    jmp .zero
.zero_done:
    mov rax, r8
    imul rax, [rbp - 48]
    lea rdi, [r12 + rax]            ; a row
    xor r9d, r9d                    ; l
.l_loop:
    cmp r9, rbx
    jae .next_row
    movsd xmm0, [rdi + r9*8]
    mov rax, r9
    imul rax, [rbp - 56]
    lea rsi, [r13 + rax]            ; b row
    xor r10d, r10d
.j_loop:
    cmp r10, rbx
    jae .next_l
    movsd xmm1, [rsi + r10*8]
    mulsd xmm1, xmm0
    addsd xmm1, [r11 + r10*8]
    movsd [r11 + r10*8], xmm1
    inc r10
    jmp .j_loop
.next_l:
    inc r9
    jmp .l_loop
.next_row:
    inc r8
    jmp .row
.done:
    xor eax, eax
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; ---------------------------------------------------------------------------
; Frame slots for the recursive core. rbp is the frame pointer and the
; incoming stack arguments stay at [rbp+16], [rbp+24], [rbp+32].
; ---------------------------------------------------------------------------
L_LDA    = -48
L_LDB    = -56
L_LDC    = -64
L_LDAB   = -72
L_LDBB   = -80
L_LDCB   = -88
L_H      = -96
L_HB     = -104
L_WORK   = -112
L_CDEPTH = -120
L_A11    = -136
L_A12    = -144
L_A21    = -152
L_A22    = -160
L_B11    = -168
L_B12    = -176
L_B21    = -184
L_B22    = -192
L_C11    = -200
L_C12    = -208
L_C21    = -216
L_C22    = -224
L_T0     = -232
L_T1     = -240
L_T2     = -248
L_T3     = -256
L_T4     = -264
L_T5     = -272
L_T6     = -280
L_X      = -288
L_Y      = -296
L_CHILD  = -304

; One Strassen product: dest = aop*bop with depth-1 and the child arena.
macro SCALL aop, alda, bop, bldb, cptr, cldc
{
    mov rdi, aop
    mov rsi, alda
    mov rdx, bop
    mov rcx, bldb
    mov r8, cptr
    mov r9, cldc
    sub rsp, 24
    mov rax, [rbp + L_H]
    mov [rsp + 0], rax
    mov rax, [rbp + L_CDEPTH]
    mov [rsp + 8], rax
    mov rax, [rbp + L_CHILD]
    mov [rsp + 16], rax
    call strassen_f64_rec
    add rsp, 24
}

macro BADD dst, dstr, s1, s1s, s2, s2s
{
    mov rdi, dst
    mov rsi, dstr
    mov rdx, s1
    mov rcx, s1s
    mov r8, s2
    mov r9, s2s
    push qword [rbp + L_H]
    call strassen_f64_add
    add rsp, 8
}

macro BSUB dst, dstr, s1, s1s, s2, s2s
{
    mov rdi, dst
    mov rsi, dstr
    mov rdx, s1
    mov rcx, s1s
    mov r8, s2
    mov r9, s2s
    push qword [rbp + L_H]
    call strassen_f64_sub
    add rsp, 8
}

; ---------------------------------------------------------------------------
; Recursive core, same argument layout as the public entry.
; ---------------------------------------------------------------------------
strassen_f64_rec:
    mov rax, [rsp + 8]              ; n
    cmp rax, STRASSE_F64_BASE
    jbe .base
    test al, 1
    jnz .base
    mov rax, [rsp + 16]             ; depth
    test rax, rax
    jle .base
    mov rax, [rsp + 24]             ; work
    test rax, rax
    jz .ework
    jmp .recurse
.base:
    jmp strassen_f64_school
.ework:
    mov eax, STRASSE_F64_EWORK
    ret

.recurse:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 272
    mov r12, rdi                    ; a
    mov r13, rdx                    ; b
    mov r14, r8                     ; c
    mov rbx, [rbp + 16]             ; n
    mov r15, [rbp + 24]             ; depth
    mov [rbp + L_LDA], rsi
    mov [rbp + L_LDB], rcx
    mov [rbp + L_LDC], r9
    mov rax, [rbp + 32]
    mov [rbp + L_WORK], rax         ; work
    mov rax, r15
    dec rax
    mov [rbp + L_CDEPTH], rax
    ; byte strides
    mov rax, [rbp + L_LDA]
    shl rax, 3
    mov [rbp + L_LDAB], rax
    mov rax, [rbp + L_LDB]
    shl rax, 3
    mov [rbp + L_LDBB], rax
    mov rax, [rbp + L_LDC]
    shl rax, 3
    mov [rbp + L_LDCB], rax
    ; h and its byte stride
    mov rax, rbx
    shr rax, 1
    mov [rbp + L_H], rax
    shl rax, 3
    mov [rbp + L_HB], rax
    ; submatrix pointers
    mov rcx, [rbp + L_HB]
    mov [rbp + L_A11], r12
    lea rdx, [r12 + rcx]
    mov [rbp + L_A12], rdx
    mov rax, [rbp + L_LDAB]
    imul rax, [rbp + L_H]
    lea rdx, [r12 + rax]
    mov [rbp + L_A21], rdx
    add rdx, rcx
    mov [rbp + L_A22], rdx
    mov [rbp + L_B11], r13
    lea rdx, [r13 + rcx]
    mov [rbp + L_B12], rdx
    mov rax, [rbp + L_LDBB]
    imul rax, [rbp + L_H]
    lea rdx, [r13 + rax]
    mov [rbp + L_B21], rdx
    add rdx, rcx
    mov [rbp + L_B22], rdx
    mov [rbp + L_C11], r14
    lea rdx, [r14 + rcx]
    mov [rbp + L_C12], rdx
    mov rax, [rbp + L_LDCB]
    imul rax, [rbp + L_H]
    lea rdx, [r14 + rax]
    mov [rbp + L_C21], rdx
    add rdx, rcx
    mov [rbp + L_C22], rdx
    ; arena: T0..T6 products, X,Y operands, then the child arena
    mov rax, [rbp + L_H]
    imul rax, [rbp + L_HB]          ; h*h*8 bytes
    mov rcx, [rbp + L_WORK]
    mov [rbp + L_T0], rcx
    add rcx, rax
    mov [rbp + L_T1], rcx
    add rcx, rax
    mov [rbp + L_T2], rcx
    add rcx, rax
    mov [rbp + L_T3], rcx
    add rcx, rax
    mov [rbp + L_T4], rcx
    add rcx, rax
    mov [rbp + L_T5], rcx
    add rcx, rax
    mov [rbp + L_T6], rcx
    add rcx, rax
    mov [rbp + L_X], rcx
    add rcx, rax
    mov [rbp + L_Y], rcx
    add rcx, rax
    mov [rbp + L_CHILD], rcx

    ; M1 = (A11+A22)(B11+B22) -> T0
    BADD [rbp + L_X], [rbp + L_H], [rbp + L_A11], [rbp + L_LDA], [rbp + L_A22], [rbp + L_LDA]
    BADD [rbp + L_Y], [rbp + L_H], [rbp + L_B11], [rbp + L_LDB], [rbp + L_B22], [rbp + L_LDB]
    SCALL [rbp + L_X], [rbp + L_H], [rbp + L_Y], [rbp + L_H], [rbp + L_T0], [rbp + L_H]

    ; M2 = (A21+A22) B11 -> T1
    BADD [rbp + L_X], [rbp + L_H], [rbp + L_A21], [rbp + L_LDA], [rbp + L_A22], [rbp + L_LDA]
    SCALL [rbp + L_X], [rbp + L_H], [rbp + L_B11], [rbp + L_LDB], [rbp + L_T1], [rbp + L_H]

    ; M3 = A11 (B12-B22) -> T2
    BSUB [rbp + L_Y], [rbp + L_H], [rbp + L_B12], [rbp + L_LDB], [rbp + L_B22], [rbp + L_LDB]
    SCALL [rbp + L_A11], [rbp + L_LDA], [rbp + L_Y], [rbp + L_H], [rbp + L_T2], [rbp + L_H]

    ; M4 = A22 (B21-B11) -> T3
    BSUB [rbp + L_Y], [rbp + L_H], [rbp + L_B21], [rbp + L_LDB], [rbp + L_B11], [rbp + L_LDB]
    SCALL [rbp + L_A22], [rbp + L_LDA], [rbp + L_Y], [rbp + L_H], [rbp + L_T3], [rbp + L_H]

    ; M5 = (A11+A12) B22 -> T4
    BADD [rbp + L_X], [rbp + L_H], [rbp + L_A11], [rbp + L_LDA], [rbp + L_A12], [rbp + L_LDA]
    SCALL [rbp + L_X], [rbp + L_H], [rbp + L_B22], [rbp + L_LDB], [rbp + L_T4], [rbp + L_H]

    ; M6 = (A21-A11)(B11+B12) -> T5
    BSUB [rbp + L_X], [rbp + L_H], [rbp + L_A21], [rbp + L_LDA], [rbp + L_A11], [rbp + L_LDA]
    BADD [rbp + L_Y], [rbp + L_H], [rbp + L_B11], [rbp + L_LDB], [rbp + L_B12], [rbp + L_LDB]
    SCALL [rbp + L_X], [rbp + L_H], [rbp + L_Y], [rbp + L_H], [rbp + L_T5], [rbp + L_H]

    ; M7 = (A12-A22)(B21+B22) -> T6
    BSUB [rbp + L_X], [rbp + L_H], [rbp + L_A12], [rbp + L_LDA], [rbp + L_A22], [rbp + L_LDA]
    BADD [rbp + L_Y], [rbp + L_H], [rbp + L_B21], [rbp + L_LDB], [rbp + L_B22], [rbp + L_LDB]
    SCALL [rbp + L_X], [rbp + L_H], [rbp + L_Y], [rbp + L_H], [rbp + L_T6], [rbp + L_H]

    ; C11 = M1 + M4 - M5 + M7
    mov rdi, [rbp + L_C11]
    mov rsi, [rbp + L_T0]
    mov rdx, [rbp + L_T3]
    mov rcx, [rbp + L_T4]
    mov r8,  [rbp + L_T6]
    mov r9,  [rbp + L_LDCB]
    mov r11, [rbp + L_HB]
    xor ebx, ebx
.c11_rows:
    cmp rbx, [rbp + L_H]
    jae .c11_done
    xor r10d, r10d
.c11_cols:
    cmp r10, [rbp + L_H]
    jae .c11_next
    movsd xmm0, [rsi + r10*8]
    addsd xmm0, [rdx + r10*8]
    subsd xmm0, [rcx + r10*8]
    addsd xmm0, [r8 + r10*8]
    movsd [rdi + r10*8], xmm0
    inc r10
    jmp .c11_cols
.c11_next:
    add rdi, r9
    add rsi, r11
    add rdx, r11
    add rcx, r11
    add r8, r11
    inc rbx
    jmp .c11_rows
.c11_done:

    ; C12 = M3 + M5
    mov rdi, [rbp + L_C12]
    mov rsi, [rbp + L_T2]
    mov rdx, [rbp + L_T4]
    mov r9,  [rbp + L_LDCB]
    mov r11, [rbp + L_HB]
    xor ebx, ebx
.c12_rows:
    cmp rbx, [rbp + L_H]
    jae .c12_done
    xor r10d, r10d
.c12_cols:
    cmp r10, [rbp + L_H]
    jae .c12_next
    movsd xmm0, [rsi + r10*8]
    addsd xmm0, [rdx + r10*8]
    movsd [rdi + r10*8], xmm0
    inc r10
    jmp .c12_cols
.c12_next:
    add rdi, r9
    add rsi, r11
    add rdx, r11
    inc rbx
    jmp .c12_rows
.c12_done:

    ; C21 = M2 + M4
    mov rdi, [rbp + L_C21]
    mov rsi, [rbp + L_T1]
    mov rdx, [rbp + L_T3]
    mov r9,  [rbp + L_LDCB]
    mov r11, [rbp + L_HB]
    xor ebx, ebx
.c21_rows:
    cmp rbx, [rbp + L_H]
    jae .c21_done
    xor r10d, r10d
.c21_cols:
    cmp r10, [rbp + L_H]
    jae .c21_next
    movsd xmm0, [rsi + r10*8]
    addsd xmm0, [rdx + r10*8]
    movsd [rdi + r10*8], xmm0
    inc r10
    jmp .c21_cols
.c21_next:
    add rdi, r9
    add rsi, r11
    add rdx, r11
    inc rbx
    jmp .c21_rows
.c21_done:

    ; C22 = M1 - M2 + M3 + M6
    mov rdi, [rbp + L_C22]
    mov rsi, [rbp + L_T0]
    mov rdx, [rbp + L_T1]
    mov rcx, [rbp + L_T2]
    mov r8,  [rbp + L_T5]
    mov r9,  [rbp + L_LDCB]
    mov r11, [rbp + L_HB]
    xor ebx, ebx
.c22_rows:
    cmp rbx, [rbp + L_H]
    jae .c22_done
    xor r10d, r10d
.c22_cols:
    cmp r10, [rbp + L_H]
    jae .c22_next
    movsd xmm0, [rsi + r10*8]
    subsd xmm0, [rdx + r10*8]
    addsd xmm0, [rcx + r10*8]
    addsd xmm0, [r8 + r10*8]
    movsd [rdi + r10*8], xmm0
    inc r10
    jmp .c22_cols
.c22_next:
    add rdi, r9
    add rsi, r11
    add rdx, r11
    add rcx, r11
    add r8, r11
    inc rbx
    jmp .c22_rows
.c22_done:
    xor eax, eax
    add rsp, 272
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; ---------------------------------------------------------------------------
; int strassen_f64(rdi=a, rsi=lda, rdx=b, rcx=ldb, r8=c, r9=ldc,
;                  stack: n, depth, work)
;
; Validates extents and aliasing, then enters the recursive core.
; ---------------------------------------------------------------------------
strassen_f64:
    mov r10, [rsp + 8]              ; n
    mov r11, [rsp + 16]             ; depth
    mov rax, [rsp + 24]             ; work
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov r15, rdi                    ; a
    mov rbx, rdx                    ; b
    mov rbp, r8                     ; c
    mov r12, r10                    ; n
    mov r13, r11                    ; depth
    mov r14, rax                    ; work
    mov [rsp + 0], rsi              ; lda
    mov [rsp + 8], rcx              ; ldb
    mov [rsp + 16], r9              ; ldc
    test r15, r15
    jz .bad
    test rbx, rbx
    jz .bad
    test rbp, rbp
    jz .bad
    test r12, r12
    jle .bad
    mov rax, [rsp + 0]
    cmp rax, r12
    jl .bad
    mov rax, [rsp + 8]
    cmp rax, r12
    jl .bad
    mov rax, [rsp + 16]
    cmp rax, r12
    jl .bad
    ; a byte range end
    mov rax, r12
    dec rax
    imul rax, [rsp + 0]
    add rax, r12
    shl rax, 3
    add rax, r15
    mov r10, rax
    ; b byte range end
    mov rax, r12
    dec rax
    imul rax, [rsp + 8]
    add rax, r12
    shl rax, 3
    add rax, rbx
    mov r11, rax
    ; c byte range end
    mov rax, r12
    dec rax
    imul rax, [rsp + 16]
    add rax, r12
    shl rax, 3
    add rax, rbp
    mov rdi, rax
    ; reject c overlapping a
    cmp rbp, r10
    jae .check_b
    cmp r15, rdi
    jae .check_b
    jmp .bad
.check_b:
    ; reject c overlapping b
    cmp rbp, r11
    jae .go
    cmp rbx, rdi
    jae .go
    jmp .bad
.go:
    mov rdi, r15
    mov rsi, [rsp + 0]
    mov rdx, rbx
    mov rcx, [rsp + 8]
    mov r8, rbp
    mov r9, [rsp + 16]
    sub rsp, 24
    mov [rsp + 0], r12
    mov [rsp + 8], r13
    mov [rsp + 16], r14
    call strassen_f64_rec
    add rsp, 24
    jmp .out
.bad:
    mov eax, STRASSE_F64_EINVAL
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
