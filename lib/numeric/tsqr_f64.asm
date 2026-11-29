include 'tsqr_f64.inc'

format ELF64
use64

section '.text' executable

public tsqr_f64_plan
public tsqr_f64_part
public tsqr_f64_merge

; tsqr_f64_plan(rdi=ctx, esi=parts) -> eax status
tsqr_f64_plan:
    test rdi, rdi
    jz .bad
    test esi, esi
    jz .bad
    mov rax, [rdi + TSQR_A]
    test rax, rax
    jz .bad
    mov rcx, [rdi + TSQR_R]
    test rcx, rcx
    jz .bad
    cmp rax, rcx
    je .bad
    mov r8, [rdi + TSQR_N]
    test r8, r8
    jz .bad
    cmp [rdi + TSQR_M], r8
    jb .bad
    mov r9, [rdi + TSQR_TILE]
    test r9, r9
    jz .bad
    movsd xmm0, [rdi + TSQR_RCOND]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jp .bad
    jb .bad
    mov r10, r8                     ; w = n
    mov rdx, [rdi + TSQR_B]
    mov r11, [rdi + TSQR_X]
    test rdx, rdx
    jnz .rhs
    test r11, r11
    jnz .bad
    jmp .shape
.rhs:
    test r11, r11
    jz .bad
    cmp rdx, r11
    je .bad
    cmp rdx, rcx
    je .bad
    cmp r11, rax
    je .bad
    cmp r11, rcx
    je .bad
    inc r10                         ; w = n + 1, b is column n
.shape:
    mov [rdi + TSQR_W], r10
    ; slot = n * w * 8
    mov rax, r8
    mul r10
    jc .bad
    mov rdx, rax
    shr rdx, 60
    jnz .bad
    shl rax, 3
    mov [rdi + TSQR_SLOT], rax
    ; L = ceil(m / tile)
    mov rax, [rdi + TSQR_M]
    dec rax
    xor edx, edx
    div r9
    mov rdx, rax                    ; L - 1
    inc rax
    mov [rdi + TSQR_LEAVES], rax
    ; s = least shift with G = ceil(L / 2^s) <= min(GRAIN * parts, 2^32 - 1)
    mov r11d, esi
    imul r11, r11, TSQR_GRAIN
    mov eax, 0xFFFFFFFF
    cmp r11, rax
    cmova r11, rax
    xor ecx, ecx
.shift:
    mov rax, rdx
    shr rax, cl
    inc rax                         ; G
    cmp rax, r11
    jbe .shift_done
    inc ecx
    jmp .shift
.shift_done:
    mov [rdi + TSQR_SHIFT], rcx
    mov [rdi + TSQR_NODES], rax
    mov qword [rdi + TSQR_DIST], 1
    mov edx, esi
    cmp rax, rdx
    cmovb rdx, rax                  ; PT_PARTS = min(parts, G)
    mov [rdi + PT_PARTS], edx
    mov dword [rdi + PT_PHASE], 0
    mul qword [rdi + TSQR_SLOT]
    jc .bad
    mov [rdi + PT_SHARED_WORK], rax ; G slots
    ; part work = (max(tile, n) + 1) * w * 8 + (s + 1) * slot
    mov rax, r9
    cmp rax, r8
    cmovb rax, r8
    add rax, 1
    jc .bad
    mul r10
    jc .bad
    mov rdx, rax
    shr rdx, 61
    jnz .bad
    shl rax, 3
    mov r11, rax
    mov rax, [rdi + TSQR_SHIFT]
    inc rax
    mul qword [rdi + TSQR_SLOT]
    jc .bad
    add rax, r11
    jc .bad
    mov [rdi + PT_PART_WORK], rax
    xor eax, eax
    ret
.bad:
    mov eax, TSQR_EINVAL
    ret

; tsqr_f64_part(rdi=ctx, esi=part, rdx=part work) -> eax status
tsqr_f64_part:
    cmp esi, [rdi + PT_PARTS]
    jae .bad
    cmp qword [rdi + PT_SHARED], 0
    je .bad
    test rdx, rdx
    jz .bad
    cmp dword [rdi + PT_PHASE], 0
    je tsqr_leaf_part
    ; Tree level: part j reduces slots 2j*d (top) and (2j+1)*d into 2j*d.
    sub rsp, 8
    mov r8, rdx                     ; w-element row buffer
    mov eax, esi
    add rax, rax
    imul rax, [rdi + TSQR_DIST]
    mov rcx, [rdi + TSQR_SLOT]
    imul rax, rcx
    add rax, [rdi + PT_SHARED]
    imul rcx, [rdi + TSQR_DIST]
    lea rsi, [rax + rcx]
    mov rdx, [rdi + TSQR_N]
    mov rcx, [rdi + TSQR_W]
    mov rdi, rax
    call house_pair
    add rsp, 8
    xor eax, eax
    ret
.bad:
    mov eax, TSQR_EINVAL
    ret

; Leaf phase part: subtrees [p*G/P, (p+1)*G/P), each reduced by a binary
; counter over a node stack in part work and stored to its shared slot.
; Part work: tile max(tile, n)*w, row buffer w, node stack (s+1) slots.
tsqr_leaf_part:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 56
    mov rbx, rdi
    mov [rsp + 0], rdx              ; tile
    mov rax, [rbx + TSQR_W]
    shl rax, 3
    mov rcx, [rbx + TSQR_TILE]
    cmp rcx, [rbx + TSQR_N]
    cmovb rcx, [rbx + TSQR_N]
    imul rcx, rax
    add rcx, rdx
    mov [rsp + 8], rcx              ; row buffer
    add rcx, rax
    mov [rsp + 16], rcx             ; node stack
    mov rax, [rbx + TSQR_SLOT]
    mov [rsp + 32], rax
    mov r8d, [rbx + PT_PARTS]
    mov eax, esi
    mul qword [rbx + TSQR_NODES]
    div r8
    mov r15, rax                    ; subtree t
    lea eax, [esi + 1]
    mul qword [rbx + TSQR_NODES]
    div r8
    mov rbp, rax                    ; subtree end
.subtree:
    cmp r15, rbp
    jae .done
    mov rcx, [rbx + TSQR_SHIFT]
    mov r12, r15
    shl r12, cl                     ; leaf i = t * 2^s
    mov [rsp + 24], r12
    lea r13, [r15 + 1]
    shl r13, cl
    cmp r13, [rbx + TSQR_LEAVES]
    cmova r13, [rbx + TSQR_LEAVES]  ; leaf end
    xor r14d, r14d                  ; stack depth
.leaf:
    mov rdx, r14
    imul rdx, [rsp + 32]
    add rdx, [rsp + 16]
    mov rdi, rbx
    mov rsi, r12
    mov rcx, [rsp + 0]
    mov r8, [rsp + 8]
    call tsqr_leaf
    inc r14
    ; combine ctz(j + 1) times after local leaf j; fold all after the last
    mov rax, r12
    sub rax, [rsp + 24]
    inc rax
    bsf rcx, rax
    mov rax, r14
    sub rax, rcx
    mov [rsp + 40], rax             ; target depth
    inc r12
    cmp r12, r13
    jb .reduce
    mov qword [rsp + 40], 1
.reduce:
    cmp r14, [rsp + 40]
    jbe .reduced
    mov rdi, r14
    sub rdi, 2
    imul rdi, [rsp + 32]
    add rdi, [rsp + 16]
    mov rsi, rdi
    add rsi, [rsp + 32]
    mov rdx, [rbx + TSQR_N]
    mov rcx, [rbx + TSQR_W]
    mov r8, [rsp + 8]
    call house_pair
    dec r14
    jmp .reduce
.reduced:
    cmp r12, r13
    jb .leaf
    mov rdi, r15
    imul rdi, [rsp + 32]
    add rdi, [rbx + PT_SHARED]
    mov rsi, [rsp + 16]
    mov rcx, [rsp + 32]
    shr rcx, 3
    rep movsq
    inc r15
    jmp .subtree
.done:
    xor eax, eax
    add rsp, 56
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; tsqr_leaf(rdi=ctx, rsi=leaf, rdx=node, rcx=tile, r8=row buffer)
; Copies leaf rows [leaf*tile, min(m, (leaf+1)*tile)) of [a | b] into the
; tile, pads to n rows with zeros, factors it and writes the upper triangle
; of its first n rows (strict lower part +0) to the n x w node.
tsqr_leaf:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov r12, rdx                    ; node
    mov r13, rcx                    ; tile
    mov r14, r8                     ; row buffer
    mov r15, [rbx + TSQR_N]
    mov rax, rsi
    mul qword [rbx + TSQR_TILE]
    mov rbp, rax                    ; first row
    mov rcx, [rbx + TSQR_M]
    sub rcx, rax
    cmp rcx, [rbx + TSQR_TILE]
    cmova rcx, [rbx + TSQR_TILE]    ; h
    mov rsi, rbp
    imul rsi, r15
    shl rsi, 3
    add rsi, [rbx + TSQR_A]
    mov r9, [rbx + TSQR_B]
    test r9, r9
    jz .rows
    lea r9, [r9 + rbp*8]
.rows:
    mov rdi, r13
    mov r10, rcx
    mov r11, rcx                    ; rows
.copy:
    mov rcx, r15
    rep movsq
    test r9, r9
    jz .copied
    mov rax, [r9]
    stosq
    add r9, 8
.copied:
    dec r10
    jnz .copy
    mov rax, r15
    sub rax, r11
    jbe .padded
    imul rax, [rbx + TSQR_W]
    mov rcx, rax
    xor eax, eax
    rep stosq
    mov r11, r15
.padded:
    mov rdi, r13
    mov rsi, r11
    mov rdx, r15
    mov rcx, [rbx + TSQR_W]
    mov r8, r14
    call house_rows
    mov rdi, r12
    mov rsi, r13
    xor edx, edx                    ; row q
.node:
    mov rcx, rdx
    xor eax, eax
    rep stosq
    lea rsi, [rsi + rdx*8]
    mov rcx, [rbx + TSQR_W]
    sub rcx, rdx
    rep movsq
    inc rdx
    cmp rdx, r15
    jb .node
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; house_rows(rdi=t, rsi=rows, rdx=n, rcx=w, r8=row buffer)
; Householder QR of the rows x w row-major t (rows >= n) over its first n
; columns; the reflectors are applied to all w columns.  Row k holds R's row
; k afterwards; entries below the diagonal are left as Householder vectors.
house_rows:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    mov r14, r8
    xor r15d, r15d                  ; k
.k:
    cmp r15, r12
    jae .done
    mov rdi, r15
    imul rdi, r13
    lea rdi, [rbx + rdi*8]          ; row k
    lea rsi, [rdi + r13*8]          ; row k + 1
    mov rdx, rbp
    sub rdx, r15
    dec rdx                         ; tail rows k+1 .. rows-1
    mov rcx, r15
    mov r8, r13
    mov r9, r14
    call reflect
    inc r15
    jmp .k
.done:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; house_pair(rdi=t, rsi=b, rdx=n, rcx=w, r8=row buffer)
; Structured QR of the stacked n x w upper triangles [t; b]: column k's
; reflector spans t row k and b rows 0..k (Demmel et al. 2012, section 2.4).
; t becomes the parent node, b is left as scratch.
house_pair:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    mov r14, r8
    xor r15d, r15d                  ; k
.k:
    cmp r15, r12
    jae .done
    mov rdi, r15
    imul rdi, r13
    lea rdi, [rbx + rdi*8]          ; t row k
    mov rsi, rbp                    ; b row 0
    lea rdx, [r15 + 1]              ; tail rows 0 .. k
    mov rcx, r15
    mov r8, r13
    mov r9, r14
    call reflect
    inc r15
    jmp .k
.done:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; reflect(rdi=top row, rsi=first tail row, rdx=tail rows, rcx=k, r8=w,
;         r9=row buffer)
; One Householder step on column k of x = [top[k]; tail rows' column k]
; (LAPACK xLARFG convention, see tsqr_f64.inc), applied to columns k+1..w-1
; of the top row and of the tail rows (row stride w): with y = tau * v^T A,
; A -= v y.  top[k] becomes alpha; the tail's column k keeps v.  Sums run in
; ascending row order; packed SSE2 lanes are independent columns and do not
; fuse, so the scalar and packed tails give the same bits.
; Clobbers rax, rcx, rdx, rsi, rdi, r8, r10, r11, xmm0-xmm7.
reflect:
    test rdx, rdx
    jz .ret
    lea r10, [r8*8]                 ; row stride
    lea r11, [rsi + rcx*8]
    mov rax, rdx
    xorpd xmm0, xmm0
.sq:
    movsd xmm1, [r11]
    mulsd xmm1, xmm1
    addsd xmm0, xmm1
    add r11, r10
    dec rax
    jnz .sq
    xorpd xmm7, xmm7
    ucomisd xmm0, xmm7
    jp .house
    je .ret                         ; zero tail: H = I
.house:
    movsd xmm1, [rdi + rcx*8]       ; x0
    movapd xmm2, xmm1
    mulsd xmm2, xmm1
    addsd xmm2, xmm0
    sqrtsd xmm2, xmm2               ; ||x||
    ucomisd xmm1, xmm7
    jb .alpha                       ; x0 < 0: alpha = ||x||
    xorpd xmm2, [tsqr_sign]         ; alpha = -||x||
.alpha:
    movapd xmm3, xmm1
    subsd xmm3, xmm2                ; v0 = x0 - alpha
    movapd xmm4, xmm3
    mulsd xmm4, xmm3
    addsd xmm4, xmm0                ; v^T v
    movsd xmm5, [tsqr_two]
    divsd xmm5, xmm4                ; tau
    movsd [rdi + rcx*8], xmm2
    mov r11, r8
    sub r11, rcx
    dec r11                         ; columns right of k
    jz .ret
    imul rdx, r10
    add rdx, rsi                    ; tail end
    lea rdi, [rdi + rcx*8 + 8]      ; top row, column k + 1
    lea rsi, [rsi + rcx*8]          ; tail row column k (v_i), k + 1 follows
    unpcklpd xmm3, xmm3
    unpcklpd xmm5, xmm5
    ; y = v0 * top
    xor eax, eax
    mov rcx, r11
    shr rcx, 1
    jz .init1
.init2:
    movupd xmm1, [rdi + rax]
    mulpd xmm1, xmm3
    movupd [r9 + rax], xmm1
    add rax, 16
    dec rcx
    jnz .init2
.init1:
    test r11, 1
    jz .acc
    movsd xmm1, [rdi + rax]
    mulsd xmm1, xmm3
    movsd [r9 + rax], xmm1
.acc:
    ; y += v_i * tail row i, ascending i
    mov r8, rsi
.acc_row:
    cmp r8, rdx
    jae .scale
    movsd xmm6, [r8]
    unpcklpd xmm6, xmm6
    xor eax, eax
    mov rcx, r11
    shr rcx, 1
    jz .acc1
.acc2:
    movupd xmm1, [r8 + rax + 8]
    mulpd xmm1, xmm6
    movupd xmm2, [r9 + rax]
    addpd xmm2, xmm1
    movupd [r9 + rax], xmm2
    add rax, 16
    dec rcx
    jnz .acc2
.acc1:
    test r11, 1
    jz .acc_next
    movsd xmm1, [r8 + rax + 8]
    mulsd xmm1, xmm6
    movsd xmm2, [r9 + rax]
    addsd xmm2, xmm1
    movsd [r9 + rax], xmm2
.acc_next:
    add r8, r10
    jmp .acc_row
.scale:
    ; y *= tau
    xor eax, eax
    mov rcx, r11
    shr rcx, 1
    jz .scale1
.scale2:
    movupd xmm1, [r9 + rax]
    mulpd xmm1, xmm5
    movupd [r9 + rax], xmm1
    add rax, 16
    dec rcx
    jnz .scale2
.scale1:
    test r11, 1
    jz .top
    movsd xmm1, [r9 + rax]
    mulsd xmm1, xmm5
    movsd [r9 + rax], xmm1
.top:
    ; top -= v0 * y
    xor eax, eax
    mov rcx, r11
    shr rcx, 1
    jz .top1
.top2:
    movupd xmm1, [r9 + rax]
    mulpd xmm1, xmm3
    movupd xmm2, [rdi + rax]
    subpd xmm2, xmm1
    movupd [rdi + rax], xmm2
    add rax, 16
    dec rcx
    jnz .top2
.top1:
    test r11, 1
    jz .upd
    movsd xmm1, [r9 + rax]
    mulsd xmm1, xmm3
    movsd xmm2, [rdi + rax]
    subsd xmm2, xmm1
    movsd [rdi + rax], xmm2
.upd:
    ; tail row i -= v_i * y
    mov r8, rsi
.upd_row:
    cmp r8, rdx
    jae .ret
    movsd xmm6, [r8]
    unpcklpd xmm6, xmm6
    xor eax, eax
    mov rcx, r11
    shr rcx, 1
    jz .upd1
.upd2:
    movupd xmm1, [r9 + rax]
    mulpd xmm1, xmm6
    movupd xmm2, [r8 + rax + 8]
    subpd xmm2, xmm1
    movupd [r8 + rax + 8], xmm2
    add rax, 16
    dec rcx
    jnz .upd2
.upd1:
    test r11, 1
    jz .upd_next
    movsd xmm1, [r9 + rax]
    mulsd xmm1, xmm6
    movsd xmm2, [r8 + rax + 8]
    subsd xmm2, xmm1
    movsd [r8 + rax + 8], xmm2
.upd_next:
    add r8, r10
    jmp .upd_row
.ret:
    ret

; tsqr_f64_merge(rdi=ctx) -> eax 0, PARTS_MORE or TSQR_ESINGULAR
tsqr_f64_merge:
    push rbx
    mov rbx, rdi
    cmp dword [rbx + PT_PHASE], 0
    je .level
    mov rax, [rbx + TSQR_NODES]
    inc rax
    shr rax, 1
    mov [rbx + TSQR_NODES], rax
    shl qword [rbx + TSQR_DIST], 1
.level:
    mov rax, [rbx + TSQR_NODES]
    cmp rax, 1
    jbe .final
    shr rax, 1
    mov [rbx + PT_PARTS], eax
    inc dword [rbx + PT_PHASE]
    mov rax, [rbx + TSQR_W]
    shl rax, 3
    mov [rbx + PT_PART_WORK], rax
    mov eax, PARTS_MORE
    pop rbx
    ret
.final:
    ; Root rows with a negative diagonal are negated (with their c entry),
    ; then the first n columns are copied to r.
    mov r8, [rbx + TSQR_N]
    mov r9, [rbx + TSQR_W]
    mov rsi, [rbx + PT_SHARED]
    mov rdi, [rbx + TSQR_R]
    movapd xmm7, [tsqr_sign]
    xorpd xmm6, xmm6
    xor edx, edx                    ; row q
.row:
    movsd xmm0, [rsi + rdx*8]
    ucomisd xmm0, xmm6
    jp .copy
    jae .copy
    mov rax, rdx
.neg:
    movsd xmm0, [rsi + rax*8]
    xorpd xmm0, xmm7
    movsd [rsi + rax*8], xmm0
    inc rax
    cmp rax, r9
    jb .neg
.copy:
    mov rcx, r8
    rep movsq
    mov rax, r9
    sub rax, r8
    lea rsi, [rsi + rax*8]
    inc rdx
    cmp rdx, r8
    jb .row
    cmp qword [rbx + TSQR_B], 0
    je .ok
    ; cutoff = rcond * max |R[i][i]|; any |R[i][i]| <= cutoff is singular
    mov rdi, [rbx + TSQR_R]
    lea r10, [r8*8 + 8]             ; diagonal stride
    movapd xmm5, [tsqr_abs]
    xorpd xmm6, xmm6
    mov rax, rdi
    mov rcx, r8
.dmax:
    movsd xmm0, [rax]
    andpd xmm0, xmm5
    ucomisd xmm0, xmm6
    jbe .dmax_next
    movapd xmm6, xmm0
.dmax_next:
    add rax, r10
    dec rcx
    jnz .dmax
    mulsd xmm6, [rbx + TSQR_RCOND]
    mov rax, rdi
    mov rcx, r8
.dcheck:
    movsd xmm0, [rax]
    andpd xmm0, xmm5
    ucomisd xmm0, xmm6
    jbe .singular
    add rax, r10
    dec rcx
    jnz .dcheck
    ; back substitution x[i] = (c[i] - sum_{j>i} R[i][j] x[j]) / R[i][i]
    mov r11, [rbx + TSQR_X]
    lea r10, [r9*8]                 ; root row stride
    mov rsi, r8
    dec rsi
    imul rsi, r10
    add rsi, [rbx + PT_SHARED]      ; root row n-1
    mov rdx, r8
.back:
    dec rdx                         ; row i
    movsd xmm0, [rsi + r8*8]        ; c[i]
    mov rax, rdx
    imul rax, r8
    lea rax, [rdi + rax*8]          ; R row i
    lea rcx, [rdx + 1]
.bj:
    cmp rcx, r8
    jae .bs
    movsd xmm1, [rax + rcx*8]
    mulsd xmm1, [r11 + rcx*8]
    subsd xmm0, xmm1
    inc rcx
    jmp .bj
.bs:
    divsd xmm0, [rax + rdx*8]
    movsd [r11 + rdx*8], xmm0
    sub rsi, r10
    test rdx, rdx
    jnz .back
.ok:
    xor eax, eax
    pop rbx
    ret
.singular:
    mov eax, TSQR_ESINGULAR
    pop rbx
    ret

section '.rodata' align 16
tsqr_sign: dq 0x8000000000000000, 0x8000000000000000
tsqr_abs: dq 0x7FFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF
tsqr_two: dq 2.0
