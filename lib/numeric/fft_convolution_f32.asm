; fft_convolution_f32.asm - direct and partitioned FFT convolution/correlation.
;
; The direct path evaluates ordinary binary32 multiply/add sums.  The FFT path
; splits the reversed kernel into N/2-sample partitions, transforms each
; partition once per call, transforms signal blocks of N/2 samples, and adds
; every inverse transform's linear-convolution tail into the requested output
; window.  All scratch and the twiddle plan are caller-owned.

format ELF64
use64

include 'fft_convolution_f32.inc'

public fft_conv_f32_work_bytes
public fft_conv_f32
public fft_correlate_f32
public fft_autocorrelate_f32

extrn fft_f32_pow2
extrn ifft_f32_pow2

section '.text' executable

; ---------------------------------------------------------------------------
; fft_conv_f32_work_bytes(rdi=n) -> rax
; 32 + 1024*(ceil(n/64)+2), or 0 for n=0 / overflow.
; ---------------------------------------------------------------------------
fft_conv_f32_work_bytes:
    test rdi, rdi
    jz .zero
    mov rax, rdi
    add rax, FFT_CONV_F32_PART - 1
    jc .zero
    shr rax, 6
    add rax, 2
    jc .zero
    mov rdx, 0x003fffffffffffff     ; (2^64-1) >> 10
    cmp rax, rdx
    ja .zero
    shl rax, 10
    add rax, FFT_CONV_F32_WORK_HEADER
    ret
.zero:
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
; conv_direct_core
;   rdi=a, rsi=na, rdx=b, rcx=nb, r8=out, r9=out_len
;   stack [rsp+8]=t0
;
; out[j] = sum_i a[i]*b[i+nb-1-(t0+j)] over valid indices.
; This is conv(a, reverse(b))[t0+j], the common form behind valid
; convolution and both correlation layouts.
; ---------------------------------------------------------------------------
conv_direct_core:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32
    mov r12, rdi                    ; a
    mov r13, rsi                    ; na
    mov r14, rdx                    ; b
    mov r15, rcx                    ; nb
    mov rbx, r8                     ; out
    mov rbp, r9                     ; out_len
    mov qword [rsp + 0], 0          ; j
.jloop:
    mov r8, [rsp + 0]
    cmp r8, rbp
    jae .done
    mov rax, [rsp + 88]             ; t0 (entry [rsp+8])
    add rax, r8                     ; t
    mov rcx, r15
    dec rcx
    sub rcx, rax                    ; shift = nb-1-t
    xor r9, r9                      ; i_start = max(0, -shift)
    test rcx, rcx
    jns .start_ok
    mov r9, rcx
    neg r9
.start_ok:
    mov rdx, r15
    sub rdx, rcx                    ; i_end = min(na, nb-shift)
    cmp rdx, r13
    jbe .end_ok
    mov rdx, r13
.end_ok:
    xorps xmm0, xmm0
    mov rsi, r9                     ; i
.sum:
    cmp rsi, rdx
    jae .store
    mov rax, rsi
    add rax, rcx                    ; k = i+shift
    movss xmm1, [r12 + rsi*4]
    mulss xmm1, [r14 + rax*4]
    addss xmm0, xmm1
    inc rsi
    jmp .sum
.store:
    movss [rbx + r8*4], xmm0
    inc qword [rsp + 0]
    jmp .jloop
.done:
    xor eax, eax
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; corr_fft_core
;   rdi=a, rsi=na, rdx=b, rcx=nb, r8=out, r9=out_len
;   stack [rsp+8]=t0, [rsp+16]=work, [rsp+24]=plan
;
; Computes the same window as conv_direct_core with overlapping FFT blocks.
; ---------------------------------------------------------------------------
corr_fft_core:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 200

    mov [rsp + 0], rdi              ; a
    mov [rsp + 8], rsi              ; na
    mov [rsp + 16], rdx             ; b
    mov [rsp + 24], rcx             ; nb
    mov [rsp + 32], r8              ; out
    mov [rsp + 40], r9              ; out_len
    mov rax, [rsp + 256]            ; t0
    mov [rsp + 48], rax
    mov rax, [rsp + 264]            ; work
    mov [rsp + 56], rax
    mov rax, [rsp + 272]            ; plan
    mov [rsp + 64], rax
    mov rax, [rax]                  ; twiddles
    mov [rsp + 112], rax

    ; M = ceil(na/64), K = ceil(nb/64)
    mov rax, [rsp + 8]
    add rax, FFT_CONV_F32_PART - 1
    shr rax, 6
    mov [rsp + 72], rax
    mov rax, [rsp + 24]
    add rax, FFT_CONV_F32_PART - 1
    shr rax, 6
    mov [rsp + 80], rax

    ; Scratch pointers.
    mov rax, [rsp + 56]
    add rax, FFT_CONV_F32_WORK_HEADER
    mov [rsp + 88], rax             ; S
    add rax, FFT_CONV_F32_FFT_BYTES
    mov [rsp + 96], rax             ; product
    add rax, FFT_CONV_F32_FFT_BYTES
    mov [rsp + 104], rax            ; kernel spectra

    ; Zero the visible output window.
    mov rdi, [rsp + 32]
    mov rcx, [rsp + 40]
    xor eax, eax
    cld
    rep stosd

    ; ---- Kernel partitions: spectrum of reverse(b) segment k ----
    xor rbx, rbx                    ; k
.kbuild:
    cmp rbx, [rsp + 80]
    jae .signals
    mov r12, [rsp + 104]
    mov rax, rbx
    shl rax, 10
    add r12, rax                    ; slot
    mov rdi, r12
    mov ecx, 256
    xor eax, eax
    rep stosd
    xor r13, r13                    ; i
.kfill:
    cmp r13, FFT_CONV_F32_PART
    jae .kfft
    mov rax, rbx
    shl rax, 6
    add rax, r13                    ; segment index
    cmp rax, [rsp + 24]
    jae .kfill_next
    mov rdx, [rsp + 24]
    dec rdx
    sub rdx, rax                    ; reverse index
    mov r14, [rsp + 16]
    movss xmm0, [r14 + rdx*4]
    movss [r12 + r13*8], xmm0
.kfill_next:
    inc r13
    jmp .kfill
.kfft:
    mov rdi, r12
    mov rsi, FFT_CONV_F32_FFT_N
    mov rdx, [rsp + 112]
    call fft_f32_pow2
    test eax, eax
    jnz .efft
    inc rbx
    jmp .kbuild

    ; ---- Signal blocks ----
.signals:
    mov qword [rsp + 120], 0        ; m
.mloop:
    mov rax, [rsp + 120]
    cmp rax, [rsp + 72]
    jae .ok
    mov r12, [rsp + 88]
    mov rdi, r12
    mov ecx, 256
    xor eax, eax
    rep stosd
    mov r13, [rsp + 120]
    shl r13, 6                      ; base = m*64
    xor r14, r14
.sfill:
    cmp r14, FFT_CONV_F32_PART
    jae .sfft
    mov rax, r13
    add rax, r14
    cmp rax, [rsp + 8]
    jae .snext
    mov rdx, [rsp + 0]
    movss xmm0, [rdx + rax*4]
    movss [r12 + r14*8], xmm0
.snext:
    inc r14
    jmp .sfill
.sfft:
    mov rdi, r12
    mov rsi, FFT_CONV_F32_FFT_N
    mov rdx, [rsp + 112]
    call fft_f32_pow2
    test eax, eax
    jnz .efft

    mov qword [rsp + 128], 0        ; k
.kloop:
    mov rax, [rsp + 128]
    cmp rax, [rsp + 80]
    jae .mnext
    ; product = S * kernel_spectrum[k]
    mov r12, [rsp + 88]
    mov rdi, [rsp + 96]
    mov rsi, [rsp + 104]
    mov rax, [rsp + 128]
    shl rax, 10
    add rsi, rax
    xor r14, r14
.prod:
    cmp r14, FFT_CONV_F32_FFT_N
    jae .iprod
    movss xmm0, [r12 + r14*8]       ; ar
    movss xmm1, [r12 + r14*8 + 4]   ; ai
    movss xmm2, [rsi + r14*8]       ; br
    movss xmm3, [rsi + r14*8 + 4]   ; bi
    movss xmm4, xmm0
    mulss xmm4, xmm2
    movss xmm5, xmm1
    mulss xmm5, xmm3
    subss xmm4, xmm5                ; real
    mulss xmm0, xmm3
    mulss xmm1, xmm2
    addss xmm0, xmm1                ; imag
    movss [rdi + r14*8], xmm4
    movss [rdi + r14*8 + 4], xmm0
    inc r14
    jmp .prod
.iprod:
    mov rdi, [rsp + 96]
    mov rsi, FFT_CONV_F32_FFT_N
    mov rdx, [rsp + 112]
    call ifft_f32_pow2
    test eax, eax
    jnz .efft

    ; Accumulate local output [0, N-2] at global base = (m+k)*64.
    mov r12, [rsp + 120]
    shl r12, 6
    mov rax, [rsp + 128]
    shl rax, 6
    add r12, rax                    ; base
    xor r13, r13                    ; i_start = max(0, t0-base)
    mov rax, [rsp + 48]
    sub rax, r12
    jle .start_ok
    mov r13, rax
.start_ok:
    mov r14, [rsp + 48]
    add r14, [rsp + 40]
    sub r14, r12                    ; t0+out_len-base
    test r14, r14
    jle .kacc_next
    cmp r14, FFT_CONV_F32_FFT_N - 1
    jbe .end_ok
    mov r14, FFT_CONV_F32_FFT_N - 1
.end_ok:
    cmp r13, r14
    jae .kacc_next
    mov rax, r12
    add rax, r13
    sub rax, [rsp + 48]             ; j = base+i-t0
    mov rdx, [rsp + 32]             ; out
    mov rsi, [rsp + 96]             ; product
.acc:
    cmp r13, r14
    jae .kacc_next
    movss xmm0, [rdx + rax*4]
    movss xmm1, [rsi + r13*8]
    addss xmm0, xmm1
    movss [rdx + rax*4], xmm0
    inc r13
    inc rax
    jmp .acc
.kacc_next:
    inc qword [rsp + 128]
    jmp .kloop
.mnext:
    inc qword [rsp + 120]
    jmp .mloop

.ok:
    xor eax, eax
    jmp .out
.efft:
    mov eax, FFT_CONV_F32_EFFT
.out:
    add rsp, 200
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; fft_conv_f32
; ---------------------------------------------------------------------------
fft_conv_f32:
    mov r10, [rsp + 8]              ; mode
    mov r11, [rsp + 16]             ; plan
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov [rsp + 8], r10              ; mode
    mov [rsp + 16], r11             ; plan argument
    mov rbx, rdi                    ; signal
    mov rbp, rsi                    ; nsig
    mov r12, rdx                    ; kernel
    mov r13, rcx                    ; nker
    mov r14, r8                     ; out
    mov r15, r9                     ; work

    test rbx, rbx
    jz .einval
    test r12, r12
    jz .einval
    test r14, r14
    jz .einval
    test rbp, rbp
    jz .einval
    test r13, r13
    jz .einval
    mov rax, [rsp + 8]
    cmp rax, FFT_CONV_F32_MODE_CORR_SAME
    ja .einval
    test rax, rax
    jnz .same_mode
    cmp rbp, r13
    jb .einval
    mov rax, rbp
    sub rax, r13
    inc rax                         ; out_len = nsig-nker+1
    jmp .lengths
.same_mode:
    mov rax, rbp                    ; out_len = nsig
.lengths:
    mov [rsp + 24], rax
    mov rax, r13
    dec rax
    mov [rsp + 0], rax              ; t0 = nker-1

    mov rax, rbp
    mul r13
    test rdx, rdx
    jnz .fft_path
    cmp rax, FFT_CONV_F32_DIRECT_MUL_MAX
    jbe .direct

.fft_path:
    mov rax, [rsp + 16]
    test rax, rax
    jnz .plan_ok
    mov rax, r15
    test rax, rax
    jz .ework
.plan_ok:
    mov [rsp + 32], rax
    test r15, r15
    jz .ework
    mov rcx, [rax]
    test rcx, rcx
    jz .einval
    mov rdi, rbp
    cmp rdi, r13
    jae .max_ok
    mov rdi, r13
.max_ok:
    call fft_conv_f32_work_bytes
    test rax, rax
    jz .ework
    mov rcx, [rsp + 32]
    cmp [rcx + FFT_CONV_F32_PLAN_WORK_BYTES], rax
    jb .ework
    mov rdi, rbx
    mov rsi, rbp
    mov rdx, r12
    mov rcx, r13
    mov r8, r14
    mov r9, [rsp + 24]
    mov [rsp + 8], r15
    mov rax, [rsp + 32]
    mov [rsp + 16], rax
    call corr_fft_core
    jmp .out

.direct:
    mov rdi, rbx
    mov rsi, rbp
    mov rdx, r12
    mov rcx, r13
    mov r8, r14
    mov r9, [rsp + 24]
    call conv_direct_core
    jmp .out

.einval:
    mov eax, FFT_CONV_F32_EINVAL
    jmp .out
.ework:
    mov eax, FFT_CONV_F32_EWORK
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; fft_correlate_f32
; ---------------------------------------------------------------------------
fft_correlate_f32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov rbx, rdi                    ; a
    mov rbp, rsi                    ; na
    mov r12, rdx                    ; b
    mov r13, rcx                    ; nb
    mov r14, r8                     ; out
    mov r15, r9                     ; work

    test rbx, rbx
    jz .einval
    test r12, r12
    jz .einval
    test r14, r14
    jz .einval
    test rbp, rbp
    jz .einval
    test r13, r13
    jz .einval
    mov rax, rbp
    add rax, r13
    jc .einval
    dec rax
    mov [rsp + 24], rax             ; out_len = na+nb-1
    mov qword [rsp + 0], 0          ; t0

    mov rax, rbp
    mul r13
    test rdx, rdx
    jnz .fft_path
    cmp rax, FFT_CONV_F32_DIRECT_MUL_MAX
    jbe .direct

.fft_path:
    test r15, r15
    jz .ework
    mov rax, [r15]
    test rax, rax
    jz .einval
    mov rdi, rbp
    cmp rdi, r13
    jae .max_ok
    mov rdi, r13
.max_ok:
    call fft_conv_f32_work_bytes
    test rax, rax
    jz .ework
    cmp [r15 + FFT_CONV_F32_PLAN_WORK_BYTES], rax
    jb .ework
    mov rdi, rbx
    mov rsi, rbp
    mov rdx, r12
    mov rcx, r13
    mov r8, r14
    mov r9, [rsp + 24]
    mov [rsp + 8], r15
    mov [rsp + 16], r15
    call corr_fft_core
    jmp .out

.direct:
    mov rdi, rbx
    mov rsi, rbp
    mov rdx, r12
    mov rcx, r13
    mov r8, r14
    mov r9, [rsp + 24]
    call conv_direct_core
    jmp .out

.einval:
    mov eax, FFT_CONV_F32_EINVAL
    jmp .out
.ework:
    mov eax, FFT_CONV_F32_EWORK
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; fft_autocorrelate_f32
; ---------------------------------------------------------------------------
fft_autocorrelate_f32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov rbx, rdi                    ; a
    mov rbp, rsi                    ; n
    mov r14, rdx                    ; out
    mov r15, rcx                    ; work

    test rbx, rbx
    jz .einval
    test r14, r14
    jz .einval
    test rbp, rbp
    jz .einval
    mov rax, rbp
    add rax, rbp
    jc .einval
    dec rax
    mov [rsp + 24], rax             ; out_len = 2n-1
    mov qword [rsp + 0], 0          ; t0

    mov rax, rbp
    mul rbp
    test rdx, rdx
    jnz .fft_path
    cmp rax, FFT_CONV_F32_DIRECT_MUL_MAX
    jbe .direct

.fft_path:
    test r15, r15
    jz .ework
    mov rax, [r15]
    test rax, rax
    jz .einval
    mov rdi, rbp
    call fft_conv_f32_work_bytes
    test rax, rax
    jz .ework
    cmp [r15 + FFT_CONV_F32_PLAN_WORK_BYTES], rax
    jb .ework
    mov rdi, rbx
    mov rsi, rbp
    mov rdx, rbx
    mov rcx, rbp
    mov r8, r14
    mov r9, [rsp + 24]
    mov [rsp + 8], r15
    mov [rsp + 16], r15
    call corr_fft_core
    jmp .out

.direct:
    mov rdi, rbx
    mov rsi, rbp
    mov rdx, rbx
    mov rcx, rbp
    mov r8, r14
    mov r9, [rsp + 24]
    call conv_direct_core
    jmp .out

.einval:
    mov eax, FFT_CONV_F32_EINVAL
    jmp .out
.ework:
    mov eax, FFT_CONV_F32_EWORK
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
