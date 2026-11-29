; Independent dynamic-Huffman DEFLATE encoder round-trip tests.
format ELF64
use64
include '../lib/compression/deflate.inc'
extrn deflate_encode_dynamic
extrn deflate_decode

section '.text' executable
public _start
_start:
    cld
    lea rdi, [src_a]
    mov ecx, 1000
    mov eax, 0x12345678
.fill_a:
    mov edx, eax
    shl edx, 13
    xor eax, edx
    mov edx, eax
    shr edx, 7
    xor eax, edx
    mov [rdi], al
    inc rdi
    dec ecx
    jnz .fill_a
    lea rdi, [src_b]
    mov ecx, 1200
    mov eax, 0x89ABCDEF
.fill_b:
    mov edx, eax
    and edx, 31
    add edx, 'A'
    mov [rdi], dl
    inc rdi
    dec ecx
    jnz .fill_b

    lea rdi, [src_a]
    mov esi, 1000
    lea rdx, [comp_a]
    mov ecx, 8192
    lea r8, [clen_a]
    lea r9, [work_a]
    call deflate_encode_dynamic
    test eax, eax
    jnz fail1
    mov al, [comp_a]
    and eax, 7
    cmp eax, 5                        ; BFINAL=1, BTYPE=10
    jne fail2

    lea rdi, [src_b]
    mov esi, 1200
    lea rdx, [comp_b]
    mov ecx, 8192
    lea r8, [clen_b]
    lea r9, [work_b]
    call deflate_encode_dynamic
    test eax, eax
    jnz fail1
    mov al, [comp_b]
    and eax, 7
    cmp eax, 5
    jne fail2

    ; Empty input still emits an end-of-block-only dynamic block.
    lea rdi, [src_a]
    xor esi, esi
    lea rdx, [comp_c]
    mov ecx, 8192
    lea r8, [clen_c]
    lea r9, [work_a]
    call deflate_encode_dynamic
    test eax, eax
    jnz fail1
    mov al, [comp_c]
    and eax, 7
    cmp eax, 5
    jne fail2

    ; Decode and compare both payloads.
    lea rdi, [comp_a]
    mov rsi, [clen_a]
    lea rdx, [out_a]
    mov ecx, 4096
    lea r8, [olen]
    lea r9, [inflate_work]
    call deflate_decode
    test eax, eax
    jnz fail3
    cmp qword [olen], 1000
    jne fail3
    lea rsi, [src_a]
    lea rdi, [out_a]
    mov ecx, 1000
    repe cmpsb
    jne fail3
    lea rdi, [comp_b]
    mov rsi, [clen_b]
    lea rdx, [out_b]
    mov ecx, 4096
    lea r8, [olen]
    lea r9, [inflate_work]
    call deflate_decode
    test eax, eax
    jnz fail3
    cmp qword [olen], 1200
    jne fail3
    lea rsi, [src_b]
    lea rdi, [out_b]
    mov ecx, 1200
    repe cmpsb
    jne fail3
    lea rdi, [comp_c]
    mov rsi, [clen_c]
    lea rdx, [out_a]
    mov ecx, 4096
    lea r8, [olen]
    lea r9, [inflate_work]
    call deflate_decode
    test eax, eax
    jnz fail3
    cmp qword [olen], 0
    jne fail3

    ; Null workspace is rejected before output length changes.
    mov qword [clen_c], 0x12345678
    lea rdi, [src_a]
    mov esi, 1000
    lea rdx, [comp_c]
    mov ecx, 8192
    lea r8, [clen_c]
    xor r9d, r9d
    call deflate_encode_dynamic
    cmp eax, 1
    jne fail4
    cmp qword [clen_c], 0x12345678
    jne fail4

    xor edi, edi
    mov eax, 60
    syscall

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

section '.bss' writeable align 64
src_a: rb 2048
src_b: rb 2048
comp_a: rb 8192
comp_b: rb 8192
comp_c: rb 8192
out_a: rb 4096
out_b: rb 4096
work_a: rb DEFLATE_DYNAMIC_WORKSPACE
work_b: rb DEFLATE_DYNAMIC_WORKSPACE
clen_a: rq 1
clen_b: rq 1
clen_c: rq 1
olen: rq 1
inflate_work: rb DEFLATE_DECODE_WORKSPACE
