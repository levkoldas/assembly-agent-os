; dds_i64.asm - signed wrapper over the positive DDSketch owner.

format ELF64
use64

include 'dds_i64.inc'

extrn dds_init
extrn dds_add
extrn dds_quantile
extrn dds_merge
extrn dds_count

public dds_i64_init
public dds_i64_add
public dds_i64_quantile
public dds_i64_merge
public dds_i64_count

section '.text' executable

dds_i64_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    test ecx, ecx
    jz .bad
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14d, ecx
    lea rdi, [rbx + DDSI_POS]
    mov rsi, r12
    mov edx, r14d
    call dds_init
    test eax, eax
    jnz .bad_pop
    lea rdi, [rbx + DDSI_NEG]
    mov rsi, r13
    mov edx, r14d
    movsd xmm0, [rbx + DDSI_POS + DDS_ALPHA]
    call dds_init
    test eax, eax
    jnz .bad_pop
    mov qword [rbx + DDSI_ZEROS], 0
    mov dword [rbx + DDSI_VALID], 1
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, 1
.out:
    add rsp, 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

dds_i64_add:
    test rdi, rdi
    jz .bad
    cmp dword [rdi + DDSI_VALID], 1
    jne .bad
    test rsi, rsi
    jz .zero
    js .negative
    lea rdi, [rdi + DDSI_POS]
    jmp dds_add
.negative:
    neg rsi
    lea rdi, [rdi + DDSI_NEG]
    jmp dds_add
.zero:
    inc qword [rdi + DDSI_ZEROS]
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

dds_i64_count:
    test rdi, rdi
    jz .bad
    push rbx
    push r12
    push r13
    mov rbx, rdi
    lea rdi, [rbx + DDSI_POS]
    call dds_count
    mov r12, rax
    lea rdi, [rbx + DDSI_NEG]
    call dds_count
    add rax, r12
    add rax, [rbx + DDSI_ZEROS]
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov rax, -1
    ret

dds_i64_quantile:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .bad
    test rsi, rsi
    jz .bad
    cmp dword [rdi + DDSI_VALID], 1
    jne .bad
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    lea rdi, [rbx + DDSI_NEG]
    call dds_count
    mov r14, rax
    test r12, r12
    jz .bad_pop
    cmp r12, r14
    ja .positive_side
    ; Magnitude rank counted from the largest negative magnitude.
    mov rsi, r14
    sub rsi, r12
    inc rsi
    lea rdi, [rbx + DDSI_NEG]
    sub rsp, 16
    mov rdx, rsp
    call dds_quantile
    test eax, eax
    jnz .bad_slot
    mov rax, [rsp]                  ; magnitude at local slot
    add rsp, 16
    ; A relative-error estimate just beyond 2^63 saturates at INT64_MIN.
    mov rcx, 0x8000000000000000
    cmp rax, rcx
    jbe .magnitude_ok
    mov rax, rcx
.magnitude_ok:
    neg rax
    mov [r13], rax
    xor eax, eax
    jmp .out
.positive_side:
    sub r12, r14
    cmp r12, [rbx + DDSI_ZEROS]
    ja .positive_value
    mov qword [r13], 0
    xor eax, eax
    jmp .out
.positive_value:
    sub r12, [rbx + DDSI_ZEROS]
    lea rdi, [rbx + DDSI_POS]
    mov rsi, r12
    mov rdx, r13
    call dds_quantile
    jmp .out
.bad_slot:
    add rsp, 16
.bad_pop:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

dds_i64_merge:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp rdi, rsi
    je .bad
    cmp dword [rdi + DDSI_VALID], 1
    jne .bad
    cmp dword [rsi + DDSI_VALID], 1
    jne .bad
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    lea rdi, [rbx + DDSI_POS]
    lea rsi, [r12 + DDSI_POS]
    call dds_merge
    test eax, eax
    jnz .bad_pop
    lea rdi, [rbx + DDSI_NEG]
    lea rsi, [r12 + DDSI_NEG]
    call dds_merge
    test eax, eax
    jnz .bad_pop
    mov rax, [r12 + DDSI_ZEROS]
    add [rbx + DDSI_ZEROS], rax
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, 1
.out:
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    ret
