; Independent STFT analysis/synthesis reconstruction tests.

format ELF64
use64

include '../lib/numeric/stft_f32.inc'
extrn stft_init
extrn stft_analyze_f32
extrn stft_synthesize_f32
extrn stft_magnitude_f32

N = 64
HOP = 16
FRAMES = 256
OUT_FRAMES = 13
BINS = N/2 + 1
SPEC_WORDS = OUT_FRAMES * BINS * 2

section '.text' executable
public _start
_start:
    cld

    xor ebx, ebx
.gen:
    imul eax, ebx, 37
    xor edx, edx
    mov ecx, 97
    div ecx
    cvtsi2ss xmm0, edx
    mulss xmm0, [scale]
    addss xmm0, [bias]
    movss [input + rbx*4], xmm0
    inc ebx
    cmp ebx, FRAMES
    jb .gen

    ; Rectangular window: overlap-add is a plain average.
    lea rdi, [ctx]
    mov esi, N
    mov edx, HOP
    lea rcx, [rect]
    lea r8, [twiddles]
    lea r9, [scratch]
    call stft_init
    test eax, eax
    jnz fail1

    lea rdi, [ctx]
    lea rsi, [input]
    mov edx, FRAMES
    lea rcx, [spec]
    mov r8d, OUT_FRAMES
    call stft_analyze_f32
    cmp rax, OUT_FRAMES
    jne fail2

    lea rdi, [ctx]
    lea rsi, [spec]
    mov edx, OUT_FRAMES
    lea rcx, [synth]
    mov r8d, FRAMES
    lea r9, [work]
    call stft_synthesize_f32
    cmp rax, FRAMES
    jne fail2
    lea rdi, [synth]
    lea rsi, [input]
    mov ecx, FRAMES
    movss xmm3, [tol]
    call compare_error
    test eax, eax
    jnz fail3

    ; Magnitude of frame 0 bin 0 equals the windowed-frame sum.
    xor ebx, ebx
    xorps xmm0, xmm0
.sum:
    addss xmm0, [input + rbx*4]
    inc ebx
    cmp ebx, N
    jb .sum
    andps xmm0, [abs_mask]
    movss [dc_expected], xmm0

    lea rdi, [ctx]
    lea rsi, [spec]
    mov edx, OUT_FRAMES
    lea rcx, [mag]
    mov r8d, OUT_FRAMES * BINS
    call stft_magnitude_f32
    cmp rax, OUT_FRAMES * BINS
    jne fail8
    movss xmm0, [mag]
    subss xmm0, [dc_expected]
    andps xmm0, [abs_mask]
    comiss xmm0, [tol]
    ja fail9

    mov dword [mag], 0xDEADBEEF
    lea rdi, [ctx]
    lea rsi, [spec]
    mov edx, OUT_FRAMES
    lea rcx, [mag]
    mov r8d, OUT_FRAMES * BINS - 1
    call stft_magnitude_f32
    cmp rax, -1
    jne fail10
    cmp dword [mag], 0xDEADBEEF
    jne fail10

    ; Zero frames produce no magnitudes.
    lea rdi, [ctx]
    lea rsi, [spec]
    xor edx, edx
    lea rcx, [mag]
    xor r8d, r8d
    call stft_magnitude_f32
    test rax, rax
    jnz fail11

    ; Hann analysis and synthesis, interior fully conditioned.
    lea rdi, [ctx]
    mov esi, N
    mov edx, HOP
    lea rcx, [hann]
    lea r8, [twiddles]
    lea r9, [scratch]
    call stft_init
    test eax, eax
    jnz fail1

    lea rdi, [ctx]
    lea rsi, [input]
    mov edx, FRAMES
    lea rcx, [spec]
    mov r8d, OUT_FRAMES
    call stft_analyze_f32
    cmp rax, OUT_FRAMES
    jne fail2
    lea rdi, [ctx]
    lea rsi, [spec]
    mov edx, OUT_FRAMES
    lea rcx, [synth]
    mov r8d, FRAMES
    lea r9, [work]
    call stft_synthesize_f32
    cmp rax, FRAMES
    jne fail2
    lea rdi, [synth + 16*4]
    lea rsi, [input + 16*4]
    mov ecx, 224
    movss xmm3, [tol]
    call compare_error
    test eax, eax
    jnz fail4

    ; Capacity failure leaves the destination untouched.
    mov dword [spec], 0xDEADBEEF
    lea rdi, [ctx]
    lea rsi, [input]
    mov edx, FRAMES
    lea rcx, [spec]
    mov r8d, OUT_FRAMES - 1
    call stft_analyze_f32
    cmp rax, -1
    jne fail5
    cmp dword [spec], 0xDEADBEEF
    jne fail5

    mov dword [synth], 0xDEADBEEF
    lea rdi, [ctx]
    lea rsi, [spec]
    mov edx, OUT_FRAMES
    lea rcx, [synth]
    mov r8d, FRAMES - 1
    lea r9, [work]
    call stft_synthesize_f32
    cmp rax, -1
    jne fail5
    cmp dword [synth], 0xDEADBEEF
    jne fail5

    ; Empty analysis.
    lea rdi, [ctx]
    lea rsi, [input]
    mov edx, N - 1
    lea rcx, [spec]
    xor r8d, r8d
    call stft_analyze_f32
    test rax, rax
    jnz fail5

    ; stft_init rejects non-power-of-two, zero hop and null pointers.
    lea rdi, [ctx]
    mov esi, 48
    mov edx, HOP
    lea rcx, [rect]
    lea r8, [twiddles]
    lea r9, [scratch]
    call stft_init
    cmp eax, 1
    jne fail6
    lea rdi, [ctx]
    mov esi, N
    xor edx, edx
    lea rcx, [rect]
    lea r8, [twiddles]
    lea r9, [scratch]
    call stft_init
    cmp eax, 1
    jne fail6
    lea rdi, [ctx]
    mov esi, N
    mov edx, HOP
    xor ecx, ecx
    lea r8, [twiddles]
    lea r9, [scratch]
    call stft_init
    cmp eax, 1
    jne fail6
    lea rdi, [ctx]
    mov esi, N
    mov edx, HOP
    lea rcx, [rect]
    xor r8d, r8d
    lea r9, [scratch]
    call stft_init
    cmp eax, 1
    jne fail6
    lea rdi, [ctx]
    mov esi, N
    mov edx, HOP
    lea rcx, [rect]
    lea r8, [twiddles]
    xor r9d, r9d
    call stft_init
    cmp eax, 1
    jne fail6

    mov eax, 60
    xor edi, edi
    syscall

; rdi=out, rsi=input, ecx=count, xmm3=tolerance -> eax 0 ok / 1 error.
compare_error:
    xor edx, edx
.loop:
    cmp edx, ecx
    jae .ok
    movss xmm0, [rdi + rdx*4]
    subss xmm0, [rsi + rdx*4]
    andps xmm0, [abs_mask]
    comiss xmm0, xmm3
    ja .bad
    inc edx
    jmp .loop
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, 1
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
fail7:  mov eax, 7
        jmp exit
fail8:  mov eax, 8
        jmp exit
fail9:  mov eax, 9
        jmp exit
fail10: mov eax, 10
        jmp exit
fail11: mov eax, 11
        jmp exit
exit:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
abs_mask: dd 0x7fffffff, 0x7fffffff, 0x7fffffff, 0x7fffffff
scale: dd 0x3c23d70a
bias: dd 0xbef5c28f
tol: dd 0x3a83126f

rect:
    repeat 64
    dd 0x3f800000
    end repeat

hann:
    dd 0x00000000, 0x3b1dc971, 0x3c1d6830, 0x3cb05f55, 0x3d1be50c, 0x3d71d344, 0x3dac933b, 0x3de86ff3
    dd 0x3e15f61a, 0x3e3b30ce, 0x3e638c4c, 0x3e87528b, 0x3e9e0875, 0x3eb5afe7, 0x3ece0e90, 0x3ee6e859
    dd 0x3f000000, 0x3f0c8bd3, 0x3f18f8b8, 0x3f25280c, 0x3f30fbc5, 0x3f3c56ba, 0x3f471ced, 0x3f5133cd
    dd 0x3f5a827a, 0x3f62f202, 0x3f6a6d99, 0x3f70e2cc, 0x3f7641af, 0x3f7a7d05, 0x3f7d8a5f, 0x3f7f6237
    dd 0x3f800000, 0x3f7f6237, 0x3f7d8a5f, 0x3f7a7d05, 0x3f7641af, 0x3f70e2cc, 0x3f6a6d99, 0x3f62f202
    dd 0x3f5a827a, 0x3f5133cd, 0x3f471ced, 0x3f3c56ba, 0x3f30fbc5, 0x3f25280c, 0x3f18f8b8, 0x3f0c8bd3
    dd 0x3f000000, 0x3ee6e859, 0x3ece0e90, 0x3eb5afe7, 0x3e9e0875, 0x3e87528b, 0x3e638c4c, 0x3e3b30ce
    dd 0x3e15f61a, 0x3de86ff3, 0x3dac933b, 0x3d71d344, 0x3d1be50c, 0x3cb05f55, 0x3c1d6830, 0x3b1dc971

twiddles:
    dd 0x3f800000, 0x80000000, 0x3f7ec46d, 0xbdc8bd36, 0x3f7b14be, 0xbe47c5c2, 0x3f74fa0b, 0xbe94a031
    dd 0x3f6c835e, 0xbec3ef15, 0x3f61c598, 0xbef15aea, 0x3f54db31, 0xbf0e39da, 0x3f45e403, 0xbf226799
    dd 0x3f3504f3, 0xbf3504f3, 0x3f226799, 0xbf45e403, 0x3f0e39da, 0xbf54db31, 0x3ef15aea, 0xbf61c598
    dd 0x3ec3ef15, 0xbf6c835e, 0x3e94a031, 0xbf74fa0b, 0x3e47c5c2, 0xbf7b14be, 0x3dc8bd36, 0xbf7ec46d
    dd 0x248d3132, 0xbf800000, 0xbdc8bd36, 0xbf7ec46d, 0xbe47c5c2, 0xbf7b14be, 0xbe94a031, 0xbf74fa0b
    dd 0xbec3ef15, 0xbf6c835e, 0xbef15aea, 0xbf61c598, 0xbf0e39da, 0xbf54db31, 0xbf226799, 0xbf45e403
    dd 0xbf3504f3, 0xbf3504f3, 0xbf45e403, 0xbf226799, 0xbf54db31, 0xbf0e39da, 0xbf61c598, 0xbef15aea
    dd 0xbf6c835e, 0xbec3ef15, 0xbf74fa0b, 0xbe94a031, 0xbf7b14be, 0xbe47c5c2, 0xbf7ec46d, 0xbdc8bd36

section '.data' writeable
work: dq acc, norm
dc_expected: dd 0

section '.bss' writeable align 16
ctx: rb STFT_SIZE
input: rb FRAMES*4
spec: rb SPEC_WORDS*4
mag: rb OUT_FRAMES*BINS*4
synth: rb FRAMES*4
acc: rb FRAMES*4
norm: rb FRAMES*4
scratch: rb N*2*4
