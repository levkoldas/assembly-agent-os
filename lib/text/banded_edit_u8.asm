include 'banded_edit_u8.inc'

format ELF64
use64

section '.text' executable

public banded_edit_u8

; banded_edit_u8(rdi=context)
banded_edit_u8:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    mov r12, rdi
    test r12, r12
    jz .invalid
    mov r13, [r12 + BE_A]
    mov r14, [r12 + BE_A_LEN]
    mov r15, [r12 + BE_B]
    mov rbx, [r12 + BE_B_LEN]
    mov rbp, [r12 + BE_LIMIT]
    test r14, r14
    jz .a_ok
    test r13, r13
    jz .invalid
.a_ok:
    test rbx, rbx
    jz .b_ok
    test r15, r15
    jz .invalid
.b_ok:
    mov rax, BE_MAX_LEN
    cmp r14, rax
    ja .invalid
    cmp rbx, rax
    ja .invalid
    mov rax, BE_MAX_LIMIT
    cmp rbp, rax
    ja .invalid
    mov rax, [r12 + BE_ROW]
    test rax, rax
    jz .invalid
    mov rcx, [r12 + BE_OUT]
    test rcx, rcx
    jz .invalid
    mov rdx, rbp
    shl rdx, 2
    add rdx, 6
    cmp [r12 + BE_ROW_CAP], rdx
    jb .cap

    ; Trim a common prefix.
.trim_prefix:
    test r14, r14
    jz .trim_done
    test rbx, rbx
    jz .trim_done
    movzx eax, byte [r13]
    movzx ecx, byte [r15]
    cmp eax, ecx
    jne .trim_suffix
    inc r13
    inc r15
    dec r14
    dec rbx
    jmp .trim_prefix

    ; Trim a common suffix.
.trim_suffix:
    test r14, r14
    jz .trim_done
    test rbx, rbx
    jz .trim_done
    lea rax, [r14 - 1]
    movzx ecx, byte [r13 + rax]
    lea rax, [rbx - 1]
    movzx edx, byte [r15 + rax]
    cmp ecx, edx
    jne .trim_done
    dec r14
    dec rbx
    jmp .trim_suffix

.trim_done:
    test r14, r14
    jz .one_empty
    test rbx, rbx
    jz .one_empty
    mov rax, r14
    cmp rax, rbx
    ja .diff_n
    mov rax, rbx
    sub rax, r14
    jmp .diff_done
.diff_n:
    sub rax, rbx
.diff_done:
    cmp rax, rbp
    ja .limit

    ; Two rows of W=2*limit+3 u32 entries.
    mov rax, rbp
    lea rax, [rax * 2 + 3]
    mov [rsp + 0], rax
    mov rdx, [r12 + BE_ROW]
    mov [rsp + 8], rdx
    lea rcx, [rax * 4]
    add rcx, rdx
    mov [rsp + 16], rcx
    cld
    mov eax, ebp
    inc eax
    mov rdi, rdx
    mov rcx, [rsp + 0]
    rep stosd
    mov rdi, [rsp + 16]
    mov rcx, [rsp + 0]
    mov eax, ebp
    inc eax
    rep stosd

    ; Row zero: dp[0][j] = j for j <= min(b_len, limit).
    mov r9, rbx
    mov r10, rbp
    cmp r9, r10
    cmova r9, r10
    xor ecx, ecx
.init_row:
    cmp rcx, r9
    ja .init_done
    mov rax, [rsp + 8]
    mov [rax + rcx * 4], ecx
    inc rcx
    jmp .init_row
.init_done:
    mov qword [rsp + 24], 0
    mov [rsp + 32], r9
    mov qword [rsp + 40], 1

.row_loop:
    mov rax, [rsp + 40]
    cmp rax, r14
    ja .rows_done
    xor r10d, r10d
    cmp rax, rbp
    jbe .cur_lo_ready
    mov r10, rax
    sub r10, rbp
.cur_lo_ready:
    mov [rsp + 48], r10
    mov r11, rax
    add r11, rbp
    cmp r11, rbx
    cmova r11, rbx
    mov [rsp + 56], r11
    mov rcx, r10
    mov r8, [rsp + 8]
    mov r9, [rsp + 16]

.col_loop:
    cmp rcx, r11
    ja .row_done
    mov eax, ebp
    inc eax

    ; Deletion: previous row same column.
    cmp rcx, [rsp + 32]
    ja .no_delete
    mov rdx, rcx
    sub rdx, [rsp + 24]
    mov edx, [r8 + rdx * 4]
    inc edx
    cmp edx, eax
    cmovb eax, edx
.no_delete:

    ; Substitution: previous row, previous column.
    test rcx, rcx
    jz .no_substitute
    lea rsi, [rcx - 1]
    cmp rsi, [rsp + 24]
    jb .no_substitute
    cmp rsi, [rsp + 32]
    ja .no_substitute
    mov rdx, rsi
    sub rdx, [rsp + 24]
    mov edx, [r8 + rdx * 4]
    mov rdi, [rsp + 40]
    dec rdi
    movzx edi, byte [r13 + rdi]
    movzx esi, byte [r15 + rsi]
    cmp edi, esi
    je .sub_same
    inc edx
.sub_same:
    cmp edx, eax
    cmovb eax, edx
.no_substitute:

    ; Insertion: current row, previous column.
    test rcx, rcx
    jz .no_insert
    lea rdx, [rcx - 1]
    cmp rdx, r10
    jb .no_insert
    sub rdx, r10
    mov edx, [r9 + rdx * 4]
    inc edx
    cmp edx, eax
    cmovb eax, edx
.no_insert:
    mov rdx, rcx
    sub rdx, r10
    mov [r9 + rdx * 4], eax
    inc rcx
    jmp .col_loop

.row_done:
    mov rax, [rsp + 8]
    mov rdx, [rsp + 16]
    mov [rsp + 8], rdx
    mov [rsp + 16], rax
    mov rax, [rsp + 48]
    mov [rsp + 24], rax
    mov rax, [rsp + 56]
    mov [rsp + 32], rax
    inc qword [rsp + 40]
    jmp .row_loop

.rows_done:
    xor r10d, r10d
    cmp r14, rbp
    jbe .final_lo_ready
    mov r10, r14
    sub r10, rbp
.final_lo_ready:
    mov r11, r14
    add r11, rbp
    cmp r11, rbx
    cmova r11, rbx
    cmp rbx, r10
    jb .limit
    cmp rbx, r11
    ja .limit
    mov rdx, rbx
    sub rdx, r10
    mov rax, [rsp + 8]
    mov eax, [rax + rdx * 4]
    cmp rax, rbp
    ja .limit
    mov rcx, [r12 + BE_OUT]
    mov [rcx], eax
    xor eax, eax
    jmp .done

.one_empty:
    mov rax, r14
    test rax, rax
    jnz .empty_value
    mov rax, rbx
.empty_value:
    cmp rax, rbp
    ja .limit
    mov rcx, [r12 + BE_OUT]
    mov [rcx], eax
    xor eax, eax
    jmp .done
.limit:
    mov eax, BE_ELIMIT
    jmp .done
.cap:
    mov eax, BE_ECAP
    jmp .done
.invalid:
    mov eax, BE_EINVAL
.done:
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
