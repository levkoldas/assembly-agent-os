; Independent Brotli static-dictionary lookup tests, plus full decodes of
; transform-heavy streams (reference encoder, q11) from split spans.
format ELF64
use64
include '../lib/base/span_iter.inc'
include '../lib/compression/brotli_dictionary.inc'
include '../lib/compression/brotli_decode.inc'
extrn brotli_dictionary_lookup
extrn brotli_decode_spans

section '.text' executable
public _start
_start:
    cld
    ; DICT[0..3] = "test", DICT[4..7] = "word"
    mov dword [dict], 0x74736574
    mov dword [dict+4], 0x64726f77
    ; length-5 index 0 at DOFFSET[5].
    mov dword [dict+4096], 0x6c6c6568
    mov byte [dict+4100], 'o'
    ; length-24 index 0 and index 31.
    lea rdi, [dict+122016]
    mov al, 'A'
    mov ecx, 24
    rep stosb
    lea rdi, [dict+122760]
    mov al, 'B'
    mov ecx, 24
    rep stosb

    lea rdi, [dict]
    mov esi, 4
    mov edx, 101
    mov ecx, 100
    lea r8, [outbuf]
    mov r9d, 64
    call brotli_dictionary_lookup
    cmp rax, 4
    jne fail
    lea rdi, [outbuf]
    lea rsi, [exp_test]
    mov edx, 4
    call check
    jnz fail

    ; A word that does not fit returns its length and writes nothing; a
    ; null output is accepted with capacity 0.
    mov byte [outbuf], 0xa5
    lea rdi, [dict]
    mov esi, 4
    mov edx, 101
    mov ecx, 100
    lea r8, [outbuf]
    mov r9d, 3
    call brotli_dictionary_lookup
    cmp rax, 4
    jne fail
    cmp byte [outbuf], 0xa5
    jne fail
    lea rdi, [dict]
    mov esi, 4
    mov edx, 101
    mov ecx, 100
    xor r8d, r8d
    xor r9d, r9d
    call brotli_dictionary_lookup
    cmp rax, 4
    jne fail

    ; Index 1 uses the second four-byte word.
    lea rdi, [dict]
    mov esi, 4
    mov edx, 102
    mov ecx, 100
    lea r8, [outbuf]
    mov r9d, 64
    call brotli_dictionary_lookup
    cmp rax, 4
    jne fail
    lea rdi, [outbuf]
    lea rsi, [exp_word]
    mov edx, 4
    call check
    jnz fail

    ; Transform 1 appends a space.
    lea rdi, [dict]
    mov esi, 4
    mov edx, 1125
    mov ecx, 100
    lea r8, [outbuf]
    mov r9d, 64
    call brotli_dictionary_lookup
    cmp rax, 5
    jne fail
    lea rdi, [outbuf]
    lea rsi, [exp_test_space]
    mov edx, 5
    call check
    jnz fail

    ; Transform 9 ferments the first letter.
    lea rdi, [dict]
    mov esi, 4
    mov edx, 9317
    mov ecx, 100
    lea r8, [outbuf]
    mov r9d, 64
    call brotli_dictionary_lookup
    cmp rax, 4
    jne fail
    lea rdi, [outbuf]
    lea rsi, [exp_Test]
    mov edx, 4
    call check
    jnz fail

    ; Four-byte word with transform 73 (prefix and suffix).
    lea rdi, [dict]
    mov esi, 4
    mov edx, 74853
    mov ecx, 100
    lea r8, [outbuf]
    mov r9d, 64
    call brotli_dictionary_lookup
    cmp rax, 17
    jne fail
    lea rdi, [outbuf]
    lea rsi, [exp_the_test]
    mov edx, 17
    call check
    jnz fail

    ; Length-5 word.
    lea rdi, [dict]
    mov esi, 5
    mov edx, 101
    mov ecx, 100
    lea r8, [outbuf]
    mov r9d, 64
    call brotli_dictionary_lookup
    cmp rax, 5
    jne fail
    lea rdi, [outbuf]
    lea rsi, [exp_hello]
    mov edx, 5
    call check
    jnz fail

    ; Last valid 24-byte index.
    lea rdi, [dict]
    mov esi, 24
    mov edx, 132
    mov ecx, 100
    lea r8, [outbuf]
    mov r9d, 64
    call brotli_dictionary_lookup
    cmp rax, 24
    jne fail
    lea rdi, [outbuf]
    lea rsi, [exp_B24]
    mov edx, 24
    call check
    jnz fail

    ; Rejections.
    lea rdi, [dict]
    mov esi, 3
    mov edx, 101
    mov ecx, 100
    lea r8, [outbuf]
    mov r9d, 64
    call brotli_dictionary_lookup
    cmp rax, -1
    jne fail

    lea rdi, [dict]
    mov esi, 4
    mov edx, 100
    mov ecx, 100
    lea r8, [outbuf]
    mov r9d, 64
    call brotli_dictionary_lookup
    cmp rax, -1
    jne fail

    lea rdi, [dict]
    mov esi, 4
    mov edx, 124005
    mov ecx, 100
    lea r8, [outbuf]
    mov r9d, 64
    call brotli_dictionary_lookup
    cmp rax, -1
    jne fail

    ; Dictionary references with uppercase/space transforms, decoded from
    ; every split mode (span_split.inc).
    mov ebx, 1
.split:
    lea rdi, [vec_caps]
    mov esi, vec_caps_end - vec_caps
    lea rdx, [exp_caps]
    mov ecx, exp_caps_end - exp_caps
    call decode_split
    jnz fail
    lea rdi, [vec_the]
    mov esi, vec_the_end - vec_the
    lea rdx, [exp_the]
    mov ecx, exp_the_end - exp_the
    call decode_split
    jnz fail
    inc ebx
    cmp ebx, SPLIT_MODES
    jb .split

    xor edi, edi
    mov eax, 60
    syscall

; decode_split(rdi=src, rsi=len, rdx=expected, rcx=expected_len), ebx = split
; mode -> eax 0 (ZF set) when the decode matches.
decode_split:
    push r12
    push r13
    sub rsp, 8
    mov r12, rdx
    mov r13, rcx
    lea eax, [ebx - 1]
    mov r8d, eax
    and r8d, 1
    shr eax, 1
    mov rcx, [split_steps + rax*8]
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [iter]
    call split_init
    lea rdi, [iter]
    lea rsi, [decbuf]
    mov edx, 256
    lea rcx, [dec_len]
    lea r8, [dec_ws]
    call brotli_decode_spans
    test eax, eax
    jnz .out
    mov eax, 1
    cmp [dec_len], r13
    jne .out
    lea rdi, [decbuf]
    mov rsi, r12
    mov rcx, r13
    repe cmpsb
    setne al
    movzx eax, al
.out:
    add rsp, 8
    pop r13
    pop r12
    test eax, eax
    ret

include 'span_split.inc'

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
exp_test: db 'test'
exp_word: db 'word'
exp_test_space: db 'test '
exp_Test: db 'Test'
exp_the_test: db ' the test of the '
exp_hello: db 'hello'
exp_B24: times 24 db 'B'
vec_caps:
 db 0x62,0x04,0x00,0xbf,0x04,0x40,0x01,0x13,0x4c,0x46,0xd1,0x88,0x4d,0x15,0xfe,0x1f
vec_caps_end:
exp_caps: db 'Information Technology Development. '
exp_caps_end:
vec_the:
 db 0xc2,0x05,0x00,0xbf,0x04,0x40,0x02,0x13,0x8c,0x30,0x89,0xcb,0x3e,0x08,0x3d,0x4a
 db 0xb6,0xbe,0x0d
vec_the_end:
exp_the: db ' the international community of the Government '
exp_the_end:

section '.bss' writeable align 16
dict: rb BROTLI_DICTIONARY_SIZE
outbuf: rb 64
decbuf: rb 256
dec_len: rq 1
iter: rb SS_SIZE
align 16
dec_ws: rb BROTLI_DECODE_WORKSPACE
