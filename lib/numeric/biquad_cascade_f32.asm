; biquad_cascade_f32.asm - cascaded Direct Form II transposed biquads.

format ELF64
use64

include 'biquad_cascade_f32.inc'

public biquad_cascade_init
public biquad_cascade_f32

section '.text' executable

biquad_cascade_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test edx, edx
    jz .bad
    test ecx, ecx
    jz .bad
    test r8, r8
    jz .bad
    mov [rdi + BQC_SECTIONS], rsi
    mov [rdi + BQC_COUNT], edx
    mov [rdi + BQC_STATE], r8
    mov [rdi + BQC_CHANNELS], ecx
    ; Zero count*channels*2 f32 state entries.
    mov rax, rdx
    mul rcx
    test rdx, rdx
    jnz .bad
    shl rax, 1
    jc .bad
    mov rcx, rax
    mov rdi, r8
    xor eax, eax
    rep stosd
    xor eax, eax
    ret
.bad:
    mov eax, BQC_EINVAL
    ret

; biquad_cascade_f32(rdi=ctx, rsi=input, rdx=output, rcx=frames)
biquad_cascade_f32:
    test rdi, rdi
    jz .bad_early
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r15, rcx
    test r15, r15
    jz .ok
    mov rbx, [r12 + BQC_COUNT]
    mov rbp, [r12 + BQC_CHANNELS]
    test rbx, rbx
    jz .bad
    test rbp, rbp
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    mov rdi, [r12 + BQC_SECTIONS]
    test rdi, rdi
    jz .bad
    mov rcx, [r12 + BQC_STATE]
    test rcx, rcx
    jz .bad
    mov r13, rsi
    mov r14, rdx
    mov r8, rbp
    shl r8, 3                    ; state stride per section, bytes
    mov r9, rbp
    shl r9, 2                    ; input/output frame stride, bytes
.frame:
    xor esi, esi
.channel:
    cmp rsi, rbp
    jae .next_frame
    movss xmm0, [r13 + rsi*4]
    lea r11, [rcx + rsi*8]
    mov r10, rdi
    xor edx, edx
.section:
    cmp rdx, rbx
    jae .store
    movss xmm1, [r10 + 0]
    mulss xmm1, xmm0
    addss xmm1, [r11 + 0]        ; y = b0*x + z1
    movss xmm2, [r10 + 4]
    mulss xmm2, xmm0             ; b1*x
    movss xmm3, [r10 + 12]
    mulss xmm3, xmm1             ; a1*y
    subss xmm2, xmm3
    addss xmm2, [r11 + 4]        ; + z2
    movss [r11 + 0], xmm2
    movss xmm3, [r10 + 8]
    mulss xmm3, xmm0             ; b2*x
    movss xmm4, [r10 + 16]
    mulss xmm4, xmm1             ; a2*y
    subss xmm3, xmm4
    movss [r11 + 4], xmm3
    movaps xmm0, xmm1
    add r10, BQC_SECTION_BYTES
    add r11, r8
    inc rdx
    jmp .section
.store:
    movss [r14 + rsi*4], xmm0
    inc rsi
    jmp .channel
.next_frame:
    add r13, r9
    add r14, r9
    dec r15
    jnz .frame
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, BQC_EINVAL
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad_early:
    mov eax, BQC_EINVAL
    ret
