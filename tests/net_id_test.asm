; net_id tests: RFC 6528 ISN and RFC 6056 port offsets against SipHash-2-4
; reference vectors (Aumasson & Bernstein, vectors.h), key separation and
; clock monotonicity.
format ELF64
use64
include '../lib/net/net_id.inc'
extrn net_id_isn
extrn net_id_port_offset

section '.text' executable
public _start
_start:
    cld
    ; F for key 00..0f, message 00..0e is the reference tag 0xa129ca6149be45e5;
    ; with M = 0 the ISN is its low 32 bits.
    lea rdi, [key_a]
    lea rsi, [tuple]
    mov edx, 15
    xor ecx, ecx
    call net_id_isn
    cmp eax, 0x49BE45E5
    jne fail1

    ; M advances once per 4096 ns.
    lea rdi, [key_a]
    lea rsi, [tuple]
    mov edx, 15
    mov ecx, 4096 * 10 + 4095
    call net_id_isn
    cmp eax, 0x49BE45E5 + 10
    jne fail2

    ; Same tuple, same key, later clock: strictly later sequence space.
    lea rdi, [key_a]
    lea rsi, [tuple]
    mov edx, 15
    mov rcx, 1000000000
    call net_id_isn
    mov ebx, eax
    lea rdi, [key_a]
    lea rsi, [tuple]
    mov edx, 15
    mov rcx, 1000004096
    call net_id_isn
    sub eax, ebx
    cmp eax, 1
    jne fail3

    ; A different key yields a different ISN and port offset for one tuple.
    lea rdi, [key_b]
    lea rsi, [tuple]
    mov edx, 15
    xor ecx, ecx
    call net_id_isn
    cmp eax, 0x49BE45E5
    je fail4
    lea rdi, [key_a]
    lea rsi, [tuple]
    mov edx, 15
    call net_id_port_offset
    cmp eax, 0x49BE45E5
    jne fail5
    lea rdi, [key_b]
    lea rsi, [tuple]
    mov edx, 15
    call net_id_port_offset
    cmp eax, 0x49BE45E5
    je fail6

    xor edi, edi
    mov eax, 60
    syscall

fail1:
    mov edi, 1
    jmp fail
fail2:
    mov edi, 2
    jmp fail
fail3:
    mov edi, 3
    jmp fail
fail4:
    mov edi, 4
    jmp fail
fail5:
    mov edi, 5
    jmp fail
fail6:
    mov edi, 6
fail:
    mov eax, 60
    syscall

section '.rodata' align 16
key_a: db 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15
key_b: db 1,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15
tuple: db 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14
