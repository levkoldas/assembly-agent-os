; philox_u64.asm - Philox4x64-10 reference bijection.
;
; Matches the Random123 round definition: each round multiplies ctr[0] by M0
; and ctr[2] by M1, folds the high/low halves back, and mixes the two key
; words. The key is bumped by the Weyl constants before rounds 2..10.

format ELF64
use64

include 'philox_u64.inc'

public philox4x64_10
public philox4x64_inc

section '.text' executable

; philox4x64_10(rdi=ctr u64[4], rsi=key u64[2]) -> counter replaced.
philox4x64_10:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    push rdi
    push rsi
    mov r12, [rdi]
    mov r13, [rdi + 8]
    mov r14, [rdi + 16]
    mov r15, [rdi + 24]
    mov rbx, [rsi]
    mov rbp, [rsi + 8]
    mov r10d, 10
.round:
    mov rax, PHILOX_M0
    mul r12
    mov r8, rdx                     ; hi0
    mov r9, rax                     ; lo0
    mov rax, PHILOX_M1
    mul r14
    ; rdx=hi1, rax=lo1
    mov rcx, rdx
    xor rcx, r13
    xor rcx, rbx                    ; new c0
    mov r11, r8
    xor r11, r15
    xor r11, rbp                    ; new c2
    mov r12, rcx
    mov r13, rax
    mov r14, r11
    mov r15, r9
    mov rax, PHILOX_W0
    add rbx, rax
    mov rax, PHILOX_W1
    add rbp, rax
    dec r10d
    jnz .round
    pop rsi
    pop rdi
    mov [rdi], r12
    mov [rdi + 8], r13
    mov [rdi + 16], r14
    mov [rdi + 24], r15
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; philox4x64_inc(rdi=ctr u64[4]) -> eax carry out of the 256-bit counter.
philox4x64_inc:
    mov rax, [rdi]
    inc rax
    mov [rdi], rax
    test rax, rax
    jnz .done
    mov rax, [rdi + 8]
    inc rax
    mov [rdi + 8], rax
    test rax, rax
    jnz .done
    mov rax, [rdi + 16]
    inc rax
    mov [rdi + 16], rax
    test rax, rax
    jnz .done
    mov rax, [rdi + 24]
    inc rax
    mov [rdi + 24], rax
    test rax, rax
    jnz .done
    mov eax, 1
    ret
.done:
    xor eax, eax
    ret
