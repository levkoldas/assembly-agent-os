; Emit one Zstandard frame to stdout for external decoder validation.
; Input: a repeated 32-byte phrase, 1000 bytes.
format ELF64
use64
include '../lib/compression/zstd_encode.inc'
extrn zstd_compress

section '.text' executable
public _start
_start:
    cld
    lea rdi, [src]
    xor ecx, ecx
.fill:
    cmp ecx, 1000
    jae .filled
    mov eax, ecx
    and eax, 31
    mov al, [phrase + rax]
    mov [rdi + rcx], al
    inc ecx
    jmp .fill
.filled:
    lea rdi, [src]
    mov esi, 1000
    lea rdx, [comp]
    mov ecx, 8192
    lea r8, [out_len]
    lea r9, [work]
    call zstd_compress
    test eax, eax
    jnz .fail
    mov eax, 1
    mov edi, 1
    lea rsi, [comp]
    mov edx, [out_len]
    syscall
    mov eax, 60
    xor edi, edi
    syscall
.fail:
    mov [status], eax
    mov eax, 1
    mov edi, 2
    lea rsi, [status]
    mov edx, 4
    syscall
    mov eax, 60
    mov edi, 1
    syscall

section '.rodata'
phrase: db 'assembly operating system design abcdefghijklm', 0
section '.bss' writeable align 16
out_len: rq 1
status:  rd 1
src:     rb 1024
comp:    rb 8192
align 16
work:    rb ZSTD_CWORK_SIZE
