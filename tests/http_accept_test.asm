; Independent Accept-Encoding negotiation tests.
format ELF64
use64
include '../lib/web/http.inc'
extrn http_accept_encoding

section '.text' executable
public _start
_start:
    cld
    lea rdi, [ae_gzip_br]
    mov esi, ae_gzip_br_len
    mov edx, HTTP_SUPPORT_ALL
    mov r8d, HTTP_CODING_BROTLI
    mov r9d, 1000
    call check_case
    jnz fail1

    lea rdi, [ae_q_gzip]
    mov esi, ae_q_gzip_len
    mov edx, HTTP_SUPPORT_ALL
    mov r8d, HTTP_CODING_GZIP
    mov r9d, 800
    call check_case
    jnz fail2

    lea rdi, [ae_zero_br]
    mov esi, ae_zero_br_len
    mov edx, HTTP_SUPPORT_ALL
    mov r8d, HTTP_CODING_GZIP
    mov r9d, 1000
    call check_case
    jnz fail3

    lea rdi, [ae_none]
    mov esi, ae_none_len
    mov edx, HTTP_SUPPORT_ALL
    mov r8d, HTTP_ECODING
    xor r9d, r9d
    call check_case
    jnz fail4

    lea rdi, [ae_identity]
    mov esi, ae_identity_len
    mov edx, HTTP_SUPPORT_ALL
    mov r8d, HTTP_CODING_IDENTITY
    mov r9d, 1000
    call check_case
    jnz fail5

    lea rdi, [ae_unknown]
    mov esi, ae_unknown_len
    mov edx, HTTP_SUPPORT_ALL
    mov r8d, HTTP_CODING_IDENTITY
    mov r9d, 1000
    call check_case
    jnz fail6

    lea rdi, [ae_wild_zero]
    mov esi, ae_wild_zero_len
    mov edx, HTTP_SUPPORT_ALL
    mov r8d, HTTP_ECODING
    xor r9d, r9d
    call check_case
    jnz fail7

    lea rdi, [ae_wild_low]
    mov esi, ae_wild_low_len
    mov edx, HTTP_SUPPORT_ALL
    mov r8d, HTTP_CODING_BROTLI
    mov r9d, 900
    call check_case
    jnz fail8

    lea rdi, [ae_gzip_no_br]
    mov esi, ae_gzip_no_br_len
    mov edx, HTTP_SUPPORT_GZIP + HTTP_SUPPORT_IDENTITY
    mov r8d, HTTP_CODING_GZIP
    mov r9d, 1000
    call check_case
    jnz fail9

    lea rdi, [ae_bad_q]
    mov esi, ae_bad_q_len
    mov edx, HTTP_SUPPORT_GZIP + HTTP_SUPPORT_IDENTITY
    mov r8d, HTTP_EINVAL
    xor r9d, r9d
    call check_case
    jnz fail10

    ; Empty field selects identity when supported.
    lea rdi, [ae_empty]
    xor esi, esi
    mov edx, HTTP_SUPPORT_GZIP + HTTP_SUPPORT_IDENTITY
    mov r8d, HTTP_CODING_IDENTITY
    mov r9d, 1000
    call check_case
    jnz fail11

    ; Ties prefer Brotli over gzip and identity.
    lea rdi, [ae_tie]
    mov esi, ae_tie_len
    mov edx, HTTP_SUPPORT_ALL
    mov r8d, HTTP_CODING_BROTLI
    mov r9d, 500
    call check_case
    jnz fail12

    xor edi, edi
    mov eax, 60
    syscall

; check_case(rdi=value, rsi=len, edx=mask, r8d=expected code, r9d=expected q)
check_case:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12d, r8d
    mov r13d, r9d
    lea rcx, [qout]
    call http_accept_encoding
    mov r14d, eax
    cmp r14d, r12d
    jne .bad
    cmp r12d, HTTP_CODING_IDENTITY
    jb .ok
    cmp r12d, HTTP_CODING_BROTLI
    ja .ok
    cmp dword [qout], r13d
    jne .bad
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
    pop rbx
    ret

fail1: mov edi, 1
    jmp report
fail2: mov edi, 2
    jmp report
fail3: mov edi, 3
    jmp report
fail4: mov edi, 4
    jmp report
fail5: mov edi, 5
    jmp report
fail6: mov edi, 6
    jmp report
fail7: mov edi, 7
    jmp report
fail8: mov edi, 8
    jmp report
fail9: mov edi, 9
    jmp report
fail10: mov edi, 10
    jmp report
fail11: mov edi, 11
    jmp report
fail12: mov edi, 12
report:
    mov eax, 60
    syscall

section '.rodata'
ae_gzip_br: db 'gzip, br'
ae_gzip_br_len = $ - ae_gzip_br
ae_q_gzip: db 'br;q=0.5, gzip;q=0.8, identity;q=0'
ae_q_gzip_len = $ - ae_q_gzip
ae_zero_br: db 'br;q=0, gzip, identity;q=0'
ae_zero_br_len = $ - ae_zero_br
ae_none: db 'gzip;q=0, identity;q=0'
ae_none_len = $ - ae_none
ae_identity: db 'identity'
ae_identity_len = $ - ae_identity
ae_unknown: db 'deflate'
ae_unknown_len = $ - ae_unknown
ae_wild_zero: db '*;q=0'
ae_wild_zero_len = $ - ae_wild_zero
ae_wild_low: db 'br;q=0.9, *;q=0.1'
ae_wild_low_len = $ - ae_wild_low
ae_gzip_no_br: db 'br, gzip'
ae_gzip_no_br_len = $ - ae_gzip_no_br
ae_bad_q: db 'gzip;q=1.5'
ae_bad_q_len = $ - ae_bad_q
ae_empty: db 0
ae_tie: db 'br;q=0.5, gzip;q=0.5, identity;q=0.5'
ae_tie_len = $ - ae_tie

section '.bss' writeable align 4
qout: rd 1
