; Independent UAX #29 grapheme segmentation tests.

format ELF64
use64
include '../lib/text/unicode_grapheme.inc'
extrn grapheme_state_init
extrn grapheme_next
extrn grapheme_prev
extrn grapheme_count

section '.text' executable
public _start
_start:
    cld
    lea rdi, [ascii_s]
    mov esi, ascii_len
    mov edx, 3
    call expect_count
    test eax, eax
    jnz fail1
    lea rdi, [comb_s]
    mov esi, comb_len
    mov edx, 1
    call expect_count
    test eax, eax
    jnz fail1
    lea rdi, [crlf_s]
    mov esi, crlf_len
    mov edx, 1
    call expect_count
    test eax, eax
    jnz fail1
    lea rdi, [crlf_a_s]
    mov esi, crlf_a_len
    mov edx, 2
    call expect_count
    test eax, eax
    jnz fail1
    lea rdi, [hangul_s]
    mov esi, hangul_len
    mov edx, 2
    call expect_count
    test eax, eax
    jnz fail1
    lea rdi, [emoji_s]
    mov esi, emoji_len
    mov edx, 1
    call expect_count
    test eax, eax
    jnz fail5
    lea rdi, [flags4_s]
    mov esi, flags4_len
    mov edx, 2
    call expect_count
    test eax, eax
    jnz fail6
    lea rdi, [indic_s]
    mov esi, indic_len
    mov edx, 1
    call expect_count
    test eax, eax
    jnz fail7
    lea rdi, [spacing_s]
    mov esi, spacing_len
    mov edx, 1
    call expect_count
    test eax, eax
    jnz fail8
    lea rdi, [prepend_s]
    mov esi, prepend_len
    mov edx, 1
    call expect_count
    test eax, eax
    jnz fail3
    lea rdi, [control_s]
    mov esi, control_len
    mov edx, 3
    call expect_count
    test eax, eax
    jnz fail3
    lea rdi, [empty_s]
    xor esi, esi
    mov edx, 0
    call expect_count
    test eax, eax
    jnz fail3
    lea rdi, [invalid_s]
    mov esi, invalid_len
    call grapheme_count
    cmp rax, -1
    jne fail3

    ; Incremental scan across a chunk boundary: "a" + U+0301 then "b".
    lea rdi, [scan_state]
    call grapheme_state_init
    lea rdi, [comb_b_s]
    mov esi, comb_b_len
    xor edx, edx
    lea rcx, [scan_state]
    call grapheme_next
    cmp rax, 3
    jne fail4
    lea rdi, [comb_b_s]
    mov esi, comb_b_len
    mov edx, 3
    lea rcx, [scan_state]
    call grapheme_next
    cmp rax, 4
    jne fail4

    ; grapheme_prev agrees with forward segmentation at every byte offset.
    irp str, ascii, comb, crlf_a, hangul, emoji, flags4, indic, spacing, \
             prepend, control, mixed, flags5 {
        lea rdi, [str#_s]
        mov esi, str#_len
        call check_prev
        test eax, eax
        jnz fail9
    }
    ; Odd regional-indicator run after letters: pairs from the run start.
    lea rdi, [mixed_s]
    mov esi, mixed_len
    mov edx, flags5_in_mixed + 20
    call grapheme_prev
    cmp rax, flags5_in_mixed + 16
    jne fail9
    lea rdi, [mixed_s]
    mov esi, mixed_len
    mov edx, flags5_in_mixed + 16
    call grapheme_prev
    cmp rax, flags5_in_mixed + 8
    jne fail9
    ; Inside the ZWJ sequence the boundary is its start.
    lea rdi, [mixed_s]
    mov esi, mixed_len
    mov edx, emoji_in_mixed + 9
    call grapheme_prev
    cmp rax, emoji_in_mixed
    jne fail9
    ; Offset outside 1..len and ill-formed input are rejected.
    lea rdi, [ascii_s]
    mov esi, ascii_len
    xor edx, edx
    call grapheme_prev
    cmp rax, -1
    jne fail9
    lea rdi, [ascii_s]
    mov esi, ascii_len
    mov edx, ascii_len + 1
    call grapheme_prev
    cmp rax, -1
    jne fail9
    lea rdi, [invalid_s]
    mov esi, invalid_len
    mov edx, invalid_len
    call grapheme_prev
    cmp rax, -1
    jne fail9

    xor edi, edi
    mov eax, 60
    syscall

; rdi=string, rsi=len (< 256) -> eax 0 when grapheme_prev(off) equals the
; cluster start that forward segmentation assigns to byte off-1, for every
; off in 1..len.
check_prev:
    push rbx
    push rbp
    push r12
    push r13
    sub rsp, 8
    mov rbx, rdi
    mov rbp, rsi
    lea rdi, [scan_state]
    call grapheme_state_init
    xor r12d, r12d
.forward:
    cmp r12, rbp
    jae .check
    mov rdi, rbx
    mov rsi, rbp
    mov rdx, r12
    lea rcx, [scan_state]
    call grapheme_next
    cmp rax, r12
    jle .bad
    lea rcx, [r12 + 1]
.fill:
    cmp rcx, rax
    ja .next
    mov [expect_prev + rcx*8], r12
    inc rcx
    jmp .fill
.next:
    mov r12, rax
    jmp .forward
.check:
    mov r13d, 1
.offset:
    cmp r13, rbp
    ja .ok
    mov rdi, rbx
    mov rsi, rbp
    mov rdx, r13
    call grapheme_prev
    cmp rax, [expect_prev + r13*8]
    jne .bad
    inc r13
    jmp .offset
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, 8
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi=string, rsi=len, edx=expected count.  eax=0 pass, 1 fail.
expect_count:
    push rbx
    push rbp
    push r12
    mov rbx, rdi
    mov rbp, rsi
    mov r12d, edx
    lea rdi, [rbx]
    mov rsi, rbp
    call grapheme_count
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
        jmp fail
fail5:  mov eax, 5
        jmp fail
fail6:  mov eax, 6
        jmp fail
fail7:  mov eax, 7
        jmp fail
fail8:  mov eax, 8
        jmp fail
fail9:  mov eax, 9
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
ascii_s:     db 'a','b','c'
ascii_len = $ - ascii_s
comb_s:      db 0x61, 0xCC, 0x81
comb_len = $ - comb_s
comb_b_s:    db 0x61, 0xCC, 0x81, 0x62
comb_b_len = $ - comb_b_s
crlf_s:      db 0x0D, 0x0A
crlf_len = $ - crlf_s
crlf_a_s:    db 0x0D, 0x0A, 0x41
crlf_a_len = $ - crlf_a_s
hangul_s:    db 0xE1,0x84,0x80, 0xE1,0x85,0xA1, 0xE1,0x86,0xA8, 0xEA,0xB0,0x80, 0xE1,0x86,0xA8
hangul_len = $ - hangul_s
emoji_s:     db 0xF0,0x9F,0x91,0xA8, 0xE2,0x80,0x8D, 0xF0,0x9F,0x91,0xA9, 0xE2,0x80,0x8D, 0xF0,0x9F,0x91,0xA7, 0xE2,0x80,0x8D, 0xF0,0x9F,0x91,0xA6
emoji_len = $ - emoji_s
flags4_s:    db 0xF0,0x9F,0x87,0xA6, 0xF0,0x9F,0x87,0xA7, 0xF0,0x9F,0x87,0xA8, 0xF0,0x9F,0x87,0xA9
flags4_len = $ - flags4_s
indic_s:     db 0xE0,0xA4,0x95, 0xE0,0xA5,0x8D, 0xE0,0xA4,0xB7
indic_len = $ - indic_s
spacing_s:   db 0xE0,0xA4,0x95, 0xE0,0xA4,0xBE
spacing_len = $ - spacing_s
prepend_s:   db 0xD8,0x80, 0x31
prepend_len = $ - prepend_s
control_s:   db 0x61, 0x01, 0x62
control_len = $ - control_s
invalid_s:   db 0xC0, 0x80
invalid_len = $ - invalid_s
empty_s:     db 0
flags5_s:    db 0xF0,0x9F,0x87,0xA6, 0xF0,0x9F,0x87,0xA7, 0xF0,0x9F,0x87,0xA8, 0xF0,0x9F,0x87,0xA9
             db 0xF0,0x9F,0x87,0xAA
flags5_len = $ - flags5_s
; Letters, an odd RI run, a ZWJ emoji sequence, CR LF, a combining mark,
; Devanagari conjunct, Hangul syllables, a control, Prepend + digit.
mixed_s:     db 'x', 'y'
flags5_in_mixed = $ - mixed_s
             db 0xF0,0x9F,0x87,0xA6, 0xF0,0x9F,0x87,0xA7, 0xF0,0x9F,0x87,0xA8, 0xF0,0x9F,0x87,0xA9
             db 0xF0,0x9F,0x87,0xAA
             db 'q'
emoji_in_mixed = $ - mixed_s
             db 0xF0,0x9F,0x91,0xA8, 0xE2,0x80,0x8D, 0xF0,0x9F,0x91,0xA9, 0xE2,0x80,0x8D, 0xF0,0x9F,0x91,0xA7
             db 0x0D, 0x0A, 0x61, 0xCC, 0x81, 0x0D, 'r'
             db 0xE0,0xA4,0x95, 0xE0,0xA5,0x8D, 0xE0,0xA4,0xB7, 0xE0,0xA4,0xBE
             db 0xE1,0x84,0x80, 0xE1,0x85,0xA1, 0xE1,0x86,0xA8, 0xEA,0xB0,0x80
             db 0x01, 'z', 'w', 0xD8,0x80, 0x31, 0x0A, 0x0A, 'e'
mixed_len = $ - mixed_s

section '.bss' writeable align 16
scan_state: rb GCS_SIZE
align 8
expect_prev: rq 256
