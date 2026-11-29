; Independent HTTP entity-tag matching tests.

format ELF64
use64

include '../lib/web/http_etag.inc'
extrn http_etag_match

section '.text' executable
public _start
_start:
    cld

    mov rdi, s_abc
    mov esi, s_abc_len
    mov rdx, s_abc
    mov ecx, s_abc_len
    xor r8d, r8d
    mov r9d, 1
    call check
    test eax, eax
    jnz fail1
    mov rdi, s_abc
    mov esi, s_abc_len
    mov rdx, s_abc
    mov ecx, s_abc_len
    mov r8d, ETAG_STRONG
    mov r9d, 1
    call check
    test eax, eax
    jnz fail1

    ; Comma-separated list with OWS and a weak member.
    mov rdi, s_list
    mov esi, s_list_len
    mov rdx, s_abc
    mov ecx, s_abc_len
    xor r8d, r8d
    mov r9d, 1
    call check
    test eax, eax
    jnz fail2
    mov rdi, s_list
    mov esi, s_list_len
    mov rdx, s_abc
    mov ecx, s_abc_len
    mov r8d, ETAG_STRONG
    xor r9d, r9d
    call check
    test eax, eax
    jnz fail2

    ; Weak current tag.
    mov rdi, s_abc
    mov esi, s_abc_len
    mov rdx, s_weak_abc
    mov ecx, s_weak_abc_len
    xor r8d, r8d
    mov r9d, 1
    call check
    test eax, eax
    jnz fail3
    mov rdi, s_abc
    mov esi, s_abc_len
    mov rdx, s_weak_abc
    mov ecx, s_weak_abc_len
    mov r8d, ETAG_STRONG
    xor r9d, r9d
    call check
    test eax, eax
    jnz fail3

    ; Wildcard.
    mov rdi, s_star
    mov esi, 1
    xor edx, edx
    xor ecx, ecx
    xor r8d, r8d
    mov r9d, 0
    call check
    test eax, eax
    jnz fail4
    mov rdi, s_star
    mov esi, 1
    mov rdx, s_abc
    mov ecx, s_abc_len
    mov r8d, ETAG_STRONG
    mov r9d, 1
    call check
    test eax, eax
    jnz fail4

    ; Nonmatching list and whitespace.
    mov rdi, s_other
    mov esi, s_other_len
    mov rdx, s_abc
    mov ecx, s_abc_len
    xor r8d, r8d
    xor r9d, r9d
    call check
    test eax, eax
    jnz fail5
    mov rdi, s_spaces
    mov esi, s_spaces_len
    mov rdx, s_abc
    mov ecx, s_abc_len
    xor r8d, r8d
    mov r9d, 1
    call check
    test eax, eax
    jnz fail5

    ; Malformed and unterminated fields.
    mov rdi, s_bad
    mov esi, s_bad_len
    mov rdx, s_abc
    mov ecx, s_abc_len
    xor r8d, r8d
    xor r9d, r9d
    call check
    test eax, eax
    jnz fail6
    mov rdi, s_empty
    xor esi, esi
    mov rdx, s_abc
    mov ecx, s_abc_len
    xor r8d, r8d
    xor r9d, r9d
    call check
    test eax, eax
    jnz fail6
    mov rdi, s_abc
    mov esi, s_abc_len
    mov rdx, s_abc
    xor ecx, ecx
    xor r8d, r8d
    xor r9d, r9d
    call check
    test eax, eax
    jnz fail6

    ; Quoted-pair scanning.
    mov rdi, s_esc
    mov esi, s_esc_len
    mov rdx, s_esc
    mov ecx, s_esc_len
    xor r8d, r8d
    mov r9d, 1
    call check
    test eax, eax
    jnz fail7

    xor edi, edi
    mov eax, 60
    syscall

; rdi..r8=matcher args, r9d=expected.  eax=0 pass, 1 fail.
check:
    push rbx
    mov ebx, r9d
    call http_etag_match
    cmp eax, ebx
    je .ok
    mov eax, 1
    pop rbx
    ret
.ok:
    xor eax, eax
    pop rbx
    ret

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
exit:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata'
s_abc: db '"abc"'
s_abc_len = $ - s_abc
s_list: db '"x", W/"abc" , "y"'
s_list_len = $ - s_list
s_other: db '"x", "y"'
s_other_len = $ - s_other
s_weak_abc: db 'W/"abc"'
s_weak_abc_len = $ - s_weak_abc
s_star: db '*'
s_spaces: db '   "abc"  '
s_spaces_len = $ - s_spaces
s_bad: db '"unterminated'
s_bad_len = $ - s_bad
s_empty: db 0
s_esc: db '"a\"b"'
s_esc_len = $ - s_esc
