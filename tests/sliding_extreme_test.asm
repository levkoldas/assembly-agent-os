; Independent sliding min/max tests.
format ELF64
use64
include '../lib/numeric/sliding_extreme_f32.inc'
extrn sliding_min_f32
extrn sliding_max_f32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [samples]
    mov esi, 8
    lea rdx, [dst]
    mov ecx, 3
    lea r8, [deque]
    call sliding_min_f32
    test eax, eax
    jnz fail1
    cmp dword [dst], 0x3F800000          ; 1
    jne fail2
    cmp dword [dst + 4], 0x3F800000
    jne fail2
    cmp dword [dst + 8], 0x3F800000
    jne fail2
    cmp dword [dst + 12], 0x3F800000
    jne fail2
    cmp dword [dst + 16], 0x40000000     ; 2
    jne fail2
    cmp dword [dst + 20], 0x40000000
    jne fail2

    lea rdi, [samples]
    mov esi, 8
    lea rdx, [dst]
    mov ecx, 3
    lea r8, [deque]
    call sliding_max_f32
    test eax, eax
    jnz fail3
    cmp dword [dst], 0x40800000          ; 4
    jne fail3
    cmp dword [dst + 4], 0x40800000
    jne fail3
    cmp dword [dst + 8], 0x40A00000      ; 5
    jne fail3
    cmp dword [dst + 12], 0x41100000     ; 9
    jne fail3
    cmp dword [dst + 16], 0x41100000
    jne fail3
    cmp dword [dst + 20], 0x41100000
    jne fail3

    ; A window of one copies the input.
    lea rdi, [samples]
    mov esi, 8
    lea rdx, [dst]
    mov ecx, 1
    lea r8, [deque]
    call sliding_min_f32
    test eax, eax
    jnz fail4
    lea rsi, [samples]
    lea rdi, [dst]
    mov ecx, 8
    repe cmpsd
    jne fail4

    ; Invalid windows, aliasing and non-finite samples are rejected.
    lea rdi, [samples]
    mov esi, 8
    lea rdx, [dst]
    xor ecx, ecx
    lea r8, [deque]
    call sliding_min_f32
    test eax, eax
    jz fail5
    lea rdi, [samples]
    mov esi, 8
    lea rdx, [dst]
    mov ecx, 9
    lea r8, [deque]
    call sliding_min_f32
    test eax, eax
    jz fail5
    lea rdi, [samples]
    mov esi, 8
    lea rdx, [samples]
    mov ecx, 3
    lea r8, [deque]
    call sliding_min_f32
    test eax, eax
    jz fail5
    lea rdi, [notfinite]
    mov esi, 3
    lea rdx, [dst]
    mov ecx, 2
    lea r8, [deque]
    call sliding_max_f32
    test eax, eax
    jz fail5

    xor edi, edi
    mov eax, 60
    syscall

fail1:
    mov eax, 1
    jmp fail
fail2:
    mov eax, 2
    jmp fail
fail3:
    mov eax, 3
    jmp fail
fail4:
    mov eax, 4
    jmp fail
fail5:
    mov eax, 5
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' writeable align 16
samples: dd 3.0, 1.0, 4.0, 1.0, 5.0, 9.0, 2.0, 6.0
notfinite: dd 1.0, 0x7F800000, 2.0

section '.bss' writeable align 16
dst: rd 8
deque: rd 8
