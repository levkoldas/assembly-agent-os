; wfa_i32.asm - bounded affine-gap alignment with integer costs.
;
; Exact Gotoh three-state recurrence evaluated over a diagonal band.  The
; band radius doubles from the unavoidable length difference until the
; returned optimum is certifiably inside the band; a cost-s path cannot
; leave diagonals [-s, s] because every gap base costs at least one.  The
; caller supplies both the two-row frontier and the output record, so the
; routine performs no allocation and keeps no global state.

format ELF64
use64

include 'wfa_i32.inc'

public wfa_i32_work_bytes
public wfa_i32_align

WFA_INF = 0x7fffffffffffffff

section '.text' executable

; ---------------------------------------------------------------------------
; wfa_i32_work_bytes(rdi=qlen, rsi=tlen) -> rax required bytes or zero.
wfa_i32_work_bytes:
    cmp rdi, WFA_MAX_LEN
    ja .bad
    cmp rsi, WFA_MAX_LEN
    ja .bad
    mov rax, rdi
    cmp rax, rsi
    cmova rax, rsi                  ; min(qlen, tlen)
    inc rax                         ; one more frontier cell
    imul rax, WFA_ROWS * WFA_STATES * WFA_ENTRY
    add rax, W_HEADER
    jc .bad
    ret
.bad:
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
; wfa_i32_align(rdi=query, rsi=qlen, rdx=target, rcx=tlen,
;               r8=scoring, r9=work) -> rax status
L_LIMIT       = 0
L_MATCH       = 8
L_MISMATCH    = 16
L_OPENEXT     = 24
L_EXTEND      = 32
L_SWAPPED     = 40
L_ROWB        = 48
L_PREV        = 56
L_CUR         = 64
L_B           = 72
L_PJLO        = 80
L_PJHI        = 88
L_CJLO        = 96
L_CJHI        = 104
L_I           = 112
L_ROW         = 120
L_BMAX        = 128
L_INF         = 136
L_QPTR        = 144
L_TPTR        = 152
L_QLEN        = 160
L_TLEN        = 168
L_FLAG        = 176
L_FRAME       = 208

wfa_i32_align:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, L_FRAME

    mov [rsp+L_QPTR], rdi
    mov [rsp+L_QLEN], rsi
    mov [rsp+L_TPTR], rdx
    mov [rsp+L_TLEN], rcx
    mov r14, r9
    mov rax, WFA_INF
    mov [rsp+L_INF], rax

    test r9, r9
    jz .st_invalid
    test r8, r8
    jz .st_invalid
    cmp rsi, WFA_MAX_LEN
    ja .st_overflow
    cmp rcx, WFA_MAX_LEN
    ja .st_overflow

    ; Scoring record: all costs non-negative, extend at least one.
    mov eax, [r8 + SC_MATCH]
    test eax, eax
    js .st_invalid
    mov [rsp+L_MATCH], rax
    mov eax, [r8 + SC_MISMATCH]
    test eax, eax
    js .st_invalid
    mov [rsp+L_MISMATCH], rax
    mov eax, [r8 + SC_GAP_OPEN]
    test eax, eax
    js .st_invalid
    mov [rsp+L_OPENEXT], rax        ; temporarily gap_open
    mov eax, [r8 + SC_GAP_EXTEND]
    test eax, eax
    js .st_invalid
    mov [rsp+L_EXTEND], rax
    add [rsp+L_OPENEXT], rax        ; gap_open + gap_extend

    ; Null data pointers are only legal for empty strings.
    test rsi, rsi
    jz .q_ok
    test rdi, rdi
    jz .st_invalid
.q_ok:
    test rcx, rcx
    jz .t_ok
    test rdx, rdx
    jz .st_invalid
.t_ok:

    ; Required work size depends only on min(qlen, tlen).
    mov rax, rsi
    cmp rax, rcx
    cmova rax, rcx
    inc rax
    mov [rsp+L_ROW], rax
    imul rax, WFA_ROWS * WFA_STATES * WFA_ENTRY
    add rax, W_HEADER
    mov [r14 + W_WORK_BYTES], rax
    cmp [r14 + W_CAPACITY], rax
    jb .st_work

    mov eax, [r14 + W_SCORE_LIMIT]
    test eax, eax
    js .st_invalid
    cmp rax, WFA_MAX_LIMIT
    ja .st_invalid
    mov [rsp+L_LIMIT], rax

    ; Internal orientation: n >= m, so the frontier row is the short side.
    mov rax, [rsp+L_QLEN]
    mov rcx, [rsp+L_TLEN]
    cmp rax, rcx
    jb .swap
    mov r12, [rsp+L_QPTR]           ; internal query
    mov r13, [rsp+L_TPTR]           ; internal target
    mov r15, rax                    ; n
    mov rbx, rcx                    ; m
    mov qword [rsp+L_SWAPPED], 0
    jmp .oriented
.swap:
    mov r12, [rsp+L_TPTR]
    mov r13, [rsp+L_QPTR]
    mov r15, rcx
    mov rbx, rax
    mov qword [rsp+L_SWAPPED], 1
.oriented:

    ; Empty/empty is the trivial zero-cost alignment.
    test r15, r15
    jnz .nonempty
    test rbx, rbx
    jnz .nonempty
    mov dword [r14 + W_SCORE], 0
    mov qword [r14 + W_MATCHES], 0
    mov qword [r14 + W_MISMATCHES], 0
    mov qword [r14 + W_INSERTIONS], 0
    mov qword [r14 + W_DELETIONS], 0
    mov qword [r14 + W_GAP_RUNS], 0
    xor eax, eax
    jmp .done
.nonempty:

    ; Band setup.
    mov rax, r15
    sub rax, rbx                    ; diagonal displacement (>= 0)
    mov rcx, [rsp+L_EXTEND]
    cmp rcx, 0
    je .full_band
    ; Every gap base costs at least one, so a cost <= limit path stays in
    ; diagonals [-limit, limit].
    mov rdx, [rsp+L_LIMIT]
    cmp rax, rdx
    ja .st_limit                    ; length difference alone exceeds limit
    mov [rsp+L_B], rax              ; start at the unavoidable radius
    cmp rdx, rax
    cmovb rdx, rax                  ; max(limit, diff)
    cmp rdx, r15
    cmova rdx, r15                  ; min(n, ...)
    mov [rsp+L_BMAX], rdx
    jmp .pass_init
.full_band:
    mov [rsp+L_B], r15
    mov [rsp+L_BMAX], r15

; ---------------------------------------------------------------------------
.pass_init:
    ; rowbytes = row * 32.
    mov rax, [rsp+L_ROW]
    shl rax, 5
    mov [rsp+L_ROWB], rax

    ; prev/cur bases (two rows of three state arrays).
    lea rax, [r14 + W_FRONTIER]
    mov [rsp+L_PREV], rax
    mov rcx, [rsp+L_ROWB]
    imul rcx, WFA_STATES
    add rax, rcx
    mov [rsp+L_CUR], rax

    mov qword [rsp+L_PJLO], 0
    mov rax, [rsp+L_B]
    cmp rax, rbx
    cmova rax, rbx
    mov [rsp+L_PJHI], rax           ; min(m, B)

    ; Clear the initial band of the previous row to infinity.
    mov rdi, [rsp+L_PREV]
    mov rcx, [rsp+L_ROWB]
    mov rsi, [rsp+L_PJHI]
    inc rsi                         ; cells 0 .. jhi
    xor edx, edx                    ; j
.init_clear:
    cmp rdx, rsi
    jae .init_clear_done
    mov rax, [rsp+L_INF]
    mov r8, rdx
    shl r8, 5
    lea r9, [rdi + r8]
    mov [r9], rax
    add r9, rcx
    mov [r9], rax
    add r9, rcx
    mov [r9], rax
    inc rdx
    jmp .init_clear
.init_clear_done:

    ; Origin M[0][0] = 0 with zero counts.
    mov rdi, [rsp+L_PREV]
    mov qword [rdi + WE_SCORE], 0
    mov qword [rdi + WE_MATCHES], 0
    mov qword [rdi + WE_MISMATCHES], 0
    mov qword [rdi + WE_INSERTIONS], 0
    mov qword [rdi + WE_DELETIONS], 0
    mov qword [rdi + WE_GAP_RUNS], 0

    ; D[0][j] for j >= 1: one insertion run, cost open + j*extend.
    mov rdx, 1
    mov rsi, [rsp+L_PJHI]
    mov rcx, [rsp+L_ROWB]
    mov r9, [rsp+L_EXTEND]
    mov r10, [rsp+L_OPENEXT]
    sub r10, r9                     ; gap_open
.init_d:
    cmp rdx, rsi
    ja .init_d_done
    mov r8, rdx
    shl r8, 5
    mov rax, rdx
    imul rax, r9
    add rax, r10
    lea r11, [rdi + r8]             ; prevD[j]
    add r11, rcx
    add r11, rcx
    mov [r11 + WE_SCORE], rax
    mov qword [r11 + WE_MATCHES], 0
    mov qword [r11 + WE_MISMATCHES], 0
    mov qword [r11 + WE_INSERTIONS], 0
    mov qword [r11 + WE_DELETIONS], 0
    mov dword [r11 + WE_GAP_RUNS], 1
    mov dword [r11 + WE_INSERTIONS], edx
    inc rdx
    jmp .init_d
.init_d_done:

    mov qword [rsp+L_I], 1

; ---------------------------------------------------------------------------
.row_loop:
    mov rax, [rsp+L_I]
    cmp rax, r15
    ja .rows_done

    ; cur_jlo = max(0, i-B), cur_jhi = min(m, i+B).
    mov rcx, [rsp+L_B]
    xor rdx, rdx
    cmp rax, rcx
    jbe .cjlo_zero
    mov rdx, rax
    sub rdx, rcx
.cjlo_zero:
    mov [rsp+L_CJLO], rdx
    lea rdx, [rax + rcx]
    cmp rdx, rbx
    cmova rdx, rbx
    mov [rsp+L_CJHI], rdx

    mov rsi, [rsp+L_CJLO]
    mov rdi, rsi
    shl rdi, 5                      ; byte offset of j
    mov r10, [rsp+L_CUR]

.j_loop:
    mov rax, [rsp+L_CJHI]
    cmp rsi, rax
    ja .row_done

    ; ---------------- M state ----------------
    test rsi, rsi
    jz .m_inf
    mov r11, [rsp+L_PREV]
    add r11, rdi
    sub r11, WFA_ENTRY              ; prevM[j-1]
    mov rcx, [rsp+L_ROWB]
    mov r9, [r11 + WE_SCORE]        ; best score
    mov r8, r11                     ; chosen source
    mov rax, [r11 + rcx + WE_SCORE] ; prevI[j-1]
    cmp rax, r9
    jae .m_cmp_d
    mov r9, rax
    lea r8, [r11 + rcx]
.m_cmp_d:
    mov rax, [r11 + rcx*2 + WE_SCORE]
    cmp rax, r9
    jae .m_have
    mov r9, rax
    lea r8, [r11 + rcx*2]
.m_have:
    cmp r9, [rsp+L_INF]
    je .m_inf
    ; Substitution cost at (i-1, j-1).
    mov rax, [rsp+L_I]
    dec rax
    mov rdx, rsi
    dec rdx
    movzx ecx, byte [r12 + rax]
    cmp cl, [r13 + rdx]
    je .m_match
    add r9, [rsp+L_MISMATCH]
    mov dword [rsp+L_FLAG], 0
    jmp .m_write
.m_match:
    add r9, [rsp+L_MATCH]
    mov dword [rsp+L_FLAG], 1
.m_write:
    mov rdx, rdi
    add rdx, r10                    ; curM[j]
    mov rax, [r8 + WE_SCORE]
    mov [rdx + WE_SCORE], rax
    mov rax, [r8 + 8]
    mov [rdx + 8], rax
    mov rax, [r8 + 16]
    mov [rdx + 16], rax
    mov rax, [r8 + 24]
    mov [rdx + 24], rax
    mov [rdx + WE_SCORE], r9
    cmp dword [rsp+L_FLAG], 0
    je .m_inc_mis
    inc dword [rdx + WE_MATCHES]
    jmp .m_done
.m_inc_mis:
    inc dword [rdx + WE_MISMATCHES]
.m_done:
    jmp .do_i
.m_inf:
    mov rax, [rsp+L_INF]
    mov [r10 + rdi + WE_SCORE], rax

; ---------------- I state (gap in target, consume query) ----------------
.do_i:
    mov r11, [rsp+L_PREV]
    add r11, rdi                    ; prevM[j]
    mov rcx, [rsp+L_ROWB]
    ; Sources above prev_jhi are outside the band and unreachable.
    cmp rsi, [rsp+L_PJHI]
    ja .i_inf
    mov rax, [r11 + WE_SCORE]
    cmp rax, [rsp+L_INF]
    je .i_try_prev_i
    add rax, [rsp+L_OPENEXT]
    mov r9, rax
    mov r8, r11
    mov dword [rsp+L_FLAG], 1       ; from M (new run)
    jmp .i_cmp
.i_try_prev_i:
    mov r9, [rsp+L_INF]
.i_cmp:
    mov rdx, [r11 + rcx + WE_SCORE] ; prevI[j]
    cmp rdx, [rsp+L_INF]
    je .i_chosen
    add rdx, [rsp+L_EXTEND]
    cmp rdx, r9
    jae .i_chosen
    mov r9, rdx
    lea r8, [r11 + rcx]
    mov dword [rsp+L_FLAG], 0
.i_chosen:
    cmp r9, [rsp+L_INF]
    je .i_inf
    mov rdx, rdi
    add rdx, r10
    add rdx, [rsp+L_ROWB]           ; curI[j]
    mov rax, [r8 + WE_SCORE]
    mov [rdx + WE_SCORE], rax
    mov rax, [r8 + 8]
    mov [rdx + 8], rax
    mov rax, [r8 + 16]
    mov [rdx + 16], rax
    mov rax, [r8 + 24]
    mov [rdx + 24], rax
    mov [rdx + WE_SCORE], r9
    inc dword [rdx + WE_DELETIONS]
    cmp dword [rsp+L_FLAG], 0
    je .i_done
    inc dword [rdx + WE_GAP_RUNS]
    jmp .i_done
.i_inf:
    mov rax, [rsp+L_INF]
    mov rdx, rdi
    add rdx, r10
    add rdx, [rsp+L_ROWB]
    mov [rdx + WE_SCORE], rax
.i_done:

; ---------------- D state (gap in query, consume target) ----------------
    test rsi, rsi
    jz .d_inf
    cmp rsi, [rsp+L_CJLO]
    jbe .d_inf
    mov r11, rdi
    add r11, r10
    sub r11, WFA_ENTRY              ; curM[j-1]
    mov rcx, [rsp+L_ROWB]
    mov rax, [r11 + WE_SCORE]
    cmp rax, [rsp+L_INF]
    je .d_try_prev_d
    add rax, [rsp+L_OPENEXT]
    mov r9, rax
    mov r8, r11
    mov dword [rsp+L_FLAG], 1
    jmp .d_cmp
.d_try_prev_d:
    mov r9, [rsp+L_INF]
.d_cmp:
    mov rdx, [r11 + rcx*2 + WE_SCORE] ; curD[j-1]
    cmp rdx, [rsp+L_INF]
    je .d_chosen
    add rdx, [rsp+L_EXTEND]
    cmp rdx, r9
    jae .d_chosen
    mov r9, rdx
    lea r8, [r11 + rcx*2]
    mov dword [rsp+L_FLAG], 0
.d_chosen:
    cmp r9, [rsp+L_INF]
    je .d_inf
    mov rdx, rdi
    add rdx, r10
    add rdx, rcx
    add rdx, rcx                    ; curD[j]
    mov rax, [r8 + WE_SCORE]
    mov [rdx + WE_SCORE], rax
    mov rax, [r8 + 8]
    mov [rdx + 8], rax
    mov rax, [r8 + 16]
    mov [rdx + 16], rax
    mov rax, [r8 + 24]
    mov [rdx + 24], rax
    mov [rdx + WE_SCORE], r9
    inc dword [rdx + WE_INSERTIONS]
    cmp dword [rsp+L_FLAG], 0
    je .d_done
    inc dword [rdx + WE_GAP_RUNS]
    jmp .d_done
.d_inf:
    mov rax, [rsp+L_INF]
    mov rdx, rdi
    add rdx, r10
    add rdx, [rsp+L_ROWB]
    add rdx, [rsp+L_ROWB]           ; curD[j]
    mov [rdx + WE_SCORE], rax
.d_done:

    inc rsi
    add rdi, WFA_ENTRY
    jmp .j_loop

.row_done:
    ; Swap previous and current rows.
    mov rax, [rsp+L_PREV]
    mov rcx, [rsp+L_CUR]
    mov [rsp+L_PREV], rcx
    mov [rsp+L_CUR], rax
    mov rax, [rsp+L_CJLO]
    mov [rsp+L_PJLO], rax
    mov rax, [rsp+L_CJHI]
    mov [rsp+L_PJHI], rax

    inc qword [rsp+L_I]
    jmp .row_loop

; ---------------------------------------------------------------------------
.rows_done:
    ; Final cell j = m; choose the cheapest of M/I/D.
    mov rcx, [rsp+L_ROWB]
    mov rdi, rbx
    shl rdi, 5
    mov r10, [rsp+L_PREV]
    lea r11, [r10 + rdi]
    mov rax, [r11 + WE_SCORE]
    mov r8, r11
    mov rdx, [r11 + rcx + WE_SCORE]
    cmp rdx, rax
    jae .fin_cmp_d
    mov rax, rdx
    lea r8, [r11 + rcx]
.fin_cmp_d:
    lea r9, [r11 + rcx*2]
    mov rdx, [r9 + WE_SCORE]
    cmp rdx, rax
    jae .fin_have
    mov rax, rdx
    mov r8, r9
.fin_have:
    cmp rax, [rsp+L_INF]
    je .st_overflow

    ; result <= B certifies optimality; otherwise widen.
    cmp rax, [rsp+L_B]
    jbe .exact
    mov rcx, [rsp+L_B]
    cmp rcx, [rsp+L_BMAX]
    jae .exhausted

    lea rdx, [rcx + rcx]
    test rcx, rcx
    jnz .have_next
    mov rdx, 1
.have_next:
    cmp rdx, [rsp+L_BMAX]
    jbe .next_ok
    mov rdx, [rsp+L_BMAX]
.next_ok:
    mov [rsp+L_B], rdx
    jmp .pass_init

.exhausted:
    ; Full diagonal range: the result is exact.  Otherwise the band reached
    ; the score limit (or the mandatory displacement) with a worse result.
    cmp rcx, r15
    jne .st_limit
.exact:
    cmp rax, [rsp+L_LIMIT]
    ja .st_limit

    ; Publish score and counts (internal I = deletions, D = insertions).
    mov [r14 + W_SCORE], eax
    mov edx, [r8 + WE_MATCHES]
    mov [r14 + W_MATCHES], rdx
    mov edx, [r8 + WE_MISMATCHES]
    mov [r14 + W_MISMATCHES], rdx
    mov edx, [r8 + WE_GAP_RUNS]
    mov [r14 + W_GAP_RUNS], rdx
    cmp qword [rsp+L_SWAPPED], 0
    jne .publish_swapped
    mov edx, [r8 + WE_INSERTIONS]
    mov [r14 + W_INSERTIONS], rdx
    mov edx, [r8 + WE_DELETIONS]
    mov [r14 + W_DELETIONS], rdx
    jmp .publish_done
.publish_swapped:
    mov edx, [r8 + WE_DELETIONS]
    mov [r14 + W_INSERTIONS], rdx
    mov edx, [r8 + WE_INSERTIONS]
    mov [r14 + W_DELETIONS], rdx
.publish_done:
    xor eax, eax
    jmp .done

.st_work:
    mov eax, WFA_EWORK
    jmp .done
.st_limit:
    mov eax, WFA_ELIMIT
    jmp .done
.st_overflow:
    mov eax, WFA_EOVERFLOW
    jmp .done
.st_invalid:
    mov eax, WFA_EINVAL
.done:
    add rsp, L_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
