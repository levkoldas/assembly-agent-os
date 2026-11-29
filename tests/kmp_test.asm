; Independent KMP exact-search tests.
format ELF64
use64
include '../lib/text/kmp_u8.inc'
extrn kmp_u8_search

section '.text' executable
public _start
_start:
    cld
    lea rax, [ctx]
    lea rcx, [text_aaaaa]
    mov [rax + KMP_TEXT], rcx
    mov qword [rax + KMP_LENGTH], 5
    lea rcx, [pat_aaa]
    mov [rax + KMP_PATTERN], rcx
    mov qword [rax + KMP_PLEN], 3
    lea rcx, [prefix]
    mov [rax + KMP_PREFIX], rcx
    lea rcx, [offsets]
    mov [rax + KMP_OFFSETS], rcx
    mov qword [rax + KMP_CAP], 8

    lea rdi, [ctx]
    call kmp_u8_search
    test eax, eax
    jnz fail1
    cmp qword [ctx + KMP_COUNT], 3
    jne fail1
    cmp qword [offsets + 0*8], 0
    jne fail1
    cmp qword [offsets + 1*8], 1
    jne fail1
    cmp qword [offsets + 2*8], 2
    jne fail1

    ; Non-overlapping-prefix case.
    lea rax, [ctx]
    lea rcx, [text_abababc]
    mov [rax + KMP_TEXT], rcx
    mov qword [rax + KMP_LENGTH], 7
    lea rcx, [pat_ababc]
    mov [rax + KMP_PATTERN], rcx
    mov qword [rax + KMP_PLEN], 5
    lea rdi, [ctx]
    call kmp_u8_search
    test eax, eax
    jnz fail2
    cmp qword [ctx + KMP_COUNT], 1
    jne fail2
    cmp qword [offsets], 2
    jne fail2

    ; Pattern longer than text has no matches.
    lea rax, [ctx]
    lea rcx, [pat_long]
    mov [rax + KMP_PATTERN], rcx
    mov qword [rax + KMP_PLEN], 6
    lea rdi, [ctx]
    call kmp_u8_search
    test eax, eax
    jnz fail3
    cmp qword [ctx + KMP_COUNT], 0
    jne fail3

    ; Output capacity is an explicit result.
    lea rax, [ctx]
    lea rcx, [text_aaaaa]
    mov [rax + KMP_TEXT], rcx
    mov qword [rax + KMP_LENGTH], 5
    lea rcx, [pat_aaa]
    mov [rax + KMP_PATTERN], rcx
    mov qword [rax + KMP_PLEN], 3
    mov qword [rax + KMP_CAP], 1
    lea rdi, [ctx]
    call kmp_u8_search
    cmp eax, KMP_EFULL
    jne fail4
    cmp qword [ctx + KMP_COUNT], 1
    jne fail4
    cmp qword [offsets], 0
    jne fail4

    ; Invalid arguments.
    xor edi, edi
    call kmp_u8_search
    cmp eax, KMP_EINVAL
    jne fail5
    lea rax, [ctx]
    mov qword [rax + KMP_LENGTH], 0
    lea rdi, [ctx]
    call kmp_u8_search
    cmp eax, KMP_EINVAL
    jne fail5
    lea rax, [ctx]
    mov qword [rax + KMP_LENGTH], 5
    mov qword [rax + KMP_CAP], 0
    lea rdi, [ctx]
    call kmp_u8_search
    cmp eax, KMP_EINVAL
    jne fail5

    mov eax, 60
    xor edi, edi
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

section '.rodata' align 16
text_aaaaa:  db 'aaaaa'
pat_aaa:     db 'aaa'
text_abababc: db 'abababc'
pat_ababc:   db 'ababc'
pat_long:    db 'abcdef'

section '.bss' writeable align 64
ctx:     rb KMP_SIZE
prefix:  rd 8
offsets: rq 8
