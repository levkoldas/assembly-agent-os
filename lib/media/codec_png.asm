; codec_png.asm - PNG decoder and encoder over the shared DEFLATE core.
;
; PNG decoding handles signature, IHDR, PLTE, tRNS, IDAT chunk runs (inflated in place),
; IEND, all CRCs, colour types 0/2/3/4/6, bit depths 1/2/4/8/16, filters
; 0-4 and Adam7 interlace.  Pixels are produced as RGBA8888 bytes.
; PNG encoding supports 8-bit RGB and RGBA with per-row adaptive filtering
; and a zlib wrapper, writing a single IDAT chunk preceded by the segment
; index (codec_png.inc) that lets a decoder work on segments in parallel.
;
; Public API (System V AMD64, RDI,RSI,RDX,RCX,R8,R9 then stack)
;  png_decode(src, src_len, dst, dst_cap, info, work, work_cap)
;      info is a PNG_INFO record (codec_png.inc), filled before the dst and
;      work budget checks so a query call (dst = work = 0) sizes both.
;      work: the DEFLATE decoder workspace, then the filtered scanlines.
;  png_encode(src, width, height, stride, dst, dst_cap, &out_len, format,
;             work, work_cap)
;      work: the DEFLATE encoder workspace, the filtered scanlines and one
;      scratch row (PNG_ENCODE_WORK_BASE in codec_png.inc).
;  codec_self_test() -> eax = 0 on success, otherwise a failing test id.
;      Assembled only with BOOT_DIAGNOSTICS.
;
;  png_decode_plan/part/merge, png_encode_plan/part/merge: the same work as
;      parallel operations (lib/base/parts.inc; records in codec_png.inc).
;
; All memory is caller-owned, so concurrent calls with distinct buffers are
; independent.  An unindexed stream is read by the zlib container
; (lib/compression/gzip.asm); indexed segments are inflated by
; deflate_decode_segment with their Adler-32s joined by adler32_combine.
; Chunk CRCs use crc32_ieee from lib/base/checksum.asm.

format ELF64
use64

include 'defs.inc'
include 'lib/compression/gzip.inc'
include 'lib/media/codec_png.inc'

public png_decode
public png_decode_plan
public png_decode_part
public png_decode_merge
public png_encode
public png_encode_plan
public png_encode_part
public png_encode_merge
if defined BOOT_DIAGNOSTICS
public codec_self_test
end if

extrn crc32_ieee
extrn adler32
extrn adler32_combine
extrn zlib_decompress_spans
extrn deflate_decode_spans
extrn deflate_decode_segment
extrn deflate_span_read
extrn deflate_span_at_end
extrn deflate_encode_part
extrn deflate_chunk_count
extrn deflate_chunk_at
if defined BOOT_DIAGNOSTICS
extrn deflate_decode
extrn deflate_encode
extrn deflate_encode_fixed
end if

; PNG colour types
PNG_CT_GRAY      = 0
PNG_CT_RGB       = 2
PNG_CT_PALETTE   = 3
PNG_CT_GRAYA     = 4
PNG_CT_RGBA      = 6

; PNG chunk types as little-endian dwords in memory order
PNG_T_IHDR = 0x52444849
PNG_T_PLTE = 0x45544C50
PNG_T_IDAT = 0x54414449
PNG_T_IEND = 0x444E4549
PNG_T_tRNS = 0x534E5274
PNG_T_IDX  = 0x58446970            ; 'piDX', codec_png.inc

PNG_SIG_LO = 0x0A1A0A0D474E5089

section '.text' executable

; --------------------------------------------------------------------------
; PNG scanline filtering.
; --------------------------------------------------------------------------
; png_filter_apply(cur, prev, out, nbytes, bpp, filter) -> eax status
; prev may be NULL (treated as all zero).
png_filter_apply:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi                    ; current row
    mov rbp, rsi                    ; previous row
    mov r12, rdx                    ; output row
    mov r13, rcx                    ; byte count
    mov r14d, r8d                   ; bytes per pixel
    test r14d, r14d
    jz .bad
    cmp r9d, 4
    ja .bad
    cmp r9d, 0
    je .none
    cmp r9d, 1
    je .sub
    cmp r9d, 2
    je .up
    cmp r9d, 3
    je .average
    jmp .paeth

.none:
    xor r15d, r15d
.none_loop:
    cmp r15, r13
    jae .ok
    mov al, [rbx+r15]
    mov [r12+r15], al
    inc r15
    jmp .none_loop

.sub:
    xor r15d, r15d
.sub_loop:
    cmp r15, r13
    jae .ok
    movzx eax, byte [rbx+r15]
    cmp r15, r14
    jb .sub_store
    mov rcx, r15
    sub rcx, r14
    movzx ecx, byte [rbx+rcx]
    sub eax, ecx
.sub_store:
    mov [r12+r15], al
    inc r15
    jmp .sub_loop

.up:
    xor r15d, r15d
.up_loop:
    cmp r15, r13
    jae .ok
    movzx eax, byte [rbx+r15]
    test rbp, rbp
    jz .up_store
    movzx ecx, byte [rbp+r15]
    sub eax, ecx
.up_store:
    mov [r12+r15], al
    inc r15
    jmp .up_loop

.average:
    xor r15d, r15d
.avg_loop:
    cmp r15, r13
    jae .ok
    xor r8d, r8d                    ; left
    cmp r15, r14
    jb .avg_noleft
    mov rcx, r15
    sub rcx, r14
    movzx r8d, byte [rbx+rcx]
.avg_noleft:
    xor r9d, r9d                    ; up
    test rbp, rbp
    jz .avg_noup
    movzx r9d, byte [rbp+r15]
.avg_noup:
    add r8d, r9d
    shr r8d, 1
    movzx eax, byte [rbx+r15]
    sub eax, r8d
    mov [r12+r15], al
    inc r15
    jmp .avg_loop

.paeth:
    xor r15d, r15d
.paeth_loop:
    cmp r15, r13
    jae .ok
    xor r8d, r8d                    ; left
    cmp r15, r14
    jb .p_noleft
    mov rcx, r15
    sub rcx, r14
    movzx r8d, byte [rbx+rcx]
.p_noleft:
    xor r9d, r9d                    ; up
    test rbp, rbp
    jz .p_noup
    movzx r9d, byte [rbp+r15]
.p_noup:
    xor r10d, r10d                  ; upper-left
    test rbp, rbp
    jz .p_nodl
    cmp r15, r14
    jb .p_nodl
    mov rcx, r15
    sub rcx, r14
    movzx r10d, byte [rbp+rcx]
.p_nodl:
    ; pa = |up - ul|, pb = |left - ul|, pc = |left + up - 2*ul|
    mov edx, r9d
    sub edx, r10d
    test edx, edx
    jns .pa_ok
    neg edx
.pa_ok:
    mov esi, r8d
    sub esi, r10d
    test esi, esi
    jns .pb_ok
    neg esi
.pb_ok:
    mov edi, r8d
    add edi, r9d
    sub edi, r10d
    sub edi, r10d
    test edi, edi
    jns .pc_ok
    neg edi
.pc_ok:
    mov eax, r8d                    ; predictor = left
    cmp edx, esi
    ja .paeth_try_up
    cmp edx, edi
    jbe .pred_done
.paeth_try_up:
    cmp esi, edi
    ja .paeth_ul
    mov eax, r9d
    jmp .pred_done
.paeth_ul:
    mov eax, r10d
.pred_done:
    movzx ecx, byte [rbx+r15]
    sub ecx, eax
    mov [r12+r15], cl
    inc r15
    jmp .paeth_loop

.ok:
    xor eax, eax
    jmp .exit
.bad:
    mov eax, CODEC_EFORMAT
.exit:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; png_unfilter_row(row, prev, nbytes, filter, bpp) -> eax status
; Operates in place.  prev may be NULL.
png_unfilter_row:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov rbp, rsi
    mov r13, rdx
    mov r14d, ecx                   ; filter
    mov r12d, r8d                   ; bpp
    test r12d, r12d
    jz .bad
    cmp r14d, 4
    ja .bad
    cmp r14d, 0
    je .ok
    cmp r14d, 1
    je .sub
    cmp r14d, 2
    je .up
    cmp r14d, 3
    je .average
    jmp .paeth

.sub:
    mov r15, r12
.sub_loop:
    cmp r15, r13
    jae .ok
    movzx eax, byte [rbx+r15]
    mov rcx, r15
    sub rcx, r12
    movzx ecx, byte [rbx+rcx]
    add eax, ecx
    mov [rbx+r15], al
    inc r15
    jmp .sub_loop

.up:
    test rbp, rbp
    jz .ok
    xor r15d, r15d
.up_loop:
    cmp r15, r13
    jae .ok
    movzx eax, byte [rbx+r15]
    movzx ecx, byte [rbp+r15]
    add eax, ecx
    mov [rbx+r15], al
    inc r15
    jmp .up_loop

.average:
    xor r15d, r15d
.avg_loop:
    cmp r15, r13
    jae .ok
    xor r8d, r8d
    cmp r15, r12
    jb .avg_noleft
    mov rcx, r15
    sub rcx, r12
    movzx r8d, byte [rbx+rcx]
.avg_noleft:
    xor r9d, r9d
    test rbp, rbp
    jz .avg_noup
    movzx r9d, byte [rbp+r15]
.avg_noup:
    add r8d, r9d
    shr r8d, 1
    movzx eax, byte [rbx+r15]
    add eax, r8d
    mov [rbx+r15], al
    inc r15
    jmp .avg_loop

.paeth:
    xor r15d, r15d
.paeth_loop:
    cmp r15, r13
    jae .ok
    xor r8d, r8d
    cmp r15, r12
    jb .p_noleft
    mov rcx, r15
    sub rcx, r12
    movzx r8d, byte [rbx+rcx]
.p_noleft:
    xor r9d, r9d
    test rbp, rbp
    jz .p_noup
    movzx r9d, byte [rbp+r15]
.p_noup:
    xor r10d, r10d
    test rbp, rbp
    jz .p_nodl
    cmp r15, r12
    jb .p_nodl
    mov rcx, r15
    sub rcx, r12
    movzx r10d, byte [rbp+rcx]
.p_nodl:
    mov edx, r9d
    sub edx, r10d
    test edx, edx
    jns .pa_ok
    neg edx
.pa_ok:
    mov esi, r8d
    sub esi, r10d
    test esi, esi
    jns .pb_ok
    neg esi
.pb_ok:
    mov edi, r8d
    add edi, r9d
    sub edi, r10d
    sub edi, r10d
    test edi, edi
    jns .pc_ok
    neg edi
.pc_ok:
    mov eax, r8d
    cmp edx, esi
    ja .try_up
    cmp edx, edi
    jbe .pred_done
.try_up:
    cmp esi, edi
    ja .use_ul
    mov eax, r9d
    jmp .pred_done
.use_ul:
    mov eax, r10d
.pred_done:
    movzx ecx, byte [rbx+r15]
    add ecx, eax
    mov [rbx+r15], cl
    inc r15
    jmp .paeth_loop

.ok:
    xor eax, eax
    jmp .exit
.bad:
    mov eax, CODEC_EFORMAT
.exit:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; png_abs_sum(buf, len) -> rax = sum of |signed byte|
png_abs_sum:
    xor eax, eax
    xor ecx, ecx
    test rsi, rsi
    jz .done
.loop:
    movzx edx, byte [rdi+rcx]
    cmp edx, 128
    jb .positive
    mov r8d, 256
    sub r8d, edx
    mov edx, r8d
.positive:
    add rax, rdx
    inc rcx
    cmp rcx, rsi
    jb .loop
.done:
    ret

; --------------------------------------------------------------------------
; PNG decode context: the PNGD record (codec_png.inc).  Its private fields
; double as the pixel-conversion info block (PI_*).
; --------------------------------------------------------------------------
PD_SRC       = PNGD_SRC
PD_DST       = PNGD_DST
PD_DSTCAP    = PNGD_DSTCAP
PD_INFO      = PNGD_INFO
PD_FLAGS     = PNGD_PRIV + 0
PD_SRCEND    = PNGD_PRIV + 8
PD_IDAT      = PNGD_PRIV + 16        ; first IDAT chunk (its length field)
PD_STREAMLEN = PNGD_PRIV + 24        ; zlib stream bytes: all IDAT data
PD_WIDTH     = PNGD_PRIV + 32
PD_HEIGHT    = PNGD_PRIV + 36
PD_DEPTH     = PNGD_PRIV + 40
PD_CT        = PNGD_PRIV + 44
PD_INTER     = PNGD_PRIV + 48
PD_REQPARTS  = PNGD_PRIV + 52        ; u32 parts asked of the plan
PD_PLTE      = PNGD_PRIV + 56
PD_PLTEN     = PNGD_PRIV + 64
PD_TRNSPTR   = PNGD_PRIV + 72
PD_TRNSLEN   = PNGD_PRIV + 80
PD_TGRAY     = PNGD_PRIV + 84
PD_TR        = PNGD_PRIV + 88
PD_TG        = PNGD_PRIV + 92
PD_TB        = PNGD_PRIV + 96
PD_HAVETRNS  = PNGD_PRIV + 100
PD_BITS      = PNGD_PRIV + 104
PD_BPP       = PNGD_PRIV + 108
PD_NPASS     = PNGD_PRIV + 112
PD_LEN       = PNGD_PRIV + 116
PD_TYPE      = PNGD_PRIV + 120
PD_NSEG      = PNGD_PRIV + 124       ; u32 index segments, 0 without an index
PD_NEXT      = PNGD_PRIV + 128
PD_TOTFILT   = PNGD_PRIV + 136
PD_IDX       = PNGD_PRIV + 144       ; index chunk data
PD_IDXLEN    = PNGD_PRIV + 152       ; u32
PD_SEGROWS   = PNGD_PRIV + 156       ; u32 rows per segment
PD_ADLER     = PNGD_PRIV + 160       ; u32 Adler-32 from the stream trailer
PD_STRIDE    = PNGD_PRIV + 164       ; u32 destination bytes per row
PD_PASSARR   = PNGD_PRIV + 168       ; 7 pass records
PD_PRIV_END  = PD_PASSARR + 7 * PS_SIZE
assert PD_PRIV_END <= PNGD_SIZE

PS_X0        = 0
PS_Y0        = 4
PS_DX        = 8
PS_DY        = 12
PS_PW        = 16
PS_PH        = 20
PS_RB        = 24
PS_OFF       = 32
PS_SIZE      = 40

PI_DEPTH     = PD_DEPTH
PI_CT        = PD_CT
PI_BITS      = PD_BITS
PI_BPP       = PD_BPP
PI_PLTE      = PD_PLTE
PI_PLTEN     = PD_PLTEN
PI_TRNS      = PD_TRNSPTR
PI_TRNSLEN   = PD_TRNSLEN
PI_TGRAY     = PD_TGRAY
PI_TR        = PD_TR
PI_TG        = PD_TG
PI_TB        = PD_TB
PI_HAVE      = PD_HAVETRNS

; png_idat_next(rdi=DEFLATE_SPANS*) -> eax 0/1: the IDAT iterator.  DSPAN_END
; is the end of the current chunk's data; the CRC follows, then the next
; chunk.  The parse loop already checked every chunk's bounds, CRC and that
; the IDAT chunks are consecutive, so the run ends at the first non-IDAT.
png_idat_next:
    mov rax, [rdi+DSPAN_END]
    add rax, 4
    cmp dword [rax+4], PNG_T_IDAT
    jne .end
    mov ecx, [rax]
    bswap ecx
    add rax, 8
    mov [rdi+DSPAN_PTR], rax
    add rax, rcx
    mov [rdi+DSPAN_END], rax
    xor eax, eax
    ret
.end:
    mov eax, 1
    ret

; Segment iterator: DEFLATE_SPANS over zlib stream bytes [start, end) of
; the IDAT run, crossing IDAT chunks.
SI_CHUNK     = DSPAN_SIZE            ; current IDAT chunk (its length field)
SI_LEFT      = DSPAN_SIZE + 8        ; bytes after the current span
SI_SIZE      = DSPAN_SIZE + 16

; png_seg_iter(rdi=iterator, rsi=PNGD, rdx=start, rcx=end): positions the
; iterator; start < end <= PD_STREAMLEN.
png_seg_iter:
    mov r8, [rsi+PD_IDAT]
    sub rcx, rdx                    ; bytes wanted
.find:
    mov eax, [r8]
    bswap eax
    cmp rdx, rax
    jb .found
    sub rdx, rax
    lea r8, [r8+rax+12]
    jmp .find
.found:
    mov [rdi+SI_CHUNK], r8
    sub rax, rdx                    ; bytes left in this chunk
    lea r9, [r8+8+rdx]
    mov [rdi+DSPAN_PTR], r9
    cmp rax, rcx
    cmova rax, rcx
    add r9, rax
    mov [rdi+DSPAN_END], r9
    sub rcx, rax
    mov [rdi+SI_LEFT], rcx
    lea rax, [png_seg_next]
    mov [rdi+DSPAN_NEXT], rax
    ret

png_seg_next:
    mov rcx, [rdi+SI_LEFT]
    test rcx, rcx
    jz .end
    mov r8, [rdi+SI_CHUNK]
    mov eax, [r8]
    bswap eax
    lea r8, [r8+rax+12]             ; next IDAT chunk
    mov [rdi+SI_CHUNK], r8
    mov eax, [r8]
    bswap eax
    cmp rax, rcx
    cmova rax, rcx
    sub rcx, rax
    mov [rdi+SI_LEFT], rcx
    lea r9, [r8+8]
    mov [rdi+DSPAN_PTR], r9
    add r9, rax
    mov [rdi+DSPAN_END], r9
    xor eax, eax
    ret
.end:
    mov eax, 1
    ret

; png_stream_read(rdi=PNGD, rsi=start, rdx=bytes, rcx=dst) -> eax 0: copies
; zlib stream bytes [start, start+bytes) of the IDAT run.
png_stream_read:
    push rbx
    push r12
    sub rsp, SI_SIZE
    mov rbx, rcx
    mov r12, rdx
    lea rcx, [rsi+rdx]
    mov rdx, rsi
    mov rsi, rdi
    mov rdi, rsp
    call png_seg_iter
    mov rdi, rsp
    mov rsi, rbx
    mov rdx, r12
    call deflate_span_read
    add rsp, SI_SIZE
    pop r12
    pop rbx
    ret

; --------------------------------------------------------------------------
; png_row_to_rgba(row, dst_first_pixel, pw, dx, info) -> eax status
; Writes pw RGBA8888 pixels, advancing the destination by dx*4 bytes/pixel.
; --------------------------------------------------------------------------
png_row_to_rgba:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi                    ; unfiltered source row
    mov rbp, rsi                    ; destination
    mov r12d, edx                   ; pixels in this pass row
    mov r13d, ecx
    shl r13, 2                      ; output byte step
    mov r14, r8                     ; info block
    xor r15d, r15d
.pixel:
    cmp r15, r12
    jae .ok
    mov eax, [r14+PI_CT]
    cmp eax, PNG_CT_GRAY
    je .gray
    cmp eax, PNG_CT_RGB
    je .rgb
    cmp eax, PNG_CT_PALETTE
    je .palette
    cmp eax, PNG_CT_GRAYA
    je .graya
    cmp eax, PNG_CT_RGBA
    je .rgba
    jmp .bad

; ---- grey ----
.gray:
    mov ecx, [r14+PI_DEPTH]
    cmp ecx, 8
    jb .gray_low
    je .gray8
    lea rcx, [r15+r15]
    movzx edx, word [rbx+rcx]
    rol dx, 8
    movzx edx, dx                   ; 16-bit sample
    mov eax, edx
    shr eax, 8
    jmp .gray_alpha
.gray8:
    movzx edx, byte [rbx+r15]
    mov eax, edx
    jmp .gray_alpha
.gray_low:
    mov eax, r15d
    imul eax, [r14+PI_DEPTH]
    mov ecx, eax
    shr ecx, 3
    movzx edx, byte [rbx+rcx]
    mov ecx, r15d
    imul ecx, [r14+PI_DEPTH]
    and ecx, 7
    mov r8d, 8
    sub r8d, [r14+PI_DEPTH]
    sub r8d, ecx
    mov ecx, r8d
    shr edx, cl
    mov r8d, 1
    mov ecx, [r14+PI_DEPTH]
    shl r8d, cl
    dec r8d
    and edx, r8d                    ; raw sample
    lea rax, [gray_scale]
    mov ecx, [r14+PI_DEPTH]
    movzx eax, byte [rax+rcx]
    imul eax, edx                   ; scaled to 0..255
.gray_alpha:
    mov ecx, 255
    cmp dword [r14+PI_HAVE], 0
    je .gray_store
    cmp edx, [r14+PI_TGRAY]
    jne .gray_store
    xor ecx, ecx
.gray_store:
    mov [rbp], al
    mov [rbp+1], al
    mov [rbp+2], al
    mov [rbp+3], cl
    add rbp, r13
    inc r15
    jmp .pixel

; ---- palette ----
.palette:
    mov ecx, [r14+PI_DEPTH]
    cmp ecx, 8
    jb .palette_low
    movzx edx, byte [rbx+r15]
    jmp .palette_lookup
.palette_low:
    mov eax, r15d
    imul eax, [r14+PI_DEPTH]
    mov ecx, eax
    shr ecx, 3
    movzx edx, byte [rbx+rcx]
    mov ecx, r15d
    imul ecx, [r14+PI_DEPTH]
    and ecx, 7
    mov r8d, 8
    sub r8d, [r14+PI_DEPTH]
    sub r8d, ecx
    mov ecx, r8d
    shr edx, cl
    mov r8d, 1
    mov ecx, [r14+PI_DEPTH]
    shl r8d, cl
    dec r8d
    and edx, r8d
.palette_lookup:
    cmp edx, [r14+PI_PLTEN]
    jae .bad
    mov ecx, edx
    lea rcx, [rcx+rcx*2]
    mov r8, [r14+PI_PLTE]
    movzx r9d, byte [r8+rcx]
    movzx r10d, byte [r8+rcx+1]
    movzx r11d, byte [r8+rcx+2]
    mov ecx, 255
    mov r8, [r14+PI_TRNS]
    test r8, r8
    jz .palette_store
    cmp edx, [r14+PI_TRNSLEN]
    jae .palette_store
    movzx ecx, byte [r8+rdx]
.palette_store:
    mov [rbp], r9b
    mov [rbp+1], r10b
    mov [rbp+2], r11b
    mov [rbp+3], cl
    add rbp, r13
    inc r15
    jmp .pixel

; ---- truecolour ----
.rgb:
    cmp dword [r14+PI_DEPTH], 8
    jne .rgb16
    lea rcx, [r15+r15*2]
    movzx r8d, byte [rbx+rcx]
    movzx r9d, byte [rbx+rcx+1]
    movzx r10d, byte [rbx+rcx+2]
    mov ecx, 255
    cmp dword [r14+PI_HAVE], 0
    je .rgb_store
    cmp r8d, [r14+PI_TR]
    jne .rgb_store
    cmp r9d, [r14+PI_TG]
    jne .rgb_store
    cmp r10d, [r14+PI_TB]
    jne .rgb_store
    xor ecx, ecx
.rgb_store:
    mov [rbp], r8b
    mov [rbp+1], r9b
    mov [rbp+2], r10b
    mov [rbp+3], cl
    add rbp, r13
    inc r15
    jmp .pixel
.rgb16:
    lea rcx, [r15+r15*2]
    shl rcx, 1
    movzx r8d, word [rbx+rcx]
    rol r8w, 8
    movzx r8d, r8w
    movzx r9d, word [rbx+rcx+2]
    rol r9w, 8
    movzx r9d, r9w
    movzx r10d, word [rbx+rcx+4]
    rol r10w, 8
    movzx r10d, r10w
    mov ecx, 255
    cmp dword [r14+PI_HAVE], 0
    je .rgb16_shift
    cmp r8d, [r14+PI_TR]
    jne .rgb16_shift
    cmp r9d, [r14+PI_TG]
    jne .rgb16_shift
    cmp r10d, [r14+PI_TB]
    jne .rgb16_shift
    xor ecx, ecx
.rgb16_shift:
    shr r8d, 8
    shr r9d, 8
    shr r10d, 8
    mov [rbp], r8b
    mov [rbp+1], r9b
    mov [rbp+2], r10b
    mov [rbp+3], cl
    add rbp, r13
    inc r15
    jmp .pixel

; ---- grey+alpha ----
.graya:
    cmp dword [r14+PI_DEPTH], 8
    jne .graya16
    lea rcx, [r15+r15]
    movzx eax, byte [rbx+rcx]
    movzx ecx, byte [rbx+rcx+1]
    mov [rbp], al
    mov [rbp+1], al
    mov [rbp+2], al
    mov [rbp+3], cl
    add rbp, r13
    inc r15
    jmp .pixel
.graya16:
    lea rcx, [r15+r15]
    shl rcx, 1
    movzx eax, word [rbx+rcx]
    rol ax, 8
    movzx eax, ax
    movzx ecx, word [rbx+rcx+2]
    rol cx, 8
    movzx ecx, cx
    shr eax, 8
    shr ecx, 8
    mov [rbp], al
    mov [rbp+1], al
    mov [rbp+2], al
    mov [rbp+3], cl
    add rbp, r13
    inc r15
    jmp .pixel

; ---- truecolour+alpha ----
.rgba:
    cmp dword [r14+PI_DEPTH], 8
    jne .rgba16
    mov rcx, r15
    shl rcx, 2
    movzx r8d, byte [rbx+rcx]
    movzx r9d, byte [rbx+rcx+1]
    movzx r10d, byte [rbx+rcx+2]
    movzx r11d, byte [rbx+rcx+3]
    mov [rbp], r8b
    mov [rbp+1], r9b
    mov [rbp+2], r10b
    mov [rbp+3], r11b
    add rbp, r13
    inc r15
    jmp .pixel
.rgba16:
    mov rcx, r15
    shl rcx, 3
    movzx r8d, word [rbx+rcx]
    rol r8w, 8
    movzx r8d, r8w
    movzx r9d, word [rbx+rcx+2]
    rol r9w, 8
    movzx r9d, r9w
    movzx r10d, word [rbx+rcx+4]
    rol r10w, 8
    movzx r10d, r10w
    movzx r11d, word [rbx+rcx+6]
    rol r11w, 8
    movzx r11d, r11w
    shr r8d, 8
    shr r9d, 8
    shr r10d, 8
    shr r11d, 8
    mov [rbp], r8b
    mov [rbp+1], r9b
    mov [rbp+2], r10b
    mov [rbp+3], r11b
    add rbp, r13
    inc r15
    jmp .pixel

.ok:
    xor eax, eax
    jmp .exit
.bad:
    mov eax, CODEC_EFORMAT
.exit:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; --------------------------------------------------------------------------
; png_decode_plan(rdi=PNGD, esi=parts) -> eax status
; Parses and validates every chunk (and the index, when present) and fills
; the PNG_INFO record before the destination check.  Without an index the
; decode is one part; with one, segments split over min(parts, segments)
; parts.  Part work is DEFLATE_DECODE_WORKSPACE; the shared work holds the
; filtered scanlines and one Adler-32 per segment.
; --------------------------------------------------------------------------
png_decode_plan:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbp, rdi
    mov [rbp+PD_REQPARTS], esi
    mov rdi, [rbp+PD_SRC]
    mov rsi, [rbp+PNGD_LEN]
    lea rax, [rdi+rsi]
    cmp rax, rdi
    jb .arg_bad
    mov [rbp+PD_SRCEND], rax
    cmp qword [rbp+PD_INFO], 0
    je .arg_bad
    test rdi, rdi
    jz .arg_bad
    cmp rsi, 8
    jb .err_trunc
    mov rax, [rdi]
    mov rcx, PNG_SIG_LO
    cmp rax, rcx
    jne .err_format

    mov dword [rbp+PD_FLAGS], 0
    mov qword [rbp+PD_IDAT], 0
    mov qword [rbp+PD_PLTE], 0
    mov dword [rbp+PD_PLTEN], 0
    mov qword [rbp+PD_TRNSPTR], 0
    mov dword [rbp+PD_TRNSLEN], 0
    mov dword [rbp+PD_HAVETRNS], 0
    mov qword [rbp+PD_STREAMLEN], 0
    mov qword [rbp+PD_IDX], 0
    mov dword [rbp+PD_NSEG], 0
    mov rbx, [rbp+PD_SRC]
    add rbx, 8
    mov r12, [rbp+PD_SRCEND]

.chunk_loop:
    mov rax, r12
    sub rax, rbx
    cmp rax, 8
    jb .err_trunc
    mov eax, [rbx]
    bswap eax
    mov [rbp+PD_LEN], eax
    cmp eax, 0x7FFFFFFF
    ja .err_format
    lea rdx, [rbx+8]
    mov ecx, eax
    add rdx, rcx
    jc .err_format
    add rdx, 4
    jc .err_format
    cmp rdx, r12
    ja .err_trunc
    mov [rbp+PD_NEXT], rdx
    mov eax, [rbx+4]
    mov [rbp+PD_TYPE], eax

    ; chunk CRC covers type + data
    lea rdi, [rbx+4]
    mov esi, [rbp+PD_LEN]
    add esi, 4
    call crc32_ieee
    mov ecx, [rbp+PD_LEN]
    mov edx, [rbx+rcx+8]
    bswap edx
    cmp eax, edx
    jne .err_crc

    mov eax, [rbp+PD_TYPE]
    cmp eax, PNG_T_IHDR
    je .ihdr
    cmp eax, PNG_T_PLTE
    je .plte
    cmp eax, PNG_T_tRNS
    je .trns
    cmp eax, PNG_T_IDAT
    je .idat
    cmp eax, PNG_T_IEND
    je .iend
    cmp eax, PNG_T_IDX
    je .index
    ; unknown chunk: critical chunks are not allowed
    test byte [rbx+4], 0x20
    jz .err_format
    jmp .next_chunk

.ihdr:
    test dword [rbp+PD_FLAGS], 1
    jnz .err_format
    mov rax, [rbp+PD_SRC]
    add rax, 8
    cmp rbx, rax
    jne .err_format
    cmp dword [rbp+PD_LEN], 13
    jne .err_format
    lea rsi, [rbx+8]
    mov eax, [rsi]
    bswap eax
    test eax, eax
    jz .err_format
    cmp eax, 0x7FFFFFFF
    ja .err_format
    mov [rbp+PD_WIDTH], eax
    mov eax, [rsi+4]
    bswap eax
    test eax, eax
    jz .err_format
    cmp eax, 0x7FFFFFFF
    ja .err_format
    mov [rbp+PD_HEIGHT], eax
    movzx eax, byte [rsi+8]
    mov [rbp+PD_DEPTH], eax
    movzx ecx, byte [rsi+9]
    mov [rbp+PD_CT], ecx
    cmp byte [rsi+10], 0
    jne .err_format
    cmp byte [rsi+11], 0
    jne .err_format
    movzx edx, byte [rsi+12]
    cmp edx, 1
    ja .err_format
    mov [rbp+PD_INTER], edx
    ; valid colour type / depth pairs
    cmp ecx, PNG_CT_GRAY
    je .ihdr_gray
    cmp ecx, PNG_CT_RGB
    je .ihdr_rgb
    cmp ecx, PNG_CT_PALETTE
    je .ihdr_pal
    cmp ecx, PNG_CT_GRAYA
    je .ihdr_8_16
    cmp ecx, PNG_CT_RGBA
    je .ihdr_8_16
    jmp .err_format
.ihdr_gray:
    cmp eax, 1
    je .ihdr_ok
    cmp eax, 2
    je .ihdr_ok
    cmp eax, 4
    je .ihdr_ok
    cmp eax, 8
    je .ihdr_ok
    cmp eax, 16
    jne .err_format
    jmp .ihdr_ok
.ihdr_rgb:
    cmp eax, 8
    je .ihdr_ok
    cmp eax, 16
    jne .err_format
    jmp .ihdr_ok
.ihdr_pal:
    cmp eax, 1
    je .ihdr_ok
    cmp eax, 2
    je .ihdr_ok
    cmp eax, 4
    je .ihdr_ok
    cmp eax, 8
    jne .err_format
    jmp .ihdr_ok
.ihdr_8_16:
    cmp eax, 8
    je .ihdr_ok
    cmp eax, 16
    jne .err_format
.ihdr_ok:
    or dword [rbp+PD_FLAGS], 1
    jmp .next_chunk

.plte:
    test dword [rbp+PD_FLAGS], 1
    jz .err_format
    test dword [rbp+PD_FLAGS], 8
    jnz .err_format
    test dword [rbp+PD_FLAGS], 2
    jnz .err_format
    mov eax, [rbp+PD_CT]
    cmp eax, PNG_CT_GRAY
    je .err_format
    cmp eax, PNG_CT_GRAYA
    je .err_format
    mov eax, [rbp+PD_LEN]
    test eax, eax
    jz .err_format
    cmp eax, 768
    ja .err_format
    mov ecx, 3
    xor edx, edx
    div ecx
    test edx, edx
    jnz .err_format
    lea rdx, [rbx+8]
    mov [rbp+PD_PLTE], rdx
    mov [rbp+PD_PLTEN], eax
    or dword [rbp+PD_FLAGS], 2
    jmp .next_chunk

.trns:
    test dword [rbp+PD_FLAGS], 1
    jz .err_format
    test dword [rbp+PD_FLAGS], 8
    jnz .err_format
    test dword [rbp+PD_FLAGS], 4
    jnz .err_format
    mov eax, [rbp+PD_CT]
    lea rsi, [rbx+8]
    cmp eax, PNG_CT_GRAY
    je .trns_gray
    cmp eax, PNG_CT_RGB
    je .trns_rgb
    cmp eax, PNG_CT_PALETTE
    je .trns_pal
    jmp .err_format
.trns_gray:
    cmp dword [rbp+PD_LEN], 2
    jne .err_format
    movzx eax, byte [rsi]
    shl eax, 8
    movzx ecx, byte [rsi+1]
    or eax, ecx
    mov [rbp+PD_TGRAY], eax
    jmp .trns_ok
.trns_rgb:
    cmp dword [rbp+PD_LEN], 6
    jne .err_format
    movzx eax, byte [rsi]
    shl eax, 8
    movzx ecx, byte [rsi+1]
    or eax, ecx
    mov [rbp+PD_TR], eax
    movzx eax, byte [rsi+2]
    shl eax, 8
    movzx ecx, byte [rsi+3]
    or eax, ecx
    mov [rbp+PD_TG], eax
    movzx eax, byte [rsi+4]
    shl eax, 8
    movzx ecx, byte [rsi+5]
    or eax, ecx
    mov [rbp+PD_TB], eax
    jmp .trns_ok
.trns_pal:
    test dword [rbp+PD_FLAGS], 2
    jz .err_format
    mov eax, [rbp+PD_LEN]
    test eax, eax
    jz .err_format
    cmp eax, [rbp+PD_PLTEN]
    ja .err_format
    mov [rbp+PD_TRNSPTR], rsi
    mov [rbp+PD_TRNSLEN], eax
.trns_ok:
    mov dword [rbp+PD_HAVETRNS], 1
    or dword [rbp+PD_FLAGS], 4
    jmp .next_chunk

.idat:
    test dword [rbp+PD_FLAGS], 1
    jz .err_format
    cmp dword [rbp+PD_CT], PNG_CT_PALETTE
    jne .idat_order_ok
    test dword [rbp+PD_FLAGS], 2
    jz .err_format
.idat_order_ok:
    test dword [rbp+PD_FLAGS], 16
    jnz .err_format
    mov eax, [rbp+PD_LEN]
    add [rbp+PD_STREAMLEN], rax
    ; The chunk run is inflated in place after parsing (png_idat_next walks
    ; it); only the first chunk is recorded.
    test dword [rbp+PD_FLAGS], 8
    jnz .next_chunk
    mov [rbp+PD_IDAT], rbx
    or dword [rbp+PD_FLAGS], 8
    jmp .next_chunk

.index:
    ; the segment index: after IHDR, before IDAT, once, non-interlaced
    test dword [rbp+PD_FLAGS], 1
    jz .err_format
    test dword [rbp+PD_FLAGS], 8 + 64
    jnz .err_format
    cmp dword [rbp+PD_INTER], 0
    jne .err_format
    lea rax, [rbx+8]
    mov [rbp+PD_IDX], rax
    mov eax, [rbp+PD_LEN]
    mov [rbp+PD_IDXLEN], eax
    or dword [rbp+PD_FLAGS], 64
    jmp .next_chunk

.iend:
    cmp dword [rbp+PD_LEN], 0
    jne .err_format
    test dword [rbp+PD_FLAGS], 8
    jz .err_format
    mov rax, [rbp+PD_NEXT]
    cmp rax, [rbp+PD_SRCEND]
    jne .err_format
    or dword [rbp+PD_FLAGS], 32
    jmp .next_chunk

.next_chunk:
    test dword [rbp+PD_FLAGS], 8
    jz .advance_chunk
    mov eax, [rbp+PD_TYPE]
    cmp eax, PNG_T_IDAT
    je .advance_chunk
    or dword [rbp+PD_FLAGS], 16
.advance_chunk:
    mov rbx, [rbp+PD_NEXT]
    test dword [rbp+PD_FLAGS], 32
    jnz .parse_done
    jmp .chunk_loop

.parse_done:
    test dword [rbp+PD_FLAGS], 32
    jz .err_trunc
    test dword [rbp+PD_FLAGS], 1
    jz .err_format
    test dword [rbp+PD_FLAGS], 8
    jz .err_format
    cmp dword [rbp+PD_CT], PNG_CT_PALETTE
    jne .palette_ok
    test dword [rbp+PD_FLAGS], 2
    jz .err_format
.palette_ok:

    ; bits per pixel and filter bytes per pixel
    mov eax, [rbp+PD_DEPTH]
    mov ecx, [rbp+PD_CT]
    cmp ecx, PNG_CT_GRAY
    je .bits_done
    cmp ecx, PNG_CT_RGB
    je .bits_rgb
    cmp ecx, PNG_CT_PALETTE
    je .bits_done
    cmp ecx, PNG_CT_GRAYA
    je .bits_ga
    shl eax, 2                      ; RGBA
    jmp .bits_done
.bits_rgb:
    lea eax, [rax+rax*2]
    jmp .bits_done
.bits_ga:
    shl eax, 1
.bits_done:
    mov [rbp+PD_BITS], eax
    add eax, 7
    shr eax, 3
    mov [rbp+PD_BPP], eax

    ; destination surface geometry
    mov eax, [rbp+PD_WIDTH]
    shl rax, 2                      ; stride
    mov rdx, 0xFFFFFFFF
    cmp rax, rdx
    ja .err_budget
    mov rbx, rax                    ; keep stride
    mov ecx, [rbp+PD_HEIGHT]
    mul rcx                         ; rdx:rax = stride * height
    test rdx, rdx
    jnz .err_budget
    ; The geometry and the work requirement are reported before any budget
    ; check, so a caller can size dst and work from a query call.
    mov rdx, [rbp+PD_INFO]
    mov ecx, [rbp+PD_WIDTH]
    mov [rdx+PNGI_WIDTH], ecx
    mov ecx, [rbp+PD_HEIGHT]
    mov [rdx+PNGI_HEIGHT], ecx
    mov [rdx+PNGI_STRIDE], ebx
    mov dword [rdx+PNGI_FORMAT], 1

    ; build one pass record (non-interlaced) or seven (Adam7)
    cmp dword [rbp+PD_INTER], 0
    jne .build_adam7
    lea r13, [rbp+PD_PASSARR]
    mov eax, [rbp+PD_WIDTH]
    mov [r13+PS_PW], eax
    mov eax, [rbp+PD_HEIGHT]
    mov [r13+PS_PH], eax
    mov dword [r13+PS_X0], 0
    mov dword [r13+PS_Y0], 0
    mov dword [r13+PS_DX], 1
    mov dword [r13+PS_DY], 1
    mov eax, [rbp+PD_WIDTH]
    mov ecx, [rbp+PD_BITS]
    imul rax, rcx
    add rax, 7
    shr rax, 3
    mov [r13+PS_RB], rax
    mov qword [r13+PS_OFF], 0
    mov dword [rbp+PD_NPASS], 1
    lea rcx, [rax+1]
    mov eax, [rbp+PD_HEIGHT]
    mul rcx
    test rdx, rdx
    jnz .err_budget
    mov [rbp+PD_TOTFILT], rax
    jmp .filters_ready

.build_adam7:
    xor r12d, r12d                  ; pass index
    xor r14, r14                    ; running filtered offset
.pass_build:
    cmp r12, 7
    jae .adam7_done
    mov rax, r12
    imul rax, PS_SIZE
    lea r13, [rbp+PD_PASSARR+rax]
    lea rdx, [adam_x0]
    movzx eax, byte [rdx+r12]
    mov [r13+PS_X0], eax
    lea rdx, [adam_y0]
    movzx eax, byte [rdx+r12]
    mov [r13+PS_Y0], eax
    lea rdx, [adam_dx]
    movzx eax, byte [rdx+r12]
    mov [r13+PS_DX], eax
    lea rdx, [adam_dy]
    movzx eax, byte [rdx+r12]
    mov [r13+PS_DY], eax
    ; pass width
    mov eax, [rbp+PD_WIDTH]
    mov ecx, [r13+PS_X0]
    cmp eax, ecx
    jbe .adam_pw_zero
    sub eax, ecx
    mov ecx, [r13+PS_DX]
    add eax, ecx
    dec eax
    xor edx, edx
    div ecx
    jmp .adam_pw_set
.adam_pw_zero:
    xor eax, eax
.adam_pw_set:
    mov [r13+PS_PW], eax
    ; pass height
    mov eax, [rbp+PD_HEIGHT]
    mov ecx, [r13+PS_Y0]
    cmp eax, ecx
    jbe .adam_ph_zero
    sub eax, ecx
    mov ecx, [r13+PS_DY]
    add eax, ecx
    dec eax
    xor edx, edx
    div ecx
    jmp .adam_ph_set
.adam_ph_zero:
    xor eax, eax
.adam_ph_set:
    mov [r13+PS_PH], eax
    mov [r13+PS_OFF], r14
    test eax, eax
    jz .adam_skip
    cmp dword [r13+PS_PW], 0
    je .adam_skip
    mov eax, [r13+PS_PW]
    mov ecx, [rbp+PD_BITS]
    imul rax, rcx
    add rax, 7
    shr rax, 3
    mov [r13+PS_RB], rax
    lea rcx, [rax+1]
    mov eax, [r13+PS_PH]
    mul rcx
    test rdx, rdx
    jnz .err_budget
    add r14, rax
    jc .err_budget
    jmp .adam_next
.adam_skip:
    mov qword [r13+PS_RB], 0
.adam_next:
    inc r12
    jmp .pass_build
.adam7_done:
    mov dword [rbp+PD_NPASS], 7
    mov [rbp+PD_TOTFILT], r14

.filters_ready:
    mov [rbp+PD_STRIDE], ebx
    cmp qword [rbp+PD_IDX], 0
    je .index_done
    call png_index_check
    test eax, eax
    jnz .exit
.index_done:
    ; shared work: filtered scanlines, then one u32 per segment
    mov rax, [rbp+PD_TOTFILT]
    add rax, 7
    jc .err_budget
    and rax, -8
    mov ecx, [rbp+PD_NSEG]
    lea rax, [rax+rcx*4]
    mov [rbp+PT_SHARED_WORK], rax
    mov qword [rbp+PT_PART_WORK], DEFLATE_DECODE_WORKSPACE
    mov dword [rbp+PT_PHASE], 0
    mov eax, [rbp+PD_REQPARTS]
    test eax, eax
    jz .arg_bad
    test ecx, ecx
    jnz .parts_set
    mov ecx, 1                      ; no index: one serial part
.parts_set:
    cmp eax, ecx
    cmova eax, ecx
    mov [rbp+PT_PARTS], eax
    ; PNGI_WORK: the serial layout, decoder workspace then the shared work
    mov rdx, [rbp+PD_INFO]
    mov rax, [rbp+PT_SHARED_WORK]
    add rax, DEFLATE_DECODE_WORKSPACE
    jc .err_budget
    mov [rdx+PNGI_WORK], rax
    mov eax, ebx
    mov ecx, [rbp+PD_HEIGHT]
    imul rax, rcx                   ; stride * height < 2^63
    cmp rax, [rbp+PD_DSTCAP]
    ja .err_budget
    cmp qword [rbp+PD_DST], 0
    je .err_budget
    xor eax, eax
    jmp .exit
.arg_bad:
    mov eax, CODEC_EINVAL
    jmp .exit
.err_trunc:
    mov eax, CODEC_ETRUNC
    jmp .exit
.err_format:
    mov eax, CODEC_EFORMAT
    jmp .exit
.err_crc:
    mov eax, CODEC_ECRC
    jmp .exit
.err_budget:
    mov eax, CODEC_EBUDGET
.exit:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; png_index_check(rbp=PNGD) -> eax 0 | CODEC_EFORMAT.  The segment index
; (PNG_T_IDX, codec_png.inc) must describe segments a serial decode would
; read alike: u32 count S and rows per segment R (S = ceil(height / R)),
; then S strictly increasing zlib-stream offsets starting at 2 (just after
; the zlib header) and ending before the Adler-32 trailer.  Each segment's
; own checks follow in png_decode_part.  Also validates the zlib header and
; records the trailer for png_decode_merge.
png_index_check:
    push rbx
    push r12
    sub rsp, 8
    mov ecx, [rbp+PD_IDXLEN]
    cmp ecx, 12
    jb .bad
    sub ecx, 8
    test ecx, 3
    jnz .bad
    shr ecx, 2                      ; offsets present
    mov rbx, [rbp+PD_IDX]
    mov eax, [rbx]
    bswap eax
    cmp eax, ecx
    jne .bad
    mov r12d, eax                   ; S
    mov eax, [rbx+4]
    bswap eax
    test eax, eax
    jz .bad
    mov [rbp+PD_SEGROWS], eax
    ; S == ceil(height / R)
    mov ecx, eax
    mov eax, [rbp+PD_HEIGHT]
    lea rax, [rax+rcx-1]
    xor edx, edx
    div rcx
    cmp rax, r12
    jne .bad
    mov [rbp+PD_NSEG], r12d
    mov rax, [rbp+PD_STREAMLEN]
    cmp rax, 6
    jb .bad
    sub rax, 4                      ; the trailer starts here
    mov r8, rax
    mov eax, [rbx+8]
    bswap eax
    cmp eax, 2
    jne .bad
    xor ecx, ecx
.offsets:
    inc ecx
    cmp ecx, r12d
    jae .last
    mov edx, [rbx+8+rcx*4]
    bswap edx
    cmp edx, eax
    jbe .bad
    mov eax, edx
    jmp .offsets
.last:
    cmp rax, r8
    jae .bad
    ; zlib header (RFC 1950): CM 8, CINFO <= 7, FCHECK, no preset dictionary
    mov rdi, rbp
    xor esi, esi
    mov edx, 2
    lea rcx, [rsp]
    call png_stream_read
    test eax, eax
    jnz .bad
    movzx eax, byte [rsp]
    movzx edx, byte [rsp+1]
    mov ecx, eax
    and ecx, 0x0F
    cmp ecx, 8
    jne .bad
    cmp eax, 0x7F
    ja .bad
    test edx, 0x20
    jnz .bad
    shl eax, 8
    or eax, edx
    xor edx, edx
    mov ecx, 31
    div ecx
    test edx, edx
    jnz .bad
    mov rdi, rbp
    mov rsi, [rbp+PD_STREAMLEN]
    sub rsi, 4
    mov edx, 4
    lea rcx, [rsp]
    call png_stream_read
    test eax, eax
    jnz .bad
    mov eax, [rsp]
    bswap eax
    mov [rbp+PD_ADLER], eax
    xor eax, eax
    jmp .out
.bad:
    mov eax, CODEC_EFORMAT
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; --------------------------------------------------------------------------
; png_decode_part(rdi=PNGD, esi=part, rdx=work) -> eax status
; Without an index: inflates the whole zlib stream (header and Adler-32
; checked by the container) and unfilters and converts every pass.  With
; one: inflates, checks, unfilters and converts the part's segments.
; --------------------------------------------------------------------------
PP_WORK   = 0
PP_SEG    = 8
PP_SEGEND = 12
PP_OUTLEN = 16
PP_Y      = 24
PP_YEND   = 28
PP_FILT   = 32                      ; segment's filtered bytes
PP_SEGLEN = 40
PP_SPANS  = 48                      ; SI_SIZE iterator
PP_LOCAL  = PP_SPANS + SI_SIZE

png_decode_part:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, PP_LOCAL
    mov rbp, rdi
    mov [rsp+PP_WORK], rdx
    cmp dword [rbp+PD_NSEG], 0
    jne .segments

    ; zlib stream read straight from the IDAT chunk data (no concatenation)
    mov rax, [rbp+PD_IDAT]
    mov ecx, [rax]
    bswap ecx
    add rax, 8
    mov [rsp+PP_SPANS+DSPAN_PTR], rax
    add rax, rcx
    mov [rsp+PP_SPANS+DSPAN_END], rax
    lea rax, [png_idat_next]
    mov [rsp+PP_SPANS+DSPAN_NEXT], rax
    lea rdi, [rsp+PP_SPANS]
    mov rsi, [rbp+PT_SHARED]
    mov rdx, [rbp+PD_TOTFILT]
    lea rcx, [rsp+PP_OUTLEN]
    mov r8, [rsp+PP_WORK]
    call zlib_decompress_spans
    cmp eax, WEB_ECRC
    je .err_crc
    test eax, eax
    jnz .err_format
    mov rax, [rsp+PP_OUTLEN]
    cmp rax, [rbp+PD_TOTFILT]
    jne .err_format

    ; unfilter and convert every pass
    xor r12d, r12d
.decode_pass:
    cmp r12d, [rbp+PD_NPASS]
    jae .success
    mov rax, r12
    imul rax, PS_SIZE
    lea r13, [rbp+PD_PASSARR+rax]
    cmp dword [r13+PS_PW], 0
    je .decode_next_pass
    cmp dword [r13+PS_PH], 0
    je .decode_next_pass
    mov r14, [rbp+PT_SHARED]
    add r14, [r13+PS_OFF]
    xor r15d, r15d
.decode_row:
    cmp r15d, [r13+PS_PH]
    jae .decode_next_pass
    movzx eax, byte [r14]
    cmp eax, 4
    ja .err_format
    lea rdi, [r14+1]
    xor esi, esi
    test r15d, r15d
    jz .first_row
    mov rsi, r14
    sub rsi, [r13+PS_RB]
.first_row:
    mov rdx, [r13+PS_RB]
    mov ecx, eax
    mov r8d, [rbp+PD_BPP]
    call png_unfilter_row
    test eax, eax
    jnz .err_format
    ; destination row and column
    mov eax, [r13+PS_Y0]
    mov ecx, r15d
    imul ecx, [r13+PS_DY]
    add eax, ecx
    mov ecx, [rbp+PD_STRIDE]
    imul rax, rcx
    mov rdx, [rbp+PD_DST]
    add rdx, rax
    mov eax, [r13+PS_X0]
    shl rax, 2
    add rdx, rax
    lea rdi, [r14+1]
    mov rsi, rdx
    mov edx, [r13+PS_PW]
    mov ecx, [r13+PS_DX]
    mov r8, rbp
    call png_row_to_rgba
    test eax, eax
    jnz .err_format
    mov rax, [r13+PS_RB]
    lea r14, [r14+rax+1]
    inc r15d
    jmp .decode_row
.decode_next_pass:
    inc r12
    jmp .decode_pass

.segments:
    ; segments [part*S/P, (part+1)*S/P)
    mov ecx, [rbp+PT_PARTS]
    mov r8d, [rbp+PD_NSEG]
    mov eax, esi
    mul r8d
    div ecx
    mov [rsp+PP_SEG], eax
    lea eax, [esi+1]
    mul r8d
    div ecx
    mov [rsp+PP_SEGEND], eax
.segment:
    mov eax, [rsp+PP_SEG]
    cmp eax, [rsp+PP_SEGEND]
    jae .success
    ; rows [s*R, min(height, (s+1)*R)) and their filtered bytes
    mov ecx, [rbp+PD_SEGROWS]
    imul rax, rcx
    mov [rsp+PP_Y], eax
    add rax, rcx
    mov ecx, [rbp+PD_HEIGHT]
    cmp rax, rcx
    cmova rax, rcx
    mov [rsp+PP_YEND], eax
    mov r12, [rbp+PD_PASSARR+PS_RB]
    inc r12                         ; filtered bytes per row
    mov eax, [rsp+PP_Y]
    imul rax, r12
    add rax, [rbp+PT_SHARED]
    mov [rsp+PP_FILT], rax
    mov eax, [rsp+PP_YEND]
    sub eax, [rsp+PP_Y]
    imul rax, r12
    mov [rsp+PP_SEGLEN], rax
    ; zlib stream bytes of the segment
    mov rbx, [rbp+PD_IDX]
    mov ecx, [rsp+PP_SEG]
    mov edx, [rbx+8+rcx*4]
    bswap edx
    inc ecx
    cmp ecx, [rbp+PD_NSEG]
    jae .last_end
    mov eax, [rbx+8+rcx*4]
    bswap eax
    mov ecx, eax
    jmp .have_end
.last_end:
    mov rcx, [rbp+PD_STREAMLEN]
    sub rcx, 4
.have_end:
    lea rdi, [rsp+PP_SPANS]
    mov rsi, rbp
    call png_seg_iter
    lea rdi, [rsp+PP_SPANS]
    mov rsi, [rsp+PP_FILT]
    mov rdx, [rsp+PP_SEGLEN]
    lea rcx, [rsp+PP_OUTLEN]
    mov r8, [rsp+PP_WORK]
    mov eax, [rsp+PP_SEG]
    inc eax
    cmp eax, [rbp+PD_NSEG]
    jae .last_segment
    call deflate_decode_segment
    test eax, eax
    jnz .err_format
    jmp .segment_decoded
.last_segment:
    call deflate_decode_spans
    test eax, eax
    jnz .err_format
    lea rdi, [rsp+PP_SPANS]
    call deflate_span_at_end
    test eax, eax
    jnz .err_format
.segment_decoded:
    mov rax, [rsp+PP_OUTLEN]
    cmp rax, [rsp+PP_SEGLEN]
    jne .err_format
    mov rdi, [rsp+PP_FILT]
    mov rsi, [rsp+PP_SEGLEN]
    call adler32
    mov ecx, [rsp+PP_SEG]
    mov rdx, [rbp+PD_TOTFILT]
    add rdx, 7
    and rdx, -8
    add rdx, [rbp+PT_SHARED]
    mov [rdx+rcx*4], eax
    ; unfilter and convert: the first row of a segment reads no other row
    mov r14, [rsp+PP_FILT]
    mov r15d, [rsp+PP_Y]
.segment_row:
    cmp r15d, [rsp+PP_YEND]
    jae .segment_next
    movzx eax, byte [r14]
    xor esi, esi
    cmp r15d, [rsp+PP_Y]
    je .segment_first
    cmp eax, 4
    ja .err_format
    mov rsi, r14
    sub rsi, r12
    inc rsi                         ; previous row's pixels
    jmp .segment_filter
.segment_first:
    cmp eax, 1                      ; None or Sub
    ja .err_format
.segment_filter:
    lea rdi, [r14+1]
    lea rdx, [r12-1]
    mov ecx, eax
    mov r8d, [rbp+PD_BPP]
    call png_unfilter_row
    test eax, eax
    jnz .err_format
    mov eax, r15d
    mov ecx, [rbp+PD_STRIDE]
    imul rax, rcx
    mov rsi, [rbp+PD_DST]
    add rsi, rax
    lea rdi, [r14+1]
    mov edx, [rbp+PD_WIDTH]
    mov ecx, 1
    mov r8, rbp
    call png_row_to_rgba
    test eax, eax
    jnz .err_format
    add r14, r12
    inc r15d
    jmp .segment_row
.segment_next:
    inc dword [rsp+PP_SEG]
    jmp .segment

.success:
    xor eax, eax
    jmp .exit
.err_format:
    mov eax, CODEC_EFORMAT
    jmp .exit
.err_crc:
    mov eax, CODEC_ECRC
.exit:
    add rsp, PP_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; png_decode_merge(rdi=PNGD) -> eax 0 | CODEC_ECRC: with an index, the
; segments' Adler-32s combined must equal the stream trailer.
png_decode_merge:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, 8
    mov rbx, rdi
    cmp dword [rbx+PD_NSEG], 0
    je .ok
    mov r12, [rbx+PD_TOTFILT]
    add r12, 7
    and r12, -8
    add r12, [rbx+PT_SHARED]        ; per-segment Adler-32
    mov r13, [rbx+PD_PASSARR+PS_RB]
    inc r13
    mov eax, [rbx+PD_SEGROWS]
    imul r13, rax                   ; bytes of a full segment
    mov r14, [rbx+PD_TOTFILT]       ; bytes left
    mov r15d, 1                     ; Adler-32 of nothing
    xor ebp, ebp
.combine:
    cmp ebp, [rbx+PD_NSEG]
    jae .compare
    mov rdx, r14
    cmp rdx, r13
    cmova rdx, r13
    sub r14, rdx
    mov esi, [r12+rbp*4]
    mov edi, r15d
    call adler32_combine
    mov r15d, eax
    inc ebp
    jmp .combine
.compare:
    cmp r15d, [rbx+PD_ADLER]
    jne .crc
.ok:
    xor eax, eax
    jmp .out
.crc:
    mov eax, CODEC_ECRC
.out:
    add rsp, 8
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; --------------------------------------------------------------------------
; png_decode(src, src_len, dst, dst_cap, info, work, work_cap): the serial
; driver.  work is DEFLATE_DECODE_WORKSPACE bytes of part work, then the
; shared work (PNGI_WORK bytes in all).
; --------------------------------------------------------------------------
PDS_LOCAL = (PNGD_SIZE + 15) and not 15
png_decode:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    sub rsp, PDS_LOCAL
    mov rbx, rsp
    mov [rbx+PNGD_SRC], rdi
    mov [rbx+PNGD_LEN], rsi
    mov [rbx+PNGD_DST], rdx
    mov [rbx+PNGD_DSTCAP], rcx
    mov [rbx+PNGD_INFO], r8
    mov r12, r9                     ; work
    mov rdi, rbx
    mov esi, 1
    call png_decode_plan
    test eax, eax
    jnz .out
    test r12, r12
    jz .budget
    mov rax, [rbx+PT_SHARED_WORK]
    add rax, DEFLATE_DECODE_WORKSPACE
    cmp rax, [rbp+16]
    ja .budget
    lea rax, [r12+DEFLATE_DECODE_WORKSPACE]
    mov [rbx+PT_SHARED], rax
    mov rdi, rbx
    xor esi, esi
    mov rdx, r12
    call png_decode_part
    test eax, eax
    jnz .out
    mov rdi, rbx
    call png_decode_merge
    jmp .out
.budget:
    mov eax, CODEC_EBUDGET
.out:
    add rsp, PDS_LOCAL
    pop r12
    pop rbx
    pop rbp
    ret

; --------------------------------------------------------------------------
; PNG encoding.  The filtered image is cut into segments of PNGE_SEGROWS
; rows (about PNG_SEGMENT_BYTES filtered bytes); the zlib stream is the
; chunked DEFLATE stream of deflate_chunk_at over those segments (128 KiB
; chunks primed with the 32 KiB before them, a sync flush after each, no
; priming across a segment start), and the PNG_T_IDX chunk before IDAT
; lists each segment's zlib-stream offset.  Every segment starts with a
; None or Sub row, so a decoder can inflate, unfilter and convert segments
; independently.  png_encode runs the work in order; the
; png_encode_plan/part/merge operation (lib/base/parts.inc) runs it in
; parallel with the same output bytes.
; --------------------------------------------------------------------------
PE_PREFIX_BYTES = 33              ; signature and IHDR
PE_CHUNK_BYTES  = 12              ; chunk length, type and CRC
PE_IEND_BYTES   = 12
PE_META_LEN     = 0               ; chunk metadata: u64 encoded bytes
PE_META_ADLER   = 8               ; u32 Adler-32 of the chunk's data
PE_META_SIZE    = 16

; pe_geometry(rdi=PNGE) -> eax status: checks the inputs and derives row
; bytes, filtered size, segments and chunks.
pe_geometry:
    push rbx
    mov rbx, rdi
    cmp qword [rbx+PNGE_SRC], 0
    je .arg_bad
    cmp qword [rbx+PNGE_DST], 0
    je .arg_bad
    mov eax, [rbx+PNGE_WIDTH]
    test eax, eax
    jz .arg_bad
    cmp eax, 0x7FFFFFFF
    ja .arg_bad
    mov ecx, [rbx+PNGE_HEIGHT]
    test ecx, ecx
    jz .arg_bad
    cmp ecx, 0x7FFFFFFF
    ja .arg_bad
    mov edx, [rbx+PNGE_FORMAT]
    cmp edx, 1
    ja .arg_bad
    add edx, 3                      ; bytes per pixel
    imul rax, rdx
    mov [rbx+PNGE_ROWBYTES], rax
    mov rdx, 0xFFFFFFFF
    cmp [rbx+PNGE_STRIDE], rdx
    ja .arg_bad
    cmp [rbx+PNGE_STRIDE], rax
    jb .arg_bad
    lea r8, [rax+1]                 ; filtered row bytes
    mov rax, r8
    mul rcx
    test rdx, rdx
    jnz .budget
    mov [rbx+PNGE_FILTSZ], rax
    ; segment rows: about PNG_SEGMENT_BYTES filtered bytes, at least one row
    mov eax, PNG_SEGMENT_BYTES
    xor edx, edx
    div r8
    test eax, eax
    jnz .rows_ok
    mov eax, 1
.rows_ok:
    cmp eax, ecx
    cmova eax, ecx
    mov [rbx+PNGE_SEGROWS], eax
    imul rax, r8
    mov [rbx+PNGE_SEGBYTES], rax
    mov eax, [rbx+PNGE_SEGROWS]
    lea eax, [ecx+eax-1]
    xor edx, edx
    div dword [rbx+PNGE_SEGROWS]
    mov [rbx+PNGE_NSEG], eax
    cmp eax, (0x7FFFFFFF - 8) / 4
    ja .budget
    mov rax, [rbx+PNGE_SEGBYTES]
    add rax, DEFLATE_CHUNK - 1
    shr rax, DEFLATE_CHUNK_SHIFT
    mov [rbx+PNGE_CPS], eax
    mov rdi, [rbx+PNGE_FILTSZ]
    mov rsi, [rbx+PNGE_SEGBYTES]
    call deflate_chunk_count
    mov rdx, 0xFFFFFFFF
    cmp rax, rdx
    ja .budget
    mov [rbx+PNGE_NCHUNK], eax
    xor eax, eax
    pop rbx
    ret
.arg_bad:
    mov eax, CODEC_EINVAL
    pop rbx
    ret
.budget:
    mov eax, CODEC_EBUDGET
    pop rbx
    ret

; pe_frame_bytes(rdi=PNGE) -> rax bytes of everything but the DEFLATE data:
; signature, IHDR, index chunk, IDAT framing with the zlib header and
; trailer, IEND.
pe_frame_bytes:
    mov eax, [rdi+PNGE_NSEG]
    lea rax, [rax*4 + PE_PREFIX_BYTES + PE_CHUNK_BYTES + 8 + PE_CHUNK_BYTES + 6 + PE_IEND_BYTES]
    ret

; pe_head(rdi=PNGE, rsi=dst) -> rax first DEFLATE byte: writes the
; signature, IHDR, the index chunk header (offsets follow from pe_offset),
; the IDAT type and the zlib header.
pe_head:
    mov rcx, PNG_SIG_LO
    mov [rsi], rcx
    mov dword [rsi+8], 0x0D000000   ; IHDR length 13, big-endian
    mov dword [rsi+12], PNG_T_IHDR
    mov eax, [rdi+PNGE_WIDTH]
    bswap eax
    mov [rsi+16], eax
    mov eax, [rdi+PNGE_HEIGHT]
    bswap eax
    mov [rsi+20], eax
    mov byte [rsi+24], 8            ; bit depth
    mov eax, [rdi+PNGE_FORMAT]
    lea eax, [eax*4+2]              ; colour type 2 (RGB) or 6 (RGBA)
    mov [rsi+25], al
    mov word [rsi+26], 0            ; compression, filter
    mov byte [rsi+28], 0            ; no interlace
    push rdi
    push rsi
    sub rsp, 8
    lea rdi, [rsi+12]
    mov esi, 17
    call crc32_ieee
    add rsp, 8
    pop rsi
    pop rdi
    bswap eax
    mov [rsi+29], eax
    ; index chunk: S, R, then S offsets
    mov eax, [rdi+PNGE_NSEG]
    lea eax, [eax*4+8]
    bswap eax
    mov [rsi+PE_PREFIX_BYTES], eax
    mov dword [rsi+PE_PREFIX_BYTES+4], PNG_T_IDX
    mov eax, [rdi+PNGE_NSEG]
    bswap eax
    mov [rsi+PE_PREFIX_BYTES+8], eax
    mov eax, [rdi+PNGE_SEGROWS]
    bswap eax
    mov [rsi+PE_PREFIX_BYTES+12], eax
    mov eax, [rdi+PNGE_NSEG]
    lea rax, [rsi+rax*4+PE_PREFIX_BYTES+PE_CHUNK_BYTES+8]   ; IDAT chunk
    mov dword [rax+4], PNG_T_IDAT
    mov word [rax+8], 0x9C78        ; zlib: deflate, 32 KiB window, default level
    add rax, 10
    ret

; pe_offset(rdi=PNGE, rsi=dst, edx=segment, ecx=zlib-stream offset)
pe_offset:
    bswap ecx
    mov [rsi+rdx*4+PE_PREFIX_BYTES+16], ecx
    ret

; pe_tail(rdi=PNGE, rsi=dst, rdx=end of the DEFLATE data, ecx=Adler-32)
; -> rax total bytes, or CODEC_EBUDGET in eax with CF when IDAT is too
; long: the Adler-32, IDAT length and CRC, index CRC and IEND.
pe_tail:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    bswap ecx
    mov [r13], ecx
    add r13, 4
    mov eax, [rbx+PNGE_NSEG]
    lea rdi, [r12+rax*4+PE_PREFIX_BYTES+PE_CHUNK_BYTES+8]   ; IDAT chunk
    mov rax, r13
    sub rax, rdi
    sub rax, 8                      ; IDAT data bytes
    cmp rax, 0x7FFFFFFF
    ja .too_long
    mov edx, eax
    bswap edx
    mov [rdi], edx
    add rdi, 4
    lea rsi, [rax+4]
    call crc32_ieee
    bswap eax
    mov [r13], eax
    add r13, 4
    ; index CRC over type and data
    lea rdi, [r12+PE_PREFIX_BYTES+4]
    mov esi, [rbx+PNGE_NSEG]
    lea esi, [esi*4+12]
    call crc32_ieee
    bswap eax
    mov ecx, [rbx+PNGE_NSEG]
    mov [r12+rcx*4+PE_PREFIX_BYTES+16], eax
    mov dword [r13], 0
    mov dword [r13+4], PNG_T_IEND
    mov dword [r13+8], 0x826042AE   ; IEND CRC, big-endian
    lea rax, [r13+12]
    sub rax, r12
    clc
    jmp .out
.too_long:
    mov eax, CODEC_EBUDGET
    stc
.out:
    pop r13
    pop r12
    pop rbx
    ret

; pe_filter_rows(rdi=PNGE, esi=y0, edx=y1, rcx=scratch row, r8=filtered
; base) -> eax status: picks each row's filter by the minimum sum of
; absolute differences (PNG spec 12.8); a segment's first row considers None
; and Sub only.
PF_Y      = 0
PF_YEND   = 4
PF_SCRATCH = 8
PF_FILT   = 16
PF_BESTF  = 24
PF_F      = 28
PF_NF     = 32
PF_BESTC  = 40
PF_CAND   = 48
PF_BEST   = 56
PF_LOCAL  = 72
pe_filter_rows:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, PF_LOCAL
    mov rbp, rdi
    mov [rsp+PF_Y], esi
    mov [rsp+PF_YEND], edx
    mov [rsp+PF_SCRATCH], rcx
    mov [rsp+PF_FILT], r8
.row_loop:
    mov ebx, [rsp+PF_Y]
    cmp ebx, [rsp+PF_YEND]
    jae .ok
    mov eax, ebx
    imul rax, [rbp+PNGE_STRIDE]
    add rax, [rbp+PNGE_SRC]
    mov r12, rax                    ; current row
    xor r13d, r13d
    test ebx, ebx
    jz .no_prev
    mov r13, r12
    sub r13, [rbp+PNGE_STRIDE]
.no_prev:
    ; the row's output slot and the scratch row alternate as candidate and
    ; best buffer: a better candidate is kept by swapping the two pointers
    ; instead of filtering the chosen filter again
    mov eax, ebx
    mov rcx, [rbp+PNGE_ROWBYTES]
    inc rcx
    imul rax, rcx
    add rax, [rsp+PF_FILT]
    mov r14, rax                    ; filter byte, then the output row
    lea rax, [r14+1]
    mov [rsp+PF_BEST], rax
    mov rax, [rsp+PF_SCRATCH]
    mov [rsp+PF_CAND], rax
    mov dword [rsp+PF_BESTF], 0
    mov qword [rsp+PF_BESTC], -1
    mov dword [rsp+PF_F], 0
    mov dword [rsp+PF_NF], 5
    mov eax, ebx
    xor edx, edx
    div dword [rbp+PNGE_SEGROWS]
    test edx, edx
    jnz .filter_loop
    mov dword [rsp+PF_NF], 2        ; segment start: None or Sub
.filter_loop:
    mov eax, [rsp+PF_F]
    cmp eax, [rsp+PF_NF]
    jae .filter_done
    mov rdi, r12
    mov rsi, r13
    mov rdx, [rsp+PF_CAND]
    mov rcx, [rbp+PNGE_ROWBYTES]
    mov r8d, [rbp+PNGE_FORMAT]
    add r8d, 3
    mov r9d, eax
    call png_filter_apply
    test eax, eax
    jnz .err_format
    mov rdi, [rsp+PF_CAND]
    mov rsi, [rbp+PNGE_ROWBYTES]
    call png_abs_sum
    cmp rax, [rsp+PF_BESTC]
    jae .filter_next
    mov [rsp+PF_BESTC], rax
    mov eax, [rsp+PF_F]
    mov [rsp+PF_BESTF], eax
    mov rax, [rsp+PF_CAND]
    xchg rax, [rsp+PF_BEST]
    mov [rsp+PF_CAND], rax
.filter_next:
    inc dword [rsp+PF_F]
    jmp .filter_loop
.filter_done:
    ; emit the chosen filter byte; the row is in place unless the best
    ; candidate ended in the scratch row
    mov eax, [rsp+PF_BESTF]
    mov [r14], al
    lea rdi, [r14+1]
    mov rsi, [rsp+PF_BEST]
    cmp rsi, rdi
    je .row_next
    mov rcx, [rbp+PNGE_ROWBYTES]
    rep movsb
.row_next:
    inc dword [rsp+PF_Y]
    jmp .row_loop
.ok:
    xor eax, eax
    jmp .out
.err_format:
    mov eax, CODEC_EFORMAT
.out:
    add rsp, PF_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; pe_chunk(rdi=PNGE, esi=chunk, rdx=filtered base, rcx=dst, r8=dst cap,
; r9=&encoded bytes, [rsp+8]=DEFLATE workspace) -> eax status, edx = the
; chunk data's Adler-32
PC_DATA   = 0
PC_LEN    = 8
PC_LOCAL  = 16
pe_chunk:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, PC_LOCAL
    mov rbx, rdi
    mov r12, rdx                    ; filtered base
    mov r13, rcx                    ; dst
    mov r14, r8                     ; dst cap
    mov r15, r9                     ; &encoded bytes
    mov edx, esi
    mov rdi, [rbx+PNGE_FILTSZ]
    mov rsi, [rbx+PNGE_SEGBYTES]
    call deflate_chunk_at
    add rax, r12
    mov [rsp+PC_DATA], rax
    mov [rsp+PC_LEN], rdx
    mov r10, rcx                    ; mode
    mov rdi, rax
    mov rsi, rdx
    mov rdx, r13
    mov rcx, r14
    mov r8, r15
    mov r9, [rsp+PC_LOCAL+48]       ; workspace
    sub rsp, 8
    push r10
    call deflate_encode_part
    add rsp, 16
    test eax, eax
    jnz .budget
    mov rdi, [rsp+PC_DATA]
    mov rsi, [rsp+PC_LEN]
    call adler32
    mov edx, eax
    xor eax, eax
    jmp .out
.budget:
    mov eax, CODEC_EBUDGET
.out:
    add rsp, PC_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; pe_shared_layout(rdi=PNGE) -> rax filtered base, rdx first chunk slot;
; the chunk metadata is at PT_SHARED.
pe_shared_layout:
    mov eax, [rdi+PNGE_NCHUNK]
    imul rax, PE_META_SIZE
    add rax, [rdi+PT_SHARED]
    mov rdx, [rdi+PNGE_FILTSZ]
    add rdx, 15
    and rdx, -16
    add rdx, rax
    ret

; --------------------------------------------------------------------------
; png_encode_plan(rdi=PNGE, esi=parts) -> eax status
; Phase 0 filters row bands, phase 1 encodes chunks; part work is one
; scratch row or a DEFLATE encoder workspace, the shared work the chunk
; metadata, the filtered image and one DEFLATE_CHUNK_BOUND slot per chunk.
; --------------------------------------------------------------------------
png_encode_plan:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12d, esi
    test esi, esi
    jz .arg_bad
    call pe_geometry
    test eax, eax
    jnz .out
    mov [rbx+PNGE_PARTS], r12d
    mov dword [rbx+PT_PHASE], 0
    mov eax, [rbx+PNGE_HEIGHT]
    cmp r12d, eax
    cmova r12d, eax
    mov [rbx+PT_PARTS], r12d
    mov rax, [rbx+PNGE_ROWBYTES]
    mov ecx, DEFLATE_ENCODE_WORKSPACE
    cmp rax, rcx
    cmovb rax, rcx
    mov [rbx+PT_PART_WORK], rax
    mov eax, [rbx+PNGE_NCHUNK]
    imul rax, PE_META_SIZE + DEFLATE_CHUNK_BOUND
    mov rcx, [rbx+PNGE_FILTSZ]
    add rcx, 15
    and rcx, -16
    add rax, rcx
    mov [rbx+PT_SHARED_WORK], rax
    xor eax, eax
    jmp .out
.arg_bad:
    mov eax, CODEC_EINVAL
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; png_encode_part(rdi=PNGE, esi=part, rdx=work) -> eax status
PEP_WORK  = 0
PEP_C     = 8
PEP_END   = 12
PEP_LOCAL = 32
png_encode_part:
    push rbx
    push r12
    push r13
    sub rsp, PEP_LOCAL
    mov rbx, rdi
    mov [rsp+PEP_WORK], rdx
    ; this part's range of phase items: rows (phase 0) or chunks (phase 1)
    mov r8d, [rbx+PNGE_HEIGHT]
    cmp dword [rbx+PT_PHASE], 0
    je .range
    mov r8d, [rbx+PNGE_NCHUNK]
.range:
    mov ecx, [rbx+PT_PARTS]
    mov eax, esi
    mul r8d
    div ecx
    mov [rsp+PEP_C], eax
    lea eax, [esi+1]
    mul r8d
    div ecx
    mov [rsp+PEP_END], eax
    mov rdi, rbx
    call pe_shared_layout
    mov r12, rax                    ; filtered base
    mov r13, rdx                    ; chunk slots
    cmp dword [rbx+PT_PHASE], 0
    jne .chunks
    mov rdi, rbx
    mov esi, [rsp+PEP_C]
    mov edx, [rsp+PEP_END]
    mov rcx, [rsp+PEP_WORK]
    mov r8, r12
    call pe_filter_rows
    jmp .out
.chunks:
    mov eax, [rsp+PEP_C]
    cmp eax, [rsp+PEP_END]
    jae .ok
    mov ecx, eax
    imul rcx, DEFLATE_CHUNK_BOUND
    add rcx, r13                    ; slot
    mov r9d, eax
    imul r9, PE_META_SIZE
    add r9, [rbx+PT_SHARED]         ; metadata: encoded bytes first
    mov rdi, rbx
    mov esi, eax
    mov rdx, r12
    mov r8d, DEFLATE_CHUNK_BOUND
    sub rsp, 8
    push qword [rsp+8+PEP_WORK]
    call pe_chunk
    add rsp, 16
    test eax, eax
    jnz .out
    mov ecx, [rsp+PEP_C]
    imul rcx, PE_META_SIZE
    add rcx, [rbx+PT_SHARED]
    mov [rcx+PE_META_ADLER], edx
    inc dword [rsp+PEP_C]
    jmp .chunks
.ok:
    xor eax, eax
.out:
    add rsp, PEP_LOCAL
    pop r13
    pop r12
    pop rbx
    ret

; png_encode_merge(rdi=PNGE) -> eax 0 | PARTS_MORE | status: after the
; filter phase sets up the chunk phase; after it writes the PNG.
png_encode_merge:
    push rbp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    cmp dword [rbx+PT_PHASE], 0
    jne .assemble
    mov dword [rbx+PT_PHASE], 1
    mov eax, [rbx+PNGE_PARTS]
    mov ecx, [rbx+PNGE_NCHUNK]
    cmp eax, ecx
    cmova eax, ecx
    mov [rbx+PT_PARTS], eax
    mov eax, PARTS_MORE
    jmp .out
.assemble:
    ; size first: nothing is written to a destination that cannot hold it
    mov rdi, rbx
    call pe_frame_bytes
    mov r12, [rbx+PT_SHARED]        ; chunk metadata
    xor ecx, ecx
.size:
    cmp ecx, [rbx+PNGE_NCHUNK]
    jae .sized
    mov rdx, rcx
    imul rdx, PE_META_SIZE
    add rax, [r12+rdx+PE_META_LEN]
    inc ecx
    jmp .size
.sized:
    cmp rax, [rbx+PNGE_DSTCAP]
    ja .budget
    mov rdi, rbx
    mov rsi, [rbx+PNGE_DST]
    call pe_head
    mov r13, rax                    ; DEFLATE cursor
    lea r15, [rax-2]                ; zlib stream start
    mov rdi, rbx
    call pe_shared_layout
    mov r14, rdx                    ; chunk slots
    mov ebp, 1                      ; Adler-32 so far
    xor ecx, ecx
.copy:
    cmp ecx, [rbx+PNGE_NCHUNK]
    jae .tail
    mov [rsp], ecx
    ; a segment's first chunk: record its zlib-stream offset
    mov eax, ecx
    xor edx, edx
    div dword [rbx+PNGE_CPS]
    test edx, edx
    jnz .not_first
    mov edx, eax
    mov rcx, r13
    sub rcx, r15
    mov rdi, rbx
    mov rsi, [rbx+PNGE_DST]
    call pe_offset
    mov ecx, [rsp]
.not_first:
    mov rax, rcx
    imul rax, PE_META_SIZE
    mov rsi, rcx
    imul rsi, DEFLATE_CHUNK_BOUND
    add rsi, r14
    mov rcx, [r12+rax+PE_META_LEN]
    mov rdi, r13
    rep movsb
    mov r13, rdi
    ; Adler-32 so far, combined with this chunk's
    mov rdi, [rbx+PNGE_FILTSZ]
    mov rsi, [rbx+PNGE_SEGBYTES]
    mov edx, [rsp]
    call deflate_chunk_at
    mov ecx, [rsp]
    imul rcx, PE_META_SIZE
    mov esi, [r12+rcx+PE_META_ADLER]
    mov edi, ebp
    call adler32_combine
    mov ebp, eax
    mov ecx, [rsp]
    inc ecx
    jmp .copy
.tail:
    mov rdi, rbx
    mov rsi, [rbx+PNGE_DST]
    mov rdx, r13
    mov ecx, ebp
    call pe_tail
    jc .out
    mov [rbx+PNGE_OUTLEN], rax
    xor eax, eax
    jmp .out
.budget:
    mov eax, CODEC_EBUDGET
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; --------------------------------------------------------------------------
; png_encode(src, width, height, stride, dst, dst_cap, &out_len, format,
;            work, work_cap)
;   format 0 = RGB888, 1 = RGBA8888
;   work: PNG_ENCODE_WORK_BASE bytes of DEFLATE encoder workspace, then the
;   filtered scanlines and one scratch row.  The serial driver: it encodes
;   the chunks in order straight into dst, with the bytes the parallel
;   operation produces.
; --------------------------------------------------------------------------
PSE_CTX    = 0
PSE_WORK   = PNGE_SIZE
PSE_OUTLEN = PNGE_SIZE + 8
PSE_ADLER  = PNGE_SIZE + 16
PSE_C      = PNGE_SIZE + 20
PSE_CLEN   = PNGE_SIZE + 24
PSE_ZLIB   = PNGE_SIZE + 32
PSE_LIMIT  = PNGE_SIZE + 40
PSE_LOCAL  = (PNGE_SIZE + 48 + 15) and not 15

png_encode:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    sub rsp, PSE_LOCAL
    mov rbx, rsp
    mov [rbx+PNGE_SRC], rdi
    mov [rbx+PNGE_DST], r8
    mov [rbx+PNGE_DSTCAP], r9
    mov rax, 0x7FFFFFFF
    cmp rsi, rax
    ja .arg_bad
    cmp rdx, rax
    ja .arg_bad
    mov [rbx+PNGE_WIDTH], esi
    mov [rbx+PNGE_HEIGHT], edx
    mov [rbx+PNGE_STRIDE], rcx
    mov rax, [rbp+16]
    mov [rbx+PSE_OUTLEN], rax
    mov rax, [rbp+24]
    cmp rax, 1
    ja .arg_bad
    mov [rbx+PNGE_FORMAT], eax
    mov rax, [rbp+32]
    mov [rbx+PSE_WORK], rax
    cmp qword [rbx+PSE_OUTLEN], 0
    je .arg_bad
    test rax, rax
    jz .arg_bad
    mov rdi, rbx
    call pe_geometry
    test eax, eax
    jnz .out
    ; work: DEFLATE workspace, filtered rows, one scratch row
    mov rax, [rbx+PNGE_FILTSZ]
    add rax, [rbx+PNGE_ROWBYTES]
    jc .budget
    add rax, PNG_ENCODE_WORK_BASE
    jc .budget
    cmp rax, [rbp+40]
    ja .budget
    mov rdi, rbx
    call pe_frame_bytes
    cmp rax, [rbx+PNGE_DSTCAP]
    ja .budget
    mov r12, [rbx+PSE_WORK]
    add r12, PNG_ENCODE_WORK_BASE   ; filtered base
    mov rdi, rbx
    xor esi, esi
    mov edx, [rbx+PNGE_HEIGHT]
    mov rcx, r12
    add rcx, [rbx+PNGE_FILTSZ]
    mov r8, r12
    call pe_filter_rows
    test eax, eax
    jnz .out
    ; the frame minus the head is reserved behind the DEFLATE data
    mov rdi, rbx
    call pe_frame_bytes
    mov r14, [rbx+PNGE_DST]
    add r14, [rbx+PNGE_DSTCAP]
    mov rdi, rbx
    mov rsi, [rbx+PNGE_DST]
    call pe_head
    mov r13, rax                    ; DEFLATE cursor
    lea rcx, [rax-2]
    mov [rbx+PSE_ZLIB], rcx
    sub r14, 4 + 4 + PE_IEND_BYTES  ; Adler-32, IDAT CRC, IEND
    mov [rbx+PSE_LIMIT], r14
    mov dword [rbx+PSE_C], 0
.chunk:
    mov eax, [rbx+PSE_C]
    cmp eax, [rbx+PNGE_NCHUNK]
    jae .chunks_done
    xor edx, edx
    div dword [rbx+PNGE_CPS]
    test edx, edx
    jnz .not_first
    mov edx, eax
    mov rcx, r13
    sub rcx, [rbx+PSE_ZLIB]
    mov rdi, rbx
    mov rsi, [rbx+PNGE_DST]
    call pe_offset
.not_first:
    mov rdi, rbx
    mov esi, [rbx+PSE_C]
    mov rdx, r12
    mov rcx, r13
    mov r8, [rbx+PSE_LIMIT]
    sub r8, r13
    jb .budget
    lea r9, [rbx+PSE_CLEN]
    sub rsp, 8
    push qword [rbx+PSE_WORK]
    call pe_chunk
    add rsp, 16
    test eax, eax
    jnz .out
    add r13, [rbx+PSE_CLEN]
    inc dword [rbx+PSE_C]
    jmp .chunk
.chunks_done:
    mov rdi, r12
    mov rsi, [rbx+PNGE_FILTSZ]
    call adler32
    mov ecx, eax
    mov rdi, rbx
    mov rsi, [rbx+PNGE_DST]
    mov rdx, r13
    call pe_tail
    jc .out
    mov rcx, [rbx+PSE_OUTLEN]
    mov [rcx], rax
    xor eax, eax
    jmp .out
.arg_bad:
    mov eax, CODEC_EINVAL
    jmp .out
.budget:
    mov eax, CODEC_EBUDGET
.out:
    add rsp, PSE_LOCAL
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

if defined BOOT_DIAGNOSTICS
; --------------------------------------------------------------------------
; Self test helpers and codec_self_test.
; --------------------------------------------------------------------------
st_mem_equal:
    xor eax, eax
    test rcx, rcx
    jz .equal
.loop:
    mov dl, [rdi]
    cmp dl, [rsi]
    jne .ne
    inc rdi
    inc rsi
    dec rcx
    jnz .loop
.equal:
    mov eax, 1
    ret
.ne:
    ret

ST_SRC_SIZE  = 8192
ST_COMP_SIZE = 16384
ST_OUT_SIZE  = 16384
ST_PNG_SIZE  = 32768
; png_encode and the direct DEFLATE checks take their workspace from st_work.
ST_WORK_SIZE = PNG_ENCODE_WORK_BASE + 65536

; rdi=src, rsi=len, rdx=expected, rcx=expected_len -> eax 0 pass / 1 fail
st_check_png:
    push r12
    push r13
    mov r12, rdx
    mov r13, rcx
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_info]
    lea r9, [st_work]
    push ST_WORK_SIZE
    call png_decode
    add rsp, 8
    test eax, eax
    jnz .fail
    lea rdi, [st_out]
    mov rsi, r12
    mov rcx, r13
    call st_mem_equal
    test eax, eax
    jz .fail
    xor eax, eax
    jmp .exit
.fail:
    mov eax, 1
.exit:
    pop r13
    pop r12
    ret

codec_self_test:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15

    ; 1: CRC-32 known vector
    lea rdi, [st_msg9]
    mov esi, 9
    call crc32_ieee
    cmp eax, 0xCBF43926
    jne .f1

    ; 2: Adler-32 known vector
    lea rdi, [st_msg9]
    mov esi, 9
    call adler32
    cmp eax, 0x091E01DE
    jne .f2

    ; 3: fixed-Huffman decode
    lea rdi, [st_fixed]
    mov esi, st_fixed_end-st_fixed
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_outlen]
    lea r9, [st_work]
    call deflate_decode
    test eax, eax
    jnz .f3
    cmp qword [st_outlen], 640
    jne .f3
    lea rdi, [st_out]
    mov rsi, [st_outlen]
    call crc32_ieee
    cmp eax, 0x3990F679
    jne .f3

    ; 4: dynamic-Huffman decode
    lea rdi, [st_dynamic]
    mov esi, st_dynamic_end-st_dynamic
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_outlen]
    lea r9, [st_work]
    call deflate_decode
    test eax, eax
    jnz .f4
    cmp qword [st_outlen], 1140
    jne .f4
    lea rdi, [st_out]
    mov rsi, [st_outlen]
    call crc32_ieee
    cmp eax, 0x8291BCDC
    jne .f4

    ; 5: stored-block decode
    lea rdi, [st_stored]
    mov esi, st_stored_end-st_stored
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_outlen]
    lea r9, [st_work]
    call deflate_decode
    test eax, eax
    jnz .f5
    cmp qword [st_outlen], 160
    jne .f5
    lea rdi, [st_out]
    mov rsi, [st_outlen]
    call crc32_ieee
    cmp eax, 0xFED1A4B4
    jne .f5

    ; 6: empty round trip
    lea rdi, [st_src]
    xor esi, esi
    lea rdx, [st_comp]
    mov ecx, ST_COMP_SIZE
    lea r8, [st_clen]
    lea r9, [st_work]
    call deflate_encode
    test eax, eax
    jnz .f6
    movzx eax, byte [st_comp]
    shr eax, 1
    and eax, 3
    cmp eax, 1
    jne .f6
    lea rdi, [st_comp]
    mov rsi, [st_clen]
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_outlen]
    lea r9, [st_work]
    call deflate_decode
    test eax, eax
    jnz .f6
    cmp qword [st_outlen], 0
    jne .f6

    ; 7: repetitive round trip (fixed-Huffman path)
    lea rdi, [st_src]
    mov ecx, 1000
    xor eax, eax
.fill_rep:
    mov edx, eax
    and edx, 31
    add edx, 'A'
    mov [rdi], dl
    inc rdi
    inc eax
    dec ecx
    jnz .fill_rep
    lea rdi, [st_src]
    mov esi, 1000
    lea rdx, [st_comp]
    mov ecx, ST_COMP_SIZE
    lea r8, [st_clen]
    lea r9, [st_work]
    call deflate_encode
    test eax, eax
    jnz .f7
    movzx eax, byte [st_comp]
    shr eax, 1
    and eax, 3
    cmp eax, 1                      ; fixed-Huffman block
    jne .f7
    lea rdi, [st_comp]
    mov rsi, [st_clen]
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_outlen]
    lea r9, [st_work]
    call deflate_decode
    test eax, eax
    jnz .f7
    cmp qword [st_outlen], 1000
    jne .f7
    lea rdi, [st_out]
    lea rsi, [st_src]
    mov ecx, 1000
    call st_mem_equal
    test eax, eax
    jz .f7

    ; 8: incompressible round trip (stored-block path)
    lea rdi, [st_src]
    mov ecx, 1500
    mov rax, 0x123456789ABCDEF
.fill_rand:
    mov rdx, rax
    shl rdx, 13
    xor rax, rdx
    mov rdx, rax
    shr rdx, 7
    xor rax, rdx
    mov rdx, rax
    shl rdx, 17
    xor rax, rdx
    mov [rdi], al
    inc rdi
    dec ecx
    jnz .fill_rand
    lea rdi, [st_src]
    mov esi, 1500
    lea rdx, [st_comp]
    mov ecx, ST_COMP_SIZE
    lea r8, [st_clen]
    lea r9, [st_work]
    call deflate_encode
    test eax, eax
    jnz .f8
    movzx eax, byte [st_comp]
    shr eax, 1
    and eax, 3
    test eax, eax                   ; stored block
    jnz .f8
    lea rdi, [st_comp]
    mov rsi, [st_clen]
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_outlen]
    lea r9, [st_work]
    call deflate_decode
    test eax, eax
    jnz .f8
    cmp qword [st_outlen], 1500
    jne .f8
    lea rdi, [st_out]
    lea rsi, [st_src]
    mov ecx, 1500
    call st_mem_equal
    test eax, eax
    jz .f8

    ; 9: over-subscribed tree rejected
    lea rdi, [st_over]
    mov esi, st_over_end-st_over
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_outlen]
    lea r9, [st_work]
    call deflate_decode
    test eax, eax
    jz .f9

    ; 10: back-reference before output start rejected
    lea rdi, [st_loop]
    mov esi, st_loop_end-st_loop
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_outlen]
    lea r9, [st_work]
    call deflate_decode
    test eax, eax
    jz .f10

    ; 11: truncated deflate rejected
    lea rdi, [st_fixed]
    mov esi, (st_fixed_end-st_fixed)-2
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_outlen]
    lea r9, [st_work]
    call deflate_decode
    test eax, eax
    jz .f11

    ; 12: output budget enforced
    lea rdi, [st_fixed]
    mov esi, st_fixed_end-st_fixed
    lea rdx, [st_out]
    mov ecx, 100
    lea r8, [st_outlen]
    lea r9, [st_work]
    call deflate_decode
    test eax, eax
    jz .f12

    ; ---- PNG encode + decode round trips ----
    ; 13: RGBA 17x9
    lea rdi, [st_img]
    xor eax, eax
    mov ecx, 17*9*4
.fill_rgba:
    mov edx, eax
    imul edx, 37
    add edx, eax
    shr edx, 3
    mov [rdi], dl
    inc rdi
    inc eax
    dec ecx
    jnz .fill_rgba

    ; An undersized destination must not write across its declared cap.
    mov byte [st_png + 1], 0xA5
    lea rdi, [st_img]
    mov esi, 17
    mov edx, 9
    mov ecx, 17*4
    lea r8, [st_png]
    mov r9d, 1
    push ST_WORK_SIZE
    lea rax, [st_work]
    push rax
    push 1
    lea rax, [st_clen]
    push rax
    call png_encode
    add rsp, 32
    cmp eax, CODEC_EBUDGET
    jne .f13
    cmp byte [st_png + 1], 0xA5
    jne .f13

    lea rdi, [st_img]
    mov esi, 17
    mov edx, 9
    mov ecx, 17*4
    lea r8, [st_png]
    mov r9, ST_PNG_SIZE
    push ST_WORK_SIZE
    lea rax, [st_work]
    push rax
    push 1
    lea rax, [st_clen]
    push rax
    call png_encode
    add rsp, 32
    test eax, eax
    jnz .f13
    lea rdi, [st_png]
    mov rsi, [st_clen]
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_info]
    lea r9, [st_work]
    push ST_WORK_SIZE
    call png_decode
    add rsp, 8
    test eax, eax
    jnz .f13
    lea rdi, [st_info]
    cmp dword [rdi], 17
    jne .f13
    cmp dword [rdi+4], 9
    jne .f13
    cmp dword [rdi+8], 17*4
    jne .f13
    cmp dword [rdi+12], 1
    jne .f13
    lea rdi, [st_out]
    lea rsi, [st_img]
    mov ecx, 17*9*4
    call st_mem_equal
    test eax, eax
    jz .f13

    ; 14: RGB 9x7
    lea rdi, [st_img]
    xor eax, eax
    mov ecx, 9*7*3
.fill_rgb:
    mov edx, eax
    imul edx, 97
    add edx, 13
    mov [rdi], dl
    inc rdi
    inc eax
    dec ecx
    jnz .fill_rgb
    lea rdi, [st_img]
    mov esi, 9
    mov edx, 7
    mov ecx, 9*3
    lea r8, [st_png]
    mov r9, ST_PNG_SIZE
    push ST_WORK_SIZE
    lea rax, [st_work]
    push rax
    push 0
    lea rax, [st_clen]
    push rax
    call png_encode
    add rsp, 32
    test eax, eax
    jnz .f14
    lea rdi, [st_png]
    mov rsi, [st_clen]
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_info]
    lea r9, [st_work]
    push ST_WORK_SIZE
    call png_decode
    add rsp, 8
    test eax, eax
    jnz .f14
    ; expected RGBA from the RGB source
    lea rsi, [st_img]
    lea rdi, [st_expected]
    mov ecx, 9*7
.make_rgba:
    mov al, [rsi]
    mov [rdi], al
    mov al, [rsi+1]
    mov [rdi+1], al
    mov al, [rsi+2]
    mov [rdi+2], al
    mov byte [rdi+3], 255
    add rsi, 3
    add rdi, 4
    dec ecx
    jnz .make_rgba
    lea rdi, [st_out]
    lea rsi, [st_expected]
    mov ecx, 9*7*4
    call st_mem_equal
    test eax, eax
    jz .f14

    ; 15: Adam7
    lea rdi, [st_adam7]
    mov esi, st_adam7_end-st_adam7
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_info]
    lea r9, [st_work]
    push ST_WORK_SIZE
    call png_decode
    add rsp, 8
    test eax, eax
    jnz .f15
    lea rdi, [st_out]
    lea rsi, [st_adam7_exp]
    mov ecx, st_adam7_exp_end-st_adam7_exp
    call st_mem_equal
    test eax, eax
    jz .f15

    ; 16: palette + tRNS
    lea rdi, [st_pal2]
    mov esi, st_pal2_end-st_pal2
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_info]
    lea r9, [st_work]
    push ST_WORK_SIZE
    call png_decode
    add rsp, 8
    test eax, eax
    jnz .f16
    lea rdi, [st_out]
    lea rsi, [st_pal2_exp]
    mov ecx, st_pal2_exp_end-st_pal2_exp
    call st_mem_equal
    test eax, eax
    jz .f16

    ; 17: 4-bit grey + tRNS
    lea rdi, [st_gray4]
    mov esi, st_gray4_end-st_gray4
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_info]
    lea r9, [st_work]
    push ST_WORK_SIZE
    call png_decode
    add rsp, 8
    test eax, eax
    jnz .f17
    lea rdi, [st_out]
    lea rsi, [st_gray4_exp]
    mov ecx, st_gray4_exp_end-st_gray4_exp
    call st_mem_equal
    test eax, eax
    jz .f17

    ; 18: 16-bit truecolour
    lea rdi, [st_rgb16]
    mov esi, st_rgb16_end-st_rgb16
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_info]
    lea r9, [st_work]
    push ST_WORK_SIZE
    call png_decode
    add rsp, 8
    test eax, eax
    jnz .f18
    lea rdi, [st_out]
    lea rsi, [st_rgb16_exp]
    mov ecx, st_rgb16_exp_end-st_rgb16_exp
    call st_mem_equal
    test eax, eax
    jz .f18

    ; 19: 8-bit truecolour + tRNS
    lea rdi, [st_rgb8t]
    mov esi, st_rgb8t_end-st_rgb8t
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_info]
    lea r9, [st_work]
    push ST_WORK_SIZE
    call png_decode
    add rsp, 8
    test eax, eax
    jnz .f19
    lea rdi, [st_out]
    lea rsi, [st_rgb8t_exp]
    mov ecx, st_rgb8t_exp_end-st_rgb8t_exp
    call st_mem_equal
    test eax, eax
    jz .f19

    ; 20: bad chunk CRC rejected
    xor byte [st_png+50], 0xFF
    lea rdi, [st_png]
    mov rsi, [st_clen]
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_info]
    lea r9, [st_work]
    push ST_WORK_SIZE
    call png_decode
    add rsp, 8
    test eax, eax
    jz .f20
    xor byte [st_png+50], 0xFF

    ; 21: truncated PNG rejected
    lea rdi, [st_png]
    mov rsi, [st_clen]
    sub rsi, 5
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_info]
    lea r9, [st_work]
    push ST_WORK_SIZE
    call png_decode
    add rsp, 8
    test eax, eax
    jz .f21

    ; 22: invalid filter type rejected
    lea rdi, [st_badfilt]
    mov esi, st_badfilt_end-st_badfilt
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_info]
    lea r9, [st_work]
    push ST_WORK_SIZE
    call png_decode
    add rsp, 8
    test eax, eax
    jz .f22

    ; 23: PNG destination budget enforced
    lea rdi, [st_adam7]
    mov esi, st_adam7_end-st_adam7
    lea rdx, [st_out]
    mov ecx, 16
    lea r8, [st_info]
    lea r9, [st_work]
    push ST_WORK_SIZE
    call png_decode
    add rsp, 8
    cmp eax, CODEC_EBUDGET
    jne .f23
    ; the query call (dst = work = 0) reports the exact work bytes: one
    ; byte less fails, exactly that many decodes
    lea rdi, [st_adam7]
    mov esi, st_adam7_end-st_adam7
    xor edx, edx
    xor ecx, ecx
    lea r8, [st_info]
    xor r9d, r9d
    push 0
    call png_decode
    add rsp, 8
    cmp eax, CODEC_EBUDGET
    jne .f23
    mov rax, [st_info+PNGI_WORK]
    test rax, rax
    jz .f23
    cmp rax, ST_WORK_SIZE
    ja .f23
    lea rdi, [st_adam7]
    mov esi, st_adam7_end-st_adam7
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_info]
    lea r9, [st_work]
    mov rax, [st_info+PNGI_WORK]
    dec rax
    push rax
    call png_decode
    add rsp, 8
    cmp eax, CODEC_EBUDGET
    jne .f23
    lea rdi, [st_adam7]
    mov esi, st_adam7_end-st_adam7
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_info]
    lea r9, [st_work]
    push qword [st_info+PNGI_WORK]
    call png_decode
    add rsp, 8
    test eax, eax
    jnz .f23

    ; 24: PNG encoder destination budget enforced
    lea rdi, [st_img]
    mov esi, 17
    mov edx, 9
    mov ecx, 17*4
    lea r8, [st_png]
    mov r9, 40
    push ST_WORK_SIZE
    lea rax, [st_work]
    push rax
    push 1
    lea rax, [st_clen]
    push rax
    call png_encode
    add rsp, 32
    test eax, eax
    jz .f24

    ; 25: every filter type round trips for bpp 1..4
    lea rdi, [st_row]
    mov ecx, 32
    xor eax, eax
.fill_row:
    mov edx, eax
    imul edx, 29
    add edx, 7
    mov [rdi], dl
    inc rdi
    inc eax
    dec ecx
    jnz .fill_row
    lea rdi, [st_prev]
    mov ecx, 32
    xor eax, eax
.fill_prev:
    mov edx, eax
    imul edx, 17
    add edx, 3
    mov [rdi], dl
    inc rdi
    inc eax
    dec ecx
    jnz .fill_prev
    mov ebx, 1
.bpp_loop:
    xor r12d, r12d
.filter_test_loop:
    lea rdi, [st_row]
    lea rsi, [st_prev]
    lea rdx, [st_filtbuf]
    mov ecx, 32
    mov r8d, ebx
    mov r9d, r12d
    call png_filter_apply
    test eax, eax
    jnz .f25
    lea rdi, [st_filtbuf]
    lea rsi, [st_prev]
    mov edx, 32
    mov ecx, r12d
    mov r8d, ebx
    call png_unfilter_row
    test eax, eax
    jnz .f25
    lea rdi, [st_filtbuf]
    lea rsi, [st_row]
    mov ecx, 32
    call st_mem_equal
    test eax, eax
    jz .f25
    inc r12d
    cmp r12d, 5
    jb .filter_test_loop
    inc ebx
    cmp ebx, 4
    jbe .bpp_loop

    ; 26: 1-bit grey + tRNS
    lea rdi, [st_gray1]
    mov esi, st_gray1_end-st_gray1
    lea rdx, [st_gray1_exp]
    mov ecx, st_gray1_exp_end-st_gray1_exp
    call st_check_png
    test eax, eax
    jnz .f26

    ; 27: 8-bit grey + tRNS
    lea rdi, [st_gray8]
    mov esi, st_gray8_end-st_gray8
    lea rdx, [st_gray8_exp]
    mov ecx, st_gray8_exp_end-st_gray8_exp
    call st_check_png
    test eax, eax
    jnz .f27

    ; 28: 16-bit grey + tRNS
    lea rdi, [st_gray16]
    mov esi, st_gray16_end-st_gray16
    lea rdx, [st_gray16_exp]
    mov ecx, st_gray16_exp_end-st_gray16_exp
    call st_check_png
    test eax, eax
    jnz .f28

    ; 29: 8-bit grey+alpha
    lea rdi, [st_graya8]
    mov esi, st_graya8_end-st_graya8
    lea rdx, [st_graya8_exp]
    mov ecx, st_graya8_exp_end-st_graya8_exp
    call st_check_png
    test eax, eax
    jnz .f29

    ; 30: 16-bit grey+alpha
    lea rdi, [st_graya16]
    mov esi, st_graya16_end-st_graya16
    lea rdx, [st_graya16_exp]
    mov ecx, st_graya16_exp_end-st_graya16_exp
    call st_check_png
    test eax, eax
    jnz .f30

    ; 31: 16-bit RGBA
    lea rdi, [st_rgba16]
    mov esi, st_rgba16_end-st_rgba16
    lea rdx, [st_rgba16_exp]
    mov ecx, st_rgba16_exp_end-st_rgba16_exp
    call st_check_png
    test eax, eax
    jnz .f31

    ; 32: 8-bit palette + tRNS
    lea rdi, [st_pal8]
    mov esi, st_pal8_end-st_pal8
    lea rdx, [st_pal8_exp]
    mov ecx, st_pal8_exp_end-st_pal8_exp
    call st_check_png
    test eax, eax
    jnz .f32

    ; 33: multiple IDAT chunks
    lea rdi, [st_split]
    mov esi, st_split_end-st_split
    lea rdx, [st_split_exp]
    mov ecx, st_split_exp_end-st_split_exp
    call st_check_png
    test eax, eax
    jnz .f33

    ; 34: multi-block stored round trip above 64 KiB
    lea rdi, [st_big_src]
    mov ecx, 70000
    mov rax, 0x123456789ABCDEF
.fill_big_rand:
    mov rdx, rax
    shl rdx, 13
    xor rax, rdx
    mov rdx, rax
    shr rdx, 7
    xor rax, rdx
    mov rdx, rax
    shl rdx, 17
    xor rax, rdx
    mov [rdi], al
    inc rdi
    dec ecx
    jnz .fill_big_rand
    lea rdi, [st_big_src]
    mov esi, 70000
    lea rdx, [st_big_comp]
    mov ecx, 140000
    lea r8, [st_clen]
    lea r9, [st_work]
    call deflate_encode
    test eax, eax
    jnz .f34
    movzx eax, byte [st_big_comp]
    shr eax, 1
    and eax, 3
    test eax, eax
    jnz .f34
    cmp qword [st_clen], 65535
    jbe .f34
    lea rdi, [st_big_comp]
    mov rsi, [st_clen]
    lea rdx, [st_big_out]
    mov ecx, 131072
    lea r8, [st_outlen]
    lea r9, [st_work]
    call deflate_decode
    test eax, eax
    jnz .f34
    cmp qword [st_outlen], 70000
    jne .f34
    lea rdi, [st_big_out]
    lea rsi, [st_big_src]
    mov ecx, 70000
    call st_mem_equal
    test eax, eax
    jz .f34

    ; 35: fixed-Huffman block above 64 KiB
    lea rdi, [st_big_src]
    mov ecx, 100000
    lea rsi, [st_bigpat]
    xor edx, edx
.fill_big_fixed:
    mov al, [rsi+rdx]
    mov [rdi], al
    inc rdx
    and edx, 15
    inc rdi
    dec ecx
    jnz .fill_big_fixed
    lea rdi, [st_big_src]
    mov esi, 100000
    lea rdx, [st_big_comp]
    mov ecx, 140000
    lea r8, [st_clen]
    lea r9, [st_work]
    call deflate_encode_fixed
    test eax, eax
    jnz .f35
    movzx eax, byte [st_big_comp]
    shr eax, 1
    and eax, 3
    cmp eax, 1
    jne .f35
    lea rdi, [st_big_comp]
    mov rsi, [st_clen]
    lea rdx, [st_big_out]
    mov ecx, 131072
    lea r8, [st_outlen]
    lea r9, [st_work]
    call deflate_decode
    test eax, eax
    jnz .f35
    cmp qword [st_outlen], 100000
    jne .f35
    lea rdi, [st_big_out]
    lea rsi, [st_big_src]
    mov ecx, 100000
    call st_mem_equal
    test eax, eax
    jz .f35

    ; 36: RFC 1951 empty distance alphabet (all-literal dynamic block)
    lea rdi, [st_emptydist]
    mov esi, st_emptydist_end-st_emptydist
    lea rdx, [st_out]
    mov ecx, ST_OUT_SIZE
    lea r8, [st_outlen]
    lea r9, [st_work]
    call deflate_decode
    test eax, eax
    jnz .f36
    cmp qword [st_outlen], 0
    jne .f36

    ; 37: Adam7 with empty passes (1x1)
    lea rdi, [st_adam1]
    mov esi, st_adam1_end-st_adam1
    lea rdx, [st_adam1_exp]
    mov ecx, st_adam1_exp_end-st_adam1_exp
    call st_check_png
    test eax, eax
    jnz .f37

    ; 38: Adam7 with a mixture of empty and populated passes (2x3)
    lea rdi, [st_adam2]
    mov esi, st_adam2_end-st_adam2
    lea rdx, [st_adam2_exp]
    mov ecx, st_adam2_exp_end-st_adam2_exp
    call st_check_png
    test eax, eax
    jnz .f38

    xor eax, eax
    jmp .exit
.f1:
    mov eax, 1
    jmp .exit
.f2:
    mov eax, 2
    jmp .exit
.f3:
    mov eax, 3
    jmp .exit
.f4:
    mov eax, 4
    jmp .exit
.f5:
    mov eax, 5
    jmp .exit
.f6:
    mov eax, 6
    jmp .exit
.f7:
    mov eax, 7
    jmp .exit
.f8:
    mov eax, 8
    jmp .exit
.f9:
    mov eax, 9
    jmp .exit
.f10:
    mov eax, 10
    jmp .exit
.f11:
    mov eax, 11
    jmp .exit
.f12:
    mov eax, 12
    jmp .exit
.f13:
    mov eax, 13
    jmp .exit
.f14:
    mov eax, 14
    jmp .exit
.f15:
    mov eax, 15
    jmp .exit
.f16:
    mov eax, 16
    jmp .exit
.f17:
    mov eax, 17
    jmp .exit
.f18:
    mov eax, 18
    jmp .exit
.f19:
    mov eax, 19
    jmp .exit
.f20:
    mov eax, 20
    jmp .exit
.f21:
    mov eax, 21
    jmp .exit
.f22:
    mov eax, 22
    jmp .exit
.f23:
    mov eax, 23
    jmp .exit
.f24:
    mov eax, 24
    jmp .exit
.f25:
    mov eax, 25
    jmp .exit
.f26:
    mov eax, 26
    jmp .exit
.f27:
    mov eax, 27
    jmp .exit
.f28:
    mov eax, 28
    jmp .exit
.f29:
    mov eax, 29
    jmp .exit
.f30:
    mov eax, 30
    jmp .exit
.f31:
    mov eax, 31
    jmp .exit
.f32:
    mov eax, 32
    jmp .exit
.f33:
    mov eax, 33
    jmp .exit
.f34:
    mov eax, 34
    jmp .exit
.f35:
    mov eax, 35
    jmp .exit
.f36:
    mov eax, 36
    jmp .exit
.f37:
    mov eax, 37
    jmp .exit
.f38:
    mov eax, 38
    jmp .exit
.exit:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
end if

section '.rodata'
png_sig:
    db 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A
gray_scale:
    db 0, 255, 85, 0, 17, 0, 0, 0, 0
adam_x0:
    db 0, 4, 0, 2, 0, 1, 0
adam_y0:
    db 0, 0, 4, 0, 2, 0, 1
adam_dx:
    db 8, 8, 4, 4, 2, 2, 1
adam_dy:
    db 8, 8, 8, 4, 4, 2, 2

if defined BOOT_DIAGNOSTICS
st_msg9:
    db '123456789'
st_fixed:
    db 0xf3,0x48,0xcd,0xc9,0xc9,0xd7,0x51,0x70,0x71,0x75,0xf3,0x71,0x0c,0x71,0x55,0x54
    db 0xf0,0x18,0xe5,0x8f,0xf2,0xe9,0xc8,0x07,0x00
st_fixed_end:
st_dynamic:
    db 0xed,0xcb,0xd1,0x0d,0xc0,0x20,0x08,0x05,0xc0,0x55,0xde,0x00,0x4d,0x27,0x71,0x09
    db 0x83,0xc4,0x90,0x88,0x18,0xc0,0xfd,0x3b,0x43,0xff,0xb9,0xff,0x6b,0xe6,0xac,0x90
    db 0x13,0x57,0x31,0x6c,0x99,0x23,0x24,0xd1,0x95,0xf3,0x01,0xd9,0x0e,0xa6,0xe4,0xbc
    db 0x8e,0x3e,0xe4,0x48,0x90,0xec,0x09,0x5e,0x92,0x2f,0x5a,0xc5,0x8a,0x15,0x2b,0xfe
    db 0x8f,0x1f
st_dynamic_end:
st_stored:
    db 0x01,0xa0,0x00,0x5f,0xff,0x53,0x74,0x6f,0x72,0x65,0x64,0x2d,0x62,0x6c,0x6f,0x63
    db 0x6b,0x20,0x70,0x61,0x79,0x6c,0x6f,0x61,0x64,0x20,0x30,0x31,0x32,0x33,0x34,0x35
    db 0x36,0x37,0x38,0x39,0x20,0x53,0x74,0x6f,0x72,0x65,0x64,0x2d,0x62,0x6c,0x6f,0x63
    db 0x6b,0x20,0x70,0x61,0x79,0x6c,0x6f,0x61,0x64,0x20,0x30,0x31,0x32,0x33,0x34,0x35
    db 0x36,0x37,0x38,0x39,0x20,0x53,0x74,0x6f,0x72,0x65,0x64,0x2d,0x62,0x6c,0x6f,0x63
    db 0x6b,0x20,0x70,0x61,0x79,0x6c,0x6f,0x61,0x64,0x20,0x30,0x31,0x32,0x33,0x34,0x35
    db 0x36,0x37,0x38,0x39,0x20,0x53,0x74,0x6f,0x72,0x65,0x64,0x2d,0x62,0x6c,0x6f,0x63
    db 0x6b,0x20,0x70,0x61,0x79,0x6c,0x6f,0x61,0x64,0x20,0x30,0x31,0x32,0x33,0x34,0x35
    db 0x36,0x37,0x38,0x39,0x20,0x53,0x74,0x6f,0x72,0x65,0x64,0x2d,0x62,0x6c,0x6f,0x63
    db 0x6b,0x20,0x70,0x61,0x79,0x6c,0x6f,0x61,0x64,0x20,0x30,0x31,0x32,0x33,0x34,0x35
    db 0x36,0x37,0x38,0x39,0x20
st_stored_end:
st_over:
    db 0x05,0x00,0x92,0x04
st_over_end:
st_loop:
    db 0x03,0x02,0x00
st_loop_end:
st_emptydist:
    db 0x05,0xc0,0x01,0x09,0x00,0x00,0x00,0x00,0x90,0xfe,0xaf,0x06
st_emptydist_end:
st_adam7:
    db 0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a,0x00,0x00,0x00,0x0d,0x49,0x48,0x44,0x52
    db 0x00,0x00,0x00,0x05,0x00,0x00,0x00,0x05,0x08,0x06,0x00,0x00,0x01,0xfa,0x68,0x16
    db 0x73,0x00,0x00,0x00,0x75,0x49,0x44,0x41,0x54,0x78,0xda,0x63,0xe0,0x12,0x61,0x68
    db 0x60,0x58,0x25,0xe2,0xf2,0x9f,0x81,0x6b,0x4b,0xcc,0xff,0x55,0x5b,0x16,0xfc,0x67
    db 0x88,0x12,0x51,0x02,0x12,0x5b,0xea,0x1a,0x18,0xb8,0x52,0xf4,0xfe,0x47,0xa5,0x04
    db 0xfc,0x5f,0x95,0x52,0xd4,0xc0,0x60,0x24,0x22,0xf8,0xbf,0x49,0xc4,0x18,0xc8,0x48
    db 0xb1,0x6f,0x68,0x4a,0x49,0xfc,0xcf,0x60,0xb4,0x25,0xf7,0x7f,0xd3,0x96,0x7e,0xa0
    db 0x56,0x1b,0xf1,0xff,0x46,0x36,0x1a,0xff,0xa3,0x6c,0x2c,0x1b,0x9a,0x6c,0xbc,0xfe
    db 0xaf,0xb2,0x89,0x06,0x0a,0xf6,0xb8,0x36,0x18,0xf5,0x84,0xfd,0x8f,0xea,0x49,0xff
    db 0xdf,0xd4,0x53,0xd1,0xb0,0xaa,0xa7,0xf3,0x3f,0x00,0x8e,0xff,0x2f,0x4e,0xb2,0x60
    db 0xbc,0x04,0x00,0x00,0x00,0x00,0x49,0x45,0x4e,0x44,0xae,0x42,0x60,0x82
st_adam7_end:
st_adam7_exp:
    db 0x0a,0x14,0x00,0x80,0x32,0x14,0x11,0xff,0x5a,0x14,0x22,0xff,0x82,0x14,0x33,0x80
    db 0xaa,0x14,0x44,0xff,0x0a,0x3c,0x17,0xff,0x32,0x3c,0x28,0xff,0x5a,0x3c,0x39,0x80
    db 0x82,0x3c,0x4a,0xff,0xaa,0x3c,0x5b,0xff,0x0a,0x64,0x2e,0xff,0x32,0x64,0x3f,0x80
    db 0x5a,0x64,0x50,0xff,0x82,0x64,0x61,0xff,0xaa,0x64,0x72,0x80,0x0a,0x8c,0x45,0x80
    db 0x32,0x8c,0x56,0xff,0x5a,0x8c,0x67,0xff,0x82,0x8c,0x78,0x80,0xaa,0x8c,0x89,0xff
    db 0x0a,0xb4,0x5c,0xff,0x32,0xb4,0x6d,0xff,0x5a,0xb4,0x7e,0x80,0x82,0xb4,0x8f,0xff
    db 0xaa,0xb4,0xa0,0xff
st_adam7_exp_end:
st_adam1:
    db 0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a,0x00,0x00,0x00,0x0d,0x49,0x48,0x44,0x52
    db 0x00,0x00,0x00,0x01,0x00,0x00,0x00,0x01,0x08,0x06,0x00,0x00,0x01,0x68,0x12,0xf4
    db 0x1f,0x00,0x00,0x00,0x0d,0x49,0x44,0x41,0x54,0x78,0xda,0x63,0xe0,0x12,0x61,0x48
    db 0x01,0x00,0x00,0xcd,0x00,0x83,0x25,0x56,0x34,0x36,0x00,0x00,0x00,0x00,0x49,0x45
    db 0x4e,0x44,0xae,0x42,0x60,0x82
st_adam1_end:
st_adam1_exp:
    db 0x0a,0x14,0x00,0x64
st_adam1_exp_end:
st_adam2:
    db 0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a,0x00,0x00,0x00,0x0d,0x49,0x48,0x44,0x52
    db 0x00,0x00,0x00,0x02,0x00,0x00,0x00,0x03,0x08,0x06,0x00,0x00,0x01,0xce,0xed,0xee
    db 0x17,0x00,0x00,0x00,0x25,0x49,0x44,0x41,0x54,0x78,0xda,0x63,0xe0,0x12,0x61,0x48
    db 0x61,0xe0,0x4a,0xd1,0x5b,0xc0,0xa0,0x21,0x22,0x38,0x8d,0x41,0x23,0xc5,0xfe,0x12
    db 0x03,0x97,0x8d,0x78,0x93,0x86,0x8d,0xc6,0x16,0x00,0x4d,0xd8,0x06,0x5e,0x3c,0xf6
    db 0x30,0x47,0x00,0x00,0x00,0x00,0x49,0x45,0x4e,0x44,0xae,0x42,0x60,0x82
st_adam2_end:
st_adam2_exp:
    db 0x0a,0x14,0x00,0x64,0x28,0x14,0x11,0x96,0x0a,0x3c,0x17,0x82,0x28,0x3c,0x28,0xb4
    db 0x0a,0x64,0x2e,0xa0,0x28,0x64,0x3f,0xd2
st_adam2_exp_end:
st_pal2:
    db 0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a,0x00,0x00,0x00,0x0d,0x49,0x48,0x44,0x52
    db 0x00,0x00,0x00,0x05,0x00,0x00,0x00,0x03,0x02,0x03,0x00,0x00,0x00,0x26,0x58,0x2d
    db 0x6b,0x00,0x00,0x00,0x0c,0x50,0x4c,0x54,0x45,0xff,0x00,0x00,0x00,0xff,0x00,0x00
    db 0x00,0xff,0x80,0x80,0x80,0xcc,0xb0,0x46,0x0f,0x00,0x00,0x00,0x02,0x74,0x52,0x4e
    db 0x53,0x00,0x80,0x9b,0x2b,0x4e,0x18,0x00,0x00,0x00,0x11,0x49,0x44,0x41,0x54,0x78
    db 0xda,0x63,0x90,0x66,0x60,0x78,0xe2,0xc0,0xd0,0xdb,0x00,0x00,0x07,0xef,0x02,0x4d
    db 0xc6,0x1b,0xe9,0x87,0x00,0x00,0x00,0x00,0x49,0x45,0x4e,0x44,0xae,0x42,0x60,0x82
st_pal2_end:
st_pal2_exp:
    db 0xff,0x00,0x00,0x00,0x00,0xff,0x00,0x80,0x00,0x00,0xff,0xff,0x80,0x80,0x80,0xff
    db 0xff,0x00,0x00,0x00,0x80,0x80,0x80,0xff,0x00,0x00,0xff,0xff,0x00,0xff,0x00,0x80
    db 0xff,0x00,0x00,0x00,0x00,0xff,0x00,0x80,0x00,0x00,0xff,0xff,0xff,0x00,0x00,0x00
    db 0x80,0x80,0x80,0xff,0x00,0xff,0x00,0x80,0x00,0x00,0xff,0xff
st_pal2_exp_end:
st_gray4:
    db 0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a,0x00,0x00,0x00,0x0d,0x49,0x48,0x44,0x52
    db 0x00,0x00,0x00,0x05,0x00,0x00,0x00,0x02,0x04,0x00,0x00,0x00,0x00,0x70,0xf1,0xa4
    db 0x80,0x00,0x00,0x00,0x02,0x74,0x52,0x4e,0x53,0x00,0x02,0x98,0x9d,0xac,0x14,0x00
    db 0x00,0x00,0x10,0x49,0x44,0x41,0x54,0x78,0xda,0x63,0x60,0x54,0x76,0x60,0xf8,0x77
    db 0x47,0x01,0x00,0x06,0xf3,0x02,0x5f,0x9d,0x57,0x3f,0x5f,0x00,0x00,0x00,0x00,0x49
    db 0x45,0x4e,0x44,0xae,0x42,0x60,0x82
st_gray4_end:
st_gray4_exp:
    db 0x00,0x00,0x00,0xff,0x11,0x11,0x11,0xff,0x22,0x22,0x22,0x00,0x33,0x33,0x33,0xff
    db 0x44,0x44,0x44,0xff,0xff,0xff,0xff,0xff,0xee,0xee,0xee,0xff,0xdd,0xdd,0xdd,0xff
    db 0xcc,0xcc,0xcc,0xff,0x22,0x22,0x22,0x00
st_gray4_exp_end:
st_rgb16:
    db 0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a,0x00,0x00,0x00,0x0d,0x49,0x48,0x44,0x52
    db 0x00,0x00,0x00,0x03,0x00,0x00,0x00,0x02,0x10,0x02,0x00,0x00,0x00,0x42,0x86,0x2d
    db 0x0e,0x00,0x00,0x00,0x2e,0x49,0x44,0x41,0x54,0x78,0xda,0x63,0x10,0x32,0x09,0xab
    db 0x98,0xb5,0xe7,0xff,0x7f,0x06,0x06,0x86,0xff,0x8c,0x4c,0xcc,0x2c,0xac,0x6c,0x0c
    db 0xab,0xcf,0xbe,0x67,0x54,0x76,0x6d,0x60,0x68,0x60,0x6c,0x60,0x02,0x8a,0xfe,0x67
    db 0x60,0x04,0x00,0xed,0xaa,0x0b,0xcf,0xe3,0x11,0x5c,0x36,0x00,0x00,0x00,0x00,0x49
    db 0x45,0x4e,0x44,0xae,0x42,0x60,0x82
st_rgb16_end:
st_rgb16_exp:
    db 0x12,0x56,0x9a,0xff,0xff,0x00,0x00,0xff,0x01,0x03,0x05,0xff,0xab,0xef,0x23,0xff
    db 0x80,0x80,0x80,0xff,0x00,0xff,0x00,0xff
st_rgb16_exp_end:
st_rgb8t:
    db 0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a,0x00,0x00,0x00,0x0d,0x49,0x48,0x44,0x52
    db 0x00,0x00,0x00,0x03,0x00,0x00,0x00,0x02,0x08,0x02,0x00,0x00,0x00,0x12,0x16,0xf1
    db 0x4d,0x00,0x00,0x00,0x06,0x74,0x52,0x4e,0x53,0x00,0x0a,0x00,0x14,0x00,0x1e,0xc5
    db 0x36,0x29,0xff,0x00,0x00,0x00,0x1b,0x49,0x44,0x41,0x54,0x78,0xda,0x63,0xe0,0x12
    db 0x91,0x63,0x64,0x62,0xfe,0xff,0xff,0x3f,0x03,0x97,0x88,0x3c,0x90,0xc3,0xc0,0xc0
    db 0x00,0x00,0x2b,0x57,0x03,0xb9,0x6e,0x31,0x58,0xe6,0x00,0x00,0x00,0x00,0x49,0x45
    db 0x4e,0x44,0xae,0x42,0x60,0x82
st_rgb8t_end:
st_rgb8t_exp:
    db 0x0a,0x14,0x1e,0x00,0x01,0x02,0x03,0xff,0xff,0xff,0xff,0xff,0x0a,0x14,0x1f,0xff
    db 0x0a,0x14,0x1e,0x00,0x00,0x00,0x00,0xff
st_rgb8t_exp_end:
st_badfilt:
    db 0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a,0x00,0x00,0x00,0x0d,0x49,0x48,0x44,0x52
    db 0x00,0x00,0x00,0x01,0x00,0x00,0x00,0x01,0x08,0x00,0x00,0x00,0x00,0x3a,0x7e,0x9b
    db 0x55,0x00,0x00,0x00,0x0a,0x49,0x44,0x41,0x54,0x78,0xda,0x63,0xad,0x06,0x00,0x00
    db 0x87,0x00,0x81,0x94,0xf2,0x99,0xe1,0x00,0x00,0x00,0x00,0x49,0x45,0x4e,0x44,0xae
    db 0x42,0x60,0x82
st_badfilt_end:
st_gray1:
    db 0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a,0x00,0x00,0x00,0x0d,0x49,0x48,0x44,0x52
    db 0x00,0x00,0x00,0x05,0x00,0x00,0x00,0x02,0x01,0x00,0x00,0x00,0x00,0xb8,0x11,0x2b
    db 0xf0,0x00,0x00,0x00,0x02,0x74,0x52,0x4e,0x53,0x00,0x00,0x76,0x93,0xcd,0x38,0x00
    db 0x00,0x00,0x0c,0x49,0x44,0x41,0x54,0x78,0xda,0x63,0x58,0xc1,0x10,0x00,0x00,0x02
    db 0x4c,0x00,0xf9,0xb0,0x6a,0xd0,0xd7,0x00,0x00,0x00,0x00,0x49,0x45,0x4e,0x44,0xae
    db 0x42,0x60,0x82
st_gray1_end:
st_gray1_exp:
    db 0xff,0xff,0xff,0xff,0x00,0x00,0x00,0x00,0xff,0xff,0xff,0xff,0x00,0x00,0x00,0x00
    db 0xff,0xff,0xff,0xff,0x00,0x00,0x00,0x00,0xff,0xff,0xff,0xff,0x00,0x00,0x00,0x00
    db 0xff,0xff,0xff,0xff,0x00,0x00,0x00,0x00
st_gray1_exp_end:
st_gray8:
    db 0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a,0x00,0x00,0x00,0x0d,0x49,0x48,0x44,0x52
    db 0x00,0x00,0x00,0x04,0x00,0x00,0x00,0x02,0x08,0x00,0x00,0x00,0x00,0x5a,0xc3,0x22
    db 0xbf,0x00,0x00,0x00,0x02,0x74,0x52,0x4e,0x53,0x00,0x4d,0x7e,0xfe,0xf0,0x15,0x00
    db 0x00,0x00,0x12,0x49,0x44,0x41,0x54,0x78,0xda,0x63,0x60,0xf0,0x6d,0xf8,0xcf,0xe0
    db 0xcb,0xc8,0xc4,0x0c,0x00,0x0d,0x2a,0x02,0x20,0xf6,0xc8,0x3e,0x28,0x00,0x00,0x00
    db 0x00,0x49,0x45,0x4e,0x44,0xae,0x42,0x60,0x82
st_gray8_end:
st_gray8_exp:
    db 0x00,0x00,0x00,0xff,0x4d,0x4d,0x4d,0x00,0x80,0x80,0x80,0xff,0xff,0xff,0xff,0xff
    db 0x4d,0x4d,0x4d,0x00,0x01,0x01,0x01,0xff,0x02,0x02,0x02,0xff,0x03,0x03,0x03,0xff
st_gray8_exp_end:
st_gray16:
    db 0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a,0x00,0x00,0x00,0x0d,0x49,0x48,0x44,0x52
    db 0x00,0x00,0x00,0x03,0x00,0x00,0x00,0x02,0x10,0x00,0x00,0x00,0x00,0xe8,0x8f,0xe5
    db 0x85,0x00,0x00,0x00,0x02,0x74,0x52,0x4e,0x53,0x12,0x34,0x2f,0xd3,0x49,0x5e,0x00
    db 0x00,0x00,0x16,0x49,0x44,0x41,0x54,0x78,0xda,0x63,0x10,0x32,0x59,0x7d,0x96,0xe1
    db 0x3f,0x83,0x90,0xe9,0xff,0xff,0x0c,0x0c,0x00,0x23,0x29,0x05,0x03,0x1d,0x34,0xa5
    db 0x6b,0x00,0x00,0x00,0x00,0x49,0x45,0x4e,0x44,0xae,0x42,0x60,0x82
st_gray16_end:
st_gray16_exp:
    db 0x12,0x12,0x12,0x00,0xab,0xab,0xab,0xff,0x00,0x00,0x00,0xff,0x12,0x12,0x12,0xff
    db 0xff,0xff,0xff,0xff,0x00,0x00,0x00,0xff
st_gray16_exp_end:
st_graya8:
    db 0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a,0x00,0x00,0x00,0x0d,0x49,0x48,0x44,0x52
    db 0x00,0x00,0x00,0x03,0x00,0x00,0x00,0x02,0x08,0x04,0x00,0x00,0x00,0x37,0x7d,0xae
    db 0x91,0x00,0x00,0x00,0x16,0x49,0x44,0x41,0x54,0x78,0xda,0x63,0xe0,0x12,0x91,0xd3
    db 0x30,0xb2,0x61,0x70,0x0b,0x88,0x4a,0xc9,0xab,0x00,0x00,0x0f,0x18,0x03,0x0d,0xb9
    db 0xb9,0xe8,0x64,0x00,0x00,0x00,0x00,0x49,0x45,0x4e,0x44,0xae,0x42,0x60,0x82
st_graya8_end:
st_graya8_exp:
    db 0x0a,0x0a,0x0a,0x14,0x1e,0x1e,0x1e,0x28,0x32,0x32,0x32,0x3c,0x46,0x46,0x46,0x50
    db 0x5a,0x5a,0x5a,0x64,0x6e,0x6e,0x6e,0x78
st_graya8_exp_end:
st_graya16:
    db 0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a,0x00,0x00,0x00,0x0d,0x49,0x48,0x44,0x52
    db 0x00,0x00,0x00,0x03,0x00,0x00,0x00,0x02,0x10,0x04,0x00,0x00,0x00,0x67,0xed,0x72
    db 0xd2,0x00,0x00,0x00,0x22,0x49,0x44,0x41,0x54,0x78,0xda,0x63,0x10,0x32,0x09,0xab
    db 0x58,0x7d,0xf6,0x3d,0x23,0xc3,0xff,0x06,0x06,0x86,0xff,0xff,0x19,0x18,0x18,0x99
    db 0x98,0x59,0x04,0x05,0x95,0x94,0x00,0x78,0x12,0x07,0x6a,0x00,0xc0,0x61,0x18,0x00
    db 0x00,0x00,0x00,0x49,0x45,0x4e,0x44,0xae,0x42,0x60,0x82
st_graya16_end:
st_graya16_exp:
    db 0x12,0x12,0x12,0x56,0xab,0xab,0xab,0xef,0x00,0x00,0x00,0x80,0xff,0xff,0xff,0x00
    db 0x01,0x01,0x01,0x03,0x11,0x11,0x11,0x22
st_graya16_exp_end:
st_rgba16:
    db 0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a,0x00,0x00,0x00,0x0d,0x49,0x48,0x44,0x52
    db 0x00,0x00,0x00,0x02,0x00,0x00,0x00,0x02,0x10,0x06,0x00,0x00,0x00,0x22,0x26,0xd1
    db 0x67,0x00,0x00,0x00,0x2b,0x49,0x44,0x41,0x54,0x78,0xda,0x63,0x10,0x32,0x09,0xab
    db 0x98,0xb5,0xe7,0xde,0x87,0xff,0xff,0x19,0x18,0x04,0x05,0x95,0x94,0x18,0x8c,0x8d
    db 0x5d,0x5c,0x42,0x43,0xd3,0xd2,0xca,0xcb,0x3b,0x3a,0x66,0xce,0x5c,0xb5,0x0a,0x00
    db 0xdf,0x38,0x0d,0x85,0xb7,0x78,0x92,0x18,0x00,0x00,0x00,0x00,0x49,0x45,0x4e,0x44
    db 0xae,0x42,0x60,0x82
st_rgba16_end:
st_rgba16_exp:
    db 0x12,0x56,0x9a,0xde,0xff,0x00,0x11,0x22,0x33,0x44,0x55,0x66,0x77,0x88,0x99,0xaa
st_rgba16_exp_end:
st_pal8:
    db 0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a,0x00,0x00,0x00,0x0d,0x49,0x48,0x44,0x52
    db 0x00,0x00,0x00,0x04,0x00,0x00,0x00,0x02,0x08,0x03,0x00,0x00,0x00,0x48,0x76,0x8d
    db 0x51,0x00,0x00,0x00,0x0f,0x50,0x4c,0x54,0x45,0x0a,0x14,0x1e,0x28,0x32,0x3c,0x46
    db 0x50,0x5a,0x64,0x6e,0x78,0x82,0x8c,0x96,0x0d,0x06,0xa3,0x92,0x00,0x00,0x00,0x03
    db 0x74,0x52,0x4e,0x53,0x00,0x01,0x02,0x0d,0x63,0x94,0xb3,0x00,0x00,0x00,0x12,0x49
    db 0x44,0x41,0x54,0x78,0xda,0x63,0x60,0x60,0x64,0x62,0x66,0x60,0x61,0x60,0x64,0x02
    db 0x00,0x00,0x46,0x00,0x0e,0x56,0x85,0xc3,0x7e,0x00,0x00,0x00,0x00,0x49,0x45,0x4e
    db 0x44,0xae,0x42,0x60,0x82
st_pal8_end:
st_pal8_exp:
    db 0x0a,0x14,0x1e,0x00,0x28,0x32,0x3c,0x01,0x46,0x50,0x5a,0x02,0x64,0x6e,0x78,0xff
    db 0x82,0x8c,0x96,0xff,0x0a,0x14,0x1e,0x00,0x28,0x32,0x3c,0x01,0x46,0x50,0x5a,0x02
st_pal8_exp_end:
st_split:
    db 0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a,0x00,0x00,0x00,0x0d,0x49,0x48,0x44,0x52
    db 0x00,0x00,0x00,0x06,0x00,0x00,0x00,0x04,0x08,0x06,0x00,0x00,0x00,0xad,0x04,0x4e
    db 0x43,0x00,0x00,0x00,0x07,0x49,0x44,0x41,0x54,0x78,0xda,0x0d,0xc9,0x31,0x0a,0x02
    db 0xe7,0xe9,0x19,0x1d,0x00,0x00,0x00,0x07,0x49,0x44,0x41,0x54,0x41,0x10,0x44,0xd1
    db 0xca,0x0c,0x84,0x41,0x3f,0x9c,0xa4,0x00,0x00,0x00,0x07,0x49,0x44,0x41,0x54,0x0d
    db 0x64,0x14,0x04,0x6d,0x14,0x17,0x4c,0x94,0x5b,0x5c,0x00,0x00,0x00,0x07,0x49,0x44
    db 0x41,0x54,0x6c,0x10,0x56,0x30,0x10,0x84,0x32,0xca,0xf0,0x92,0x5b,0x00,0x00,0x00
    db 0x07,0x49,0x44,0x41,0x54,0xf3,0x00,0x13,0x77,0x3c,0x87,0xfd,0x57,0xd7,0x12,0xce
    db 0x00,0x00,0x00,0x07,0x49,0x44,0x41,0x54,0xc7,0x72,0x5f,0xfa,0x24,0x89,0xa6,0xbf
    db 0x2e,0xb3,0xd1,0x00,0x00,0x00,0x07,0x49,0x44,0x41,0x54,0x0d,0xa9,0x09,0x6b,0x4f
    db 0xd7,0x89,0xd6,0x7e,0x4a,0x10,0x00,0x00,0x00,0x07,0x49,0x44,0x41,0x54,0xa1,0x1b
    db 0x52,0x6c,0x69,0xb1,0x23,0xea,0x07,0x3b,0x92,0x00,0x00,0x00,0x07,0x49,0x44,0x41
    db 0x54,0xe3,0x88,0xe3,0x42,0x8f,0x3b,0x23,0xa3,0x28,0x1e,0x55,0x00,0x00,0x00,0x07
    db 0x49,0x44,0x41,0x54,0x96,0x35,0x7c,0xa0,0xf9,0x4c,0x7a,0xb6,0xb9,0xca,0x83,0x00
    db 0x00,0x00,0x07,0x49,0x44,0x41,0x54,0xc6,0x7e,0xd0,0xfd,0x62,0xf8,0xb3,0xef,0x14
    db 0x3a,0xca,0x00,0x00,0x00,0x07,0x49,0x44,0x41,0x54,0x46,0x5d,0x69,0x95,0x64,0x3d
    db 0x71,0xc2,0x15,0xee,0x0c,0x00,0x00,0x00,0x07,0x49,0x44,0x41,0x54,0xbd,0xe9,0xf5
    db 0x65,0xd4,0x8f,0x3f,0x35,0x6e,0x53,0x47,0x00,0x00,0x00,0x04,0x49,0x44,0x41,0x54
    db 0x5c,0xa5,0x1e,0xd9,0x9f,0x05,0x9d,0x39,0x00,0x00,0x00,0x00,0x49,0x45,0x4e,0x44
    db 0xae,0x42,0x60,0x82
st_split_end:
st_split_exp:
    db 0x00,0x00,0x00,0xc8,0x14,0x00,0x07,0xc8,0x28,0x00,0x0e,0xc8,0x3c,0x00,0x15,0xc8
    db 0x50,0x00,0x1c,0xc8,0x64,0x00,0x23,0xc8,0x00,0x1e,0x0b,0xc8,0x14,0x1e,0x12,0xc8
    db 0x28,0x1e,0x19,0xc8,0x3c,0x1e,0x20,0xc8,0x50,0x1e,0x27,0xc8,0x64,0x1e,0x2e,0xc8
    db 0x00,0x3c,0x16,0xc8,0x14,0x3c,0x1d,0xc8,0x28,0x3c,0x24,0xc8,0x3c,0x3c,0x2b,0xc8
    db 0x50,0x3c,0x32,0xc8,0x64,0x3c,0x39,0xc8,0x00,0x5a,0x21,0xc8,0x14,0x5a,0x28,0xc8
    db 0x28,0x5a,0x2f,0xc8,0x3c,0x5a,0x36,0xc8,0x50,0x5a,0x3d,0xc8,0x64,0x5a,0x44,0xc8
st_split_exp_end:
st_bigpat:
    db 'AbCdEfGhIjKlMnOp'

section '.bss' writeable align 16
st_big_src:
    rb 131072
st_big_comp:
    rb 140000
st_big_out:
    rb 131072
st_src:
    rb ST_SRC_SIZE
st_comp:
    rb ST_COMP_SIZE
st_out:
    rb ST_OUT_SIZE
st_png:
    rb ST_PNG_SIZE
st_work:
    rb ST_WORK_SIZE
st_img:
    rb 4096
st_expected:
    rb 4096
st_row:
    rb 64
st_prev:
    rb 64
st_filtbuf:
    rb 64
st_outlen:
    rq 1
st_clen:
    rq 1
st_info:
    rb PNGI_SIZE
end if
