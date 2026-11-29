; opus_range.asm - Opus range decoder and encoder (RFC 6716 sections 4.1 and
; 5.1; reference celt/entdec.c, celt/entenc.c, celt/entcode.c).
;
; See opus_range.inc for the context layout and the register contract.  The
; algorithm is the Martin (1979) range coder with 8-bit symbols as fixed by
; the Opus specification; every operation is O(1) except the carry flush,
; which is O(pending 0xFF bytes) and amortised O(1) per output byte.

format ELF64
use64

include 'lib/media/opus_range.inc'

public ec_dec_init
public ec_decode
public ec_decode_bin
public ec_dec_update
public ec_dec_bit_logp
public ec_dec_icdf
public ec_dec_uint
public ec_dec_bits
public ec_tell
public ec_tell_frac
public ec_enc_init
public ec_encode
public ec_encode_bin
public ec_enc_bit_logp
public ec_enc_icdf
public ec_enc_uint
public ec_enc_bits
public ec_enc_patch_initial_bits
public ec_enc_shrink
public ec_enc_done

; Append AL at the front of the buffer (ec_write_byte).  Clobbers EDX, R8.
macro ec_put_front
{
    local .full, .done
    mov     edx, [rdi+EC_OFFS]
    mov     r8d, edx
    add     r8d, [rdi+EC_END_OFFS]
    cmp     r8d, [rdi+EC_STORAGE]
    jae     .full
    mov     r8, [rdi+EC_BUF]
    mov     [r8+rdx], al
    inc     edx
    mov     [rdi+EC_OFFS], edx
    jmp     .done
.full:
    mov     dword [rdi+EC_ERROR], -1
.done:
}

; Prepend AL at the end of the buffer (ec_write_byte_at_end).
; Clobbers EDX, R8, R9.
macro ec_put_back
{
    local .full, .done
    mov     edx, [rdi+EC_OFFS]
    add     edx, [rdi+EC_END_OFFS]
    cmp     edx, [rdi+EC_STORAGE]
    jae     .full
    mov     edx, [rdi+EC_END_OFFS]
    inc     edx
    mov     [rdi+EC_END_OFFS], edx
    mov     r8d, [rdi+EC_STORAGE]
    sub     r8d, edx
    mov     r9, [rdi+EC_BUF]
    mov     [r9+r8], al
    jmp     .done
.full:
    mov     dword [rdi+EC_ERROR], -1
.done:
}

section '.text' executable

; ---------------------------------------------------------------------------
; Decoder
; ---------------------------------------------------------------------------

; ec_dec_normalize(rdi=ec): refill until rng > EC_CODE_BOT.
; Clobbers EAX, ECX, EDX, R8, R9 only.
ec_dec_normalize:
    mov     r8d, [rdi+EC_RNG]
    cmp     r8d, EC_CODE_BOT
    ja      .store_rng
    mov     r9d, [rdi+EC_VAL]
.loop:
    add     dword [rdi+EC_NBITS_TOTAL], EC_SYM_BITS
    shl     r8d, EC_SYM_BITS
    mov     ecx, [rdi+EC_REM]               ; sym = rem
    xor     edx, edx
    mov     eax, [rdi+EC_OFFS]
    cmp     eax, [rdi+EC_STORAGE]
    jae     .have_byte                      ; past the end reads zero
    mov     rdx, [rdi+EC_BUF]
    movzx   edx, byte [rdx+rax]
    inc     eax
    mov     [rdi+EC_OFFS], eax
.have_byte:
    mov     [rdi+EC_REM], edx
    shl     ecx, EC_SYM_BITS
    or      ecx, edx
    shr     ecx, EC_SYM_BITS-EC_CODE_EXTRA
    not     ecx
    and     ecx, EC_SYM_MAX
    shl     r9d, EC_SYM_BITS
    add     r9d, ecx
    and     r9d, EC_CODE_TOP-1
    cmp     r8d, EC_CODE_BOT
    jbe     .loop
    mov     [rdi+EC_VAL], r9d
.store_rng:
    mov     [rdi+EC_RNG], r8d
    ret

; ec_dec_init(rdi=ec, rsi=buf, edx=storage)
ec_dec_init:
    mov     [rdi+EC_BUF], rsi
    mov     [rdi+EC_STORAGE], edx
    xor     eax, eax
    mov     [rdi+EC_END_OFFS], eax
    mov     [rdi+EC_END_WINDOW], eax
    mov     [rdi+EC_NEND_BITS], eax
    mov     [rdi+EC_EXT], eax
    mov     [rdi+EC_ERROR], eax
    mov     [rdi+EC_OFFS], eax
    ; nbits_total = EC_CODE_BITS+1-((EC_CODE_BITS-EC_CODE_EXTRA)/8)*8 = 9
    mov     dword [rdi+EC_NBITS_TOTAL], EC_CODE_BITS+1-((EC_CODE_BITS-EC_CODE_EXTRA)/EC_SYM_BITS)*EC_SYM_BITS
    mov     dword [rdi+EC_RNG], 1 shl EC_CODE_EXTRA
    test    edx, edx
    jz      .have_first
    movzx   eax, byte [rsi]
    mov     dword [rdi+EC_OFFS], 1
.have_first:
    mov     [rdi+EC_REM], eax
    shr     eax, EC_SYM_BITS-EC_CODE_EXTRA
    mov     ecx, (1 shl EC_CODE_EXTRA)-1
    sub     ecx, eax
    mov     [rdi+EC_VAL], ecx
    jmp     ec_dec_normalize

; ec_decode(rdi=ec, esi=ft) -> eax = ft - min(val/(rng/ft) + 1, ft)
ec_decode:
    mov     eax, [rdi+EC_RNG]
    xor     edx, edx
    div     esi
    mov     [rdi+EC_EXT], eax
    mov     ecx, eax
    mov     eax, [rdi+EC_VAL]
    xor     edx, edx
    div     ecx
    inc     eax
    cmp     eax, esi
    jbe     .min_ok
    mov     eax, esi
.min_ok:
    sub     esi, eax
    mov     eax, esi
    ret

; ec_decode_bin(rdi=ec, esi=bits) -> eax
ec_decode_bin:
    mov     ecx, esi
    mov     eax, [rdi+EC_RNG]
    shr     eax, cl
    mov     [rdi+EC_EXT], eax
    mov     r8d, eax
    mov     eax, [rdi+EC_VAL]
    xor     edx, edx
    div     r8d
    inc     eax
    mov     edx, 1
    shl     edx, cl                         ; ft = 1 << bits
    cmp     eax, edx
    jbe     .min_ok
    mov     eax, edx
.min_ok:
    sub     edx, eax
    mov     eax, edx
    ret

; ec_dec_update(rdi=ec, esi=fl, edx=fh, ecx=ft)
ec_dec_update:
    mov     r8d, [rdi+EC_EXT]
    sub     ecx, edx                        ; ft - fh
    imul    ecx, r8d                        ; s
    sub     [rdi+EC_VAL], ecx
    test    esi, esi
    jz      .first
    sub     edx, esi                        ; fh - fl
    imul    edx, r8d
    mov     [rdi+EC_RNG], edx
    jmp     ec_dec_normalize
.first:
    sub     [rdi+EC_RNG], ecx
    jmp     ec_dec_normalize

; ec_dec_bit_logp(rdi=ec, esi=logp) -> eax
ec_dec_bit_logp:
    mov     r8d, [rdi+EC_RNG]
    mov     edx, [rdi+EC_VAL]
    mov     ecx, esi
    mov     eax, r8d
    shr     eax, cl                         ; s = r >> logp
    xor     r10d, r10d
    cmp     edx, eax
    jb      .one
    sub     edx, eax
    mov     [rdi+EC_VAL], edx
    sub     r8d, eax
    mov     [rdi+EC_RNG], r8d
    jmp     .norm
.one:
    mov     r10d, 1
    mov     [rdi+EC_RNG], eax
.norm:
    call    ec_dec_normalize
    mov     eax, r10d
    ret

; ec_dec_icdf(rdi=ec, rsi=icdf, edx=ftb) -> eax
ec_dec_icdf:
    mov     r8d, [rdi+EC_RNG]               ; s
    mov     r9d, [rdi+EC_VAL]               ; d
    mov     ecx, edx
    mov     r10d, r8d
    shr     r10d, cl                        ; r = s >> ftb
    mov     r11, -1
.search:
    inc     r11
    mov     eax, r8d                        ; t = s
    movzx   edx, byte [rsi+r11]
    imul    edx, r10d
    mov     r8d, edx                        ; s = r * icdf[ret]
    cmp     r9d, r8d
    jb      .search
    sub     r9d, r8d
    mov     [rdi+EC_VAL], r9d
    sub     eax, r8d
    mov     [rdi+EC_RNG], eax
    call    ec_dec_normalize
    mov     eax, r11d
    ret

; ec_dec_uint(rdi=ec, esi=ft) -> eax.  Values above ft-1 (only possible in a
; corrupt stream) set EC_ERROR and return ft-1, as the reference does.
ec_dec_uint:
    sub     rsp, 24
    lea     eax, [rsi-1]
    mov     [rsp], eax                      ; ft - 1
    bsr     ecx, eax
    inc     ecx                             ; ftb = ilog(ft - 1)
    cmp     ecx, EC_UINT_BITS
    jbe     .small
    sub     ecx, EC_UINT_BITS
    mov     [rsp+4], ecx
    shr     eax, cl
    inc     eax                             ; top-part alphabet
    mov     [rsp+8], eax
    mov     esi, eax
    call    ec_decode
    mov     [rsp+12], eax
    mov     esi, eax
    lea     edx, [rax+1]
    mov     ecx, [rsp+8]
    call    ec_dec_update
    mov     esi, [rsp+4]
    call    ec_dec_bits
    mov     edx, [rsp+12]
    mov     ecx, [rsp+4]
    shl     edx, cl
    or      eax, edx
    cmp     eax, [rsp]
    jbe     .done
    mov     dword [rdi+EC_ERROR], 1
    mov     eax, [rsp]
    jmp     .done
.small:
    inc     eax
    mov     [rsp+8], eax
    mov     esi, eax
    call    ec_decode
    mov     [rsp+12], eax
    mov     esi, eax
    lea     edx, [rax+1]
    mov     ecx, [rsp+8]
    call    ec_dec_update
    mov     eax, [rsp+12]
.done:
    add     rsp, 24
    ret

; ec_dec_bits(rdi=ec, esi=bits) -> eax; raw bits are read from the end.
ec_dec_bits:
    mov     eax, [rdi+EC_END_WINDOW]
    mov     ecx, [rdi+EC_NEND_BITS]
    cmp     ecx, esi
    jae     .have
.fill:
    xor     r8d, r8d
    mov     edx, [rdi+EC_END_OFFS]
    cmp     edx, [rdi+EC_STORAGE]
    jae     .got
    inc     edx
    mov     [rdi+EC_END_OFFS], edx
    mov     r8d, [rdi+EC_STORAGE]
    sub     r8d, edx
    mov     r9, [rdi+EC_BUF]
    movzx   r8d, byte [r9+r8]
.got:
    shl     r8d, cl
    or      eax, r8d
    add     ecx, EC_SYM_BITS
    cmp     ecx, EC_WINDOW_SIZE-EC_SYM_BITS
    jle     .fill
.have:
    mov     r8d, ecx                        ; available
    mov     ecx, esi
    mov     r9d, 1
    shl     r9d, cl
    dec     r9d
    mov     edx, eax
    and     edx, r9d                        ; result
    shr     eax, cl
    sub     r8d, esi
    mov     [rdi+EC_END_WINDOW], eax
    mov     [rdi+EC_NEND_BITS], r8d
    add     [rdi+EC_NBITS_TOTAL], esi
    mov     eax, edx
    ret

; ---------------------------------------------------------------------------
; Shared
; ---------------------------------------------------------------------------

; ec_tell(rdi=ec) -> eax = nbits_total - ilog(rng)
ec_tell:
    bsr     ecx, dword [rdi+EC_RNG]
    inc     ecx
    mov     eax, [rdi+EC_NBITS_TOTAL]
    sub     eax, ecx
    ret

; ec_tell_frac(rdi=ec) -> eax in 1/8 bits.  Linear estimate of the fractional
; log2 of rng corrected at the exact 1/8-bit thresholds (entcode.c).
ec_tell_frac:
    mov     edx, [rdi+EC_RNG]
    bsr     ecx, edx
    inc     ecx                             ; l
    mov     r8d, ecx
    sub     ecx, 16
    shr     edx, cl                         ; r = rng >> (l - 16)
    mov     eax, edx
    shr     eax, 12
    sub     eax, 8                          ; b
    lea     r9, [ec_tell_correction]
    xor     r10d, r10d
    cmp     edx, [r9+rax*4]
    seta    r10b
    add     eax, r10d
    shl     r8d, BITRES
    add     r8d, eax
    mov     eax, [rdi+EC_NBITS_TOTAL]
    shl     eax, BITRES
    sub     eax, r8d
    ret

; ---------------------------------------------------------------------------
; Encoder
; ---------------------------------------------------------------------------

; ec_enc_init(rdi=ec, rsi=buf, edx=size)
ec_enc_init:
    mov     [rdi+EC_BUF], rsi
    mov     [rdi+EC_STORAGE], edx
    xor     eax, eax
    mov     [rdi+EC_END_OFFS], eax
    mov     [rdi+EC_END_WINDOW], eax
    mov     [rdi+EC_NEND_BITS], eax
    mov     [rdi+EC_OFFS], eax
    mov     [rdi+EC_VAL], eax
    mov     [rdi+EC_EXT], eax
    mov     [rdi+EC_ERROR], eax
    mov     dword [rdi+EC_NBITS_TOTAL], EC_CODE_BITS+1
    mov     dword [rdi+EC_RNG], EC_CODE_TOP
    mov     dword [rdi+EC_REM], -1
    ret

; ec_enc_carry_out(rdi=ec, esi=c): emit the buffered byte once no carry can
; reach it.  Clobbers EAX, ECX, EDX, ESI, R8.
ec_enc_carry_out:
    cmp     esi, EC_SYM_MAX
    je      .pending
    mov     ecx, esi
    shr     ecx, EC_SYM_BITS                ; carry
    mov     eax, [rdi+EC_REM]
    test    eax, eax
    js      .no_rem
    add     eax, ecx
    ec_put_front
.no_rem:
    cmp     dword [rdi+EC_EXT], 0
    je      .no_ext
.ext_loop:
    lea     eax, [rcx+EC_SYM_MAX]
    ec_put_front
    dec     dword [rdi+EC_EXT]
    jnz     .ext_loop
.no_ext:
    and     esi, EC_SYM_MAX
    mov     [rdi+EC_REM], esi
    ret
.pending:
    inc     dword [rdi+EC_EXT]
    ret

; ec_enc_normalize(rdi=ec).  Clobbers EAX, ECX, EDX, ESI, R8.
ec_enc_normalize:
    cmp     dword [rdi+EC_RNG], EC_CODE_BOT
    ja      .done
    mov     esi, [rdi+EC_VAL]
    shr     esi, EC_CODE_SHIFT
    call    ec_enc_carry_out
    mov     eax, [rdi+EC_VAL]
    shl     eax, EC_SYM_BITS
    and     eax, EC_CODE_TOP-1
    mov     [rdi+EC_VAL], eax
    shl     dword [rdi+EC_RNG], EC_SYM_BITS
    add     dword [rdi+EC_NBITS_TOTAL], EC_SYM_BITS
    jmp     ec_enc_normalize
.done:
    ret

; ec_encode(rdi=ec, esi=fl, edx=fh, ecx=ft)
ec_encode:
    mov     r10d, edx
    mov     r11d, ecx
    mov     eax, [rdi+EC_RNG]
    xor     edx, edx
    div     ecx                             ; r = rng / ft
    jmp     ec_encode_scaled

; ec_encode_bin(rdi=ec, esi=fl, edx=fh, ecx=bits)
ec_encode_bin:
    mov     r10d, edx
    mov     eax, [rdi+EC_RNG]
    shr     eax, cl                         ; r = rng >> bits
    mov     r11d, 1
    shl     r11d, cl                        ; ft
; Shared tail: eax=r, esi=fl, r10d=fh, r11d=ft.
ec_encode_scaled:
    test    esi, esi
    jz      .first
    mov     ecx, r11d
    sub     ecx, esi
    imul    ecx, eax                        ; r * (ft - fl)
    mov     edx, [rdi+EC_RNG]
    sub     edx, ecx
    add     [rdi+EC_VAL], edx
    mov     ecx, r10d
    sub     ecx, esi
    imul    ecx, eax                        ; r * (fh - fl)
    mov     [rdi+EC_RNG], ecx
    jmp     ec_enc_normalize
.first:
    mov     ecx, r11d
    sub     ecx, r10d
    imul    ecx, eax                        ; r * (ft - fh)
    sub     [rdi+EC_RNG], ecx
    jmp     ec_enc_normalize

; ec_enc_bit_logp(rdi=ec, esi=val, edx=logp)
ec_enc_bit_logp:
    mov     eax, [rdi+EC_RNG]
    mov     ecx, edx
    mov     edx, eax
    shr     edx, cl                         ; s
    sub     eax, edx                        ; r - s
    test    esi, esi
    jz      .zero
    add     [rdi+EC_VAL], eax
    mov     [rdi+EC_RNG], edx
    jmp     ec_enc_normalize
.zero:
    mov     [rdi+EC_RNG], eax
    jmp     ec_enc_normalize

; ec_enc_icdf(rdi=ec, esi=s, rdx=icdf, ecx=ftb)
ec_enc_icdf:
    mov     esi, esi
    mov     eax, [rdi+EC_RNG]
    shr     eax, cl                         ; r
    test    esi, esi
    jz      .first
    movzx   ecx, byte [rdx+rsi-1]
    movzx   r8d, byte [rdx+rsi]
    mov     r9d, ecx
    imul    r9d, eax
    mov     r10d, [rdi+EC_RNG]
    sub     r10d, r9d
    add     [rdi+EC_VAL], r10d
    sub     ecx, r8d
    imul    ecx, eax
    mov     [rdi+EC_RNG], ecx
    jmp     ec_enc_normalize
.first:
    movzx   ecx, byte [rdx]
    imul    ecx, eax
    sub     [rdi+EC_RNG], ecx
    jmp     ec_enc_normalize

; ec_enc_uint(rdi=ec, esi=fl, edx=ft)
ec_enc_uint:
    dec     edx                             ; ft - 1
    bsr     ecx, edx
    inc     ecx                             ; ftb
    cmp     ecx, EC_UINT_BITS
    jbe     .small
    sub     ecx, EC_UINT_BITS
    sub     rsp, 24
    mov     [rsp], esi
    mov     [rsp+4], ecx
    shr     edx, cl
    inc     edx                             ; top alphabet
    mov     eax, esi
    shr     eax, cl
    mov     esi, eax
    mov     ecx, edx
    lea     edx, [rax+1]
    call    ec_encode
    mov     ecx, [rsp+4]
    mov     esi, 1
    shl     esi, cl
    dec     esi
    and     esi, [rsp]
    mov     edx, ecx
    add     rsp, 24
    jmp     ec_enc_bits
.small:
    lea     ecx, [rdx+1]
    lea     edx, [rsi+1]
    jmp     ec_encode

; ec_enc_bits(rdi=ec, esi=fl, edx=bits)
ec_enc_bits:
    mov     r10d, edx
    mov     eax, [rdi+EC_END_WINDOW]
    mov     ecx, [rdi+EC_NEND_BITS]
    lea     r11d, [rcx+r10]
    cmp     r11d, EC_WINDOW_SIZE
    jbe     .fits
.flush:
    ec_put_back
    shr     eax, EC_SYM_BITS
    sub     ecx, EC_SYM_BITS
    cmp     ecx, EC_SYM_BITS
    jge     .flush
.fits:
    mov     r11d, esi
    shl     r11d, cl
    or      eax, r11d
    add     ecx, r10d
    mov     [rdi+EC_END_WINDOW], eax
    mov     [rdi+EC_NEND_BITS], ecx
    add     [rdi+EC_NBITS_TOTAL], r10d
    ret

; ec_enc_patch_initial_bits(rdi=ec, esi=val, edx=nbits): overwrite the first
; nbits of the stream after they were coded with equiprobable symbols.
ec_enc_patch_initial_bits:
    mov     r8d, edx
    mov     ecx, edx
    mov     eax, 1
    shl     eax, cl
    dec     eax
    mov     ecx, EC_SYM_BITS
    sub     ecx, r8d                        ; shift
    shl     eax, cl                         ; mask
    shl     esi, cl                         ; val << shift
    cmp     dword [rdi+EC_OFFS], 0
    je      .unflushed
    mov     rdx, [rdi+EC_BUF]
    movzx   r9d, byte [rdx]
    not     eax
    and     r9d, eax
    or      r9d, esi
    mov     [rdx], r9b
    ret
.unflushed:
    mov     r9d, [rdi+EC_REM]
    test    r9d, r9d
    js      .in_val
    not     eax
    and     r9d, eax
    or      r9d, esi
    mov     [rdi+EC_REM], r9d
    ret
.in_val:
    mov     r10d, EC_CODE_TOP
    mov     ecx, r8d
    shr     r10d, cl
    cmp     [rdi+EC_RNG], r10d
    ja      .too_early
    shl     eax, EC_CODE_SHIFT
    not     eax
    and     [rdi+EC_VAL], eax
    shl     esi, EC_CODE_SHIFT
    or      [rdi+EC_VAL], esi
    ret
.too_early:
    mov     dword [rdi+EC_ERROR], -1
    ret

; ec_enc_shrink(rdi=ec, esi=size): move the raw-bit tail to the new end.
ec_enc_shrink:
    mov     ecx, [rdi+EC_END_OFFS]
    mov     rdx, [rdi+EC_BUF]
    mov     eax, esi
    sub     eax, ecx
    lea     r8, [rdx+rax]                   ; destination (not above source)
    mov     eax, [rdi+EC_STORAGE]
    sub     eax, ecx
    lea     r9, [rdx+rax]
    test    ecx, ecx
    jz      .moved
.copy:
    mov     al, [r9]
    mov     [r8], al
    inc     r9
    inc     r8
    dec     ecx
    jnz     .copy
.moved:
    mov     [rdi+EC_STORAGE], esi
    ret

; ec_enc_done(rdi=ec): flush the minimum number of bits that decode the
; coded symbols regardless of what follows, then the raw-bit window.
ec_enc_done:
    bsr     ecx, dword [rdi+EC_RNG]
    inc     ecx
    mov     r10d, EC_CODE_BITS
    sub     r10d, ecx                       ; l
    mov     ecx, r10d
    mov     r11d, EC_CODE_TOP-1
    shr     r11d, cl                        ; msk
    mov     eax, [rdi+EC_VAL]
    add     eax, r11d
    mov     edx, r11d
    not     edx
    and     eax, edx                        ; end
    mov     edx, eax
    or      edx, r11d
    mov     ecx, [rdi+EC_VAL]
    add     ecx, [rdi+EC_RNG]
    cmp     edx, ecx
    jb      .have_end
    inc     r10d
    shr     r11d, 1
    mov     eax, [rdi+EC_VAL]
    add     eax, r11d
    mov     edx, r11d
    not     edx
    and     eax, edx
.have_end:
    mov     r11d, eax
.flush_end:
    test    r10d, r10d
    jle     .flush_rem
    mov     esi, r11d
    shr     esi, EC_CODE_SHIFT
    call    ec_enc_carry_out
    shl     r11d, EC_SYM_BITS
    and     r11d, EC_CODE_TOP-1
    sub     r10d, EC_SYM_BITS
    jmp     .flush_end
.flush_rem:
    cmp     dword [rdi+EC_REM], 0
    jge     .carry
    cmp     dword [rdi+EC_EXT], 0
    je      .window
.carry:
    xor     esi, esi
    call    ec_enc_carry_out
.window:
    mov     eax, [rdi+EC_END_WINDOW]
    mov     ecx, [rdi+EC_NEND_BITS]
.window_loop:
    cmp     ecx, EC_SYM_BITS
    jl      .window_done
    ec_put_back
    shr     eax, EC_SYM_BITS
    sub     ecx, EC_SYM_BITS
    jmp     .window_loop
.window_done:
    cmp     dword [rdi+EC_ERROR], 0
    jne     .ret
    mov     r8d, [rdi+EC_OFFS]
    mov     r9d, [rdi+EC_STORAGE]
    sub     r9d, [rdi+EC_END_OFFS]
    mov     rdx, [rdi+EC_BUF]
.clear:
    cmp     r8d, r9d
    jae     .cleared
    mov     byte [rdx+r8], 0
    inc     r8d
    jmp     .clear
.cleared:
    test    ecx, ecx
    jle     .ret
    mov     r8d, [rdi+EC_END_OFFS]
    cmp     r8d, [rdi+EC_STORAGE]
    jb      .room
    mov     dword [rdi+EC_ERROR], -1
    ret
.room:
    neg     r10d                            ; l = -l
    mov     r9d, [rdi+EC_OFFS]
    add     r9d, r8d
    cmp     r9d, [rdi+EC_STORAGE]
    jb      .merge
    cmp     r10d, ecx
    jge     .merge
    mov     ecx, r10d
    mov     r9d, 1
    shl     r9d, cl
    dec     r9d
    and     eax, r9d
    mov     dword [rdi+EC_ERROR], -1
.merge:
    mov     r9d, [rdi+EC_STORAGE]
    sub     r9d, r8d
    dec     r9d
    or      [rdx+r9], al
.ret:
    ret

section '.rodata' align 16

; Upper thresholds of each 1/8-bit step of log2(r/2^15), r in [2^15, 2^16).
ec_tell_correction:
    dd      35733, 38967, 42495, 46340, 50535, 55109, 60097, 65535
