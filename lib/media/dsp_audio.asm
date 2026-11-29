; dsp_audio.asm - first-party float32 audio mixer and polyphase resampler.
;
; Everything here is caller-buffer based: no heap, no allocator, no libc.
; Public routines follow the repository convention RDI, RSI, RDX, RCX, R8,
; R9 for arguments, RBX/RBP/R12-R15 preserved, result in RAX.  SSE2 is the
; only vector ISA used.  MXCSR is caller-managed: this module never changes
; it.  With FTZ/DAZ enabled, denormal stream samples are flushed by the CPU;
; with exceptions unmasked, the caller is responsible for masking them.
;
; ---------------------------------------------------------------------------
; Mixer
;
; Interleaved float32 stereo frames (L,R).  Each stream is a caller-owned
; 48-byte record:
;     +0  qword  source pointer        (advanced by mix_process)
;     +8  qword  frames remaining      (decremented by mix_process)
;     +16 f32    current gain
;     +20 f32    unmuted target gain
;     +24 f32    per-frame gain step
;     +28 u32    ramp frames remaining
;     +32 u32    flags: bit0 mute, bit1 enabled
;     +36 u32    reserved (zero)
;     +40 qword  frames consumed by this stream (monotone counter)
;
; Mixer state is 24 bytes:
;     +0  qword  pointer to stream array
;     +8  u32    stream count
;     +12 f32    output ceiling (limiter threshold, >0)
;     +16 qword  total frames produced by mix_process
;
; mix_process always writes exactly the requested number of output frames
; (silence when no stream contributes) and accounts every consumed stream
; frame in both ST_LEFT and ST_DONE.  A stream with bit1 clear is inert and
; consumes nothing.  gain arguments are raw float32 bit patterns; 0.0 is a
; genuine zero gain, not a default.  Gain changes are linear per-frame ramps,
; so there is no sample discontinuity; a ramp of zero frames snaps
; immediately.  Mute is bit0: with a ramp it fades to zero, without a ramp it
; is immediate.  After summing, non-finite values (NaN/Inf) are replaced with
; zero and a soft-knee limiter maps the signal into [-limit, +limit].  Below
; knee = 0.75*limit the signal is untouched.  Above it,
; u = (|x|-knee)/(limit-knee), saturated with a tanh-like rational
; u*(27+u^2)/(27+9*u^2), then clamped to limit.
;
; ---------------------------------------------------------------------------
; Polyphase windowed-sinc resampler
;
; One rs_state per channel.  Coefficient table layout is caller-owned and
; float32: coef[phase][tap], phase in 0..P-1, tap in 0..T-1, stored as P
; contiguous rows of T floats.  An output at 32.32 position i+f uses row
; p = floor(f*P), and tap j multiplies the input sample at index i-j, so
; output = sum_j c[p][j]*x[i-j].  To approximate x(i + p/P - T/2) (constant
; group delay T/2 input frames, continuous as the position advances) a caller
; designs c[p][j] = h(j - d_p) with d_p = T/2 - p/P, e.g. h(t) = w(t)*sinc(t)
; for a windowed sinc, or h(t) = max(0, 1-|t|) for linear interpolation with
; T = 2.  Every row must sum to 1 for unity DC gain.
;
; rs_state (72 bytes, caller-owned):
;     +0  qword  coefficient pointer
;     +8  qword  history ring pointer (CAP float32 samples)
;     +16 u32    CAP
;     +20 u32    P
;     +24 u32    T
;     +28 f32    current ratio (input frames per output frame)
;     +32 f32    target ratio
;     +36 f32    max ratio change per output frame (bounded correction)
;     +40 qword  32.32 fixed-point position of next output, absolute samples
;     +48 qword  total input frames pushed
;     +56 qword  total output frames produced
;     +64 u32    flags (reserved, zero)
;     +68 u32    reserved
;
; rs_init(state, coef, hist, phases, taps, cap) validates cap >= taps >= 1 and
; phases >= 1, clears the position to taps-1 and sets ratio 1.0.  Streaming is
; push then pull: rs_push(state, src, frames) copies as many frames as the ring
; can hold without destroying history needed by the next output and returns the
; accepted count; rs_pull(state, dst, max_frames) emits mono float32 output and
; returns the produced count.  Start-up latency is T-1 input frames.
;
; rs_set_ratio(state, target_bits, maxcorr_bits) supplies rate control.  Target
; and correction are float32 bit patterns; zero maxcorr keeps the old bound.
; Targets are clamped to [1/256, 256] and max correction to [2^-16, 1].  The
; current ratio moves toward the target by at most maxcorr per output frame,
; which bounds pitch/rate slewing.  The 32.32 position and input counter are
; renormalised together by whole ring capacities before they approach 2^31
; samples, so long-running states do not wrap or lose history.
;
; With S source states each having C channel instances, producing F output
; frames costs O(SCFT) multiply-adds (S sources * C channels * F frames * T
; taps).  History storage is O(S*C*CAP) floats, i.e. O(SCT) when CAP is sized
; to the tap count.  CAP must be >= T; it also determines how far output may
; lag input (rs_push stops accepting when the next output's history would be
; overwritten).
;
; rs_design_kaiser(coef, phases, taps, cutoff, beta) fills a coefficient table
; in exactly that convention with a Kaiser-windowed sinc (J. F. Kaiser,
; "Nonrecursive digital filter design using the I0-sinh window function",
; Proc. IEEE ISCAS 1974; the polyphase bandlimited-interpolation layout of
; J. O. Smith, "Digital Audio Resampling", CCRMA):
;     h(t) = sinc(fc*t) * I0(beta*sqrt(1 - (2t/T)^2))    for |t| < T/2
; with sinc(x) = sin(pi x)/(pi x), fc the cutoff as a fraction of the input
; Nyquist frequency, and each row then scaled to sum to exactly 1 in double
; precision before rounding to float32 (unity DC gain; fc and I0(beta) cancel
; in the normalisation).  The stopband attenuation is A ~ beta/0.1102 + 8.7 dB
; and the transition width (A - 8)/(2.285 (T - 1)) rad/sample (Oppenheim &
; Schafer, Discrete-Time Signal Processing, sec. 7.6).  I0 is the power series
; sum ((x/2)^k / k!)^2, summed until a term no longer changes the double sum.
; O(P*T) sin evaluations; no other memory.
;

format ELF64
use64

include 'defs.inc'

public mix_init
public mix_stream_init
public mix_stream_set_gain
public mix_stream_set_mute
public mix_process
public rs_init
public rs_push
public rs_pull
public rs_set_ratio
public rs_design_kaiser

extrn f64_sin

AUDIO_STREAM_SIZE = 48
ST_SRC            = 0
ST_LEFT           = 8
ST_GAIN           = 16
ST_TARGET         = 20
ST_STEP           = 24
ST_RAMP           = 28
ST_FLAGS          = 32
ST_DONE           = 40

MIX_STREAMS       = 0
MIX_COUNT         = 8
MIX_LIMIT         = 12
MIX_FRAMES        = 16
MIX_SIZE          = 24

RS_COEF           = 0
RS_HIST           = 8
RS_CAP            = 16
RS_PHASES         = 20
RS_TAPS           = 24
RS_RATIO          = 28
RS_TARGET         = 32
RS_MAXCORR        = 36
RS_POS            = 40
RS_INCOUNT        = 48
RS_OUTCOUNT       = 56
RS_FLAGS          = 64
RS_SIZE           = 72

section '.text' executable

; ---------------------------------------------------------------- mixer ----
; mix_init(rdi=state, rsi=streams, edx=count, ecx=limit bits) -> rax=0/1
mix_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    mov [rdi + MIX_STREAMS], rsi
    mov [rdi + MIX_COUNT], edx
    mov qword [rdi + MIX_FRAMES], 0
    mov eax, ecx
    test eax, eax
    jz .default_limit
    movd xmm0, eax
    ; reject NaN, Inf, <=0, >16
    movd eax, xmm0
    and eax, 0x7f800000
    cmp eax, 0x7f800000
    je .default_limit
    movd eax, xmm0
    test eax, eax
    jz .default_limit
    test eax, 0x80000000
    jnz .default_limit
    comiss xmm0, [c_16]
    ja .default_limit
    comiss xmm0, [c_small_limit]
    jb .default_limit
    movss [rdi + MIX_LIMIT], xmm0
    xor eax, eax
    ret
.default_limit:
    mov eax, [c_one_bits]
    mov [rdi + MIX_LIMIT], eax
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; mix_stream_init(rdi=stream, rsi=src, rdx=frames, ecx=gain bits) -> rax=0
mix_stream_init:
    test rdi, rdi
    jz .bad
    mov [rdi + ST_SRC], rsi
    mov [rdi + ST_LEFT], rdx
    mov eax, ecx
    mov [rdi + ST_GAIN], eax
    mov [rdi + ST_TARGET], eax
    mov dword [rdi + ST_STEP], 0
    mov dword [rdi + ST_RAMP], 0
    mov dword [rdi + ST_FLAGS], 2
    mov dword [rdi + ST_FLAGS + 4], 0
    mov qword [rdi + ST_DONE], 0
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; Internal: rdi=stream, r8d=effective target bits, edx=ramp frames.
; Recomputes ST_STEP from the current gain without changing ST_TARGET.
; Clobbers xmm0-xmm2.
mix_retarget:
    mov [rdi + ST_RAMP], edx
    movss xmm0, [rdi + ST_GAIN]
    movd xmm1, r8d
    test edx, edx
    jz .snap
    subss xmm1, xmm0
    cvtsi2ss xmm2, edx
    divss xmm1, xmm2
    movss [rdi + ST_STEP], xmm1
    ret
.snap:
    movss [rdi + ST_GAIN], xmm1
    mov dword [rdi + ST_STEP], 0
    ret

; mix_stream_set_gain(rdi=stream, esi=target bits, edx=ramp frames) -> rax=0
mix_stream_set_gain:
    test rdi, rdi
    jz .bad
    mov r8d, esi
    ; clamp non-finite/negative targets to zero, huge to +16
    mov eax, r8d
    and eax, 0x7f800000
    cmp eax, 0x7f800000
    jne .finite
    xor r8d, r8d
    jmp .store
.finite:
    test r8d, 0x80000000
    jz .positive
    xor r8d, r8d
    jmp .store
.positive:
    movd xmm0, r8d
    comiss xmm0, [c_16]
    jbe .store
    mov r8d, [c_16_bits]
.store:
    mov [rdi + ST_TARGET], r8d
    test dword [rdi + ST_FLAGS], 1
    jz .gain_unmuted
    xor r8d, r8d
.gain_unmuted:
    call mix_retarget
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; mix_stream_set_mute(rdi=stream, esi=mute, edx=ramp frames) -> rax=0
mix_stream_set_mute:
    test rdi, rdi
    jz .bad
    test esi, esi
    jz .unmute
    or dword [rdi + ST_FLAGS], 1
    xor r8d, r8d
    call mix_retarget
    xor eax, eax
    ret
.unmute:
    and dword [rdi + ST_FLAGS], 0xfffffffe
    mov r8d, [rdi + ST_TARGET]
    call mix_retarget
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; mix_process(rdi=state, rsi=out, rdx=frames) -> rax=0/1
mix_process:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .ok
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx

    ; clear output (frames*2 floats)
    mov rcx, rdx
    shl rcx, 1
    xorps xmm0, xmm0
    xor rdx, rdx
.clear4:
    lea rax, [rdx + 4]
    cmp rax, rcx
    ja .clear_tail
    movups [r13 + rdx*4], xmm0
    add rdx, 4
    jmp .clear4
.clear_tail:
    cmp rdx, rcx
    jae .clear_done
    movss [r13 + rdx*4], xmm0
    inc rdx
    jmp .clear_tail
.clear_done:

    ; limiter parameters in xmm12-xmm15
    movss xmm12, [r12 + MIX_LIMIT]
    xorps xmm0, xmm0
    comiss xmm12, xmm0
    ja .limit_ok
    movss xmm12, [c_one]
.limit_ok:
    shufps xmm12, xmm12, 0
    movaps xmm13, xmm12
    mulps xmm13, [c_0_75x4]
    movaps xmm14, xmm12
    subps xmm14, xmm13
    movaps xmm15, [c_onex4]
    divps xmm15, xmm14

    mov r9, [r12 + MIX_STREAMS]
    xor r8d, r8d
.stream_loop:
    cmp r8d, [r12 + MIX_COUNT]
    jae .streams_done
    mov rax, r8
    imul rax, AUDIO_STREAM_SIZE
    add rax, r9
    mov rbx, rax
    mov eax, [rbx + ST_FLAGS]
    test eax, 2
    jz .next_stream
    mov r11, [rbx + ST_LEFT]
    test r11, r11
    jz .next_stream

    mov r10, r14
    cmp r11, r10
    cmovb r10, r11

    movss xmm3, [rbx + ST_GAIN]
    movss xmm2, [rbx + ST_STEP]
    mov ecx, [rbx + ST_RAMP]
    xorps xmm4, xmm4
    test eax, 1
    jnz .eff_ready
    movss xmm4, [rbx + ST_TARGET]
.eff_ready:
    test ecx, ecx
    jnz .ramp_live
    movaps xmm3, xmm4
    xorps xmm2, xmm2
.ramp_live:
    mov rsi, [rbx + ST_SRC]
    mov rdi, r13
    mov rdx, r10
.sample_loop:
    test rdx, rdx
    jz .sample_done
    movlps xmm0, [rsi]
    movaps xmm1, xmm3
    shufps xmm1, xmm1, 0
    mulps xmm0, xmm1
    movlps xmm5, [rdi]
    addps xmm5, xmm0
    movlps [rdi], xmm5
    test ecx, ecx
    jz .no_ramp
    addss xmm3, xmm2
    dec ecx
    jnz .no_ramp
    movaps xmm3, xmm4
.no_ramp:
    add rsi, 8
    add rdi, 8
    dec rdx
    jmp .sample_loop
.sample_done:
    mov [rbx + ST_SRC], rsi
    sub [rbx + ST_LEFT], r10
    movss [rbx + ST_GAIN], xmm3
    mov [rbx + ST_RAMP], ecx
    add [rbx + ST_DONE], r10
.next_stream:
    inc r8d
    jmp .stream_loop
.streams_done:
    add [r12 + MIX_FRAMES], r14

    ; sanitize NaN/Inf then soft-limit, four floats at a time
    mov r15, r14
    shl r15, 1
    xor rdx, rdx
.limit4:
    lea rax, [rdx + 4]
    cmp rax, r15
    ja .limit_tail
    movups xmm0, [r13 + rdx*4]
    movaps xmm1, xmm0
    andps xmm1, [expmask16]
    cmpeqps xmm1, [infvec16]
    andnps xmm1, xmm0
    movaps xmm0, xmm1
    ; soft limiter
    movaps xmm1, xmm0
    andps xmm1, [absmask16]
    movaps xmm2, xmm13
    cmpltps xmm2, xmm1                  ; knee < |x|
    movaps xmm3, xmm1
    subps xmm3, xmm13
    mulps xmm3, xmm15
    minps xmm3, [c8x4]
    movaps xmm4, xmm3
    mulps xmm4, xmm3                    ; u^2
    movaps xmm5, xmm3
    mulps xmm5, xmm4
    movaps xmm6, xmm3
    mulps xmm6, [c27x4]
    addps xmm5, xmm6                    ; 27u + u^3
    movaps xmm6, xmm4
    mulps xmm6, [c9x4]
    addps xmm6, [c27x4]                 ; 27 + 9u^2
    divps xmm5, xmm6
    mulps xmm5, xmm14
    addps xmm5, xmm13
    minps xmm5, xmm12
    movaps xmm6, xmm0
    andps xmm6, [signmask16]
    orps xmm5, xmm6
    andps xmm5, xmm2
    andnps xmm2, xmm0
    orps xmm5, xmm2
    movups [r13 + rdx*4], xmm5
    add rdx, 4
    jmp .limit4
.limit_tail:
    cmp rdx, r15
    jae .done
    movss xmm0, [r13 + rdx*4]
    movd eax, xmm0
    and eax, 0x7f800000
    cmp eax, 0x7f800000
    jne .scalar_finite
    xorps xmm0, xmm0
    jmp .scalar_store
.scalar_finite:
    movaps xmm1, xmm0
    andps xmm1, [absmask16]
    comiss xmm1, xmm13
    jbe .scalar_store
    subss xmm1, xmm13
    mulss xmm1, xmm15
    minss xmm1, [c_8]
    movaps xmm2, xmm1
    mulss xmm2, xmm2
    movaps xmm3, xmm1
    mulss xmm3, xmm2
    movaps xmm4, xmm1
    mulss xmm4, [c_27]
    addss xmm3, xmm4
    movaps xmm4, xmm2
    mulss xmm4, [c_9]
    addss xmm4, [c_27]
    divss xmm3, xmm4
    mulss xmm3, xmm14
    addss xmm3, xmm13
    minss xmm3, xmm12
    movaps xmm4, xmm0
    andps xmm4, [signmask16]
    orps xmm3, xmm4
    movaps xmm0, xmm3
.scalar_store:
    movss [r13 + rdx*4], xmm0
    inc rdx
    jmp .limit_tail
.done:
    xor eax, eax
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
    mov eax, 1
    ret

section '.rodata' align 16
align 16
c_one:        dd 1.0
c_16:         dd 16.0
c_small_limit: dd 0.01
c_8:          dd 8.0
c_9:          dd 9.0
c_27:         dd 27.0
align 16
c_one_bits:   dd 0x3f800000
c_16_bits:    dd 0x41800000
align 16
c8x4:         dd 8.0, 8.0, 8.0, 8.0
c9x4:         dd 9.0, 9.0, 9.0, 9.0
c27x4:        dd 27.0, 27.0, 27.0, 27.0
c_onex4:      dd 1.0, 1.0, 1.0, 1.0
c_0_75x4:     dd 0.75, 0.75, 0.75, 0.75
align 16
expmask16:    dd 0x7f800000, 0x7f800000, 0x7f800000, 0x7f800000
infvec16:     dd 0x7f800000, 0x7f800000, 0x7f800000, 0x7f800000
absmask16:    dd 0x7fffffff, 0x7fffffff, 0x7fffffff, 0x7fffffff
signmask16:   dd 0x80000000, 0x80000000, 0x80000000, 0x80000000

section '.text' executable

; ------------------------------------------------------------ resampler ----
; rs_init(rdi=state, rsi=coef, rdx=hist, ecx=phases, r8d=taps, r9d=cap)
rs_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    test ecx, ecx
    jz .bad
    test r8d, r8d
    jz .bad
    test r9d, r9d
    jz .bad
    cmp r9d, r8d
    jb .bad
    mov [rdi + RS_COEF], rsi
    mov [rdi + RS_HIST], rdx
    mov [rdi + RS_CAP], r9d
    mov [rdi + RS_PHASES], ecx
    mov [rdi + RS_TAPS], r8d
    mov eax, [c_one_bits]
    mov [rdi + RS_RATIO], eax
    mov [rdi + RS_TARGET], eax
    mov eax, [c_corr_default_bits]
    mov [rdi + RS_MAXCORR], eax
    mov eax, r8d
    dec eax
    shl rax, 32
    mov [rdi + RS_POS], rax
    mov qword [rdi + RS_INCOUNT], 0
    mov qword [rdi + RS_OUTCOUNT], 0
    mov dword [rdi + RS_FLAGS], 0
    mov dword [rdi + RS_FLAGS + 4], 0
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; rs_push(rdi=state, rsi=src, rdx=frames) -> rax accepted frames
rs_push:
    test rdi, rdi
    jz .zero
    test rdx, rdx
    jz .zero
    test rsi, rsi
    jz .zero
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx

    ; max_allowed = (pos>>32) + cap - taps + 1
    mov rbx, [r12 + RS_POS]
    shr rbx, 32
    mov eax, [r12 + RS_CAP]
    add rbx, rax
    mov eax, [r12 + RS_TAPS]
    sub rbx, rax
    inc rbx
    sub rbx, [r12 + RS_INCOUNT]
    jbe .none
    mov r15, r14
    cmp r15, rbx
    cmova r15, rbx                 ; accepted = min(frames, room)
    ; ring index = in_count % cap
    mov rax, [r12 + RS_INCOUNT]
    xor edx, edx
    mov ecx, [r12 + RS_CAP]
    div rcx
    mov rbx, rdx                   ; index
    mov r14, r15                   ; remaining to copy
    mov rsi, r13
    mov rdi, [r12 + RS_HIST]
    lea rdi, [rdi + rbx*4]
.copy:
    test r14, r14
    jz .copied
    mov ecx, [r12 + RS_CAP]
    sub rcx, rbx                   ; room to end of ring
    cmp rcx, r14
    cmova rcx, r14
    sub r14, rcx
    rep movsd
    xor ebx, ebx
    mov rdi, [r12 + RS_HIST]
    jmp .copy
.copied:
    add [r12 + RS_INCOUNT], r15
    mov rax, r15
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.none:
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.zero:
    xor eax, eax
    ret

; rs_pull(rdi=state, rsi=dst, rdx=max_frames) -> rax produced frames
rs_pull:
    test rdi, rdi
    jz .zero
    test rdx, rdx
    jz .zero
    test rsi, rsi
    jz .zero
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    xor r15d, r15d
    mov rbp, [r12 + RS_COEF]
    mov rbx, [r12 + RS_HIST]
.loop:
    cmp r15, r14
    jae .done
    mov r8, [r12 + RS_POS]
    mov r9, r8
    shr r8, 32                     ; integer input index
    cmp r8, [r12 + RS_INCOUNT]
    jae .done
    ; Renormalise an old 32.32 position by a whole number of ring capacities.
    ; Both the position and input count shift by the same amount, so the ring
    ; mapping and all differences stay identical and the accumulator cannot
    ; wrap in a long-running stream.
    cmp r8, 0x40000000
    jb .norm_done
    mov rax, r8
    xor edx, edx
    mov ecx, [r12 + RS_CAP]
    div rcx                        ; rax = quotient, rdx = remainder
    mov r10, rax
    mov r11d, [r12 + RS_TAPS]
    dec r11
    cmp rdx, r11
    jae .norm_ok
    test r10, r10
    jz .norm_done
    dec r10
.norm_ok:
    test r10, r10
    jz .norm_done
    imul r10, rcx                  ; delta in input samples
    mov rax, r10
    shl rax, 32
    sub [r12 + RS_POS], rax
    sub [r12 + RS_INCOUNT], r10
    mov r8, [r12 + RS_POS]
    mov r9, r8
    shr r8, 32
.norm_done:
    ; phase = (frac32 * phases) >> 32
    mov eax, r9d
    mov ecx, [r12 + RS_PHASES]
    imul rax, rcx
    shr rax, 32
    mov ecx, [r12 + RS_TAPS]
    imul rax, rcx
    lea r9, [rbp + rax*4]          ; coefficient row
    ; ring index of integer position
    mov rax, r8
    xor edx, edx
    mov ecx, [r12 + RS_CAP]
    div rcx
    mov r11, rdx
    mov r10d, [r12 + RS_TAPS]
    xorps xmm0, xmm0
.tap:
    movss xmm1, [rbx + r11*4]
    mulss xmm1, [r9]
    addss xmm0, xmm1
    add r9, 4
    dec r11
    jns .tap_cont
    mov r11d, [r12 + RS_CAP]
    dec r11
.tap_cont:
    dec r10d
    jnz .tap
    movss [r13], xmm0
    add r13, 4
    inc r15
    inc qword [r12 + RS_OUTCOUNT]

    ; bounded ratio correction, one update per output frame
    movss xmm1, [r12 + RS_RATIO]
    movss xmm2, [r12 + RS_TARGET]
    comiss xmm1, xmm2
    ja .ratio_down
    jb .ratio_up
    jmp .ratio_store
.ratio_up:
    addss xmm1, [r12 + RS_MAXCORR]
    minss xmm1, xmm2
    jmp .ratio_store
.ratio_down:
    subss xmm1, [r12 + RS_MAXCORR]
    maxss xmm1, xmm2
.ratio_store:
    movss [r12 + RS_RATIO], xmm1
    cvtss2sd xmm1, xmm1
    mulsd xmm1, [d_two32]
    cvtsd2si rax, xmm1
    add [r12 + RS_POS], rax
    jmp .loop
.done:
    mov rax, r15
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.zero:
    xor eax, eax
    ret

; rs_set_ratio(rdi=state, esi=target bits, edx=maxcorr bits or 0)
rs_set_ratio:
    test rdi, rdi
    jz .bad
    xor r8d, r8d
    test edx, edx
    jz .target
    mov eax, edx
    test eax, 0x80000000
    jnz .bad
    mov ecx, eax
    and ecx, 0x7f800000
    cmp ecx, 0x7f800000
    je .bad
    test ecx, ecx
    jz .bad
    movd xmm2, edx
    comiss xmm2, [c_corr_min]
    jae .c_hi
    movss xmm2, [c_corr_min]
    jmp .c_done
.c_hi:
    comiss xmm2, [c_one]
    jbe .c_done
    movss xmm2, [c_one]
.c_done:
    mov r8d, 1
.target:
    mov eax, esi
    test eax, 0x80000000
    jnz .bad
    mov ecx, eax
    and ecx, 0x7f800000
    cmp ecx, 0x7f800000
    je .bad
    test ecx, ecx
    jz .bad
    movd xmm0, esi
    comiss xmm0, [c_rs_min]
    jae .t_hi
    movss xmm0, [c_rs_min]
    jmp .t_done
.t_hi:
    comiss xmm0, [c_rs_max]
    jbe .t_done
    movss xmm0, [c_rs_max]
.t_done:
    movss [rdi + RS_TARGET], xmm0
    test r8d, r8d
    jz .ok
    movss [rdi + RS_MAXCORR], xmm2
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

;-------------------------------------------------------- filter design ----
; rs_design_kaiser(rdi=coef, esi=phases, edx=taps, xmm0=cutoff f64 in (0,1],
;                  xmm1=beta f64 >= 0) -> rax 0, 1 on an invalid argument
; Locals: [rsp] cutoff, [rsp+8] beta, [rsp+16] row sum, [rsp+24] d_p,
;         [rsp+32] t then the window, [rsp+40] pi*fc*t.
rs_design_kaiser:
    test rdi, rdi
    jz .bad
    test esi, esi
    jz .bad
    test edx, edx
    jz .bad
    xorpd xmm2, xmm2
    ucomisd xmm0, xmm2
    jbe .bad                       ; <= 0 or NaN
    ucomisd xmm0, [d_one]
    ja .bad
    ucomisd xmm1, xmm2
    jb .bad                        ; < 0 or NaN
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 48
    movsd [rsp], xmm0
    movsd [rsp + 8], xmm1
    mov r12, rdi                   ; current row
    mov r13d, esi                  ; P
    mov r14d, edx                  ; T
    xor ebx, ebx                   ; p
.row:
    cmp ebx, r13d
    jae .done
    ; d_p = T/2 - p/P
    cvtsi2sd xmm0, r14d
    mulsd xmm0, [d_half]
    cvtsi2sd xmm1, ebx
    cvtsi2sd xmm2, r13d
    divsd xmm1, xmm2
    subsd xmm0, xmm1
    movsd [rsp + 24], xmm0
    xorpd xmm0, xmm0
    movsd [rsp + 16], xmm0
    xor r15d, r15d                 ; j
.tap:
    cmp r15d, r14d
    jae .normalise
    cvtsi2sd xmm0, r15d
    subsd xmm0, [rsp + 24]         ; t
    movsd xmm1, xmm0
    addsd xmm1, xmm1
    cvtsi2sd xmm2, r14d
    divsd xmm1, xmm2               ; r = 2t/T
    mulsd xmm1, xmm1
    movsd xmm2, [d_one]
    subsd xmm2, xmm1               ; 1 - r^2
    xorpd xmm3, xmm3
    ucomisd xmm2, xmm3
    jbe .zero_tap                  ; |t| >= T/2
    sqrtsd xmm2, xmm2
    mulsd xmm2, [rsp + 8]
    movsd [rsp + 32], xmm0         ; keep t
    movsd xmm0, xmm2
    call rs_bessel_i0
    movsd xmm1, [rsp + 32]         ; t
    movsd [rsp + 32], xmm0         ; window
    mulsd xmm1, [rsp]
    mulsd xmm1, [d_pi]             ; pi*fc*t
    xorpd xmm3, xmm3
    ucomisd xmm1, xmm3
    je .tap_store                  ; sinc(0) = 1: h is the window
    movsd [rsp + 40], xmm1
    movsd xmm0, xmm1
    call f64_sin
    divsd xmm0, [rsp + 40]
    mulsd xmm0, [rsp + 32]
    jmp .tap_store
.zero_tap:
    xorpd xmm0, xmm0
.tap_store:
    movsd xmm1, [rsp + 16]
    addsd xmm1, xmm0
    movsd [rsp + 16], xmm1
    cvtsd2ss xmm0, xmm0
    movss [r12 + r15*4], xmm0
    inc r15d
    jmp .tap
.normalise:
    movsd xmm2, [rsp + 16]
    xor r15d, r15d
.scale:
    cmp r15d, r14d
    jae .next_row
    cvtss2sd xmm0, [r12 + r15*4]
    divsd xmm0, xmm2
    cvtsd2ss xmm0, xmm0
    movss [r12 + r15*4], xmm0
    inc r15d
    jmp .scale
.next_row:
    lea r12, [r12 + r14*4]
    inc ebx
    jmp .row
.done:
    add rsp, 48
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; xmm0 = x >= 0 -> xmm0 = I0(x) = sum ((x/2)^k / k!)^2. Clobbers xmm1-xmm3,
; ecx.
rs_bessel_i0:
    mulsd xmm0, [d_half]
    mulsd xmm0, xmm0               ; (x/2)^2
    movsd xmm1, [d_one]            ; term
    movsd xmm2, [d_one]            ; sum
    mov ecx, 1
.term:
    cvtsi2sd xmm3, ecx
    mulsd xmm3, xmm3
    mulsd xmm1, xmm0
    divsd xmm1, xmm3               ; term *= (x/2)^2 / k^2
    movsd xmm3, xmm2
    addsd xmm2, xmm1
    ucomisd xmm2, xmm3
    je .out                        ; the term no longer changes the sum
    inc ecx
    cmp ecx, 500
    jb .term
.out:
    movsd xmm0, xmm2
    ret

section '.rodata' align 16
align 16
d_two32:      dq 4294967296.0
d_one:        dq 1.0
d_half:       dq 0.5
d_pi:         dq 3.14159265358979323846
c_rs_min:     dd 0.00390625
c_rs_max:     dd 256.0
c_corr_min:   dd 0.0000152587890625
c_corr_default_bits: dd 0x3a800000
