; Galloping intersection benchmark: 2048-value short set against a
; 1,000,000-value sorted long set.  Reports cycles per call.

format ELF64
use64

include '../lib/sequence/sorted_set_u32.inc'
extrn sorted_intersect_gallop_u32

SHORT_N = 2048
LONG_N = 1000000
ITERS = 100

section '.text' executable
public _start
_start:
    cld
    xor ebx, ebx
.fill_short:
    cmp ebx, SHORT_N
    jae .short_done
    imul eax, ebx, 500
    mov [short_set + rbx*4], eax
    inc ebx
    jmp .fill_short
.short_done:
    xor ebx, ebx
.fill_long:
    cmp ebx, LONG_N
    jae .long_done
    mov [long_set + rbx*4], ebx
    inc ebx
    jmp .fill_long
.long_done:

    lea rdi, [short_set]
    mov esi, SHORT_N
    lea rdx, [long_set]
    mov ecx, LONG_N
    lea r8, [result]
    mov r9d, SHORT_N
    call sorted_intersect_gallop_u32
    cmp rax, 2000
    jne fail
    mov r15, rax

    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r14, rax
    mov r12d, ITERS
.loop:
    lea rdi, [short_set]
    mov esi, SHORT_N
    lea rdx, [long_set]
    mov ecx, LONG_N
    lea r8, [result]
    mov r9d, SHORT_N
    call sorted_intersect_gallop_u32
    cmp rax, r15
    jne fail
    dec r12
    jnz .loop
    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, r14
    xor edx, edx
    mov ecx, ITERS
    div rcx
    mov rbx, rax
    mov rdi, rbx
    call print_hex
    xor edi, edi
    mov eax, 60
    syscall

fail:
    mov edi, 1
    mov eax, 60
    syscall

print_hex:
    push rbx
    mov rbx, rdi
    mov ecx, 16
.loop:
    rol rbx, 4
    mov eax, ebx
    and eax, 15
    cmp al, 10
    jb .digit
    add al, 'a' - 10
    jmp .emit
.digit:
    add al, '0'
.emit:
    mov [buf], al
    push rcx
    mov eax, 1
    mov edi, 1
    lea rsi, [buf]
    mov edx, 1
    syscall
    pop rcx
    dec ecx
    jnz .loop
    mov byte [buf], 10
    mov eax, 1
    mov edi, 1
    lea rsi, [buf]
    mov edx, 1
    syscall
    pop rbx
    ret

section '.bss' writeable align 16
short_set: rb SHORT_N*4
long_set: rb LONG_N*4
result: rb SHORT_N*4
buf: rb 8
