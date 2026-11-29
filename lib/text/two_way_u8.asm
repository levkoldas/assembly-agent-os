; two_way_u8.asm - Crochemore-Perrin two-way exact byte search.

format ELF64
use64

include 'two_way_u8.inc'

public two_way_u8

section '.text' executable

; Lexicographic maximal suffix with the period of the right half.
; rdi=needle, rsi=length, edx=invert alphabet (0/1)
; returns rax=max_suffix start, rdx=period.  O(length), O(1) state.
two_way_lex:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    xor eax, eax                 ; max_suffix
    mov ebx, 1                   ; candidate
    xor ecx, ecx                 ; k
    mov r8, 1                    ; period
.loop:
    lea r9, [rbx + rcx]
    cmp r9, r13
    jae .done
    movzx r10d, byte [r12 + r9]  ; a
    lea r9, [rax + rcx]
    movzx r11d, byte [r12 + r9]  ; b
    test r14d, r14d
    jnz .inverted
    cmp r10b, r11b
    jb .less
    jmp .ordered
.inverted:
    cmp r11b, r10b
    jb .less
.ordered:
    cmp r10b, r11b
    je .equal
    ; a > b: the candidate suffix replaces the current maximum.
    mov rax, rbx
    inc rbx
    xor ecx, ecx
    mov r8, 1
    jmp .loop
.less:
    lea rbx, [rbx + rcx + 1]
    xor ecx, ecx
    mov r8, rbx
    sub r8, rax
    jmp .loop
.equal:
    lea r9, [rcx + 1]
    cmp r9, r8
    je .whole_period
    inc rcx
    jmp .loop
.whole_period:
    add rbx, r8
    xor ecx, ecx
    jmp .loop
.done:
    mov rdx, r8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Critical factorization: the later of the maximal-suffix cuts for the two
; alphabet orders.  rdi=needle, rsi=length -> rax=cut, rdx=right period.
two_way_factorize:
    push rbx
    push rbp
    push r12
    push r13
    mov r12, rdi
    mov r13, rsi
    xor edx, edx
    call two_way_lex
    mov rbx, rax
    mov rbp, rdx
    mov rdi, r12
    mov rsi, r13
    mov edx, 1
    call two_way_lex
    cmp rbx, rax
    jle .out
    mov rax, rbx
    mov rdx, rbp
.out:
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; two_way_u8(rdi=context) -> eax
two_way_u8:
    test rdi, rdi
    jz .bad
    cmp qword [rdi + TW_PATTERN], 0
    je .bad
    mov rcx, [rdi + TW_PLEN]
    test rcx, rcx
    jz .bad
    mov rdx, [rdi + TW_TLEN]
    test rdx, rdx
    jz .check_output
    cmp qword [rdi + TW_TEXT], 0
    je .bad
.check_output:
    mov rax, [rdi + TW_CAP]
    test rax, rax
    jz .output_ok
    cmp qword [rdi + TW_OFFSETS], 0
    je .bad
.output_ok:
    mov qword [rdi + TW_COUNT], 0

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 112
    mov r12, rdi
    mov r13, [r12 + TW_TEXT]
    mov r14, [r12 + TW_PATTERN]
    mov r15, [r12 + TW_TLEN]
    mov rbp, [r12 + TW_PLEN]
    mov rbx, [r12 + TW_OFFSETS]
    mov [rsp + 48], rbx          ; offsets
    mov rax, [r12 + TW_CAP]
    mov [rsp + 56], rax          ; capacity
    mov qword [rsp + 40], 0      ; count

    cmp rbp, r15
    ja .success

    mov rdi, r14
    mov rsi, rbp
    call two_way_factorize
    mov [rsp + 0], rax           ; cut
    mov [rsp + 8], rdx           ; right-half period

    ; The whole needle is periodic when its first cut bytes repeat at period.
    xor rcx, rcx
.periodic_check:
    cmp rcx, [rsp + 0]
    jae .periodic
    movzx eax, byte [r14 + rcx]
    mov rdx, rcx
    add rdx, [rsp + 8]
    cmp al, [r14 + rdx]
    jne .long_period
    inc rcx
    jmp .periodic_check
.long_period:
    mov qword [rsp + 16], 0
    ; period = max(cut, pattern_length - cut) + 1
    mov rax, rbp
    sub rax, [rsp + 0]
    cmp rax, [rsp + 0]
    jae .have_long
    mov rax, [rsp + 0]
.have_long:
    inc rax
    mov [rsp + 8], rax
    jmp .search_start
.periodic:
    mov qword [rsp + 16], 1

.search_start:
    mov qword [rsp + 24], 0      ; window
    mov qword [rsp + 32], 0      ; memory

.search:
    mov rax, [rsp + 24]
    add rax, rbp
    cmp rax, r15
    ja .success
    cmp qword [rsp + 16], 0
    je .search_long

    ; Periodic search: compare the right half starting at max(cut, memory).
    mov rcx, [rsp + 0]
    mov rdx, [rsp + 32]
    cmp rdx, rcx
    jbe .p_right
    mov rcx, rdx
.p_right:
    cmp rcx, rbp
    jae .p_right_ok
    mov rax, [rsp + 24]
    add rax, rcx
    movzx edx, byte [r14 + rcx]
    cmp dl, [r13 + rax]
    jne .p_right_miss
    inc rcx
    jmp .p_right
.p_right_miss:
    mov qword [rsp + 32], 0
    mov rax, rcx
    sub rax, [rsp + 0]
    inc rax
    add [rsp + 24], rax
    jmp .search
.p_right_ok:
    mov rcx, [rsp + 32]
.p_left:
    cmp rcx, [rsp + 0]
    jae .p_match
    mov rax, [rsp + 24]
    add rax, rcx
    movzx edx, byte [r14 + rcx]
    cmp dl, [r13 + rax]
    jne .p_left_miss
    inc rcx
    jmp .p_left
.p_left_miss:
    mov rax, [rsp + 8]
    add [rsp + 24], rax
    mov rax, rbp
    sub rax, [rsp + 8]
    mov [rsp + 32], rax
    jmp .search
.p_match:
    call .record
    test eax, eax
    jnz .full
    mov rax, [rsp + 8]
    add [rsp + 24], rax
    mov rax, rbp
    sub rax, [rsp + 8]
    mov [rsp + 32], rax
    jmp .search

    ; Long-period search: no memory and no overlap.
.search_long:
    mov rcx, [rsp + 0]
.l_right:
    cmp rcx, rbp
    jae .l_right_ok
    mov rax, [rsp + 24]
    add rax, rcx
    movzx edx, byte [r14 + rcx]
    cmp dl, [r13 + rax]
    jne .l_right_miss
    inc rcx
    jmp .l_right
.l_right_miss:
    mov rax, rcx
    sub rax, [rsp + 0]
    inc rax
    add [rsp + 24], rax
    jmp .search
.l_right_ok:
    xor ecx, ecx
.l_left:
    cmp rcx, [rsp + 0]
    jae .l_match
    mov rax, [rsp + 24]
    add rax, rcx
    movzx edx, byte [r14 + rcx]
    cmp dl, [r13 + rax]
    jne .l_left_miss
    inc rcx
    jmp .l_left
.l_left_miss:
    mov rax, [rsp + 8]
    add [rsp + 24], rax
    jmp .search
.l_match:
    call .record
    test eax, eax
    jnz .full
    mov rax, [rsp + 8]
    add [rsp + 24], rax
    jmp .search

; Local subroutine: append the current window offset.
; Returns eax=0 or 1 when the output is full.  Preserves all other state.
; The call adds one return address, so caller locals shift by 8.
.record:
    mov rax, [rsp + 48]          ; count
    cmp rax, [rsp + 64]          ; capacity
    jae .record_full
    mov rdx, [rsp + 56]          ; offsets
    mov rcx, [rsp + 32]          ; window
    mov [rdx + rax*8], rcx
    inc rax
    mov [rsp + 48], rax
    xor eax, eax
    ret
.record_full:
    mov eax, 1
    ret

.success:
    mov rax, [rsp + 40]
    mov [r12 + TW_COUNT], rax
    xor eax, eax
    jmp .out
.full:
    mov rax, [rsp + 40]
    mov [r12 + TW_COUNT], rax
    mov eax, TW_EFULL
.out:
    add rsp, 112
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, TW_EINVAL
    ret
