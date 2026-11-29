; chol_qr2_f32.asm - two-pass Cholesky QR for tall f32 matrices.

format ELF64
use64

include 'chol_qr2_f32.inc'

public chol_qr2_f32_work_bytes
public chol_qr2_f32

section '.text' executable

; chol_qr2_f32_work_bytes(rdi=m, rsi=n) -> RAX bytes or 0.
chol_qr2_f32_work_bytes:
    test rsi, rsi
    jz .bad
    cmp rdi, rsi
    jb .bad
    mov rax, rdi
    shr rax, 32
    jnz .bad
    mov rax, rsi
    shr rax, 32
    jnz .bad
    ; nn = n*n, must fit 64 bits
    mov rax, rsi
    mul rsi
    test rdx, rdx
    jnz .bad
    mov r8, rax                     ; nn
    ; 16*nn
    mov rax, r8
    mov ecx, 16
    mul rcx
    test rdx, rdx
    jnz .bad
    mov r9, rax
    ; 4*m*n
    mov rax, rdi
    mul rsi
    test rdx, rdx
    jnz .bad
    shl rax, 2
    jc .bad
    add rax, r9
    jc .bad
    ret
.bad:
    xor eax, eax
    ret

; chol_qr2_f32(rdi=a, rsi=m, rdx=n, rcx=q, r8=r, r9=work)
chol_qr2_f32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 88
    mov rbx, rdi                    ; a
    mov rbp, rcx                    ; q
    mov r12, r8                     ; r
    mov r13, rsi                    ; m
    mov r14, rdx                    ; n
    mov r15, r9                     ; work

    test rbx, rbx
    jz .e1
    test rbp, rbp
    jz .e1
    test r12, r12
    jz .e1
    test r15, r15
    jz .e1
    test r14, r14
    jz .e1
    cmp r13, r14
    jb .e1
    ; Pairwise distinct base addresses.
    cmp rbx, rbp
    je .e1
    cmp rbx, r12
    je .e1
    cmp rbx, r15
    je .e1
    cmp rbp, r12
    je .e1
    cmp rbp, r15
    je .e1
    cmp r12, r15
    je .e1

    ; Capacity: dimensions must fit 32 bits and the work formula must fit 64.
    mov rdi, r13
    mov rsi, r14
    call chol_qr2_f32_work_bytes
    test rax, rax
    jz .e2

    ; nn, mn and the byte offsets of the work regions.
    mov rax, r14
    mul r14
    test rdx, rdx
    jnz .e2
    mov [rsp + 0], rax              ; nn
    shl rax, 2
    mov [rsp + 16], rax             ; 4*nn bytes
    mov rax, r13
    mul r14
    test rdx, rdx
    jnz .e2
    mov [rsp + 8], rax              ; mn
    shl rax, 2
    mov [rsp + 24], rax             ; 4*mn bytes

    mov rax, r15
    mov [rsp + 32], rax             ; gram
    add rax, [rsp + 16]
    mov [rsp + 40], rax             ; chol1
    add rax, [rsp + 16]
    mov [rsp + 48], rax             ; q1
    add rax, [rsp + 24]
    mov [rsp + 56], rax             ; gram2
    add rax, [rsp + 16]
    mov [rsp + 64], rax             ; chol2

    ; gram = A^T A
    mov rdi, rbx
    mov rsi, r13
    mov rdx, r14
    mov rcx, [rsp + 32]
    call gram_f32
    test eax, eax
    jnz .out

    ; chol1 = lower Cholesky of gram; R1 = chol1^T
    mov rdi, [rsp + 32]
    mov rsi, [rsp + 40]
    mov rdx, r14
    call chol_lower_f32
    test eax, eax
    jnz .out

    ; q1 = A * R1^-1
    mov rdi, rbx
    mov rsi, [rsp + 48]
    mov rdx, r13
    mov rcx, [rsp + 40]
    mov r8, r14
    call solve_rows_f32
    test eax, eax
    jnz .out

    ; gram2 = q1^T q1
    mov rdi, [rsp + 48]
    mov rsi, r13
    mov rdx, r14
    mov rcx, [rsp + 56]
    call gram_f32
    test eax, eax
    jnz .out

    ; chol2 = lower Cholesky of gram2; R2 = chol2^T
    mov rdi, [rsp + 56]
    mov rsi, [rsp + 64]
    mov rdx, r14
    call chol_lower_f32
    test eax, eax
    jnz .out

    ; q = q1 * R2^-1
    mov rdi, [rsp + 48]
    mov rsi, rbp
    mov rdx, r13
    mov rcx, [rsp + 64]
    mov r8, r14
    call solve_rows_f32
    test eax, eax
    jnz .out

    ; r = R2 * R1
    mov rdi, [rsp + 40]
    mov rsi, [rsp + 64]
    mov rdx, r12
    mov rcx, r14
    call r_prod_f32
    test eax, eax
    jnz .out

    xor eax, eax
    jmp .out
.e1:
    mov eax, CHOL_QR2_EINVAL
    jmp .out
.e2:
    mov eax, CHOL_QR2_ENOSPC
.out:
    add rsp, 88
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; gram_f32(rdi=a, rsi=rows, rdx=n, rcx=gram)
; gram = a^T a for a rows*n row-major, symmetric n*n. Upper triangle is
; evaluated and mirrored. EAX 0 ok, 3 non-finite entry. Caller-saved only.
gram_f32:
    xor r8, r8                      ; i
.outer:
    cmp r8, rdx
    jae .ok
    mov r9, r8                      ; j
.inner:
    cmp r9, rdx
    jae .next_i
    xorps xmm0, xmm0
    lea r10, [rdi + r8*4]           ; a[0][i]
    lea r11, [rdi + r9*4]           ; a[0][j]
    mov rax, rsi                    ; remaining rows
.dot:
    movss xmm1, [r10]
    mulss xmm1, [r11]
    addss xmm0, xmm1
    lea r10, [r10 + rdx*4]
    lea r11, [r11 + rdx*4]
    dec rax
    jnz .dot
    ; Store both symmetric entries.
    mov rax, r8
    imul rax, rdx
    add rax, r9
    movss [rcx + rax*4], xmm0
    mov rax, r9
    imul rax, rdx
    add rax, r8
    movss [rcx + rax*4], xmm0
    ; Reject NaN/Inf.
    ucomiss xmm0, xmm0
    jp .break
    movd eax, xmm0
    and eax, 0x7F800000
    cmp eax, 0x7F800000
    je .break
    inc r9
    jmp .inner
.next_i:
    inc r8
    jmp .outer
.ok:
    xor eax, eax
    ret
.break:
    mov eax, CHOL_QR2_EBREAK
    ret

; chol_lower_f32(rdi=gram, rsi=l, rdx=n)
; Lower Cholesky factor, EAX 0 ok, 1 not positive definite/rank deficient,
; 3 non-finite pivot or quotient. Caller-saved only.
chol_lower_f32:
    xor r8, r8                      ; i
.row:
    cmp r8, rdx
    jae .ok
    xor r9, r9                      ; j
.col:
    cmp r9, r8
    ja .next_row
    mov rax, r8
    imul rax, rdx
    add rax, r9
    movss xmm0, [rdi + rax*4]       ; s = gram[i][j]
    xor r10, r10                    ; k
.sum:
    cmp r10, r9
    jae .check
    mov rax, r8
    imul rax, rdx
    add rax, r10
    movss xmm1, [rsi + rax*4]       ; l[i][k]
    mov rax, r9
    imul rax, rdx
    add rax, r10
    mulss xmm1, [rsi + rax*4]       ; l[j][k]
    subss xmm0, xmm1
    inc r10
    jmp .sum
.check:
    cmp r9, r8
    jne .offdiag
    ; Diagonal pivot must be finite and above the relative floor.
    ucomiss xmm0, xmm0
    jp .break
    movd eax, xmm0
    and eax, 0x7F800000
    cmp eax, 0x7F800000
    je .break
    mov rax, r8
    imul rax, rdx
    add rax, r8
    movss xmm1, [rdi + rax*4]       ; gram[i][i]
    mulss xmm1, [chol_qr2_pivot_rel]
    ucomiss xmm0, xmm1
    jbe .rank
    sqrtss xmm0, xmm0
    jmp .store
.offdiag:
    mov rax, r9
    imul rax, rdx
    add rax, r9
    movss xmm1, [rsi + rax*4]       ; l[j][j]
    ucomiss xmm1, xmm1
    jp .break
    movd eax, xmm1
    and eax, 0x7F800000
    cmp eax, 0x7F800000
    je .break
    xorps xmm2, xmm2
    ucomiss xmm1, xmm2
    jbe .break
    divss xmm0, xmm1
    ucomiss xmm0, xmm0
    jp .break
    movd eax, xmm0
    and eax, 0x7F800000
    cmp eax, 0x7F800000
    je .break
.store:
    mov rax, r8
    imul rax, rdx
    add rax, r9
    movss [rsi + rax*4], xmm0
    inc r9
    jmp .col
.next_row:
    inc r8
    jmp .row
.ok:
    xor eax, eax
    ret
.rank:
    mov eax, CHOL_QR2_EINVAL
    ret
.break:
    mov eax, CHOL_QR2_EBREAK
    ret

; solve_rows_f32(rdi=b, rsi=x, rdx=rows, rcx=l, r8=n)
; Solves x*R = b per row with R = l^T (l lower). b and x are rows*n row-major
; and must be distinct bases. EAX 0 ok, 3 zero/non-finite diagonal or
; non-finite quotient.
solve_rows_f32:
    push rbx
    push rbp
    mov rbx, rdi                    ; b
    mov rbp, rsi                    ; x
    mov rdi, rcx                    ; l
    mov rsi, r8                     ; n
    mov rcx, rdx                    ; rows
    xor r8, r8                      ; row
.row:
    cmp r8, rcx
    jae .ok
    mov rax, r8
    imul rax, rsi
    mov r11, rax                    ; row offset in elements
    xor r9, r9                      ; column j
.col:
    cmp r9, rsi
    jae .next_row
    lea rax, [r11 + r9]
    movss xmm0, [rbx + rax*4]       ; s = b[row][j]
    xor r10, r10                    ; k
.sum:
    cmp r10, r9
    jae .div
    mov rax, r9
    imul rax, rsi
    add rax, r10
    movss xmm1, [rdi + rax*4]       ; R[k][j] = l[j][k]
    lea rax, [r11 + r10]
    mulss xmm1, [rbp + rax*4]       ; x[row][k]
    subss xmm0, xmm1
    inc r10
    jmp .sum
.div:
    mov rax, r9
    imul rax, rsi
    add rax, r9
    movss xmm1, [rdi + rax*4]       ; l[j][j]
    ucomiss xmm1, xmm1
    jp .break
    movd eax, xmm1
    and eax, 0x7F800000
    cmp eax, 0x7F800000
    je .break
    xorps xmm2, xmm2
    ucomiss xmm1, xmm2
    jbe .break
    divss xmm0, xmm1
    ucomiss xmm0, xmm0
    jp .break
    movd eax, xmm0
    and eax, 0x7F800000
    cmp eax, 0x7F800000
    je .break
    lea rax, [r11 + r9]
    movss [rbp + rax*4], xmm0
    inc r9
    jmp .col
.next_row:
    inc r8
    jmp .row
.ok:
    xor eax, eax
    pop rbp
    pop rbx
    ret
.break:
    mov eax, CHOL_QR2_EBREAK
    pop rbp
    pop rbx
    ret

; r_prod_f32(rdi=l1, rsi=l2, rdx=r, rcx=n)
; r = R2*R1 with R1=l1^T and R2=l2^T, upper triangular n*n. EAX 0 ok, 3
; non-finite product entry.
r_prod_f32:
    push rbx
    xor r8, r8                      ; i
.outer:
    cmp r8, rcx
    jae .ok
    xor r9, r9                      ; j
.inner:
    cmp r9, rcx
    jae .next_i
    mov rbx, r8
    imul rbx, rcx
    add rbx, r9                     ; element offset i*n+j
    cmp r9, r8
    jae .upper
    xor eax, eax
    mov [rdx + rbx*4], eax          ; strict lower triangle is zero
    jmp .next_j
.upper:
    mov rax, r8
    imul rax, rcx
    add rax, r8
    lea r10, [rsi + rax*4]          ; l2[k][i], k=i
    mov rax, r9
    imul rax, rcx
    add rax, r8
    lea r11, [rdi + rax*4]          ; l1[j][k], k=i
    mov rax, r9
    sub rax, r8
    inc rax                         ; count = j-i+1
    xorps xmm0, xmm0
.sum:
    movss xmm1, [r10]
    mulss xmm1, [r11]
    addss xmm0, xmm1
    lea r10, [r10 + rcx*4]
    add r11, 4
    dec rax
    jnz .sum
    ucomiss xmm0, xmm0
    jp .break
    movd eax, xmm0
    and eax, 0x7F800000
    cmp eax, 0x7F800000
    je .break
    movss [rdx + rbx*4], xmm0
.next_j:
    inc r9
    jmp .inner
.next_i:
    inc r8
    jmp .outer
.ok:
    xor eax, eax
    pop rbx
    ret
.break:
    mov eax, CHOL_QR2_EBREAK
    pop rbx
    ret

section '.rodata' align 16
chol_qr2_pivot_rel: dd CHOL_QR2_PIVOT_REL
