; Independent Brotli literal context tests.
format ELF64
use64
include '../lib/compression/brotli_context.inc'
include '../lib/base/bitstream_u8.inc'
extrn brotli_literal_context
extrn brotli_context_modes_read
extrn bitreader_init
extrn bitwriter_init
extrn bitwriter_write

section '.text' executable
public _start
_start:
    cld
    mov edi, 0xab
    xor esi, esi
    mov edx, BROTLI_CMODE_LSB6
    call brotli_literal_context
    cmp eax, 0x2b
    jne fail1
    mov edi, 0xab
    xor esi, esi
    mov edx, BROTLI_CMODE_MSB6
    call brotli_literal_context
    cmp eax, 0x2a
    jne fail2

    mov edi, 97
    mov esi, 32
    mov edx, BROTLI_CMODE_UTF8
    call brotli_literal_context
    cmp eax, 56
    jne fail3
    mov edi, 0xc3
    mov esi, 0xa9
    mov edx, BROTLI_CMODE_UTF8
    call brotli_literal_context
    cmp eax, 3
    jne fail4

    mov edi, 0xab
    mov esi, 0xcd
    mov edx, BROTLI_CMODE_SIGNED
    call brotli_literal_context
    cmp eax, 37
    jne fail5
    mov edi, 255
    mov esi, 255
    mov edx, BROTLI_CMODE_SIGNED
    call brotli_literal_context
    cmp eax, 63
    jne fail6
    mov edi, 0
    xor esi, esi
    mov edx, 4
    call brotli_literal_context
    cmp eax, -1
    jne fail7

    ; Four context modes: 0,1,2,3 as two-bit fields.
    lea rdi, [bwctx]
    lea rsi, [stream]
    mov edx, 16
    call bitwriter_init
    xor eax, eax
    mov ecx, 2
    call put
    mov eax, 1
    mov ecx, 2
    call put
    mov eax, 2
    mov ecx, 2
    call put
    mov eax, 3
    mov ecx, 2
    call put
    lea rdi, [brctx]
    lea rsi, [stream]
    mov edx, 16
    call bitreader_init
    lea rdi, [brctx]
    mov esi, 4
    lea rdx, [modes]
    call brotli_context_modes_read
    test eax, eax
    jnz fail8
    cmp byte [modes], 0
    jne fail8
    cmp byte [modes+1], 1
    jne fail8
    cmp byte [modes+2], 2
    jne fail8
    cmp byte [modes+3], 3
    jne fail8

    lea rdi, [brctx]
    xor esi, esi
    lea rdx, [modes]
    call brotli_context_modes_read
    cmp eax, 1
    jne fail9

    xor edi, edi
    mov eax, 60
    syscall

put:
    push rbx
    mov ebx, ecx
    mov rdx, rax
    mov rsi, rbx
    lea rdi, [bwctx]
    call bitwriter_write
    test eax, eax
    jnz fail9
    pop rbx
    ret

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
    jmp fail
fail7:
    mov eax, 7
    jmp fail
fail8:
    mov eax, 8
    jmp fail
fail9:
    mov eax, 9
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.bss' writeable align 16
bwctx: rb BW_CTX_SIZE
brctx: rb BR_CTX_SIZE
stream: rb 16
modes: rb 8
