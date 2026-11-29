; Independent Brotli stored-encoder tests.
format ELF64
use64
include '../lib/compression/brotli_store_encode.inc'
include '../lib/compression/brotli_decode.inc'
extrn brotli_encode_store
extrn brotli_decode

section '.text' executable
public _start
_start:
    cld
    ; Empty stream is a single WBITS16 + last-empty byte.
    lea rdi, [empty_src]
    xor esi, esi
    lea rdx, [encbuf]
    mov ecx, 200000
    lea r8, [enclen]
    call brotli_encode_store
    test eax, eax
    jnz fail1
    cmp qword [enclen], 1
    jne fail1
    cmp byte [encbuf], 0x06
    jne fail1

    ; Small input round trip.
    lea rdi, [small_src]
    mov esi, small_src_end - small_src
    lea rdx, [encbuf]
    mov ecx, 200000
    lea r8, [enclen]
    call brotli_encode_store
    test eax, eax
    jnz fail2
    lea rdi, [encbuf]
    mov rsi, [enclen]
    lea rdx, [decbuf]
    mov ecx, 200000
    lea r8, [declen]
    lea r9, [workspace]
    call brotli_decode
    test eax, eax
    jnz fail2
    cmp qword [declen], small_src_end - small_src
    jne fail2
    lea rdi, [decbuf]
    lea rsi, [small_src]
    mov rcx, small_src_end - small_src
    repe cmpsb
    jne fail2

    ; Large input crosses the 65,536-byte meta-block boundary.
    lea rdi, [large_src]
    mov ecx, 70000
    xor eax, eax
.fill:
    mov [rdi], al
    inc al
    inc rdi
    dec ecx
    jnz .fill
    lea rdi, [large_src]
    mov esi, 70000
    lea rdx, [encbuf]
    mov ecx, 200000
    lea r8, [enclen]
    call brotli_encode_store
    test eax, eax
    jnz fail3
    lea rdi, [encbuf]
    mov rsi, [enclen]
    lea rdx, [decbuf]
    mov ecx, 200000
    lea r8, [declen]
    lea r9, [workspace]
    call brotli_decode
    test eax, eax
    jnz fail3
    cmp qword [declen], 70000
    jne fail3
    lea rdi, [decbuf]
    lea rsi, [large_src]
    mov rcx, 70000
    repe cmpsb
    jne fail3

    ; Capacity failure must not claim success.
    lea rdi, [small_src]
    mov esi, small_src_end - small_src
    lea rdx, [encbuf]
    xor ecx, ecx
    lea r8, [enclen]
    call brotli_encode_store
    cmp eax, 1
    jne fail4

    xor edi, edi
    mov eax, 60
    syscall

fail1:
    mov edi, 1
    jmp report
fail2:
    mov edi, 2
    jmp report
fail3:
    mov edi, 3
    jmp report
fail4:
    mov edi, 4
report:
    mov eax, 60
    syscall

section '.rodata'
small_src: db 'hello hello hello this is a stored Brotli stream test. '
small_src_end:
empty_src: db 0

section '.bss' writeable align 16
encbuf: rb 200000
decbuf: rb 200000
enclen: rq 1
declen: rq 1
large_src: rb 70000
align 16
workspace: rb BROTLI_DECODE_WORKSPACE
