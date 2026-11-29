; Independent rational polyphase resampler tests.
format ELF64
use64
include '../lib/numeric/resample_poly_f32.inc'
extrn resample_poly_init
extrn resample_poly_f32

section '.text' executable
public _start
_start:
    cld
    ; Decimation by two with h=[1,0] selects even input frames.
    lea rdi, [plan]
    mov esi, 1
    mov edx, 2
    mov ecx, 2
    lea r8, [half]
    call resample_poly_init
    test eax, eax
    jnz fail1
    lea rdi, [mono]
    mov esi, 4
    lea rdx, [dst]
    mov ecx, 2
    mov r8d, 1
    lea r9, [plan]
    call resample_poly_f32
    test eax, eax
    jnz fail2
    cmp dword [dst], 0x3F800000         ; 1
    jne fail2
    cmp dword [dst + 4], 0x40400000     ; 3
    jne fail2

    ; Identity filter copies interleaved stereo frames.
    lea rdi, [plan]
    mov esi, 1
    mov edx, 1
    mov ecx, 1
    lea r8, [unity]
    call resample_poly_init
    test eax, eax
    jnz fail3
    lea rdi, [stereo]
    mov esi, 3
    lea rdx, [dst]
    mov ecx, 3
    mov r8d, 2
    lea r9, [plan]
    call resample_poly_f32
    test eax, eax
    jnz fail3
    lea rsi, [stereo]
    lea rdi, [dst]
    mov ecx, 6
    repe cmpsd
    jne fail3

    ; Upsampling by two evaluates the two polyphase branches.
    lea rdi, [plan]
    mov esi, 2
    mov edx, 1
    mov ecx, 2
    lea r8, [avg]
    call resample_poly_init
    test eax, eax
    jnz fail4
    lea rdi, [two]
    mov esi, 2
    lea rdx, [dst]
    mov ecx, 4
    mov r8d, 1
    lea r9, [plan]
    call resample_poly_f32
    test eax, eax
    jnz fail4
    cmp dword [dst], 0x3F000000         ; 0.5
    jne fail4
    cmp dword [dst + 4], 0x3F000000
    jne fail4
    cmp dword [dst + 8], 0x3F800000     ; 1
    jne fail4
    cmp dword [dst + 12], 0x3F800000
    jne fail4

    ; Invalid plans and spans are rejected.
    lea rdi, [plan]
    xor esi, esi
    mov edx, 1
    mov ecx, 1
    lea r8, [unity]
    call resample_poly_init
    test eax, eax
    jz fail5
    lea rdi, [plan]
    mov esi, 1
    mov edx, 1
    mov ecx, 1
    lea r8, [unity]
    call resample_poly_init
    test eax, eax
    jnz fail5
    lea rdi, [mono]
    mov esi, 4
    lea rdx, [dst]
    mov ecx, 2
    xor r8d, r8d
    lea r9, [plan]
    call resample_poly_f32
    test eax, eax
    jz fail5
    lea rdi, [mono]
    mov esi, 4
    lea rdx, [mono]
    mov ecx, 2
    mov r8d, 1
    lea r9, [plan]
    call resample_poly_f32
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
half: dd 1.0, 0.0
avg: dd 0.5, 0.5
unity: dd 1.0
mono: dd 1.0, 2.0, 3.0, 4.0
stereo: dd 1.0, 2.0, 3.0, 4.0, 5.0, 6.0
two: dd 1.0, 2.0

section '.bss' writeable align 16
plan: rb RP_SIZE
dst: rd 8
