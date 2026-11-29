; mod_matrix.asm - exact dense linear algebra over a caller-supplied prime field.
;
; Pure library; caller-owned contexts and work buffers, no writable module
; state.  The modulus is a caller-supplied odd prime p < 2^32.  Products are
; formed in 64 bits and reduced before accumulation, so every result is exact
; for the admitted prime range.

format ELF64
use64

include 'mod_matrix.inc'

public mod_matrix_validate
public mod_matmul
public mod_rank_work
public mod_solve
public mod_freivalds

extrn mod_mul_u64
extrn mod_inv_u64

section '.text' executable

; ---------------------------------------------------------------------------
; mod_matrix_validate(rdi=ctx) -> eax 0 valid, 1 invalid
; ---------------------------------------------------------------------------
mod_matrix_validate:
    test rdi, rdi
    jz .bad
    mov r8d, [rdi + MOD_MATRIX_MODULUS]
    cmp r8d, 3
    jb .bad
    test r8d, 1
    jz .bad
    cmp dword [rdi + MOD_MATRIX_FLAGS], 1
    jne .bad
    mov rax, [rdi + MOD_MATRIX_ROWS]
    mov rcx, [rdi + MOD_MATRIX_COLS]
    mul rcx                             ; rdx:rax = rows*cols
    test rdx, rdx
    jnz .bad
    mov rcx, 0x3FFFFFFFFFFFFFFF         ; 4*count must be representable
    cmp rax, rcx
    ja .bad
    mov rcx, [rdi + MOD_MATRIX_DATA]
    test rax, rax
    jz .ok
    test rcx, rcx
    jz .bad
    xor edx, edx
.scan:
    mov r9d, [rcx + rdx*4]
    cmp r9, r8
    jae .bad
    inc rdx
    cmp rdx, rax
    jb .scan
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; ---------------------------------------------------------------------------
; mod_matmul(rdi=a, rsi=b, rdx=c) -> eax 0 ok, 1 invalid
;
; Persistent registers after setup:
;   rbx = a.data, rbp = b.data, r15 = c.data
;   r12 = m, r13 = k, r14 = n, r11 = p
; ---------------------------------------------------------------------------
mod_matmul:
    test rdi, rdi
    jz .bad0
    test rsi, rsi
    jz .bad0
    test rdx, rdx
    jz .bad0
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8                          ; keep calls 16-byte aligned
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx

    call mod_matrix_validate
    test eax, eax
    jnz .bad
    mov rdi, r13
    call mod_matrix_validate
    test eax, eax
    jnz .bad

    mov rax, [r12 + MOD_MATRIX_COLS]
    cmp rax, [r13 + MOD_MATRIX_ROWS]
    jne .bad
    mov rcx, [r12 + MOD_MATRIX_ROWS]
    cmp rcx, [r14 + MOD_MATRIX_ROWS]
    jne .bad
    mov rdx, [r13 + MOD_MATRIX_COLS]
    cmp rdx, [r14 + MOD_MATRIX_COLS]
    jne .bad
    mov r8d, [r12 + MOD_MATRIX_MODULUS]
    cmp r8d, [r13 + MOD_MATRIX_MODULUS]
    jne .bad
    cmp r8d, [r14 + MOD_MATRIX_MODULUS]
    jne .bad
    cmp dword [r14 + MOD_MATRIX_FLAGS], 1
    jne .bad

    mov rbx, [r12 + MOD_MATRIX_DATA]
    mov rbp, [r13 + MOD_MATRIX_DATA]
    mov r15, [r14 + MOD_MATRIX_DATA]

    mov rax, rcx
    mul rdx                             ; m*n
    test rdx, rdx
    jnz .bad
    mov rcx, 0x3FFFFFFFFFFFFFFF
    cmp rax, rcx
    ja .bad
    test rax, rax
    jz .ok                              ; empty output, nothing to write
    test r15, r15
    jz .bad
    ; c range [r15, r15+c_bytes)
    shl rax, 2
    lea r9, [r15 + rax]                 ; c_hi
    ; a range [rbx, rbx+4*m*k)
    mov rax, [r12 + MOD_MATRIX_ROWS]
    mov rcx, [r12 + MOD_MATRIX_COLS]
    mul rcx
    shl rax, 2
    lea r10, [rbx + rax]                ; a_hi
    cmp r15, r10
    jae .no_alias_a
    cmp rbx, r9
    jb .bad
.no_alias_a:
    ; b range [rbp, rbp+4*k*n)
    mov rax, [r13 + MOD_MATRIX_ROWS]
    mov rcx, [r13 + MOD_MATRIX_COLS]
    mul rcx
    shl rax, 2
    lea r10, [rbp + rax]                ; b_hi
    cmp r15, r10
    jae .no_alias_b
    cmp rbp, r9
    jb .bad
.no_alias_b:

    mov r11d, [r12 + MOD_MATRIX_MODULUS]
    mov r14, [r13 + MOD_MATRIX_COLS]    ; n
    mov r13, [r12 + MOD_MATRIX_COLS]    ; k
    mov r12, [r12 + MOD_MATRIX_ROWS]    ; m

    xor esi, esi                        ; i
.row:
    cmp rsi, r12
    jae .ok
    xor edi, edi                        ; j
.col:
    cmp rdi, r14
    jae .row_next
    xor r9d, r9d                        ; accumulator < p
    mov rcx, rsi
    imul rcx, r13                       ; i*k
    lea r10, [rbp + rdi*4]              ; &b[0][j]
    xor r8d, r8d                        ; kk
.term:
    cmp r8, r13
    jae .store
    mov eax, [rbx + rcx*4]
    mov edx, [r10]
    mul rdx                             ; product < 2^64, high half zero
    div r11
    add r9, rdx
    cmp r9, r11
    jb .term_next
    sub r9, r11
.term_next:
    inc rcx
    lea r10, [r10 + r14*4]
    inc r8
    jmp .term
.store:
    mov rax, rsi
    imul rax, r14
    add rax, rdi
    mov [r15 + rax*4], r9d
    inc rdi
    jmp .col
.row_next:
    inc rsi
    jmp .row

.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad0:
    mov eax, 1
    ret

; ---------------------------------------------------------------------------
; mod_rank_work(rdi=ctx, rsi=work, rdx=out_rank) -> eax 0/1
;
; Stack locals (rsp-relative), frame 72 bytes:
;   0 INV, 8 F, 16 J, 24 I, 32 PIVOT, 40 OUT
; Persistent: rbx=work, rbp=n, r12=p, r13=rank, r14=col, r15=m
; ---------------------------------------------------------------------------
MMR_INV   = 0
MMR_F     = 8
MMR_J     = 16
MMR_I     = 24
MMR_PIVOT = 32
MMR_OUT   = 40

mod_rank_work:
    test rdi, rdi
    jz .bad0
    test rdx, rdx
    jz .bad0
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 72
    mov [rsp + MMR_OUT], rdx
    mov r13, rdi

    call mod_matrix_validate
    test eax, eax
    jnz .bad

    mov r15, [r13 + MOD_MATRIX_ROWS]
    mov rbp, [r13 + MOD_MATRIX_COLS]
    mov r12d, [r13 + MOD_MATRIX_MODULUS]
    mov rbx, rsi
    mov rax, r15
    mul rbp                             ; rows*cols
    mov r9, rax
    test r9, r9
    jz .empty
    test rbx, rbx
    jz .bad
    mov r10, [r13 + MOD_MATRIX_DATA]
    mov r11, r9
    shl r11, 2
    lea rdx, [rbx + r11]                ; work_hi
    lea rcx, [r10 + r11]                ; data_hi
    cmp rbx, rcx
    jae .copy
    cmp r10, rdx
    jb .bad
.copy:
    xor r8d, r8d
.copy_loop:
    mov eax, [r10 + r8*4]
    mov [rbx + r8*4], eax
    inc r8
    cmp r8, r9
    jb .copy_loop

    xor r13d, r13d                      ; rank
    xor r14d, r14d                      ; col
.col_loop:
    cmp r14, rbp
    jae .done
    mov r8, r13
.pivot_find:
    cmp r8, r15
    jae .no_pivot
    mov rax, r8
    imul rax, rbp
    add rax, r14
    cmp dword [rbx + rax*4], 0
    jne .pivot_found
    inc r8
    jmp .pivot_find
.no_pivot:
    inc r14
    jmp .col_loop
.pivot_found:
    mov [rsp + MMR_PIVOT], r8
    cmp r8, r13
    je .swapped
    xor r9d, r9d
.swap_loop:
    cmp r9, rbp
    jae .swapped
    mov rax, r13
    imul rax, rbp
    add rax, r9
    mov rcx, r8
    imul rcx, rbp
    add rcx, r9
    mov edx, [rbx + rax*4]
    mov esi, [rbx + rcx*4]
    mov [rbx + rax*4], esi
    mov [rbx + rcx*4], edx
    inc r9
    jmp .swap_loop
.swapped:
    mov rax, r13
    imul rax, rbp
    add rax, r14
    mov edi, [rbx + rax*4]
    mov rsi, r12
    call mod_inv_u64
    cmp rax, -1
    je .bad
    mov [rsp + MMR_INV], rax

    lea rax, [r14 + 1]
    mov [rsp + MMR_J], rax
.normalize:
    mov r8, [rsp + MMR_J]
    cmp r8, rbp
    jae .normalized
    mov rax, r13
    imul rax, rbp
    add rax, r8
    mov edi, [rbx + rax*4]
    mov rsi, [rsp + MMR_INV]
    mov rdx, r12
    call mod_mul_u64
    mov r8, [rsp + MMR_J]
    mov rcx, r13
    imul rcx, rbp
    add rcx, r8
    mov [rbx + rcx*4], eax
    inc qword [rsp + MMR_J]
    jmp .normalize
.normalized:
    mov rax, r13
    imul rax, rbp
    add rax, r14
    mov dword [rbx + rax*4], 1

    lea rax, [r13 + 1]
    mov [rsp + MMR_I], rax
.elim_row:
    mov r9, [rsp + MMR_I]
    cmp r9, r15
    jae .elim_done
    mov rax, r9
    imul rax, rbp
    add rax, r14
    mov ecx, [rbx + rax*4]
    test ecx, ecx
    jz .elim_next
    mov [rsp + MMR_F], rcx
    lea rax, [r14 + 1]
    mov [rsp + MMR_J], rax
.elim_col:
    mov r8, [rsp + MMR_J]
    cmp r8, rbp
    jae .elim_row_done
    mov rax, r13
    imul rax, rbp
    add rax, r8
    mov edi, [rbx + rax*4]
    mov rsi, [rsp + MMR_F]
    mov rdx, r12
    call mod_mul_u64
    mov r9, rax                         ; t = f * pivot[j]
    mov r10, [rsp + MMR_I]
    mov rax, r10
    imul rax, rbp
    mov r8, [rsp + MMR_J]
    add rax, r8
    mov ecx, [rbx + rax*4]
    cmp rcx, r9
    jae .elim_sub
    add rcx, r12
.elim_sub:
    sub rcx, r9
    mov [rbx + rax*4], ecx
    inc qword [rsp + MMR_J]
    jmp .elim_col
.elim_row_done:
    mov r9, [rsp + MMR_I]
    mov rax, r9
    imul rax, rbp
    add rax, r14
    mov dword [rbx + rax*4], 0
.elim_next:
    inc qword [rsp + MMR_I]
    jmp .elim_row
.elim_done:
    inc r13
    inc r14
    jmp .col_loop

.done:
    mov rax, [rsp + MMR_OUT]
    mov [rax], r13
    xor eax, eax
    jmp .out
.empty:
    mov rax, [rsp + MMR_OUT]
    mov qword [rax], 0
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, 72
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad0:
    mov eax, 1
    ret

; ---------------------------------------------------------------------------
; mod_solve(rdi=a, rsi=b, rdx=x, rcx=work) -> eax 0 solved, 1 singular/invalid
;
; Stack locals, frame 120 bytes:
;   0 INV, 8 F, 16 J, 24 I, 32 A, 40 B, 48 XC, 56 WORK,
;   64 DA, 72 DB, 80 N2, 88 N2B, 96 WB, 104 PIVOT
; Persistent: rbx=work matrix, rbp=n, r12=p, r13=rhs scratch,
;             r14=x.data, r15=col
; ---------------------------------------------------------------------------
MMS_INV   = 0
MMS_F     = 8
MMS_J     = 16
MMS_I     = 24
MMS_A     = 32
MMS_B     = 40
MMS_XC    = 48
MMS_WORK  = 56
MMS_DA    = 64
MMS_DB    = 72
MMS_N2    = 80
MMS_N2B   = 88
MMS_WB    = 96
MMS_PIVOT = 104

mod_solve:
    test rdi, rdi
    jz .bad0
    test rsi, rsi
    jz .bad0
    test rdx, rdx
    jz .bad0
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 120
    mov [rsp + MMS_A], rdi
    mov [rsp + MMS_B], rsi
    mov [rsp + MMS_XC], rdx
    mov [rsp + MMS_WORK], rcx

    call mod_matrix_validate
    test eax, eax
    jnz .bad
    mov rdi, [rsp + MMS_B]
    call mod_matrix_validate
    test eax, eax
    jnz .bad

    mov r8, [rsp + MMS_A]
    mov rbp, [r8 + MOD_MATRIX_ROWS]
    cmp [r8 + MOD_MATRIX_COLS], rbp
    jne .bad
    mov r9, [rsp + MMS_B]
    cmp [r9 + MOD_MATRIX_ROWS], rbp
    jne .bad
    cmp qword [r9 + MOD_MATRIX_COLS], 1
    jne .bad
    mov r10, [rsp + MMS_XC]
    cmp dword [r10 + MOD_MATRIX_FLAGS], 1
    jne .bad
    cmp [r10 + MOD_MATRIX_ROWS], rbp
    jne .bad
    cmp qword [r10 + MOD_MATRIX_COLS], 1
    jne .bad
    mov r12d, [r8 + MOD_MATRIX_MODULUS]
    cmp [r9 + MOD_MATRIX_MODULUS], r12d
    jne .bad
    cmp [r10 + MOD_MATRIX_MODULUS], r12d
    jne .bad
    test rbp, rbp
    jz .ok

    mov rax, rbp
    mul rbp
    test rdx, rdx
    jnz .bad
    mov [rsp + MMS_N2], rax
    mov rcx, rax
    shl rcx, 2
    mov [rsp + MMS_N2B], rcx
    add rax, rbp
    jc .bad
    mov rcx, 0x3FFFFFFFFFFFFFFF
    cmp rax, rcx
    ja .bad
    shl rax, 2
    mov [rsp + MMS_WB], rax

    mov rbx, [rsp + MMS_WORK]
    test rbx, rbx
    jz .bad
    mov r8, [rsp + MMS_A]
    mov r9, [r8 + MOD_MATRIX_DATA]
    mov [rsp + MMS_DA], r9
    mov r8, [rsp + MMS_B]
    mov r9, [r8 + MOD_MATRIX_DATA]
    mov [rsp + MMS_DB], r9
    mov r8, [rsp + MMS_XC]
    mov r14, [r8 + MOD_MATRIX_DATA]
    test r14, r14
    jz .bad
    mov r13, rbx
    add r13, [rsp + MMS_N2B]

    mov r11, rbp
    shl r11, 2                          ; 4*n
    mov rax, rbx
    add rax, [rsp + MMS_WB]             ; work_hi
    mov r10, [rsp + MMS_DA]
    mov rcx, [rsp + MMS_N2B]
    add rcx, r10                        ; a_hi
    cmp rbx, rcx
    jae .ov1
    cmp r10, rax
    jb .bad
.ov1:
    mov r10, [rsp + MMS_DB]
    lea rcx, [r10 + r11]                ; b_hi
    cmp rbx, rcx
    jae .ov2
    cmp r10, rax
    jb .bad
.ov2:
    lea rcx, [r14 + r11]                ; x_hi
    cmp rbx, rcx
    jae .ov3
    cmp r14, rax
    jb .bad
.ov3:
    lea r9, [r14 + r11]                 ; x_hi again
    mov r10, [rsp + MMS_DA]
    mov rcx, [rsp + MMS_N2B]
    add rcx, r10                        ; a_hi
    cmp r14, rcx
    jae .ov4
    cmp r10, r9
    jb .bad
.ov4:
    mov r10, [rsp + MMS_DB]
    lea rcx, [r10 + r11]                ; b_hi
    cmp r14, rcx
    jae .ov5
    cmp r10, r9
    jb .bad
.ov5:

    mov r9, [rsp + MMS_N2]
    mov r10, [rsp + MMS_DA]
    xor r8d, r8d
.copy_a:
    mov eax, [r10 + r8*4]
    mov [rbx + r8*4], eax
    inc r8
    cmp r8, r9
    jb .copy_a
    mov r10, [rsp + MMS_DB]
    xor r8d, r8d
.copy_b:
    cmp r8, rbp
    jae .copy_b_done
    mov eax, [r10 + r8*4]
    mov [r13 + r8*4], eax
    inc r8
    jmp .copy_b
.copy_b_done:

    xor r15d, r15d
.col_loop:
    cmp r15, rbp
    jae .back_init
    mov r8, r15
.pivot_find:
    cmp r8, rbp
    jae .bad                            ; singular pivot column
    mov rax, r8
    imul rax, rbp
    add rax, r15
    cmp dword [rbx + rax*4], 0
    jne .pivot_found
    inc r8
    jmp .pivot_find
.pivot_found:
    mov [rsp + MMS_PIVOT], r8
    cmp r8, r15
    je .swapped
    xor r9d, r9d
.swap_loop:
    cmp r9, rbp
    jae .swap_rhs
    mov rax, r15
    imul rax, rbp
    add rax, r9
    mov rcx, r8
    imul rcx, rbp
    add rcx, r9
    mov edx, [rbx + rax*4]
    mov esi, [rbx + rcx*4]
    mov [rbx + rax*4], esi
    mov [rbx + rcx*4], edx
    inc r9
    jmp .swap_loop
.swap_rhs:
    mov rax, r15
    mov ecx, [r13 + rax*4]
    mov rdx, [rsp + MMS_PIVOT]
    mov esi, [r13 + rdx*4]
    mov [r13 + rax*4], esi
    mov [r13 + rdx*4], ecx
.swapped:
    mov rax, r15
    imul rax, rbp
    add rax, r15
    mov edi, [rbx + rax*4]
    mov rsi, r12
    call mod_inv_u64
    cmp rax, -1
    je .bad
    mov [rsp + MMS_INV], rax

    lea rax, [r15 + 1]
    mov [rsp + MMS_J], rax
.normalize:
    mov r8, [rsp + MMS_J]
    cmp r8, rbp
    jae .normalized
    mov rax, r15
    imul rax, rbp
    add rax, r8
    mov edi, [rbx + rax*4]
    mov rsi, [rsp + MMS_INV]
    mov rdx, r12
    call mod_mul_u64
    mov r8, [rsp + MMS_J]
    mov rcx, r15
    imul rcx, rbp
    add rcx, r8
    mov [rbx + rcx*4], eax
    inc qword [rsp + MMS_J]
    jmp .normalize
.normalized:
    mov rax, r15
    imul rax, rbp
    add rax, r15
    mov dword [rbx + rax*4], 1
    mov edi, [r13 + r15*4]
    mov rsi, [rsp + MMS_INV]
    mov rdx, r12
    call mod_mul_u64
    mov [r13 + r15*4], eax

    lea rax, [r15 + 1]
    mov [rsp + MMS_I], rax
.elim_row:
    mov r9, [rsp + MMS_I]
    cmp r9, rbp
    jae .elim_done
    mov rax, r9
    imul rax, rbp
    add rax, r15
    mov ecx, [rbx + rax*4]
    test ecx, ecx
    jz .elim_next
    mov [rsp + MMS_F], rcx
    lea rax, [r15 + 1]
    mov [rsp + MMS_J], rax
.elim_col:
    mov r8, [rsp + MMS_J]
    cmp r8, rbp
    jae .elim_row_done
    mov rax, r15
    imul rax, rbp
    add rax, r8
    mov edi, [rbx + rax*4]
    mov rsi, [rsp + MMS_F]
    mov rdx, r12
    call mod_mul_u64
    mov r9, rax
    mov r10, [rsp + MMS_I]
    mov rax, r10
    imul rax, rbp
    mov r8, [rsp + MMS_J]
    add rax, r8
    mov ecx, [rbx + rax*4]
    cmp rcx, r9
    jae .elim_sub
    add rcx, r12
.elim_sub:
    sub rcx, r9
    mov [rbx + rax*4], ecx
    inc qword [rsp + MMS_J]
    jmp .elim_col
.elim_row_done:
    mov r9, [rsp + MMS_I]
    mov rax, r9
    imul rax, rbp
    add rax, r15
    mov dword [rbx + rax*4], 0

    mov edi, [r13 + r15*4]
    mov rsi, [rsp + MMS_F]
    mov rdx, r12
    call mod_mul_u64
    mov r9, rax
    mov r10, [rsp + MMS_I]
    mov ecx, [r13 + r10*4]
    cmp rcx, r9
    jae .rhs_sub
    add rcx, r12
.rhs_sub:
    sub rcx, r9
    mov [r13 + r10*4], ecx
.elim_next:
    inc qword [rsp + MMS_I]
    jmp .elim_row
.elim_done:
    inc r15
    jmp .col_loop

.back_init:
    mov rax, rbp
    mov [rsp + MMS_I], rax
.back_row:
    cmp qword [rsp + MMS_I], 0
    je .ok
    dec qword [rsp + MMS_I]
    mov r9, [rsp + MMS_I]
    mov ecx, [r13 + r9*4]
    mov [rsp + MMS_F], rcx
    lea rax, [r9 + 1]
    mov [rsp + MMS_J], rax
.back_col:
    mov r8, [rsp + MMS_J]
    cmp r8, rbp
    jae .back_store
    mov r10, [rsp + MMS_I]
    mov rax, r10
    imul rax, rbp
    add rax, r8
    mov edi, [rbx + rax*4]
    mov esi, [r14 + r8*4]
    mov rdx, r12
    call mod_mul_u64
    mov r9, rax
    mov rcx, [rsp + MMS_F]
    cmp rcx, r9
    jae .back_sub
    add rcx, r12
.back_sub:
    sub rcx, r9
    mov [rsp + MMS_F], rcx
    inc qword [rsp + MMS_J]
    jmp .back_col
.back_store:
    mov r9, [rsp + MMS_I]
    mov rcx, [rsp + MMS_F]
    mov [r14 + r9*4], ecx
    jmp .back_row

.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, 120
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad0:
    mov eax, 1
    ret

; ---------------------------------------------------------------------------
; mod_freivalds(rdi=a, rsi=b, rdx=c, rcx=rvec, r8=scratch) -> eax 0/1
;
; Stack locals, frame 120 bytes:
;   0 A, 8 B, 16 C, 24 RV, 32 SC, 40 M, 48 K, 56 N, 64 P,
;   72 T, 80 U, 88 V, 96 REQ
; Persistent in the arithmetic loops:
;   rbx=b.data, rbp=a.data, r12=c.data, r13=t, r14=u, r15=v,
;   r10=rvec, r11=p
; ---------------------------------------------------------------------------
FR_A   = 0
FR_B   = 8
FR_C   = 16
FR_RV  = 24
FR_SC  = 32
FR_M   = 40
FR_K   = 48
FR_N   = 56
FR_P   = 64

mod_freivalds:
    test rdi, rdi
    jz .bad0
    test rsi, rsi
    jz .bad0
    test rdx, rdx
    jz .bad0
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 120
    mov [rsp + FR_A], rdi
    mov [rsp + FR_B], rsi
    mov [rsp + FR_C], rdx
    mov [rsp + FR_RV], rcx
    mov [rsp + FR_SC], r8

    call mod_matrix_validate
    test eax, eax
    jnz .bad
    mov rdi, [rsp + FR_B]
    call mod_matrix_validate
    test eax, eax
    jnz .bad
    mov rdi, [rsp + FR_C]
    call mod_matrix_validate
    test eax, eax
    jnz .bad

    mov r8, [rsp + FR_A]
    mov rax, [r8 + MOD_MATRIX_ROWS]
    mov [rsp + FR_M], rax
    mov rax, [r8 + MOD_MATRIX_COLS]
    mov [rsp + FR_K], rax
    mov r9, [rsp + FR_B]
    cmp [r9 + MOD_MATRIX_ROWS], rax
    jne .bad
    mov rax, [r9 + MOD_MATRIX_COLS]
    mov [rsp + FR_N], rax
    mov r10, [rsp + FR_C]
    mov rcx, [rsp + FR_M]
    cmp [r10 + MOD_MATRIX_ROWS], rcx
    jne .bad
    cmp [r10 + MOD_MATRIX_COLS], rax
    jne .bad
    mov r11d, [r8 + MOD_MATRIX_MODULUS]
    cmp [r9 + MOD_MATRIX_MODULUS], r11d
    jne .bad
    cmp [r10 + MOD_MATRIX_MODULUS], r11d
    jne .bad
    mov [rsp + FR_P], r11

    cmp qword [rsp + FR_M], 0
    je .accept
    cmp qword [rsp + FR_N], 0
    je .accept

    mov r14, [rsp + FR_RV]
    test r14, r14
    jz .bad

    mov rax, [rsp + FR_K]
    mov rcx, [rsp + FR_M]
    add rcx, rcx
    jc .bad
    add rax, rcx
    jc .bad
    mov rdx, 0x3FFFFFFFFFFFFFFF
    cmp rax, rdx
    ja .bad
    mov r15, [rsp + FR_SC]
    test r15, r15
    jz .bad

    mov rbx, [rsp + FR_B]
    mov rbx, [rbx + MOD_MATRIX_DATA]
    mov rbp, [rsp + FR_A]
    mov rbp, [rbp + MOD_MATRIX_DATA]
    mov r12, [rsp + FR_C]
    mov r12, [r12 + MOD_MATRIX_DATA]
    mov r10, r14                        ; rvec
    mov r11, [rsp + FR_P]
    mov r13, r15                        ; t
    mov rax, [rsp + FR_K]
    shl rax, 2
    lea r14, [r15 + rax]                ; u
    mov rax, [rsp + FR_M]
    shl rax, 2
    lea r15, [r14 + rax]                ; v

    ; t = B * rvec  (k entries)
    xor esi, esi
.t_row:
    cmp rsi, [rsp + FR_K]
    jae .t_done
    mov rax, rsi
    imul rax, [rsp + FR_N]
    shl rax, 2
    lea r8, [rbx + rax]
    xor r9d, r9d
    xor edi, edi
.t_col:
    cmp rdi, [rsp + FR_N]
    jae .t_store
    mov eax, [r8 + rdi*4]
    mov edx, [r10 + rdi*4]
    mul rdx
    div r11
    add r9, rdx
    cmp r9, r11
    jb .t_next
    sub r9, r11
.t_next:
    inc rdi
    jmp .t_col
.t_store:
    mov [r13 + rsi*4], r9d
    inc rsi
    jmp .t_row
.t_done:

    ; u = A * t  (m entries)
    xor esi, esi
.u_row:
    cmp rsi, [rsp + FR_M]
    jae .u_done
    mov rax, rsi
    imul rax, [rsp + FR_K]
    shl rax, 2
    lea r8, [rbp + rax]
    xor r9d, r9d
    xor edi, edi
.u_col:
    cmp rdi, [rsp + FR_K]
    jae .u_store
    mov eax, [r8 + rdi*4]
    mov edx, [r13 + rdi*4]
    mul rdx
    div r11
    add r9, rdx
    cmp r9, r11
    jb .u_next
    sub r9, r11
.u_next:
    inc rdi
    jmp .u_col
.u_store:
    mov [r14 + rsi*4], r9d
    inc rsi
    jmp .u_row
.u_done:

    ; v = C * rvec  (m entries)
    xor esi, esi
.v_row:
    cmp rsi, [rsp + FR_M]
    jae .compare
    mov rax, rsi
    imul rax, [rsp + FR_N]
    shl rax, 2
    lea r8, [r12 + rax]
    xor r9d, r9d
    xor edi, edi
.v_col:
    cmp rdi, [rsp + FR_N]
    jae .v_store
    mov eax, [r8 + rdi*4]
    mov edx, [r10 + rdi*4]
    mul rdx
    div r11
    add r9, rdx
    cmp r9, r11
    jb .v_next
    sub r9, r11
.v_next:
    inc rdi
    jmp .v_col
.v_store:
    mov [r15 + rsi*4], r9d
    inc rsi
    jmp .v_row

.compare:
    xor esi, esi
.cmp_loop:
    cmp rsi, [rsp + FR_M]
    jae .accept
    mov eax, [r14 + rsi*4]
    cmp eax, [r15 + rsi*4]
    jne .reject
    inc rsi
    jmp .cmp_loop

.accept:
    xor eax, eax
    jmp .out
.reject:
    mov eax, 1
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, 120
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad0:
    mov eax, 1
    ret
