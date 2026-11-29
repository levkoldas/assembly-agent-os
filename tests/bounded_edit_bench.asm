; Host benchmark for bounded edit distance (banded path).
; 8192-byte inputs with 32 substitutions and a bound of 64.

format ELF64
use64

include '../lib/text/bounded_edit_u8.inc'
extrn bounded_edit_u8

SIZE = 8192
STEP = 256
EDITS = SIZE / STEP
MAXD = 64
ITERS = 8

section '.text' executable
public _start
_start:
    cld
    xor ebx, ebx
.fill:
    cmp ebx, SIZE
    jae .fill_done
    mov eax, ebx
    imul eax, 37
    mov ecx, ebx
    mov edx, 0
    mov esi, 11
    div esi
    add eax, edx
    mov [doc_a + rbx], al
    mov [doc_b + rbx], al
    mov eax, ebx
    xor edx, edx
    mov ecx, STEP
    div ecx
    test edx, edx
    jnz .next
    mov al, [doc_b + rbx]
    xor al, 0xFF
    mov [doc_b + rbx], al
.next:
    inc ebx
    jmp .fill
.fill_done:

    call run
    test eax, eax
    jnz fail

    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r14, rax
    mov r15d, ITERS
.timed:
    call run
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

; Returns 0 when the exact distance is EDITS.
run:
    lea rax, [doc_a]
    mov [ctx + BEDIT_A], rax
    mov qword [ctx + BEDIT_ALEN], SIZE
    lea rax, [doc_b]
    mov [ctx + BEDIT_B], rax
    mov qword [ctx + BEDIT_BLEN], SIZE
    mov qword [ctx + BEDIT_MAXDIST], MAXD
    lea rax, [workspace]
    mov [ctx + BEDIT_WORK], rax
    mov qword [ctx + BEDIT_WORKCAP], WORKSPACE_SIZE
    lea rdi, [ctx]
    call bounded_edit_u8
    test eax, eax
    jnz .bad
    cmp qword [ctx + BEDIT_RESULT], EDITS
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
ctx: rb BEDIT_SIZE
WORKSPACE_SIZE = 4096
workspace: rb WORKSPACE_SIZE
hexbuf: rb 32
doc_a: rb SIZE
doc_b: rb SIZE
