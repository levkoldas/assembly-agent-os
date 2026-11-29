; Independent Brotli insert-and-copy length tests.
format ELF64
use64
include '../lib/compression/brotli_command.inc'
include '../lib/compression/brotli_prefix.inc'
include '../lib/base/bitstream_u8.inc'
extrn brotli_command_length
extrn brotli_prefix_build
extrn bitreader_init
extrn bitwriter_init
extrn bitwriter_write

section '.text' executable
public _start
_start:
    cld
    ; Symbol 257: insert code 8 (base 10, two extra bits), copy code 1 (base 3).
    lea rdi, [lengths]
    xor eax, eax
    mov ecx, 704
    rep stosb
    mov byte [lengths+257], 1
    lea rdi, [lengths]
    mov esi, 704
    lea rdx, [ptable]
    lea rcx, [symbols]
    mov r8d, 15
    call brotli_prefix_build
    test eax, eax
    jnz fail1
    lea rdi, [bwctx]
    lea rsi, [stream]
    mov edx, 16
    call bitwriter_init
    mov eax, 3
    mov ecx, 2
    call put                       ; insert extra = 3
    lea rdi, [brctx]
    lea rsi, [stream]
    mov edx, 16
    call bitreader_init
    lea rdi, [brctx]
    lea rsi, [ptable]
    lea rdx, [record]
    call brotli_command_length
    test eax, eax
    jnz fail2
    cmp dword [record+BROTLI_CMD_INSERT], 13
    jne fail2
    cmp dword [record+BROTLI_CMD_COPY], 3
    jne fail2
    cmp dword [record+BROTLI_CMD_IMPLICIT], 0
    jne fail2

    ; Symbol 0 is the implicit-distance cell: insert 0, copy 2.
    lea rdi, [lengths]
    xor eax, eax
    mov ecx, 704
    rep stosb
    mov byte [lengths], 1
    lea rdi, [lengths]
    mov esi, 704
    lea rdx, [ptable]
    lea rcx, [symbols]
    mov r8d, 15
    call brotli_prefix_build
    test eax, eax
    jnz fail3
    lea rdi, [brctx]
    lea rsi, [stream]
    mov edx, 16
    call bitreader_init
    lea rdi, [brctx]
    lea rsi, [ptable]
    lea rdx, [record]
    call brotli_command_length
    test eax, eax
    jnz fail3
    cmp dword [record+BROTLI_CMD_INSERT], 0
    jne fail3
    cmp dword [record+BROTLI_CMD_COPY], 2
    jne fail3
    cmp dword [record+BROTLI_CMD_IMPLICIT], 1
    jne fail3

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
stream: rb 16
lengths: rb 704
ptable: rb BPT_SIZE
symbols: rd 704
record: rb BROTLI_CMD_SIZE
