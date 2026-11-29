; fft_f32.asm - iterative radix-2 decimation-in-time FFT.
;
; Bit-reversal permutation followed by log2(n) butterflies. Twiddle indices
; are k*n/len into the caller's n/2-entry table.

format ELF64
use64

include 'fft_f32.inc'

public fft_f32_pow2
public ifft_f32_pow2

section '.text' executable

fft_f32_pow2:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    mov rax, rsi
    dec rax
    test rax, rsi
    jnz .bad
    cmp rsi, 1
    je .ok
    test rdx, rdx
    jz .bad
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov rbx, rdi                    ; values
    mov r12, rsi                    ; n
    mov r13, rdx                    ; twiddles
    ; Bit-reversal permutation.
    xor rcx, rcx                    ; j
    mov r8, 1                       ; i
.brev:
    cmp r8, r12
    jae .stages
    mov r9, r12
    shr r9, 1
.brev_find:
    test rcx, r9
    jz .brev_set
    xor rcx, r9
    shr r9, 1
    jmp .brev_find
.brev_set:
    xor rcx, r9
    cmp r8, rcx
    jae .brev_next
    mov eax, [rbx + r8*8]
    mov edx, [rbx + r8*8 + 4]
    mov r10d, [rbx + rcx*8]
    mov r11d, [rbx + rcx*8 + 4]
    mov [rbx + r8*8], r10d
    mov [rbx + r8*8 + 4], r11d
    mov [rbx + rcx*8], eax
    mov [rbx + rcx*8 + 4], edx
.brev_next:
    inc r8
    jmp .brev

.stages:
    mov r14, 2                      ; len
.stage:
    cmp r14, r12
    ja .done
    mov r15, r14
    shr r15, 1                      ; half
    mov rax, r12
    xor edx, edx
    div r14
    mov rbp, rax                    ; step
    mov qword [rsp], 0              ; k
.k_loop:
    cmp [rsp], r15
    jae .next_stage
    mov rax, [rsp]
    imul rax, rbp                   ; twiddle index
    movss xmm4, [r13 + rax*8]
    movss xmm5, [r13 + rax*8 + 4]
    mov qword [rsp + 8], 0          ; block start i
.block_loop:
    mov rax, [rsp + 8]
    cmp rax, r12
    jae .next_k
    add rax, [rsp]                  ; u = i + k
    mov rdx, rax
    add rdx, r15                    ; v = u + half
    movss xmm0, [rbx + rax*8]
    movss xmm1, [rbx + rax*8 + 4]
    movss xmm2, [rbx + rdx*8]
    movss xmm3, [rbx + rdx*8 + 4]
    ; t = v * w
    movss xmm6, xmm2
    mulss xmm6, xmm4
    movss xmm7, xmm3
    mulss xmm7, xmm5
    subss xmm6, xmm7                ; t.real
    mulss xmm2, xmm5
    mulss xmm3, xmm4
    addss xmm2, xmm3                ; t.imag
    movss xmm7, xmm0
    addss xmm7, xmm6                ; u + t real
    movss [rbx + rax*8], xmm7
    movss xmm7, xmm1
    addss xmm7, xmm2
    movss [rbx + rax*8 + 4], xmm7
    subss xmm0, xmm6
    movss [rbx + rdx*8], xmm0
    subss xmm1, xmm2
    movss [rbx + rdx*8 + 4], xmm1
    mov rax, [rsp + 8]
    add rax, r14
    mov [rsp + 8], rax
    jmp .block_loop
.next_k:
    inc qword [rsp]
    jmp .k_loop
.next_stage:
    shl r14, 1
    jmp .stage
.done:
    xor eax, eax
.out:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, FFT_EINVAL
    ret

ifft_f32_pow2:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp rsi, 1
    je .ok
    test rdx, rdx
    jz .bad
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    xor r14, r14
.conj:
    cmp r14, r12
    jae .forward
    movss xmm0, [rbx + r14*8 + 4]
    xorps xmm0, [sign_mask]
    movss [rbx + r14*8 + 4], xmm0
    inc r14
    jmp .conj
.forward:
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call fft_f32_pow2
    test eax, eax
    jnz .out
    cvtsi2ss xmm1, r12
    xor r14, r14
.scale:
    cmp r14, r12
    jae .done
    movss xmm0, [rbx + r14*8]
    divss xmm0, xmm1
    movss [rbx + r14*8], xmm0
    movss xmm0, [rbx + r14*8 + 4]
    xorps xmm0, [sign_mask]
    divss xmm0, xmm1
    movss [rbx + r14*8 + 4], xmm0
    inc r14
    jmp .scale
.done:
    xor eax, eax
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, FFT_EINVAL
    ret

section '.rodata' align 16
sign_mask: dd 0x80000000, 0, 0, 0

