; Independent bounded-edit tests against the unbounded Levenshtein oracle.

format ELF64
use64

include '../lib/text/bounded_edit_u8.inc'
include '../lib/text/levenshtein_u8.inc'
extrn bounded_edit_u8
extrn levenshtein_u8

WORKSPACE_SIZE = 8192

section '.text' executable
public _start
_start:
    cld

    lea rdi, [str_abc]
    mov esi, 3
    lea rdx, [str_abd]
    mov ecx, 3
    xor r8d, r8d
    mov r9d, WORKSPACE_SIZE
    call run_case
    test eax, eax
    jnz fail1

    mov r8d, 1
    lea rdi, [str_abc]
    mov esi, 3
    lea rdx, [str_abd]
    mov ecx, 3
    mov r9d, WORKSPACE_SIZE
    call run_case
    test eax, eax
    jnz fail2

    ; 64-bit pattern boundary exercises the bit-vector path.
    lea rdi, [long_a]
    mov esi, 80
    lea rdx, [long_b]
    mov ecx, 64
    mov r8d, 3
    mov r9d, WORKSPACE_SIZE
    call run_case
    test eax, eax
    jnz fail3

    ; 65 bytes forces the banded path.
    lea rdi, [long_a]
    mov esi, 80
    lea rdx, [long_b]
    mov ecx, 65
    mov r8d, 3
    mov r9d, WORKSPACE_SIZE
    call run_case
    test eax, eax
    jnz fail4

    ; Empty input is the longer length.
    xor edi, edi
    xor esi, esi
    lea rdx, [str_abc]
    mov ecx, 3
    mov r8d, 3
    mov r9d, WORKSPACE_SIZE
    call run_case
    test eax, eax
    jnz fail5

    ; Insufficient bit-vector workspace is rejected.
    lea rdi, [str_abc]
    mov [ctx + BEDIT_A], rdi
    mov qword [ctx + BEDIT_ALEN], 3
    lea rdi, [str_abd]
    mov [ctx + BEDIT_B], rdi
    mov qword [ctx + BEDIT_BLEN], 3
    mov qword [ctx + BEDIT_MAXDIST], 2
    lea rdi, [work]
    mov [ctx + BEDIT_WORK], rdi
    mov qword [ctx + BEDIT_WORKCAP], 1024
    lea rdi, [ctx]
    call bounded_edit_u8
    cmp eax, BEDIT_EWORK
    jne fail6

    ; Insufficient banded workspace is rejected.
    lea rdi, [big_a]
    mov [ctx + BEDIT_A], rdi
    mov qword [ctx + BEDIT_ALEN], 70
    lea rdi, [big_b]
    mov [ctx + BEDIT_B], rdi
    mov qword [ctx + BEDIT_BLEN], 70
    mov qword [ctx + BEDIT_MAXDIST], 3
    lea rdi, [work]
    mov [ctx + BEDIT_WORK], rdi
    mov qword [ctx + BEDIT_WORKCAP], 64
    lea rdi, [ctx]
    call bounded_edit_u8
    cmp eax, BEDIT_EWORK
    jne fail7

    ; Null input is invalid.
    mov qword [ctx + BEDIT_A], 0
    mov qword [ctx + BEDIT_ALEN], 1
    lea rdi, [str_abc]
    mov [ctx + BEDIT_B], rdi
    mov qword [ctx + BEDIT_BLEN], 3
    mov qword [ctx + BEDIT_MAXDIST], 1
    lea rdi, [work]
    mov [ctx + BEDIT_WORK], rdi
    mov qword [ctx + BEDIT_WORKCAP], WORKSPACE_SIZE
    lea rdi, [ctx]
    call bounded_edit_u8
    cmp eax, BEDIT_EINVAL
    jne fail8

    ; Randomised bit-vector cases.
    mov rax, 0x452821e638d01377
    mov [seed], rax
    mov r15d, 800
.bit_random:
    call random_u64
    xor edx, edx
    mov ecx, 21
    div rcx
    mov r12, rdx
    call random_u64
    xor edx, edx
    mov ecx, 21
    div rcx
    mov r13, rdx
    call random_u64
    xor edx, edx
    mov ecx, 9
    div rcx
    mov r14, rdx

    xor ebx, ebx
.fill_a:
    cmp rbx, r12
    jae .filled_a
    call random_u64
    xor edx, edx
    mov ecx, 4
    div rcx
    mov [rand_a + rbx], dl
    inc rbx
    jmp .fill_a
.filled_a:
    xor ebx, ebx
.fill_b:
    cmp rbx, r13
    jae .filled_b
    call random_u64
    xor edx, edx
    mov ecx, 4
    div rcx
    mov [rand_b + rbx], dl
    inc rbx
    jmp .fill_b
.filled_b:
    lea rdi, [rand_a]
    mov rsi, r12
    lea rdx, [rand_b]
    mov rcx, r13
    mov r8, r14
    mov r9d, WORKSPACE_SIZE
    call run_case
    test eax, eax
    jnz fail9
    dec r15
    jnz .bit_random

    ; Randomised banded cases with large-enough inputs.
    mov r15d, 500
.band_random:
    call random_u64
    xor edx, edx
    mov ecx, 96
    div rcx
    lea r12, [rdx + 65]
    call random_u64
    xor edx, edx
    mov ecx, 96
    div rcx
    lea r13, [rdx + 65]
    call random_u64
    xor edx, edx
    mov ecx, 11
    div rcx
    mov r14, rdx

    xor ebx, ebx
.fill_big_a:
    cmp rbx, r12
    jae .filled_big_a
    call random_u64
    xor edx, edx
    mov ecx, 5
    div rcx
    mov [big_a + rbx], dl
    inc rbx
    jmp .fill_big_a
.filled_big_a:
    xor ebx, ebx
.fill_big_b:
    cmp rbx, r13
    jae .filled_big_b
    call random_u64
    xor edx, edx
    mov ecx, 5
    div rcx
    mov [big_b + rbx], dl
    inc rbx
    jmp .fill_big_b
.filled_big_b:
    lea rdi, [big_a]
    mov rsi, r12
    lea rdx, [big_b]
    mov rcx, r13
    mov r8, r14
    mov r9d, WORKSPACE_SIZE
    call run_case
    test eax, eax
    jnz fail10
    dec r15
    jnz .band_random

    ; A bound covering the whole matrix still returns the exact distance.
    lea rdi, [big_a]
    mov esi, 70
    lea rdx, [big_a]
    mov ecx, 70
    mov r8d, 200
    mov r9d, WORKSPACE_SIZE
    call run_case
    test eax, eax
    jnz fail11

    xor edi, edi
    mov eax, 60
    syscall

fail1:  mov eax, 1
        jmp exit
fail2:  mov eax, 2
        jmp exit
fail3:  mov eax, 3
        jmp exit
fail4:  mov eax, 4
        jmp exit
fail5:  mov eax, 5
        jmp exit
fail6:  mov eax, 6
        jmp exit
fail7:  mov eax, 7
        jmp exit
fail8:  mov eax, 8
        jmp exit
fail9:  mov eax, 9
        jmp exit
fail10: mov eax, 10
        jmp exit
fail11: mov eax, 11
exit:
    mov edi, eax
    mov eax, 60
    syscall

; rdi=a, rsi=alen, rdx=b, rcx=blen, r8=bound, r9=workspace capacity.
; Returns 0 if the bounded result matches the Levenshtein oracle.
run_case:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbp, r8

    mov [ctx + BEDIT_A], r12
    mov [ctx + BEDIT_ALEN], r13
    mov [ctx + BEDIT_B], r14
    mov [ctx + BEDIT_BLEN], r15
    mov [ctx + BEDIT_MAXDIST], rbp
    lea rax, [work]
    mov [ctx + BEDIT_WORK], rax
    mov [ctx + BEDIT_WORKCAP], r9
    lea rdi, [ctx]
    call bounded_edit_u8
    mov [rsp], eax

    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    mov rcx, r15
    lea r8, [lev_row]
    call levenshtein_u8

    cmp rax, rbp
    jbe .within
    cmp dword [rsp], BEDIT_EOVER
    jne .bad
    mov rcx, [ctx + BEDIT_RESULT]
    lea rdx, [rbp + 1]
    cmp rcx, rdx
    jne .bad
    jmp .ok
.within:
    cmp dword [rsp], BEDIT_OK
    jne .bad
    cmp [ctx + BEDIT_RESULT], rax
    jne .bad
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; xorshift64 generator.
random_u64:
    mov rax, [seed]
    mov rdx, rax
    shl rdx, 13
    xor rax, rdx
    mov rdx, rax
    shr rdx, 7
    xor rax, rdx
    mov rdx, rax
    shl rdx, 17
    xor rax, rdx
    mov [seed], rax
    ret

section '.rodata'
str_abc: db 'abc'
str_abd: db 'abd'
; 80 bytes of 'a' and a 64/65-byte prefix of it.
long_a: db 80 dup ('a')
long_b: db 65 dup ('a')
        db 'b'

section '.data' writeable
seed: dq 0

section '.bss' writeable align 16
ctx: rb BEDIT_SIZE
work: rb WORKSPACE_SIZE
lev_row: rb 512*4
rand_a: rb 32
rand_b: rb 32
big_a: rb 160
big_b: rb 160
