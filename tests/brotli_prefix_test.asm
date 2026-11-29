; Independent Brotli prefix-code tests.
format ELF64
use64
include '../lib/compression/brotli_prefix.inc'
include '../lib/base/bitstream_u8.inc'
extrn brotli_prefix_read
extrn brotli_prefix_decode
extrn bitreader_init
extrn bitwriter_init
extrn bitwriter_write

section '.text' executable
public _start
_start:
    cld
    ; Simple one-symbol code: symbol 65 consumes no bits.
    lea rdi, [bwctx]
    lea rsi, [stream]
    mov edx, 64
    call bitwriter_init
    test eax, eax
    jnz fail1
    mov eax, 1
    mov ecx, 2
    call put
    xor eax, eax
    mov ecx, 2
    call put
    mov eax, 65
    mov ecx, 8
    call put
    lea rdi, [brctx]
    lea rsi, [stream]
    mov edx, 64
    call bitreader_init
    lea rdi, [brctx]
    mov esi, 256
    lea rdx, [lengths]
    lea rcx, [ptable]
    lea r8, [symbols]
    call brotli_prefix_read
    test eax, eax
    jnz fail2
    cmp dword [ptable+BPT_SINGLE], 1
    jne fail2
    lea rdi, [brctx]
    lea rsi, [ptable]
    call brotli_prefix_decode
    cmp rax, 65
    jne fail2

    ; Simple two-symbol code: codes 0 and 1 for symbols 1 and 3.
    build_simple2:
    lea rdi, [bwctx]
    lea rsi, [stream]
    mov edx, 64
    call bitwriter_init
    mov eax, 1
    mov ecx, 2
    call put
    mov eax, 1
    mov ecx, 2
    call put
    mov eax, 1
    mov ecx, 8
    call put
    mov eax, 3
    mov ecx, 8
    call put
    mov eax, 0
    mov ecx, 1
    call put
    mov eax, 1
    mov ecx, 1
    call put
    mov eax, 0
    mov ecx, 1
    call put
    mov eax, 1
    mov ecx, 1
    call put
    lea rdi, [brctx]
    lea rsi, [stream]
    mov edx, 64
    call bitreader_init
    lea rdi, [brctx]
    mov esi, 256
    lea rdx, [lengths]
    lea rcx, [ptable]
    lea r8, [symbols]
    call brotli_prefix_read
    test eax, eax
    jnz fail3
    lea rdi, [brctx]
    lea rsi, [ptable]
    call brotli_prefix_decode
    cmp rax, 1
    jne fail3
    lea rdi, [brctx]
    lea rsi, [ptable]
    call brotli_prefix_decode
    cmp rax, 3
    jne fail3
    lea rdi, [brctx]
    lea rsi, [ptable]
    call brotli_prefix_decode
    cmp rax, 1
    jne fail3
    lea rdi, [brctx]
    lea rsi, [ptable]
    call brotli_prefix_decode
    cmp rax, 3
    jne fail3

    ; Simple four-symbol code with lengths 2,2,2,2.
    lea rdi, [bwctx]
    lea rsi, [stream]
    mov edx, 64
    call bitwriter_init
    mov eax, 1
    mov ecx, 2
    call put
    mov eax, 3
    mov ecx, 2
    call put
    mov eax, 5
    mov ecx, 8
    call put
    mov eax, 1
    mov ecx, 8
    call put
    mov eax, 9
    mov ecx, 8
    call put
    mov eax, 7
    mov ecx, 8
    call put
    xor eax, eax
    mov ecx, 1
    call put
    ; Decode codes 00, 01, 10, 11 (bits are read MSB-first).
    xor eax, eax
    mov ecx, 2
    call put
    mov eax, 2
    mov ecx, 2
    call put
    mov eax, 1
    mov ecx, 2
    call put
    mov eax, 3
    mov ecx, 2
    call put
    lea rdi, [brctx]
    lea rsi, [stream]
    mov edx, 64
    call bitreader_init
    lea rdi, [brctx]
    mov esi, 256
    lea rdx, [lengths]
    lea rcx, [ptable]
    lea r8, [symbols]
    call brotli_prefix_read
    test eax, eax
    jnz fail4
    lea rdi, [brctx]
    lea rsi, [ptable]
    call brotli_prefix_decode
    cmp rax, 1
    jne fail4
    lea rdi, [brctx]
    lea rsi, [ptable]
    call brotli_prefix_decode
    cmp rax, 5
    jne fail4
    lea rdi, [brctx]
    lea rsi, [ptable]
    call brotli_prefix_decode
    cmp rax, 7
    jne fail4
    lea rdi, [brctx]
    lea rsi, [ptable]
    call brotli_prefix_decode
    cmp rax, 9
    jne fail4

    ; Complex code: code-length alphabet symbols 0 and 1 have length 1.
    lea rdi, [bwctx]
    lea rsi, [stream]
    mov edx, 64
    call bitwriter_init
    xor eax, eax
    mov ecx, 2
    call put                       ; HSKIP=0
    mov eax, 1
    mov ecx, 4
    call put_bits_rev_as_written    ; value 1 code 1110
    xor eax, eax
    mov ecx, 2
    call put                       ; symbol2 length 0
    xor eax, eax
    mov ecx, 2
    call put                       ; symbol3 length 0
    xor eax, eax
    mov ecx, 2
    call put                       ; symbol4 length 0
    mov eax, 1
    mov ecx, 4
    call put_bits_rev_as_written    ; symbol0 length 1
    mov eax, 1
    mov ecx, 1
    call put                       ; alphabet length symbol 1
    mov eax, 1
    mov ecx, 1
    call put                       ; alphabet length symbol 1
    xor eax, eax
    mov ecx, 1
    call put                       ; decode bit 0
    mov eax, 1
    mov ecx, 1
    call put                       ; decode bit 1
    lea rdi, [brctx]
    lea rsi, [stream]
    mov edx, 64
    call bitreader_init
    lea rdi, [brctx]
    mov esi, 4
    lea rdx, [lengths]
    lea rcx, [ptable]
    lea r8, [symbols]
    call brotli_prefix_read
    test eax, eax
    jnz fail5
    cmp byte [lengths], 1
    jne fail5
    cmp byte [lengths+1], 1
    jne fail5
    lea rdi, [brctx]
    lea rsi, [ptable]
    call brotli_prefix_decode
    cmp rax, 0
    jne fail5
    lea rdi, [brctx]
    lea rsi, [ptable]
    call brotli_prefix_decode
    cmp rax, 1
    jne fail5

    xor edi, edi
    mov eax, 60
    syscall

; eax=value, ecx=count -> append to the current writer.
put:
    push rbx
    mov ebx, ecx
    mov rdx, rax
    mov rsi, rbx
    lea rdi, [bwctx]
    call bitwriter_write
    test eax, eax
    jnz fail6
    pop rbx
    ret

; The fixed 0..5 code for value 1 is written as bits 1,1,1,0.
put_bits_rev_as_written:
    mov eax, 0xB                ; bits 1,1,1,0 at positions 0..3 is 0b0111? see note
    ; Write the four bits individually through the normal writer.
    mov eax, 1
    mov ecx, 1
    call put
    mov eax, 1
    mov ecx, 1
    call put
    mov eax, 1
    mov ecx, 1
    call put
    xor eax, eax
    mov ecx, 1
    jmp put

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
    jmp fail
fail6:
    mov eax, 6
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.bss' writeable align 16
bwctx: rb BW_CTX_SIZE
brctx: rb BR_CTX_SIZE
ptable: rb BPT_SIZE
stream: rb 64
lengths: rb 256
symbols: rd 256
