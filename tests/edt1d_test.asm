; Independent 1D squared-distance transform tests.
format ELF64
use64
include '../lib/numeric/edt1d_sq_f32.inc'
extrn edt1d_sq_f32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [samples]
    mov esi, 5
    lea rdx, [dist]
    lea rcx, [vwork]
    lea r8, [zwork]
    call edt1d_sq_f32
    test eax, eax
    jnz fail1
    cmp dword [dist], 0x00000000
    jne fail2
    cmp dword [dist + 4], 0x3F800000       ; 1
    jne fail2
    cmp dword [dist + 8], 0x40800000       ; 4
    jne fail2
    cmp dword [dist + 12], 0x3F800000      ; 1
    jne fail2
    cmp dword [dist + 16], 0x00000000
    jne fail2

    ; A single sample is its own result.
    lea rdi, [one]
    mov esi, 1
    lea rdx, [dist]
    lea rcx, [vwork]
    lea r8, [zwork]
    call edt1d_sq_f32
    test eax, eax
    jnz fail3
    cmp dword [dist], 0x40E00000           ; 7
    jne fail3

    ; Invalid arguments are rejected before output changes.
    mov dword [dist], 0x12345678
    lea rdi, [samples]
    xor esi, esi
    lea rdx, [dist]
    lea rcx, [vwork]
    lea r8, [zwork]
    call edt1d_sq_f32
    test eax, eax
    jz fail4
    cmp dword [dist], 0x12345678
    jne fail4
    lea rdi, [samples]
    mov esi, 5
    lea rdx, [samples]
    lea rcx, [vwork]
    lea r8, [zwork]
    call edt1d_sq_f32
    test eax, eax
    jz fail4
    lea rdi, [negative]
    mov esi, 2
    lea rdx, [dist]
    lea rcx, [vwork]
    lea r8, [zwork]
    call edt1d_sq_f32
    test eax, eax
    jz fail4
    lea rdi, [notfinite]
    mov esi, 2
    lea rdx, [dist]
    lea rcx, [vwork]
    lea r8, [zwork]
    call edt1d_sq_f32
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
samples: dd 0.0, 9.0, 9.0, 9.0, 0.0
one: dd 7.0
negative: dd 0.0, -1.0
notfinite: dd 0.0, 0x7F800000

section '.bss' writeable align 16
dist: rd 8
vwork: rd 8
zwork: rd 9
