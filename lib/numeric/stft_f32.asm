; stft_f32.asm - short-time Fourier analysis and overlap-add synthesis.

format ELF64
use64

include 'stft_f32.inc'

extrn fft_f32_pow2
extrn ifft_f32_pow2

public stft_init
public stft_analyze_f32
public stft_synthesize_f32
public stft_magnitude_f32

section '.text' executable

stft_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp rsi, 4
    jb .bad
    mov rax, rsi
    shr rax, 32
    jnz .bad
    mov rax, rsi
    dec rax
    test rax, rsi
    jnz .bad
    test rdx, rdx
    jz .bad
    test rcx, rcx
    jz .bad
    test r8, r8
    jz .bad
    test r9, r9
    jz .bad
    mov r10, rcx
    mov r11, r8
    mov rcx, r9
    mov [rdi + STFT_N], esi
    mov [rdi + STFT_HOP], edx
    mov eax, esi
    shr eax, 1
    inc eax
    mov [rdi + STFT_BINS], eax
    mov dword [rdi + 12], 0
    mov [rdi + STFT_WINDOW], r10
    mov [rdi + STFT_TWID], r11
    mov [rdi + STFT_FRAME], rcx
    xor eax, eax
    ret
.bad:
    mov eax, STFT_EINVAL
    ret

; rax frame count, rbx=ctx, r12=frames.  Clobbers rax, rdx, rcx, r8.
stft_frame_count:
    mov eax, [rbx + STFT_N]
    mov r8, r12
    sub r8, rax
    jb .none
    mov rax, r8
    xor edx, edx
    mov ecx, [rbx + STFT_HOP]
    div rcx
    inc rax
    ret
.none:
    xor eax, eax
    ret

stft_analyze_f32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    mov r14, r8
    test rbx, rbx
    jz .bad
    mov eax, [rbx + STFT_N]
    cmp eax, 4
    jb .bad
    mov ecx, [rbx + STFT_HOP]
    test ecx, ecx
    jz .bad
    test rbp, rbp
    jz .bad
    test r13, r13
    jz .bad
    call stft_frame_count
    cmp rax, r14
    ja .bad
    mov r15, rax
    test rax, rax
    jz .done

    mov qword [rsp + 0], 0        ; input offset
    mov [rsp + 8], r13            ; current output frame
    mov [rsp + 16], r15           ; remaining frames
.frame:
    mov rsi, rbp
    mov rax, [rsp + 0]
    lea rsi, [rsi + rax*4]
    mov rdi, [rbx + STFT_FRAME]
    mov rdx, [rbx + STFT_WINDOW]
    mov r8d, [rbx + STFT_N]
.copy:
    movss xmm0, [rsi]
    mulss xmm0, [rdx]
    movss [rdi], xmm0
    mov dword [rdi + 4], 0
    add rsi, 4
    add rdx, 4
    add rdi, 8
    dec r8d
    jnz .copy

    mov rdi, [rbx + STFT_FRAME]
    mov esi, [rbx + STFT_N]
    mov rdx, [rbx + STFT_TWID]
    call fft_f32_pow2
    test eax, eax
    jnz .bad

    mov rdi, [rsp + 8]
    mov rsi, [rbx + STFT_FRAME]
    mov ecx, [rbx + STFT_BINS]
    xor edx, edx
.bins:
    mov eax, [rsi + rdx*8]
    mov [rdi + rdx*8], eax
    mov eax, [rsi + rdx*8 + 4]
    mov [rdi + rdx*8 + 4], eax
    inc edx
    cmp edx, ecx
    jb .bins

    mov eax, [rbx + STFT_HOP]
    add [rsp + 0], rax
    mov eax, [rbx + STFT_BINS]
    shl eax, 3
    add [rsp + 8], rax
    dec qword [rsp + 16]
    jnz .frame
.done:
    mov rax, r15
    jmp .out
.bad:
    mov rax, -1
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

stft_synthesize_f32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 56
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    mov r14, r8
    mov r15, r9
    test rbx, rbx
    jz .bad
    mov eax, [rbx + STFT_N]
    cmp eax, 4
    jb .bad
    mov eax, [rbx + STFT_HOP]
    test eax, eax
    jz .bad
    test rbp, rbp
    jz .bad
    test r13, r13
    jz .bad
    test r12, r12
    jz .bad
    test r15, r15
    jz .bad
    mov r10, [r15 + STFT_ACC]
    mov r11, [r15 + STFT_NORM]
    test r10, r10
    jz .bad
    test r11, r11
    jz .bad
    mov [rsp + 24], r10
    mov [rsp + 32], r11

    ; required = (frames-1)*hop + n, with overflow checks.
    mov rax, r12
    dec rax
    mov ecx, [rbx + STFT_HOP]
    mul rcx
    test rdx, rdx
    jnz .bad
    mov ecx, [rbx + STFT_N]
    add rax, rcx
    jc .bad
    cmp r14, rax
    jb .bad

    mov rdi, [rsp + 24]
    mov rcx, r14
    xor eax, eax
    rep stosd
    mov rdi, [rsp + 32]
    mov rcx, r14
    rep stosd

    mov [rsp + 0], rbp            ; current input frame
    mov qword [rsp + 8], 0        ; output offset
    mov [rsp + 16], r12           ; remaining frames
.frame:
    mov rsi, [rsp + 0]
    mov rdi, [rbx + STFT_FRAME]
    mov ecx, [rbx + STFT_BINS]
    xor edx, edx
.bins:
    mov eax, [rsi + rdx*8]
    mov [rdi + rdx*8], eax
    mov eax, [rsi + rdx*8 + 4]
    mov [rdi + rdx*8 + 4], eax
    inc edx
    cmp edx, ecx
    jb .bins

    mov ecx, 1
    mov r8d, [rbx + STFT_N]
    shr r8d, 1
.mirror:
    cmp ecx, r8d
    jae .fft
    mov eax, [rsi + rcx*8]
    mov edx, [rsi + rcx*8 + 4]
    mov r9d, [rbx + STFT_N]
    sub r9d, ecx
    mov [rdi + r9*8], eax
    xor edx, 0x80000000
    mov [rdi + r9*8 + 4], edx
    inc ecx
    jmp .mirror
.fft:
    mov rdi, [rbx + STFT_FRAME]
    mov esi, [rbx + STFT_N]
    mov rdx, [rbx + STFT_TWID]
    call ifft_f32_pow2
    test eax, eax
    jnz .bad

    mov rsi, [rbx + STFT_FRAME]
    mov rdx, [rbx + STFT_WINDOW]
    mov r8, [rsp + 8]
    mov rdi, [rsp + 24]
    lea rdi, [rdi + r8*4]
    mov r9, [rsp + 32]
    lea r9, [r9 + r8*4]
    mov ecx, [rbx + STFT_N]
.overlap:
    movss xmm0, [rsi]
    movss xmm1, [rdx]
    mulss xmm0, xmm1
    addss xmm0, [rdi]
    movss [rdi], xmm0
    mulss xmm1, xmm1
    addss xmm1, [r9]
    movss [r9], xmm1
    add rsi, 8
    add rdx, 4
    add rdi, 4
    add r9, 4
    dec ecx
    jnz .overlap

    mov eax, [rbx + STFT_HOP]
    add [rsp + 8], rax
    mov eax, [rbx + STFT_BINS]
    shl eax, 3
    add [rsp + 0], rax
    dec qword [rsp + 16]
    jnz .frame

    mov rdi, [rsp + 24]
    mov rsi, [rsp + 32]
    mov rcx, r14
    xor edx, edx
.final:
    cmp rdx, rcx
    jae .done
    movss xmm0, [rdi + rdx*4]
    movss xmm1, [rsi + rdx*4]
    xorps xmm2, xmm2
    ucomiss xmm1, xmm2
    jbe .zero
    divss xmm0, xmm1
    movss [r13 + rdx*4], xmm0
    jmp .next
.zero:
    mov dword [r13 + rdx*4], 0
.next:
    inc rdx
    jmp .final
.done:
    mov rax, r14
    jmp .out
.bad:
    mov rax, -1
.out:
    add rsp, 56
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

stft_magnitude_f32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    mov r14, r8
    test rbx, rbx
    jz .bad
    cmp dword [rbx + STFT_N], 4
    jb .bad
    mov ecx, [rbx + STFT_BINS]
    test ecx, ecx
    jz .bad
    test r12, r12
    jz .zero
    test rbp, rbp
    jz .bad
    test r13, r13
    jz .bad
    mov rax, r12
    mul rcx
    test rdx, rdx
    jnz .bad
    cmp rax, r14
    ja .bad
    mov r15, rax
    mov r8, rax
    mov rsi, rbp
    mov rdi, r13
.loop:
    movss xmm0, [rsi]
    mulss xmm0, xmm0
    movss xmm1, [rsi + 4]
    mulss xmm1, xmm1
    addss xmm0, xmm1
    sqrtss xmm0, xmm0
    movss [rdi], xmm0
    add rsi, 8
    add rdi, 4
    dec r8
    jnz .loop
    mov rax, r15
    jmp .out
.zero:
    xor eax, eax
    jmp .out
.bad:
    mov rax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
