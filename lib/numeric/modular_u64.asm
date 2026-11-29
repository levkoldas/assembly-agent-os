; modular_u64.asm - exact unsigned modular arithmetic.

format ELF64
use64

include 'modular_u64.inc'

public mod_add_u64
public mod_sub_u64
public mod_mul_u64
public mod_pow_u64
public mod_inv_u64
public mod_inv_prime_u64

section '.text' executable

; rax = (a+b)%m, inputs < m.
mod_add_u64:
    mov rax, rdi
    add rax, rsi
    jc .overflow
    cmp rax, rdx
    jb .done
    sub rax, rdx
.done:
    ret
.overflow:
    ; 2^64 + low is already >= m; subtract m from the low half.
    sub rax, rdx
    ret

; rax = (a-b)%m, inputs < m.
mod_sub_u64:
    mov rax, rdi
    cmp rax, rsi
    jae .sub
    add rax, rdx
.sub:
    sub rax, rsi
    ret

; rax = (a*b)%m.
mod_mul_u64:
    mov rcx, rdx
    mov rax, rdi
    mul rsi
    div rcx
    mov rax, rdx
    ret

; rax = base^exp mod m.
mod_pow_u64:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi                    ; base
    mov rbp, rsi                    ; exp
    mov r12, rdx                    ; m
    test r12, r12
    jz .zero
    cmp r12, 1
    jne .base
    xor eax, eax
    jmp .out
.base:
    mov rax, rbx
    xor edx, edx
    div r12
    mov rbx, rdx                    ; base %= m
    mov r13, 1                      ; result
.loop:
    test rbp, rbp
    jz .done
    test rbp, 1
    jz .square
    mov rdi, r13
    mov rsi, rbx
    mov rdx, r12
    call mod_mul_u64
    mov r13, rax
.square:
    mov rdi, rbx
    mov rsi, rbx
    mov rdx, r12
    call mod_mul_u64
    mov rbx, rax
    shr rbp, 1
    jmp .loop
.done:
    mov rax, r13
    jmp .out
.zero:
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rax = a^-1 mod p, or -1.  p must be prime and a not divisible by p.
mod_inv_prime_u64:
    cmp rsi, 2
    jb .bad
    mov r8, rsi
    mov rax, rdi
    xor edx, edx
    div r8
    test rdx, rdx
    jz .bad
    mov rdi, rdx                    ; a mod p
    mov rsi, r8
    sub rsi, 2                      ; exponent p-2
    mov rdx, r8
    jmp mod_pow_u64
.bad:
    mov rax, -1
    ret

; rax = a^-1 mod m, or -1 when gcd(a,m) != 1.  m > 1.
mod_inv_u64:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rsi                    ; m
    cmp rbx, 2
    jb .bad
    mov rax, rdi
    xor edx, edx
    div rbx
    mov rbp, rdx                    ; a mod m
    test rbp, rbp
    jz .bad
    xor r12d, r12d                  ; t = 0
    mov r13d, 1                     ; newt = 1
    mov r14, rbx                    ; r = m
    mov r15, rbp                    ; newr = a
.loop:
    test r15, r15
    jz .finish
    mov rax, r14
    xor edx, edx
    div r15                         ; q = r/newr, rem = r%newr
    mov rbp, rax                    ; q
    ; new_t = (t - q*newt) mod m
    mov rdi, rbp
    mov rsi, r13
    mov rdx, rbx
    call mod_mul_u64
    mov rdi, r12
    mov rsi, rax
    mov rdx, rbx
    call mod_sub_u64
    mov r12, r13
    mov r13, rax
    ; new_r = r - q*newr
    mov rax, rbp
    imul rax, r15
    sub r14, rax
    xchg r14, r15                   ; r=old newr, newr=new_r
    jmp .loop
.finish:
    cmp r14, 1
    jne .bad
    mov rax, r12
    jmp .out
.bad:
    mov rax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
