; Independent Brotli context-map tests.
format ELF64
use64
include '../lib/compression/brotli_context_map.inc'
include '../lib/base/bitstream_u8.inc'
extrn brotli_context_map_read
extrn bitreader_init
extrn bitwriter_init
extrn bitwriter_write

section '.text' executable
public _start
_start:
    cld
    ; ntrees=1, size=4, RLEMAX=0, one-symbol prefix code.
    lea rdi, [bwctx]
    lea rsi, [stream]
    mov edx, 64
    call bitwriter_init
    xor eax, eax
    mov ecx, 1
    call put                       ; RLEMAX=0
    mov eax, 1
    mov ecx, 2
    call put                       ; simple code
    xor eax, eax
    mov ecx, 2
    call put                       ; NSYM=1
    xor eax, eax
    mov ecx, 1
    call put                       ; IMTF=0
    lea rdi, [brctx]
    lea rsi, [stream]
    mov edx, 64
    call bitreader_init
    lea rdi, [brctx]
    mov esi, 4
    mov edx, 1
    lea rcx, [map]
    lea r8, [work]
    call brotli_context_map_read
    test eax, eax
    jnz fail1
    cmp dword [map], 0
    jne fail1
    cmp dword [map+4], 0
    jne fail1

    ; ntrees=2, RLEMAX=1, three-symbol prefix, values [0,1,1], IMTF=1.
    lea rdi, [bwctx]
    lea rsi, [stream]
    mov edx, 64
    call bitwriter_init
    mov eax, 1
    mov ecx, 1
    call put                       ; RLEMAX nonzero
    xor eax, eax
    mov ecx, 4
    call put                       ; value 0 -> RLEMAX 1
    mov eax, 1
    mov ecx, 2
    call put                       ; simple prefix code
    mov eax, 2
    mov ecx, 2
    call put                       ; NSYM-1 = 2
    xor eax, eax
    mov ecx, 2
    call put                       ; symbol 0
    mov eax, 1
    mov ecx, 2
    call put                       ; symbol 1
    mov eax, 2
    mov ecx, 2
    call put                       ; symbol 2
    ; map: zero, value 1, value 1
    xor eax, eax
    mov ecx, 1
    call put                       ; symbol 0 code
    mov eax, 3
    mov ecx, 2
    call put                       ; symbol 2 code 11
    mov eax, 3
    mov ecx, 2
    call put                       ; symbol 2 code 11
    mov eax, 1
    mov ecx, 1
    call put                       ; IMTF=1
    lea rdi, [brctx]
    lea rsi, [stream]
    mov edx, 64
    call bitreader_init
    lea rdi, [brctx]
    mov esi, 3
    mov edx, 2
    lea rcx, [map]
    lea r8, [work]
    call brotli_context_map_read
    test eax, eax
    jnz fail2
    cmp byte [map], 0
    jne fail2
    cmp byte [map+1], 1
    jne fail2
    cmp byte [map+2], 0
    jne fail2

    ; ntrees=2 but only value 0 occurs: the used-value check rejects it.
    lea rdi, [bwctx]
    lea rsi, [stream]
    mov edx, 64
    call bitwriter_init
    xor eax, eax
    mov ecx, 1
    call put                       ; RLEMAX=0
    mov eax, 1
    mov ecx, 2
    call put                       ; simple code
    mov eax, 1
    mov ecx, 2
    call put                       ; NSYM=2
    xor eax, eax
    mov ecx, 1
    call put                       ; symbol 0
    mov eax, 1
    mov ecx, 1
    call put                       ; symbol 1
    xor eax, eax
    mov ecx, 1
    call put                       ; map value 0
    xor eax, eax
    mov ecx, 1
    call put                       ; map value 0
    xor eax, eax
    mov ecx, 1
    call put                       ; IMTF=0
    lea rdi, [brctx]
    lea rsi, [stream]
    mov edx, 64
    call bitreader_init
    lea rdi, [brctx]
    mov esi, 2
    mov edx, 2
    lea rcx, [map]
    lea r8, [work]
    call brotli_context_map_read
    cmp eax, 1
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
stream: rb 64
map: rb 256
work: rb BROTLI_CM_WORK
