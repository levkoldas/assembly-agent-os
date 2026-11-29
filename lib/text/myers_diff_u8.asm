; myers_diff_u8.asm - linear-space Myers shortest insert/delete edit script.

format ELF64
use64

include 'myers_diff_u8.inc'

public myers_diff_u8

section '.text' executable

; Append or coalesce one script record.
; rdi=context, esi=operation, rdx=a_start, rcx=b_start, r8=length
; eax=DIFF_OK or DIFF_EFULL.  Clobbers volatile registers.
myers_diff_emit:
    test r8, r8
    jz .ok
    mov r9, [rdi + DIFF_COUNT]
    cmp r9, [rdi + DIFF_CAP]
    jae .full
    mov r10, [rdi + DIFF_OUT]
    mov r11, r9
    shl r11, 5
    add r11, r10
    test r9, r9
    jz .append
    mov rax, [r11 - DIFF_RECSIZE + DIFF_OP]
    cmp rax, rsi
    jne .append
    cmp esi, DIFF_EQUAL
    je .check_equal
    cmp esi, DIFF_DELETE
    je .check_delete
    ; Insert spans advance B only and keep A fixed.
    mov rax, [r11 - DIFF_RECSIZE + DIFF_ASTART]
    cmp rax, rdx
    jne .append
    mov rax, [r11 - DIFF_RECSIZE + DIFF_BSTART]
    add rax, [r11 - DIFF_RECSIZE + DIFF_LEN]
    cmp rax, rcx
    jne .append
    jmp .coalesce
.check_equal:
    mov rax, [r11 - DIFF_RECSIZE + DIFF_ASTART]
    add rax, [r11 - DIFF_RECSIZE + DIFF_LEN]
    cmp rax, rdx
    jne .append
    mov rax, [r11 - DIFF_RECSIZE + DIFF_BSTART]
    add rax, [r11 - DIFF_RECSIZE + DIFF_LEN]
    cmp rax, rcx
    jne .append
    jmp .coalesce
.check_delete:
    mov rax, [r11 - DIFF_RECSIZE + DIFF_ASTART]
    add rax, [r11 - DIFF_RECSIZE + DIFF_LEN]
    cmp rax, rdx
    jne .append
    mov rax, [r11 - DIFF_RECSIZE + DIFF_BSTART]
    cmp rax, rcx
    jne .append
.coalesce:
    mov rax, [r11 - DIFF_RECSIZE + DIFF_LEN]
    add rax, r8
    mov [r11 - DIFF_RECSIZE + DIFF_LEN], rax
.ok:
    xor eax, eax
    ret
.append:
    mov [r11 + DIFF_OP], rsi
    mov [r11 + DIFF_ASTART], rdx
    mov [r11 + DIFF_BSTART], rcx
    mov [r11 + DIFF_LEN], r8
    inc r9
    mov [rdi + DIFF_COUNT], r9
    xor eax, eax
    ret
.full:
    mov eax, DIFF_EFULL
    ret

; Push one task frame.
; rdi=stack base, rsi=frame capacity, rdx=a_off, rcx=n, r8=b_off, r9=m,
; r10=kind, r11=current frame count.  Returns new count in rax or -1.
myers_diff_push:
    cmp r11, rsi
    jae .full
    imul rax, r11, DIFF_FRAMESIZE
    add rax, rdi
    mov [rax + DIFF_FRAME_A], rdx
    mov [rax + DIFF_FRAME_N], rcx
    mov [rax + DIFF_FRAME_B], r8
    mov [rax + DIFF_FRAME_M], r9
    mov [rax + DIFF_FRAME_KIND], r10
    lea rax, [r11 + 1]
    ret
.full:
    mov rax, -1
    ret

; Find a split point on a shortest edit path (Myers middle snake, bisect form).
; rdi=a, rsi=n, rdx=b, rcx=m, r8=vf, r9=vb, r10=maxd, r11=&result (x,y)
; Clobbers volatile registers and preserves rbx/rbp/r12-r15.
myers_diff_bisect:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 104
    mov r12, rdi                  ; a
    mov r13, rdx                  ; b
    mov r14, r8                   ; forward vector
    mov r15, r9                   ; reverse vector
    mov [rsp + 0], rsi            ; n
    mov [rsp + 8], rcx            ; m
    mov [rsp + 72], r10           ; maxd
    mov [rsp + 80], r11           ; result
    lea rbx, [r10 + 1]            ; diagonal offset
    lea rbp, [r10*2 + 3]          ; vector length

    mov rdi, r14
    mov rcx, rbp
    mov rax, -1
    rep stosq
    mov rdi, r15
    mov rcx, rbp
    mov rax, -1
    rep stosq
    mov qword [r14 + rbx*8 + 8], 0
    mov qword [r15 + rbx*8 + 8], 0

    mov rax, [rsp + 0]
    sub rax, [rsp + 8]
    mov [rsp + 16], rax           ; delta
    and eax, 1
    mov [rsp + 24], rax           ; front
    mov qword [rsp + 32], 0       ; k1start
    mov qword [rsp + 40], 0       ; k1end
    mov qword [rsp + 48], 0       ; k2start
    mov qword [rsp + 56], 0       ; k2end
    mov qword [rsp + 64], 0       ; d

.dloop:
    mov rax, [rsp + 64]
    cmp rax, [rsp + 72]
    ja .not_found

    mov r8, rax
    neg r8
    add r8, [rsp + 32]            ; k1 = -d + k1start
.k1loop:
    mov r9, [rsp + 64]
    sub r9, [rsp + 40]            ; d - k1end
    cmp r8, r9
    jg .k1_done
    mov r10, rbx
    add r10, r8                   ; diagonal index
    mov rax, [rsp + 64]
    neg rax
    cmp r8, rax
    je .k1_plus
    cmp r8, [rsp + 64]
    je .k1_minus
    mov rax, [r14 + r10*8 - 8]
    cmp rax, [r14 + r10*8 + 8]
    jl .k1_plus
.k1_minus:
    mov rax, [r14 + r10*8 - 8]
    inc rax
    jmp .k1_x
.k1_plus:
    mov rax, [r14 + r10*8 + 8]
.k1_x:
    mov rcx, rax
    sub rcx, r8                   ; y = x - k1
.k1_snake:
    cmp rax, [rsp + 0]
    jae .k1_snake_done
    cmp rcx, [rsp + 8]
    jae .k1_snake_done
    mov rdx, [r12 + rax]
    cmp dl, [r13 + rcx]
    jne .k1_snake_done
    inc rax
    inc rcx
    jmp .k1_snake
.k1_snake_done:
    mov [r14 + r10*8], rax
    cmp rax, [rsp + 0]
    jg .k1_end
    cmp rcx, [rsp + 8]
    jg .k1_start
    cmp qword [rsp + 24], 0
    je .k1_next
    mov rdx, rbx
    add rdx, [rsp + 16]
    sub rdx, r8                   ; reverse diagonal
    js .k1_next
    cmp rdx, rbp
    jae .k1_next
    mov rsi, [r15 + rdx*8]
    cmp rsi, -1
    je .k1_next
    mov rdi, [rsp + 0]
    sub rdi, rsi
    cmp rax, rdi
    jl .k1_next
    mov rdi, [rsp + 80]
    mov [rdi + 0], rax
    mov [rdi + 8], rcx
    jmp .ret
.k1_end:
    add qword [rsp + 40], 2
    jmp .k1_next
.k1_start:
    add qword [rsp + 32], 2
.k1_next:
    add r8, 2
    jmp .k1loop
.k1_done:

    mov r8, [rsp + 48]
    mov rax, [rsp + 64]
    neg rax
    add r8, rax                   ; k2 = -d + k2start
.k2loop:
    mov r9, [rsp + 64]
    sub r9, [rsp + 56]
    cmp r8, r9
    jg .d_next
    mov r10, rbx
    add r10, r8
    mov rax, [rsp + 64]
    neg rax
    cmp r8, rax
    je .k2_plus
    cmp r8, [rsp + 64]
    je .k2_minus
    mov rax, [r15 + r10*8 - 8]
    cmp rax, [r15 + r10*8 + 8]
    jl .k2_plus
.k2_minus:
    mov rax, [r15 + r10*8 - 8]
    inc rax
    jmp .k2_x
.k2_plus:
    mov rax, [r15 + r10*8 + 8]
.k2_x:
    mov rcx, rax
    sub rcx, r8                   ; y = x - k2
.k2_snake:
    cmp rax, [rsp + 0]
    jae .k2_snake_done
    cmp rcx, [rsp + 8]
    jae .k2_snake_done
    mov rdx, [rsp + 0]
    dec rdx
    sub rdx, rax
    movzx esi, byte [r12 + rdx]
    mov rdx, [rsp + 8]
    dec rdx
    sub rdx, rcx
    cmp sil, [r13 + rdx]
    jne .k2_snake_done
    inc rax
    inc rcx
    jmp .k2_snake
.k2_snake_done:
    mov [r15 + r10*8], rax
    cmp rax, [rsp + 0]
    jg .k2_end
    cmp rcx, [rsp + 8]
    jg .k2_start
    cmp qword [rsp + 24], 0
    jne .k2_next
    mov rdx, rbx
    add rdx, [rsp + 16]
    sub rdx, r8                   ; forward diagonal
    js .k2_next
    cmp rdx, rbp
    jae .k2_next
    mov rsi, [r14 + rdx*8]
    cmp rsi, -1
    je .k2_next
    mov rdi, rsi
    sub rdi, [rsp + 16]
    add rdi, r8                   ; y1 = x1 - delta + k2
    mov rdx, [rsp + 0]
    sub rdx, rax                  ; mirrored reverse x
    cmp rsi, rdx
    jl .k2_next
    mov rdx, [rsp + 80]
    mov [rdx + 0], rsi
    mov [rdx + 8], rdi
    jmp .ret
.k2_end:
    add qword [rsp + 56], 2
    jmp .k2_next
.k2_start:
    add qword [rsp + 48], 2
.k2_next:
    add r8, 2
    jmp .k2loop
.d_next:
    inc qword [rsp + 64]
    jmp .dloop

.not_found:
    mov rdi, [rsp + 80]
    mov rax, [rsp + 0]
    mov [rdi + 0], rax
    mov rax, [rsp + 8]
    mov [rdi + 8], rax
.ret:
    add rsp, 104
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; myers_diff_u8(rdi=context) -> eax
myers_diff_u8:
    test rdi, rdi
    jz .bad
    mov rax, [rdi + DIFF_ALEN]
    mov rcx, [rdi + DIFF_BLEN]
    test rax, rax
    jz .a_ok
    cmp qword [rdi + DIFF_A], 0
    je .bad
.a_ok:
    test rcx, rcx
    jz .b_ok
    cmp qword [rdi + DIFF_B], 0
    je .bad
.b_ok:
    mov rdx, [rdi + DIFF_CAP]
    test rdx, rdx
    jz .cap_ok
    cmp qword [rdi + DIFF_OUT], 0
    je .bad
.cap_ok:
    mov qword [rdi + DIFF_COUNT], 0
    mov rdx, rax
    add rdx, rcx
    jc .bad
    test rdx, rdx
    jz .empty

    test rax, rax
    jnz .check_b_empty
    ; A empty: one insert covering B.
    push rdi
    mov esi, DIFF_INSERT
    xor edx, edx
    xor ecx, ecx
    mov r8, [rdi + DIFF_BLEN]
    call myers_diff_emit
    pop rdi
    ret
.check_b_empty:
    test rcx, rcx
    jnz .allocate
    ; B empty: one delete covering A.
    push rdi
    mov esi, DIFF_DELETE
    xor edx, edx
    xor ecx, ecx
    mov r8, [rdi + DIFF_ALEN]
    call myers_diff_emit
    pop rdi
    ret

.allocate:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 128
    mov r12, rdi
    mov r13, [r12 + DIFF_A]
    mov r14, [r12 + DIFF_B]
    mov r15, [r12 + DIFF_ALEN]
    add r15, [r12 + DIFF_BLEN]

    ; maxd = (total+1)/2
    mov rax, r15
    shr rax, 1
    test r15b, 1
    jz .maxd_even
    inc rax
.maxd_even:
    lea rcx, [rax*2 + 3]          ; vector length
    mov rdx, rcx
    shl rdx, 3                    ; vector bytes
    mov [rsp + 0], rdx

    ; required = 2*vector_bytes + (2*total+4)*frame_size
    mov rsi, rdx
    shl rsi, 1
    mov rax, r15
    shl rax, 1
    add rax, 4
    imul rax, DIFF_FRAMESIZE
    add rsi, rax
    cmp [r12 + DIFF_WORKCAP], rsi
    jb .ework
    mov rbx, [r12 + DIFF_WORK]
    test rbx, rbx
    jz .ework

    ; Clear both diagonal vectors.
    mov rdi, rbx
    mov rcx, [rsp + 0]
    shr rcx, 3
    mov rax, -1
    rep stosq
    mov r8, rbx
    add r8, [rsp + 0]
    mov rdi, r8
    mov rcx, [rsp + 0]
    shr rcx, 3
    mov rax, -1
    rep stosq
    mov [rsp + 24], rbx           ; forward vector
    mov [rsp + 32], r8            ; reverse vector
    add r8, [rsp + 0]
    mov [rsp + 96], r8            ; stack base

    ; Frame capacity is 2*total+4.
    mov rax, r15
    shl rax, 1
    add rax, 4
    mov [rsp + 104], rax

    ; Initial task covers the whole inputs.
    mov qword [r8 + DIFF_FRAME_A], 0
    mov rax, [r12 + DIFF_ALEN]
    mov [r8 + DIFF_FRAME_N], rax
    mov qword [r8 + DIFF_FRAME_B], 0
    mov rax, [r12 + DIFF_BLEN]
    mov [r8 + DIFF_FRAME_M], rax
    mov qword [r8 + DIFF_FRAME_KIND], DIFF_KIND_DIFF
    mov r15, 1                    ; frame count

.task_loop:
    test r15, r15
    jz .success
    dec r15
    imul rax, r15, DIFF_FRAMESIZE
    add rax, [rsp + 96]
    cmp qword [rax + DIFF_FRAME_KIND], 0
    jne .equal_frame

    mov rdx, [rax + DIFF_FRAME_A]
    mov [rsp + 40], rdx
    mov rdx, [rax + DIFF_FRAME_N]
    mov [rsp + 48], rdx
    mov rdx, [rax + DIFF_FRAME_B]
    mov [rsp + 56], rdx
    mov rdx, [rax + DIFF_FRAME_M]
    mov [rsp + 64], rdx

    ; Strip the common prefix and emit it immediately.
    xor rbp, rbp
.prefix_loop:
    cmp rbp, [rsp + 48]
    jae .prefix_done
    cmp rbp, [rsp + 64]
    jae .prefix_done
    mov rax, [rsp + 40]
    add rax, rbp
    movzx edx, byte [r13 + rax]
    mov rax, [rsp + 56]
    add rax, rbp
    cmp dl, [r14 + rax]
    jne .prefix_done
    inc rbp
    jmp .prefix_loop
.prefix_done:
    test rbp, rbp
    jz .suffix_start
    mov rdi, r12
    xor esi, esi
    mov rdx, [rsp + 40]
    mov rcx, [rsp + 56]
    mov r8, rbp
    call myers_diff_emit
    test eax, eax
    jnz .fail
    add [rsp + 40], rbp
    add [rsp + 56], rbp
    sub [rsp + 48], rbp
    sub [rsp + 64], rbp

    ; Strip the common suffix and defer its equal span until after the middle.
.suffix_start:
    xor rbp, rbp
.suffix_loop:
    cmp rbp, [rsp + 48]
    jae .suffix_done
    cmp rbp, [rsp + 64]
    jae .suffix_done
    mov rax, [rsp + 48]
    sub rax, rbp
    dec rax
    add rax, [rsp + 40]
    movzx edx, byte [r13 + rax]
    mov rax, [rsp + 64]
    sub rax, rbp
    dec rax
    add rax, [rsp + 56]
    cmp dl, [r14 + rax]
    jne .suffix_done
    inc rbp
    jmp .suffix_loop
.suffix_done:
    test rbp, rbp
    jz .interior
    mov rdi, [rsp + 96]
    mov rsi, [rsp + 104]
    mov rdx, [rsp + 40]
    add rdx, [rsp + 48]
    sub rdx, rbp
    mov rcx, rbp
    mov r8, [rsp + 56]
    add r8, [rsp + 64]
    sub r8, rbp
    mov r9, rbp
    mov r10d, DIFF_KIND_EQUAL
    mov r11, r15
    call myers_diff_push
    cmp rax, -1
    je .ework
    mov r15, rax
    sub [rsp + 48], rbp
    sub [rsp + 64], rbp

.interior:
    cmp qword [rsp + 48], 0
    jne .have_a
    mov r8, [rsp + 64]
    test r8, r8
    jz .task_loop
    mov rdi, r12
    mov esi, DIFF_INSERT
    mov rdx, [rsp + 40]
    mov rcx, [rsp + 56]
    call myers_diff_emit
    test eax, eax
    jnz .fail
    jmp .task_loop
.have_a:
    cmp qword [rsp + 64], 0
    jne .bisect
    mov rdi, r12
    mov esi, DIFF_DELETE
    mov rdx, [rsp + 40]
    mov rcx, [rsp + 56]
    mov r8, [rsp + 48]
    call myers_diff_emit
    test eax, eax
    jnz .fail
    jmp .task_loop

.bisect:
    mov rdi, r13
    add rdi, [rsp + 40]
    mov rsi, [rsp + 48]
    mov rdx, r14
    add rdx, [rsp + 56]
    mov rcx, [rsp + 64]
    mov r8, [rsp + 24]
    mov r9, [rsp + 32]
    mov r10, rsi
    add r10, rcx
    mov rax, r10
    shr r10, 1
    test al, 1
    jz .bisect_maxd
    inc r10
.bisect_maxd:
    lea r11, [rsp + 72]
    call myers_diff_bisect

    ; The split must make progress.  The validated algorithm always does; keep
    ; an explicit deterministic fallback rather than looping on an empty half.
    mov rax, [rsp + 72]
    mov rdx, [rsp + 80]
    test rax, rax
    jnz .check_end
    test rdx, rdx
    jnz .check_end
    cmp qword [rsp + 48], 0
    je .fallback_insert
    mov qword [rsp + 72], 1
    mov qword [rsp + 80], 0
    jmp .push_halves
.fallback_insert:
    mov qword [rsp + 72], 0
    mov qword [rsp + 80], 1
    jmp .push_halves
.check_end:
    cmp rax, [rsp + 48]
    jne .push_halves
    cmp rdx, [rsp + 64]
    jne .push_halves
    cmp qword [rsp + 48], 0
    je .push_halves
    dec rax
    mov [rsp + 72], rax
    cmp qword [rsp + 64], 0
    je .push_halves
    dec rdx
    mov [rsp + 80], rdx

.push_halves:
    ; Push the right half first, then the left half, so the left is processed
    ; next and records remain in source order.
    mov r9, [rsp + 64]
    sub r9, [rsp + 80]            ; m - y
    mov rax, [rsp + 48]
    sub rax, [rsp + 72]           ; n - x
    test rax, rax
    jne .push_right
    test r9, r9
    jz .push_left
.push_right:
    mov rdi, [rsp + 96]
    mov rsi, [rsp + 104]
    mov rcx, rax
    mov rdx, [rsp + 40]
    add rdx, [rsp + 72]
    mov r8, [rsp + 56]
    add r8, [rsp + 80]
    xor r10d, r10d
    mov r11, r15
    call myers_diff_push
    cmp rax, -1
    je .ework
    mov r15, rax
.push_left:
    mov rax, [rsp + 72]
    mov rdx, [rsp + 80]
    test rax, rax
    jne .push_left_body
    test rdx, rdx
    jz .task_loop
.push_left_body:
    mov rdi, [rsp + 96]
    mov rsi, [rsp + 104]
    mov rdx, [rsp + 40]
    mov rcx, [rsp + 72]
    mov r8, [rsp + 56]
    mov r9, [rsp + 80]
    xor r10d, r10d
    mov r11, r15
    call myers_diff_push
    cmp rax, -1
    je .ework
    mov r15, rax
    jmp .task_loop

.equal_frame:
    mov rdi, r12
    xor esi, esi
    mov rdx, [rax + DIFF_FRAME_A]
    mov rcx, [rax + DIFF_FRAME_B]
    mov r8, [rax + DIFF_FRAME_N]
    call myers_diff_emit
    test eax, eax
    jnz .fail
    jmp .task_loop

.success:
    xor eax, eax
    jmp .out
.ework:
    mov eax, DIFF_EWORK
    jmp .out
.fail:
    ; eax already holds DIFF_EFULL.
.out:
    add rsp, 128
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.empty:
    xor eax, eax
    ret
.bad:
    mov eax, DIFF_EINVAL
    ret
