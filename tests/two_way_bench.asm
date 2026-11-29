; Host benchmark for Crochemore-Perrin two-way byte search.
; Searches a 1 MiB pseudo-random text for a 512-byte absent pattern and
; reports cycles per iteration.

format ELF64
use64

include '../lib/text/two_way_u8.inc'
extrn two_way_u8

TEXT_SIZE = 1048576
PAT_SIZE = 512
ITERS = 16

section '.text' executable
public _start
_start:
    cld
    ; Text bytes stay below 0x80.
    xor ebx, ebx
.fill_text:
    cmp ebx, TEXT_SIZE
    jae .fill_pat
    mov eax, ebx
    imul eax, 13
    mov ecx, ebx
    mov edx, 0
    mov esi, 17
    div esi
    add eax, edx
    and eax, 0x7F
    mov [text + rbx], al
    inc ebx
    jmp .fill_text

    ; The pattern is 0xFF, which the text never contains.
.fill_pat:
    xor ebx, ebx
    mov al, 0xFF
.pat_loop:
    cmp ebx, PAT_SIZE
    jae .run
    mov [pattern + rbx], al
    inc ebx
    jmp .pat_loop

.run:
    call run_search
    test eax, eax
    jnz fail

    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r14, rax
    mov r15d, ITERS
.timed:
    call run_search
    test eax, eax
    jnz fail
    dec r15d
    jnz .timed
    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, r14
    xor edx, edx
    mov ecx, ITERS
    div rcx
    mov rdi, rax
    call print_u64
    xor edi, edi
    mov eax, 60
    syscall

; Returns 0 when the search completes with no match.
run_search:
    lea rax, [text]
    mov [ctx + TW_TEXT], rax
    mov qword [ctx + TW_TLEN], TEXT_SIZE
    lea rax, [pattern]
    mov [ctx + TW_PATTERN], rax
    mov qword [ctx + TW_PLEN], PAT_SIZE
    lea rax, [offsets]
    mov [ctx + TW_OFFSETS], rax
    mov qword [ctx + TW_CAP], 16
    lea rdi, [ctx]
    call two_way_u8
    test eax, eax
    jnz .bad
    cmp qword [ctx + TW_COUNT], 0
    jne .bad
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; Write rdi as lowercase hexadecimal followed by a newline.
print_u64:
    push rbx
    lea rbx, [hexbuf]
    mov rcx, 16
    mov rax, rdi
.digit:
    rol rax, 4
    mov rdx, rax
    and edx, 15
    mov dl, [hexdigits + rdx]
    mov [rbx], dl
    inc rbx
    dec rcx
    jnz .digit
    mov byte [rbx], 10
    inc rbx
    mov eax, 1
    mov edi, 1
    lea rsi, [hexbuf]
    mov rdx, rbx
    sub rdx, rsi
    syscall
    pop rbx
    ret

fail:
    mov edi, 1
    mov eax, 60
    syscall

section '.rodata'
hexdigits: db '0123456789abcdef'

section '.bss' writeable align 16
ctx: rb TW_SIZE
hexbuf: rb 32
offsets: rb 16*8
pattern: rb PAT_SIZE
text: rb TEXT_SIZE
