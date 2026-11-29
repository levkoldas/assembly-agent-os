; av1_entropy.asm - AV1 binary range coder foundation (spec sections 8.2-8.3).
;
; Normative 15-bit AV1 Boolean decoder plus its exact inverse range encoder.
; Everything is caller-owned: decoder/encoder state records, CDF arrays and
; byte buffers.  No globals, no allocation, no libc.  See av1_entropy.inc
; for the state layouts, error codes and API contract.

; The encoder tracks the nested lower bound and range in the decoder's
; SymbolValue coordinate system.  Bits shared by the interval bounds are
; final and are emitted immediately, which resolves carries without a
; pending-bit register; finish() emits the remaining 16-bit window.

format ELF64
use64

include 'lib/media/av1_entropy.inc'

public av1_cdf_uniform
public av1_cdf_adapt
public av1_cdf_reset_counter
public av1_ec_dec_init
public av1_ec_read_symbol
if defined AV1_SPLIT_PROFILE
public av1_ec_prof
end if
public av1_ec_read_bit
public av1_ec_read_bool
public av1_ec_enc_init
public av1_ec_write_symbol
public av1_ec_write_bit
public av1_ec_write_bool
public av1_ec_enc_finish

section '.rodata' align 16

ec_top:
    dw 8 dup 0x8000
ec_ffc0:
    dw 8 dup 0xffc0
ec_lane_index:
    dw 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15
; read_symbol bounds per n = 3..16 (64 bytes per n): lanes 0..7 then 8..15,
; each 8 words of 4 (n - 1 - i) and 8 words of the mask i < n - 1.
ec_bounds:
repeat 14
    ec_n = % + 2
    repeat 2
        ec_h = (% - 1) * 8
        repeat 8
            ec_i = ec_h + % - 1
            if ec_i < ec_n - 1
                dw 4 * (ec_n - 1 - ec_i)
            else
                dw 0
            end if
        end repeat
        repeat 8
            ec_i = ec_h + % - 1
            if ec_i < ec_n - 1
                dw 0xffff
            else
                dw 0
            end if
        end repeat
    end repeat
end repeat


; Adapt the 8 CDF lanes of xmm register v (cdf_adapt_fast): idx -> their
; lane indices, xmm3 32768, xmm4 n - 1, xmm5 symbol, xmm6 rate.  Clobbers
; xmm1, xmm2, xmm7-9.
macro CDF_ADAPT_LANES v, idx {
    movdqa xmm1, [idx]
    movdqa xmm2, xmm5
    pcmpgtw xmm2, xmm1                  ; i < symbol
    movdqa xmm7, xmm4
    pcmpgtw xmm7, xmm1                  ; i < n - 1
    movdqa xmm1, xmm3
    psubw xmm1, v
    psrlw xmm1, xmm6
    paddw xmm1, v                       ; cdf + ((32768 - cdf) >> rate)
    movdqa xmm8, v
    psrlw xmm8, xmm6
    movdqa xmm9, v
    psubw xmm9, xmm8                    ; cdf - (cdf >> rate)
    pand xmm9, xmm2
    pandn xmm2, xmm1
    por xmm9, xmm2
    pand xmm9, xmm7
    pandn xmm7, v
    por xmm9, xmm7
    movdqa v, xmm9
}

; The 8 symbol bounds v_i of the CDF lanes in xmm register v (read_symbol):
; xmm2 = rng & 0xff00, row -> 4 (n - 1 - i) words then the lane mask
; (i < n - 1).  Clobbers xmm1.
macro EC_BOUNDS v, row {
    movdqa xmm1, [ec_top]
    psubw xmm1, v                       ; 32768 - cdf
    pand xmm1, [ec_ffc0]
    psllw xmm1, 1
    pmulhuw xmm1, xmm2
    paddw xmm1, [row]
    pand xmm1, [row + 16]
    movdqa v, xmm1
}

section '.text' executable

; ---------------------------------------------------------------------------
; av1_cdf_uniform(rdi=cdf, esi=n) -> eax 0 / AV1_EC_ERR_*
; Writes n+1 entries: cdf[i] = ((i+1) << 15) / n for i=0..n-1 and cdf[n]=0.
; The last cumulative value is exactly 32768 by construction.
; ---------------------------------------------------------------------------
av1_cdf_uniform:
    test rdi, rdi
    jz .bad
    cmp esi, 2
    jb .bad
    cmp esi, 16
    ja .bad
    xor ecx, ecx
.loop:
    lea eax, [ecx + 1]
    shl eax, 15
    xor edx, edx
    div esi
    mov [rdi + rcx*2], ax
    inc ecx
    cmp ecx, esi
    jb .loop
    mov word [rdi + rsi*2], 0
    xor eax, eax
    ret
.bad:
    mov eax, AV1_EC_ERR_ARG
    ret

; ---------------------------------------------------------------------------
; cdf_adapt_fast(rdi = cdf, esi = n, edx = symbol): spec 8.3.2 adaptation
; on a valid array, the lanes of SSE2 vectors (dav1d src/x86/msac.asm
; msac_decode_symbol_adapt): for i < n - 1, cdf[i] -= cdf[i] >> rate below
; the symbol and cdf[i] += (32768 - cdf[i]) >> rate from it on; the other
; lanes are stored back unchanged; then the counter.  Reads and writes the
; 8, 16 or 32 bytes from cdf (n <= 4, <= 8, <= 16).  Clobbers rax, rcx,
; xmm0-9.
; ---------------------------------------------------------------------------
cdf_adapt_fast:
    movzx eax, word [rdi + rsi*2]       ; counter
    mov ecx, 4                          ; 3 + Min(FloorLog2(n), 2) for n < 4
    cmp esi, 4
    jb .r15
    inc ecx
.r15:
    cmp eax, 15
    jbe .r31
    inc ecx
.r31:
    cmp eax, 31
    jbe .rate
    inc ecx
.rate:
    movd xmm6, ecx                      ; rate
    lea rcx, [ec_lane_index]
    movd xmm5, edx
    pshuflw xmm5, xmm5, 0
    punpcklqdq xmm5, xmm5               ; symbol
    movd xmm4, esi
    pshuflw xmm4, xmm4, 0
    punpcklqdq xmm4, xmm4
    pcmpeqw xmm3, xmm3
    paddw xmm4, xmm3                    ; n - 1
    movdqa xmm3, [ec_top]
    cmp esi, 8
    ja .n16
    movdqu xmm0, [rdi]
    cmp esi, 4
    ja .n8
    movq xmm0, [rdi]
.n8:
    CDF_ADAPT_LANES xmm0, rcx
    cmp esi, 4
    ja .st8
    movq [rdi], xmm0
    jmp .count
.st8:
    movdqu [rdi], xmm0
    jmp .count
.n16:
    movdqu xmm0, [rdi]
    CDF_ADAPT_LANES xmm0, rcx
    movdqu [rdi], xmm0
    movdqu xmm0, [rdi + 16]
    add rcx, 16
    CDF_ADAPT_LANES xmm0, rcx
    movdqu [rdi + 16], xmm0
.count:
    cmp eax, AV1_CDF_COUNT_MAX
    jae .ret
    inc eax
    mov [rdi + rsi*2], ax
.ret:
    ret

; ---------------------------------------------------------------------------
; av1_cdf_adapt(rdi=cdf, esi=n, edx=symbol) -> eax 0 / AV1_EC_ERR_*
; Spec 8.3.2 CDF adaptation: one step toward the observed symbol, with the
; rate depending on the counter and symbol count, and the counter saturating
; at 32 (the adaptation interval).
; ---------------------------------------------------------------------------
av1_cdf_adapt:
    test rdi, rdi
    jz .bad_arg
    cmp esi, 2
    jb .bad_arg
    cmp esi, 16
    ja .bad_arg
    cmp edx, esi
    jae .bad_arg
    movzx eax, word [rdi + rsi*2]
    cmp eax, AV1_CDF_COUNT_MAX
    ja .bad
    call cdf_adapt_fast
    xor eax, eax
    ret
.bad:
    mov eax, AV1_EC_ERR_CDF
    ret
.bad_arg:
    mov eax, AV1_EC_ERR_ARG
    ret

; ---------------------------------------------------------------------------
; av1_cdf_reset_counter(rdi=cdf, esi=n) -> eax 0 / AV1_EC_ERR_ARG
; Spec load_cdfs: keep the loaded cumulative values but restart adaptation
; by zeroing cdf[n].  This is the per-frame CDF reset used with saved
; contexts; av1_cdf_uniform performs a full reset to uniform values.
; ---------------------------------------------------------------------------
av1_cdf_reset_counter:
    test rdi, rdi
    jz .bad
    cmp esi, 2
    jb .bad
    cmp esi, 16
    ja .bad
    mov word [rdi + rsi*2], 0
    xor eax, eax
    ret
.bad:
    mov eax, AV1_EC_ERR_ARG
    ret

; ---------------------------------------------------------------------------
; Decoder window.  od_ec_dec (libaom entdec.c) with a 64-bit window as
; dav1d's msac (src/msac.c): dif holds the 16-bit comparison value c in its
; top 16 bits and up to 48 more stream bits below, with one-filled bits
; past the stream end (the complement of the implicit zero bits, part of
; the +1 carry of the normalization).  The top 16 bits evolve exactly as in
; the 32-bit window, so every decision is the same; a wider window only
; refills less often.  The unconsumed bits below c number
;   cnt = AED_MAXBITS - 8 * (AED_SIZE - AED_BITPOS)
; (AED_MAXBITS = 8 * size - 15 - sum(d)); od_ec_dec_refill loads whole
; bytes at s = 40 - cnt, 32 ... while s >= 0.
; ---------------------------------------------------------------------------

; dec_refill(rdi = dec, rcx = cnt (< 0)): od_ec_dec_refill.  Eight input
; bytes or more left: one big-endian 8-byte load supplies the k = s / 8 + 1
; bytes the window takes.  Clobbers rax, rcx, rdx, rsi, r8.
dec_refill:
    mov rsi, 40
    sub rsi, rcx                        ; s
    mov r8, [rdi + AED_BITPOS]
    mov rdx, [rdi + AED_SIZE]
    sub rdx, r8                         ; bytes left
    mov rax, rsi
    shr rax, 3
    inc rax                             ; k
    cmp rdx, 8
    jb .bytes
    add [rdi + AED_BITPOS], rax
    mov rdx, [rdi + AED_BUF]
    mov rdx, [rdx + r8]
    bswap rdx                           ; byte 0 in the top bits
    lea rcx, [rax * 8]
    neg rcx
    add rcx, 64                         ; 64 - 8k
    shr rdx, cl
    mov ecx, esi
    and ecx, 7                          ; s - 8 (k - 1)
    shl rdx, cl
    xor [rdi + AED_VALUE], rdx
    ret
.bytes:
    ; fewer than 8 bytes: one at a time while they last
    mov rdx, [rdi + AED_BUF]
.byte:
    test rsi, rsi
    js .done
    cmp r8, [rdi + AED_SIZE]
    jae .done
    movzx eax, byte [rdx + r8]
    mov ecx, esi
    shl rax, cl
    xor [rdi + AED_VALUE], rax
    inc r8
    sub rsi, 8
    jmp .byte
.done:
    mov [rdi + AED_BITPOS], r8
    ret

; ---------------------------------------------------------------------------
; av1_ec_dec_init(rdi=dec, rsi=buf, rdx=size) -> eax 0 / AV1_EC_ERR_*
; od_ec_dec_init() (entdec.c): dif = 2^63-1 (the 64-bit window), rng =
; 0x8000, cnt = -15, then refill.  AED_MAXBITS keeps 8*size-15 so PADBITS =
; max(0, -MAXBITS) after each symbol remains meaningful for the truncation
; guard.
; ---------------------------------------------------------------------------
av1_ec_dec_init:
    test rdi, rdi
    jz .arg_nostore
    test rsi, rsi
    jz .arg
    test rdx, rdx
    jz .arg
    mov rax, rdx
    shr rax, 61
    jnz .arg
    mov [rdi + AED_BUF], rsi
    mov [rdi + AED_SIZE], rdx
    mov qword [rdi + AED_BITPOS], 0
    mov rax, 0x7FFFFFFFFFFFFFFF
    mov [rdi + AED_VALUE], rax
    mov dword [rdi + AED_RANGE], 32768
    mov dword [rdi + AED_ERR], 0
    mov rax, rdx
    shl rax, 3
    sub rax, 15
    mov [rdi + AED_MAXBITS], rax
    xor ecx, ecx
    test rax, rax
    jns .pad_init_ok
    mov rcx, rax
    neg rcx
.pad_init_ok:
    mov [rdi + AED_PADBITS], ecx
    mov rcx, -15
    call dec_refill
    xor eax, eax
    ret
.arg:
    mov eax, AV1_EC_ERR_ARG
    mov [rdi + AED_ERR], eax
    ret
.arg_nostore:
    mov eax, AV1_EC_ERR_ARG
    ret

; dec_normalize(rdi = dec, r9 = dif - (v << 48), r10d = rng_new = u - v > 0):
; od_ec_dec_normalize: d = 15 - FloorLog2(rng_new), rng = rng_new << d,
; dif = ((dif + 1) << d) - 1, then refill when cnt < 0 and the truncation
; guard -> ecx 0 / AV1_EC_ERR_TRUNCATED (stored).  Clobbers rdx, rsi, r8,
; r9, r10.
dec_normalize:
    bsr ecx, r10d
    xor ecx, 15                         ; d
    shl r10d, cl
    mov [rdi + AED_RANGE], r10d
    inc r9
    shl r9, cl
    dec r9
    mov [rdi + AED_VALUE], r9
    mov rdx, [rdi + AED_MAXBITS]
    sub rdx, rcx
    mov [rdi + AED_MAXBITS], rdx
    mov r9, rdx                         ; cnt = MAXBITS - 8 * bytes left
    mov rcx, [rdi + AED_SIZE]
    sub rcx, [rdi + AED_BITPOS]
    shl rcx, 3
    sub r9, rcx
    jns .padding
    mov rcx, r9
    push rax
    call dec_refill
    pop rax
    mov rdx, [rdi + AED_MAXBITS]
.padding:
    xor ecx, ecx
    test rdx, rdx
    jns .pad_stored
    mov rcx, rdx
    neg rcx
.pad_stored:
    mov [rdi + AED_PADBITS], ecx
    cmp rcx, AV1_EC_PAD_LIMIT
    ja .trunc
    xor ecx, ecx
    ret
.trunc:
    mov ecx, AV1_EC_ERR_TRUNCATED
    mov [rdi + AED_ERR], ecx
    ret

; ---------------------------------------------------------------------------
; av1_ec_read_symbol(rdi=dec, rsi=cdf, edx=n, ecx=update, r8=out) -> eax
; Spec read_symbol (8.2.6): the symbol's interval, renormalization and the
; optional CDF update.  The interval bounds of every symbol,
;   v_i = (((rng >> 8) * ((32768 - cdf[i]) >> 6)) >> 1) + 4 * (n - 1 - i),
; are computed at once in SSE2 lanes as dav1d's msac does: pmulhuw of
; (rng & 0xff00) by ((32768 - cdf[i]) & 0xffc0) << 1 is that product
; exactly; the symbol is the first lane with v_i <= c (psubusw saturating to
; zero), u = v_{symbol - 1} (rng for symbol 0).  Two-symbol CDFs take a
; scalar path.  The vector loads read the 8, 16 or 32 bytes from cdf (n <=
; 4, <= 8, <= 16): inside every av1_cdf_ctx.inc context, whose last array
; (coeff_br, n = 4) is 5 entries long.
; ---------------------------------------------------------------------------
if defined AV1_SPLIT_PROFILE
; Host-only entropy share probe (tests/av1_speed_split): av1_ec_prof =
; {TSC ticks inside read_symbol including the CDF update, calls}.
av1_ec_read_symbol:
    push rbx
    push rdx
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov rbx, rax
    pop rdx
    call ec_read_symbol_body
    push rax
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, rbx
    add [av1_ec_prof], rax
    inc qword [av1_ec_prof + 8]
    pop rax
    pop rbx
    ret
ec_read_symbol_body:
else
av1_ec_read_symbol:
end if
    test rdi, rdi
    jz .arg_nostore
    test rsi, rsi
    jz .arg
    test r8, r8
    jz .arg
    cmp edx, 2
    jb .arg
    cmp edx, 16
    ja .arg
    mov eax, [rdi + AED_ERR]
    test eax, eax
    jnz .ret
    push rbx
    push r12
    push r13
    sub rsp, 32                         ; v_0 .. v_15
    mov r12d, ecx                       ; update
    mov r13, r8                         ; out
    mov ebx, edx                        ; n
    mov r9, [rdi + AED_VALUE]
    mov r11, r9
    shr r11, 48                         ; c
    mov r10d, [rdi + AED_RANGE]
    cmp ebx, 2
    jne .vector
    ; n = 2: v0 = ((rng >> 8) * ((32768 - cdf[0]) >> 6) >> 1) + 4
    movzx eax, word [rsi]
    mov ecx, 32768
    sub ecx, eax
    shr ecx, AV1_EC_PROB_SHIFT
    mov eax, r10d
    shr eax, 8
    imul eax, ecx
    shr eax, 7 - AV1_EC_PROB_SHIFT
    add eax, AV1_EC_MIN_PROB
    cmp eax, r10d
    ja .cdf_err
    ; symbol 0 when c >= v0: u = rng, v = v0; else u = v0, v = 0
    xor ecx, ecx
    xor edx, edx                        ; symbol
    cmp r11d, eax
    setb dl
    mov r8d, r10d                       ; u
    cmovb r8d, eax
    cmovb eax, ecx                      ; v
    jmp .found
.vector:
    mov eax, r10d
    and eax, 0xff00
    movd xmm2, eax
    pshuflw xmm2, xmm2, 0
    punpcklqdq xmm2, xmm2               ; rng & 0xff00
    movd xmm3, r11d
    pshuflw xmm3, xmm3, 0
    punpcklqdq xmm3, xmm3               ; c
    pxor xmm5, xmm5
    lea rcx, [rbx - 3]
    shl ecx, 6                          ; ec_bounds row (n - 3) * 64
    lea rdx, [ec_bounds]
    add rdx, rcx
    cmp ebx, 8
    ja .v16
    movdqu xmm0, [rsi]
    cmp ebx, 4
    ja .v8
    movq xmm0, [rsi]
.v8:
    EC_BOUNDS xmm0, rdx
    movdqu [rsp], xmm0                  ; v_0 .. v_7
    psubusw xmm0, xmm3
    pcmpeqw xmm0, xmm5
    pmovmskb eax, xmm0
    bsf edx, eax
    shr edx, 1                          ; symbol: first v_i <= c
    jmp .bounds
.v16:
    movdqu xmm0, [rsi]
    EC_BOUNDS xmm0, rdx
    movdqu [rsp], xmm0
    movdqu xmm4, [rsi + 16]
    add rdx, 32
    EC_BOUNDS xmm4, rdx
    movdqu [rsp + 16], xmm4             ; v_8 .. v_15
    psubusw xmm0, xmm3
    pcmpeqw xmm0, xmm5
    psubusw xmm4, xmm3
    pcmpeqw xmm4, xmm5
    pmovmskb eax, xmm0
    pmovmskb ecx, xmm4
    shl ecx, 16
    or eax, ecx
    bsf edx, eax
    shr edx, 1
.bounds:
    movzx eax, word [rsp + rdx*2]       ; v
    mov r8d, r10d                       ; u = rng for symbol 0
    test edx, edx
    jz .found
    movzx r8d, word [rsp + rdx*2 - 2]
.found:
    ; rng_new = u - v (> 0 for a consistent array)
    sub r8d, eax
    jb .cdf_err
    jz .range_err
    mov [r13], edx
    shl rax, 48
    sub r9, rax                         ; dif -= v << 48
    mov r10d, r8d
    push rdx
    push rsi
    call dec_normalize
    pop rsi
    pop rdx
    test ecx, ecx
    jnz .err_out
    test r12d, r12d
    jz .ok
    push rdi
    mov rdi, rsi                        ; cdf
    mov esi, ebx                        ; n, edx = symbol
    call cdf_adapt_fast
    pop rdi
.ok:
    xor eax, eax
    jmp .out
.err_out:
    mov eax, ecx
    jmp .out
.cdf_err:
    mov eax, AV1_EC_ERR_CDF
    mov [rdi + AED_ERR], eax
    jmp .out
.range_err:
    mov eax, AV1_EC_ERR_RANGE
    mov [rdi + AED_ERR], eax
.out:
    add rsp, 32
    pop r13
    pop r12
    pop rbx
.ret:
    ret
.arg:
    mov eax, AV1_EC_ERR_ARG
    mov [rdi + AED_ERR], eax
    ret
.arg_nostore:
    mov eax, AV1_EC_ERR_ARG
    ret

; ---------------------------------------------------------------------------
; av1_ec_read_bit(rdi=dec, rsi=cdf, rdx=out) -> eax
; Two-symbol read_symbol (the supplied CDF holds the bit probability).
; ---------------------------------------------------------------------------
av1_ec_read_bit:
    mov r8, rdx
    mov edx, 2
    mov ecx, 1
    jmp av1_ec_read_symbol

; ---------------------------------------------------------------------------
; av1_ec_read_bool(rdi=dec, rsi=out) -> eax
; Spec read_bool: read_symbol on the fixed CDF {16384, 32768}, without
; adaptation, branch free: v0 = ((rng >> 8) << 7) + 4.
; ---------------------------------------------------------------------------
av1_ec_read_bool:
    test rdi, rdi
    jz .arg_nostore
    test rsi, rsi
    jz .arg
    mov eax, [rdi + AED_ERR]
    test eax, eax
    jnz .ret
    mov r9, [rdi + AED_VALUE]
    mov r11, r9
    shr r11, 48                         ; c
    mov r10d, [rdi + AED_RANGE]
    mov eax, r10d
    shr eax, 8
    shl eax, 7
    add eax, AV1_EC_MIN_PROB            ; v0
    xor ecx, ecx
    xor edx, edx
    cmp r11d, eax
    setb dl                             ; bit
    mov r8d, r10d                       ; u
    cmovb r8d, eax
    cmovb eax, ecx                      ; v
    mov [rsi], edx
    sub r8d, eax                        ; rng_new (> 0: v0 < rng)
    shl rax, 48
    sub r9, rax
    mov r10d, r8d
    call dec_normalize
    mov eax, ecx
.ret:
    ret
.arg:
    mov eax, AV1_EC_ERR_ARG
    mov [rdi + AED_ERR], eax
    ret
.arg_nostore:
    mov eax, AV1_EC_ERR_ARG
    ret

; ---------------------------------------------------------------------------
; av1_ec_enc_init(rdi=enc, rsi=buf, rdx=cap) -> eax 0 / AV1_EC_ERR_*
; ---------------------------------------------------------------------------
av1_ec_enc_init:
    test rdi, rdi
    jz .bad_nostore
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    mov rax, rdx
    shr rax, 61
    jnz .bad
    mov [rdi + AEE_BUF], rsi
    mov [rdi + AEE_CAP], rdx
    mov qword [rdi + AEE_BITPOS], 0
    mov qword [rdi + AEE_LOW], 0
    mov dword [rdi + AEE_RANGE], 32768
    mov dword [rdi + AEE_PENDING], 15
    mov dword [rdi + AEE_ERR], 0
    xor eax, eax
    ret
.bad:
    mov eax, AV1_EC_ERR_ARG
    mov [rdi + AEE_ERR], eax
    ret
.bad_nostore:
    mov eax, AV1_EC_ERR_ARG
    ret

; ---------------------------------------------------------------------------
; enc_put_bit(rdi=enc, esi=bit) -> eax 0 / AV1_EC_ERR_OVERFLOW
; Writes one stream bit MSB-first into the caller buffer, clearing or setting
; exactly that bit.  Sticky on overflow.
; ---------------------------------------------------------------------------
enc_put_bit:
    mov eax, [rdi + AEE_ERR]
    test eax, eax
    jnz .ret
    mov r8, [rdi + AEE_BITPOS]
    mov r9, [rdi + AEE_CAP]
    shl r9, 3
    cmp r8, r9
    jae .overflow
    mov rdx, [rdi + AEE_BUF]
    mov r11, r8
    shr r11, 3
    mov r9d, r8d
    and r9d, 7
    mov ecx, r9d
    mov r10d, 0x80
    shr r10d, cl
    movzx eax, byte [rdx + r11]
    test esi, esi
    jz .clear
    or eax, r10d
    jmp .store
.clear:
    not r10d
    and eax, r10d
.store:
    mov [rdx + r11], al
    inc r8
    mov [rdi + AEE_BITPOS], r8
    xor eax, eax
.ret:
    ret
.overflow:
    mov eax, AV1_EC_ERR_OVERFLOW
    mov [rdi + AEE_ERR], eax
    ret

; ---------------------------------------------------------------------------
; enc_emit_common(rdi=enc) -> eax 0 / AV1_EC_ERR_*
; Emits the leading bits shared by [low, low+range), which are fixed for the
; final code value, and drops them from the window (P -= k).
; ---------------------------------------------------------------------------
enc_emit_common:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r14, rdi
    mov r15, [r14 + AEE_LOW]
    mov r9d, [r14 + AEE_RANGE]
    lea r10, [r15 + r9 - 1]
    mov r11, r15
    xor r11, r10
    mov ebx, [r14 + AEE_PENDING]
    test r11, r11
    jz .all_fixed
    bsr rax, r11
    inc eax
    mov ebp, ebx
    sub ebp, eax                    ; k = P - bitlen(xor)
    jmp .have_k
.all_fixed:
    mov ebp, ebx                    ; xor == 0: all remaining bits fixed
.have_k:
    test ebp, ebp
    jle .no_emit
    mov r12d, ebx
    dec r12d                        ; highest undecided bit
    mov r13d, ebp
.emit_loop:
    mov ecx, r12d
    mov rax, r15
    shr rax, cl
    and eax, 1
    xor esi, esi
    test eax, eax
    setz sil                        ; stream bit is the complement of V
    mov rdi, r14
    call enc_put_bit
    test eax, eax
    jnz .out
    dec r12d
    dec r13d
    jnz .emit_loop
.no_emit:
    sub ebx, ebp
    mov [r14 + AEE_PENDING], ebx
    mov ecx, ebx
    mov rax, 1
    shl rax, cl
    dec rax
    and r15, rax
    mov [r14 + AEE_LOW], r15
    xor eax, eax
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; ---------------------------------------------------------------------------
; av1_ec_write_symbol(rdi=enc, rsi=cdf, edx=n, ecx=symbol, r8d=update) -> eax
; Exact inverse of read_symbol: selects the interval [cur, prev), adds cur to
; low, renormalizes with one-bit shifts and, when update is nonzero, adapts
; the CDF (update = 0 is disable_cdf_update, as for read_symbol).
; ---------------------------------------------------------------------------
av1_ec_write_symbol:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov [rsp], r8d                  ; update
    test rdi, rdi
    jz .arg_nostore
    mov r15, rdi
    test rsi, rsi
    jz .arg
    mov r14, rsi
    mov r13d, edx
    mov ebx, ecx
    cmp r13d, 2
    jb .arg
    cmp r13d, 16
    ja .arg
    cmp ebx, r13d
    jae .arg
    mov eax, [r15 + AEE_ERR]
    test eax, eax
    jnz .out

    mov r10d, [r15 + AEE_RANGE]
    mov r8d, r10d                   ; cur
    xor r9d, r9d                    ; i
.compute:
    mov r11d, r8d                   ; prev = cur
    movzx eax, word [r14 + r9*2]
    mov esi, 32768
    sub esi, eax
    shr esi, AV1_EC_PROB_SHIFT
    mov eax, r10d
    shr eax, 8
    imul eax, esi
    shr eax, 7 - AV1_EC_PROB_SHIFT
    mov ecx, r13d
    sub ecx, r9d
    dec ecx
    shl ecx, 2
    add eax, ecx
    cmp eax, r11d
    ja .cdf_err
    mov r8d, eax
    inc r9d
    cmp r9d, ebx
    jbe .compute

    mov r12, [r15 + AEE_LOW]
    mov eax, r8d
    add r12, rax                    ; low += cur
    mov eax, r11d
    sub eax, r8d                    ; range = prev - cur
    jz .range_err
    mov ebp, [r15 + AEE_PENDING]
.renorm:
    cmp eax, 32768
    jae .renorm_done
    shl eax, 1
    shl r12, 1
    inc ebp
    jmp .renorm
.renorm_done:
    mov [r15 + AEE_LOW], r12
    mov [r15 + AEE_RANGE], eax
    mov [r15 + AEE_PENDING], ebp
    mov rdi, r15
    call enc_emit_common
    test eax, eax
    jnz .store_err
    cmp dword [rsp], 0
    je .done
    mov rdi, r14
    mov esi, r13d
    mov edx, ebx
    call av1_cdf_adapt
    test eax, eax
    jnz .store_err
.done:
    xor eax, eax
    jmp .out
.cdf_err:
    mov eax, AV1_EC_ERR_CDF
    jmp .store_err
.range_err:
    mov eax, AV1_EC_ERR_RANGE
    jmp .store_err
.arg:
    mov eax, AV1_EC_ERR_ARG
.store_err:
    mov [r15 + AEE_ERR], eax
    jmp .out
.arg_nostore:
    mov eax, AV1_EC_ERR_ARG
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; av1_ec_write_bit(rdi=enc, rsi=cdf, edx=bit) -> eax
; Two-symbol write_symbol (the supplied CDF holds the bit probability).
; ---------------------------------------------------------------------------
av1_ec_write_bit:
    mov ecx, edx
    mov edx, 2
    mov r8d, 1
    jmp av1_ec_write_symbol

; ---------------------------------------------------------------------------
; av1_ec_write_bool(rdi=enc, esi=bit) -> eax
; Spec read_bool inverse on the fixed equal-probability CDF.
; ---------------------------------------------------------------------------
av1_ec_write_bool:
    push rbx
    sub rsp, 16
    mov ebx, esi
    mov word [rsp], 16384
    mov word [rsp + 2], 32768
    mov word [rsp + 4], 0
    lea rsi, [rsp]
    mov edx, 2
    mov ecx, ebx
    xor r8d, r8d                    ; fixed CDF: no adaptation
    call av1_ec_write_symbol
    add rsp, 16
    pop rbx
    ret

; ---------------------------------------------------------------------------
; av1_ec_enc_finish(rdi=enc, rsi=out_size) -> eax 0 / AV1_EC_ERR_*
; Emits the remaining undecided window bits (the stream complement of the
; chosen code), clears unused low bits of the final byte, and stores the
; byte size in *out_size.
; ---------------------------------------------------------------------------
av1_ec_enc_finish:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    test rdi, rdi
    jz .arg_nostore
    mov r15, rdi
    test rsi, rsi
    jz .arg
    mov rbx, rsi
    mov eax, [r15 + AEE_ERR]
    test eax, eax
    jnz .out
    mov r12, [r15 + AEE_LOW]
    mov r13d, [r15 + AEE_PENDING]
    mov ebp, r13d
.emit_loop:
    test ebp, ebp
    jz .pad
    dec ebp
    mov ecx, ebp
    mov rax, r12
    shr rax, cl
    and eax, 1
    xor esi, esi
    test eax, eax
    setz sil
    mov rdi, r15
    call enc_put_bit
    test eax, eax
    jnz .out
    jmp .emit_loop
.pad:
    mov rax, [r15 + AEE_BITPOS]
    mov ecx, eax
    and ecx, 7
    jz .size
    mov r8, [r15 + AEE_BUF]
    mov rdx, rax
    shr rdx, 3
    mov r9d, 8
    sub r9d, ecx
    mov ecx, r9d
    mov r10d, 1
    shl r10d, cl
    dec r10d
    not r10d
    and byte [r8 + rdx], r10b
.size:
    mov rax, [r15 + AEE_BITPOS]
    add rax, 7
    shr rax, 3
    mov [rbx], rax
    mov dword [r15 + AEE_PENDING], 0
    xor eax, eax
    jmp .out
.arg:
    mov eax, AV1_EC_ERR_ARG
    mov [r15 + AEE_ERR], eax
    jmp .out
.arg_nostore:
    mov eax, AV1_EC_ERR_ARG
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

if defined AV1_SPLIT_PROFILE
section '.data' writeable align 8
av1_ec_prof dq 0, 0
end if
