; Independent Brotli decompressor tests against streams produced by the
; reference encoder and hand-built ones, including the error class of every
; failure: overflow for each kind of output (literal, copy, dictionary word,
; stored bytes), truncation for every proper prefix, format errors for
; commands past MLEN and invalid dictionary distances.  Every case runs
; contiguously (brotli_decode) and from split spans (brotli_decode_spans:
; 1/3/7/64-byte pieces, with and without interleaved empty spans).
format ELF64
use64
include '../lib/base/span_iter.inc'
include '../lib/compression/brotli_decode.inc'
extrn brotli_decode
extrn brotli_decode_spans

section '.text' executable
public _start
_start:
    cld
    mov dword [mode], 0
.mode_loop:
    lea rdi, [vec_empty]
    mov esi, vec_empty_end - vec_empty
    lea rdx, [exp_empty]
    xor ecx, ecx
    call run_case
    jnz fail

    lea rdi, [vec_uncompressed]
    mov esi, vec_uncompressed_end - vec_uncompressed
    lea rdx, [exp_uncompressed]
    mov ecx, exp_uncompressed_end - exp_uncompressed
    call run_case
    jnz fail

    lea rdi, [vec_repeat]
    mov esi, vec_repeat_end - vec_repeat
    lea rdx, [exp_repeat]
    mov ecx, exp_repeat_end - exp_repeat
    call run_case
    jnz fail

    lea rdi, [vec_html]
    mov esi, vec_html_end - vec_html
    lea rdx, [exp_html]
    mov ecx, exp_html_end - exp_html
    call run_case
    jnz fail

    lea rdi, [vec_longtext]
    mov esi, vec_longtext_end - vec_longtext
    lea rdx, [sentence]
    mov ecx, sentence_end - sentence
    mov r8d, 10
    call run_repeat
    jnz fail

    ; Static dictionary words with transforms (reference encoder, q11).
    lea rdi, [vec_dict]
    mov esi, vec_dict_end - vec_dict
    lea rdx, [exp_dict]
    mov ecx, exp_dict_end - exp_dict
    call run_case
    jnz fail

    ; Framing: a metadata block skipped before stored "hi"; WBITS 24 with
    ; an empty last block; stored "abc" (WBITS 16) before an empty last
    ; block.
    lea rdi, [vec_metadata]
    mov esi, vec_metadata_end - vec_metadata
    lea rdx, [exp_metadata]
    mov ecx, exp_metadata_end - exp_metadata
    call run_case
    jnz fail
    lea rdi, [vec_w24]
    mov esi, vec_w24_end - vec_w24
    lea rdx, [exp_empty]
    xor ecx, ecx
    call run_case
    jnz fail
    lea rdi, [vec_abc]
    mov esi, vec_abc_end - vec_abc
    lea rdx, [exp_abc]
    mov ecx, exp_abc_end - exp_abc
    call run_case
    jnz fail
    lea rdi, [vec_metadata]
    mov esi, vec_metadata_end - vec_metadata
    call sweep_trunc
    jnz fail
    ; Nonzero padding before stored bytes is a format error.
    lea rdi, [vec_badfill]
    mov esi, vec_badfill_end - vec_badfill
    mov edx, 8192
    mov ecx, BROTLI_DEC_EFORMAT
    call expect_status
    jne fail

    ; Hand-built streams (simple one-symbol prefix codes; the reference
    ; decoder agrees on each): a backward copy and a static-dictionary word.
    lea rdi, [vec_copy]
    mov esi, vec_copy_end - vec_copy
    lea rdx, [exp_copy]
    mov ecx, exp_copy_end - exp_copy
    call run_case
    jnz fail
    lea rdi, [vec_word]
    mov esi, vec_word_end - vec_word
    lea rdx, [exp_word]
    mov ecx, exp_word_end - exp_word
    call run_case
    jnz fail

    ; Every capacity below the output length is overflow, never a format
    ; error: the sweeps stop output inside literals, backward copies
    ; (vec_copy caps 4..7, vec_repeat), dictionary words (vec_word caps 0..3,
    ; vec_dict) and an uncompressed meta-block (vec_uncompressed).
    lea rdi, [vec_copy]
    mov esi, vec_copy_end - vec_copy
    mov edx, exp_copy_end - exp_copy
    call sweep_overflow
    jnz fail
    lea rdi, [vec_word]
    mov esi, vec_word_end - vec_word
    mov edx, exp_word_end - exp_word
    call sweep_overflow
    jnz fail
    lea rdi, [vec_uncompressed]
    mov esi, vec_uncompressed_end - vec_uncompressed
    mov edx, exp_uncompressed_end - exp_uncompressed
    call sweep_overflow
    jnz fail
    lea rdi, [vec_repeat]
    mov esi, vec_repeat_end - vec_repeat
    mov edx, exp_repeat_end - exp_repeat
    call sweep_overflow
    jnz fail
    lea rdi, [vec_html]
    mov esi, vec_html_end - vec_html
    mov edx, exp_html_end - exp_html
    call sweep_overflow
    jnz fail
    lea rdi, [vec_dict]
    mov esi, vec_dict_end - vec_dict
    mov edx, exp_dict_end - exp_dict
    call sweep_overflow
    jnz fail
    lea rdi, [vec_longtext]
    mov esi, vec_longtext_end - vec_longtext
    mov edx, (sentence_end - sentence) * 10
    call sweep_overflow
    jnz fail

    ; Every proper prefix of a valid stream is truncation, wherever it
    ; stops (headers, prefix codes, context maps, commands, stored bytes).
    lea rdi, [vec_uncompressed]
    mov esi, vec_uncompressed_end - vec_uncompressed
    call sweep_trunc
    jnz fail
    lea rdi, [vec_copy]
    mov esi, vec_copy_end - vec_copy
    call sweep_trunc
    jnz fail
    lea rdi, [vec_repeat]
    mov esi, vec_repeat_end - vec_repeat
    call sweep_trunc
    jnz fail
    lea rdi, [vec_html]
    mov esi, vec_html_end - vec_html
    call sweep_trunc
    jnz fail
    lea rdi, [vec_dict]
    mov esi, vec_dict_end - vec_dict
    call sweep_trunc
    jnz fail
    lea rdi, [vec_longtext]
    mov esi, vec_longtext_end - vec_longtext
    call sweep_trunc
    jnz fail

    ; Stream order inside an uncompressed meta-block: input ending before
    ; the output fills is truncation (1 stored byte, cap 3); the output
    ; filling first is overflow (3 stored bytes, cap 2).
    lea rdi, [vec_uncompressed]
    mov esi, 4
    mov edx, 3
    mov ecx, BROTLI_DEC_ETRUNC
    call expect_status
    jne fail
    lea rdi, [vec_uncompressed]
    mov esi, 6
    mov edx, 2
    mov ecx, BROTLI_DEC_EOVERFLOW
    call expect_status
    jne fail

    ; Malformed commands stay malformed whatever the capacity: a copy past
    ; MLEN (with room for the literals only), a dictionary word past MLEN,
    ; and a distance beyond the bytes written whose dictionary reference
    ; has an invalid length (2; RFC 7932 section 8).
    lea rdi, [vec_copy_long]
    mov esi, vec_copy_long_end - vec_copy_long
    mov edx, 8192
    mov ecx, BROTLI_DEC_EFORMAT
    call expect_status
    jne fail
    lea rdi, [vec_copy_long]
    mov esi, vec_copy_long_end - vec_copy_long
    mov edx, 5
    mov ecx, BROTLI_DEC_EFORMAT
    call expect_status
    jne fail
    lea rdi, [vec_word_long]
    mov esi, vec_word_long_end - vec_word_long
    mov edx, 8192
    mov ecx, BROTLI_DEC_EFORMAT
    call expect_status
    jne fail
    lea rdi, [vec_word_long]
    mov esi, vec_word_long_end - vec_word_long
    mov edx, 2
    mov ecx, BROTLI_DEC_EFORMAT
    call expect_status
    jne fail
    lea rdi, [vec_bad_distance]
    mov esi, vec_bad_distance_end - vec_bad_distance
    mov edx, 8192
    mov ecx, BROTLI_DEC_EFORMAT
    call expect_status
    jne fail
    lea rdi, [vec_bad_distance]
    mov esi, vec_bad_distance_end - vec_bad_distance
    mov edx, 1
    mov ecx, BROTLI_DEC_EFORMAT
    call expect_status
    jne fail

    ; A trailing byte after the last meta-block is a format error.
    lea rdi, [vec_html]
    mov esi, vec_html_end - vec_html + 1
    mov edx, 8192
    mov ecx, BROTLI_DEC_EFORMAT
    call expect_status
    jne fail

    inc dword [mode]
    cmp dword [mode], SPLIT_MODES
    jb .mode_loop

    xor edi, edi
    mov eax, 60
    syscall

; decode_one(rdi=src, rsi=len) -> eax status, in the current split mode.
decode_one:
    mov edx, 8192
; decode_cap(rdi=src, rsi=len, rdx=cap) -> eax status, in the current split
; mode.
decode_cap:
    sub rsp, 8
    mov eax, [mode]
    test eax, eax
    jnz .split
    mov rcx, rdx
    lea rdx, [dstbuf]
    lea r8, [out_len]
    lea r9, [workspace]
    call brotli_decode
    add rsp, 8
    ret
.split:
    mov r9, rdx
    dec eax
    mov r8d, eax
    and r8d, 1
    shr eax, 1
    mov rcx, [split_steps + rax*8]
    mov rdx, rsi
    mov rsi, rdi
    lea rdi, [iter]
    call split_init
    lea rdi, [iter]
    lea rsi, [dstbuf]
    mov rdx, r9
    lea rcx, [out_len]
    lea r8, [workspace]
    call brotli_decode_spans
    add rsp, 8
    ret

; expect_status(rdi=src, rsi=len, rdx=cap, ecx=want) -> ZF set on a match
expect_status:
    push rbx
    mov ebx, ecx
    call decode_cap
    cmp eax, ebx
    pop rbx
    ret

; sweep_overflow(rdi=src, rsi=len, rdx=output length) -> eax 0 when every
; capacity below the output length reports overflow.
sweep_overflow:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    xor r14d, r14d
.cap:
    cmp r14, r13
    jae .ok
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r14
    mov ecx, BROTLI_DEC_EOVERFLOW
    call expect_status
    jne .bad
    inc r14
    jmp .cap
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    test eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; sweep_trunc(rdi=src, rsi=len) -> eax 0 when every nonempty proper prefix
; reports truncation.
sweep_trunc:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r14d, 1
.len:
    cmp r14, r12
    jae .ok
    mov rdi, rbx
    mov rsi, r14
    mov edx, 8192
    mov ecx, BROTLI_DEC_ETRUNC
    call expect_status
    jne .bad
    inc r14
    jmp .len
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    test eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

include 'span_split.inc'

run_case:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, rcx
    call decode_one
    test eax, eax
    jnz .bad
    cmp [out_len], r14
    jne .bad
    lea rdi, [dstbuf]
    mov rsi, r13
    mov rcx, r14
    repe cmpsb
    jne .bad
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

; run_repeat(rdi=src, rsi=len, rdx=unit, rcx=unit_len, r8=reps)
run_repeat:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdx
    mov r12, rcx
    mov r13, r8
    call decode_one
    test eax, eax
    jnz .bad
    mov rax, r12
    imul rax, r13
    cmp [out_len], rax
    jne .bad
    lea r14, [dstbuf]
    mov r15, r13
.loop:
    test r15, r15
    jz .ok
    mov rdi, r14
    mov rsi, rbx
    mov rcx, r12
    repe cmpsb
    jne .bad
    add r14, r12
    dec r15
    jmp .loop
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

fail:
    mov edi, 1
    mov eax, 60
    syscall

section '.rodata'
vec_empty: db 0x3b
vec_empty_end:
vec_uncompressed: db 0x0b,0x02,0x80,'h','e','l','l','o',0x03
vec_uncompressed_end:
exp_empty:
exp_uncompressed: db 'hello'
exp_uncompressed_end:
vec_repeat:
 db 0x1b,0x10,0x00,0xf8,0x8d,0x94,0x6e,0xde,0x44,0x55,0x86,0x96,0x6c,0x20,0x6f,0x01
 db 0x4f,0x1c,0x60,0x1c
vec_repeat_end:
vec_html:
 db 0x1b,0x31,0x00,0xf0,0x8d,0xd3,0x25,0xf6,0x53,0xa8,0x31,0x25,0x48,0x8c,0x5d,0xf7
 db 0x84,0xc9,0xe1,0x49,0x43,0x88,0xc1,0xa7,0x20,0x64,0x4a,0xf4,0xe4,0x37,0x43,0xab
 db 0x00
vec_html_end:
vec_longtext:
 db 0x1b,0xd5,0x0b,0x00,0x04,0x22,0xb7,0xa5,0x7a,0xeb,0x60,0xa5,0x9b,0x0c,0x86,0x64
 db 0x7b,0x41,0xdc,0x6f,0xf8,0xbf,0x01,0x6e,0x3a,0x75,0x53,0x1f,0xec,0xc1,0x78,0x37
 db 0xf6,0xd2,0x2e,0x0f,0x13,0x8b,0x7c,0x8a,0x60,0x50,0xdb,0x04,0xa7,0xd8,0x0b,0x5e
 db 0xbb,0x8f,0xb6,0x90,0x3e,0xd6,0xee,0xb3,0x29,0x3a,0xe8,0x42,0x97,0x69,0x8e,0x3b
 db 0x96,0xb1,0x0e,0x97,0xdb,0x90,0xfd,0xc9,0x3e,0xa8,0x1b,0x74,0x00,0x81,0xcc,0xe5
 db 0xe4,0x1a,0xbc,0x89,0x51,0x39,0xbc,0xb2,0x0c,0xf7,0x54,0x97,0x56,0x78,0x45,0xb0
 db 0x44,0xc3,0x58,0x8d,0xbb,0xf0,0xb4,0x1f,0x29,0xc9,0x5e,0x07,0xb6,0xb7,0xd6,0x47
 db 0x8c,0xec,0x45,0x2b,0xb5,0x02,0x2c,0x25,0xd6,0x8e,0x62,0xb1,0x79,0x7d,0x53,0x71
 db 0xd3,0xd4,0xee,0x40,0xb3,0x38,0x21,0xb1,0x50,0xab,0xdc,0xf3,0x93,0x59,0x5b,0x3a
 db 0x96,0x03,0xff,0xe4,0xc7,0x8c,0x35,0x98,0x15,0xed,0x87,0x04,0x25,0x00,0xa5,0xed
 db 0x04,0x29,0xfa,0x3f,0x4c,0x00,0x60,0x2c,0x20,0x03
vec_longtext_end:
vec_dict:
 db 0xc2,0x05,0x00,0xbf,0x04,0x40,0x02,0x13,0x8c,0x30,0x89,0xcb,0x3e,0x08,0x3d,0x4a
 db 0xb6,0xbe,0x0d
vec_dict_end:
vec_metadata: db 0x2c,0x01,'X','Y','Z',0x08,0x00,0x08,'h','i',0x03
vec_metadata_end:
exp_metadata: db 'hi'
exp_metadata_end:
vec_w24: db 0x3f
vec_w24_end:
vec_abc: db 0x20,0x00,0x10,'a','b','c',0x03
vec_abc_end:
exp_abc: db 'abc'
exp_abc_end:
; vec_abc with a nonzero bit in the padding before the stored bytes.
vec_badfill: db 0x20,0x00,0x30,'a','b','c',0x03
vec_badfill_end:
; MLEN 8: insert 4 'a', copy 4 at the implicit distance 4.
vec_copy: db 0xe2,0x00,0x00,0x00,0x44,0x58,0x88,0x10,0x00
vec_copy_end:
exp_copy: db 'aaaaaaaa'
exp_copy_end:
; The same command with MLEN 7: the copy passes MLEN.
vec_copy_long: db 0xc2,0x00,0x00,0x00,0x44,0x58,0x88,0x10,0x00
vec_copy_long_end:
; MLEN 4: copy 4 at distance 4 > 0 bytes written: dictionary word id 3
; (length 4, identity transform).
vec_word: db 0x62,0x00,0x00,0x00,0x44,0x58,0x08,0x10,0x00
vec_word_end:
exp_word: db 'left'
exp_word_end:
; The same word with MLEN 3: the word passes MLEN.
vec_word_long: db 0x42,0x00,0x00,0x00,0x44,0x58,0x08,0x10,0x00
vec_word_long_end:
; MLEN 3: insert 1 'a', copy 2 at distance 4 > 1 byte written.
vec_bad_distance: db 0x42,0x00,0x00,0x00,0x44,0x58,0x20,0x10,0x00
vec_bad_distance_end:
exp_dict: db ' the international community of the Government '
exp_dict_end:
exp_repeat: db 'hello hello hello'
exp_repeat_end:
exp_html: db '<script type="text/javascript">var x = 1;</script>'
exp_html_end:
sentence: db 'Brotli is a generic-purpose lossless compression algorithm that compresses data using a combination of a modern variant of the LZ77 algorithm, Huffman coding and second-order context modeling, providing a compression ratio comparable to the best currently available general-purpose compression methods. '
sentence_end:

section '.bss' writeable align 16
dstbuf: rb 8192
out_len: rq 1
mode: rd 1
align 8
iter: rb SS_SIZE
workspace: rb BROTLI_DECODE_WORKSPACE
