; Round-trip tests for the native Zstandard encoder and decoder.
; The encoder's output is also checked with the external zstd CLI during
; release verification; these assertions use the independent decoder stage.
format ELF64
use64
include '../lib/compression/zstd_encode.inc'
extrn zstd_compress
extrn zstd_decompress

section '.text' executable
public _start
_start:
    cld
    lea rax, [zstd_compress]
    call empty_exact_capacity
    mov dword [case_idx], 0
.case_loop:
    mov eax, [case_idx]
    cmp eax, CASE_COUNT
    jae .all_done
    mov ebx, [case_table + rax*4]
    mov [cur_len], ebx
    ; fill according to case
    lea rdi, [src]
    xor ecx, ecx
.fill:
    cmp ecx, ebx
    jae .filled
    mov eax, [case_idx]
    cmp eax, 0
    je .fill_ramp
    cmp eax, 1
    je .fill_phrase
    cmp eax, 2
    je .fill_zero
    cmp eax, 3
    je .fill_a
    ; pseudo-random
    mov eax, ecx
    imul eax, eax, 1103515245
    add eax, 12345
    shr eax, 16
    mov [rdi + rcx], al
    jmp .fill_next
.fill_ramp:
    mov [rdi + rcx], cl
    jmp .fill_next
.fill_phrase:
    mov eax, ecx
    and eax, 31
    mov al, [phrase + rax]
    mov [rdi + rcx], al
    jmp .fill_next
.fill_zero:
    mov byte [rdi + rcx], 0
    jmp .fill_next
.fill_a:
    mov byte [rdi + rcx], 'a'
.fill_next:
    inc ecx
    jmp .fill
.filled:
    ; zero the decoder context (Huffman validity belongs to one frame)
    lea rdi, [ctx]
    xor eax, eax
    mov ecx, ZSTD_CTX_SIZE / 8
    rep stosq
    ; compress
    lea rdi, [src]
    mov esi, ebx
    lea rdx, [comp]
    mov ecx, COMP_CAP
    lea r8, [out_len]
    lea r9, [work]
    call zstd_compress
    test eax, eax
    jnz fail1
    ; decompress
    lea rdi, [comp]
    mov esi, [out_len]
    lea rdx, [dstbuf]
    mov ecx, BIG
    lea r8, [dec_len]
    lea r9, [ctx]
    call zstd_decompress
    test eax, eax
    jnz fail2
    mov eax, [cur_len]
    cmp qword [dec_len], rax
    jne fail3
    lea rsi, [src]
    lea rdi, [dstbuf]
    mov ecx, eax
    repe cmpsb
    jne fail4
    inc dword [case_idx]
    jmp .case_loop
.all_done:
    xor eax, eax
    jmp report

; The encoder must fit the complete empty frame into nine bytes.
empty_exact_capacity:
    xor edi, edi
    xor esi, esi
    lea rdx, [comp]
    mov ecx, 9
    lea r8, [out_len]
    lea r9, [work]
    mov byte [comp + 9], 0xa5
    call rax
    test eax, eax
    jnz fail5
    cmp qword [out_len], 9
    jne fail5
    cmp byte [comp + 9], 0xa5
    jne fail5
    ret

fail1: mov eax, 1
    jmp report
fail2: mov eax, 2
    jmp report
fail3: mov eax, 3
    jmp report
fail4: mov eax, 4
    jmp report
fail5: mov eax, 5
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

section '.rodata' align 16
phrase: db 'assembly operating system design 0123456789 ', 0
align 16
case_table: dd 0, 1, 2, 3, 4, 7, 15, 16, 31, 32, 100, 255, 256, 1023, 1024, 4096, 65536
CASE_COUNT = ($ - case_table) / 4

section '.bss' writeable align 16
BIG = 70000
COMP_CAP = BIG + 4096
result:  rd 1
out_len: rq 1
dec_len: rq 1
cur_len: rd 1
case_idx: rd 1
ctx:     rb ZSTD_CTX_SIZE
align 16
work:    rb ZSTD_CWORK_SIZE
src:     rb BIG
dstbuf:  rb BIG
comp:    rb COMP_CAP
