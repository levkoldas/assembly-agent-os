include 'orient_i32.inc'
include 'incircle_i32.inc'

format ELF64
use64

section '.text' executable

public incircle_i32
extrn ck_mul_i64_i128

; rdi=x, rsi=y -> rax=lift_lo, rdx=lift_hi (x*x + y*y as unsigned 128)
incircle_lift:
    mov rax, rdi
    test rax, rax
    jns .x_abs
    neg rax
.x_abs:
    mov rcx, rax
    mul rcx
    mov r8, rax
    mov r9, rdx
    mov rax, rsi
    test rax, rax
    jns .y_abs
    neg rax
.y_abs:
    mov rcx, rax
    mul rcx
    add r8, rax
    adc r9, rdx
    mov rax, r8
    mov rdx, r9
    ret

; rdi=x1, rsi=y1, rdx=x2, rcx=y2 -> rax=lo, rdx=hi of x1*y2 - y1*x2
incircle_cross:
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
    mov rax, rbx
    mov rdx, rbp
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi=cross_lo, rsi=cross_hi, rdx=lift_lo, rcx=lift_hi, r8=out[3]
incircle_term:
    push rbx
    push rbp
    mov r9, rdx
    mov r10, rcx
    xor r11d, r11d
    test rsi, rsi
    jns .absolute
    not rdi
    not rsi
    add rdi, 1
    adc rsi, 0
    mov r11d, 1
.absolute:
    mov rax, rdi
    mul r9
    mov rbx, rax
    mov rbp, rdx
    mov rax, rsi
    mul r9
    add rbp, rax
    adc rdx, 0
    mov rcx, rdx
    mov rax, rdi
    mul r10
    add rbp, rax
    adc rcx, rdx
    mov rax, rsi
    mul r10
    add rcx, rax
    test r11, r11
    jz .store
    not rbx
    not rbp
    not rcx
    add rbx, 1
    adc rbp, 0
    adc rcx, 0
.store:
    mov [r8], rbx
    mov [r8 + 8], rbp
    mov [r8 + 16], rcx
    pop rbp
    pop rbx
    ret

; incircle_i32(rdi=&a, rsi=&b, rdx=&c, rcx=&d)
incircle_i32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    test rcx, rcx
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 88
    movsxd r12, dword [rsi + PT_X]
    movsxd rax, dword [rcx + PT_X]
    sub r12, rax
    movsxd r13, dword [rsi + PT_Y]
    movsxd rax, dword [rcx + PT_Y]
    sub r13, rax
    movsxd r14, dword [rdx + PT_X]
    movsxd rax, dword [rcx + PT_X]
    sub r14, rax
    movsxd r15, dword [rdx + PT_Y]
    movsxd rax, dword [rcx + PT_Y]
    sub r15, rax
    movsxd rbx, dword [rdi + PT_X]
    movsxd rax, dword [rcx + PT_X]
    sub rbx, rax
    movsxd rbp, dword [rdi + PT_Y]
    movsxd rax, dword [rcx + PT_Y]
    sub rbp, rax

    ; alift * cross(b,c)
    mov rdi, r12
    mov rsi, r13
    call incircle_lift
    mov [rsp + 72], rax
    mov [rsp + 80], rdx
    mov rdi, r14
    mov rsi, r15
    mov rdx, rbx
    mov rcx, rbp
    call incircle_cross
    mov rdi, rax
    mov rsi, rdx
    mov rdx, [rsp + 72]
    mov rcx, [rsp + 80]
    lea r8, [rsp]
    call incircle_term

    ; blift * cross(a,c)
    mov rdi, r14
    mov rsi, r15
    call incircle_lift
    mov [rsp + 72], rax
    mov [rsp + 80], rdx
    mov rdi, r12
    mov rsi, r13
    mov rdx, rbx
    mov rcx, rbp
    call incircle_cross
    mov rdi, rax
    mov rsi, rdx
    mov rdx, [rsp + 72]
    mov rcx, [rsp + 80]
    lea r8, [rsp + 24]
    call incircle_term

    ; clift * cross(a,b)
    mov rdi, rbx
    mov rsi, rbp
    call incircle_lift
    mov [rsp + 72], rax
    mov [rsp + 80], rdx
    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    mov rcx, r15
    call incircle_cross
    mov rdi, rax
    mov rsi, rdx
    mov rdx, [rsp + 72]
    mov rcx, [rsp + 80]
    lea r8, [rsp + 48]
    call incircle_term

    mov rbx, [rsp]
    mov rbp, [rsp + 8]
    mov rcx, [rsp + 16]
    add rbx, [rsp + 48]
    adc rbp, [rsp + 56]
    adc rcx, [rsp + 64]
    sub rbx, [rsp + 24]
    sbb rbp, [rsp + 32]
    sbb rcx, [rsp + 40]
    xor edx, edx
    test rcx, rcx
    js .negative
    jnz .positive
    test rbp, rbp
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
    add rsp, 88
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, INCIRCLE_EINVAL
    xor edx, edx
    ret
