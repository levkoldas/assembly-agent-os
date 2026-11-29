; sorted_set_u32.asm - intersection and union of sorted unique u32 sets.

format ELF64
use64

include 'sorted_set_u32.inc'

public sorted_intersect_u32
public sorted_intersect_gallop_u32
public sorted_union_u32

section '.text' executable

; Common argument validation for both operations.
; Returns eax 1 if valid, 0 otherwise. Does not preserve caller registers.
sorted_validate:
    test rsi, rsi
    jz .a_empty
    test rdi, rdi
    jz .bad
.a_empty:
    test rcx, rcx
    jz .b_empty
    test rdx, rdx
    jz .bad
.b_empty:
    test r9, r9
    jz .out_empty
    test r8, r8
    jz .bad
.out_empty:
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret

sorted_intersect_u32:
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
    mov r15, r9
    call sorted_validate
    test eax, eax
    jz .bad_pop

    ; Counting pass.
    xor r8d, r8d                    ; i
    xor r9d, r9d                    ; j
    xor r10d, r10d                  ; count
.count:
    cmp r8, rbp
    jae .count_done
    cmp r9, r13
    jae .count_done
    mov eax, [rbx + r8*4]
    mov edx, [r12 + r9*4]
    cmp eax, edx
    jb .adv_a
    ja .adv_b
    inc r10
    inc r8
    inc r9
    jmp .count
.adv_a:
    inc r8
    jmp .count
.adv_b:
    inc r9
    jmp .count
.count_done:
    cmp r10, r15
    ja .bad_pop
    ; Writing pass.
    xor r8d, r8d
    xor r9d, r9d
    xor r11d, r11d
.write:
    cmp r8, rbp
    jae .done
    cmp r9, r13
    jae .done
    mov eax, [rbx + r8*4]
    mov edx, [r12 + r9*4]
    cmp eax, edx
    jb .wadv_a
    ja .wadv_b
    mov [r14 + r11*4], eax
    inc r11
    inc r8
    inc r9
    jmp .write
.wadv_a:
    inc r8
    jmp .write
.wadv_b:
    inc r9
    jmp .write
.done:
    mov rax, r11
    jmp .out
.bad_pop:
    mov rax, -1
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Advance from i to the first index with arr[index] >= x.
; rdi=arr, rsi=n, rdx=i, ecx=x -> rax new index (n if none).
; Preserves RBX, RBP, R12-R15; clobbers other registers.
sorted_gallop_advance:
    mov rax, rdx
    cmp rax, rsi
    jae .ret
    mov r8d, [rdi + rax*4]
    cmp r8d, ecx
    jae .ret
    lea r8, [rdx + 1]
    cmp r8, rsi
    jae .ret_n
    mov r9, 1
.gallop:
    lea r10, [r8 + r9 - 1]
    cmp r10, rsi
    jae .over
    mov r11d, [rdi + r10*4]
    cmp r11d, ecx
    jae .search
    shl r9, 1
    jmp .gallop
.over:
    lea r10, [rsi - 1]
.search:
    cmp r8, r10
    jae .finish
    lea r11, [r8 + r10]
    shr r11, 1
    mov eax, [rdi + r11*4]
    cmp eax, ecx
    jb .lower
    mov r10, r11
    jmp .search
.lower:
    lea r8, [r11 + 1]
    jmp .search
.finish:
    cmp r8, rsi
    jae .ret_n
    mov eax, [rdi + r8*4]
    cmp eax, ecx
    jb .ret_n
    mov rax, r8
    ret
.ret_n:
    mov rax, rsi
    ret
.ret:
    ret

sorted_intersect_gallop_u32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    mov r14, r8
    mov r15, r9
    call sorted_validate
    test eax, eax
    jz .bad

    ; Iterate the shorter set and gallop in the longer set.
    cmp rbp, r13
    jbe .ordered
    xchg rbx, r12
    xchg rbp, r13
.ordered:
    mov qword [rsp + 0], 0        ; long index
    mov qword [rsp + 8], 0        ; short index
    mov qword [rsp + 16], 0       ; count
.count_loop:
    mov rax, [rsp + 8]
    cmp rax, rbp
    jae .count_done
    mov rdx, [rsp + 0]
    cmp rdx, r13
    jae .count_done
    mov ecx, [rbx + rax*4]
    mov rdi, r12
    mov rsi, r13
    call sorted_gallop_advance
    mov [rsp + 0], rax
    cmp rax, r13
    jae .count_done
    mov edx, [r12 + rax*4]
    cmp edx, ecx
    jne .count_next
    inc qword [rsp + 16]
    inc rax
    mov [rsp + 0], rax
.count_next:
    inc qword [rsp + 8]
    jmp .count_loop
.count_done:
    mov rax, [rsp + 16]
    cmp rax, r15
    ja .bad

    ; Writing pass repeats the same search.
    mov qword [rsp + 0], 0
    mov qword [rsp + 8], 0
    mov qword [rsp + 24], 0
.write_loop:
    mov rax, [rsp + 8]
    cmp rax, rbp
    jae .done
    mov rdx, [rsp + 0]
    cmp rdx, r13
    jae .done
    mov ecx, [rbx + rax*4]
    mov rdi, r12
    mov rsi, r13
    call sorted_gallop_advance
    mov [rsp + 0], rax
    cmp rax, r13
    jae .done
    mov edx, [r12 + rax*4]
    cmp edx, ecx
    jne .write_next
    mov r11, [rsp + 24]
    mov [r14 + r11*4], ecx
    inc r11
    mov [rsp + 24], r11
    inc rax
    mov [rsp + 0], rax
.write_next:
    inc qword [rsp + 8]
    jmp .write_loop
.done:
    mov rax, [rsp + 24]
    jmp .out
.bad:
    mov rax, -1
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

sorted_union_u32:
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
    mov r15, r9
    call sorted_validate
    test eax, eax
    jz .bad_pop

    ; Counting pass: every distinct value once.
    xor r8d, r8d
    xor r9d, r9d
    xor r10d, r10d
.count:
    cmp r8, rbp
    jae .tail_b
    cmp r9, r13
    jae .tail_a
    mov eax, [rbx + r8*4]
    mov edx, [r12 + r9*4]
    cmp eax, edx
    jb .ca
    ja .cb
    inc r10
    inc r8
    inc r9
    jmp .count
.ca:
    inc r10
    inc r8
    jmp .count
.cb:
    inc r10
    inc r9
    jmp .count
.tail_a:
    mov rax, rbp
    sub rax, r8
    add r10, rax
    jmp .count_done
.tail_b:
    mov rax, r13
    sub rax, r9
    add r10, rax
.count_done:
    cmp r10, r15
    ja .bad_pop
    xor r8d, r8d
    xor r9d, r9d
    xor r11d, r11d
.write:
    cmp r8, rbp
    jae .copy_b
    cmp r9, r13
    jae .copy_a
    mov eax, [rbx + r8*4]
    mov edx, [r12 + r9*4]
    cmp eax, edx
    jb .wa
    ja .wb
    mov [r14 + r11*4], eax
    inc r11
    inc r8
    inc r9
    jmp .write
.wa:
    mov [r14 + r11*4], eax
    inc r11
    inc r8
    jmp .write
.wb:
    mov [r14 + r11*4], edx
    inc r11
    inc r9
    jmp .write
.copy_a:
    cmp r8, rbp
    jae .done
    mov eax, [rbx + r8*4]
    mov [r14 + r11*4], eax
    inc r11
    inc r8
    jmp .copy_a
.copy_b:
    cmp r9, r13
    jae .done
    mov eax, [r12 + r9*4]
    mov [r14 + r11*4], eax
    inc r11
    inc r9
    jmp .copy_b
.done:
    mov rax, r11
    jmp .out
.bad_pop:
    mov rax, -1
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
