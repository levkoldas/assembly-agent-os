; Independent Brotli block-helper tests.
format ELF64
use64
include '../lib/compression/brotli_block.inc'
include '../lib/compression/brotli_prefix.inc'
include '../lib/base/bitstream_u8.inc'
extrn brotli_nbltypes
extrn brotli_block_count
extrn brotli_block_type
extrn brotli_prefix_build
extrn bitreader_init
extrn bitwriter_init
extrn bitwriter_write

section '.text' executable
public _start
_start:
    cld
    ; NBLTYPES values 1, 2, 4, 10 and 129 in one stream.
    lea rdi, [bwctx]
    lea rsi, [stream]
    mov edx, 64
    call bitwriter_init
    xor eax, eax
    mov ecx, 1
    call put                       ; 1
    mov eax, 1
    mov ecx, 4
    call put                       ; 2
    mov eax, 19
    mov ecx, 5
    call put                       ; 4
    mov eax, 7
    mov ecx, 4
    call put
    mov eax, 1
    mov ecx, 3
    call put                       ; 10
    mov eax, 15
    mov ecx, 4
    call put
    xor eax, eax
    mov ecx, 7
    call put                       ; 129
    lea rdi, [brctx]
    lea rsi, [stream]
    mov edx, 64
    call bitreader_init
    call nbl_check
    cmp rax, 1
    jne fail1
    call nbl_check
    cmp rax, 2
    jne fail1
    call nbl_check
    cmp rax, 4
    jne fail1
    call nbl_check
    cmp rax, 10
    jne fail1
    call nbl_check
    cmp rax, 129
    jne fail1

    ; Block count code 3: base 13 plus a two-bit extra value of 3 -> 16.
    lea rdi, [lengths]
    xor eax, eax
    mov ecx, 26
    rep stosb
    mov byte [lengths+3], 1
    lea rdi, [lengths]
    mov esi, 26
    lea rdx, [ptable]
    lea rcx, [symbols]
    mov r8d, 15
    call brotli_prefix_build
    test eax, eax
    jnz fail2
    lea rdi, [bwctx]
    lea rsi, [stream]
    mov edx, 64
    call bitwriter_init
    mov eax, 3
    mov ecx, 2
    call put
    lea rdi, [brctx]
    lea rsi, [stream]
    mov edx, 64
    call bitreader_init
    lea rdi, [brctx]
    lea rsi, [ptable]
    call brotli_block_count
    cmp rax, 16
    jne fail2

    ; Block type selection with nbltypes=3 and current/previous=1/0.
    lea rdi, [lengths]
    mov eax, 0x02020202
    mov ecx, 4
    rep stosb
    lea rdi, [lengths]
    mov esi, 4
    lea rdx, [ptable]
    lea rcx, [symbols]
    mov r8d, 15
    call brotli_prefix_build
    test eax, eax
    jnz fail3
    lea rdi, [bwctx]
    lea rsi, [stream]
    mov edx, 64
    call bitwriter_init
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
    mov dword [record], 1
    mov dword [record+4], 0
    lea rdi, [brctx]
    lea rsi, [ptable]
    mov edx, 3
    lea rcx, [record]
    call brotli_block_type
    cmp eax, 0
    jne fail3
    cmp dword [record], 0
    jne fail3
    cmp dword [record+4], 1
    jne fail3
    lea rdi, [brctx]
    lea rsi, [ptable]
    mov edx, 3
    lea rcx, [record]
    call brotli_block_type
    cmp eax, 1
    jne fail3
    lea rdi, [brctx]
    lea rsi, [ptable]
    mov edx, 3
    lea rcx, [record]
    call brotli_block_type
    cmp eax, 0
    jne fail3
    lea rdi, [brctx]
    lea rsi, [ptable]
    mov edx, 3
    lea rcx, [record]
    call brotli_block_type
    cmp eax, 1
    jne fail3

    xor edi, edi
    mov eax, 60
    syscall

nbl_check:
    lea rdi, [brctx]
    call brotli_nbltypes
    ret

put:
    push rbx
    mov ebx, ecx
    mov rdx, rax
    mov rsi, rbx
    lea rdi, [bwctx]
    call bitwriter_write
    test eax, eax
    jnz fail4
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
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.bss' writeable align 16
bwctx: rb BW_CTX_SIZE
brctx: rb BR_CTX_SIZE
stream: rb 64
lengths: rb 32
ptable: rb BPT_SIZE
symbols: rd 32
record: rd 3
