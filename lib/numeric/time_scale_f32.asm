; time_scale_f32.asm - phase-vocoder and WSOLA f32 time scaling.
;
; Two callable methods share the contract in time_scale_f32.inc: caller-owned
; interleaved f32 frames, caller-owned caller-sized work memory, no allocation,
; no writable globals, no static tables.  The Hann window and the forward FFT
; twiddles are regenerated into the work buffer on every call.

format ELF64
use64

include 'time_scale_f32.inc'

extrn fft_f32_pow2
extrn ifft_f32_pow2

public phase_vocoder_f32
public wsola_f32
public time_scale_f32_work_bytes
public ts_wrap

section '.text' executable

; ---------------------------------------------------------------------------
; time_scale_f32_work_bytes(rdi=in_len, rsi=channels, rdx=mode) -> rax bytes
; ---------------------------------------------------------------------------
time_scale_f32_work_bytes:
    mov r8d, edx
    test rdi, rdi
    jz .zero
    test rsi, rsi
    jz .zero
    cmp rsi, TS_MAX_CHANNELS
    ja .zero
    cmp r8d, TS_MODE_WSOLA
    ja .zero
    mov rax, rdi
    xor edx, edx
    div rsi
    test rdx, rdx
    jnz .zero
    cmp rax, 0x7fffffff
    ja .zero
    cmp r8d, TS_MODE_WSOLA
    je .wsola
    imul rcx, rsi, 2064
    add rcx, 5120
    cmp r8d, TS_MODE_PV_LOCKED
    jne .done
    add rcx, TS_PV_DPHI_EXTRA
.done:
    mov rax, rcx
    ret
.wsola:
    lea rcx, [rsi + 2]
    shl rcx, 10
    mov rax, rcx
    ret
.zero:
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
; Helpers.  They touch xmm0..xmm5 and eax/ecx/edx only; xmm6/xmm7, r8, r9,
; r11 and the callee-saved GPRs survive, which is what the frame loops rely on.
; ---------------------------------------------------------------------------

; ts_atan(xmm0 = a in [0,1]) -> xmm0 = atan(a), max error about 1.2e-5 rad.
ts_atan:
    movaps xmm1, xmm0
    mulss xmm1, xmm1
    movss xmm2, [ts_atan_c5]
    mulss xmm2, xmm1
    addss xmm2, [ts_atan_c4]
    mulss xmm2, xmm1
    addss xmm2, [ts_atan_c3]
    mulss xmm2, xmm1
    addss xmm2, [ts_atan_c2]
    mulss xmm2, xmm1
    addss xmm2, [ts_atan_c1]
    mulss xmm0, xmm2
    ret

; ts_atan2(xmm0 = y, xmm1 = x) -> xmm0 = atan2(y, x) in [-pi, pi].
ts_atan2:
    movd eax, xmm0                  ; y bits
    movd ecx, xmm1                  ; x bits
    mov edx, eax
    and edx, 0x7fffffff
    movd xmm2, edx                  ; |y|
    mov edx, ecx
    and edx, 0x7fffffff
    movd xmm3, edx                  ; |x|
    mov edx, eax
    and edx, 0x7fffffff
    jnz .nz
    mov edx, ecx
    and edx, 0x7fffffff
    jnz .nz
    xorps xmm0, xmm0
    ret
.nz:
    ucomiss xmm2, xmm3
    ja .ybig
    mov edx, ecx
    and edx, 0x7fffffff
    jz .xzero
    divss xmm2, xmm3
    movaps xmm0, xmm2
    call ts_atan
    test ecx, ecx
    js .xneg
    test eax, eax
    js .neg
    ret
.xneg:
    movss xmm1, [ts_pi]
    subss xmm1, xmm0
    movaps xmm0, xmm1
    test eax, eax
    js .neg
    ret
.ybig:
    mov edx, ecx
    and edx, 0x7fffffff
    jz .xzero
    divss xmm3, xmm2
    movaps xmm0, xmm3
    call ts_atan
    test eax, eax
    js .ybig_neg
    movss xmm1, [ts_half_pi]
    test ecx, ecx
    js .ybig_pos_xneg
    subss xmm1, xmm0
    movaps xmm0, xmm1
    ret
.ybig_pos_xneg:
    addss xmm1, xmm0
    movaps xmm0, xmm1
    ret
.ybig_neg:
    test ecx, ecx
    js .ybig_neg_xneg
    subss xmm0, [ts_half_pi]
    ret
.ybig_neg_xneg:
    addss xmm0, [ts_half_pi]
    mulss xmm0, [ts_neg_one]
    ret
.xzero:
    movss xmm0, [ts_half_pi]
    test eax, eax
    js .neg
    ret
.neg:
    mulss xmm0, [ts_neg_one]
    ret

; ts_wrap(xmm0 = angle) -> xmm0 wrapped to (-pi, pi].
ts_wrap:
    movd eax, xmm0
    and eax, 0x7fffffff
    cmp eax, 0x7f800000            ; inf or NaN
    jae .done
.hi:
    ucomiss xmm0, [ts_pi]
    jbe .lo
    subss xmm0, [ts_two_pi]
    jmp .hi
.lo:
    ucomiss xmm0, [ts_neg_pi]
    ja .done
    addss xmm0, [ts_two_pi]
    jmp .lo
.done:
    ret

; ts_sincos(xmm0 = angle) -> xmm0 = sin, xmm1 = cos.
; Range reduction to [-pi/4, pi/4] then Taylor polynomials (max error ~2e-7).
ts_sincos:
    movss xmm1, [ts_two_over_pi]
    mulss xmm1, xmm0
    movd eax, xmm1
    mov edx, eax
    and edx, 0x80000000
    or edx, 0x3f000000
    movd xmm2, edx
    addss xmm1, xmm2
    cvttss2si eax, xmm1             ; n = round(angle*2/pi)
    cvtsi2ss xmm2, eax
    mulss xmm2, [ts_half_pi]
    subss xmm0, xmm2                ; r
    movaps xmm2, xmm0
    mulss xmm2, xmm2
    movss xmm3, [ts_sin_9]
    mulss xmm3, xmm2
    addss xmm3, [ts_sin_7]
    mulss xmm3, xmm2
    addss xmm3, [ts_sin_5]
    mulss xmm3, xmm2
    addss xmm3, [ts_sin_3]
    mulss xmm3, xmm2
    addss xmm3, [ts_one]
    mulss xmm3, xmm0                ; sin(r)
    movss xmm4, [ts_cos_8]
    mulss xmm4, xmm2
    addss xmm4, [ts_cos_6]
    mulss xmm4, xmm2
    addss xmm4, [ts_cos_4]
    mulss xmm4, xmm2
    addss xmm4, [ts_cos_2]
    mulss xmm4, xmm2
    addss xmm4, [ts_one]            ; cos(r)
    and eax, 3
    cmp eax, 1
    je .q1
    cmp eax, 2
    je .q2
    cmp eax, 3
    je .q3
    movaps xmm0, xmm3
    movaps xmm1, xmm4
    ret
.q1:
    movaps xmm0, xmm4
    movaps xmm1, xmm3
    mulss xmm1, [ts_neg_one]
    ret
.q2:
    movaps xmm0, xmm3
    mulss xmm0, [ts_neg_one]
    movaps xmm1, xmm4
    mulss xmm1, [ts_neg_one]
    ret
.q3:
    movaps xmm0, xmm4
    mulss xmm0, [ts_neg_one]
    movaps xmm1, xmm3
    ret

; ts_build_tables(rdi = hann f32[TS_N], rsi = twiddles or 0)
; Writes 0.5-0.5*cos(2*pi*n/TS_N) and, when requested, exp(-2*pi*i*j/TS_N)
; for j=0..TS_BINS-2.  Uses r11 and xmm0..xmm5 only.
ts_build_tables:
    xor r11d, r11d
.loop:
    cvtsi2ss xmm0, r11d
    mulss xmm0, [ts_two_pi_over_n]
    call ts_sincos                  ; xmm0=sin, xmm1=cos
    movss xmm2, xmm1
    mulss xmm2, [ts_half]
    movss xmm3, [ts_half]
    subss xmm3, xmm2
    movss [rdi + r11*4], xmm3
    cmp r11d, TS_BINS - 1
    jae .next
    test rsi, rsi
    jz .next
    movss [rsi + r11*8], xmm1
    mulss xmm0, [ts_neg_one]
    movss [rsi + r11*8 + 4], xmm0
.next:
    inc r11d
    cmp r11d, TS_N
    jb .loop
    ret

; ts_shift_buffer(rax = f32 buffer, rdx = hop) shifts TS_N-hop samples down
; and zeroes the last hop samples.  Clobbers rax, rcx, rsi, rdi.
ts_shift_buffer:
    mov rsi, rax
    lea rsi, [rsi + rdx*4]
    mov rdi, rax
    mov rcx, TS_N
    sub rcx, rdx
    rep movsd
    mov rcx, TS_N
    sub rcx, rdx
    lea rdi, [rax + rcx*4]
    mov rcx, rdx
    xor eax, eax
    rep stosd
    ret

; ---------------------------------------------------------------------------
; phase_vocoder_f32(rdi=in, rsi=in_len, rdx=out, rcx=out_cap, xmm0=ratio,
;                   r8=work, r9d=mode, stack: channels) -> rax out_len or -1
; ---------------------------------------------------------------------------
phase_vocoder_f32:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 264
    mov [rsp + 0], rdi
    mov [rsp + 8], rsi
    mov [rsp + 16], rdx
    mov [rsp + 24], rcx
    mov [rsp + 32], r8
    movss [rsp + 120], xmm0
    mov eax, r9d
    mov [rsp + 48], rax
    mov eax, [rbp + 16]
    mov [rsp + 40], rax

    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .bad
    test r8, r8
    jz .bad
    test rcx, rcx
    jz .bad
    mov rax, [rsp + 48]
    cmp rax, TS_MODE_PV_LOCKED
    ja .bad
    mov rcx, [rsp + 40]
    test rcx, rcx
    jz .bad
    cmp rcx, TS_MAX_CHANNELS
    ja .bad
    mov rax, [rsp + 8]
    test rax, rax
    jz .bad
    xor edx, edx
    div rcx
    test rdx, rdx
    jnz .bad
    cmp rax, 0x7fffffff
    ja .bad
    mov [rsp + 8], rax

    movss xmm0, [rsp + 120]
    ucomiss xmm0, xmm0
    jp .bad
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jbe .bad
    mov eax, 0x40800000             ; 4.0
    movd xmm1, eax
    ucomiss xmm0, xmm1
    ja .bad
    mov eax, 0x3e800000             ; 0.25
    movd xmm1, eax
    ucomiss xmm0, xmm1
    jb .bad

    cvtsi2sd xmm1, qword [rsp + 8]
    cvtss2sd xmm2, [rsp + 120]
    mulsd xmm1, xmm2
    cvttsd2si rax, xmm1
    test rax, rax
    js .bad
    cmp rax, 0x7fffffff
    ja .bad
    mov r11, rax
    mov rcx, [rsp + 40]
    mov rax, [rsp + 24]
    xor edx, edx
    div rcx
    cmp rax, r11
    jbe .lim
    mov rax, r11
.lim:
    mov [rsp + 24], rax
    test rax, rax
    jz .zero

    movsd xmm1, [ts_128]
    cvtss2sd xmm2, [rsp + 120]
    divsd xmm1, xmm2
    cvttsd2si rax, xmm1
    cmp rax, 16
    jae .ha_lo
    mov eax, 16
.ha_lo:
    cmp rax, 64
    jbe .ha_hi
    mov eax, 64
.ha_hi:
    mov [rsp + 56], rax
    cvtsi2ss xmm0, rax
    movss [rsp + 124], xmm0
    cvtsi2sd xmm1, rax
    mulsd xmm1, xmm2
    addsd xmm1, [ts_half_d]
    cvttsd2si rax, xmm1
    test rax, rax
    jnz .hs_nz
    mov eax, 1
.hs_nz:
    cmp rax, 128
    jbe .hs_hi
    mov eax, 128
.hs_hi:
    mov [rsp + 64], rax
    cvtsi2ss xmm0, rax
    movss [rsp + 128], xmm0
    divss xmm0, [rsp + 124]
    movss [rsp + 132], xmm0

    mov rax, [rsp + 32]
    mov [rsp + 72], rax
    lea rcx, [rax + TS_PV_ACC]
    mov [rsp + 80], rcx
    mov rdx, [rsp + 40]
    shl rdx, 10
    lea rcx, [rax + 2048]
    add rcx, rdx
    mov [rsp + 88], rcx             ; norm
    lea rcx, [rax + TS_PV_STATE]
    add rcx, rdx
    mov [rsp + 96], rcx             ; state
    mov rdx, [rsp + 40]
    imul rdx, 2064
    lea rcx, [rax + 3072]
    add rcx, rdx
    mov [rsp + 160], rcx            ; hann
    add rcx, 1024
    mov [rsp + 168], rcx            ; twiddles
    add rcx, 1024
    mov [rsp + 152], rcx            ; shared phase deviation (mode 1)

    mov rdi, [rsp + 160]
    mov rsi, [rsp + 168]
    call ts_build_tables

    mov rax, [rsp + 40]
    shl rax, 10
    shr rax, 2
    mov rdi, [rsp + 80]
    mov rcx, rax
    xor eax, eax
    rep stosd
    mov rdi, [rsp + 88]
    mov ecx, TS_N
    xor eax, eax
    rep stosd

    mov r12, [rsp + 0]
    mov r13, [rsp + 8]
    mov rbx, [rsp + 72]
    mov r14, [rsp + 80]
    mov r15, [rsp + 88]
    mov qword [rsp + 104], 0
    mov qword [rsp + 112], 0

.frame:
    mov rax, [rsp + 112]
    cmp rax, [rsp + 24]
    jae .done
    mov rax, [rsp + 104]
    imul rax, qword [rsp + 56]
    mov [rsp + 200], rax
    mov qword [rsp + 208], 0

.channel:
    mov rcx, [rsp + 8]
    sub rcx, [rsp + 200]
    jle .zero_frame
    cmp rcx, TS_N
    jbe .have_valid
    mov ecx, TS_N
.have_valid:
    mov [rsp + 144], rcx
    mov rax, [rsp + 200]
    imul rax, qword [rsp + 40]
    add rax, [rsp + 208]
    mov rsi, [rsp + 0]
    lea rsi, [rsi + rax*4]
    mov r9, [rsp + 160]
    xor edx, edx
.fill:
    cmp rdx, [rsp + 144]
    jae .fill_tail
    movss xmm0, [rsi]
    mulss xmm0, [r9 + rdx*4]
    movss [rbx + rdx*8], xmm0
    mov dword [rbx + rdx*8 + 4], 0
    mov rax, [rsp + 40]
    lea rsi, [rsi + rax*4]
    inc rdx
    jmp .fill
.fill_tail:
    cmp rdx, TS_N
    jae .fft
    mov dword [rbx + rdx*8], 0
    mov dword [rbx + rdx*8 + 4], 0
    inc rdx
    jmp .fill_tail
.zero_frame:
    mov qword [rsp + 144], 0
    xor edx, edx
    jmp .fill_tail

.fft:
    mov rdi, rbx
    mov esi, TS_N
    mov rdx, [rsp + 168]
    call fft_f32_pow2
    test eax, eax
    jnz .bad

    mov rax, [rsp + 208]
    imul rax, TS_PV_STATE_STRIDE
    add rax, [rsp + 96]
    mov [rsp + 136], rax

    cmp qword [rsp + 104], 0
    je .first_bin_entry
    mov rax, [rsp + 144]
    cmp rax, TS_N
    jb .first_bin_entry
    jmp .advance_setup
.first_bin_entry:
    mov r11d, 1
.first_bin:
    cmp r11d, TS_BINS - 1
    jae .mirror
    movss xmm0, [rbx + r11*8 + 4]
    movss xmm1, [rbx + r11*8]
    call ts_atan2
    mov rdx, [rsp + 136]
    movss [rdx + r11*4], xmm0
    movss [rdx + 520 + r11*4], xmm0
    inc r11d
    jmp .first_bin

.advance_setup:
    mov qword [rsp + 176], 0        ; 1 = compute this channel's deviation
    mov qword [rsp + 184], 0        ; 1 = store it as the shared deviation
    cmp qword [rsp + 48], TS_MODE_PV_LOCKED
    jne .own_dev
    cmp qword [rsp + 208], 0
    je .shared_zero
    jmp .dev_ready
.shared_zero:
    mov qword [rsp + 176], 1
    mov qword [rsp + 184], 1
    jmp .dev_ready
.own_dev:
    mov qword [rsp + 176], 1
.dev_ready:
    mov r11d, 1
.bin:
    cmp r11d, TS_BINS - 1
    jae .mirror
    movss xmm0, [rbx + r11*8]       ; re
    movss xmm1, [rbx + r11*8 + 4]   ; im
    movaps xmm2, xmm0
    mulss xmm2, xmm2
    movaps xmm3, xmm1
    mulss xmm3, xmm3
    addss xmm2, xmm3
    sqrtss xmm6, xmm2               ; magnitude
    movaps xmm0, xmm1               ; y = im
    movss xmm1, [rbx + r11*8]       ; x = re
    call ts_atan2                   ; phi
    mov rdx, [rsp + 136]
    movss xmm1, [rdx + r11*4]       ; previous analysis phase
    movaps xmm3, xmm0
    subss xmm0, xmm1
    movss [rdx + r11*4], xmm3
    cvtsi2ss xmm4, r11d
    mulss xmm4, [rsp + 124]
    mulss xmm4, [ts_two_pi_over_n]
    subss xmm0, xmm4
    call ts_wrap
    cmp qword [rsp + 176], 0
    je .use_shared
    cmp qword [rsp + 184], 0
    je .advance
    mov rdx, [rsp + 152]
    movss [rdx + r11*4], xmm0
    jmp .advance
.use_shared:
    mov rdx, [rsp + 152]
    movss xmm0, [rdx + r11*4]
.advance:
    cvtsi2ss xmm4, r11d
    mulss xmm4, [rsp + 128]
    mulss xmm4, [ts_two_pi_over_n]
    mulss xmm0, [rsp + 132]
    addss xmm0, xmm4
    mov rdx, [rsp + 136]
    addss xmm0, [rdx + 520 + r11*4]
    call ts_wrap
    mov rdx, [rsp + 136]
    movss [rdx + 520 + r11*4], xmm0
    call ts_sincos
    mulss xmm0, xmm6
    mulss xmm1, xmm6
    movss [rbx + r11*8], xmm1
    movss [rbx + r11*8 + 4], xmm0
    inc r11d
    jmp .bin

.mirror:
    mov r11d, 1
.mir:
    cmp r11d, TS_BINS - 1
    jae .ifft
    mov eax, [rbx + r11*8]
    mov edx, [rbx + r11*8 + 4]
    mov ecx, TS_N
    sub ecx, r11d
    mov [rbx + rcx*8], eax
    xor edx, 0x80000000
    mov [rbx + rcx*8 + 4], edx
    inc r11d
    jmp .mir

.ifft:
    mov rdi, rbx
    mov esi, TS_N
    mov rdx, [rsp + 168]
    call ifft_f32_pow2
    test eax, eax
    jnz .bad

    mov rax, [rsp + 208]
    shl rax, 10
    add rax, [rsp + 80]
    mov r14, rax
    mov r9, [rsp + 160]
    mov rcx, [rsp + 144]
    xor edx, edx
.ola:
    cmp rdx, rcx
    jae .ola_done
    movss xmm0, [rbx + rdx*8]
    mulss xmm0, [r9 + rdx*4]
    addss xmm0, [r14 + rdx*4]
    movss [r14 + rdx*4], xmm0
    cmp qword [rsp + 208], 0
    jne .ola_next
    movss xmm1, [r9 + rdx*4]
    mulss xmm1, xmm1
    addss xmm1, [r15 + rdx*4]
    movss [r15 + rdx*4], xmm1
.ola_next:
    inc rdx
    jmp .ola
.ola_done:
    inc qword [rsp + 208]
    mov rax, [rsp + 208]
    cmp rax, [rsp + 40]
    jb .channel

    mov rcx, [rsp + 24]
    sub rcx, [rsp + 112]
    cmp rcx, [rsp + 64]
    jbe .flush_cnt
    mov rcx, [rsp + 64]
.flush_cnt:
    xor edx, edx
.flush:
    cmp rdx, rcx
    jae .shift
    movss xmm1, [r15 + rdx*4]
    xorps xmm2, xmm2
    ucomiss xmm1, xmm2
    jbe .flush_zero
    xor r8, r8
.flush_ch:
    cmp r8, [rsp + 40]
    jae .flush_next
    mov rax, r8
    shl rax, 10
    add rax, [rsp + 80]
    movss xmm0, [rax + rdx*4]
    divss xmm0, xmm1
    mov rax, [rsp + 112]
    add rax, rdx
    imul rax, qword [rsp + 40]
    add rax, r8
    mov rsi, [rsp + 16]
    movss [rsi + rax*4], xmm0
    inc r8
    jmp .flush_ch
.flush_zero:
    xor r8, r8
.flush_zch:
    cmp r8, [rsp + 40]
    jae .flush_next
    mov rax, [rsp + 112]
    add rax, rdx
    imul rax, qword [rsp + 40]
    add rax, r8
    mov rsi, [rsp + 16]
    mov dword [rsi + rax*4], 0
    inc r8
    jmp .flush_zch
.flush_next:
    inc rdx
    jmp .flush

.shift:
    xor r8, r8
.shift_ch:
    cmp r8, [rsp + 40]
    jae .shift_norm
    mov rax, r8
    shl rax, 10
    add rax, [rsp + 80]
    mov rdx, [rsp + 64]
    call ts_shift_buffer
    inc r8
    jmp .shift_ch
.shift_norm:
    mov rax, [rsp + 88]
    mov rdx, [rsp + 64]
    call ts_shift_buffer
    mov rax, [rsp + 64]
    add [rsp + 112], rax
    inc qword [rsp + 104]
    jmp .frame

.done:
    mov rax, [rsp + 24]
    imul rax, qword [rsp + 40]
    jmp .out
.zero:
    xor eax, eax
    jmp .out
.bad:
    mov rax, TS_EINVAL
.out:
    add rsp, 264
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; ---------------------------------------------------------------------------
; wsola_f32(rdi=in, rsi=in_len, rdx=out, rcx=out_cap, xmm0=ratio, r8=work,
;           r9d=channels) -> rax out_len or -1
; ---------------------------------------------------------------------------
wsola_f32:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 264
    mov [rsp + 0], rdi
    mov [rsp + 8], rsi
    mov [rsp + 16], rdx
    mov [rsp + 24], rcx
    mov [rsp + 32], r8
    movss [rsp + 120], xmm0
    mov eax, r9d
    mov [rsp + 40], rax

    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .bad
    test r8, r8
    jz .bad
    test rcx, rcx
    jz .bad
    mov rcx, [rsp + 40]
    test rcx, rcx
    jz .bad
    cmp rcx, TS_MAX_CHANNELS
    ja .bad
    mov rax, [rsp + 8]
    test rax, rax
    jz .bad
    xor edx, edx
    div rcx
    test rdx, rdx
    jnz .bad
    cmp rax, 0x7fffffff
    ja .bad
    mov [rsp + 8], rax

    movss xmm0, [rsp + 120]
    ucomiss xmm0, xmm0
    jp .bad
    xorps xmm1, xmm1
    ucomiss xmm0, xmm1
    jbe .bad
    mov eax, 0x40800000
    movd xmm1, eax
    ucomiss xmm0, xmm1
    ja .bad
    mov eax, 0x3e800000
    movd xmm1, eax
    ucomiss xmm0, xmm1
    jb .bad

    cvtsi2sd xmm1, qword [rsp + 8]
    cvtss2sd xmm2, [rsp + 120]
    mulsd xmm1, xmm2
    cvttsd2si rax, xmm1
    test rax, rax
    js .bad
    cmp rax, 0x7fffffff
    ja .bad
    mov r11, rax
    mov rcx, [rsp + 40]
    mov rax, [rsp + 24]
    xor edx, edx
    div rcx
    cmp rax, r11
    jbe .lim
    mov rax, r11
.lim:
    mov [rsp + 24], rax
    test rax, rax
    jz .zero

    movsd xmm1, [ts_128]
    cvtss2sd xmm2, [rsp + 120]
    divsd xmm1, xmm2
    cvttsd2si rax, xmm1
    cmp rax, 16
    jae .ha_lo
    mov eax, 16
.ha_lo:
    cmp rax, 64
    jbe .ha_hi
    mov eax, 64
.ha_hi:
    mov [rsp + 56], rax
    cvtsi2ss xmm0, rax
    movss [rsp + 124], xmm0
    cvtsi2sd xmm1, rax
    mulsd xmm1, xmm2
    addsd xmm1, [ts_half_d]
    cvttsd2si rax, xmm1
    test rax, rax
    jnz .hs_nz
    mov eax, 1
.hs_nz:
    cmp rax, 128
    jbe .hs_hi
    mov eax, 128
.hs_hi:
    mov [rsp + 64], rax

    mov rax, [rsp + 32]
    mov [rsp + 72], rax             ; accumulator base
    mov rdx, [rsp + 40]
    shl rdx, 10
    lea rcx, [rax + rdx]
    mov [rsp + 80], rcx             ; norm
    lea rcx, [rcx + 1024]
    mov [rsp + 240], rcx            ; hann
    mov rdi, rcx
    xor esi, esi
    call ts_build_tables

    mov rax, [rsp + 40]
    shl rax, 10
    shr rax, 2
    mov rdi, [rsp + 72]
    mov rcx, rax
    xor eax, eax
    rep stosd
    mov rdi, [rsp + 80]
    mov ecx, TS_N
    xor eax, eax
    rep stosd

    mov r12, [rsp + 0]
    mov r13, [rsp + 8]
    mov r14, [rsp + 72]
    mov r15, [rsp + 80]
    mov qword [rsp + 104], 0
    mov qword [rsp + 112], 0
    mov qword [rsp + 152], 0

.frame:
    mov rax, [rsp + 112]
    cmp rax, [rsp + 24]
    jae .done
    mov rax, [rsp + 104]
    imul rax, qword [rsp + 56]
    mov [rsp + 168], rax
    cmp qword [rsp + 104], 0
    jne .search
    xor eax, eax
    jmp .have_a

.search:
    mov rax, TS_N
    sub rax, [rsp + 64]
    mov [rsp + 160], rax            ; L = TS_N - Hs
    mov rax, [rsp + 152]
    add rax, [rsp + 64]
    mov [rsp + 176], rax            ; template = prev_a + Hs
    mov eax, 0x7f800000
    movd xmm0, eax
    movss [rsp + 184], xmm0
    mov rax, [rsp + 168]
    mov [rsp + 192], rax            ; best starts at d = 0
    mov qword [rsp + 208], 0
    mov qword [rsp + 216], 0
.eval_next:
    mov r8, [rsp + 208]
    mov r9, [rsp + 216]
    test r8, r8
    jz .eval_zero_d
    mov edx, r8d
    neg edx
    test r9, r9
    jz .eval_have_d
    neg edx
    jmp .eval_have_d
.eval_zero_d:
    xor edx, edx
.eval_have_d:
    movsxd rdx, edx
    mov rax, [rsp + 168]
    add rax, rdx
    test rax, rax
    js .eval_advance
    mov [rsp + 200], rax
    xorps xmm0, xmm0
    movss [rsp + 224], xmm0
    mov qword [rsp + 232], 0
.eval_j:
    mov rax, [rsp + 232]
    cmp rax, [rsp + 160]
    jae .eval_cost
    mov rcx, [rsp + 176]
    add rcx, rax
    mov rdx, [rsp + 200]
    add rdx, rax
    xor r8, r8
.eval_ch:
    cmp r8, [rsp + 40]
    jae .eval_next_j
    xorps xmm1, xmm1
    cmp rcx, [rsp + 8]
    jae .eval_t_done
    mov r9, rcx
    imul r9, qword [rsp + 40]
    add r9, r8
    mov rsi, [rsp + 0]
    movss xmm1, [rsi + r9*4]
.eval_t_done:
    xorps xmm2, xmm2
    cmp rdx, [rsp + 8]
    jae .eval_c_done
    mov r9, rdx
    imul r9, qword [rsp + 40]
    add r9, r8
    mov rsi, [rsp + 0]
    movss xmm2, [rsi + r9*4]
.eval_c_done:
    subss xmm1, xmm2
    mulss xmm1, xmm1
    addss xmm1, [rsp + 224]
    movss [rsp + 224], xmm1
    inc r8
    jmp .eval_ch
.eval_next_j:
    inc qword [rsp + 232]
    jmp .eval_j
.eval_cost:
    movss xmm0, [rsp + 224]
    ucomiss xmm0, [rsp + 184]
    jae .eval_advance
    movss [rsp + 184], xmm0
    mov rax, [rsp + 200]
    mov [rsp + 192], rax
.eval_advance:
    mov r8, [rsp + 208]
    mov r9, [rsp + 216]
    test r8, r8
    jnz .seq_nonzero
    mov r8, 1
    mov r9, 0
    jmp .seq_store
.seq_nonzero:
    test r9, r9
    jnz .seq_next_mag
    mov r9, 1
    jmp .seq_store
.seq_next_mag:
    inc r8
    cmp r8, TS_SEARCH
    ja .search_done
    mov r9, 0
.seq_store:
    mov [rsp + 208], r8
    mov [rsp + 216], r9
    jmp .eval_next
.search_done:
    mov rax, [rsp + 192]

.have_a:
    test rax, rax
    jns .a_ok
    xor eax, eax
.a_ok:
    mov [rsp + 152], rax
    mov [rsp + 200], rax
    mov rcx, [rsp + 8]
    sub rcx, rax
    jle .no_valid
    cmp rcx, TS_N
    jbe .valid
    mov ecx, TS_N
.valid:
    mov [rsp + 248], rcx
    jmp .ola_start
.no_valid:
    mov qword [rsp + 248], 0

.ola_start:
    mov r9, [rsp + 240]
    xor edx, edx
.ola:
    cmp rdx, [rsp + 248]
    jae .flush
    movss xmm3, [r9 + rdx*4]
    addss xmm3, [r15 + rdx*4]
    movss [r15 + rdx*4], xmm3
    movss xmm3, [r9 + rdx*4]
    mov rax, [rsp + 200]
    add rax, rdx
    imul rax, qword [rsp + 40]
    mov rsi, [rsp + 0]
    lea rsi, [rsi + rax*4]
    xor r8, r8
.ola_ch:
    cmp r8, [rsp + 40]
    jae .ola_next
    movss xmm0, [rsi + r8*4]
    mulss xmm0, xmm3
    mov rax, r8
    shl rax, 10
    add rax, [rsp + 72]
    addss xmm0, [rax + rdx*4]
    movss [rax + rdx*4], xmm0
    inc r8
    jmp .ola_ch
.ola_next:
    inc rdx
    jmp .ola

.flush:
    mov rcx, [rsp + 24]
    sub rcx, [rsp + 112]
    cmp rcx, [rsp + 64]
    jbe .flush_cnt
    mov rcx, [rsp + 64]
.flush_cnt:
    xor edx, edx
.flush_loop:
    cmp rdx, rcx
    jae .shift
    movss xmm1, [r15 + rdx*4]
    xorps xmm2, xmm2
    ucomiss xmm1, xmm2
    jbe .flush_zero
    xor r8, r8
.flush_ch:
    cmp r8, [rsp + 40]
    jae .flush_next
    mov rax, r8
    shl rax, 10
    add rax, [rsp + 72]
    movss xmm0, [rax + rdx*4]
    divss xmm0, xmm1
    mov rax, [rsp + 112]
    add rax, rdx
    imul rax, qword [rsp + 40]
    add rax, r8
    mov rsi, [rsp + 16]
    movss [rsi + rax*4], xmm0
    inc r8
    jmp .flush_ch
.flush_zero:
    xor r8, r8
.flush_zch:
    cmp r8, [rsp + 40]
    jae .flush_next
    mov rax, [rsp + 112]
    add rax, rdx
    imul rax, qword [rsp + 40]
    add rax, r8
    mov rsi, [rsp + 16]
    mov dword [rsi + rax*4], 0
    inc r8
    jmp .flush_zch
.flush_next:
    inc rdx
    jmp .flush_loop

.shift:
    xor r8, r8
.shift_ch:
    cmp r8, [rsp + 40]
    jae .shift_norm
    mov rax, r8
    shl rax, 10
    add rax, [rsp + 72]
    mov rdx, [rsp + 64]
    call ts_shift_buffer
    inc r8
    jmp .shift_ch
.shift_norm:
    mov rax, [rsp + 80]
    mov rdx, [rsp + 64]
    call ts_shift_buffer
    mov rax, [rsp + 64]
    add [rsp + 112], rax
    inc qword [rsp + 104]
    jmp .frame

.done:
    mov rax, [rsp + 24]
    imul rax, qword [rsp + 40]
    jmp .out
.zero:
    xor eax, eax
    jmp .out
.bad:
    mov rax, TS_EINVAL
.out:
    add rsp, 264
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; ---------------------------------------------------------------------------
; Small read-only scalar constants (no tables, no writeable data).
; ---------------------------------------------------------------------------
section '.rodata' align 16

ts_two_pi_over_n: dd 0x3CC90FDB          ; 2*pi/256
ts_one:          dd 0x3F800000
ts_half:         dd 0x3F000000
ts_neg_one:      dd 0xBF800000
ts_half_pi:      dd 0x3FC90FDB
ts_pi:           dd 0x40490FDB
ts_neg_pi:       dd 0xC0490FDB
ts_two_pi:       dd 0x40C90FDB
ts_two_over_pi:  dd 0x3F22F983

ts_atan_c1: dd 0x3F7FF1B6               ; 0.9998660
ts_atan_c2: dd 0xBEA9216B               ; -0.3302995
ts_atan_c3: dd 0x3E3872B2               ; 0.1801410
ts_atan_c4: dd 0xBDAE51B0               ; -0.0851330
ts_atan_c5: dd 0x3CAAAC7A               ; 0.0208351

ts_sin_3: dd 0xBE2AAAAB                 ; -1/6
ts_sin_5: dd 0x3C088889                 ; 1/120
ts_sin_7: dd 0xB9500D01                 ; -1/5040
ts_sin_9: dd 0x3623425F                 ; 1/362880
ts_cos_2: dd 0xBF000000                 ; -1/2
ts_cos_4: dd 0x3D2AAAAB                 ; 1/24
ts_cos_6: dd 0xBA2AAAAB                 ; -1/720
ts_cos_8: dd 0x37D00D01                 ; 1/40320

ts_128:    dq 0x4060000000000000        ; 128.0
ts_half_d: dq 0x3FE0000000000000        ; 0.5
