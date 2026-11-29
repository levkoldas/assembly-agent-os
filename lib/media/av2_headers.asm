; av2_headers.asm - AV2 frame layer: OBUs, sequence/frame headers, reference
; state, output scheduling and the public decoder API.
;
; Owner of the processes listed for av2_headers.asm in av2_dec.inc (spec:
; AV2 Bitstream & Decoding Process Specification v1.0.0).  Every routine
; below r15-relative follows the av2_dec.inc calling convention.
;
; Structure.  The OBU walker (hdr_step) parses length-delimited OBUs and
; stops whenever work owned by another module is due, returning an event
; (an operation request) instead of calling that module:
;   EV_END        all input consumed (or a flush finished)
;   EV_FRAME      a frame header that needs sample decoding completed
;                 (tiles, a bridge frame, TIP output or BRU copy follow)
;   EV_TILE       one tile is ready: TileNum, MiRow/ColStart/End,
;                 BruTileActive, AV2D.tile_data/tile_size
;   EV_FRAME_DONE every tile of the frame was delivered (or the frame has
;                 none); the caller runs frame_end_update_cdf / the 7.2
;                 filter steps, then calls hdr_step again, which performs
;                 the rest of decode_frame_wrapup: 7.23 reference update
;                 and 7.21 output scheduling.
; av2_dec_parse_headers drives the walker ignoring sample work (header
; state, reference bookkeeping and output scheduling are identical);
; av2_dec_run (section .text.av2_decode) drives it in stages and calls the
; other decoder modules: EV_TILE records the tile, EV_FRAME_DONE first
; returns the frame's tiles as jobs (av2_dec_job, each tile on its own
; participant copy of the context, the tile CDFs exit_symbol needs kept per
; tile and combined in tile order afterwards), then the av2_post.asm filter
; stages as jobs, then resumes the walker; av2_dec_decode runs every job on
; the caller.  This is dav1d's tile and post filter task split
; (https://code.videolan.org/videolan/dav1d src/internal.h enum TaskType)
; with a stage barrier between the task types of one frame.  Linking only
; the header path with --gc-sections keeps it free of references to the
; sample-decoding modules.
;
; Input form: av2_dec_decode / av2_dec_parse_headers take whole OBUs in the
; length-delimited bitstream format of Annex B (B.2: leb128 obu size, then
; the OBU), the only OBU framing the spec defines.  A call normally carries
; one temporal unit (it starts with OBU_TEMPORAL_DELIMITER); any number of
; complete OBUs is accepted.  len = 0 signals the end of the bitstream:
; 7.1 "after all OBUs have been decoded, flush implicit output frames (0)".
;
; OBUs parsed: temporal delimiter, sequence header (complete 5.4),
; multi-frame header, MSDO, quantizer matrix, film grain, content
; interpretation, SEF/TIP/bridge frame headers and tile groups (5.18, 5.19).
; OBUs ignored as the spec permits (they do not change decoded samples or
; output order for the decoded extended layer): metadata (5.17, "decoders
; should ignore"), operating point set (6.10.1 "OPS processing is entirely
; optional"), layer configuration record and atlas segment (application
; output policy only, 7.21.1), buffer removal timing (Annex E decoder
; model), padding and reserved types.  Extended layers: OBUs of the first
; non-global obu_xlayer_id seen (7.1 extraction) are decoded; other
; extended layers are skipped.

format ELF64
use64

include 'lib/media/av2_dec.inc'

; walker events
EV_END        = 0
EV_FRAME      = 1
EV_TILE       = 2
EV_FRAME_DONE = 3

; walker phases (HP.phase)
PH_OBUS       = 0       ; between OBUs
PH_TILES      = 1       ; inside tile_group_payload
PH_DONE       = 2       ; EV_FRAME_DONE returned, wrapup tail pending
PH_WRAP       = 3       ; EV_FRAME_DONE due next (no tiles)

; private region layout (AV2D.priv_hdr)
virtual at AV2D.priv_hdr
HP:
.phase          dd ?
.pending_frame  dd ?    ; EV_FRAME not yet returned for the current frame
.in_data        dq ?    ; remaining input
.in_end         dq ?
.obu_start      dq ?    ; current OBU payload start / end (bytes)
.obu_payload_end dq ?
.tg_data        dq ?    ; tile_group_payload cursor
.tg_sz          dq ?
.tile_data      dq ?    ; EV_TILE: tile bytes
.tile_size      dq ?
.frame_has_tiles dd ?   ; tile data was delivered for this frame
.tile_out       dd ?    ; EV_TILE returned for TileNum: the next step
                        ; advances TileNum (TileNum is the tile's index
                        ; while it is decoded, as in tile_group_payload)
.cur_output_done dd ?
; threaded driver (av2_dec_run): the stage reported with AV2_JOBS, its job
; count, the frame's tiles recorded so far, the context generation (bumped
; whenever a stage's jobs start, see part_refresh), the decoder context a
; participant copy belongs to (0 in the decoder's own context) and the
; carved per-frame arrays
.stage          dd ?
.job_count      dd ?
.ntiles         dd ?
.gen            dd ?
.part_owner     dq ?
.tile_recs      dq ?    ; [ AV2_MAX_TILES ] { u64 data, u64 size } by TileNum
.cdf_slots      dq ?    ; [ AV2_CDF_SAVE_SLOTS ] tile CDF contexts (cdf_slot)
.cdf_tile_buf   dq ?    ; tile CDF context of tiles no slot keeps
; tile_params outputs
.tp_sbRowStarts rd MAX_TILE_ROWS + 1
.tp_sbColStarts rd MAX_TILE_COLS + 1
.tp_sbRows      dd ?
.tp_sbCols      dd ?
.tp_tileRows    dd ?
.tp_tileRowsLog2 dd ?
.tp_tileCols    dd ?
.tp_tileColsLog2 dd ?
.tp_uniform     dd ?
.tp_sbShift     dd ?
.tp_level       dd ?
.tp_tier        dd ?
; uniform_spacing output
.us_count       dd ?
; read_wienerns_filter (frame filter path) locals
.wn_matchIndices rd WIENER_NS_CLASSES
.wn_merged      rd WIENER_NS_CLASSES
.wn_groupCounts rd 3
.wn_groupHits   rd 3
.wn_groupBase   rd 3
.mapOrderHint   rd NUM_REF_FRAMES
.mapBaseQIdx    rd NUM_REF_FRAMES
.scan           rw 64
.gm_base        rd 6
.gm_scaled      rd 6
.end:
end virtual
assert HP.end <= AV2D.priv_hdr + AV2_PRIV_HDR_BYTES

; ---------------------------------------------------------------- macros
; eax = f(n)
macro RD n {
        mov     esi, n
        call    br_f
}
; dst = f(n)   (dst is a memory operand expression)
macro RDM dst, n {
        RD      n
        mov     dword [dst], eax
}
; [rbx + SEQ.field] = f(n)
macro RDS field, n {
        RD      n
        mov     dword [rbx + SEQ.#field], eax
}
; [r15 + AV2D.field] = f(n)
macro RDF field, n {
        RD      n
        mov     dword [r15 + AV2D.#field], eax
}
; branch to target on a sticky bit-reader error
macro CHK target {
        cmp     dword [r15 + AV2D.br_err], 0
        jne     target
}
; eax = active sequence header field
macro SHF field {
        mov     eax, [r15 + SH + SEQ.#field]
}

section '.rodata' align 16

; Segmentation_Feature_Bits / Signed / Max (5.18.7.1)
seg_feature_bits:       db 9, 0, 0
seg_feature_signed:     db 1, 0, 0
align 4
seg_feature_max:        dd MAXQ_BITS, 0, 0
; Dist_Score_Lookup (7.7)
dist_score_lookup:      dd 0, 64, 96, 112, 120, 124, 126
; Encode/Decode_Num_Filter_Classes (5.18.7.11)
encode_num_filter_classes: db 0, 0, 1, 2, 3, 0, 4, 0, 5, 0, 0, 0, 6, 0, 0, 0, 7
decode_num_filter_classes: db 1, 2, 3, 4, 6, 8, 12, 16
; Fundamental_Tx_Size (5.4.11): TX_8X8, TX_8X4, TX_4X8
fundamental_tx_size:    db TX_8X8, TX_8X4, TX_4X8
; Aspect_Ratio_Width / Height (5.15)
aspect_ratio_width:     db 0, 1, 12, 10, 16, 40, 24, 20, 32, 80, 18, 15, 64, 160, 4, 3, 2
aspect_ratio_height:    db 0, 1, 11, 11, 11, 33, 11, 11, 11, 33, 11, 11, 33, 99, 3, 2, 1

extrn av_ceil_log2
extrn av_tile_log2
extrn av_inverse_recenter
extrn av2_mi_width_log2
extrn av2_num_4x4_blocks_wide
extrn av2_tile_width_scaling_factor
extrn av2_tile_area_scaling_factor
extrn av2_tx_width
extrn av2_tx_height
extrn av2_default_warp_params
extrn av2_div_lut
extrn av2_wiener_ns_taps_min
extrn av2_wiener_ns_taps_k
extrn av2_wiener_ns_taps_present
extrn av2_shuffled_index
extrn av2_ccso_quant_sz
extrn av2_ccso_offset
extrn av2_pc_wiener_filters

section '.text' executable

public av2_dec_work_size
public av2_dec_init
public av2_dec_parse_headers

public av2_probe
public av2_get_relative_dist
public av2_get_qindex
public av2_resolve_divisor
public av2_search_frame_filters
public av2_fill_first_slot

; ===================================================== descriptors (4.11)

; br_f(esi = n, 0..32) -> eax = f(n).  On overrun: br_err = AV2_EBOUNDS,
; the position is clamped to the end and 0 is returned.  Clobbers rcx,
; rdx, rsi, r8-r10.
br_f:
        xor     eax, eax
        test    esi, esi
        jz      .ret
        mov     rcx, [r15 + AV2D.br_pos]
        lea     rdx, [rcx + rsi]
        cmp     rdx, [r15 + AV2D.br_end]
        ja      .over
        mov     [r15 + AV2D.br_pos], rdx
        mov     r8, [r15 + AV2D.br_data]
.bit:   mov     r9, rcx
        shr     r9, 3
        movzx   edx, byte [r8 + r9]
        mov     r10d, ecx
        not     r10d
        and     r10d, 7
        bt      edx, r10d
        adc     eax, eax
        inc     rcx
        dec     esi
        jnz     .bit
.ret:   ret
.over:  mov     rdx, [r15 + AV2D.br_end]
        mov     [r15 + AV2D.br_pos], rdx
        cmp     dword [r15 + AV2D.br_err], 0
        jne     .ret0
        mov     dword [r15 + AV2D.br_err], AV2_EBOUNDS
.ret0:  xor     eax, eax
        ret

; br_fail(esi = status): record a sticky error (first one wins), eax = 0.
br_fail:
        cmp     dword [r15 + AV2D.br_err], 0
        jne     .ret
        mov     [r15 + AV2D.br_err], esi
.ret:   xor     eax, eax
        ret

; uvlc() -> eax.  leadingZeros >= 32 is a conformance violation (EFORMAT).
br_uvlc:
        push    rbx
        xor     ebx, ebx
.lz:    RD      1
        CHK     .done0
        test    eax, eax
        jnz     .val
        inc     ebx
        cmp     ebx, 32
        jb      .lz
        mov     esi, AV2_EFORMAT
        call    br_fail
        jmp     .done0
.val:   test    ebx, ebx
        jz      .done0
        RD      ebx
        mov     ecx, ebx
        mov     edx, 1
        shl     rdx, cl
        dec     rdx
        add     rax, rdx
        pop     rbx
        ret
.done0: xor     eax, eax
        pop     rbx
        ret

; svlc() -> eax (signed)
br_svlc:
        call    br_uvlc
        mov     edx, eax
        inc     rdx
        shr     rdx, 1
        test    eax, 1
        mov     eax, edx
        jnz     .pos
        neg     eax
.pos:   ret

; su(esi = n) -> eax sign extended
br_su:
        push    rbx
        mov     ebx, esi
        call    br_f
        lea     ecx, [ebx - 1]
        mov     edx, 1
        shl     edx, cl
        test    eax, edx
        jz      .done
        sub     eax, edx
        sub     eax, edx
.done:  pop     rbx
        ret

; ns(esi = n >= 1) -> eax in 0..n-1
br_ns:
        push    rbx
        push    r12
        push    r13
        mov     ebx, esi
        bsr     ecx, ebx                ; FloorLog2(n)
        inc     ecx                     ; w
        mov     r12d, 1
        shl     r12d, cl
        sub     r12d, ebx               ; m
        lea     esi, [ecx - 1]
        call    br_f
        cmp     eax, r12d
        jb      .done
        mov     r13d, eax
        RD      1
        lea     eax, [eax + r13d * 2]
        sub     eax, r12d
.done:  pop     r13
        pop     r12
        pop     rbx
        ret

; tu(esi = mx) -> eax
br_tu:
        push    rbx
        push    r12
        mov     r12d, esi
        xor     ebx, ebx
.l:     cmp     ebx, r12d
        jae     .max
        RD      1
        test    eax, eax
        jz      .idx
        inc     ebx
        jmp     .l
.idx:   mov     eax, ebx
        pop     r12
        pop     rbx
        ret
.max:   mov     eax, r12d
        pop     r12
        pop     rbx
        ret

; rg(esi = n) -> eax; -1 (never reached by conformance) is EFORMAT.
br_rg:
        push    rbx
        push    r12
        mov     r12d, esi
        xor     ebx, ebx
.l:     RD      1
        CHK     .bad
        test    eax, eax
        jz      .rem
        inc     ebx
        cmp     ebx, 32
        jb      .l
.bad:   mov     esi, AV2_EFORMAT
        call    br_fail
        pop     r12
        pop     rbx
        ret
.rem:   RD      r12d
        mov     ecx, r12d
        shl     ebx, cl
        add     eax, ebx
        pop     r12
        pop     rbx
        ret

; le(esi = n bytes) -> eax (n <= 4)
br_le:
        push    rbx
        push    r12
        push    r13
        mov     r12d, esi
        xor     ebx, ebx
        xor     r13d, r13d
.l:     cmp     r13d, r12d
        jae     .done
        RD      8
        lea     ecx, [r13d * 8]
        shl     eax, cl
        or      ebx, eax
        inc     r13d
        jmp     .l
.done:  mov     eax, ebx
        pop     r13
        pop     r12
        pop     rbx
        ret

; trailing_bits(nbBits = remaining payload bits from the current position):
; trailing_one_bit then zero bits up to the payload end.  A missing one
; bit (nbBits <= 0) or a non-zero padding bit is EFORMAT.
br_trailing:
        mov     rax, [r15 + AV2D.br_end]
        sub     rax, [r15 + AV2D.br_pos]
        jle     .bad
        push    rbx
        mov     rbx, rax
        RD      1
        cmp     eax, 1
        jne     .badp
        dec     rbx
.z:     test    rbx, rbx
        jz      .ok
        RD      1
        test    eax, eax
        jnz     .badp
        dec     rbx
        jmp     .z
.ok:    pop     rbx
        ret
.badp:  pop     rbx
.bad:   mov     esi, AV2_EFORMAT
        jmp     br_fail

; byte_alignment(): zero bits up to a byte boundary.
br_byte_alignment:
.l:     test    qword [r15 + AV2D.br_pos], 7
        jz      .ret
        RD      1
        test    eax, eax
        jz      .l
        mov     esi, AV2_EFORMAT
        jmp     br_fail
.ret:   ret

; ================================================ mathematical functions

; get_relative_dist(edi = a, esi = b) -> eax (5.18.3.1)
av2_get_relative_dist:
        cmp     edi, RESTRICTED_OH
        jne     .a
        xor     eax, eax
        cmp     esi, RESTRICTED_OH
        je      .r
        mov     eax, 127
        ret
.a:     mov     eax, -127
        cmp     esi, RESTRICTED_OH
        je      .r
        mov     eax, edi
        sub     eax, esi
        cmp     eax, -127
        jge     .hi
        mov     eax, -127
.hi:    cmp     eax, 127
        jle     .r
        mov     eax, 127
.r:     ret

; Round2Signed(rax = x, ecx = n) -> rax
round2signed:
        test    ecx, ecx
        jz      .r
        test    rax, rax
        js      .neg
        mov     rdx, 1
        dec     ecx
        shl     rdx, cl
        inc     ecx
        add     rax, rdx
        sar     rax, cl
.r:     ret
.neg:   neg     rax
        mov     rdx, 1
        dec     ecx
        shl     rdx, cl
        inc     ecx
        add     rax, rdx
        sar     rax, cl
        neg     rax
        ret

; resolve_divisor(rdi = d != 0, i64) -> eax divShift, edx divFactor (7.13.3.22)
av2_resolve_divisor:
        mov     rax, rdi
        cqo
        xor     rax, rdx
        sub     rax, rdx                ; Abs(d)
        bsr     rcx, rax                ; n
        mov     r8d, 1
        shl     r8, cl
        sub     rax, r8                 ; e
        cmp     ecx, DIV_LUT_BITS
        jbe     .small
        push    rcx
        sub     ecx, DIV_LUT_BITS
        mov     r8d, 1
        dec     ecx
        shl     r8, cl
        inc     ecx
        add     rax, r8
        shr     rax, cl                 ; Round2(e, n - DIV_LUT_BITS)
        pop     rcx
        jmp     .f
.small: mov     r8d, ecx
        mov     ecx, DIV_LUT_BITS
        sub     ecx, r8d
        shl     eax, cl
        mov     ecx, r8d
.f:     movzx   edx, word [av2_div_lut + rax * 2]
        test    rdi, rdi
        jns     .p
        neg     edx
.p:     lea     eax, [ecx + DIV_LUT_PREC_BITS]
        ret

; ====================================================== tiles (5.18.7.3-7)

; uniform_spacing(edi = tileLog2, esi = mis, edx = sbSize, rcx = dst rd[])
;   -> eax = number of tiles; more than 64 tiles is EFORMAT (eax = 0).
uniform_spacing:
        push    rbx
        push    r12
        push    r13
        push    r14
        mov     r14, rcx
        movzx   r8d, byte [av2_num_4x4_blocks_wide + rdx]
        movzx   ecx, byte [av2_mi_width_log2 + rdx]
        lea     r9d, [esi + r8d - 1]
        shr     r9d, cl                 ; sbs
        mov     r10d, esi
        shr     r10d, cl                ; fullSbs
        mov     ecx, edi
        mov     r11d, r10d
        shr     r11d, cl                ; tileSb
        mov     r12d, r9d               ; extraSbs = sbs
        test    r11d, r11d
        jz      .x
        mov     eax, r11d
        shl     eax, cl
        mov     r12d, r10d
        sub     r12d, eax
.x:     mov     r13d, 1
        shl     r13d, cl                ; 1 << tileLog2
        xor     ebx, ebx                ; i
        xor     eax, eax                ; startSb
.l:     cmp     ebx, r13d
        jae     .done
        cmp     eax, r9d
        jae     .done
        cmp     ebx, MAX_TILE_COLS
        jae     .bad
        mov     [r14 + rbx * 4], eax
        add     eax, r11d
        cmp     ebx, r12d
        jae     .n
        inc     eax
.n:     inc     ebx
        jmp     .l
.done:  mov     eax, ebx
        jmp     .r
.bad:   mov     esi, AV2_EFORMAT
        call    br_fail
.r:     pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; tile_params(edi = frameWidth, esi = frameHeight, edx = uniformSbSize,
;   ecx = sbSize, r8d = isBridge); seq_level_idx / seq_tier in
;   HP.tp_level / HP.tp_tier.  Outputs HP.tp_*.  eax = status.
tile_params:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 48
        mov     [rsp + 0], edx          ; uniformSbSize
        mov     [rsp + 4], ecx          ; sbSize
        mov     [rsp + 8], r8d          ; isBridge
        add     edi, 7
        shr     edi, 3
        add     edi, edi                ; miCols
        add     esi, 7
        shr     esi, 3
        add     esi, esi                ; miRows
        mov     [rsp + 12], edi
        mov     [rsp + 16], esi
        movzx   r8d, byte [av2_num_4x4_blocks_wide + rcx]
        movzx   r9d, byte [av2_mi_width_log2 + rcx]
        mov     [r15 + HP.tp_sbShift], r9d
        mov     ecx, r9d
        lea     eax, [edi + r8d - 1]
        shr     eax, cl
        mov     ebx, eax                ; sbCols
        lea     eax, [esi + r8d - 1]
        shr     eax, cl
        mov     ebp, eax                ; sbRows
        mov     [r15 + HP.tp_sbCols], ebx
        mov     [r15 + HP.tp_sbRows], ebp
        mov     eax, [r15 + HP.tp_level]
        cmp     eax, 31
        je      .unc
        mov     edx, [r15 + HP.tp_tier]
        imul    edx, edx, 31
        add     edx, eax
        movzx   eax, byte [av2_tile_width_scaling_factor + rdx]
        movzx   r10d, byte [av2_tile_area_scaling_factor + rdx]
        test    eax, eax
        jz      .reserved
        test    r10d, r10d
        jz      .reserved
        imul    eax, eax, MAX_TILE_WIDTH
        lea     ecx, [r9d + 4]
        shr     eax, cl
        mov     r12d, eax               ; maxTileWidthSb
        mov     rax, r10
        imul    rax, rax, MAX_TILE_AREA
        lea     ecx, [r9d * 2 + 6]
        shr     rax, cl
        mov     r13, rax                ; maxTileAreaSb
        jmp     .lim
.unc:   mov     r12d, ebx
        mov     eax, ebx
        imul    eax, ebp
        mov     r13, rax
.lim:   mov     edi, r12d
        mov     esi, ebx
        call    av_tile_log2
        mov     [rsp + 20], eax         ; minLog2TileCols
        mov     esi, ebx
        cmp     esi, MAX_TILE_COLS
        jbe     .c1
        mov     esi, MAX_TILE_COLS
.c1:    mov     edi, 1
        call    av_tile_log2
        mov     [rsp + 24], eax         ; maxLog2TileCols
        mov     esi, ebp
        cmp     esi, MAX_TILE_ROWS
        jbe     .r1
        mov     esi, MAX_TILE_ROWS
.r1:    mov     edi, 1
        call    av_tile_log2
        mov     [rsp + 28], eax         ; maxLog2TileRows
        mov     edi, r13d
        mov     esi, ebx
        imul    esi, ebp
        call    av_tile_log2
        cmp     eax, [rsp + 20]
        jge     .m1
        mov     eax, [rsp + 20]
.m1:    mov     [rsp + 32], eax         ; minLog2Tiles
        mov     eax, 1
        cmp     dword [rsp + 8], 0
        jne     .uf
        RD      1
.uf:    mov     [r15 + HP.tp_uniform], eax
        test    eax, eax
        jz      .explicit
        ; ---- uniform spacing
        mov     ecx, [rsp + 0]
        movzx   eax, byte [av2_mi_width_log2 + rcx]
        mov     [r15 + HP.tp_sbShift], eax
        mov     r14d, [rsp + 20]        ; tileColsLog2
        cmp     dword [rsp + 8], 0
        jne     .cdone
.cinc:  cmp     r14d, [rsp + 24]
        jge     .cdone
        RD      1
        CHK     .fail
        test    eax, eax
        jz      .cdone
        inc     r14d
        jmp     .cinc
.cdone: mov     edi, r14d
        mov     esi, [rsp + 12]
        mov     edx, [rsp + 0]
        lea     rcx, [r15 + HP.tp_sbColStarts]
        call    uniform_spacing
        mov     [r15 + HP.tp_tileCols], eax
        mov     edi, 1
        mov     esi, eax
        call    av_tile_log2
        mov     [r15 + HP.tp_tileColsLog2], eax
        mov     r14d, [rsp + 32]
        sub     r14d, eax
        jns     .rmin
        xor     r14d, r14d
.rmin:  cmp     dword [rsp + 8], 0
        jne     .rdone
.rinc:  cmp     r14d, [rsp + 28]
        jge     .rdone
        RD      1
        CHK     .fail
        test    eax, eax
        jz      .rdone
        inc     r14d
        jmp     .rinc
.rdone: mov     edi, r14d
        mov     esi, [rsp + 16]
        mov     edx, [rsp + 0]
        lea     rcx, [r15 + HP.tp_sbRowStarts]
        call    uniform_spacing
        mov     [r15 + HP.tp_tileRows], eax
        jmp     .rlog
        ; ---- explicit tile sizes
.explicit:
        mov     dword [rsp + 36], 1     ; widestTileSb
        xor     r14d, r14d              ; startSb
        mov     dword [rsp + 40], 0     ; i
.ecol:  cmp     r14d, ebx
        jae     .ecdone
        mov     eax, [rsp + 40]
        cmp     eax, MAX_TILE_COLS
        jae     .toomany
        mov     [r15 + HP.tp_sbColStarts + rax * 4], r14d
        mov     esi, ebx
        sub     esi, r14d
        cmp     esi, r12d
        jbe     .en
        mov     esi, r12d
.en:    call    br_ns
        CHK     .fail
        inc     eax                     ; sizeSb
        cmp     eax, [rsp + 36]
        jbe     .ew
        mov     [rsp + 36], eax
.ew:    add     r14d, eax
        inc     dword [rsp + 40]
        jmp     .ecol
.ecdone:
        mov     eax, [rsp + 40]
        mov     [r15 + HP.tp_tileCols], eax
        mov     edi, 1
        mov     esi, eax
        call    av_tile_log2
        mov     [r15 + HP.tp_tileColsLog2], eax
        mov     eax, ebx
        imul    eax, ebp
        mov     ecx, [rsp + 32]
        test    ecx, ecx
        jz      .ea
        inc     ecx
        shr     eax, cl
.ea:    xor     edx, edx
        div     dword [rsp + 36]
        test    eax, eax
        jnz     .eh
        mov     eax, 1
.eh:    mov     r12d, eax               ; maxTileHeightSb
        xor     r14d, r14d
        mov     dword [rsp + 40], 0
.erow:  cmp     r14d, ebp
        jae     .erdone
        mov     eax, [rsp + 40]
        cmp     eax, MAX_TILE_ROWS
        jae     .toomany
        mov     [r15 + HP.tp_sbRowStarts + rax * 4], r14d
        mov     esi, ebp
        sub     esi, r14d
        cmp     esi, r12d
        jbe     .rn
        mov     esi, r12d
.rn:    call    br_ns
        CHK     .fail
        lea     r14d, [r14d + eax + 1]
        inc     dword [rsp + 40]
        jmp     .erow
.erdone:
        mov     eax, [rsp + 40]
        mov     [r15 + HP.tp_tileRows], eax
.rlog:  mov     edi, 1
        mov     esi, [r15 + HP.tp_tileRows]
        call    av_tile_log2
        mov     [r15 + HP.tp_tileRowsLog2], eax
        CHK     .fail
        xor     eax, eax
        jmp     .ret
.reserved:
.toomany:
        mov     esi, AV2_EFORMAT
        call    br_fail
.fail:  mov     eax, [r15 + AV2D.br_err]
.ret:   add     rsp, 48
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; get_seq_sb_size() for the record at rbx -> eax
seq_sb_size:
        mov     eax, BLOCK_256X256
        cmp     dword [rbx + SEQ.use_256x256_superblock], 0
        jne     .r
        mov     eax, BLOCK_128X128
        cmp     dword [rbx + SEQ.use_128x128_superblock], 0
        jne     .r
        mov     eax, BLOCK_64X64
.r:     ret

; ============================================== sequence header (5.4)

; seg_info(edi = numSegments, rsi = enabled u8[16][3], rdx = data i16[16][3])
seg_info:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r12d, edi
        mov     r13, rsi
        mov     r14, rdx
        xor     ebx, ebx                ; i * SEG_LVL_MAX + j
        imul    r12d, r12d, SEG_LVL_MAX
.l:     cmp     ebx, r12d
        jae     .done
        RD      1
        mov     [r13 + rbx], al
        xor     ebp, ebp                ; clippedValue
        test    eax, eax
        jz      .st
        mov     eax, ebx
        xor     edx, edx
        mov     ecx, SEG_LVL_MAX
        div     ecx                     ; edx = j
        movzx   esi, byte [seg_feature_bits + rdx]
        mov     ebp, [seg_feature_max + rdx * 4]   ; limit
        cmp     byte [seg_feature_signed + rdx], 0
        je      .u
        inc     esi
        call    br_su
        mov     ecx, ebp
        neg     ecx
        cmp     eax, ecx
        jge     .s1
        mov     eax, ecx
.s1:    cmp     eax, ebp
        jle     .s2
        mov     eax, ebp
.s2:    mov     ebp, eax
        jmp     .st
.u:     call    br_f
        cmp     eax, ebp
        jbe     .u1
        mov     eax, ebp
.u1:    mov     ebp, eax
.st:    mov     [r14 + rbx * 2], bp
        inc     ebx
        jmp     .l
.done:  pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; sequence_header_obu() into seq_store[seq_header_id] -> eax status.
; The stored record is marked valid only after a complete parse.
parse_sequence_header:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 16
        call    br_uvlc
        CHK     .fail
        cmp     eax, MAX_SEQ_NUM
        jae     .format
        mov     r12d, eax
        mov     ecx, r12d
        mov     eax, 1
        shl     eax, cl
        not     eax
        and     [r15 + AV2D.seq_valid], eax
        imul    ebx, r12d, SEQ_SIZE
        lea     rbx, [r15 + AV2D.seq_store + rbx]
        mov     rdi, rbx
        xor     eax, eax
        mov     ecx, SEQ_SIZE / 8
        rep     stosq
        mov     [rbx + SEQ.seq_header_id], r12d
        RDS     seq_profile_idc, 5
        RDS     single_picture_header_flag, 1
        RDS     seq_level_idx, 5
        xor     eax, eax
        cmp     dword [rbx + SEQ.seq_level_idx], 3
        jbe     .tier
        cmp     dword [rbx + SEQ.single_picture_header_flag], 0
        jne     .tier
        RD      1
.tier:  mov     [rbx + SEQ.seq_tier], eax
        call    br_uvlc
        mov     [rbx + SEQ.chroma_format_idc], eax
        call    br_uvlc
        mov     [rbx + SEQ.bit_depth_idc], eax
        CHK     .fail
        ; set_chroma_format_and_bit_depth()
        mov     eax, [rbx + SEQ.chroma_format_idc]
        cmp     eax, 3
        ja      .format
        cmp     dword [rbx + SEQ.bit_depth_idc], 1
        ja      .format
        mov     ecx, 1
        mov     edx, 1
        cmp     eax, CHROMA_FORMAT_444
        jne     .c422
        xor     ecx, ecx
        xor     edx, edx
.c422:  cmp     eax, CHROMA_FORMAT_422
        jne     .cset
        xor     edx, edx
.cset:  mov     [rbx + SEQ.SubsamplingX], ecx
        mov     [rbx + SEQ.SubsamplingY], edx
        xor     ecx, ecx
        cmp     eax, CHROMA_FORMAT_400
        sete    cl
        mov     [rbx + SEQ.Monochrome], ecx
        mov     edx, 3
        sub     edx, ecx
        sub     edx, ecx
        mov     [rbx + SEQ.NumPlanes], edx
        mov     eax, 10
        mov     ecx, MAXQ_10_BITS
        cmp     dword [rbx + SEQ.bit_depth_idc], 0
        je      .bd
        mov     eax, 8
        mov     ecx, MAXQ_8_BITS
.bd:    mov     [rbx + SEQ.BitDepth], eax
        mov     [rbx + SEQ.MaxQ], ecx
        cmp     dword [rbx + SEQ.single_picture_header_flag], 0
        je      .multi
        mov     dword [rbx + SEQ.still_picture], 1
        mov     dword [rbx + SEQ.SeqMaxMlayerCnt], 1
        mov     dword [rbx + SEQ.monotonic_output_order_flag], 1
        jmp     .dims
.multi: RDS     seq_lcr_id, 3
        RDS     still_picture, 1
        RDS     max_tlayer_id, 2
        RDS     max_mlayer_id, 3
        mov     dword [rbx + SEQ.SeqMaxMlayerCnt], 1
        mov     edi, [rbx + SEQ.max_mlayer_id]
        test    edi, edi
        jz      .mono
        inc     edi
        call    av_ceil_log2
        RD      eax
        inc     eax
        mov     [rbx + SEQ.SeqMaxMlayerCnt], eax
.mono:  RDS     monotonic_output_order_flag, 1
.dims:  RDS     frame_width_bits_minus_1, 4
        RDS     frame_height_bits_minus_1, 4
        mov     esi, [rbx + SEQ.frame_width_bits_minus_1]
        inc     esi
        call    br_f
        mov     [rbx + SEQ.max_frame_width_minus_1], eax
        mov     esi, [rbx + SEQ.frame_height_bits_minus_1]
        inc     esi
        call    br_f
        mov     [rbx + SEQ.max_frame_height_minus_1], eax
        RD      1
        test    eax, eax
        jz      .nocrop
        call    br_uvlc
        mov     [rbx + SEQ.seq_cropping_win_left_offset], eax
        call    br_uvlc
        mov     [rbx + SEQ.seq_cropping_win_right_offset], eax
        call    br_uvlc
        mov     [rbx + SEQ.seq_cropping_win_top_offset], eax
        call    br_uvlc
        mov     [rbx + SEQ.seq_cropping_win_bottom_offset], eax
        CHK     .fail
        mov     eax, [rbx + SEQ.max_frame_width_minus_1]
        cmp     [rbx + SEQ.seq_cropping_win_left_offset], eax
        ja      .format
        cmp     [rbx + SEQ.seq_cropping_win_right_offset], eax
        ja      .format
        mov     eax, [rbx + SEQ.max_frame_height_minus_1]
        cmp     [rbx + SEQ.seq_cropping_win_top_offset], eax
        ja      .format
        cmp     [rbx + SEQ.seq_cropping_win_bottom_offset], eax
        ja      .format
.nocrop:
        cmp     dword [rbx + SEQ.single_picture_header_flag], 0
        jne     .deps
        RDS     seq_initial_display_delay_present_flag, 1
        test    eax, eax
        jz      .dm
        RDS     seq_initial_display_delay_minus_1, 4
.dm:    RDS     decoder_model_info_present_flag, 1
        test    eax, eax
        jz      .deps
        RDS     num_units_in_decoding_tick, 32
        RDS     seq_decoder_model_info_present_flag, 1
        test    eax, eax
        jz      .deps
        call    br_uvlc
        mov     [rbx + SEQ.decoder_buffer_delay], eax
        call    br_uvlc
        mov     [rbx + SEQ.encoder_buffer_delay], eax
        RDS     low_delay_mode_flag, 1
        ; ---- layer dependency maps
.deps:  xor     r12d, r12d              ; mLayer
.tm:    xor     r13d, r13d              ; currTLayer
.tc:    xor     r14d, r14d              ; refTLayer
.tr:    xor     eax, eax
        cmp     r14d, r13d
        ja      .tw
        cmp     r13d, [rbx + SEQ.max_tlayer_id]
        ja      .tw
        cmp     r12d, [rbx + SEQ.max_mlayer_id]
        ja      .tw
        inc     eax
.tw:    lea     ecx, [r12d * 4 + r13d]
        lea     ecx, [ecx * 4 + r14d]
        mov     [rbx + SEQ.TLayerDependencyMap + rcx], al
        inc     r14d
        cmp     r14d, MAX_NUM_TLAYERS
        jb      .tr
        inc     r13d
        cmp     r13d, MAX_NUM_TLAYERS
        jb      .tc
        inc     r12d
        cmp     r12d, MAX_NUM_MLAYERS
        jb      .tm
        xor     r12d, r12d              ; currLayer
.mc:    xor     r13d, r13d              ; refLayer
.mr:    xor     eax, eax
        cmp     r13d, r12d
        ja      .mw
        cmp     r12d, [rbx + SEQ.max_mlayer_id]
        ja      .mw
        inc     eax
.mw:    lea     ecx, [r12d * 8 + r13d]
        mov     [rbx + SEQ.MLayerDependencyMap + rcx], al
        inc     r13d
        cmp     r13d, MAX_NUM_MLAYERS
        jb      .mr
        inc     r12d
        cmp     r12d, MAX_NUM_MLAYERS
        jb      .mc
        cmp     dword [rbx + SEQ.max_mlayer_id], 0
        je      .tdep
        RD      1                       ; mlayer_dependency_present_flag
        test    eax, eax
        jz      .tdep
        mov     r12d, 1
.mdc:   cmp     r12d, [rbx + SEQ.max_mlayer_id]
        ja      .tdep
        mov     r13d, r12d
.mdr:   RD      1
        lea     ecx, [r12d * 8 + r13d]
        mov     [rbx + SEQ.MLayerDependencyMap + rcx], al
        dec     r13d
        jns     .mdr
        inc     r12d
        jmp     .mdc
.tdep:  cmp     dword [rbx + SEQ.max_tlayer_id], 0
        je      .presence
        RD      1                       ; tlayer_dependency_present_flag
        test    eax, eax
        jz      .presence
        xor     ebp, ebp                ; multi_tlayer_dependency_map_present_flag
        cmp     dword [rbx + SEQ.max_mlayer_id], 0
        je      .tdm
        RD      1
        mov     ebp, eax
.tdm:   xor     r12d, r12d
.tdl:   cmp     r12d, [rbx + SEQ.max_mlayer_id]
        ja      .presence
        mov     r13d, 1
.tdc:   cmp     r13d, [rbx + SEQ.max_tlayer_id]
        ja      .tdn
        mov     r14d, r13d
.tdr:   test    ebp, ebp
        jnz     .tdread
        test    r12d, r12d
        jz      .tdread
        lea     ecx, [r13d * 4 + r14d]
        movzx   eax, byte [rbx + SEQ.TLayerDependencyMap + rcx]
        jmp     .tdst
.tdread:
        RD      1
.tdst:  lea     ecx, [r12d * 4 + r13d]
        lea     ecx, [ecx * 4 + r14d]
        mov     [rbx + SEQ.TLayerDependencyMap + rcx], al
        dec     r14d
        jns     .tdr
        inc     r13d
        jmp     .tdc
.tdn:   inc     r12d
        jmp     .tdl
        ; MLayerPresenceMap
.presence:
        xor     r12d, r12d              ; mlayerId
.pm:    xor     r13d, r13d              ; refMlayer
.pr:    lea     ecx, [r12d * 8 + r13d]
        mov     byte [rbx + SEQ.MLayerPresenceMap + rcx], 0
        cmp     r12d, r13d
        je      .pset
        cmp     byte [rbx + SEQ.MLayerDependencyMap + rcx], 0
        je      .pnext
.pset:  mov     byte [rbx + SEQ.MLayerPresenceMap + rcx], 1
        xor     r14d, r14d              ; depMLayerId
.pd:    cmp     r14d, r13d
        jae     .pnext
        lea     edx, [r13d * 8 + r14d]
        mov     al, [rbx + SEQ.MLayerPresenceMap + rdx]
        lea     edx, [r12d * 8 + r14d]
        or      [rbx + SEQ.MLayerPresenceMap + rdx], al
        inc     r14d
        jmp     .pd
.pnext: inc     r13d
        cmp     r13d, MAX_NUM_MLAYERS
        jb      .pr
        inc     r12d
        cmp     r12d, MAX_NUM_MLAYERS
        jb      .pm
        CHK     .fail
        ; ---- sequence_partition_config()
        RDS     use_256x256_superblock, 1
        test    eax, eax
        jnz     .p1
        RDS     use_128x128_superblock, 1
.p1:    cmp     dword [rbx + SEQ.Monochrome], 0
        jne     .p2
        RDS     enable_sdp, 1
.p2:    cmp     dword [rbx + SEQ.enable_sdp], 0
        je      .p3
        cmp     dword [rbx + SEQ.single_picture_header_flag], 0
        jne     .p3
        RDS     enable_extended_sdp, 1
.p3:    RDS     enable_ext_partitions, 1
        test    eax, eax
        jz      .p4
        RDS     enable_uneven_4way_partitions, 1
.p4:    RDS     reduce_pb_aspect_ratio, 1
        mov     eax, 8
        cmp     dword [rbx + SEQ.reduce_pb_aspect_ratio], 0
        je      .p5
        RD      1
        lea     ecx, [eax + 1]
        mov     eax, 1
        shl     eax, cl
.p5:    mov     [rbx + SEQ.MaxPbAspectRatio], eax
        ; ---- sequence_segment_config()
        RDS     enable_ext_seg, 1
        mov     ecx, 8
        test    eax, eax
        jz      .s1
        mov     ecx, 16
.s1:    mov     [rbx + SEQ.MaxSegments], ecx
        RDS     seq_seg_info_present_flag, 1
        test    eax, eax
        jz      .intra
        RDS     seq_allow_seg_info_change, 1
        mov     edi, [rbx + SEQ.MaxSegments]
        lea     rsi, [rbx + SEQ.SeqFeatureEnabled]
        lea     rdx, [rbx + SEQ.SeqFeatureData]
        call    seg_info
        ; ---- sequence_intra_config()
.intra: RDS     enable_dip, 1
        RDS     enable_intra_edge_filter, 1
        RDS     enable_mrls, 1
        RDS     enable_cfl_intra, 1
        cmp     dword [rbx + SEQ.Monochrome], 0
        jne     .i1
        RDS     cfl_ds_filter_index, 2
.i1:    RDS     enable_mhccp, 1
        RDS     enable_ibp, 1
        ; ---- sequence_inter_config()
        cmp     dword [rbx + SEQ.single_picture_header_flag], 0
        je      .inter
        mov     dword [rbx + SEQ.enable_opfl_refine], REFINE_NONE
        RDS     enable_refmvbank, 1
        call    read_drl_reorder
        mov     esi, MAX_REF_BV_STACK_SIZE - 1
        call    br_ns
        mov     [rbx + SEQ.seq_max_bvp_drl_bits_minus_1], eax
        RDS     allow_frame_max_bvp_drl_bits, 1
        RDS     enable_bawp, 1
        mov     dword [rbx + SEQ.NumRefFrames], 2
        mov     dword [rbx + SEQ.ActiveNumRefFrames], 2
        jmp     .scc
.inter: xor     ebp, ebp                ; motionModeEnabled
        mov     r12d, INTERINTRA
.mm:    RD      1
        mov     [rbx + SEQ.seq_enabled_motion_modes + r12 * 4], eax
        or      ebp, eax
        inc     r12d
        cmp     r12d, MOTION_MODES
        jb      .mm
        test    ebp, ebp
        jz      .mm1
        RDS     seq_frame_motion_modes_present_flag, 1
.mm1:   cmp     dword [rbx + SEQ.seq_enabled_motion_modes + DELTAWARP * 4], 0
        je      .mm2
        RDS     enable_six_param_warp_delta, 1
.mm2:   RDS     enable_masked_compound, 1
        RDS     enable_ref_frame_mvs, 1
        test    eax, eax
        jz      .oh
        RDS     reduced_ref_frame_mvs_mode, 1
.oh:    RD      4
        inc     eax
        mov     [rbx + SEQ.OrderHintBits], eax
        RDS     enable_refmvbank, 1
        call    read_drl_reorder
        RDS     explicit_ref_frame_map, 1
        RD      1                       ; explicit_num_ref_frames
        mov     ecx, 8
        test    eax, eax
        jz      .nrf
        RD      4
        lea     ecx, [eax + 1]
.nrf:   mov     [rbx + SEQ.NumRefFrames], ecx
        cmp     ecx, REFS_PER_FRAME
        jbe     .anr
        mov     ecx, REFS_PER_FRAME
.anr:   mov     [rbx + SEQ.ActiveNumRefFrames], ecx
        RDS     long_term_frame_id_bits, 3
        mov     esi, MAX_REF_MV_STACK_SIZE - 1
        call    br_ns
        mov     [rbx + SEQ.seq_max_drl_bits_minus_1], eax
        RDS     allow_frame_max_drl_bits, 1
        mov     esi, MAX_REF_BV_STACK_SIZE - 1
        call    br_ns
        mov     [rbx + SEQ.seq_max_bvp_drl_bits_minus_1], eax
        RDS     allow_frame_max_bvp_drl_bits, 1
        RDS     num_same_ref_compound, 2
        RDS     enable_tip, 1
        test    eax, eax
        jz      .notip
        RD      1                       ; disable_tip_output
        xor     eax, 1
        mov     [rbx + SEQ.EnableTipOutput], eax
        RDS     enable_tip_hole_fill, 1
.notip: RDS     enable_mv_traj, 1
        RDS     enable_bawp, 1
        RDS     enable_cwp, 1
        RDS     enable_imp_msk_bld, 1
        RDS     enable_df_sub_pu, 1
        cmp     dword [rbx + SEQ.EnableTipOutput], 0
        je      .eq
        test    eax, eax
        jz      .eq
        RDS     enable_tip_explicit_qp, 1
.eq:    RDS     enable_opfl_refine, 2
        RDS     enable_refinemv, 1
        cmp     dword [rbx + SEQ.enable_tip], 0
        je      .bru
        mov     eax, [rbx + SEQ.enable_opfl_refine]
        or      eax, [rbx + SEQ.enable_refinemv]
        jz      .bru
        RDS     enable_tip_refinemv, 1
.bru:   RDS     enable_bru, 1
        RDS     enable_adaptive_mvd, 1
        RDS     enable_mvd_sign_derive, 1
        RDS     enable_flex_mvres, 1
        cmp     dword [rbx + SEQ.single_picture_header_flag], 0
        jne     .gm
        RDS     enable_global_motion, 1
.gm:    RDS     enable_short_refresh_frame_flags, 1
        ; ---- sequence_scc_config()
.scc:   mov     dword [rbx + SEQ.seq_force_screen_content_tools], SELECT_SCREEN_CONTENT_TOOLS
        mov     dword [rbx + SEQ.seq_force_integer_mv], SELECT_INTEGER_MV
        cmp     dword [rbx + SEQ.single_picture_header_flag], 0
        jne     .tq
        RD      1                       ; seq_choose_screen_content_tools
        test    eax, eax
        jnz     .sc1
        RDS     seq_force_screen_content_tools, 1
.sc1:   cmp     dword [rbx + SEQ.seq_force_screen_content_tools], 0
        je      .tq
        RD      1                       ; seq_choose_integer_mv
        test    eax, eax
        jnz     .tq
        RDS     seq_force_integer_mv, 1
        ; ---- sequence_transform_quant_entropy_config()
.tq:    RDS     enable_fsc, 1
        mov     dword [rbx + SEQ.enable_idtx_intra], 1
        test    eax, eax
        jnz     .tq1
        RDS     enable_idtx_intra, 1
.tq1:   RDS     enable_intra_ist, 1
        RDS     enable_inter_ist, 1
        cmp     dword [rbx + SEQ.Monochrome], 0
        jne     .tq2
        RDS     enable_chroma_dctonly, 1
.tq2:   cmp     dword [rbx + SEQ.single_picture_header_flag], 0
        jne     .tq3
        RDS     enable_inter_ddt, 1
.tq3:   RDS     reduced_tx_part_set, 1
        cmp     dword [rbx + SEQ.Monochrome], 0
        jne     .tq4
        RDS     enable_cctx, 1
.tq4:   RDS     enable_tcq, 1
        test    eax, eax
        jz      .tq5
        cmp     dword [rbx + SEQ.single_picture_header_flag], 0
        jne     .tq5
        RDS     choose_tcq_per_frame, 1
.tq5:   cmp     dword [rbx + SEQ.enable_tcq], 0
        je      .ph
        cmp     dword [rbx + SEQ.choose_tcq_per_frame], 0
        je      .ph0
.ph:    RDS     enable_parity_hiding, 1
.ph0:   cmp     dword [rbx + SEQ.single_picture_header_flag], 0
        je      .avg
        mov     dword [rbx + SEQ.enable_avg_cdf], 1
        mov     dword [rbx + SEQ.avg_cdf_type], 1
        jmp     .suv
.avg:   RDS     enable_avg_cdf, 1
        test    eax, eax
        jz      .suv
        RDS     avg_cdf_type, 1
.suv:   cmp     dword [rbx + SEQ.Monochrome], 0
        jne     .eqac
        RDS     separate_uv_delta_q, 1
.eqac:  RDS     equal_ac_dc_q, 1
        test    eax, eax
        jnz     .uvq
        RD      5
        add     eax, DELTA_DCQUANT_MIN
        mov     [rbx + SEQ.BaseYDcDeltaQ], eax
        RDS     y_dc_delta_q_enabled, 1
.uvq:   cmp     dword [rbx + SEQ.Monochrome], 0
        jne     .filt
        cmp     dword [rbx + SEQ.equal_ac_dc_q], 0
        jne     .uvac
        RD      5
        add     eax, DELTA_DCQUANT_MIN
        mov     [rbx + SEQ.BaseUVDcDeltaQ], eax
        RDS     uv_dc_delta_q_enabled, 1
.uvac:  RD      5
        add     eax, DELTA_DCQUANT_MIN
        mov     [rbx + SEQ.BaseUVAcDeltaQ], eax
        RDS     uv_ac_delta_q_enabled, 1
        cmp     dword [rbx + SEQ.equal_ac_dc_q], 0
        je      .filt
        mov     eax, [rbx + SEQ.BaseUVAcDeltaQ]
        mov     [rbx + SEQ.BaseUVDcDeltaQ], eax
        ; ---- sequence_filter_config()
.filt:  RDS     disable_loopfilters_across_tiles, 1
        RDS     enable_cdef, 1
        RDS     enable_gdf, 1
        test    eax, eax
        jz      .f1
        call    seq_sb_size
        cmp     eax, BLOCK_64X64
        jne     .f1
        RDS     gdf_unit_matches_sb_size, 1
.f1:    RDS     enable_restoration, 1
        test    eax, eax
        jz      .f2
        RDM     rbx + SEQ.lr_tools_disable + (0 * 4 + RESTORE_PC_WIENER) * 4, 1
        RDM     rbx + SEQ.lr_tools_disable + (0 * 4 + RESTORE_WIENER_NONSEP) * 4, 1
        mov     dword [rbx + SEQ.lr_tools_disable + (1 * 4 + RESTORE_PC_WIENER) * 4], 1
        RD      1                       ; lr_tools_uv_present
        test    eax, eax
        jz      .f1b
        RDM     rbx + SEQ.lr_tools_disable + (1 * 4 + RESTORE_WIENER_NONSEP) * 4, 1
        jmp     .f2
.f1b:   mov     eax, [rbx + SEQ.lr_tools_disable + (0 * 4 + RESTORE_WIENER_NONSEP) * 4]
        mov     [rbx + SEQ.lr_tools_disable + (1 * 4 + RESTORE_WIENER_NONSEP) * 4], eax
.f2:    RDS     enable_ccso, 1
        test    eax, eax
        jz      .f3
        RDS     ccso_unit_matches_sb_size, 1
.f3:    mov     dword [rbx + SEQ.CdefOnSkipTxfm], CDEF_ON_SKIP_TXFM_ADAPTIVE
        cmp     dword [rbx + SEQ.single_picture_header_flag], 0
        jne     .f4
        RD      1                       ; cdef_on_skip_txfm_always_on
        mov     ecx, CDEF_ON_SKIP_TXFM_ALWAYS_ON
        test    eax, eax
        jnz     .f3s
        RD      1                       ; cdef_on_skip_txfm_disabled
        mov     ecx, CDEF_ON_SKIP_TXFM_ADAPTIVE
        test    eax, eax
        jz      .f3s
        mov     ecx, CDEF_ON_SKIP_TXFM_DISABLED
.f3s:   mov     [rbx + SEQ.CdefOnSkipTxfm], ecx
.f4:    RDS     df_par_bits_minus_2, 2
        ; ---- sequence_tile_config()
        RDS     seq_tile_info_present_flag, 1
        test    eax, eax
        jz      .fg
        RDS     allow_tile_info_change, 1
        CHK     .fail
        mov     eax, [rbx + SEQ.seq_level_idx]
        mov     [r15 + HP.tp_level], eax
        mov     eax, [rbx + SEQ.seq_tier]
        mov     [r15 + HP.tp_tier], eax
        call    seq_sb_size
        mov     edx, eax
        mov     ecx, eax
        mov     edi, [rbx + SEQ.max_frame_width_minus_1]
        inc     edi
        mov     esi, [rbx + SEQ.max_frame_height_minus_1]
        inc     esi
        xor     r8d, r8d
        call    tile_params
        test    eax, eax
        jnz     .ret
        mov     eax, [r15 + HP.tp_sbRows]
        mov     [rbx + SEQ.SeqSbRows], eax
        mov     eax, [r15 + HP.tp_tileRows]
        mov     [rbx + SEQ.SeqTileRows], eax
        mov     eax, [r15 + HP.tp_tileRowsLog2]
        mov     [rbx + SEQ.SeqTileRowsLog2], eax
        mov     eax, [r15 + HP.tp_sbCols]
        mov     [rbx + SEQ.SeqSbCols], eax
        mov     eax, [r15 + HP.tp_tileCols]
        mov     [rbx + SEQ.SeqTileCols], eax
        mov     eax, [r15 + HP.tp_tileColsLog2]
        mov     [rbx + SEQ.SeqTileColsLog2], eax
        mov     eax, [r15 + HP.tp_uniform]
        mov     [rbx + SEQ.SeqUniformTileSpacingFlag], eax
        xor     ecx, ecx
.st:    mov     eax, [r15 + HP.tp_sbRowStarts + rcx * 4]
        mov     [rbx + SEQ.SeqSbRowStarts + rcx * 2], ax
        mov     eax, [r15 + HP.tp_sbColStarts + rcx * 4]
        mov     [rbx + SEQ.SeqSbColStarts + rcx * 2], ax
        inc     ecx
        cmp     ecx, MAX_TILE_COLS
        jb      .st
.fg:    RDS     film_grain_params_present, 1
        CHK     .fail
        ; extensible OBU tail: obu_extension_flag then trailing bits or
        ; extension data (ignored, 6.2.1)
        call    obu_extensible_tail
        CHK     .fail
        mov     ecx, [rbx + SEQ.seq_header_id]
        mov     eax, 1
        shl     eax, cl
        or      [r15 + AV2D.seq_valid], eax
        xor     eax, eax
        jmp     .ret
.format:
        mov     esi, AV2_EFORMAT
        call    br_fail
.fail:  mov     eax, [r15 + AV2D.br_err]
.ret:   add     rsp, 16
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; disable_drl_reorder / constrain_drl_reorder -> [rbx + SEQ.DrlReorder]
read_drl_reorder:
        RD      1
        mov     ecx, DRL_REORDER_DISABLED
        test    eax, eax
        jnz     .s
        RD      1
        mov     ecx, DRL_REORDER_ALWAYS
        test    eax, eax
        jz      .s
        mov     ecx, DRL_REORDER_CONSTRAINT
.s:     mov     [rbx + SEQ.DrlReorder], ecx
        ret

; Extensible OBU tail (5.2.1): obu_extension_flag f(1); extension data up
; to the last one bit is skipped (its content shall be ignored), otherwise
; trailing_bits.
obu_extensible_tail:
        mov     rax, [r15 + AV2D.br_end]
        cmp     rax, [r15 + AV2D.br_pos]
        jbe     .bad
        RD      1
        test    eax, eax
        jz      br_trailing
        ; obu_extension_data( remainingPayloadBits - 1 ) ends with trailing
        ; bits "in the usual manner": the payload must hold a one bit.
        mov     rax, [r15 + AV2D.br_end]
        mov     [r15 + AV2D.br_pos], rax
        ret
.bad:   mov     esi, AV2_EFORMAT
        jmp     br_fail

; ================================================ other parsed OBUs

; multi_frame_header_obu() (5.7) -> eax status
parse_mfh:
        push    rbx
        push    r12
        call    br_uvlc                 ; mfh_seq_header_id
        mov     r12d, eax
        call    br_uvlc                 ; mfh_id_minus_1
        CHK     .fail
        cmp     r12d, MAX_SEQ_NUM
        jae     .format
        inc     eax
        cmp     eax, MAX_MFH_NUM
        jae     .format
        imul    ebx, eax, MFH_SIZE
        lea     rbx, [r15 + AV2D.mfh + rbx]
        mov     dword [rbx + MFH.valid], 0
        mov     [rbx + MFH.MfhSeqHeaderId], r12d
        mov     eax, [r15 + AV2D.obu_tlayer_id]
        mov     [rbx + MFH.MfhTLayerId], eax
        mov     eax, [r15 + AV2D.obu_mlayer_id]
        mov     [rbx + MFH.MfhMLayerId], eax
        RDM     rbx + MFH.mfh_frame_size_present_flag, 1
        test    eax, eax
        jz      .df
        RD      4
        lea     r12d, [eax + 1]
        RD      4
        push    rax
        RD      r12d
        mov     [rbx + MFH.mfh_frame_width_minus_1], eax
        pop     rsi
        inc     esi
        call    br_f
        mov     [rbx + MFH.mfh_frame_height_minus_1], eax
.df:    RDM     rbx + MFH.mfh_deblocking_filter_update, 1
        test    eax, eax
        jz      .seg
        xor     r12d, r12d
.dfl:   RD      1
        mov     [rbx + MFH.mfh_apply_deblocking_filter + r12 * 4], eax
        inc     r12d
        cmp     r12d, 4
        jb      .dfl
.seg:   RDM     rbx + MFH.mfh_seg_info_present_flag, 1
        test    eax, eax
        jz      .tail
        RDM     rbx + MFH.mfh_ext_seg_flag, 1
        RDM     rbx + MFH.mfh_allow_seg_info_change, 1
        lea     rdi, [rbx + MFH.MfhFeatureEnabled]
        xor     eax, eax
        mov     ecx, MAX_SEGMENTS * SEG_LVL_MAX * 3
        rep     stosb
        mov     edi, 8
        cmp     dword [rbx + MFH.mfh_ext_seg_flag], 0
        je      .s8
        mov     edi, 16
.s8:    lea     rsi, [rbx + MFH.MfhFeatureEnabled]
        lea     rdx, [rbx + MFH.MfhFeatureData]
        call    seg_info
.tail:  call    obu_extensible_tail
        CHK     .fail
        mov     dword [rbx + MFH.valid], 1
        xor     eax, eax
        pop     r12
        pop     rbx
        ret
.format:
        mov     esi, AV2_EFORMAT
        call    br_fail
.fail:  mov     eax, [r15 + AV2D.br_err]
        pop     r12
        pop     rbx
        ret

; multistream_decoder_operation_obu() (5.6) -> eax status
parse_msdo:
        push    rbx
        push    r12
        RDF     num_streams_minus_2, 3
        cmp     eax, 2
        ja      .format
        RD      5                       ; multistream_profile_idc
        RD      5                       ; multistream_level_idx
        RD      1                       ; multistream_tier
        RD      1                       ; multistream_even_allocation_flag
        test    eax, eax
        jnz     .sub
        RD      3                       ; multistream_large_picture_idc
.sub:   mov     r12d, [r15 + AV2D.num_streams_minus_2]
        add     r12d, 2
        xor     ebx, ebx
.l:     RD      5
        mov     [r15 + AV2D.sub_xlayer_id + rbx * 4], eax
        RD      5
        RD      5
        RD      1
        inc     ebx
        cmp     ebx, r12d
        jb      .l
        RDF     multistream_doh_constraint_flag, 1
        call    br_trailing
        mov     eax, [r15 + AV2D.br_err]
        pop     r12
        pop     rbx
        ret
.format:
        mov     esi, AV2_EFORMAT
        call    br_fail
        mov     eax, [r15 + AV2D.br_err]
        pop     r12
        pop     rbx
        ret

; get_scan(edi = txSz, TX_CLASS_2D) into HP.scan for sizes up to 8x8
; (zig-zag of 5.20.7.30).
scan_2d:
        movzx   r8d, byte [av2_tx_width + rdi]      ; w
        movzx   r9d, byte [av2_tx_height + rdi]     ; h
        mov     r10d, r8d
        imul    r10d, r9d
        xor     ecx, ecx                ; x
        xor     edx, edx                ; y
        xor     eax, eax                ; c
.l:     mov     esi, edx
        imul    esi, r8d
        add     esi, ecx
        mov     [r15 + HP.scan + rax * 2], si
        inc     ecx
        dec     edx
        js      .wrap
        cmp     ecx, r8d
        jl      .n
.wrap:  inc     ecx                     ; x += 1
        mov     esi, r9d
        dec     esi
        sub     esi, edx                ; h - 1 - y
        cmp     esi, ecx
        jle     .m
        mov     esi, ecx                ; s = Min(x, h - 1 - y)
.m:     sub     ecx, esi
        add     edx, esi
.n:     inc     eax
        cmp     eax, r10d
        jb      .l
        ret

; UserQm address: rax = &UserQm[level=edi][t=esi][plane=edx][0][0]
userqm_addr:
        lea     eax, [edi + edi * 2]
        add     eax, esi
        lea     eax, [eax + eax * 2]
        add     eax, edx
        shl     eax, 6
        lea     rax, [r15 + AV2D.UserQm + rax]
        ret

; user_defined_qm(edi = level, esi = t, edx = plane) (5.4.11)
user_defined_qm:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 32
        mov     [rsp + 0], edi
        mov     [rsp + 4], esi
        mov     [rsp + 8], edx
        call    userqm_addr
        mov     rbx, rax                ; dst
        mov     ecx, [rsp + 4]
        movzx   r12d, byte [fundamental_tx_size + rcx]   ; txSz
        movzx   r13d, byte [av2_tx_width + r12]          ; w
        movzx   r14d, byte [av2_tx_height + r12]         ; h
        cmp     dword [rsp + 8], 0
        je      .sym
        RD      1                       ; qm_copy_from_previous_plane
        test    eax, eax
        jz      .sym
        lea     rsi, [rbx - 64]
        mov     rdi, rbx
        mov     ecx, 64
        rep     movsb
        jmp     .done
.sym:   mov     dword [rsp + 12], 0     ; qm_8x8_is_symmetric
        cmp     dword [rsp + 4], 0
        jne     .tr
        RD      1
        mov     [rsp + 12], eax
        jmp     .coefs
.tr:    cmp     dword [rsp + 4], 2
        jne     .coefs
        RD      1                       ; qm_4x8_is_transpose_of_8x4
        test    eax, eax
        jz      .coefs
        ; UserQm[l][2][p][i][j] = UserQm[l][1][p][j][i], 4x8 (w 4, h 8)
        lea     rsi, [rbx - 3 * 64]     ; t = 1, same plane
        xor     ecx, ecx                ; i
.ti:    xor     edx, edx                ; j
.tj:    lea     eax, [edx * 8 + ecx]
        movzx   eax, byte [rsi + rax]
        lea     r8d, [ecx * 4 + edx]
        mov     [rbx + r8], al
        inc     edx
        cmp     edx, 4
        jb      .tj
        inc     ecx
        cmp     ecx, 8
        jb      .ti
        jmp     .done
.coefs: mov     edi, r12d
        call    scan_2d
        mov     ebp, 32                 ; quant
        mov     dword [rsp + 16], 0     ; coefRepeat
        mov     dword [rsp + 20], 0     ; c
        mov     r12d, r13d
        imul    r12d, r14d
.c:     mov     eax, [rsp + 20]
        cmp     eax, r12d
        jae     .done
        movzx   eax, word [r15 + HP.scan + rax * 2]      ; pos
        bsf     ecx, r13d               ; bwl (Adjusted_Tx_Size = txSz here)
        mov     edx, eax
        shr     edx, cl                 ; row
        mov     r8d, edx
        shl     r8d, cl
        sub     eax, r8d                ; col
        mov     r9d, edx
        imul    r9d, r13d
        add     r9d, eax                ; [row][col]
        cmp     dword [rsp + 4], 0
        jne     .nsym
        cmp     dword [rsp + 12], 0
        je      .nsym
        cmp     eax, edx
        jbe     .nsym
        mov     r10d, eax
        imul    r10d, r13d
        add     r10d, edx               ; [col][row]
        movzx   ebp, byte [rbx + r10]
        mov     [rbx + r9], bpl
        jmp     .nx
.nsym:  cmp     dword [rsp + 16], 0
        je      .rd
        mov     [rbx + r9], bpl
        jmp     .nx
.rd:    mov     [rsp + 24], r9d
        call    br_svlc
        add     eax, ebp
        and     eax, 255
        jnz     .q2
        mov     dword [rsp + 16], 1
        jmp     .st
.q2:    mov     ebp, eax
.st:    mov     r9d, [rsp + 24]
        mov     [rbx + r9], bpl
.nx:    inc     dword [rsp + 20]
        jmp     .c
.done:  add     rsp, 32
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; quantizer_matrix_obu() (5.13) -> eax status
parse_qm_obu:
        push    rbx
        push    r12
        push    r13
        push    r14
        RD      15
        mov     ebx, eax                ; qm_bit_map
        RD      1
        mov     r12d, 1
        test    eax, eax
        jz      .np
        mov     r12d, 3                 ; numPlanes
.np:    test    ebx, ebx
        jnz     .levels
        xor     ecx, ecx
.all:   mov     byte [r15 + AV2D.QmProtected + rcx], 1
        mov     [r15 + AV2D.QmNumPlanes + rcx], r12b
        mov     byte [r15 + AV2D.QmDataPresent + rcx], 0
        mov     byte [r15 + AV2D.QmMLayerId + rcx], -1
        mov     byte [r15 + AV2D.QmTLayerId + rcx], -1
        inc     ecx
        cmp     ecx, NUM_CUSTOM_QMS
        jb      .all
        jmp     .tail
.levels:
        xor     r13d, r13d              ; level
.lv:    bt      ebx, r13d
        jnc     .nl
        mov     byte [r15 + AV2D.QmSeen + r13], 1
        mov     byte [r15 + AV2D.QmProtected + r13], 1
        mov     [r15 + AV2D.QmNumPlanes + r13], r12b
        mov     eax, [r15 + AV2D.obu_mlayer_id]
        mov     [r15 + AV2D.QmMLayerId + r13], al
        mov     eax, [r15 + AV2D.obu_tlayer_id]
        mov     [r15 + AV2D.QmTLayerId + r13], al
        mov     byte [r15 + AV2D.QmDataPresent + r13], 1
        RD      1                       ; qm_is_default_flag
        test    eax, eax
        jz      .user
        mov     byte [r15 + AV2D.QmDataPresent + r13], 0
        jmp     .nl
.user:  xor     r14d, r14d              ; t * 4 + plane
.ut:    mov     esi, r14d
        shr     esi, 2
        mov     edx, r14d
        and     edx, 3
        cmp     edx, r12d
        jae     .un
        mov     edi, r13d
        call    user_defined_qm
        CHK     .tail
.un:    inc     r14d
        cmp     r14d, 3 * 4
        jb      .ut
.nl:    inc     r13d
        cmp     r13d, NUM_CUSTOM_QMS
        jb      .lv
.tail:  call    br_trailing
        mov     eax, [r15 + AV2D.br_err]
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; film_grain_model(rbx = dst FGP, edi = monochrome) (5.18.10.2) -> eax status
film_grain_model:
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        mov     ebp, edi
        mov     byte [rbx + FGP.chroma_scaling_from_luma], 0
        test    ebp, ebp
        jnz     .y
        RD      1
        mov     [rbx + FGP.chroma_scaling_from_luma], al
.y:     lea     r12, [rbx + FGP.num_y_points]
        lea     r13, [rbx + FGP.point_y_value]
        call    fg_points
        CHK     .fail
        mov     byte [rbx + FGP.num_cb_points], 0
        mov     byte [rbx + FGP.num_cr_points], 0
        test    ebp, ebp
        jnz     .ar
        cmp     byte [rbx + FGP.chroma_scaling_from_luma], 0
        jne     .ar
        lea     r12, [rbx + FGP.num_cb_points]
        lea     r13, [rbx + FGP.point_cb_value]
        call    fg_points
        lea     r12, [rbx + FGP.num_cr_points]
        lea     r13, [rbx + FGP.point_cr_value]
        call    fg_points
        CHK     .fail
.ar:    RD      2
        mov     [rbx + FGP.grain_scaling_minus_8], al
        RD      2
        mov     [rbx + FGP.ar_coeff_lag], al
        lea     r12d, [eax + 1]
        imul    r12d, eax
        add     r12d, r12d              ; numPosLuma
        lea     r13d, [r12d + 1]        ; numPosChroma
        cmp     byte [rbx + FGP.num_y_points], 0
        jne     .ary
        mov     r13d, r12d
        jmp     .arc
.ary:   mov     ecx, r12d
        lea     rdi, [rbx + FGP.ar_coeffs_y]
        call    fg_ar_coeffs
.arc:   movzx   eax, byte [rbx + FGP.chroma_scaling_from_luma]
        or      al, [rbx + FGP.num_cb_points]
        jz      .arr
        mov     ecx, r13d
        lea     rdi, [rbx + FGP.ar_coeffs_cb]
        call    fg_ar_coeffs
.arr:   movzx   eax, byte [rbx + FGP.chroma_scaling_from_luma]
        or      al, [rbx + FGP.num_cr_points]
        jz      .sh
        mov     ecx, r13d
        lea     rdi, [rbx + FGP.ar_coeffs_cr]
        call    fg_ar_coeffs
.sh:    RD      2
        mov     [rbx + FGP.ar_coeff_shift_minus_6], al
        RD      2
        mov     [rbx + FGP.grain_scale_shift], al
        cmp     byte [rbx + FGP.num_cb_points], 0
        je      .cr
        RD      8
        mov     [rbx + FGP.cb_mult], al
        RD      8
        mov     [rbx + FGP.cb_luma_mult], al
        RD      9
        mov     [rbx + FGP.cb_offset], ax
.cr:    cmp     byte [rbx + FGP.num_cr_points], 0
        je      .ov
        RD      8
        mov     [rbx + FGP.cr_mult], al
        RD      8
        mov     [rbx + FGP.cr_luma_mult], al
        RD      9
        mov     [rbx + FGP.cr_offset], ax
.ov:    RD      1
        mov     [rbx + FGP.overlap_flag], al
        RD      1
        mov     [rbx + FGP.clip_to_restricted_range], al
        mov     byte [rbx + FGP.fg_mc_identity], 0
        test    eax, eax
        jz      .bs
        RD      1
        mov     [rbx + FGP.fg_mc_identity], al
.bs:    RD      1
        mov     [rbx + FGP.film_grain_block_size], al
.fail:  mov     eax, [r15 + AV2D.br_err]
        add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        ret

; points of one component: r12 = &num_*_points, r13 = &point_*_value
; (point_*_scaling follows at +16).  Accumulated values above 255 are
; EFORMAT (6.17.10.2 requires increasing values in 0..255).
fg_points:
        push    rbx
        push    rbp
        push    r14
        push    r15
        sub     rsp, 8
        RD      4
        mov     [r12], al
        mov     ebx, eax
        test    ebx, ebx
        jz      .done
        RD      3
        lea     ebp, [eax + 1]          ; bitsIncr
        RD      2
        lea     r14d, [eax + 5]         ; bitsScal
        xor     ecx, ecx
        mov     [rsp], ecx
.l:     RD      ebp
        mov     ecx, [rsp]
        test    ecx, ecx
        jz      .v
        movzx   edx, byte [r13 + rcx - 1]
        add     eax, edx
        cmp     eax, 255
        jbe     .v
        mov     esi, AV2_EFORMAT
        call    br_fail
        jmp     .done
.v:     mov     ecx, [rsp]
        mov     [r13 + rcx], al
        RD      r14d
        mov     ecx, [rsp]
        mov     [r13 + rcx + 16], al
        inc     ecx
        mov     [rsp], ecx
        cmp     ecx, ebx
        jb      .l
.done:  add     rsp, 8
        pop     r15
        pop     r14
        pop     rbp
        pop     rbx
        ret

; AR coefficients: rdi = dst i8[ecx]; bits_per_ar_coeff_*_minus_5 first.
fg_ar_coeffs:
        push    rbx
        push    rbp
        push    r12
        mov     r12, rdi
        mov     ebp, ecx
        RD      2
        lea     ebx, [eax + 5]          ; bitsCoef
.l:     test    ebp, ebp
        jz      .done
        RD      ebx
        lea     ecx, [ebx - 1]
        mov     edx, 1
        shl     edx, cl
        sub     eax, edx
        mov     [r12], al
        inc     r12
        dec     ebp
        jmp     .l
.done:  pop     r12
        pop     rbp
        pop     rbx
        ret

; film_grain_obu() (5.14) -> eax status
parse_film_grain_obu:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        RD      8
        mov     r12d, eax               ; fgm_update_flags
        call    br_uvlc
        mov     r13d, eax               ; fgm_chroma_idc
        CHK     .fail
        cmp     r13d, 3
        ja      .format
        test    r12d, r12d
        jz      .format
        xor     r14d, r14d
.l:     bt      r12d, r14d
        jnc     .n
        mov     byte [r15 + AV2D.FilmGrainPresent + r14], 1
        imul    ebx, r14d, FGP_SIZE
        lea     rbx, [r15 + AV2D.fgm + rbx]
        xor     edi, edi
        cmp     r13d, CHROMA_FORMAT_400
        sete    dil
        call    film_grain_model
        test    eax, eax
        jnz     .ret
        mov     eax, [r15 + AV2D.obu_tlayer_id]
        mov     [r15 + AV2D.FgmTLayerId + r14], al
        mov     eax, [r15 + AV2D.obu_mlayer_id]
        mov     [r15 + AV2D.FgmMLayerId + r14], al
        mov     [r15 + AV2D.FgmChromaIdc + r14], r13b
.n:     inc     r14d
        cmp     r14d, MAX_FILM_GRAIN
        jb      .l
        call    br_trailing
.fail:  mov     eax, [r15 + AV2D.br_err]
.ret:   add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret
.format:
        mov     esi, AV2_EFORMAT
        call    br_fail
        jmp     .fail

; content_interpretation_obu() (5.15) -> eax status
parse_ci_obu:
        push    rbx
        push    r12
        sub     rsp, 8
        RDF     ci_scan_type_idc, 2
        RDF     ci_color_description_present_flag, 1
        RD      1
        mov     ebx, eax                ; ci_chroma_sample_position_present_flag
        RDF     ci_aspect_ratio_info_present_flag, 1
        RDF     ci_timing_info_present_flag, 1
        RD      2                       ; ci_reserved_2bit (ignored)
        mov     dword [r15 + AV2D.ci_color_primaries], CP_UNSPECIFIED
        mov     dword [r15 + AV2D.ci_transfer_characteristics], TC_UNSPECIFIED
        mov     dword [r15 + AV2D.ci_matrix_coefficients], MC_UNSPECIFIED
        mov     dword [r15 + AV2D.ci_full_range_flag], 0
        cmp     dword [r15 + AV2D.ci_color_description_present_flag], 0
        je      .csp
        mov     esi, 2
        call    br_rg
        test    eax, eax
        jnz     .fr
        RDF     ci_color_primaries, 8
        RDF     ci_transfer_characteristics, 8
        RDF     ci_matrix_coefficients, 8
.fr:    RDF     ci_full_range_flag, 1
.csp:   mov     dword [r15 + AV2D.ci_chroma_sample_position_top], CSP_UNSPECIFIED
        mov     dword [r15 + AV2D.ci_chroma_sample_position_bottom], CSP_UNSPECIFIED
        test    ebx, ebx
        jz      .ar
        call    br_uvlc
        mov     [r15 + AV2D.ci_chroma_sample_position_top], eax
        mov     [r15 + AV2D.ci_chroma_sample_position_bottom], eax
        cmp     dword [r15 + AV2D.ci_scan_type_idc], 1
        je      .ar
        call    br_uvlc
        mov     [r15 + AV2D.ci_chroma_sample_position_bottom], eax
.ar:    cmp     dword [r15 + AV2D.ci_aspect_ratio_info_present_flag], 0
        je      .tm
        RD      8
        cmp     eax, 255
        jne     .art
        call    br_uvlc
        mov     [r15 + AV2D.ci_sar_width], eax
        call    br_uvlc
        mov     [r15 + AV2D.ci_sar_height], eax
        jmp     .tm
.art:   cmp     eax, 17
        jae     .format
        movzx   ecx, byte [aspect_ratio_width + rax]
        mov     [r15 + AV2D.ci_sar_width], ecx
        movzx   ecx, byte [aspect_ratio_height + rax]
        mov     [r15 + AV2D.ci_sar_height], ecx
.tm:    cmp     dword [r15 + AV2D.ci_timing_info_present_flag], 0
        je      .tail
        RD      32                      ; num_units_in_display_tick
        RD      32                      ; time_scale
        RD      1                       ; equal_picture_interval
        test    eax, eax
        jz      .tail
        call    br_uvlc                 ; num_ticks_per_picture_minus_1
.tail:  CHK     .fail
        call    obu_extensible_tail
.fail:  mov     eax, [r15 + AV2D.br_err]
        add     rsp, 8
        pop     r12
        pop     rbx
        ret
.format:
        mov     esi, AV2_EFORMAT
        call    br_fail
        jmp     .fail

; ======================================================= frame header (5.18)

; rax = &ref[edi] (REFS record of slot i)
macro REFP dst, dst32, idx {
        imul    dst32, idx, REFS_SIZE
        lea     dst, [r15 + AV2D.ref + dst]
}

; is_sef() / is_tip_frame() on AV2D.obu_type -> ZF clear when true (eax = 1/0)
is_sef:
        mov     eax, [r15 + AV2D.obu_type]
        cmp     eax, OBU_LEADING_SEF
        je      .y
        cmp     eax, OBU_REGULAR_SEF
        je      .y
        xor     eax, eax
        ret
.y:     mov     eax, 1
        test    eax, eax
        ret
is_tip_frame:
        mov     eax, [r15 + AV2D.obu_type]
        cmp     eax, OBU_LEADING_TIP
        je      .y
        cmp     eax, OBU_REGULAR_TIP
        je      .y
        xor     eax, eax
        ret
.y:     mov     eax, 1
        test    eax, eax
        ret

; TLayerDependencyMap[obu_mlayer_id][obu_tlayer_id][edi] &&
; MLayerDependencyMap[obu_mlayer_id][esi] -> eax 1/0
layer_deps_ok:
        mov     eax, [r15 + AV2D.obu_mlayer_id]
        lea     ecx, [eax * 4]
        add     ecx, [r15 + AV2D.obu_tlayer_id]
        lea     ecx, [ecx * 4 + edi]
        movzx   ecx, byte [r15 + SH + SEQ.TLayerDependencyMap + rcx]
        lea     edx, [eax * 8 + esi]
        movzx   eax, byte [r15 + SH + SEQ.MLayerDependencyMap + rdx]
        and     eax, ecx
        ret

; load_sequence_header(edi = id) -> eax status.  Also applies the
; Main_420_10_IP0 contract (profile 0, 4:2:0 or 4:0:0, one embedded layer)
; and the obu_tlayer_id / obu_mlayer_id limits of 6.2.2.
load_sequence_header:
        cmp     edi, MAX_SEQ_NUM
        jae     .format
        bt      dword [r15 + AV2D.seq_valid], edi
        jnc     .state
        imul    esi, edi, SEQ_SIZE
        lea     rsi, [r15 + AV2D.seq_store + rsi]
        lea     rdi, [r15 + SH]
        mov     ecx, SEQ_SIZE / 8
        rep     movsq
        mov     dword [r15 + AV2D.sh_valid], 1
        mov     eax, AV2_EUNSUPPORTED
        cmp     dword [r15 + SH + SEQ.seq_profile_idc], 0
        jne     .ret
        cmp     dword [r15 + SH + SEQ.chroma_format_idc], CHROMA_FORMAT_400
        ja      .ret
        cmp     dword [r15 + SH + SEQ.SeqMaxMlayerCnt], 1
        jne     .ret
        mov     eax, AV2_EFORMAT
        mov     ecx, [r15 + AV2D.obu_tlayer_id]
        cmp     ecx, [r15 + SH + SEQ.max_tlayer_id]
        ja      .ret
        mov     ecx, [r15 + AV2D.obu_mlayer_id]
        cmp     ecx, [r15 + SH + SEQ.max_mlayer_id]
        ja      .ret
        xor     eax, eax
.ret:   ret
.format:
        mov     eax, AV2_EFORMAT
        ret
.state: mov     eax, AV2_ESTATE
        ret

; reset_qm() (5.18.2)
reset_qm:
        xor     ecx, ecx
.l:     mov     eax, 1                  ; needsReset
        mov     edx, [r15 + AV2D.obu_type]
        cmp     edx, OBU_SWITCH
        je      .sw
        cmp     edx, OBU_RAS_FRAME
        jne     .chk
.sw:    movsx   edx, byte [r15 + AV2D.QmMLayerId + rcx]
        cmp     edx, -1
        je      .chk
        shl     edx, 3
        add     edx, [r15 + AV2D.obu_mlayer_id]
        movzx   eax, byte [r15 + SH + SEQ.MLayerPresenceMap + rdx]
.chk:   cmp     byte [r15 + AV2D.QmProtected + rcx], 0
        jne     .n
        test    eax, eax
        jz      .n
        mov     byte [r15 + AV2D.QmDataPresent + rcx], 0
        mov     eax, [r15 + SH + SEQ.NumPlanes]
        mov     [r15 + AV2D.QmNumPlanes + rcx], al
        mov     byte [r15 + AV2D.QmMLayerId + rcx], -1
        mov     byte [r15 + AV2D.QmTLayerId + rcx], -1
.n:     inc     ecx
        cmp     ecx, NUM_CUSTOM_QMS
        jb      .l
        ret

; get_max_disp_order_hint(1) -> eax
get_max_disp_order_hint:
        push    rbx
        push    rbp
        xor     ebp, ebp                ; maxDisp
        xor     ebx, ebx
.l:     cmp     ebx, [r15 + SH + SEQ.NumRefFrames]
        jae     .done
        cmp     byte [r15 + AV2D.RefValid + rbx], 0
        je      .n
        REFP    rax, eax, ebx
        push    rax
        mov     edi, [rax + REFS.RefTLayerId]
        mov     esi, [rax + REFS.RefMLayerId]
        call    layer_deps_ok
        pop     rdx
        test    eax, eax
        jz      .n
        mov     eax, [rdx + REFS.RefImplicitOutputFrame]
        cmp     eax, 1
        je      .ok
        cmp     dword [rdx + REFS.RefImmediateOutputFrame], 0
        je      .n
.ok:    mov     eax, [rdx + REFS.RefOrderHint]
        cmp     eax, ebp
        jle     .n
        mov     ebp, eax
.n:     inc     ebx
        jmp     .l
.done:  mov     eax, ebp
        pop     rbp
        pop     rbx
        ret

; get_disp_order_hint() -> eax (uses OrderHintLsbs)
get_disp_order_hint:
        mov     eax, [r15 + AV2D.OrderHintLsbs]
        cmp     dword [r15 + AV2D.obu_type], OBU_CLOSED_LOOP_KEY
        je      .r
        call    is_sef
        jnz     .calc
        cmp     dword [r15 + AV2D.FrameType], SWITCH_FRAME
        jne     .calc
        cmp     dword [r15 + AV2D.restricted_prediction_switch], 0
        mov     eax, [r15 + AV2D.OrderHintLsbs]
        jne     .r
.calc:  call    get_max_disp_order_hint
        mov     ecx, [r15 + SH + SEQ.OrderHintBits]
        mov     edx, 1
        shl     edx, cl
        shr     edx, 1
        sub     eax, edx
        mov     edx, [r15 + AV2D.OrderHintLsbs]
        sub     eax, edx                ; offset
        js      .lsb
        sar     eax, cl
        inc     eax
        shl     eax, cl
        add     eax, edx
.r:     ret
.lsb:   mov     eax, edx
        ret

; first_slot_with_ref(edi = i) -> eax 1/0 (7.7)
first_slot_with_ref:
        xor     eax, eax
        cmp     byte [r15 + AV2D.RefValid + rdi], 0
        je      .r
        REFP    r8, r8d, edi
        mov     r8d, [r8 + REFS.RefCounter]
        xor     ecx, ecx
.l:     cmp     ecx, edi
        jae     .y
        cmp     byte [r15 + AV2D.RefValid + rcx], 0
        je      .n
        REFP    r9, r9d, ecx
        cmp     [r9 + REFS.RefCounter], r8d
        je      .r
.n:     inc     ecx
        jmp     .l
.y:     mov     eax, 1
.r:     ret

; get_ref_frames(edi = checkRes) (7.7)
get_ref_frames:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 32
        mov     [rsp + 0], edi
        xor     r12d, r12d              ; maxDisp
        xor     ebx, ebx
.mapl:  cmp     ebx, [r15 + SH + SEQ.NumRefFrames]
        jae     .mapd
        mov     dword [r15 + HP.mapOrderHint + rbx * 4], -1
        mov     edi, ebx
        call    first_slot_with_ref
        test    eax, eax
        jz      .mapn
        REFP    rbp, ebp, ebx
        cmp     dword [rbp + REFS.RefOrderHint], RESTRICTED_OH
        je      .mapn
        cmp     dword [r15 + AV2D.IsBridge], 0
        je      .m1
        cmp     ebx, [r15 + AV2D.bridge_frame_ref_idx]
        jne     .mapn
.m1:    bt      dword [r15 + AV2D.AllowedFrames], ebx
        jnc     .mapn
        mov     edi, [rbp + REFS.RefTLayerId]
        mov     esi, [rbp + REFS.RefMLayerId]
        call    layer_deps_ok
        test    eax, eax
        jz      .mapn
        cmp     dword [rsp + 0], 0
        je      .vok
        ; valid_ref_frame_size
        mov     eax, [r15 + AV2D.FrameWidth]
        add     eax, eax
        cmp     eax, [rbp + REFS.RefFrameWidth]
        jb      .vbad
        mov     eax, [r15 + AV2D.FrameHeight]
        add     eax, eax
        cmp     eax, [rbp + REFS.RefFrameHeight]
        jb      .vbad
        mov     eax, [rbp + REFS.RefFrameWidth]
        shl     eax, 4
        cmp     [r15 + AV2D.FrameWidth], eax
        ja      .vbad
        mov     eax, [rbp + REFS.RefFrameHeight]
        shl     eax, 4
        cmp     [r15 + AV2D.FrameHeight], eax
        ja      .vbad
.vok:   mov     eax, [rbp + REFS.RefOrderHint]
        mov     [r15 + HP.mapOrderHint + rbx * 4], eax
.vbad:  mov     eax, [rbp + REFS.RefBaseQIdx]
        mov     [r15 + HP.mapBaseQIdx + rbx * 4], eax
        mov     eax, [rbp + REFS.RefOrderHint]
        cmp     eax, r12d
        jle     .mapn
        mov     r12d, eax
.mapn:  inc     ebx
        jmp     .mapl
.mapd:  mov     [rsp + 4], r12d         ; maxDisp
        mov     dword [r15 + AV2D.NRanked], 0
        mov     dword [rsp + 8], 0      ; maxQ
        mov     dword [rsp + 12], 0     ; minQ
        xor     ebx, ebx
.scl:   cmp     ebx, [r15 + SH + SEQ.NumRefFrames]
        jae     .scd
        mov     r13d, [r15 + HP.mapOrderHint + rbx * 4]   ; d
        cmp     r13d, -1
        je      .scn
        REFP    rbp, ebp, ebx
        mov     edi, [r15 + AV2D.OrderHint]
        mov     esi, r13d
        call    av2_get_relative_dist
        mov     r14d, eax               ; dispDiff
        mov     ecx, eax
        neg     ecx
        cmovs   ecx, eax                ; Abs
        add     ecx, [r15 + AV2D.obu_mlayer_id]
        sub     ecx, [rbp + REFS.RefMLayerId]   ; tDist
        mov     edx, [r15 + HP.mapBaseQIdx + rbx * 4]   ; q
        mov     eax, [rsp + 4]
        cmp     eax, [r15 + AV2D.OrderHint]
        jle     .decay
        mov     eax, ecx
        shl     eax, DIST_WEIGHT_BITS
        add     eax, edx
        jmp     .ratio
.decay: mov     eax, ecx
        cmp     eax, DECAY_DIST_CAP
        jle     .d1
        mov     eax, DECAY_DIST_CAP
.d1:    mov     eax, [dist_score_lookup + rax * 4]
        sub     ecx, DECAY_DIST_CAP
        jle     .d2
        add     eax, ecx
.d2:    add     eax, edx
.ratio: mov     r8d, eax                ; score
        mov     eax, [rbp + REFS.RefFrameWidth]
        imul    eax, [rbp + REFS.RefFrameHeight]
        bsr     ecx, eax
        shl     ecx, 5
        sub     r8d, ecx
        ; new_score_or_dist(d, score, RefMLayerId[i])
        mov     r9d, [rbp + REFS.RefMLayerId]
        xor     ecx, ecx
.ns:    cmp     ecx, [r15 + AV2D.NRanked]
        jae     .add
        cmp     [r15 + AV2D.ScoresOrderHint + rcx * 4], r13d
        jne     .nsn
        cmp     [r15 + AV2D.ScoresScore + rcx * 4], r8d
        jne     .nsn
        cmp     [r15 + AV2D.ScoresLayer + rcx * 4], r9d
        je      .scn
.nsn:   inc     ecx
        jmp     .ns
.add:   mov     ecx, [r15 + AV2D.NRanked]
        mov     [r15 + AV2D.ScoresIndex + rcx * 4], ebx
        mov     [r15 + AV2D.ScoresScore + rcx * 4], r8d
        mov     [r15 + AV2D.ScoresOrderHint + rcx * 4], r13d
        mov     [r15 + AV2D.ScoresDistance + rcx * 4], r14d
        mov     [r15 + AV2D.ScoresBaseQIdx + rcx * 4], edx
        mov     [r15 + AV2D.ScoresLayer + rcx * 4], r9d
        test    ecx, ecx
        jnz     .mm
        mov     [rsp + 12], edx
        mov     [rsp + 8], edx
        jmp     .inc
.mm:    cmp     edx, [rsp + 12]
        jge     .mm1
        mov     [rsp + 12], edx
.mm1:   cmp     edx, [rsp + 8]
        jle     .inc
        mov     [rsp + 8], edx
.inc:   inc     dword [r15 + AV2D.NRanked]
.scn:   inc     ebx
        jmp     .scl
.scd:   cmp     dword [r15 + AV2D.NRanked], REFS_PER_FRAME
        jle     .sort
        ; get_unmapped_ref( qThresh )
        mov     eax, [rsp + 8]
        add     eax, [rsp + 12]
        inc     eax
        cdq
        mov     ecx, 2
        idiv    ecx
        mov     r8d, eax                ; qThresh
        xor     r9d, r9d                ; nPast
        xor     r10d, r10d              ; nFuture
        xor     r11d, r11d              ; maxPastDistance
        xor     r12d, r12d              ; maxFutureDistance
        xor     r13d, r13d              ; pastIdx
        xor     r14d, r14d              ; futureIdx
        xor     ecx, ecx
.um:    cmp     ecx, [r15 + AV2D.NRanked]
        jae     .umd
        cmp     [r15 + AV2D.ScoresBaseQIdx + rcx * 4], r8d
        jl      .umn
        mov     eax, [r15 + AV2D.ScoresDistance + rcx * 4]
        test    eax, eax
        jle     .umf
        cmp     eax, r11d
        jle     .ump
        mov     r11d, eax
        mov     r13d, ecx
.ump:   inc     r9d
        jmp     .umn
.umf:   jz      .umn
        neg     eax
        cmp     eax, r12d
        jle     .umq
        mov     r12d, eax
        mov     r14d, ecx
.umq:   inc     r10d
.umn:   inc     ecx
        jmp     .um
.umd:   mov     eax, r13d
        cmp     r9d, r10d
        jg      .drop
        mov     eax, r14d
        jl      .drop
        test    r9d, r9d
        jz      .sort
        mov     eax, r13d
        cmp     r11d, r12d
        jge     .drop
        mov     eax, r14d
.drop:  mov     dword [r15 + AV2D.ScoresScore + rax * 4], 0x7fffffff
        ; bubble_sort_ref_scores()
.sort:  mov     ecx, [r15 + AV2D.NRanked]
        dec     ecx                     ; i
.si:    cmp     ecx, 0
        jle     .sdone
        xor     edx, edx                ; j
.sj:    cmp     edx, ecx
        jge     .sin
        mov     eax, [r15 + AV2D.ScoresScore + rdx * 4]
        cmp     eax, [r15 + AV2D.ScoresScore + rdx * 4 + 4]
        jle     .sjn
        irp arr, ScoresIndex, ScoresScore, ScoresOrderHint, ScoresDistance, ScoresBaseQIdx {
        mov     eax, [r15 + AV2D.#arr + rdx * 4]
        mov     r8d, [r15 + AV2D.#arr + rdx * 4 + 4]
        mov     [r15 + AV2D.#arr + rdx * 4], r8d
        mov     [r15 + AV2D.#arr + rdx * 4 + 4], eax
        }
.sjn:   inc     edx
        jmp     .sj
.sin:   dec     ecx
        jmp     .si
.sdone: mov     eax, [r15 + AV2D.NRanked]
        cmp     eax, [r15 + SH + SEQ.ActiveNumRefFrames]
        jle     .nt
        mov     eax, [r15 + SH + SEQ.ActiveNumRefFrames]
.nt:    mov     [r15 + AV2D.NumTotalRefs], eax
        xor     ecx, ecx
.cp:    cmp     ecx, [r15 + AV2D.NumTotalRefs]
        jae     .restr
        mov     eax, [r15 + AV2D.ScoresIndex + rcx * 4]
        mov     [r15 + AV2D.ref_frame_idx + rcx * 4], eax
        inc     ecx
        jmp     .cp
.restr: cmp     dword [rsp + 0], 0
        je      .ret
        cmp     dword [r15 + AV2D.IsBridge], 0
        jne     .ret
        xor     ebx, ebx
.rl:    cmp     ebx, [r15 + SH + SEQ.NumRefFrames]
        jae     .ret
        cmp     byte [r15 + AV2D.RefValid + rbx], 0
        je      .rn
        REFP    rbp, ebp, ebx
        cmp     dword [rbp + REFS.RefOrderHint], RESTRICTED_OH
        jne     .rn
        mov     edi, [rbp + REFS.RefTLayerId]
        mov     esi, [rbp + REFS.RefMLayerId]
        call    layer_deps_ok
        test    eax, eax
        jz      .rn
        bt      dword [r15 + AV2D.AllowedFrames], ebx
        jnc     .rn
        mov     eax, [r15 + AV2D.NumTotalRefs]
        cmp     eax, [r15 + SH + SEQ.ActiveNumRefFrames]
        jge     .rn
        mov     [r15 + AV2D.ref_frame_idx + rax * 4], ebx
        inc     dword [r15 + AV2D.NumTotalRefs]
.rn:    inc     ebx
        jmp     .rl
.ret:   add     rsp, 32
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; RefOrderHint[ ref_frame_idx[ edi ] ] -> eax
ref_order_hint_of:
        mov     eax, [r15 + AV2D.ref_frame_idx + rdi * 4]
        REFP    rax, eax, eax
        mov     eax, [rax + REFS.RefOrderHint]
        ret

; get_past_future_cur_ref_lists() (7.8)
get_past_future_cur_ref_lists:
        push    rbx
        push    r12
        push    r13
        xor     eax, eax
        mov     [r15 + AV2D.NumPastRefs], eax
        mov     [r15 + AV2D.NumFutureRefs], eax
        mov     dword [r15 + AV2D.FurthestFuture], NONE
        mov     dword [r15 + AV2D.ClosestPast], NONE
        mov     dword [r15 + AV2D.ClosestFuture], NONE
        mov     r12d, NONE              ; curRefs[0]
        xor     ebx, ebx
.l:     cmp     ebx, [r15 + AV2D.NumTotalRefs]
        jae     .d
        mov     edi, ebx
        call    ref_order_hint_of
        cmp     eax, RESTRICTED_OH
        je      .n
        mov     r13d, eax               ; RefOrderHint of i
        mov     ecx, [r15 + AV2D.ScoresDistance + rbx * 4]
        test    ecx, ecx
        jle     .fut
        inc     dword [r15 + AV2D.NumPastRefs]
        mov     edx, [r15 + AV2D.ClosestPast]
        cmp     edx, NONE
        je      .setp
        cmp     ecx, [r15 + AV2D.ScoresDistance + rdx * 4]
        jge     .n
.setp:  mov     [r15 + AV2D.ClosestPast], ebx
        jmp     .n
.fut:   jz      .cur
        inc     dword [r15 + AV2D.NumFutureRefs]
        mov     edi, [r15 + AV2D.FurthestFuture]
        cmp     edi, NONE
        je      .setf
        call    ref_order_hint_of
        cmp     eax, r13d
        jge     .cf
.setf:  mov     [r15 + AV2D.FurthestFuture], ebx
.cf:    mov     edi, [r15 + AV2D.ClosestFuture]
        cmp     edi, NONE
        je      .setc
        call    ref_order_hint_of
        cmp     r13d, eax
        jge     .n
.setc:  mov     [r15 + AV2D.ClosestFuture], ebx
        jmp     .n
.cur:   cmp     r12d, NONE
        jne     .n
        mov     r12d, ebx
.n:     inc     ebx
        jmp     .l
.d:     mov     eax, r12d
        cmp     eax, NONE
        jne     .ss
        mov     eax, [r15 + AV2D.ClosestPast]
        cmp     eax, NONE
        jne     .ss
        xor     eax, eax
.ss:    mov     [r15 + AV2D.SkipSegFrame], eax
        mov     eax, [r15 + AV2D.ClosestFuture]
        mov     [r15 + AV2D.OrigClosestFuture], eax
        mov     eax, [r15 + AV2D.ClosestPast]
        mov     [r15 + AV2D.OrigClosestPast], eax
        pop     r13
        pop     r12
        pop     rbx
        ret

; is_ref_better(edi = refDisp, esi = bestDisp, edx = refRatio,
;   ecx = bestRatio) -> eax
is_ref_better:
        push    rbx
        push    rbp
        push    r12
        push    r13
        mov     r12d, edi
        mov     r13d, esi
        mov     ebx, edx
        mov     ebp, ecx
        mov     esi, edi
        mov     edi, [r15 + AV2D.OrderHint]
        call    av2_get_relative_dist
        mov     ecx, eax
        neg     ecx
        cmovs   ecx, eax
        shl     ebx, 1
        sub     ecx, ebx                ; d0
        mov     ebx, ecx
        mov     edi, [r15 + AV2D.OrderHint]
        mov     esi, r13d
        call    av2_get_relative_dist
        mov     ecx, eax
        neg     ecx
        cmovs   ecx, eax
        shl     ebp, 1
        sub     ecx, ebp                ; d1
        mov     eax, 1
        cmp     ebx, ecx
        jl      .r
        mov     eax, 0
        jg      .r
        mov     edi, r12d
        mov     esi, r13d
        call    av2_get_relative_dist
        test    eax, eax
        setg    al
        movzx   eax, al
.r:     pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; choose_primary_secondary_ref_frame() -> DerivedPrimaryRefFrame,
; derivedSecondaryRefFrame
choose_primary_secondary:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 48
        mov     eax, PRIMARY_REF_NONE
        mov     [rsp + 0], eax          ; primary
        mov     [rsp + 8], eax          ; secondary
        mov     dword [rsp + 4], 512    ; primaryQpDiff
        mov     dword [rsp + 12], 512   ; secondaryQpDiff
        xor     eax, eax
        mov     [rsp + 16], eax         ; primaryD
        mov     [rsp + 20], eax         ; secondaryD
        mov     [rsp + 24], eax         ; primaryRatio
        mov     [rsp + 28], eax         ; secondaryRatio
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        jne     .out
        cmp     dword [r15 + AV2D.FrameType], SWITCH_FRAME
        je      .out
        xor     ebx, ebx
.l:     cmp     ebx, [r15 + AV2D.NumTotalRefs]
        jae     .sig
        mov     r12d, [r15 + AV2D.ref_frame_idx + rbx * 4]   ; idx
        REFP    rbp, ebp, r12d
        cmp     dword [rbp + REFS.RefFrameType], INTER_FRAME
        jne     .n
        cmp     dword [rbp + REFS.RefOrderHint], RESTRICTED_OH
        je      .n
        mov     edi, r12d
        call    first_slot_with_ref
        test    eax, eax
        jz      .n
        mov     r13d, [rbp + REFS.RefOrderHint]     ; d
        mov     eax, [rbp + REFS.RefFrameWidth]
        imul    eax, [rbp + REFS.RefFrameHeight]
        bsr     r14d, eax                           ; dRatio
        mov     eax, [rbp + REFS.RefBaseQIdx]
        sub     eax, [r15 + AV2D.base_q_idx]
        mov     ecx, eax
        neg     ecx
        cmovs   ecx, eax
        mov     [rsp + 32], ecx                     ; qpDiff
        cmp     ecx, [rsp + 4]
        jl      .newp
        jg      .sec
        mov     edi, r13d
        mov     esi, [rsp + 16]
        mov     edx, r14d
        mov     ecx, [rsp + 24]
        call    is_ref_better
        test    eax, eax
        jz      .sec
.newp:  mov     eax, [rsp + 0]
        mov     [rsp + 8], eax
        mov     eax, [rsp + 4]
        mov     [rsp + 12], eax
        mov     eax, [rsp + 16]
        mov     [rsp + 20], eax
        mov     eax, [rsp + 24]
        mov     [rsp + 28], eax
        mov     [rsp + 0], ebx
        mov     eax, [rsp + 32]
        mov     [rsp + 4], eax
        mov     [rsp + 16], r13d
        mov     [rsp + 24], r14d
        jmp     .n
.sec:   mov     ecx, [rsp + 32]
        cmp     ecx, [rsp + 12]
        jl      .news
        jg      .n
        mov     edi, r13d
        mov     esi, [rsp + 20]
        mov     edx, r14d
        mov     ecx, [rsp + 28]
        call    is_ref_better
        test    eax, eax
        jz      .n
.news:  mov     [rsp + 8], ebx
        mov     eax, [rsp + 32]
        mov     [rsp + 12], eax
        mov     [rsp + 20], r13d
        mov     [rsp + 28], r14d
.n:     inc     ebx
        jmp     .l
.sig:   cmp     dword [r15 + AV2D.signal_primary_ref_frame], 0
        je      .out
        mov     eax, [r15 + AV2D.primary_ref_frame]
        cmp     eax, PRIMARY_REF_NONE
        jne     .sp
        mov     [rsp + 0], eax
        mov     [rsp + 8], eax
        jmp     .out
.sp:    cmp     eax, [rsp + 0]
        je      .out
        mov     ecx, [rsp + 8]
        cmp     ecx, PRIMARY_REF_NONE
        je      .ss
        cmp     ecx, eax
        jne     .sp2
.ss:    mov     ecx, [rsp + 0]
        mov     [rsp + 8], ecx
.sp2:   mov     [rsp + 0], eax
.out:   mov     eax, [rsp + 0]
        mov     [r15 + AV2D.DerivedPrimaryRefFrame], eax
        mov     eax, [rsp + 8]
        mov     [r15 + AV2D.derivedSecondaryRefFrame], eax
        add     rsp, 48
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; default warp params into rd[6] at rdi
default_warp:
        xor     ecx, ecx
.l:     mov     eax, [av2_default_warp_params + rcx * 4]
        mov     [rdi + rcx * 4], eax
        inc     ecx
        cmp     ecx, 6
        jb      .l
        ret

; set_primary_ref_frame_and_ctx(edi = loadCdfs) (5.18.2).  The CDF steps
; (init_non_coeff_cdfs / load_cdfs / blend_cdfs) are recorded in
; primary_ref_frame, disable_cross_frame_cdf_init and cdf_blend_frame for
; the decode driver; setup_past_independence / load_previous header state
; is applied here.
set_primary_ref_frame_and_ctx:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     ebx, edi
        call    choose_primary_secondary
        cmp     dword [r15 + AV2D.primary_ref_frame], PRIMARY_REF_CHOOSE
        jne     .c1
        mov     eax, [r15 + AV2D.DerivedPrimaryRefFrame]
        mov     [r15 + AV2D.primary_ref_frame], eax
.c1:    cmp     dword [r15 + AV2D.DerivedPrimaryRefFrame], PRIMARY_REF_NONE
        je      .none
        cmp     dword [r15 + AV2D.primary_ref_frame], PRIMARY_REF_NONE
        jne     .c2
.none:  mov     dword [r15 + AV2D.primary_ref_frame], PRIMARY_REF_NONE
        mov     dword [r15 + AV2D.DerivedPrimaryRefFrame], PRIMARY_REF_NONE
        mov     dword [r15 + AV2D.disable_cross_frame_cdf_init], 1
.c2:    test    ebx, ebx
        jz      .ret
        mov     dword [r15 + AV2D.cdf_blend_frame], PRIMARY_REF_NONE
        cmp     dword [r15 + AV2D.primary_ref_frame], PRIMARY_REF_NONE
        je      .past
        cmp     dword [r15 + AV2D.disable_cross_frame_cdf_init], 0
        jne     .past
        cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_AS_OUTPUT
        je      .past
        mov     eax, [r15 + AV2D.derivedSecondaryRefFrame]
        mov     ecx, [r15 + AV2D.primary_ref_frame]
        cmp     ecx, [r15 + AV2D.DerivedPrimaryRefFrame]
        je      .bl
        mov     eax, [r15 + AV2D.DerivedPrimaryRefFrame]
.bl:    cmp     dword [r15 + SH + SEQ.enable_avg_cdf], 0
        je      .past
        cmp     dword [r15 + SH + SEQ.avg_cdf_type], 0
        jne     .past
        cmp     eax, PRIMARY_REF_NONE
        je      .past
        cmp     dword [r15 + AV2D.bru_inactive], 0
        jne     .past
        mov     [r15 + AV2D.cdf_blend_frame], eax
.past:  cmp     dword [r15 + AV2D.DerivedPrimaryRefFrame], PRIMARY_REF_NONE
        jne     .prev
        ; setup_past_independence()
        lea     rdi, [r15 + AV2D.FeatureEnabled]
        xor     eax, eax
        mov     ecx, MAX_SEGMENTS * SEG_LVL_MAX * 3
        rep     stosb
        xor     ebx, ebx
.pg:    imul    edi, ebx, 24
        lea     rdi, [r15 + AV2D.PrevGmParams + rdi]
        call    default_warp
        inc     ebx
        cmp     ebx, REFS_PER_FRAME
        jb      .pg
        xor     ecx, ecx
.pc:    imul    eax, ecx, CCSOP_SIZE
        mov     byte [r15 + AV2D.ccso + rax + CCSOP.ccso_planes], 0
        inc     ecx
        cmp     ecx, 3
        jb      .pc
        jmp     .ret
        ; load_previous(): PrevGmParams = SavedGmParams[ prevFrame ]
.prev:  mov     eax, [r15 + AV2D.DerivedPrimaryRefFrame]
        mov     eax, [r15 + AV2D.ref_frame_idx + rax * 4]
        REFP    rsi, esi, eax
        lea     rsi, [rsi + REFS.SavedGmParams]
        lea     rdi, [r15 + AV2D.PrevGmParams]
        mov     ecx, REFS_PER_FRAME * 6
        rep     movsd
.ret:   add     rsp, 8
        pop     r12
        pop     rbx
        ret

; compute_image_size() (5.18.4.4); width/height == 0 cannot occur (minus_1
; coding); CropWidth/CropHeight <= 0 is EFORMAT.
compute_image_size:
        mov     eax, [r15 + AV2D.FrameWidth]
        add     eax, 7
        shr     eax, 3
        add     eax, eax
        mov     [r15 + AV2D.MiCols], eax
        mov     eax, [r15 + AV2D.FrameHeight]
        add     eax, 7
        shr     eax, 3
        add     eax, eax
        mov     [r15 + AV2D.MiRows], eax
        mov     r8d, [r15 + SH + SEQ.max_frame_width_minus_1]
        inc     r8d
        mov     r9d, [r15 + SH + SEQ.max_frame_height_minus_1]
        inc     r9d
        mov     eax, [r15 + SH + SEQ.seq_cropping_win_left_offset]
        mov     r10d, [r15 + AV2D.FrameWidth]
        imul    rax, r10
        xor     edx, edx
        div     r8
        mov     [r15 + AV2D.CropLeft], eax
        mov     eax, [r15 + SH + SEQ.seq_cropping_win_right_offset]
        mov     r10d, [r15 + AV2D.FrameWidth]
        imul    rax, r10
        xor     edx, edx
        div     r8
        mov     ecx, [r15 + AV2D.FrameWidth]
        sub     ecx, eax
        sub     ecx, [r15 + AV2D.CropLeft]
        mov     [r15 + AV2D.CropWidth], ecx
        mov     eax, [r15 + SH + SEQ.seq_cropping_win_top_offset]
        mov     r10d, [r15 + AV2D.FrameHeight]
        imul    rax, r10
        xor     edx, edx
        div     r9
        mov     [r15 + AV2D.CropTop], eax
        mov     eax, [r15 + SH + SEQ.seq_cropping_win_bottom_offset]
        mov     r10d, [r15 + AV2D.FrameHeight]
        imul    rax, r10
        xor     edx, edx
        div     r9
        mov     ecx, [r15 + AV2D.FrameHeight]
        sub     ecx, eax
        sub     ecx, [r15 + AV2D.CropTop]
        mov     [r15 + AV2D.CropHeight], ecx
        cmp     dword [r15 + AV2D.CropWidth], 0
        jle     .bad
        cmp     dword [r15 + AV2D.CropHeight], 0
        jle     .bad
        ret
.bad:   mov     esi, AV2_EFORMAT
        jmp     br_fail

; frame_size() (5.18.4.1)
frame_size:
        cmp     dword [r15 + AV2D.frame_size_override_flag], 0
        je      .mfh
        mov     esi, [r15 + SH + SEQ.frame_width_bits_minus_1]
        inc     esi
        call    br_f
        cmp     eax, [r15 + SH + SEQ.max_frame_width_minus_1]
        ja      .bad
        inc     eax
        mov     [r15 + AV2D.FrameWidth], eax
        mov     esi, [r15 + SH + SEQ.frame_height_bits_minus_1]
        inc     esi
        call    br_f
        cmp     eax, [r15 + SH + SEQ.max_frame_height_minus_1]
        ja      .bad
        inc     eax
        mov     [r15 + AV2D.FrameHeight], eax
        jmp     compute_image_size
.mfh:   mov     eax, [r15 + AV2D.cur_mfh_id]
        imul    eax, eax, MFH_SIZE
        mov     ecx, [r15 + AV2D.mfh + rax + MFH.mfh_frame_width_minus_1]
        inc     ecx
        mov     [r15 + AV2D.FrameWidth], ecx
        mov     ecx, [r15 + AV2D.mfh + rax + MFH.mfh_frame_height_minus_1]
        inc     ecx
        mov     [r15 + AV2D.FrameHeight], ecx
        jmp     compute_image_size
.bad:   mov     esi, AV2_EFORMAT
        jmp     br_fail

; screen_content_params() (5.18.3.3)
screen_content_params:
        mov     eax, [r15 + SH + SEQ.seq_force_screen_content_tools]
        cmp     eax, SELECT_SCREEN_CONTENT_TOOLS
        jne     .s
        RD      1
.s:     mov     [r15 + AV2D.allow_screen_content_tools], eax
        xor     ecx, ecx
        test    eax, eax
        jz      .f
        mov     ecx, [r15 + SH + SEQ.seq_force_integer_mv]
        cmp     ecx, SELECT_INTEGER_MV
        jne     .f
        RD      1
        mov     ecx, eax
.f:     mov     [r15 + AV2D.force_integer_mv], ecx
        ret

; intrabc_params() (5.18.3.4)
intrabc_params:
        RDF     allow_intrabc, 1
        test    eax, eax
        jz      .r
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        je      .inter
        RDF     allow_global_intrabc, 1
        mov     dword [r15 + AV2D.allow_local_intrabc], 1
        test    eax, eax
        jz      .drl
        RDF     allow_local_intrabc, 1
        jmp     .drl
.inter: mov     dword [r15 + AV2D.allow_global_intrabc], 0
        mov     dword [r15 + AV2D.allow_local_intrabc], 1
.drl:   mov     eax, [r15 + SH + SEQ.seq_max_bvp_drl_bits_minus_1]
        mov     [r15 + AV2D.max_bvp_drl_bits_minus_1], eax
        cmp     dword [r15 + SH + SEQ.allow_frame_max_bvp_drl_bits], 0
        je      .r
        RD      1                       ; change_bvp_drl
        test    eax, eax
        jz      .r
        mov     esi, 2
        call    br_ns
        cmp     eax, [r15 + SH + SEQ.seq_max_bvp_drl_bits_minus_1]
        jb      .s
        inc     eax
.s:     mov     [r15 + AV2D.max_bvp_drl_bits_minus_1], eax
.r:     ret

; frame_opfl_refine_type() (5.18.3.2)
frame_opfl_refine_type:
        mov     eax, [r15 + SH + SEQ.enable_opfl_refine]
        cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_AS_OUTPUT
        jne     .auto
        mov     ecx, REFINE_NONE
        cmp     dword [r15 + SH + SEQ.enable_tip_refinemv], 0
        je      .s1
        cmp     eax, REFINE_NONE
        je      .s1
        mov     ecx, REFINE_ALL
.s1:    mov     [r15 + AV2D.opfl_refine_type], ecx
        ret
.auto:  cmp     eax, REFINE_AUTO
        jne     .s
        RD      1
        cmp     eax, REFINE_SWITCHABLE
        je      .s
        RD      1
        mov     ecx, eax
        mov     eax, REFINE_NONE
        test    ecx, ecx
        jz      .s
        mov     eax, REFINE_ALL
.s:     mov     [r15 + AV2D.opfl_refine_type], eax
        ret

; read_delta_q() -> eax
read_delta_q:
        RD      1
        test    eax, eax
        jz      .r
        mov     esi, 7
        call    br_su
.r:     ret

; quantization_params() (5.18.6.1)
quantization_params:
        push    rbx
        mov     esi, 9
        cmp     dword [r15 + SH + SEQ.BitDepth], 8
        jne     .n
        mov     esi, 8
.n:     call    br_f
        mov     [r15 + AV2D.base_q_idx], eax
        xor     eax, eax
        mov     [r15 + AV2D.DeltaQYDc], eax
        mov     [r15 + AV2D.DeltaQUDc], eax
        mov     [r15 + AV2D.DeltaQUAc], eax
        mov     [r15 + AV2D.DeltaQVDc], eax
        mov     [r15 + AV2D.DeltaQVAc], eax
        xor     ebx, ebx                ; TipFrameMode != TIP_FRAME_AS_OUTPUT
        cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_AS_OUTPUT
        sete    bl
        xor     ebx, 1
        test    ebx, ebx
        jz      .uv
        cmp     dword [r15 + SH + SEQ.y_dc_delta_q_enabled], 0
        je      .uv
        call    read_delta_q
        mov     [r15 + AV2D.DeltaQYDc], eax
.uv:    cmp     dword [r15 + SH + SEQ.NumPlanes], 1
        jbe     .ret
        mov     eax, [r15 + SH + SEQ.uv_dc_delta_q_enabled]
        and     eax, ebx
        or      eax, [r15 + SH + SEQ.uv_ac_delta_q_enabled]
        jz      .ret
        xor     eax, eax
        cmp     dword [r15 + SH + SEQ.separate_uv_delta_q], 0
        je      .d
        RD      1
.d:     push    rax                     ; diff_uv_delta
        sub     rsp, 8
        test    ebx, ebx
        jz      .uac
        cmp     dword [r15 + SH + SEQ.uv_dc_delta_q_enabled], 0
        je      .uac
        call    read_delta_q
        mov     [r15 + AV2D.DeltaQUDc], eax
.uac:   cmp     dword [r15 + SH + SEQ.uv_ac_delta_q_enabled], 0
        je      .ueq
        call    read_delta_q
        mov     [r15 + AV2D.DeltaQUAc], eax
.ueq:   cmp     dword [r15 + SH + SEQ.equal_ac_dc_q], 0
        je      .diff
        mov     eax, [r15 + AV2D.DeltaQUAc]
        mov     [r15 + AV2D.DeltaQUDc], eax
.diff:  add     rsp, 8
        pop     rax
        test    eax, eax
        jz      .same
        test    ebx, ebx
        jz      .vac
        cmp     dword [r15 + SH + SEQ.uv_dc_delta_q_enabled], 0
        je      .vac
        call    read_delta_q
        mov     [r15 + AV2D.DeltaQVDc], eax
.vac:   cmp     dword [r15 + SH + SEQ.uv_ac_delta_q_enabled], 0
        je      .veq
        call    read_delta_q
        mov     [r15 + AV2D.DeltaQVAc], eax
.veq:   cmp     dword [r15 + SH + SEQ.equal_ac_dc_q], 0
        je      .ret
        mov     eax, [r15 + AV2D.DeltaQVAc]
        mov     [r15 + AV2D.DeltaQVDc], eax
        jmp     .ret
.same:  mov     eax, [r15 + AV2D.DeltaQUDc]
        mov     [r15 + AV2D.DeltaQVDc], eax
        mov     eax, [r15 + AV2D.DeltaQUAc]
        mov     [r15 + AV2D.DeltaQVAc], eax
.ret:   pop     rbx
        ret

; segmentation_params() (5.18.7.1)
segmentation_params:
        push    rbx
        push    r12
        push    r13
        RDF     segmentation_enabled, 1
        test    eax, eax
        jz      .off
        xor     ebx, ebx                ; haveSegParams
        xor     r12d, r12d              ; allowChange
        xor     r13d, r13d              ; mfhId
        mov     eax, [r15 + AV2D.cur_mfh_id]
        test    eax, eax
        jz      .seq
        imul    ecx, eax, MFH_SIZE
        cmp     dword [r15 + AV2D.mfh + rcx + MFH.mfh_seg_info_present_flag], 0
        je      .seq
        mov     edx, [r15 + AV2D.mfh + rcx + MFH.mfh_ext_seg_flag]
        cmp     edx, [r15 + SH + SEQ.enable_ext_seg]
        sete    bl
        mov     r12d, [r15 + AV2D.mfh + rcx + MFH.mfh_allow_seg_info_change]
        and     r12d, ebx
        mov     r13d, eax
        jmp     .reuse
.seq:   cmp     dword [r15 + SH + SEQ.seq_seg_info_present_flag], 0
        je      .reuse
        mov     ebx, 1
        mov     r12d, [r15 + SH + SEQ.seq_allow_seg_info_change]
.reuse: mov     eax, ebx
        test    r12d, r12d
        jz      .r1
        RD      1
.r1:    mov     [r15 + AV2D.reuse_seg_info], eax
        test    eax, eax
        jz      .read
        lea     rsi, [r15 + SH + SEQ.SeqFeatureEnabled]
        lea     rdx, [r15 + SH + SEQ.SeqFeatureData]
        test    r13d, r13d
        jz      .cp
        imul    ecx, r13d, MFH_SIZE
        lea     rsi, [r15 + AV2D.mfh + rcx + MFH.MfhFeatureEnabled]
        lea     rdx, [r15 + AV2D.mfh + rcx + MFH.MfhFeatureData]
.cp:    lea     rdi, [r15 + AV2D.FeatureEnabled]
        mov     ecx, MAX_SEGMENTS * SEG_LVL_MAX
        rep     movsb
        mov     rsi, rdx
        lea     rdi, [r15 + AV2D.FeatureData]
        mov     ecx, MAX_SEGMENTS * SEG_LVL_MAX
        rep     movsw
        jmp     .map
.read:  lea     rdi, [r15 + AV2D.FeatureEnabled]
        xor     eax, eax
        mov     ecx, MAX_SEGMENTS * SEG_LVL_MAX * 3
        rep     stosb
        mov     edi, [r15 + SH + SEQ.MaxSegments]
        lea     rsi, [r15 + AV2D.FeatureEnabled]
        lea     rdx, [r15 + AV2D.FeatureData]
        call    seg_info
.map:   cmp     dword [r15 + AV2D.DerivedPrimaryRefFrame], PRIMARY_REF_NONE
        jne     .rm
        mov     dword [r15 + AV2D.segmentation_update_map], 1
        mov     dword [r15 + AV2D.segmentation_temporal_update], 0
        jmp     .act
.rm:    RDF     segmentation_update_map, 1
        xor     ecx, ecx
        test    eax, eax
        jz      .tu
        cmp     dword [r15 + AV2D.FrameType], SWITCH_FRAME
        je      .tu
        RD      1
        mov     ecx, eax
.tu:    mov     [r15 + AV2D.segmentation_temporal_update], ecx
        jmp     .act
.off:   lea     rdi, [r15 + AV2D.FeatureEnabled]
        xor     eax, eax
        mov     ecx, MAX_SEGMENTS * SEG_LVL_MAX * 3
        rep     stosb
.act:   xor     eax, eax
        mov     [r15 + AV2D.SegIdPreSkip], eax
        mov     [r15 + AV2D.LastActiveSegId], eax
        xor     ecx, ecx                ; i
.ai:    cmp     ecx, [r15 + SH + SEQ.MaxSegments]
        jae     .ret
        xor     edx, edx                ; j
.aj:    lea     eax, [ecx + ecx * 2]
        add     eax, edx
        cmp     byte [r15 + AV2D.FeatureEnabled + rax], 0
        je      .an
        mov     [r15 + AV2D.LastActiveSegId], ecx
        cmp     edx, SEG_LVL_SKIP
        jb      .an
        mov     dword [r15 + AV2D.SegIdPreSkip], 1
.an:    inc     edx
        cmp     edx, SEG_LVL_MAX
        jb      .aj
        inc     ecx
        jmp     .ai
.ret:   pop     r13
        pop     r12
        pop     rbx
        ret

; uniform_eligible(edi = tileLog2, esi = sbNum) -> eax
uniform_eligible:
        mov     ecx, edi
        mov     r8d, 1
        shl     r8d, cl                 ; tileNum
        lea     eax, [esi + r8d - 1]
        shr     eax, cl                 ; tileWidth
        dec     r8d
        imul    r8d, eax
        mov     edx, esi
        sub     edx, r8d                ; lastTileWidth
        test    eax, eax
        setg    al
        test    edx, edx
        setg    dl
        and     al, dl
        movzx   eax, al
        ret

; tile_info() (5.18.7.2) -> eax status
tile_info:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        mov     ecx, [r15 + AV2D.SbSize]
        movzx   r8d, byte [av2_num_4x4_blocks_wide + rcx]
        movzx   ecx, byte [av2_mi_width_log2 + rcx]
        mov     eax, [r15 + AV2D.MiCols]
        lea     r12d, [eax + r8d - 1]
        shr     r12d, cl                ; sbCols
        mov     eax, [r15 + AV2D.MiRows]
        lea     r13d, [eax + r8d - 1]
        shr     r13d, cl                ; sbRows
        xor     ebx, ebx                ; reuse_tile_info
        cmp     dword [r15 + AV2D.IsBridge], 0
        jne     .chosen
        cmp     dword [r15 + SH + SEQ.seq_tile_info_present_flag], 0
        je      .chosen
        cmp     dword [r15 + SH + SEQ.SeqUniformTileSpacingFlag], 0
        je      .nu
        mov     edi, [r15 + SH + SEQ.SeqTileRowsLog2]
        mov     esi, r13d
        call    uniform_eligible
        test    eax, eax
        jz      .chosen
        mov     edi, [r15 + SH + SEQ.SeqTileColsLog2]
        mov     esi, r12d
        call    uniform_eligible
        test    eax, eax
        jz      .chosen
        jmp     .elig
.nu:    cmp     [r15 + SH + SEQ.SeqSbCols], r12d
        jne     .chosen
        cmp     [r15 + SH + SEQ.SeqSbRows], r13d
        jne     .chosen
.elig:  mov     ebx, 1
        cmp     dword [r15 + SH + SEQ.allow_tile_info_change], 0
        je      .chosen
        RD      1
        mov     ebx, eax
.chosen:
        mov     [r15 + AV2D.reuse_tile_info], ebx
        push    rbx
        mov     rbx, r15
        add     rbx, SH
        call    seq_sb_size
        pop     rbx
        mov     r14d, eax               ; seqSbSize
        test    ebx, ebx
        jz      .params
        ; reuse_tile_params()
        cmp     dword [r15 + SH + SEQ.SeqUniformTileSpacingFlag], 0
        je      .rnu
        movzx   eax, byte [av2_mi_width_log2 + r14]
        mov     [r15 + HP.tp_sbShift], eax
        mov     edi, [r15 + SH + SEQ.SeqTileColsLog2]
        mov     esi, [r15 + AV2D.MiCols]
        mov     edx, r14d
        lea     rcx, [r15 + HP.tp_sbColStarts]
        call    uniform_spacing
        mov     [r15 + HP.tp_tileCols], eax
        mov     edi, [r15 + SH + SEQ.SeqTileRowsLog2]
        mov     esi, [r15 + AV2D.MiRows]
        mov     edx, r14d
        lea     rcx, [r15 + HP.tp_sbRowStarts]
        call    uniform_spacing
        mov     [r15 + HP.tp_tileRows], eax
        jmp     .logs
.rnu:   mov     ecx, [r15 + AV2D.SbSize]
        movzx   eax, byte [av2_mi_width_log2 + rcx]
        mov     [r15 + HP.tp_sbShift], eax
        mov     eax, [r15 + SH + SEQ.SeqTileCols]
        mov     [r15 + HP.tp_tileCols], eax
        mov     eax, [r15 + SH + SEQ.SeqTileRows]
        mov     [r15 + HP.tp_tileRows], eax
        xor     ecx, ecx
.rc:    movzx   eax, word [r15 + SH + SEQ.SeqSbColStarts + rcx * 2]
        mov     [r15 + HP.tp_sbColStarts + rcx * 4], eax
        movzx   eax, word [r15 + SH + SEQ.SeqSbRowStarts + rcx * 2]
        mov     [r15 + HP.tp_sbRowStarts + rcx * 4], eax
        inc     ecx
        cmp     ecx, MAX_TILE_COLS
        jb      .rc
.logs:  mov     edi, 1
        mov     esi, [r15 + HP.tp_tileCols]
        call    av_tile_log2
        mov     [r15 + HP.tp_tileColsLog2], eax
        mov     edi, 1
        mov     esi, [r15 + HP.tp_tileRows]
        call    av_tile_log2
        mov     [r15 + HP.tp_tileRowsLog2], eax
        jmp     .set
.params:
        mov     eax, [r15 + SH + SEQ.seq_level_idx]
        mov     [r15 + HP.tp_level], eax
        mov     eax, [r15 + SH + SEQ.seq_tier]
        mov     [r15 + HP.tp_tier], eax
        mov     edi, [r15 + AV2D.FrameWidth]
        mov     esi, [r15 + AV2D.FrameHeight]
        mov     edx, r14d
        mov     ecx, [r15 + AV2D.SbSize]
        mov     r8d, [r15 + AV2D.IsBridge]
        call    tile_params
        test    eax, eax
        jnz     .ret
.set:   CHK     .fail
        mov     eax, [r15 + HP.tp_tileCols]
        mov     [r15 + AV2D.TileCols], eax
        mov     eax, [r15 + HP.tp_tileRows]
        mov     [r15 + AV2D.TileRows], eax
        mov     eax, [r15 + HP.tp_tileColsLog2]
        mov     [r15 + AV2D.TileColsLog2], eax
        mov     eax, [r15 + HP.tp_tileRowsLog2]
        mov     [r15 + AV2D.TileRowsLog2], eax
        mov     ecx, [r15 + HP.tp_sbShift]
        xor     edx, edx
.mc:    cmp     edx, [r15 + AV2D.TileCols]
        jae     .mcd
        mov     eax, [r15 + HP.tp_sbColStarts + rdx * 4]
        shl     eax, cl
        mov     [r15 + AV2D.MiColStarts + rdx * 4], eax
        inc     edx
        jmp     .mc
.mcd:   mov     eax, [r15 + AV2D.MiCols]
        mov     [r15 + AV2D.MiColStarts + rdx * 4], eax
        xor     edx, edx
.mr:    cmp     edx, [r15 + AV2D.TileRows]
        jae     .mrd
        mov     eax, [r15 + HP.tp_sbRowStarts + rdx * 4]
        shl     eax, cl
        mov     [r15 + AV2D.MiRowStarts + rdx * 4], eax
        inc     edx
        jmp     .mr
.mrd:   mov     eax, [r15 + AV2D.MiRows]
        mov     [r15 + AV2D.MiRowStarts + rdx * 4], eax
        mov     dword [r15 + AV2D.context_update_tile_id], 0
        mov     eax, [r15 + AV2D.TileCols]
        imul    eax, [r15 + AV2D.TileRows]
        mov     [r15 + AV2D.NumTiles], eax
        cmp     eax, 1
        jbe     .ok
        cmp     dword [r15 + AV2D.IsBridge], 0
        jne     .ok
        cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_AS_OUTPUT
        je      .ok
        cmp     dword [r15 + SH + SEQ.enable_avg_cdf], 0
        je      .cuti
        cmp     dword [r15 + SH + SEQ.avg_cdf_type], 0
        jne     .tsb
.cuti:  mov     esi, [r15 + AV2D.TileRowsLog2]
        add     esi, [r15 + AV2D.TileColsLog2]
        call    br_f
        mov     [r15 + AV2D.context_update_tile_id], eax
        cmp     eax, [r15 + AV2D.NumTiles]
        jae     .format
.tsb:   RD      2
        inc     eax
        mov     [r15 + AV2D.TileSizeBytes], eax
.ok:    CHK     .fail
        xor     eax, eax
        jmp     .ret
.format:
        mov     esi, AV2_EFORMAT
        call    br_fail
.fail:  mov     eax, [r15 + AV2D.br_err]
.ret:   add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; get_qindex(edi = ignoreDeltaQ, esi = segmentId) -> eax (7.14.2)
av2_get_qindex:
        cmp     dword [r15 + AV2D.segmentation_enabled], 0
        je      .noseg
        lea     ecx, [esi + esi * 2]
        cmp     byte [r15 + AV2D.FeatureEnabled + rcx + SEG_LVL_ALT_Q], 0
        je      .noseg
        movsx   edx, word [r15 + AV2D.FeatureData + rcx * 2 + SEG_LVL_ALT_Q * 2]
        mov     eax, [r15 + AV2D.base_q_idx]
        test    edi, edi
        jnz     .add
        cmp     dword [r15 + AV2D.delta_q_present], 0
        je      .add
        mov     eax, [r15 + AV2D.CurrentQIndex]
.add:   add     eax, edx
        jns     .hi
        xor     eax, eax
.hi:    cmp     eax, [r15 + SH + SEQ.MaxQ]
        jle     .r
        mov     eax, [r15 + SH + SEQ.MaxQ]
.r:     ret
.noseg: mov     eax, [r15 + AV2D.base_q_idx]
        test    edi, edi
        jnz     .r
        cmp     dword [r15 + AV2D.delta_q_present], 0
        je      .r
        mov     eax, [r15 + AV2D.CurrentQIndex]
        ret

; setup_qm_params() (5.18.6.2)
setup_qm_params:
        push    rbx
        push    r12
        sub     rsp, 8
        RDF     using_qmatrix, 1
        test    eax, eax
        jz      .r
        xor     eax, eax
        cmp     dword [r15 + AV2D.segmentation_enabled], 0
        je      .n
        RD      2
.n:     mov     [r15 + AV2D.pic_qm_num_minus_1], eax
        lea     r12d, [eax + 1]
        xor     ebx, ebx
.l:     RD      4
        mov     [r15 + AV2D.qm_y + rbx * 4], eax
        cmp     dword [r15 + SH + SEQ.NumPlanes], 1
        jbe     .nx
        RD      1                       ; qm_uv_same_as_y
        test    eax, eax
        jz      .u
        mov     eax, [r15 + AV2D.qm_y + rbx * 4]
        mov     [r15 + AV2D.qm_u + rbx * 4], eax
        mov     [r15 + AV2D.qm_v + rbx * 4], eax
        jmp     .nx
.u:     RD      4
        mov     [r15 + AV2D.qm_u + rbx * 4], eax
        mov     [r15 + AV2D.qm_v + rbx * 4], eax
        cmp     dword [r15 + SH + SEQ.separate_uv_delta_q], 0
        je      .nx
        RD      4
        mov     [r15 + AV2D.qm_v + rbx * 4], eax
.nx:    inc     ebx
        cmp     ebx, r12d
        jb      .l
.r:     add     rsp, 8
        pop     r12
        pop     rbx
        ret

; delta_q_params() (5.18.7.8)
delta_q_params:
        xor     eax, eax
        mov     [r15 + AV2D.delta_q_res], eax
        mov     [r15 + AV2D.delta_q_present], eax
        cmp     dword [r15 + AV2D.base_q_idx], 0
        je      .r
        RDF     delta_q_present, 1
        test    eax, eax
        jz      .r
        RDF     delta_q_res, 2
.r:     ret

; lossless arrays, qm_index and SegQMLevel (5.18.2 tail)
lossless_params:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     dword [r15 + AV2D.CodedLossless], 1
        mov     dword [r15 + AV2D.HasLosslessSegment], 0
        xor     ebx, ebx
.l:     cmp     ebx, [r15 + SH + SEQ.MaxSegments]
        jae     .tcq
        mov     edi, 1
        mov     esi, ebx
        call    av2_get_qindex
        xor     r12d, r12d
        test    eax, eax
        jnz     .ls
        cmp     dword [r15 + AV2D.delta_q_present], 0
        jne     .ls
        mov     eax, [r15 + AV2D.DeltaQYDc]
        add     eax, [r15 + SH + SEQ.BaseYDcDeltaQ]
        jg      .ls
        mov     eax, [r15 + AV2D.DeltaQUDc]
        add     eax, [r15 + SH + SEQ.BaseUVDcDeltaQ]
        jg      .ls
        mov     eax, [r15 + AV2D.DeltaQVDc]
        add     eax, [r15 + SH + SEQ.BaseUVDcDeltaQ]
        jg      .ls
        mov     eax, [r15 + AV2D.DeltaQUAc]
        add     eax, [r15 + SH + SEQ.BaseUVAcDeltaQ]
        jg      .ls
        mov     eax, [r15 + AV2D.DeltaQVAc]
        add     eax, [r15 + SH + SEQ.BaseUVAcDeltaQ]
        jg      .ls
        inc     r12d
.ls:    mov     [r15 + AV2D.LosslessArray + rbx], r12b
        test    r12d, r12d
        jz      .lossy
        mov     dword [r15 + AV2D.HasLosslessSegment], 1
        jmp     .qm
.lossy: mov     dword [r15 + AV2D.CodedLossless], 0
.qm:    cmp     dword [r15 + AV2D.using_qmatrix], 0
        je      .n
        mov     ecx, 15
        mov     edx, 15
        mov     r8d, 15
        test    r12d, r12d
        jnz     .sq
        mov     edi, [r15 + AV2D.pic_qm_num_minus_1]
        inc     edi
        call    av_ceil_log2
        RD      eax                     ; qm_index
        cmp     eax, [r15 + AV2D.pic_qm_num_minus_1]
        ja      .bad
        mov     ecx, [r15 + AV2D.qm_y + rax * 4]
        mov     edx, [r15 + AV2D.qm_u + rax * 4]
        mov     r8d, [r15 + AV2D.qm_v + rax * 4]
.sq:    mov     [r15 + AV2D.SegQMLevel + rbx], cl
        mov     [r15 + AV2D.SegQMLevel + rbx + MAX_SEGMENTS], dl
        mov     [r15 + AV2D.SegQMLevel + rbx + MAX_SEGMENTS * 2], r8b
.n:     inc     ebx
        jmp     .l
.bad:   mov     esi, AV2_EFORMAT
        call    br_fail
        jmp     .r
.tcq:   xor     eax, eax
        cmp     dword [r15 + AV2D.CodedLossless], 0
        jne     .t1
        mov     eax, [r15 + SH + SEQ.enable_tcq]
        cmp     dword [r15 + SH + SEQ.choose_tcq_per_frame], 0
        je      .t1
        RD      1
.t1:    mov     [r15 + AV2D.allow_tcq], eax
        xor     ecx, ecx
        cmp     dword [r15 + AV2D.CodedLossless], 0
        jne     .p1
        cmp     dword [r15 + SH + SEQ.enable_parity_hiding], 0
        je      .p1
        test    eax, eax
        jnz     .p1
        RD      1
        mov     ecx, eax
.p1:    mov     [r15 + AV2D.allow_parity_hiding], ecx
.r:     add     rsp, 8
        pop     r12
        pop     rbx
        ret

; deblocking_filter_params() (5.18.5.2)
deblocking_filter_params:
        push    rbx
        push    r12
        sub     rsp, 8
        xor     eax, eax
        lea     rdi, [r15 + AV2D.apply_deblocking_filter]
        mov     ecx, 8
        rep     stosd                   ; apply_deblocking_filter[4], DfDeltaQ[4]
        cmp     dword [r15 + AV2D.CodedLossless], 0
        jne     .r
        xor     eax, eax
        cmp     dword [r15 + SH + SEQ.enable_df_sub_pu], 0
        je      .sp
        cmp     dword [r15 + AV2D.FrameType], INTER_FRAME
        jne     .sp
        RD      1
.sp:    mov     [r15 + AV2D.allow_df_sub_pu], eax
        mov     eax, [r15 + AV2D.cur_mfh_id]
        imul    ebx, eax, MFH_SIZE
        lea     rbx, [r15 + AV2D.mfh + rbx]
        cmp     dword [rbx + MFH.mfh_deblocking_filter_update], 0
        je      .read
        mov     eax, [rbx + MFH.mfh_apply_deblocking_filter + 0]
        mov     [r15 + AV2D.apply_deblocking_filter + 0], eax
        mov     ecx, [rbx + MFH.mfh_apply_deblocking_filter + 4]
        mov     [r15 + AV2D.apply_deblocking_filter + 4], ecx
        cmp     dword [r15 + SH + SEQ.NumPlanes], 1
        jbe     .dq
        or      eax, ecx
        jz      .dq
        mov     eax, [rbx + MFH.mfh_apply_deblocking_filter + 8]
        mov     [r15 + AV2D.apply_deblocking_filter + 8], eax
        mov     eax, [rbx + MFH.mfh_apply_deblocking_filter + 12]
        mov     [r15 + AV2D.apply_deblocking_filter + 12], eax
        jmp     .dq
.read:  RDM     r15 + AV2D.apply_deblocking_filter + 0, 1
        RDM     r15 + AV2D.apply_deblocking_filter + 4, 1
        cmp     dword [r15 + SH + SEQ.NumPlanes], 1
        jbe     .dq
        mov     eax, [r15 + AV2D.apply_deblocking_filter + 0]
        or      eax, [r15 + AV2D.apply_deblocking_filter + 4]
        jz      .dq
        RDM     r15 + AV2D.apply_deblocking_filter + 8, 1
        RDM     r15 + AV2D.apply_deblocking_filter + 12, 1
.dq:    xor     ebx, ebx
.l:     xor     eax, eax
        cmp     dword [r15 + AV2D.apply_deblocking_filter + rbx * 4], 0
        je      .st
        RD      1                       ; df_delta_q_present
        test    eax, eax
        jz      .inf
        mov     r12d, [r15 + SH + SEQ.df_par_bits_minus_2]
        add     r12d, 2
        RD      r12d
        lea     ecx, [r12d - 1]
        mov     edx, 1
        shl     edx, cl
        sub     eax, edx
        jmp     .st
.inf:   cmp     ebx, 1
        jne     .st
        mov     eax, [r15 + AV2D.DfDeltaQ + 0]
.st:    mov     [r15 + AV2D.DfDeltaQ + rbx * 4], eax
        inc     ebx
        cmp     ebx, 4
        jb      .l
.r:     add     rsp, 8
        pop     r12
        pop     rbx
        ret

; gdf_params() (5.18.7.9)
gdf_params:
        mov     dword [r15 + AV2D.gdf_frame_enable], 0
        cmp     dword [r15 + AV2D.CodedLossless], 0
        jne     .r
        cmp     dword [r15 + SH + SEQ.enable_gdf], 0
        je      .r
        mov     eax, 1
        cmp     dword [r15 + SH + SEQ.single_picture_header_flag], 0
        jne     .e
        RD      1
.e:     mov     [r15 + AV2D.gdf_frame_enable], eax
        test    eax, eax
        jz      .r
        mov     ecx, [r15 + AV2D.SbSize]
        movzx   r8d, byte [av2_num_4x4_blocks_wide + rcx]
        shl     r8d, 2                  ; Block_Width[ SbSize ]
        mov     eax, r8d
        cmp     eax, GDF_MIN_SIZE
        jge     .m
        mov     eax, GDF_MIN_SIZE
.m:     cmp     dword [r15 + SH + SEQ.gdf_unit_matches_sb_size], 0
        je      .s64
        mov     eax, r8d
        jmp     .set
.s64:   cmp     ecx, BLOCK_64X64
        jne     .set
        xor     edx, edx
        xor     r9d, r9d
.oc:    cmp     r9d, [r15 + AV2D.TileCols]
        jae     .or
        or      edx, [r15 + AV2D.MiColStarts + r9 * 4]
        inc     r9d
        jmp     .oc
.or:    xor     r9d, r9d
.or2:   cmp     r9d, [r15 + AV2D.TileRows]
        jae     .oa
        or      edx, [r15 + AV2D.MiRowStarts + r9 * 4]
        inc     r9d
        jmp     .or2
.oa:    test    edx, 16
        jz      .set
        mov     eax, 64
.set:   mov     [r15 + AV2D.GdfBlkSize], eax
        xor     ecx, ecx
        mov     edx, [r15 + AV2D.MiCols]
        shl     edx, MI_SIZE_LOG2
        cmp     edx, eax
        jg      .pb
        mov     edx, [r15 + AV2D.MiRows]
        shl     edx, MI_SIZE_LOG2
        cmp     edx, eax
        jg      .pb
        cmp     dword [r15 + SH + SEQ.disable_loopfilters_across_tiles], 0
        je      .npb
        cmp     dword [r15 + AV2D.NumTiles], 1
        jbe     .npb
.pb:    RD      1
        mov     ecx, eax
.npb:   mov     [r15 + AV2D.gdf_per_block], ecx
        RDF     gdf_pic_qc_idx, 2
        RDF     gdf_pic_scale_idx, 2
        inc     eax
        mov     [r15 + AV2D.GdfPixScale], eax
.r:     ret

; cdef_params() (5.18.7.10)
cdef_params:
        push    rbx
        mov     dword [r15 + AV2D.cdef_frame_enable], 0
        cmp     dword [r15 + AV2D.CodedLossless], 0
        jne     .r
        cmp     dword [r15 + SH + SEQ.enable_cdef], 0
        je      .r
        mov     eax, 1
        cmp     dword [r15 + SH + SEQ.single_picture_header_flag], 0
        jne     .e
        RD      1
.e:     mov     [r15 + AV2D.cdef_frame_enable], eax
        test    eax, eax
        jz      .r
        RD      2
        add     eax, 3
        mov     [r15 + AV2D.CdefDamping], eax
        RD      3
        inc     eax
        mov     [r15 + AV2D.CdefStrengths], eax
        mov     eax, [r15 + SH + SEQ.CdefOnSkipTxfm]
        cmp     eax, CDEF_ON_SKIP_TXFM_ADAPTIVE
        jne     .ao
        RD      1
        jmp     .cs
.ao:    cmp     eax, CDEF_ON_SKIP_TXFM_ALWAYS_ON
        sete    al
        movzx   eax, al
.cs:    mov     [r15 + AV2D.cdef_on_skip_txfm_frame_enable], eax
        xor     ebx, ebx
.l:     cmp     ebx, [r15 + AV2D.CdefStrengths]
        jae     .r
        lea     rdi, [r15 + AV2D.cdef_y_pri_strength + rbx]
        call    cdef_strength_pair
        cmp     dword [r15 + SH + SEQ.NumPlanes], 1
        jbe     .n
        lea     rdi, [r15 + AV2D.cdef_uv_pri_strength + rbx]
        call    cdef_strength_pair
.n:     inc     ebx
        jmp     .l
.r:     pop     rbx
        ret

; *_pri_zero / *_pri_strength / *_sec_strength into rdi (pri), rdi+8 (sec)
cdef_strength_pair:
        push    rbx
        mov     rbx, rdi
        RD      1
        test    eax, eax
        jnz     .z
        RD      4
.z1:    mov     [rbx], al
        RD      2
        cmp     eax, 3
        jne     .s
        inc     eax
.s:     mov     [rbx + 8], al
        pop     rbx
        ret
.z:     xor     eax, eax
        jmp     .z1

; decode_subexp(edi = numSyms, esi = k) -> eax (5.18.9.5)
decode_subexp:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r12d, edi
        mov     r13d, esi
        xor     ebx, ebx                ; i
        xor     ebp, ebp                ; mk
.l:     mov     r14d, r13d              ; b2
        test    ebx, ebx
        jz      .b
        lea     r14d, [r13d + ebx - 1]
.b:     cmp     r14d, 30
        ja      .bad
        mov     ecx, r14d
        mov     eax, 1
        shl     eax, cl                 ; a
        lea     edx, [eax + eax * 2]
        add     edx, ebp
        cmp     r12d, edx
        jg      .more
        mov     esi, r12d
        sub     esi, ebp
        call    br_ns
        add     eax, ebp
        jmp     .r
.more:  push    rax
        RD      1
        pop     rcx
        test    eax, eax
        jz      .bits
        inc     ebx
        add     ebp, ecx
        jmp     .l
.bits:  RD      r14d
        add     eax, ebp
        jmp     .r
.bad:   mov     esi, AV2_EFORMAT
        call    br_fail
.r:     pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; decode_signed_subexp_with_ref(edi = low, esi = high, edx = r, ecx = k)
decode_signed_subexp_with_ref:
        push    rbx
        push    rbp
        push    r12
        mov     ebx, edi                ; low
        mov     ebp, esi
        sub     ebp, edi                ; mx
        mov     r12d, edx
        sub     r12d, edi               ; r - low
        mov     edi, ebp
        mov     esi, ecx
        call    decode_subexp           ; v
        mov     esi, eax
        lea     eax, [r12d + r12d]
        cmp     eax, ebp
        jg      .hi
        mov     edi, r12d
        call    av_inverse_recenter
        jmp     .r
.hi:    lea     edi, [ebp - 1]
        sub     edi, r12d
        call    av_inverse_recenter
        lea     edx, [ebp - 1]
        sub     edx, eax
        mov     eax, edx
.r:     add     eax, ebx
        pop     r12
        pop     rbp
        pop     rbx
        ret

; search_frame_filters(edi = plane, esi = target) -> eax numClasses,
; edx numRefFilters; AV2D.SffMatch* (5.20.10.6)
av2_search_frame_filters:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 16
        mov     [rsp + 0], edi
        mov     [rsp + 4], esi
        mov     r8d, [r15 + SH + SEQ.lr_tools_disable + (0 * 4 + RESTORE_PC_WIENER) * 4]
        xor     r9d, r9d                ; minPcWiener
        test    edi, edi
        jnz     .mp
        test    r8d, r8d
        jnz     .mp
        mov     r9d, 16
.mp:    mov     r12d, 1                 ; numClasses
        test    edi, edi
        jnz     .nc
        mov     r12d, [r15 + AV2D.NumFilterClasses]
.nc:    mov     eax, 64
        test    r8d, r8d
        jz      .mr
        mov     eax, 16
.mr:    sub     eax, r12d
        sub     eax, r9d
        mov     [rsp + 8], eax          ; maxRefFilters
        xor     r13d, r13d              ; numRefFilters
        mov     dword [r15 + AV2D.SffMatchIdx], 0
        mov     dword [r15 + AV2D.SffMatchCls], 0
        mov     [r15 + AV2D.SffMatchPlane], edi
        xor     ebx, ebx                ; ref
.rl:    cmp     ebx, [r15 + AV2D.NumTotalRefs]
        jae     .done
        cmp     dword [r15 + AV2D.FrameType], SWITCH_FRAME
        je      .rn
        cmp     dword [r15 + AV2D.OrderHints + rbx * 4], RESTRICTED_OH
        je      .rn
        mov     r14d, [r15 + AV2D.ref_frame_idx + rbx * 4]   ; idx
        REFP    rbp, ebp, r14d
        xor     ecx, ecx                ; check
.ck:    mov     eax, [rsp + 0]
        cmp     ecx, 1
        jb      .cp
        cmp     eax, 0
        je      .rn
        cmp     ecx, 2
        jae     .rn
        xor     eax, 3                  ; plane == 1 ? 2 : 1
.cp:    cmp     dword [rbp + REFS.RefFrameFiltersOn + rax * 4], 0
        je      .cn
        mov     r10d, 1                 ; numRefClasses
        cmp     dword [rsp + 0], 0
        jne     .rc
        mov     r10d, [rbp + REFS.RefNumFilterClasses]
.rc:    xor     r11d, r11d
.ci:    cmp     r11d, r10d
        jae     .cn
        cmp     r13d, [rsp + 8]
        jge     .cin
        lea     edx, [r13d + r12d]
        cmp     edx, [rsp + 4]
        jne     .cinc
        mov     [r15 + AV2D.SffMatchIdx], r14d
        mov     [r15 + AV2D.SffMatchCls], r11d
        mov     [r15 + AV2D.SffMatchPlane], eax
.cinc:  inc     r13d
.cin:   inc     r11d
        jmp     .ci
.cn:    inc     ecx
        jmp     .ck
.rn:    inc     ebx
        jmp     .rl
.done:  mov     eax, r12d
        mov     edx, r13d
        add     rsp, 16
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; fill_first_slot_of_bank_with_filter_match(edi = c, esi = plane, edx = m)
av2_fill_first_slot:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 16
        mov     r12d, edi               ; c
        mov     r13d, esi               ; plane
        mov     r14d, edx               ; m
        shl     esi, 4
        add     esi, edi                ; plane * 16 + c
        mov     dword [r15 + AV2D.WienerNsPtr + rsi * 4], 0
        mov     dword [r15 + AV2D.WienerNsBankSize + rsi * 4], 1
        mov     edi, r13d
        mov     esi, r14d
        call    av2_search_frame_filters
        mov     [rsp + 0], eax          ; numClasses
        mov     [rsp + 4], edx          ; numRefFilters
        mov     ebp, WIENER_NS_LUMA_COEFFS
        test    r13d, r13d
        jz      .nc
        mov     ebp, WIENER_NS_CHROMA_COEFFS
.nc:    xor     ebx, ebx                ; j
.l:     cmp     ebx, ebp
        jae     .done
        xor     eax, eax
        test    r14d, r14d
        jz      .st
        cmp     r14d, [rsp + 0]
        jae     .ref
        ; FrameLrWienerNs[ plane ][ m - 1 ][ j ]
        mov     eax, r13d
        shl     eax, 4
        lea     eax, [eax + r14d - 1]
        imul    eax, eax, WIENER_NS_CHROMA_COEFFS
        add     eax, ebx
        movsx   eax, word [r15 + AV2D.FrameLrWienerNs + rax * 2]
        jmp     .st
.ref:   mov     ecx, [rsp + 0]
        add     ecx, [rsp + 4]
        cmp     r14d, ecx
        jae     .pcw
        mov     eax, [r15 + AV2D.SffMatchIdx]
        REFP    rcx, ecx, eax
        mov     eax, [r15 + AV2D.SffMatchPlane]
        shl     eax, 4
        add     eax, [r15 + AV2D.SffMatchCls]
        imul    eax, eax, WIENER_NS_CHROMA_COEFFS
        add     eax, ebx
        movsx   eax, word [rcx + REFS.RefFrameLrWienerNs + rax * 2]
        jmp     .st
.pcw:   mov     edi, r14d
        sub     edi, [r15 + AV2D.NumFilterClasses]
        sub     edi, [rsp + 4]
        mov     esi, ebx
        call    get_translated_pc_wiener
.st:    ; RefLrWienerNs[ plane ][ c ][ 0 ][ j ]
        mov     ecx, r13d
        shl     ecx, 4
        add     ecx, r12d
        imul    ecx, ecx, LR_BANK_SIZE * WIENER_NS_CHROMA_COEFFS
        add     ecx, ebx
        mov     [r15 + AV2D.RefLrWienerNs + rcx * 2], ax
        inc     ebx
        jmp     .l
.done:  add     rsp, 16
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; get_translated_pc_wiener(edi = m, esi = j) -> eax
get_translated_pc_wiener:
        xor     eax, eax
        cmp     esi, 12
        jge     .r
        cmp     edi, 64
        jae     .r
        movzx   eax, byte [av2_shuffled_index + rdi]
        imul    eax, eax, PC_WIENER_COEFFS
        add     eax, esi
        movsx   eax, word [av2_pc_wiener_filters + rax * 2]
        ; Round2Signed( x, PC_WIENER_PREC_BITS - WIENER_NS_PREC_BITS ) with a
        ; zero shift is the identity
        assert PC_WIENER_PREC_BITS = WIENER_NS_PREC_BITS
        movsx   ecx, byte [av2_wiener_ns_taps_min + rsi]
        movzx   edx, byte [av2_wiener_ns_taps_k + rsi]
        cmp     eax, ecx
        jge     .h
        mov     eax, ecx
.h:     push    rcx
        mov     r8d, ecx
        mov     ecx, edx
        mov     edx, 1
        shl     edx, cl
        lea     edx, [r8d + edx - 1]
        pop     rcx
        cmp     eax, edx
        jle     .r
        mov     eax, edx
.r:     ret

; predict_group(rdi = counts rd[3]) -> eax
predict_group:
        xor     eax, eax
        mov     ecx, 1
.l:     mov     edx, [rdi + rcx * 4]
        cmp     edx, [rdi + rax * 4]
        jle     .n
        mov     eax, ecx
.n:     inc     ecx
        cmp     ecx, 2
        jbe     .l
        ret

; read_wienerns_filter( plane = edi, 0, 0, readFrameFilters = 1 ) (5.20.10.6)
read_wienerns_frame_filters:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 48
        mov     r12d, edi               ; plane
        mov     esi, -1
        call    av2_search_frame_filters
        mov     [rsp + 0], eax          ; numClasses
        mov     [rsp + 4], edx          ; numRefFilters
        mov     [r15 + HP.wn_groupCounts + 0], eax
        mov     [r15 + HP.wn_groupCounts + 4], edx
        xor     ecx, ecx
        test    r12d, r12d
        jnz     .g2
        cmp     dword [r15 + SH + SEQ.lr_tools_disable + (0 * 4 + RESTORE_PC_WIENER) * 4], 0
        jne     .g2
        mov     ecx, 64
        sub     ecx, eax
        sub     ecx, edx
.g2:    mov     [r15 + HP.wn_groupCounts + 8], ecx
        xor     ecx, ecx
        mov     [r15 + HP.wn_groupHits + 0], ecx
        mov     [r15 + HP.wn_groupHits + 4], ecx
        mov     [r15 + HP.wn_groupHits + 8], ecx
        mov     [r15 + HP.wn_groupBase + 0], ecx
        mov     [r15 + HP.wn_groupBase + 4], eax
        add     eax, edx
        mov     [r15 + HP.wn_groupBase + 8], eax
        xor     ebx, ebx                ; c
.cl:    cmp     ebx, [rsp + 0]
        jae     .merged
        lea     eax, [ebx + 1]
        mov     [r15 + HP.wn_groupCounts + 0], eax
        test    ebx, ebx
        jnz     .ph
        mov     eax, 1
        cmp     dword [r15 + HP.wn_groupCounts + 4], 2
        jg      .pg
        lea     rdi, [r15 + HP.wn_groupCounts]
        call    predict_group
        jmp     .pg
.ph:    lea     rdi, [r15 + HP.wn_groupHits]
        call    predict_group
.pg:    mov     r13d, eax               ; predGroup
        xor     r14d, r14d              ; numZeros
        xor     ebp, ebp                ; altGroup
        xor     ecx, ecx
.zl:    cmp     ecx, r13d
        je      .zn
        cmp     dword [r15 + HP.wn_groupCounts + rcx * 4], 0
        jne     .za
        inc     r14d
        jmp     .zn
.za:    mov     ebp, ecx
.zn:    inc     ecx
        cmp     ecx, 3
        jb      .zl
        mov     eax, r13d               ; group = predGroup
        cmp     r14d, 2
        je      .grp
        RD      1                       ; use_alt_group
        test    eax, eax
        mov     eax, r13d
        jz      .grp
        mov     eax, ebp
        cmp     r14d, 1
        je      .grp
        RD      1                       ; group_bit
        cmp     r13d, eax
        jg      .grp
        inc     eax
.grp:   mov     r14d, eax               ; group
        mov     ecx, [r15 + HP.wn_groupCounts + rax * 4]      ; n
        mov     edi, [r15 + HP.wn_groupBase + rax * 4]
        mov     eax, edi
        cmp     ecx, 1
        je      .mi
        lea     esi, [edi + ecx]
        mov     edx, ecx
        shr     edx, 1
        add     edx, edi
        mov     ecx, 4
        call    decode_signed_subexp_with_ref
.mi:    mov     [r15 + HP.wn_matchIndices + rbx * 4], eax
        inc     dword [r15 + HP.wn_groupHits + r14 * 4]
        inc     ebx
        jmp     .cl
.merged:
        xor     ebx, ebx
.ml:    cmp     ebx, [rsp + 0]
        jae     .coef
        RD      1
        mov     [r15 + HP.wn_merged + rbx * 4], eax
        inc     ebx
        jmp     .ml
.coef:  xor     ebx, ebx                ; c
.cc:    cmp     ebx, [rsp + 0]
        jae     .done
        CHK     .done
        mov     edi, ebx
        mov     esi, r12d
        mov     edx, [r15 + HP.wn_matchIndices + rbx * 4]
        call    av2_fill_first_slot
        mov     eax, r12d
        shl     eax, 4
        add     eax, ebx
        mov     [rsp + 8], eax          ; plane * 16 + c
        mov     dword [rsp + 12], 0     ; subset
        mov     dword [rsp + 16], 0     ; wiener_ns_uv_sym
        cmp     dword [r15 + HP.wn_merged + rbx * 4], 0
        je      .nm
        cmp     dword [r15 + AV2D.WienerNsBankSize + rax * 4], 0
        jne     .taps
        mov     dword [r15 + AV2D.WienerNsBankSize + rax * 4], 1
        jmp     .taps
.nm:    mov     ecx, [r15 + AV2D.WienerNsBankSize + rax * 4]
        cmp     ecx, LR_BANK_SIZE
        jae     .wrap
        mov     [r15 + AV2D.WienerNsPtr + rax * 4], ecx
        inc     dword [r15 + AV2D.WienerNsBankSize + rax * 4]
        jmp     .len
.wrap:  mov     ecx, [r15 + AV2D.WienerNsPtr + rax * 4]
        inc     ecx
        and     ecx, LR_BANK_SIZE - 1
        mov     [r15 + AV2D.WienerNsPtr + rax * 4], ecx
.len:   mov     ebp, 3                  ; numSubsets - 1
        test    r12d, r12d
        jz      .ll
        mov     ebp, 2
.ll:    cmp     [rsp + 12], ebp
        jae     .sym
        RD      1                       ; wiener_ns_length
        test    eax, eax
        jz      .sym
        inc     dword [rsp + 12]
        jmp     .ll
.sym:   test    r12d, r12d
        jz      .taps
        cmp     dword [rsp + 12], 0
        je      .taps
        RD      1
        mov     [rsp + 16], eax
.taps:  mov     ebp, WIENER_NS_LUMA_COEFFS
        xor     r13d, r13d              ; plane != 0
        test    r12d, r12d
        jz      .tl
        mov     ebp, WIENER_NS_CHROMA_COEFFS
        mov     r13d, 1
.tl:    xor     r14d, r14d              ; j
.tj:    cmp     r14d, ebp
        jae     .tn
        mov     eax, r13d
        imul    eax, eax, WIENER_NS_CHROMA_COEFFS
        add     eax, r14d
        movsx   edi, byte [av2_wiener_ns_taps_min + rax]      ; min
        movzx   ecx, byte [av2_wiener_ns_taps_k + rax]        ; k
        mov     eax, [rsp + 8]
        imul    eax, eax, LR_BANK_SIZE * WIENER_NS_CHROMA_COEFFS
        add     eax, r14d
        movsx   edx, word [r15 + AV2D.RefLrWienerNs + rax * 2]  ; v (refBank 0)
        mov     eax, edx
        cmp     dword [r15 + HP.wn_merged + rbx * 4], 0
        jne     .tv
        mov     eax, r13d
        shl     eax, 2
        add     eax, [rsp + 12]
        imul    eax, eax, WIENER_NS_CHROMA_COEFFS
        add     eax, r14d
        movzx   r8d, byte [av2_wiener_ns_taps_present + rax]
        xor     eax, eax
        test    r8d, r8d
        jz      .tv
        mov     esi, 1
        shl     esi, cl
        add     esi, edi                ; min + (1 << k)
        sub     ecx, 3
        call    decode_signed_subexp_with_ref
.tv:    mov     ecx, [rsp + 8]
        imul    ecx, ecx, WIENER_NS_CHROMA_COEFFS
        add     ecx, r14d
        mov     [r15 + AV2D.FrameLrWienerNs + rcx * 2], ax
        cmp     dword [r15 + HP.wn_merged + rbx * 4], 0
        jne     .tjn
        test    r12d, r12d
        jz      .tjn
        cmp     r14d, WIENER_NS_SHORT_COEFFS
        jb      .tjn
        cmp     dword [rsp + 16], 0
        je      .tjn
        mov     [r15 + AV2D.FrameLrWienerNs + rcx * 2 + 2], ax
        inc     r14d
.tjn:   inc     r14d
        jmp     .tj
.tn:    inc     ebx
        jmp     .cc
.done:  add     rsp, 48
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; lr_params() (5.18.7.11)
lr_params:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 48
        xor     eax, eax
        lea     rdi, [r15 + AV2D.FrameRestorationType]
        mov     ecx, 3
        rep     stosd
        lea     rdi, [r15 + AV2D.frame_filters_on]
        mov     ecx, 6                  ; frame_filters_on[3], temporal_pred_flag[3]
        rep     stosd
        mov     [r15 + AV2D.UsesLr], eax
        mov     dword [r15 + AV2D.LoopRestorationSize], RESTORATION_TILESIZE_MAX shr 3
        mov     ecx, [r15 + SH + SEQ.SubsamplingX]
        cmp     ecx, [r15 + SH + SEQ.SubsamplingY]
        jge     .mx
        mov     ecx, [r15 + SH + SEQ.SubsamplingY]
.mx:    mov     [rsp + 40], ecx         ; Max(SubsamplingX, SubsamplingY)
        mov     eax, RESTORATION_TILESIZE_MAX
        add     ecx, 3
        shr     eax, cl
        mov     [r15 + AV2D.LoopRestorationSize + 4], eax
        mov     [r15 + AV2D.LoopRestorationSize + 8], eax
        cmp     dword [r15 + AV2D.CodedLossless], 0
        jne     .ret
        cmp     dword [r15 + SH + SEQ.enable_restoration], 0
        je      .ret
        mov     dword [rsp + 0], 0      ; usesLumaLr
        mov     dword [rsp + 4], 0      ; usesChromaLr
        xor     r12d, r12d              ; plane
.pl:    cmp     r12d, [r15 + SH + SEQ.NumPlanes]
        jae     .sizes
        ; indexToTool at rsp + 16..
        mov     dword [rsp + 16], RESTORE_NONE
        mov     ebx, 1                  ; toolsCount
        xor     ecx, ecx
        test    r12d, r12d
        setnz   cl
        shl     ecx, 2
        mov     edx, 1
.it:    cmp     edx, RESTORE_SWITCHABLE_TYPES
        jae     .itd
        lea     eax, [ecx + edx]
        cmp     dword [r15 + SH + SEQ.lr_tools_disable + rax * 4], 0
        jne     .itn
        mov     [rsp + 16 + rbx * 4], edx
        inc     ebx
.itn:   inc     edx
        jmp     .it
.itd:   mov     dword [rsp + 16 + rbx * 4], RESTORE_SWITCHABLE
        xor     esi, esi
        cmp     ebx, 2
        seta    sil
        add     esi, ebx
        call    br_ns                   ; tool_index
        mov     eax, [rsp + 16 + rax * 4]
        mov     [r15 + AV2D.FrameRestorationType + r12 * 4], eax
        mov     r13d, eax               ; r
        cmp     eax, RESTORE_NONE
        je      .nolr
        mov     ecx, 4
        test    r12d, r12d
        jz      .ul
        mov     dword [rsp + 4], 1
        jmp     .nolr
.ul:    mov     dword [rsp + 0], 1
.nolr:  test    r12d, r12d
        jnz     .ff
        mov     dword [r15 + AV2D.NumFilterClasses], 1
.ff:    cmp     r13d, RESTORE_WIENER_NONSEP
        je      .ffr
        cmp     r13d, RESTORE_SWITCHABLE
        jne     .pn
.ffr:   RD      1
        mov     [r15 + AV2D.frame_filters_on + r12 * 4], eax
        test    eax, eax
        jz      .pn
        mov     r14d, [r15 + AV2D.NumTotalRefs]         ; numRefFrames
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        jne     .nr0
        cmp     dword [r15 + AV2D.FrameType], SWITCH_FRAME
        jne     .nr
.nr0:   xor     r14d, r14d
.nr:    test    r14d, r14d
        jz      .tp
        RD      1
        mov     [r15 + AV2D.temporal_pred_flag + r12 * 4], eax
.tp:    xor     ebp, ebp                ; rst_ref_pic_idx
        cmp     dword [r15 + AV2D.temporal_pred_flag + r12 * 4], 0
        je      .pc
        cmp     r14d, 1
        jbe     .tpr
        mov     edi, r14d
        call    av_ceil_log2
        RD      eax
        mov     ebp, eax
        cmp     ebp, r14d
        jae     .format
.tpr:   mov     eax, [r15 + AV2D.ref_frame_idx + rbp * 4]       ; refIdx
        REFP    rbp, ebp, eax
        mov     ecx, r12d               ; refPlane
        test    r12d, r12d
        jz      .rp
        cmp     dword [rbp + REFS.RefFrameFiltersOn + r12 * 4], 0
        jne     .rp
        xor     ecx, 3
        jmp     .cpy
.rp:    test    r12d, r12d
        jnz     .cpy
        mov     eax, [rbp + REFS.RefNumFilterClasses]
        mov     [r15 + AV2D.NumFilterClasses], eax
.cpy:   imul    esi, ecx, WIENER_NS_CLASSES * WIENER_NS_CHROMA_COEFFS * 2
        lea     rsi, [rbp + REFS.RefFrameLrWienerNs + rsi]
        imul    edi, r12d, WIENER_NS_CLASSES * WIENER_NS_CHROMA_COEFFS * 2
        lea     rdi, [r15 + AV2D.FrameLrWienerNs + rdi]
        mov     ecx, WIENER_NS_CLASSES * WIENER_NS_CHROMA_COEFFS
        rep     movsw
.pc:    test    r12d, r12d
        jnz     .pn
        cmp     dword [r15 + AV2D.temporal_pred_flag], 0
        je      .nfc
        mov     eax, [r15 + AV2D.NumFilterClasses]
        cmp     eax, 16
        ja      .format
        movzx   eax, byte [encode_num_filter_classes + rax]
        jmp     .nfs
.nfc:   RD      3
        movzx   ecx, byte [decode_num_filter_classes + rax]
        mov     [r15 + AV2D.NumFilterClasses], ecx
.nfs:   mov     [r15 + AV2D.num_filter_classes_idx], eax
        mov     ecx, [r15 + AV2D.base_q_idx]           ; get_filter_set_index
        xor     edx, edx
        cmp     ecx, 130
        jl      .fsi
        inc     edx
        cmp     ecx, 190
        jl      .fsi
        inc     edx
        cmp     ecx, 220
        jl      .fsi
        inc     edx
.fsi:   lea     eax, [edx * 8 + eax]
        mov     [r15 + AV2D.SubclassLookup], eax
.pn:    inc     r12d
        jmp     .pl
.sizes: mov     eax, [rsp + 0]
        or      eax, [rsp + 4]
        mov     [r15 + AV2D.UsesLr], eax
        cmp     dword [rsp + 0], 0
        je      .chr
        call    lr_unit_shift
        mov     eax, RESTORATION_TILESIZE_MAX
        shr     eax, cl
        mov     [r15 + AV2D.LoopRestorationSize], eax
.chr:   cmp     dword [rsp + 4], 0
        je      .c2
        call    lr_unit_shift
        mov     eax, RESTORATION_TILESIZE_MAX
        mov     edx, ecx
        mov     ecx, [rsp + 40]
        shr     eax, cl
        mov     ecx, edx
        shr     eax, cl
        mov     [r15 + AV2D.LoopRestorationSize + 4], eax
.c2:    mov     eax, [r15 + AV2D.LoopRestorationSize + 4]
        mov     [r15 + AV2D.LoopRestorationSize + 8], eax
        xor     r12d, r12d
.wf:    cmp     r12d, [r15 + SH + SEQ.NumPlanes]
        jae     .ret
        CHK     .ret
        cmp     dword [r15 + AV2D.frame_filters_on + r12 * 4], 0
        je      .wn
        cmp     dword [r15 + AV2D.temporal_pred_flag + r12 * 4], 0
        jne     .wn
        mov     edi, r12d
        call    read_wienerns_frame_filters
.wn:    inc     r12d
        jmp     .wf
.format:
        mov     esi, AV2_EFORMAT
        call    br_fail
.ret:   add     rsp, 48
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; *_use_half_size / *_use_max_size / *_use_quarter_size -> ecx = shift
lr_unit_shift:
        RD      1
        mov     ecx, 1
        test    eax, eax
        jnz     .r
        xor     ecx, ecx
        cmp     dword [r15 + AV2D.SbSize], BLOCK_256X256
        je      .r
        RD      1
        xor     ecx, ecx
        test    eax, eax
        jnz     .r
        mov     ecx, 2
        cmp     dword [r15 + AV2D.SbSize], BLOCK_128X128
        je      .r
        RD      1
        mov     ecx, 3
        sub     ecx, eax
.r:     ret

; ccso_params() (5.18.7.12)
ccso_params:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 16
        xor     ecx, ecx
.z:     imul    eax, ecx, CCSOP_SIZE
        mov     byte [r15 + AV2D.ccso + rax + CCSOP.ccso_planes], 0
        inc     ecx
        cmp     ecx, 3
        jb      .z
        mov     dword [r15 + AV2D.ccso_frame_flag], 0
        cmp     dword [r15 + AV2D.CodedLossless], 0
        jne     .ret
        cmp     dword [r15 + SH + SEQ.enable_ccso], 0
        je      .ret
        xor     edx, edx
        xor     ecx, ecx
.oc:    cmp     ecx, [r15 + AV2D.TileCols]
        jae     .or
        or      edx, [r15 + AV2D.MiColStarts + rcx * 4]
        inc     ecx
        jmp     .oc
.or:    xor     ecx, ecx
.or2:   cmp     ecx, [r15 + AV2D.TileRows]
        jae     .oa
        or      edx, [r15 + AV2D.MiRowStarts + rcx * 4]
        inc     ecx
        jmp     .or2
.oa:    cmp     dword [r15 + SH + SEQ.ccso_unit_matches_sb_size], 0
        je      .a63
        mov     ecx, [r15 + AV2D.SbSize]
        movzx   eax, byte [av2_mi_width_log2 + rcx]
        add     eax, MI_SIZE_LOG2
        jmp     .ls
.a63:   mov     eax, 8
        test    edx, 63
        jz      .ls
        mov     eax, 7
        test    edx, 31
        jz      .ls
        mov     eax, 6
.ls:    mov     [r15 + AV2D.CcsoLumaSizeLog2], eax
        mov     eax, 1
        cmp     dword [r15 + SH + SEQ.single_picture_header_flag], 0
        jne     .ff
        RD      1
.ff:    mov     [r15 + AV2D.ccso_frame_flag], eax
        test    eax, eax
        jz      .ret
        xor     r12d, r12d              ; plane
.pl:    cmp     r12d, [r15 + SH + SEQ.NumPlanes]
        jae     .ret
        CHK     .ret
        imul    ebx, r12d, CCSOP_SIZE
        lea     rbx, [r15 + AV2D.ccso + rbx]
        xor     eax, eax
        mov     [r15 + AV2D.reuse_ccso + r12 * 4], eax
        mov     [r15 + AV2D.sb_reuse_ccso + r12 * 4], eax
        RD      1
        mov     [rbx + CCSOP.ccso_planes], al
        test    eax, eax
        jz      .pn
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        jne     .nore
        cmp     dword [r15 + AV2D.FrameType], SWITCH_FRAME
        je      .nore
        RDM     r15 + AV2D.reuse_ccso + r12 * 4, 1
        RDM     r15 + AV2D.sb_reuse_ccso + r12 * 4, 1
        mov     eax, [r15 + AV2D.reuse_ccso + r12 * 4]
        or      eax, [r15 + AV2D.sb_reuse_ccso + r12 * 4]
        jz      .nore
        mov     edi, [r15 + AV2D.NumTotalRefs]
        call    av_ceil_log2
        RD      eax
        cmp     eax, [r15 + AV2D.NumTotalRefs]
        jae     .format
        mov     [r15 + AV2D.ccso_ref_idx + r12 * 4], eax
        mov     eax, [r15 + AV2D.ref_frame_idx + rax * 4]
        ; load_ccso_params( idx, plane ), CcsoLumaSizeLog2 kept
        REFP    rsi, esi, eax
        imul    eax, r12d, CCSOP_SIZE
        lea     rsi, [rsi + REFS.ccso + rax]
        mov     rdi, rbx
        mov     ecx, CCSOP_SIZE
        rep     movsb
.nore:  cmp     dword [r15 + AV2D.reuse_ccso + r12 * 4], 0
        jne     .pn
        RD      1
        mov     [rbx + CCSOP.ccso_bo_only], al
        RD      2
        mov     [rbx + CCSOP.ccso_scale_idx], al
        mov     byte [rbx + CCSOP.ccso_quant_idx], 0
        mov     byte [rbx + CCSOP.ccso_ext_filter], 0
        mov     byte [rbx + CCSOP.ccso_edge_clf], 0
        cmp     byte [rbx + CCSOP.ccso_bo_only], 0
        jne     .band
        RD      2
        mov     [rbx + CCSOP.ccso_quant_idx], al
        RD      3
        mov     [rbx + CCSOP.ccso_ext_filter], al
        movzx   eax, byte [rbx + CCSOP.ccso_scale_idx]
        shl     eax, 2
        movzx   ecx, byte [rbx + CCSOP.ccso_quant_idx]
        add     eax, ecx
        cmp     word [av2_ccso_quant_sz + rax * 2], 0
        je      .band
        RD      1
        mov     [rbx + CCSOP.ccso_edge_clf], al
.band:  movzx   esi, byte [rbx + CCSOP.ccso_bo_only]
        add     esi, 2
        call    br_f
        mov     [rbx + CCSOP.ccso_max_band_log2], al
        mov     ecx, eax
        mov     r13d, 1
        shl     r13d, cl                ; maxBand
        cmp     r13d, CCSO_BAND_NUM
        ja      .format
        mov     r14d, 1                 ; maxEdgeInterval
        cmp     byte [rbx + CCSOP.ccso_bo_only], 0
        jne     .mei
        movzx   eax, byte [rbx + CCSOP.ccso_edge_clf]
        mov     r14d, CCSO_INPUT_INTERVAL
        sub     r14d, eax
.mei:   movzx   eax, byte [rbx + CCSOP.ccso_scale_idx]
        inc     eax
        mov     [rsp + 0], eax
        xor     ebp, ebp                ; d0
.d0:    cmp     ebp, r14d
        jae     .pn
        mov     dword [rsp + 4], 0      ; d1
.d1:    cmp     [rsp + 4], r14d
        jae     .d0n
        mov     dword [rsp + 8], 0      ; band
.bl:    cmp     [rsp + 8], r13d
        jae     .d1n
        mov     esi, 7
        call    br_tu
        movsx   eax, byte [av2_ccso_offset + rax]
        imul    eax, [rsp + 0]
        mov     ecx, [rsp + 8]
        lea     ecx, [ecx + ecx * 2]
        add     ecx, ebp
        lea     ecx, [ecx + ecx * 2]
        add     ecx, [rsp + 4]
        mov     [rbx + CCSOP.CcsoFilterOffset + rcx * 2], ax
        inc     dword [rsp + 8]
        jmp     .bl
.d1n:   inc     dword [rsp + 4]
        jmp     .d1
.d0n:   inc     ebp
        jmp     .d0
.pn:    inc     r12d
        jmp     .pl
.format:
        mov     esi, AV2_EFORMAT
        call    br_fail
.ret:   add     rsp, 16
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; read_tx_mode(), frame_reference_mode(), skip_mode_params() (5.18.8)
tx_ref_skip_modes:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     eax, ONLY_4X4
        cmp     dword [r15 + AV2D.CodedLossless], 0
        jne     .tm
        RD      1
        add     eax, TX_MODE_LARGEST
.tm:    mov     [r15 + AV2D.TxMode], eax
        xor     eax, eax
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        jne     .rs
        RD      1
.rs:    mov     [r15 + AV2D.reference_select], eax
        ; skip_mode_params()
        xor     eax, eax
        mov     [r15 + AV2D.skip_mode_present], eax
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        jne     .r
        cmp     dword [r15 + AV2D.FrameType], SWITCH_FRAME
        je      .r
        mov     dword [r15 + AV2D.SkipModeFrame], 0
        xor     eax, eax
        cmp     dword [r15 + AV2D.NumTotalRefs], 1
        seta    al
        mov     [r15 + AV2D.SkipModeFrame + 4], eax
        test    eax, eax
        jz      .smp
        xor     edi, edi
        call    ref_order_hint_of
        mov     esi, eax
        mov     edi, [r15 + AV2D.OrderHint]
        call    av2_get_relative_dist
        mov     ebx, eax
        neg     ebx
        cmovs   ebx, eax                ; curToRef0
        mov     edi, 1
        call    ref_order_hint_of
        mov     esi, eax
        mov     edi, [r15 + AV2D.OrderHint]
        call    av2_get_relative_dist
        mov     r12d, eax
        neg     r12d
        cmovs   r12d, eax               ; curToRef1
        cmp     dword [r15 + AV2D.OrderHints + 0], RESTRICTED_OH
        jne     .o1
        xor     ebx, ebx
.o1:    cmp     dword [r15 + AV2D.OrderHints + 4], RESTRICTED_OH
        jne     .o2
        xor     r12d, r12d
.o2:    sub     ebx, r12d
        mov     eax, ebx
        neg     eax
        cmovs   eax, ebx
        cmp     eax, 1
        jle     .smp
        mov     dword [r15 + AV2D.SkipModeFrame + 4], 0
.smp:   RDF     skip_mode_present, 1
.r:     add     rsp, 8
        pop     r12
        pop     rbx
        ret

; scale_warp_model(HP.gm_base, ebx = baseDistance, edi = dist) -> HP.gm_scaled
scale_warp_model:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     ebp, edi
        test    ebx, ebx
        jnz     .s
        lea     rdi, [r15 + HP.gm_scaled]
        call    default_warp
        jmp     .r
.s:     jns     .p
        neg     ebx
        neg     ebp
.p:     movsxd  rdi, ebx
        call    av2_resolve_divisor
        mov     r13d, eax               ; divShift
        movsxd  r14, edx                ; divFactor
        xor     r12d, r12d
.l:     mov     eax, [r15 + HP.gm_base + r12 * 4]
        sub     eax, [av2_default_warp_params + r12 * 4]
        cmp     eax, -((1 shl 22) - 1)
        jge     .c1
        mov     eax, -((1 shl 22) - 1)
.c1:    cmp     eax, (1 shl 22) - 1
        jle     .c2
        mov     eax, (1 shl 22) - 1
.c2:    movsxd  rax, eax
        imul    rax, r14
        mov     ecx, r13d
        call    round2signed            ; scaled
        movsxd  rcx, ebp
        imul    rax, rcx
        mov     ecx, GM_ALPHA_PREC_DIFF
        mov     edx, GM_ALPHA_MAX
        cmp     r12d, 2
        jae     .ps
        mov     ecx, GM_TRANS_PREC_DIFF
        mov     edx, GM_TRANS_MAX
.ps:    push    rcx
        push    rdx
        call    round2signed
        pop     rdx
        pop     rcx
        mov     r8, rdx
        neg     r8
        cmp     rax, r8
        jge     .c3
        mov     rax, r8
.c3:    cmp     rax, rdx
        jle     .c4
        mov     rax, rdx
.c4:    shl     eax, cl
        add     eax, [av2_default_warp_params + r12 * 4]
        mov     [r15 + HP.gm_scaled + r12 * 4], eax
        inc     r12d
        cmp     r12d, 6
        jb      .l
.r:     pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; read_global_param(edi = ref, esi = idx) (5.18.9.2)
read_global_param:
        push    rbx
        push    rbp
        push    r12
        lea     ebx, [edi + edi * 2]
        add     ebx, ebx
        add     ebx, esi                ; ref * 6 + idx
        mov     ebp, GM_ALPHA_PREC_BITS
        mov     r12d, GM_ALPHA_MAX
        cmp     esi, 2
        jae     .a
        mov     ebp, GM_TRANS_PREC_BITS
        mov     r12d, GM_TRANS_MAX
.a:     mov     eax, esi
        xor     edx, edx
        mov     ecx, 3
        div     ecx
        mov     r8d, 0                  ; round
        mov     r9d, 0                  ; sub
        cmp     edx, 2
        jne     .b
        mov     r8d, 1 shl WARPEDMODEL_PREC_BITS
        mov     ecx, ebp
        mov     r9d, 1
        shl     r9d, cl
.b:     push    r8
        mov     ecx, WARPEDMODEL_PREC_BITS
        sub     ecx, ebp                ; precDiff
        mov     ebp, ecx
        mov     edx, [r15 + AV2D.PrevGmParams + rbx * 4]
        sar     edx, cl
        sub     edx, r9d                ; r
        mov     edi, r12d
        neg     edi
        lea     esi, [r12d + 1]
        mov     ecx, 3
        call    decode_signed_subexp_with_ref
        mov     ecx, ebp
        shl     eax, cl
        pop     r8
        add     eax, r8d
        mov     [r15 + AV2D.gm_params + rbx * 4], eax
        pop     r12
        pop     rbp
        pop     rbx
        ret

; global_motion_params() (5.18.9.1)
global_motion_params:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        xor     ebx, ebx
.def:   mov     dword [r15 + AV2D.GmType + rbx * 4], IDENTITY
        imul    edi, ebx, 24
        lea     rdi, [r15 + AV2D.gm_params + rdi]
        call    default_warp
        inc     ebx
        cmp     ebx, REFS_PER_FRAME
        jb      .def
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        jne     .r
        cmp     dword [r15 + SH + SEQ.enable_global_motion], 0
        je      .r
        RD      1                       ; use_global_motion
        test    eax, eax
        jz      .r
        lea     rdi, [r15 + HP.gm_base]
        call    default_warp
        mov     r13d, 1                 ; baseDistance
        mov     eax, [r15 + AV2D.NumTotalRefs]
        cmp     dword [r15 + AV2D.FrameType], SWITCH_FRAME
        je      .our
        lea     esi, [eax + 1]
        call    br_ns
.our:   mov     r12d, eax               ; our_ref
        cmp     r12d, [r15 + AV2D.NumTotalRefs]
        je      .refs
        mov     eax, [r15 + AV2D.ref_frame_idx + r12 * 4]
        REFP    rbp, ebp, eax
        mov     esi, [rbp + REFS.RefNumTotalRefs]
        test    esi, esi
        jz      .refs
        call    br_ns                   ; their_ref
        mov     r14d, eax
        imul    eax, eax, 24
        lea     rsi, [rbp + REFS.SavedGmParams + rax]
        lea     rdi, [r15 + HP.gm_base]
        mov     ecx, 6
        rep     movsd
        mov     edi, [r15 + AV2D.OrderHints + r12 * 4]
        mov     esi, [rbp + REFS.SavedOrderHints + r14 * 4]
        call    av2_get_relative_dist
        mov     r13d, eax
.refs:  xor     r12d, r12d              ; ref
.rl:    cmp     r12d, [r15 + AV2D.NumTotalRefs]
        jae     .r
        CHK     .r
        mov     esi, [r15 + AV2D.OrderHints + r12 * 4]
        mov     edi, [r15 + AV2D.OrderHint]
        call    av2_get_relative_dist
        test    eax, eax
        jz      .ident
        cmp     dword [r15 + AV2D.OrderHints + r12 * 4], RESTRICTED_OH
        je      .ident
        mov     edi, eax
        mov     ebx, r13d
        call    scale_warp_model
        imul    edi, r12d, 24
        lea     rdi, [r15 + AV2D.PrevGmParams + rdi]
        lea     rsi, [r15 + HP.gm_scaled]
        mov     ecx, 6
        rep     movsd
        RD      1                       ; is_global
        mov     ebx, IDENTITY
        test    eax, eax
        jz      .ty
        RD      1                       ; is_rot_zoom
        mov     ebx, AFFINE
        test    eax, eax
        jz      .ty
        mov     ebx, ROTZOOM
.ty:    mov     [r15 + AV2D.GmType + r12 * 4], ebx
        cmp     ebx, ROTZOOM
        jb      .rn
        irp i, 2, 3 {
        mov     edi, r12d
        mov     esi, i
        call    read_global_param
        }
        imul    eax, r12d, 6
        cmp     ebx, AFFINE
        jne     .rz
        irp i, 4, 5 {
        mov     edi, r12d
        mov     esi, i
        call    read_global_param
        }
        jmp     .tr
.rz:    mov     ecx, [r15 + AV2D.gm_params + rax * 4 + 12]
        neg     ecx
        mov     [r15 + AV2D.gm_params + rax * 4 + 16], ecx
        mov     ecx, [r15 + AV2D.gm_params + rax * 4 + 8]
        mov     [r15 + AV2D.gm_params + rax * 4 + 20], ecx
.tr:    irp i, 0, 1 {
        mov     edi, r12d
        mov     esi, i
        call    read_global_param
        }
        jmp     .rn
.ident: imul    edi, r12d, 24
        lea     rdi, [r15 + AV2D.gm_params + rdi]
        call    default_warp
        mov     dword [r15 + AV2D.GmType + r12 * 4], IDENTITY
.rn:    inc     r12d
        jmp     .rl
.r:     pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; film_grain_config() (5.18.10.1) -> eax status
film_grain_config:
        push    rbx
        lea     rdi, [r15 + AV2D.grain]
        xor     eax, eax
        mov     ecx, FGP_SIZE
        rep     stosb
        cmp     dword [r15 + SH + SEQ.film_grain_params_present], 0
        je      .ok
        mov     eax, [r15 + AV2D.immediate_output_frame]
        or      eax, [r15 + AV2D.implicit_output_frame]
        jz      .ok
        mov     eax, 1
        cmp     dword [r15 + SH + SEQ.single_picture_header_flag], 0
        jne     .ap
        RD      1
.ap:    test    eax, eax
        jz      .ok
        RD      3                       ; fgm_id
        mov     ebx, eax
        cmp     byte [r15 + AV2D.FilmGrainPresent + rbx], 0
        je      .state
        ; load_grain_model( fgm_id )
        imul    esi, ebx, FGP_SIZE
        lea     rsi, [r15 + AV2D.fgm + rsi]
        lea     rdi, [r15 + AV2D.grain]
        mov     ecx, FGP_SIZE
        rep     movsb
        mov     byte [r15 + AV2D.grain + FGP.apply_grain], 1
        mov     [r15 + AV2D.grain + FGP.fgm_id], bl
        RD      16
        mov     [r15 + AV2D.grain + FGP.grain_seed], ax
.ok:    mov     eax, [r15 + AV2D.br_err]
        pop     rbx
        ret
.state: CHK     .ok
        mov     eax, AV2_ESTATE
        pop     rbx
        ret

; frame_header_info() (5.18.2) -> eax status.  HP.pending_frame tells the
; walker which events the frame needs (see frame_header).
frame_header_info:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 16
        mov     eax, [r15 + AV2D.obu_type]
        xor     ebx, ebx                ; keyFrame
        cmp     eax, OBU_CLOSED_LOOP_KEY
        je      .kf
        cmp     eax, OBU_OPEN_LOOP_KEY
        jne     .reg
.kf:    mov     ebx, 1
.reg:   mov     [rsp + 0], ebx
        xor     ecx, ecx
        irp t, OBU_OPEN_LOOP_KEY, OBU_REGULAR_TILE_GROUP, OBU_REGULAR_TIP, OBU_REGULAR_SEF, OBU_SWITCH, OBU_RAS_FRAME, OBU_BRIDGE_FRAME {
        cmp     eax, t
        sete    dl
        or      cl, dl
        }
        movzx   ecx, cl
        mov     [r15 + AV2D.IsRegular], ecx
        lea     rdi, [r15 + AV2D.QmSeen]
        xor     eax, eax
        mov     ecx, NUM_CUSTOM_QMS
        rep     stosb
        ; startCVS
        cmp     dword [r15 + AV2D.obu_type], OBU_CLOSED_LOOP_KEY
        jne     .olk
        cmp     dword [r15 + AV2D.FirstPictureInTU], 0
        je      .olk
        mov     dword [r15 + AV2D.OlkEncountered], 0
        lea     rdi, [r15 + AV2D.OlkRefresh]
        xor     eax, eax
        mov     ecx, MAX_NUM_MLAYERS
        rep     stosd
        xor     edi, edi
        call    flush_implicit_output_frames
.olk:   cmp     dword [r15 + AV2D.OlkEncountered], 0
        je      .bridge
        cmp     dword [r15 + AV2D.IsRegular], 0
        je      .bridge
        cmp     dword [r15 + AV2D.FirstPictureInTU], 0
        je      .bridge
        mov     edi, 1
        call    flush_implicit_output_frames
        mov     dword [r15 + AV2D.OlkEncountered], 0
        xor     edx, edx                ; allowedFrames
        xor     ecx, ecx
.oa:    or      edx, [r15 + AV2D.OlkRefresh + rcx * 4]
        mov     dword [r15 + AV2D.OlkRefresh + rcx * 4], 0
        inc     ecx
        cmp     ecx, MAX_NUM_MLAYERS
        jb      .oa
        xor     ecx, ecx
.oi:    bt      edx, ecx
        jc      .on
        REFP    r8, r8d, ecx
        cmp     dword [r8 + REFS.RefLongTermId], -1
        jne     .on
        mov     byte [r15 + AV2D.RefValid + rcx], 0
.on:    inc     ecx
        cmp     ecx, NUM_REF_FRAMES
        jb      .oi
.bridge:
        xor     eax, eax
        cmp     dword [r15 + AV2D.obu_type], OBU_BRIDGE_FRAME
        sete    al
        mov     [r15 + AV2D.IsBridge], eax
        xor     eax, eax
        cmp     dword [r15 + AV2D.IsBridge], 0
        jne     .mfh
        call    br_uvlc
.mfh:   mov     [r15 + AV2D.cur_mfh_id], eax
        CHK     .fail
        test    eax, eax
        jnz     .mfhl
        call    br_uvlc
        mov     [r15 + AV2D.seq_header_id_in_frame_header], eax
        CHK     .fail
        mov     edi, eax
        call    load_sequence_header
        test    eax, eax
        jnz     .ret
        mov     dword [r15 + AV2D.mfh + MFH.mfh_deblocking_filter_update], 0
        jmp     .mfhs
.mfhl:  cmp     eax, MAX_MFH_NUM
        jae     .format
        imul    eax, eax, MFH_SIZE
        cmp     dword [r15 + AV2D.mfh + rax + MFH.valid], 0
        je      .state
        mov     edi, [r15 + AV2D.mfh + rax + MFH.MfhSeqHeaderId]
        call    load_sequence_header
        test    eax, eax
        jnz     .ret
        ; activate_layer_configuration_record (keyFrame && seq_lcr_id):
        ; LCRs only steer application output policy (7.21.1); not tracked.
.mfhs:  mov     eax, [r15 + AV2D.cur_mfh_id]
        imul    eax, eax, MFH_SIZE
        lea     rbp, [r15 + AV2D.mfh + rax]
        cmp     dword [r15 + AV2D.cur_mfh_id], 0
        je      .msz
        cmp     dword [rbp + MFH.mfh_frame_size_present_flag], 0
        jne     .mszc
.msz:   mov     eax, [r15 + SH + SEQ.max_frame_width_minus_1]
        mov     [rbp + MFH.mfh_frame_width_minus_1], eax
        mov     eax, [r15 + SH + SEQ.max_frame_height_minus_1]
        mov     [rbp + MFH.mfh_frame_height_minus_1], eax
        jmp     .rq
.mszc:  mov     eax, [rbp + MFH.mfh_frame_width_minus_1]
        cmp     eax, [r15 + SH + SEQ.max_frame_width_minus_1]
        ja      .format
        mov     eax, [rbp + MFH.mfh_frame_height_minus_1]
        cmp     eax, [r15 + SH + SEQ.max_frame_height_minus_1]
        ja      .format
.rq:    cmp     dword [rsp + 0], 0
        je      .brx
        cmp     dword [r15 + AV2D.FirstPictureInTU], 0
        je      .brx
        call    reset_qm
.brx:   cmp     dword [r15 + AV2D.IsBridge], 0
        je      .allf
        mov     edi, [r15 + SH + SEQ.NumRefFrames]
        call    av_ceil_log2
        RDF     bridge_frame_ref_idx, eax
        cmp     eax, [r15 + SH + SEQ.NumRefFrames]
        jae     .format
        cmp     byte [r15 + AV2D.RefValid + rax], 0
        je      .state
.allf:  xor     eax, eax
        mov     [r15 + AV2D.use_bru], eax
        mov     [r15 + AV2D.bru_inactive], eax
        mov     [r15 + AV2D.restricted_prediction_switch], eax
        mov     [r15 + AV2D.ShowExistingFrame], eax
        mov     [r15 + AV2D.num_key_ref_frames], eax
        mov     [r15 + AV2D.TipFrameMode], eax
        mov     dword [r15 + AV2D.LongTermId], -1
        cmp     dword [r15 + SH + SEQ.single_picture_header_flag], 0
        je      .notsp
        mov     dword [r15 + AV2D.FrameType], KEY_FRAME
        mov     dword [r15 + AV2D.FrameIsIntra], 1
        mov     dword [r15 + AV2D.immediate_output_frame], 1
        mov     dword [r15 + AV2D.implicit_output_frame], 0
        jmp     .sbsize
.notsp: call    is_sef
        jz      .notsef
        ; ---- show existing frame
        mov     dword [r15 + AV2D.ShowExistingFrame], 1
        mov     edi, [r15 + SH + SEQ.NumRefFrames]
        call    av_ceil_log2
        RDF     frame_to_show_map_idx, eax
        RDF     derive_sef_order_hint, 1
        CHK     .fail
        mov     ebx, [r15 + AV2D.frame_to_show_map_idx]
        cmp     ebx, [r15 + SH + SEQ.NumRefFrames]
        jae     .format
        cmp     byte [r15 + AV2D.RefValid + rbx], 0
        je      .state
        REFP    rbp, ebp, ebx
        cmp     dword [r15 + AV2D.derive_sef_order_hint], 0
        jne     .sder
        RD      [r15 + SH + SEQ.OrderHintBits]
        mov     [r15 + AV2D.OrderHintLsbs], eax
        mov     eax, [rbp + REFS.RefFrameType]
        mov     [r15 + AV2D.FrameType], eax
        call    get_disp_order_hint
        jmp     .soh
.sder:  mov     eax, [rbp + REFS.RefOrderHint]
.soh:   mov     [r15 + AV2D.OrderHint], eax
        cmp     dword [r15 + AV2D.IsRegular], 0
        je      .sref
        cmp     dword [r15 + AV2D.OlkEncountered], 0
        je      .sref
        cmp     dword [r15 + AV2D.FirstPictureInTU], 0
        jne     .sref
        mov     [r15 + AV2D.OlkTUOrderHint], eax
.sref:  mov     dword [r15 + AV2D.refresh_frame_flags], 0
        mov     eax, [rbp + REFS.RefFrameType]
        mov     [r15 + AV2D.FrameType], eax
        mov     dword [r15 + AV2D.immediate_output_frame], 1
        mov     dword [r15 + AV2D.implicit_output_frame], 0
        call    film_grain_config
        test    eax, eax
        jnz     .ret
        cmp     dword [r15 + AV2D.derive_sef_order_hint], 0
        je      .sefd
        ; save_grain_params( frame_to_show_map_idx )
        lea     rsi, [r15 + AV2D.grain]
        lea     rdi, [rbp + REFS.grain]
        mov     ecx, FGP_SIZE
        rep     movsb
.sefd:  mov     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_DISABLED
        jmp     .done
.notsef:
        mov     eax, [r15 + AV2D.obu_type]
        mov     ecx, INTER_FRAME
        cmp     dword [r15 + AV2D.IsBridge], 0
        jne     .ft
        cmp     eax, OBU_SWITCH
        je      .sw
        cmp     eax, OBU_RAS_FRAME
        jne     .tip
.sw:    RDF     restricted_prediction_switch, 1
        mov     ecx, SWITCH_FRAME
        jmp     .ft
.tip:   call    is_tip_frame
        mov     ecx, INTER_FRAME
        jnz     .ft
        mov     ecx, KEY_FRAME
        cmp     dword [rsp + 0], 0
        jne     .ft
        RD      1                       ; frame_is_inter
        mov     ecx, INTRA_ONLY_FRAME
        test    eax, eax
        jz      .ft
        mov     ecx, INTER_FRAME
.ft:    mov     [r15 + AV2D.FrameType], ecx
        cmp     ecx, KEY_FRAME
        jne     .nkr
        RD      [r15 + SH + SEQ.long_term_frame_id_bits]
        dec     eax
        mov     [r15 + AV2D.LongTermId], eax
.nkr:   mov     eax, [r15 + AV2D.obu_type]
        cmp     eax, OBU_RAS_FRAME
        je      .nk1
        cmp     eax, OBU_OPEN_LOOP_KEY
        jne     .rps
.nk1:   cmp     dword [r15 + SH + SEQ.long_term_frame_id_bits], 0
        je      .rps
        RDF     num_key_ref_frames, 3
        xor     ebx, ebx
.nkl:   cmp     ebx, [r15 + AV2D.num_key_ref_frames]
        jae     .rps
        RD      [r15 + SH + SEQ.long_term_frame_id_bits]
        mov     [r15 + AV2D.ref_long_term_id + rbx * 4], eax
        inc     ebx
        jmp     .nkl
.rps:   cmp     dword [r15 + AV2D.FrameType], SWITCH_FRAME
        jne     .rqm
        cmp     dword [r15 + AV2D.restricted_prediction_switch], 0
        je      .rqm
        xor     ebx, ebx
.rpl:   REFP    rbp, ebp, ebx
        mov     eax, [rbp + REFS.RefMLayerId]
        shl     eax, 3
        add     eax, [r15 + AV2D.obu_mlayer_id]
        cmp     byte [r15 + SH + SEQ.MLayerPresenceMap + rax], 0
        je      .rpn
        mov     edi, ebx
        call    is_frame_eligible_for_output
        test    eax, eax
        jz      .rpo
        mov     edi, ebx
        call    output_frame_buffers
.rpo:   mov     dword [rbp + REFS.RefOrderHint], RESTRICTED_OH
.rpn:   inc     ebx
        cmp     ebx, NUM_REF_FRAMES
        jb      .rpl
.rqm:   mov     eax, [r15 + AV2D.obu_type]
        cmp     eax, OBU_RAS_FRAME
        je      .rq1
        cmp     dword [r15 + AV2D.FrameType], SWITCH_FRAME
        jne     .intra
        cmp     dword [r15 + AV2D.restricted_prediction_switch], 0
        je      .intra
.rq1:   call    reset_qm
.intra: mov     eax, [r15 + AV2D.FrameType]
        xor     ecx, ecx
        cmp     eax, INTRA_ONLY_FRAME
        sete    cl
        cmp     eax, KEY_FRAME
        sete    al
        or      cl, al
        mov     [r15 + AV2D.FrameIsIntra], ecx
        xor     eax, eax
        cmp     dword [r15 + AV2D.IsBridge], 0
        jne     .imm
        cmp     dword [r15 + AV2D.obu_type], OBU_OPEN_LOOP_KEY
        je      .imm
        RD      1
.imm:   mov     [r15 + AV2D.immediate_output_frame], eax
        xor     ecx, ecx
        cmp     dword [r15 + AV2D.IsBridge], 0
        jne     .impl
        test    eax, eax
        jnz     .impl
        cmp     dword [r15 + SH + SEQ.monotonic_output_order_flag], 0
        jne     .impl
        RD      1
        mov     ecx, eax
.impl:  mov     [r15 + AV2D.implicit_output_frame], ecx
        ; ---- SbSize
.sbsize:
        mov     eax, BLOCK_64X64
        cmp     dword [r15 + SH + SEQ.use_128x128_superblock], 0
        je      .sb1
        mov     eax, BLOCK_128X128
.sb1:   cmp     dword [r15 + SH + SEQ.use_256x256_superblock], 0
        je      .sb2
        mov     eax, BLOCK_256X256
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        je      .sb2
        mov     eax, BLOCK_128X128
.sb2:   mov     [r15 + AV2D.SbSize], eax
        cmp     dword [r15 + AV2D.FrameType], KEY_FRAME
        jne     .oh
        cmp     dword [r15 + AV2D.immediate_output_frame], 0
        je      .oh
        lea     rdi, [r15 + AV2D.OrderHints]
        xor     eax, eax
        mov     ecx, REFS_PER_FRAME
        rep     stosd
.oh:    mov     dword [r15 + AV2D.disable_cross_frame_cdf_init], 0
        mov     dword [r15 + AV2D.signal_primary_ref_frame], 0
        cmp     dword [r15 + AV2D.IsBridge], 0
        je      .nbr
        mov     dword [r15 + AV2D.primary_ref_frame], PRIMARY_REF_NONE
        mov     eax, [r15 + AV2D.bridge_frame_ref_idx]
        REFP    rbp, ebp, eax
        mov     eax, [rbp + REFS.RefOrderHintLsbs]
        mov     [r15 + AV2D.OrderHintLsbs], eax
        mov     eax, [rbp + REFS.RefOrderHint]
        mov     [r15 + AV2D.OrderHint], eax
        jmp     .mvp
.nbr:   mov     eax, 1
        cmp     dword [r15 + AV2D.FrameType], SWITCH_FRAME
        je      .fso
        xor     eax, eax
        cmp     dword [r15 + SH + SEQ.single_picture_header_flag], 0
        jne     .fso
        RD      1
.fso:   mov     [r15 + AV2D.frame_size_override_flag], eax
        RD      [r15 + SH + SEQ.OrderHintBits]
        mov     [r15 + AV2D.OrderHintLsbs], eax
        call    get_disp_order_hint
        mov     [r15 + AV2D.OrderHint], eax
        cmp     eax, 1 shl (DISPLAY_ORDER_HINT_BITS - 1)
        jae     .format
        mov     dword [r15 + AV2D.primary_ref_frame], PRIMARY_REF_NONE
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        jne     .mvp
        cmp     dword [r15 + AV2D.FrameType], SWITCH_FRAME
        je      .mvp
        RDF     signal_primary_ref_frame, 1
        call    is_tip_frame
        jnz     .spr
        RDF     disable_cross_frame_cdf_init, 1
.spr:   mov     dword [r15 + AV2D.primary_ref_frame], PRIMARY_REF_CHOOSE
        cmp     dword [r15 + AV2D.signal_primary_ref_frame], 0
        je      .mvp
        RDF     primary_ref_frame, 3
.mvp:   mov     dword [r15 + AV2D.FrameMvPrecision], MV_PRECISION_ONE_PEL
        mov     dword [r15 + AV2D.MvPrecision], MV_PRECISION_ONE_PEL
        xor     eax, eax
        irp f, allow_high_precision_mv, use_ref_frame_mvs, allow_intrabc, allow_global_intrabc, allow_local_intrabc, allow_df_sub_pu, UsePerBlockMvPrecision, allow_screen_content_tools, force_integer_mv, apply_deblocking_filter_tip, bridge_frame_overwrite_flag {
        mov     [r15 + AV2D.#f], eax
        }
        cmp     dword [r15 + AV2D.IsBridge], 0
        je      .rff
        RDF     bridge_frame_overwrite_flag, 1
        ; ---- refresh_frame_flags
.rff:   mov     ecx, [r15 + SH + SEQ.NumRefFrames]
        mov     r12d, 1
        shl     r12d, cl
        dec     r12d                    ; allFrames
        cmp     dword [r15 + AV2D.FrameType], KEY_FRAME
        jne     .rnk
        mov     eax, r12d
        cmp     dword [r15 + AV2D.obu_type], OBU_CLOSED_LOOP_KEY
        jne     .k1
        cmp     dword [r15 + SH + SEQ.max_mlayer_id], 0
        je      .k3
.k1:    cmp     dword [r15 + SH + SEQ.enable_short_refresh_frame_flags], 0
        je      .k2
        call    read_frame_to_refresh
        jmp     .k3
.k2:    RD      [r15 + SH + SEQ.NumRefFrames]
.k3:    mov     [r15 + AV2D.refresh_frame_flags], eax
        cmp     dword [r15 + AV2D.obu_type], OBU_CLOSED_LOOP_KEY
        jne     .k5
        cmp     dword [r15 + AV2D.FirstPictureInTU], 0
        je      .k4
        lea     rdi, [r15 + AV2D.RefValid]
        xor     eax, eax
        mov     ecx, [r15 + SH + SEQ.NumRefFrames]
        rep     stosb
.k4:    mov     dword [r15 + AV2D.OlkEncountered], 0
        lea     rdi, [r15 + AV2D.OlkRefresh]
        xor     eax, eax
        mov     ecx, MAX_NUM_MLAYERS
        rep     stosd
.k5:    cmp     dword [r15 + AV2D.obu_type], OBU_OPEN_LOOP_KEY
        jne     .allowed
        mov     dword [r15 + AV2D.OlkEncountered], 1
        mov     eax, [r15 + AV2D.obu_mlayer_id]
        mov     ecx, [r15 + AV2D.refresh_frame_flags]
        mov     [r15 + AV2D.OlkRefresh + rax * 4], ecx
        cmp     dword [r15 + AV2D.implicit_output_frame], 0
        je      .allowed
        mov     eax, [r15 + AV2D.OrderHint]
        mov     [r15 + AV2D.OlkTUOrderHint], eax
        jmp     .allowed
.rnk:   cmp     dword [r15 + AV2D.IsBridge], 0
        je      .ras
        cmp     dword [r15 + AV2D.bridge_frame_overwrite_flag], 0
        jne     .ras
        mov     ecx, [r15 + AV2D.bridge_frame_ref_idx]
        mov     eax, 1
        shl     eax, cl
        jmp     .rset
.ras:   cmp     dword [r15 + AV2D.obu_type], OBU_RAS_FRAME
        jne     .swr
        cmp     dword [r15 + SH + SEQ.max_mlayer_id], 0
        jne     .swr
        xor     edx, edx
        xor     ecx, ecx
.rl:    cmp     ecx, [r15 + SH + SEQ.NumRefFrames]
        jae     .rld
        cmp     byte [r15 + AV2D.RefValid + rcx], 0
        je      .rlset
        REFP    r8, r8d, ecx
        mov     r8d, [r8 + REFS.RefLongTermId]
        xor     r9d, r9d
.lt:    cmp     r9d, [r15 + AV2D.num_key_ref_frames]
        jae     .rlset
        cmp     r8d, [r15 + AV2D.ref_long_term_id + r9 * 4]
        je      .rln
        inc     r9d
        jmp     .lt
.rlset: bts     edx, ecx
.rln:   inc     ecx
        jmp     .rl
.rld:   mov     eax, edx
        jmp     .rset
.swr:   cmp     dword [r15 + AV2D.FrameType], SWITCH_FRAME
        je      .rfull
        cmp     dword [r15 + SH + SEQ.enable_short_refresh_frame_flags], 0
        je      .rfull
        RD      1                       ; has_refresh_frame_flags
        test    eax, eax
        jz      .rset
        call    read_frame_to_refresh
        jmp     .rset
.rfull: RD      [r15 + SH + SEQ.NumRefFrames]
.rset:  mov     [r15 + AV2D.refresh_frame_flags], eax
.allowed:
        CHK     .fail
        mov     dword [r15 + AV2D.AllowedFrames], -1
        cmp     dword [r15 + AV2D.IsRegular], 0
        je      .size
        cmp     dword [r15 + AV2D.OlkEncountered], 0
        je      .size
        cmp     dword [r15 + AV2D.FirstPictureInTU], 0
        jne     .size
        xor     edx, edx
        xor     ecx, ecx
.al:    or      edx, [r15 + AV2D.OlkRefresh + rcx * 4]
        inc     ecx
        cmp     ecx, MAX_NUM_MLAYERS
        jb      .al
        mov     [r15 + AV2D.AllowedFrames], edx
        mov     eax, [r15 + AV2D.obu_mlayer_id]
        mov     ecx, [r15 + AV2D.refresh_frame_flags]
        or      [r15 + AV2D.OlkRefresh + rax * 4], ecx
        mov     eax, [r15 + AV2D.immediate_output_frame]
        or      eax, [r15 + AV2D.implicit_output_frame]
        jz      .size
        mov     eax, [r15 + AV2D.OrderHint]
        mov     [r15 + AV2D.OlkTUOrderHint], eax
        ; ---- frame size and references
.size:  cmp     dword [r15 + AV2D.FrameIsIntra], 0
        je      .inter
        call    frame_size
        call    screen_content_params
        call    intrabc_params
        mov     dword [r15 + AV2D.NumTotalRefs], 0
        mov     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_DISABLED
        jmp     .tipout
.inter: call    inter_frame_refs
        test    eax, eax
        jnz     .ret
        ; ---- TIP output / BRU / bridge tails
.tipout:
        CHK     .fail
        cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_AS_OUTPUT
        jne     .special
        cmp     dword [r15 + SH + SEQ.enable_tip_explicit_qp], 0
        je      .t1
        call    quantization_params
.t1:    cmp     dword [r15 + SH + SEQ.enable_df_sub_pu], 0
        je      .t2
        RDF     allow_df_sub_pu, 1
.t2:    cmp     dword [r15 + AV2D.allow_df_sub_pu], 0
        je      .special
        RDF     apply_deblocking_filter_tip, 1
.special:
        mov     eax, [r15 + AV2D.bru_inactive]
        or      eax, [r15 + AV2D.IsBridge]
        mov     [rsp + 4], eax          ; bru_inactive || IsBridge
        jnz     .sp1
        cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_AS_OUTPUT
        jne     .cdfu
.sp1:   xor     eax, eax
        mov     [r15 + AV2D.frame_filters_on + 0], eax
        mov     [r15 + AV2D.frame_filters_on + 4], eax
        mov     [r15 + AV2D.frame_filters_on + 8], eax
        cmp     dword [rsp + 4], 0
        je      .sp3
        cmp     dword [r15 + AV2D.IsBridge], 0
        je      .sp2
        call    tile_info
        test    eax, eax
        jnz     .ret
        mov     eax, [r15 + AV2D.bridge_frame_ref_idx]
        jmp     .spq
.sp2:   mov     eax, [r15 + AV2D.bru_ref]
        mov     eax, [r15 + AV2D.ref_frame_idx + rax * 4]
.spq:   REFP    rbp, ebp, eax
        mov     eax, [rbp + REFS.RefBaseQIdx]
        mov     [r15 + AV2D.base_q_idx], eax
        mov     eax, [rbp + REFS.RefDeltaQUAc]
        mov     [r15 + AV2D.DeltaQUAc], eax
        mov     eax, [rbp + REFS.RefDeltaQVAc]
        mov     [r15 + AV2D.DeltaQVAc], eax
        xor     edi, edi
        call    set_primary_ref_frame_and_ctx
        jmp     .spfg
.sp3:   cmp     dword [r15 + AV2D.apply_deblocking_filter_tip], 0
        je      .spfg
        call    tile_info
        test    eax, eax
        jnz     .ret
.spfg:  call    film_grain_config
        test    eax, eax
        jnz     .ret
        cmp     dword [rsp + 4], 0
        je      .spgm
        mov     edi, 1
        call    set_primary_ref_frame_and_ctx
.spgm:  xor     ebx, ebx
.gmd:   imul    edi, ebx, 24
        lea     rdi, [r15 + AV2D.gm_params + rdi]
        call    default_warp
        inc     ebx
        cmp     ebx, REFS_PER_FRAME
        jb      .gmd
        jmp     .bru
.cdfu:  RDF     disable_cdf_update, 1
.bru:   cmp     dword [rsp + 4], 0
        je      .mfe
        xor     eax, eax
        mov     [r15 + AV2D.apply_deblocking_filter + 0], eax
        mov     [r15 + AV2D.apply_deblocking_filter + 4], eax
        mov     [r15 + AV2D.cdef_frame_enable], eax
        mov     [r15 + AV2D.gdf_frame_enable], eax
        mov     [r15 + AV2D.segmentation_enabled], eax
        mov     [r15 + AV2D.ccso_frame_flag], eax
        xor     ecx, ecx
.bz:    imul    edx, ecx, CCSOP_SIZE
        mov     byte [r15 + AV2D.ccso + rdx + CCSOP.ccso_planes], 0
        mov     [r15 + AV2D.FrameRestorationType + rcx * 4], eax
        inc     ecx
        cmp     ecx, 3
        jb      .bz
        lea     rdi, [r15 + AV2D.FeatureEnabled]
        mov     ecx, MAX_SEGMENTS * SEG_LVL_MAX * 3
        rep     stosb
        jmp     .done
.mfe:   cmp     dword [r15 + AV2D.use_ref_frame_mvs], 0
        je      .tipm
        xor     eax, eax
        cmp     dword [r15 + AV2D.ClosestFuture], NONE
        je      .hb
        cmp     dword [r15 + AV2D.ClosestPast], NONE
        setne   al
.hb:    mov     [r15 + AV2D.HasBothRefs], eax
        ; motion_field_estimation() and, for TIP_FRAME_AS_OUTPUT, the
        ; base_q_idx / DeltaQUAc / DeltaQVAc derivation from ClosestPast /
        ; ClosestFuture (which motion_field_estimation sets, 7.9.1) and
        ; set_primary_ref_frame_and_ctx( 1 ): decode driver (frame_setup)
        cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_AS_OUTPUT
        jne     .tipm
        lea     rdi, [r15 + AV2D.FeatureEnabled]
        xor     eax, eax
        mov     ecx, MAX_SEGMENTS * SEG_LVL_MAX * 3
        rep     stosb
        xor     ecx, ecx
.tz:    imul    edx, ecx, CCSOP_SIZE
        mov     byte [r15 + AV2D.ccso + rdx + CCSOP.ccso_planes], 0
        inc     ecx
        cmp     ecx, 3
        jb      .tz
        ; fill_tpl_mvs_sample_gap / setup_tip_motion_field: decode driver
.tipm:  cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_AS_OUTPUT
        je      .done
        ; ---- regular frame tail
        call    tile_info
        test    eax, eax
        jnz     .ret
        call    quantization_params
        CHK     .fail
        mov     edi, 1
        call    set_primary_ref_frame_and_ctx
        call    segmentation_params
        call    setup_qm_params
        call    delta_q_params
        CHK     .fail
        call    lossless_params
        CHK     .fail
        call    deblocking_filter_params
        call    gdf_params
        call    cdef_params
        CHK     .fail
        call    lr_params
        CHK     .fail
        call    ccso_params
        CHK     .fail
        call    tx_ref_skip_modes
        xor     eax, eax
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        jne     .bw
        cmp     dword [r15 + SH + SEQ.enable_bawp], 0
        je      .bw
        RD      1
.bw:    mov     [r15 + AV2D.allow_bawp], eax
        xor     eax, eax
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        jne     .wm
        cmp     dword [r15 + AV2D.frame_enabled_motion_modes + DELTAWARP * 4], 0
        je      .wm
        RD      1
.wm:    mov     [r15 + AV2D.allow_warpmv_mode], eax
        RDF     reduced_tx_set, 2
        call    global_motion_params
        CHK     .fail
        call    film_grain_config
        test    eax, eax
        jnz     .ret
.done:  CHK     .fail
        xor     eax, eax
        jmp     .ret
.state: mov     eax, AV2_ESTATE
        jmp     .ret
.format:
        mov     esi, AV2_EFORMAT
        call    br_fail
.fail:  mov     eax, [r15 + AV2D.br_err]
.ret:   add     rsp, 16
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; frame_to_refresh f(CeilLog2(NumRefFrames)) -> eax = 1 << frame_to_refresh
read_frame_to_refresh:
        mov     edi, [r15 + SH + SEQ.NumRefFrames]
        call    av_ceil_log2
        RD      eax
        cmp     eax, [r15 + SH + SEQ.NumRefFrames]
        jae     .bad
        mov     ecx, eax
        mov     eax, 1
        shl     eax, cl
        ret
.bad:   mov     esi, AV2_EFORMAT
        jmp     br_fail

; Inter part of frame_header_info (FrameIsIntra == 0): reference selection,
; frame size, BRU, reference lists, TIP and the inter frame tools.
inter_frame_refs:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r12d, 1                 ; explicitRefFrameMap
        cmp     dword [r15 + AV2D.FrameType], SWITCH_FRAME
        je      .ntr
        cmp     dword [r15 + AV2D.IsBridge], 0
        jne     .ntr
        xor     r12d, r12d
        cmp     dword [r15 + SH + SEQ.explicit_ref_frame_map], 0
        je      .ntr
        RD      1
        mov     r12d, eax
.ntr:   cmp     dword [r15 + AV2D.IsBridge], 0
        je      .nb
        mov     dword [r15 + AV2D.NumTotalRefs], 1
        jmp     .idx
.nb:    test    r12d, r12d
        jz      .grf
        RD      3
        cmp     eax, [r15 + SH + SEQ.ActiveNumRefFrames]
        ja      .format
        mov     [r15 + AV2D.NumTotalRefs], eax
        jmp     .idx
.grf:   xor     edi, edi
        call    get_ref_frames
.idx:   xor     ebx, ebx
.il:    cmp     ebx, [r15 + AV2D.NumTotalRefs]
        jae     .fs
        cmp     dword [r15 + AV2D.IsBridge], 0
        je      .ie
        mov     eax, [r15 + AV2D.bridge_frame_ref_idx]
        jmp     .is
.ie:    test    r12d, r12d
        jz      .in
        mov     edi, [r15 + SH + SEQ.NumRefFrames]
        call    av_ceil_log2
        RD      eax
        cmp     eax, [r15 + SH + SEQ.NumRefFrames]
        jae     .format
        cmp     byte [r15 + AV2D.RefValid + rax], 0
        je      .state
.is:    mov     [r15 + AV2D.ref_frame_idx + rbx * 4], eax
.in:    inc     ebx
        jmp     .il
        ; ---- frame size
.fs:    CHK     .fail
        cmp     dword [r15 + AV2D.IsBridge], 0
        je      .fs2
        mov     esi, [r15 + SH + SEQ.frame_width_bits_minus_1]
        inc     esi
        call    br_f
        inc     eax
        mov     ebx, eax
        mov     esi, [r15 + SH + SEQ.frame_height_bits_minus_1]
        inc     esi
        call    br_f
        inc     eax
        mov     ecx, [r15 + AV2D.bridge_frame_ref_idx]
        REFP    rbp, ebp, ecx
        cmp     ebx, [rbp + REFS.RefFrameWidth]
        jbe     .bw
        mov     ebx, [rbp + REFS.RefFrameWidth]
.bw:    cmp     eax, [rbp + REFS.RefFrameHeight]
        jbe     .bh
        mov     eax, [rbp + REFS.RefFrameHeight]
.bh:    mov     [r15 + AV2D.FrameWidth], ebx
        mov     [r15 + AV2D.FrameHeight], eax
        call    compute_image_size
        jmp     .gr1
.fs2:   cmp     dword [r15 + AV2D.frame_size_override_flag], 0
        je      .fsp
        cmp     dword [r15 + AV2D.FrameType], SWITCH_FRAME
        je      .fsp
        ; frame_size_with_refs()
        xor     ebx, ebx
.fr:    cmp     ebx, [r15 + AV2D.NumTotalRefs]
        jae     .fsp
        RD      1                       ; found_ref
        test    eax, eax
        jnz     .found
        inc     ebx
        jmp     .fr
.found: mov     eax, [r15 + AV2D.ref_frame_idx + rbx * 4]
        REFP    rbp, ebp, eax
        mov     eax, [rbp + REFS.RefFrameWidth]
        mov     [r15 + AV2D.FrameWidth], eax
        mov     eax, [rbp + REFS.RefFrameHeight]
        mov     [r15 + AV2D.FrameHeight], eax
        call    compute_image_size
        jmp     .gr1
.fsp:   call    frame_size
.gr1:   CHK     .fail
        test    r12d, r12d
        jnz     .nsr
        mov     edi, 1
        call    get_ref_frames
.nsr:   mov     eax, [r15 + SH + SEQ.num_same_ref_compound]
        cmp     eax, [r15 + AV2D.NumTotalRefs]
        jbe     .nsr1
        mov     eax, [r15 + AV2D.NumTotalRefs]
.nsr1:  mov     [r15 + AV2D.NumSameRefCompound], eax
        ; ---- BRU
        cmp     dword [r15 + SH + SEQ.enable_bru], 0
        je      .sd
        cmp     dword [r15 + AV2D.FrameType], INTER_FRAME
        jne     .sd
        call    is_tip_frame
        jnz     .sd
        cmp     dword [r15 + AV2D.IsBridge], 0
        jne     .sd
        RDF     use_bru, 1
        test    eax, eax
        jz      .sd
        mov     edi, [r15 + AV2D.NumTotalRefs]
        call    av_ceil_log2
        RDF     bru_ref, eax
        cmp     eax, [r15 + AV2D.NumTotalRefs]
        jae     .format
        RDF     bru_inactive, 1
.sd:    test    r12d, r12d
        jz      .pf
        xor     ebx, ebx
.sdl:   cmp     ebx, [r15 + AV2D.NumTotalRefs]
        jae     .pf
        mov     edi, ebx
        call    ref_order_hint_of
        mov     esi, eax
        mov     edi, [r15 + AV2D.OrderHint]
        call    av2_get_relative_dist
        mov     [r15 + AV2D.ScoresDistance + rbx * 4], eax
        inc     ebx
        jmp     .sdl
.pf:    call    get_past_future_cur_ref_lists
        xor     eax, eax
        cmp     dword [r15 + AV2D.FrameType], SWITCH_FRAME
        je      .urm
        cmp     dword [r15 + SH + SEQ.enable_ref_frame_mvs], 0
        je      .urm
        cmp     dword [r15 + AV2D.IsBridge], 0
        jne     .urm
        cmp     dword [r15 + AV2D.bru_inactive], 0
        jne     .urm
        RD      1
.urm:   mov     [r15 + AV2D.use_ref_frame_mvs], eax
        mov     ecx, 1
        test    eax, eax
        jz      .ps
        cmp     dword [r15 + AV2D.NumTotalRefs], 1
        jbe     .ps
        cmp     dword [r15 + AV2D.SbSize], BLOCK_64X64
        je      .ps
        RD      1
        lea     ecx, [eax + 1]
.ps:    mov     [r15 + AV2D.ProjStep], ecx
        xor     ebx, ebx
.fd:    cmp     ebx, [r15 + AV2D.NumTotalRefs]
        jae     .tip
        mov     edi, ebx
        call    ref_order_hint_of
        mov     r13d, eax
        mov     [r15 + AV2D.OrderHints + rbx * 4], eax
        mov     esi, eax
        mov     edi, [r15 + AV2D.OrderHint]
        call    av2_get_relative_dist
        cmp     r13d, RESTRICTED_OH
        jne     .fd1
        neg     eax
.fd1:   mov     [r15 + AV2D.FrameDistance + rbx * 4], eax
        inc     ebx
        jmp     .fd
        ; ---- TIP
.tip:   cmp     dword [r15 + SH + SEQ.enable_tip], 0
        je      .notip
        cmp     dword [r15 + AV2D.use_ref_frame_mvs], 0
        je      .notip
        cmp     dword [r15 + AV2D.NumTotalRefs], 2
        jb      .notip
        cmp     dword [r15 + AV2D.bru_inactive], 0
        jne     .notip
        mov     dword [r15 + AV2D.TipInterpFilter], EIGHTTAP_SHARP
        mov     dword [r15 + AV2D.TipGlobalMv + 0], 0
        mov     dword [r15 + AV2D.TipGlobalMv + 4], 0
        mov     eax, TIP_FRAME_AS_OUTPUT
        cmp     dword [r15 + SH + SEQ.EnableTipOutput], 0
        je      .tfm
        call    is_tip_frame
        mov     eax, TIP_FRAME_AS_OUTPUT
        jnz     .tfs
.tfm:   RD      1
.tfs:   mov     [r15 + AV2D.TipFrameMode], eax
        call    is_tip_frame
        jz      .tfo
        cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_AS_OUTPUT
        jne     .format
.tfo:   call    frame_opfl_refine_type
        xor     eax, eax
        cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_DISABLED
        je      .thf
        cmp     dword [r15 + SH + SEQ.enable_tip_hole_fill], 0
        je      .thf
        RD      1
.thf:   mov     [r15 + AV2D.allow_tip_hole_fill], eax
        ; usesEqualWeight
        xor     ecx, ecx
        cmp     dword [r15 + SH + SEQ.enable_tip_refinemv], 0
        je      .ue
        cmp     dword [r15 + AV2D.NumFutureRefs], 0
        je      .ue
        cmp     dword [r15 + AV2D.NumPastRefs], 0
        je      .ue
        cmp     dword [r15 + AV2D.opfl_refine_type], REFINE_NONE
        jne     .ue1
        cmp     dword [r15 + SH + SEQ.enable_refinemv], 0
        je      .ue
.ue1:   mov     ecx, 1
.ue:    xor     eax, eax
        cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_DISABLED
        je      .wtd
        test    ecx, ecx
        jnz     .wtd
        RD      3
.wtd:   mov     [r15 + AV2D.tip_global_wtd_index], eax
        cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_AS_OUTPUT
        jne     .inter2
        RD      1                       ; tip_mv_zero
        test    eax, eax
        jnz     .sharp
        RD      4
        mov     ebx, eax                ; tip_mv_row
        RD      4
        mov     ebp, eax                ; tip_mv_col
        test    ebx, ebx
        jz      .mc
        RD      1
        mov     ecx, ebx
        neg     ecx
        test    eax, eax
        cmovz   ecx, ebx
        mov     [r15 + AV2D.TipGlobalMv + 0], ecx
.mc:    test    ebp, ebp
        jz      .sharp
        RD      1
        mov     ecx, ebp
        neg     ecx
        test    eax, eax
        cmovz   ecx, ebp
        mov     [r15 + AV2D.TipGlobalMv + 4], ecx
.sharp: RD      1
        mov     ecx, EIGHTTAP_SHARP
        test    eax, eax
        jnz     .tif
        RD      1
        mov     ecx, EIGHTTAP_SMOOTH
        test    eax, eax
        jz      .tif
        mov     ecx, EIGHTTAP
.tif:   mov     [r15 + AV2D.TipInterpFilter], ecx
        jmp     .ok
.notip: mov     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_DISABLED
        call    is_tip_frame
        jnz     .format
        cmp     dword [r15 + AV2D.bru_inactive], 0
        jne     .inter2
        cmp     dword [r15 + AV2D.IsBridge], 0
        jne     .inter2
        call    frame_opfl_refine_type
        ; ---- inter tools (TipFrameMode != TIP_FRAME_AS_OUTPUT)
.inter2:
        cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_AS_OUTPUT
        je      .ok
        cmp     dword [r15 + AV2D.bru_inactive], 0
        jne     .ok
        cmp     dword [r15 + AV2D.IsBridge], 0
        jne     .ok
        call    screen_content_params
        call    intrabc_params
        mov     eax, [r15 + SH + SEQ.seq_max_drl_bits_minus_1]
        mov     [r15 + AV2D.max_drl_bits_minus_1], eax
        cmp     dword [r15 + SH + SEQ.allow_frame_max_drl_bits], 0
        je      .mvp
        RD      1                       ; change_drl
        test    eax, eax
        jz      .mvp
        mov     esi, MAX_REF_MV_STACK_SIZE - 2
        call    br_ns
        cmp     eax, [r15 + SH + SEQ.seq_max_drl_bits_minus_1]
        jb      .drl
        inc     eax
.drl:   mov     [r15 + AV2D.max_drl_bits_minus_1], eax
.mvp:   cmp     dword [r15 + AV2D.force_integer_mv], 0
        je      .qtr
        mov     dword [r15 + AV2D.FrameMvPrecision], MV_PRECISION_ONE_PEL
        mov     dword [r15 + AV2D.UsePerBlockMvPrecision], 0
        jmp     .mvs
.qtr:   RD      1                       ; use_qtr_precision_mv
        mov     ecx, MV_PRECISION_QUARTER_PEL
        test    eax, eax
        jnz     .qs
        RDF     allow_high_precision_mv, 1
        mov     ecx, MV_PRECISION_HALF_PEL
        test    eax, eax
        jz      .qs
        mov     ecx, MV_PRECISION_EIGHTH_PEL
.qs:    mov     [r15 + AV2D.FrameMvPrecision], ecx
        mov     eax, [r15 + SH + SEQ.enable_flex_mvres]
        mov     [r15 + AV2D.UsePerBlockMvPrecision], eax
.mvs:   mov     eax, [r15 + AV2D.FrameMvPrecision]
        mov     [r15 + AV2D.MvPrecision], eax
        RDF     is_filter_switchable, 1
        mov     ecx, SWITCHABLE
        test    eax, eax
        jnz     .ifs
        RD      2
        mov     ecx, eax
.ifs:   mov     [r15 + AV2D.interpolation_filter], ecx
        mov     ebx, INTERINTRA
.mm:    mov     eax, [r15 + SH + SEQ.seq_enabled_motion_modes + rbx * 4]
        cmp     dword [r15 + SH + SEQ.seq_frame_motion_modes_present_flag], 0
        je      .mms
        test    eax, eax
        jz      .mms
        RD      1
.mms:   mov     [r15 + AV2D.frame_enabled_motion_modes + rbx * 4], eax
        inc     ebx
        cmp     ebx, MOTION_MODES
        jb      .mm
.ok:    mov     eax, [r15 + AV2D.br_err]
        jmp     .ret
.state: mov     eax, AV2_ESTATE
        jmp     .ret
.format:
        mov     esi, AV2_EFORMAT
        call    br_fail
.fail:  mov     eax, [r15 + AV2D.br_err]
.ret:   pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ===================================================== output (7.21.1-7.21.6)

; output_ordering(edi = i, -1 = current frame) -> eax
output_ordering:
        mov     ecx, [r15 + SH + SEQ.max_mlayer_id]
        inc     ecx
        test    edi, edi
        js      .cur
        REFP    rdx, edx, edi
        mov     eax, [rdx + REFS.RefOrderHint]
        imul    eax, ecx
        add     eax, [rdx + REFS.RefMLayerId]
        ret
.cur:   mov     eax, [r15 + AV2D.OrderHint]
        imul    eax, ecx
        add     eax, [r15 + AV2D.obu_mlayer_id]
        ret

; is_frame_eligible_for_output(edi = refIdx) -> eax 1/0 (7.21.4)
is_frame_eligible_for_output:
        xor     eax, eax
        cmp     byte [r15 + AV2D.RefValid + rdi], 0
        je      .r
        REFP    rdx, edx, edi
        cmp     dword [rdx + REFS.RefImplicitOutputFrame], 1
        jne     .r
        cmp     dword [rdx + REFS.RefOutput], 0
        jne     .r
        cmp     dword [rdx + REFS.RefOrderHint], RESTRICTED_OH
        je      .r
        inc     eax
.r:     ret

; mark every slot holding the frame with RefCounter == edi as output
mark_output:
        xor     ecx, ecx
.l:     REFP    rdx, edx, ecx
        cmp     byte [r15 + AV2D.RefValid + rcx], 0
        je      .n
        cmp     [rdx + REFS.RefCounter], edi
        jne     .n
        mov     dword [rdx + REFS.RefOutput], 1
.n:     inc     ecx
        cmp     ecx, NUM_REF_FRAMES
        jb      .l
        ret

; output process (7.21.1 with 7.21.2 bookkeeping): edi = frameToShowMapIdx.
; Queues an AV2_OUTQ entry; errors are sticky in br_err (queue overflow is
; AV2_ENOMEM: av2_dec_frame must drain the queue between calls).
output_process:
        push    rbx
        push    rbp
        push    r12
        mov     r12d, edi               ; original index
        mov     ebx, edi                ; frameToShowMapIdx
        xor     ebp, ebp                ; mixedOutput
        test    edi, edi
        jns     .q
        cmp     dword [r15 + AV2D.ShowExistingFrame], 0
        je      .q
        mov     ebp, 1
        mov     ebx, [r15 + AV2D.frame_to_show_map_idx]
.q:     cmp     dword [r15 + AV2D.parse_only], 0
        jne     .count
        mov     eax, [r15 + AV2D.out_count]
        cmp     eax, AV2_OUTQ_MAX
        jae     .full
        add     eax, [r15 + AV2D.out_head]
        xor     edx, edx
        mov     ecx, AV2_OUTQ_MAX
        div     ecx
        imul    edx, edx, AV2_OUTQ_SIZE
        lea     rdi, [r15 + AV2D.outq + rdx]
        mov     [rdi + AV2_OUTQ.slot], ebx
        mov     [rdi + AV2_OUTQ.show_existing], ebp
        lea     rsi, [r15 + AV2D.grain_cur]         ; NUM_REF_FRAMES set
        test    ebx, ebx
        js      .curf
        REFP    rdx, edx, ebx
        mov     eax, [rdx + REFS.RefCropWidth]
        mov     [rdi + AV2_OUTQ.width], eax
        mov     eax, [rdx + REFS.RefCropHeight]
        mov     [rdi + AV2_OUTQ.height], eax
        mov     eax, [rdx + REFS.RefCropLeft]
        mov     [rdi + AV2_OUTQ.left], eax
        mov     eax, [rdx + REFS.RefCropTop]
        mov     [rdi + AV2_OUTQ.top], eax
        mov     eax, [rdx + REFS.RefSubsamplingX]
        mov     [rdi + AV2_OUTQ.subsampling_x], eax
        mov     eax, [rdx + REFS.RefSubsamplingY]
        mov     [rdi + AV2_OUTQ.subsampling_y], eax
        mov     eax, [rdx + REFS.RefBitDepth]
        mov     [rdi + AV2_OUTQ.bit_depth], eax
        mov     eax, [rdx + REFS.RefNumPlanes]
        mov     [rdi + AV2_OUTQ.num_planes], eax
        mov     eax, [rdx + REFS.RefFilmGrainPresent]
        mov     [rdi + AV2_OUTQ.grain_present], eax
        mov     eax, [rdx + REFS.RefOrderHint]
        mov     [rdi + AV2_OUTQ.order_hint], eax
        test    ebp, ebp
        jnz     .fp
        lea     rsi, [rdx + REFS.grain]
.fp:    mov     rax, [r15 + AV2D.slot + rbx * 8]
        jmp     .hold
.curf:  mov     eax, [r15 + AV2D.CropWidth]
        mov     [rdi + AV2_OUTQ.width], eax
        mov     eax, [r15 + AV2D.CropHeight]
        mov     [rdi + AV2_OUTQ.height], eax
        mov     eax, [r15 + AV2D.CropLeft]
        mov     [rdi + AV2_OUTQ.left], eax
        mov     eax, [r15 + AV2D.CropTop]
        mov     [rdi + AV2_OUTQ.top], eax
        mov     eax, [r15 + SH + SEQ.SubsamplingX]
        mov     [rdi + AV2_OUTQ.subsampling_x], eax
        mov     eax, [r15 + SH + SEQ.SubsamplingY]
        mov     [rdi + AV2_OUTQ.subsampling_y], eax
        mov     eax, [r15 + SH + SEQ.BitDepth]
        mov     [rdi + AV2_OUTQ.bit_depth], eax
        mov     eax, [r15 + SH + SEQ.NumPlanes]
        mov     [rdi + AV2_OUTQ.num_planes], eax
        mov     eax, [r15 + SH + SEQ.film_grain_params_present]
        mov     [rdi + AV2_OUTQ.grain_present], eax
        mov     eax, [r15 + AV2D.OrderHint]
        mov     [rdi + AV2_OUTQ.order_hint], eax
        mov     rax, [r15 + AV2D.cur]
.hold:  mov     [rdi + AV2_OUTQ.frame], rax
        test    rax, rax
        jz      .g
        inc     dword [rax + FR.refcnt]
.g:     push    rdi
        lea     rdi, [rdi + AV2_OUTQ.grain]
        mov     ecx, FGP_SIZE
        rep     movsb
        pop     rdi
        inc     dword [r15 + AV2D.out_count]
.count: inc     dword [r15 + AV2D.outputs_total]
        ; "has been output" (invocations with index < 0 and
        ; ShowExistingFrame == 1 are ignored)
        test    r12d, r12d
        js      .curm
        REFP    rdx, edx, r12d
        mov     edi, [rdx + REFS.RefCounter]
        call    mark_output
        jmp     .r
.curm:  test    ebp, ebp
        jnz     .r
        mov     dword [r15 + HP.cur_output_done], 1
        mov     edi, [r15 + AV2D.FrameCounter]
        call    mark_output
        jmp     .r
.full:  mov     esi, AV2_ENOMEM
        call    br_fail
.r:     pop     r12
        pop     rbp
        pop     rbx
        ret

; output_frame_buffers(edi = refIdx, -1 = current) (7.21.6)
output_frame_buffers:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r12d, edi
.again: mov     edi, r12d
        call    output_ordering
        mov     ebp, eax                ; outputHint
        mov     r13d, r12d              ; outIdx
        xor     ebx, ebx
.l:     cmp     ebx, [r15 + SH + SEQ.NumRefFrames]
        jae     .chk
        mov     edi, ebx
        call    is_frame_eligible_for_output
        test    eax, eax
        jz      .n
        mov     edi, ebx
        call    output_ordering
        cmp     eax, ebp
        jge     .n
        mov     ebp, eax
        mov     r13d, ebx
.n:     inc     ebx
        jmp     .l
.chk:   cmp     r13d, r12d
        je      .self
        mov     edi, r13d
        call    output_process
        CHK     .r
        jmp     .again
.self:  mov     edi, r12d
        call    output_process
        ; output successive frames (7.21.3) from outputHint
        mov     r14d, 1                 ; k
.k:     cmp     r14d, [r15 + SH + SEQ.NumRefFrames]
        ja      .r
        lea     r13d, [ebp + r14d]      ; targetHint
        xor     r12d, r12d              ; madeOutput
        xor     ebx, ebx
.ki:    cmp     ebx, [r15 + SH + SEQ.NumRefFrames]
        jae     .kd
        mov     edi, ebx
        call    output_ordering
        cmp     eax, r13d
        jne     .kn
        mov     edi, ebx
        call    is_frame_eligible_for_output
        test    eax, eax
        jz      .kn
        mov     edi, ebx
        call    output_process
        mov     r12d, 1
.kn:    inc     ebx
        jmp     .ki
.kd:    test    r12d, r12d
        jz      .r
        inc     r14d
        jmp     .k
.r:     pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; flush_implicit_output_frames(edi = olkLimit) (7.21.5)
flush_implicit_output_frames:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r14d, edi
.again: mov     r12d, -1                ; outIdx
        mov     r13d, -1                ; outputOrder
        xor     ebx, ebx
.l:     cmp     ebx, NUM_REF_FRAMES
        jae     .d
        mov     edi, ebx
        call    is_frame_eligible_for_output
        test    eax, eax
        jz      .n
        REFP    rbp, ebp, ebx
        cmp     r12d, -1
        je      .ol
        mov     eax, [rbp + REFS.RefOutputOrder]
        cmp     eax, r13d
        jg      .n
.ol:    test    r14d, r14d
        jz      .take
        mov     eax, [rbp + REFS.RefOrderHint]
        cmp     eax, [r15 + AV2D.OlkTUOrderHint]
        jge     .n
.take:  mov     r12d, ebx
        mov     r13d, [rbp + REFS.RefOutputOrder]
.n:     inc     ebx
        jmp     .l
.d:     cmp     r12d, -1
        je      .r
        mov     edi, r12d
        call    output_process
        CHK     .r
        jmp     .again
.r:     pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ===================================================== frame record pool

; release a FR reference: rdi = FR* or 0
fr_release:
        test    rdi, rdi
        jz      .r
        dec     dword [rdi + FR.refcnt]
.r:     ret

; ============================================ reference update (7.23)

ref_update:
        push    rbx
        push    rbp
        push    r12
        push    r13
        cmp     dword [r15 + AV2D.FrameCounterValid], 0
        jne     .inc
        mov     dword [r15 + AV2D.FrameCounterValid], 1
        mov     dword [r15 + AV2D.FrameCounter], 0
        jmp     .go
.inc:   inc     dword [r15 + AV2D.FrameCounter]
.go:    mov     r12d, 1                 ; first
        mov     edi, -1
        call    output_ordering
        mov     r13d, eax               ; output_ordering( -1 )
        xor     ebx, ebx
.l:     bt      dword [r15 + AV2D.refresh_frame_flags], ebx
        jnc     .n
        mov     edi, ebx
        call    is_frame_eligible_for_output
        test    eax, eax
        jz      .v
        mov     edi, ebx
        call    output_frame_buffers
.v:     mov     eax, 1
        mov     ecx, [r15 + AV2D.FrameType]
        cmp     ecx, KEY_FRAME
        je      .vf
        cmp     ecx, SWITCH_FRAME
        jne     .vs
.vf:    mov     eax, r12d
.vs:    mov     [r15 + AV2D.RefValid + rbx], al
        xor     r12d, r12d
        REFP    rbp, ebp, ebx
        irp f, FrameWidth:RefFrameWidth, FrameHeight:RefFrameHeight, CropWidth:RefCropWidth, \
               CropHeight:RefCropHeight, CropLeft:RefCropLeft, CropTop:RefCropTop, MiCols:RefMiCols, \
               MiRows:RefMiRows, FrameType:RefFrameType, LongTermId:RefLongTermId, \
               implicit_output_frame:RefImplicitOutputFrame, immediate_output_frame:RefImmediateOutputFrame, \
               OrderHint:RefOrderHint, OrderHintLsbs:RefOrderHintLsbs, base_q_idx:RefBaseQIdx, \
               DeltaQUAc:RefDeltaQUAc, DeltaQVAc:RefDeltaQVAc, NumFilterClasses:RefNumFilterClasses, \
               FrameCounter:RefCounter, NumTotalRefs:RefNumTotalRefs, obu_tlayer_id:RefTLayerId, \
               obu_mlayer_id:RefMLayerId, CcsoLumaSizeLog2:CcsoLumaSizeLog2 {
        match src:dst, f \{
        mov     eax, [r15 + AV2D.\#src]
        mov     [rbp + REFS.\#dst], eax
        \}
        }
        irp f, SubsamplingX:RefSubsamplingX, SubsamplingY:RefSubsamplingY, BitDepth:RefBitDepth, \
               NumPlanes:RefNumPlanes, film_grain_params_present:RefFilmGrainPresent {
        match src:dst, f \{
        mov     eax, [r15 + SH + SEQ.\#src]
        mov     [rbp + REFS.\#dst], eax
        \}
        }
        mov     [rbp + REFS.RefOutputOrder], r13d
        mov     dword [rbp + REFS.RefOutput], 0
        lea     rsi, [r15 + AV2D.frame_filters_on]
        lea     rdi, [rbp + REFS.RefFrameFiltersOn]
        mov     ecx, 3
        rep     movsd
        lea     rsi, [r15 + AV2D.OrderHints]
        lea     rdi, [rbp + REFS.SavedOrderHints]
        mov     ecx, REFS_PER_FRAME
        rep     movsd
        lea     rsi, [r15 + AV2D.gm_params]
        lea     rdi, [rbp + REFS.SavedGmParams]
        mov     ecx, REFS_PER_FRAME * 6
        rep     movsd
        lea     rsi, [r15 + AV2D.FrameLrWienerNs]
        lea     rdi, [rbp + REFS.RefFrameLrWienerNs]
        mov     ecx, WIENER_NS_PLANES * WIENER_NS_CLASSES * WIENER_NS_CHROMA_COEFFS
        rep     movsw
        lea     rsi, [r15 + AV2D.ccso]
        lea     rdi, [rbp + REFS.ccso]
        mov     ecx, 3 * CCSOP_SIZE
        rep     movsb
        cmp     dword [r15 + SH + SEQ.film_grain_params_present], 0
        je      .fr
        lea     rsi, [r15 + AV2D.grain_cur]
        lea     rdi, [rbp + REFS.grain]
        mov     ecx, FGP_SIZE
        rep     movsb
.fr:    ; FrameStore / SavedMvs / SavedSegmentIds / CDFs / CcsoBlks: the
        ; slot takes a reference on the current frame record
        mov     rdi, [r15 + AV2D.slot + rbx * 8]
        call    fr_release
        mov     rax, [r15 + AV2D.cur]
        mov     [r15 + AV2D.slot + rbx * 8], rax
        test    rax, rax
        jz      .n
        inc     dword [rax + FR.refcnt]
.n:     inc     ebx
        cmp     ebx, NUM_REF_FRAMES
        jb      .l
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; Tail of decode_frame_wrapup (7.2) after the filter steps: save grain
; params at NUM_REF_FRAMES, reference update, output decision; records the
; header report entry.  -> eax status
wrapup_tail:
        mov     dword [r15 + HP.cur_output_done], 0
        lea     rsi, [r15 + AV2D.grain]
        lea     rdi, [r15 + AV2D.grain_cur]
        mov     ecx, FGP_SIZE
        rep     movsb
        call    record_hdr_info
        call    ref_update
        CHK     .r
        cmp     dword [r15 + AV2D.ShowExistingFrame], 0
        je      .imm
        mov     edi, -1
        cmp     dword [r15 + AV2D.derive_sef_order_hint], 0
        je      .ofb
        mov     edi, [r15 + AV2D.frame_to_show_map_idx]
.ofb:   call    output_frame_buffers
        jmp     .r
.imm:   cmp     dword [r15 + AV2D.immediate_output_frame], 0
        je      .r
        cmp     dword [r15 + HP.cur_output_done], 0
        jne     .r
        mov     edi, -1
        call    output_frame_buffers
.r:     mov     rdi, [r15 + AV2D.cur]
        call    fr_release
        mov     qword [r15 + AV2D.cur], 0
        mov     dword [r15 + AV2D.SeenFrameHeader], 0
        mov     eax, [r15 + AV2D.br_err]
        ret

; append an AV2_HDRINFO entry when the caller supplied a report array
record_hdr_info:
        mov     rdi, [r15 + AV2D.hdr_info]
        test    rdi, rdi
        jz      .r
        mov     eax, [r15 + AV2D.hdr_info_count]
        cmp     eax, [r15 + AV2D.hdr_info_cap]
        jae     .r
        inc     dword [r15 + AV2D.hdr_info_count]
        imul    eax, eax, AV2_HDRINFO_SIZE
        add     rdi, rax
        irp f, obu_type:obu_type, ShowExistingFrame:show_existing, FrameType:frame_type, \
               immediate_output_frame:immediate_output_frame, implicit_output_frame:implicit_output_frame, \
               FrameWidth:frame_width, FrameHeight:frame_height, base_q_idx:base_q_idx, \
               TileCols:tile_cols, TileRows:tile_rows, refresh_frame_flags:refresh_frame_flags, \
               OrderHint:order_hint, NumFrameHeaderBits:header_bits, primary_ref_frame:primary_ref_frame, \
               TipFrameMode:tip_frame_mode, TxMode:tx_mode, reference_select:reference_select, \
               NumTotalRefs:num_total_refs, cdef_frame_enable:cdef_frame_enable, \
               ccso_frame_flag:ccso_frame_flag, gdf_frame_enable:gdf_frame_enable, \
               delta_q_present:delta_q_present {
        match src:dst, f \{
        mov     eax, [r15 + AV2D.\#src]
        mov     [rdi + AV2_HDRINFO.\#dst], eax
        \}
        }
        irp i, 0, 1, 2 {
        mov     eax, [r15 + AV2D.FrameRestorationType + i * 4]
        mov     [rdi + AV2_HDRINFO.frame_restoration_type + i * 4], eax
        }
        mov     eax, [r15 + AV2D.TileNum]
        mov     [rdi + AV2_HDRINFO.tiles_seen], eax
.r:     ret

; ================================================= tile groups (5.19, 5.20.1)

; frame_header( isFirst = edi ) (5.18.1) -> eax status; sets the walker
; phase for the frame.
frame_header:
        push    rbx
        push    r12
        sub     rsp, 8
        test    edi, edi
        jz      .copy
        cmp     dword [r15 + AV2D.SeenFrameHeader], 0
        jne     .format
        mov     dword [r15 + AV2D.SeenFrameHeader], 1
        mov     dword [r15 + AV2D.CountFrameHeaderForLevelConstraint], 1
        mov     dword [r15 + AV2D.FrameSymbolCount], 0
        mov     dword [r15 + AV2D.TileNum], 0
        mov     rbx, [r15 + AV2D.br_pos]
        call    frame_header_info
        test    eax, eax
        jnz     .ret
        mov     rax, [r15 + AV2D.br_pos]
        sub     rax, rbx
        mov     [r15 + AV2D.NumFrameHeaderBits], eax
        mov     dword [r15 + AV2D.FirstPictureInTU], 0
        mov     dword [r15 + HP.frame_has_tiles], 0
        cmp     dword [r15 + AV2D.ShowExistingFrame], 0
        jne     .sef
        mov     dword [r15 + HP.pending_frame], 1
        cmp     dword [r15 + AV2D.IsBridge], 0
        je      .nb
        ; tile_group_payload( 0 ) of a bridge frame
        mov     eax, [r15 + AV2D.NumTiles]
        mov     dword [r15 + AV2D.tg_start], 0
        dec     eax
        mov     [r15 + AV2D.tg_end], eax
        mov     qword [r15 + HP.tg_sz], 0
        mov     dword [r15 + HP.tile_out], 0
        mov     dword [r15 + HP.phase], PH_TILES
        jmp     .ok
.nb:    cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_AS_OUTPUT
        je      .wrap
        cmp     dword [r15 + AV2D.bru_inactive], 0
        je      .ok
.wrap:  mov     dword [r15 + HP.phase], PH_WRAP
        jmp     .ok
.sef:   mov     dword [r15 + HP.phase], PH_WRAP
        jmp     .ok
.copy:  mov     dword [r15 + AV2D.CountFrameHeaderForLevelConstraint], 0
        cmp     dword [r15 + AV2D.SeenFrameHeader], 0
        je      .format
        ; frame_header_copy(): the copy may be skipped (6.17.1)
        mov     eax, [r15 + AV2D.NumFrameHeaderBits]
        add     rax, [r15 + AV2D.br_pos]
        cmp     rax, [r15 + AV2D.br_end]
        ja      .bounds
        mov     [r15 + AV2D.br_pos], rax
.ok:    xor     eax, eax
        jmp     .ret
.bounds:
        mov     eax, AV2_EBOUNDS
        jmp     .ret
.format:
        mov     eax, AV2_EFORMAT
.ret:   add     rsp, 8
        pop     r12
        pop     rbx
        ret

; tile_group_obu( sz ) (5.19) for the current OBU -> eax status
tile_group_obu:
        push    rbx
        push    r12
        sub     rsp, 8
        RDF     is_first_tile_group, 1
        mov     ebx, 1
        test    eax, eax
        jnz     .fh
        RD      1                       ; frame_header_present_flag
        mov     ebx, eax
.fh:    CHK     .fail
        test    ebx, ebx
        jz      .nofh
        mov     edi, [r15 + AV2D.is_first_tile_group]
        call    frame_header
        test    eax, eax
        jnz     .ret
        jmp     .bru
.nofh:  cmp     dword [r15 + AV2D.SeenFrameHeader], 0
        je      .format
.bru:   cmp     dword [r15 + AV2D.bru_inactive], 0
        je      .tiles
        call    br_trailing
        jmp     .fail
.tiles: cmp     dword [r15 + AV2D.ShowExistingFrame], 0
        jne     .format
        mov     r12d, [r15 + AV2D.NumTiles]
        xor     eax, eax
        cmp     r12d, 1
        jbe     .se
        RD      1                       ; tile_start_and_end_present_flag
.se:    test    eax, eax
        jnz     .tse
        mov     dword [r15 + AV2D.tg_start], 0
        lea     eax, [r12d - 1]
        mov     [r15 + AV2D.tg_end], eax
        jmp     .chk
.tse:   mov     ebx, [r15 + AV2D.TileColsLog2]
        add     ebx, [r15 + AV2D.TileRowsLog2]
        RD      ebx
        mov     [r15 + AV2D.tg_start], eax
        RD      ebx
        mov     [r15 + AV2D.tg_end], eax
.chk:   CHK     .fail
        mov     eax, [r15 + AV2D.tg_start]
        cmp     eax, [r15 + AV2D.TileNum]
        jne     .format
        cmp     eax, [r15 + AV2D.tg_end]
        ja      .format
        mov     eax, [r15 + AV2D.tg_end]
        cmp     eax, r12d
        jae     .format
        cmp     dword [r15 + AV2D.use_bru], 0
        je      .al
        cmp     r12d, 1
        ja      .bt
        mov     byte [r15 + AV2D.BruTileActives], 1
        jmp     .al
.bt:    mov     ebx, [r15 + AV2D.tg_start]
.btl:   cmp     ebx, [r15 + AV2D.tg_end]
        ja      .al
        RD      1
        mov     [r15 + AV2D.BruTileActives + rbx], al
        inc     ebx
        jmp     .btl
.al:    call    br_byte_alignment
        CHK     .fail
        mov     rax, [r15 + AV2D.br_pos]
        shr     rax, 3
        add     rax, [r15 + AV2D.br_data]
        mov     [r15 + HP.tg_data], rax
        mov     rcx, [r15 + AV2D.br_end]
        shr     rcx, 3
        add     rcx, [r15 + AV2D.br_data]
        sub     rcx, rax
        mov     [r15 + HP.tg_sz], rcx
        mov     dword [r15 + HP.tile_out], 0
        mov     dword [r15 + HP.phase], PH_TILES
        xor     eax, eax
        jmp     .ret
.format:
        mov     esi, AV2_EFORMAT
        call    br_fail
.fail:  mov     eax, [r15 + AV2D.br_err]
.ret:   add     rsp, 8
        pop     r12
        pop     rbx
        ret

; tile_bounds(edi = TileNum): MiRowStart / MiRowEnd / MiColStart /
; MiColEnd, BruTileActive and the CurrentQIndex reset of that tile
; (tile_group_payload's per-tile state, 5.20.1); leaf, clobbers rax, rcx,
; rdx.
tile_bounds:
        mov     eax, edi
        xor     edx, edx
        div     dword [r15 + AV2D.TileCols]  ; eax = tileRow, edx = tileCol
        mov     ecx, [r15 + AV2D.MiRowStarts + rax * 4]
        mov     [r15 + AV2D.MiRowStart], ecx
        mov     ecx, [r15 + AV2D.MiRowStarts + rax * 4 + 4]
        mov     [r15 + AV2D.MiRowEnd], ecx
        mov     ecx, [r15 + AV2D.MiColStarts + rdx * 4]
        mov     [r15 + AV2D.MiColStart], ecx
        mov     ecx, [r15 + AV2D.MiColStarts + rdx * 4 + 4]
        mov     [r15 + AV2D.MiColEnd], ecx
        xor     ecx, ecx
        cmp     dword [r15 + AV2D.use_bru], 0
        je      .ba
        mov     ecx, edi
        movzx   ecx, byte [r15 + AV2D.BruTileActives + rcx]
.ba:    mov     [r15 + AV2D.BruTileActive], ecx
        mov     eax, [r15 + AV2D.base_q_idx]
        mov     [r15 + AV2D.CurrentQIndex], eax
        ret

; Deliver tile TileNum of tile_group_payload (5.20.1) -> eax status
; (sets HP.tile_data / tile_size and the tile bounds).
next_tile:
        mov     edi, [r15 + AV2D.TileNum]
        call    tile_bounds
        mov     rax, [r15 + HP.tg_data]
        mov     rcx, [r15 + HP.tg_sz]
        mov     [r15 + HP.tile_data], rax
        mov     edx, [r15 + AV2D.TileNum]
        cmp     edx, [r15 + AV2D.tg_end]
        je      .last
        cmp     dword [r15 + AV2D.IsBridge], 0
        jne     .zero
        ; tile_size_minus_1 le( TileSizeBytes )
        mov     r8d, [r15 + AV2D.TileSizeBytes]
        cmp     rcx, r8
        jb      .bounds
        xor     edx, edx
        mov     r9d, r8d
.le:    dec     r9d
        js      .led
        shl     edx, 8
        movzx   r10d, byte [rax + r9]
        or      edx, r10d
        jmp     .le
.led:   inc     rdx                     ; tileSize
        add     rax, r8
        sub     rcx, r8
        cmp     rcx, rdx
        jb      .bounds
        mov     [r15 + HP.tile_data], rax
        mov     [r15 + HP.tile_size], rdx
        add     rax, rdx
        sub     rcx, rdx
        mov     [r15 + HP.tg_data], rax
        mov     [r15 + HP.tg_sz], rcx
        jmp     .ok
.zero:  mov     qword [r15 + HP.tile_size], 0
        jmp     .ok
.last:  mov     [r15 + HP.tile_size], rcx
        add     rax, rcx
        mov     [r15 + HP.tg_data], rax
        mov     qword [r15 + HP.tg_sz], 0
.ok:    xor     eax, eax
        ret
.bounds:
        mov     eax, AV2_EBOUNDS
        ret

; ============================================================ OBU walker

; leb128 from bytes [rsi, rdx) -> rax value, rsi advanced; CF on error
read_leb128:
        xor     eax, eax
        xor     ecx, ecx
.l:     cmp     rsi, rdx
        jae     .bad
        movzx   r8d, byte [rsi]
        inc     rsi
        mov     r9, r8
        and     r9d, 0x7f
        shl     r9, cl
        or      rax, r9
        test    r8b, 0x80
        jz      .done
        add     ecx, 7
        cmp     ecx, 56
        jb      .l
.bad:   stc
        ret
.done:  mov     r8, rax
        shr     r8, 32
        jnz     .bad
        clc
        ret

; hdr_step() -> eax status, edx event (see the file header)
hdr_step:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
.top:   cmp     dword [r15 + HP.pending_frame], 0
        je      .ph
        mov     dword [r15 + HP.pending_frame], 0
        mov     edx, EV_FRAME
        jmp     .okev
.ph:    mov     eax, [r15 + HP.phase]
        cmp     eax, PH_WRAP
        jne     .p2
        mov     dword [r15 + HP.phase], PH_DONE
        mov     edx, EV_FRAME_DONE
        jmp     .okev
.p2:    cmp     eax, PH_DONE
        jne     .p3
        mov     dword [r15 + HP.phase], PH_OBUS
        call    wrapup_tail
        test    eax, eax
        jnz     .err
        jmp     .top
.p3:    cmp     eax, PH_TILES
        jne     .obu
        cmp     dword [r15 + HP.tile_out], 0
        je      .tn
        mov     dword [r15 + HP.tile_out], 0
        inc     dword [r15 + AV2D.TileNum]
.tn:    mov     eax, [r15 + AV2D.TileNum]
        cmp     eax, [r15 + AV2D.tg_end]
        jg      .tgdone
        call    next_tile
        test    eax, eax
        jnz     .err
        mov     dword [r15 + HP.frame_has_tiles], 1
        mov     dword [r15 + HP.tile_out], 1
        mov     edx, EV_TILE
        jmp     .okev
.tgdone:
        mov     dword [r15 + HP.phase], PH_OBUS
        mov     eax, [r15 + AV2D.tg_end]
        inc     eax
        cmp     eax, [r15 + AV2D.NumTiles]
        jne     .obu
        mov     dword [r15 + HP.phase], PH_DONE
        mov     edx, EV_FRAME_DONE
        jmp     .okev
        ; ---- next OBU
.obu:   mov     rsi, [r15 + HP.in_data]
        mov     rdx, [r15 + HP.in_end]
        cmp     rsi, rdx
        jae     .end
        call    read_leb128
        jc      .bounds
        mov     rcx, rdx
        sub     rcx, rsi
        cmp     rax, rcx
        ja      .bounds
        test    rax, rax
        jz      .format
        lea     rcx, [rsi + rax]
        mov     [r15 + HP.in_data], rcx
        mov     [r15 + AV2D.br_data], rsi
        shl     rax, 3
        mov     [r15 + AV2D.br_end], rax
        mov     qword [r15 + AV2D.br_pos], 0
        mov     dword [r15 + AV2D.br_err], 0
        ; obu_header()
        RDF     obu_header_extension_flag, 1
        RDF     obu_type, 5
        RDF     obu_tlayer_id, 2
        xor     ecx, ecx
        mov     edx, 0
        cmp     dword [r15 + AV2D.obu_header_extension_flag], 0
        je      .noext
        RD      3
        mov     ecx, eax
        RD      5
        mov     edx, eax
        jmp     .lay
.noext: mov     eax, [r15 + AV2D.obu_type]
        cmp     eax, OBU_MSDO
        je      .glob
        cmp     eax, OBU_TEMPORAL_DELIMITER
        jne     .lay
.glob:  mov     edx, GLOBAL_XLAYER_ID
.lay:   mov     [r15 + AV2D.obu_mlayer_id], ecx
        mov     [r15 + AV2D.obu_xlayer_id], edx
        CHK     .brerr
        ; 6.2.2 layer constraints
        mov     eax, [r15 + AV2D.obu_type]
        cmp     edx, GLOBAL_XLAYER_ID
        jne     .nglob
        mov     ecx, [r15 + AV2D.obu_tlayer_id]
        or      ecx, [r15 + AV2D.obu_mlayer_id]
        jnz     .format
        irp t, OBU_TEMPORAL_DELIMITER, OBU_BUFFER_REMOVAL_TIMING, OBU_METADATA_SHORT, OBU_METADATA_GROUP, \
               OBU_LAYER_CONFIGURATION_RECORD, OBU_ATLAS_SEGMENT, OBU_OPERATING_POINT_SET, OBU_MSDO, OBU_PADDING {
        cmp     eax, t
        je      .lok
        }
        cmp     eax, 26
        jae     .lok
        test    eax, eax
        jz      .lok
        jmp     .format
.nglob: cmp     eax, OBU_MSDO
        je      .format
        cmp     eax, OBU_TEMPORAL_DELIMITER
        je      .format
        ; select the decoded extended layer (7.1 extraction)
        mov     ecx, [r15 + AV2D.decode_xlayer]
        cmp     ecx, -1
        jne     .xs
        mov     [r15 + AV2D.decode_xlayer], edx
        mov     ecx, edx
.xs:    cmp     ecx, edx
        jne     .obu
.lok:   mov     ecx, [r15 + AV2D.obu_tlayer_id]
        or      ecx, [r15 + AV2D.obu_mlayer_id]
        jz      .l2
        irp t, OBU_SEQUENCE_HEADER, OBU_LAYER_CONFIGURATION_RECORD, OBU_OPERATING_POINT_SET, OBU_ATLAS_SEGMENT {
        cmp     eax, t
        je      .format
        }
.l2:    cmp     dword [r15 + AV2D.obu_tlayer_id], 0
        je      .disp
        irp t, OBU_CLOSED_LOOP_KEY, OBU_OPEN_LOOP_KEY, OBU_SWITCH, OBU_RAS_FRAME {
        cmp     eax, t
        je      .format
        }
        ; ---- dispatch
.disp:  cmp     eax, OBU_SEQUENCE_HEADER
        jne     .d1
        call    parse_sequence_header
        jmp     .after
.d1:    cmp     eax, OBU_TEMPORAL_DELIMITER
        jne     .d2
        mov     dword [r15 + AV2D.FirstPictureInTU], 1
        mov     dword [r15 + AV2D.SeenFrameHeader], 0
        lea     rdi, [r15 + AV2D.QmProtected]
        xor     eax, eax
        mov     ecx, NUM_CUSTOM_QMS
        rep     stosb
        call    trailing_if_payload
        jmp     .after
.d2:    cmp     eax, OBU_MSDO
        jne     .d3
        call    parse_msdo
        jmp     .after
.d3:    cmp     eax, OBU_MULTI_FRAME_HEADER
        jne     .d4
        call    parse_mfh
        jmp     .after
.d4:    call    is_sef
        jnz     .fhdr
        call    is_tip_frame
        jnz     .fhdr
        mov     eax, [r15 + AV2D.obu_type]
        cmp     eax, OBU_BRIDGE_FRAME
        jne     .d5
.fhdr:  mov     edi, 1
        call    frame_header
        test    eax, eax
        jnz     .err
        call    br_trailing
        jmp     .after
.d5:    irp t, OBU_LEADING_TILE_GROUP, OBU_REGULAR_TILE_GROUP, OBU_CLOSED_LOOP_KEY, OBU_OPEN_LOOP_KEY, OBU_SWITCH, OBU_RAS_FRAME {
        cmp     eax, t
        je      .tg
        }
        cmp     eax, OBU_QUANTIZATION_MATRIX
        jne     .d6
        call    parse_qm_obu
        jmp     .after
.d6:    cmp     eax, OBU_FILM_GRAIN
        jne     .d7
        call    parse_film_grain_obu
        jmp     .after
.d7:    cmp     eax, OBU_CONTENT_INTERPRETATION
        jne     .obu                    ; ignored OBU types (file header)
        call    parse_ci_obu
        jmp     .after
.tg:    call    tile_group_obu
.after: test    eax, eax
        jnz     .err
        CHK     .brerr
        jmp     .top
.end:   xor     eax, eax
        mov     edx, EV_END
        jmp     .ret
.okev:  xor     eax, eax
        jmp     .ret
.brerr: mov     eax, [r15 + AV2D.br_err]
        jmp     .err
.bounds:
        mov     eax, AV2_EBOUNDS
        jmp     .err
.format:
        mov     eax, AV2_EFORMAT
.err:   mov     [r15 + AV2D.err], eax
        mov     edx, EV_END
.ret:   add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; trailing_bits for an OBU whose syntax is empty when obuPayloadSize > 0
trailing_if_payload:
        mov     rax, [r15 + AV2D.br_end]
        cmp     rax, [r15 + AV2D.br_pos]
        jbe     .r
        call    br_trailing
.r:     mov     eax, [r15 + AV2D.br_err]
        ret

; ================================================================ public API

; av2_dec_work_size(edi = max_w, esi = max_h) -> rax bytes (0: too large)
av2_dec_work_size:
        push    rbx
        sub     rsp, 64
        mov     rdx, rsp
        call    layout
        add     rsp, 64
        pop     rbx
        ret

; layout(edi = max_w, esi = max_h, rdx = scratch qword[8]) -> rax total
; bytes; [rdx] = plane_w, [rdx+8] = plane_h, [rdx+16] = mi_stride,
; [rdx+24] = mi_rows_alloc.  Carved arrays follow AV2D in the order of
; av2_dec_init.
layout:
        mov     eax, AV2D_SIZE
        mov     r8d, edi
        or      r8d, esi
        jz      .r
        cmp     edi, 65536
        ja      .big
        cmp     esi, 65536
        ja      .big
        lea     eax, [edi + 7 + AV2_FRAME_PAD]
        add     eax, 63
        and     eax, -64
        mov     [rdx], rax              ; plane_w
        lea     ecx, [esi + 7 + AV2_FRAME_PAD]
        and     ecx, -8
        mov     [rdx + 8], rcx          ; plane_h
        lea     r8d, [edi + 7]
        shr     r8d, 2
        add     r8d, AV2_MI_PAD + 1
        and     r8d, -2
        mov     [rdx + 16], r8          ; mi_stride
        lea     r9d, [esi + 7]
        shr     r9d, 2
        add     r9d, AV2_MI_PAD + 1
        and     r9d, -2
        mov     [rdx + 24], r9          ; mi_rows_alloc
        ; per frame record: planes + CDF ctx + segment ids + mf + ccso blks
        imul    rax, rcx                ; luma samples
        mov     r10, rax
        shr     r10, 1                  ; both chroma planes (4:2:0)
        add     rax, r10
        add     rax, rax                ; u16
        mov     r10, r8
        imul    r10, r9                 ; MI count
        mov     r11, r10
        add     rax, r11                ; segment ids
        mov     r11, r10
        shl     r11, 2                  ; AV2_MF_ENTRY per 8x8 = 4 per MI
        add     rax, r11
        add     rax, r10                ; CcsoBlks (3 planes at >= 64 luma: < MI count)
        add     rax, AV2_CDF_CTX_BYTES + FR_SIZE + FB_SIZE + 4 * 64
        imul    rax, rax, AV2_FRAME_POOL
        ; film grain output set: the planes of one more frame
        mov     r11, [rdx]
        imul    r11, rcx
        lea     r11, [r11 + r11 * 2]            ; u16 luma + both 4:2:0 chroma
        add     r11, 2 * 64 + 2 * 64
        add     rax, r11
        ; per-MI carved arrays
        mov     r11, r10
        imul    r11, r11, MI_SIZE_BYTES + WARP_MI_BYTES + PAL_MI_BYTES + 1 + 2 + AV2_MF_WORK_PER_MI
        add     rax, r11
        ; contexts (above: 3+3+2+1 rows of mi_stride, left: same of rows)
        lea     r11, [r8 + r9]
        imul    r11, r11, 9
        add     rax, r11
        ; LR units (3 planes, 32-sample units at worst)
        mov     r11, r10
        shr     r11, 6
        add     r11, r8
        add     r11, r9
        imul    r11, r11, 3 * LRU_SIZE
        add     rax, r11
        add     rax, 3 * AV2_CDF_CTX_BYTES + 64 * 16 + AV2D_SIZE + 64
        add     rax, AV2_MAX_TILES * 16 + AV2_CDF_SAVE_SLOTS * AV2_CDF_CTX_BYTES + 2 * 64
        ; av2_post work area (AV2D.post_lines)
        mov     r11, rax
        mov     edi, [rdx]
        mov     esi, [rdx + 8]
        mov     edx, [rdx + 16]
        call    av2_post_work_bytes
        add     rax, r11
.r:     ret
.big:   xor     eax, eax
        ret

; carve(r12 = cursor, rcx = bytes) -> rax = 64-aligned block, cursor moved
macro CARVE dst, bytes {
        mov     dst, r12
        add     r12, bytes
        add     r12, 63
        and     r12, -64
}

; context defaults shared by av2_dec_init and av2_probe
ctx_defaults:
        mov     dword [r15 + AV2D.decode_xlayer], -1
        xor     ecx, ecx
.r:     REFP    rdx, edx, ecx
        mov     dword [rdx + REFS.RefImplicitOutputFrame], -1
        mov     dword [rdx + REFS.RefLongTermId], -1
        inc     ecx
        cmp     ecx, NUM_REF_FRAMES
        jb      .r
        xor     ecx, ecx
.q:     mov     byte [r15 + AV2D.QmMLayerId + rcx], -1
        mov     byte [r15 + AV2D.QmTLayerId + rcx], -1
        inc     ecx
        cmp     ecx, NUM_CUSTOM_QMS
        jb      .q
        mov     dword [r15 + AV2D.ci_color_primaries], CP_UNSPECIFIED
        mov     dword [r15 + AV2D.ci_transfer_characteristics], TC_UNSPECIFIED
        mov     dword [r15 + AV2D.ci_matrix_coefficients], MC_UNSPECIFIED
        ret

; av2_dec_init(rdi = work, rsi = bytes, edx = max_w, ecx = max_h) -> eax.
; max_w = max_h = 0 creates a header-only context (av2_dec_parse_headers).
av2_dec_init:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, 72
        mov     eax, AV2_EINVAL
        test    rdi, rdi
        jz      .ret
        test    rdi, 63
        jnz     .ret
        mov     r15, rdi
        mov     rbx, rsi
        mov     [rsp + 64], edx
        mov     [rsp + 68], ecx
        mov     edi, edx
        mov     esi, ecx
        mov     rdx, rsp
        call    layout
        test    rax, rax
        jz      .nomem
        cmp     rax, rbx
        ja      .nomem
        mov     rdi, r15
        mov     rcx, AV2D_SIZE / 8
        xor     eax, eax
        rep     stosq
        mov     dword [r15 + AV2D.magic], AV2D_MAGIC
        mov     eax, [rsp + 64]
        mov     [r15 + AV2D.max_w], eax
        mov     eax, [rsp + 68]
        mov     [r15 + AV2D.max_h], eax
        lea     rax, [r15 + rbx]
        mov     [r15 + AV2D.work_end], rax
        call    ctx_defaults
        mov     eax, [rsp + 64]
        or      eax, [rsp + 68]
        jnz     .carve
        mov     dword [r15 + AV2D.parse_only], 1
        xor     eax, eax
        jmp     .ret
.carve: mov     rax, [rsp + 0]
        mov     [r15 + AV2D.plane_w], eax
        mov     rax, [rsp + 8]
        mov     [r15 + AV2D.plane_h], eax
        mov     rax, [rsp + 16]
        mov     [r15 + AV2D.mi_stride], eax
        mov     rax, [rsp + 24]
        mov     [r15 + AV2D.mi_rows_alloc], eax
        mov     r13d, [r15 + AV2D.mi_stride]
        imul    r13d, [r15 + AV2D.mi_rows_alloc]   ; MI count
        lea     r12, [r15 + AV2D_SIZE]
        mov     r14d, [r15 + AV2D.plane_w]
        imul    r14d, [r15 + AV2D.plane_h]         ; luma samples
        CARVE   rax, AV2_FRAME_POOL * FR_SIZE
        mov     [r15 + AV2D.pool], rax
        CARVE   rax, AV2_FRAME_POOL * FB_SIZE
        mov     [r15 + AV2D.fbs], rax
        ; frame and plane buffer records start zeroed (refcnt, refs and the
        ; frame state are read before written): the work area's content is
        ; unspecified
        mov     rdi, [r15 + AV2D.pool]
        mov     ecx, AV2_FRAME_POOL * FR_SIZE / 8
        xor     eax, eax
        rep     stosq
        mov     rdi, [r15 + AV2D.fbs]
        mov     ecx, AV2_FRAME_POOL * FB_SIZE / 8
        rep     stosq
        xor     ebp, ebp
.fr:    imul    ebx, ebp, FR_SIZE
        add     rbx, [r15 + AV2D.pool]
        mov     [rbx + FR.index], ebp
        mov     eax, [r15 + AV2D.plane_w]
        mov     [rbx + FR.stride_uv], eax       ; plane_w / 2 u16 samples (4:2:0)
        add     eax, eax
        mov     [rbx + FR.stride_y], eax
        ; record i starts on plane buffer i
        imul    edx, ebp, FB_SIZE
        add     rdx, [r15 + AV2D.fbs]
        mov     [rbx + FR.fb], rdx
        mov     dword [rdx + FB.refs], 1
        lea     rcx, [r14 + r14]
        CARVE   rax, rcx
        mov     [rbx + FR.y], rax
        mov     [rdx + FB.y], rax
        mov     ecx, r14d
        shr     ecx, 1
        CARVE   rax, rcx
        mov     [rbx + FR.u], rax
        mov     [rdx + FB.u], rax
        mov     ecx, r14d
        shr     ecx, 1
        CARVE   rax, rcx
        mov     [rbx + FR.v], rax
        mov     [rdx + FB.v], rax
        CARVE   rax, AV2_CDF_CTX_BYTES
        mov     [rbx + FR.cdf], rax
        CARVE   rax, r13
        mov     [rbx + FR.segment_ids], rax
        lea     rcx, [r13 * 4]
        CARVE   rax, rcx
        mov     [rbx + FR.mf], rax
        CARVE   rax, r13
        mov     [rbx + FR.ccso_blks], rax
        inc     ebp
        cmp     ebp, AV2_FRAME_POOL
        jb      .fr
        lea     rcx, [r14 + r14]
        CARVE   rax, rcx
        mov     [r15 + AV2D.grain_out], rax
        mov     ecx, r14d
        shr     ecx, 1
        CARVE   rax, rcx
        mov     [r15 + AV2D.grain_out + 8], rax
        CARVE   rax, rcx
        mov     [r15 + AV2D.grain_out + 16], rax
        mov     edi, [r15 + AV2D.plane_w]
        mov     esi, [r15 + AV2D.plane_h]
        mov     edx, [r15 + AV2D.mi_stride]
        call    av2_post_work_bytes
        mov     [r15 + AV2D.post_lines_bytes], rax
        CARVE   rdx, rax
        mov     [r15 + AV2D.post_lines], rdx
        imul    rcx, r13, MI_SIZE_BYTES
        CARVE   rax, rcx
        mov     [r15 + AV2D.mi], rax
        imul    rcx, r13, WARP_MI_BYTES
        CARVE   rax, rcx
        mov     [r15 + AV2D.warp_params], rax
        imul    rcx, r13, PAL_MI_BYTES
        CARVE   rax, rcx
        mov     [r15 + AV2D.pal_colors], rax
        CARVE   rax, r13
        mov     [r15 + AV2D.PrevSegmentIds], rax
        imul    rcx, r13, AV2_MF_WORK_PER_MI
        CARVE   rax, rcx
        mov     [r15 + AV2D.MotionField], rax
        mov     eax, [r15 + AV2D.mi_stride]
        shr     eax, 1
        mov     [r15 + AV2D.mf_stride], eax
        mov     eax, [r15 + AV2D.mi_rows_alloc]
        shr     eax, 1
        mov     [r15 + AV2D.mf_rows_alloc], eax
        mov     ecx, [r15 + AV2D.mi_stride]
        irp f, AboveLevelContext, AboveDcContext {
        irp i, 0, 8, 16 \{
        CARVE   rax, rcx
        mov     [r15 + AV2D.\#f + i], rax
        \}
        }
        CARVE   rax, rcx
        mov     [r15 + AV2D.AboveMiSizes], rax
        CARVE   rax, rcx
        mov     [r15 + AV2D.AboveMiSizes + 8], rax
        CARVE   rax, rcx
        mov     [r15 + AV2D.AboveSegPredContext], rax
        mov     ecx, [r15 + AV2D.mi_rows_alloc]
        irp f, LeftLevelContext, LeftDcContext {
        irp i, 0, 8, 16 \{
        CARVE   rax, rcx
        mov     [r15 + AV2D.\#f + i], rax
        \}
        }
        CARVE   rax, rcx
        mov     [r15 + AV2D.LeftMiSizes], rax
        CARVE   rax, rcx
        mov     [r15 + AV2D.LeftMiSizes + 8], rax
        CARVE   rax, rcx
        mov     [r15 + AV2D.LeftSegPredContext], rax
        ; cdef_idx / GdfBlks: one entry per 64x64 (16 MI)
        mov     eax, [r15 + AV2D.mi_stride]
        shr     eax, 4
        inc     eax
        mov     [r15 + AV2D.cdef_stride], eax
        mov     [r15 + AV2D.gdf_stride], eax
        mov     ecx, [r15 + AV2D.mi_rows_alloc]
        shr     ecx, 4
        inc     ecx
        imul    ecx, eax
        CARVE   rax, rcx
        mov     [r15 + AV2D.cdef_idx], rax
        CARVE   rax, rcx
        mov     [r15 + AV2D.GdfBlks], rax
        ; LR units: 32-sample units at worst (chroma), per plane
        mov     eax, [r15 + AV2D.mi_stride]
        shr     eax, 3
        inc     eax
        mov     ecx, [r15 + AV2D.mi_rows_alloc]
        shr     ecx, 3
        inc     ecx
        imul    ecx, eax
        imul    ecx, ecx, LRU_SIZE
        xor     ebp, ebp
.lr:    mov     [r15 + AV2D.lr_stride + rbp * 4], eax
        CARVE   rdx, rcx
        mov     [r15 + AV2D.lr + rbp * 8], rdx
        inc     ebp
        cmp     ebp, 3
        jb      .lr
        CARVE   rax, AV2_CDF_CTX_BYTES
        mov     [r15 + AV2D.cdf_frame], rax
        CARVE   rax, AV2_CDF_CTX_BYTES
        mov     [r15 + AV2D.cdf_tile], rax
        mov     [r15 + HP.cdf_tile_buf], rax
        CARVE   rax, AV2_CDF_CTX_BYTES
        mov     [r15 + AV2D.cdf_saved], rax
        CARVE   rax, AV2_MAX_TILES * 16
        mov     [r15 + HP.tile_recs], rax
        CARVE   rax, AV2_CDF_SAVE_SLOTS * AV2_CDF_CTX_BYTES
        mov     [r15 + HP.cdf_slots], rax
        cmp     r12, [r15 + AV2D.work_end]
        ja      .nomem
        xor     eax, eax
        jmp     .ret
.nomem: mov     eax, AV2_ENOMEM
.ret:   add     rsp, 72
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; av2_dec_parse_headers(rdi = header-only ctx, rsi = data, rdx = len) -> eax.
; Parses every OBU of the data (length-delimited, Annex B) through the
; frame layer without sample decoding; len = 0 flushes implicit outputs.
av2_dec_parse_headers:
        push    r15
        push    rbx
        sub     rsp, 8
        mov     eax, AV2_EINVAL
        test    rdi, rdi
        jz      .ret
        mov     r15, rdi
        cmp     dword [r15 + AV2D.magic], AV2D_MAGIC
        jne     .ret
        cmp     dword [r15 + AV2D.parse_only], 0
        je      .ret
        mov     eax, [r15 + AV2D.err]
        test    eax, eax
        jnz     .ret
        test    rdx, rdx
        jnz     .data
        mov     dword [r15 + AV2D.br_err], 0
        xor     edi, edi
        call    flush_implicit_output_frames
        mov     eax, [r15 + AV2D.br_err]
        jmp     .ret
.data:  mov     eax, AV2_EINVAL
        test    rsi, rsi
        jz      .ret
        mov     [r15 + HP.in_data], rsi
        add     rdx, rsi
        mov     [r15 + HP.in_end], rdx
.l:     call    hdr_step
        test    eax, eax
        jnz     .ret
        cmp     edx, EV_END
        jne     .l
.ret:   add     rsp, 8
        pop     rbx
        pop     r15
        ret

; av2_dec_header_report(rdi = ctx, rsi = AV2_HDRINFO[], edx = capacity):
; starts recording one AV2_HDRINFO per completed frame (rsi = 0 stops).
public av2_dec_header_report
av2_dec_header_report:
        mov     [rdi + AV2D.hdr_info], rsi
        mov     [rdi + AV2D.hdr_info_cap], edx
        mov     dword [rdi + AV2D.hdr_info_count], 0
        ret

; av2_dec_header_stats(rdi = ctx) -> rax = outputs_total << 32 | frames
public av2_dec_header_stats
av2_dec_header_stats:
        mov     eax, [rdi + AV2D.outputs_total]
        shl     rax, 32
        mov     ecx, [rdi + AV2D.hdr_info_count]
        or      rax, rcx
        ret

; av2_probe(rdi = data, rsi = len, rdx = AV2_PROBE report) -> eax.
; Parses the first sequence header of a length-delimited stream on a stack
; copy of the context prefix.  AV2_OK: the stream is within
; Main_420_10_IP0 (seq_profile_idc 0, bit_depth_idc 0/1, 4:2:0 or 4:0:0,
; one embedded layer); AV2_EUNSUPPORTED: valid but outside it; AV2_ESTATE:
; the data holds no sequence header.
av2_probe:
        push    rbx
        push    r12
        push    r13
        push    r14
        push    r15
        push    rbp
        mov     rbp, rsp
        sub     rsp, AV2D_SEQ_PREFIX + 64
        and     rsp, -64
        mov     r15, rsp
        mov     r12, rdi
        mov     r13, rsi
        mov     r14, rdx
        mov     eax, AV2_EINVAL
        test    rdi, rdi
        jz      .ret
        test    rdx, rdx
        jz      .ret
        mov     rdi, r15
        mov     ecx, AV2D_SEQ_PREFIX / 8
        xor     eax, eax
        rep     stosq
        mov     rsi, r12
        lea     rdx, [r12 + r13]
.obu:   cmp     rsi, rdx
        jae     .none
        call    read_leb128
        jc      .bounds
        mov     rcx, rdx
        sub     rcx, rsi
        cmp     rax, rcx
        ja      .bounds
        test    rax, rax
        jz      .bounds
        lea     rbx, [rsi + rax]
        movzx   ecx, byte [rsi]
        shr     ecx, 2
        and     ecx, 31
        cmp     ecx, OBU_SEQUENCE_HEADER
        je      .sh
        mov     rsi, rbx
        jmp     .obu
.sh:    test    byte [rsi], 0x80
        jnz     .format                 ; sequence headers carry obu_mlayer_id 0
        mov     [r15 + AV2D.br_data], rsi
        shl     rax, 3
        mov     [r15 + AV2D.br_end], rax
        mov     qword [r15 + AV2D.br_pos], 8
        call    parse_sequence_header
        test    eax, eax
        jnz     .ret
        mov     ecx, [r15 + AV2D.seq_store + SEQ.seq_header_id]
        ; the record parsed is seq_store[ seq_header_id ]: locate it
        bsf     ecx, dword [r15 + AV2D.seq_valid]
        imul    ecx, ecx, SEQ_SIZE
        lea     rbx, [r15 + AV2D.seq_store + rcx]
        irp f, seq_profile_idc:seq_profile_idc, seq_level_idx:seq_level_idx, seq_tier:seq_tier, \
               BitDepth:bit_depth, chroma_format_idc:chroma_format_idc, Monochrome:monochrome, \
               still_picture:still_picture, single_picture_header_flag:single_picture_header_flag, \
               max_tlayer_id:max_tlayer_id, max_mlayer_id:max_mlayer_id {
        match src:dst, f \{
        mov     eax, [rbx + SEQ.\#src]
        mov     [r14 + AV2_PROBE.\#dst], eax
        \}
        }
        mov     eax, [rbx + SEQ.max_frame_width_minus_1]
        inc     eax
        mov     [r14 + AV2_PROBE.max_width], eax
        mov     eax, [rbx + SEQ.max_frame_height_minus_1]
        inc     eax
        mov     [r14 + AV2_PROBE.max_height], eax
        mov     eax, AV2_EUNSUPPORTED
        cmp     dword [rbx + SEQ.seq_profile_idc], 0
        jne     .ret
        cmp     dword [rbx + SEQ.chroma_format_idc], CHROMA_FORMAT_400
        ja      .ret
        cmp     dword [rbx + SEQ.SeqMaxMlayerCnt], 1
        jne     .ret
        xor     eax, eax
        jmp     .ret
.none:  mov     eax, AV2_ESTATE
        jmp     .ret
.format:
        mov     eax, AV2_EFORMAT
        jmp     .ret
.bounds:
        mov     eax, AV2_EBOUNDS
.ret:   mov     rsp, rbp
        pop     rbp
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; ======================================================= decode driver
; Everything below runs the sample-decoding modules for the walker's
; operation requests.  It lives in its own section so header-only users
; (av2_dec_parse_headers, av2_probe) link without those modules.

section '.text.av2_decode' executable

public av2_dec_decode
public av2_dec_run
public av2_dec_run_continue
public av2_dec_job_count
public av2_dec_job
public av2_dec_tile_ctx_size

extrn av2_init_non_coeff_cdfs
extrn av2_init_coeff_cdfs
extrn av2_load_cdfs
extrn av2_blend_cdfs
extrn av2_frame_end_update_cdf
extrn av2_init_symbol
extrn av2_exit_symbol_check
extrn av2_exit_symbol_cdfs
extrn av2_decode_tile
extrn av2_motion_field_estimation
extrn av2_fill_tpl_mvs_sample_gap
extrn av2_setup_tip_motion_field
extrn av2_build_tip
extrn av2_post_step
extrn av2_post_job
extrn av2_post_work_bytes
extrn av2_output_frame

; EV_FRAME: frame record, CDF context, previous segment ids, motion field
frame_setup:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     eax, AV2_ENOMEM
        mov     ecx, [r15 + AV2D.FrameWidth]
        cmp     ecx, [r15 + AV2D.max_w]
        ja      .ret
        mov     ecx, [r15 + AV2D.FrameHeight]
        cmp     ecx, [r15 + AV2D.max_h]
        ja      .ret
        ; take a free frame record as CurrFrame
        mov     rbx, [r15 + AV2D.pool]
        xor     ecx, ecx
.f:     cmp     dword [rbx + FR.refcnt], 0
        je      .got
        add     rbx, FR_SIZE
        inc     ecx
        cmp     ecx, AV2_FRAME_POOL
        jb      .f
        jmp     .ret                    ; ENOMEM: every record held
.got:   mov     dword [rbx + FR.refcnt], 1
        mov     [r15 + AV2D.cur], rbx
        ; CurrFrame's planes must not be shared (av2_dec.inc FB): a record
        ; whose buffer another record still uses moves to a free buffer,
        ; which exists because every record holds one count
        mov     rax, [rbx + FR.fb]
        cmp     dword [rax + FB.refs], 1
        je      .own
        dec     dword [rax + FB.refs]
        mov     rax, [r15 + AV2D.fbs]
.fb:    cmp     dword [rax + FB.refs], 0
        je      .fbg
        add     rax, FB_SIZE
        jmp     .fb
.fbg:   mov     dword [rax + FB.refs], 1
        mov     [rbx + FR.fb], rax
        mov     rcx, [rax + FB.y]
        mov     [rbx + FR.y], rcx
        mov     rcx, [rax + FB.u]
        mov     [rbx + FR.u], rcx
        mov     rcx, [rax + FB.v]
        mov     [rbx + FR.v], rcx
.own:
        mov     rax, [rbx + FR.ccso_blks]
        mov     [r15 + AV2D.CcsoBlks], rax
        ; load_ccso_params( ref_frame_idx[ ccso_ref_idx[ plane ] ], plane )
        ; (5.18.7.12 ccso_params, 7.23 save_ccso_params) reloads CcsoBlks[ plane ]
        ; too: ccso_params loaded the parameters, the flags are copied here
        ; from the reference's frame record into CurrFrame's (same geometry,
        ; av2_dec.inc FR.ccso_blks).
        xor     r12d, r12d
.cb:    cmp     r12d, [r15 + SH + SEQ.NumPlanes]
        jae     .cdf
        imul    eax, r12d, CCSOP_SIZE
        cmp     byte [r15 + AV2D.ccso + rax + CCSOP.ccso_planes], 0
        je      .cbn
        mov     eax, [r15 + AV2D.reuse_ccso + r12 * 4]
        or      eax, [r15 + AV2D.sb_reuse_ccso + r12 * 4]
        jz      .cbn
        mov     eax, [r15 + AV2D.ccso_ref_idx + r12 * 4]
        mov     eax, [r15 + AV2D.ref_frame_idx + rax * 4]
        mov     rsi, [r15 + AV2D.slot + rax * 8]
        mov     eax, AV2_ESTATE
        test    rsi, rsi
        jz      .ret
        mov     ecx, [r15 + AV2D.mi_stride]
        shr     ecx, 4
        inc     ecx
        mov     eax, [r15 + AV2D.mi_rows_alloc]
        shr     eax, 4
        inc     eax
        imul    ecx, eax                ; plane bytes
        mov     eax, ecx
        imul    eax, r12d
        mov     rdi, [rbx + FR.ccso_blks]
        add     rdi, rax
        mov     rsi, [rsi + FR.ccso_blks]
        add     rsi, rax
        rep     movsb
.cbn:   inc     r12d
        jmp     .cb
.cdf:   ; motion_field_estimation() (7.9.1) at its uncompressed_header
        ; position (5.18.2), ahead of the TIP_FRAME_AS_OUTPUT steps that read
        ; the ClosestPast / ClosestFuture it sets
        cmp     dword [r15 + AV2D.use_ref_frame_mvs], 0
        je      .cdfs
        call    av2_motion_field_estimation
        test    eax, eax
        jnz     .ret
        cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_AS_OUTPUT
        jne     .cdfs
        cmp     dword [r15 + SH + SEQ.enable_tip_explicit_qp], 0
        jne     .tq
        mov     eax, [r15 + AV2D.ClosestPast]
        mov     ecx, [r15 + AV2D.ClosestFuture]
        cmp     eax, NONE
        je      .state
        cmp     ecx, NONE
        je      .state
        mov     eax, [r15 + AV2D.ref_frame_idx + rax * 4]
        REFP    rsi, esi, eax
        mov     ecx, [r15 + AV2D.ref_frame_idx + rcx * 4]
        REFP    rdx, edx, ecx
        irp f, RefBaseQIdx:base_q_idx, RefDeltaQUAc:DeltaQUAc, RefDeltaQVAc:DeltaQVAc {
        match src:dst, f \{
        mov     eax, [rsi + REFS.\#src]
        add     eax, [rdx + REFS.\#src]
        inc     eax
        sar     eax, 1
        mov     [r15 + AV2D.\#dst], eax
        \}
        }
.tq:    mov     edi, 1
        call    set_primary_ref_frame_and_ctx
.cdfs:
        ; CDFs (set_primary_ref_frame_and_ctx / init_coeff_cdfs decisions)
        mov     rdi, [r15 + AV2D.cdf_frame]
        mov     eax, [r15 + AV2D.primary_ref_frame]
        cmp     eax, PRIMARY_REF_NONE
        je      .init
        cmp     dword [r15 + AV2D.disable_cross_frame_cdf_init], 0
        jne     .init
        mov     eax, [r15 + AV2D.ref_frame_idx + rax * 4]
        mov     rsi, [r15 + AV2D.slot + rax * 8]
        mov     eax, AV2_ESTATE
        test    rsi, rsi
        jz      .ret
        mov     rsi, [rsi + FR.cdf]
        call    av2_load_cdfs
        mov     eax, [r15 + AV2D.cdf_blend_frame]
        cmp     eax, PRIMARY_REF_NONE
        je      .seg
        mov     eax, [r15 + AV2D.ref_frame_idx + rax * 4]
        mov     rsi, [r15 + AV2D.slot + rax * 8]
        mov     eax, AV2_ESTATE
        test    rsi, rsi
        jz      .ret
        mov     rsi, [rsi + FR.cdf]
        mov     rdi, [r15 + AV2D.cdf_frame]
        call    av2_blend_cdfs
        jmp     .seg
.init:  call    av2_init_non_coeff_cdfs
        mov     rdi, [r15 + AV2D.cdf_frame]
        call    av2_init_coeff_cdfs
        ; load_previous_segment_ids() / setup_past_independence()
.seg:   mov     rdi, [r15 + AV2D.PrevSegmentIds]
        mov     ecx, [r15 + AV2D.mi_stride]
        imul    ecx, [r15 + AV2D.MiRows]
        xor     eax, eax
        mov     eax, [r15 + AV2D.DerivedPrimaryRefFrame]
        cmp     eax, PRIMARY_REF_NONE
        je      .zero
        cmp     dword [r15 + AV2D.segmentation_enabled], 0
        je      .zero
        mov     eax, [r15 + AV2D.ref_frame_idx + rax * 4]
        REFP    rdx, edx, eax
        mov     r8d, [rdx + REFS.RefMiCols]
        cmp     r8d, [r15 + AV2D.MiCols]
        jne     .zero
        mov     r8d, [rdx + REFS.RefMiRows]
        cmp     r8d, [r15 + AV2D.MiRows]
        jne     .zero
        mov     rsi, [r15 + AV2D.slot + rax * 8]
        mov     rsi, [rsi + FR.segment_ids]
        rep     movsb
        jmp     .mf
.zero:  xor     eax, eax
        rep     stosb
.mf:    cmp     dword [r15 + AV2D.use_ref_frame_mvs], 0
        je      .tip
        cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_DISABLED
        jne     .tip
        call    av2_fill_tpl_mvs_sample_gap
.tip:   cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_DISABLED
        je      .ok
        call    av2_setup_tip_motion_field
        test    eax, eax
        jnz     .ret
.ok:    xor     eax, eax
        jmp     .ret
.state: mov     eax, AV2_ESTATE         ; no ClosestPast / ClosestFuture pair
.ret:   add     rsp, 8
        pop     r12
        pop     rbx
        ret

; frame_done_head: the start of EV_FRAME_DONE (not for a shown existing
; frame): save_cdfs with frame_end_update_cdf, and build TIP for
; TIP_FRAME_AS_OUTPUT -> eax.  The 7.2 filter steps (av2_post) follow, then
; frame_done_tail.
frame_done_head:
        push    rbx
        ; save_cdfs: the frame record keeps the frame context; with
        ; frame_end_update_cdf (7.5) it is the updated Saved context,
        ; written to the record directly
        mov     rbx, [r15 + AV2D.cur]
        cmp     dword [r15 + HP.frame_has_tiles], 0
        je      .save
        cmp     dword [r15 + AV2D.IsBridge], 0
        jne     .save
        mov     rdi, [rbx + FR.cdf]
        call    av2_frame_end_update_cdf
        jmp     .tip
.save:  mov     rdi, [rbx + FR.cdf]
        mov     rsi, [r15 + AV2D.cdf_frame]
        call    av2_load_cdfs
.tip:   xor     eax, eax
        cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_AS_OUTPUT
        jne     .ret
        call    av2_build_tip
.ret:   pop     rbx
        ret

; frame_done_tail: the end of EV_FRAME_DONE after the filter steps:
; SegmentIds (PrevSegmentIds when segmentation_update_map == 0) into
; SavedSegmentIds.  Leaf.
frame_done_tail:
        mov     rax, [r15 + AV2D.cur]
        mov     rdi, [rax + FR.segment_ids]
        xor     r8d, r8d                ; row
.row:   cmp     r8d, [r15 + AV2D.MiRows]
        jae     .ok
        xor     r9d, r9d
.col:   cmp     r9d, [r15 + AV2D.MiCols]
        jae     .rn
        mov     eax, r8d
        imul    eax, [r15 + AV2D.mi_stride]
        add     eax, r9d
        mov     r10d, eax
        cmp     dword [r15 + AV2D.segmentation_enabled], 0
        je      .mi
        cmp     dword [r15 + AV2D.segmentation_update_map], 0
        jne     .mi
        mov     rdx, [r15 + AV2D.PrevSegmentIds]
        movzx   ecx, byte [rdx + r10]
        imul    rax, r10, MI_SIZE_BYTES
        add     rax, [r15 + AV2D.mi]
        mov     [rax + MI.SegmentIds], cl
        jmp     .st
.mi:    imul    rax, r10, MI_SIZE_BYTES
        add     rax, [r15 + AV2D.mi]
        movzx   ecx, byte [rax + MI.SegmentIds]
.st:    mov     [rdi + r10], cl
        inc     r9d
        jmp     .col
.rn:    inc     r8d
        jmp     .row
.ok:    ret

; cdf_slot(edi = TileNum) -> rax: the AV2_CDF_SAVE_SLOTS slot keeping the
; tile's final CDFs for av2_exit_symbol_cdfs (the tiles below 2^numLog2
; with enable_avg_cdf and avg_cdf_type, else context_update_tile_id), or 0
; when that process ignores the tile.  Leaf, clobbers rcx, rdx.
cdf_slot:
        xor     eax, eax
        cmp     dword [r15 + SH + SEQ.enable_avg_cdf], 0
        je      .copy
        cmp     dword [r15 + SH + SEQ.avg_cdf_type], 0
        je      .copy
        mov     ecx, [r15 + AV2D.TileCols]
        imul    ecx, [r15 + AV2D.TileRows]
        bsr     ecx, ecx
        cmp     ecx, 3
        jbe     @f
        mov     ecx, 3                          ; numLog2
@@:     mov     edx, 1
        shl     edx, cl
        cmp     edi, edx
        jae     .r
        imul    eax, edi, AV2_CDF_CTX_BYTES
        add     rax, [r15 + HP.cdf_slots]
        ret
.copy:  cmp     edi, [r15 + AV2D.context_update_tile_id]
        jne     .r
        mov     rax, [r15 + HP.cdf_slots]
.r:     ret
assert 1 shl 3 = AV2_CDF_SAVE_SLOTS

; tiles_exit_cdfs: the CDF part of exit_symbol (av2_exit_symbol_cdfs) for
; every tile cdf_slot kept, in TileNum order, after the frame's tile jobs
; (a bridge frame's tiles read no symbols).
tiles_exit_cdfs:
        push    rbx
        push    rbp
        sub     rsp, 8
        cmp     dword [r15 + AV2D.IsBridge], 0
        jne     .r
        mov     ebp, [r15 + AV2D.TileNum]
        xor     ebx, ebx
.t:     cmp     ebx, [r15 + HP.ntiles]
        jae     .d
        mov     edi, ebx
        call    cdf_slot
        test    rax, rax
        jz      .n
        mov     [r15 + AV2D.cdf_tile], rax
        mov     [r15 + AV2D.TileNum], ebx
        call    av2_exit_symbol_cdfs
.n:     inc     ebx
        jmp     .t
.d:     mov     [r15 + AV2D.TileNum], ebp
        mov     rax, [r15 + HP.cdf_tile_buf]
        mov     [r15 + AV2D.cdf_tile], rax
.r:     add     rsp, 8
        pop     rbp
        pop     rbx
        ret

; dec_drive(edi = what finished: 0 nothing, AV2_STAGE_TILES or an AV2_PS_*
; stage) -> eax AV2_OK (the input is consumed), AV2_JOBS (HP.stage /
; HP.job_count set) or an error (sticky in AV2D.err).  The walker loop of
; av2_dec_run: EV_FRAME runs frame_setup, EV_TILE records the tile,
; EV_FRAME_DONE starts the tile stage, then frame_done_head, the av2_post
; stages and frame_done_tail.
dec_drive:
        push    rbx
        mov     ebx, edi
        test    ebx, ebx
        jz      .l
        cmp     ebx, AV2_STAGE_TILES
        jne     .post                           ; ebx = the stage that ran
        call    tiles_exit_cdfs
        jmp     .head
.l:     call    hdr_step
        test    eax, eax
        jnz     .fail
        cmp     edx, EV_END
        je      .ret
        cmp     edx, EV_FRAME
        jne     .t
        mov     dword [r15 + HP.ntiles], 0
        call    frame_setup
        test    eax, eax
        jz      .l
        jmp     .fail
.t:     cmp     edx, EV_TILE
        jne     .d
        mov     eax, [r15 + AV2D.TileNum]
        shl     rax, 4
        add     rax, [r15 + HP.tile_recs]
        mov     rcx, [r15 + HP.tile_data]
        mov     [rax], rcx
        mov     rcx, [r15 + HP.tile_size]
        mov     [rax + 8], rcx
        inc     dword [r15 + HP.ntiles]
        jmp     .l
.d:     cmp     dword [r15 + AV2D.ShowExistingFrame], 0
        jne     .l
        mov     eax, [r15 + HP.ntiles]
        test    eax, eax
        jz      .head
        mov     [r15 + HP.job_count], eax
        mov     eax, AV2_STAGE_TILES
        jmp     .jobs
.head:  call    frame_done_head
        test    eax, eax
        jnz     .fail
        xor     ebx, ebx
.post:  mov     edi, ebx
        call    av2_post_step
        test    eax, eax
        jnz     .fail
        test    edx, edx
        jz      .tail
        mov     [r15 + HP.job_count], ecx
        mov     eax, edx
        test    ebx, ebx
        jnz     .stage                          ; the frame's later post stages
.jobs:  inc     dword [r15 + HP.gen]
.stage: mov     [r15 + HP.stage], eax
        mov     eax, AV2_JOBS
        jmp     .ret
.tail:  call    frame_done_tail
        jmp     .l
.fail:  mov     [r15 + AV2D.err], eax
.ret:   pop     rbx
        ret

; av2_dec_run(rdi = ctx, rsi = data, rdx = len) -> eax: av2_dec_decode in
; stages.  AV2_JOBS: the current stage has av2_dec_job_count jobs, run with
; av2_dec_job in any order and concurrently; then av2_dec_run_continue(ctx,
; status of a failing job or 0) advances.  A frame's stages are its tiles,
; then the av2_post.asm filter stages; AV2_OK when the given OBUs are
; decoded.  len = 0 signals the end of the bitstream (7.1 flush, no jobs).
av2_dec_run:
        push    r15
        push    rbx
        sub     rsp, 8
        mov     eax, AV2_EINVAL
        test    rdi, rdi
        jz      .ret
        mov     r15, rdi
        cmp     dword [r15 + AV2D.magic], AV2D_MAGIC
        jne     .ret
        cmp     dword [r15 + AV2D.parse_only], 0
        jne     .ret
        mov     eax, [r15 + AV2D.err]
        test    eax, eax
        jnz     .ret
        test    rdx, rdx
        jnz     .data
        mov     dword [r15 + AV2D.br_err], 0
        xor     edi, edi
        call    flush_implicit_output_frames
        mov     eax, [r15 + AV2D.br_err]
        jmp     .ret
.data:  mov     eax, AV2_EINVAL
        test    rsi, rsi
        jz      .ret
        mov     [r15 + HP.in_data], rsi
        add     rdx, rsi
        mov     [r15 + HP.in_end], rdx
        xor     edi, edi
        call    dec_drive
.ret:   add     rsp, 8
        pop     rbx
        pop     r15
        ret

; av2_dec_run_continue(rdi = ctx, esi = 0 or the status of a failing job of
; the stage av2_dec_run / av2_dec_run_continue reported) -> eax as
; av2_dec_run.  A nonzero status ends the decoding (sticky in AV2D.err).
av2_dec_run_continue:
        push    r15
        push    rbx
        sub     rsp, 8
        mov     eax, AV2_EINVAL
        test    rdi, rdi
        jz      .ret
        mov     r15, rdi
        cmp     dword [r15 + AV2D.magic], AV2D_MAGIC
        jne     .ret
        mov     edi, [r15 + HP.stage]
        test    edi, edi
        jz      .ret                            ; no stage reported
        mov     dword [r15 + HP.stage], 0
        mov     eax, esi
        test    eax, eax
        jnz     .fail
        call    dec_drive
        jmp     .ret
.fail:  mov     [r15 + AV2D.err], eax
.ret:   add     rsp, 8
        pop     rbx
        pop     r15
        ret

; av2_dec_decode(rdi = ctx, rsi = data, rdx = len) -> eax.  Decodes the
; given OBUs (Annex B length-delimited) with every job on the caller;
; output frames are queued for av2_dec_frame.  len = 0 signals the end of
; the bitstream (7.1 flush).
av2_dec_decode:
        push    rbx
        push    r12
        push    r13
        mov     rbx, rdi
        call    av2_dec_run
.stage: cmp     eax, AV2_JOBS
        jne     .out
        xor     r12d, r12d
        xor     r13d, r13d                      ; status
.job:   cmp     r12d, [rbx + HP.job_count]
        jae     .cont
        mov     rdi, rbx
        mov     esi, r12d
        xor     edx, edx
        call    av2_dec_job
        mov     r13d, eax
        test    eax, eax
        jnz     .cont
        inc     r12d
        jmp     .job
.cont:  mov     rdi, rbx
        mov     esi, r13d
        call    av2_dec_run_continue
        jmp     .stage
.out:   pop     r13
        pop     r12
        pop     rbx
        ret

; av2_dec_job_count(rdi = ctx) -> eax: jobs of the stage av2_dec_run /
; av2_dec_run_continue reported with AV2_JOBS.
av2_dec_job_count:
        mov     eax, [rdi + HP.job_count]
        ret

; av2_dec_tile_ctx_size(rdi = ctx) -> rax: bytes of one participant context
; for av2_dec_job (after av2_dec_init; a multiple of 64, 64-byte aligned
; contexts): an AV2D, then the 9 above (mi_stride) and 9 left
; (mi_rows_alloc) context arrays, then a tile CDF context.
av2_dec_tile_ctx_size:
        mov     eax, [rdi + AV2D.mi_stride]
        add     eax, 63
        and     eax, -64
        mov     ecx, [rdi + AV2D.mi_rows_alloc]
        add     ecx, 63
        and     ecx, -64
        add     eax, ecx
        imul    eax, eax, 9
        add     rax, AV2D_SIZE + AV2_CDF_CTX_BYTES
        ret
assert AV2D.AboveSegPredContext = AV2D.AboveLevelContext + 8 * 8
assert AV2D.LeftSegPredContext = AV2D.LeftLevelContext + 8 * 8
assert AV2D_SIZE mod 64 = 0 & AV2_CDF_CTX_BYTES mod 64 = 0
assert AV2D.priv_entropy mod 8 = 0

; part_refresh(rbx = decoder context, r15 = participant context): copies
; the decoder's state below priv_entropy into the participant when its
; (HP.part_owner, HP.gen) pair differs from (decoder, decoder's HP.gen),
; then points its above / left context arrays and HP.cdf_tile_buf at its
; own areas (av2_dec_tile_ctx_size layout).  The private regions above
; priv_entropy are per-call scratch of their modules.  Leaf.
part_refresh:
        cmp     [r15 + HP.part_owner], rbx
        jne     .copy
        mov     eax, [rbx + HP.gen]
        cmp     [r15 + HP.gen], eax
        je      .r
.copy:  mov     rsi, rbx
        mov     rdi, r15
        mov     ecx, AV2D.priv_entropy / 8
        rep     movsq
        mov     [r15 + HP.part_owner], rbx
        lea     rax, [r15 + AV2D_SIZE]
        mov     ecx, [r15 + AV2D.mi_stride]
        add     ecx, 63
        and     ecx, -64
        xor     edx, edx
.a:     mov     [r15 + AV2D.AboveLevelContext + rdx * 8], rax
        add     rax, rcx
        inc     edx
        cmp     edx, 9
        jb      .a
        mov     ecx, [r15 + AV2D.mi_rows_alloc]
        add     ecx, 63
        and     ecx, -64
        xor     edx, edx
.lc:    mov     [r15 + AV2D.LeftLevelContext + rdx * 8], rax
        add     rax, rcx
        inc     edx
        cmp     edx, 9
        jb      .lc
        mov     [r15 + HP.cdf_tile_buf], rax
.r:     ret

; tile_job(edi = TileNum; rbx = decoder context, r15 = it or a refreshed
; participant) -> eax: decode_tile of the recorded tile (init_symbol, the
; tile, exit_symbol's trailing / padding check), on cdf_slot's slot or the
; context's own tile CDF context.  Tiles of a frame write disjoint MI,
; sample, motion field, CDEF / CCSO / GDF / LR syntax regions, each in its
; own context arrays, so they run concurrently.
tile_job:
        push    rbp
        mov     ebp, edi
        mov     [r15 + AV2D.TileNum], edi
        call    tile_bounds
        mov     edi, ebp
        call    cdf_slot
        test    rax, rax
        jnz     @f
        mov     rax, [r15 + HP.cdf_tile_buf]
@@:     mov     [r15 + AV2D.cdf_tile], rax
        cmp     dword [r15 + AV2D.IsBridge], 0
        jne     .dt
        mov     eax, ebp
        shl     rax, 4
        add     rax, [r15 + HP.tile_recs]
        mov     rsi, [rax]
        mov     rdx, [rax + 8]
        call    av2_init_symbol
        test    eax, eax
        jnz     .ret
.dt:    call    av2_decode_tile
        test    eax, eax
        jnz     .ret
        cmp     dword [r15 + AV2D.IsBridge], 0
        jne     .ret
        call    av2_exit_symbol_check
.ret:   pop     rbp
        ret

; av2_dec_job(rdi = ctx, esi = job < av2_dec_job_count, rdx = participant
; context of av2_dec_tile_ctx_size bytes, 64-byte aligned, or 0) -> eax
; AV2_OK or the job's error.  With rdx = 0 the job runs on ctx itself (one
; job at a time); a participant context belongs to one thread at a time
; and may serve any number of decoders and stages.
av2_dec_job:
        push    rbx
        push    r12
        push    r15
        mov     eax, AV2_EINVAL
        test    rdi, rdi
        jz      .ret
        cmp     dword [rdi + AV2D.magic], AV2D_MAGIC
        jne     .ret
        mov     rbx, rdi
        mov     r12d, esi
        mov     r15, rdi
        test    rdx, rdx
        jz      .run
        mov     r15, rdx
        call    part_refresh
.run:   mov     edi, [rbx + HP.stage]
        cmp     edi, AV2_STAGE_TILES
        je      .tile
        mov     esi, r12d
        call    av2_post_job
        jmp     .ret
.tile:  mov     edi, r12d
        call    tile_job
.ret:   pop     r15
        pop     r12
        pop     rbx
        ret

;------------------------------------------------- encoder frame entry points
; The AV2 encoder (av2_enc.asm) owns a decoder context and runs the frame
; layer on the headers it writes, then codes the tile itself with the
; decoder's block modules.  These two entries are av2_dec_decode split at
; the tile: one implementation of frame_setup / frame_done_head /
; frame_done_tail / wrapup.

public av2_frame_begin
public av2_frame_end
public av2_frame_abort

; av2_frame_begin(rdi = ctx, rsi = data, rdx = len) -> eax.  Walks the
; given OBUs (Annex B) like av2_dec_decode up to the first EV_TILE of a
; frame: frame_setup runs on EV_FRAME; on return the tile bounds,
; BruTileActive and CurrentQIndex of tile 0 are set (next_tile) and the
; tile bytes are ignored (the data may end right after the tile group's
; byte_alignment when tile 0 is the last tile of that tile group).  The
; caller codes every tile (init/exit of the symbol coder are its own; for
; each tile av2_exit_symbol_cdfs with TileNum and the tile bounds set as
; next_tile sets them), then calls av2_frame_end.
; AV2_EINVAL when the data holds no frame with tiles; errors are sticky
; in AV2D.err as for av2_dec_decode.
av2_frame_begin:
        push    r15
        push    rbx
        sub     rsp, 8
        mov     eax, AV2_EINVAL
        test    rdi, rdi
        jz      .ret
        test    rsi, rsi
        jz      .ret
        test    rdx, rdx
        jz      .ret
        mov     r15, rdi
        cmp     dword [r15 + AV2D.magic], AV2D_MAGIC
        jne     .ret
        cmp     dword [r15 + AV2D.parse_only], 0
        jne     .ret
        mov     eax, [r15 + AV2D.err]
        test    eax, eax
        jnz     .ret
        mov     [r15 + HP.in_data], rsi
        add     rdx, rsi
        mov     [r15 + HP.in_end], rdx
.l:     call    hdr_step
        test    eax, eax
        jnz     .fail
        cmp     edx, EV_TILE
        je      .ret                            ; eax = AV2_OK
        cmp     edx, EV_FRAME
        jne     .inval
        call    frame_setup
        test    eax, eax
        jz      .l
        jmp     .fail
.inval: mov     eax, AV2_EINVAL
.fail:  mov     [r15 + AV2D.err], eax
.ret:   add     rsp, 8
        pop     rbx
        pop     r15
        ret

; av2_frame_end(rdi = ctx) -> eax.  Finishes the frame begun by
; av2_frame_begin whose tiles (every tile of the frame, one tile group) the
; caller coded and whose AV2D.cur the caller already filtered (the 7.2 filter
; steps, av2_post stage entries): the tile group walk resumes as after its
; last tile (TileNum = tg_end = NumTiles - 1, as decoding tiles tg_start ..
; NumTiles - 1 leaves them; av2_frame_begin may have parsed a provisional
; tile group header naming tile 0 alone), then EV_FRAME_DONE
; (frame_done_head and frame_done_tail: frame_end_update_cdf, saved state;
; no filter steps), reference update and output scheduling; the output is
; then queued for av2_dec_frame.  The walker consumes the rest of the
; av2_frame_begin data (nothing may follow the frame's tile group there).
av2_frame_end:
        push    r15
        push    rbx
        sub     rsp, 8
        mov     eax, AV2_EINVAL
        test    rdi, rdi
        jz      .ret
        mov     r15, rdi
        cmp     dword [r15 + AV2D.magic], AV2D_MAGIC
        jne     .ret
        mov     eax, [r15 + AV2D.err]
        test    eax, eax
        jnz     .ret
        mov     eax, AV2_EINVAL
        cmp     dword [r15 + HP.phase], PH_TILES
        jne     .ret
        mov     rax, [r15 + HP.in_end]
        mov     [r15 + HP.in_data], rax
        mov     eax, [r15 + AV2D.NumTiles]
        dec     eax
        mov     [r15 + AV2D.TileNum], eax
        mov     [r15 + AV2D.tg_end], eax
.l:     call    hdr_step
        test    eax, eax
        jnz     .fail
        cmp     edx, EV_END
        je      .ret
        cmp     edx, EV_FRAME_DONE
        jne     .inval                          ; a second tile or frame
        cmp     dword [r15 + AV2D.ShowExistingFrame], 0
        jne     .l
        call    frame_done_head
        test    eax, eax
        jnz     .fail
        call    frame_done_tail
        jmp     .l
.inval: mov     eax, AV2_EINVAL
.fail:  mov     [r15 + AV2D.err], eax
.ret:   add     rsp, 8
        pop     rbx
        pop     r15
        ret

; av2_frame_abort(rdi = ctx): drops the frame begun by av2_frame_begin
; (AV2D.cur released, walker back between OBUs with no input, AV2D.err
; cleared).  The frame header's own side effects remain, as for a decoder
; that parsed a frame header and never received its tile data; the next
; closed-loop key frame starts a new coded video sequence regardless.
av2_frame_abort:
        mov     rax, rdi
        mov     rdi, [rax + AV2D.cur]
        test    rdi, rdi
        jz      .w
        dec     dword [rdi + FR.refcnt]
        mov     qword [rax + AV2D.cur], 0
.w:     mov     dword [rax + HP.phase], PH_OBUS
        mov     dword [rax + HP.pending_frame], 0
        mov     dword [rax + HP.tile_out], 0
        mov     rdx, [rax + HP.in_end]
        mov     [rax + HP.in_data], rdx
        mov     dword [rax + AV2D.SeenFrameHeader], 0
        mov     dword [rax + AV2D.err], 0
        ret

; av2_dec_frame(rdi = ctx, rsi = AV2_FRAME out) -> eax: returns the oldest
; queued output (AV2_ENOFRAME when none).

public av2_dec_frame
av2_dec_frame:
        push    r15
        push    rbx
        sub     rsp, 8
        mov     eax, AV2_EINVAL
        test    rdi, rdi
        jz      .ret
        test    rsi, rsi
        jz      .ret
        mov     r15, rdi
        cmp     dword [r15 + AV2D.magic], AV2D_MAGIC
        jne     .ret
        mov     eax, AV2_ENOFRAME
        cmp     dword [r15 + AV2D.out_count], 0
        je      .ret
        mov     rdi, rsi
        call    av2_output_frame        ; copies AV2D.outq[ out_head ]
        mov     ebx, eax
        mov     eax, [r15 + AV2D.out_head]
        imul    ecx, eax, AV2_OUTQ_SIZE
        mov     rdi, [r15 + AV2D.outq + rcx + AV2_OUTQ.frame]
        call    fr_release
        inc     eax
        mov     eax, [r15 + AV2D.out_head]
        inc     eax
        xor     edx, edx
        mov     ecx, AV2_OUTQ_MAX
        div     ecx
        mov     [r15 + AV2D.out_head], edx
        dec     dword [r15 + AV2D.out_count]
        mov     eax, ebx
.ret:   add     rsp, 8
        pop     rbx
        pop     r15
        ret
