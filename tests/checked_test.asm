; Independent checked-arithmetic boundary tests.
format ELF64
use64
include '../lib/base/checked.inc'
extrn ck_add_u64
extrn ck_sub_u64
extrn ck_mul_u64
extrn ck_div_u64
extrn ck_rem_u64
extrn ck_shl_u64
extrn ck_shr_u64
extrn ck_add_u128
extrn ck_sub_u128
extrn ck_mul_u128
extrn ck_shl_u128
extrn ck_shr_u128
extrn ck_divmod_u128_u64
extrn ck_align_up_u64
extrn ck_add_u32
extrn ck_mul_u32

section '.text' executable
public _start
_start:
    cld
    ; add: success and overflow
    mov rdi, 5
    mov rsi, 7
    lea rdx, [outq]
    call ck_add_u64
    test eax, eax
    jnz fail1
    cmp qword [outq], 12
    jne fail1
    mov rdi, -1
    mov esi, 1
    lea rdx, [outq]
    mov qword [outq], 99
    call ck_add_u64
    cmp eax, 1
    jne fail2
    cmp qword [outq], 99
    jne fail3
    ; sub underflow
    xor edi, edi
    mov esi, 1
    lea rdx, [outq]
    call ck_sub_u64
    cmp eax, 1
    jne fail4
    ; mul
    mov edi, 1000
    mov esi, 1000
    lea rdx, [outq]
    call ck_mul_u64
    test eax, eax
    jnz fail5
    cmp qword [outq], 1000000
    jne fail5
    mov rdi, 1
    shl rdi, 32
    mov rsi, 1
    lea rdx, [outq]
    call ck_mul_u64
    test eax, eax
    jnz fail6
    mov rdi, -1
    mov rsi, 2
    call ck_mul_u64
    cmp eax, 1
    jne fail7
    ; alignment
    mov edi, 4000
    mov esi, 4096
    lea rdx, [outq]
    call ck_align_up_u64
    test eax, eax
    jnz fail8
    cmp qword [outq], 4096
    jne fail8
    mov rdi, 4096
    mov esi, 4096
    call ck_align_up_u64
    test eax, eax
    jnz fail9
    cmp qword [outq], 4096
    jne fail9
    mov rdi, -1
    mov esi, 2
    call ck_align_up_u64
    cmp eax, 1
    jne fail10
    mov rdi, 8
    mov esi, 3
    call ck_align_up_u64
    cmp eax, 1
    jne fail11
    ; 32-bit
    mov edi, 0xFFFFFFFF
    mov esi, 1
    lea rdx, [outd]
    call ck_add_u32
    cmp eax, 1
    jne fail12
    mov edi, 65536
    mov esi, 65536
    lea rdx, [outd]
    call ck_mul_u32
    cmp eax, 1
    jne fail13
    mov edi, 1234
    mov esi, 10
    lea rdx, [outd]
    call ck_mul_u32
    test eax, eax
    jnz fail14
    cmp dword [outd], 12340
    jne fail14
    ; division and remainder
    mov rdi, 100
    mov rsi, 7
    lea rdx, [outq]
    call ck_div_u64
    test eax, eax
    jnz fail15
    cmp qword [outq], 14
    jne fail15
    mov rdi, 100
    mov rsi, 7
    lea rdx, [outq]
    call ck_rem_u64
    test eax, eax
    jnz fail16
    cmp qword [outq], 2
    jne fail16
    mov rdi, 100
    xor esi, esi
    mov qword [outq], 99
    lea rdx, [outq]
    call ck_div_u64
    cmp eax, 1
    jne fail17
    cmp qword [outq], 99
    jne fail17
    ; shifts
    mov rdi, 1
    mov esi, 63
    lea rdx, [outq]
    call ck_shl_u64
    test eax, eax
    jnz fail18
    mov rax, 0x8000000000000000
    cmp [outq], rax
    jne fail18
    mov rdi, 1
    mov esi, 64
    lea rdx, [outq]
    call ck_shl_u64
    cmp eax, 1
    jne fail19
    mov rdi, 0x8000000000000000
    mov esi, 1
    lea rdx, [outq]
    call ck_shl_u64
    cmp eax, 1
    jne fail20
    mov rdi, 0x8000000000000000
    mov esi, 63
    lea rdx, [outq]
    call ck_shr_u64
    test eax, eax
    jnz fail21
    cmp qword [outq], 1
    jne fail21
    mov rdi, 1
    mov esi, 64
    lea rdx, [outq]
    call ck_shr_u64
    cmp eax, 1
    jne fail22
    ; 128-bit add/sub
    mov rdi, -1
    xor esi, esi
    mov rdx, 1
    xor ecx, ecx
    lea r8, [outq]
    lea r9, [outq2]
    call ck_add_u128
    test eax, eax
    jnz fail23
    cmp qword [outq], 0
    jne fail23
    cmp qword [outq2], 1
    jne fail23
    xor edi, edi
    mov rsi, -1
    xor edx, edx
    mov ecx, 1
    mov qword [outq], 99
    mov qword [outq2], 99
    lea r8, [outq]
    lea r9, [outq2]
    call ck_add_u128
    cmp eax, 1
    jne fail24
    cmp qword [outq], 99
    jne fail24
    cmp qword [outq2], 99
    jne fail24
    xor edi, edi
    mov esi, 1
    mov rdx, 1
    xor ecx, ecx
    lea r8, [outq]
    lea r9, [outq2]
    call ck_sub_u128
    test eax, eax
    jnz fail25
    cmp qword [outq], -1
    jne fail25
    cmp qword [outq2], 0
    jne fail25
    xor edi, edi
    xor esi, esi
    mov rdx, 1
    xor ecx, ecx
    lea r8, [outq]
    lea r9, [outq2]
    call ck_sub_u128
    cmp eax, 1
    jne fail26
    ; 128-bit multiply: (2^63)*2 = 2^64
    mov rdi, 0x8000000000000000
    xor esi, esi
    mov edx, 2
    xor ecx, ecx
    lea r8, [outq]
    lea r9, [outq2]
    call ck_mul_u128
    test eax, eax
    jnz fail27
    cmp qword [outq], 0
    jne fail27
    cmp qword [outq2], 1
    jne fail27
    ; (2^64-1)*2 = 2^65-2
    mov rdi, -1
    xor esi, esi
    mov edx, 2
    xor ecx, ecx
    lea r8, [outq]
    lea r9, [outq2]
    call ck_mul_u128
    test eax, eax
    jnz fail28
    cmp qword [outq], -2
    jne fail28
    cmp qword [outq2], 1
    jne fail28
    ; 2^64 * 2^64 overflows 128 bits
    xor edi, edi
    mov esi, 1
    xor edx, edx
    mov ecx, 1
    mov qword [outq], 99
    mov qword [outq2], 99
    lea r8, [outq]
    lea r9, [outq2]
    call ck_mul_u128
    cmp eax, 1
    jne fail29
    cmp qword [outq], 99
    jne fail29
    cmp qword [outq2], 99
    jne fail29
    ; 128-bit shifts
    mov rdi, 1
    xor esi, esi
    mov edx, 4
    lea rcx, [outq]
    lea r8, [outq2]
    call ck_shl_u128
    test eax, eax
    jnz fail30
    cmp qword [outq], 16
    jne fail30
    cmp qword [outq2], 0
    jne fail30
    mov rdi, 0x8000000000000000
    xor esi, esi
    mov edx, 1
    lea rcx, [outq]
    lea r8, [outq2]
    call ck_shl_u128
    test eax, eax
    jnz fail31
    cmp qword [outq], 0
    jne fail31
    cmp qword [outq2], 1
    jne fail31
    xor edi, edi
    mov rsi, 0x8000000000000000
    mov edx, 1
    lea rcx, [outq]
    lea r8, [outq2]
    call ck_shl_u128
    cmp eax, 1
    jne fail32
    mov rdi, 1
    xor esi, esi
    mov edx, 64
    lea rcx, [outq]
    lea r8, [outq2]
    call ck_shl_u128
    test eax, eax
    jnz fail33
    cmp qword [outq], 0
    jne fail33
    cmp qword [outq2], 1
    jne fail33
    mov rdi, 1
    xor esi, esi
    mov edx, 128
    lea rcx, [outq]
    lea r8, [outq2]
    call ck_shl_u128
    cmp eax, 1
    jne fail34
    xor edi, edi
    mov esi, 1
    mov edx, 64
    lea rcx, [outq]
    lea r8, [outq2]
    call ck_shr_u128
    test eax, eax
    jnz fail35
    cmp qword [outq], 1
    jne fail35
    cmp qword [outq2], 0
    jne fail35
    xor edi, edi
    mov esi, 1
    mov edx, 128
    lea rcx, [outq]
    lea r8, [outq2]
    call ck_shr_u128
    cmp eax, 1
    jne fail36
    ; 128/64 division: 2^64 / 10
    xor edi, edi
    mov esi, 1
    mov edx, 10
    lea rcx, [outq]
    lea r8, [outq2]
    lea r9, [outq3]
    call ck_divmod_u128_u64
    test eax, eax
    jnz fail37
    mov rax, 0x1999999999999999
    cmp [outq], rax
    jne fail37
    cmp qword [outq2], 0
    jne fail37
    cmp qword [outq3], 6
    jne fail37
    ; (2^64-1)/7
    mov rdi, -1
    xor esi, esi
    mov edx, 7
    lea rcx, [outq]
    lea r8, [outq2]
    lea r9, [outq3]
    call ck_divmod_u128_u64
    test eax, eax
    jnz fail38
    mov rax, 0x2492492492492492
    cmp [outq], rax
    jne fail38
    cmp qword [outq3], 1
    jne fail38
    ; Quotient wider than 64 bits is rejected.
    xor edi, edi
    mov esi, 10
    mov edx, 10
    mov qword [outq], 99
    lea rcx, [outq]
    lea r8, [outq2]
    lea r9, [outq3]
    call ck_divmod_u128_u64
    cmp eax, 1
    jne fail39
    cmp qword [outq], 99
    jne fail39
    xor eax, eax
    jmp report
fail1: mov eax, 1
    jmp report
fail2: mov eax, 2
    jmp report
fail3: mov eax, 3
    jmp report
fail4: mov eax, 4
    jmp report
fail5: mov eax, 5
    jmp report
fail6: mov eax, 6
    jmp report
fail7: mov eax, 7
    jmp report
fail8: mov eax, 8
    jmp report
fail9: mov eax, 9
    jmp report
fail10: mov eax, 10
    jmp report
fail11: mov eax, 11
    jmp report
fail12: mov eax, 12
    jmp report
fail13: mov eax, 13
    jmp report
fail14: mov eax, 14
    jmp report
fail15: mov eax, 15
    jmp report
fail16: mov eax, 16
    jmp report
fail17: mov eax, 17
    jmp report
fail18: mov eax, 18
    jmp report
fail19: mov eax, 19
    jmp report
fail20: mov eax, 20
    jmp report
fail21: mov eax, 21
    jmp report
fail22: mov eax, 22
    jmp report
fail23: mov eax, 23
    jmp report
fail24: mov eax, 24
    jmp report
fail25: mov eax, 25
    jmp report
fail26: mov eax, 26
    jmp report
fail27: mov eax, 27
    jmp report
fail28: mov eax, 28
    jmp report
fail29: mov eax, 29
    jmp report
fail30: mov eax, 30
    jmp report
fail31: mov eax, 31
    jmp report
fail32: mov eax, 32
    jmp report
fail33: mov eax, 33
    jmp report
fail34: mov eax, 34
    jmp report
fail35: mov eax, 35
    jmp report
fail36: mov eax, 36
    jmp report
fail37: mov eax, 37
    jmp report
fail38: mov eax, 38
    jmp report
fail39: mov eax, 39
report:
    mov [result], eax
    mov eax, 1
    mov edi, 1
    lea rsi, [result]
    mov edx, 4
    syscall
    mov eax, 60
    mov edi, [result]
    syscall
section '.bss' writeable align 16
outq:   rq 1
outq2:  rq 1
outq3:  rq 1
outd:   rd 1
result: rd 1
