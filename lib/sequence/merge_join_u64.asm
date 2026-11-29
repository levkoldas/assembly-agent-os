include 'merge_join_u64.inc'

format ELF64
use64

section '.text' executable

public merge_join_u64

; rdi=context
merge_join_u64:
    test rdi, rdi
    jz .invalid_early
    mov rax, [rdi + MJ_LC]
    mov rcx, [rdi + MJ_RC]
    test rax, rax
    jz .left_empty
    mov rdx, [rdi + MJ_LKEYS]
    test rdx, rdx
    jz .invalid_early
.left_empty:
    test rcx, rcx
    jz .right_empty
    mov rdx, [rdi + MJ_RKEYS]
    test rdx, rdx
    jz .invalid_early
.right_empty:
    mov rdx, [rdi + MJ_CAP]
    test rdx, rdx
    jz .out_ok
    mov r8, [rdi + MJ_LOUT]
    test r8, r8
    jz .invalid_early
    mov r8, [rdi + MJ_ROUT]
    test r8, r8
    jz .invalid_early
.out_ok:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov r12, rdi
    mov r13, [rdi + MJ_LKEYS]
    mov r14, [rdi + MJ_RKEYS]
    mov r15, [rdi + MJ_LOUT]
    mov rbx, [rdi + MJ_ROUT]
    mov rbp, [rdi + MJ_CAP]
    mov [rsp], rax                   ; left count
    mov [rsp + 8], rcx               ; right count
    mov qword [rsp + 16], 0          ; left index
    mov qword [rsp + 24], 0          ; right index
    mov qword [rsp + 32], 0          ; output count

    ; Validate ascending order of both keys.
    mov rcx, 1
.left_sorted:
    cmp rcx, [rsp]
    jae .check_right
    mov rax, [r13 + rcx * 8]
    cmp rax, [r13 + rcx * 8 - 8]
    jb .invalid_pop
    inc rcx
    jmp .left_sorted
.check_right:
    mov rcx, 1
.right_sorted:
    cmp rcx, [rsp + 8]
    jae .join
    mov rax, [r14 + rcx * 8]
    cmp rax, [r14 + rcx * 8 - 8]
    jb .invalid_pop
    inc rcx
    jmp .right_sorted

.join:
    mov rsi, [rsp + 16]
    cmp rsi, [rsp]
    jae .complete
    mov rdx, [rsp + 24]
    cmp rdx, [rsp + 8]
    jae .complete
    mov rax, [r13 + rsi * 8]
    mov rcx, [r14 + rdx * 8]
    cmp rax, rcx
    jb .advance_left
    ja .advance_right

    ; Equal key runs [i,i2) and [j,j2).
    mov r8, rsi
.left_run:
    inc r8
    cmp r8, [rsp]
    jae .left_run_done
    cmp [r13 + r8 * 8], rax
    je .left_run
.left_run_done:
    mov r9, rdx
.right_run:
    inc r9
    cmp r9, [rsp + 8]
    jae .right_run_done
    cmp [r14 + r9 * 8], rcx
    je .right_run
.right_run_done:
    ; Nested output for [i,i2) x [j,j2).
    mov [rsp + 16], r8
    mov [rsp + 24], r9
.outer:
    cmp rsi, r8
    jae .join
    mov r10, rdx
.inner:
    cmp r10, r9
    jae .outer_next
    mov rax, [rsp + 32]
    cmp rax, rbp
    jae .cap_pop
    mov [r15 + rax * 8], rsi
    mov [rbx + rax * 8], r10
    inc rax
    mov [rsp + 32], rax
    inc r10
    jmp .inner
.outer_next:
    inc rsi
    jmp .outer

.advance_left:
    inc qword [rsp + 16]
    jmp .join
.advance_right:
    inc qword [rsp + 24]
    jmp .join

.complete:
    xor eax, eax
    jmp .done
.cap_pop:
    mov eax, MJ_ECAP
    jmp .done
.invalid_pop:
    mov eax, MJ_EINVAL
.done:
    mov rcx, [rsp + 32]
    mov [r12 + MJ_COUNT], rcx
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.invalid_early:
    mov eax, MJ_EINVAL
    ret
