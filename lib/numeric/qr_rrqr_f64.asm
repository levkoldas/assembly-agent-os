; qr_rrqr_f64.asm - column-pivoted rank-revealing Householder QR and
; randomized block modified Gram-Schmidt for dense real f64 matrices.

format ELF64
use64

include 'qr_rrqr_f64.inc'

public qr_rrqr_work_bytes
public qr_rrqr_f64
public qr_block_gram_schmidt_f64

section '.text' executable

; ---------------------------------------------------------------------------
; rax = required work bytes for qr_rrqr_f64(m,n), or 0 on invalid input.
; ---------------------------------------------------------------------------
qr_rrqr_work_bytes:
    test rdi, rdi
    jle .bad
    test rsi, rsi
    jle .bad
    mov rax, rdi
    add rax, 1
    jc .bad
    imul rax, rsi
    jo .bad
    mov rcx, 8
    mul rcx
    test rdx, rdx
    jnz .bad
    ret
.bad:
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
; qr_rrqr_f64(rdi=a, rsi=lda, rdx=m, rcx=n, r8=q, r9=r,
;             [rsp+8]=piv, [rsp+16]=rank_tol, [rsp+24]=work) -> rax rank/-1
; ---------------------------------------------------------------------------
qr_rrqr_f64:
    movsd xmm6, xmm0                ; rank_tol is the first SSE argument
    mov r10, [rsp + 8]              ; piv
    mov r11, [rsp + 16]             ; work
    test rdi, rdi
    jz .bad
    test r8, r8
    jz .bad
    test r9, r9
    jz .bad
    test r10, r10
    jz .bad
    test r11, r11
    jz .bad
    test rdx, rdx
    jle .bad
    test rcx, rcx
    jle .bad
    cmp rsi, rcx
    jb .bad
    cmp rdi, r8
    je .bad
    cmp rdi, r9
    je .bad
    cmp rdi, r11
    je .bad
    cmp r8, r9
    je .bad
    cmp r8, r11
    je .bad
    cmp r9, r11
    je .bad
    ucomisd xmm6, xmm6
    jp .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 160
    mov [rsp + 0], rdi              ; a
    mov [rsp + 8], r8               ; q
    mov [rsp + 16], r9              ; r
    mov [rsp + 24], r11             ; work
    mov [rsp + 32], r10             ; piv
    mov r12, rdx                    ; m
    mov r13, rcx                    ; n
    movsd [rsp + 72], xmm6          ; rank_tol
    ; Keep every byte count inside 64 bits.
    mov rax, r12
    mul r13
    test rdx, rdx
    jnz .bad_out
    mov rax, r12
    mul r12
    test rdx, rdx
    jnz .bad_out
    mov rax, r12
    mul rsi
    test rdx, rdx
    jnz .bad_out
    mov rax, rsi
    shl rax, 3
    mov [rsp + 56], rax             ; lda stride in bytes
    mov rax, r13
    shl rax, 3
    mov [rsp + 64], rax             ; work/n stride in bytes
    mov rbx, [rsp + 24]             ; work matrix
    mov rax, r12
    imul rax, r13
    shl rax, 3
    lea r14, [rbx + rax]            ; residual column norms
    mov r15, [rsp + 32]             ; piv

    ; work = a (row stride lda -> n)
    mov rsi, [rsp + 0]
    xor r8d, r8d
.crow:
    cmp r8, r12
    jae .copied
    mov rax, r8
    imul rax, [rsp + 56]
    add rax, rsi
    mov rdx, r8
    imul rdx, r13
    shl rdx, 3
    add rdx, rbx
    xor ecx, ecx
.ccol:
    cmp rcx, r13
    jae .cnext
    mov r9, [rax + rcx*8]
    mov [rdx + rcx*8], r9
    inc rcx
    jmp .ccol
.cnext:
    inc r8
    jmp .crow
.copied:

    ; residual column norms (squared)
    xor ecx, ecx
.nj:
    cmp rcx, r13
    jae .ndone
    xorpd xmm0, xmm0
    mov rax, rcx
    shl rax, 3
    add rax, rbx
    mov r8, r12
.nrow:
    movsd xmm1, [rax]
    mulsd xmm1, xmm1
    addsd xmm0, xmm1
    add rax, [rsp + 64]
    dec r8
    jnz .nrow
    movsd [r14 + rcx*8], xmm0
    inc rcx
    jmp .nj
.ndone:

    ; q = identity
    mov rdi, [rsp + 8]
    mov rcx, r12
    imul rcx, r12
    xor eax, eax
    rep stosq
    mov rdi, [rsp + 8]
    xor r8d, r8d
.qi:
    cmp r8, r12
    jae .qidone
    mov rax, r8
    imul rax, r12
    add rax, r8
    movsd xmm0, [qrr_one]
    movsd [rdi + rax*8], xmm0
    inc r8
    jmp .qi
.qidone:

    ; piv = identity
    xor ecx, ecx
.pi:
    cmp rcx, r13
    jae .pidone
    mov [r15 + rcx*4], ecx
    inc rcx
    jmp .pi
.pidone:

    xor r9d, r9d                    ; k
.kloop:
    cmp r9, r13
    jae .build_r
    cmp r9, r12
    jae .build_r
    ; Pick the remaining column with the largest trailing norm.
    mov r10, r9
    movsd xmm7, [r14 + r9*8]
    lea rdx, [r9 + 1]
.pscan:
    cmp rdx, r13
    jae .pdone
    movsd xmm0, [r14 + rdx*8]
    ucomisd xmm0, xmm7
    jbe .pnext
    movapd xmm7, xmm0
    mov r10, rdx
.pnext:
    inc rdx
    jmp .pscan
.pdone:
    cmp r10, r9
    je .nopivot
    mov eax, [r15 + r9*4]
    mov ecx, [r15 + r10*4]
    mov [r15 + r9*4], ecx
    mov [r15 + r10*4], eax
    movsd xmm0, [r14 + r9*8]
    movsd xmm1, [r14 + r10*8]
    movsd [r14 + r9*8], xmm1
    movsd [r14 + r10*8], xmm0
    mov rax, r9
    shl rax, 3
    add rax, rbx
    mov rdx, r10
    shl rdx, 3
    add rdx, rbx
    mov rcx, r12
.swap:
    movsd xmm0, [rax]
    movsd xmm1, [rdx]
    movsd [rax], xmm1
    movsd [rdx], xmm0
    add rax, [rsp + 64]
    add rdx, [rsp + 64]
    dec rcx
    jnz .swap
.nopivot:
    ; v = work[k:m-1][k]
    mov r11, r9
    imul r11, [rsp + 64]
    add r11, rbx
    mov rax, r9
    shl rax, 3
    add r11, rax
    xorpd xmm0, xmm0
    mov rsi, r11
    mov rcx, r12
    sub rcx, r9
.norm:
    movsd xmm1, [rsi]
    mulsd xmm1, xmm1
    addsd xmm0, xmm1
    add rsi, [rsp + 64]
    dec rcx
    jnz .norm
    sqrtsd xmm0, xmm0
    xorpd xmm2, xmm2
    ucomisd xmm0, xmm2
    jbe .knext
    movsd xmm1, [r11]
    ucomisd xmm1, xmm2
    jb .negx
    movapd xmm3, xmm0
    xorpd xmm2, xmm2
    subsd xmm2, xmm3
    jmp .alpha
.negx:
    movapd xmm2, xmm0
.alpha:
    movsd [rsp + 96], xmm2          ; alpha
    movapd xmm3, xmm1
    subsd xmm3, xmm2                ; v0 = x0 - alpha
    movsd [r11], xmm3
    movapd xmm4, xmm3
    mulsd xmm4, xmm3
    mov rsi, r11
    add rsi, [rsp + 64]
    mov rcx, r12
    sub rcx, r9
    dec rcx
    jz .vtvdone
.vtv:
    movsd xmm1, [rsi]
    mulsd xmm1, xmm1
    addsd xmm4, xmm1
    add rsi, [rsp + 64]
    dec rcx
    jnz .vtv
.vtvdone:
    movsd xmm5, [qrr_two]
    divsd xmm5, xmm4
    movsd [rsp + 104], xmm5         ; tau

    ; Left update of columns k+1..n-1, with norm downdating.
    lea r10, [r9 + 1]
.jloop:
    cmp r10, r13
    jae .qupdate
    mov rsi, r11
    mov rdx, r9
    imul rdx, [rsp + 64]
    add rdx, rbx
    mov rax, r10
    shl rax, 3
    add rdx, rax
    xorpd xmm0, xmm0
    mov rcx, r12
    sub rcx, r9
.ldot:
    movsd xmm1, [rsi]
    mulsd xmm1, [rdx]
    addsd xmm0, xmm1
    add rsi, [rsp + 64]
    add rdx, [rsp + 64]
    dec rcx
    jnz .ldot
    movsd xmm2, [rsp + 104]
    mulsd xmm2, xmm0
    mov rsi, r11
    mov rdx, r9
    imul rdx, [rsp + 64]
    add rdx, rbx
    mov rax, r10
    shl rax, 3
    add rdx, rax
    mov rcx, r12
    sub rcx, r9
.lupd:
    movsd xmm1, [rsi]
    mulsd xmm1, xmm2
    movsd xmm3, [rdx]
    subsd xmm3, xmm1
    movsd [rdx], xmm3
    add rsi, [rsp + 64]
    add rdx, [rsp + 64]
    dec rcx
    jnz .lupd
    mov rax, r9
    imul rax, [rsp + 64]
    add rax, rbx
    mov rcx, r10
    shl rcx, 3
    movsd xmm1, [rax + rcx]         ; R[k][j] in the working matrix
    mulsd xmm1, xmm1
    movsd xmm0, [r14 + r10*8]
    subsd xmm0, xmm1
    xorpd xmm3, xmm3
    ucomisd xmm0, xmm3
    jae .keepnorm
    xorpd xmm0, xmm0
.keepnorm:
    movsd [r14 + r10*8], xmm0
    inc r10
    jmp .jloop

.qupdate:
    ; q = q * H, trailing columns only
    xor r8d, r8d
.qrow:
    cmp r8, r12
    jae .finishk
    mov rdi, r8
    imul rdi, r12
    add rdi, r9
    shl rdi, 3
    add rdi, [rsp + 8]
    mov rsi, r11
    xorpd xmm0, xmm0
    mov rcx, r12
    sub rcx, r9
.qdot:
    movsd xmm1, [rdi]
    mulsd xmm1, [rsi]
    addsd xmm0, xmm1
    add rdi, 8
    add rsi, [rsp + 64]
    dec rcx
    jnz .qdot
    movsd xmm2, [rsp + 104]
    mulsd xmm2, xmm0
    mov rdi, r8
    imul rdi, r12
    add rdi, r9
    shl rdi, 3
    add rdi, [rsp + 8]
    mov rsi, r11
    mov rcx, r12
    sub rcx, r9
.qupd:
    movsd xmm1, [rsi]
    mulsd xmm1, xmm2
    movsd xmm3, [rdi]
    subsd xmm3, xmm1
    movsd [rdi], xmm3
    add rdi, 8
    add rsi, [rsp + 64]
    dec rcx
    jnz .qupd
    inc r8
    jmp .qrow
.finishk:
    movsd xmm0, [rsp + 96]
    movsd [r11], xmm0               ; work[k][k] = alpha
    mov rsi, r11
    add rsi, [rsp + 64]
    mov rcx, r12
    sub rcx, r9
    dec rcx
    jz .knext
.zcol:
    mov qword [rsi], 0
    add rsi, [rsp + 64]
    dec rcx
    jnz .zcol
.knext:
    inc r9
    jmp .kloop

.build_r:
    mov rbp, [rsp + 16]
    xor r8d, r8d
.bri:
    cmp r8, r12
    jae .rank
    xor r9d, r9d
.brj:
    cmp r9, r13
    jae .brnext
    mov rax, r8
    imul rax, r13
    add rax, r9
    shl rax, 3
    lea rdi, [rbp + rax]
    cmp r9, r8
    jb .brzero
    mov rcx, r8
    imul rcx, r13
    add rcx, r9
    movsd xmm0, [rbx + rcx*8]
    movsd [rdi], xmm0
    jmp .brnext_j
.brzero:
    mov qword [rdi], 0
.brnext_j:
    inc r9
    jmp .brj
.brnext:
    inc r8
    jmp .bri

.rank:
    mov r15, r12
    cmp r15, r13
    jbe .dok
    mov r15, r13
.dok:
    movsd xmm0, [rbp]
    andpd xmm0, [qrr_abs]
    movsd xmm1, [rsp + 72]
    xorpd xmm2, xmm2
    ucomisd xmm1, xmm2
    jae .have_tol
    mov rax, r12
    cmp rax, r13
    jae .maxm
    mov rax, r13
.maxm:
    cvtsi2sd xmm1, rax
    mulsd xmm1, [qrr_default_rel]
.have_tol:
    mulsd xmm0, xmm1
    movsd [rsp + 80], xmm0
    xor r10d, r10d
    xor r9d, r9d
.rloop:
    cmp r9, r15
    jae .rdone
    mov rax, r9
    imul rax, r13
    add rax, r9
    shl rax, 3
    movsd xmm0, [rbp + rax]
    andpd xmm0, [qrr_abs]
    ucomisd xmm0, [rsp + 80]
    jbe .rnext
    inc r10
.rnext:
    inc r9
    jmp .rloop
.rdone:
    mov rax, r10
    jmp .out

.bad_out:
    mov rax, -1
.out:
    add rsp, 160
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov rax, -1
    ret

; ---------------------------------------------------------------------------
; qr_block_gram_schmidt_f64(rdi=a, rsi=lda, rdx=m, rcx=n, r8=q, r9=r,
;                           [rsp+8]=block, [rsp+16]=work) -> rax rank/-1
; ---------------------------------------------------------------------------
qr_block_gram_schmidt_f64:
    mov r10, [rsp + 8]              ; block / sketch width
    mov r11, [rsp + 16]             ; work (Omega)
    test rdi, rdi
    jz .bad
    test r8, r8
    jz .bad
    test r9, r9
    jz .bad
    test r11, r11
    jz .bad
    test rdx, rdx
    jle .bad
    test rcx, rcx
    jle .bad
    test r10, r10
    jle .bad
    cmp rsi, rcx
    jb .bad
    cmp rdi, r8
    je .bad
    cmp rdi, r9
    je .bad
    cmp rdi, r11
    je .bad
    cmp r8, r9
    je .bad
    cmp r8, r11
    je .bad
    cmp r9, r11
    je .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 128
    mov [rsp + 0], rdi              ; a
    mov [rsp + 8], r8               ; q
    mov [rsp + 16], r9              ; r
    mov [rsp + 24], r11             ; Omega
    mov [rsp + 32], r10             ; b
    mov r12, rdx                    ; m
    mov r13, rcx                    ; n
    mov rbp, r10                    ; b
    ; Byte-count overflow checks.
    mov rax, r12
    mul r10
    test rdx, rdx
    jnz .bad_out
    mov rax, r10
    mul r13
    test rdx, rdx
    jnz .bad_out
    mov rax, r13
    mul r10
    test rdx, rdx
    jnz .bad_out
    mov rax, r12
    mul rsi
    test rdx, rdx
    jnz .bad_out
    mov rax, rsi
    shl rax, 3
    mov [rsp + 40], rax             ; lda stride
    mov rax, rbp
    shl rax, 3
    mov [rsp + 48], rax             ; b stride
    mov rax, r13
    shl rax, 3
    mov [rsp + 56], rax             ; n stride
    mov r14, [rsp + 8]              ; q
    mov r15, [rsp + 16]             ; r
    mov rbx, [rsp + 24]             ; Omega

    ; q = a * Omega
    xor r8d, r8d
.yi:
    cmp r8, r12
    jae .ydone
    mov rax, r8
    imul rax, [rsp + 40]
    add rax, [rsp + 0]
    mov r11, rax                    ; &a[i][0]
    mov rax, r8
    imul rax, rbp
    shl rax, 3
    add rax, r14
    mov [rsp + 80], rax             ; &q[i][0]
    xor r9d, r9d
.yc:
    cmp r9, rbp
    jae .ynext
    xorpd xmm0, xmm0
    mov rsi, r11
    lea rdi, [rbx + r9*8]
    xor ecx, ecx
.yj:
    cmp rcx, r13
    jae .ystore
    movsd xmm1, [rsi]
    mulsd xmm1, [rdi]
    addsd xmm0, xmm1
    add rsi, 8
    add rdi, [rsp + 48]
    inc rcx
    jmp .yj
.ystore:
    mov rax, [rsp + 80]
    movsd [rax + r9*8], xmm0
    inc r9
    jmp .yc
.ynext:
    inc r8
    jmp .yi
.ydone:

    ; Modified Gram-Schmidt with one reorthogonalization pass.
    xor r8d, r8d                    ; c
.mc:
    cmp r8, rbp
    jae .mdone
    mov qword [rsp + 88], 1
.mpass:
    xor r9d, r9d                    ; i
.mi:
    cmp r9, r8
    jae .mpassdone
    mov rsi, r9
    shl rsi, 3
    add rsi, r14
    mov rdx, r8
    shl rdx, 3
    add rdx, r14
    xorpd xmm0, xmm0
    mov rcx, r12
.mdot:
    movsd xmm1, [rsi]
    mulsd xmm1, [rdx]
    addsd xmm0, xmm1
    add rsi, [rsp + 48]
    add rdx, [rsp + 48]
    dec rcx
    jnz .mdot
    mov rsi, r9
    shl rsi, 3
    add rsi, r14
    mov rdx, r8
    shl rdx, 3
    add rdx, r14
    mov rcx, r12
.msub:
    movsd xmm1, [rsi]
    mulsd xmm1, xmm0
    movsd xmm2, [rdx]
    subsd xmm2, xmm1
    movsd [rdx], xmm2
    add rsi, [rsp + 48]
    add rdx, [rsp + 48]
    dec rcx
    jnz .msub
    inc r9
    jmp .mi
.mpassdone:
    inc qword [rsp + 88]
    cmp qword [rsp + 88], 2
    jbe .mpass
    mov rdx, r8
    shl rdx, 3
    add rdx, r14
    xorpd xmm0, xmm0
    mov rcx, r12
.mnorm:
    movsd xmm1, [rdx]
    mulsd xmm1, xmm1
    addsd xmm0, xmm1
    add rdx, [rsp + 48]
    dec rcx
    jnz .mnorm
    sqrtsd xmm0, xmm0
    movsd [r15 + r8*8], xmm0        ; temporary residual norms
    xorpd xmm2, xmm2
    ucomisd xmm0, xmm2
    jbe .mzero
    movsd xmm3, [qrr_one]
    divsd xmm3, xmm0
    mov rdx, r8
    shl rdx, 3
    add rdx, r14
    mov rcx, r12
.mdiv:
    movsd xmm1, [rdx]
    mulsd xmm1, xmm3
    movsd [rdx], xmm1
    add rdx, [rsp + 48]
    dec rcx
    jnz .mdiv
    jmp .mnext
.mzero:
    mov rdx, r8
    shl rdx, 3
    add rdx, r14
    mov rcx, r12
.mz:
    mov qword [rdx], 0
    add rdx, [rsp + 48]
    dec rcx
    jnz .mz
.mnext:
    inc r8
    jmp .mc
.mdone:
    ; Rank threshold from the largest residual norm, then discard the q
    ; columns that are numerically in the span of the earlier ones.
    xorpd xmm7, xmm7
    xor r8d, r8d
.mmax:
    cmp r8, rbp
    jae .mmax_done
    movsd xmm0, [r15 + r8*8]
    andpd xmm0, [qrr_abs]
    ucomisd xmm0, xmm7
    jbe .mmax_next
    movapd xmm7, xmm0
.mmax_next:
    inc r8
    jmp .mmax
.mmax_done:
    mov rax, r12
    cmp rax, rbp
    jae .mmax_dim
    mov rax, rbp
.mmax_dim:
    cvtsi2sd xmm1, rax
    mulsd xmm1, [qrr_default_rel]
    mulsd xmm7, xmm1
    movsd [rsp + 64], xmm7
    xor r8d, r8d
.mzero_scan:
    cmp r8, rbp
    jae .mzero_done
    movsd xmm0, [r15 + r8*8]
    andpd xmm0, [qrr_abs]
    ucomisd xmm0, [rsp + 64]
    ja .mzero_keep
    mov qword [r15 + r8*8], 0
    mov rdx, r8
    shl rdx, 3
    add rdx, r14
    mov rcx, r12
.mzero_col:
    mov qword [rdx], 0
    add rdx, [rsp + 48]
    dec rcx
    jnz .mzero_col
.mzero_keep:
    inc r8
    jmp .mzero_scan
.mzero_done:
    xor r9d, r9d
    xor r8d, r8d
.mrank:
    cmp r8, rbp
    jae .mrank_done
    movsd xmm1, [r15 + r8*8]
    andpd xmm1, [qrr_abs]
    ucomisd xmm1, [rsp + 64]
    jbe .mranknext
    inc r9
.mranknext:
    inc r8
    jmp .mrank
.mrank_done:
    mov [rsp + 72], r9

    ; r = q^T * a
    xor r8d, r8d                    ; c
.rc:
    cmp r8, rbp
    jae .rcdone
    xor r9d, r9d                    ; j
.rj:
    cmp r9, r13
    jae .rcnext
    xorpd xmm0, xmm0
    mov rsi, r8
    shl rsi, 3
    add rsi, r14
    mov rdx, r9
    shl rdx, 3
    add rdx, [rsp + 0]
    mov rcx, r12
.rdot:
    movsd xmm1, [rsi]
    mulsd xmm1, [rdx]
    addsd xmm0, xmm1
    add rsi, [rsp + 48]
    add rdx, [rsp + 40]
    dec rcx
    jnz .rdot
    mov rax, r8
    imul rax, r13
    add rax, r9
    shl rax, 3
    add rax, r15
    movsd [rax], xmm0
    inc r9
    jmp .rj
.rcnext:
    inc r8
    jmp .rc
.rcdone:
    mov rax, [rsp + 72]
    jmp .out

.bad_out:
    mov rax, -1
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
    mov rax, -1
    ret

section '.rodata' align 16
qrr_one:         dq 1.0
qrr_two:         dq 2.0
qrr_abs:         dq 0x7FFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF
qrr_default_rel: dq 1.4210854715202004e-14   ; 64 * 2^-52
