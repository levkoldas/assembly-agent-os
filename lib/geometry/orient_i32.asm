include 'orient_i32.inc'

format ELF64
use64

section '.text' executable

public orient_i32
extrn ck_mul_i64_i128

; orient_i32(rdi=&a, rsi=&b, rdx=&c)
orient_i32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    movsxd r12, dword [rsi + PT_X]
    movsxd rax, dword [rdi + PT_X]
    sub r12, rax
    movsxd r13, dword [rsi + PT_Y]
    movsxd rax, dword [rdi + PT_Y]
    sub r13, rax
    movsxd r14, dword [rdx + PT_X]
    movsxd rax, dword [rdi + PT_X]
    sub r14, rax
    movsxd r15, dword [rdx + PT_Y]
    movsxd rax, dword [rdi + PT_Y]
    sub r15, rax
    mov rdi, r12
    mov rsi, r15
    call ck_mul_i64_i128
    mov rbx, rax
    mov rbp, rdx
    mov rdi, r13
    mov rsi, r14
    call ck_mul_i64_i128
    sub rbx, rax
    sbb rbp, rdx
    xor edx, edx
    test rbp, rbp
    js .negative
    jnz .positive
    test rbx, rbx
    jz .done
.positive:
    mov edx, 1
    jmp .done
.negative:
    mov edx, -1
.done:
    xor eax, eax
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, ORIENT_EINVAL
    xor edx, edx
    ret
