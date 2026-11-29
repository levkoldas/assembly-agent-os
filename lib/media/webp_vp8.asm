; webp_vp8.asm - VP8 key-frame decoder (the lossy WebP bitstream).
;
; RFC 6386 "VP8 Data Format and Decoding Guide", key frames only (WebP
; carries exactly one intra frame per 'VP8 ' chunk):
;   - boolean entropy decoder (section 7) with 56-bit bulk refill; its
;     arithmetic, the probability-128 sign read and the end-of-data rule
;     follow libwebp's VP8BitReader so streams libwebp accepts decode
;     identically;
;   - frame header (sections 9.2-9.11): segmentation with per-segment
;     quantizer / filter level, loop-filter type, level, sharpness and
;     reference/mode deltas, 1/2/4/8 token partitions, quantizer indices
;     and deltas (section 14.1 tables, y2 dc * 2, y2 ac * 155/100 >= 8),
;     coefficient probability updates (section 13.4), skip probability;
;   - per-macroblock segment id, skip flag, 16x16 / 4x4 luma modes with
;     contextual subblock mode probabilities, chroma mode (sections 11.2-
;     11.5);
;   - DCT/WHT token decoding (section 13) with the above/left non-zero
;     contexts, zig-zag order and dequantization (int16 products);
;   - intra prediction (section 12): 16x16 and 8x8 DC/V/H/TM with edge
;     DC variants, ten 4x4 subblock modes with the macroblock's above-right
;     samples replicated down its right column, using unfiltered
;     neighbours (127 above the frame, 129 left of it);
;   - inverse WHT and DCT (section 14.3-14.4; 20091/35468 multipliers),
;     with libwebp's DC-only / three-coefficient shortcuts, which are exact;
;   - normal and simple loop filters (section 15) per macroblock right
;     after its reconstruction, with the interior/edge limits,
;     high-edge-variance threshold and sharpness rules of section 15.2 /
;     9.6.  Reconstruction never reads filtered samples (its above row and
;     left column come from unfiltered copies), so filtering a macroblock
;     once its reconstruction and the filtering of every macroblock that
;     precedes it in raster order and touches the same pixels (left,
;     above, above-right) are done equals the spec's raster order.
; Macroblock-row wavefront (libvpx vp8/decoder/threading.c
; mt_decode_mb_rows; RFC 6386 section 9.5): row r reads its tokens from
; partition r mod N, its modes from the first partition, its contexts
; from row r-1 (above non-zero flags, unfiltered above samples, above
; modes) and its above-right samples from row r-1, column x+1.  Rows are
; cut into chunks of WEBP_MB_CHUNK macroblocks; chunk (r, c) runs after
; chunk (r, c-1), after chunk (r-1, c+1) (the last chunk: (r-1, C-1)) -
; at least the two-macroblock above-right lag libvpx keeps, which also
; orders every loop-filter overlap - and after the last chunk of row r-N
; (same token partition).  Chunk (r, 0) first parses row r's modes from
; the first partition, so mode parsing follows row order.  The contexts
; a row carries left to right (left non-zero flags and samples, the token
; partition's reader) live in one of N row slots (copies of the context),
; slot r mod N, free again once row r-N finished.  With one partition the
; rows run in order and the parallelism is the caller's output stage.
; Output: Y, Cb, Cr planes covering whole macroblocks (webp_priv.inc).
; Time O(pixels + coded bits); memory webp_vp8_work_size(): the planes,
; per-column above contexts (40 bytes per macroblock column), a 3.7 KiB
; context plus up to 8 row slots (a context copy and 32 bytes of parsed
; modes per macroblock column each).

format ELF64
use64

include 'lib/media/webp_priv.inc'

public webp_vp8_setup
public webp_vp8_chunk
public webp_vp8_work_size

extrn webp_arena_alloc
extrn webp_arena_zero

; Boolean decoder record (libwebp VP8BitReader).
BR_VALUE        = 0             ; u64 pending bits
BR_RANGE        = 8             ; u32 range - 1
BR_BITS         = 12            ; i32 bits in BR_VALUE beyond 8 (-8 = empty)
BR_BUF          = 16            ; u64 next byte
BR_END          = 24            ; u64 end of data
BR_MAX          = 32            ; u64 last position for an 8-byte load
BR_EOF          = 40            ; u32 data exhausted once
BR_SIZE         = 64

; Decoder context.
VC_BR           = 0             ; first partition
VC_PARTS        = 64            ; 8 token partitions
VC_NPARTS_M1    = 576
VC_MBW          = 580
VC_MBH          = 584
VC_WIDTH        = 588
VC_HEIGHT       = 592
VC_USE_SEG      = 596
VC_UPDATE_MAP   = 600
VC_ABS_DELTA    = 604
VC_SEG_Q        = 608           ; i32 [4]
VC_SEG_LF       = 624           ; i32 [4]
VC_SEG_PROB     = 640           ; u8 [3]
VC_SIMPLE       = 644
VC_LEVEL        = 648
VC_SHARP        = 652
VC_USE_LFD      = 656
VC_REF_LFD      = 660           ; i32 [4]
VC_MODE_LFD     = 676           ; i32 [4]
VC_FILTER_TYPE  = 692           ; 0 off, 1 simple, 2 normal
VC_USE_SKIP     = 696
VC_SKIP_P       = 700
VC_DQM          = 704           ; per segment u32 y1 (dc | ac << 16),
                                ;   y2, uv: 12 bytes, stride 16
VC_FSTR         = 768           ; [segment 4][i4x4 2] {limit, ilevel, inner,
                                ;   hev} bytes
VC_SEGMENT      = 800           ; current macroblock
VC_SKIP         = 804
VC_IS4          = 808
VC_UVMODE       = 812
VC_IMODES       = 816           ; u8 [16]
VC_INTRA_L      = 832           ; u8 [4] left subblock modes
VC_LEFT_NZ      = 836
VC_LEFT_NZDC    = 840
VC_NZ_Y         = 844
VC_NZ_UV        = 848
VC_MBX          = 852
VC_MBY          = 856
VC_FINFO        = 860           ; current {limit, ilevel, inner, hev}
VC_PROBA        = 896           ; u8 [4][8][3][11]
VC_COEFFS       = 1984          ; i16 [384]
VC_YUVB         = 2752          ; u8 [32 * 26] reconstruction block
VC_INTRA_T      = 3584          ; u64 u8 [4 * mbw]
VC_NZ_T         = 3592          ; u64 u8 [2 * mbw] {nz, nz_dc}
VC_YUV_T        = 3600          ; u64 u8 [32 * mbw] unfiltered above rows
VC_YPLANE       = 3608
VC_UPLANE       = 3616
VC_VPLANE       = 3624
VC_YSTRIDE      = 3632
VC_UVSTRIDE     = 3636
VC_SLOTS        = 3640          ; u64 row slots (master context)
VC_MROW         = 3648          ; u64 parsed modes of the slot's row: per
                                ;   macroblock VC_SEGMENT..VC_IMODES copy
VC_SIZE         = 3712
MODE_BYTES      = 32            ; VC_SEGMENT .. VC_IMODES + 16

if VC_IMODES + 16 - VC_SEGMENT <> MODE_BYTES | VC_SIZE and 63
    err "webp_vp8: context layout"
end if

BPS             = 32
Y_OFF           = BPS * 1 + 8
U_OFF           = Y_OFF + BPS * 16 + BPS
V_OFF           = U_OFF + 16

section '.rodata' align 64

; Loop filter kernel constants.
lf_sign:        times 16 db 0x80
lf_kfe:         times 16 db 0xfe
lf_k3:          times 16 db 3
lf_k4:          times 16 db 4
lf_k64:         times 16 db 64
lf_k9:          times 8 dw 0x0900
lf_k63:         times 8 dw 63

include 'lib/media/webp_vp8_tables.inc'

vp8_zigzag:
    db 0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15
vp8_bands:
    db 0, 1, 2, 3, 6, 4, 5, 6, 6, 6, 6, 6, 6, 6, 6, 7, 0
; DCT_CAT3..6 extra-bit probabilities (RFC 6386 section 13.2), 0-ended.
vp8_cat3:
    db 173, 148, 140, 0
vp8_cat4:
    db 176, 155, 140, 135, 0
vp8_cat5:
    db 180, 157, 141, 134, 130, 0
vp8_cat6:
    db 254, 254, 243, 230, 196, 177, 153, 140, 133, 130, 129, 0
vp8_cat_offset:
    db vp8_cat3 - vp8_cat3, vp8_cat4 - vp8_cat3, vp8_cat5 - vp8_cat3
    db vp8_cat6 - vp8_cat3
; Subblock mode tree (RFC 6386 section 11.2, modes numbered as in
; webp_vp8_tables.inc): entries <= 0 are leaves -mode.
vp8_bmode_tree:
    db 0, 1, -1, 2, -2, 3, 4, 6, -3, 5, -4, -5, -6, 7, -7, 8, -8, -9
; Raster offsets of the 16 luma subblocks in the reconstruction block.
vp8_scan:
    dw 0, 4, 8, 12, 4*BPS, 4*BPS+4, 4*BPS+8, 4*BPS+12
    dw 8*BPS, 8*BPS+4, 8*BPS+8, 8*BPS+12
    dw 12*BPS, 12*BPS+4, 12*BPS+8, 12*BPS+12

; Subblock predictor taps for modes VE..HU (2..9): per output pixel (raster
; order) three indexes into the edge array f[] built by vp8_pred4
; (f0 = f1 = L, f2 = K, f3 = J, f4 = I, f5 = X (above-left), f6..f13 =
; A..H (above, above-right), f14 = H); a third index of 255 selects
; AVG2 of the first two, otherwise AVG3.
vp8_pred4_taps:
    db 5, 6, 7, 6, 7, 8, 7, 8, 9, 8, 9, 10, 5, 6, 7, 6, 7, 8, 7, 8, 9, 8, 9, 10
    db 5, 6, 7, 6, 7, 8, 7, 8, 9, 8, 9, 10, 5, 6, 7, 6, 7, 8, 7, 8, 9, 8, 9, 10
    db 5, 4, 3, 5, 4, 3, 5, 4, 3, 5, 4, 3, 4, 3, 2, 4, 3, 2, 4, 3, 2, 4, 3, 2
    db 3, 2, 1, 3, 2, 1, 3, 2, 1, 3, 2, 1, 2, 1, 1, 2, 1, 1, 2, 1, 1, 2, 1, 1
    db 4, 5, 6, 5, 6, 7, 6, 7, 8, 7, 8, 9, 3, 4, 5, 4, 5, 6, 5, 6, 7, 6, 7, 8
    db 2, 3, 4, 3, 4, 5, 4, 5, 6, 5, 6, 7, 1, 2, 3, 2, 3, 4, 3, 4, 5, 4, 5, 6
    db 5, 6, 255, 6, 7, 255, 7, 8, 255, 8, 9, 255, 4, 5, 6, 5, 6, 7, 6, 7, 8, 7, 8, 9
    db 3, 4, 5, 5, 6, 255, 6, 7, 255, 7, 8, 255, 2, 3, 4, 4, 5, 6, 5, 6, 7, 6, 7, 8
    db 6, 7, 8, 7, 8, 9, 8, 9, 10, 9, 10, 11, 7, 8, 9, 8, 9, 10, 9, 10, 11, 10, 11, 12
    db 8, 9, 10, 9, 10, 11, 10, 11, 12, 11, 12, 13, 9, 10, 11, 10, 11, 12, 11, 12, 13, 12, 13, 14
    db 6, 7, 255, 7, 8, 255, 8, 9, 255, 9, 10, 255, 6, 7, 8, 7, 8, 9, 8, 9, 10, 9, 10, 11
    db 7, 8, 255, 8, 9, 255, 9, 10, 255, 10, 11, 12, 7, 8, 9, 8, 9, 10, 9, 10, 11, 11, 12, 13
    db 4, 5, 255, 4, 5, 6, 5, 6, 7, 6, 7, 8, 3, 4, 255, 3, 4, 5, 4, 5, 255, 4, 5, 6
    db 2, 3, 255, 2, 3, 4, 3, 4, 255, 3, 4, 5, 1, 2, 255, 1, 2, 3, 2, 3, 255, 2, 3, 4
    db 4, 3, 255, 4, 3, 2, 3, 2, 255, 3, 2, 1, 3, 2, 255, 3, 2, 1, 2, 1, 255, 2, 1, 1
    db 2, 1, 255, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1

section '.text' executable

; webp_vp8_work_size(edi=width, esi=height) -> rax bytes
webp_vp8_work_size:
    lea eax, [rdi + 15]
    shr eax, 4                      ; mbw
    lea ecx, [rsi + 15]
    shr ecx, 4                      ; mbh
    mov edx, eax
    imul rdx, rcx
    shl rdx, 8                      ; luma
    mov r8, rdx
    shr r8, 1                       ; both chroma planes
    add rdx, r8
    imul eax, 4 + 2 + 32 + 8 * MODE_BYTES
    add rdx, rax
    add rdx, 9 * VC_SIZE + 9 * 64   ; master + 8 row slots, 9 allocations
    mov rax, rdx
    ret

; ---------------------------------------------------------------------------
; Boolean decoder.  rdi = BR* throughout.

; vp8_br_init(rdi=BR*, rsi=data, rdx=bytes)
vp8_br_init:
    mov qword [rdi + BR_VALUE], 0
    mov dword [rdi + BR_RANGE], 254
    mov dword [rdi + BR_BITS], -8
    mov dword [rdi + BR_EOF], 0
    mov [rdi + BR_BUF], rsi
    lea rax, [rsi + rdx]
    mov [rdi + BR_END], rax
    mov rax, rsi
    cmp rdx, 8
    jb .max
    lea rax, [rsi + rdx - 7]
.max:
    mov [rdi + BR_MAX], rax
    jmp vp8_load

; vp8_load: refill (libwebp VP8LoadNewBytes / VP8LoadFinalBytes).
; Clobbers rax, rdx.
vp8_load:
    mov rax, [rdi + BR_BUF]
    cmp rax, [rdi + BR_MAX]
    jae .final
    mov rdx, [rax]
    bswap rdx
    shr rdx, 8
    add rax, 7
    mov [rdi + BR_BUF], rax
    mov rax, [rdi + BR_VALUE]
    shl rax, 56
    or rax, rdx
    mov [rdi + BR_VALUE], rax
    add dword [rdi + BR_BITS], 56
    ret
.final:
    cmp rax, [rdi + BR_END]
    jae .past
    movzx edx, byte [rax]
    inc rax
    mov [rdi + BR_BUF], rax
    mov rax, [rdi + BR_VALUE]
    shl rax, 8
    or rax, rdx
    mov [rdi + BR_VALUE], rax
    add dword [rdi + BR_BITS], 8
    ret
.past:
    cmp dword [rdi + BR_EOF], 0
    jne .exhausted
    shl qword [rdi + BR_VALUE], 8
    add dword [rdi + BR_BITS], 8
    mov dword [rdi + BR_EOF], 1
    ret
.exhausted:
    mov dword [rdi + BR_BITS], 0
    ret

; vp8_get_bit(rdi=BR*, esi=probability) -> eax bit.
; Clobbers rax, rcx, rdx, r8.
vp8_get_bit:
    mov ecx, [rdi + BR_BITS]
    test ecx, ecx
    jns .loaded
    call vp8_load
    mov ecx, [rdi + BR_BITS]
.loaded:
    mov eax, [rdi + BR_RANGE]
    imul eax, esi
    shr eax, 8                      ; split
    mov r8, [rdi + BR_VALUE]
    mov rdx, r8
    shr rdx, cl
    cmp rdx, rax
    ja .one
    lea edx, [eax + 1]              ; range = split + 1
    xor eax, eax
    jmp .norm
.one:
    lea rdx, [rax + 1]
    shl rdx, cl
    sub r8, rdx
    mov [rdi + BR_VALUE], r8
    mov edx, [rdi + BR_RANGE]
    sub edx, eax                    ; range - 1 - split
    mov eax, 1
.norm:
    bsr r8d, edx
    xor r8d, 7
    mov ecx, r8d
    shl edx, cl
    dec edx
    mov [rdi + BR_RANGE], edx
    sub [rdi + BR_BITS], r8d
    ret

; vp8_get_signed(rdi=BR*, esi=v) -> eax +v or -v (one bit at probability
; 1/2, libwebp VP8GetSigned).  Clobbers rax, rcx, rdx, r8.
vp8_get_signed:
    mov ecx, [rdi + BR_BITS]
    test ecx, ecx
    jns .loaded
    call vp8_load
    mov ecx, [rdi + BR_BITS]
.loaded:
    mov edx, [rdi + BR_RANGE]
    shr edx, 1                      ; split
    mov r8, [rdi + BR_VALUE]
    shr r8, cl
    mov eax, edx
    sub eax, r8d
    sar eax, 31                     ; -1 when value > split
    dec dword [rdi + BR_BITS]
    add [rdi + BR_RANGE], eax
    or dword [rdi + BR_RANGE], 1
    inc edx
    and edx, eax
    shl rdx, cl
    sub [rdi + BR_VALUE], rdx
    mov edx, esi
    xor edx, eax
    sub edx, eax
    mov eax, edx
    ret

; vp8_get_value(rdi=BR*, esi=bits) -> eax unsigned literal, MSB first.
; Clobbers rax, rcx, rdx, r8, r9, r10.
vp8_get_value:
    mov r9d, esi
    xor r10d, r10d
.bit:
    test r9d, r9d
    jz .done
    dec r9d
    mov esi, 0x80
    call vp8_get_bit
    mov ecx, r9d
    shl eax, cl
    or r10d, eax
    jmp .bit
.done:
    mov eax, r10d
    ret

; vp8_get_signed_value(rdi=BR*, esi=bits) -> eax magnitude then sign bit.
vp8_get_signed_value:
    call vp8_get_value
    push rax
    mov esi, 0x80
    call vp8_get_bit
    mov edx, eax
    pop rax
    test edx, edx
    jz .ret
    neg eax
.ret:
    ret

; vp8_flag_value(rdi=BR*, esi=bits) -> eax: flag ? signed value : 0.
vp8_flag_value:
    push rsi
    mov esi, 0x80
    call vp8_get_bit
    pop rsi
    test eax, eax
    jz .ret
    call vp8_get_signed_value
.ret:
    ret

; ---------------------------------------------------------------------------
; webp_vp8_setup(rdi=payload, rsi=bytes, rdx=ARENA*, rcx=VP8_PLANES*)
;   -> eax status: frame header, partitions, buffers and row slots; the
;   planes are filled by webp_vp8_chunk.
DEC_PAYLOAD     = 0
DEC_BYTES       = 8
DEC_ARENA       = 16
DEC_PLANES      = 24
DEC_PART0       = 32            ; u64 first partition bytes
DEC_FRAME       = 40

webp_vp8_setup:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, DEC_FRAME + 8
    mov [rsp + DEC_PAYLOAD], rdi
    mov [rsp + DEC_BYTES], rsi
    mov [rsp + DEC_ARENA], rdx
    mov [rsp + DEC_PLANES], rcx
    mov rdi, rdx
    mov esi, VC_SIZE
    call webp_arena_alloc
    test rax, rax
    jz .budget
    mov rbx, rax
    mov rdi, rax
    mov esi, VC_SIZE
    call webp_arena_zero
    ; frame tag and key-frame header (validated by the container pass)
    mov r12, [rsp + DEC_PAYLOAD]
    mov r13, [rsp + DEC_BYTES]
    movzx eax, word [r12]
    movzx ecx, byte [r12 + 2]
    shl ecx, 16
    or eax, ecx
    shr eax, 5
    mov [rsp + DEC_PART0], rax
    movzx eax, word [r12 + 6]
    and eax, 0x3fff
    mov [rbx + VC_WIDTH], eax
    add eax, 15
    shr eax, 4
    mov [rbx + VC_MBW], eax
    movzx eax, word [r12 + 8]
    and eax, 0x3fff
    mov [rbx + VC_HEIGHT], eax
    add eax, 15
    shr eax, 4
    mov [rbx + VC_MBH], eax
    add r12, 10
    sub r13, 10
    mov rdx, [rsp + DEC_PART0]
    cmp rdx, r13
    ja .truncated
    lea rdi, [rbx + VC_BR]
    mov rsi, r12
    call vp8_br_init
    add r12, [rsp + DEC_PART0]
    sub r13, [rsp + DEC_PART0]
    lea rdi, [rbx + VC_BR]
    mov esi, 0x80
    call vp8_get_bit                ; colour space (ignored)
    mov esi, 0x80
    call vp8_get_bit                ; clamping type (decoder always clamps)
    ; segment header (RFC 6386 section 9.3)
    mov dword [rbx + VC_ABS_DELTA], 1
    mov dword [rbx + VC_SEG_PROB], 0x00ffffff
    mov esi, 0x80
    call vp8_get_bit
    mov [rbx + VC_USE_SEG], eax
    test eax, eax
    jz .filter_header
    mov esi, 0x80
    call vp8_get_bit
    mov [rbx + VC_UPDATE_MAP], eax
    mov esi, 0x80
    call vp8_get_bit
    test eax, eax
    jz .seg_map
    mov esi, 0x80
    call vp8_get_bit
    mov [rbx + VC_ABS_DELTA], eax
    xor r14d, r14d
.seg_q:
    mov esi, 7
    call vp8_flag_value
    mov [rbx + VC_SEG_Q + r14*4], eax
    inc r14d
    cmp r14d, 4
    jb .seg_q
    xor r14d, r14d
.seg_lf:
    mov esi, 6
    call vp8_flag_value
    mov [rbx + VC_SEG_LF + r14*4], eax
    inc r14d
    cmp r14d, 4
    jb .seg_lf
.seg_map:
    cmp dword [rbx + VC_UPDATE_MAP], 0
    je .filter_header
    xor r14d, r14d
.seg_prob:
    mov esi, 0x80
    call vp8_get_bit
    mov ecx, 255
    test eax, eax
    jz .seg_prob_store
    mov esi, 8
    call vp8_get_value
    mov ecx, eax
.seg_prob_store:
    mov [rbx + VC_SEG_PROB + r14], cl
    inc r14d
    cmp r14d, 3
    jb .seg_prob
.filter_header:
    ; loop filter header (section 9.6)
    mov esi, 0x80
    call vp8_get_bit
    mov [rbx + VC_SIMPLE], eax
    mov esi, 6
    call vp8_get_value
    mov [rbx + VC_LEVEL], eax
    mov esi, 3
    call vp8_get_value
    mov [rbx + VC_SHARP], eax
    mov esi, 0x80
    call vp8_get_bit
    mov [rbx + VC_USE_LFD], eax
    test eax, eax
    jz .filter_type
    mov esi, 0x80
    call vp8_get_bit
    test eax, eax
    jz .filter_type
    xor r14d, r14d
.lfd:
    mov esi, 0x80
    call vp8_get_bit
    test eax, eax
    jz .lfd_next
    mov esi, 6
    call vp8_get_signed_value
    mov [rbx + VC_REF_LFD + r14*4], eax
.lfd_next:
    inc r14d
    cmp r14d, 8                     ; 4 reference then 4 mode deltas
    jb .lfd
.filter_type:
    xor eax, eax
    cmp dword [rbx + VC_LEVEL], 0
    je .ft
    mov eax, 2
    cmp dword [rbx + VC_SIMPLE], 0
    je .ft
    mov eax, 1
.ft:
    mov [rbx + VC_FILTER_TYPE], eax
    ; token partitions (section 9.5)
    mov esi, 2
    call vp8_get_value
    mov ecx, eax
    mov eax, 1
    shl eax, cl
    dec eax
    mov [rbx + VC_NPARTS_M1], eax
    mov r14d, eax                   ; sized partitions
    lea rax, [r14 + r14*2]
    cmp r13, rax
    jb .truncated
    mov rbp, r12                    ; size table
    lea r12, [r12 + rax]            ; first partition data
    sub r13, rax                    ; bytes left
    xor r15d, r15d
.part:
    cmp r15d, r14d
    jae .last_part
    movzx edx, word [rbp]
    movzx eax, byte [rbp + 2]
    shl eax, 16
    or edx, eax
    cmp rdx, r13
    cmova rdx, r13
    mov eax, r15d
    shl eax, 6
    lea rdi, [rbx + VC_PARTS + rax]
    mov rsi, r12
    push rdx
    call vp8_br_init
    pop rdx
    add r12, rdx
    sub r13, rdx
    add rbp, 3
    inc r15d
    jmp .part
.last_part:
    test r13, r13
    jz .truncated                   ; last partition must not be empty
    mov eax, r14d
    shl eax, 6
    lea rdi, [rbx + VC_PARTS + rax]
    mov rsi, r12
    mov rdx, r13
    call vp8_br_init
    call vp8_parse_quant
    lea rdi, [rbx + VC_BR]
    mov esi, 0x80
    call vp8_get_bit                ; refresh_entropy_probs (ignored)
    call vp8_parse_proba
    cmp dword [rbx + VC_BR + BR_EOF], 0
    jne .bitstream
    ; buffers
    mov r14, [rsp + DEC_ARENA]
    mov esi, [rbx + VC_MBW]
    shl esi, 2
    mov rdi, r14
    call webp_arena_alloc
    test rax, rax
    jz .budget
    mov [rbx + VC_INTRA_T], rax
    mov rdi, rax
    call webp_arena_zero            ; B_DC_PRED
    mov esi, [rbx + VC_MBW]
    shl esi, 1
    mov rdi, r14
    call webp_arena_alloc
    test rax, rax
    jz .budget
    mov [rbx + VC_NZ_T], rax
    mov rdi, rax
    call webp_arena_zero
    mov esi, [rbx + VC_MBW]
    shl esi, 5
    mov rdi, r14
    call webp_arena_alloc
    test rax, rax
    jz .budget
    mov [rbx + VC_YUV_T], rax
    mov eax, [rbx + VC_MBW]
    shl eax, 4
    mov [rbx + VC_YSTRIDE], eax
    shr eax, 1
    mov [rbx + VC_UVSTRIDE], eax
    mov eax, [rbx + VC_MBW]
    mov esi, [rbx + VC_MBH]
    imul rsi, rax
    shl rsi, 8
    mov rdi, r14
    call webp_arena_alloc
    test rax, rax
    jz .budget
    mov [rbx + VC_YPLANE], rax
    shr rsi, 2
    call webp_arena_alloc
    test rax, rax
    jz .budget
    mov [rbx + VC_UPLANE], rax
    call webp_arena_alloc
    test rax, rax
    jz .budget
    mov [rbx + VC_VPLANE], rax
    call vp8_filter_strengths
    ; row slots: copies of the finished context, then their mode rows
    mov eax, [rbx + VC_NPARTS_M1]
    inc eax
    imul esi, eax, VC_SIZE
    mov rdi, r14
    call webp_arena_alloc
    test rax, rax
    jz .budget
    mov [rbx + VC_SLOTS], rax
    mov eax, [rbx + VC_NPARTS_M1]
    inc eax
    imul eax, [rbx + VC_MBW]
    shl eax, 5                      ; MODE_BYTES
    mov esi, eax
    mov rdi, r14
    call webp_arena_alloc
    test rax, rax
    jz .budget
    mov r12, rax                    ; next mode row
    xor r15d, r15d
.slot:
    imul edi, r15d, VC_SIZE
    add rdi, [rbx + VC_SLOTS]
    mov rsi, rbx
    mov ecx, VC_SIZE / 8
    rep movsq
    sub rdi, VC_SIZE
    mov [rdi + VC_MROW], r12
    mov eax, [rbx + VC_MBW]
    shl eax, 5
    add r12, rax
    inc r15d
    cmp r15d, [rbx + VC_NPARTS_M1]
    jbe .slot
.finished:
    mov rdi, [rsp + DEC_PLANES]
    mov rax, [rbx + VC_YPLANE]
    mov [rdi + VP8P_Y], rax
    mov rax, [rbx + VC_UPLANE]
    mov [rdi + VP8P_U], rax
    mov rax, [rbx + VC_VPLANE]
    mov [rdi + VP8P_V], rax
    mov eax, [rbx + VC_YSTRIDE]
    mov [rdi + VP8P_YSTRIDE], eax
    mov eax, [rbx + VC_UVSTRIDE]
    mov [rdi + VP8P_UVSTRIDE], eax
    mov eax, [rbx + VC_WIDTH]
    mov [rdi + VP8P_WIDTH], eax
    mov eax, [rbx + VC_HEIGHT]
    mov [rdi + VP8P_HEIGHT], eax
    mov [rdi + VP8P_CTX], rbx
    mov eax, [rbx + VC_NPARTS_M1]
    inc eax
    mov [rdi + VP8P_NPARTS], eax
    mov eax, [rbx + VC_MBW]
    mov [rdi + VP8P_MBW], eax
    mov eax, [rbx + VC_MBH]
    mov [rdi + VP8P_MBH], eax
    xor eax, eax
.ret:
    add rsp, DEC_FRAME + 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.budget:
    mov eax, WEBP_E_BUDGET
    jmp .ret
.truncated:
    mov eax, WEBP_E_TRUNCATED
    jmp .ret
.bitstream:
    mov eax, WEBP_E_BITSTREAM
    jmp .ret

; ---------------------------------------------------------------------------
; webp_vp8_chunk(rdi=VP8P_CTX, esi=row r, edx=chunk c, ecx=chunks C) -> eax
; WEBP_OK | WEBP_E_TRUNCATED: macroblocks [c WEBP_MB_CHUNK, (c+1)
; WEBP_MB_CHUNK) of row r (the whole row when C = 1) in row slot r mod N;
; chunk 0 first resets the slot's row state and parses the row's modes
; with the master context.  The caller orders the chunks as described in
; the header.
CK_MASTER       = 0
CK_X1           = 8
CK_FRAME        = 16
if WEBP_MB_CHUNK <> 8
    err "webp_vp8_chunk shifts by log2 WEBP_MB_CHUNK"
end if
webp_vp8_chunk:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, CK_FRAME + 8
    mov [rsp + CK_MASTER], rdi
    mov r13d, esi                   ; row
    mov eax, esi
    and eax, [rdi + VC_NPARTS_M1]
    mov r14d, eax                   ; slot = partition
    imul ebx, eax, VC_SIZE
    add rbx, [rdi + VC_SLOTS]
    mov r12d, edx
    shl r12d, 3                     ; x0 = c * WEBP_MB_CHUNK (8)
    lea eax, [r12 + WEBP_MB_CHUNK]
    cmp ecx, 1
    jne .x1
    mov eax, [rdi + VC_MBW]
.x1:
    cmp eax, [rdi + VC_MBW]
    jbe .x1_ok
    mov eax, [rdi + VC_MBW]
.x1_ok:
    mov [rsp + CK_X1], eax
    test edx, edx
    jnz .mbs
    ; row start: slot state, then the row's modes (first partition)
    mov [rbx + VC_MBY], r13d
    xor eax, eax
    mov [rbx + VC_LEFT_NZ], eax
    mov [rbx + VC_LEFT_NZDC], eax
    call vp8_row_borders
    mov rbp, rbx
    mov rbx, [rsp + CK_MASTER]
    mov dword [rbx + VC_INTRA_L], 0
    xor r15d, r15d
.mode:
    mov [rbx + VC_MBX], r15d
    call vp8_parse_modes
    mov rdi, r15
    shl rdi, 5
    add rdi, [rbp + VC_MROW]
    movdqu xmm0, [rbx + VC_SEGMENT]
    movdqu xmm1, [rbx + VC_SEGMENT + 16]
    movdqu [rdi], xmm0
    movdqu [rdi + 16], xmm1
    inc r15d
    cmp r15d, [rbx + VC_MBW]
    jb .mode
    cmp dword [rbx + VC_BR + BR_EOF], 0
    mov rbx, rbp
    jne .truncated
.mbs:
    cmp r12d, [rsp + CK_X1]
    jae .ok
    mov [rbx + VC_MBX], r12d
    mov rax, r12
    shl rax, 5
    add rax, [rbx + VC_MROW]
    movdqu xmm0, [rax]
    movdqu xmm1, [rax + 16]
    movdqu [rbx + VC_SEGMENT], xmm0
    movdqu [rbx + VC_SEGMENT + 16], xmm1
    mov eax, r14d
    shl eax, 6
    lea r15, [rbx + VC_PARTS + rax]
    mov rdi, r15
    call vp8_decode_mb
    cmp dword [r15 + BR_EOF], 0
    jne .truncated
    call vp8_reconstruct
    cmp dword [rbx + VC_FILTER_TYPE], 0
    je .next
    call vp8_filter_mb
.next:
    inc r12d
    jmp .mbs
.ok:
    xor eax, eax
.ret:
    add rsp, CK_FRAME + 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.truncated:
    mov eax, WEBP_E_TRUNCATED
    jmp .ret

; ---------------------------------------------------------------------------
; Header helpers (rbx = context).

; vp8_parse_quant: quantizer indices (section 9.6 / 14.1) -> VC_DQM.
vp8_parse_quant:
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 32
    lea rdi, [rbx + VC_BR]
    mov esi, 7
    call vp8_get_value
    mov r12d, eax                   ; base q
    xor r13d, r13d
.deltas:
    mov esi, 4
    call vp8_flag_value
    mov [rsp + r13*4], eax          ; y1dc, y2dc, y2ac, uvdc, uvac
    inc r13d
    cmp r13d, 5
    jb .deltas
    xor r13d, r13d                  ; segment
.segment:
    mov r14d, r12d
    cmp dword [rbx + VC_USE_SEG], 0
    je .q
    mov r14d, [rbx + VC_SEG_Q + r13*4]
    cmp dword [rbx + VC_ABS_DELTA], 0
    jne .q
    add r14d, r12d
.q:
    mov r15d, r13d
    shl r15d, 4
    lea r15, [rbx + VC_DQM + r15]
    ; y1
    mov eax, r14d
    add eax, [rsp]
    mov ecx, 127
    call .clip
    lea rdx, [vp8_dc_q]
    movzx ebp, byte [rdx + rax]
    mov eax, r14d
    mov ecx, 127
    call .clip
    lea rdx, [vp8_ac_q]
    movzx eax, word [rdx + rax*2]
    shl eax, 16
    or ebp, eax
    mov [r15], ebp
    ; y2: dc * 2, ac * 101581 >> 16 (at least 8)
    mov eax, r14d
    add eax, [rsp + 4]
    mov ecx, 127
    call .clip
    lea rdx, [vp8_dc_q]
    movzx ebp, byte [rdx + rax]
    add ebp, ebp
    mov eax, r14d
    add eax, [rsp + 8]
    mov ecx, 127
    call .clip
    lea rdx, [vp8_ac_q]
    movzx eax, word [rdx + rax*2]
    imul eax, eax, 101581
    shr eax, 16
    mov ecx, 8
    cmp eax, ecx
    cmovb eax, ecx
    shl eax, 16
    or ebp, eax
    mov [r15 + 4], ebp
    ; uv: dc index clipped to 117
    mov eax, r14d
    add eax, [rsp + 12]
    mov ecx, 117
    call .clip
    lea rdx, [vp8_dc_q]
    movzx ebp, byte [rdx + rax]
    mov eax, r14d
    add eax, [rsp + 16]
    mov ecx, 127
    call .clip
    lea rdx, [vp8_ac_q]
    movzx eax, word [rdx + rax*2]
    shl eax, 16
    or ebp, eax
    mov [r15 + 8], ebp
    inc r13d
    cmp r13d, 4
    jb .segment
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    ret
; .clip: eax = clamp(eax, 0, ecx), zero-extended into rax.
.clip:
    test eax, eax
    jns .clip_hi
    xor eax, eax
.clip_hi:
    cmp eax, ecx
    cmovg eax, ecx
    ret

; vp8_parse_proba: coefficient probability updates and the skip probability.
vp8_parse_proba:
    push r12
    push r13
    lea rdi, [rbx + VC_BR]
    xor r12d, r12d
.p:
    lea rax, [vp8_coef_update]
    movzx esi, byte [rax + r12]
    call vp8_get_bit
    test eax, eax
    jnz .read
    lea rax, [vp8_coef_default]
    movzx eax, byte [rax + r12]
    jmp .store
.read:
    mov esi, 8
    call vp8_get_value
.store:
    mov [rbx + VC_PROBA + r12], al
    inc r12d
    cmp r12d, 4 * 8 * 3 * 11
    jb .p
    mov esi, 0x80
    call vp8_get_bit
    mov [rbx + VC_USE_SKIP], eax
    test eax, eax
    jz .ret
    mov esi, 8
    call vp8_get_value
    mov [rbx + VC_SKIP_P], eax
.ret:
    pop r13
    pop r12
    ret

; vp8_filter_strengths: VC_FSTR from the filter header and the segment
; levels (libwebp PrecomputeFilterStrengths).
vp8_filter_strengths:
    cmp dword [rbx + VC_FILTER_TYPE], 0
    je .ret
    xor r8d, r8d                    ; segment
.segment:
    mov eax, [rbx + VC_LEVEL]
    cmp dword [rbx + VC_USE_SEG], 0
    je .base
    mov eax, [rbx + VC_SEG_LF + r8*4]
    cmp dword [rbx + VC_ABS_DELTA], 0
    jne .base
    add eax, [rbx + VC_LEVEL]
.base:
    xor r9d, r9d                    ; i4x4
.mode:
    mov edx, eax                    ; level
    cmp dword [rbx + VC_USE_LFD], 0
    je .clamp
    add edx, [rbx + VC_REF_LFD]
    test r9d, r9d
    jz .clamp
    add edx, [rbx + VC_MODE_LFD]
.clamp:
    test edx, edx
    jns .clamp_hi
    xor edx, edx
.clamp_hi:
    mov ecx, 63
    cmp edx, ecx
    cmovg edx, ecx
    lea r10, [rbx + VC_FSTR + r8*8]
    mov byte [r10 + r9*4], 0        ; limit 0: no filtering
    mov [r10 + r9*4 + 2], r9b       ; inner
    test edx, edx
    jz .next_mode
    mov r11d, edx                   ; ilevel
    mov ecx, [rbx + VC_SHARP]
    test ecx, ecx
    jz .ilevel_min
    cmp ecx, 4
    ja .shr2
    shr r11d, 1
    jmp .sharp_cap
.shr2:
    shr r11d, 2
.sharp_cap:
    mov esi, 9
    sub esi, ecx
    cmp r11d, esi
    cmovg r11d, esi
.ilevel_min:
    mov ecx, 1
    cmp r11d, ecx
    cmovl r11d, ecx
    mov [r10 + r9*4 + 1], r11b
    lea ecx, [rdx*2 + r11]
    mov [r10 + r9*4], cl            ; limit = 2 * level + ilevel
    xor ecx, ecx
    cmp edx, 15
    jl .hev
    inc ecx
    cmp edx, 40
    jl .hev
    inc ecx
.hev:
    mov [r10 + r9*4 + 3], cl
.next_mode:
    inc r9d
    cmp r9d, 2
    jb .mode
    inc r8d
    cmp r8d, 4
    jb .segment
.ret:
    ret

; ---------------------------------------------------------------------------
; vp8_parse_modes: segment, skip flag and intra modes of macroblock VC_MBX
; from the first partition (libwebp ParseIntraMode).
vp8_parse_modes:
    push r12
    push r13
    push r14
    push r15
    push rbp
    lea rdi, [rbx + VC_BR]
    xor eax, eax
    cmp dword [rbx + VC_UPDATE_MAP], 0
    je .segment
    movzx esi, byte [rbx + VC_SEG_PROB]
    call vp8_get_bit
    test eax, eax
    jnz .seg23
    movzx esi, byte [rbx + VC_SEG_PROB + 1]
    call vp8_get_bit
    jmp .segment
.seg23:
    movzx esi, byte [rbx + VC_SEG_PROB + 2]
    call vp8_get_bit
    add eax, 2
.segment:
    mov [rbx + VC_SEGMENT], eax
    xor eax, eax
    cmp dword [rbx + VC_USE_SKIP], 0
    je .skip
    mov esi, [rbx + VC_SKIP_P]
    call vp8_get_bit
.skip:
    mov [rbx + VC_SKIP], eax
    mov esi, 145
    call vp8_get_bit
    xor eax, 1
    mov [rbx + VC_IS4], eax
    mov r12d, [rbx + VC_MBX]
    shl r12d, 2
    add r12, [rbx + VC_INTRA_T]     ; above subblock modes
    test eax, eax
    jnz .i4
    mov esi, 156
    call vp8_get_bit
    test eax, eax
    jz .dc_v
    mov esi, 128
    call vp8_get_bit
    mov ecx, 3                      ; H_PRED
    test eax, eax
    jz .ymode
    mov ecx, 1                      ; TM_PRED
    jmp .ymode
.dc_v:
    mov esi, 163
    call vp8_get_bit
    xor ecx, ecx                    ; DC_PRED
    test eax, eax
    jz .ymode
    mov ecx, 2                      ; V_PRED
.ymode:
    mov [rbx + VC_IMODES], cl
    imul ecx, ecx, 0x01010101
    mov [r12], ecx
    mov [rbx + VC_INTRA_L], ecx
    jmp .uv
.i4:
    xor r13d, r13d                  ; y
.i4_row:
    movzx r15d, byte [rbx + VC_INTRA_L + r13]   ; left mode
    xor r14d, r14d                  ; x
.i4_sub:
    movzx eax, byte [r12 + r14]     ; above mode
    imul eax, eax, 90
    imul ecx, r15d, 9
    add eax, ecx
    lea rbp, [vp8_kf_bmode_prob]
    add rbp, rax                    ; probabilities
    movzx esi, byte [rbp]
    call vp8_get_bit
    lea rcx, [vp8_bmode_tree]
    movsx eax, byte [rcx + rax]
.tree:
    test eax, eax
    jle .leaf
    mov r15d, eax
    movzx esi, byte [rbp + rax]
    call vp8_get_bit
    lea eax, [eax + r15d*2]
    lea rcx, [vp8_bmode_tree]
    movsx eax, byte [rcx + rax]
    jmp .tree
.leaf:
    neg eax
    mov r15d, eax                   ; new left context
    mov [r12 + r14], al
    inc r14d
    cmp r14d, 4
    jb .i4_sub
    mov eax, [r12]
    mov [rbx + VC_IMODES + r13*4], eax
    mov [rbx + VC_INTRA_L + r13], r15b
    inc r13d
    cmp r13d, 4
    jb .i4_row
.uv:
    mov esi, 142
    call vp8_get_bit
    xor ecx, ecx                    ; DC
    test eax, eax
    jz .uvmode
    mov esi, 114
    call vp8_get_bit
    mov ecx, 2                      ; V
    test eax, eax
    jz .uvmode
    mov esi, 183
    call vp8_get_bit
    mov ecx, 3                      ; H
    test eax, eax
    jz .uvmode
    mov ecx, 1                      ; TM
.uvmode:
    mov [rbx + VC_UVMODE], ecx
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    ret

; ---------------------------------------------------------------------------
; vp8_decode_mb(rdi=token partition): residuals of macroblock VC_MBX and
; its filter parameters (libwebp VP8DecodeMB / ParseResiduals).
MB_DC           = 0             ; i16 [16] Y2 coefficients
MB_FIRST        = 32
MB_TYPE         = 36
MB_TNZ          = 40
MB_LNZ          = 44
MB_Y            = 48
MB_X            = 52
MB_NZC          = 56
MB_OUT_T        = 60
MB_OUT_L        = 64
MB_CH           = 68
MB_L            = 72
MB_FRAME        = 80

vp8_decode_mb:
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, MB_FRAME
    mov r12, rdi
    mov r13d, [rbx + VC_MBX]
    add r13, r13
    add r13, [rbx + VC_NZ_T]        ; above {nz, nz_dc}
    cmp dword [rbx + VC_SKIP], 0
    je .residuals
    cmp dword [rbx + VC_USE_SKIP], 0
    je .residuals
    mov byte [r13], 0
    mov dword [rbx + VC_LEFT_NZ], 0
    cmp dword [rbx + VC_IS4], 0
    jne .skipped
    mov byte [r13 + 1], 0
    mov dword [rbx + VC_LEFT_NZDC], 0
.skipped:
    xor eax, eax
    mov [rbx + VC_NZ_Y], eax
    mov [rbx + VC_NZ_UV], eax
    mov r14d, 1                     ; skip
    jmp .finfo
.residuals:
    ; zero the coefficients
    pxor xmm0, xmm0
    lea rax, [rbx + VC_COEFFS]
    mov ecx, 48
.zero:
    movdqa [rax], xmm0
    add rax, 16
    dec ecx
    jnz .zero
    mov eax, [rbx + VC_SEGMENT]
    shl eax, 4
    lea r15, [rbx + VC_DQM + rax]   ; dequantizers
    lea rbp, [rbx + VC_COEFFS]      ; dst
    cmp dword [rbx + VC_IS4], 0
    jne .i4
    ; Y2 (type 1)
    mov dword [rsp + MB_DC], 0
    mov dword [rsp + MB_DC + 4], 0
    mov qword [rsp + MB_DC + 8], 0
    mov qword [rsp + MB_DC + 16], 0
    mov qword [rsp + MB_DC + 24], 0
    movzx edx, byte [r13 + 1]
    add edx, [rbx + VC_LEFT_NZDC]
    mov rdi, r12
    mov esi, 1
    xor ecx, ecx
    lea r8, [rsp + MB_DC]
    mov r9d, [r15 + 4]
    call vp8_get_coeffs
    xor ecx, ecx
    test eax, eax
    setnz cl
    mov [r13 + 1], cl
    mov [rbx + VC_LEFT_NZDC], ecx
    cmp eax, 1
    jg .wht
    movsx eax, word [rsp + MB_DC]
    add eax, 3
    sar eax, 3
    xor ecx, ecx
.dc_only:
    mov [rbp + rcx*2], ax
    add ecx, 16
    cmp ecx, 256
    jb .dc_only
    jmp .y_ac
.wht:
    lea rdi, [rsp + MB_DC]
    mov rsi, rbp
    call vp8_wht
.y_ac:
    mov dword [rsp + MB_FIRST], 1
    mov dword [rsp + MB_TYPE], 0
    jmp .luma
.i4:
    mov dword [rsp + MB_FIRST], 0
    mov dword [rsp + MB_TYPE], 3
.luma:
    movzx eax, byte [r13]
    and eax, 15
    mov [rsp + MB_TNZ], eax
    mov eax, [rbx + VC_LEFT_NZ]
    and eax, 15
    mov [rsp + MB_LNZ], eax
    xor r14d, r14d                  ; non_zero_y
    mov dword [rsp + MB_Y], 0
.ly:
    mov eax, [rsp + MB_LNZ]
    and eax, 1
    mov [rsp + MB_L], eax
    mov dword [rsp + MB_NZC], 0
    mov dword [rsp + MB_X], 0
.lx:
    mov edx, [rsp + MB_TNZ]
    and edx, 1
    add edx, [rsp + MB_L]
    mov rdi, r12
    mov esi, [rsp + MB_TYPE]
    mov ecx, [rsp + MB_FIRST]
    mov r8, rbp
    mov r9d, [r15]
    call vp8_get_coeffs
    xor ecx, ecx
    cmp eax, [rsp + MB_FIRST]
    setg cl
    mov [rsp + MB_L], ecx
    mov edx, [rsp + MB_TNZ]
    shr edx, 1
    shl ecx, 7
    or edx, ecx
    mov [rsp + MB_TNZ], edx
    call .nz_code
    add rbp, 32
    inc dword [rsp + MB_X]
    cmp dword [rsp + MB_X], 4
    jb .lx
    shr dword [rsp + MB_TNZ], 4
    mov eax, [rsp + MB_LNZ]
    shr eax, 1
    mov ecx, [rsp + MB_L]
    shl ecx, 7
    or eax, ecx
    mov [rsp + MB_LNZ], eax
    shl r14d, 8
    or r14d, [rsp + MB_NZC]
    inc dword [rsp + MB_Y]
    cmp dword [rsp + MB_Y], 4
    jb .ly
    mov [rbx + VC_NZ_Y], r14d
    mov eax, [rsp + MB_TNZ]
    mov [rsp + MB_OUT_T], eax
    mov eax, [rsp + MB_LNZ]
    shr eax, 4
    mov [rsp + MB_OUT_L], eax
    ; chroma (type 2), U then V
    xor r14d, r14d                  ; non_zero_uv
    mov dword [rsp + MB_CH], 0
.ch:
    mov dword [rsp + MB_NZC], 0
    mov ecx, [rsp + MB_CH]
    add ecx, 4
    movzx eax, byte [r13]
    shr eax, cl
    mov [rsp + MB_TNZ], eax
    mov eax, [rbx + VC_LEFT_NZ]
    shr eax, cl
    mov [rsp + MB_LNZ], eax
    mov dword [rsp + MB_Y], 0
.cy:
    mov eax, [rsp + MB_LNZ]
    and eax, 1
    mov [rsp + MB_L], eax
    mov dword [rsp + MB_X], 0
.cx:
    mov edx, [rsp + MB_TNZ]
    and edx, 1
    add edx, [rsp + MB_L]
    mov rdi, r12
    mov esi, 2
    xor ecx, ecx
    mov r8, rbp
    mov r9d, [r15 + 8]
    call vp8_get_coeffs
    xor ecx, ecx
    test eax, eax
    setg cl
    mov [rsp + MB_L], ecx
    mov edx, [rsp + MB_TNZ]
    shr edx, 1
    shl ecx, 3
    or edx, ecx
    mov [rsp + MB_TNZ], edx
    call .nz_code
    add rbp, 32
    inc dword [rsp + MB_X]
    cmp dword [rsp + MB_X], 2
    jb .cx
    shr dword [rsp + MB_TNZ], 2
    mov eax, [rsp + MB_LNZ]
    shr eax, 1
    mov ecx, [rsp + MB_L]
    shl ecx, 5
    or eax, ecx
    mov [rsp + MB_LNZ], eax
    inc dword [rsp + MB_Y]
    cmp dword [rsp + MB_Y], 2
    jb .cy
    mov eax, [rsp + MB_NZC]
    mov ecx, [rsp + MB_CH]
    shl ecx, 2
    shl eax, cl
    or r14d, eax
    mov ecx, [rsp + MB_CH]
    mov eax, [rsp + MB_TNZ]
    shl eax, 4
    shl eax, cl
    or [rsp + MB_OUT_T], eax
    mov eax, [rsp + MB_LNZ]
    and eax, 0xf0
    shl eax, cl
    or [rsp + MB_OUT_L], eax
    add dword [rsp + MB_CH], 2
    cmp dword [rsp + MB_CH], 4
    jb .ch
    mov [rbx + VC_NZ_UV], r14d
    mov eax, [rsp + MB_OUT_T]
    mov [r13], al
    mov eax, [rsp + MB_OUT_L]
    movzx eax, al
    mov [rbx + VC_LEFT_NZ], eax
    xor r14d, r14d
    mov eax, [rbx + VC_NZ_Y]
    or eax, [rbx + VC_NZ_UV]
    setz r14b                       ; all zero: skip
.finfo:
    cmp dword [rbx + VC_FILTER_TYPE], 0
    je .ret
    mov eax, [rbx + VC_SEGMENT]
    lea rax, [rbx + VC_FSTR + rax*8]
    mov ecx, [rbx + VC_IS4]
    mov eax, [rax + rcx*4]
    test r14d, r14d
    jnz .finfo_store
    or eax, 0x10000                 ; inner edges
.finfo_store:
    mov [rbx + VC_FINFO], eax
.ret:
    add rsp, MB_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    ret
; .nz_code: append the 2-bit code of the block at rbp (nz in eax) to
; MB_NZC: 3 for > 3 coefficients, 2 for > 1, else (dc != 0).
.nz_code:
    mov ecx, 3
    cmp eax, 3
    jg .code
    mov ecx, 2
    cmp eax, 1
    jg .code
    xor ecx, ecx
    cmp word [rbp], 0
    setne cl
.code:
    mov eax, [rsp + 8 + MB_NZC]
    shl eax, 2
    or eax, ecx
    mov [rsp + 8 + MB_NZC], eax
    ret

; vp8_get_coeffs(rdi=BR*, esi=type, edx=ctx, ecx=first, r8=out i16[16],
;   r9d=dequantizers dc | ac << 16) -> eax index after the last non-zero
; coefficient (libwebp GetCoeffs).  Clobbers rax, rcx, rdx, rsi, rdi, r8-r11.
vp8_get_coeffs:
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    imul esi, esi, 264
    lea r13, [rbx + VC_PROBA + rsi] ; type base
    mov r14, r8
    mov r15d, ecx                   ; n
    mov ebp, r9d
    lea rax, [vp8_bands]
    movzx eax, byte [rax + r15]
    imul eax, eax, 33
    imul edx, edx, 11
    add eax, edx
    lea r9, [r13 + rax]             ; p
.loop:
    cmp r15d, 16
    jae .all
    movzx esi, byte [r9]
    mov rdi, r12
    call vp8_get_bit
    test eax, eax
    jz .last
.zeros:
    movzx esi, byte [r9 + 1]
    mov rdi, r12
    call vp8_get_bit
    test eax, eax
    jnz .nonzero
    inc r15d
    cmp r15d, 16
    je .all
    lea rax, [vp8_bands]
    movzx eax, byte [rax + r15]
    imul eax, eax, 33
    lea r9, [r13 + rax]
    jmp .zeros
.nonzero:
    lea rax, [vp8_bands]
    movzx eax, byte [rax + r15 + 1]
    imul eax, eax, 33
    lea r10, [r13 + rax]            ; next band, context 0
    movzx esi, byte [r9 + 2]
    mov rdi, r12
    call vp8_get_bit
    test eax, eax
    jnz .large
    mov r11d, 1
    lea r9, [r10 + 11]
    jmp .sign
.large:
    mov rdi, r12
    call vp8_large_value
    mov r11d, eax
    lea r9, [r10 + 22]
.sign:
    mov rdi, r12
    mov esi, r11d
    call vp8_get_signed
    movzx ecx, bp                   ; dc dequantizer
    test r15d, r15d
    jz .dq
    mov ecx, ebp
    shr ecx, 16                     ; ac dequantizer
.dq:
    imul eax, ecx
    lea rdx, [vp8_zigzag]
    movzx edx, byte [rdx + r15]
    mov [r14 + rdx*2], ax
    inc r15d
    jmp .loop
.last:
    mov eax, r15d
    jmp .ret
.all:
    mov eax, 16
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    ret

; vp8_large_value(rdi=BR*, r9=probabilities) -> eax magnitude >= 2
; (libwebp GetLargeValue).  Preserves r9, r10; clobbers rax, rcx, rdx,
; rsi, r8, r11.
vp8_large_value:
    movzx esi, byte [r9 + 3]
    call vp8_get_bit
    test eax, eax
    jnz .big
    movzx esi, byte [r9 + 4]
    call vp8_get_bit
    test eax, eax
    jnz .three
    mov eax, 2
    ret
.three:
    movzx esi, byte [r9 + 5]
    call vp8_get_bit
    add eax, 3
    ret
.big:
    movzx esi, byte [r9 + 6]
    call vp8_get_bit
    test eax, eax
    jnz .cat
    movzx esi, byte [r9 + 7]
    call vp8_get_bit
    test eax, eax
    jnz .seven
    mov esi, 159
    call vp8_get_bit
    add eax, 5
    ret
.seven:
    mov esi, 165
    call vp8_get_bit
    lea r11d, [eax*2 + 7]
    mov esi, 145
    call vp8_get_bit
    add eax, r11d
    ret
.cat:
    movzx esi, byte [r9 + 8]
    call vp8_get_bit
    mov r11d, eax                   ; bit1
    movzx esi, byte [r9 + 9 + rax]
    call vp8_get_bit
    lea r11d, [eax + r11d*2]        ; cat 0..3
    push r12
    push r13
    mov r13d, r11d
    lea rcx, [vp8_cat_offset]
    movzx eax, byte [rcx + r11]
    lea r12, [vp8_cat3]
    add r12, rax                    ; extra-bit probabilities
    xor r11d, r11d
.extra:
    movzx esi, byte [r12]
    test esi, esi
    jz .extra_done
    call vp8_get_bit
    lea r11d, [r11d*2 + eax]
    inc r12
    jmp .extra
.extra_done:
    mov ecx, r13d
    mov eax, 8
    shl eax, cl
    lea eax, [eax + r11d + 3]
    pop r13
    pop r12
    ret

; vp8_wht(rdi=Y2 coefficients i16[16], rsi=coefficients i16[16*16]):
; inverse Walsh-Hadamard into the DC of each luma block.
vp8_wht:
    sub rsp, 64
    xor ecx, ecx
.v:
    movsx eax, word [rdi + rcx*2]           ; in[0 + i]
    movsx edx, word [rdi + rcx*2 + 24]      ; in[12 + i]
    movsx r8d, word [rdi + rcx*2 + 8]       ; in[4 + i]
    movsx r9d, word [rdi + rcx*2 + 16]      ; in[8 + i]
    lea r10d, [eax + edx]                   ; a0
    lea r11d, [r8d + r9d]                   ; a1
    sub r8d, r9d                            ; a2
    sub eax, edx                            ; a3
    lea edx, [r10d + r11d]
    mov [rsp + rcx*4], edx                  ; tmp[0 + i]
    sub r10d, r11d
    mov [rsp + rcx*4 + 32], r10d            ; tmp[8 + i]
    lea edx, [eax + r8d]
    mov [rsp + rcx*4 + 16], edx             ; tmp[4 + i]
    sub eax, r8d
    mov [rsp + rcx*4 + 48], eax             ; tmp[12 + i]
    inc ecx
    cmp ecx, 4
    jb .v
    xor ecx, ecx
.h:
    mov eax, ecx
    shl eax, 4
    mov edx, [rsp + rax]                    ; tmp[0 + 4i]
    add edx, 3                              ; dc
    mov r8d, [rsp + rax + 12]               ; tmp[3 + 4i]
    lea r9d, [edx + r8d]                    ; a0
    sub edx, r8d                            ; a3
    mov r8d, [rsp + rax + 4]
    mov r10d, [rsp + rax + 8]
    lea r11d, [r8d + r10d]                  ; a1
    sub r8d, r10d                           ; a2
    lea eax, [r9d + r11d]
    sar eax, 3
    mov [rsi], ax
    lea eax, [edx + r8d]
    sar eax, 3
    mov [rsi + 32], ax
    sub r9d, r11d
    sar r9d, 3
    mov [rsi + 64], r9w
    sub edx, r8d
    sar edx, 3
    mov [rsi + 96], dx
    add rsi, 128
    inc ecx
    cmp ecx, 4
    jb .h
    add rsp, 64
    ret

; ---------------------------------------------------------------------------
; Reconstruction (libwebp ReconstructRow, one macroblock).

; vp8_row_borders: left column 129 and the above row of a new MB row.
vp8_row_borders:
    lea rdi, [rbx + VC_YUVB]
    xor ecx, ecx
.y:
    mov byte [rdi + Y_OFF - 1 + rcx], 129
    add ecx, BPS
    cmp ecx, 16 * BPS
    jb .y
    xor ecx, ecx
.uv:
    mov byte [rdi + U_OFF - 1 + rcx], 129
    mov byte [rdi + V_OFF - 1 + rcx], 129
    add ecx, BPS
    cmp ecx, 8 * BPS
    jb .uv
    cmp dword [rbx + VC_MBY], 0
    je .top
    mov byte [rdi + Y_OFF - 1 - BPS], 129
    mov byte [rdi + U_OFF - 1 - BPS], 129
    mov byte [rdi + V_OFF - 1 - BPS], 129
    ret
.top:
    xor ecx, ecx
.top_y:
    mov byte [rdi + Y_OFF - BPS - 1 + rcx], 127
    inc ecx
    cmp ecx, 21
    jb .top_y
    xor ecx, ecx
.top_uv:
    mov byte [rdi + U_OFF - BPS - 1 + rcx], 127
    mov byte [rdi + V_OFF - BPS - 1 + rcx], 127
    inc ecx
    cmp ecx, 9
    jb .top_uv
    ret

; vp8_check_mode(eax=mode) -> eax with DC replaced by its edge variant
; (4 no above, 5 no left, 6 neither).
vp8_check_mode:
    test eax, eax
    jnz .ret
    cmp dword [rbx + VC_MBX], 0
    jne .has_left
    mov eax, 5
    cmp dword [rbx + VC_MBY], 0
    jne .ret
    mov eax, 6
    ret
.has_left:
    cmp dword [rbx + VC_MBY], 0
    jne .ret
    mov eax, 4
.ret:
    ret

vp8_reconstruct:
    push rbp
    push r12
    push r13
    push r14
    push r15
    lea r12, [rbx + VC_YUVB]
    mov r13d, [rbx + VC_MBX]
    shl r13d, 5
    add r13, [rbx + VC_YUV_T]       ; above samples of this column
    cmp dword [rbx + VC_MBX], 0
    je .top
    ; left samples: the previous macroblock's last four columns
    mov rcx, -BPS
.left_y:
    mov eax, [r12 + Y_OFF + rcx + 12]
    mov [r12 + Y_OFF + rcx - 4], eax
    add rcx, BPS
    cmp rcx, 16 * BPS
    jl .left_y
    mov rcx, -BPS
.left_uv:
    mov eax, [r12 + U_OFF + rcx + 4]
    mov [r12 + U_OFF + rcx - 4], eax
    mov eax, [r12 + V_OFF + rcx + 4]
    mov [r12 + V_OFF + rcx - 4], eax
    add rcx, BPS
    cmp rcx, 8 * BPS
    jl .left_uv
.top:
    cmp dword [rbx + VC_MBY], 0
    je .luma
    movdqu xmm0, [r13]
    movdqu [r12 + Y_OFF - BPS], xmm0
    mov rax, [r13 + 16]
    mov [r12 + U_OFF - BPS], rax
    mov rax, [r13 + 24]
    mov [r12 + V_OFF - BPS], rax
.luma:
    cmp dword [rbx + VC_IS4], 0
    je .i16
    ; above-right of the macroblock, replicated down its right column
    cmp dword [rbx + VC_MBY], 0
    je .tr_rep
    mov eax, [rbx + VC_MBX]
    inc eax
    cmp eax, [rbx + VC_MBW]
    jb .tr_next
    movzx eax, byte [r13 + 15]
    imul eax, eax, 0x01010101
    jmp .tr_store
.tr_next:
    mov eax, [r13 + 32]
.tr_store:
    mov [r12 + Y_OFF - BPS + 16], eax
.tr_rep:
    mov eax, [r12 + Y_OFF - BPS + 16]
    mov [r12 + Y_OFF + 3 * BPS + 16], eax
    mov [r12 + Y_OFF + 7 * BPS + 16], eax
    mov [r12 + Y_OFF + 11 * BPS + 16], eax
    mov r14d, [rbx + VC_NZ_Y]
    xor r15d, r15d                  ; subblock
.sub:
    lea rax, [vp8_scan]
    movzx edi, word [rax + r15*2]
    lea rdi, [r12 + Y_OFF + rdi]
    mov rbp, rdi
    movzx esi, byte [rbx + VC_IMODES + r15]
    call vp8_pred4
    mov rdi, rbp
    mov eax, r15d
    shl eax, 5
    lea rsi, [rbx + VC_COEFFS + rax]
    mov edx, r14d
    shr edx, 30
    call vp8_transform
    shl r14d, 2
    inc r15d
    cmp r15d, 16
    jb .sub
    jmp .chroma
.i16:
    movzx eax, byte [rbx + VC_IMODES]
    call vp8_check_mode
    lea rdi, [r12 + Y_OFF]
    mov esi, 16
    call vp8_pred_block
    mov r14d, [rbx + VC_NZ_Y]
    test r14d, r14d
    jz .chroma
    xor r15d, r15d
.i16_sub:
    lea rax, [vp8_scan]
    movzx edi, word [rax + r15*2]
    lea rdi, [r12 + Y_OFF + rdi]
    mov eax, r15d
    shl eax, 5
    lea rsi, [rbx + VC_COEFFS + rax]
    mov edx, r14d
    shr edx, 30
    call vp8_transform
    shl r14d, 2
    inc r15d
    cmp r15d, 16
    jb .i16_sub
.chroma:
    mov eax, [rbx + VC_UVMODE]
    call vp8_check_mode
    mov ebp, eax
    lea rdi, [r12 + U_OFF]
    mov esi, 8
    call vp8_pred_block
    mov eax, ebp
    lea rdi, [r12 + V_OFF]
    mov esi, 8
    call vp8_pred_block
    mov edx, [rbx + VC_NZ_UV]
    and edx, 0xff
    lea rsi, [rbx + VC_COEFFS + 16 * 32]
    lea rdi, [r12 + U_OFF]
    call vp8_transform_uv
    mov edx, [rbx + VC_NZ_UV]
    shr edx, 8
    and edx, 0xff
    lea rsi, [rbx + VC_COEFFS + 20 * 32]
    lea rdi, [r12 + V_OFF]
    call vp8_transform_uv
    ; unfiltered above samples for the next row
    mov eax, [rbx + VC_MBY]
    inc eax
    cmp eax, [rbx + VC_MBH]
    jae .planes
    movdqu xmm0, [r12 + Y_OFF + 15 * BPS]
    movdqu [r13], xmm0
    mov rax, [r12 + U_OFF + 7 * BPS]
    mov [r13 + 16], rax
    mov rax, [r12 + V_OFF + 7 * BPS]
    mov [r13 + 24], rax
.planes:
    ; copy the macroblock into the planes
    mov eax, [rbx + VC_MBY]
    shl eax, 4
    imul eax, [rbx + VC_YSTRIDE]
    mov ecx, [rbx + VC_MBX]
    shl ecx, 4
    add eax, ecx
    mov rdi, [rbx + VC_YPLANE]
    add rdi, rax
    mov edx, [rbx + VC_YSTRIDE]
    lea rsi, [r12 + Y_OFF]
    mov ecx, 16
.copy_y:
    movdqu xmm0, [rsi]
    movdqu [rdi], xmm0
    add rsi, BPS
    add rdi, rdx
    dec ecx
    jnz .copy_y
    mov eax, [rbx + VC_MBY]
    shl eax, 3
    imul eax, [rbx + VC_UVSTRIDE]
    mov ecx, [rbx + VC_MBX]
    shl ecx, 3
    add eax, ecx
    mov rdi, [rbx + VC_UPLANE]
    add rdi, rax
    mov r8, [rbx + VC_VPLANE]
    add r8, rax
    mov edx, [rbx + VC_UVSTRIDE]
    lea rsi, [r12 + U_OFF]
    mov ecx, 8
.copy_uv:
    mov rax, [rsi]
    mov [rdi], rax
    mov rax, [rsi + 16]
    mov [r8], rax
    add rsi, BPS
    add rdi, rdx
    add r8, rdx
    dec ecx
    jnz .copy_uv
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    ret

; vp8_pred_block(rdi=block, esi=size 16 or 8, eax=mode 0..6): DC, TM, V,
; H, DC without above, DC without left, DC without either.
vp8_pred_block:
    push rbx
    mov r8d, esi
    bsf ecx, esi                    ; log2 size
    cmp eax, 1
    je .tm
    cmp eax, 2
    je .ve
    cmp eax, 3
    je .he
    cmp eax, 6
    je .flat128
    ; DC variants: sum above and/or left
    xor edx, edx
    xor r9d, r9d
    cmp eax, 5
    je .sum_top
    xor r10d, r10d
.sum_left:
    mov r11, r10
    imul r11, BPS
    movzx ebx, byte [rdi + r11 - 1]
    add edx, ebx
    inc r10d
    cmp r10d, r8d
    jb .sum_left
    cmp eax, 4
    je .dc_one
.sum_top:
    xor r10d, r10d
.sum_top_loop:
    movzx ebx, byte [rdi + r10 - BPS]
    add edx, ebx
    inc r10d
    cmp r10d, r8d
    jb .sum_top_loop
    test eax, eax
    jnz .dc_one
    ; both: (sum + size) >> (log2 size + 1)
    add edx, r8d
    inc ecx
    shr edx, cl
    jmp .fill
.dc_one:
    ; one side: (sum + size / 2) >> log2 size
    mov r9d, r8d
    shr r9d, 1
    add edx, r9d
    shr edx, cl
    jmp .fill
.flat128:
    mov edx, 0x80
.fill:
    imul edx, edx, 0x01010101
    xor r10d, r10d
.fill_row:
    mov [rdi], edx
    mov [rdi + 4], edx
    cmp r8d, 16
    jb .fill_next
    mov [rdi + 8], edx
    mov [rdi + 12], edx
.fill_next:
    add rdi, BPS
    inc r10d
    cmp r10d, r8d
    jb .fill_row
    pop rbx
    ret
.ve:
    xor r10d, r10d
    mov rax, [rdi - BPS]
    mov rdx, [rdi - BPS + 8]
.ve_row:
    mov [rdi], rax
    cmp r8d, 16
    jb .ve_next
    mov [rdi + 8], rdx
.ve_next:
    add rdi, BPS
    inc r10d
    cmp r10d, r8d
    jb .ve_row
    pop rbx
    ret
.he:
    xor r10d, r10d
.he_row:
    movzx edx, byte [rdi - 1]
    imul edx, edx, 0x01010101
    mov [rdi], edx
    mov [rdi + 4], edx
    cmp r8d, 16
    jb .he_next
    mov [rdi + 8], edx
    mov [rdi + 12], edx
.he_next:
    add rdi, BPS
    inc r10d
    cmp r10d, r8d
    jb .he_row
    pop rbx
    ret
.tm:
    pop rbx
    jmp vp8_tm

; vp8_tm(rdi=block, r8d=size 4, 8 or 16): clip(above[x] + left[y] -
; above_left), SSE2 in 16-bit lanes (exact: the sum lies in [-255, 510]
; and PACKUSWB clamps).  Clobbers rax, rdx, rdi, r10, r11, xmm0, xmm1,
; xmm4, xmm5, xmm7.
vp8_tm:
    lea rdx, [rdi - BPS]            ; above row
    movzx r11d, byte [rdx - 1]
    pxor xmm7, xmm7
    movdqu xmm4, [rdx]
    movdqa xmm5, xmm4
    punpcklbw xmm4, xmm7
    punpckhbw xmm5, xmm7
    xor r10d, r10d                  ; y
.row:
    movzx eax, byte [rdi - 1]
    sub eax, r11d
    movd xmm0, eax
    pshuflw xmm0, xmm0, 0
    punpcklqdq xmm0, xmm0
    movdqa xmm1, xmm0
    paddw xmm0, xmm4
    paddw xmm1, xmm5
    packuswb xmm0, xmm1
    cmp r8d, 8
    ja .s16
    je .s8
    movd [rdi], xmm0
    jmp .next
.s8:
    movq [rdi], xmm0
    jmp .next
.s16:
    movdqu [rdi], xmm0
.next:
    add rdi, BPS
    inc r10d
    cmp r10d, r8d
    jb .row
    ret

; vp8_pred4(rdi=subblock, esi=mode 0..9).
vp8_pred4:
    cmp esi, 1
    jb .dc
    je .tm
    push rbx
    push rbp
    sub rsp, 16
    ; edge array f[0..14]
    movzx eax, byte [rdi + 3 * BPS - 1]
    mov [rsp], al
    mov [rsp + 1], al               ; L
    movzx eax, byte [rdi + 2 * BPS - 1]
    mov [rsp + 2], al               ; K
    movzx eax, byte [rdi + BPS - 1]
    mov [rsp + 3], al               ; J
    movzx eax, byte [rdi - 1]
    mov [rsp + 4], al               ; I
    mov rax, [rdi - BPS - 1]        ; X A B C D E F G
    mov [rsp + 5], rax
    movzx eax, byte [rdi - BPS + 7]
    mov [rsp + 13], al              ; H
    mov [rsp + 14], al
    lea eax, [esi - 2]
    imul eax, eax, 48
    lea rbp, [vp8_pred4_taps]
    add rbp, rax
    xor r8d, r8d                    ; pixel
.px:
    movzx eax, byte [rbp]
    movzx eax, byte [rsp + rax]
    movzx ecx, byte [rbp + 1]
    movzx ecx, byte [rsp + rcx]
    movzx edx, byte [rbp + 2]
    cmp edx, 255
    je .avg2
    movzx edx, byte [rsp + rdx]
    lea eax, [eax + ecx*2 + 2]
    add eax, edx
    shr eax, 2
    jmp .store
.avg2:
    lea eax, [eax + ecx + 1]
    shr eax, 1
.store:
    mov ecx, r8d
    and ecx, 3
    mov edx, r8d
    shr edx, 2
    imul edx, edx, BPS
    add edx, ecx
    mov [rdi + rdx], al
    add rbp, 3
    inc r8d
    cmp r8d, 16
    jb .px
    add rsp, 16
    pop rbp
    pop rbx
    ret
.dc:
    xor eax, eax
    xor ecx, ecx
.dc_sum:
    movzx edx, byte [rdi + rcx - BPS]
    add eax, edx
    imul edx, ecx, BPS
    movzx edx, byte [rdi + rdx - 1]
    add eax, edx
    inc ecx
    cmp ecx, 4
    jb .dc_sum
    add eax, 4
    shr eax, 3
    imul eax, eax, 0x01010101
    mov [rdi], eax
    mov [rdi + BPS], eax
    mov [rdi + 2 * BPS], eax
    mov [rdi + 3 * BPS], eax
    ret
.tm:
    mov r8d, 4
    jmp vp8_tm

; vp8_transform(rdi=dst block, rsi=coefficients, edx=code): 3 full inverse
; DCT, 2 only coefficients 0, 1, 4 (TransformAC3), 1 DC only, 0 nothing.
vp8_transform:
    cmp edx, 2
    ja vp8_idct
    je vp8_idct_ac3
    test edx, edx
    jnz vp8_idct_dc
    ret

; vp8_transform_uv(rdi=8x8 block, rsi=4 blocks of coefficients, edx=codes):
; any AC: full inverse DCT of all four; else DC of the non-zero blocks.
vp8_transform_uv:
    test edx, edx
    jz .ret
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13, rsi
    test edx, 0xaa
    jz .dc
    xor r14d, r14d
.full:
    mov rdi, r12
    mov eax, r14d
    and eax, 1
    shl eax, 2
    add rdi, rax
    mov eax, r14d
    shr eax, 1
    imul eax, eax, 4 * BPS
    add rdi, rax
    mov eax, r14d
    shl eax, 5
    lea rsi, [r13 + rax]
    call vp8_idct
    inc r14d
    cmp r14d, 4
    jb .full
    jmp .done
.dc:
    xor r14d, r14d
.dc_blk:
    mov eax, r14d
    shl eax, 5
    lea rsi, [r13 + rax]
    cmp word [rsi], 0
    je .dc_next
    mov rdi, r12
    mov eax, r14d
    and eax, 1
    shl eax, 2
    add rdi, rax
    mov eax, r14d
    shr eax, 1
    imul eax, eax, 4 * BPS
    add rdi, rax
    call vp8_idct_dc
.dc_next:
    inc r14d
    cmp r14d, 4
    jb .dc_blk
.done:
    pop r14
    pop r13
    pop r12
.ret:
    ret

; MUL1(a) = (a * 20091 >> 16) + a, MUL2(a) = a * 35468 >> 16.
macro VP8_MUL1 r, t {
    imul t, r, 20091
    sar t, 16
    add t, r
}
macro VP8_MUL2 r, t {
    imul t, r, 35468
    sar t, 16
}

; vp8_idct(rdi=dst, rsi=coefficients): libwebp TransformOne.
vp8_idct:
    push rbx
    push rbp
    push r12
    push r13
    sub rsp, 64
    xor ecx, ecx
.vertical:
    movsx eax, word [rsi + rcx*2]           ; in[0]
    movsx edx, word [rsi + rcx*2 + 16]      ; in[8]
    lea r8d, [eax + edx]                    ; a
    sub eax, edx                            ; b
    movsx r9d, word [rsi + rcx*2 + 8]       ; in[4]
    movsx r10d, word [rsi + rcx*2 + 24]     ; in[12]
    VP8_MUL2 r9d, r11d
    VP8_MUL1 r10d, ebx
    sub r11d, ebx                           ; c
    VP8_MUL1 r9d, ebx
    VP8_MUL2 r10d, ebp
    add ebx, ebp                            ; d
    mov edx, ecx
    shl edx, 4
    lea ebp, [r8d + ebx]
    mov [rsp + rdx], ebp                    ; a + d
    lea ebp, [eax + r11d]
    mov [rsp + rdx + 4], ebp                ; b + c
    sub eax, r11d
    mov [rsp + rdx + 8], eax                ; b - c
    sub r8d, ebx
    mov [rsp + rdx + 12], r8d               ; a - d
    inc ecx
    cmp ecx, 4
    jb .vertical
    xor ecx, ecx
.horizontal:
    mov eax, [rsp + rcx*4]                  ; tmp[0]
    add eax, 4                              ; dc
    mov edx, [rsp + rcx*4 + 32]             ; tmp[8]
    lea r8d, [eax + edx]                    ; a
    sub eax, edx                            ; b
    mov r9d, [rsp + rcx*4 + 16]             ; tmp[4]
    mov r10d, [rsp + rcx*4 + 48]            ; tmp[12]
    VP8_MUL2 r9d, r11d
    VP8_MUL1 r10d, ebx
    sub r11d, ebx                           ; c
    VP8_MUL1 r9d, ebx
    VP8_MUL2 r10d, ebp
    add ebx, ebp                            ; d
    lea r12d, [r8d + ebx]
    lea r13d, [eax + r11d]
    sub eax, r11d
    sub r8d, ebx
    mov edx, r12d
    xor r12d, r12d
    call .store
    mov edx, r13d
    mov r12d, 1
    call .store
    mov edx, eax
    mov r12d, 2
    call .store
    mov edx, r8d
    mov r12d, 3
    call .store
    add rdi, BPS
    inc ecx
    cmp ecx, 4
    jb .horizontal
    add rsp, 64
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
; .store: dst[r12] = clip8(dst[r12] + (edx >> 3)).  Clobbers r9.
.store:
    sar edx, 3
    movzx r9d, byte [rdi + r12]
    add edx, r9d
    test edx, edx
    jns .s_lo
    xor edx, edx
.s_lo:
    cmp edx, 255
    jle .s_hi
    mov edx, 255
.s_hi:
    mov [rdi + r12], dl
    ret

; vp8_idct_ac3(rdi=dst, rsi=coefficients): only in[0], in[1], in[4].
vp8_idct_ac3:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    movsx eax, word [rsi]
    add eax, 4                              ; a
    movsx r8d, word [rsi + 8]               ; in[4]
    VP8_MUL2 r8d, r9d                       ; c4
    VP8_MUL1 r8d, r10d                      ; d4
    movsx r8d, word [rsi + 2]               ; in[1]
    VP8_MUL2 r8d, r11d                      ; c1
    VP8_MUL1 r8d, ebx                       ; d1
    lea r12d, [eax + r10d]
    call .row
    add rdi, BPS
    lea r12d, [eax + r9d]
    call .row
    add rdi, BPS
    mov r12d, eax
    sub r12d, r9d
    call .row
    add rdi, BPS
    mov r12d, eax
    sub r12d, r10d
    call .row
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
; .row: r12d = row DC; pixels DC + d1, DC + c1, DC - c1, DC - d1.
.row:
    lea edx, [r12d + ebx]
    xor r14d, r14d
    call .put
    lea edx, [r12d + r11d]
    mov r14d, 1
    call .put
    mov edx, r12d
    sub edx, r11d
    mov r14d, 2
    call .put
    mov edx, r12d
    sub edx, ebx
    mov r14d, 3
.put:
    sar edx, 3
    movzx ebp, byte [rdi + r14]
    add edx, ebp
    test edx, edx
    jns .p_lo
    xor edx, edx
.p_lo:
    cmp edx, 255
    jle .p_hi
    mov edx, 255
.p_hi:
    mov [rdi + r14], dl
    ret

; vp8_idct_dc(rdi=dst, rsi=coefficients): every pixel += (in[0] + 4) >> 3,
; clamped (SSE2, two rows per step).  Clobbers rax, xmm0-xmm2, xmm7.
vp8_idct_dc:
    movsx eax, word [rsi]
    add eax, 4
    sar eax, 3
    movd xmm1, eax
    pshuflw xmm1, xmm1, 0
    punpcklqdq xmm1, xmm1
    pxor xmm7, xmm7
    movd xmm0, [rdi]
    movd xmm2, [rdi + BPS]
    punpckldq xmm0, xmm2
    punpcklbw xmm0, xmm7
    paddw xmm0, xmm1
    packuswb xmm0, xmm0
    movd [rdi], xmm0
    psrlq xmm0, 32
    movd [rdi + BPS], xmm0
    movd xmm0, [rdi + 2 * BPS]
    movd xmm2, [rdi + 3 * BPS]
    punpckldq xmm0, xmm2
    punpcklbw xmm0, xmm7
    paddw xmm0, xmm1
    packuswb xmm0, xmm0
    movd [rdi + 2 * BPS], xmm0
    psrlq xmm0, 32
    movd [rdi + 3 * BPS], xmm0
    ret

; ---------------------------------------------------------------------------
; Loop filter (RFC 6386 section 15) of macroblock (VC_MBX, VC_MBY) in the
; planes, edges in libwebp DoFilter order: left edge, interior vertical
; edges, top edge, interior horizontal edges (luma, then chroma for the
; normal filter).  Each edge is filtered by one SSE2 kernel over 16 lanes
; (16 luma positions, or 8 Cb + 8 Cr) - libwebp's dec_sse2.c formulation,
; which is exact with respect to the scalar definition: saturating signed
; byte arithmetic on sign-flipped samples, the filter-6 taps as
; (f * 9 * {1,2,3} + 63) >> 7 in 16-bit lanes, and the mask
; 2 |p0 - q0| + |p1 - q1| / 2 <= limit (equivalent to 4 |p0 - q0| +
; |p1 - q1| <= 2 limit + 1).
vp8_filter_mb:
    push rbp
    push r12
    push r13
    push r14
    push r15
    movzx r12d, byte [rbx + VC_FINFO]       ; limit
    test r12d, r12d
    jz .ret
    movzx r13d, byte [rbx + VC_FINFO + 1]   ; interior limit
    movzx r14d, byte [rbx + VC_FINFO + 3]   ; hev threshold
    mov eax, [rbx + VC_MBY]
    shl eax, 4
    imul eax, [rbx + VC_YSTRIDE]
    mov ecx, [rbx + VC_MBX]
    shl ecx, 4
    add eax, ecx
    mov rbp, [rbx + VC_YPLANE]
    add rbp, rax                    ; luma macroblock
    mov eax, [rbx + VC_MBY]
    shl eax, 3
    imul eax, [rbx + VC_UVSTRIDE]
    mov ecx, [rbx + VC_MBX]
    shl ecx, 3
    add eax, ecx
    mov r15, rax                    ; chroma offset
    xor r11d, r11d                  ; simple
    cmp dword [rbx + VC_FILTER_TYPE], 1
    je .left
    mov r11d, 2                     ; macroblock edges: filter 6
.left:
    cmp dword [rbx + VC_MBX], 0
    je .inner_v
    lea edx, [r12d + 4]
    mov rdi, rbp
    mov esi, [rbx + VC_YSTRIDE]
    call vp8_lf_luma_v
    test r11d, r11d
    jz .inner_v
    lea edx, [r12d + 4]
    xor eax, eax
    call .chroma_v
.inner_v:
    cmp byte [rbx + VC_FINFO + 2], 0
    je .top
    call .interior_mode
    mov r9d, 4
.iv:
    lea rdi, [rbp + r9]
    mov esi, [rbx + VC_YSTRIDE]
    mov edx, r12d
    push r9
    call vp8_lf_luma_v
    pop r9
    add r9d, 4
    cmp r9d, 16
    jb .iv
    test r11d, r11d
    jz .top_mode
    mov edx, r12d
    mov eax, 4
    call .chroma_v
.top_mode:
    call .edge_mode
.top:
    cmp dword [rbx + VC_MBY], 0
    je .inner_h
    lea edx, [r12d + 4]
    mov rdi, rbp
    mov esi, [rbx + VC_YSTRIDE]
    call vp8_lf_luma_h
    test r11d, r11d
    jz .inner_h
    lea edx, [r12d + 4]
    xor eax, eax
    call .chroma_h
.inner_h:
    cmp byte [rbx + VC_FINFO + 2], 0
    je .ret
    call .interior_mode
    mov r9d, 4
.ih:
    mov eax, r9d
    imul eax, [rbx + VC_YSTRIDE]
    lea rdi, [rbp + rax]
    mov esi, [rbx + VC_YSTRIDE]
    mov edx, r12d
    push r9
    call vp8_lf_luma_h
    pop r9
    add r9d, 4
    cmp r9d, 16
    jb .ih
    test r11d, r11d
    jz .ret
    mov edx, r12d
    mov eax, [rbx + VC_UVSTRIDE]
    shl eax, 2
    call .chroma_h
.ret:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    ret
; Normal filter: interior edges use filter 4, macroblock edges filter 6.
.interior_mode:
    test r11d, r11d
    jz .mode_ret
    mov r11d, 1
.mode_ret:
    ret
.edge_mode:
    test r11d, r11d
    jz .mode_ret
    mov r11d, 2
    ret
; .chroma_v / .chroma_h(edx=threshold, eax=offset of the edge in the 8x8
; chroma block)
.chroma_v:
    mov rdi, [rbx + VC_UPLANE]
    add rdi, r15
    add rdi, rax
    mov rcx, [rbx + VC_VPLANE]
    add rcx, r15
    add rcx, rax
    mov esi, [rbx + VC_UVSTRIDE]
    jmp vp8_lf_chroma_v
.chroma_h:
    mov rdi, [rbx + VC_UPLANE]
    add rdi, r15
    add rdi, rax
    mov rcx, [rbx + VC_VPLANE]
    add rcx, r15
    add rcx, rax
    mov esi, [rbx + VC_UVSTRIDE]
    jmp vp8_lf_chroma_h

; Edge loaders: xmm0..xmm7 = p3, p2, p1, p0, q0, q1, q2, q3 (16 lanes), run
; vp8_lf_kernel, store back.  rdi = first q0 sample (luma) / Cb, rcx = Cr,
; rsi = stride, edx = threshold, r11d = mode, r13d = interior limit,
; r14d = hev threshold.  Clobber rax, rcx, rdx, rsi, rdi, r8-r10,
; xmm0-xmm15.

; Horizontal luma edge: rows.
vp8_lf_luma_h:
    mov rax, rdi
    sub rax, rsi
    sub rax, rsi
    sub rax, rsi
    sub rax, rsi
    movdqu xmm0, [rax]
    add rax, rsi
    movdqu xmm1, [rax]
    add rax, rsi
    movdqu xmm2, [rax]
    add rax, rsi
    movdqu xmm3, [rax]
    add rax, rsi
    movdqu xmm4, [rax]
    add rax, rsi
    movdqu xmm5, [rax]
    add rax, rsi
    movdqu xmm6, [rax]
    add rax, rsi
    movdqu xmm7, [rax]
    call vp8_lf_kernel
    mov rax, rdi
    sub rax, rsi
    sub rax, rsi
    sub rax, rsi
    movdqu [rax], xmm1
    add rax, rsi
    movdqu [rax], xmm2
    add rax, rsi
    movdqu [rax], xmm3
    movdqu [rdi], xmm4
    movdqu [rdi + rsi], xmm5
    movdqu [rdi + rsi*2], xmm6
    ret

; Horizontal chroma edge: Cb row in lanes 0-7, Cr row in lanes 8-15.
macro LF_UV_ROW dst, off {
    movq dst, [rdi + off]
    movq xmm8, [rcx + off]
    punpcklqdq dst, xmm8
}
macro LF_UV_STORE src, off {
    movq [rdi + off], src
    psrldq src, 8
    movq [rcx + off], src
}
vp8_lf_chroma_h:
    mov r8, rsi
    neg r8                          ; -stride
    lea r9, [rsi + rsi*2]           ; 3 * stride
    lea r10, [r8 + r8*2]            ; -3 * stride
    LF_UV_ROW xmm0, r8*4
    LF_UV_ROW xmm1, r10
    LF_UV_ROW xmm2, r8*2
    LF_UV_ROW xmm3, r8
    LF_UV_ROW xmm4, 0
    LF_UV_ROW xmm5, rsi
    LF_UV_ROW xmm6, rsi*2
    LF_UV_ROW xmm7, r9
    call vp8_lf_kernel
    LF_UV_STORE xmm1, r10
    LF_UV_STORE xmm2, r8*2
    LF_UV_STORE xmm3, r8
    LF_UV_STORE xmm4, 0
    LF_UV_STORE xmm5, rsi
    LF_UV_STORE xmm6, rsi*2
    ret

; LF_LOAD8X4 b, P, Q: columns 0, 1 of rows 0..7 at b (stride rsi, r9 =
; 3 stride) into P (bytes: col 0 rows 0-7, col 1 rows 0-7), columns 2, 3
; into Q.  Clobbers r10, xmm12-xmm15.
macro LF_LOAD8X4 b, P, Q {
    lea r10, [b + rsi*4]
    movd P, [b]
    movd xmm12, [r10]
    punpckldq P, xmm12
    movd xmm12, [b + rsi*2]
    movd xmm13, [r10 + rsi*2]
    punpckldq xmm12, xmm13
    punpcklqdq P, xmm12             ; rows 0, 4, 2, 6
    movd Q, [b + rsi]
    movd xmm12, [r10 + rsi]
    punpckldq Q, xmm12
    movd xmm12, [b + r9]
    movd xmm13, [r10 + r9]
    punpckldq xmm12, xmm13
    punpcklqdq Q, xmm12             ; rows 1, 5, 3, 7
    movdqa xmm14, P
    punpcklbw xmm14, Q
    movdqa xmm15, P
    punpckhbw xmm15, Q
    movdqa xmm12, xmm14
    punpcklwd xmm12, xmm15
    punpckhwd xmm14, xmm15
    movdqa P, xmm12
    punpckldq P, xmm14
    movdqa Q, xmm12
    punpckhdq Q, xmm14
}
; LF_LOAD16X4 r0, r8, A, B, C, D: four columns, lanes 0-7 from 8 rows at
; r0, lanes 8-15 from 8 rows at r8.  Clobbers r10, xmm8-xmm15.
macro LF_LOAD16X4 r0, r8, A, B, C, D {
    LF_LOAD8X4 r0, xmm8, xmm9
    LF_LOAD8X4 r8, xmm10, xmm11
    movdqa A, xmm8
    punpcklqdq A, xmm10
    movdqa B, xmm8
    punpckhqdq B, xmm10
    movdqa C, xmm9
    punpcklqdq C, xmm11
    movdqa D, xmm9
    punpckhqdq D, xmm11
}
; LF_STORE4X4 X, b: four rows of four bytes from X's dwords.
macro LF_STORE4X4 X, b {
    movd [b], X
    psrldq X, 4
    movd [b + rsi], X
    psrldq X, 4
    movd [b + rsi*2], X
    psrldq X, 4
    movd [b + r9], X
}
; LF_STORE16X4 A, B, C, D, r0, r8: inverse of LF_LOAD16X4.  Clobbers r10,
; xmm8-xmm11.
macro LF_STORE16X4 A, B, C, D, r0, r8 {
    movdqa xmm8, A
    punpcklbw xmm8, B
    movdqa xmm9, A
    punpckhbw xmm9, B
    movdqa xmm10, C
    punpcklbw xmm10, D
    movdqa xmm11, C
    punpckhbw xmm11, D
    movdqa A, xmm8
    punpcklwd xmm8, xmm10           ; rows 0-3
    punpckhwd A, xmm10              ; rows 4-7
    movdqa B, xmm9
    punpcklwd xmm9, xmm11           ; rows 8-11
    punpckhwd B, xmm11              ; rows 12-15
    LF_STORE4X4 xmm8, r0
    lea r10, [r0 + rsi*4]
    LF_STORE4X4 A, r10
    LF_STORE4X4 xmm9, r8
    lea r10, [r8 + rsi*4]
    LF_STORE4X4 B, r10
}

; Vertical luma edge: 16 rows, columns -4..3 transposed.
vp8_lf_luma_v:
    lea r9, [rsi + rsi*2]
    lea r8, [rdi - 4]
    lea rcx, [r8 + rsi*8]
    LF_LOAD16X4 r8, rcx, xmm0, xmm1, xmm2, xmm3
    lea rcx, [rdi + rsi*8]
    LF_LOAD16X4 rdi, rcx, xmm4, xmm5, xmm6, xmm7
    call vp8_lf_kernel
    lea r8, [rdi - 4]
    lea rcx, [r8 + rsi*8]
    LF_STORE16X4 xmm0, xmm1, xmm2, xmm3, r8, rcx
    lea rcx, [rdi + rsi*8]
    LF_STORE16X4 xmm4, xmm5, xmm6, xmm7, rdi, rcx
    ret

; Vertical chroma edge: 8 Cb rows in lanes 0-7, 8 Cr rows in lanes 8-15.
vp8_lf_chroma_v:
    lea r9, [rsi + rsi*2]
    push rdi
    push rcx
    lea r8, [rdi - 4]
    lea rax, [rcx - 4]
    LF_LOAD16X4 r8, rax, xmm0, xmm1, xmm2, xmm3
    LF_LOAD16X4 rdi, rcx, xmm4, xmm5, xmm6, xmm7
    call vp8_lf_kernel
    mov rcx, [rsp]
    mov rdi, [rsp + 8]
    lea r8, [rdi - 4]
    lea rax, [rcx - 4]
    LF_STORE16X4 xmm0, xmm1, xmm2, xmm3, r8, rax
    LF_STORE16X4 xmm4, xmm5, xmm6, xmm7, rdi, rcx
    add rsp, 16
    ret

; vp8_lf_kernel: filter the 16 lanes of xmm0..xmm7 (p3..q3) in place.
; edx = threshold, r13d = interior limit, r14d = hev threshold, r11d = mode
; (0 simple filter, 1 filter 4, 2 filter 6).  Clobbers rax, xmm8-xmm15.
macro LF_ABS d, a, b, t {
    movdqa d, a
    psubusb d, b
    movdqa t, b
    psubusb t, a
    por d, t
}
macro LF_BROADCAST d, r {
    movzx eax, r
    imul eax, eax, 0x01010101
    movd d, eax
    pshufd d, d, 0
}
; signed per-byte x >> 3 (libwebp SignedShift8b).  Clobbers t, xmm15 = 0.
macro LF_SHIFT3 x, t {
    pxor xmm15, xmm15
    movdqa t, xmm15
    punpcklbw t, x
    punpckhbw xmm15, x
    psraw t, 11
    psraw xmm15, 11
    packsswb t, xmm15
    movdqa x, t
}
; DoSimpleFilter: p0 += sat(f + 3) >> 3, q0 -= sat(f + 4) >> 3 (flipped).
macro LF_SIMPLE f {
    movdqa xmm13, f
    paddsb xmm13, [lf_k3]
    paddsb f, [lf_k4]
    LF_SHIFT3 f, xmm14
    LF_SHIFT3 xmm13, xmm14
    psubsb xmm4, f
    paddsb xmm3, xmm13
}
; base delta of flipped p1, p0, q0, q1: sat(p1 - q1) + 3 sat(q0 - p0).
macro LF_DELTA d, p1, q1, t {
    movdqa d, p1
    psubsb d, q1
    movdqa t, xmm4
    psubsb t, xmm3
    paddsb d, t
    paddsb d, t
    paddsb d, t
}
; Update2Pixels: delta = packs(a_lo >> 7, a_hi >> 7); pi += d, qi -= d.
macro LF_UPDATE2 pi, qi, alo, ahi {
    movdqa xmm8, alo
    psraw xmm8, 7
    movdqa xmm9, ahi
    psraw xmm9, 7
    packsswb xmm8, xmm9
    paddsb pi, xmm8
    psubsb qi, xmm8
    pxor pi, [lf_sign]
    pxor qi, [lf_sign]
}

vp8_lf_kernel:
    ; filter mask: 2 |p0 - q0| + |p1 - q1| / 2 <= threshold
    LF_ABS xmm8, xmm2, xmm5, xmm10
    pand xmm8, [lf_kfe]
    psrlw xmm8, 1
    LF_ABS xmm9, xmm3, xmm4, xmm10
    paddusb xmm9, xmm9
    paddusb xmm9, xmm8
    LF_BROADCAST xmm10, dl
    psubusb xmm9, xmm10
    pxor xmm15, xmm15
    pcmpeqb xmm9, xmm15
    test r11d, r11d
    jnz .normal
    ; simple: filter 2 on every masked lane
    movdqa xmm10, xmm2
    pxor xmm10, [lf_sign]           ; p1
    movdqa xmm11, xmm5
    pxor xmm11, [lf_sign]           ; q1
    pxor xmm3, [lf_sign]
    pxor xmm4, [lf_sign]
    LF_DELTA xmm12, xmm10, xmm11, xmm13
    pand xmm12, xmm9
    LF_SIMPLE xmm12
    pxor xmm3, [lf_sign]
    pxor xmm4, [lf_sign]
    ret
.normal:
    ; interior differences <= interior limit
    LF_ABS xmm8, xmm2, xmm3, xmm10
    LF_ABS xmm11, xmm0, xmm1, xmm10
    pmaxub xmm8, xmm11
    LF_ABS xmm11, xmm1, xmm2, xmm10
    pmaxub xmm8, xmm11
    LF_ABS xmm11, xmm5, xmm4, xmm10
    pmaxub xmm8, xmm11
    LF_ABS xmm11, xmm7, xmm6, xmm10
    pmaxub xmm8, xmm11
    LF_ABS xmm11, xmm6, xmm5, xmm10
    pmaxub xmm8, xmm11
    LF_BROADCAST xmm10, r13b
    psubusb xmm8, xmm10
    pxor xmm15, xmm15
    pcmpeqb xmm8, xmm15
    pand xmm8, xmm9                 ; mask
    ; not hev: max(|p1 - p0|, |q1 - q0|) <= hev threshold
    LF_ABS xmm9, xmm2, xmm3, xmm10
    LF_ABS xmm11, xmm5, xmm4, xmm10
    pmaxub xmm9, xmm11
    LF_BROADCAST xmm10, r14b
    psubusb xmm9, xmm10
    pcmpeqb xmm9, xmm15             ; not_hev
    movdqa xmm10, [lf_sign]
    pxor xmm2, xmm10
    pxor xmm3, xmm10
    pxor xmm4, xmm10
    pxor xmm5, xmm10
    cmp r11d, 1
    je .filter4
    ; filter 6 (macroblock edges)
    pxor xmm1, xmm10
    pxor xmm6, xmm10
    LF_DELTA xmm10, xmm2, xmm5, xmm11   ; a
    movdqa xmm11, xmm9
    pandn xmm11, xmm8                   ; hev lanes
    pand xmm11, xmm10
    movdqa xmm12, xmm10
    LF_SIMPLE xmm11
    movdqa xmm11, xmm9
    pand xmm11, xmm8
    pand xmm11, xmm12                   ; f on not-hev lanes
    pxor xmm15, xmm15
    movdqa xmm12, xmm15
    punpcklbw xmm12, xmm11
    movdqa xmm13, xmm15
    punpckhbw xmm13, xmm11
    pmulhw xmm12, [lf_k9]               ; 9 f
    pmulhw xmm13, [lf_k9]
    movdqa xmm14, xmm12
    paddw xmm14, [lf_k63]               ; 9 f + 63
    movdqa xmm10, xmm13
    paddw xmm10, [lf_k63]
    LF_UPDATE2 xmm1, xmm6, xmm14, xmm10
    paddw xmm14, xmm12                  ; 18 f + 63
    paddw xmm10, xmm13
    LF_UPDATE2 xmm2, xmm5, xmm14, xmm10
    paddw xmm14, xmm12                  ; 27 f + 63
    paddw xmm10, xmm13
    LF_UPDATE2 xmm3, xmm4, xmm14, xmm10
    ret
.filter4:
    movdqa xmm10, xmm2
    psubsb xmm10, xmm5                  ; p1 - q1
    movdqa xmm11, xmm9
    pandn xmm11, xmm10                  ; hev ? p1 - q1 : 0
    movdqa xmm10, xmm4
    psubsb xmm10, xmm3                  ; q0 - p0
    paddsb xmm11, xmm10
    paddsb xmm11, xmm10
    paddsb xmm11, xmm10
    pand xmm11, xmm8
    movdqa xmm12, xmm11
    paddsb xmm12, [lf_k3]
    paddsb xmm11, [lf_k4]
    LF_SHIFT3 xmm12, xmm13              ; t2
    LF_SHIFT3 xmm11, xmm13              ; t3
    paddsb xmm3, xmm12
    psubsb xmm4, xmm11
    movdqa xmm10, [lf_sign]
    pxor xmm3, xmm10
    pxor xmm4, xmm10
    paddb xmm11, xmm10
    pxor xmm15, xmm15
    pavgb xmm11, xmm15
    psubb xmm11, [lf_k64]               ; (t3 + 1) >> 1
    pand xmm11, xmm9
    psubsb xmm5, xmm11
    paddsb xmm2, xmm11
    pxor xmm2, xmm10
    pxor xmm5, xmm10
    ret
