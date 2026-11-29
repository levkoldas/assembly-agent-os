; codec_jpeg.asm - JPEG decoder for the ITU-T T.81 Huffman processes.
;
; Scope: baseline (SOF0), extended sequential (SOF1, 8-bit) and progressive
; (SOF2, 8-bit) Huffman processes; 1, 3 or 4 components with sampling
; factors 1..4; interleaved and non-interleaved scans; restart intervals;
; JFIF/Adobe colour transforms; EXIF orientation reporting; output scaling
; by 1/2, 1/4 and 1/8 through reduced inverse DCTs.  Output is BGRA8888.
; The contract and record layouts are in codec_jpeg.inc.
;
; Algorithms and sources
;  * Syntax and decoding: ITU-T T.81 (09/92) Annex B (marker segments,
;    B.2.4.1 DQT, B.2.4.2 DHT, B.2.4.4 DRI, B.2.2 SOF, B.2.3 SOS, B.1.1.5
;    byte stuffing, restart markers), Annex C (Huffman table specification,
;    Figures C.1/C.2 code generation), F.2.2 (sequential decoding: DECODE,
;    RECEIVE, EXTEND, Figures F.15/F.16), G.2 (progressive decoding: DC
;    first/refinement, AC first with EOB runs, AC successive-approximation
;    refinement with correction bits), K.3 Tables K.3-K.6 (typical tables,
;    installed for undefined sequential table slots 0/1 as libjpeg-turbo
;    does for Motion-JPEG streams).
;  * Huffman decoding: 9-bit lookahead table (length, symbol) with the
;    canonical MAXCODE/VALPTR walk of Figure F.16 for longer codes, plus an
;    AC table decoding run, size and extended value in one lookup when code
;    and magnitude bits fit 9 bits (the stb_image fast_ac scheme); a 64-bit
;    MSB-first bit buffer refilled 8 bytes at a time when they hold no 0xFF,
;    otherwise bytewise with 0xFF00 unstuffing.  Bits taken past a marker or
;    the input end are zeros and reported as JPEG_E_DATA / JPEG_E_TRUNCATED
;    at the end of the interval or scan.
;  * Colour space selection (JFIF APP0 -> YCbCr, Adobe APP14 transform,
;    component-id guess) follows libjpeg-turbo jdapimin.c
;    default_decompress_parms; JFIF 1.02 (ECMA TR/98) and Adobe Technical
;    Note 5116 define the markers.  EXIF 2.32 / TIFF 6.0: IFD0 tag 0x0112.
;  * Inverse DCT: the libjpeg ISLOW integer algorithm (Loeffler, Ligtenberg
;    and Moschytz, "Practical fast 1-D DCT algorithms with 11
;    multiplications", ICASSP 1989; libjpeg-turbo jidctint.c, 13-bit
;    constants, PASS1_BITS 2).  The SIMD kernels evaluate the same integer
;    expressions with PMADDWD on coefficient pairs (rows g, g+4), so every
;    product and sum is formed exactly modulo 2^32.  Dequantisation is the
;    16-bit product (libjpeg-turbo's SIMD builds also keep 16-bit
;    multipliers), pass-1 results saturate to 16 bits and pass-2 results
;    saturate to -128..127 before the +128 level shift.  This equals
;    jidctint.c whenever dequantised coefficients fit 16 bits and samples
;    stay inside its range-limit window - all data of conforming 8-bit
;    encoders; other data get the modular result defined here.  The SSE2
;    kernel processes 4 columns per register and the AVX2 kernel 8; both
;    run the identical operation sequence and give identical bytes for
;    every input.  Coefficients are stored in a pair-interleaved block
;    layout (natural (row i, col j) at word (i and 3)*16 + 2*j + (i shr 2))
;    so pass 1 needs no shuffles.
;  * Scaled decoding: libjpeg-turbo jdmaster.c component DCT-size choice
;    (chroma is scaled up by the IDCT before upsampling is considered) and
;    jidctred.c reduced IDCTs (4x4, 2x2, 1x1) computed exactly with 64-bit
;    intermediates and the libjpeg post-IDCT range-limit table semantics.
;  * Upsampling: libjpeg-turbo jdsample.c method selection; "fancy"
;    triangle filters h2v1 (3/4, 1/4 with alternating +1/+2 rounding), h2v2
;    (9/16, 3/16, 3/16, 1/16 with +8/+7 rounding) and h1v2, with the edge
;    sample replicated at image borders (jdmainct.c context rows); box
;    replication for other integral ratios, narrow images and 1/8 scale.
;    Interior columns of h2v1/h2v2 run 8 at a time in SSE2.
;  * YCbCr -> RGB: libjpeg-turbo jdcolor.c 16-bit fixed-point tables
;    (FIX(1.402) etc.), computed inline, 8 pixels per SSE2 step with the
;    same integers.  YCCK -> CMYK as jdcolor.c ycck_cmyk_convert.
;    CMYK -> RGB treats data as Adobe-inverted CMYK (Skia SkJpegCodec
;    convention): channel = round(c * k / 255).
;
; Parallel decoding (the graph contract is in codec_jpeg.inc)
;  * Restart intervals (T.81 B.2.4.4, F.2.1.3): every interval starts with
;    a reset entropy decoder, so intervals decode independently once their
;    starts are known.  The scan's entropy-coded segment is walked once for
;    its markers (SSE2 search for 0xFF; FF00 stuffing and FF fill bytes
;    skipped with the same rule as the sequential decoder's RSTn search) and
;    up to JPEG_GROUPS groups of consecutive intervals, at least
;    JPEG_GROUP_BLOCKS blocks each, become independent nodes.  Each group
;    validates the RSTn markers inside and after it exactly as the serial
;    decoder does, so a stream fails iff its serial decode fails.  This is
;    the restart-marker parallelism of libjpeg-turbo's tjDecompress
;    "-restart" path and of parallel JPEG decoders (Weißenberger and
;    Schmidt, "Accelerating JPEG decompression on GPUs", HiPC 2021, which
;    also covers the self-synchronising alternative this decoder does not
;    need: it only splits where the bitstream itself resynchronises).
;  * Sequential single-scan streams with fewer than two groups (no restart
;    markers) cannot split the Huffman decode.  They run as a pipeline over
;    iMCU rows r (one MCU row; Vmax*8 luma lines): entropy node E(r)
;    decodes row r into slot r mod JPEG_RING of a coefficient row ring,
;    inverse-DCT node I(r) transforms the slot into the component planes,
;    output node O(r) upsamples and colour-converts the output lines of row
;    r.  Edges E(r) -> E(r+1) (one bitstream), E(r) -> I(r), I(r) ->
;    E(r+JPEG_RING) (slot reuse), I(r-1), I(r), I(r+1) -> O(r) (fancy
;    upsampling reads one plane row of each neighbour).  The serial
;    critical path is the entropy decode alone; libjpeg-turbo's buffered
;    image mode (jdcoefct.c) is the single-thread form of the same ring.
;  * Buffered images (progressive, or a sequential first scan without all
;    components) decode scan by scan into the whole coefficient buffer,
;    each scan as its groups; after EOI the I(r) and O(r) nodes run with
;    the same edges.
; Graph sizes, emitted into the work memory (two alternating buffers): at
; most 3 R + JPEG_GROUPS + 1 nodes and 7 R + 3 JPEG_GROUPS successor
; entries for R iMCU rows.  Span: the entropy decode of one group or of
; the whole scan (pipeline) plus one row of transform and output.
;
; Work memory (caller-owned, 64-byte aligned):
;   shared, JI_WORK[scale] bytes: the JD context (tables, latched
;   quantisers, graph state) + per component the IDCT output plane (blocks
;   x DCT size), + in buffered mode the int16 coefficient buffer of 128
;   bytes per block over the MCU-padded block grid, or in pipeline mode a
;   ring of JPEG_RING iMCU rows of coefficients (v blocks rows per
;   component), + the two graph buffers.  Restart-group decodes transform
;   MCU by MCU and need no coefficient memory.
;   per participant, JI_PART[scale] bytes: one entropy state, IDCT
;   scratch, 10 MCU blocks and one upsampled row per component.
; Time is linear in input bytes plus output pixels.

; Not provided: arithmetic coding, lossless and hierarchical processes,
; 12-bit samples, DNL-defined heights (JPEG_E_UNSUPPORTED), and libjpeg's
; optional inter-block smoothing of incompletely refined progressive
; coefficients (a complete progressive stream is unaffected by it).

format ELF64
use64

include 'lib/media/codec_jpeg.inc'
include 'lib/containers/dag.inc'

public jpeg_info
public jpeg_start
public jpeg_node

; ---------------------------------------------------------------------------
; Component record (CP_SIZE bytes, JD_COMP array)
; ---------------------------------------------------------------------------
CP_ID       = 0     ; u8 component identifier
CP_H        = 1     ; u8 horizontal sampling factor
CP_V        = 2     ; u8 vertical sampling factor
CP_TQ       = 3     ; u8 quantisation table selector
CP_TD       = 4     ; u8 DC table of the current scan
CP_TA       = 5     ; u8 AC table of the current scan
CP_LATCH    = 6     ; u8 1 once the quantiser is latched (first scan)
CP_UP       = 7     ; u8 upsampling method UP_*
CP_SSIZE    = 8     ; u32 IDCT output size (1, 2, 4, 8)
CP_HEXP     = 12    ; u32 UP_INT horizontal factor
CP_VEXP     = 16    ; u32 UP_INT vertical factor
CP_BW       = 20    ; u32 blocks across the component
CP_BH       = 24    ; u32 blocks down the component
CP_BWP      = 28    ; u32 coefficient-buffer blocks across (MCU padded)
CP_BHP      = 32    ; u32
CP_DW       = 36    ; u32 samples across after IDCT scaling
CP_DH       = 40    ; u32
CP_PSTRIDE  = 44    ; u32 plane stride (bytes)
CP_PLANE    = 48    ; u64 IDCT output plane
CP_COEF     = 56    ; u64 coefficient buffer (JDM_COEF) or ring (JDM_RING)
CP_INDEX    = 64    ; u8 component index (JE_LASTDC / JE_DELTA slot)
CP_IDCT     = 72    ; u64 inverse DCT routine
CP_PBYTES   = 88    ; u64 plane bytes (64-byte multiple)
CP_SIZE     = 96

UP_FULL     = 0
UP_H2V1     = 1     ; fancy h2v1
UP_H2V2     = 2     ; fancy h2v2
UP_H1V2     = 3     ; fancy h1v2
UP_INT      = 4     ; box replication by CP_HEXP x CP_VEXP

; ---------------------------------------------------------------------------
; Entropy decoder state (JE_SIZE bytes): the pipeline's one state in the
; context (JD_JE, owned by the E(r) chain), a group's in its participant
; work (JT_JE).
; ---------------------------------------------------------------------------
JE_BITS     = 0     ; u64 bit buffer, MSB first (r13 while decoding)
JE_POS      = 8     ; u64 next input byte (r15)
JE_NBITS    = 16    ; u32 valid bits (r14)
JE_ZBITS    = 20    ; u32 zero bits appended past a marker / input end
JE_ZEND     = 24    ; u32 1 when the zero fill came from the input end
JE_EOBRUN   = 28    ; u32
JE_LASTDC   = 32    ; i32[4] DC predictors by component index
JE_DELTA    = 48    ; i32[4] coefficient block-row offset by component
JE_TOGO     = 64    ; u32 MCUs left in the restart interval
JE_RST      = 68    ; u32 number of the next expected RSTn
JE_MX       = 72    ; u32 current MCU column
JE_MY       = 76    ; u32 current MCU row
JE_SIZE     = 128

; ---------------------------------------------------------------------------
; Participant work (JI_PART bytes, 64-byte aligned): JT_ROW holds one
; upsampled row (JD_ROWBYTES) per component.
; ---------------------------------------------------------------------------
JT_JE       = 0
JT_SCR      = 128   ; 256: IDCT scratch
JT_MCUBUF   = 384   ; 10 MCU blocks
JT_ROWP     = 1664  ; u64[4] component rows of the output line
JT_ROW      = 1728

JD_MCUBUF_BYTES = 10 * 128

if JT_MCUBUF + JD_MCUBUF_BYTES > JT_ROWP | JT_JE + JE_SIZE > JT_SCR
    err "codec_jpeg: JT layout"
end if

; ---------------------------------------------------------------------------
; Decoder context (JD_SIZE bytes at the 64-byte aligned work start; the JG
; graph header of codec_jpeg.inc comes first).  The first JD_HDR_SIZE bytes
; are all jpeg_info needs (kept on its stack).  Nodes read the context;
; the fields they write are named in their descriptions (JD_JE: E(r);
; JD_POS: the node decoding the scan's last MCU); every other field is
; written only by the begin and merge nodes, which run alone.
; ---------------------------------------------------------------------------
JD_SRC      = 32    ; u64 first input byte
JD_END      = 40    ; u64 one past the last input byte
JD_POS      = 48    ; u64 marker-parser cursor
JD_W        = 56    ; u32 frame width
JD_H        = 60    ; u32 frame height
JD_NCOMP    = 64    ; u32
JD_PROC     = 68    ; u32 JPEG_PROC_*
JD_HMAX     = 72    ; u32
JD_VMAX     = 76    ; u32
JD_MCUX     = 80    ; u32 interleaved MCUs across
JD_MCUY     = 84    ; u32 interleaved MCUs down = iMCU rows R
JD_RI       = 88    ; u32 restart interval (MCUs)
JD_FLAGS    = 92    ; u32 JDF_*
JD_ADOBE    = 96    ; u32 Adobe transform byte
JD_ORIENT   = 100   ; u32 EXIF orientation
JD_FIRSTNS  = 104   ; u32 components in the first scan
JD_CS       = 108   ; u32 JPEG_CS_*
JD_QDEF     = 112   ; u32 defined quantisation tables (bit t)
JD_HDEF     = 116   ; u32 defined Huffman tables (bit t: DC t, bit 4+t: AC t)
JD_SCALE    = 120   ; u32
JD_MIN      = 124   ; u32 min DCT scaled size (8 >> scale)
JD_OUTW     = 128   ; u32
JD_OUTH     = 132   ; u32
JD_SIMD     = 136   ; u32
JD_NS       = 140   ; u32 components in the current scan
JD_SS       = 144   ; u32 spectral selection start
JD_SE       = 148   ; u32 spectral selection end
JD_AH       = 152   ; u32
JD_AL       = 156   ; u32
JD_BLKN     = 160   ; u32 blocks per MCU
JD_COLS     = 164   ; u32 MCUs across the scan
JD_ROWS     = 168   ; u32 MCUs down the scan
JD_ROWBYTES = 172   ; u32 upsampled row buffer bytes
JD_DST      = 176   ; u64
JD_DSTR     = 184   ; u64 dst stride
JD_WBYTES   = 192   ; u64 caller work bytes
JD_BLOCKFN  = 200   ; u64 per-block entropy decoder of the scan
JD_SCOMP    = 208   ; u8[4] component indices of the scan
JD_MEMB     = 212   ; u8[10] component index per MCU block
JD_MBX      = 222   ; u8[10] block column inside the MCU
JD_MBY      = 232   ; u8[10] block row inside the MCU
JD_MBH      = 242   ; u8[10] MCU width in blocks for that component
JD_MBV      = 252   ; u8[10] MCU height in blocks
JD_TOTAL    = 264   ; u32 MCUs in the scan
JD_NINT     = 268   ; u32 restart intervals in the scan
JD_NGROUPS  = 272   ; u32 interval groups of the scan
JD_GSTAT    = 276   ; u32 status of the first unreachable group (walk)
JD_RPU      = 280   ; u32 scan MCU rows per iMCU row
JD_RING     = 284   ; u32 ring slots (JDM_RING), else 0
JD_MODE     = 288   ; u32 JDM_* coefficient storage
JD_STAGE    = 292   ; u32 JDS_* stage of the graph in flight
JD_PARTW    = 296   ; u64 participant work bytes
JD_GBYTES   = 304   ; u64 bytes of one graph buffer
JD_NMAX     = 312   ; u32 graph buffer capacity: nodes
JD_SMAX     = 316   ; u32 successor entries
JD_COMP     = 320   ; CP_SIZE * 4
JD_HDR_SIZE = 704
JD_QLATCH   = 704   ; 4 x 128: latched quantisers, block layout, per component
JD_QTAB     = 1216  ; 4 x 128: DQT tables, block layout
JD_JE       = 1728  ; JE_SIZE: the pipeline's entropy state
JD_GB       = 1856  ; u64[2] nodes, u64[2] successors, u64[2] remaining
JD_GSEL     = 1904  ; u32 graph buffer the next emission uses
JD_G0       = 1920  ; DAG_NODE + u32 remaining: the begin graph
JD_GSTART   = 1984  ; u64[JPEG_GROUPS] group starts (0: unreachable)
JD_HT       = 2496  ; 8 x HT_SIZE Huffman tables
JD_SIZE     = 22464

JPEG_GROUPS       = 64      ; most interval groups per scan
JPEG_GROUP_BLOCKS = 512     ; fewest blocks per group
JPEG_RING         = 4       ; coefficient ring slots (iMCU rows)

JDF_INFO    = 1     ; jpeg_info: tables are skipped, stop at the first SOS
JDF_SOF     = 2
JDF_JFIF    = 4
JDF_ADOBE   = 8
JDF_EXIF    = 16    ; first EXIF APP1 seen
JDF_ECS     = 32    ; cursor is inside entropy-coded data
JDF_BUF     = 64    ; coefficient-buffer mode
JDF_STARTED = 128   ; first scan set up

JDM_COEF    = 0     ; blocks decode into the coefficient buffer
JDM_FUSED   = 1     ; MCU buffer, transformed MCU by MCU (restart groups)
JDM_RING    = 2     ; blocks decode into the ring (pipeline)

JDS_BEGIN   = 0     ; the begin graph
JDS_SCAN    = 1     ; one buffered scan: groups, merge
JDS_GROUPS  = 2     ; single scan: groups, output rows, merge
JDS_PIPE    = 3     ; single scan: E/I/O pipeline, merge
JDS_FINAL   = 4     ; buffered image: I/O rows, merge

; Node kinds (DAG_NODE_KIND; DAG_NODE_ARG0 = group or iMCU row)
JN_BEGIN    = 0
JN_GROUP    = 1
JN_ENTROPY  = 2
JN_IDCT     = 3
JN_OUTPUT   = 4
JN_MERGE    = 5

JMF_FRESH   = 1     ; jd_mcus: state reset at the first MCU's interval start
JMF_END     = 2     ; jd_mcus: verify the RSTn after the last MCU

JD_R_EOI    = 255   ; jd_parse result: EOI reached

if JD_G0 + DAG_NODE_SIZE + 4 > JD_GSTART | JD_GSTART + 8 * JPEG_GROUPS > JD_HT | JD_JE + JE_SIZE > JD_GB
    err "codec_jpeg: JD layout"
end if
if JD_MBV + 10 > JD_TOTAL | JD_COMP + 4 * CP_SIZE <> JD_HDR_SIZE | JG_SIZE > JD_SRC
    err "codec_jpeg: JD header layout"
end if

; Huffman table (Annex C canonical code + lookahead)
HT_LOOKBITS = 9
HT_LOOK     = 0     ; u16[512]: (length << 8) | symbol, 0 = longer/invalid
HT_MAXC     = 1024  ; i32[17]: largest code of each length, -1 if none
HT_VOFF     = 1092  ; i32[17]: symbol index minus first code per length
HT_VAL      = 1160  ; u8[256]
HT_FAST     = 1472  ; i16[512] AC tables: (value << 8) | (run << 4) | bits
                    ; for code + magnitude bits <= 9 and -128 <= value <= 127,
                    ; 0 otherwise (stb_image fast_ac scheme)
HT_SIZE     = 2496

if JD_HT + 8 * HT_SIZE <> JD_SIZE
    err "codec_jpeg: JD_SIZE mismatch"
end if

; ---------------------------------------------------------------------------
; Bit-reader macros.  State: r13 = bit buffer (MSB first), r14d = valid
; bits, r15 = next input byte, r12 = context.
; ---------------------------------------------------------------------------
macro JD_NEEDBITS {
    local .ok
    cmp r14d, 32
    jae .ok
    call jd_fill
.ok:
}

; r8 = table -> eax symbol (jumps to fail on an invalid code).
; Requires >= 16 valid bits.  Clobbers rcx, rdx.
macro JD_HUFFDEC fail {
    local .slow, .done
    mov rax, r13
    shr rax, 64 - HT_LOOKBITS
    movzx eax, word [r8 + rax*2]
    cmp eax, 0x100
    jb .slow
    movzx ecx, ah
    shl r13, cl
    sub r14d, ecx
    movzx eax, al
    jmp .done
.slow:
    call jd_huff_slow
    test eax, eax
    js fail
.done:
}

; ecx = n (1..31) -> edx = next n bits (consumed).  Clobbers ecx.
macro JD_GETBITS {
    mov rdx, r13
    shl r13, cl
    sub r14d, ecx
    neg ecx
    shr rdx, cl
}

; eax = s (1..15) -> edx = EXTEND(RECEIVE(s)).  Clobbers ecx, r9.
macro JD_RECEIVE_EXTEND {
    local .pos
    mov ecx, eax
    JD_GETBITS
    lea ecx, [eax - 1]
    bt edx, ecx
    jc .pos
    mov ecx, eax
    mov r9d, -1
    shl r9d, cl
    lea edx, [rdx + r9 + 1]
.pos:
}

; reg32 -> saturated to 0..255.  Clobbers tmp.
macro JD_CLAMP reg, tmp {
    xor tmp, tmp
    test reg, reg
    cmovs reg, tmp
    mov tmp, 255
    cmp reg, tmp
    cmovg reg, tmp
}

section '.text' executable

; ===========================================================================
; jpeg_info(rdi=bytes, rsi=len, rdx=info) -> eax status
; ===========================================================================
jpeg_info:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, JD_HDR_SIZE + 8
    mov r12, rsp
    test rdi, rdi
    jz .args
    test rdx, rdx
    jz .args
    mov rbx, rdx
    mov r13, rdi
    mov r14, rsi
    mov rdi, r12
    mov ecx, JD_HDR_SIZE / 8
    xor eax, eax
    rep stosq
    mov [r12 + JD_SRC], r13
    mov [r12 + JD_POS], r13
    lea rax, [r13 + r14]
    mov [r12 + JD_END], rax
    mov dword [r12 + JD_FLAGS], JDF_INFO
    mov dword [r12 + JD_ORIENT], 1
    call jd_soi
    test eax, eax
    jnz .ret
    call jd_parse
    cmp eax, JD_R_EOI
    je .format
    test eax, eax
    jnz .ret
    call jd_prepare
    xor ebp, ebp
.scales:
    mov esi, ebp
    call jd_geometry
    jc .ret
    mov [rbx + JI_WORK + rbp*8], rax
    mov [rbx + JI_PART + rbp*4], edx
    inc ebp
    cmp ebp, 4
    jb .scales
    mov eax, [r12 + JD_W]
    mov [rbx + JI_WIDTH], eax
    mov eax, [r12 + JD_H]
    mov [rbx + JI_HEIGHT], eax
    mov eax, [r12 + JD_NCOMP]
    mov [rbx + JI_COMPONENTS], al
    mov eax, [r12 + JD_CS]
    mov [rbx + JI_COLOR], al
    mov eax, [r12 + JD_PROC]
    mov [rbx + JI_PROCESS], al
    mov eax, [r12 + JD_ORIENT]
    mov [rbx + JI_ORIENTATION], al
    xor eax, eax
    jmp .ret
.format:
    mov eax, JPEG_E_FORMAT
    jmp .ret
.args:
    mov eax, JPEG_E_ARGS
.ret:
    add rsp, JD_HDR_SIZE + 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ===========================================================================
; jpeg_start(rdi=work, rsi=work_bytes, rdx=bytes, rcx=len, r8=dst,
;            r9=dst_stride, [rsp+8]=scale, [rsp+16]=simd) -> eax status
; ===========================================================================
jpeg_start:
    mov eax, [rsp + 8]
    mov r10d, [rsp + 16]
    test rdi, rdi
    jz .args
    test dil, 63
    jnz .args
    test rdx, rdx
    jz .args
    test r8, r8
    jz .args
    cmp eax, 3
    ja .args
    cmp r10d, JPEG_SIMD_AVX2
    ja .args
    cmp rsi, JD_SIZE
    jb .work
    push r12
    mov r12, rdi
    mov r11, rcx
    push rax
    push rdx
    mov ecx, JD_SIZE / 8
    xor eax, eax
    rep stosq
    pop rdx
    pop rax
    mov [r12 + JD_SRC], rdx
    mov [r12 + JD_POS], rdx
    add rdx, r11
    mov [r12 + JD_END], rdx
    mov [r12 + JD_DST], r8
    mov [r12 + JD_DSTR], r9
    mov [r12 + JD_SCALE], eax
    mov [r12 + JD_SIMD], r10d
    mov [r12 + JD_WBYTES], rsi
    mov dword [r12 + JD_ORIENT], 1
    ; the begin graph: one JN_BEGIN node (zeroed record = kind 0, no edges)
    lea rax, [r12 + JD_G0]
    mov [r12 + JG_NODES], rax
    mov [r12 + JG_SUCC], rax
    add rax, DAG_NODE_SIZE
    mov [r12 + JG_REMAIN], rax
    mov dword [r12 + JG_NNODES], 1
    mov dword [r12 + JD_STAGE], JDS_BEGIN
    pop r12
    xor eax, eax
    ret
.work:
    mov eax, JPEG_E_WORK
    ret
.args:
    mov eax, JPEG_E_ARGS
    ret

; ===========================================================================
; jpeg_node(rdi=work, esi=node, rdx=participant work) -> eax status
; ===========================================================================
jpeg_node:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi
    mov rbx, rdx
    mov eax, esi
    shl rax, 5                               ; DAG_NODE_SIZE
    add rax, [r12 + JG_NODES]
    movzx ecx, word [rax + DAG_NODE_KIND]
    mov esi, [rax + DAG_NODE_ARG0]
    cmp ecx, JN_GROUP
    je .group
    cmp ecx, JN_ENTROPY
    je .entropy
    cmp ecx, JN_IDCT
    je .idct
    cmp ecx, JN_OUTPUT
    je .output
    cmp ecx, JN_MERGE
    je .merge
    call jd_begin
    jmp .ret
.group:
    call jd_group
    jmp .ret
.entropy:
    call jd_entropy
    jmp .ret
.idct:
    mov rdi, rbx
    call jd_idct_rows
    xor eax, eax
    jmp .ret
.output:
    mov rdi, rbx
    call jd_output_rows
    xor eax, eax
    jmp .ret
.merge:
    call jd_merge
.ret:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; jd_begin: headers up to the first SOS, geometry, work layout, then the
; first scan's graph.  -> eax status
; ---------------------------------------------------------------------------
jd_begin:
    call jd_soi
    test eax, eax
    jnz .ret
    call jd_parse
    cmp eax, JD_R_EOI
    je .format
    test eax, eax
    jnz .ret
    call jd_start
    test eax, eax
    jnz .ret
    or dword [r12 + JD_FLAGS], JDF_STARTED
    jmp jd_scan_plan
.format:
    mov eax, JPEG_E_FORMAT
.ret:
    ret

; ---------------------------------------------------------------------------
; jd_merge: last node of every graph after the begin graph.  After a scan:
; markers up to the next SOS (buffered mode: its graph) or EOI (buffered
; mode: the final transform/output graph; else done).  After the final
; graph: done.  -> eax status
; ---------------------------------------------------------------------------
jd_merge:
    cmp dword [r12 + JD_STAGE], JDS_FINAL
    je .finish
    or dword [r12 + JD_FLAGS], JDF_ECS
    call jd_parse
    cmp eax, JD_R_EOI
    je .eoi
    test eax, eax
    jnz .ret
    test dword [r12 + JD_FLAGS], JDF_BUF
    jz .format
    jmp jd_scan_plan
.eoi:
    test dword [r12 + JD_FLAGS], JDF_BUF
    jz .finish
    jmp jd_emit_final
.finish:
    mov dword [r12 + JG_NNODES], 0
    xor eax, eax
.ret:
    ret
.format:
    mov eax, JPEG_E_FORMAT
    ret

; jd_scan_plan: set up the scan just parsed and emit its graph -> eax status
jd_scan_plan:
    call jd_scan_setup
    test eax, eax
    jnz .ret
    mov eax, [r12 + JD_TOTAL]
    mov ecx, [r12 + JD_RI]
    mov edx, [r12 + JD_BLKN]
    call jd_groups
    mov [r12 + JD_NGROUPS], eax
    mov eax, 1
    mov ecx, [r12 + JD_RI]
    test ecx, ecx
    jz .nint
    mov eax, [r12 + JD_TOTAL]
    add eax, ecx
    dec eax
    xor edx, edx
    div ecx
.nint:
    mov [r12 + JD_NINT], eax
    mov eax, [r12 + JD_MODE]
    cmp eax, JDM_RING
    je jd_emit_pipe
    call jd_walk
    cmp dword [r12 + JD_MODE], JDM_FUSED
    je jd_emit_groups
    jmp jd_emit_scan
.ret:
    ret

; jd_groups(eax=MCUs, ecx=restart interval, edx=blocks per MCU) -> eax
; interval groups: min(intervals, ceil(blocks / JPEG_GROUP_BLOCKS),
; JPEG_GROUPS), at least 1 (one group when there are no restarts).
jd_groups:
    test ecx, ecx
    jz .one
    mov r8d, eax
    imul rdx, rax                            ; blocks
    add rdx, JPEG_GROUP_BLOCKS - 1
    shr rdx, 9                               ; / JPEG_GROUP_BLOCKS
    lea eax, [r8 + rcx - 1]
    mov r9, rdx
    xor edx, edx
    div ecx                                  ; intervals
    cmp rax, r9
    cmova rax, r9
    cmp eax, JPEG_GROUPS
    jbe .cap
    mov eax, JPEG_GROUPS
.cap:
    test eax, eax
    jnz .ret
.one:
    mov eax, 1
.ret:
    ret
if JPEG_GROUP_BLOCKS <> 1 shl 9
    err "codec_jpeg: jd_groups divides by shifting"
end if

; jd_grange(esi=group) -> eax first MCU, edx end MCU of the group: groups
; split the NINT intervals evenly, intervals are RI MCUs (the last may be
; shorter).
jd_grange:
    mov ecx, [r12 + JD_RI]
    test ecx, ecx
    jz .whole
    push rbx
    mov ebx, ecx
    mov eax, esi
    mul dword [r12 + JD_NINT]
    div dword [r12 + JD_NGROUPS]
    imul eax, ebx
    mov r8d, eax
    lea eax, [rsi + 1]
    mul dword [r12 + JD_NINT]
    div dword [r12 + JD_NGROUPS]
    imul eax, ebx
    mov edx, [r12 + JD_TOTAL]
    cmp eax, edx
    cmovb edx, eax
    mov eax, r8d
    pop rbx
    ret
.whole:
    xor eax, eax
    mov edx, [r12 + JD_TOTAL]
    ret

; jd_walk: the scan's restart-interval boundaries.  Interval i ends at the
; first marker after its start and must be followed by RST(i mod 8) - the
; sequential decoder's jd_restart search applied from the interval start
; (a marker is 0xFF followed by a byte other than 0x00 and 0xFF; FF00 pairs
; and FF fill bytes are skipped).  Records the start of each group's first
; interval in JD_GSTART; from the first bad boundary on, groups get 0 and
; JD_GSTAT its status (a lower group reports it when it reaches it).
jd_walk:
    push rbx
    push rbp
    push r13
    push r14
    push r15
    mov r8, [r12 + JD_POS]
    mov r9, [r12 + JD_END]
    mov [r12 + JD_GSTART], r8
    mov dword [r12 + JD_GSTAT], 0
    xor ebx, ebx                             ; interval
    mov ebp, 1                               ; group
    pcmpeqb xmm1, xmm1                       ; 0xFF bytes
.group:
    cmp ebp, [r12 + JD_NGROUPS]
    jae .done
    mov eax, ebp
    mul dword [r12 + JD_NINT]
    div dword [r12 + JD_NGROUPS]
    mov r13d, eax                            ; the group's first interval
.interval:
    cmp ebx, r13d
    jae .found
.scan:
    lea rax, [r8 + 16]
    cmp rax, r9
    ja .bytewise
    movdqu xmm0, [r8]
    pcmpeqb xmm0, xmm1
    pmovmskb eax, xmm0
    test eax, eax
    jnz .ff16
    add r8, 16
    jmp .scan
.ff16:
    bsf eax, eax
    add r8, rax
    jmp .ff
.bytewise:
    lea rax, [r8 + 1]
    cmp rax, r9
    jae .trunc
    cmp byte [r8], 0xFF
    je .ff
    inc r8
    jmp .bytewise
.ff:
    lea rax, [r8 + 1]
    cmp rax, r9
    jae .trunc
    movzx eax, byte [r8 + 1]
    test eax, eax
    jz .stuffed
    cmp eax, 0xFF
    je .fill
    mov ecx, ebx
    and ecx, 7
    add ecx, 0xD0
    cmp eax, ecx
    jne .data
    add r8, 2
    inc ebx
    jmp .interval
.stuffed:
    add r8, 2
    jmp .scan
.fill:
    inc r8
    jmp .scan
.found:
    mov [r12 + JD_GSTART + rbp*8], r8
    inc ebp
    jmp .group
.trunc:
    mov eax, JPEG_E_TRUNCATED
    jmp .bad
.data:
    mov eax, JPEG_E_DATA
.bad:
    mov [r12 + JD_GSTAT], eax
.clear:
    cmp ebp, [r12 + JD_NGROUPS]
    jae .done
    mov qword [r12 + JD_GSTART + rbp*8], 0
    inc ebp
    jmp .clear
.done:
    pop r15
    pop r14
    pop r13
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; Graph emission.  jd_gbuf selects the next buffer: r8 = nodes, r9 =
; successors, r10d = 0 (successor cursor), r11 = remaining.  jd_enode
; writes node rdi (kind ecx, arg edx, npred esi) with its successor list
; starting at the cursor; jd_esucc appends successor eax to node rdi.
; Nodes are written in index order and each node's successors right after
; it, so every list is contiguous.  jd_gdone(eax = nodes) publishes the
; graph in the JG header.
; ---------------------------------------------------------------------------
jd_gbuf:
    mov eax, [r12 + JD_GSEL]
    mov r8, [r12 + JD_GB + rax*8]
    mov r9, [r12 + JD_GB + 16 + rax*8]
    mov r11, [r12 + JD_GB + 32 + rax*8]
    xor eax, 1
    mov [r12 + JD_GSEL], eax
    xor r10d, r10d
    ret

jd_enode:
    mov [rdi + DAG_NODE_KIND], ecx           ; kind, flags 0
    mov [rdi + DAG_NODE_NPRED], esi
    mov [rdi + DAG_NODE_SUCC_OFF], r10d
    mov dword [rdi + DAG_NODE_NSUCC], 0
    mov edx, edx
    mov [rdi + DAG_NODE_ARG0], rdx
    mov qword [rdi + DAG_NODE_ARG1], 0
    ret

jd_esucc:
    mov [r9 + r10*4], eax
    inc r10d
    inc dword [rdi + DAG_NODE_NSUCC]
    ret

jd_gdone:
    mov [r12 + JG_NODES], r8
    mov [r12 + JG_SUCC], r9
    mov [r12 + JG_REMAIN], r11
    mov [r12 + JG_NNODES], eax
    mov [r12 + JG_NSUCC], r10d
    xor eax, eax
    ret

; Output row r's predecessor count among the transform rows r-1, r, r+1
; (R = JD_MCUY rows): eax = row -> eax.
macro JD_ONPRED {
    local .lo, .hi
    lea ecx, [rax + 1]
    mov edx, 1
    test eax, eax
    jz .lo
    inc edx
.lo:
    cmp ecx, [r12 + JD_MCUY]
    jae .hi
    inc edx
.hi:
    mov eax, edx
}

; jd_emit_scan: buffered scan - groups 0..G-1, merge G.
jd_emit_scan:
    push rbx
    push rbp
    call jd_gbuf
    xor ebx, ebx
.group:
    mov eax, ebx
    shl eax, 5
    lea rdi, [r8 + rax]
    mov ecx, JN_GROUP
    mov edx, ebx
    xor esi, esi
    call jd_enode
    mov eax, [r12 + JD_NGROUPS]
    call jd_esucc
    inc ebx
    cmp ebx, [r12 + JD_NGROUPS]
    jb .group
    mov eax, ebx
    shl eax, 5
    lea rdi, [r8 + rax]
    mov ecx, JN_MERGE
    xor edx, edx
    mov esi, ebx
    call jd_enode
    lea eax, [rbx + 1]
    mov dword [r12 + JD_STAGE], JDS_SCAN
    call jd_gdone
    pop rbp
    pop rbx
    ret

; jd_emit_groups: single scan with restart groups - groups 0..G-1 (each
; precedes the output rows next to its iMCU rows), output rows G..G+R-1,
; merge G+R.  The output rows' predecessor counts are gathered in the
; remaining array first.
jd_emit_groups:
    push rbx
    push rbp
    push r13
    push r14
    push r15
    call jd_gbuf
    mov ecx, [r12 + JD_MCUY]
    add ecx, [r12 + JD_NGROUPS]
    mov rdi, r11
    xor eax, eax
    rep stosd
    xor ebx, ebx                             ; group
.group:
    mov eax, ebx
    shl eax, 5
    lea rdi, [r8 + rax]
    mov ecx, JN_GROUP
    mov edx, ebx
    xor esi, esi
    call jd_enode
    mov rbp, rdi
    mov esi, ebx
    push r8
    call jd_grange
    pop r8
    ; iMCU rows [first MCU row / RPU, last MCU row / RPU], widened by one
    push rdx
    xor edx, edx
    div dword [r12 + JD_COLS]
    xor edx, edx
    div dword [r12 + JD_RPU]
    mov r13d, eax                            ; first row
    pop rax
    dec eax
    xor edx, edx
    div dword [r12 + JD_COLS]
    xor edx, edx
    div dword [r12 + JD_RPU]
    mov r14d, eax                            ; last row
    test r13d, r13d
    jz .lo
    dec r13d
.lo:
    inc r14d
    cmp r14d, [r12 + JD_MCUY]
    jb .row
    dec r14d
.row:
    mov eax, [r12 + JD_NGROUPS]
    add eax, r13d
    inc dword [r11 + rax*4]
    mov rdi, rbp
    call jd_esucc
    inc r13d
    cmp r13d, r14d
    jbe .row
    inc ebx
    cmp ebx, [r12 + JD_NGROUPS]
    jb .group
    xor r13d, r13d                           ; output row
.out:
    mov eax, ebx
    shl eax, 5
    lea rdi, [r8 + rax]
    mov ecx, JN_OUTPUT
    mov edx, r13d
    mov esi, [r11 + rbx*4]
    call jd_enode
    mov eax, [r12 + JD_NGROUPS]
    add eax, [r12 + JD_MCUY]
    call jd_esucc
    inc ebx
    inc r13d
    cmp r13d, [r12 + JD_MCUY]
    jb .out
    mov eax, ebx
    shl eax, 5
    lea rdi, [r8 + rax]
    mov ecx, JN_MERGE
    xor edx, edx
    mov esi, r13d
    call jd_enode
    lea eax, [rbx + 1]
    mov dword [r12 + JD_STAGE], JDS_GROUPS
    call jd_gdone
    pop r15
    pop r14
    pop r13
    pop rbp
    pop rbx
    ret

; Pipeline indices for R rows: E(r) = r ? 3r - 1 : 0, I(r) = E(r) + 1,
; O(r) = r < R - 1 ? 3r + 4 : 3R - 1, merge 3R - emitted as E0 I0, then
; per r >= 1 E(r) I(r) O(r-1), then O(R-1) and the merge.
macro JD_PIDX_E reg, row {
    local .z
    xor reg, reg
    test row, row
    jz .z
    lea reg, [row + row*2 - 1]
.z:
}

; jd_emit_pipe: single scan without restart groups (JDM_RING).
jd_emit_pipe:
    push rbx
    push rbp
    push r13
    push r14
    push r15
    ; the chain's entropy state starts at the scan data
    lea rdi, [r12 + JD_JE]
    mov ecx, JE_SIZE / 8
    xor eax, eax
    rep stosq
    mov rax, [r12 + JD_POS]
    mov [r12 + JD_JE + JE_POS], rax
    call jd_gbuf
    mov r15d, [r12 + JD_MCUY]                ; R
    xor ebx, ebx                             ; r
.row:
    ; E(r): preds E(r-1), I(r-K); succs E(r+1), I(r)
    JD_PIDX_E eax, ebx
    shl eax, 5
    lea rdi, [r8 + rax]
    xor esi, esi
    test ebx, ebx
    jz .e_p1
    inc esi
.e_p1:
    cmp ebx, [r12 + JD_RING]
    jb .e_p2
    inc esi
.e_p2:
    mov ecx, JN_ENTROPY
    mov edx, ebx
    call jd_enode
    lea r13d, [rbx + 1]
    cmp r13d, r15d
    jae .e_s1
    JD_PIDX_E eax, r13d
    call jd_esucc
.e_s1:
    JD_PIDX_E eax, ebx
    inc eax
    call jd_esucc
    ; I(r): pred E(r); succs E(r+K), O(r-1), O(r), O(r+1)
    add rdi, DAG_NODE_SIZE
    mov ecx, JN_IDCT
    mov edx, ebx
    mov esi, 1
    call jd_enode
    mov r13d, ebx
    add r13d, [r12 + JD_RING]
    cmp r13d, r15d
    jae .i_s1
    JD_PIDX_E eax, r13d
    call jd_esucc
.i_s1:
    lea r13d, [rbx - 1]
    test ebx, ebx
    jz .i_s2
    call .oidx
    call jd_esucc
.i_s2:
    mov r13d, ebx
    call .oidx
    call jd_esucc
    lea r13d, [rbx + 1]
    cmp r13d, r15d
    jae .i_s4
    call .oidx
    call jd_esucc
.i_s4:
    ; O(r-1) follows E(r), I(r)
    test ebx, ebx
    jz .next
    add rdi, DAG_NODE_SIZE
    lea r13d, [rbx - 1]
    call .onode
.next:
    inc ebx
    cmp ebx, r15d
    jb .row
    lea eax, [r15 + r15*2 - 1]
    shl eax, 5
    lea rdi, [r8 + rax]
    lea r13d, [r15 - 1]
    call .onode
    add rdi, DAG_NODE_SIZE
    mov ecx, JN_MERGE
    xor edx, edx
    mov esi, r15d
    call jd_enode
    lea eax, [r15 + r15*2 + 1]
    mov dword [r12 + JD_STAGE], JDS_PIPE
    call jd_gdone
    pop r15
    pop r14
    pop r13
    pop rbp
    pop rbx
    ret
; r13d = row -> eax O(row)
.oidx:
    lea eax, [r15 + r15*2 - 1]
    lea ecx, [r13 + 1]
    cmp ecx, r15d
    jae .oidx_last
    lea eax, [r13 + r13*2 + 4]
.oidx_last:
    ret
; node rdi = O(r13d): succ merge 3R
.onode:
    mov eax, r13d
    JD_ONPRED
    mov esi, eax
    mov ecx, JN_OUTPUT
    mov edx, r13d
    call jd_enode
    lea eax, [r15 + r15*2]
    jmp jd_esucc

; jd_emit_final: buffered image after EOI - I(r) = r, O(r) = R + r, merge
; 2R.
jd_emit_final:
    push rbx
    push r15
    sub rsp, 8
    call jd_gbuf
    mov r15d, [r12 + JD_MCUY]
    xor ebx, ebx
.idct:
    mov eax, ebx
    shl eax, 5
    lea rdi, [r8 + rax]
    mov ecx, JN_IDCT
    mov edx, ebx
    xor esi, esi
    call jd_enode
    test ebx, ebx
    jz .s1
    lea eax, [r15 + rbx - 1]
    call jd_esucc
.s1:
    lea eax, [r15 + rbx]
    call jd_esucc
    lea eax, [rbx + 1]
    cmp eax, r15d
    jae .s3
    lea eax, [r15 + rbx + 1]
    call jd_esucc
.s3:
    inc ebx
    cmp ebx, r15d
    jb .idct
    xor ebx, ebx
.out:
    lea eax, [r15 + rbx]
    shl eax, 5
    lea rdi, [r8 + rax]
    mov eax, ebx
    JD_ONPRED
    mov esi, eax
    mov ecx, JN_OUTPUT
    mov edx, ebx
    call jd_enode
    lea eax, [r15 + r15]
    call jd_esucc
    inc ebx
    cmp ebx, r15d
    jb .out
    lea eax, [r15 + r15]
    shl eax, 5
    lea rdi, [r8 + rax]
    mov ecx, JN_MERGE
    xor edx, edx
    mov esi, r15d
    call jd_enode
    lea eax, [r15 + r15 + 1]
    mov dword [r12 + JD_STAGE], JDS_FINAL
    call jd_gdone
    add rsp, 8
    pop r15
    pop rbx
    ret

; ---------------------------------------------------------------------------
; Decode nodes (rbx = participant work)
; ---------------------------------------------------------------------------

; jd_group(esi=group): a fresh entropy state at the group's first interval,
; MCUs of its intervals, then the RSTn after its last interval.
jd_group:
    lea rbp, [rbx + JT_JE]
    mov rax, [r12 + JD_GSTART + rsi*8]
    test rax, rax
    jz .unreachable
    mov rdi, rbp
    mov ecx, JE_SIZE / 8
    mov rdx, rax
    xor eax, eax
    rep stosq
    mov [rbp + JE_POS], rdx
    call jd_grange
    mov esi, eax
    mov rdi, rbx
    mov ecx, JMF_FRESH or JMF_END
    jmp jd_mcus
.unreachable:
    mov eax, [r12 + JD_GSTAT]
    ret

; jd_entropy(esi=row): E(r) of the pipeline - scan MCU rows [r * RPU,
; (r+1) * RPU) into ring slot r mod JD_RING with the chain's state.
jd_entropy:
    lea rbp, [r12 + JD_JE]
    mov r13d, esi
    mov eax, esi
    xor edx, edx
    div dword [r12 + JD_RING]
    sub edx, r13d                            ; slot - r
    lea r8, [r12 + JD_COMP]
    xor ecx, ecx
.delta:
    movzx eax, byte [r8 + CP_V]
    imul eax, edx
    mov [rbp + JE_DELTA + rcx*4], eax
    add r8, CP_SIZE
    inc ecx
    cmp ecx, [r12 + JD_NCOMP]
    jb .delta
    mov eax, r13d
    imul eax, [r12 + JD_RPU]
    mov edx, eax
    add edx, [r12 + JD_RPU]
    cmp edx, [r12 + JD_ROWS]
    cmova edx, [r12 + JD_ROWS]
    imul eax, [r12 + JD_COLS]
    imul edx, [r12 + JD_COLS]
    mov esi, eax
    xor ecx, ecx
    test r13d, r13d
    jnz .go
    mov ecx, JMF_FRESH
.go:
    mov rdi, rbx
    jmp jd_mcus

; ---------------------------------------------------------------------------
; jd_soi: the stream must start with SOI.  -> eax status
; ---------------------------------------------------------------------------
jd_soi:
    mov rsi, [r12 + JD_POS]
    mov rdx, [r12 + JD_END]
    lea rax, [rsi + 2]
    cmp rax, rdx
    ja .format
    cmp word [rsi], 0xD8FF
    jne .format
    mov [r12 + JD_POS], rax
    xor eax, eax
    ret
.format:
    mov eax, JPEG_E_FORMAT
    ret

; ---------------------------------------------------------------------------
; jd_marker -> CF=0: eax marker code; CF=1: eax status.  Outside entropy
; data the next byte must be 0xFF (fill bytes 0xFF allowed); after a scan
; the remaining entropy-coded bytes are skipped up to the marker.
; ---------------------------------------------------------------------------
jd_marker:
    mov rsi, [r12 + JD_POS]
    mov rdx, [r12 + JD_END]
.find:
    lea rax, [rsi + 1]
    cmp rax, rdx
    jae .trunc
    cmp byte [rsi], 0xFF
    je .ff
    test dword [r12 + JD_FLAGS], JDF_ECS
    jz .format
    inc rsi
    jmp .find
.ff:
    movzx eax, byte [rsi + 1]
    cmp eax, 0xFF
    je .fill
    test eax, eax
    jz .stuffed
    add rsi, 2
    mov [r12 + JD_POS], rsi
    and dword [r12 + JD_FLAGS], not JDF_ECS
    clc
    ret
.fill:
    inc rsi
    jmp .find
.stuffed:
    test dword [r12 + JD_FLAGS], JDF_ECS
    jz .format
    add rsi, 2
    jmp .find
.trunc:
    mov eax, JPEG_E_TRUNCATED
    stc
    ret
.format:
    mov eax, JPEG_E_FORMAT
    stc
    ret

; ---------------------------------------------------------------------------
; jd_segment -> CF=0: rsi payload, ecx payload bytes (cursor moved past
; the segment); CF=1: eax status.
; ---------------------------------------------------------------------------
jd_segment:
    mov rsi, [r12 + JD_POS]
    mov rdx, [r12 + JD_END]
    lea rax, [rsi + 2]
    cmp rax, rdx
    ja .trunc
    movzx ecx, word [rsi]
    xchg cl, ch
    cmp ecx, 2
    jb .format
    lea rax, [rsi + rcx]
    cmp rax, rdx
    ja .trunc
    mov [r12 + JD_POS], rax
    add rsi, 2
    sub ecx, 2
    clc
    ret
.trunc:
    mov eax, JPEG_E_TRUNCATED
    stc
    ret
.format:
    mov eax, JPEG_E_FORMAT
    stc
    ret

; ---------------------------------------------------------------------------
; jd_parse: processes marker segments until SOS (eax 0, scan header in the
; context), EOI (eax JD_R_EOI) or an error (eax status).
; ---------------------------------------------------------------------------
jd_parse:
.next:
    call jd_marker
    jc .ret
    cmp eax, 0xC0
    je .sof
    cmp eax, 0xC1
    je .sof
    cmp eax, 0xC2
    je .sof
    cmp eax, 0xC4
    je .dht
    cmp eax, 0xCC
    je .skip                        ; DAC: arithmetic conditioning only
    cmp eax, 0xD9
    je .eoi
    cmp eax, 0xDA
    je .sos
    cmp eax, 0xDB
    je .dqt
    cmp eax, 0xDD
    je .dri
    cmp eax, 0xE0
    je .app0
    cmp eax, 0xE1
    je .app1
    cmp eax, 0xEE
    je .app14
    cmp eax, 0xFE
    je .skip
    cmp eax, 0xE2
    jb .other
    cmp eax, 0xEF
    jbe .skip
.other:
    cmp eax, 0xC3
    jb .format
    cmp eax, 0xCF
    jbe .unsupported                ; SOF3, SOF5-7, JPG, SOF9-11, SOF13-15
    cmp eax, 0xDC
    je .unsupported                 ; DNL
    cmp eax, 0xDE
    je .unsupported                 ; DHP
    cmp eax, 0xDF
    je .unsupported                 ; EXP
.format:
    mov eax, JPEG_E_FORMAT
.ret:
    ret
.unsupported:
    mov eax, JPEG_E_UNSUPPORTED
    ret
.eoi:
    mov eax, JD_R_EOI
    ret
.sos:
    jmp jd_sos
.sof:
    call jd_sof
    jmp .done
.dht:
    call jd_dht
    jmp .done
.dqt:
    call jd_dqt
    jmp .done
.dri:
    call jd_dri
    jmp .done
.app0:
    call jd_app0
    jmp .done
.app1:
    call jd_app1
    jmp .done
.app14:
    call jd_app14
    jmp .done
.skip:
    call jd_segment
    jc .ret
    xor eax, eax
.done:
    test eax, eax
    jz .next
    ret

; ---------------------------------------------------------------------------
; jd_sof(eax=marker) -> eax status.  B.2.2 frame header.
; ---------------------------------------------------------------------------
jd_sof:
    push rbx
    test dword [r12 + JD_FLAGS], JDF_SOF
    jnz .format
    sub eax, 0xC0
    mov [r12 + JD_PROC], eax
    call jd_segment
    jc .ret
    cmp ecx, 6
    jb .format
    movzx eax, byte [rsi + 5]                ; Nf
    lea edx, [rax + rax*2 + 6]
    cmp ecx, edx
    jne .format
    test eax, eax
    jz .format
    cmp byte [rsi], 8
    jne .unsupported
    movzx edx, word [rsi + 1]
    xchg dl, dh
    test edx, edx
    jz .unsupported                          ; height by DNL
    mov [r12 + JD_H], edx
    movzx edx, word [rsi + 3]
    xchg dl, dh
    test edx, edx
    jz .format
    mov [r12 + JD_W], edx
    cmp eax, 1
    je .ncomp_ok
    cmp eax, 3
    je .ncomp_ok
    cmp eax, 4
    jne .unsupported
.ncomp_ok:
    mov [r12 + JD_NCOMP], eax
    xor ecx, ecx
    lea rbx, [r12 + JD_COMP]
    mov dword [r12 + JD_HMAX], 1
    mov dword [r12 + JD_VMAX], 1
.comp:
    movzx edx, byte [rsi + 6]
    mov [rbx + CP_ID], dl
    mov [rbx + CP_INDEX], cl
    movzx edx, byte [rsi + 7]
    mov r8d, edx
    shr r8d, 4
    and edx, 15
    lea r9d, [r8 - 1]
    cmp r9d, 3
    ja .format
    lea r9d, [rdx - 1]
    cmp r9d, 3
    ja .format
    mov [rbx + CP_H], r8b
    mov [rbx + CP_V], dl
    cmp r8d, [r12 + JD_HMAX]
    jbe .hm
    mov [r12 + JD_HMAX], r8d
.hm:
    cmp edx, [r12 + JD_VMAX]
    jbe .vm
    mov [r12 + JD_VMAX], edx
.vm:
    movzx edx, byte [rsi + 8]
    cmp edx, 3
    ja .format
    mov [rbx + CP_TQ], dl
    add rsi, 3
    add rbx, CP_SIZE
    inc ecx
    cmp ecx, eax
    jb .comp
    ; MCU grid: ceil(W / (8*Hmax)) x ceil(H / (8*Vmax))
    mov ecx, [r12 + JD_HMAX]
    shl ecx, 3
    mov eax, [r12 + JD_W]
    add eax, ecx
    dec eax
    xor edx, edx
    div ecx
    mov [r12 + JD_MCUX], eax
    mov ecx, [r12 + JD_VMAX]
    shl ecx, 3
    mov eax, [r12 + JD_H]
    add eax, ecx
    dec eax
    xor edx, edx
    div ecx
    mov [r12 + JD_MCUY], eax
    or dword [r12 + JD_FLAGS], JDF_SOF
    xor eax, eax
.ret:
    pop rbx
    ret
.format:
    mov eax, JPEG_E_FORMAT
    pop rbx
    ret
.unsupported:
    mov eax, JPEG_E_UNSUPPORTED
    pop rbx
    ret

; ---------------------------------------------------------------------------
; jd_dqt -> eax status.  B.2.4.1; tables stored in block layout.
; ---------------------------------------------------------------------------
jd_dqt:
    call jd_segment
    jc .ret
    test dword [r12 + JD_FLAGS], JDF_INFO
    jnz .ok
    lea r10, [jd_zzoff]
.table:
    test ecx, ecx
    jz .ok
    movzx eax, byte [rsi]
    mov edx, eax
    shr edx, 4                               ; precision
    and eax, 15
    cmp eax, 3
    ja .format
    cmp edx, 1
    ja .format
    mov r8d, edx
    inc r8d
    shl r8d, 6
    inc r8d                                  ; bytes of this table
    cmp r8d, ecx
    ja .format
    sub ecx, r8d
    bts dword [r12 + JD_QDEF], eax
    shl eax, 7
    lea rdi, [r12 + JD_QTAB + rax]
    inc rsi
    xor r9d, r9d
.entry:
    test edx, edx
    jnz .wide
    movzx eax, byte [rsi]
    inc rsi
    jmp .store
.wide:
    movzx eax, word [rsi]
    xchg al, ah
    add rsi, 2
.store:
    movzx r11d, byte [r10 + r9]
    mov [rdi + r11], ax
    inc r9d
    cmp r9d, 64
    jb .entry
    jmp .table
.ok:
    xor eax, eax
.ret:
    ret
.format:
    mov eax, JPEG_E_FORMAT
    ret

; ---------------------------------------------------------------------------
; jd_dht -> eax status.  B.2.4.2.
; ---------------------------------------------------------------------------
jd_dht:
    push rbx
    push rbp
    call jd_segment
    jc .ret
    test dword [r12 + JD_FLAGS], JDF_INFO
    jnz .ok
    mov rbx, rsi
    mov ebp, ecx
.table:
    cmp ebp, 16
    jbe .end
    movzx eax, byte [rbx]
    mov ecx, eax
    shr ecx, 4                               ; class
    and eax, 15
    cmp ecx, 1
    ja .format
    cmp eax, 3
    ja .format
    lea ecx, [rax + rcx*4]
    lea rsi, [rbx + 1]
    lea edx, [rbp - 1]
    call jd_huff_build
    test eax, eax
    jnz .ret
    inc edx
    add rbx, rdx
    sub ebp, edx
    jmp .table
.end:
    test ebp, ebp
    jnz .format
.ok:
    xor eax, eax
.ret:
    pop rbp
    pop rbx
    ret
.format:
    mov eax, JPEG_E_FORMAT
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; jd_huff_build(rsi=counts[16] then symbols, edx=bytes available,
;               ecx=slot 0-3 DC / 4-7 AC) -> eax status, edx bytes used.
; Annex C Figures C.1/C.2 code assignment with libjpeg's validity rules
; (no code of all ones; DC symbols <= 15), F.15 MAXCODE/VALPTR, and the
; 9-bit lookahead table.
; ---------------------------------------------------------------------------
jd_huff_build:
    push rbx
    push rbp
    push r12
    imul eax, ecx, HT_SIZE
    lea rbx, [r12 + JD_HT + rax]
    mov r11d, ecx
    xor eax, eax
    xor ecx, ecx
.sum:
    movzx r8d, byte [rsi + rcx]
    add eax, r8d
    inc ecx
    cmp ecx, 16
    jb .sum
    cmp eax, 256
    ja .bad
    lea ecx, [rax + 16]
    cmp ecx, edx
    ja .bad
    mov ebp, eax
    cmp r11d, 4
    jae .values
    xor ecx, ecx
.dcv:
    cmp ecx, ebp
    jae .values
    cmp byte [rsi + 16 + rcx], 15
    ja .bad
    inc ecx
    jmp .dcv
.values:
    lea rdi, [rbx + HT_LOOK]
    mov ecx, 1024 / 8
    xor eax, eax
    rep stosq
    xor ecx, ecx
.cv:
    cmp ecx, ebp
    jae .codes
    mov al, [rsi + 16 + rcx]
    mov [rbx + HT_VAL + rcx], al
    inc ecx
    jmp .cv
.codes:
    xor r8d, r8d                             ; code
    xor r9d, r9d                             ; symbol index p
    mov r10d, 1                              ; length l
.len:
    movzx edi, byte [rsi + r10 - 1]
    mov eax, r9d
    sub eax, r8d
    mov [rbx + HT_VOFF + r10*4], eax
    mov dword [rbx + HT_MAXC + r10*4], -1
    test edi, edi
    jz .check
.sym:
    mov ecx, r10d
    mov eax, 1
    shl eax, cl
    cmp r8d, eax
    jae .bad                                 ; code does not fit in l bits
    cmp r10d, HT_LOOKBITS
    ja .nolook
    mov ecx, HT_LOOKBITS
    sub ecx, r10d
    mov eax, r8d
    shl eax, cl                              ; first lookahead entry
    mov edx, 1
    shl edx, cl                              ; entries
    movzx r12d, byte [rbx + HT_VAL + r9]
    mov ecx, r10d
    shl ecx, 8
    or ecx, r12d
.fill:
    mov [rbx + HT_LOOK + rax*2], cx
    inc eax
    dec edx
    jnz .fill
.nolook:
    inc r8d
    inc r9d
    dec edi
    jnz .sym
    lea eax, [r8 - 1]
    mov [rbx + HT_MAXC + r10*4], eax
.check:
    mov ecx, r10d
    mov eax, 1
    shl eax, cl
    cmp r8d, eax
    jae .bad                                 ; all-ones code used
    shl r8d, 1
    inc r10d
    cmp r10d, 16
    jbe .len
    ; AC fast table: one 9-bit lookup decodes run, size and the extended
    ; value when the code and its magnitude bits fit the lookahead.
    cmp r11d, 4
    jb .fast_done
    xor r9d, r9d                             ; prefix
.fast:
    xor r10d, r10d                           ; entry
    movzx eax, word [rbx + HT_LOOK + r9*2]
    test eax, eax
    jz .fast_store
    movzx edi, ah                            ; code length
    movzx ecx, al
    mov r8d, ecx
    shr r8d, 4                               ; run
    and ecx, 15                              ; size
    jz .fast_store
    mov esi, ecx
    add edi, ecx                             ; code + magnitude bits
    cmp edi, HT_LOOKBITS
    ja .fast_store
    mov eax, r9d
    mov ecx, HT_LOOKBITS
    sub ecx, edi
    shr eax, cl
    mov ecx, esi
    mov edx, 1
    shl edx, cl
    dec edx
    and eax, edx                             ; magnitude bits
    lea ecx, [rsi - 1]
    bt eax, ecx
    jc .fast_pos
    sub eax, edx                             ; EXTEND: bits - (2^s - 1)
.fast_pos:
    lea ecx, [rax + 128]
    cmp ecx, 255
    ja .fast_store
    shl eax, 8
    shl r8d, 4
    or eax, r8d
    or eax, edi
    mov r10d, eax
.fast_store:
    mov [rbx + HT_FAST + r9*2], r10w
    inc r9d
    cmp r9d, 1 shl HT_LOOKBITS
    jb .fast
.fast_done:
    pop r12
    bts dword [r12 + JD_HDEF], r11d
    lea edx, [rbp + 16]
    xor eax, eax
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, JPEG_E_FORMAT
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; jd_dri -> eax status.  B.2.4.4.
; ---------------------------------------------------------------------------
jd_dri:
    call jd_segment
    jc .ret
    cmp ecx, 2
    jne .format
    movzx eax, word [rsi]
    xchg al, ah
    mov [r12 + JD_RI], eax
    xor eax, eax
.ret:
    ret
.format:
    mov eax, JPEG_E_FORMAT
    ret

; ---------------------------------------------------------------------------
; APP0 (JFIF), APP14 (Adobe), APP1 (EXIF orientation) -> eax status
; ---------------------------------------------------------------------------
jd_app0:
    call jd_segment
    jc .ret
    cmp ecx, 14
    jb .ok
    cmp dword [rsi], 'JFIF'
    jne .ok
    cmp byte [rsi + 4], 0
    jne .ok
    or dword [r12 + JD_FLAGS], JDF_JFIF
.ok:
    xor eax, eax
.ret:
    ret

jd_app14:
    call jd_segment
    jc .ret
    cmp ecx, 12
    jb .ok
    cmp dword [rsi], 'Adob'
    jne .ok
    cmp byte [rsi + 4], 'e'
    jne .ok
    movzx eax, byte [rsi + 11]
    mov [r12 + JD_ADOBE], eax
    or dword [r12 + JD_FLAGS], JDF_ADOBE
.ok:
    xor eax, eax
.ret:
    ret

; The first APP1 carrying an EXIF header decides the orientation: IFD0
; entry 0x0112 of type SHORT, count 1, value 1..8.
jd_app1:
    call jd_segment
    jc .ret
    test dword [r12 + JD_FLAGS], JDF_EXIF
    jnz .ok
    cmp ecx, 14
    jb .ok
    cmp dword [rsi], 'Exif'
    jne .ok
    cmp word [rsi + 4], 0
    jne .ok
    or dword [r12 + JD_FLAGS], JDF_EXIF
    add rsi, 6                               ; TIFF header
    sub ecx, 6
    xor r8d, r8d                             ; 0 little-endian, 1 big-endian
    cmp word [rsi], 'II'
    je .order
    cmp word [rsi], 'MM'
    jne .ok
    inc r8d
.order:
    mov r9d, ecx                             ; TIFF bytes
    mov edx, 2
    call jd_tiff16
    cmp eax, 42
    jne .ok
    mov edx, 4
    call jd_tiff32
    mov r10d, eax                            ; IFD0 offset
    lea rax, [r10 + 2]
    cmp rax, r9
    ja .ok
    mov edx, r10d
    call jd_tiff16
    mov r11d, eax                            ; entries
    add r10d, 2
.entry:
    test r11d, r11d
    jz .ok
    lea rax, [r10 + 12]
    cmp rax, r9
    ja .ok
    mov edx, r10d
    call jd_tiff16
    cmp eax, 0x0112
    jne .skip
    lea edx, [r10 + 2]
    call jd_tiff16
    cmp eax, 3
    jne .ok
    lea edx, [r10 + 4]
    call jd_tiff32
    cmp eax, 1
    jne .ok
    lea edx, [r10 + 8]
    call jd_tiff16
    lea ecx, [rax - 1]
    cmp ecx, 7
    ja .ok
    mov [r12 + JD_ORIENT], eax
    jmp .ok
.skip:
    add r10d, 12
    dec r11d
    jmp .entry
.ok:
    xor eax, eax
.ret:
    ret

; jd_tiff16/32(rsi=TIFF base, edx=offset, r8d=big-endian) -> eax
jd_tiff16:
    movzx eax, word [rsi + rdx]
    test r8d, r8d
    jz .le
    xchg al, ah
.le:
    ret

jd_tiff32:
    mov eax, [rsi + rdx]
    test r8d, r8d
    jz .le
    bswap eax
.le:
    ret

; ---------------------------------------------------------------------------
; jd_sos -> eax status.  B.2.3 scan header.
; ---------------------------------------------------------------------------
jd_sos:
    test dword [r12 + JD_FLAGS], JDF_SOF
    jz .format
    call jd_segment
    jc .ret
    test ecx, ecx
    jz .format
    movzx eax, byte [rsi]                    ; Ns
    lea edx, [rax*2 + 4]
    cmp ecx, edx
    jne .format
    lea edx, [rax - 1]
    cmp edx, 3
    ja .format
    mov [r12 + JD_NS], eax
    xor r9d, r9d                             ; components already chosen
    xor ecx, ecx
.comp:
    movzx edx, byte [rsi + 1 + rcx*2]        ; Cs
    xor r8d, r8d
    lea r10, [r12 + JD_COMP]
.find:
    cmp r8d, [r12 + JD_NCOMP]
    jae .format
    cmp dl, [r10 + CP_ID]
    jne .nf
    bt r9d, r8d
    jnc .found
.nf:
    inc r8d
    add r10, CP_SIZE
    jmp .find
.found:
    bts r9d, r8d
    mov [r12 + JD_SCOMP + rcx], r8b
    movzx edx, byte [rsi + 2 + rcx*2]
    mov r11d, edx
    shr r11d, 4
    mov [r10 + CP_TD], r11b
    and edx, 15
    mov [r10 + CP_TA], dl
    inc ecx
    cmp ecx, eax
    jb .comp
    lea rsi, [rsi + 1 + rax*2]
    movzx edx, byte [rsi]
    mov [r12 + JD_SS], edx
    movzx edx, byte [rsi + 1]
    mov [r12 + JD_SE], edx
    movzx edx, byte [rsi + 2]
    mov ecx, edx
    shr ecx, 4
    mov [r12 + JD_AH], ecx
    and edx, 15
    mov [r12 + JD_AL], edx
    cmp dword [r12 + JD_FIRSTNS], 0
    jne .ok
    mov [r12 + JD_FIRSTNS], eax
.ok:
    xor eax, eax
.ret:
    ret
.format:
    mov eax, JPEG_E_FORMAT
    ret

; ---------------------------------------------------------------------------
; jd_prepare: colour space and coefficient-buffer mode from the headers.
; ---------------------------------------------------------------------------
jd_prepare:
    mov eax, [r12 + JD_NCOMP]
    mov edx, [r12 + JD_FLAGS]
    cmp eax, 1
    je .gray
    cmp eax, 4
    je .four
    test edx, JDF_JFIF
    jnz .ycc
    test edx, JDF_ADOBE
    jz .ids
    cmp dword [r12 + JD_ADOBE], 0
    je .rgb
    jmp .ycc
.ids:
    lea rcx, [r12 + JD_COMP]
    cmp byte [rcx + CP_ID], 82
    jne .ycc
    cmp byte [rcx + CP_SIZE + CP_ID], 71
    jne .ycc
    cmp byte [rcx + 2*CP_SIZE + CP_ID], 66
    jne .ycc
.rgb:
    mov ecx, JPEG_CS_RGB
    jmp .set
.ycc:
    mov ecx, JPEG_CS_YCBCR
    jmp .set
.gray:
    mov ecx, JPEG_CS_GRAY
    jmp .set
.four:
    mov ecx, JPEG_CS_CMYK
    test edx, JDF_ADOBE
    jz .set
    cmp dword [r12 + JD_ADOBE], 0
    je .set
    mov ecx, JPEG_CS_YCCK
.set:
    mov [r12 + JD_CS], ecx
    cmp dword [r12 + JD_PROC], JPEG_PROC_PROGRESSIVE
    je .buf
    mov eax, [r12 + JD_FIRSTNS]
    cmp eax, [r12 + JD_NCOMP]
    jae .done
.buf:
    or dword [r12 + JD_FLAGS], JDF_BUF
.done:
    ret

; ---------------------------------------------------------------------------
; jd_geometry(esi=scale) -> CF=0: rax shared work bytes, rdx participant
; work bytes; CF=1: eax status.  Fills the per-component sizes, DCT sizes
; and upsampling methods (libjpeg-turbo jdmaster.c / jdsample.c rules), the
; coefficient storage mode of the first scan and the graph capacities.
; ---------------------------------------------------------------------------
jd_geometry:
    push rbx
    push rbp
    push r13
    push r14
    push r15
    mov ecx, esi
    mov eax, 8
    shr eax, cl
    mov [r12 + JD_MIN], eax
    mov r13d, eax                            ; min
    mov eax, [r12 + JD_W]
    imul eax, r13d
    add eax, 7
    shr eax, 3
    mov [r12 + JD_OUTW], eax
    add eax, 64 + 63
    and eax, -64
    mov [r12 + JD_ROWBYTES], eax
    mov eax, [r12 + JD_H]
    imul eax, r13d
    add eax, 7
    shr eax, 3
    mov [r12 + JD_OUTH], eax
    mov r14, JD_SIZE                         ; running total
    lea rbx, [r12 + JD_COMP]
    xor r15d, r15d
.comp:
    ; blocks: ceil(W*h / (8*Hmax)), ceil(H*v / (8*Vmax))
    movzx eax, byte [rbx + CP_H]
    imul eax, [r12 + JD_W]
    mov ecx, [r12 + JD_HMAX]
    shl ecx, 3
    add eax, ecx
    dec eax
    xor edx, edx
    div ecx
    mov [rbx + CP_BW], eax
    mov [rbx + CP_BWP], eax
    movzx eax, byte [rbx + CP_V]
    imul eax, [r12 + JD_H]
    mov ecx, [r12 + JD_VMAX]
    shl ecx, 3
    add eax, ecx
    dec eax
    xor edx, edx
    div ecx
    mov [rbx + CP_BH], eax
    mov [rbx + CP_BHP], eax
    cmp dword [r12 + JD_NCOMP], 1
    je .padded
    movzx eax, byte [rbx + CP_H]
    imul eax, [r12 + JD_MCUX]
    mov [rbx + CP_BWP], eax
    movzx eax, byte [rbx + CP_V]
    imul eax, [r12 + JD_MCUY]
    mov [rbx + CP_BHP], eax
.padded:
    ; DCT size: double while both sampling ratios stay powers of two
    mov ebp, r13d                            ; ssize
.ssize:
    cmp ebp, 8
    jae .ssize_done
    mov eax, [r12 + JD_HMAX]
    imul eax, r13d
    movzx ecx, byte [rbx + CP_H]
    imul ecx, ebp
    add ecx, ecx
    xor edx, edx
    div ecx
    test edx, edx
    jnz .ssize_done
    mov eax, [r12 + JD_VMAX]
    imul eax, r13d
    movzx ecx, byte [rbx + CP_V]
    imul ecx, ebp
    add ecx, ecx
    xor edx, edx
    div ecx
    test edx, edx
    jnz .ssize_done
    add ebp, ebp
    jmp .ssize
.ssize_done:
    mov [rbx + CP_SSIZE], ebp
    ; downsampled size after IDCT scaling
    movzx eax, byte [rbx + CP_H]
    imul eax, ebp
    mov ecx, [r12 + JD_W]
    imul rax, rcx
    mov ecx, [r12 + JD_HMAX]
    shl ecx, 3
    add rax, rcx
    dec rax
    xor edx, edx
    div rcx
    mov [rbx + CP_DW], eax
    movzx eax, byte [rbx + CP_V]
    imul eax, ebp
    mov ecx, [r12 + JD_H]
    imul rax, rcx
    mov ecx, [r12 + JD_VMAX]
    shl ecx, 3
    add rax, rcx
    dec rax
    xor edx, edx
    div rcx
    mov [rbx + CP_DH], eax
    ; plane
    mov eax, [rbx + CP_BW]
    imul eax, ebp
    mov [rbx + CP_PSTRIDE], eax
    mov ecx, [rbx + CP_BH]
    imul ecx, ebp
    imul rax, rcx
    add rax, 63
    and rax, -64
    mov [rbx + CP_PBYTES], rax
    add r14, rax
    test dword [r12 + JD_FLAGS], JDF_BUF
    jz .nocoef
    mov eax, [rbx + CP_BWP]
    mov ecx, [rbx + CP_BHP]
    imul rax, rcx
    shl rax, 7
    add r14, rax
.nocoef:
    ; upsampling: h_in = h*ssize/min, v_in = v*ssize/min
    movzx eax, byte [rbx + CP_H]
    imul eax, ebp
    xor edx, edx
    div r13d
    mov r8d, eax                             ; h_in
    movzx eax, byte [rbx + CP_V]
    imul eax, ebp
    xor edx, edx
    div r13d
    mov r9d, eax                             ; v_in
    mov r10d, [r12 + JD_HMAX]
    mov r11d, [r12 + JD_VMAX]
    xor ecx, ecx                             ; fancy allowed
    cmp r13d, 1
    jbe .fancy_set
    inc ecx
.fancy_set:
    cmp r8d, r10d
    jne .not_full_h
    cmp r9d, r11d
    jne .h1v2
    mov byte [rbx + CP_UP], UP_FULL
    jmp .next
.h1v2:
    lea eax, [r9 + r9]
    cmp eax, r11d
    jne .int
    test ecx, ecx
    jz .int
    mov byte [rbx + CP_UP], UP_H1V2
    jmp .next
.not_full_h:
    lea eax, [r8 + r8]
    cmp eax, r10d
    jne .int
    cmp dword [rbx + CP_DW], 2
    ja .wide
    xor ecx, ecx                             ; narrow: box filter
.wide:
    cmp r9d, r11d
    jne .h2v2
    test ecx, ecx
    jz .int
    mov byte [rbx + CP_UP], UP_H2V1
    jmp .next
.h2v2:
    lea eax, [r9 + r9]
    cmp eax, r11d
    jne .int
    test ecx, ecx
    jz .int
    mov byte [rbx + CP_UP], UP_H2V2
    jmp .next
.int:
    mov eax, r10d
    xor edx, edx
    div r8d
    test edx, edx
    jnz .unsupported
    mov [rbx + CP_HEXP], eax
    mov eax, r11d
    xor edx, edx
    div r9d
    test edx, edx
    jnz .unsupported
    mov [rbx + CP_VEXP], eax
    mov byte [rbx + CP_UP], UP_INT
.next:
    add rbx, CP_SIZE
    inc r15d
    cmp r15d, [r12 + JD_NCOMP]
    jb .comp
    ; coefficient storage of the first scan: the buffer (buffered mode),
    ; none for restart groups, else the pipeline's ring
    xor eax, eax
    mov [r12 + JD_RING], eax
    mov dword [r12 + JD_MODE], JDM_COEF
    test dword [r12 + JD_FLAGS], JDF_BUF
    jnz .graph
    mov eax, [r12 + JD_MCUX]
    imul eax, [r12 + JD_MCUY]
    xor edx, edx                             ; blocks per MCU
    xor ecx, ecx
    lea rbx, [r12 + JD_COMP]
.blkn:
    movzx r8d, byte [rbx + CP_H]
    movzx r9d, byte [rbx + CP_V]
    imul r8d, r9d
    add edx, r8d
    add rbx, CP_SIZE
    inc ecx
    cmp ecx, [r12 + JD_NCOMP]
    jb .blkn
    cmp dword [r12 + JD_NCOMP], 1
    jne .total
    mov eax, [r12 + JD_COMP + CP_BW]
    imul eax, [r12 + JD_COMP + CP_BH]
    mov edx, 1
.total:
    mov ecx, [r12 + JD_RI]
    call jd_groups
    mov dword [r12 + JD_MODE], JDM_FUSED
    cmp eax, 2
    jae .graph
    mov dword [r12 + JD_MODE], JDM_RING
    mov eax, [r12 + JD_MCUY]
    cmp eax, JPEG_RING
    jbe .ring
    mov eax, JPEG_RING
.ring:
    mov [r12 + JD_RING], eax
    lea rbx, [r12 + JD_COMP]
    xor ecx, ecx
.ring_comp:
    movzx edx, byte [rbx + CP_V]
    imul edx, [r12 + JD_RING]
    imul edx, [rbx + CP_BWP]
    shl rdx, 7
    add r14, rdx
    add rbx, CP_SIZE
    inc ecx
    cmp ecx, [r12 + JD_NCOMP]
    jb .ring_comp
.graph:
    ; two graph buffers: 3R + JPEG_GROUPS + 1 nodes, 7R + 3 JPEG_GROUPS
    ; successors, a remaining entry per node
    mov eax, [r12 + JD_MCUY]
    lea ecx, [rax + rax*2 + JPEG_GROUPS + 1]
    mov [r12 + JD_NMAX], ecx
    lea edx, [rax*8]
    sub edx, eax
    add edx, 3 * JPEG_GROUPS
    mov [r12 + JD_SMAX], edx
    mov eax, ecx
    shl rax, 5
    add rax, 63
    and rax, -64
    lea r8, [rdx*4 + 63]
    and r8, -64
    add rax, r8
    lea r8, [rcx*4 + 63]
    and r8, -64
    add rax, r8
    mov [r12 + JD_GBYTES], rax
    lea r14, [r14 + rax*2]
    ; participant work: JT header + one upsampled row per component
    mov eax, [r12 + JD_ROWBYTES]
    imul eax, [r12 + JD_NCOMP]
    add eax, JT_ROW
    mov [r12 + JD_PARTW], rax
    mov rdx, rax
    mov rax, r14
    clc
    jmp .ret
.unsupported:
    mov eax, JPEG_E_UNSUPPORTED
    stc
.ret:
    pop r15
    pop r14
    pop r13
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; jd_start: first scan - geometry at the requested scale, work layout,
; default tables.  -> eax status
; ---------------------------------------------------------------------------
jd_start:
    push rbx
    push rbp
    call jd_prepare
    mov esi, [r12 + JD_SCALE]
    call jd_geometry
    jc .ret
    cmp rax, [r12 + JD_WBYTES]
    ja .work
    mov eax, [r12 + JD_OUTW]
    shl rax, 2
    cmp rax, [r12 + JD_DSTR]
    ja .args
    lea rdx, [r12 + JD_SIZE]
    lea rbx, [r12 + JD_COMP]
    xor ebp, ebp
.comp:
    mov [rbx + CP_PLANE], rdx
    add rdx, [rbx + CP_PBYTES]
    mov [rbx + CP_COEF], rdx
    cmp dword [r12 + JD_MODE], JDM_RING
    je .ring
    test dword [r12 + JD_FLAGS], JDF_BUF
    jz .idct
    mov eax, [rbx + CP_BWP]
    mov ecx, [rbx + CP_BHP]
    imul rcx, rax
    shl rcx, 4                               ; qwords
    mov rdi, rdx
    xor eax, eax
    rep stosq
    mov rdx, rdi
    jmp .idct
.ring:
    ; JD_RING slots of v block rows; E(r) clears each block it decodes
    movzx eax, byte [rbx + CP_V]
    imul eax, [r12 + JD_RING]
    imul eax, [rbx + CP_BWP]
    shl rax, 7
    add rdx, rax
.idct:
    mov eax, [rbx + CP_SSIZE]
    lea rcx, [jd_idct1]
    cmp eax, 1
    je .fn
    lea rcx, [jd_idct2]
    cmp eax, 2
    je .fn
    lea rcx, [jd_idct4]
    cmp eax, 4
    je .fn
    lea rcx, [jd_idct8_sse2]
    cmp dword [r12 + JD_SIMD], JPEG_SIMD_AVX2
    jne .fn
    lea rcx, [jd_idct8_avx2]
.fn:
    mov [rbx + CP_IDCT], rcx
    add rbx, CP_SIZE
    inc ebp
    cmp ebp, [r12 + JD_NCOMP]
    jb .comp
    ; graph buffers
    xor ecx, ecx
.gb:
    mov [r12 + JD_GB + rcx*8], rdx
    mov eax, [r12 + JD_NMAX]
    shl rax, 5
    add rax, 63
    and rax, -64
    add rdx, rax
    mov [r12 + JD_GB + 16 + rcx*8], rdx
    mov eax, [r12 + JD_SMAX]
    lea rax, [rax*4 + 63]
    and rax, -64
    add rdx, rax
    mov [r12 + JD_GB + 32 + rcx*8], rdx
    mov eax, [r12 + JD_NMAX]
    lea rax, [rax*4 + 63]
    and rax, -64
    add rdx, rax
    inc ecx
    cmp ecx, 2
    jb .gb
    cmp dword [r12 + JD_PROC], JPEG_PROC_PROGRESSIVE
    je .ok
    ; K.3 typical tables for undefined sequential slots 0 and 1
    lea rbx, [jd_std_dht]
    mov ebp, 4
.std:
    movzx ecx, byte [rbx]
    bt dword [r12 + JD_HDEF], ecx
    jc .std_next
    lea rsi, [rbx + 1]
    mov edx, 256 + 16
    call jd_huff_build
    test eax, eax
    jnz .ret
.std_next:
    lea rsi, [rbx + 1]
    xor eax, eax
    xor ecx, ecx
.std_len:
    movzx edx, byte [rsi + rcx]
    add eax, edx
    inc ecx
    cmp ecx, 16
    jb .std_len
    lea rbx, [rbx + rax + 17]
    dec ebp
    jnz .std
.ok:
    xor eax, eax
.ret:
    pop rbp
    pop rbx
    ret
.work:
    mov eax, JPEG_E_WORK
    jmp .ret
.args:
    mov eax, JPEG_E_ARGS
    jmp .ret

; ---------------------------------------------------------------------------
; jd_table_ok(eax=slot) -> CF=1 when the slot is undefined or > 7.
; ---------------------------------------------------------------------------
jd_table_ok:
    cmp eax, 7
    ja .bad
    bt dword [r12 + JD_HDEF], eax
    cmc
    ret
.bad:
    stc
    ret

; ---------------------------------------------------------------------------
; jd_scan_setup: the scan just parsed - latch quantisers (first scan of each
; component), entropy decoder and table checks, MCU composition, MCU count
; and rows per iMCU row.  -> eax status
; ---------------------------------------------------------------------------
jd_scan_setup:
    push rbx
    push rbp
    ; latch quantisers (first scan of each component)
    xor ebx, ebx
.latch:
    movzx eax, byte [r12 + JD_SCOMP + rbx]
    imul edx, eax, CP_SIZE
    lea rsi, [r12 + JD_COMP + rdx]
    cmp byte [rsi + CP_LATCH], 0
    jne .latched
    movzx ecx, byte [rsi + CP_TQ]
    bt dword [r12 + JD_QDEF], ecx
    jnc .format
    shl ecx, 7
    shl eax, 7
    lea r8, [r12 + JD_QTAB + rcx]
    lea r9, [r12 + JD_QLATCH + rax]
    xor ecx, ecx
.qcopy:
    movdqa xmm0, [r8 + rcx]
    movdqa [r9 + rcx], xmm0
    add ecx, 16
    cmp ecx, 128
    jb .qcopy
    mov byte [rsi + CP_LATCH], 1
.latched:
    inc ebx
    cmp ebx, [r12 + JD_NS]
    jb .latch
    ; entropy decoder selection and table checks
    cmp dword [r12 + JD_PROC], JPEG_PROC_PROGRESSIVE
    je .prog
    lea rax, [jd_blk_seq]
    mov [r12 + JD_BLOCKFN], rax
    mov ebp, 3                               ; DC and AC tables
    jmp .tables
.prog:
    mov eax, [r12 + JD_SS]
    mov ecx, [r12 + JD_SE]
    test eax, eax
    jnz .prog_ac
    test ecx, ecx
    jnz .format
    jmp .prog_sa
.prog_ac:
    cmp eax, ecx
    ja .format
    cmp ecx, 63
    ja .format
    cmp dword [r12 + JD_NS], 1
    jne .format
.prog_sa:
    mov edx, [r12 + JD_AH]
    test edx, edx
    jz .al
    dec edx
    cmp edx, [r12 + JD_AL]
    jne .format
.al:
    cmp dword [r12 + JD_AL], 13
    ja .format
    cmp dword [r12 + JD_AH], 0
    jne .refine
    test eax, eax
    jnz .acf
    lea rax, [jd_blk_dcf]
    mov ebp, 1
    jmp .fn
.acf:
    lea rax, [jd_blk_acf]
    mov ebp, 2
    jmp .fn
.refine:
    test eax, eax
    jnz .acr
    lea rax, [jd_blk_dcr]
    xor ebp, ebp
    jmp .fn
.acr:
    lea rax, [jd_blk_acr]
    mov ebp, 2
.fn:
    mov [r12 + JD_BLOCKFN], rax
.tables:
    xor ebx, ebx
.tcheck:
    movzx eax, byte [r12 + JD_SCOMP + rbx]
    imul eax, CP_SIZE
    lea rsi, [r12 + JD_COMP + rax]
    test ebp, 1
    jz .tac
    movzx eax, byte [rsi + CP_TD]
    call jd_table_ok
    jc .format
.tac:
    test ebp, 2
    jz .tnext
    movzx eax, byte [rsi + CP_TA]
    add eax, 4
    call jd_table_ok
    jc .format
.tnext:
    inc ebx
    cmp ebx, [r12 + JD_NS]
    jb .tcheck
    ; MCU composition
    cmp dword [r12 + JD_NS], 1
    jne .inter
    movzx eax, byte [r12 + JD_SCOMP]
    mov [r12 + JD_MEMB], al
    imul eax, CP_SIZE
    lea rsi, [r12 + JD_COMP + rax]
    mov eax, [rsi + CP_BW]
    mov [r12 + JD_COLS], eax
    mov eax, [rsi + CP_BH]
    mov [r12 + JD_ROWS], eax
    mov byte [r12 + JD_MBX], 0
    mov byte [r12 + JD_MBY], 0
    mov byte [r12 + JD_MBH], 1
    mov byte [r12 + JD_MBV], 1
    mov dword [r12 + JD_BLKN], 1
    jmp .state
.inter:
    mov eax, [r12 + JD_MCUX]
    mov [r12 + JD_COLS], eax
    mov eax, [r12 + JD_MCUY]
    mov [r12 + JD_ROWS], eax
    xor edi, edi                             ; blocks
    xor ebx, ebx
.icomp:
    movzx r10d, byte [r12 + JD_SCOMP + rbx]
    imul eax, r10d, CP_SIZE
    lea rsi, [r12 + JD_COMP + rax]
    movzx r8d, byte [rsi + CP_H]
    movzx r9d, byte [rsi + CP_V]
    xor edx, edx                             ; v
.iv:
    xor ecx, ecx                             ; h
.ih:
    cmp edi, 10
    jae .format
    mov [r12 + JD_MEMB + rdi], r10b
    mov [r12 + JD_MBX + rdi], cl
    mov [r12 + JD_MBY + rdi], dl
    mov [r12 + JD_MBH + rdi], r8b
    mov [r12 + JD_MBV + rdi], r9b
    inc edi
    inc ecx
    cmp ecx, r8d
    jb .ih
    inc edx
    cmp edx, r9d
    jb .iv
    inc ebx
    cmp ebx, [r12 + JD_NS]
    jb .icomp
    mov [r12 + JD_BLKN], edi
.state:
    mov eax, [r12 + JD_COLS]
    imul eax, [r12 + JD_ROWS]
    mov [r12 + JD_TOTAL], eax
    mov dword [r12 + JD_RPU], 1
    cmp dword [r12 + JD_NS], 1
    jne .ok
    movzx eax, byte [r12 + JD_SCOMP]
    imul eax, CP_SIZE
    movzx eax, byte [r12 + JD_COMP + rax + CP_V]
    mov [r12 + JD_RPU], eax
.ok:
    xor eax, eax
.ret:
    pop rbp
    pop rbx
    ret
.format:
    mov eax, JPEG_E_FORMAT
    jmp .ret

; ---------------------------------------------------------------------------
; jd_mcus(rdi=participant work, esi=m0, edx=m1, ecx=JMF_* flags): decodes
; scan MCUs [m0, m1) with the entropy state rbp (JE): into the coefficient
; buffer (JDM_COEF), the ring (JDM_RING, rows offset by JE_DELTA, blocks
; cleared first) or the participant's MCU buffer, transformed at once
; (JDM_FUSED).  Restart intervals are counted from the absolute MCU index;
; the scan's last MCU checks the zero fill and records the end in JD_POS.
; -> eax status (the entropy state is stored back for the E(r) chain)
; ---------------------------------------------------------------------------
JM_JT       = 0
JM_M        = 8
JM_M1       = 12
JM_FLAGS    = 16
jd_mcus:
    push rbx
    push r13
    push r14
    push r15
    sub rsp, 24
    mov [rsp + JM_JT], rdi
    mov [rsp + JM_M], esi
    mov [rsp + JM_M1], edx
    mov [rsp + JM_FLAGS], ecx
    mov r13, [rbp + JE_BITS]
    mov r14d, [rbp + JE_NBITS]
    mov r15, [rbp + JE_POS]
    mov eax, esi
    xor edx, edx
    div dword [r12 + JD_COLS]
    mov [rbp + JE_MY], eax
    mov [rbp + JE_MX], edx
    ; restart counters: a continuing state at an interval start restarts
    ; before its first MCU
    mov ecx, [r12 + JD_RI]
    test ecx, ecx
    jz .loop
    mov eax, [rsp + JM_M]
    xor edx, edx
    div ecx
    test edx, edx
    jnz .mid
    test dword [rsp + JM_FLAGS], JMF_FRESH
    jnz .mid
    dec eax
    and eax, 7
    mov [rbp + JE_RST], eax
    mov dword [rbp + JE_TOGO], 0
    jmp .loop
.mid:
    and eax, 7
    mov [rbp + JE_RST], eax
    sub ecx, edx
    mov [rbp + JE_TOGO], ecx
.loop:
    mov eax, [rsp + JM_M]
    cmp eax, [rsp + JM_M1]
    jae .done
    cmp dword [r12 + JD_RI], 0
    je .mcu
    cmp dword [rbp + JE_TOGO], 0
    jne .togo
    call jd_restart
    test eax, eax
    jnz .ret
.togo:
    dec dword [rbp + JE_TOGO]
.mcu:
    cmp dword [r12 + JD_MODE], JDM_FUSED
    jne .blocks
    mov rdi, [rsp + JM_JT]
    add rdi, JT_MCUBUF
    mov ecx, [r12 + JD_BLKN]
    shl ecx, 4
    xor eax, eax
    rep stosq
.blocks:
    xor ebx, ebx
.blk:
    movzx eax, byte [r12 + JD_MEMB + rbx]
    imul eax, CP_SIZE
    lea rsi, [r12 + JD_COMP + rax]
    cmp dword [r12 + JD_MODE], JDM_FUSED
    je .mcubuf
    movzx eax, byte [r12 + JD_MBH + rbx]
    imul eax, [rbp + JE_MX]
    movzx ecx, byte [r12 + JD_MBX + rbx]
    add eax, ecx                             ; block column
    movzx edx, byte [r12 + JD_MBV + rbx]
    imul edx, [rbp + JE_MY]
    movzx ecx, byte [r12 + JD_MBY + rbx]
    add edx, ecx                             ; block row
    movzx ecx, byte [rsi + CP_INDEX]
    add edx, [rbp + JE_DELTA + rcx*4]        ; ring row
    mov ecx, [rsi + CP_BWP]
    imul rdx, rcx
    add rdx, rax
    shl rdx, 7
    mov rdi, [rsi + CP_COEF]
    add rdi, rdx
    cmp dword [r12 + JD_MODE], JDM_RING
    jne .call
    mov rdx, rdi
    mov ecx, 16
    xor eax, eax
    rep stosq
    mov rdi, rdx
    jmp .call
.mcubuf:
    mov rdi, rbx
    shl rdi, 7
    add rdi, [rsp + JM_JT]
    add rdi, JT_MCUBUF
.call:
    call qword [r12 + JD_BLOCKFN]
    test eax, eax
    jnz .blkerr
    inc ebx
    cmp ebx, [r12 + JD_BLKN]
    jb .blk
    cmp dword [r12 + JD_MODE], JDM_FUSED
    jne .next
    mov rdi, [rsp + JM_JT]
    call jd_idct_mcu
.next:
    inc dword [rsp + JM_M]
    mov eax, [rbp + JE_MX]
    inc eax
    cmp eax, [r12 + JD_COLS]
    jb .mx
    inc dword [rbp + JE_MY]
    xor eax, eax
.mx:
    mov [rbp + JE_MX], eax
    jmp .loop
.done:
    mov eax, [rsp + JM_M1]
    cmp eax, [r12 + JD_TOTAL]
    jb .not_last
    call jd_check_zero
    test eax, eax
    jnz .ret
    mov [r12 + JD_POS], r15
    jmp .ok
.not_last:
    test dword [rsp + JM_FLAGS], JMF_END
    jz .ok
    call jd_rst_marker
    jmp .ret
.ok:
    xor eax, eax
.ret:
    mov [rbp + JE_BITS], r13
    mov [rbp + JE_NBITS], r14d
    mov [rbp + JE_POS], r15
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop rbx
    ret
.blkerr:
    ; an invalid code met inside zero fill is a truncated/ended segment
    mov ebx, eax
    call jd_check_zero
    test eax, eax
    cmovz eax, ebx
    jmp .ret

; ---------------------------------------------------------------------------
; jd_fill: tops the bit buffer up to >= 57 bits.  At a marker or the input
; end zero bits are appended and counted in JE_ZBITS (rbp = entropy
; state).  Clobbers rax, rcx, rdx.
; ---------------------------------------------------------------------------
jd_fill:
.loop:
    cmp r14d, 56
    ja .done
    mov rdx, [r12 + JD_END]
    lea rax, [r15 + 8]
    cmp rax, rdx
    ja .bytewise
    ; 8 bytes without 0xFF: take every whole byte that fits
    mov rax, [r15]
    mov rcx, rax
    not rcx
    mov rdx, 0x0101010101010101
    sub rcx, rdx
    and rcx, rax
    mov rdx, 0x8080808080808080
    test rcx, rdx
    jnz .bytewise_end
    bswap rax
    mov ecx, r14d
    shr rax, cl
    mov edx, 64
    sub edx, r14d
    and edx, -8                              ; bits taken
    mov ecx, 64
    sub ecx, r14d
    sub ecx, edx                             ; low bits to clear (0..7)
    shr rax, cl
    shl rax, cl
    or r13, rax
    add r14d, edx
    shr edx, 3
    add r15, rdx
    ret
.bytewise_end:
    mov rdx, [r12 + JD_END]
.bytewise:
    cmp r15, rdx
    jae .eof
    movzx eax, byte [r15]
    cmp eax, 0xFF
    jne .byte
    lea rcx, [r15 + 1]
    cmp rcx, rdx
    jae .eof
    cmp byte [r15 + 1], 0
    jne .zero
    inc r15
.byte:
    inc r15
    mov ecx, 56
    sub ecx, r14d
    shl rax, cl
    or r13, rax
    add r14d, 8
    jmp .loop
.eof:
    mov dword [rbp + JE_ZEND], 1
.zero:
    mov eax, 64
    sub eax, r14d
    add [rbp + JE_ZBITS], eax
    mov r14d, 64
.done:
    ret

; jd_check_zero -> eax status: bits taken past the end of the segment.
jd_check_zero:
    cmp r14d, [rbp + JE_ZBITS]
    jae .ok
    mov eax, JPEG_E_DATA
    cmp dword [rbp + JE_ZEND], 0
    je .ret
    mov eax, JPEG_E_TRUNCATED
.ret:
    ret
.ok:
    xor eax, eax
    ret

; jd_restart: end of a restart interval; expects RST(JE_RST) and resets
; the entropy state (T.81 F.2.1.3, G.1.2.2).  -> eax status
jd_restart:
    call jd_rst_marker
    test eax, eax
    jnz .ret
    xor r13d, r13d
    xor r14d, r14d
    mov [rbp + JE_ZBITS], eax
    mov [rbp + JE_ZEND], eax
    mov [rbp + JE_EOBRUN], eax
    mov [rbp + JE_LASTDC], rax
    mov [rbp + JE_LASTDC + 8], rax
    mov ecx, [rbp + JE_RST]
    inc ecx
    and ecx, 7
    mov [rbp + JE_RST], ecx
    mov ecx, [r12 + JD_RI]
    mov [rbp + JE_TOGO], ecx
.ret:
    ret

; jd_rst_marker: the interval's data ends here: no zero fill consumed, and
; the next marker (FF00 stuffing, fill bytes and other bytes skipped) is
; RST(JE_RST); r15 moves past it.  -> eax status
jd_rst_marker:
    call jd_check_zero
    test eax, eax
    jnz .ret
    mov rdx, [r12 + JD_END]
.find:
    lea rax, [r15 + 1]
    cmp rax, rdx
    jae .trunc
    cmp byte [r15], 0xFF
    je .ff
    inc r15
    jmp .find
.ff:
    movzx eax, byte [r15 + 1]
    test eax, eax
    jz .stuffed
    cmp eax, 0xFF
    je .fillbyte
    mov ecx, [rbp + JE_RST]
    add ecx, 0xD0
    cmp eax, ecx
    jne .data
    add r15, 2
    xor eax, eax
.ret:
    ret
.stuffed:
    add r15, 2
    jmp .find
.fillbyte:
    inc r15
    jmp .find
.trunc:
    mov eax, JPEG_E_TRUNCATED
    ret
.data:
    mov eax, JPEG_E_DATA
    ret

; jd_huff_slow(r8=table) -> eax symbol (bits consumed) or -1.  Codes of
; 10..16 bits by the F.16 MAXCODE walk.  Clobbers rcx, rdx.
jd_huff_slow:
    mov edx, HT_LOOKBITS + 1
.len:
    mov rax, r13
    mov ecx, 64
    sub ecx, edx
    shr rax, cl
    movsxd rcx, dword [r8 + HT_MAXC + rdx*4]
    cmp rax, rcx
    jle .found
    inc edx
    cmp edx, 16
    jbe .len
    mov eax, -1
    ret
.found:
    add eax, [r8 + HT_VOFF + rdx*4]
    movzx eax, byte [r8 + HT_VAL + rax]
    mov ecx, edx
    shl r13, cl
    sub r14d, edx
    ret

; ---------------------------------------------------------------------------
; Per-block entropy decoders: rdi = block (int16 block layout), rsi =
; component record, rbp = entropy state.  -> eax 0 or JPEG_E_DATA.
; Clobber rax, rcx, rdx, rsi, r8-r11.
; ---------------------------------------------------------------------------

; AC fast path: decodes one HT_FAST entry if present.  r8 = table,
; r10d = k; on a hit adds the run to k and leaves the value in eax and
; jumps to hit; falls through on a miss.  Clobbers rcx.
macro JD_ACFAST hit {
    mov rax, r13
    shr rax, 64 - HT_LOOKBITS
    movsx eax, word [r8 + HT_FAST + rax*2]
    mov ecx, eax
    and ecx, 15
    jz @f
    shl r13, cl
    sub r14d, ecx
    mov ecx, eax
    shr ecx, 4
    and ecx, 15
    add r10d, ecx
    sar eax, 8
    jmp hit
@@:
}

; Sequential: F.2.2.1 DC difference + F.2.2.2 AC run/size codes.
jd_blk_seq:
    push rbx
    lea rbx, [jd_zzoff]
    movzx eax, byte [rsi + CP_TD]
    imul eax, HT_SIZE
    lea r8, [r12 + JD_HT + rax]
    JD_NEEDBITS
    JD_HUFFDEC .bad
    xor edx, edx
    test eax, eax
    jz .dc
    JD_RECEIVE_EXTEND
.dc:
    movzx ecx, byte [rsi + CP_INDEX]
    add edx, [rbp + JE_LASTDC + rcx*4]
    mov [rbp + JE_LASTDC + rcx*4], edx
    mov [rdi], dx
    movzx eax, byte [rsi + CP_TA]
    add eax, 4
    imul eax, HT_SIZE
    lea r8, [r12 + JD_HT + rax]
    mov r10d, 1                              ; k
.ac:
    JD_NEEDBITS
    JD_ACFAST .fast
    JD_HUFFDEC .bad
    mov r11d, eax
    shr r11d, 4                              ; run
    and eax, 15                              ; size
    jz .zero
    add r10d, r11d
    JD_RECEIVE_EXTEND
    mov eax, edx
.fast:
    movzx ecx, byte [rbx + r10]
    mov [rdi + rcx], ax
    inc r10d
    cmp r10d, 64
    jb .ac
    xor eax, eax
    pop rbx
    ret
.zero:
    cmp r11d, 15
    jne .eob
    add r10d, 16
    cmp r10d, 64
    jb .ac
.eob:
    xor eax, eax
    pop rbx
    ret
.bad:
    mov eax, JPEG_E_DATA
    pop rbx
    ret

; Progressive DC first scan (G.1.2.1): DC value << Al.
jd_blk_dcf:
    movzx eax, byte [rsi + CP_TD]
    imul eax, HT_SIZE
    lea r8, [r12 + JD_HT + rax]
    JD_NEEDBITS
    JD_HUFFDEC .bad
    xor edx, edx
    test eax, eax
    jz .dc
    JD_RECEIVE_EXTEND
.dc:
    movzx ecx, byte [rsi + CP_INDEX]
    add edx, [rbp + JE_LASTDC + rcx*4]
    mov [rbp + JE_LASTDC + rcx*4], edx
    mov ecx, [r12 + JD_AL]
    shl edx, cl
    mov [rdi], dx
    xor eax, eax
    ret
.bad:
    mov eax, JPEG_E_DATA
    ret

; Progressive DC refinement (G.1.2.1): one bit ORed at bit Al.
jd_blk_dcr:
    JD_NEEDBITS
    shl r13, 1
    dec r14d
    jnc .done
    mov ecx, [r12 + JD_AL]
    mov eax, 1
    shl eax, cl
    or [rdi], ax
.done:
    xor eax, eax
    ret

; Progressive AC first scan (G.1.2.2) with EOB runs.
jd_blk_acf:
    mov eax, [rbp + JE_EOBRUN]
    test eax, eax
    jz .go
    dec eax
    mov [rbp + JE_EOBRUN], eax
    xor eax, eax
    ret
.go:
    push rbx
    lea rbx, [jd_zzoff]
    movzx eax, byte [rsi + CP_TA]
    add eax, 4
    imul eax, HT_SIZE
    lea r8, [r12 + JD_HT + rax]
    mov r10d, [r12 + JD_SS]
.loop:
    cmp r10d, [r12 + JD_SE]
    ja .ok
    JD_NEEDBITS
    JD_ACFAST .fast
    JD_HUFFDEC .bad
    mov r11d, eax
    shr r11d, 4
    and eax, 15
    jz .zero
    add r10d, r11d
    JD_RECEIVE_EXTEND
    mov eax, edx
.fast:
    mov ecx, [r12 + JD_AL]
    shl eax, cl
    movzx ecx, byte [rbx + r10]
    mov [rdi + rcx], ax
    inc r10d
    jmp .loop
.zero:
    cmp r11d, 15
    jne .eob
    add r10d, 16
    jmp .loop
.eob:
    mov eax, 1
    mov ecx, r11d
    shl eax, cl
    test r11d, r11d
    jz .eob_set
    mov esi, eax
    mov ecx, r11d
    JD_GETBITS
    lea eax, [rsi + rdx]
.eob_set:
    dec eax
    mov [rbp + JE_EOBRUN], eax
.ok:
    xor eax, eax
    pop rbx
    ret
.bad:
    mov eax, JPEG_E_DATA
    pop rbx
    ret

; Progressive AC successive-approximation refinement (G.1.2.3): correction
; bits for already-nonzero coefficients, new coefficients of magnitude
; 1 << Al, EOB runs (libjpeg-turbo jdphuff.c decode_mcu_AC_refine order).
jd_blk_acr:
    push rbx
    lea rbx, [jd_zzoff]
    movzx eax, byte [rsi + CP_TA]
    add eax, 4
    imul eax, HT_SIZE
    lea r8, [r12 + JD_HT + rax]
    mov ecx, [r12 + JD_AL]
    mov r9d, 1
    shl r9d, cl                              ; p1
    mov r10d, [r12 + JD_SS]                  ; k
    cmp dword [rbp + JE_EOBRUN], 0
    jne .eobband
.loop:
    cmp r10d, [r12 + JD_SE]
    ja .done
    JD_NEEDBITS
    JD_HUFFDEC .bad
    mov r11d, eax
    shr r11d, 4                              ; r
    and eax, 15
    xor esi, esi                             ; new coefficient value s
    test eax, eax
    jz .nonew
    mov esi, r9d
    shl r13, 1
    dec r14d
    jc .walk
    neg esi
    jmp .walk
.nonew:
    cmp r11d, 15
    je .walk
    mov eax, 1
    mov ecx, r11d
    shl eax, cl
    test r11d, r11d
    jz .eobset
    mov esi, eax
    mov ecx, r11d
    JD_GETBITS
    lea eax, [rsi + rdx]
.eobset:
    mov [rbp + JE_EOBRUN], eax
    jmp .eobband
.walk:
    movzx edx, byte [rbx + r10]
    movsx eax, word [rdi + rdx]
    test eax, eax
    jz .wzero
    test r14d, r14d
    jnz .wbit
    call jd_fill
    movzx edx, byte [rbx + r10]
    movsx eax, word [rdi + rdx]
.wbit:
    shl r13, 1
    dec r14d
    jnc .wnext
    test eax, r9d
    jnz .wnext
    test eax, eax
    js .wneg
    add eax, r9d
    jmp .wstore
.wneg:
    sub eax, r9d
.wstore:
    mov [rdi + rdx], ax
    jmp .wnext
.wzero:
    dec r11d
    js .place
.wnext:
    inc r10d
    cmp r10d, [r12 + JD_SE]
    jbe .walk
.place:
    test esi, esi
    jz .advance
    movzx edx, byte [rbx + r10]
    mov [rdi + rdx], si
.advance:
    inc r10d
    jmp .loop
.eobband:
    cmp r10d, [r12 + JD_SE]
    ja .eobdec
    movzx edx, byte [rbx + r10]
    movsx eax, word [rdi + rdx]
    test eax, eax
    jz .eb_next
    test r14d, r14d
    jnz .eb_bit
    call jd_fill
    movzx edx, byte [rbx + r10]
    movsx eax, word [rdi + rdx]
.eb_bit:
    shl r13, 1
    dec r14d
    jnc .eb_next
    test eax, r9d
    jnz .eb_next
    test eax, eax
    js .eb_neg
    add eax, r9d
    jmp .eb_store
.eb_neg:
    sub eax, r9d
.eb_store:
    mov [rdi + rdx], ax
.eb_next:
    inc r10d
    jmp .eobband
.eobdec:
    dec dword [rbp + JE_EOBRUN]
.done:
    xor eax, eax
    pop rbx
    ret
.bad:
    mov eax, JPEG_E_DATA
    pop rbx
    ret

; ---------------------------------------------------------------------------
; Inverse DCT stages
; ---------------------------------------------------------------------------

; jd_idct_mcu(rdi=participant work): JDM_FUSED, transforms the blocks of
; the MCU at JE_MX/JE_MY (rbp) that lie inside their component.
jd_idct_mcu:
    push rbx
    push r13
    push r14
    mov r14, rdi
    xor ebx, ebx
.blk:
    movzx eax, byte [r12 + JD_MEMB + rbx]
    imul ecx, eax, CP_SIZE
    lea r13, [r12 + JD_COMP + rcx]
    movzx ecx, byte [r12 + JD_MBH + rbx]
    imul ecx, [rbp + JE_MX]
    movzx edx, byte [r12 + JD_MBX + rbx]
    add ecx, edx                             ; block column
    cmp ecx, [r13 + CP_BW]
    jae .next
    movzx edx, byte [r12 + JD_MBV + rbx]
    imul edx, [rbp + JE_MY]
    movzx esi, byte [r12 + JD_MBY + rbx]
    add edx, esi                             ; block row
    cmp edx, [r13 + CP_BH]
    jae .next
    mov esi, [r13 + CP_SSIZE]
    imul ecx, esi
    imul edx, esi
    mov esi, [r13 + CP_PSTRIDE]
    imul rdx, rsi
    add rdx, rcx
    add rdx, [r13 + CP_PLANE]
    mov ecx, [r13 + CP_PSTRIDE]
    shl eax, 7
    lea rsi, [r12 + JD_QLATCH + rax]
    mov rdi, rbx
    shl rdi, 7
    lea rdi, [r14 + JT_MCUBUF + rdi]
    lea r8, [r14 + JT_SCR]
    call qword [r13 + CP_IDCT]
.next:
    inc ebx
    cmp ebx, [r12 + JD_BLKN]
    jb .blk
    pop r14
    pop r13
    pop rbx
    ret

; jd_idct_rows(rdi=participant work, esi=iMCU row r): I(r) - every block of
; block rows [r v, (r+1) v) of each component (coefficient buffer, or ring
; slot r mod JD_RING) into the planes.
jd_idct_rows:
    push rbx
    push rbp
    push r13
    push r14
    push r15
    sub rsp, 16
    mov [rsp], rdi
    mov [rsp + 8], esi
    lea rbp, [r12 + JD_COMP]
    xor r15d, r15d                           ; component
.comp:
    movzx ecx, byte [rbp + CP_V]
    mov r14d, [rsp + 8]
    imul r14d, ecx                           ; first block row
    lea eax, [r14 + rcx]
    cmp eax, [rbp + CP_BH]
    cmova eax, [rbp + CP_BH]
    mov [rsp + 12], eax                      ; end row
    xor r13d, r13d                           ; ring row offset
    cmp dword [r12 + JD_RING], 0
    je .row
    mov eax, [rsp + 8]
    xor edx, edx
    div dword [r12 + JD_RING]
    sub edx, [rsp + 8]
    movzx ecx, byte [rbp + CP_V]
    imul edx, ecx
    mov r13d, edx
.row:
    cmp r14d, [rsp + 12]
    jae .comp_next
    xor ebx, ebx                             ; block column
.col:
    cmp ebx, [rbp + CP_BW]
    jae .row_next
    lea eax, [r14 + r13]
    mov ecx, [rbp + CP_BWP]
    imul rax, rcx
    add rax, rbx
    shl rax, 7
    mov rdi, [rbp + CP_COEF]
    add rdi, rax
    mov eax, r15d
    shl eax, 7
    lea rsi, [r12 + JD_QLATCH + rax]
    mov ecx, [rbp + CP_SSIZE]
    mov eax, r14d
    imul eax, ecx
    mov edx, [rbp + CP_PSTRIDE]
    imul rax, rdx
    mov edx, ebx
    imul edx, ecx
    add rax, rdx
    add rax, [rbp + CP_PLANE]
    mov rdx, rax
    mov ecx, [rbp + CP_PSTRIDE]
    mov r8, [rsp]
    add r8, JT_SCR
    call qword [rbp + CP_IDCT]
    inc ebx
    jmp .col
.row_next:
    inc r14d
    jmp .row
.comp_next:
    add rbp, CP_SIZE
    inc r15d
    cmp r15d, [r12 + JD_NCOMP]
    jb .comp
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; 8x8 ISLOW kernels: rdi = coefficients, rsi = quantiser (both block
; layout, 32-byte aligned), rdx = output, rcx = output stride, r8 = 64-byte
; aligned scratch (>= 192 bytes).  Preserve rbx, rbp, r12-r15.
; ---------------------------------------------------------------------------

; One 1-D ISLOW pass on pair vectors: xmm0 = (x0,x4), xmm1 = (x1,x5),
; xmm2 = (x2,x6), xmm3 = (x3,x7) word pairs; out0..out7 dwords in
; xmm8..xmm15, descaled by sh with rounding constant rnd.
macro JD_IDCT1D_SSE2 rnd, sh {
    movdqa xmm4, xmm0
    pmaddwd xmm4, [jd_k04p]
    paddd xmm4, [rnd]                        ; tmp0 + round
    pmaddwd xmm0, [jd_k04m]
    paddd xmm0, [rnd]                        ; tmp1 + round
    movdqa xmm5, xmm2
    pmaddwd xmm5, [jd_k26a]                  ; tmp3
    pmaddwd xmm2, [jd_k26b]                  ; tmp2
    movdqa xmm6, xmm4
    paddd xmm6, xmm5                         ; tmp10
    psubd xmm4, xmm5                         ; tmp13
    movdqa xmm7, xmm0
    paddd xmm7, xmm2                         ; tmp11
    psubd xmm0, xmm2                         ; tmp12
    movdqa xmm2, xmm1
    pmaddwd xmm2, [jd_ko3a]
    movdqa xmm5, xmm3
    pmaddwd xmm5, [jd_ko3b]
    paddd xmm2, xmm5                         ; odd tmp3
    movdqa xmm8, xmm6
    paddd xmm8, xmm2
    psubd xmm6, xmm2
    movdqa xmm15, xmm6
    movdqa xmm2, xmm1
    pmaddwd xmm2, [jd_ko2a]
    movdqa xmm5, xmm3
    pmaddwd xmm5, [jd_ko2b]
    paddd xmm2, xmm5                         ; odd tmp2
    movdqa xmm9, xmm7
    paddd xmm9, xmm2
    psubd xmm7, xmm2
    movdqa xmm14, xmm7
    movdqa xmm2, xmm1
    pmaddwd xmm2, [jd_ko1a]
    movdqa xmm5, xmm3
    pmaddwd xmm5, [jd_ko1b]
    paddd xmm2, xmm5                         ; odd tmp1
    movdqa xmm10, xmm0
    paddd xmm10, xmm2
    psubd xmm0, xmm2
    movdqa xmm13, xmm0
    pmaddwd xmm1, [jd_ko0a]
    pmaddwd xmm3, [jd_ko0b]
    paddd xmm1, xmm3                         ; odd tmp0
    movdqa xmm11, xmm4
    paddd xmm11, xmm1
    psubd xmm4, xmm1
    movdqa xmm12, xmm4
    psrad xmm8, sh
    psrad xmm9, sh
    psrad xmm10, sh
    psrad xmm11, sh
    psrad xmm12, sh
    psrad xmm13, sh
    psrad xmm14, sh
    psrad xmm15, sh
}

; rows a..d (dword groups) -> xmm0..xmm3 = 4x4 dword transpose.
; Clobbers xmm4-xmm7.
macro JD_T4X4_SSE2 a, b, c, d {
    movdqa xmm4, a
    punpckldq xmm4, b
    movdqa xmm5, a
    punpckhdq xmm5, b
    movdqa xmm6, c
    punpckldq xmm6, d
    movdqa xmm7, c
    punpckhdq xmm7, d
    movdqa xmm0, xmm4
    punpcklqdq xmm0, xmm6
    movdqa xmm1, xmm4
    punpckhqdq xmm1, xmm6
    movdqa xmm2, xmm5
    punpcklqdq xmm2, xmm7
    movdqa xmm3, xmm5
    punpckhqdq xmm3, xmm7
}

; W = packssdw([r8 + 16*y], reg) then (c0,c4),(c1,c5),(c2,c6),(c3,c7).
macro JD_ROWPAIR_SSE2 y, reg {
    movdqa xmm0, [r8 + 16*y]
    packssdw xmm0, reg
    pshufd xmm1, xmm0, 0x4E
    punpcklwd xmm0, xmm1
    movdqa reg, xmm0
}

macro JD_STORE8_SSE2 {
    movdqa [r8], xmm8
    movdqa [r8 + 16], xmm9
    movdqa [r8 + 32], xmm10
    movdqa [r8 + 48], xmm11
    movdqa [r8 + 64], xmm12
    movdqa [r8 + 80], xmm13
    movdqa [r8 + 96], xmm14
    movdqa [r8 + 112], xmm15
}

jd_idct8_sse2:
    ; pass 1 (columns), columns 0-3 then 4-7
    movdqa xmm0, [rdi]
    pmullw xmm0, [rsi]
    movdqa xmm1, [rdi + 32]
    pmullw xmm1, [rsi + 32]
    movdqa xmm2, [rdi + 64]
    pmullw xmm2, [rsi + 64]
    movdqa xmm3, [rdi + 96]
    pmullw xmm3, [rsi + 96]
    JD_IDCT1D_SSE2 jd_rnd1, 11
    JD_STORE8_SSE2
    movdqa xmm0, [rdi + 16]
    pmullw xmm0, [rsi + 16]
    movdqa xmm1, [rdi + 48]
    pmullw xmm1, [rsi + 48]
    movdqa xmm2, [rdi + 80]
    pmullw xmm2, [rsi + 80]
    movdqa xmm3, [rdi + 112]
    pmullw xmm3, [rsi + 112]
    JD_IDCT1D_SSE2 jd_rnd1, 11
    ; rows -> saturated words -> horizontal pairs
    JD_ROWPAIR_SSE2 0, xmm8
    JD_ROWPAIR_SSE2 1, xmm9
    JD_ROWPAIR_SSE2 2, xmm10
    JD_ROWPAIR_SSE2 3, xmm11
    JD_ROWPAIR_SSE2 4, xmm12
    JD_ROWPAIR_SSE2 5, xmm13
    JD_ROWPAIR_SSE2 6, xmm14
    JD_ROWPAIR_SSE2 7, xmm15
    ; rows 4-7 -> pair vectors, parked in scratch
    JD_T4X4_SSE2 xmm12, xmm13, xmm14, xmm15
    movdqa [r8 + 128], xmm0
    movdqa [r8 + 144], xmm1
    movdqa [r8 + 160], xmm2
    movdqa [r8 + 176], xmm3
    JD_T4X4_SSE2 xmm8, xmm9, xmm10, xmm11
    ; pass 2 (rows), rows 0-3 then 4-7
    JD_IDCT1D_SSE2 jd_rnd2, 18
    JD_STORE8_SSE2
    movdqa xmm0, [r8 + 128]
    movdqa xmm1, [r8 + 144]
    movdqa xmm2, [r8 + 160]
    movdqa xmm3, [r8 + 176]
    JD_IDCT1D_SSE2 jd_rnd2, 18
    ; column x: rows 0-7 as saturated words, then bytes
    movdqa xmm0, [r8]
    packssdw xmm0, xmm8
    movdqa xmm1, [r8 + 16]
    packssdw xmm1, xmm9
    packsswb xmm0, xmm1                      ; columns 0, 1
    movdqa xmm1, [r8 + 32]
    packssdw xmm1, xmm10
    movdqa xmm2, [r8 + 48]
    packssdw xmm2, xmm11
    packsswb xmm1, xmm2                      ; columns 2, 3
    movdqa xmm2, [r8 + 64]
    packssdw xmm2, xmm12
    movdqa xmm3, [r8 + 80]
    packssdw xmm3, xmm13
    packsswb xmm2, xmm3                      ; columns 4, 5
    movdqa xmm3, [r8 + 96]
    packssdw xmm3, xmm14
    movdqa xmm4, [r8 + 112]
    packssdw xmm4, xmm15
    packsswb xmm3, xmm4                      ; columns 6, 7
    movdqa xmm4, [jd_b80]
    pxor xmm0, xmm4
    pxor xmm1, xmm4
    pxor xmm2, xmm4
    pxor xmm3, xmm4
    ; 8x8 byte transpose (column pairs -> rows)
    movdqa xmm4, xmm0
    punpcklbw xmm4, xmm1                     ; c0,c2 interleaved
    punpckhbw xmm0, xmm1                     ; c1,c3
    movdqa xmm5, xmm2
    punpcklbw xmm5, xmm3                     ; c4,c6
    punpckhbw xmm2, xmm3                     ; c5,c7
    movdqa xmm6, xmm4
    punpcklbw xmm6, xmm0                     ; rows 0-3, c0-3
    punpckhbw xmm4, xmm0                     ; rows 4-7, c0-3
    movdqa xmm7, xmm5
    punpcklbw xmm7, xmm2                     ; rows 0-3, c4-7
    punpckhbw xmm5, xmm2                     ; rows 4-7, c4-7
    movdqa xmm0, xmm6
    punpckldq xmm0, xmm7                     ; rows 0, 1
    punpckhdq xmm6, xmm7                     ; rows 2, 3
    movdqa xmm1, xmm4
    punpckldq xmm1, xmm5                     ; rows 4, 5
    punpckhdq xmm4, xmm5                     ; rows 6, 7
    movq [rdx], xmm0
    movhps [rdx + rcx], xmm0
    lea rdx, [rdx + rcx*2]
    movq [rdx], xmm6
    movhps [rdx + rcx], xmm6
    lea rdx, [rdx + rcx*2]
    movq [rdx], xmm1
    movhps [rdx + rcx], xmm1
    lea rdx, [rdx + rcx*2]
    movq [rdx], xmm4
    movhps [rdx + rcx], xmm4
    ret

macro JD_IDCT1D_AVX2 rnd, sh {
    vpmaddwd ymm4, ymm0, [jd_k04p]
    vpaddd ymm4, ymm4, [rnd]                 ; tmp0 + round
    vpmaddwd ymm5, ymm0, [jd_k04m]
    vpaddd ymm5, ymm5, [rnd]                 ; tmp1 + round
    vpmaddwd ymm6, ymm2, [jd_k26a]           ; tmp3
    vpmaddwd ymm7, ymm2, [jd_k26b]           ; tmp2
    vpaddd ymm0, ymm4, ymm6                  ; tmp10
    vpsubd ymm4, ymm4, ymm6                  ; tmp13
    vpaddd ymm2, ymm5, ymm7                  ; tmp11
    vpsubd ymm5, ymm5, ymm7                  ; tmp12
    vpmaddwd ymm6, ymm1, [jd_ko3a]
    vpmaddwd ymm7, ymm3, [jd_ko3b]
    vpaddd ymm6, ymm6, ymm7                  ; odd tmp3
    vpaddd ymm8, ymm0, ymm6
    vpsubd ymm15, ymm0, ymm6
    vpmaddwd ymm6, ymm1, [jd_ko2a]
    vpmaddwd ymm7, ymm3, [jd_ko2b]
    vpaddd ymm6, ymm6, ymm7                  ; odd tmp2
    vpaddd ymm9, ymm2, ymm6
    vpsubd ymm14, ymm2, ymm6
    vpmaddwd ymm6, ymm1, [jd_ko1a]
    vpmaddwd ymm7, ymm3, [jd_ko1b]
    vpaddd ymm6, ymm6, ymm7                  ; odd tmp1
    vpaddd ymm10, ymm5, ymm6
    vpsubd ymm13, ymm5, ymm6
    vpmaddwd ymm6, ymm1, [jd_ko0a]
    vpmaddwd ymm7, ymm3, [jd_ko0b]
    vpaddd ymm6, ymm6, ymm7                  ; odd tmp0
    vpaddd ymm11, ymm4, ymm6
    vpsubd ymm12, ymm4, ymm6
    vpsrad ymm8, ymm8, sh
    vpsrad ymm9, ymm9, sh
    vpsrad ymm10, ymm10, sh
    vpsrad ymm11, ymm11, sh
    vpsrad ymm12, ymm12, sh
    vpsrad ymm13, ymm13, sh
    vpsrad ymm14, ymm14, sh
    vpsrad ymm15, ymm15, sh
}

; dst = [U_a | U_b]: rows a (lane 0) and b (lane 1) saturated to words and
; regrouped as horizontal pairs (c0,c4),(c1,c5),(c2,c6),(c3,c7).
macro JD_ROWPAIR_AVX2 dst, ra, rb {
    vpackssdw dst, ra, rb
    vpermq dst, dst, 0xD8
    vpshufb dst, dst, [jd_shuf_pair]
}

jd_idct8_avx2:
    vmovdqa ymm0, [rdi]
    vpmullw ymm0, ymm0, [rsi]
    vmovdqa ymm1, [rdi + 32]
    vpmullw ymm1, ymm1, [rsi + 32]
    vmovdqa ymm2, [rdi + 64]
    vpmullw ymm2, ymm2, [rsi + 64]
    vmovdqa ymm3, [rdi + 96]
    vpmullw ymm3, ymm3, [rsi + 96]
    JD_IDCT1D_AVX2 jd_rnd1, 11
    JD_ROWPAIR_AVX2 ymm0, ymm8, ymm12
    JD_ROWPAIR_AVX2 ymm1, ymm9, ymm13
    JD_ROWPAIR_AVX2 ymm2, ymm10, ymm14
    JD_ROWPAIR_AVX2 ymm3, ymm11, ymm15
    vpunpckldq ymm4, ymm0, ymm1
    vpunpckhdq ymm5, ymm0, ymm1
    vpunpckldq ymm6, ymm2, ymm3
    vpunpckhdq ymm7, ymm2, ymm3
    vpunpcklqdq ymm0, ymm4, ymm6
    vpunpckhqdq ymm1, ymm4, ymm6
    vpunpcklqdq ymm2, ymm5, ymm7
    vpunpckhqdq ymm3, ymm5, ymm7
    JD_IDCT1D_AVX2 jd_rnd2, 18
    vpackssdw ymm0, ymm8, ymm9
    vpackssdw ymm1, ymm10, ymm11
    vpackssdw ymm2, ymm12, ymm13
    vpackssdw ymm3, ymm14, ymm15
    vpacksswb ymm0, ymm0, ymm1               ; per lane: columns 0-3 x 4 rows
    vpacksswb ymm2, ymm2, ymm3               ; columns 4-7
    vpxor ymm0, ymm0, [jd_b80]
    vpxor ymm2, ymm2, [jd_b80]
    vpshufb ymm0, ymm0, [jd_shuf_t4]
    vpshufb ymm2, ymm2, [jd_shuf_t4]
    vpunpckldq ymm1, ymm0, ymm2              ; rows 0,1 | 4,5
    vpunpckhdq ymm3, ymm0, ymm2              ; rows 2,3 | 6,7
    vmovq [rdx], xmm1
    vpextrq [rdx + rcx], xmm1, 1
    lea rax, [rdx + rcx*2]
    vmovq [rax], xmm3
    vpextrq [rax + rcx], xmm3, 1
    lea rax, [rax + rcx*2]
    vextracti128 xmm1, ymm1, 1
    vextracti128 xmm3, ymm3, 1
    vmovq [rax], xmm1
    vpextrq [rax + rcx], xmm1, 1
    lea rax, [rax + rcx*2]
    vmovq [rax], xmm3
    vpextrq [rax + rcx], xmm3, 1
    vzeroupper
    ret

; ---------------------------------------------------------------------------
; Reduced IDCTs (jidctred.c), exact 64-bit arithmetic, int pass-1 storage,
; and the libjpeg range limit: ((x + 512) & 1023) - 512, clamped after the
; +128 level shift.  Same arguments as the 8x8 kernels; r8 scratch holds
; the int32 workspace.
; ---------------------------------------------------------------------------
macro JD_DQ reg, i, j {
    movsx reg, word [rdi + ((((i) and 3)*16 + (j)*2 + ((i) shr 2))*2)]
    movsx r11, word [rsi + ((((i) and 3)*16 + (j)*2 + ((i) shr 2))*2)]
    imul reg, r11
}

; eax <- range-limited sample of the descaled value in eax.  Clobbers r11d.
macro JD_RANGE {
    add eax, 512
    and eax, 1023
    sub eax, 384
    JD_CLAMP eax, r11d
}

; 4x4 even/odd parts from z values; leaves tmp10 r8, tmp12 r9,
; odd tmp0 rbx, odd tmp2 rbp.  Inputs: rax = x0, rcx = x2, rdx = x6.
macro JD_RED4_EVEN {
    shl rax, 14
    imul rcx, rcx, 15137
    imul rdx, rdx, 6270
    sub rcx, rdx
    lea r8, [rax + rcx]
    sub rax, rcx
    mov r9, rax
}
macro JD_RED4_ODD7 {          ; rax = z1 (x7)
    imul rbx, rax, -1730
    imul rbp, rax, -4176
}
macro JD_RED4_ODD5 {          ; rax = z2 (x5)
    imul rcx, rax, 11893
    add rbx, rcx
    imul rcx, rax, -4926
    add rbp, rcx
}
macro JD_RED4_ODD3 {          ; rax = z3 (x3)
    imul rcx, rax, -17799
    add rbx, rcx
    imul rcx, rax, 7373
    add rbp, rcx
}
macro JD_RED4_ODD1 {          ; rax = z4 (x1)
    imul rcx, rax, 8697
    add rbx, rcx
    imul rcx, rax, 20995
    add rbp, rcx
}

macro JD_IDCT4_COL j {
    JD_DQ rax, 0, j
    JD_DQ rcx, 2, j
    JD_DQ rdx, 6, j
    JD_RED4_EVEN
    JD_DQ rax, 7, j
    JD_RED4_ODD7
    JD_DQ rax, 5, j
    JD_RED4_ODD5
    JD_DQ rax, 3, j
    JD_RED4_ODD3
    JD_DQ rax, 1, j
    JD_RED4_ODD1
    lea rax, [r8 + rbp + 2048]
    sar rax, 12
    mov [r10 + (0*8 + j)*4], eax
    mov rax, r8
    sub rax, rbp
    add rax, 2048
    sar rax, 12
    mov [r10 + (3*8 + j)*4], eax
    lea rax, [r9 + rbx + 2048]
    sar rax, 12
    mov [r10 + (1*8 + j)*4], eax
    mov rax, r9
    sub rax, rbx
    add rax, 2048
    sar rax, 12
    mov [r10 + (2*8 + j)*4], eax
}

macro JD_IDCT4_ROW r {
    movsxd rax, dword [r10 + (r*8 + 0)*4]
    movsxd rcx, dword [r10 + (r*8 + 2)*4]
    movsxd rdx, dword [r10 + (r*8 + 6)*4]
    JD_RED4_EVEN
    movsxd rax, dword [r10 + (r*8 + 7)*4]
    JD_RED4_ODD7
    movsxd rax, dword [r10 + (r*8 + 5)*4]
    JD_RED4_ODD5
    movsxd rax, dword [r10 + (r*8 + 3)*4]
    JD_RED4_ODD3
    movsxd rax, dword [r10 + (r*8 + 1)*4]
    JD_RED4_ODD1
    lea rax, [r8 + rbp + (1 shl 18)]
    sar rax, 19
    JD_RANGE
    mov [rdi], al
    mov rax, r8
    sub rax, rbp
    add rax, 1 shl 18
    sar rax, 19
    JD_RANGE
    mov [rdi + 3], al
    lea rax, [r9 + rbx + (1 shl 18)]
    sar rax, 19
    JD_RANGE
    mov [rdi + 1], al
    mov rax, r9
    sub rax, rbx
    add rax, 1 shl 18
    sar rax, 19
    JD_RANGE
    mov [rdi + 2], al
    add rdi, r12
}

jd_idct4:
    push rbx
    push rbp
    push r12
    push r13
    mov r10, r8
    mov r13, rdx
    mov r12, rcx
    JD_IDCT4_COL 0
    JD_IDCT4_COL 1
    JD_IDCT4_COL 2
    JD_IDCT4_COL 3
    JD_IDCT4_COL 5
    JD_IDCT4_COL 6
    JD_IDCT4_COL 7
    mov rdi, r13
    JD_IDCT4_ROW 0
    JD_IDCT4_ROW 1
    JD_IDCT4_ROW 2
    JD_IDCT4_ROW 3
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; 2x2: tmp10 = x0 << 15; tmp0 = -5906 x7 + 6967 x5 - 10426 x3 + 29692 x1
macro JD_IDCT2_COL j {
    JD_DQ r8, 0, j
    shl r8, 15
    JD_DQ rax, 7, j
    imul r9, rax, -5906
    JD_DQ rax, 5, j
    imul rax, rax, 6967
    add r9, rax
    JD_DQ rax, 3, j
    imul rax, rax, -10426
    add r9, rax
    JD_DQ rax, 1, j
    imul rax, rax, 29692
    add r9, rax
    lea rax, [r8 + r9 + 4096]
    sar rax, 13
    mov [r10 + (0*8 + j)*4], eax
    mov rax, r8
    sub rax, r9
    add rax, 4096
    sar rax, 13
    mov [r10 + (1*8 + j)*4], eax
}

macro JD_IDCT2_ROW r {
    movsxd r8, dword [r10 + (r*8 + 0)*4]
    shl r8, 15
    movsxd rax, dword [r10 + (r*8 + 7)*4]
    imul r9, rax, -5906
    movsxd rax, dword [r10 + (r*8 + 5)*4]
    imul rax, rax, 6967
    add r9, rax
    movsxd rax, dword [r10 + (r*8 + 3)*4]
    imul rax, rax, -10426
    add r9, rax
    movsxd rax, dword [r10 + (r*8 + 1)*4]
    imul rax, rax, 29692
    add r9, rax
    lea rax, [r8 + r9 + (1 shl 19)]
    sar rax, 20
    JD_RANGE
    mov [rdx], al
    mov rax, r8
    sub rax, r9
    add rax, 1 shl 19
    sar rax, 20
    JD_RANGE
    mov [rdx + 1], al
    add rdx, rcx
}

jd_idct2:
    mov r10, r8
    JD_IDCT2_COL 0
    JD_IDCT2_COL 1
    JD_IDCT2_COL 3
    JD_IDCT2_COL 5
    JD_IDCT2_COL 7
    JD_IDCT2_ROW 0
    JD_IDCT2_ROW 1
    ret

jd_idct1:
    JD_DQ rax, 0, 0
    add rax, 4
    sar rax, 3
    JD_RANGE
    mov [rdx], al
    ret

; ---------------------------------------------------------------------------
; Output: upsampling and colour conversion, one output line at a time.
; jd_output_rows(rdi=participant work, esi=iMCU row r): O(r) - output lines
; [r Vmax min, (r+1) Vmax min) clipped to the image, reading plane rows of
; iMCU rows r-1..r+1 and the participant's row buffers.
; ---------------------------------------------------------------------------
JO_JT       = 0
JO_END      = 8
JO_ROW      = 16
jd_output_rows:
    push rbx
    push rbp
    push r13
    push r14
    push r15
    sub rsp, 32
    mov [rsp + JO_JT], rdi
    mov eax, [r12 + JD_VMAX]
    imul eax, [r12 + JD_MIN]
    imul esi, eax
    mov ebx, esi                             ; output line y
    add eax, esi
    cmp eax, [r12 + JD_OUTH]
    cmova eax, [r12 + JD_OUTH]
    mov [rsp + JO_END], eax
.line:
    cmp ebx, [rsp + JO_END]
    jae .done
    xor ebp, ebp                             ; component
.comp:
    imul eax, ebp, CP_SIZE
    lea r13, [r12 + JD_COMP + rax]
    mov eax, ebp
    imul eax, [r12 + JD_ROWBYTES]
    add rax, [rsp + JO_JT]
    add rax, JT_ROW
    mov [rsp + JO_ROW], rax
    movzx eax, byte [r13 + CP_UP]
    mov r14d, [r13 + CP_PSTRIDE]
    mov r15, [r13 + CP_PLANE]
    cmp eax, UP_FULL
    je .full
    cmp eax, UP_H2V1
    je .h2v1
    cmp eax, UP_INT
    je .int
    ; vertical fancy: nearest row y/2, other row above (even y) / below
    mov eax, ebx
    shr eax, 1
    mov edx, eax
    test ebx, 1
    jnz .below
    test edx, edx
    jz .rows
    dec edx
    jmp .rows
.below:
    inc edx
    cmp edx, [r13 + CP_DH]
    jb .rows
    dec edx
.rows:
    imul rax, r14
    lea rdi, [r15 + rax]
    imul rdx, r14
    lea rsi, [r15 + rdx]
    mov rdx, [rsp + JO_ROW]
    mov ecx, [r13 + CP_DW]
    cmp byte [r13 + CP_UP], UP_H2V2
    jne .h1v2
    call jd_up_h2v2
    jmp .have_row
.h1v2:
    mov r8d, ebx
    and r8d, 1
    inc r8d                                  ; bias 1 above, 2 below
    call jd_up_h1v2
    jmp .have_row
.full:
    mov eax, ebx
    imul rax, r14
    lea rax, [r15 + rax]
    jmp .store
.h2v1:
    mov eax, ebx
    imul rax, r14
    lea rdi, [r15 + rax]
    mov rsi, [rsp + JO_ROW]
    mov edx, [r13 + CP_DW]
    call jd_up_h2v1
    jmp .have_row
.int:
    mov eax, ebx
    xor edx, edx
    div dword [r13 + CP_VEXP]
    imul rax, r14
    lea rdi, [r15 + rax]
    mov rsi, [rsp + JO_ROW]
    mov edx, [r12 + JD_OUTW]
    mov ecx, [r13 + CP_HEXP]
    call jd_up_int
.have_row:
    mov rax, [rsp + JO_ROW]
.store:
    mov rdx, [rsp + JO_JT]
    mov [rdx + JT_ROWP + rbp*8], rax
    inc ebp
    cmp ebp, [r12 + JD_NCOMP]
    jb .comp
    mov rdi, [r12 + JD_DSTR]
    mov eax, ebx
    imul rdi, rax
    add rdi, [r12 + JD_DST]
    mov esi, [r12 + JD_OUTW]
    mov rdx, [rsp + JO_JT]
    add rdx, JT_ROWP
    mov eax, [r12 + JD_CS]
    cmp eax, JPEG_CS_YCBCR
    je .ycc
    cmp eax, JPEG_CS_GRAY
    je .gray
    cmp eax, JPEG_CS_RGB
    je .rgb
    cmp eax, JPEG_CS_CMYK
    je .cmyk
    call jd_cc_ycck
    jmp .line_next
.ycc:
    call jd_cc_ycc
    jmp .line_next
.gray:
    call jd_cc_gray
    jmp .line_next
.rgb:
    call jd_cc_rgb
    jmp .line_next
.cmyk:
    call jd_cc_cmyk
.line_next:
    inc ebx
    jmp .line
.done:
    add rsp, 32
    pop r15
    pop r14
    pop r13
    pop rbp
    pop rbx
    ret

; Fancy upsamplers.  Columns 0 and the last ones use the scalar form with
; the edge sample replicated (equal to jdsample.c's special first/last
; columns); interior columns run 8 at a time in SSE2 with the same
; integer expressions (all sums < 2^12, exact in 16-bit lanes).

; jd_up_h2v1(rdi=src, rsi=dst, edx=dw > 2): out[2i] = (3x[i] + x[i-1] + 1)
; >> 2, out[2i+1] = (3x[i] + x[i+1] + 2) >> 2.
jd_up_h2v1:
    pxor xmm7, xmm7
    xor r10d, r10d
    mov r11d, 1
.scalar:
    cmp r10d, r11d
    jae .scalar_done
    movzx eax, byte [rdi + r10]
    lea eax, [rax + rax*2]
    mov r8d, r10d
    test r8d, r8d
    jz .left
    dec r8d
.left:
    movzx r9d, byte [rdi + r8]
    lea r9d, [rax + r9 + 1]
    shr r9d, 2
    mov [rsi + r10*2], r9b
    lea r8d, [r10 + 1]
    cmp r8d, edx
    jb .right
    mov r8d, r10d
.right:
    movzx r9d, byte [rdi + r8]
    lea r9d, [rax + r9 + 2]
    shr r9d, 2
    mov [rsi + r10*2 + 1], r9b
    inc r10d
    jmp .scalar
.scalar_done:
    cmp r10d, edx
    jae .ret
    lea eax, [r10 + 8]
    cmp eax, edx
    jae .tail
    movq xmm0, [rdi + r10 - 1]
    punpcklbw xmm0, xmm7                     ; x[i-1 ..]
    movq xmm1, [rdi + r10]
    punpcklbw xmm1, xmm7                     ; x[i ..]
    movq xmm2, [rdi + r10 + 1]
    punpcklbw xmm2, xmm7                     ; x[i+1 ..]
    movdqa xmm3, xmm1
    paddw xmm3, xmm1
    paddw xmm3, xmm1                         ; 3x
    paddw xmm0, xmm3
    paddw xmm0, [jd_w1]
    psrlw xmm0, 2                            ; even outputs
    paddw xmm2, xmm3
    paddw xmm2, [jd_w2]
    psrlw xmm2, 2                            ; odd outputs
    packuswb xmm0, xmm0
    packuswb xmm2, xmm2
    punpcklbw xmm0, xmm2
    movdqu [rsi + r10*2], xmm0
    add r10d, 8
    jmp .scalar_done
.tail:
    mov r11d, edx
    jmp .scalar
.ret:
    ret

; jd_up_h2v2(rdi=nearest row, rsi=other row, rdx=dst, ecx=dw > 2): column
; sums cs = 3*near + far, then out[2i] = (3cs[i] + cs[i-1] + 8) >> 4 and
; out[2i+1] = (3cs[i] + cs[i+1] + 7) >> 4.
macro JD_COLSUM_SSE2 reg, off {
    movq reg, [rdi + r10 + off]
    punpcklbw reg, xmm7
    movq xmm6, [rsi + r10 + off]
    punpcklbw xmm6, xmm7
    paddw xmm6, reg
    paddw reg, reg
    paddw reg, xmm6
}

jd_up_h2v2:
    push rbx
    pxor xmm7, xmm7
    xor r10d, r10d
    mov r11d, 1
.scalar:
    cmp r10d, r11d
    jae .scalar_done
    movzx eax, byte [rdi + r10]
    lea eax, [rax + rax*2]
    movzx ebx, byte [rsi + r10]
    add ebx, eax                             ; cs[i]
    lea ebx, [rbx + rbx*2]                   ; 3cs[i]
    mov r8d, r10d
    test r8d, r8d
    jz .left
    dec r8d
.left:
    movzx eax, byte [rdi + r8]
    lea eax, [rax + rax*2]
    movzx r9d, byte [rsi + r8]
    add eax, r9d
    lea eax, [rbx + rax + 8]
    shr eax, 4
    mov [rdx + r10*2], al
    lea r8d, [r10 + 1]
    cmp r8d, ecx
    jb .right
    mov r8d, r10d
.right:
    movzx eax, byte [rdi + r8]
    lea eax, [rax + rax*2]
    movzx r9d, byte [rsi + r8]
    add eax, r9d
    lea eax, [rbx + rax + 7]
    shr eax, 4
    mov [rdx + r10*2 + 1], al
    inc r10d
    jmp .scalar
.scalar_done:
    cmp r10d, ecx
    jae .ret
    lea eax, [r10 + 8]
    cmp eax, ecx
    jae .tail
    JD_COLSUM_SSE2 xmm0, -1                  ; cs[i-1 ..]
    JD_COLSUM_SSE2 xmm1, 0                   ; cs[i ..]
    JD_COLSUM_SSE2 xmm2, 1                   ; cs[i+1 ..]
    movdqa xmm3, xmm1
    paddw xmm3, xmm1
    paddw xmm3, xmm1                         ; 3cs
    paddw xmm0, xmm3
    paddw xmm0, [jd_w8]
    psrlw xmm0, 4
    paddw xmm2, xmm3
    paddw xmm2, [jd_w7]
    psrlw xmm2, 4
    packuswb xmm0, xmm0
    packuswb xmm2, xmm2
    punpcklbw xmm0, xmm2
    movdqu [rdx + r10*2], xmm0
    add r10d, 8
    jmp .scalar_done
.tail:
    mov r11d, ecx
    jmp .scalar
.ret:
    pop rbx
    ret

; jd_up_h1v2(rdi=nearest row, rsi=other row, rdx=dst, ecx=dw, r8d=bias)
jd_up_h1v2:
    xor r9d, r9d
.col:
    movzx eax, byte [rdi + r9]
    lea eax, [rax + rax*2]
    movzx r10d, byte [rsi + r9]
    add eax, r10d
    add eax, r8d
    shr eax, 2
    mov [rdx + r9], al
    inc r9d
    cmp r9d, ecx
    jb .col
    ret

; jd_up_int(rdi=src, rsi=dst, edx=output samples, ecx=h_expand)
jd_up_int:
    xor r8d, r8d
.sample:
    cmp r8d, edx
    jae .done
    movzx eax, byte [rdi]
    inc rdi
    mov r9d, ecx
.rep:
    mov [rsi + r8], al
    inc r8d
    dec r9d
    jnz .rep
    jmp .sample
.done:
    ret

; Colour converters: rdi = output BGRA line, esi = pixels, rdx = the
; component rows (u64[4]).
jd_cc_gray:
    mov r8, [rdx]
    xor ecx, ecx
.px:
    movzx eax, byte [r8 + rcx]
    imul eax, eax, 0x010101
    or eax, 0xFF000000
    mov [rdi + rcx*4], eax
    inc ecx
    cmp ecx, esi
    jb .px
    ret

jd_cc_rgb:
    mov r8, [rdx]
    mov r9, [rdx + 8]
    mov r10, [rdx + 16]
    xor ecx, ecx
.px:
    movzx eax, byte [r8 + rcx]
    shl eax, 16
    movzx edx, byte [r9 + rcx]
    shl edx, 8
    or eax, edx
    movzx edx, byte [r10 + rcx]
    or eax, edx
    or eax, 0xFF000000
    mov [rdi + rcx*4], eax
    inc ecx
    cmp ecx, esi
    jb .px
    ret

; YCbCr -> R, G, B unclamped (jdcolor.c tables, inline):
;   R = y + ((91881 cr' + 2^15) >> 16)
;   G = y + ((-22554 cb' - 46802 cr' + 2^15) >> 16)
;   B = y + ((116130 cb' + 2^15) >> 16)
; in: eax = y, edx = cb - 128, ebx = cr - 128; out: ebp R, r13d G, r14d B.
macro JD_YCC_RGB {
    imul ebp, ebx, 91881
    add ebp, 32768
    sar ebp, 16
    add ebp, eax
    imul r13d, edx, -22554
    imul r14d, ebx, -46802
    add r13d, r14d
    add r13d, 32768
    sar r13d, 16
    add r13d, eax
    imul r14d, edx, 116130
    add r14d, 32768
    sar r14d, 16
    add r14d, eax
}

; 8 pixels per step in SSE2 with the same exact integers, splitting each
; multiplier into a multiple of 2^16 and a 16-bit part:
;   (91881 cr' + 2^15) >> 16             = cr' + ((26345 cr' + 2^15) >> 16)
;   (116130 cb' + 2^15) >> 16            = 2cb' + ((-14942 cb' + 2^15) >> 16)
;   (-22554 cb' - 46802 cr' + 2^15) >> 16 = -cr' + ((-22554 cb' + 18734 cr'
;                                                   + 2^15) >> 16)
; (PMADDWD on (c', 2) . (k, 2^14) supplies the 2^15), then the unclamped
; sums are saturated to 0..255 by PACKUSWB.  The remaining pixels use the
; scalar form.
jd_cc_ycc:
    push rbx
    push rbp
    push r13
    push r14
    mov r8, [rdx]
    mov r9, [rdx + 8]
    mov r10, [rdx + 16]
    pxor xmm7, xmm7
    pcmpeqb xmm15, xmm15
    movdqa xmm14, [jd_w128]
    movdqa xmm13, [jd_w2]
    mov r11d, esi
    and r11d, -8
    xor ecx, ecx
.vec:
    cmp ecx, r11d
    jae .rest
    movq xmm0, [r8 + rcx]
    punpcklbw xmm0, xmm7                     ; y
    movq xmm1, [r9 + rcx]
    punpcklbw xmm1, xmm7
    psubw xmm1, xmm14                        ; cb'
    movq xmm2, [r10 + rcx]
    punpcklbw xmm2, xmm7
    psubw xmm2, xmm14                        ; cr'
    movdqa xmm3, xmm2
    punpcklwd xmm3, xmm13
    pmaddwd xmm3, [jd_kr]
    psrad xmm3, 16
    movdqa xmm4, xmm2
    punpckhwd xmm4, xmm13
    pmaddwd xmm4, [jd_kr]
    psrad xmm4, 16
    packssdw xmm3, xmm4
    paddw xmm3, xmm2
    paddw xmm3, xmm0                         ; R
    movdqa xmm4, xmm1
    punpcklwd xmm4, xmm13
    pmaddwd xmm4, [jd_kb]
    psrad xmm4, 16
    movdqa xmm5, xmm1
    punpckhwd xmm5, xmm13
    pmaddwd xmm5, [jd_kb]
    psrad xmm5, 16
    packssdw xmm4, xmm5
    paddw xmm4, xmm1
    paddw xmm4, xmm1
    paddw xmm4, xmm0                         ; B
    movdqa xmm5, xmm1
    punpcklwd xmm5, xmm2
    pmaddwd xmm5, [jd_kg]
    paddd xmm5, [jd_d32768]
    psrad xmm5, 16
    movdqa xmm6, xmm1
    punpckhwd xmm6, xmm2
    pmaddwd xmm6, [jd_kg]
    paddd xmm6, [jd_d32768]
    psrad xmm6, 16
    packssdw xmm5, xmm6
    psubw xmm5, xmm2
    paddw xmm5, xmm0                         ; G
    packuswb xmm3, xmm3
    packuswb xmm4, xmm4
    packuswb xmm5, xmm5
    punpcklbw xmm4, xmm5                     ; B, G
    punpcklbw xmm3, xmm15                    ; R, 255
    movdqa xmm6, xmm4
    punpcklwd xmm4, xmm3
    punpckhwd xmm6, xmm3
    movdqu [rdi + rcx*4], xmm4
    movdqu [rdi + rcx*4 + 16], xmm6
    add ecx, 8
    jmp .vec
.rest:
    cmp ecx, esi
    jae .done
.px:
    movzx eax, byte [r8 + rcx]
    movzx edx, byte [r9 + rcx]
    sub edx, 128
    movzx ebx, byte [r10 + rcx]
    sub ebx, 128
    JD_YCC_RGB
    JD_CLAMP ebp, r11d
    JD_CLAMP r13d, r11d
    JD_CLAMP r14d, r11d
    shl ebp, 16
    shl r13d, 8
    or ebp, r13d
    or ebp, r14d
    or ebp, 0xFF000000
    mov [rdi + rcx*4], ebp
    inc ecx
    cmp ecx, esi
    jb .px
.done:
    pop r14
    pop r13
    pop rbp
    pop rbx
    ret

; round(a * b / 255) for a, b in 0..255: t = ab + 128, (t + (t >> 8)) >> 8.
; reg = a, kreg = b.  Clobbers tmp.
macro JD_MUL255 reg, kreg, tmp {
    imul reg, kreg
    add reg, 128
    mov tmp, reg
    shr tmp, 8
    add reg, tmp
    shr reg, 8
}

jd_cc_cmyk:
    push rbx
    push rbp
    push r13
    mov r8, [rdx]
    mov r9, [rdx + 8]
    mov r10, [rdx + 16]
    mov r11, [rdx + 24]
    xor ecx, ecx
.px:
    movzx ebx, byte [r11 + rcx]              ; K
    movzx eax, byte [r8 + rcx]               ; C -> R
    JD_MUL255 eax, ebx, edx
    movzx ebp, byte [r9 + rcx]               ; M -> G
    JD_MUL255 ebp, ebx, edx
    movzx r13d, byte [r10 + rcx]             ; Y -> B
    JD_MUL255 r13d, ebx, edx
    shl eax, 16
    shl ebp, 8
    or eax, ebp
    or eax, r13d
    or eax, 0xFF000000
    mov [rdi + rcx*4], eax
    inc ecx
    cmp ecx, esi
    jb .px
    pop r13
    pop rbp
    pop rbx
    ret

; YCCK: C = 255 - R, M = 255 - G, Y = 255 - B of the YCbCr conversion
; (clamped, jdcolor.c ycck_cmyk_convert), then the CMYK mapping.
jd_cc_ycck:
    push rbx
    push rbp
    push r13
    push r14
    push r15
    push qword [rdx + 24]                    ; K row
    mov r8, [rdx]
    mov r9, [rdx + 8]
    mov r10, [rdx + 16]
    xor ecx, ecx
.px:
    movzx eax, byte [r8 + rcx]
    movzx edx, byte [r9 + rcx]
    sub edx, 128
    movzx ebx, byte [r10 + rcx]
    sub ebx, 128
    JD_YCC_RGB
    mov eax, 255
    sub eax, ebp
    mov ebp, eax
    mov eax, 255
    sub eax, r13d
    mov r13d, eax
    mov eax, 255
    sub eax, r14d
    mov r14d, eax
    JD_CLAMP ebp, r11d
    JD_CLAMP r13d, r11d
    JD_CLAMP r14d, r11d
    mov r11, [rsp]
    movzx ebx, byte [r11 + rcx]              ; K
    JD_MUL255 ebp, ebx, r15d
    JD_MUL255 r13d, ebx, r15d
    JD_MUL255 r14d, ebx, r15d
    shl ebp, 16
    shl r13d, 8
    or ebp, r13d
    or ebp, r14d
    or ebp, 0xFF000000
    mov [rdi + rcx*4], ebp
    inc ecx
    cmp ecx, esi
    jb .px
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop rbp
    pop rbx
    ret

section '.rodata' align 64

; 1-D ISLOW pair multipliers (low word: row/column g, high word: g + 4),
; from the jidctint.c constants FIX_0_298631336 = 2446, FIX_0_390180644 =
; 3196, FIX_0_541196100 = 4433, FIX_0_765366865 = 6270, FIX_0_899976223 =
; 7373, FIX_1_175875602 = 9633, FIX_1_501321110 = 12299, FIX_1_847759065 =
; 15137, FIX_1_961570560 = 16069, FIX_2_053119869 = 16819,
; FIX_2_562915447 = 20995, FIX_3_072711026 = 25172, expanded so each output
; is a sum of exact pair products:
;   tmp0/tmp1 = (x0 +/- x4) << 13
;   tmp3 = x2 (c541 + c765) + x6 c541;  tmp2 = x2 c541 + x6 (c541 - c1847)
;   odd tmpN = (x1, x5) . koNa + (x3, x7) . koNb
align 32
jd_k04p:    times 8 dw 8192, 8192
jd_k04m:    times 8 dw 8192, -8192
jd_k26a:    times 8 dw 10703, 4433
jd_k26b:    times 8 dw 4433, -10704
jd_ko0a:    times 8 dw 2260, 9633
jd_ko0b:    times 8 dw -6436, -11363
jd_ko1a:    times 8 dw 6437, 2261
jd_ko1b:    times 8 dw -11362, 9633
jd_ko2a:    times 8 dw 9633, -11362
jd_ko2b:    times 8 dw -2259, -6436
jd_ko3a:    times 8 dw 11363, 6437
jd_ko3b:    times 8 dw 9633, 2260
jd_rnd1:    times 8 dd 1 shl 10
jd_rnd2:    times 8 dd 1 shl 17
jd_b80:     times 32 db 0x80
jd_shuf_pair:
    db 0, 1, 8, 9, 2, 3, 10, 11, 4, 5, 12, 13, 6, 7, 14, 15
    db 0, 1, 8, 9, 2, 3, 10, 11, 4, 5, 12, 13, 6, 7, 14, 15
jd_shuf_t4:
    db 0, 4, 8, 12, 1, 5, 9, 13, 2, 6, 10, 14, 3, 7, 11, 15
    db 0, 4, 8, 12, 1, 5, 9, 13, 2, 6, 10, 14, 3, 7, 11, 15

; Upsampling rounding words and YCbCr pair multipliers (see jd_cc_ycc).
align 16
jd_w1:      times 8 dw 1
jd_w2:      times 8 dw 2
jd_w7:      times 8 dw 7
jd_w8:      times 8 dw 8
jd_w128:    times 8 dw 128
jd_kr:      times 4 dw 26345, 16384
jd_kb:      times 4 dw -14942, 16384
jd_kg:      times 4 dw -22554, 18734
jd_d32768:  times 4 dd 32768

; Zigzag index -> byte offset of the coefficient in the block layout
; (natural (i, j) at word (i and 3)*16 + 2j + (i shr 2)); entries 64..79
; repeat the last coefficient so corrupt run lengths stay in the block
; (as libjpeg's padded jpeg_natural_order).
macro JD_ZZ [n] {
    forward
    db ((((n) shr 3) and 3)*16 + ((n) and 7)*2 + ((n) shr 5))*2
}
jd_zzoff:
    JD_ZZ 0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, \
          12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28, \
          35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, \
          58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63, \
          63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63, 63

; T.81 Annex K.3 typical Huffman tables (Tables K.3-K.6) as DHT entries:
; slot (0-3 DC, 4-7 AC), 16 code-length counts, symbols.
jd_std_dht:
    db 0
    db 0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0
    db 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11
    db 1
    db 0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0
    db 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11
    db 4
    db 0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7d
    db 0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12
    db 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07
    db 0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xa1, 0x08
    db 0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52, 0xd1, 0xf0
    db 0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0a, 0x16
    db 0x17, 0x18, 0x19, 0x1a, 0x25, 0x26, 0x27, 0x28
    db 0x29, 0x2a, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39
    db 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49
    db 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59
    db 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69
    db 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79
    db 0x7a, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89
    db 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98
    db 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7
    db 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6
    db 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5
    db 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4
    db 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe1, 0xe2
    db 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea
    db 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8
    db 0xf9, 0xfa
    db 5
    db 0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77
    db 0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21
    db 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71
    db 0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91
    db 0xa1, 0xb1, 0xc1, 0x09, 0x23, 0x33, 0x52, 0xf0
    db 0x15, 0x62, 0x72, 0xd1, 0x0a, 0x16, 0x24, 0x34
    db 0xe1, 0x25, 0xf1, 0x17, 0x18, 0x19, 0x1a, 0x26
    db 0x27, 0x28, 0x29, 0x2a, 0x35, 0x36, 0x37, 0x38
    db 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48
    db 0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58
    db 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68
    db 0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78
    db 0x79, 0x7a, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87
    db 0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96
    db 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5
    db 0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4
    db 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3
    db 0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2
    db 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda
    db 0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9
    db 0xea, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8
    db 0xf9, 0xfa
