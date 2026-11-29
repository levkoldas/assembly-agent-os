; Independent SplitMix64 and bounded-draw known-answer tests.
format ELF64
use64
extrn rng_next
extrn rng_bounded

section '.text' executable
public _start
_start:
    cld
    mov qword [state], 0
    lea rdi, [state]
    call rng_next
    mov rcx, 0xE220A8397B1DCDAF
    cmp rax, rcx
    jne fail1
    lea rdi, [state]
    call rng_next
    mov rcx, 0x6E789E6AA1B965F4
    cmp rax, rcx
    jne fail1
    lea rdi, [state]
    call rng_next
    mov rcx, 0x06C45D188009454F
    cmp rax, rcx
    jne fail1

    mov qword [state], 0
    lea rdi, [state]
    mov esi, 10
    call rng_bounded
    cmp rax, 8
    jne fail2
    mov qword [state], 0
    lea rdi, [state]
    mov esi, 1000000
    call rng_bounded
    cmp rax, 883310
    jne fail2
    lea rdi, [state]
    xor esi, esi
    call rng_bounded
    cmp rax, -1
    jne fail2

    xor edi, edi
    mov eax, 60
    syscall

fail1:
    mov eax, 1
    jmp fail
fail2:
    mov eax, 2
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.bss' writeable align 8
state: rq 1
