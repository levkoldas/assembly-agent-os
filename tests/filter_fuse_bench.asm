; Host benchmark for the immutable binary-fuse filter.

format ELF64
use64

include '../lib/containers/filter_fuse8.inc'
extrn fuse8_init
extrn fuse8_test

N = 262144
WORKSPACE_SIZE = 8 * 1024 * 1024

section '.text' executable
public _start
_start:
    cld
    xor ebx, ebx
.fill:
    cmp ebx, N
    jae .built
    mov rax, rbx
    mov rcx, 0x9E3779B97F4A7C15
    imul rax, rcx
    mov rcx, 0x123456789ABCDEF
    add rax, rcx
    mov [keys + rbx*8], rax
    inc ebx
    jmp .fill
.built:
    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r12, rax
    lea rdi, [ctx]
    lea rsi, [keys]
    mov edx, N
    mov rcx, 0x5EED
    lea r8, [work]
    mov r9d, WORKSPACE_SIZE
    call fuse8_init
    test eax, eax
    jnz fail
    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, r12
    mov r13, rax

    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r12, rax
    ; Every inserted key must be found.
    xor ebx, ebx
.present:
    cmp ebx, N
    jae .present_done
    lea rdi, [ctx]
    mov rsi, [keys + rbx*8]
    call fuse8_test
    test eax, eax
    jz fail
    inc ebx
    jmp .present
.present_done:
    ; Absent probes exercise the false-positive path.
    mov rax, 0xDEADBEEF00000000
    mov [probe], rax
    xor ebx, ebx
.absent:
    cmp ebx, N
    jae .absent_done
    lea rdi, [ctx]
    mov rsi, [probe]
    add qword [probe], 2
    call fuse8_test
    inc ebx
    jmp .absent
.absent_done:
    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, r12

    mov rdi, r13
    push rax
    call print_u64
    pop rdi
    call print_u64
    xor edi, edi
    mov eax, 60
    syscall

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
ctx: rb FUSE8_SIZE
keys: rb N*8
probe: rq 1
work: rb WORKSPACE_SIZE
hexbuf: rb 32
