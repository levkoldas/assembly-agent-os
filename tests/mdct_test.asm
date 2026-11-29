; Independent MDCT/IMDCT TDAC reconstruction tests.

format ELF64
use64

include '../lib/numeric/mdct_f32.inc'
extrn mdct_init
extrn mdct_f32
extrn imdct_f32

N = 16
L = N * 2
SIG = N * 3
TOLERANCE = 0x3a83126f          ; 1e-3

section '.text' executable
public _start
_start:
    cld

    ; Deterministic bounded signal.
    xor ebx, ebx
.fill:
    cmp ebx, SIG
    jae .init
    imul eax, ebx, 37
    xor edx, edx
    mov ecx, 101
    div ecx
    sub edx, 50
    cvtsi2ss xmm0, edx
    mulss xmm0, [scale]
    movss [signal + rbx*4], xmm0
    inc ebx
    jmp .fill
.init:
    lea rdi, [ctx]
    mov esi, N
    lea rdx, [mdct_table]
    mov ecx, L * N
    call mdct_init
    test eax, eax
    jnz fail1

    ; Block 0: signal[0..L-1].
    lea rsi, [signal]
    lea rdi, [block]
    lea rdx, [mdct_window]
    mov ecx, L
    call window_mul
    lea rdi, [ctx]
    lea rsi, [block]
    lea rdx, [coeff0]
    call mdct_f32
    test eax, eax
    jnz fail2
    lea rdi, [ctx]
    lea rsi, [coeff0]
    lea rdx, [rec0]
    call imdct_f32
    test eax, eax
    jnz fail2
    lea rdi, [rec0]
    lea rsi, [rec0]
    lea rdx, [mdct_window]
    mov ecx, L
    call window_mul

    ; Block 1: signal[N..N+L-1].
    lea rsi, [signal + N*4]
    lea rdi, [block]
    lea rdx, [mdct_window]
    mov ecx, L
    call window_mul
    lea rdi, [ctx]
    lea rsi, [block]
    lea rdx, [coeff1]
    call mdct_f32
    test eax, eax
    jnz fail3
    lea rdi, [ctx]
    lea rsi, [coeff1]
    lea rdx, [rec1]
    call imdct_f32
    test eax, eax
    jnz fail3
    lea rdi, [rec1]
    lea rsi, [rec1]
    lea rdx, [mdct_window]
    mov ecx, L
    call window_mul

    ; Overlap-add into the output span.
    xor ebx, ebx
.add0:
    cmp ebx, L
    jae .add1_start
    movss xmm0, [rec0 + rbx*4]
    movss [overlap + rbx*4], xmm0
    inc ebx
    jmp .add0
.add1_start:
    xor ebx, ebx
.add1:
    cmp ebx, L
    jae .compare
    movss xmm0, [rec1 + rbx*4]
    addss xmm0, [overlap + N*4 + rbx*4]
    movss [overlap + N*4 + rbx*4], xmm0
    inc ebx
    jmp .add1

    ; Interior [N, L) must reconstruct exactly.
.compare:
    mov ebx, N
    movss xmm3, [tol]
.compare_loop:
    cmp ebx, L
    jae .zero
    movss xmm0, [overlap + rbx*4]
    subss xmm0, [signal + rbx*4]
    andps xmm0, [abs_mask]
    comiss xmm0, xmm3
    ja fail4
    inc ebx
    jmp .compare_loop

    ; A zero block produces zero coefficients and zero inverse output.
.zero:
    lea rdi, [zero_block]
    mov ecx, L
    xor eax, eax
    rep stosd
    lea rdi, [ctx]
    lea rsi, [zero_block]
    lea rdx, [coeff0]
    call mdct_f32
    test eax, eax
    jnz fail5
    xor ebx, ebx
.zero_c:
    cmp ebx, N
    jae .zero_inverse
    cmp dword [coeff0 + rbx*4], 0
    jne fail5
    inc ebx
    jmp .zero_c
.zero_inverse:
    lea rdi, [ctx]
    lea rsi, [coeff0]
    lea rdx, [rec0]
    call imdct_f32
    test eax, eax
    jnz fail5
    xor ebx, ebx
.zero_o:
    cmp ebx, L
    jae .invalid
    cmp dword [rec0 + rbx*4], 0
    jne fail5
    inc ebx
    jmp .zero_o

    ; Argument validation.
.invalid:
    lea rdi, [ctx]
    mov esi, 3
    lea rdx, [mdct_table]
    mov ecx, L * N
    call mdct_init
    cmp eax, MDCT_EINVAL
    jne fail6
    lea rdi, [ctx]
    mov esi, N
    lea rdx, [mdct_table]
    mov ecx, L * N - 1
    call mdct_init
    cmp eax, MDCT_EINVAL
    jne fail6
    lea rdi, [ctx]
    mov esi, N
    xor edx, edx
    mov ecx, L * N
    call mdct_init
    cmp eax, MDCT_EINVAL
    jne fail6

    xor edi, edi
    mov eax, 60
    syscall

; rdi=dst, rsi=src, rdx=window, ecx=count.  dst may equal src.
window_mul:
    xor eax, eax
.loop:
    cmp eax, ecx
    jae .done
    movss xmm0, [rsi + rax*4]
    mulss xmm0, [rdx + rax*4]
    movss [rdi + rax*4], xmm0
    inc eax
    jmp .loop
.done:
    ret

fail1:  mov eax, 1
        jmp exit
fail2:  mov eax, 2
        jmp exit
fail3:  mov eax, 3
        jmp exit
fail4:  mov eax, 4
        jmp exit
fail5:  mov eax, 5
        jmp exit
fail6:  mov eax, 6
        jmp exit
exit:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
abs_mask: dd 0x7fffffff, 0x7fffffff, 0x7fffffff, 0x7fffffff
scale: dd 0x3c23d70a
tol: dd TOLERANCE
include 'mdct_table16.inc'

section '.data' writeable
ctx: rb MDCT_SIZE

section '.bss' writeable align 16
signal: rb SIG*4
block: rb L*4
coeff0: rb N*4
coeff1: rb N*4
rec0: rb L*4
rec1: rb L*4
overlap: rb SIG*4
zero_block: rb L*4
