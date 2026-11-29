; Independent 2D squared-distance transform tests.
format ELF64
use64
include '../lib/numeric/edt2d_sq_f32.inc'
extrn edt2d_work_size
extrn edt2d_sq_f32

section '.text' executable
public _start
_start:
    cld
    mov edi, 3
    mov esi, 2
    call edt2d_work_size
    cmp rax, 76
    jne fail1
    lea rdi, [grid]
    mov esi, 3
    mov edx, 2
    lea rcx, [dst]
    lea r8, [work]
    call edt2d_sq_f32
    test eax, eax
    jnz fail2
    cmp dword [dst], 0x00000000
    jne fail2
    cmp dword [dst + 4], 0x3F800000        ; 1
    jne fail2
    cmp dword [dst + 8], 0x40000000        ; 2
    jne fail2
    cmp dword [dst + 12], 0x3F800000       ; 1
    jne fail2
    cmp dword [dst + 16], 0x00000000
    jne fail2
    cmp dword [dst + 20], 0x3F800000       ; 1
    jne fail2

    ; A 1x1 transform returns the sample.
    lea rdi, [single]
    mov esi, 1
    mov edx, 1
    lea rcx, [dst]
    lea r8, [work]
    call edt2d_sq_f32
    test eax, eax
    jnz fail3
    cmp dword [dst], 0x40E00000            ; 7
    jne fail3

    ; Invalid dimensions and pointers are rejected.
    xor edi, edi
    mov esi, 4
    call edt2d_work_size
    test rax, rax
    jnz fail4
    mov edi, 3
    xor esi, esi
    call edt2d_work_size
    test rax, rax
    jnz fail4
    mov edi, 0xFFFFFFFF
    mov esi, 0xFFFFFFFF
    call edt2d_work_size
    test rax, rax
    jnz fail4
    lea rdi, [grid]
    xor esi, esi
    mov edx, 2
    lea rcx, [dst]
    lea r8, [work]
    call edt2d_sq_f32
    test eax, eax
    jz fail4
    lea rdi, [grid]
    mov esi, 3
    mov edx, 2
    lea rcx, [dst]
    xor r8d, r8d
    call edt2d_sq_f32
    test eax, eax
    jz fail4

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
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' writeable align 16
grid: dd 0.0, 1000.0, 1000.0, 1000.0, 0.0, 1000.0
single: dd 7.0

section '.bss' writeable align 16
dst: rd 8
work: rb 256
