; Independent UAX #29 word boundary tests.

format ELF64
use64
include '../lib/text/unicode_word.inc'
extrn word_state_init
extrn word_next
extrn word_count

section '.text' executable
public _start
_start:
    cld
    lea rdi, [hello_s]
    mov esi, hello_len
    mov edx, 3
    call expect
    test eax, eax
    jnz fail1
    lea rdi, [dont_s]
    mov esi, dont_len
    mov edx, 1
    call expect
    test eax, eax
    jnz fail1
    lea rdi, [decimal_s]
    mov esi, decimal_len
    mov edx, 1
    call expect
    test eax, eax
    jnz fail1
    lea rdi, [thousand_s]
    mov esi, thousand_len
    mov edx, 1
    call expect
    test eax, eax
    jnz fail1
    lea rdi, [comb_s]
    mov esi, comb_len
    mov edx, 1
    call expect
    test eax, eax
    jnz fail1
    lea rdi, [newline_s]
    mov esi, newline_len
    mov edx, 3
    call expect
    test eax, eax
    jnz fail1
    lea rdi, [punct_s]
    mov esi, punct_len
    mov edx, 5
    call expect
    test eax, eax
    jnz fail2
    lea rdi, [emoji_s]
    mov esi, emoji_len
    mov edx, 1
    call expect
    test eax, eax
    jnz fail2
    lea rdi, [flags4_s]
    mov esi, flags4_len
    mov edx, 2
    call expect
    test eax, eax
    jnz fail2
    lea rdi, [hebrew_s]
    mov esi, hebrew_len
    mov edx, 1
    call expect
    test eax, eax
    jnz fail2
    lea rdi, [hyphen_s]
    mov esi, hyphen_len
    mov edx, 1
    call expect
    test eax, eax
    jnz fail2
    lea rdi, [empty_s]
    xor esi, esi
    mov edx, 0
    call expect
    test eax, eax
    jnz fail3
    lea rdi, [invalid_s]
    mov esi, invalid_len
    call word_count
    cmp rax, -1
    jne fail3

    ; Chunked scan: "a" + combining + " " + "b".
    lea rdi, [chunk_state]
    call word_state_init
    lea rdi, [chunk_s]
    mov esi, chunk_len
    xor edx, edx
    lea rcx, [chunk_state]
    call word_next
    cmp rax, 3
    jne fail4
    lea rdi, [chunk_s]
    mov esi, chunk_len
    mov edx, 3
    lea rcx, [chunk_state]
    call word_next
    cmp rax, 4
    jne fail4
    lea rdi, [chunk_s]
    mov esi, chunk_len
    mov edx, 4
    lea rcx, [chunk_state]
    call word_next
    cmp rax, 5
    jne fail4

    xor edi, edi
    mov eax, 60
    syscall

; rdi=string, rsi=len, edx=expected.  eax=0 pass, 1 fail.
expect:
    push rbx
    push rbp
    push r12
    mov rbx, rdi
    mov rbp, rsi
    mov r12d, edx
    lea rdi, [rbx]
    mov rsi, rbp
    call word_count
    cmp rax, r12
    jne .bad
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    pop r12
    pop rbp
    pop rbx
    ret

fail1:  mov eax, 1
        jmp fail
fail2:  mov eax, 2
        jmp fail
fail3:  mov eax, 3
        jmp fail
fail4:  mov eax, 4
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
hello_s:    db 'hello world'
hello_len = $ - hello_s
dont_s:     db "don't"
dont_len = $ - dont_s
decimal_s:  db '3.14'
decimal_len = $ - decimal_s
thousand_s: db '1,000'
thousand_len = $ - thousand_s
comb_s:     db 0x61, 0xCC, 0x81, 0x62
comb_len = $ - comb_s
newline_s:  db 0x61, 0x0A, 0x62
newline_len = $ - newline_s
punct_s:    db 'Hello, world!'
punct_len = $ - punct_s
emoji_s:    db 0xF0,0x9F,0x91,0xA8, 0xE2,0x80,0x8D, 0xF0,0x9F,0x91,0xA9
emoji_len = $ - emoji_s
flags4_s:   db 0xF0,0x9F,0x87,0xA6, 0xF0,0x9F,0x87,0xA7, 0xF0,0x9F,0x87,0xA8, 0xF0,0x9F,0x87,0xA9
flags4_len = $ - flags4_s
hebrew_s:   db 0xD7,0x90, 0x22, 0xD7,0x91
hebrew_len = $ - hebrew_s
hyphen_s:   db 'a.b'
hyphen_len = $ - hyphen_s
chunk_s:    db 0x61, 0xCC, 0x81, 0x20, 0x62
chunk_len = $ - chunk_s
invalid_s:  db 0xC0, 0x80
invalid_len = $ - invalid_s
empty_s:    db 0

section '.bss' writeable align 16
chunk_state: rb WS_SIZE
