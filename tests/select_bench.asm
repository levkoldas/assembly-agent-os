; Host benchmark for exact kth selection (median-of-medians).

format ELF64
use64

include '../lib/sequence/select_u64.inc'
include '../lib/sequence/sort_u64.inc'
extrn select_u64
extrn stable_merge_sort_u64

N = 262144
K = N / 2
ITERS = 8
WORKSPACE_SIZE = 65536 * 8

section '.text' executable
public _start
_start:
    cld
    xor ebx, ebx
.fill:
    cmp ebx, N
    jae .fill_done
    mov rax, rbx
    mov rcx, 0x9E3779B1
    imul rax, rcx
    mov rdx, rbx
    shr rdx, 3
    xor rax, rdx
    mov [values + rbx*8], rax
    mov [sorted + rbx*8], rax
    inc ebx
    jmp .fill
.fill_done:
    lea rdi, [sorted]
    mov rsi, N
    lea rdx, [scratch]
    call stable_merge_sort_u64
    test eax, eax
    jnz fail
    mov rax, [sorted + K*8]
    mov [expected], rax

    call run_select
    test eax, eax
    jnz fail

    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r14, rax
    mov r15d, ITERS
.timed:
    call run_select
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

run_select:
    lea rdi, [values]
    mov rsi, N
    mov rdx, K
    lea rcx, [selected]
    lea r8, [work]
    mov r9d, WORKSPACE_SIZE
    call select_u64
    test eax, eax
    jnz .bad
    mov rax, [selected]
    cmp rax, [expected]
    jne .bad
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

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
values: rb N*8
sorted: rb N*8
scratch: rb N*8
work: rb WORKSPACE_SIZE
selected: rq 1
expected: rq 1
hexbuf: rb 32
