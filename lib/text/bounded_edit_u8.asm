; bounded_edit_u8.asm - bounded Levenshtein distance with banded DP and
; single-word Myers bit vectors.

format ELF64
use64

include 'bounded_edit_u8.inc'

public bounded_edit_u8

section '.text' executable

; bounded_edit_u8(rdi=context) -> eax
bounded_edit_u8:
    test rdi, rdi
    jz .bad_early
    cmp qword [rdi + BEDIT_ALEN], 0
    je .a_ok
    cmp qword [rdi + BEDIT_A], 0
    je .bad_early
.a_ok:
    cmp qword [rdi + BEDIT_BLEN], 0
    je .b_ok
    cmp qword [rdi + BEDIT_B], 0
    je .bad_early
.b_ok:

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 144
    mov r12, rdi
    mov r13, [r12 + BEDIT_A]
    mov r15, [r12 + BEDIT_ALEN]
    mov r14, [r12 + BEDIT_B]
    mov rbp, [r12 + BEDIT_BLEN]
    mov [rsp + 96], rbp          ; m
    mov [rsp + 104], r15         ; n
    mov rbx, [r12 + BEDIT_MAXDIST]

    ; cap = min(maximum, max(n, m)).
    mov rax, r15
    cmp rbp, rax
    jbe .max_ok
    mov rax, rbp
.max_ok:
    cmp rbx, rax
    jbe .cap_ok
    mov rbx, rax
.cap_ok:
    mov [rsp + 112], rbx

    ; minlen == 0: the distance is the longer length.
    mov rcx, r15
    cmp rbp, rcx
    jae .min_ok
    mov rcx, rbp
.min_ok:
    test rcx, rcx
    jz .empty_case

    ; |n-m| > cap proves the bound is exceeded.
    mov rdx, r15
    sub rdx, rbp
    jns .diff_ok
    neg rdx
.diff_ok:
    cmp rdx, rbx
    ja .over

    cmp rcx, BEDIT_BITVEC_LIMIT
    jbe .bitvec_setup
    jmp .banded_setup

.empty_case:
    mov rax, r15
    cmp rbp, rax
    jbe .empty_len
    mov rax, rbp
.empty_len:
    jmp .finish

; ---------------------------------------------------------------- bit vector
.bitvec_setup:
    mov r8, [r12 + BEDIT_WORK]
    mov rax, [r12 + BEDIT_WORKCAP]
    test r8, r8
    jz .ework
    cmp rax, BEDIT_BITVEC_BYTES
    jb .ework

    ; Use the shorter input as the bit-vector pattern.
    cmp rbp, r15
    jbe .ordered
    xchg r13, r14
    xchg r15, rbp
.ordered:
    mov [rsp + 104], r15         ; text length
    mov [rsp + 96], rbp          ; pattern length

    ; Clear and build the 256-entry character bit table.
    mov rdi, r8
    xor eax, eax
    mov ecx, 256
    rep stosq
    xor ecx, ecx
.build_table:
    cmp rcx, rbp
    jae .table_done
    movzx edx, byte [r14 + rcx]
    mov rax, 1
    shl rax, cl
    or [r8 + rdx*8], rax
    inc rcx
    jmp .build_table
.table_done:

    ; full mask and top bit.
    mov rax, -1
    cmp rbp, 64
    je .full_done
    mov rax, 1
    mov rcx, rbp
    shl rax, cl
    dec rax
.full_done:
    mov [rsp + 120], rax
    mov rcx, rbp
    dec rcx
    mov rdx, 1
    shl rdx, cl
    mov [rsp + 128], rdx

    mov r9, rax                  ; VP
    xor r10, r10                 ; VN
    mov r11, rbp                 ; score
    xor edi, edi
.bit_loop:
    cmp rdi, r15
    jae .bit_done
    movzx esi, byte [r13 + rdi]
    mov rax, [r8 + rsi*8]
    or rax, r10                  ; X
    mov rcx, rax
    and rcx, r9
    mov rdx, r9
    add rdx, rcx
    xor rdx, r9
    or rdx, rax                  ; D0

    mov rcx, rdx
    or rcx, r9
    not rcx
    or rcx, r10
    and rcx, [rsp + 120]         ; HP
    mov rsi, rdx
    and rsi, r9                  ; HN

    test rcx, [rsp + 128]
    jz .no_score_inc
    inc r11
    jmp .score_done
.no_score_inc:
    test rsi, [rsp + 128]
    jz .score_done
    dec r11
.score_done:
    shl rcx, 1
    or rcx, 1
    and rcx, [rsp + 120]         ; X' = (HP<<1 | 1)
    shl rsi, 1
    and rsi, [rsp + 120]         ; (HN<<1)
    mov rax, rdx
    or rax, rcx
    not rax
    and rax, [rsp + 120]
    or rsi, rax
    mov r9, rsi                  ; VP
    mov r10, rcx
    and r10, rdx                 ; VN = X' & D0
    inc rdi
    jmp .bit_loop
.bit_done:
    mov rax, r11
    jmp .finish

; -------------------------------------------------------------------- banded
.banded_setup:
    ; size = 2*cap+3, required = 2*size*8.
    mov rax, rbx
    shl rax, 1
    jc .bad
    add rax, 3
    jc .bad
    mov [rsp + 32], rax          ; size
    shl rax, 4                   ; 2 rows * 8 bytes
    jc .bad
    mov rcx, [r12 + BEDIT_WORKCAP]
    cmp rcx, rax
    jb .ework
    mov r8, [r12 + BEDIT_WORK]
    test r8, r8
    jz .ework
    mov [rsp + 8], r8            ; work
    lea rax, [rbx + 1]
    mov [rsp + 24], rax          ; offset
    mov [rsp + 40], rax          ; INF = cap+1
    mov rdi, r8
    mov rcx, [rsp + 32]
    mov rax, [rsp + 40]
    rep stosq
    mov rax, [rsp + 32]
    shl rax, 3
    add rdi, rax                 ; second row
    mov rcx, [rsp + 32]
    mov rax, [rsp + 40]
    rep stosq
    mov [rsp + 48], r8           ; prev
    mov rax, [rsp + 32]
    shl rax, 3
    add rax, r8
    mov [rsp + 56], rax          ; cur

    ; Base row: D[0][j] = j for j <= min(cap, m).
    xor rcx, rcx
.init_row:
    cmp rcx, rbx
    ja .init_done
    cmp rcx, rbp
    ja .init_done
    mov rax, [rsp + 24]
    add rax, rcx
    mov rdi, [rsp + 48]
    mov [rdi + rax*8], rcx
    inc rcx
    jmp .init_row
.init_done:

    mov qword [rsp + 64], 1      ; i
.band_outer:
    mov rax, [rsp + 64]
    cmp rax, [rsp + 104]
    ja .band_done

    ; lo = max(-cap, -i)
    mov rcx, rbx
    neg rcx
    mov rdx, [rsp + 64]
    neg rdx
    cmp rdx, rcx
    jge .lo_ok
    mov rdx, rcx
.lo_ok:
    mov [rsp + 72], rdx
    ; hi = min(cap, m-i)
    mov rcx, [rsp + 96]
    sub rcx, [rsp + 64]
    mov rdx, rbx
    cmp rdx, rcx
    jle .hi_ok
    mov rdx, rcx
.hi_ok:
    mov [rsp + 80], rdx

    ; cur[offset+lo-1] = INF.
    mov rax, [rsp + 24]
    add rax, [rsp + 72]
    dec rax
    mov rdi, [rsp + 56]
    mov rcx, [rsp + 40]
    mov [rdi + rax*8], rcx

    mov r8, [rsp + 72]           ; d
.band_d:
    cmp r8, [rsp + 80]
    jg .band_d_done
    mov r9, [rsp + 24]
    add r9, r8                   ; idx
    mov r10, [rsp + 64]
    add r10, r8                  ; j

    ; Diagonal cost, forced to INF at j == 0.
    mov rdx, [rsp + 40]
    test r10, r10
    jz .cost_done
    mov rax, [rsp + 64]
    dec rax
    movzx ecx, byte [r13 + rax]
    mov rax, r10
    dec rax
    xor edx, edx
    cmp cl, [r14 + rax]
    setne dl
    movzx edx, dl
.cost_done:

    ; up = prev[idx+1] + 1
    mov rdi, [rsp + 48]
    mov rax, [rdi + r9*8 + 8]
    inc rax
    mov rcx, [rsp + 40]
    cmp rax, rcx
    jbe .up_ok
    mov rax, rcx
.up_ok:
    mov r11, rax
    ; diag = prev[idx] + cost
    mov rax, [rdi + r9*8]
    add rax, rdx
    mov rcx, [rsp + 40]
    cmp rax, rcx
    jbe .diag_ok
    mov rax, rcx
.diag_ok:
    cmp rax, r11
    cmovb r11, rax
    ; left = cur[idx-1] + 1
    mov rdi, [rsp + 56]
    mov rax, [rdi + r9*8 - 8]
    inc rax
    mov rcx, [rsp + 40]
    cmp rax, rcx
    jbe .left_ok
    mov rax, rcx
.left_ok:
    cmp rax, r11
    cmovb r11, rax
    mov [rdi + r9*8], r11
    inc r8
    jmp .band_d
.band_d_done:
    ; cur[offset+hi+1] = INF.
    mov rax, [rsp + 24]
    add rax, [rsp + 80]
    inc rax
    mov rdi, [rsp + 56]
    mov rcx, [rsp + 40]
    mov [rdi + rax*8], rcx
    ; Swap rows.
    mov rax, [rsp + 48]
    mov rcx, [rsp + 56]
    mov [rsp + 48], rcx
    mov [rsp + 56], rax
    inc qword [rsp + 64]
    jmp .band_outer

.band_done:
    mov rax, [rsp + 24]
    add rax, [rsp + 96]
    sub rax, [rsp + 104]         ; offset + (m-n)
    mov rdi, [rsp + 48]
    mov rax, [rdi + rax*8]
    jmp .finish

; ------------------------------------------------------------------ results
.finish:
    cmp rax, rbx
    jbe .finish_ok
.over:
    mov rcx, rbx
    inc rcx
    mov [r12 + BEDIT_RESULT], rcx
    mov eax, BEDIT_EOVER
    jmp .out
.finish_ok:
    mov [r12 + BEDIT_RESULT], rax
    xor eax, eax
    jmp .out
.ework:
    mov eax, BEDIT_EWORK
    jmp .out
.bad:
    mov eax, BEDIT_EINVAL
.out:
    add rsp, 144
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad_early:
    mov eax, BEDIT_EINVAL
    ret
