; Independent host tests for the shared LZ4 block codec.
; Known vectors, malformed inputs, capacity limits and round trips over
; several data shapes.  The oracle is the published LZ4 block format, not
; the encoder itself.
format ELF64
use64

include '../lib/compression/lz4.inc'
extrn lz4_compress
extrn lz4_decompress

section '.text' executable

public _start
_start:
    cld
    ; 1: literal-only block "abc"
    lea rdi, [lit_block]
    mov esi, 4
    lea rdx, [buf]
    mov ecx, 16
    call lz4_decompress
    cmp eax, 3
    jne fail1
    cmp byte [buf], 'a'
    jne fail1
    cmp byte [buf + 2], 'c'
    jne fail1

    ; 2: "abcd" then match length 12 at offset 4 -> "abcd" x 4
    lea rdi, [match_block]
    mov esi, 7
    lea rdx, [buf]
    mov ecx, 16
    call lz4_decompress
    cmp eax, 16
    jne fail2
    lea rsi, [buf]
    lea rdi, [expect4]
    mov ecx, 16
    repe cmpsb
    jne fail2

    ; 3: zero offset is malformed
    lea rdi, [bad_offset]
    mov esi, 7
    lea rdx, [buf]
    mov ecx, 64
    call lz4_decompress
    cmp eax, LZ4_ERR_MALFORMED
    jne fail3

    ; 4: truncated literal run is an input overrun
    lea rdi, [bad_trunc]
    mov esi, 3
    lea rdx, [buf]
    mov ecx, 64
    call lz4_decompress
    cmp eax, LZ4_ERR_SRC
    jne fail4

    ; 5: declared literal run exceeds the output capacity
    lea rdi, [lit_block]
    mov esi, 4
    lea rdx, [buf]
    mov ecx, 2
    call lz4_decompress
    cmp eax, LZ4_ERR_DST
    jne fail5

    ; 6: empty input produces empty output
    lea rdi, [lit_block]
    xor esi, esi
    lea rdx, [buf]
    mov ecx, 8
    call lz4_decompress
    test eax, eax
    jnz fail6

    ; 7: zeros
    lea rdi, [big]
    xor eax, eax
    mov ecx, BIG
    rep stosb
    call roundtrip
    test eax, eax
    jnz fail7

    ; 8: ramp
    lea rdi, [big]
    xor ecx, ecx
.ramp:
    mov eax, ecx
    mov [rdi + rcx], al
    inc ecx
    cmp ecx, BIG
    jb .ramp
    call roundtrip
    test eax, eax
    jnz fail8

    ; 9: repeated 33-byte phrase
    lea rdi, [big]
    lea rsi, [phrase]
    xor ecx, ecx
    xor edx, edx
.phrase_fill:
    mov al, [rsi + rdx]
    mov [rdi + rcx], al
    inc edx
    and edx, 32
    inc ecx
    cmp ecx, BIG
    jb .phrase_fill
    call roundtrip
    test eax, eax
    jnz fail9

    ; 10: pseudo-random bytes using an LCG
    lea rdi, [big]
    mov eax, 12345
    xor ecx, ecx
.rnd:
    imul eax, eax, 1103515245
    add eax, 12345
    mov edx, eax
    shr edx, 16
    mov [rdi + rcx], dl
    inc ecx
    cmp ecx, BIG
    jb .rnd
    call roundtrip
    test eax, eax
    jnz fail10

    ; 11: output capacity smaller than the compressed representation
    lea rdi, [big]
    mov esi, BIG
    lea rdx, [comp]
    mov ecx, 4
    lea r8, [table]
    mov r9d, 10
    call lz4_compress
    cmp eax, LZ4_ERR_DST
    jne fail11

    xor eax, eax
    jmp report

; roundtrip: compress [big,BIG) into comp, decompress, compare.
roundtrip:
    push rbx
    lea rdi, [table]
    xor eax, eax
    mov ecx, 1024
    rep stosd
    lea rdi, [big]
    mov esi, BIG
    lea rdx, [comp]
    mov ecx, COMP_CAP
    lea r8, [table]
    mov r9d, 10
    call lz4_compress
    test eax, eax
    js .rt_fail
    mov ebx, eax
    lea rdi, [comp]
    mov esi, ebx
    lea rdx, [back]
    mov ecx, BIG
    call lz4_decompress
    cmp eax, BIG
    jne .rt_fail
    lea rsi, [big]
    lea rdi, [back]
    mov ecx, BIG
    repe cmpsb
    jne .rt_fail
    xor eax, eax
    pop rbx
    ret
.rt_fail:
    mov eax, 1
    pop rbx
    ret

fail1:  mov eax, 1
    jmp report
fail2:  mov eax, 2
    jmp report
fail3:  mov eax, 3
    jmp report
fail4:  mov eax, 4
    jmp report
fail5:  mov eax, 5
    jmp report
fail6:  mov eax, 6
    jmp report
fail7:  mov eax, 7
    jmp report
fail8:  mov eax, 8
    jmp report
fail9:  mov eax, 9
    jmp report
fail10: mov eax, 10
    jmp report
fail11: mov eax, 11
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

section '.data' writeable align 16
lit_block:   db 0x30, 'a', 'b', 'c'
match_block: db 0x48, 'a', 'b', 'c', 'd', 4, 0
bad_offset:  db 0x40, 'a', 'b', 'c', 'd', 0, 0, 0
bad_trunc:   db 0x50, 'a', 'b'
phrase:      db 'assembly operating system design ', 0
expect4:     db 'abcdabcdabcdabcd'

section '.bss' writeable align 16
BIG       = 65536
COMP_CAP  = 70000
result:   rd 1
buf:      rb 256
table:    rb 1024 * 4
big:      rb BIG
comp:     rb COMP_CAP
back:     rb BIG
