; Independent tests for the embedded RFC 7932 dictionary data.
format ELF64
use64
include '../lib/compression/brotli_dictionary.inc'
extrn brotli_dictionary_data
extrn brotli_dictionary_lookup
extrn crc32_ieee

section '.text' executable
public _start
_start:
    cld
    lea rdi, [brotli_dictionary_data]
    mov esi, BROTLI_DICTIONARY_SIZE
    call crc32_ieee
    cmp eax, 0x5136cb04
    jne fail

    ; DICT[0..3] is "time".
    lea rdi, [brotli_dictionary_data]
    mov esi, 4
    mov edx, 101
    mov ecx, 100
    lea r8, [outbuf]
    mov r9d, 64
    call brotli_dictionary_lookup
    cmp rax, 4
    jne fail
    lea rdi, [outbuf]
    lea rsi, [exp_time]
    mov edx, 4
    call check
    jnz fail

    ; Transform 1 appends a space.
    lea rdi, [brotli_dictionary_data]
    mov esi, 4
    mov edx, 1125
    mov ecx, 100
    lea r8, [outbuf]
    mov r9d, 64
    call brotli_dictionary_lookup
    cmp rax, 5
    jne fail
    lea rdi, [outbuf]
    lea rsi, [exp_time_space]
    mov edx, 5
    call check
    jnz fail

    ; Transform 9 ferments the first letter.
    lea rdi, [brotli_dictionary_data]
    mov esi, 4
    mov edx, 9317
    mov ecx, 100
    lea r8, [outbuf]
    mov r9d, 64
    call brotli_dictionary_lookup
    cmp rax, 4
    jne fail
    lea rdi, [outbuf]
    lea rsi, [exp_Time]
    mov edx, 4
    call check
    jnz fail

    ; Transform 73 adds a prefix and suffix.
    lea rdi, [brotli_dictionary_data]
    mov esi, 4
    mov edx, 74853
    mov ecx, 100
    lea r8, [outbuf]
    mov r9d, 64
    call brotli_dictionary_lookup
    cmp rax, 17
    jne fail
    lea rdi, [outbuf]
    lea rsi, [exp_the_time]
    mov edx, 17
    call check
    jnz fail

    ; The first five-byte word is "first".
    lea rdi, [brotli_dictionary_data]
    mov esi, 5
    mov edx, 101
    mov ecx, 100
    lea r8, [outbuf]
    mov r9d, 64
    call brotli_dictionary_lookup
    cmp rax, 5
    jne fail
    lea rdi, [outbuf]
    lea rsi, [exp_first]
    mov edx, 5
    call check
    jnz fail

    ; The first 24-byte word begins an HTML script tag.
    lea rdi, [brotli_dictionary_data]
    mov esi, 24
    mov edx, 101
    mov ecx, 100
    lea r8, [outbuf]
    mov r9d, 64
    call brotli_dictionary_lookup
    cmp rax, 24
    jne fail
    lea rdi, [outbuf]
    lea rsi, [exp_script]
    mov edx, 24
    call check
    jnz fail

    xor edi, edi
    mov eax, 60
    syscall

; check(rdi=actual, rsi=expected, rdx=len) -> eax 0/1
check:
    mov rcx, rdx
    repe cmpsb
    jne .bad
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

fail:
    mov edi, 1
    mov eax, 60
    syscall

section '.rodata'
exp_time: db 'time'
exp_time_space: db 'time '
exp_Time: db 'Time'
exp_the_time: db ' the time of the '
exp_first: db 'first'
exp_script: db '<script type="text/javas'

section '.bss' writeable align 16
outbuf: rb 64
