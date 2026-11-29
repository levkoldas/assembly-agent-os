; select_u64.asm - exact kth order statistic by median-of-medians.

format ELF64
use64

include 'select_u64.inc'

public select_u64

section '.text' executable

; Internal selection on a base pointer.  rdi=base, rsi=n, rdx=k, rcx=work.
; Returns the selected value in rax.  Assumes 0 < k < n and adequate work.
select_rec:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx

.again:
    cmp r13, SEL_GROUP
    jbe .base

    ; m = ceil(n/5) medians.
    mov rax, r13
    xor edx, edx
    mov rcx, SEL_GROUP
    div rcx
    test rdx, rdx
    jz .have_m
    inc rax
.have_m:
    mov [rsp + 0], rax

    xor r9, r9
.group_loop:
    cmp r9, [rsp + 0]
    jae .medians
    imul r10, r9, SEL_GROUP
    mov r11, SEL_GROUP
    lea rax, [r10 + SEL_GROUP]
    cmp rax, r13
    jbe .group_size
    mov r11, r13
    sub r11, r10
.group_size:
    lea rdx, [r12 + r10*8]
    mov rcx, 1
.isort_i:
    cmp rcx, r11
    jae .isort_done
    mov rax, [rdx + rcx*8]
    mov r8, rcx
.isort_j:
    test r8, r8
    jz .isort_place
    mov rbx, [rdx + r8*8 - 8]
    cmp rbx, rax
    jbe .isort_place
    mov [rdx + r8*8], rbx
    dec r8
    jmp .isort_j
.isort_place:
    mov [rdx + r8*8], rax
    inc rcx
    jmp .isort_i
.isort_done:
    mov rax, r11
    shr rax, 1
    add rax, r10
    mov rax, [r12 + rax*8]
    mov [r15 + r9*8], rax
    inc r9
    jmp .group_loop

.medians:
    mov rdi, r15
    mov rsi, [rsp + 0]
    mov rdx, rsi
    shr rdx, 1
    mov rcx, r15
    call select_rec
    mov rbp, rax

    ; Three-way partition around the pivot.
    xor r8, r8                    ; scan
    xor r9, r9                    ; less end
    mov r10, r13                  ; greater start
.partition:
    cmp r8, r10
    jae .partition_done
    mov rax, [r12 + r8*8]
    cmp rax, rbp
    jb .less
    ja .greater
    inc r8
    jmp .partition
.less:
    mov rax, [r12 + r8*8]
    mov rdx, [r12 + r9*8]
    mov [r12 + r9*8], rax
    mov [r12 + r8*8], rdx
    inc r9
    inc r8
    jmp .partition
.greater:
    dec r10
    mov rax, [r12 + r10*8]
    mov rdx, [r12 + r8*8]
    mov [r12 + r10*8], rdx
    mov [r12 + r8*8], rax
    jmp .partition
.partition_done:
    cmp r14, r9
    jb .left
    cmp r14, r10
    jb .equal
    sub r14, r10
    lea r12, [r12 + r10*8]
    sub r13, r10
    jmp .again
.left:
    mov r13, r9
    jmp .again
.equal:
    mov rax, rbp
    jmp .out

.base:
    lea rdx, [r12]
    mov rcx, 1
.bsort_i:
    cmp rcx, r13
    jae .base_done
    mov rax, [rdx + rcx*8]
    mov r8, rcx
.bsort_j:
    test r8, r8
    jz .bsort_place
    mov rbx, [rdx + r8*8 - 8]
    cmp rbx, rax
    jbe .bsort_place
    mov [rdx + r8*8], rbx
    dec r8
    jmp .bsort_j
.bsort_place:
    mov [rdx + r8*8], rax
    inc rcx
    jmp .bsort_i
.base_done:
    mov rax, [r12 + r14*8]
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; select_u64(rdi=values, rsi=n, rdx=k, rcx=out, r8=work, r9=workcap)
select_u64:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbx, r8
    mov rbp, r9
    test r12, r12
    jz .bad
    test r15, r15
    jz .bad
    test r13, r13
    jz .bad
    cmp r14, r13
    jae .bad

    cmp r13, SEL_GROUP
    jbe .invoke
    ; required = ceil(n/5) * 8
    mov rax, r13
    xor edx, edx
    mov rcx, SEL_GROUP
    div rcx
    test rdx, rdx
    jz .required
    inc rax
.required:
    mov rcx, 8
    mul rcx
    test rdx, rdx
    jnz .ework
    cmp rbp, rax
    jb .ework
    test rbx, rbx
    jz .ework

.invoke:
    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    mov rcx, rbx
    call select_rec
    mov [r15], rax
    xor eax, eax
    jmp .out
.ework:
    mov eax, SEL_EWORK
    jmp .out
.bad:
    mov eax, SEL_EINVAL
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
