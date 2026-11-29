; spectral_summary_f32.asm - periodic spectral windows, magnitude summaries
; and the real cepstrum.

format ELF64
use64

include 'spectral_summary_f32.inc'

extrn f64_ln
extrn f64_exp
extrn f64_sin
extrn f64_cos
extrn ifft_f32_pow2

public window_generate_f32
public spectral_summary_f32
public cepstrum_f32

section '.text' executable

; window_generate_f32(rdi=kind, rsi=n, rdx=out, rcx=cap) -> eax
window_generate_f32:
    cmp rdi, WINDOW_RECTANGULAR
    ja .bad
    test rsi, rsi
    jz .zero_n
    test rdx, rdx
    jz .bad
    cmp rcx, rsi
    jb .bad
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 24
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    cvtsi2sd xmm0, r12
    movsd [rsp], xmm0              ; n
    movsd xmm1, [two_pi]
    divsd xmm1, xmm0
    movsd [rsp + 8], xmm1          ; 2*pi/n
    xor r14, r14
    cmp rbx, WINDOW_RECTANGULAR
    je .rect
.loop:
    cvtsi2sd xmm0, r14
    mulsd xmm0, [rsp + 8]
    call f64_cos
    cmp rbx, WINDOW_HANN
    je .hann
    cmp rbx, WINDOW_HAMMING
    je .hamming
    ; Blackman: 0.42 - 0.5*cos(a) + 0.08*cos(2*a)
    movsd xmm1, xmm0
    mulsd xmm1, xmm0
    addsd xmm1, xmm1
    subsd xmm1, [one_d]
    mulsd xmm1, [blackman_a2]
    mulsd xmm0, [blackman_a1]
    addsd xmm0, [blackman_a0]
    addsd xmm0, xmm1
    cvtsd2ss xmm0, xmm0
    movss [r13 + r14*4], xmm0
    jmp .next
.hann:
    mulsd xmm0, [neg_half_d]
    addsd xmm0, [half_d]
    cvtsd2ss xmm0, xmm0
    movss [r13 + r14*4], xmm0
    jmp .next
.hamming:
    mulsd xmm0, [hamming_a1]
    addsd xmm0, [hamming_a0]
    cvtsd2ss xmm0, xmm0
    movss [r13 + r14*4], xmm0
    jmp .next
.next:
    inc r14
    cmp r14, r12
    jb .loop
    jmp .done
.rect:
    movss xmm0, [one_f]
.rect_loop:
    movss [r13 + r14*4], xmm0
    inc r14
    cmp r14, r12
    jb .rect_loop
.done:
    xor eax, eax
    add rsp, 24
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.zero_n:
    xor eax, eax
    ret
.bad:
    mov eax, SPECTRAL_EINVAL
    ret

; spectral_summary_f32(rdi=mag, rsi=bins, rdx=out, rcx=out_cap) -> eax
;
; Stack: +0 sum(mag), +8 sum(i*mag), +16 sum(mag^2), +24 sum(ln(mag)),
;        +32 zero-bin flag, +40 bins, +48 saved mean power.
spectral_summary_f32:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .bad
    cmp rcx, SPECTRAL_RECORD_WORDS
    jb .bad
    push rbx
    push r12
    push r13
    push r14
    sub rsp, 56
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    xorps xmm0, xmm0
    movsd [rsp + 0], xmm0
    movsd [rsp + 8], xmm0
    movsd [rsp + 16], xmm0
    movsd [rsp + 24], xmm0
    mov qword [rsp + 32], 0
    cvtsi2sd xmm0, r12
    movsd [rsp + 40], xmm0
    xor r14, r14
.loop:
    cmp r14, r12
    jae .compute
    movss xmm0, [rbx + r14*4]
    movd eax, xmm0
    mov edx, eax
    and edx, 0x7fffffff
    cmp edx, 0x7f800000
    jae .bad_stack
    test eax, eax
    jns .valid
    test edx, edx                   ; -0.0 is an accepted zero
    jnz .bad_stack
.valid:
    cvtss2sd xmm1, xmm0
    movsd xmm2, [rsp + 0]
    addsd xmm2, xmm1
    movsd [rsp + 0], xmm2
    cvtsi2sd xmm2, r14
    mulsd xmm2, xmm1
    addsd xmm2, [rsp + 8]
    movsd [rsp + 8], xmm2
    movsd xmm2, xmm1
    mulsd xmm2, xmm2
    addsd xmm2, [rsp + 16]
    movsd [rsp + 16], xmm2
    test edx, edx
    jz .zero_bin
    movsd xmm0, xmm1
    call f64_ln
    addsd xmm0, [rsp + 24]
    movsd [rsp + 24], xmm0
    jmp .next
.zero_bin:
    mov qword [rsp + 32], 1
.next:
    inc r14
    jmp .loop
.compute:
    ; centroid
    movsd xmm1, [rsp + 0]
    xorpd xmm2, xmm2
    ucomisd xmm1, xmm2
    jbe .centroid_zero
    movsd xmm0, [rsp + 8]
    divsd xmm0, xmm1
    jmp .centroid_store
.centroid_zero:
    xorpd xmm0, xmm0
.centroid_store:
    cvtsd2ss xmm0, xmm0
    movss [r13 + SPECTRAL_CENTROID], xmm0
    ; rolloff at 85% of the magnitude sum
    ucomisd xmm1, xmm2
    jbe .rolloff_zero
    movsd xmm3, [roll85]
    mulsd xmm3, xmm1
    xor r14, r14
    xorpd xmm4, xmm4
.rolloff_loop:
    cvtss2sd xmm5, [rbx + r14*4]
    addsd xmm4, xmm5
    ucomisd xmm4, xmm3
    jae .rolloff_found
    inc r14
    cmp r14, r12
    jb .rolloff_loop
    mov r14, r12
    dec r14
.rolloff_found:
    cvtsi2sd xmm0, r14
    cvtsd2ss xmm0, xmm0
    jmp .rolloff_store
.rolloff_zero:
    xorpd xmm0, xmm0
.rolloff_store:
    movss [r13 + SPECTRAL_ROLLOFF85], xmm0
    ; flatness
    cmp qword [rsp + 32], 0
    jne .flatness_zero
    movsd xmm0, [rsp + 16]
    xorpd xmm1, xmm1
    ucomisd xmm0, xmm1
    jbe .flatness_zero
    divsd xmm0, [rsp + 40]
    movsd [rsp + 48], xmm0          ; arithmetic mean of power
    movsd xmm0, [rsp + 24]
    addsd xmm0, xmm0                ; sum(ln(mag^2))
    divsd xmm0, [rsp + 40]
    call f64_exp
    divsd xmm0, [rsp + 48]
    cvtsd2ss xmm0, xmm0
    movss [r13 + SPECTRAL_FLATNESS], xmm0
    jmp .energy
.flatness_zero:
    mov dword [r13 + SPECTRAL_FLATNESS], 0
.energy:
    movsd xmm0, [rsp + 16]
    cvtsd2ss xmm0, xmm0
    movss [r13 + SPECTRAL_ENERGY], xmm0
    xor eax, eax
.out:
    add rsp, 56
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.bad_stack:
    add rsp, 56
    pop r14
    pop r13
    pop r12
    pop rbx
.bad:
    mov eax, SPECTRAL_EINVAL
    ret

; cepstrum_f32(rdi=power, rsi=bins, rdx=out, rcx=out_cap, r8=work) -> eax
;
; Work layout: 2*bins interleaved complex values, then bins floats (bins/2
; complex forward twiddles).  Stack: +0 angle step, +8 loop index,
; +16 twiddle count, +32 angle, +40 cosine.
cepstrum_f32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    test r8, r8
    jz .bad
    cmp rcx, rsi
    jb .bad
    mov rax, rsi
    dec rax
    test rax, rsi
    jnz .bad
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14, r8
    ; Validate every power bin before touching output.
    xor rax, rax
.validate:
    cmp rax, r12
    jae .build
    movss xmm0, [rbx + rax*4]
    movd edx, xmm0
    mov ecx, edx
    and ecx, 0x7fffffff
    cmp ecx, 0x7f800000
    jae .bad_stack
    test edx, edx
    jns .valid
    test ecx, ecx
    jnz .bad_stack
.valid:
    inc rax
    jmp .validate
.build:
    movsd xmm0, [neg_two_pi]
    cvtsi2sd xmm1, r12
    divsd xmm0, xmm1
    movsd [rsp + 0], xmm0
    ; log-magnitude complex spectrum, zeroing imaginary parts.
    mov qword [rsp + 8], 0
.log_loop:
    mov rax, [rsp + 8]
    cmp rax, r12
    jae .twiddle_setup
    movss xmm0, [rbx + rax*4]
    maxss xmm0, [floor_f]
    cvtss2sd xmm0, xmm0
    call f64_ln
    mulsd xmm0, [half_d]
    cvtsd2ss xmm0, xmm0
    mov rax, [rsp + 8]
    movss [r14 + rax*8], xmm0
    mov dword [r14 + rax*8 + 4], 0
    inc qword [rsp + 8]
    jmp .log_loop
.twiddle_setup:
    lea r15, [r14 + r12*8]
    mov rax, r12
    shr rax, 1
    mov [rsp + 16], rax
    mov qword [rsp + 8], 0
.twiddle_loop:
    mov rax, [rsp + 8]
    cmp rax, [rsp + 16]
    jae .ifft
    cvtsi2sd xmm0, rax
    mulsd xmm0, [rsp + 0]
    movsd [rsp + 32], xmm0
    call f64_cos
    movsd [rsp + 40], xmm0
    movsd xmm0, [rsp + 32]
    call f64_sin
    movsd xmm1, xmm0
    movsd xmm0, [rsp + 40]
    cvtsd2ss xmm0, xmm0
    cvtsd2ss xmm1, xmm1
    mov rax, [rsp + 8]
    movss [r15 + rax*8], xmm0
    movss [r15 + rax*8 + 4], xmm1
    inc qword [rsp + 8]
    jmp .twiddle_loop
.ifft:
    mov rdi, r14
    mov rsi, r12
    mov rdx, r15
    call ifft_f32_pow2
    test eax, eax
    jnz .bad_stack
    xor rax, rax
.copy:
    cmp rax, r12
    jae .done
    movss xmm0, [r14 + rax*8]
    movss [r13 + rax*4], xmm0
    inc rax
    jmp .copy
.done:
    xor eax, eax
.out:
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.bad_stack:
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
.bad:
    mov eax, SPECTRAL_EINVAL
    ret

section '.rodata' align 16
two_pi:       dq 0x401921FB54442D18
neg_two_pi:   dq 0xC01921FB54442D18
one_d:        dq 0x3FF0000000000000
half_d:       dq 0x3FE0000000000000
neg_half_d:   dq 0xBFE0000000000000
hamming_a0:   dq 0x3FE147AE147AE148
hamming_a1:   dq 0xBFDD70A3D70A3D71
blackman_a0:  dq 0x3FDAE147AE147AE1
blackman_a1:  dq 0xBFE0000000000000
blackman_a2:  dq 0x3FB47AE147AE147B
roll85:       dq 0x3FEB333333333333
one_f:        dd 0x3F800000
floor_f:      dd 0x00800000
