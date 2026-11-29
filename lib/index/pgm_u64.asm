; pgm_u64.asm - piecewise-linear learned index over sorted u64 keys.
;
; Pure library: the caller owns the key array, segment records, and context.
; The build is O(n) and allocation-free; it certifies every construction key
; against the exact rational model before publishing PG_VALID.

format ELF64
use64

include 'pgm_u64.inc'

section '.text' executable

public pgm_build_u64
public pgm_predecessor_u64

; pgm_build_u64(rdi=context) -> eax PG_OK / PG_EINVAL / PG_ECAP
;
; Greedy anchored segmentation. For a segment starting at rank s with key xs,
; the model is y = s + a*(x - xs). A point (xk, k) constrains the slope a to
;
;     (dy - eps)/dx <= a <= (dy + eps)/dx      (dx > 0, dy = k - s)
;
; and merely requires dy <= eps when dx == 0 (duplicate key). The intersection
; of all constraints for the growing segment is kept as exact nonnegative
; fractions [lo, hi]. Growth stops when hi falls below lo. The chosen slope is
; lo, which satisfies every constraint; the build then recomputes q for every
; key in the segment with integer division and stores the measured maximum
; error. The floor of a feasible real prediction differs from the integer rank
; by at most eps, so the result is certified without floating point.
pgm_build_u64:
    test rdi, rdi
    jz .bad_null
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbp, rsp
    sub rsp, 160
    mov rbx, rdi
    mov dword [rbx + PG_VALID], 0
    mov r12, [rbx + PG_KEYS]
    mov r13, [rbx + PG_N]
    mov r14, [rbx + PG_SEG]
    mov r15, [rbx + PG_CAP]
    mov rax, [rbx + PG_EPS]
    mov [rbp - 8], rax                  ; eps

    test r13, r13
    jz .empty
    mov rax, 0xFFFFFFFF
    cmp r13, rax
    ja .fail_inval
    test r12, r12
    jz .fail_inval
    test r14, r14
    jz .fail_inval
    test r15, r15
    jz .fail_inval
    mov rax, 0xFFFFFFFF
    cmp [rbp - 8], rax
    ja .fail_inval

    ; Reject decreasing input; equal neighbouring keys are legal.
    xor ecx, ecx
.sorted_loop:
    lea rax, [rcx + 1]
    cmp rax, r13
    jae .sorted_done
    mov rdx, [r12 + rcx*8]
    cmp rdx, [r12 + rax*8]
    ja .fail_inval
    inc rcx
    jmp .sorted_loop
.sorted_done:
    mov qword [rbp - 16], 0             ; count
    mov qword [rbp - 24], 0             ; maxerr
    mov qword [rbp - 32], 0             ; start rank s

.segment_loop:
    mov rax, [rbp - 32]
    cmp rax, r13
    jae .complete
    mov rcx, [rbp - 16]
    cmp rcx, r15
    jae .fail_cap

    ; Feasible slope interval: lo = 0/1, hi = +infinity (den 0).
    mov qword [rbp - 48], 0             ; lo_num
    mov qword [rbp - 56], 1             ; lo_den
    mov qword [rbp - 64], 0             ; hi_num
    mov qword [rbp - 72], 0             ; hi_den
    mov rax, [rbp - 32]
    inc rax
    mov [rbp - 40], rax                 ; candidate end k

.extend_loop:
    mov rcx, [rbp - 40]
    cmp rcx, r13
    jae .segment_ready
    mov rax, [rbp - 32]
    mov r8, [r12 + rax*8]               ; xs
    mov r9, [r12 + rcx*8]
    sub r9, r8                          ; dx
    mov r10, rcx
    sub r10, rax                        ; dy
    test r9, r9
    jnz .dx_positive
    cmp r10, [rbp - 8]                  ; duplicate key: need dy <= eps
    ja .segment_ready
    inc qword [rbp - 40]
    jmp .extend_loop

.dx_positive:
    mov rax, [rbp - 8]                  ; eps
    cmp r10, rax
    jbe .low_zero
    mov r11, r10
    sub r11, rax                        ; lnum = dy - eps
    jmp .low_ready
.low_zero:
    xor r11d, r11d                      ; lnum = 0
.low_ready:
    mov rdi, r10
    add rdi, rax                        ; hnum = dy + eps

    ; Candidate interval starts from the current feasible one; only commit if
    ; the new point keeps lo <= hi. This prevents an infeasible point from
    ; corrupting the slope chosen for the segment that ends before it.
    mov rax, [rbp - 48]
    mov [rbp - 96], rax                 ; cand_lo_num
    mov rax, [rbp - 56]
    mov [rbp - 104], rax                ; cand_lo_den
    mov rax, [rbp - 64]
    mov [rbp - 112], rax                ; cand_hi_num
    mov rax, [rbp - 72]
    mov [rbp - 120], rax                ; cand_hi_den

    ; cand_lo = max(lo, lnum/dx)
    mov rax, r11
    mul qword [rbp - 56]                ; lnum * lo_den
    mov rcx, rdx
    mov r8, rax
    mov rax, [rbp - 48]
    mul r9                              ; lo_num * dx
    cmp rcx, rdx
    ja .set_cand_low
    jb .cand_low_done
    cmp r8, rax
    jbe .cand_low_done
.set_cand_low:
    mov [rbp - 96], r11
    mov [rbp - 104], r9
.cand_low_done:

    ; cand_hi = min(hi, hnum/dx), with hi initially +infinity (den 0)
    cmp qword [rbp - 72], 0
    je .set_cand_hi
    mov rax, rdi
    mul qword [rbp - 72]                ; hnum * hi_den
    mov rcx, rdx
    mov r8, rax
    mov rax, [rbp - 64]
    mul r9                              ; hi_num * dx
    cmp rcx, rdx
    jb .set_cand_hi
    ja .cand_hi_done
    cmp r8, rax
    jae .cand_hi_done
.set_cand_hi:
    mov [rbp - 112], rdi
    mov [rbp - 120], r9
.cand_hi_done:

    ; Require cand_lo <= cand_hi.
    mov rax, [rbp - 96]
    mul qword [rbp - 120]               ; cand_lo_num * cand_hi_den
    mov rcx, rdx
    mov r8, rax
    mov rax, [rbp - 112]
    mul qword [rbp - 104]               ; cand_hi_num * cand_lo_den
    cmp rcx, rdx
    ja .segment_ready
    jb .commit_interval
    cmp r8, rax
    ja .segment_ready
.commit_interval:
    mov rax, [rbp - 96]
    mov [rbp - 48], rax
    mov rax, [rbp - 104]
    mov [rbp - 56], rax
    mov rax, [rbp - 112]
    mov [rbp - 64], rax
    mov rax, [rbp - 120]
    mov [rbp - 72], rax
    inc qword [rbp - 40]
    jmp .extend_loop

.segment_ready:
    ; Segment is [s, i1] with i1 = k - 1; slope is lo_num/lo_den.
    mov rcx, [rbp - 40]
    dec rcx
    mov [rbp - 80], rcx                 ; i1
    mov qword [rbp - 88], 0             ; err
    mov r8, [rbp - 32]                  ; j = s

.verify_loop:
    cmp r8, [rbp - 80]
    ja .verify_done
    mov rax, [rbp - 32]
    mov r9, [r12 + rax*8]               ; xs
    mov r10, [r12 + r8*8]
    sub r10, r9                         ; dxj
    mov rax, r10
    mul qword [rbp - 48]                ; dxj * num
    mov r11, rax                        ; product low
    mov rdi, rdx                        ; product high
    mov rcx, [rbp - 80]
    sub rcx, [rbp - 32]
    inc rcx                             ; span = i1 - s + 1
    mov rax, rcx
    mul qword [rbp - 56]                ; span * den
    cmp rdi, rdx
    ja .clamp_last
    jb .do_divide
    cmp r11, rax
    jae .clamp_last
.do_divide:
    mov rdx, rdi
    mov rax, r11
    div qword [rbp - 56]                ; quotient < span, cannot overflow
    add rax, [rbp - 32]                 ; q = s + quotient
    jmp .have_q
.clamp_last:
    mov rax, [rbp - 80]
.have_q:
    ; e = |q - j|
    cmp rax, r8
    jae .q_above
    mov rdx, r8
    sub rdx, rax
    jmp .err_ready
.q_above:
    mov rdx, rax
    sub rdx, r8
.err_ready:
    cmp rdx, [rbp - 88]
    jbe .err_keep
    mov [rbp - 88], rdx
.err_keep:
    cmp rdx, [rbp - 8]                  ; every key must be certified
    ja .fail_inval
    inc r8
    jmp .verify_loop

.verify_done:
    mov rcx, [rbp - 16]
    imul rcx, rcx, PG_SEG_SIZE
    add rcx, r14
    mov rax, [rbp - 32]
    mov rdx, [r12 + rax*8]
    mov [rcx + PS_KEY], rdx
    mov [rcx + PS_FIRST], eax
    mov rdx, [rbp - 80]
    mov [rcx + PS_LAST], edx
    mov rax, [rbp - 48]
    mov [rcx + PS_NUM], rax
    mov rax, [rbp - 56]
    mov [rcx + PS_DEN], rax
    mov eax, [rbp - 88]
    mov [rcx + PS_ERR], eax
    mov rax, [rbp - 88]
    cmp rax, [rbp - 24]
    jbe .max_keep
    mov [rbp - 24], rax
.max_keep:
    inc qword [rbp - 16]
    mov rax, [rbp - 40]
    mov [rbp - 32], rax                 ; next segment starts at k
    jmp .segment_loop

.complete:
    mov rax, [rbp - 16]
    mov [rbx + PG_COUNT], rax
    imul rax, rax, PG_SEG_SIZE
    mov [rbx + PG_BYTES], rax
    mov rax, [rbp - 24]
    mov [rbx + PG_MAXERR], rax
    mov dword [rbx + PG_VALID], 1
    xor eax, eax
    jmp .out

.empty:
    mov qword [rbx + PG_COUNT], 0
    mov qword [rbx + PG_MAXERR], 0
    mov qword [rbx + PG_BYTES], 0
    mov dword [rbx + PG_VALID], 1
    xor eax, eax
    jmp .out

.fail_inval:
    mov eax, PG_EINVAL
    jmp .fail
.fail_cap:
    mov eax, PG_ECAP
.fail:
    mov qword [rbx + PG_COUNT], 0
    mov qword [rbx + PG_MAXERR], 0
    mov qword [rbx + PG_BYTES], 0
    mov dword [rbx + PG_VALID], 0
.out:
    add rsp, 160
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad_null:
    mov eax, PG_EINVAL
    ret

; pgm_predecessor_u64(rdi=context, rsi=target) -> rax index or -1
pgm_predecessor_u64:
    push rbx
    push r12
    push r13
    test rdi, rdi
    jz .miss
    cmp dword [rdi + PG_VALID], 1
    jne .miss
    mov r8, [rdi + PG_N]
    test r8, r8
    jz .miss
    mov r9, [rdi + PG_KEYS]
    test r9, r9
    jz .miss
    mov r10, [rdi + PG_SEG]
    test r10, r10
    jz .miss
    mov r11, [rdi + PG_COUNT]
    test r11, r11
    jz .miss

    ; Upper-bound search over segment first keys: last segment with key <= t.
    xor eax, eax
    mov rcx, r11
.find_segment:
    cmp rax, rcx
    jae .segment_found
    mov rdx, rax
    add rdx, rcx
    shr rdx, 1
    imul rbx, rdx, PG_SEG_SIZE
    cmp [r10 + rbx + PS_KEY], rsi
    ja .go_left
    lea rax, [rdx + 1]
    jmp .find_segment
.go_left:
    mov rcx, rdx
    jmp .find_segment
.segment_found:
    test rax, rax
    jz .miss
    dec rax
    imul rax, rax, PG_SEG_SIZE
    lea r13, [r10 + rax]                ; segment record

    mov r8d, [r13 + PS_FIRST]           ; first rank
    mov ebx, [r13 + PS_LAST]            ; last rank
    mov r12d, [r13 + PS_ERR]            ; certified error
    mov r11, [r13 + PS_NUM]             ; slope numerator
    mov rcx, [r13 + PS_DEN]             ; slope denominator
    mov rax, [r13 + PS_KEY]
    mov r10, rsi
    sub r10, rax                        ; d = target - first_key >= 0

    test r11, r11
    jz .predict_first
    mov rax, r10
    mul r11                             ; d * num
    mov rdi, rdx                        ; product high
    mov r10, rax                        ; product low
    mov rax, rbx
    sub rax, r8
    inc rax                             ; span = last - first + 1
    mul rcx                             ; span * den
    cmp rdi, rdx
    ja .predict_last
    jb .predict_div
    cmp r10, rax
    jae .predict_last
.predict_div:
    mov rdx, rdi
    mov rax, r10
    div rcx                             ; quotient < span
    add rax, r8
    jmp .predicted
.predict_first:
    mov rax, r8
    jmp .predicted
.predict_last:
    mov rax, rbx
.predicted:
    ; lo = max(first, q - err - 1)
    mov rcx, rax
    sub rcx, r12
    jc .clamp_low
    test rcx, rcx
    jz .clamp_low
    dec rcx
    cmp rcx, r8
    jae .low_ready
.clamp_low:
    mov rcx, r8
.low_ready:
    ; hi = min(last, q + err)
    mov rdx, rax
    add rdx, r12
    cmp rdx, rbx
    jbe .high_ready
    mov rdx, rbx
.high_ready:
    cmp rcx, rdx
    jbe .interval_ready
    mov rcx, r8                         ; defensive: full segment interval
    mov rdx, rbx
.interval_ready:
    ; Upper-bound binary search for target inside [first..last].
    mov rax, rcx
    lea rdi, [rdx + 1]
.search_loop:
    cmp rax, rdi
    jae .search_done
    mov rdx, rax
    add rdx, rdi
    shr rdx, 1
    cmp [r9 + rdx*8], rsi
    jbe .go_right
    mov rdi, rdx
    jmp .search_loop
.go_right:
    lea rax, [rdx + 1]
    jmp .search_loop
.search_done:
    dec rax                             ; first index > target, minus one
    pop r13
    pop r12
    pop rbx
    ret
.miss:
    mov rax, -1
    pop r13
    pop r12
    pop rbx
    ret
