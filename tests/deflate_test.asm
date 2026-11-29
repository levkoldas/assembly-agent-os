; Independent caller-workspace DEFLATE re-entrancy test.
format ELF64
use64
include '../lib/compression/deflate.inc'
extrn deflate_encode
extrn deflate_decode

section '.text' executable
public _start
_start:
    cld
    ; two deterministic inputs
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
    ; interleave encodings through independent workspaces
    lea rdi, [src_a]
    mov esi, 1000
    lea rdx, [comp_a]
    mov ecx, 4096
    lea r8, [clen_a]
    lea r9, [work_a]
    call deflate_encode
    test eax, eax
    jnz fail1
    mov al, [comp_a]
    and eax, 7
    cmp eax, 5
    jne fail4
    lea rdi, [src_b]
    mov esi, 1200
    lea rdx, [comp_b]
    mov ecx, 4096
    lea r8, [clen_b]
    lea r9, [work_b]
    call deflate_encode
    test eax, eax
    jnz fail1
    lea rdi, [src_a]
    mov esi, 1000
    lea rdx, [comp_c]
    mov ecx, 4096
    lea r8, [clen_c]
    lea r9, [work_a]
    call deflate_encode
    test eax, eax
    jnz fail1
    ; decode all three
    lea rdi, [comp_a]
    mov rsi, [clen_a]
    lea rdx, [out_a]
    mov ecx, 4096
    lea r8, [olen]
    lea r9, [inflate_work]
    call deflate_decode
    test eax, eax
    jnz fail2
    cmp qword [olen], 1000
    jne fail2
    lea rsi, [out_a]
    lea rdi, [src_a]
    mov ecx, 1000
    repe cmpsb
    jne fail2
    lea rdi, [comp_b]
    mov rsi, [clen_b]
    lea rdx, [out_b]
    mov ecx, 4096
    lea r8, [olen]
    lea r9, [inflate_work]
    call deflate_decode
    test eax, eax
    jnz fail2
    cmp qword [olen], 1200
    jne fail2
    lea rsi, [out_b]
    lea rdi, [src_b]
    mov ecx, 1200
    repe cmpsb
    jne fail2
    lea rdi, [comp_c]
    mov rsi, [clen_c]
    lea rdx, [out_c]
    mov ecx, 4096
    lea r8, [olen]
    lea r9, [inflate_work]
    call deflate_decode
    test eax, eax
    jnz fail2
    cmp qword [olen], 1000
    jne fail2
    lea rsi, [out_c]
    lea rdi, [src_a]
    mov ecx, 1000
    repe cmpsb
    jne fail2
    ; null workspace is rejected before output
    mov qword [clen_c], 0x12345678
    lea rdi, [src_a]
    mov esi, 1000
    lea rdx, [comp_c]
    mov ecx, 4096
    lea r8, [clen_c]
    xor r9d, r9d
    call deflate_encode
    cmp eax, 1
    jne fail3
    cmp qword [clen_c], 0x12345678
    jne fail3
    ; null decoder workspace is rejected before output
    mov qword [olen], 0x12345678
    lea rdi, [comp_a]
    mov rsi, [clen_a]
    lea rdx, [out_a]
    mov ecx, 4096
    lea r8, [olen]
    xor r9d, r9d
    call deflate_decode
    cmp eax, 1
    jne fail3
    cmp qword [olen], 0x12345678
    jne fail3
    xor eax, eax
    jmp report
fail1: mov eax, 1
    jmp report
fail2: mov eax, 2
    jmp report
fail3: mov eax, 3
    jmp report
fail4: mov eax, 4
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

section '.bss' writeable align 64
src_a: rb 2048
src_b: rb 2048
comp_a: rb 4096
comp_b: rb 4096
comp_c: rb 4096
out_a: rb 4096
out_b: rb 4096
out_c: rb 4096
work_a: rb DEFLATE_ENCODE_WORKSPACE
work_b: rb DEFLATE_ENCODE_WORKSPACE
clen_a: rq 1
clen_b: rq 1
clen_c: rq 1
olen: rq 1
result: rd 1
inflate_work: rb DEFLATE_DECODE_WORKSPACE
