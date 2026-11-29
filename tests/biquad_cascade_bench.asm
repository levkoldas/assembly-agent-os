; Host benchmark for the cascaded Direct Form II transposed biquads.

format ELF64
use64

include '../lib/numeric/biquad_cascade_f32.inc'
extrn biquad_cascade_init
extrn biquad_cascade_f32

FRAMES = 262144
CHANNELS = 2
SECTIONS = 4
ITERS = 8

section '.text' executable
public _start
_start:
    cld
    ; Fill interleaved input with a deterministic ramp-like signal.
    mov ebx, FRAMES * CHANNELS
    xor ecx, ecx
.fill:
    cmp ecx, ebx
    jae .filled
    mov eax, ecx
    imul eax, 37
    xor edx, edx
    mov esi, 1000
    div esi
    cvtsi2ss xmm0, edx
    mulss xmm0, [milli]
    subss xmm0, [half]
    movss [input + rcx*4], xmm0
    inc ecx
    jmp .fill
.filled:
    lea rdi, [ctx]
    lea rsi, [sections]
    mov edx, SECTIONS
    mov ecx, CHANNELS
    lea r8, [state]
    call biquad_cascade_init
    test eax, eax
    jnz fail

    call run
    test eax, eax
    jnz fail

    lfence
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov r12, rax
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
    sub rax, r12
    xor edx, edx
    mov ecx, ITERS
    div rcx
    mov rdi, rax
    call print_u64
    xor edi, edi
    mov eax, 60
    syscall

run:
    lea rdi, [ctx]
    lea rsi, [input]
    lea rdx, [output]
    mov ecx, FRAMES
    call biquad_cascade_f32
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
milli:  dd 0.001
half:   dd 0.5
hexdigits: db '0123456789abcdef'
sections:
    dd 0.2, 0.1, 0.05, -0.5, 0.1
    dd 0.5, -0.1, 0.0, 0.1, 0.05
    dd 1.0, 0.0, 0.0, -0.2, 0.01
    dd 0.3, 0.05, 0.02, -0.1, 0.02

section '.bss' writeable align 16
ctx: rb BQC_SIZE
state: rb SECTIONS*CHANNELS*2*4
input: rb FRAMES*CHANNELS*4
output: rb FRAMES*CHANNELS*4
hexbuf: rb 32
