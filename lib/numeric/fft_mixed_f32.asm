; fft_mixed_f32.asm - forward and inverse mixed-radix 2/3/5 complex FFT.
;
; Recursive decimation-in-time Cooley-Tukey:
;   n = r*m, r in {2,3,5}
;   Y_j[k] = sum_t x[j + r*t] * W_m^(t*k)
;   X[k] = sum_j W_n^(j*k) * Y_j[k mod m]
; The child transforms write Y_j into disjoint m-element output regions, then
; the combine step reads all r values for a base k before overwriting them.
; That ordering makes the combine in-place within the output region and needs
; no second n-element buffer.  Each call uses O(log n) stack and a five-element
; complex sum array; the caller supplies only the input, output and twiddles.

format ELF64
use64

include 'fft_mixed_f32.inc'

public fft_mixed_f32
public ifft_mixed_f32

section '.text' executable

; Public forward entry.  Computes step = tw_n/n, sets stride 1, and enters the
; recursive worker.  All arguments are validated before any output is written.
fft_mixed_f32:
    test rdi, rdi
    jz .einval
    test rsi, rsi
    jz .einval
    cmp rsi, 0x7FFFFFFF
    ja .einval
    test rdx, rdx
    jz .einval
    test rcx, rcx
    jz .einval
    test r8, r8
    jz .einval
    cmp r8, 0x7FFFFFFF
    ja .einval
    cmp r8, rsi
    jb .einval
    mov r11, rdx                   ; preserve the twiddle pointer across DIV
    mov rax, r8
    xor edx, edx
    div rsi
    test rdx, rdx
    jnz .einval
    mov rdx, r11
    mov r9, rax                    ; step
    mov r10, 1                     ; input stride
    jmp fft_rec
.einval:
    mov eax, FFT_MIXED_EINVAL
    ret

; Internal worker.
; rdi=in, rsi=n, rdx=tw, rcx=out, r8=tw_n, r9=step, r10=stride.
; eax = 0 or error.  Preserves the ordinary callee-saved registers.
fft_rec:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 88
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    mov r14, r8
    mov r15, r9
    mov [rsp + 0], r10             ; input stride
    cmp rbp, 1
    jne .split
    movsd xmm0, [rbx]
    movsd [r13], xmm0
    xor eax, eax
    jmp .out

.split:
    ; Select the smallest applicable concrete radix.
    mov eax, ebp
    test eax, 1
    jnz .try3
    mov dword [rsp + 8], 2
    shr eax, 1
    mov [rsp + 12], eax
    jmp .factor_done
.try3:
    mov eax, ebp
    xor edx, edx
    mov ecx, 3
    div ecx
    test edx, edx
    jnz .try5
    mov dword [rsp + 8], 3
    mov [rsp + 12], eax
    jmp .factor_done
.try5:
    mov eax, ebp
    xor edx, edx
    mov ecx, 5
    div ecx
    test edx, edx
    jnz .efactor
    mov dword [rsp + 8], 5
    mov [rsp + 12], eax

.factor_done:
    ; Recurse into the r decimated sub-sequences.
    mov dword [rsp + 16], 0
.child:
    mov eax, [rsp + 16]
    cmp eax, [rsp + 8]
    jae .combine
    mov eax, [rsp + 16]
    imul rax, [rsp + 0]
    shl rax, 3
    lea rdi, [rbx + rax]
    mov esi, [rsp + 12]
    mov rdx, r12
    mov eax, [rsp + 16]
    mov ecx, [rsp + 12]
    imul rax, rcx
    shl rax, 3
    lea rcx, [r13 + rax]
    mov r8, r14
    mov eax, [rsp + 8]
    imul rax, r15
    mov r9, rax
    mov r10, [rsp + 0]
    mov eax, [rsp + 8]
    imul r10, rax
    call fft_rec
    test eax, eax
    jnz .out
    inc dword [rsp + 16]
    jmp .child

.combine:
    mov dword [rsp + 20], 0        ; base k
.base:
    mov eax, [rsp + 20]
    cmp eax, [rsp + 12]
    jae .done
    mov dword [rsp + 24], 0        ; q
.qloop:
    mov eax, [rsp + 24]
    cmp eax, [rsp + 8]
    jae .writes
    xorps xmm4, xmm4
    mov dword [rsp + 28], 0        ; j
.jloop:
    mov eax, [rsp + 28]
    cmp eax, [rsp + 8]
    jae .qstore
    ; exponent = j * (k + q*m) * step, reduced modulo tw_n.
    mov eax, [rsp + 28]
    mov ecx, [rsp + 24]
    imul ecx, [rsp + 12]
    add ecx, [rsp + 20]
    imul rax, rcx
    imul rax, r15
.reduce:
    cmp rax, r14
    jb .reduced
    sub rax, r14
    jmp .reduce
.reduced:
    lea rdx, [r12 + rax*8]
    mov eax, [rsp + 28]
    mov ecx, [rsp + 12]
    imul eax, ecx
    add eax, [rsp + 20]
    shl rax, 3
    lea rcx, [r13 + rax]
    movsd xmm0, [rcx]
    movsd xmm1, [rdx]
    fft_cmul xmm4, xmm0, xmm1, xmm2, xmm3, xmm5, xmm6, xmm7, xmm8
    inc dword [rsp + 28]
    jmp .jloop
.qstore:
    mov eax, [rsp + 24]
    movsd [rsp + 32 + rax*8], xmm4
    inc dword [rsp + 24]
    jmp .qloop

.writes:
    xor ecx, ecx
.write_loop:
    cmp ecx, [rsp + 8]
    jae .next_k
    mov eax, [rsp + 20]
    mov edx, ecx
    imul edx, [rsp + 12]
    add eax, edx
    shl rax, 3
    lea rdx, [r13 + rax]
    mov eax, ecx
    movsd xmm0, [rsp + 32 + rax*8]
    movsd [rdx], xmm0
    inc ecx
    jmp .write_loop
.next_k:
    inc dword [rsp + 20]
    jmp .base

.done:
    xor eax, eax
    jmp .out
.efactor:
    mov eax, FFT_MIXED_EFACTOR
.out:
    add rsp, 88
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Inverse: conjugate into caller scratch, forward-transform, then conjugate
; and scale by 1/n.  The forward path never reads scratch after it is written.
ifft_mixed_f32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    mov r14, r8
    mov r15, r9
    test rbx, rbx
    jz .einval
    test rbp, rbp
    jz .einval
    cmp rbp, 0x7FFFFFFF
    ja .einval
    test r12, r12
    jz .einval
    test r13, r13
    jz .einval
    test r14, r14
    jz .einval
    cmp r14, 0x7FFFFFFF
    ja .einval
    cmp r14, rbp
    jb .einval
    test r15, r15
    jz .einval
    mov rax, r14
    xor edx, edx
    div rbp
    test rdx, rdx
    jnz .einval
    xor ecx, ecx
.conjugate_in:
    cmp ecx, ebp
    jae .forward
    movsd xmm0, [rbx + rcx*8]
    xorps xmm0, [neg_imag_mask]
    movsd [r15 + rcx*8], xmm0
    inc ecx
    jmp .conjugate_in
.forward:
    mov rdi, r15
    mov rsi, rbp
    mov rdx, r12
    mov rcx, r13
    mov r8, r14
    call fft_mixed_f32
    test eax, eax
    jnz .out
    ; scale = 1/n
    cvtsi2ss xmm1, ebp
    mov eax, 0x3F800000
    movd xmm2, eax
    divss xmm2, xmm1
    shufps xmm2, xmm2, 0
    xor ecx, ecx
.scale:
    cmp ecx, ebp
    jae .ok
    movsd xmm0, [r13 + rcx*8]
    xorps xmm0, [neg_imag_mask]
    mulps xmm0, xmm2
    movsd [r13 + rcx*8], xmm0
    inc ecx
    jmp .scale
.ok:
    xor eax, eax
    jmp .out
.einval:
    mov eax, FFT_MIXED_EINVAL
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
neg_imag_mask:
    dd 0, 0x80000000, 0, 0
