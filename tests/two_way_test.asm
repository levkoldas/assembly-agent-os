; Independent two-way search tests against KMP and fixed overlap cases.

format ELF64
use64

include '../lib/text/two_way_u8.inc'
include '../lib/text/kmp_u8.inc'
extrn two_way_u8
extrn kmp_u8_search

section '.text' executable
public _start
_start:
    cld

    ; Overlapping occurrences must all be reported.
    lea rdi, [text_aaa]
    mov esi, 5
    lea rdx, [pat_aa]
    mov ecx, 2
    call run_case
    test eax, eax
    jnz fail1
    cmp qword [tw_ctx + TW_COUNT], 4
    jne fail1

    ; Periodic pattern with overlapping matches.
    lea rdi, [text_abab]
    mov esi, 9
    lea rdx, [pat_abab]
    mov ecx, 4
    call run_case
    test eax, eax
    jnz fail2
    cmp qword [tw_ctx + TW_COUNT], 3
    jne fail2

    ; Non-periodic pattern with an overlapping match at its period.
    lea rdi, [text_0120]
    mov esi, 7
    lea rdx, [pat_0120]
    mov ecx, 4
    call run_case
    test eax, eax
    jnz fail3
    cmp qword [tw_ctx + TW_COUNT], 2
    jne fail3

    ; Pattern longer than the text.
    lea rdi, [pat_aa]
    mov esi, 1
    lea rdx, [pat_0120]
    mov ecx, 4
    call run_case
    test eax, eax
    jnz fail4
    cmp qword [tw_ctx + TW_COUNT], 0
    jne fail4

    ; Empty pattern is invalid.
    lea rdi, [tw_ctx]
    lea rax, [text_aaa]
    mov [rdi + TW_TEXT], rax
    mov qword [rdi + TW_TLEN], 5
    lea rax, [pat_aa]
    mov [rdi + TW_PATTERN], rax
    mov qword [rdi + TW_PLEN], 0
    lea rax, [tw_off]
    mov [rdi + TW_OFFSETS], rax
    mov qword [rdi + TW_CAP], 8
    call two_way_u8
    cmp eax, TW_EINVAL
    jne fail5

    ; Capacity exhaustion reports the prefix that fits.
    lea rdi, [text_aaa]
    mov [tw_ctx + TW_TEXT], rdi
    mov qword [tw_ctx + TW_TLEN], 5
    lea rdi, [pat_aa]
    mov [tw_ctx + TW_PATTERN], rdi
    mov qword [tw_ctx + TW_PLEN], 2
    lea rdi, [tw_off]
    mov [tw_ctx + TW_OFFSETS], rdi
    mov qword [tw_ctx + TW_CAP], 2
    lea rdi, [tw_ctx]
    call two_way_u8
    cmp eax, TW_EFULL
    jne fail6
    cmp qword [tw_ctx + TW_COUNT], 2
    jne fail6
    cmp qword [tw_off + 0], 0
    jne fail6
    cmp qword [tw_off + 8], 1
    jne fail6

    ; Randomised comparison against the independent KMP implementation.
    mov rax, 0x243f6a8885a308d3
    mov [seed], rax
    mov r15d, 2000
.random:
    call random_u64
    xor edx, edx
    mov ecx, 41
    div rcx
    mov r12, rdx
    call random_u64
    xor edx, edx
    mov ecx, 16
    div rcx
    inc rdx
    mov r13, rdx

    xor ebx, ebx
.fill_text:
    cmp rbx, r12
    jae .filled_text
    call random_u64
    xor edx, edx
    mov ecx, 4
    div rcx
    mov [rand_text + rbx], dl
    inc rbx
    jmp .fill_text
.filled_text:
    xor ebx, ebx
.fill_pat:
    cmp rbx, r13
    jae .filled_pat
    call random_u64
    xor edx, edx
    mov ecx, 4
    div rcx
    mov [rand_pat + rbx], dl
    inc rbx
    jmp .fill_pat
.filled_pat:
    lea rdi, [rand_text]
    mov rsi, r12
    lea rdx, [rand_pat]
    mov rcx, r13
    call run_case
    test eax, eax
    jnz fail7
    dec r15
    jnz .random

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
exit:
    mov edi, eax
    mov eax, 60
    syscall

; rdi=text, rsi=text length, rdx=pattern, rcx=pattern length.
; Runs both searchers and requires identical offset lists.
run_case:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx

    mov [tw_ctx + TW_TEXT], r12
    mov [tw_ctx + TW_TLEN], r13
    mov [tw_ctx + TW_PATTERN], r14
    mov [tw_ctx + TW_PLEN], r15
    lea rax, [tw_off]
    mov [tw_ctx + TW_OFFSETS], rax
    mov qword [tw_ctx + TW_CAP], 256
    lea rdi, [tw_ctx]
    call two_way_u8
    test eax, eax
    jnz .bad
    test r13, r13
    jnz .compare_kmp
    cmp qword [tw_ctx + TW_COUNT], 0
    jne .bad
    jmp .ok
.compare_kmp:

    mov [kmp_ctx + KMP_TEXT], r12
    mov [kmp_ctx + KMP_LENGTH], r13
    mov [kmp_ctx + KMP_PATTERN], r14
    mov [kmp_ctx + KMP_PLEN], r15
    lea rax, [kmp_prefix]
    mov [kmp_ctx + KMP_PREFIX], rax
    lea rax, [kmp_off]
    mov [kmp_ctx + KMP_OFFSETS], rax
    mov qword [kmp_ctx + KMP_CAP], 256
    lea rdi, [kmp_ctx]
    call kmp_u8_search
    test eax, eax
    jnz .bad

    mov rax, [tw_ctx + TW_COUNT]
    cmp rax, [kmp_ctx + KMP_COUNT]
    jne .bad
    xor ebx, ebx
.compare:
    cmp rbx, rax
    jae .ok
    mov rdx, [tw_off + rbx*8]
    cmp rdx, [kmp_off + rbx*8]
    jne .bad
    inc rbx
    jmp .compare
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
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
text_aaa:  db 'aaaaa'
pat_aa:    db 'aa'
text_abab: db 'ababababa'
pat_abab:  db 'abab'
text_0120: db 0,1,2,0,1,2,0
pat_0120:  db 0,1,2,0

section '.data' writeable
seed: dq 0

section '.bss' writeable align 16
tw_ctx: rb TW_SIZE
kmp_ctx: rb KMP_SIZE
tw_off: rb 256*8
kmp_off: rb 256*8
kmp_prefix: rb 32*4
rand_text: rb 64
rand_pat: rb 32
