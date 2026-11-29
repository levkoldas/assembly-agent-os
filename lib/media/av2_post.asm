; av2_post.asm - AV2 frame post-processing and output.
;
; Standard: AV2 Bitstream & Decoding Process Specification v1.0.0 ("the
; spec"): 7.2 decode frame wrapup filter steps, 7.16 deblocking filter for
; TIP, 7.17 deblocking filter, 7.18 CDEF, 7.19 CCSO, 7.20 loop restoration
; (7.20.1-7.20.4 non-separable and pixel classified Wiener filters, 7.20.5
; GDF), 7.21.1 / 7.21.2 output preparation and 7.21.7 film grain synthesis.
; Contract: lib/media/av2_dec.inc; private layout av2_post_priv.inc.
;
;   av2_post_frame() -> eax                      (r15 = AV2D)
;       7.2 filter steps on AV2D.cur: every stage av2_post_step names, its
;       jobs run in order on the caller.  TIP_FRAME_AS_OUTPUT: 7.16 when
;       apply_deblocking_filter_tip.  bru_inactive: LrFrame =
;       FrameStore[ ref_frame_idx[ bru_ref ] ], by moving AV2D.cur onto that
;       record's plane buffer (av2_dec.inc FB), and the motion field reset
;       (AV2_ESTATE when that slot is empty).  Otherwise 7.17 (when
;       apply_deblocking_filter[ 0 ] or [ 1 ]), 7.18, 7.19, 7.20: the final
;       LrFrame is AV2D.cur's planes.  Work memory is AV2D.post_lines and
;       AV2D.grain_out.
;   av2_post_step(edi = stage that ran, 0 to start) -> eax status, edx =
;       next stage (AV2_PS_*, 0 when the filter steps are done), ecx = its
;       job count.  Runs the serial pieces between stages (av2_post_setup,
;       bru_alias, lpf_save) on r15.
;   av2_post_job(edi = stage, esi = job < job count) -> eax: one job of the
;       stage on r15, which is AV2D itself or a participant copy of its
;       context below AV2D.priv_entropy (the job starts with av2_post_setup
;       on that copy).  The jobs of one stage write disjoint samples and
;       read nothing another job of the stage writes, so they run
;       concurrently, each on its own copy.
;   av2_output_frame(rdi = AV2_FRAME *) -> eax   (r15 = AV2D)
;       7.21.1 / 7.21.2 for the queued AV2_OUTQ entry AV2D.out_head:
;       describes the cropped planes of the entry's frame record or, when
;       grain_present and apply_grain are set, synthesises the film grain
;       (7.21.7) into AV2D.grain_out (work memory AV2D.post_lines) and
;       describes those planes.  The description stays valid until the
;       next av2_dec_decode / av2_dec_run / av2_dec_frame call.
;   av2_post_work_bytes(edi = plane_w, esi = plane_h, edx = mi_stride) -> rax
;       bytes of AV2D.post_lines (av2_headers.asm layout).
;   Filter pieces for the encoder's local trials (r15 = AV2D):
;   av2_post_setup()                          PP state from AV2D.cur
;   av2_post_deblock_rows(edi = plane, esi = pass, edx = first MI row,
;       ecx = end MI row) -> eax 0            7.17 edges of those rows
;   av2_post_cdef_block(edi = r, esi = c, rdx = u64 [ 3 ] CdefFrame bases)
;       -> eax                                7.18.1 for one 8x8 block
;   av2_post_deblock()                        7.17 in place over the frame
;   av2_post_cdef() -> eax                    7.18 / 7.19 over the frame
;
; Stages (av2_dec.inc AV2_PS_*) and their jobs.  A band is AV2_POST_BAND_MI
; MI rows (64 luma rows), a column band as many MI columns.
;   TIP_V / TIP_H   7.16 vertical edges per band, then horizontal edges per
;                   column band: a vertical edge changes samples of its own
;                   rows only, a horizontal edge those of its own columns,
;                   and each edge decision reads the 4 lines of its segment.
;   DF_V / DF_H     7.17 pass 0 of every plane per band, then pass 1 per
;                   column band, for the same reason (planes are
;                   independent, so the spec's plane-major order is kept).
;   lpf_save        (serial) keeps the CurrFrame rows 7.20.2 reads outside
;                   a stripe (two above and two below each stripe, per
;                   plane) in the line buffer.
;   CDEF            7.18 of the band's 8x8 blocks, then 7.19 of its
;                   samples, out of place into AV2D.grain_out (PP.out),
;                   marking the MI blocks written in the dirty map.  CDEF
;                   reads CurrFrame two rows and columns around a block
;                   (Cdef_Directions), CCSO reads CurrFrame luma one row and
;                   two columns around a sample (Ccso_Pos) and its own
;                   sample's CdefFrame value, so with CurrFrame unchanged
;                   until the stores every band is independent.
;                   cdef_frame_enable = 0 makes every block take the copy
;                   path of 7.18.1 (cdef_idx is -1, 5.20.9.6 clear_cdef /
;                   read_cdef): CdefFrame is CurrFrame there (not dirty).
;   CDEF_STORE      copies the band's dirty blocks into AV2D.cur.
;   LR              7.20 of the band's blocks of every restored plane out of
;                   place into PP.out: windows read CdefFrame (the frame)
;                   and the lpf_save rows only, chroma's cross-component
;                   taps the luma CdefFrame.
;   LR_STORE        copies the band's dirty blocks into AV2D.cur.
; The stage split follows dav1d's post filter task types
; (https://code.videolan.org/videolan/dav1d src/internal.h enum TaskType:
; TASK_TYPE_DEBLOCK_COLS, _DEBLOCK_ROWS, _CDEF, _LOOP_RESTORATION); unlike
; dav1d's in-place superblock-row tasks with line buffers, CDEF and LR here
; write a whole frame out of place, so a stage's bands never wait for each
; other.  Film grain (7.21.7) writes the output planes AV2D.grain_out at
; output time.
;
; Reused AV1 kernels (lib/media/av1_cdef.asm, see av1_cdef.inc):
; av1_cdef_direction transcribes AV1 7.15.2, whose arithmetic is identical
; to AV2 7.18.2 (same partial sums, Div_Table, cost and var formulas);
; av1_cdef_filter transcribes AV1 7.15.3, identical to AV2 7.18.3 (same
; Cdef_Directions, Cdef_Pri_Taps / Cdef_Sec_Taps indexed by
; (priStr >> coeffShift) & 1, constrain(), rounding (8 + sum - (sum < 0))
; >> 4 and Clip3(min, max, ...), chroma direction Cdef_Uv_Dir[ subX ][ subY ]
; [ yDir ] when the chroma primary strength is nonzero).  Its availability
; test is "candidate MI inside [MI_ROW_START, MI_ROW_END) x [MI_COL_START,
; MI_COL_END)", which this module sets to the tile of the block
; (MiRowStartGrid ...) when disable_loopfilters_across_tiles and to the
; frame otherwise: exactly is_inside_filter_region (5.20.9.3).  The AV2
; specific parts of 7.18.1 (cdef_on_skip_txfm_frame_enable, lossless
; segments, skipChroma) are done here.  The AV1 loop filter, loop
; restoration and film grain modules are not used: their arithmetic differs
; (AV2 7.17 adaptive filters, 7.20 non-separable Wiener, 7.21.7 block size
; and offsets).
;
; Loop restoration runs per 4x4 luma block as 7.20 specifies; each block
; first gathers get_source_sample() (7.20.2) for its filter support into a
; window (radius 6 luma, 2 chroma: the largest tap offsets of 7.20.3-7.20.5),
; which yields the same samples as calling 7.20.2 per tap.

format ELF64
use64

include 'lib/media/av2_dec.inc'
virtual at 0
include 'lib/media/av1_cdef.inc'
end virtual
include 'lib/media/av2_post_priv.inc'

PPB = AV2D.priv_post

extrn av_copy_plane
extrn av2_get_qindex
extrn av2_get_q
extrn av2_mi_width_log2
extrn av2_num_4x4_blocks_wide
extrn av2_num_4x4_blocks_high
extrn av2_side_thresholds
extrn av2_q_first
extrn av2_w_mult
extrn av2_q_thresh_mults
extrn av2_tx_width
extrn av2_tx_height
extrn av_gaussian_sequence
extrn av2_pc_wiener_filters
extrn av2_ccso_quant_sz
extrn av1_cdef_direction
extrn av1_cdef_filter

public av2_post_frame
public av2_post_step
public av2_post_job
public av2_post_setup
public av2_post_deblock
public av2_post_cdef
public av2_post_deblock_rows
public av2_post_cdef_block
public av2_post_work_bytes
public av2_output_frame

section '.text' executable

; ---------------------------------------------------------------------------
; av2_post_frame() -> eax: every stage of av2_post_step, jobs in order.
; ---------------------------------------------------------------------------
av2_post_frame:
        push    rbx
        push    rbp
        push    r12
        xor     edi, edi
.step:  call    av2_post_step
        test    eax, eax
        jnz     .ret
        test    edx, edx
        jz      .ret
        mov     ebx, edx                        ; stage
        mov     ebp, ecx                        ; jobs
        xor     r12d, r12d
.job:   cmp     r12d, ebp
        jae     .next
        mov     edi, ebx
        mov     esi, r12d
        call    av2_post_job
        test    eax, eax
        jnz     .ret
        inc     r12d
        jmp     .job
.next:  mov     edi, ebx
        jmp     .step
.ret:   pop     r12
        pop     rbp
        pop     rbx
        ret

; av2_post_step(edi = stage that ran, 0 to start) -> eax status, edx next
; stage or 0, ecx its job count (bands or column bands of AV2_POST_BAND_MI).
av2_post_step:
        push    rbx
        cmp     edi, AV2_PS_TIP_V
        je      .tiph
        cmp     edi, AV2_PS_DF_V
        je      .dfh
        cmp     edi, AV2_PS_DF_H
        je      .lpf
        cmp     edi, AV2_PS_CDEF
        je      .cstore
        cmp     edi, AV2_PS_CDEF_STORE
        je      .lr
        cmp     edi, AV2_PS_LR
        je      .lrstore
        test    edi, edi
        jnz     .done                           ; TIP_H, LR_STORE
        call    av2_post_setup
        cmp     dword [r15 + AV2D.TipFrameMode], TIP_FRAME_AS_OUTPUT
        jne     .bru
        cmp     dword [r15 + AV2D.apply_deblocking_filter_tip], 0
        je      .done
        mov     edx, AV2_PS_TIP_V
        jmp     .rows
.bru:   cmp     dword [r15 + AV2D.bru_inactive], 0
        je      .df
        call    bru_alias
        jmp     .end
.df:    mov     eax, [r15 + AV2D.apply_deblocking_filter]
        or      eax, [r15 + AV2D.apply_deblocking_filter + 4]
        jz      .lpf
        mov     edx, AV2_PS_DF_V
        jmp     .rows
.lpf:   mov     eax, [r15 + AV2D.UsesLr]
        or      eax, [r15 + AV2D.gdf_frame_enable]
        jz      .cdef
        call    lpf_save
        test    eax, eax
        jnz     .end
.cdef:  mov     eax, [r15 + AV2D.cdef_frame_enable]
        or      eax, [r15 + PPB + PP.ccso_any]
        jz      .lr
        mov     edx, AV2_PS_CDEF
        jmp     .rows
.lr:    mov     eax, [r15 + AV2D.UsesLr]
        or      eax, [r15 + AV2D.gdf_frame_enable]
        jz      .done
        mov     edx, AV2_PS_LR
        jmp     .rows
.tiph:  mov     edx, AV2_PS_TIP_H
        jmp     .cols
.dfh:   mov     edx, AV2_PS_DF_H
        jmp     .cols
.cstore:
        mov     edx, AV2_PS_CDEF_STORE
        jmp     .rows
.lrstore:
        mov     edx, AV2_PS_LR_STORE
.rows:  mov     ecx, [r15 + AV2D.MiRows]
        jmp     .n
.cols:  mov     ecx, [r15 + AV2D.MiCols]
.n:     add     ecx, AV2_POST_BAND_MI - 1
        shr     ecx, AV2_POST_BAND_SHIFT
        xor     eax, eax
        pop     rbx
        ret
.done:  xor     eax, eax
.end:   xor     edx, edx
        xor     ecx, ecx
        pop     rbx
        ret

; av2_post_job(edi = stage, esi = job) -> eax: one band (column band for
; TIP_H / DF_H) of the stage.
av2_post_job:
        push    rbx
        push    rbp
        push    r12
        mov     ebx, edi
        mov     ebp, esi
        call    av2_post_setup
        cmp     ebx, AV2_PS_TIP_V
        je      .tipv
        cmp     ebx, AV2_PS_TIP_H
        je      .tiph
        cmp     ebx, AV2_PS_DF_V
        je      .df
        cmp     ebx, AV2_PS_DF_H
        je      .df
        cmp     ebx, AV2_PS_CDEF
        je      .cdef
        cmp     ebx, AV2_PS_LR
        je      .lr
        mov     edi, ebp                        ; CDEF_STORE, LR_STORE
        call    store_band
        jmp     .ok
.tipv:  xor     edi, edi
        mov     esi, ebp
        call    tip_deblock
        jmp     .ok
.tiph:  mov     edi, 1
        mov     esi, ebp
        call    tip_deblock
        jmp     .ok
.df:    xor     r12d, r12d                      ; plane
.dfp:   cmp     r12d, [r15 + SH + SEQ.NumPlanes]
        jae     .ok
        mov     edi, r12d
        mov     eax, ebp
        shl     eax, AV2_POST_BAND_SHIFT        ; first MI row / column
        lea     ecx, [rax + AV2_POST_BAND_MI]
        cmp     ebx, AV2_PS_DF_H
        je      .dfc
        xor     esi, esi                        ; pass 0 over the band's rows
        mov     edx, eax
        cmp     ecx, [r15 + AV2D.MiRows]
        cmova   ecx, [r15 + AV2D.MiRows]
        xor     r8d, r8d
        mov     r9d, [r15 + AV2D.MiCols]
        jmp     .dfr
.dfc:   mov     esi, 1                          ; pass 1 over the band's columns
        mov     r8d, eax
        mov     r9d, ecx
        cmp     r9d, [r15 + AV2D.MiCols]
        cmova   r9d, [r15 + AV2D.MiCols]
        xor     edx, edx
        mov     ecx, [r15 + AV2D.MiRows]
.dfr:   call    deblock_range
        inc     r12d
        jmp     .dfp
.cdef:  mov     edi, ebp
        call    cdef_band
        jmp     .ret
.lr:    call    lr_frame_constants
        mov     edi, ebp
        call    lr_band
.ok:    xor     eax, eax
.ret:   pop     r12
        pop     rbp
        pop     rbx
        ret

; av2_post_setup: plane bases, strides, subsampling and sizes of AV2D.cur,
; the out-of-place planes (AV2D.grain_out), PP.ccso_any and the line buffer
; layout of AV2D.post_lines.
av2_post_setup:
        mov     rax, [r15 + AV2D.cur]
        xor     ecx, ecx
.p:     mov     rdx, [rax + FR.y + rcx * 8]
        mov     [r15 + PPB + PP.cur + rcx * 8], rdx
        mov     edx, [rax + FR.stride_uv]
        test    ecx, ecx
        jnz     @f
        mov     edx, [rax + FR.stride_y]
@@:     mov     [r15 + PPB + PP.stride + rcx * 4], edx
        xor     edx, edx
        xor     r8d, r8d
        test    ecx, ecx
        jz      @f
        mov     edx, [r15 + SH + SEQ.SubsamplingX]
        mov     r8d, [r15 + SH + SEQ.SubsamplingY]
@@:     mov     [r15 + PPB + PP.subx + rcx * 4], edx
        mov     [r15 + PPB + PP.suby + rcx * 4], r8d
        mov     r9d, [r15 + AV2D.MiCols]
        shl     r9d, MI_SIZE_LOG2
        xchg    ecx, edx
        shr     r9d, cl
        xchg    ecx, edx
        mov     [r15 + PPB + PP.pw + rcx * 4], r9d
        mov     r9d, [r15 + AV2D.MiRows]
        shl     r9d, MI_SIZE_LOG2
        xchg    ecx, r8d
        shr     r9d, cl
        xchg    ecx, r8d
        mov     [r15 + PPB + PP.ph + rcx * 4], r9d
        inc     ecx
        cmp     ecx, 3
        jb      .p
        mov     ecx, [r15 + SH + SEQ.BitDepth]
        mov     [r15 + PPB + PP.bd], ecx
        mov     eax, 1
        shl     eax, cl
        dec     eax
        mov     [r15 + PPB + PP.pixmax], eax
        mov     ecx, [r15 + SH + SEQ.NumPlanes]
        xor     edx, edx
.cc:    dec     ecx
        js      .ccd
        imul    r8d, ecx, CCSOP_SIZE
        movzx   r8d, byte [r15 + AV2D.ccso + r8 + CCSOP.ccso_planes]
        or      edx, r8d
        jmp     .cc
.ccd:   mov     [r15 + PPB + PP.ccso_any], edx
        xor     ecx, ecx
.o:     mov     rax, [r15 + AV2D.grain_out + rcx * 8]
        mov     [r15 + PPB + PP.out + rcx * 8], rax
        inc     ecx
        cmp     ecx, 3
        jb      .o
        ; line buffers (av2_post_work_bytes)
        mov     eax, [r15 + AV2D.plane_h]
        shr     eax, 2
        add     eax, PL_LPF_EXTRA
        mov     [r15 + PPB + PP.lpf_cap], eax
        mov     ecx, [r15 + AV2D.plane_w]
        imul    rax, rcx                        ; rows * plane_w
        mov     rdx, [r15 + AV2D.post_lines]
        mov     [r15 + PPB + PP.lines], rdx
        lea     rdx, [rdx + rax * 2]
        mov     [r15 + PPB + PP.lines + 8], rdx
        add     rdx, rax
        mov     [r15 + PPB + PP.lines + 16], rdx
        add     rdx, rax
        mov     [r15 + PPB + PP.bmap], rdx
        mov     eax, [r15 + AV2D.plane_h]
        add     eax, eax
        mov     [r15 + PPB + PP.bmap_pl], eax
        lea     eax, [rax + rax * 2]
        add     rdx, rax
        mov     [r15 + PPB + PP.dmap], rdx
        ret

; line_row(edx = plane, eax = line buffer row) -> rax: its address; leaf,
; clobbers rcx.
line_row:
        mov     ecx, [r15 + PPB + PP.stride + rdx * 4]
        imul    rax, rcx
        add     rax, [r15 + PPB + PP.lines + rdx * 8]
        ret

; bru_alias() -> eax: 7.2 bru_inactive steps.  LrFrame = FrameStore[
; ref_frame_idx[ bru_ref ] ] by moving AV2D.cur onto that frame's plane
; buffer (av2_dec.inc FB; the reference's planes are never written again
; while shared), and the motion field reset.
bru_alias:
        mov     eax, [r15 + AV2D.bru_ref]
        mov     eax, [r15 + AV2D.ref_frame_idx + rax * 4]
        mov     rdx, [r15 + AV2D.slot + rax * 8]
        mov     eax, AV2_ESTATE
        test    rdx, rdx
        jz      .ret
        mov     r8, [r15 + AV2D.cur]
        mov     rax, [r8 + FR.fb]
        dec     dword [rax + FB.refs]
        mov     rax, [rdx + FR.fb]
        inc     dword [rax + FB.refs]
        mov     [r8 + FR.fb], rax
        xor     ecx, ecx
.pl:    mov     rax, [rdx + FR.y + rcx * 8]
        mov     [r8 + FR.y + rcx * 8], rax
        mov     [r15 + PPB + PP.cur + rcx * 8], rax
        inc     ecx
        cmp     ecx, 3
        jb      .pl
        ; MfRefFrames[ y8 ][ x8 ][ list ] = bru_ref, MfMvs = 0
        mov     rdi, [r8 + FR.mf]
        movzx   ecx, byte [r15 + AV2D.bru_ref]
        imul    ecx, ecx, 0x0101
        xor     r8d, r8d                        ; y8
.my:    mov     eax, [r15 + AV2D.MiRows]
        shr     eax, 1
        cmp     r8d, eax
        jae     .ok
        mov     r9d, r8d
        imul    r9d, [r15 + AV2D.mf_stride]
        shl     r9, 4                           ; AV2_MF_ENTRY
        add     r9, rdi
        mov     r10d, [r15 + AV2D.MiCols]
        shr     r10d, 1
.mx:    test    r10d, r10d
        jz      .myn
        mov     qword [r9], 0
        mov     [r9 + 8], rcx
        add     r9, AV2_MF_ENTRY
        dec     r10d
        jmp     .mx
.myn:   inc     r8d
        jmp     .my
.ok:    xor     eax, eax
.ret:   ret

; band_rows(edi = band) -> eax first MI row, edx end MI row of the band;
; leaf.
band_rows:
        mov     eax, edi
        shl     eax, AV2_POST_BAND_SHIFT
        lea     edx, [rax + AV2_POST_BAND_MI]
        cmp     edx, [r15 + AV2D.MiRows]
        cmova   edx, [r15 + AV2D.MiRows]
        ret

; dmap_row(edi = MI row) -> rdi: its dirty map row; leaf.
dmap_row:
        imul    edi, [r15 + AV2D.mi_stride]
        add     rdi, [r15 + PPB + PP.dmap]
        ret

; dmap_clear(edi = band): zeroes the band's dirty map rows; leaf.
dmap_clear:
        call    band_rows
        sub     edx, eax
        imul    edx, [r15 + AV2D.mi_stride]
        mov     edi, eax
        call    dmap_row
        mov     ecx, edx
        xor     eax, eax
        rep     stosb
        ret

; store_band(edi = band): copies the band's MI blocks whose dirty bit
; 1 << plane is set from PP.out into the frame, one run of consecutive
; blocks per copy.
WB_row          = 0
WB_end          = 4
WB_plane        = 8
WB_dm           = 16
WB_SIZE         = 32
store_band:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, WB_SIZE
        call    band_rows
        mov     [rsp + WB_row], eax
        mov     [rsp + WB_end], edx
.h:     mov     edi, [rsp + WB_row]
        cmp     edi, [rsp + WB_end]
        jae     .done
        call    dmap_row
        mov     [rsp + WB_dm], rdi
        mov     dword [rsp + WB_plane], 0
.p:     mov     r14d, [rsp + WB_plane]
        cmp     r14d, [r15 + SH + SEQ.NumPlanes]
        jae     .hn
        mov     eax, [rsp + WB_row]
        mov     ecx, [r15 + PPB + PP.suby + r14 * 4]
        shl     eax, MI_SIZE_LOG2
        shr     eax, cl
        mov     r12d, [r15 + PPB + PP.stride + r14 * 4]
        imul    rax, r12
        mov     rbx, [r15 + PPB + PP.cur + r14 * 8]
        add     rbx, rax                        ; frame row
        mov     r13, [r15 + PPB + PP.out + r14 * 8]
        add     r13, rax                        ; PP.out row
        mov     ebp, MI_SIZE
        shr     ebp, cl                         ; rows per MI
        mov     ecx, r14d
        mov     r9d, 1
        shl     r9d, cl                         ; dirty bit
        mov     rsi, [rsp + WB_dm]
        xor     r10d, r10d                      ; column
.s:     cmp     r10d, [r15 + AV2D.MiCols]
        jae     .pn
        test    [rsi + r10], r9b
        jnz     .run
        inc     r10d
        jmp     .s
.run:   mov     r11d, r10d                      ; run start
.e:     inc     r10d
        cmp     r10d, [r15 + AV2D.MiCols]
        jae     .cp
        test    [rsi + r10], r9b
        jnz     .e
.cp:    push    rsi
        push    r9
        push    r10
        mov     ecx, [r15 + PPB + PP.subx + r14 * 4]
        mov     eax, r11d
        shl     eax, MI_SIZE_LOG2
        shr     eax, cl                         ; x0
        mov     edx, r10d
        sub     edx, r11d
        shl     edx, MI_SIZE_LOG2
        shr     edx, cl                         ; width
        lea     rdi, [rbx + rax * 2]
        lea     rsi, [r13 + rax * 2]
        mov     ecx, ebp
        mov     r8d, r12d
        call    av_copy_plane
        pop     r10
        pop     r9
        pop     rsi
        jmp     .s
.pn:    inc     dword [rsp + WB_plane]
        jmp     .p
.hn:    inc     dword [rsp + WB_row]
        jmp     .h
.done:  add     rsp, WB_SIZE
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ===========================================================================
; 7.16 / 7.17 deblocking
; ===========================================================================

; df_lvl_q_side(edi = lvl) -> eax qThr, edx side (7.17.5 output equations).
df_lvl_q_side:
        push    rbx
        mov     ebx, edi
        xor     esi, esi
        mov     edx, [r15 + PPB + PP.bd]
        call    av2_get_q
        add     eax, 1 shl (QUANT_TABLE_BITS - 1)
        shr     eax, QUANT_TABLE_BITS + 6       ; Round2( q, QUANT_TABLE_BITS ) >> 6
        mov     r8d, eax
        mov     ecx, [r15 + PPB + PP.bd]
        lea     eax, [rcx * 8 - 64]
        lea     eax, [rax + rax * 2]            ; 24 * (BitDepth - 8)
        mov     edx, ebx
        sub     edx, eax
        test    edx, edx
        jns     @f
        xor     edx, edx
@@:     cmp     edx, MAX_SIDE_TABLE - 1
        jle     @f
        mov     edx, MAX_SIDE_TABLE - 1
@@:     movsx   eax, word [av2_side_thresholds + rdx * 2]
        mov     edx, 1
        neg     ecx
        add     ecx, 12
        shl     edx, cl
        add     eax, edx
        jns     @f
        xor     eax, eax
@@:     inc     ecx                             ; 13 - BitDepth
        shr     eax, cl
        mov     edx, eax
        mov     eax, r8d
        pop     rbx
        ret

; df_q_side(edi = row, esi = col, edx = plane, ecx = pass) -> eax qThr,
; edx side: 7.17.5 with 7.17.6.
df_q_side:
        push    rbx
        push    r12
        push    r13
        mov     r12d, edx
        mov     r13d, ecx
        AV2_MI_ADDR rax, eax, edi, esi
        test    r12d, r12d
        jnz     .ch
        movzx   esi, byte [rax + MI.SegmentIds]
        movzx   ecx, word [rax + MI.LumaQIndex]
        jmp     .q
.ch:    movzx   esi, byte [rax + MI.ChromaSegmentIds]
        movzx   ecx, word [rax + MI.ChromaQIndex]
.q:     mov     [r15 + AV2D.CurrentQIndex], ecx
        xor     edi, edi
        call    av2_get_qindex
        xor     ecx, ecx
        cmp     r12d, 1
        jne     .d2
        mov     ecx, [r15 + AV2D.DeltaQUAc]
        add     ecx, [r15 + SH + SEQ.BaseUVAcDeltaQ]
        jmp     .qc
.d2:    cmp     r12d, 2
        jne     .qc
        mov     ecx, [r15 + AV2D.DeltaQVAc]
        add     ecx, [r15 + SH + SEQ.BaseUVAcDeltaQ]
.qc:    test    eax, eax                        ; q_clamped( qindex2, delta )
        jnz     .clamp
        test    ecx, ecx
        jg      .clamp
        xor     eax, eax
        jmp     .lvl
.clamp: add     eax, ecx
        cmp     eax, 1
        jge     @f
        mov     eax, 1
@@:     cmp     eax, [r15 + SH + SEQ.MaxQ]
        jle     .lvl
        mov     eax, [r15 + SH + SEQ.MaxQ]
.lvl:   mov     ecx, r13d                       ; i = plane ? plane + 1 : pass
        test    r12d, r12d
        jz      @f
        lea     ecx, [r12 + 1]
@@:     mov     ecx, [r15 + AV2D.DfDeltaQ + rcx * 4]
        lea     edi, [rax + rcx * DF_DELTA_SCALE]
        call    df_lvl_q_side
        pop     r13
        pop     r12
        pop     rbx
        ret

; df_max_width(edi = plane, esi = filterSize, edx = sbEdge) -> eax
; maxWidthPos, edx maxWidthNeg (7.17.3); leaf.
df_max_width:
        mov     eax, 1
        cmp     esi, 4
        jle     .neg
        mov     eax, 3
        cmp     esi, 8
        je      .neg
        mov     eax, 4
        test    edi, edi
        jnz     .neg
        mov     eax, 6
        cmp     esi, 16
        je      .neg
        mov     eax, 8
.neg:   test    edx, edx
        mov     edx, eax
        jz      .ret
        mov     ecx, 6
        test    edi, edi
        jz      @f
        mov     ecx, 2
@@:     cmp     edx, ecx
        jle     .ret
        mov     edx, ecx
.ret:   ret

; df_filt_max_size(edi = pass, esi = isTxEdge, edx = txSz, ecx = subPuSize)
; -> eax txSz, edx isSubPuEdge (7.17.2 filt_max_size); leaf.
df_filt_max_size:
        lea     r8, [av2_tx_width]
        test    edi, edi
        jz      @f
        lea     r8, [av2_tx_height]
@@:     mov     eax, edx
        movzx   r9d, byte [r8 + rdx]            ; dimension of txSz
        movzx   r10d, byte [r8 + rcx]           ; dimension of subPuSize
        mov     edx, 1
        cmp     r9d, r10d
        jae     @f
        xor     edx, edx
        ret
@@:     test    esi, esi
        jnz     .sub
        cmp     r9d, 8
        jne     @f
        mov     eax, TX_4X4
        ret
@@:     cmp     r9d, 16
        jne     .sub
        cmp     r10d, 16
        jne     .sub
        mov     eax, TX_8X8
        ret
.sub:   mov     eax, ecx
        ret

; absolute value of a 32-bit register (tmp is clobbered)
macro ABS32 r, tmp {
        mov     tmp, r
        sar     tmp, 31
        xor     r, tmp
        sub     r, tmp
}

; df_filter_choice(rdi = &CurrFrame[ plane ][ y ][ x ], rsi = step to the
; next sample across the edge (bytes), rdx = byte offset of the line
; (count - 1) along the edge, ecx = qThr, r8d = sideThr, r9d = maxWidthNeg,
; r10d = maxWidthPos) -> eax width (7.17.7.2); leaf.
;   stack: s[ -8..7 ] at [rsp + (k + 8) * 4], t at +64, secondDeriv[ -2..1 ]
;   at +128
DFC_S = 0
DFC_T = 64
DFC_D = 128
df_filter_choice:
        xor     eax, eax
        test    ecx, ecx
        jz      .ret
        test    r8d, r8d
        jz      .ret
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 144
        ; maxSamplesPos / Neg = Clip3( 3, 8, maxWidth + 1 )
        lea     r11d, [r10 + 1]
        cmp     r11d, 3
        jge     @f
        mov     r11d, 3
@@:     cmp     r11d, 8
        jle     @f
        mov     r11d, 8
@@:     lea     ebx, [r9 + 1]
        cmp     ebx, 3
        jge     @f
        mov     ebx, 3
@@:     cmp     ebx, 8
        jle     @f
        mov     ebx, 8
@@:     xor     eax, eax
        mov     r12, rdi
.lp:    movzx   ebp, word [r12]
        mov     [rsp + DFC_S + 32 + rax * 4], ebp
        movzx   ebp, word [r12 + rdx]
        mov     [rsp + DFC_T + 32 + rax * 4], ebp
        add     r12, rsi
        inc     eax
        cmp     eax, r11d
        jb      .lp
        mov     r12, rdi
        lea     r13, [rsp + DFC_S + 28]
.ln:    sub     r12, rsi
        movzx   ebp, word [r12]
        mov     [r13], ebp
        movzx   ebp, word [r12 + rdx]
        mov     [r13 + DFC_T - DFC_S], ebp
        sub     r13, 4
        dec     ebx
        jnz     .ln
        ; secondDeriv[ dist ], dist = -2..1
        irp     dist, -2, -1, 0, 1 {
        mov     eax, [rsp + DFC_S + (dist + 7) * 4]
        mov     ebp, [rsp + DFC_S + (dist + 8) * 4]
        add     ebp, ebp
        sub     eax, ebp
        add     eax, [rsp + DFC_S + (dist + 9) * 4]
        ABS32   eax, ebp
        mov     r12d, [rsp + DFC_T + (dist + 7) * 4]
        mov     ebp, [rsp + DFC_T + (dist + 8) * 4]
        add     ebp, ebp
        sub     r12d, ebp
        add     r12d, [rsp + DFC_T + (dist + 9) * 4]
        ABS32   r12d, ebp
        lea     eax, [rax + r12 + 1]
        shr     eax, 1
        mov     [rsp + DFC_D + (dist + 2) * 4], eax
        }
        mov     r12d, [rsp + DFC_D + 0]         ; secondDeriv[ -2 ]
        mov     r13d, [rsp + DFC_D + 12]        ; secondDeriv[ 1 ]
        mov     r14d, [rsp + DFC_D + 4]
        add     r14d, [rsp + DFC_D + 8]         ; secondDeriv[ -1 ] + [ 0 ]
        xor     eax, eax
        cmp     r12d, r8d
        jg      .out
        cmp     r13d, r8d
        jg      .out
        mov     eax, 1
        cmp     r10d, 1
        je      .out
        mov     ebp, r8d
        shr     ebp, 2
        cmp     r12d, ebp
        jg      .out
        cmp     r13d, ebp
        jg      .out
        lea     ebp, [rcx * 4]
        cmp     r14d, ebp
        jg      .out
        mov     eax, 2
        mov     ebp, r8d
        shr     ebp, 3
        cmp     r12d, ebp
        jg      .out
        cmp     r13d, ebp
        jg      .out
        lea     ebp, [rcx + rcx * 2]
        cmp     r14d, ebp
        jg      .out
        lea     r11d, [r8 + r8 * 2]
        shr     r11d, 4                         ; endThr
        cmp     r9d, 2
        jle     .e0
        ; |s[-1] - s[-4] - 3 * (s[-1] - s[-2])|
        mov     ebx, [rsp + DFC_S + 7 * 4]
        mov     ebp, ebx
        sub     ebp, [rsp + DFC_S + 6 * 4]
        lea     ebp, [rbp + rbp * 2]
        sub     ebx, [rsp + DFC_S + 4 * 4]
        sub     ebx, ebp
        ABS32   ebx, ebp
        mov     r12d, [rsp + DFC_T + 7 * 4]
        mov     ebp, r12d
        sub     ebp, [rsp + DFC_T + 6 * 4]
        lea     ebp, [rbp + rbp * 2]
        sub     r12d, [rsp + DFC_T + 4 * 4]
        sub     r12d, ebp
        ABS32   r12d, ebp
        lea     ebx, [rbx + r12 + 1]
        shr     ebx, 1
        cmp     ebx, r11d
        jg      .out
.e0:    mov     ebx, [rsp + DFC_S + 8 * 4]
        mov     ebp, ebx
        sub     ebp, [rsp + DFC_S + 9 * 4]
        lea     ebp, [rbp + rbp * 2]
        sub     ebx, [rsp + DFC_S + 11 * 4]
        sub     ebx, ebp
        ABS32   ebx, ebp
        mov     r12d, [rsp + DFC_T + 8 * 4]
        mov     ebp, r12d
        sub     ebp, [rsp + DFC_T + 9 * 4]
        lea     ebp, [rbp + rbp * 2]
        sub     r12d, [rsp + DFC_T + 11 * 4]
        sub     r12d, ebp
        ABS32   r12d, ebp
        lea     ebx, [rbx + r12 + 1]
        shr     ebx, 1
        cmp     ebx, r11d
        jg      .out
        mov     eax, 3
        cmp     r10d, 3
        je      .out
        shl     r14d, 4                         ; transition
        mov     r13d, 3                         ; prevDist
        mov     r11d, 4                         ; dist
.dl:    cmp     r11d, r10d
        jg      .maxp
        movzx   eax, byte [av2_q_first + r11 - 4]
        imul    eax, ecx                        ; qThr4
        cmp     r14d, eax
        jg      .prev
        mov     r12d, r8d
        imul    r12d, r11d
        shr     r12d, 4                         ; endThr4
        mov     ebx, r11d                       ; dist2 = Min( 7, dist )
        cmp     ebx, 7
        jle     @f
        mov     ebx, 7
@@:     cmp     r9d, ebx
        jl      .pos
        ; |s[-1] - s[-dist2-1] - dist2 * (s[-1] - s[-2])| (index 7 - dist2)
        mov     ebp, 7
        sub     ebp, ebx
        mov     eax, [rsp + DFC_S + 7 * 4]
        mov     edx, eax
        sub     edx, [rsp + DFC_S + 6 * 4]
        imul    edx, ebx
        sub     eax, [rsp + DFC_S + rbp * 4]
        sub     eax, edx
        ABS32   eax, edx
        mov     edi, [rsp + DFC_T + 7 * 4]
        mov     edx, edi
        sub     edx, [rsp + DFC_T + 6 * 4]
        imul    edx, ebx
        sub     edi, [rsp + DFC_T + rbp * 4]
        sub     edi, edx
        ABS32   edi, edx
        lea     eax, [rax + rdi + 1]
        shr     eax, 1
        cmp     eax, r12d
        jg      .prev
.pos:   mov     eax, [rsp + DFC_S + 8 * 4]      ; |s[0] - s[dist2] - dist2 * (s[0] - s[1])|
        mov     edx, eax
        sub     edx, [rsp + DFC_S + 9 * 4]
        imul    edx, ebx
        sub     eax, [rsp + DFC_S + 32 + rbx * 4]
        sub     eax, edx
        ABS32   eax, edx
        mov     edi, [rsp + DFC_T + 8 * 4]
        mov     edx, edi
        sub     edx, [rsp + DFC_T + 9 * 4]
        imul    edx, ebx
        sub     edi, [rsp + DFC_T + 32 + rbx * 4]
        sub     edi, edx
        ABS32   edi, edx
        lea     eax, [rax + rdi + 1]
        shr     eax, 1
        cmp     eax, r12d
        jg      .prev
        mov     r13d, r11d
        add     r11d, 2
        jmp     .dl
.prev:  mov     eax, r13d
        jmp     .out
.maxp:  mov     eax, r10d
.out:   add     rsp, 144
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
.ret:   ret

; df_sample_filter(rdi = &CurrFrame[ plane ][ y ][ x ], rsi = step across
; the edge (bytes), edx = qThr, ecx = maxWidthNeg, r8d = maxWidthPos,
; r9d = prevLossless | currLossless << 1) (7.17.7.1); leaf.
df_sample_filter:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r10d, r8d                       ; width = Max( neg, pos )
        cmp     r10d, ecx
        jge     @f
        mov     r10d, ecx
@@:     movzx   eax, byte [av2_q_thresh_mults + r10 - 1]
        imul    edx, eax                        ; qThrClamp
        movzx   eax, word [rdi]                 ; q0
        mov     r11, rdi
        sub     r11, rsi
        movzx   ebx, word [r11]                 ; p0
        sub     eax, ebx
        lea     eax, [rax + rax * 2]            ; 3 * (q0 - p0)
        sub     r11, rsi
        movzx   ebx, word [r11]                 ; p1
        add     eax, ebx
        movzx   ebx, word [rdi + rsi]           ; q1
        sub     eax, ebx
        shl     eax, 2                          ; deltaM2 *= 4
        cmp     eax, edx
        jle     @f
        mov     eax, edx
@@:     neg     edx
        cmp     eax, edx
        jge     @f
        mov     eax, edx
@@:     movsxd  rax, eax
        movzx   ebx, byte [av2_w_mult + rcx - 1]
        imul    rbx, rax                        ; deltaM2Neg
        movzx   ebp, byte [av2_w_mult + r8 - 1]
        imul    rbp, rax                        ; deltaM2Pos
        mov     r14d, [r15 + PPB + PP.pixmax]
        xor     r11d, r11d                      ; i
        mov     r12, rdi                        ; q side
        mov     r13, rdi                        ; p side
.l:     sub     r13, rsi
        test    r9d, 2
        jnz     .p
        mov     eax, r8d
        sub     eax, r11d
        movsxd  rax, eax
        imul    rax, rbp
        add     rax, 1 shl (2 + DF_SHIFT)
        sar     rax, 3 + DF_SHIFT               ; diffPos
        movzx   edx, word [r12]
        sub     edx, eax
        jns     @f
        xor     edx, edx
@@:     cmp     edx, r14d
        jle     @f
        mov     edx, r14d
@@:     mov     [r12], dx
.p:     cmp     r11d, ecx
        jge     .n
        test    r9d, 1
        jnz     .n
        mov     eax, ecx
        sub     eax, r11d
        movsxd  rax, eax
        imul    rax, rbx
        add     rax, 1 shl (2 + DF_SHIFT)
        sar     rax, 3 + DF_SHIFT               ; diffNeg
        movzx   edx, word [r13]
        add     edx, eax
        jns     @f
        xor     edx, edx
@@:     cmp     edx, r14d
        jle     @f
        mov     edx, r14d
@@:     mov     [r13], dx
.n:     add     r12, rsi
        inc     r11d
        cmp     r11d, r10d
        jb      .l
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; av2_post_deblock: 7.17.1.
av2_post_deblock:
        push    rbx
        push    rbp
        xor     ebx, ebx                        ; plane
.pl:    cmp     ebx, [r15 + SH + SEQ.NumPlanes]
        jae     .done
        xor     ebp, ebp                        ; pass
.ps:    mov     edi, ebx
        mov     esi, ebp
        xor     edx, edx
        mov     ecx, [r15 + AV2D.MiRows]
        call    av2_post_deblock_rows
        inc     ebp
        cmp     ebp, 2
        jb      .ps
        inc     ebx
        jmp     .pl
.done:  pop     rbp
        pop     rbx
        ret

; av2_post_deblock_rows(edi = plane, esi = pass, edx = first MI row, ecx =
; end MI row) -> eax 0: the edges of 7.17.1 for one plane and pass at the
; MI rows [ first, end ) (first a multiple of 1 << subY), nothing when
; apply_deblocking_filter selects neither.  An edge reads at most 8 luma /
; 5 chroma samples on each side and modifies at most 8 / 4 (7.17.7).
av2_post_deblock_rows:
        xor     r8d, r8d
        mov     r9d, [r15 + AV2D.MiCols]
; deblock_range(edi = plane, esi = pass, edx = first MI row, ecx = end MI
; row, r8d = first MI column, r9d = end MI column) -> eax 0: those edges of
; av2_post_deblock_rows in the MI columns [ first, end ) (first a multiple
; of 1 << subX).
DR_c0           = 0
DR_c1           = 4
deblock_range:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 16
        mov     [rsp + DR_c0], r8d
        mov     [rsp + DR_c1], r9d
        mov     r12d, edi                       ; plane
        mov     r13d, esi                       ; pass
        mov     ebx, edx                        ; row
        mov     r14d, ecx
        mov     eax, r13d
        test    r12d, r12d
        jz      @f
        lea     eax, [r12 + 1]
@@:     cmp     dword [r15 + AV2D.apply_deblocking_filter + rax * 4], 0
        je      .done
.r:     cmp     ebx, r14d
        jae     .done
        mov     ebp, [rsp + DR_c0]              ; col
.c:     cmp     ebp, [rsp + DR_c1]
        jae     .rn
        mov     edi, r12d
        mov     esi, r13d
        mov     edx, ebx
        mov     ecx, ebp
        call    df_edge
        mov     ecx, [r15 + PPB + PP.subx + r12 * 4]
        mov     eax, 1
        shl     eax, cl
        add     ebp, eax
        jmp     .c
.rn:    mov     ecx, [r15 + PPB + PP.suby + r12 * 4]
        mov     eax, 1
        shl     eax, cl
        add     ebx, eax
        jmp     .r
.done:  xor     eax, eax
        add     rsp, 16
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; df_edge(edi = plane, esi = pass, edx = row, ecx = col): 7.17.2.
E_plane         = 0
E_pass          = 4
E_row           = 8
E_col           = 12
E_subx          = 16
E_suby          = 20
E_xP            = 24
E_yP            = 28
E_prevRow       = 32
E_prevCol       = 36
E_sbEdge        = 40
E_isSubPu       = 44
E_subPu         = 48
E_currLL        = 52
E_prevLL        = 56
E_txSz          = 60
E_prevSubPu     = 64
E_prevTxSz      = 68
E_isBlockEdge   = 72
E_isTxEdge      = 76
E_skip          = 80
E_currQ         = 84
E_currSide      = 88
E_qThr          = 92
E_side          = 96
E_maxPos        = 100
E_maxNeg        = 104
E_width         = 108
E_pt            = 112
E_baseRow       = 116
E_baseCol       = 120
E_ptr           = 128
E_step          = 136
E_along         = 144
E_SIZE          = 160
df_edge:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, E_SIZE
        mov     [rsp + E_plane], edi
        mov     [rsp + E_pass], esi
        mov     [rsp + E_row], edx
        mov     [rsp + E_col], ecx
        xor     eax, eax
        test    edi, edi
        setnz   al
        mov     [rsp + E_pt], eax
        cmp     dword [r15 + AV2D.use_bru], 0
        je      .nobru
        mov     eax, [r15 + AV2D.SbSize]
        movzx   ecx, byte [av2_mi_width_log2 + rax]
        mov     eax, [rsp + E_row]
        shr     eax, cl
        shl     eax, cl
        mov     edx, [rsp + E_col]
        shr     edx, cl
        shl     edx, cl
        AV2_MI_ADDR rax, eax, eax, edx
        cmp     byte [rax + MI.BruModes], BRU_ACTIVE
        jne     .ret
.nobru: mov     eax, [rsp + E_plane]
        mov     ecx, [r15 + PPB + PP.subx + rax * 4]
        mov     [rsp + E_subx], ecx
        mov     ecx, [r15 + PPB + PP.suby + rax * 4]
        mov     [rsp + E_suby], ecx
        AV2_MI_ADDR rbx, ebx, [rsp + E_row], [rsp + E_col]
        ; tile / 64x64 edges
        xor     r8d, r8d                        ; tileVertEdge | tileHorzEdge
        xor     r9d, r9d                        ; sbEdge
        cmp     dword [rsp + E_pass], 0
        jne     .hz
        movzx   eax, word [rbx + MI.MiColStartGrid]
        cmp     eax, [rsp + E_col]
        jne     .te
        mov     r8d, 1
        mov     r9d, 1
        jmp     .te
.hz:    movzx   eax, word [rbx + MI.MiRowStartGrid]
        cmp     eax, [rsp + E_row]
        jne     @f
        mov     r8d, 1
@@:     test    dword [rsp + E_row], 15         ; ( y % 64 ) == 0
        jnz     .te
        mov     r9d, 1
.te:    mov     [rsp + E_sbEdge], r9d
        test    r8d, r8d
        jz      @f
        cmp     dword [r15 + SH + SEQ.disable_loopfilters_across_tiles], 0
        jne     .ret
@@:     ; onScreen
        cmp     dword [rsp + E_pass], 0
        jne     @f
        cmp     dword [rsp + E_col], 0
        je      .ret
        jmp     .os
@@:     cmp     dword [rsp + E_row], 0
        je      .ret
.os:    mov     eax, [rsp + E_col]
        shl     eax, MI_SIZE_LOG2
        mov     ecx, [rsp + E_subx]
        shr     eax, cl
        mov     [rsp + E_xP], eax
        mov     eax, [rsp + E_row]
        shl     eax, MI_SIZE_LOG2
        mov     ecx, [rsp + E_suby]
        shr     eax, cl
        mov     [rsp + E_yP], eax
        ; prevRow = row - (dy << subY), prevCol = col - (dx << subX)
        mov     eax, [rsp + E_row]
        mov     edx, [rsp + E_col]
        cmp     dword [rsp + E_pass], 0
        jne     @f
        mov     ecx, [rsp + E_subx]
        mov     r8d, 1
        shl     r8d, cl
        sub     edx, r8d
        jmp     .pv
@@:     mov     ecx, [rsp + E_suby]
        mov     r8d, 1
        shl     r8d, cl
        sub     eax, r8d
.pv:    mov     [rsp + E_prevRow], eax
        mov     [rsp + E_prevCol], edx
        AV2_MI_ADDR r12, r12d, eax, edx
        mov     ebp, [rsp + E_pt]
        ; isSubPuEdge
        xor     eax, eax
        cmp     dword [r15 + AV2D.allow_df_sub_pu], 0
        je      .sp
        movzx   ecx, word [rbx + MI.SubPuColBase + rbp * 2]
        cmp     cx, [r12 + MI.SubPuColBase + rbp * 2]
        setne   al
        movzx   ecx, word [rbx + MI.SubPuRowBase + rbp * 2]
        cmp     cx, [r12 + MI.SubPuRowBase + rbp * 2]
        setne   cl
        or      al, cl
.sp:    mov     [rsp + E_isSubPu], eax
        movzx   eax, byte [rbx + MI.SubPuSize + rbp]
        mov     [rsp + E_subPu], eax
        movzx   eax, byte [r12 + MI.SubPuSize + rbp]
        mov     [rsp + E_prevSubPu], eax
        ; lossless
        movzx   eax, byte [rbx + MI.SegmentIds]
        movzx   ecx, byte [r12 + MI.SegmentIds]
        test    ebp, ebp
        jz      @f
        movzx   eax, byte [rbx + MI.ChromaSegmentIds]
        movzx   ecx, byte [r12 + MI.ChromaSegmentIds]
@@:     movzx   eax, byte [r15 + AV2D.LosslessArray + rax]
        mov     [rsp + E_currLL], eax
        movzx   ecx, byte [r15 + AV2D.LosslessArray + rcx]
        mov     [rsp + E_prevLL], ecx
        movzx   eax, word [rbx + MI.MiRowBase + rbp * 2]
        mov     [rsp + E_baseRow], eax
        movzx   eax, word [rbx + MI.MiColBase + rbp * 2]
        mov     [rsp + E_baseCol], eax
        movzx   r14d, byte [rbx + MI.MiSizes + rbp]  ; MiSize
        ; transform information at plane positions
        mov     eax, [rsp + E_row]
        mov     ecx, [rsp + E_suby]
        shr     eax, cl
        mov     edx, [rsp + E_col]
        mov     ecx, [rsp + E_subx]
        shr     edx, cl
        AV2_MI_ADDR r13, r13d, eax, edx
        mov     eax, [rsp + E_prevRow]
        mov     ecx, [rsp + E_suby]
        shr     eax, cl
        mov     edx, [rsp + E_prevCol]
        mov     ecx, [rsp + E_subx]
        shr     edx, cl
        AV2_MI_ADDR r8, r8d, eax, edx
        mov     ecx, [rsp + E_plane]
        movzx   eax, byte [r13 + MI.DeblockingTxSizes + rcx]
        mov     [rsp + E_txSz], eax
        movzx   eax, byte [r8 + MI.DeblockingTxSizes + rcx]
        mov     [rsp + E_prevTxSz], eax
        xor     eax, eax
        movzx   ecx, word [r13 + MI.TxColBase + rbp * 2]
        cmp     cx, [r8 + MI.TxColBase + rbp * 2]
        setne   al
        movzx   ecx, word [r13 + MI.TxRowBase + rbp * 2]
        cmp     cx, [r8 + MI.TxRowBase + rbp * 2]
        setne   cl
        or      al, cl
        mov     [rsp + E_isTxEdge], eax
        ; chroma: the bottom-right mode info of the block
        test    ebp, ebp
        jz      .sk
        movzx   eax, byte [av2_num_4x4_blocks_high + r14]
        add     eax, [rsp + E_baseRow]
        dec     eax
        mov     [rsp + E_row], eax
        movzx   edx, byte [av2_num_4x4_blocks_wide + r14]
        add     edx, [rsp + E_baseCol]
        dec     edx
        mov     [rsp + E_col], edx
        AV2_MI_ADDR rbx, ebx, eax, edx
.sk:    movzx   eax, byte [rbx + MI.Skips]
        test    ebp, ebp
        jz      .sk2
        cmp     byte [rbx + MI.RegionTypes], INTRA_REGION
        je      .sk0
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        je      .sk2
        cmp     dword [r15 + SH + SEQ.enable_sdp], 0
        je      .sk2
.sk0:   xor     eax, eax
.sk2:   mov     [rsp + E_skip], eax
        ; isBlockEdge: xR = xP - baseX == 0 (pass 0), yR == 0 (pass 1)
        cmp     dword [rsp + E_pass], 0
        jne     @f
        mov     eax, [rsp + E_baseCol]
        shl     eax, MI_SIZE_LOG2
        mov     ecx, [rsp + E_subx]
        shr     eax, cl
        cmp     eax, [rsp + E_xP]
        jmp     .be
@@:     mov     eax, [rsp + E_baseRow]
        shl     eax, MI_SIZE_LOG2
        mov     ecx, [rsp + E_suby]
        shr     eax, cl
        cmp     eax, [rsp + E_yP]
.be:    sete    al
        movzx   eax, al
        mov     [rsp + E_isBlockEdge], eax
        ; sub-PU edge sizes
        cmp     dword [rsp + E_isSubPu], 0
        je      .str
        mov     edi, [rsp + E_pass]
        mov     esi, [rsp + E_isTxEdge]
        mov     edx, [rsp + E_txSz]
        mov     ecx, [rsp + E_subPu]
        call    df_filt_max_size
        mov     [rsp + E_txSz], eax
        mov     [rsp + E_isSubPu], edx
        mov     edi, [rsp + E_pass]
        mov     esi, [rsp + E_isTxEdge]
        mov     edx, [rsp + E_prevTxSz]
        mov     ecx, [rsp + E_prevSubPu]
        call    df_filt_max_size
        mov     [rsp + E_prevTxSz], eax
        cmp     dword [rsp + E_isBlockEdge], 0
        je      .str
        mov     dword [rsp + E_isSubPu], 0
.str:   mov     edi, [rsp + E_row]
        mov     esi, [rsp + E_col]
        mov     edx, [rsp + E_plane]
        mov     ecx, [rsp + E_pass]
        call    df_q_side
        mov     [rsp + E_currQ], eax
        mov     [rsp + E_currSide], edx
        mov     edi, [rsp + E_prevRow]
        mov     esi, [rsp + E_prevCol]
        mov     edx, [rsp + E_plane]
        mov     ecx, [rsp + E_pass]
        call    df_q_side                       ; eax prevQ, edx prevSide
        ; applyFilter
        mov     ecx, [rsp + E_isTxEdge]
        or      ecx, [rsp + E_isSubPu]
        jz      .ret
        mov     r8d, [rsp + E_currQ]
        mov     r9d, [rsp + E_currSide]
        test    r8d, r8d
        jz      @f
        test    r9d, r9d
        jnz     .af
@@:     test    eax, eax
        jz      .ret
        test    edx, edx
        jz      .ret
.af:    cmp     dword [rsp + E_isBlockEdge], 0
        jne     .apply
        cmp     dword [rsp + E_skip], 0
        je      .apply
        cmp     dword [rsp + E_isSubPu], 0
        je      .ret
.apply: ; qThr / side
        mov     ecx, r8d
        test    r8d, r8d
        jz      .qm
        test    eax, eax
        jz      .qm
        lea     ecx, [r8 + rax + 1]
        shr     ecx, 1
        jmp     .qd
.qm:    cmp     ecx, eax
        jae     .qd
        mov     ecx, eax
.qd:    mov     r10d, r9d
        test    r9d, r9d
        jz      .sm
        test    edx, edx
        jz      .sm
        lea     r10d, [r9 + rdx + 1]
        shr     r10d, 1
        jmp     .sd
.sm:    cmp     r10d, edx
        jae     .sd
        mov     r10d, edx
.sd:    cmp     dword [rsp + E_isSubPu], 0
        je      @f
        cmp     dword [rsp + E_isTxEdge], 0
        jne     @f
        shr     ecx, 3
        shr     r10d, 3
@@:     mov     [rsp + E_qThr], ecx
        mov     [rsp + E_side], r10d
        ; filterSize (7.17.4) clipped at the edge of the screen
        lea     r8, [av2_tx_width]
        cmp     dword [rsp + E_pass], 0
        je      @f
        lea     r8, [av2_tx_height]
@@:     mov     eax, [rsp + E_txSz]
        movzx   esi, byte [r8 + rax]
        mov     eax, [rsp + E_prevTxSz]
        movzx   eax, byte [r8 + rax]
        cmp     esi, eax
        jbe     @f
        mov     esi, eax
@@:     mov     ecx, [rsp + E_plane]
        mov     edx, 16
        test    ecx, ecx
        jz      @f
        mov     edx, 8
@@:     mov     eax, [rsp + E_xP]
        mov     r8d, [r15 + PPB + PP.pw + rcx * 4]
        cmp     dword [rsp + E_pass], 0
        je      @f
        mov     eax, [rsp + E_yP]
        mov     r8d, [r15 + PPB + PP.ph + rcx * 4]
@@:     add     eax, edx
        cmp     eax, r8d
        jbe     @f
        cmp     esi, edx
        jbe     @f
        mov     esi, edx
@@:     mov     eax, [rsp + E_prevLL]
        and     eax, [rsp + E_currLL]
        jnz     .ret
        mov     edi, [rsp + E_plane]
        mov     edx, [rsp + E_sbEdge]
        call    df_max_width
        mov     [rsp + E_maxPos], eax
        mov     [rsp + E_maxNeg], edx
        ; sample pointer and steps
        mov     ecx, [rsp + E_plane]
        mov     eax, [rsp + E_yP]
        imul    eax, [r15 + PPB + PP.stride + rcx * 4]
        mov     rdi, [r15 + PPB + PP.cur + rcx * 8]
        add     rdi, rax
        mov     eax, [rsp + E_xP]
        lea     rdi, [rdi + rax * 2]
        mov     [rsp + E_ptr], rdi
        mov     eax, [r15 + PPB + PP.stride + rcx * 4]
        mov     esi, 2
        cmp     dword [rsp + E_pass], 0
        je      @f
        xchg    eax, esi
@@:     mov     [rsp + E_step], rsi
        mov     [rsp + E_along], rax
        lea     rdx, [rax + rax * 2]            ; (MI_SIZE - 1) lines along
        mov     ecx, [rsp + E_qThr]
        mov     r8d, [rsp + E_side]
        mov     r9d, [rsp + E_maxNeg]
        mov     r10d, [rsp + E_maxPos]
        call    df_filter_choice
        test    eax, eax
        jz      .ret
        mov     ecx, [rsp + E_maxNeg]
        cmp     ecx, eax
        jbe     @f
        mov     ecx, eax
@@:     mov     r8d, [rsp + E_maxPos]
        cmp     r8d, eax
        jbe     @f
        mov     r8d, eax
@@:     mov     [rsp + E_maxNeg], ecx
        mov     [rsp + E_maxPos], r8d
        mov     r9d, [rsp + E_currLL]
        add     r9d, r9d
        or      r9d, [rsp + E_prevLL]
        mov     [rsp + E_width], r9d
        mov     ebx, MI_SIZE
.f:     mov     rdi, [rsp + E_ptr]
        mov     rsi, [rsp + E_step]
        mov     edx, [rsp + E_qThr]
        mov     ecx, [rsp + E_maxNeg]
        mov     r8d, [rsp + E_maxPos]
        mov     r9d, [rsp + E_width]
        call    df_sample_filter
        mov     rax, [rsp + E_along]
        add     [rsp + E_ptr], rax
        dec     ebx
        jnz     .f
.ret:   add     rsp, E_SIZE
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; tip_deblock(edi = pass, esi = band): 7.16, pass 0 (vertical edges) at the
; plane rows of luma rows [ 64 * band, + 64 ), pass 1 (horizontal edges) at
; the plane columns of luma columns [ 64 * band, + 64 ).
T_plane         = 0
T_qThr          = 4
T_side          = 8
T_sw            = 12
T_sh            = 16
T_x             = 20
T_y             = 24
T_tip           = 28
T_maxPos        = 32
T_maxNeg        = 36
T_ptr           = 40
T_pass          = 48
T_band          = 52
T_end           = 56            ; end plane row (pass 0) / column (pass 1)
T_SIZE          = 64
tip_deblock:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, T_SIZE
        mov     [rsp + T_pass], edi
        mov     [rsp + T_band], esi
        mov     eax, 16                         ; Block_Width[ BLOCK_16X16 ]
        cmp     dword [r15 + SH + SEQ.enable_tip_refinemv], 0
        je      @f
        cmp     dword [r15 + AV2D.TipInterpFilter], EIGHTTAP_SHARP
        jne     @f
        mov     eax, 8                          ; Block_Width[ BLOCK_8X8 ]
@@:     mov     [rsp + T_tip], eax
        xor     ebx, ebx
.pl:    cmp     ebx, [r15 + SH + SEQ.NumPlanes]
        jae     .done
        mov     [rsp + T_plane], ebx
        mov     edi, [r15 + AV2D.base_q_idx]
        cmp     ebx, 1
        jne     @f
        add     edi, [r15 + AV2D.DeltaQUAc]
        add     edi, [r15 + SH + SEQ.BaseUVAcDeltaQ]
@@:     cmp     ebx, 2
        jne     @f
        add     edi, [r15 + AV2D.DeltaQVAc]
        add     edi, [r15 + SH + SEQ.BaseUVAcDeltaQ]
@@:     call    df_lvl_q_side
        mov     [rsp + T_qThr], eax
        mov     [rsp + T_side], edx
        mov     eax, [rsp + T_tip]
        mov     ecx, [r15 + PPB + PP.subx + rbx * 4]
        shr     eax, cl
        mov     [rsp + T_sw], eax
        mov     eax, [rsp + T_tip]
        mov     ecx, [r15 + PPB + PP.suby + rbx * 4]
        shr     eax, cl
        mov     [rsp + T_sh], eax
        ; the band's plane range
        mov     eax, [rsp + T_band]
        shl     eax, AV2_POST_BAND_SHIFT + MI_SIZE_LOG2
        lea     edx, [rax + (AV2_POST_BAND_MI shl MI_SIZE_LOG2)]
        mov     ecx, [r15 + PPB + PP.suby + rbx * 4]
        mov     r8d, [r15 + PPB + PP.ph + rbx * 4]
        cmp     dword [rsp + T_pass], 0
        je      @f
        mov     ecx, [r15 + PPB + PP.subx + rbx * 4]
        mov     r8d, [r15 + PPB + PP.pw + rbx * 4]
@@:     shr     eax, cl
        shr     edx, cl
        cmp     edx, r8d
        cmova   edx, r8d
        mov     [rsp + T_end], edx
        cmp     dword [rsp + T_pass], 0
        jne     .hor
        ; vertical edges
        mov     [rsp + T_y], eax
.vy:    mov     eax, [rsp + T_y]
        cmp     eax, [rsp + T_end]
        jae     .pln
        mov     eax, [rsp + T_sw]
        mov     [rsp + T_x], eax
.vx:    mov     eax, [rsp + T_x]
        cmp     eax, [r15 + PPB + PP.pw + rbx * 4]
        jae     .vyn
        mov     ecx, [r15 + PPB + PP.subx + rbx * 4]
        shl     eax, cl
        shr     eax, MI_SIZE_LOG2
        lea     rsi, [r15 + AV2D.MiColStarts]
        mov     edx, [r15 + AV2D.TileCols]
        call    tip_tile_edge
        mov     ebp, eax                        ; vertTileEdge
        mov     edi, ebx
        mov     esi, [rsp + T_sw]
        mov     edx, ebp
        call    df_max_width
        mov     [rsp + T_maxPos], eax
        mov     [rsp + T_maxNeg], edx
        test    ebp, ebp
        jz      @f
        cmp     dword [r15 + SH + SEQ.disable_loopfilters_across_tiles], 0
        jne     .vxn
@@:     mov     eax, [rsp + T_y]
        imul    eax, [r15 + PPB + PP.stride + rbx * 4]
        mov     rdi, [r15 + PPB + PP.cur + rbx * 8]
        add     rdi, rax
        mov     eax, [rsp + T_x]
        lea     rdi, [rdi + rax * 2]
        mov     [rsp + T_ptr], rdi
        mov     esi, 2
        mov     edx, [r15 + PPB + PP.stride + rbx * 4]
        lea     rdx, [rdx + rdx * 2]
        mov     r12d, [r15 + PPB + PP.stride + rbx * 4]   ; along
        call    tip_edge
.vxn:   mov     eax, [rsp + T_sw]
        add     [rsp + T_x], eax
        jmp     .vx
.vyn:   add     dword [rsp + T_y], 4
        jmp     .vy
        ; horizontal edges
.hor:   mov     [rsp + T_x], eax
.hx:    mov     eax, [rsp + T_x]
        cmp     eax, [rsp + T_end]
        jae     .pln
        mov     eax, [rsp + T_sh]
        mov     [rsp + T_y], eax
.hy:    mov     eax, [rsp + T_y]
        cmp     eax, [r15 + PPB + PP.ph + rbx * 4]
        jae     .hxn
        mov     ecx, [r15 + PPB + PP.suby + rbx * 4]
        shl     eax, cl
        mov     ebp, eax                        ; lumaY
        shr     eax, MI_SIZE_LOG2
        lea     rsi, [r15 + AV2D.MiRowStarts]
        mov     edx, [r15 + AV2D.TileRows]
        call    tip_tile_edge
        test    eax, eax
        jz      @f
        cmp     dword [r15 + SH + SEQ.disable_loopfilters_across_tiles], 0
        jne     .hyn
@@:     xor     edx, edx
        test    ebp, 63
        sete    dl                              ; horz64Edge
        mov     edi, ebx
        mov     esi, [rsp + T_sh]
        call    df_max_width
        mov     [rsp + T_maxPos], eax
        mov     [rsp + T_maxNeg], edx
        mov     eax, [rsp + T_y]
        imul    eax, [r15 + PPB + PP.stride + rbx * 4]
        mov     rdi, [r15 + PPB + PP.cur + rbx * 8]
        add     rdi, rax
        mov     eax, [rsp + T_x]
        lea     rdi, [rdi + rax * 2]
        mov     [rsp + T_ptr], rdi
        mov     esi, [r15 + PPB + PP.stride + rbx * 4]
        mov     edx, 3 * 2
        mov     r12d, 2
        call    tip_edge
.hyn:   mov     eax, [rsp + T_sh]
        add     [rsp + T_y], eax
        jmp     .hy
.hxn:   add     dword [rsp + T_x], 4
        jmp     .hx
.pln:   inc     ebx
        jmp     .pl
.done:  add     rsp, T_SIZE
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; tip_tile_edge(eax = MI position, rsi = MiColStarts / MiRowStarts,
; edx = TileCols / TileRows) -> eax is_vert_tile_edge / is_horz_tile_edge.
tip_tile_edge:
        mov     ecx, eax
        xor     eax, eax
.t:     test    edx, edx
        jz      .r
        cmp     ecx, [rsi]
        je      .y
        add     rsi, 4
        dec     edx
        jmp     .t
.y:     mov     eax, 1
.r:     ret

; tip_edge: one 4-sample edge segment of 7.16 (frame of tip_deblock at
; [rsp + 8]); rdi = sample, rsi = step across, rdx = offset of line 3,
; r12 = step along the edge.
tip_edge:
        push    r13
        mov     r13, rsi
        mov     ecx, [rsp + 16 + T_qThr]
        mov     r8d, [rsp + 16 + T_side]
        mov     r9d, [rsp + 16 + T_maxNeg]
        mov     r10d, [rsp + 16 + T_maxPos]
        call    df_filter_choice
        test    eax, eax
        jz      .r
        mov     r14d, eax
        push    rbx
        mov     ebx, MI_SIZE
.f:     mov     rdi, [rsp + 24 + T_ptr]
        mov     rsi, r13
        mov     edx, [rsp + 24 + T_qThr]
        mov     ecx, [rsp + 24 + T_maxNeg]
        cmp     ecx, r14d
        jbe     @f
        mov     ecx, r14d
@@:     mov     r8d, [rsp + 24 + T_maxPos]
        cmp     r8d, r14d
        jbe     @f
        mov     r8d, r14d
@@:     xor     r9d, r9d
        call    df_sample_filter
        add     [rsp + 24 + T_ptr], r12
        dec     ebx
        jnz     .f
        pop     rbx
.r:     pop     r13
        ret

; ===========================================================================
; 7.18 CDEF and 7.19 CCSO
; ===========================================================================

; av2_post_cdef() -> eax: 7.18 and 7.19 over the frame after av2_post_setup:
; every CDEF band, then every band's store (the CDEF and CDEF_STORE stages
; on the caller).
av2_post_cdef:
        push    rbx
        push    rbp
        push    r12
        mov     eax, [r15 + AV2D.cdef_frame_enable]
        or      eax, [r15 + PPB + PP.ccso_any]
        jz      .ok                             ; CdefFrame = CurrFrame
        mov     ebp, [r15 + AV2D.MiRows]
        add     ebp, AV2_POST_BAND_MI - 1
        shr     ebp, AV2_POST_BAND_SHIFT        ; bands
        xor     ebx, ebx
.band:  cmp     ebx, ebp
        jae     .store
        mov     edi, ebx
        call    cdef_band
        test    eax, eax
        jnz     .ret
        inc     ebx
        jmp     .band
.store: xor     ebx, ebx
.st:    cmp     ebx, ebp
        jae     .ok
        mov     edi, ebx
        call    store_band
        inc     ebx
        jmp     .st
.ok:    xor     eax, eax
.ret:   pop     r12
        pop     rbp
        pop     rbx
        ret

; cdef_band(edi = band) -> eax: the CDEF stage job: 7.18 of the band's 8x8
; blocks (when cdef_frame_enable), then 7.19 of its samples (when some
; ccso_planes is set), into PP.out with the blocks written marked dirty.
cdef_band:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r14d, edi
        call    dmap_clear
        mov     edi, r14d
        call    band_rows
        mov     ebx, eax                        ; r
        mov     r13d, edx                       ; end MI row
        cmp     dword [r15 + AV2D.cdef_frame_enable], 0
        je      .ccso
.r:     cmp     ebx, r13d
        jae     .ccso
        xor     r12d, r12d                      ; c
.c:     cmp     r12d, [r15 + AV2D.MiCols]
        jae     .rn
        mov     edi, ebx
        mov     esi, r12d
        call    cdef_band_block
        test    eax, eax
        jnz     .ret
        add     r12d, 2                         ; Num_4x4_Blocks_Wide[ BLOCK_8X8 ]
        jmp     .c
.rn:    add     ebx, 2
        jmp     .r
.ccso:  cmp     dword [r15 + PPB + PP.ccso_any], 0
        je      .ok
        mov     edi, r14d
        call    band_rows
        mov     edi, eax
        mov     esi, edx
        call    ccso_rows
.ok:    xor     eax, eax
.ret:   pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; cdef_band_block(edi = r, esi = c) -> eax: 7.18.1 for the 8x8 block into
; PP.out, marking the MI blocks of the filtered planes dirty.
cdef_band_block:
        push    rbx
        push    rbp
        sub     rsp, 8
        mov     ebx, edi
        mov     ebp, esi
        lea     rdx, [r15 + PPB + PP.out]
        call    cdef_filter_block
        test    eax, eax
        jnz     .ret
        test    edx, edx
        jz      .ret
        mov     edi, ebx
        call    dmap_row
        mov     ecx, [r15 + AV2D.mi_stride]
        add     rdi, rbp
        or      [rdi], dl
        or      [rdi + 1], dl
        or      [rdi + rcx], dl
        or      [rdi + rcx + 1], dl
.ret:   add     rsp, 8
        pop     rbp
        pop     rbx
        ret

; cdef_copy(edi = plane, esi = x0, edx = y0, ecx = width, r8d = rows,
; r11 = CdefFrame plane base): the block of CdefFrame at (x0, y0) =
; CurrFrame (7.18.1 copy); leaf.
cdef_copy:
        mov     r9d, [r15 + PPB + PP.stride + rdi * 4]
        imul    edx, r9d
        lea     rax, [rdx + rsi * 2]
        mov     r10, [r15 + PPB + PP.cur + rdi * 8]
        add     r10, rax
        add     r11, rax
        mov     edx, ecx
.row:   mov     rdi, r11
        mov     rsi, r10
        mov     ecx, edx
        rep     movsw
        add     r10, r9
        add     r11, r9
        dec     r8d
        jnz     .row
        ret

; av2_post_cdef_block(edi = r, esi = c, rdx = u64 [ 3 ] CdefFrame plane
; bases at the PP strides) -> eax: 7.18.1 for the 8x8 block at (r, c),
; reading CurrFrame from the PP plane bases (av2_post_setup) and writing
; only the block of each plane into the given bases: the copy, then the
; filter when cdef_idx, skip and lossless select it.
av2_post_cdef_block:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     ebx, edi
        mov     ebp, esi
        mov     r13, rdx
        xor     r12d, r12d
.cp:    cmp     r12d, [r15 + SH + SEQ.NumPlanes]
        jae     .f
        mov     edi, r12d
        mov     ecx, [r15 + PPB + PP.subx + r12 * 4]
        lea     esi, [rbp * MI_SIZE]
        shr     esi, cl
        mov     eax, 2 * MI_SIZE
        shr     eax, cl
        mov     ecx, [r15 + PPB + PP.suby + r12 * 4]
        lea     edx, [rbx * MI_SIZE]
        shr     edx, cl
        mov     r8d, 2 * MI_SIZE
        shr     r8d, cl
        mov     ecx, eax
        mov     r11, [r13 + r12 * 8]
        call    cdef_copy
        inc     r12d
        jmp     .cp
.f:     mov     edi, ebx
        mov     esi, ebp
        mov     rdx, r13
        call    cdef_filter_block
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; cdef_filter_block(edi = r, esi = c, rdx = u64 [ 3 ] CdefFrame plane
; bases) -> eax 0 / AV2_EINVAL, edx = mask of the planes filtered (bit
; plane; 0 when 7.18.1 copies the block): the filtering part of 7.18.1.
cdef_filter_block:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    rdx
        mov     ebx, edi
        mov     ebp, esi
        mov     eax, ebx
        shr     eax, 4                          ; 64x64 units
        imul    eax, [r15 + AV2D.cdef_stride]
        mov     edx, ebp
        shr     edx, 4
        add     eax, edx
        mov     rdx, [r15 + AV2D.cdef_idx]
        movsx   r12d, byte [rdx + rax]
        xor     eax, eax
        xor     edx, edx
        cmp     r12d, -1
        je      .ret
        ; skip / skipChroma
        AV2_MI_ADDR rax, eax, ebx, ebp
        mov     r9d, [r15 + AV2D.mi_stride]
        imul    r9, r9, MI_SIZE_BYTES
        xor     r8d, r8d
        cmp     dword [r15 + AV2D.cdef_on_skip_txfm_frame_enable], 0
        jne     .ll
        mov     r8b, [rax + MI.Skips]
        and     r8b, [rax + MI_SIZE_BYTES + MI.Skips]
        and     r8b, [rax + r9 + MI.Skips]
        and     r8b, [rax + r9 + MI_SIZE_BYTES + MI.Skips]
.ll:    xor     r13d, r13d
        irp     off, 0, MI_SIZE_BYTES, r9, r9 + MI_SIZE_BYTES {
        movzx   ecx, byte [rax + off + MI.SegmentIds]
        or      r8b, [r15 + AV2D.LosslessArray + rcx]
        movzx   ecx, byte [rax + off + MI.ChromaSegmentIds]
        or      r13b, [r15 + AV2D.LosslessArray + rcx]
        }
        cmp     dword [r15 + SH + SEQ.NumPlanes], 1
        ja      @f
        mov     r13d, 1                         ; no chroma filtering
@@:     xor     eax, eax
        xor     edx, edx
        test    r8b, r8b
        jnz     .ret
        ; 7.18.2 direction (av1_cdef_direction)
        lea     rdi, [r15 + PPB + PP.cdd]
        mov     rax, [r15 + PPB + PP.cur]
        mov     [rdi + CDD_SRC], rax
        mov     eax, [r15 + PPB + PP.stride]
        shr     eax, 1
        mov     [rdi + CDD_STRIDE], eax
        lea     eax, [rbp * MI_SIZE]
        mov     [rdi + CDD_X0], eax
        lea     eax, [rbx * MI_SIZE]
        mov     [rdi + CDD_Y0], eax
        mov     eax, [r15 + PPB + PP.bd]
        mov     [rdi + CDD_BITDEPTH], eax
        lea     rax, [r15 + PPB + PP.cdef_dir]
        mov     [rdi + CDD_DIR], rax
        lea     rax, [r15 + PPB + PP.cdef_var]
        mov     [rdi + CDD_VAR], rax
        call    av1_cdef_direction
        test    eax, eax
        jnz     .einval
        ; strengths
        lea     r14, [r15 + PPB + PP.cdf]
        mov     ecx, [r15 + PPB + PP.bd]
        sub     ecx, 8                          ; coeffShift
        movzx   r8d, byte [r15 + AV2D.cdef_y_pri_strength + r12]
        shl     r8d, cl                         ; priStr
        movzx   eax, byte [r15 + AV2D.cdef_y_sec_strength + r12]
        shl     eax, cl
        mov     [r14 + CDF_SEC_Y], eax
        xor     eax, eax                        ; dir = priStr ? yDir : 0
        test    r8d, r8d
        jz      @f
        mov     eax, [r15 + PPB + PP.cdef_dir]
@@:     mov     [r14 + CDF_DIR], eax
        mov     eax, [r15 + PPB + PP.cdef_dir]
        mov     [r14 + CDF_YDIR], eax
        mov     r9d, [r15 + PPB + PP.cdef_var]
        xor     edx, edx                        ; varStr
        mov     eax, r9d
        shr     eax, 6
        jz      @f
        bsr     edx, eax
        cmp     edx, 12
        jbe     @f
        mov     edx, 12
@@:     xor     eax, eax
        test    r9d, r9d
        jz      @f
        add     edx, 4
        imul    edx, r8d
        lea     eax, [rdx + 8]
        shr     eax, 4
@@:     mov     [r14 + CDF_PRI_Y], eax
        movzx   eax, byte [r15 + AV2D.cdef_uv_pri_strength + r12]
        shl     eax, cl
        mov     [r14 + CDF_PRI_UV], eax
        movzx   eax, byte [r15 + AV2D.cdef_uv_sec_strength + r12]
        shl     eax, cl
        mov     [r14 + CDF_SEC_UV], eax
        mov     eax, [r15 + AV2D.CdefDamping]
        add     eax, ecx
        mov     [r14 + CDF_DAMP_Y], eax
        dec     eax
        mov     [r14 + CDF_DAMP_UV], eax
        ; planes
        mov     rdx, [rsp]
        xor     ecx, ecx
.pl:    mov     rax, [r15 + PPB + PP.cur + rcx * 8]
        mov     [r14 + CDF_SRC_Y + rcx * 8], rax
        mov     rax, [rdx + rcx * 8]
        mov     [r14 + CDF_DST_Y + rcx * 8], rax
        mov     eax, [r15 + PPB + PP.stride + rcx * 4]
        shr     eax, 1
        mov     [r14 + CDF_STRIDE_Y + rcx * 4], eax
        inc     ecx
        cmp     ecx, 3
        jb      .pl
        mov     eax, [r15 + PPB + PP.bd]
        mov     [r14 + CDF_BITDEPTH], eax
        mov     eax, [r15 + SH + SEQ.SubsamplingX]
        mov     [r14 + CDF_SUBX], eax
        mov     eax, [r15 + SH + SEQ.SubsamplingY]
        mov     [r14 + CDF_SUBY], eax
        mov     eax, 3
        test    r13d, r13d
        jz      @f
        mov     eax, 1
@@:     mov     [r14 + CDF_NUMPLANES], eax
        mov     [r14 + CDF_R], ebx
        mov     [r14 + CDF_C], ebp
        mov     dword [r14 + CDF_SKIP], 0
        ; is_inside_filter_region bounds
        xor     eax, eax
        xor     ecx, ecx
        mov     edx, [r15 + AV2D.MiCols]
        mov     r8d, [r15 + AV2D.MiRows]
        cmp     dword [r15 + SH + SEQ.disable_loopfilters_across_tiles], 0
        je      @f
        AV2_MI_ADDR r9, r9d, ebx, ebp
        movzx   eax, word [r9 + MI.MiColStartGrid]
        movzx   ecx, word [r9 + MI.MiRowStartGrid]
        movzx   edx, word [r9 + MI.MiColEndGrid]
        movzx   r8d, word [r9 + MI.MiRowEndGrid]
@@:     mov     [r14 + CDF_MI_COL_START], eax
        mov     [r14 + CDF_MI_ROW_START], ecx
        mov     [r14 + CDF_MI_COL_END], edx
        mov     [r14 + CDF_MI_ROW_END], r8d
        mov     rdi, r14
        call    av1_cdef_filter
        test    eax, eax
        jnz     .einval
        mov     edx, 7
        test    r13d, r13d
        jz      .ret
        mov     edx, 1
        jmp     .ret
.einval:
        mov     eax, AV2_EINVAL
        xor     edx, edx
.ret:   pop     rcx
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

C_plane = 0
C_subx  = 4
C_suby  = 8
C_shX   = 12
C_shY   = 16
C_shift = 20
C_q     = 24
C_edge  = 28
C_bo    = 32
C_dx    = 36
C_dy    = 40
C_sbl   = 44            ; MI log2 of the superblock
C_r     = 48            ; MI row
C_mc    = 52            ; MI column
C_end   = 56            ; end MI row
C_bit   = 60            ; dirty bit of the MI block (1 << plane or 0)
C_blk   = 64            ; CcsoBlks[ plane ]
C_dm    = 72            ; dirty map row of C_r
C_px    = 88            ; plane x / y of the MI block
C_py    = 92
C_r0    = 96            ; first MI row
C_idx   = 100           ; band * 9 + cls0 * 3 + cls1
C_x3    = 104
C_y3    = 108
C_SIZE  = 112

; ccso_luma(edi = x, esi = y, r8d..r11d = LumaStartX, LumaEndX, LumaStartY,
; LumaEndY) -> eax get_ccso_luma( x, y ): CurrFrame luma (the frame holds
; it until the CDEF stores); clobbers rcx, rdx.
ccso_luma:
        cmp     edi, r8d
        jge     @f
        mov     edi, r8d
@@:     cmp     edi, r9d
        jle     @f
        mov     edi, r9d
@@:     cmp     esi, r10d
        jge     @f
        mov     esi, r10d
@@:     cmp     esi, r11d
        jle     @f
        mov     esi, r11d
@@:     mov     eax, esi
        imul    eax, [r15 + PPB + PP.stride]
        mov     rdx, [r15 + PPB + PP.cur]
        add     rdx, rax
        movzx   eax, word [rdx + rdi * 2]
        ret

; ccso_score(eax = diff), called from ccso_rows with two pushes outstanding
; -> eax class (7.19.1 ccso_score); clobbers ecx.
ccso_score:
        mov     ecx, [rsp + 24 + C_q]
        cmp     eax, ecx
        jle     .lo
        cmp     dword [rsp + 24 + C_edge], 0
        jne     .one
        mov     eax, 2
        ret
.lo:    neg     ecx
        cmp     eax, ecx
        jge     .one
        xor     eax, eax
        ret
.one:   mov     eax, 1
        ret

; ccso_rows(edi = first MI row, esi = end MI row): 7.19 for the samples of
; those MI rows.  A sample's CdefFrame value is in PP.out when its MI block
; is dirty for the plane, else in the frame; the result goes to PP.out and
; the block becomes dirty (the frame keeps CurrFrame, which CCSO reads for
; luma).  Every condition of 7.19 is constant over an MI block: useCcso
; over CCSO blocks (>= 64 luma), the BRU mode over superblocks
; (CcsoLumaSizeLog2 >= the superblock size by its derivation in
; av2_headers.asm, so 7.19's superblock walk inside a CCSO block visits
; each sample once and reads the mode of the sample's superblock),
; lossless and the tile over MI blocks.
ccso_rows:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, C_SIZE
        mov     [rsp + C_r0], edi
        mov     [rsp + C_end], esi
        mov     dword [rsp + C_plane], 0
.pl:    mov     ebx, [rsp + C_plane]
        cmp     ebx, [r15 + SH + SEQ.NumPlanes]
        jae     .done
        imul    eax, ebx, CCSOP_SIZE
        lea     r14, [r15 + AV2D.ccso + rax]
        cmp     byte [r14 + CCSOP.ccso_planes], 0
        je      .pln
        mov     eax, [r15 + PPB + PP.subx + rbx * 4]
        mov     [rsp + C_subx], eax
        mov     edx, [r15 + AV2D.CcsoLumaSizeLog2]
        sub     edx, eax
        mov     [rsp + C_shX], edx
        mov     eax, [r15 + PPB + PP.suby + rbx * 4]
        mov     [rsp + C_suby], eax
        mov     edx, [r15 + AV2D.CcsoLumaSizeLog2]
        sub     edx, eax
        mov     [rsp + C_shY], edx
        mov     eax, [r15 + PPB + PP.bd]
        movzx   edx, byte [r14 + CCSOP.ccso_max_band_log2]
        sub     eax, edx
        mov     [rsp + C_shift], eax
        movzx   eax, byte [r14 + CCSOP.ccso_scale_idx]
        movzx   edx, byte [r14 + CCSOP.ccso_quant_idx]
        lea     eax, [rdx + rax * 4]
        movzx   eax, word [av2_ccso_quant_sz + rax * 2]
        mov     [rsp + C_q], eax
        movzx   eax, byte [r14 + CCSOP.ccso_edge_clf]
        mov     [rsp + C_edge], eax
        movzx   eax, byte [r14 + CCSOP.ccso_bo_only]
        mov     [rsp + C_bo], eax
        movzx   eax, byte [r14 + CCSOP.ccso_ext_filter]
        movsx   edx, byte [ccso_pos + rax * 2]
        mov     [rsp + C_dy], edx
        movsx   edx, byte [ccso_pos + rax * 2 + 1]
        mov     [rsp + C_dx], edx
        mov     eax, [r15 + AV2D.SbSize]
        movzx   eax, byte [av2_mi_width_log2 + rax]
        mov     [rsp + C_sbl], eax
        ; CcsoBlks[ plane ] (av2_dec.inc FR.ccso_blks layout)
        mov     eax, [r15 + AV2D.mi_stride]
        shr     eax, 4
        inc     eax
        mov     edx, [r15 + AV2D.mi_rows_alloc]
        shr     edx, 4
        inc     edx
        imul    eax, edx
        imul    eax, ebx
        add     rax, [r15 + AV2D.CcsoBlks]
        mov     [rsp + C_blk], rax
        mov     eax, [rsp + C_r0]
        mov     [rsp + C_r], eax
.h:     mov     r12d, [rsp + C_r]               ; MI row
        cmp     r12d, [rsp + C_end]
        jae     .pln
        mov     edi, r12d
        call    dmap_row
        mov     [rsp + C_dm], rdi
        mov     dword [rsp + C_mc], 0
.mc:    mov     r13d, [rsp + C_mc]
        cmp     r13d, [r15 + AV2D.MiCols]
        jae     .hn
        AV2_MI_ADDR rbp, ebp, r12d, r13d
        movzx   eax, byte [rbp + MI.SegmentIds]
        test    ebx, ebx
        jz      @f
        movzx   eax, byte [rbp + MI.ChromaSegmentIds]
@@:     cmp     byte [r15 + AV2D.LosslessArray + rax], 0
        jne     .mcn
        ; plane position of the block, useCcso
        mov     ecx, [rsp + C_suby]
        lea     eax, [r12 * MI_SIZE]
        shr     eax, cl
        mov     [rsp + C_py], eax
        mov     ecx, [rsp + C_shY]
        shr     eax, cl
        mov     edx, [r15 + AV2D.mi_stride]
        shr     edx, 4
        inc     edx
        imul    eax, edx
        mov     ecx, [rsp + C_subx]
        lea     edx, [r13 * MI_SIZE]
        shr     edx, cl
        mov     [rsp + C_px], edx
        mov     ecx, [rsp + C_shX]
        shr     edx, cl
        add     eax, edx
        mov     rdx, [rsp + C_blk]
        cmp     byte [rdx + rax], 0
        je      .mcn
        ; BruModes of the superblock
        mov     ecx, [rsp + C_sbl]
        mov     eax, r12d
        shr     eax, cl
        shl     eax, cl
        mov     edx, r13d
        shr     edx, cl
        shl     edx, cl
        AV2_MI_ADDR rax, eax, eax, edx
        cmp     byte [rax + MI.BruModes], BRU_ACTIVE
        jne     .mcn
        mov     rax, [rsp + C_dm]
        movzx   eax, byte [rax + r13]
        mov     ecx, ebx
        shr     eax, cl
        and     eax, 1
        shl     eax, cl
        mov     [rsp + C_bit], eax
        ; samples of the block
        mov     eax, [rsp + C_py]
        mov     [rsp + C_y3], eax
.y3:    mov     ecx, [rsp + C_suby]
        mov     eax, MI_SIZE
        shr     eax, cl
        add     eax, [rsp + C_py]
        cmp     [rsp + C_y3], eax
        jae     .mark
        mov     eax, [rsp + C_px]
        mov     [rsp + C_x3], eax
.x3:    mov     ecx, [rsp + C_subx]
        mov     eax, MI_SIZE
        shr     eax, cl
        add     eax, [rsp + C_px]
        cmp     [rsp + C_x3], eax
        jae     .y3n
        ; yLuma / xLuma, tile extent
        mov     ecx, [rsp + C_suby]
        mov     esi, [rsp + C_y3]
        shl     esi, cl
        mov     ecx, [rsp + C_subx]
        mov     edi, [rsp + C_x3]
        shl     edi, cl
        xor     r8d, r8d
        xor     r10d, r10d
        mov     r9d, [r15 + AV2D.MiCols]
        mov     r11d, [r15 + AV2D.MiRows]
        cmp     dword [r15 + SH + SEQ.disable_loopfilters_across_tiles], 0
        je      @f
        movzx   r8d, word [rbp + MI.MiColStartGrid]
        movzx   r9d, word [rbp + MI.MiColEndGrid]
        movzx   r10d, word [rbp + MI.MiRowStartGrid]
        movzx   r11d, word [rbp + MI.MiRowEndGrid]
@@:     shl     r8d, MI_SIZE_LOG2               ; LumaStartX
        shl     r9d, MI_SIZE_LOG2
        dec     r9d                             ; LumaEndX
        shl     r10d, MI_SIZE_LOG2
        shl     r11d, MI_SIZE_LOG2
        dec     r11d
        push    rdi
        push    rsi
        call    ccso_luma                       ; c
        pop     rsi
        pop     rdi
        mov     r14d, eax
        mov     ecx, [rsp + C_shift]
        shr     eax, cl
        imul    eax, eax, 9                     ; band * 3 * 3
        mov     [rsp + C_idx], eax
        cmp     dword [rsp + C_bo], 0
        jne     .apply
        push    rdi
        push    rsi
        add     edi, [rsp + 16 + C_dx]
        add     esi, [rsp + 16 + C_dy]
        call    ccso_luma
        sub     eax, r14d
        call    ccso_score
        lea     eax, [rax + rax * 2]
        add     [rsp + 16 + C_idx], eax         ; cls0 * 3
        mov     edi, [rsp + 8]
        mov     esi, [rsp]
        sub     edi, [rsp + 16 + C_dx]
        sub     esi, [rsp + 16 + C_dy]
        call    ccso_luma
        sub     eax, r14d
        call    ccso_score
        add     [rsp + 16 + C_idx], eax         ; cls1
        pop     rsi
        pop     rdi
.apply: imul    eax, [rsp + C_plane], CCSOP_SIZE
        lea     r14, [r15 + AV2D.ccso + rax]
        mov     eax, [rsp + C_idx]
        movsx   r8d, word [r14 + CCSOP.CcsoFilterOffset + rax * 2]
        ; source: PP.out when dirty, else the frame; the result to PP.out
        mov     eax, [rsp + C_y3]
        imul    eax, [r15 + PPB + PP.stride + rbx * 4]
        mov     r9d, [rsp + C_x3]
        lea     rax, [rax + r9 * 2]
        mov     rdi, [r15 + PPB + PP.out + rbx * 8]
        add     rdi, rax
        mov     rsi, rdi
        cmp     dword [rsp + C_bit], 0
        jne     .val
        mov     rsi, [r15 + PPB + PP.cur + rbx * 8]
        add     rsi, rax
.val:   movzx   eax, word [rsi]
        add     eax, r8d
        jns     @f
        xor     eax, eax
@@:     cmp     eax, [r15 + PPB + PP.pixmax]
        jle     @f
        mov     eax, [r15 + PPB + PP.pixmax]
@@:     mov     [rdi], ax
        inc     dword [rsp + C_x3]
        jmp     .x3
.y3n:   inc     dword [rsp + C_y3]
        jmp     .y3
.mark:  ; the block's samples are in PP.out now
        mov     rax, [rsp + C_dm]
        mov     ecx, ebx
        mov     dl, 1
        shl     dl, cl
        or      [rax + r13], dl
.mcn:   inc     dword [rsp + C_mc]
        jmp     .mc
.hn:    inc     dword [rsp + C_r]
        jmp     .h
.pln:   inc     dword [rsp + C_plane]
        jmp     .pl
.done:  add     rsp, C_SIZE
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ===========================================================================
; 7.20 loop restoration
; ===========================================================================

; lr_band(edi = band): the LR stage job (after lr_frame_constants): 7.20 of
; the band's blocks of every restored plane into PP.out, marking them
; dirty.  The frame holds CdefFrame until the LR stores; samples outside a
; block's stripe are CurrFrame rows saved by lpf_save.
lr_band:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r14d, edi
        call    dmap_clear
        xor     ebx, ebx                        ; plane
.pl:    cmp     ebx, [r15 + SH + SEQ.NumPlanes]
        jae     .done
        xor     eax, eax
        cmp     dword [r15 + AV2D.FrameRestorationType + rbx * 4], RESTORE_NONE
        setne   al
        test    ebx, ebx
        jnz     @f
        or      eax, [r15 + AV2D.gdf_frame_enable]
@@:     test    eax, eax
        jz      .pln
        mov     edi, r14d
        call    band_rows
        mov     r12d, eax                       ; MI row
        mov     r13d, edx
.r:     cmp     r12d, r13d
        jae     .pln
        xor     ebp, ebp                        ; col
.c:     cmp     ebp, [r15 + AV2D.MiCols]
        jae     .rn
        mov     edi, ebx
        mov     esi, r12d
        mov     edx, ebp
        call    lr_block
        inc     ebp
        jmp     .c
.rn:    inc     r12d
        jmp     .r
.pln:   inc     ebx
        jmp     .pl
.done:  pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; lr_extent(r14 = MI * of the block, r12d = MI row): the tile (PP.MiRowStart
; ...), filtering extent (PP.LumaStartX ...) and stripe
; (PP.LumaStripeStartY / EndY) of 7.20.1; leaf, clobbers rax, rcx, rdx.
lr_extent:
        movzx   eax, word [r14 + MI.MiColStartGrid]
        mov     [r15 + PPB + PP.MiColStart], eax
        movzx   eax, word [r14 + MI.MiColEndGrid]
        mov     [r15 + PPB + PP.MiColEnd], eax
        movzx   eax, word [r14 + MI.MiRowStartGrid]
        mov     [r15 + PPB + PP.MiRowStart], eax
        movzx   eax, word [r14 + MI.MiRowEndGrid]
        mov     [r15 + PPB + PP.MiRowEnd], eax
        ; unclippedStripeStartY
        mov     eax, r12d
        sub     eax, [r15 + PPB + PP.MiRowStart]
        lea     eax, [rax * MI_SIZE + 8]
        shr     eax, 6                          ; stripeNum
        shl     eax, 6
        mov     edx, [r15 + PPB + PP.MiRowStart]
        lea     eax, [rax + rdx * MI_SIZE - 8]
        ; filtering extent
        xor     ecx, ecx
        mov     [r15 + PPB + PP.LumaStartX], ecx
        mov     [r15 + PPB + PP.LumaStartY], ecx
        mov     ecx, [r15 + AV2D.MiCols]
        shl     ecx, MI_SIZE_LOG2
        dec     ecx
        mov     [r15 + PPB + PP.LumaEndX], ecx
        mov     ecx, [r15 + AV2D.MiRows]
        shl     ecx, MI_SIZE_LOG2
        dec     ecx
        mov     [r15 + PPB + PP.LumaEndY], ecx
        cmp     dword [r15 + SH + SEQ.disable_loopfilters_across_tiles], 0
        je      @f
        mov     ecx, [r15 + PPB + PP.MiColStart]
        shl     ecx, MI_SIZE_LOG2
        mov     [r15 + PPB + PP.LumaStartX], ecx
        mov     ecx, [r15 + PPB + PP.MiColEnd]
        shl     ecx, MI_SIZE_LOG2
        dec     ecx
        mov     [r15 + PPB + PP.LumaEndX], ecx
        mov     ecx, [r15 + PPB + PP.MiRowStart]
        shl     ecx, MI_SIZE_LOG2
        mov     [r15 + PPB + PP.LumaStartY], ecx
        mov     ecx, [r15 + PPB + PP.MiRowEnd]
        shl     ecx, MI_SIZE_LOG2
        dec     ecx
        mov     [r15 + PPB + PP.LumaEndY], ecx
@@:     mov     ecx, [r15 + PPB + PP.LumaStartY]
        cmp     ecx, eax
        jge     @f
        mov     ecx, eax
@@:     mov     [r15 + PPB + PP.LumaStripeStartY], ecx
        add     eax, 64 - 1
        mov     ecx, [r15 + PPB + PP.LumaEndY]
        cmp     ecx, eax
        jle     @f
        mov     ecx, eax
@@:     mov     [r15 + PPB + PP.LumaStripeEndY], ecx
        ret

; lpf_save() -> eax: before CDEF, keeps the CurrFrame rows that
; get_source_sample (7.20.2) reads outside a stripe - rows StripeStartY - 2,
; - 1 and StripeEndY + 1, + 2 inside the filtering extent, per plane, for
; the stripe of every MI row - in line row slot = bmap[ plane ][ row ]
; (0xFFFF: not kept).  AV2_ENOMEM if a plane needs more than PP.lpf_cap
; rows (av2_post_work_bytes bounds them by plane_h / 4 + PL_LPF_EXTRA;
; tiles are at least 64 luma rows high, so this is not reached).
L_n             = 0             ; [ 3 ] slots used
L_SIZE          = 16
lpf_save:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, L_SIZE
        xor     eax, eax
        mov     [rsp + L_n], rax
        mov     [rsp + L_n + 8], rax
        mov     rdi, [r15 + PPB + PP.bmap]
        mov     ecx, [r15 + PPB + PP.bmap_pl]
        lea     ecx, [rcx + rcx * 2]
        mov     al, 0xFF
        rep     stosb
        xor     r12d, r12d                      ; MI row
.row:   cmp     r12d, [r15 + AV2D.MiRows]
        jae     .ok
        xor     eax, eax
        AV2_MI_ADDR r14, r14d, r12d, eax
        call    lr_extent
        xor     ebx, ebx                        ; plane
.pl:    cmp     ebx, [r15 + SH + SEQ.NumPlanes]
        jae     .rown
        mov     ecx, [r15 + PPB + PP.suby + rbx * 4]
        mov     ebp, [r15 + PPB + PP.LumaStripeStartY]
        shr     ebp, cl                         ; s0
        mov     eax, [r15 + PPB + PP.LumaStartY]
        shr     eax, cl                         ; first row of the extent
        lea     edi, [rbp - 2]
        cmp     edi, eax
        jge     @f
        mov     edi, eax
@@:     cmp     edi, ebp
        jge     .below
        call    lpf_keep
        test    eax, eax
        jnz     .ret
        inc     edi
        jmp     @b
.below: mov     ecx, [r15 + PPB + PP.suby + rbx * 4]
        mov     edi, [r15 + PPB + PP.LumaStripeEndY]
        shr     edi, cl
        lea     ebp, [rdi + 2]                  ; s1 + 2
        mov     eax, [r15 + PPB + PP.LumaEndY]
        shr     eax, cl
        cmp     ebp, eax
        jle     @f
        mov     ebp, eax
@@:     inc     edi
.bl:    cmp     edi, ebp
        jg      .pln
        call    lpf_keep
        test    eax, eax
        jnz     .ret
        inc     edi
        jmp     .bl
.pln:   inc     ebx
        jmp     .pl
.rown:  inc     r12d
        jmp     .row
.ok:    xor     eax, eax
.ret:   add     rsp, L_SIZE
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; lpf_keep(ebx = plane, edi = plane row; lpf_save's frame at rsp + 8) ->
; eax: keeps the CurrFrame row unless already kept; preserves rdi.
lpf_keep:
        push    rdi
        mov     rax, [r15 + PPB + PP.bmap]
        mov     ecx, [r15 + PPB + PP.bmap_pl]
        imul    ecx, ebx
        add     rax, rcx
        lea     r13, [rax + rdi * 2]
        xor     eax, eax
        cmp     word [r13], 0xFFFF
        jne     .ret
        mov     eax, [rsp + 16 + L_n + rbx * 4]
        cmp     eax, [r15 + PPB + PP.lpf_cap]
        jae     .nomem
        mov     [r13], ax
        inc     dword [rsp + 16 + L_n + rbx * 4]
        mov     edx, ebx
        call    line_row
        mov     rdi, [rsp]
        mov     ecx, [r15 + PPB + PP.stride + rbx * 4]
        imul    edi, ecx
        mov     rsi, [r15 + PPB + PP.cur + rbx * 8]
        add     rsi, rdi
        mov     rdi, rax
        mov     ecx, [r15 + PPB + PP.pw + rbx * 4]
        rep     movsw
        xor     eax, eax
        jmp     .ret
.nomem: mov     eax, AV2_ENOMEM
.ret:   pop     rdi
        ret

; Round2Signed( rax, cl ) -> rax (64-bit, cl >= 1); clobbers rdx.
macro ROUND2S {
        local   .neg, .end
        mov     edx, 1
        shl     rdx, cl
        shr     rdx, 1
        test    rax, rax
        js      .neg
        add     rax, rdx
        sar     rax, cl
        jmp     .end
.neg:   neg     rax
        add     rax, rdx
        sar     rax, cl
        neg     rax
.end:
}

; lr_frame_constants: get_filter_set_index( base_q_idx ), the
; get_qval_given_tskip table (7.20.4) and the GDF tables selection (7.20.1).
lr_frame_constants:
        push    rbx
        push    rbp
        push    r12
        mov     eax, [r15 + AV2D.base_q_idx]
        xor     ecx, ecx
        cmp     eax, 130
        jl      @f
        inc     ecx
        cmp     eax, 190
        jl      @f
        inc     ecx
        cmp     eax, 220
        jl      @f
        inc     ecx
@@:     mov     [r15 + PPB + PP.pc_index], ecx
        ; qstep = Round2( get_q( qindex, 0 ), BitDepth - 8 )
        mov     edi, [r15 + AV2D.base_q_idx]
        xor     esi, esi
        mov     edx, [r15 + PPB + PP.bd]
        call    av2_get_q
        mov     ecx, [r15 + PPB + PP.bd]
        sub     ecx, 8
        jz      @f
        mov     edx, 1
        shl     edx, cl
        shr     edx, 1
        add     eax, edx
        shr     eax, cl
@@:     mov     ebp, eax                        ; qstep
        xor     ebx, ebx                        ; s
.s:     imul    r12d, ebx, 7                    ; tskip = s * Pc_Wiener_Normalizer[ 4 ]
        xor     r8d, r8d                        ; i
.i:     lea     r10d, [r8 + r8 * 2]             ; Mode_Weights row
        mov     eax, r12d
        imul    eax, ebp
        add     eax, 128
        shr     eax, 8                          ; prod = Round2( tskip * qstep, 8 )
        movsxd  r9, dword [mode_weights + r10 * 4 + 8]
        imul    r9, rax
        movsxd  rax, dword [mode_weights + r10 * 4 + 4]
        imul    rax, rbp
        add     r9, rax
        mov     eax, r12d
        shl     eax, QUANT_TABLE_BITS + 10 - 8  ; tskip << diffShift
        movsxd  rdx, dword [mode_weights + r10 * 4]
        imul    rax, rdx
        add     rax, r9
        mov     cl, QUANT_TABLE_BITS + 10
        ROUND2S
        movsxd  rdx, dword [mode_offsets + r8 * 4]
        add     rax, rdx
        imul    rax, rax, 255
        imul    ecx, ebx, PC_WIENER_NUM_FEATURES
        add     ecx, r8d
        mov     [r15 + PPB + PP.qval + rcx * 8], rax
        inc     r8d
        cmp     r8d, PC_WIENER_NUM_FEATURES
        jb      .i
        inc     ebx
        cmp     ebx, 37
        jb      .s
        ; GDF qpIdx / refDstIdx / scale
        mov     eax, [r15 + AV2D.base_q_idx]
        mov     edx, 110
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        je      @f
        mov     edx, 85
@@:     sub     eax, edx
        mov     ecx, [r15 + PPB + PP.bd]
        lea     ecx, [rcx * 8 - 64]
        lea     ecx, [rcx + rcx * 2]
        sub     eax, ecx                        ; qpDiff
        sub     eax, 37
        cdq
        mov     ecx, 25
        idiv    ecx
        test    eax, eax
        jns     @f
        xor     eax, eax
@@:     cmp     eax, 2
        jle     @f
        mov     eax, 2
@@:     add     eax, [r15 + AV2D.gdf_pic_qc_idx]
        mov     [r15 + PPB + PP.gdf_qp], eax
        xor     eax, eax                        ; refDstIdx
        cmp     dword [r15 + AV2D.FrameIsIntra], 0
        jne     .ref
        xor     edx, edx                        ; maxDist
        mov     r8d, [r15 + AV2D.NumTotalRefs]
        cmp     r8d, 2
        jbe     @f
        mov     r8d, 2
@@:     xor     ecx, ecx
.md:    cmp     ecx, r8d
        jae     .map
        cmp     dword [r15 + AV2D.OrderHints + rcx * 4], RESTRICTED_OH
        je      .mdn
        mov     r9d, [r15 + AV2D.FrameDistance + rcx * 4]
        ABS32   r9d, r10d
        cmp     r9d, edx
        jbe     .mdn
        mov     edx, r9d
.mdn:   inc     ecx
        jmp     .md
.map:   mov     eax, 5
        test    edx, edx
        jz      .ref
        mov     eax, 1
        cmp     edx, 2
        jb      .ref
        mov     eax, 2
        cmp     edx, 3
        jb      .ref
        mov     eax, 3
        cmp     edx, 6
        jb      .ref
        mov     eax, 4
        cmp     edx, 11
        jb      .ref
        mov     eax, 5
.ref:   mov     [r15 + PPB + PP.gdf_ref], eax
        mov     ecx, 8
        test    eax, eax
        jz      @f
        mov     ecx, 5
@@:     mov     [r15 + PPB + PP.gdf_scale], ecx
        pop     r12
        pop     rbp
        pop     rbx
        ret

; gss(edi = x, esi = y, edx = plane) -> eax: 7.20.2 get_source_sample with
; the block state in PP: CdefFrame from the frame inside the stripe,
; CurrFrame from the lpf_save rows outside; leaf, clobbers rcx, rdx, r8-r11.
gss:
        mov     ecx, [r15 + PPB + PP.subx + rdx * 4]
        mov     r8d, [r15 + PPB + PP.LumaStartX]
        shr     r8d, cl
        mov     r9d, [r15 + PPB + PP.LumaEndX]
        shr     r9d, cl
        cmp     edi, r8d
        jge     @f
        mov     edi, r8d
@@:     cmp     edi, r9d
        jle     @f
        mov     edi, r9d
@@:     mov     ecx, [r15 + PPB + PP.suby + rdx * 4]
        mov     r8d, [r15 + PPB + PP.LumaStartY]
        shr     r8d, cl
        mov     r9d, [r15 + PPB + PP.LumaEndY]
        shr     r9d, cl
        cmp     esi, r8d
        jge     @f
        mov     esi, r8d
@@:     cmp     esi, r9d
        jle     @f
        mov     esi, r9d
@@:     mov     r10d, [r15 + PPB + PP.LumaStripeStartY]
        shr     r10d, cl
        mov     r11d, [r15 + PPB + PP.LumaStripeEndY]
        shr     r11d, cl
        cmp     esi, r10d
        jge     .ge
        sub     r10d, 2
        cmp     esi, r10d
        jge     .ln
        mov     esi, r10d
        jmp     .ln
.ge:    cmp     esi, r11d
        jle     .cd
        add     r11d, 2
        cmp     esi, r11d
        jle     .ln
        mov     esi, r11d
        ; CurrFrame row kept by lpf_save
.ln:    mov     eax, [r15 + PPB + PP.bmap_pl]
        imul    eax, edx
        add     rax, [r15 + PPB + PP.bmap]
        movzx   eax, word [rax + rsi * 2]
        imul    eax, [r15 + PPB + PP.stride + rdx * 4]
        add     rax, [r15 + PPB + PP.lines + rdx * 8]
        movzx   eax, word [rax + rdi * 2]
        ret
.cd:    mov     eax, esi
        imul    eax, [r15 + PPB + PP.stride + rdx * 4]
        mov     r8, [r15 + PPB + PP.cur + rdx * 8]
        add     r8, rax
        movzx   eax, word [r8 + rdi * 2]
        ret

; gls(edi = x, esi = y) -> eax: 7.20.3 get_luma_sample; clobbers rcx, rdx,
; r8-r11.
gls:
        push    rbx
        push    rbp
        push    r12
        push    r13
        mov     ecx, [r15 + SH + SEQ.SubsamplingX]
        shl     edi, cl
        mov     ecx, [r15 + SH + SEQ.SubsamplingY]
        shl     esi, cl
        mov     eax, [r15 + AV2D.MiRows]
        shl     eax, MI_SIZE_LOG2
        dec     eax
        sub     eax, ecx                        ; lastY
        test    esi, esi
        jns     @f
        xor     esi, esi
@@:     cmp     esi, eax
        jle     @f
        mov     esi, eax
@@:     mov     eax, [r15 + PPB + PP.LumaEndX]
        sub     eax, [r15 + SH + SEQ.SubsamplingX]   ; lastX
        cmp     edi, [r15 + PPB + PP.LumaStartX]
        jge     @f
        mov     edi, [r15 + PPB + PP.LumaStartX]
@@:     cmp     edi, eax
        jle     @f
        mov     edi, eax
@@:     mov     ebx, edi
        mov     ebp, esi
        mov     r12d, [r15 + SH + SEQ.cfl_ds_filter_index]
        cmp     r12d, 3
        jne     @f
        xor     r12d, r12d
@@:     cmp     dword [r15 + SH + SEQ.SubsamplingX], 0
        je      .one
        cmp     dword [r15 + SH + SEQ.SubsamplingY], 0
        je      .one
        cmp     r12d, 1
        ja      .one
        xor     r13d, r13d                      ; t
        irp     dyx, 0, 1, 2, 3 {
        mov     edi, ebx
        add     edi, dyx and 1
        lea     esi, [rbp + (dyx shr 1)]
        xor     edx, edx
        call    gss
        movzx   ecx, byte [wiener_filters_420 + r12 * 4 + dyx]
        imul    eax, ecx
        add     r13d, eax
        }
        mov     eax, r13d
        shr     eax, 2
        jmp     .ret
.one:   mov     edi, ebx
        mov     esi, ebp
        xor     edx, edx
        call    gss
.ret:   pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; lr_window(edi = radius): win[ r ][ c ] = get_source_sample( plane,
; x - R + c, y - R + r ) for the block in PP; and for chroma lwin[ r ][ c ] =
; get_luma_sample( x - 2 + c, y - 2 + r ).
lr_window:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r14d, edi                       ; R
        xor     ebx, ebx                        ; r
.r:     mov     eax, [r15 + PPB + PP.lr_h]
        lea     eax, [rax + r14 * 2]
        cmp     ebx, eax
        jae     .luma
        xor     ebp, ebp                        ; c
.c:     mov     eax, [r15 + PPB + PP.lr_w]
        lea     eax, [rax + r14 * 2]
        cmp     ebp, eax
        jae     .rn
        mov     edi, [r15 + PPB + PP.lr_x]
        sub     edi, r14d
        add     edi, ebp
        mov     esi, [r15 + PPB + PP.lr_y]
        sub     esi, r14d
        add     esi, ebx
        mov     edx, [r15 + PPB + PP.lr_plane]
        call    gss
        mov     ecx, ebx
        shl     ecx, 4                          ; PP_WIN_S
        add     ecx, ebp
        mov     [r15 + PPB + PP.win + rcx * 4], eax
        inc     ebp
        jmp     .c
.rn:    inc     ebx
        jmp     .r
.luma:  cmp     dword [r15 + PPB + PP.lr_plane], 0
        je      .done
        xor     ebx, ebx
.lr:    mov     eax, [r15 + PPB + PP.lr_h]
        add     eax, 4
        cmp     ebx, eax
        jae     .done
        xor     ebp, ebp
.lc:    mov     eax, [r15 + PPB + PP.lr_w]
        add     eax, 4
        cmp     ebp, eax
        jae     .lrn
        mov     edi, [r15 + PPB + PP.lr_x]
        sub     edi, 2
        add     edi, ebp
        mov     esi, [r15 + PPB + PP.lr_y]
        sub     esi, 2
        add     esi, ebx
        call    gls
        mov     ecx, ebx
        shl     ecx, 4
        add     ecx, ebp
        mov     [r15 + PPB + PP.lwin + rcx * 4], eax
        inc     ebp
        jmp     .lc
.lrn:   inc     ebx
        jmp     .lr
.done:  pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; lr_block(edi = plane, esi = row, edx = col): 7.20.1.
B_unit          = 0
B_stripeRow     = 4
B_unitRow       = 8
B_unitCol       = 12
B_gdf           = 16
B_rtype         = 20
B_wrote         = 24            ; the block's LrFrame samples are in the line buffer
B_SIZE          = 32
lr_block:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, B_SIZE
        mov     ebx, edi
        mov     r12d, esi
        mov     r13d, edx
        mov     [r15 + PPB + PP.lr_plane], ebx
        mov     eax, RESTORATION_TILESIZE_MAX
        cmp     dword [r15 + AV2D.FrameRestorationType + rbx * 4], RESTORE_NONE
        je      @f
        mov     eax, [r15 + AV2D.LoopRestorationSize + rbx * 4]
@@:     mov     [rsp + B_unit], eax
        AV2_MI_ADDR r14, r14d, r12d, r13d
        movzx   eax, byte [r14 + MI.SegmentIds]
        test    ebx, ebx
        jz      @f
        movzx   eax, byte [r14 + MI.ChromaSegmentIds]
@@:     cmp     byte [r15 + AV2D.LosslessArray + rax], 0
        jne     .ret
        mov     eax, r13d
        shl     eax, MI_SIZE_LOG2
        mov     ecx, [r15 + PPB + PP.subx + rbx * 4]
        shr     eax, cl
        mov     [r15 + PPB + PP.lr_x], eax
        mov     eax, MI_SIZE
        shr     eax, cl
        mov     [r15 + PPB + PP.lr_w], eax
        mov     eax, r12d
        shl     eax, MI_SIZE_LOG2
        mov     ecx, [r15 + PPB + PP.suby + rbx * 4]
        shr     eax, cl
        mov     [r15 + PPB + PP.lr_y], eax
        mov     eax, MI_SIZE
        shr     eax, cl
        mov     [r15 + PPB + PP.lr_h], eax
        call    lr_extent
        ; stripeRow = Min( MiRowEnd - 1, ((row + 2) >> 4) << 4 )
        lea     eax, [r12 + 2]
        and     eax, not 15
        mov     edx, [r15 + PPB + PP.MiRowEnd]
        dec     edx
        cmp     eax, edx
        jle     @f
        mov     eax, edx
@@:     mov     [rsp + B_stripeRow], eax
        cmp     dword [r15 + AV2D.use_bru], 0
        je      .nobru
        mov     edx, [r15 + AV2D.SbSize]
        movzx   ecx, byte [av2_mi_width_log2 + rdx]
        shr     eax, cl
        shl     eax, cl
        mov     edx, r13d
        shr     edx, cl
        shl     edx, cl
        AV2_MI_ADDR rax, eax, eax, edx
        cmp     byte [rax + MI.BruModes], BRU_ACTIVE
        jne     .ret
.nobru: ; unitRow (rows relative to the tile)
        mov     eax, [r15 + PPB + PP.MiRowEnd]
        sub     eax, [r15 + PPB + PP.MiRowStart]
        shl     eax, MI_SIZE_LOG2
        mov     ecx, [r15 + PPB + PP.suby + rbx * 4]
        shr     eax, cl
        mov     esi, [rsp + B_unit]
        call    lr_count_units                  ; unitRows
        lea     ebp, [rax - 1]
        mov     eax, r12d
        sub     eax, [r15 + PPB + PP.MiRowStart]
        lea     eax, [rax * MI_SIZE + 8]
        mov     ecx, [r15 + PPB + PP.suby + rbx * 4]
        shr     eax, cl
        xor     edx, edx
        div     dword [rsp + B_unit]
        cmp     eax, ebp
        jbe     @f
        mov     eax, ebp
@@:     mov     ebp, eax
        mov     eax, [r15 + PPB + PP.MiRowStart]
        shl     eax, MI_SIZE_LOG2
        shr     eax, cl
        xor     edx, edx
        div     dword [rsp + B_unit]            ; lrRowOffset
        add     eax, ebp
        mov     [rsp + B_unitRow], eax
        ; unitCol
        mov     eax, [r15 + PPB + PP.MiColEnd]
        sub     eax, [r15 + PPB + PP.MiColStart]
        shl     eax, MI_SIZE_LOG2
        mov     ecx, [r15 + PPB + PP.subx + rbx * 4]
        shr     eax, cl
        mov     esi, [rsp + B_unit]
        call    lr_count_units
        lea     ebp, [rax - 1]
        mov     eax, r13d
        sub     eax, [r15 + PPB + PP.MiColStart]
        shl     eax, MI_SIZE_LOG2
        mov     ecx, [r15 + PPB + PP.subx + rbx * 4]
        shr     eax, cl
        xor     edx, edx
        div     dword [rsp + B_unit]
        cmp     eax, ebp
        jbe     @f
        mov     eax, ebp
@@:     mov     ebp, eax
        mov     eax, [r15 + PPB + PP.MiColStart]
        shl     eax, MI_SIZE_LOG2
        shr     eax, cl
        xor     edx, edx
        div     dword [rsp + B_unit]            ; lrColOffset
        add     eax, ebp
        mov     [rsp + B_unitCol], eax
        ; rType
        xor     eax, eax
        cmp     dword [r15 + AV2D.FrameRestorationType + rbx * 4], RESTORE_NONE
        je      @f
        mov     eax, [rsp + B_unitRow]
        imul    eax, [r15 + AV2D.lr_stride + rbx * 4]
        add     eax, [rsp + B_unitCol]
        imul    rax, rax, LRU_SIZE
        add     rax, [r15 + AV2D.lr + rbx * 8]
        lea     rdx, [rax + LRU.LrWienerNs]
        mov     [r15 + PPB + PP.lr_coef], rdx
        movzx   eax, byte [rax + LRU.LrType]
@@:     mov     [rsp + B_rtype], eax
        ; GDF condition
        xor     eax, eax
        test    ebx, ebx
        jnz     .g
        cmp     dword [r15 + AV2D.gdf_frame_enable], 0
        je      .g
        inc     eax
        cmp     dword [r15 + AV2D.gdf_per_block], 0
        je      .g
        mov     eax, [rsp + B_stripeRow]
        shl     eax, MI_SIZE_LOG2
        xor     edx, edx
        div     dword [r15 + AV2D.GdfBlkSize]
        mov     ecx, eax
        imul    ecx, [r15 + AV2D.gdf_stride]
        mov     eax, [r15 + PPB + PP.lr_x]
        xor     edx, edx
        div     dword [r15 + AV2D.GdfBlkSize]
        add     ecx, eax
        mov     rdx, [r15 + AV2D.GdfBlks]
        movzx   eax, byte [rdx + rcx]
.g:     mov     [rsp + B_gdf], eax
        or      eax, [rsp + B_rtype]
        jz      .ret
        mov     dword [rsp + B_wrote], 0
        mov     edi, 6
        test    ebx, ebx
        jz      @f
        mov     edi, 2
@@:     call    lr_window
        mov     eax, [rsp + B_rtype]
        cmp     eax, RESTORE_WIENER_NONSEP
        jne     .pc
        cmp     dword [r15 + AV2D.frame_filters_on + rbx * 4], 0
        je      .ns
        ; frame filters: FrameLrWienerNs[ plane ][ subcls ]
        xor     ebp, ebp                        ; subcls
        test    ebx, ebx
        jnz     .fc
        cmp     dword [r15 + AV2D.NumFilterClasses], 1
        jbe     .fc
        call    pc_classify
        mov     ecx, [r15 + AV2D.SubclassLookup]
        shl     ecx, 8                          ; NUM_PC_WIENER_LUT_CLASSES
        add     ecx, eax
        movzx   ebp, byte [av2_pc_wiener_sub_classify2 + rcx]
.fc:    imul    eax, ebx, WIENER_NS_CLASSES
        add     eax, ebp
        imul    eax, eax, WIENER_NS_CHROMA_COEFFS * 2
        lea     rax, [r15 + AV2D.FrameLrWienerNs + rax]
        mov     [r15 + PPB + PP.lr_coef], rax
.ns:    call    ns_wiener
        mov     dword [rsp + B_wrote], 1
        jmp     .gdf
.pc:    cmp     eax, RESTORE_PC_WIENER
        jne     .gdf
        call    pc_classify
        mov     edi, eax
        call    pc_filter
        mov     dword [rsp + B_wrote], 1
.gdf:   cmp     dword [rsp + B_gdf], 0
        je      .mark
        cmp     dword [rsp + B_wrote], 0
        jne     .gf
        ; no Wiener filter: 7.20.5 adds to the CdefFrame samples, the
        ; window centre (inside the stripe and the extent)
        xor     r12d, r12d
.sr:    xor     r13d, r13d
.sc:    lea     eax, [r12 + 6]
        shl     eax, 4
        lea     eax, [rax + r13 + 6]
        mov     eax, [r15 + PPB + PP.win + rax * 4]
        call    lr_store
        inc     r13d
        cmp     r13d, 4
        jb      .sc
        inc     r12d
        cmp     r12d, 4
        jb      .sr
.gf:    call    gdf_block
        mov     dword [rsp + B_wrote], 1
.mark:  cmp     dword [rsp + B_wrote], 0
        je      .ret
        ; dirty for store_band
        mov     edi, [r15 + PPB + PP.lr_y]
        mov     ecx, [r15 + PPB + PP.suby + rbx * 4]
        shl     edi, cl
        shr     edi, MI_SIZE_LOG2               ; MI row
        call    dmap_row
        mov     eax, [r15 + PPB + PP.lr_x]
        mov     ecx, [r15 + PPB + PP.subx + rbx * 4]
        shl     eax, cl
        shr     eax, MI_SIZE_LOG2               ; MI column
        mov     ecx, ebx
        mov     dl, 1
        shl     dl, cl
        or      [rdi + rax], dl
.ret:   add     rsp, B_SIZE
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; lr_count_units(eax = frameSize, esi = unitSize) -> eax
; count_units_in_frame (5.20.10.4); leaf.
lr_count_units:
        mov     edx, esi
        shr     edx, 1
        add     eax, edx
        xor     edx, edx
        div     esi
        test    eax, eax
        jnz     @f
        mov     eax, 1
@@:     ret

; ns_wiener: 7.20.3 for the block in PP (window built, PP.lr_coef = i16
; coefficients of the block).
ns_wiener:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r14, [r15 + PPB + PP.lr_coef]
        xor     r12d, r12d                      ; r
.r:     cmp     r12d, [r15 + PPB + PP.lr_h]
        jae     .done
        xor     r13d, r13d                      ; c
.c:     cmp     r13d, [r15 + PPB + PP.lr_w]
        jae     .rn
        ; centre index into win (R = 6 luma, 2 chroma)
        mov     eax, 6
        lea     rsi, [ns_cfg_y]
        mov     ecx, WIENER_NS_TAPS_Y
        cmp     dword [r15 + PPB + PP.lr_plane], 0
        je      @f
        mov     eax, 2
        lea     rsi, [ns_cfg_uv]
        mov     ecx, WIENER_NS_TAPS_UV
@@:     lea     edx, [r12 + rax]
        shl     edx, 4
        add     edx, r13d
        add     edx, eax
        lea     rdi, [r15 + PPB + PP.win + rdx * 4]   ; &win[ R + r ][ R + c ]
        movsxd  rbx, dword [rdi]                ; m
        mov     rbp, rbx
        shl     rbp, WIENER_NS_PREC_BITS        ; s
.t:     movsxd  rdx, dword [rsi]                ; window byte offset
        mov     eax, [rsi + 4]                  ; idx
        movsxd  r8, dword [rdi + rdx]
        sub     r8, rbx
        movsx   r9, word [r14 + rax * 2]
        imul    r8, r9
        add     rbp, r8
        add     rsi, 8
        dec     ecx
        jnz     .t
        cmp     dword [r15 + PPB + PP.lr_plane], 0
        je      .out
        ; cross-component luma taps
        lea     edx, [r12 + 2]
        shl     edx, 4
        lea     edx, [rdx + r13 + 2]
        lea     rdi, [r15 + PPB + PP.lwin + rdx * 4]
        movsxd  rbx, dword [rdi]                ; mLuma
        lea     rsi, [ns_cfg_uv]
        xor     ecx, ecx
.lt:    movsx   r9, word [r14 + rcx * 2 + 6 * 2]
        test    r9, r9
        jz      .ltn
        movsxd  rdx, dword [rsi]
        movsxd  r8, dword [rdi + rdx]
        sub     r8, rbx
        imul    r8, r9
        add     rbp, r8
.ltn:   add     rsi, 8
        inc     ecx
        cmp     ecx, WIENER_NS_TAPS_UV
        jb      .lt
.out:   lea     rax, [rbp + (1 shl (WIENER_NS_PREC_BITS - 1))]
        sar     rax, WIENER_NS_PREC_BITS
        call    lr_store
        inc     r13d
        jmp     .c
.rn:    inc     r12d
        jmp     .r
.done:  pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; lr_store(rax = value, r12d = r, r13d = c): LrFrame[ plane ][ y + r ]
; [ x + c ] = Clip1( value ); clobbers rax, rcx, rdx.
lr_store:
        test    rax, rax
        jns     @f
        xor     eax, eax
@@:     mov     ecx, [r15 + PPB + PP.pixmax]
        cmp     rax, rcx
        jle     @f
        mov     eax, ecx
@@:     mov     edx, [r15 + PPB + PP.lr_plane]
        mov     ecx, [r15 + PPB + PP.lr_y]
        add     ecx, r12d
        imul    ecx, [r15 + PPB + PP.stride + rdx * 4]
        mov     rdx, [r15 + PPB + PP.out + rdx * 8]
        add     rdx, rcx
        mov     ecx, [r15 + PPB + PP.lr_x]
        add     ecx, r13d
        mov     [rdx + rcx * 2], ax
        ret

; window sample at (x + dx, y + dy) for the luma block (R = 6)
macro WIN dst, dx, dy {
        mov     dst, [r15 + PPB + PP.win + (((dy) + 6) * PP_WIN_S + (dx) + 6) * 4]
}

; pc_classify() -> eax cls: 7.20.4 classification of the luma block in PP.
pc_classify:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 32
        mov     eax, [r15 + PPB + PP.lr_x]
        and     eax, not 63
        mov     [r15 + PPB + PP.BlockStartX], eax
        add     eax, 63
        mov     ecx, [r15 + PPB + PP.MiColEnd]
        shl     ecx, MI_SIZE_LOG2
        dec     ecx
        cmp     eax, ecx
        jle     @f
        mov     eax, ecx
@@:     mov     [r15 + PPB + PP.BlockEndX], eax
        xor     eax, eax
        mov     [rsp + 0], eax                  ; f[ 1 ]
        mov     [rsp + 4], eax                  ; f[ 2 ]
        mov     [rsp + 8], eax                  ; f[ 3 ]
        mov     [rsp + 12], eax                 ; s
        mov     r12d, -PC_WIENER_LEAD           ; dy
.dy:    mov     r13d, -PC_WIENER_LEAD           ; dx
.dx:    ; get_features( x + dx, y + dy ): x = Min( BlockEndX + 2, x )
        mov     eax, [r15 + PPB + PP.lr_x]
        add     eax, r13d
        mov     ecx, [r15 + PPB + PP.BlockEndX]
        add     ecx, 2
        cmp     eax, ecx
        jle     @f
        mov     eax, ecx
@@:     mov     r14d, eax                       ; feature x (plane coordinate)
        sub     eax, [r15 + PPB + PP.lr_x]
        lea     ecx, [r12 + 6]
        shl     ecx, 4
        lea     ecx, [rcx + rax + 6]
        lea     rbx, [r15 + PPB + PP.win + rcx * 4]   ; &W( x, y )
        mov     ebp, [rbx]
        add     ebp, ebp                        ; 2 * m
        mov     eax, [rbx - PP_WIN_S * 4]       ; up
        add     eax, [rbx + PP_WIN_S * 4]       ; down
        sub     eax, ebp
        ABS32   eax, edx
        add     [rsp + 0], eax
        mov     eax, [rbx - PP_WIN_S * 4 + 4]   ; upright
        add     eax, [rbx + PP_WIN_S * 4 - 4]   ; downleft
        sub     eax, ebp
        ABS32   eax, edx
        add     [rsp + 4], eax
        mov     eax, [rbx - PP_WIN_S * 4 - 4]   ; upleft
        add     eax, [rbx + PP_WIN_S * 4 + 4]   ; downright
        sub     eax, ebp
        ABS32   eax, edx
        add     [rsp + 8], eax
        ; get_tx_skip( x, y )
        mov     eax, r14d
        cmp     eax, [r15 + PPB + PP.BlockEndX]
        jle     @f
        mov     eax, [r15 + PPB + PP.BlockEndX]
@@:     cmp     eax, [r15 + PPB + PP.BlockStartX]
        jge     @f
        mov     eax, [r15 + PPB + PP.BlockStartX]
@@:     mov     edx, [r15 + PPB + PP.lr_y]
        add     edx, r12d
        cmp     edx, [r15 + PPB + PP.LumaStripeStartY]
        jge     @f
        mov     edx, [r15 + PPB + PP.LumaStripeStartY]
@@:     cmp     edx, [r15 + PPB + PP.LumaStripeEndY]
        jle     @f
        mov     edx, [r15 + PPB + PP.LumaStripeEndY]
@@:     mov     ecx, [r15 + PPB + PP.MiRowStart]
        shl     ecx, MI_SIZE_LOG2
        cmp     edx, ecx
        jge     @f
        mov     edx, ecx
@@:     mov     ecx, [r15 + PPB + PP.MiRowEnd]
        shl     ecx, MI_SIZE_LOG2
        dec     ecx
        cmp     edx, ecx
        jle     @f
        mov     edx, ecx
@@:     shr     edx, MI_SIZE_LOG2
        shr     eax, MI_SIZE_LOG2
        AV2_MI_ADDR rcx, ecx, edx, eax
        movzx   eax, byte [rcx + MI.LrTxSkip]
        add     [rsp + 12], eax
        inc     r13d
        cmp     r13d, PC_WIENER_LAG
        jle     .dx
        inc     r12d
        cmp     r12d, PC_WIENER_LAG
        jle     .dy
        ; lutInput
        xor     ebx, ebx                        ; lutInput
        mov     ebp, [rsp + 12]
        imul    ebp, ebp, PC_WIENER_NUM_FEATURES ; qval row
        xor     r12d, r12d                      ; i
.f:     xor     eax, eax                        ; nf[ 0 ] = 0 (Pc_Wiener_Normalizer[ 0 ])
        test    r12d, r12d
        jz      .nf
        mov     eax, [rsp + r12 * 4 - 4]
        movzx   ecx, word [pc_wiener_normalizer + r12 * 2]
        imul    rax, rcx
        mov     ecx, [r15 + PPB + PP.bd]
        sub     ecx, 8
        jz      .nf
        mov     edx, 1
        shl     edx, cl
        shr     edx, 1
        add     rax, rdx
        shr     rax, cl
.nf:    lea     ecx, [rbp + r12]
        add     rax, [r15 + PPB + PP.qval + rcx * 8]
        mov     cl, PC_WIENER_PREC_FEATURE
        ROUND2S
        test    rax, rax
        jns     @f
        xor     eax, eax
@@:     cmp     rax, 255
        jle     @f
        mov     eax, 255
@@:     shr     eax, 5
        mov     ecx, 3
        sub     ecx, r12d
        lea     ecx, [rcx + rcx * 2]
        shl     eax, cl
        add     ebx, eax
        inc     r12d
        cmp     r12d, PC_WIENER_NUM_FEATURES
        jb      .f
        movzx   eax, byte [av2_pc_wiener_lut_to_class + rbx]
        add     rsp, 32
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; pc_filter(edi = cls): 7.20.4 filtering of the luma block in PP.
pc_filter:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     eax, [r15 + PPB + PP.pc_index]
        shl     eax, 8
        add     eax, edi
        movzx   eax, byte [av2_pc_wiener_sub_classify + rax]     ; filt
        mov     ecx, [r15 + PPB + PP.pc_index]
        shl     ecx, 6                          ; NUM_PC_WIENER_FILTERS
        add     eax, ecx
        imul    eax, eax, PC_WIENER_COEFFS * 2
        lea     r14, [av2_pc_wiener_filters]
        add     r14, rax
        xor     r12d, r12d
.r:     cmp     r12d, 4
        jae     .done
        xor     r13d, r13d
.c:     cmp     r13d, 4
        jae     .rn
        lea     edx, [r12 + 6]
        shl     edx, 4
        lea     edx, [rdx + r13 + 6]
        lea     rdi, [r15 + PPB + PP.win + rdx * 4]
        movsxd  rbp, dword [rdi]
        shl     rbp, PC_WIENER_PREC_BITS
        lea     rsi, [pc_cfg]
        xor     ecx, ecx
.t:     movsxd  rdx, dword [rsi + rcx * 4]
        movsxd  r8, dword [rdi + rdx]
        mov     eax, ecx
        shr     eax, 1
        movsx   r9, word [r14 + rax * 2]
        imul    r8, r9
        add     rbp, r8
        inc     ecx
        cmp     ecx, PC_WIENER_TAPS
        jb      .t
        lea     rax, [rbp + (1 shl (PC_WIENER_PREC_BITS - 1))]
        sar     rax, PC_WIENER_PREC_BITS
        call    lr_store
        inc     r13d
        jmp     .c
.rn:    inc     r12d
        jmp     .r
.done:  pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; gdf_block: 7.20.5 apply_gdf_filter( x, y, qpIdx, refDstIdx, 4, 4,
; stripeEndY ) for the luma block in PP (window built; get_gdf_sample is
; get_luma_source_sample, i.e. the window).
G_str           = 0             ; str[ quadrant ][ d ] (grad_sum over 4x4)
G_cls           = 64            ; gdfCls[ quadrant ]
G_i             = 80
G_j             = 84
G_err           = 88            ; error table base
G_bias          = 96            ; Gdf_Bias[ refDstIdx ][ qpIdx ]
G_SIZE          = 112
gdf_block:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, G_SIZE
        ; grad[ d ][ i ][ j ] = |2 b - a - c|, b = sample( x - 1 + j, y - 1 + i )
        xor     r12d, r12d                      ; i
.gi:    xor     r13d, r13d                      ; j
.gj:    lea     eax, [r12 + 5]                  ; window row of y - 1 + i
        shl     eax, 4
        lea     eax, [rax + r13 + 5]
        lea     rbx, [r15 + PPB + PP.win + rax * 4]
        mov     ebp, [rbx]
        add     ebp, ebp
        imul    ecx, r12d, 6
        add     ecx, r13d
        irp     dd_, (PP_WIN_S * 4), 4, ((PP_WIN_S + 1) * 4), ((1 - PP_WIN_S) * 4) {
        mov     eax, ebp
        sub     eax, [rbx - dd_]
        sub     eax, [rbx + dd_]
        ABS32   eax, edx
        mov     [r15 + PPB + PP.grad + rcx * 4], eax
        add     ecx, 36
        }
        inc     r13d
        cmp     r13d, 6
        jb      .gj
        inc     r12d
        cmp     r12d, 6
        jb      .gi
        ; str and gdfCls per 2x2 quadrant
        xor     r12d, r12d                      ; quadrant
.q:     mov     eax, r12d
        shr     eax, 1
        imul    eax, eax, 2 * 6                 ; row 2 * qi
        mov     edx, r12d
        and     edx, 1
        lea     eax, [rax + rdx * 2]            ; column 2 * qj
        xor     ebx, ebx                        ; d
.qd:    imul    ecx, ebx, 36
        add     ecx, eax
        xor     r8d, r8d
        mov     r9d, 4
.qr:    add     r8d, [r15 + PPB + PP.grad + rcx * 4]
        add     r8d, [r15 + PPB + PP.grad + rcx * 4 + 4]
        add     r8d, [r15 + PPB + PP.grad + rcx * 4 + 8]
        add     r8d, [r15 + PPB + PP.grad + rcx * 4 + 12]
        add     ecx, 6
        dec     r9d
        jnz     .qr
        lea     ecx, [r12 * 4 + rbx]
        mov     [rsp + G_str + rcx * 4], r8d
        inc     ebx
        cmp     ebx, 4
        jb      .qd
        xor     eax, eax
        lea     edx, [r12 * 4]
        mov     ecx, [rsp + G_str + rdx * 4 + GDF_VER * 4]
        cmp     ecx, [rsp + G_str + rdx * 4 + GDF_HOR * 4]
        jg      @f
        or      eax, 1
@@:     mov     ecx, [rsp + G_str + rdx * 4 + GDF_DIAG0 * 4]
        cmp     ecx, [rsp + G_str + rdx * 4 + GDF_DIAG1 * 4]
        jg      @f
        or      eax, 2
@@:     mov     [rsp + G_cls + r12 * 4], eax
        inc     r12d
        cmp     r12d, 4
        jb      .q
        ; table bases
        mov     eax, [r15 + PPB + PP.gdf_ref]
        imul    eax, eax, 6
        add     eax, [r15 + PPB + PP.gdf_qp]    ; ref * 6 + qp
        imul    ecx, eax, 22 * 4 * 2
        lea     r14, [av2_gdf_alpha]
        add     r14, rcx
        imul    ecx, eax, 3 * 22 * 4 * 2
        lea     rbp, [av2_gdf_weight]
        add     rbp, rcx
        imul    ecx, eax, 3 * 2
        lea     rdx, [av2_gdf_bias]
        add     rdx, rcx
        mov     [rsp + G_bias], rdx
        mov     ecx, [r15 + PPB + PP.gdf_qp]
        mov     eax, [r15 + PPB + PP.gdf_ref]
        test    eax, eax
        jnz     @f
        shl     ecx, 12
        lea     rdx, [av2_gdf_intra_error]
        jmp     .eb
@@:     dec     eax
        imul    eax, eax, 6
        add     ecx, eax
        imul    ecx, ecx, 1000
        lea     rdx, [av2_gdf_inter_error]
.eb:    add     rdx, rcx
        mov     [rsp + G_err], rdx
        ; samples
        mov     dword [rsp + G_i], 0
.si:    mov     dword [rsp + G_j], 0
.sj:    mov     eax, [rsp + G_i]
        add     eax, 6
        shl     eax, 4
        add     eax, [rsp + G_j]
        lea     rbx, [r15 + PPB + PP.win + rax * 4 + 6 * 4]   ; &W( x2, y2 )
        mov     eax, [rsp + G_i]
        shr     eax, 1
        add     eax, eax
        mov     edx, [rsp + G_j]
        shr     edx, 1
        add     eax, edx                        ; quadrant
        mov     r12d, eax
        mov     r13d, [rsp + G_cls + rax * 4]   ; cls
        xor     r8, r8                          ; gdfIdx[ 0..2 ]
        xor     r9, r9
        xor     r10, r10
        xor     r11d, r11d                      ; k
.k:     lea     eax, [r11 * 4 + r13]
        movzx   esi, word [r14 + rax * 2]       ; alpha
        cmp     r11d, 18
        jae     .gk
        movsxd  rdx, dword [gdf_cfg + r11 * 4]
        mov     ecx, [r15 + PPB + PP.bd]
        neg     ecx
        add     ecx, 10                         ; 10 - Min( 10, BitDepth ), BitDepth <= 10
        mov     eax, [rbx]
        mov     edi, [rbx + rdx]                ; sample4 (x2 + dx, y2 + dy)
        neg     rdx
        mov     edx, [rbx + rdx]                ; sample3 (x2 - dx, y2 - dy)
        sub     edx, eax
        shl     edx, cl
        sub     edi, eax
        shl     edi, cl
        mov     eax, esi
        neg     eax                             ; -alpha
        cmp     edx, esi
        jle     @f
        mov     edx, esi
@@:     cmp     edx, eax
        jge     @f
        mov     edx, eax
@@:     cmp     edi, esi
        jle     @f
        mov     edi, esi
@@:     cmp     edi, eax
        jge     @f
        mov     edi, eax
@@:     lea     eax, [rdx + rdi]                ; above + below
        cmp     eax, 511
        jle     @f
        mov     eax, 511
@@:     cmp     eax, -512
        jge     .wt
        mov     eax, -512
        jmp     .wt
.gk:    lea     eax, [r12 * 4 + r11 - 18]
        mov     eax, [rsp + G_str + rax * 4]
        mov     ecx, 4
        cmp     dword [r15 + PPB + PP.bd], 8
        jne     @f
        mov     ecx, 2
@@:     shr     eax, cl
        cmp     eax, esi
        jbe     .wt
        mov     eax, esi
.wt:    movsxd  rax, eax                        ; comb
        lea     ecx, [r11 * 4 + r13]
        movsx   rdx, word [rbp + rcx * 2]
        imul    rdx, rax
        add     r8, rdx
        movsx   rdx, word [rbp + rcx * 2 + 22 * 4 * 2]
        imul    rdx, rax
        add     r9, rdx
        movsx   rdx, word [rbp + rcx * 2 + 2 * 22 * 4 * 2]
        imul    rdx, rax
        add     r10, rdx
        inc     r11d
        cmp     r11d, 22
        jb      .k
        ; pos
        mov     rsi, [rsp + G_bias]
        mov     edi, [r15 + PPB + PP.gdf_scale]
        xor     r11d, r11d                      ; pos
        irp     acc, r8, r9, r10 {
        movsx   rax, word [rsi]
        add     rsi, 2
        add     rax, acc
        imul    rax, rdi
        mov     cl, 15
        ROUND2S
        mov     ecx, edi
        neg     rcx
        cmp     rax, rcx
        jge     @f
        mov     rax, rcx
@@:     lea     ecx, [rdi - 1]
        cmp     rax, rcx
        jle     @f
        mov     eax, ecx
@@:     add     eax, edi
        imul    r11d, edi
        add     r11d, r11d
        add     r11d, eax
        }
        mov     rdx, [rsp + G_err]
        movsx   rax, byte [rdx + r11]           ; err
        imul    eax, [r15 + AV2D.GdfPixScale]
        movsxd  rax, eax
        mov     ecx, 12
        sub     ecx, [r15 + PPB + PP.bd]
        ROUND2S
        mov     ecx, [rsp + G_i]
        add     ecx, [r15 + PPB + PP.lr_y]
        imul    ecx, [r15 + PPB + PP.stride]
        mov     rdx, [r15 + PPB + PP.out]
        add     rdx, rcx
        mov     ecx, [rsp + G_j]
        add     ecx, [r15 + PPB + PP.lr_x]
        movzx   esi, word [rdx + rcx * 2]
        add     eax, esi
        jns     @f
        xor     eax, eax
@@:     cmp     eax, [r15 + PPB + PP.pixmax]
        jle     @f
        mov     eax, [r15 + PPB + PP.pixmax]
@@:     mov     [rdx + rcx * 2], ax
        inc     dword [rsp + G_j]
        cmp     dword [rsp + G_j], 4
        jb      .sj
        inc     dword [rsp + G_i]
        cmp     dword [rsp + G_i], 4
        jb      .si
        add     rsp, G_SIZE
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ===========================================================================
; 7.21.1 / 7.21.2 output, 7.21.7 film grain synthesis
; ===========================================================================

; av2_output_frame(rdi = AV2_FRAME *) -> eax
av2_output_frame:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     eax, AV2_EINVAL
        test    rdi, rdi
        jz      .ret
        mov     rbx, rdi
        mov     eax, AV2_ENOFRAME
        cmp     dword [r15 + AV2D.out_count], 0
        je      .ret
        imul    r12d, [r15 + AV2D.out_head], AV2_OUTQ_SIZE
        lea     r12, [r15 + AV2D.outq + r12]
        mov     r13, [r12 + AV2_OUTQ.frame]
        test    r13, r13
        jz      .ret                            ; header-only context
        ; 7.21.2: OutY / OutU / OutV are the cropped planes of the record
        mov     eax, [r12 + AV2_OUTQ.width]
        mov     [rbx + AV2_FRAME.width], eax
        mov     eax, [r12 + AV2_OUTQ.height]
        mov     [rbx + AV2_FRAME.height], eax
        mov     eax, [r12 + AV2_OUTQ.bit_depth]
        mov     [rbx + AV2_FRAME.bit_depth], eax
        mov     eax, [r12 + AV2_OUTQ.subsampling_x]
        mov     [rbx + AV2_FRAME.subsampling_x], eax
        mov     eax, [r12 + AV2_OUTQ.subsampling_y]
        mov     [rbx + AV2_FRAME.subsampling_y], eax
        mov     eax, [r12 + AV2_OUTQ.num_planes]
        mov     [rbx + AV2_FRAME.num_planes], eax
        mov     eax, [r12 + AV2_OUTQ.order_hint]
        mov     [rbx + AV2_FRAME.order_hint], eax
        mov     eax, [r12 + AV2_OUTQ.show_existing]
        mov     [rbx + AV2_FRAME.show_existing], eax
        ; colour description of the content interpretation OBU (5.15)
        mov     eax, [r15 + AV2D.ci_matrix_coefficients]
        mov     [rbx + AV2_FRAME.matrix], eax
        mov     eax, [r15 + AV2D.ci_full_range_flag]
        mov     [rbx + AV2_FRAME.range], eax
        mov     eax, [r13 + FR.stride_y]
        mov     [rbx + AV2_FRAME.stride_y], eax
        mov     eax, [r13 + FR.stride_uv]
        mov     [rbx + AV2_FRAME.stride_uv], eax
        xor     ebp, ebp
.pl:    mov     eax, [r12 + AV2_OUTQ.top]
        mov     edx, [r12 + AV2_OUTQ.left]
        mov     r8d, [r13 + FR.stride_y]
        test    ebp, ebp
        jz      @f
        mov     ecx, [r12 + AV2_OUTQ.subsampling_y]
        shr     eax, cl
        mov     ecx, [r12 + AV2_OUTQ.subsampling_x]
        shr     edx, cl
        mov     r8d, [r13 + FR.stride_uv]
@@:     imul    eax, r8d
        lea     rax, [rax + rdx * 2]
        add     rax, [r13 + FR.y + rbp * 8]
        mov     [rbx + AV2_FRAME.y + rbp * 8], rax
        inc     ebp
        cmp     ebp, 3
        jb      .pl
        cmp     dword [r12 + AV2_OUTQ.num_planes], 1
        ja      @f
        xor     eax, eax
        mov     [rbx + AV2_FRAME.u], rax
        mov     [rbx + AV2_FRAME.v], rax
@@:     xor     eax, eax
        cmp     dword [r12 + AV2_OUTQ.grain_present], 0
        je      .ret
        cmp     byte [r12 + AV2_OUTQ.grain + FGP.apply_grain], 0
        je      .ret
        ; 7.21.7 from the record's planes into AV2D.grain_out, which the
        ; description then names
        mov     rdi, rbx
        lea     rsi, [r12 + AV2_OUTQ.grain]
        lea     rdx, [r15 + AV2D.grain_out]
        call    film_grain
        xor     ecx, ecx
.desc:  mov     rdx, [r15 + AV2D.grain_out + rcx * 8]
        mov     [rbx + AV2_FRAME.y + rcx * 8], rdx
        inc     ecx
        cmp     ecx, 3
        jb      .desc
        cmp     dword [r12 + AV2_OUTQ.num_planes], 1
        ja      .ret
        xor     edx, edx
        mov     [rbx + AV2_FRAME.u], rdx
        mov     [rbx + AV2_FRAME.v], rdx
.ret:   pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; fg_rand(edi = bits) -> eax: 7.21.7.2 get_random_number; leaf.
fg_rand:
        mov     eax, [r15 + PPB + PP.RandomRegister]
        mov     edx, eax
        shr     edx, 1
        xor     edx, eax
        mov     ecx, eax
        shr     ecx, 3
        xor     edx, ecx
        mov     ecx, eax
        shr     ecx, 12
        xor     edx, ecx
        and     edx, 1
        shl     edx, 15
        shr     eax, 1
        or      eax, edx
        and     eax, 0xFFFF
        mov     [r15 + PPB + PP.RandomRegister], eax
        mov     ecx, 16
        sub     ecx, edi
        shr     eax, cl
        mov     ecx, edi
        mov     edx, 1
        shl     edx, cl
        dec     edx
        and     eax, edx
        ret

; fg_white(rdi = grain array (row stride 82), esi = rows, edx = cols,
; ecx = generate (nonzero: Gaussian samples, else 0), r8d = shift):
; white noise of 7.21.7.3.
fg_white:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     rbx, rdi
        mov     r12d, esi
        mov     r13d, edx
        mov     r14d, ecx
        mov     ebp, r8d
.r:     test    r12d, r12d
        jz      .done
        xor     r9d, r9d
.c:     cmp     r9d, r13d
        jae     .rn
        xor     eax, eax
        test    r14d, r14d
        jz      @f
        push    r9
        sub     rsp, 8
        mov     edi, 11
        call    fg_rand
        add     rsp, 8
        pop     r9
        movsx   eax, word [av_gaussian_sequence + rax * 2]
@@:     mov     ecx, ebp
        mov     edx, 1
        shl     edx, cl
        shr     edx, 1
        add     eax, edx
        sar     eax, cl                         ; Round2( g, shift )
        mov     [rbx + r9 * 2], ax
        inc     r9d
        jmp     .c
.rn:    add     rbx, 82 * 2
        dec     r12d
        jmp     .r
.done:  pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; film_grain(rdi = AV2_FRAME * describing the decoded planes, rsi = FGP *,
; rdx = u64[3] output plane bases with the same strides) -> eax: 7.21.7
; (AV2_ENOMEM when the stripe buffers exceed the work plane).  Reads the
; described planes and writes the noisy samples straight to the output
; planes (no copy of the decoded frame first).
F_w             = 0
F_h             = 4
F_subx          = 8
F_suby          = 12
F_bd            = 16
F_np            = 20
F_L             = 24            ; lumaSize
F_LW            = 28            ; luma stripe row (samples)
F_CW            = 32            ; chroma stripe row (samples)
F_n             = 36            ; stripe (lumaNum)
F_yh            = 40            ; stripe loop y (half resolution)
F_minV          = 44
F_maxL          = 48
F_maxC          = 52
F_sshift        = 56
F_x             = 60
F_buf           = 64            ; stripe buffers [2]
F_out           = 80            ; AV2_FRAME *
F_fgp           = 88            ; FGP *
F_y             = 96
F_cw            = 100           ; chroma width / height of the frame
F_ch            = 104
F_plane         = 108
F_dlt           = 112           ; [3] output plane - described plane (bytes)
F_SIZE          = 144
film_grain:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, F_SIZE
        mov     [rsp + F_out], rdi
        mov     [rsp + F_fgp], rsi
        xor     ecx, ecx
.dlt:   mov     rax, [rdx + rcx * 8]
        sub     rax, [rdi + AV2_FRAME.y + rcx * 8]
        mov     [rsp + F_dlt + rcx * 8], rax
        inc     ecx
        cmp     ecx, 3
        jb      .dlt
        mov     r14, rsi
        mov     eax, [rdi + AV2_FRAME.width]
        mov     [rsp + F_w], eax
        mov     eax, [rdi + AV2_FRAME.height]
        mov     [rsp + F_h], eax
        mov     eax, [rdi + AV2_FRAME.subsampling_x]
        mov     [rsp + F_subx], eax
        mov     eax, [rdi + AV2_FRAME.subsampling_y]
        mov     [rsp + F_suby], eax
        mov     eax, [rdi + AV2_FRAME.bit_depth]
        mov     [rsp + F_bd], eax
        mov     eax, [rdi + AV2_FRAME.num_planes]
        mov     [rsp + F_np], eax
        mov     eax, [rsp + F_w]
        mov     ecx, [rsp + F_subx]
        add     eax, ecx
        shr     eax, cl
        mov     [rsp + F_cw], eax
        mov     eax, [rsp + F_h]
        mov     ecx, [rsp + F_suby]
        add     eax, ecx
        shr     eax, cl
        mov     [rsp + F_ch], eax
        ; stripe buffers in AV2D.post_lines (av2_post_work_bytes)
        mov     eax, [rsp + F_w]
        add     eax, 48
        mov     [rsp + F_LW], eax
        mov     eax, [rsp + F_cw]
        add     eax, 48
        mov     [rsp + F_CW], eax
        add     eax, eax
        add     eax, [rsp + F_LW]
        imul    eax, eax, 34 * 2                ; one stripe buffer (bytes)
        mov     rdx, [r15 + AV2D.post_lines]
        mov     [rsp + F_buf], rdx
        add     rdx, rax
        mov     [rsp + F_buf + 8], rdx
        add     eax, eax
        cmp     rax, [r15 + AV2D.post_lines_bytes]
        mov     eax, AV2_ENOMEM
        ja      .ret
        ; 7.21.7.1
        movzx   eax, word [r14 + FGP.grain_seed]
        mov     [r15 + PPB + PP.RandomRegister], eax
        mov     ecx, [rsp + F_bd]
        dec     ecx
        mov     eax, 1
        shl     eax, cl
        mov     edx, eax
        neg     edx
        mov     [r15 + PPB + PP.GrainMin], edx
        dec     eax
        mov     [r15 + PPB + PP.GrainMax], eax
        ; 7.21.7.3 luma white noise and auto-regression
        lea     rdi, [r15 + PPB + PP.LumaGrain]
        mov     esi, 73
        mov     edx, 82
        movzx   ecx, byte [r14 + FGP.num_y_points]
        movzx   r8d, byte [r14 + FGP.grain_scale_shift]
        add     r8d, 12
        sub     r8d, [rsp + F_bd]
        call    fg_white
        call    fg_ar_luma
        ; chroma white noise
        mov     ebx, 82
        cmp     dword [rsp + F_subx], 0
        je      @f
        mov     ebx, 44                         ; chromaW
@@:     mov     ebp, 73
        cmp     dword [rsp + F_suby], 0
        je      @f
        mov     ebp, 38                         ; chromaH
@@:     movzx   eax, word [r14 + FGP.grain_seed]
        xor     eax, 0xb524
        mov     [r15 + PPB + PP.RandomRegister], eax
        lea     rdi, [r15 + PPB + PP.CbGrain]
        mov     esi, ebp
        mov     edx, ebx
        movzx   ecx, byte [r14 + FGP.num_cb_points]
        or      cl, [r14 + FGP.chroma_scaling_from_luma]
        movzx   r8d, byte [r14 + FGP.grain_scale_shift]
        add     r8d, 12
        sub     r8d, [rsp + F_bd]
        call    fg_white
        movzx   eax, word [r14 + FGP.grain_seed]
        xor     eax, 0x49d8
        mov     [r15 + PPB + PP.RandomRegister], eax
        lea     rdi, [r15 + PPB + PP.CrGrain]
        mov     esi, ebp
        mov     edx, ebx
        movzx   ecx, byte [r14 + FGP.num_cr_points]
        or      cl, [r14 + FGP.chroma_scaling_from_luma]
        movzx   r8d, byte [r14 + FGP.grain_scale_shift]
        add     r8d, 12
        sub     r8d, [rsp + F_bd]
        call    fg_white
        mov     edi, ebx
        mov     esi, ebp
        call    fg_ar_chroma
        call    fg_scaling_luts
        ; 7.21.7.5 constants
        mov     ecx, [rsp + F_bd]
        sub     ecx, 8
        xor     eax, eax
        mov     edx, 256
        shl     edx, cl
        dec     edx
        mov     r8d, edx
        cmp     byte [r14 + FGP.clip_to_restricted_range], 0
        je      @f
        mov     eax, 16
        shl     eax, cl
        mov     edx, 235
        shl     edx, cl
        mov     r8d, edx
        cmp     byte [r14 + FGP.fg_mc_identity], 0
        jne     @f
        mov     r8d, 240
        shl     r8d, cl
@@:     mov     [rsp + F_minV], eax
        mov     [rsp + F_maxL], edx
        mov     [rsp + F_maxC], r8d
        movzx   eax, byte [r14 + FGP.grain_scaling_minus_8]
        add     eax, 8
        mov     [rsp + F_sshift], eax
        movzx   ecx, byte [r14 + FGP.film_grain_block_size]
        mov     eax, 16
        shl     eax, cl
        mov     [rsp + F_L], eax
        ; planes without noise (7.21.7.4 skips them) are copied to the
        ; output unchanged
        cmp     byte [r14 + FGP.num_y_points], 0
        jne     .cp_u
        xor     ebp, ebp
        call    fg_copy_plane
.cp_u:  cmp     dword [rsp + F_np], 1
        jbe     .stripes
        mov     al, [r14 + FGP.num_cb_points]
        or      al, [r14 + FGP.chroma_scaling_from_luma]
        jnz     .cp_v
        mov     ebp, 1
        call    fg_copy_plane
.cp_v:  mov     al, [r14 + FGP.num_cr_points]
        or      al, [r14 + FGP.chroma_scaling_from_luma]
        jnz     .stripes
        mov     ebp, 2
        call    fg_copy_plane
.stripes:
        mov     dword [rsp + F_n], 0
        mov     dword [rsp + F_yh], 0
.st:    mov     eax, [rsp + F_h]
        inc     eax
        shr     eax, 1
        cmp     [rsp + F_yh], eax
        jae     .ok
        call    fg_stripe
        call    fg_apply_chroma
        call    fg_apply_luma
        inc     dword [rsp + F_n]
        mov     eax, [rsp + F_L]
        shr     eax, 1
        add     [rsp + F_yh], eax
        jmp     .st
.ok:    xor     eax, eax
.ret:   add     rsp, F_SIZE
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; Helpers below are called directly from film_grain: its frame is at
; [rsp + 8] on entry (FG = 8 + pushes * 8 inside them).

; fg_copy_plane(ebp = plane): output plane <- described plane (w x h luma,
; cw x ch chroma).
fg_copy_plane:
        FG = 8
        mov     r11, [rsp + FG + F_out]
        mov     rsi, [r11 + AV2_FRAME.y + rbp * 8]
        mov     rdi, rsi
        add     rdi, [rsp + FG + F_dlt + rbp * 8]
        mov     edx, [rsp + FG + F_w]
        mov     ecx, [rsp + FG + F_h]
        mov     r8d, [r11 + AV2_FRAME.stride_y]
        test    ebp, ebp
        jz      @f
        mov     edx, [rsp + FG + F_cw]
        mov     ecx, [rsp + FG + F_ch]
        mov     r8d, [r11 + AV2_FRAME.stride_uv]
@@:     jmp     av_copy_plane

; fg_ar_luma: auto-regressive filter of LumaGrain (7.21.7.3).
fg_ar_luma:
        push    rbx
        push    rbp
        push    r12
        push    r13
        FG = 8 + 4 * 8
        mov     r14, [rsp + FG + F_fgp]
        movzx   r13d, byte [r14 + FGP.ar_coeff_lag]
        movzx   ecx, byte [r14 + FGP.ar_coeff_shift_minus_6]
        add     ecx, 6
        mov     r12d, 3                         ; y
.y:     cmp     r12d, 73
        jae     .done
        mov     ebx, 3                          ; x
.x:     cmp     ebx, 82 - 3
        jae     .yn
        xor     ebp, ebp                        ; s
        xor     r8d, r8d                        ; pos
        mov     r9d, r13d
        neg     r9d                             ; deltaRow
.dr:    test    r9d, r9d
        jg      .sum
        mov     r10d, r13d
        neg     r10d                            ; deltaCol
.dc:    cmp     r10d, r13d
        jg      .drn
        test    r9d, r9d
        jnz     @f
        test    r10d, r10d
        jz      .sum                            ; break (deltaRow == 0: last row)
@@:     lea     eax, [r12 + r9]
        imul    eax, eax, 82
        add     eax, ebx
        add     eax, r10d
        movsx   eax, word [r15 + PPB + PP.LumaGrain + rax * 2]
        movsx   edx, byte [r14 + FGP.ar_coeffs_y + r8]
        imul    eax, edx
        add     ebp, eax
        inc     r8d
        inc     r10d
        jmp     .dc
.drn:   inc     r9d
        jmp     .dr
.sum:   mov     eax, 1
        shl     eax, cl
        shr     eax, 1
        add     eax, ebp
        sar     eax, cl                         ; Round2( s, shift )
        imul    edx, r12d, 82
        add     edx, ebx
        movsx   r8d, word [r15 + PPB + PP.LumaGrain + rdx * 2]
        add     eax, r8d
        cmp     eax, [r15 + PPB + PP.GrainMin]
        jge     @f
        mov     eax, [r15 + PPB + PP.GrainMin]
@@:     cmp     eax, [r15 + PPB + PP.GrainMax]
        jle     @f
        mov     eax, [r15 + PPB + PP.GrainMax]
@@:     mov     [r15 + PPB + PP.LumaGrain + rdx * 2], ax
        inc     ebx
        jmp     .x
.yn:    inc     r12d
        jmp     .y
.done:  mov     r14, [rsp + FG + F_fgp]
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; fg_ar_chroma(edi = chromaW, esi = chromaH): auto-regressive filter of
; CbGrain / CrGrain (7.21.7.3).
fg_ar_chroma:
        push    rbx
        push    rbp
        push    r12
        push    r13
        FG = 8 + 4 * 8
        sub     rsp, 32
        FGC = FG + 32
        mov     [rsp + 0], edi                  ; chromaW
        mov     [rsp + 4], esi                  ; chromaH
        mov     r14, [rsp + FGC + F_fgp]
        movzx   r13d, byte [r14 + FGP.ar_coeff_lag]
        mov     r12d, 3                         ; y
.y:     cmp     r12d, [rsp + 4]
        jae     .done
        mov     ebx, 3                          ; x
.x:     mov     eax, [rsp + 0]
        sub     eax, 3
        cmp     ebx, eax
        jae     .yn
        xor     ebp, ebp                        ; s0
        mov     dword [rsp + 8], 0              ; s1
        xor     r8d, r8d                        ; pos
        mov     r9d, r13d
        neg     r9d
.dr:    test    r9d, r9d
        jg      .sum
        mov     r10d, r13d
        neg     r10d
.dc:    cmp     r10d, r13d
        jg      .drn
        movsx   r11d, byte [r14 + FGP.ar_coeffs_cb + r8]   ; c0
        movsx   ecx, byte [r14 + FGP.ar_coeffs_cr + r8]    ; c1
        test    r9d, r9d
        jnz     .tap
        test    r10d, r10d
        jnz     .tap
        cmp     byte [r14 + FGP.num_y_points], 0
        je      .sum
        ; luma = Round2( sum of the co-located LumaGrain, subX + subY )
        mov     [rsp + 12], ecx
        mov     eax, ebx
        sub     eax, 3
        mov     ecx, [rsp + FGC + F_subx]
        shl     eax, cl
        add     eax, 3                          ; lumaX
        mov     edx, r12d
        sub     edx, 3
        mov     ecx, [rsp + FGC + F_suby]
        shl     edx, cl
        add     edx, 3                          ; lumaY
        imul    edx, edx, 82
        add     edx, eax
        movsx   eax, word [r15 + PPB + PP.LumaGrain + rdx * 2]
        cmp     dword [rsp + FGC + F_subx], 0
        je      @f
        movsx   esi, word [r15 + PPB + PP.LumaGrain + rdx * 2 + 2]
        add     eax, esi
@@:     cmp     dword [rsp + FGC + F_suby], 0
        je      @f
        movsx   esi, word [r15 + PPB + PP.LumaGrain + rdx * 2 + 82 * 2]
        add     eax, esi
        cmp     dword [rsp + FGC + F_subx], 0
        je      @f
        movsx   esi, word [r15 + PPB + PP.LumaGrain + rdx * 2 + 82 * 2 + 2]
        add     eax, esi
@@:     mov     ecx, [rsp + FGC + F_subx]
        add     ecx, [rsp + FGC + F_suby]
        jz      @f
        mov     edx, 1
        shl     edx, cl
        shr     edx, 1
        add     eax, edx
        sar     eax, cl
@@:     mov     edx, eax
        imul    edx, r11d
        add     ebp, edx
        imul    eax, [rsp + 12]
        add     [rsp + 8], eax
        jmp     .sum
.tap:   lea     eax, [r12 + r9]
        imul    eax, eax, 82
        add     eax, ebx
        add     eax, r10d
        movsx   edx, word [r15 + PPB + PP.CbGrain + rax * 2]
        imul    edx, r11d
        add     ebp, edx
        movsx   edx, word [r15 + PPB + PP.CrGrain + rax * 2]
        imul    edx, ecx
        add     [rsp + 8], edx
        inc     r8d
        inc     r10d
        jmp     .dc
.drn:   inc     r9d
        jmp     .dr
.sum:   movzx   ecx, byte [r14 + FGP.ar_coeff_shift_minus_6]
        add     ecx, 6
        mov     edx, 1
        shl     edx, cl
        shr     edx, 1
        imul    r8d, r12d, 82
        add     r8d, ebx
        lea     eax, [rbp + rdx]
        sar     eax, cl
        movsx   r9d, word [r15 + PPB + PP.CbGrain + r8 * 2]
        add     eax, r9d
        call    fg_clip_grain
        mov     [r15 + PPB + PP.CbGrain + r8 * 2], ax
        mov     eax, [rsp + 8]
        add     eax, edx
        sar     eax, cl
        movsx   r9d, word [r15 + PPB + PP.CrGrain + r8 * 2]
        add     eax, r9d
        call    fg_clip_grain
        mov     [r15 + PPB + PP.CrGrain + r8 * 2], ax
        inc     ebx
        jmp     .x
.yn:    inc     r12d
        jmp     .y
.done:  mov     r14, [rsp + FGC + F_fgp]
        add     rsp, 32
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; fg_clip_grain(eax) -> eax Clip3( GrainMin, GrainMax, eax ); leaf.
fg_clip_grain:
        cmp     eax, [r15 + PPB + PP.GrainMin]
        jge     @f
        mov     eax, [r15 + PPB + PP.GrainMin]
@@:     cmp     eax, [r15 + PPB + PP.GrainMax]
        jle     @f
        mov     eax, [r15 + PPB + PP.GrainMax]
@@:     ret

; fg_scaling_luts: 7.21.7.4.
fg_scaling_luts:
        push    rbx
        push    rbp
        push    r12
        push    r13
        FG = 8 + 4 * 8
        mov     r14, [rsp + FG + F_fgp]
        xor     r12d, r12d                      ; plane
.pl:    cmp     r12d, [rsp + FG + F_np]
        jae     .done
        ; point arrays: luma unless plane > 0 and !chroma_scaling_from_luma
        lea     rbx, [r14 + FGP.point_y_value]
        lea     rbp, [r14 + FGP.point_y_scaling]
        movzx   r13d, byte [r14 + FGP.num_y_points]
        test    r12d, r12d
        jz      .pts
        cmp     byte [r14 + FGP.chroma_scaling_from_luma], 0
        jne     .pts
        lea     rbx, [r14 + FGP.point_cb_value]
        lea     rbp, [r14 + FGP.point_cb_scaling]
        movzx   r13d, byte [r14 + FGP.num_cb_points]
        cmp     r12d, 1
        je      .pts
        lea     rbx, [r14 + FGP.point_cr_value]
        lea     rbp, [r14 + FGP.point_cr_scaling]
        movzx   r13d, byte [r14 + FGP.num_cr_points]
.pts:   mov     edi, r12d
        shl     edi, 9                          ; 256 * 2 bytes per plane
        lea     rdi, [r15 + PPB + PP.ScalingLut + rdi]
        test    r13d, r13d
        jnz     .np
        xor     eax, eax
        mov     ecx, 256
        rep     stosw
        jmp     .pln
.np:    ; x < get_x( plane, 0 ): get_y( plane, 0 )
        movzx   ecx, byte [rbx]
        movzx   eax, byte [rbp]
        xor     edx, edx
.l0:    cmp     edx, ecx
        jae     .seg
        mov     [rdi + rdx * 2], ax
        inc     edx
        jmp     .l0
.seg:   xor     r8d, r8d                        ; i
.si:    lea     eax, [r13 - 1]
        cmp     r8d, eax
        jae     .tail
        movzx   r9d, byte [rbp + r8 + 1]
        movzx   eax, byte [rbp + r8]
        sub     r9d, eax                        ; deltaY
        movzx   r10d, byte [rbx + r8 + 1]
        movzx   eax, byte [rbx + r8]
        sub     r10d, eax                       ; deltaX
        jz      .sin
        mov     eax, r10d
        shr     eax, 1
        add     eax, 65536
        xor     edx, edx
        div     r10d
        imul    r9d, eax                        ; delta
        xor     r11d, r11d                      ; x
.sx:    cmp     r11d, r10d
        jae     .sin
        mov     eax, r11d
        imul    eax, r9d
        add     eax, 32768
        sar     eax, 16
        movzx   edx, byte [rbp + r8]
        add     eax, edx
        movzx   edx, byte [rbx + r8]
        add     edx, r11d
        mov     [rdi + rdx * 2], ax
        inc     r11d
        jmp     .sx
.sin:   inc     r8d
        jmp     .si
.tail:  movzx   edx, byte [rbx + r13 - 1]
        movzx   eax, byte [rbp + r13 - 1]
.lt:    cmp     edx, 256
        jae     .pln
        mov     [rdi + rdx * 2], ax
        inc     edx
        jmp     .lt
.pln:   inc     r12d
        jmp     .pl
.done:  mov     r14, [rsp + FG + F_fgp]
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; fg_buf_plane(rsi = stripe buffer, edx = plane, r10 = film_grain frame)
; -> rax base of noiseStripe[ plane ] in the buffer, ecx its row stride in
; samples; leaf.  A buffer holds 34 rows of F_LW (luma) then 34 rows of
; F_CW for each chroma plane.
fg_buf_plane:
        mov     rax, rsi
        mov     ecx, [r10 + F_LW]
        test    edx, edx
        jz      .r
        imul    ecx, ecx, 34 * 2
        add     rax, rcx
        mov     ecx, [r10 + F_CW]
        cmp     edx, 1
        je      .r
        imul    ecx, ecx, 34 * 2
        add     rax, rcx
        mov     ecx, [r10 + F_CW]
.r:     ret

; fg_stripe: noiseStripe[ lumaNum ] (7.21.7.5) into buffer lumaNum & 1.
fg_stripe:
        push    rbx
        push    rbp
        push    r12
        push    r13
        FG = 8 + 4 * 8
        sub     rsp, 32
        FGS = FG + 32
        mov     eax, [rsp + FGS + F_n]
        and     eax, 1
        mov     rax, [rsp + FGS + F_buf + rax * 8]
        mov     [rsp + 0], rax                  ; buffer
        movzx   eax, word [r14 + FGP.grain_seed]
        mov     ecx, [rsp + FGS + F_yh]
        shr     ecx, 3                          ; lumaRand
        imul    edx, ecx, 37
        add     edx, 178
        and     edx, 255
        shl     edx, 8
        xor     eax, edx
        imul    edx, ecx, 173
        add     edx, 105
        and     edx, 255
        xor     eax, edx
        mov     [r15 + PPB + PP.RandomRegister], eax
        mov     dword [rsp + 8], 0              ; x (half resolution)
.x:     mov     eax, [rsp + FGS + F_w]
        inc     eax
        shr     eax, 1
        cmp     [rsp + 8], eax
        jae     .done
        movzx   ebx, byte [r14 + FGP.film_grain_block_size]
        neg     ebx
        add     ebx, 3                          ; 3 - film_grain_block_size
        mov     edi, 9
        call    fg_rand
        imul    eax, ebx
        shr     eax, 6
        mov     [rsp + 12], eax                 ; offsetY
        irp     n_, 1, 2, 3 {
        mov     edi, 1
        call    fg_rand
        }
        mov     edi, 9
        call    fg_rand
        imul    eax, ebx
        shr     eax, 6
        mov     [rsp + 16], eax                 ; offsetX
        irp     n_, 1, 2, 3 {
        mov     edi, 1
        call    fg_rand
        }
        xor     r12d, r12d                      ; plane
.pl:    cmp     r12d, [rsp + FGS + F_np]
        jae     .xn
        xor     r8d, r8d                        ; planeSubX
        xor     r9d, r9d
        test    r12d, r12d
        jz      @f
        mov     r8d, [rsp + FGS + F_subx]
        mov     r9d, [rsp + FGS + F_suby]
@@:     mov     eax, [rsp + 16]                 ; planeOffsetX
        lea     r11d, [rax + 6]
        test    r8d, r8d
        jnz     @f
        lea     r11d, [rax * 2 + 9]
@@:     mov     eax, [rsp + 12]                 ; planeOffsetY
        lea     r13d, [rax + 6]
        test    r9d, r9d
        jnz     @f
        lea     r13d, [rax * 2 + 9]
@@:     lea     rbp, [r15 + PPB + PP.LumaGrain]
        cmp     r12d, 1
        jb      @f
        lea     rbp, [r15 + PPB + PP.CbGrain]
        je      @f
        lea     rbp, [r15 + PPB + PP.CrGrain]
@@:     imul    eax, r13d, 82
        add     eax, r11d
        lea     rbp, [rbp + rax * 2]            ; &Grain[ planeOffsetY ][ planeOffsetX ]
        lea     r10, [rsp + FGS]
        mov     rsi, [rsp + 0]
        mov     edx, r12d
        call    fg_buf_plane
        mov     rdi, rax
        mov     [rsp + 20], ecx                 ; row stride (samples)
        ; column base: x * 2 (planeSubX 0) or x
        mov     eax, [rsp + 8]
        test    r8d, r8d
        jnz     @f
        add     eax, eax
@@:     lea     rdi, [rdi + rax * 2]
        mov     eax, [rsp + FGS + F_L]
        add     eax, 2
        mov     ecx, r9d
        shr     eax, cl
        mov     [rsp + 24], eax                 ; rows
        mov     eax, [rsp + FGS + F_L]
        add     eax, 2
        mov     ecx, r8d
        shr     eax, cl
        mov     [rsp + 28], eax                 ; cols
        xor     r10d, r10d                      ; i
.i:     cmp     r10d, [rsp + 24]
        jae     .pln
        xor     r11d, r11d                      ; j
.j:     cmp     r11d, [rsp + 28]
        jae     .in
        imul    eax, r10d, 82
        add     eax, r11d
        movsx   eax, word [rbp + rax * 2]       ; g
        cmp     dword [rsp + 8], 0
        je      .st
        cmp     byte [r14 + FGP.overlap_flag], 0
        je      .st
        movsx   edx, word [rdi + r11 * 2]       ; old
        test    r8d, r8d
        jnz     .sub
        cmp     r11d, 2
        jae     .st
        test    r11d, r11d
        jnz     .j1
        imul    edx, edx, 27                    ; old * 27 + g * 17
        imul    eax, eax, 17
        jmp     .bl
.j1:    imul    edx, edx, 17                    ; old * 17 + g * 27
        imul    eax, eax, 27
        jmp     .bl
.sub:   test    r11d, r11d
        jnz     .st
        imul    edx, edx, 23
        imul    eax, eax, 22
.bl:    add     eax, edx
        add     eax, 16
        sar     eax, 5
        call    fg_clip_grain
.st:    mov     [rdi + r11 * 2], ax
        inc     r11d
        jmp     .j
.in:    mov     eax, [rsp + 20]
        lea     rdi, [rdi + rax * 2]
        inc     r10d
        jmp     .i
.pln:   inc     r12d
        jmp     .pl
.xn:    mov     eax, [rsp + FGS + F_L]
        shr     eax, 1
        add     [rsp + 8], eax
        jmp     .x
.done:  add     rsp, 32
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; fg_scale(edi = plane, esi = index, ecx = bitDepth - 8) -> eax
; scale_lut( plane, index, bitDepth ) (7.21.7.5); leaf, clobbers edx, r8.
fg_scale:
        mov     eax, esi
        shr     eax, cl                         ; x
        shl     edi, 9
        lea     r8, [r15 + PPB + PP.ScalingLut + rdi]
        cmp     eax, 255
        jne     @f
        movsx   eax, word [r8 + 255 * 2]
        ret
@@:     mov     edx, eax
        shl     edx, cl
        sub     esi, edx                        ; rem
        movsx   edx, word [r8 + rax * 2 + 2]    ; end
        movsx   eax, word [r8 + rax * 2]        ; start
        sub     edx, eax
        imul    edx, esi
        test    ecx, ecx
        jz      @f
        push    rax
        mov     eax, 1
        shl     eax, cl
        shr     eax, 1
        add     edx, eax
        sar     edx, cl
        pop     rax
@@:     add     eax, edx
        ret

; fg_blend(eax = g, edx = old, r9d = weights selector: 0 = 27/17,
; 1 = 17/27, 2 = 23/22) -> eax Clip3( GrainMin, GrainMax, Round2( blend, 5 ) )
fg_blend:
        cmp     r9d, 1
        je      .b1
        ja      .b2
        imul    edx, edx, 27
        imul    eax, eax, 17
        jmp     .r
.b1:    imul    edx, edx, 17
        imul    eax, eax, 27
        jmp     .r
.b2:    imul    edx, edx, 23
        imul    eax, eax, 22
.r:     add     eax, edx
        add     eax, 16
        sar     eax, 5
        jmp     fg_clip_grain

; fg_rows: shared row set-up of the noise image (7.21.7.5) for row i of
; stripe n of a plane with vertical subsampling psy.  In: rsi = current
; stripe plane base, rdi = previous stripe plane base, ecx = row stride
; (samples), edx = i, r8d = psy, r10 = film_grain frame.  Out: rsi = noise
; row, rdi = previous stripe row to blend (0: none), r9d = blend selector.
fg_rows:
        mov     eax, edx
        imul    eax, ecx
        lea     rsi, [rsi + rax * 2]
        cmp     dword [r10 + F_n], 0
        je      .none
        cmp     byte [r14 + FGP.overlap_flag], 0
        je      .none
        test    r8d, r8d
        jnz     .sub
        cmp     edx, 2
        jae     .none
        mov     r9d, edx                        ; 27/17 for i = 0, 17/27 for i = 1
        mov     eax, [r10 + F_L]
        jmp     .prev
.sub:   test    edx, edx
        jnz     .none
        mov     r9d, 2
        mov     eax, [r10 + F_L]
        shr     eax, 1
.prev:  add     eax, edx
        imul    eax, ecx
        lea     rdi, [rdi + rax * 2]
        ret
.none:  xor     edi, edi
        ret

; fg_apply_chroma: noise image rows of stripe n for U and V and their
; blending into OutU / OutV (7.21.7.5).
A_plane         = 0
A_y             = 4
A_yend          = 8
A_cur           = 16
A_prev          = 24
A_stride        = 32            ; noise stripe row stride (samples)
A_mult          = 36            ; cb_mult - 128
A_lmult         = 40            ; cb_luma_mult - 128
A_off           = 44            ; (cb_offset - 256) << (bitDepth - 8)
A_active        = 48
A_SIZE          = 64
fg_apply_chroma:
        push    rbx
        push    rbp
        push    r12
        push    r13
        FG = 8 + 4 * 8
        sub     rsp, A_SIZE
        FGA = FG + A_SIZE
        cmp     dword [rsp + FGA + F_np], 1
        jbe     .done
        mov     dword [rsp + A_plane], 1
.pl:    mov     ebx, [rsp + A_plane]
        cmp     ebx, 3
        jae     .done
        movzx   eax, byte [r14 + FGP.num_cb_points]
        movzx   ecx, byte [r14 + FGP.cb_mult]
        movzx   edx, byte [r14 + FGP.cb_luma_mult]
        movzx   r8d, word [r14 + FGP.cb_offset]
        cmp     ebx, 1
        je      @f
        movzx   eax, byte [r14 + FGP.num_cr_points]
        movzx   ecx, byte [r14 + FGP.cr_mult]
        movzx   edx, byte [r14 + FGP.cr_luma_mult]
        movzx   r8d, word [r14 + FGP.cr_offset]
@@:     or      al, [r14 + FGP.chroma_scaling_from_luma]
        jz      .pln
        sub     ecx, 128
        mov     [rsp + A_mult], ecx
        sub     edx, 128
        mov     [rsp + A_lmult], edx
        sub     r8d, 256
        mov     ecx, [rsp + FGA + F_bd]
        sub     ecx, 8
        shl     r8d, cl
        mov     [rsp + A_off], r8d
        ; stripe planes
        lea     r10, [rsp + FGA]
        mov     eax, [rsp + FGA + F_n]
        mov     r12d, eax
        and     eax, 1
        mov     rsi, [rsp + FGA + F_buf + rax * 8]
        mov     edx, ebx
        call    fg_buf_plane
        mov     [rsp + A_cur], rax
        mov     [rsp + A_stride], ecx
        mov     eax, r12d
        inc     eax
        and     eax, 1
        mov     rsi, [rsp + FGA + F_buf + rax * 8]
        mov     edx, ebx
        call    fg_buf_plane
        mov     [rsp + A_prev], rax
        ; rows of this stripe: y0 = n * (L >> subY)
        mov     eax, [rsp + FGA + F_L]
        mov     ecx, [rsp + FGA + F_suby]
        shr     eax, cl
        imul    r12d, eax
        mov     [rsp + A_y], r12d
        add     eax, r12d
        cmp     eax, [rsp + FGA + F_ch]
        jbe     @f
        mov     eax, [rsp + FGA + F_ch]
@@:     mov     [rsp + A_yend], eax
.y:     mov     eax, [rsp + A_y]
        cmp     eax, [rsp + A_yend]
        jae     .pln
        mov     rsi, [rsp + A_cur]
        mov     rdi, [rsp + A_prev]
        mov     ecx, [rsp + A_stride]
        mov     edx, [rsp + A_y]
        mov     r12d, [rsp + FGA + F_L]
        mov     r8d, [rsp + FGA + F_suby]
        mov     r13d, ecx
        mov     ecx, r8d
        shr     r12d, cl
        imul    r12d, [rsp + FGA + F_n]
        sub     edx, r12d                       ; i
        mov     ecx, r13d
        lea     r10, [rsp + FGA]
        call    fg_rows
        mov     r12, rsi                        ; noise row
        mov     r13, rdi                        ; previous row or 0
        mov     [rsp + A_active], r9d
        ; output rows
        mov     r11, [rsp + FGA + F_out]
        mov     eax, [rsp + A_y]
        imul    eax, [r11 + AV2_FRAME.stride_uv]
        mov     rbp, [r11 + AV2_FRAME.y + rbx * 8]
        add     rbp, rax                        ; OutU / OutV row
        mov     eax, [rsp + A_y]
        mov     ecx, [rsp + FGA + F_suby]
        shl     eax, cl
        imul    eax, [r11 + AV2_FRAME.stride_y]
        mov     r11, [r11 + AV2_FRAME.y]
        add     r11, rax                        ; OutY row lumaY
        xor     ebx, ebx                        ; x
.x:     cmp     ebx, [rsp + FGA + F_cw]
        jae     .yn
        movsx   eax, word [r12 + rbx * 2]       ; g
        test    r13, r13
        jz      @f
        movsx   edx, word [r13 + rbx * 2]
        mov     r9d, [rsp + A_active]
        call    fg_blend
@@:     push    rax                             ; noise sample
        push    rax
        ; averageLuma
        mov     ecx, [rsp + 16 + FGA + F_subx]
        mov     eax, ebx
        shl     eax, cl                         ; lumaX
        movzx   edx, word [r11 + rax * 2]
        test    ecx, ecx
        jz      .avg
        inc     eax
        mov     r8d, [rsp + 16 + FGA + F_w]
        dec     r8d
        cmp     eax, r8d
        jle     @f
        mov     eax, r8d
@@:     movzx   eax, word [r11 + rax * 2]
        lea     edx, [rdx + rax + 1]
        shr     edx, 1
.avg:   movzx   esi, word [rbp + rbx * 2]       ; orig
        cmp     byte [r14 + FGP.chroma_scaling_from_luma], 0
        jne     .merged
        imul    edx, [rsp + 16 + A_lmult]
        mov     eax, esi
        imul    eax, [rsp + 16 + A_mult]
        add     edx, eax
        sar     edx, 6
        add     edx, [rsp + 16 + A_off]
        jns     @f
        xor     edx, edx
@@:     mov     ecx, [rsp + 16 + FGA + F_bd]
        mov     eax, 1
        shl     eax, cl
        dec     eax
        cmp     edx, eax
        jle     .merged
        mov     edx, eax
.merged:
        push    rsi
        mov     esi, edx
        mov     edi, [rsp + 24 + A_plane]
        mov     ecx, [rsp + 24 + FGA + F_bd]
        sub     ecx, 8
        call    fg_scale
        pop     rsi
        pop     rdx
        pop     rdx                             ; noise sample
        imul    eax, edx
        mov     ecx, [rsp + FGA + F_sshift]
        mov     edx, 1
        shl     edx, cl
        shr     edx, 1
        add     eax, edx
        sar     eax, cl
        add     eax, esi
        cmp     eax, [rsp + FGA + F_minV]
        jge     @f
        mov     eax, [rsp + FGA + F_minV]
@@:     cmp     eax, [rsp + FGA + F_maxC]
        jle     @f
        mov     eax, [rsp + FGA + F_maxC]
@@:     mov     ecx, [rsp + A_plane]
        mov     rcx, [rsp + FGA + F_dlt + rcx * 8]
        add     rcx, rbp
        mov     [rcx + rbx * 2], ax
        inc     ebx
        jmp     .x
.yn:    mov     ebx, [rsp + A_plane]
        inc     dword [rsp + A_y]
        jmp     .y
.pln:   inc     dword [rsp + A_plane]
        jmp     .pl
.done:  add     rsp, A_SIZE
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; fg_apply_luma: noise image rows of stripe n for Y and their blending
; into OutY (7.21.7.5).
fg_apply_luma:
        push    rbx
        push    rbp
        push    r12
        push    r13
        FG = 8 + 4 * 8
        sub     rsp, A_SIZE
        FGA = FG + A_SIZE
        cmp     byte [r14 + FGP.num_y_points], 0
        je      .done
        lea     r10, [rsp + FGA]
        mov     eax, [rsp + FGA + F_n]
        mov     r12d, eax
        and     eax, 1
        mov     rsi, [rsp + FGA + F_buf + rax * 8]
        xor     edx, edx
        call    fg_buf_plane
        mov     [rsp + A_cur], rax
        mov     [rsp + A_stride], ecx
        lea     eax, [r12 + 1]
        and     eax, 1
        mov     rsi, [rsp + FGA + F_buf + rax * 8]
        xor     edx, edx
        call    fg_buf_plane
        mov     [rsp + A_prev], rax
        mov     eax, [rsp + FGA + F_L]
        imul    r12d, eax
        mov     [rsp + A_y], r12d
        add     eax, r12d
        cmp     eax, [rsp + FGA + F_h]
        jbe     @f
        mov     eax, [rsp + FGA + F_h]
@@:     mov     [rsp + A_yend], eax
.y:     mov     eax, [rsp + A_y]
        cmp     eax, [rsp + A_yend]
        jae     .done
        mov     rsi, [rsp + A_cur]
        mov     rdi, [rsp + A_prev]
        mov     ecx, [rsp + A_stride]
        mov     edx, [rsp + FGA + F_L]
        imul    edx, [rsp + FGA + F_n]
        neg     edx
        add     edx, [rsp + A_y]                ; i
        xor     r8d, r8d
        lea     r10, [rsp + FGA]
        call    fg_rows
        mov     r12, rsi
        mov     r13, rdi
        mov     [rsp + A_active], r9d
        mov     r11, [rsp + FGA + F_out]
        mov     eax, [rsp + A_y]
        imul    eax, [r11 + AV2_FRAME.stride_y]
        mov     rbp, [r11 + AV2_FRAME.y]
        add     rbp, rax
        xor     ebx, ebx
.x:     cmp     ebx, [rsp + FGA + F_w]
        jae     .yn
        movsx   eax, word [r12 + rbx * 2]
        test    r13, r13
        jz      @f
        movsx   edx, word [r13 + rbx * 2]
        mov     r9d, [rsp + A_active]
        call    fg_blend
@@:     mov     r11d, eax                       ; noise sample
        xor     edi, edi
        movzx   esi, word [rbp + rbx * 2]       ; orig
        mov     ecx, [rsp + FGA + F_bd]
        sub     ecx, 8
        call    fg_scale
        imul    eax, r11d
        mov     ecx, [rsp + FGA + F_sshift]
        mov     edx, 1
        shl     edx, cl
        shr     edx, 1
        add     eax, edx
        sar     eax, cl
        movzx   edx, word [rbp + rbx * 2]
        add     eax, edx
        cmp     eax, [rsp + FGA + F_minV]
        jge     @f
        mov     eax, [rsp + FGA + F_minV]
@@:     cmp     eax, [rsp + FGA + F_maxL]
        jle     @f
        mov     eax, [rsp + FGA + F_maxL]
@@:     mov     rcx, [rsp + FGA + F_dlt]
        add     rcx, rbp
        mov     [rcx + rbx * 2], ax
        inc     ebx
        jmp     .x
.yn:    inc     dword [rsp + A_y]
        jmp     .y
.done:  add     rsp, A_SIZE
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

section '.text.av2_post_work' executable

; av2_post_work_bytes(edi = plane_w, esi = plane_h, edx = mi_stride) -> rax:
; bytes of AV2D.post_lines for the frame-pool geometry (av2_headers.asm
; layout / av2_dec_init).  The larger of the filter line buffers (layout
; below, set by av2_post_setup) and the two film grain stripe buffers of
; 34 rows x (LW + 2 * CW) u16, LW, CW <= plane_w + 48 (film_grain).  Leaf;
; clobbers rcx, rdx (r11 is preserved for layout).  Own section: the
; av2_headers.asm layout needs it without the filters (av2_headers_test
; links with --gc-sections).
av2_post_work_bytes:
        mov     eax, esi
        shr     eax, 2
        imul    edx, eax                        ; dmap u8 [ plane_h >> 2 ][ mi_stride ]
        add     eax, PL_LPF_EXTRA               ; lpf rows per plane
        mov     ecx, edi
        imul    rax, rcx
        shl     rax, 2                          ; luma 2 * plane_w + U + V
        add     rax, rdx
        lea     ecx, [rsi + rsi * 2]
        lea     rax, [rax + rcx * 2]            ; bmap u16 [ 3 ][ plane_h ]
        lea     ecx, [rdi + 48]
        lea     ecx, [rcx + rcx * 2]
        imul    rcx, rcx, 2 * 34 * 2
        cmp     rax, rcx
        cmovb   rax, rcx
        ret


; ===========================================================================
; tables
; ===========================================================================
section '.rodata' align 16

; Ccso_Pos[ 7 ][ 2 ] (7.19.1) {dy, dx}, i8
ccso_pos:
        db      -1, 0,  0, -1,  -1, -1,  -1, 1,  -1, -2,  1, -2,  0, 2

; Window form of a tap list: per tap the byte offset of sample (y + dy,
; x + dx) from (y, x) in a PP_WIN_S-dword row window, and the coefficient
; index.
macro win_taps [dy, dx, idx] {
forward
        dd      ((dy) * PP_WIN_S + (dx)) * 4, idx
}

; Wiener_Ns_Config_Y[ WIENER_NS_TAPS_Y ][ 3 ] (7.20.3) {dy, dx, idx}
align 4
ns_cfg_y:
        win_taps 1, 0, 0,  -1, 0, 0,  0, 1, 1,  0, -1, 1,  2, 0, 2, \
                 -2, 0, 2,  0, 2, 3,  0, -2, 3,  1, 1, 4,  -1, -1, 4, \
                 -1, 1, 5,  1, -1, 5,  2, 1, 6,  -2, -1, 6,  2, -1, 7, \
                 -2, 1, 7,  1, 2, 8,  -1, -2, 8,  1, -2, 9,  -1, 2, 9, \
                 3, 0, 10,  -3, 0, 10,  0, 3, 11,  0, -3, 11, \
                 4, 0, 12,  -4, 0, 12,  0, 4, 13,  0, -4, 13,  3, 3, 14, \
                 -3, -3, 14,  3, -3, 15,  -3, 3, 15
assert ($ - ns_cfg_y) = WIENER_NS_TAPS_Y * 8

; Wiener_Ns_Config_Uv[ WIENER_NS_TAPS_UV ][ 3 ] (7.20.3)
align 4
ns_cfg_uv:
        win_taps 1, 0, 0,  -1, 0, 0,  0, 1, 1,  0, -1, 1, \
                 1, 1, 2,  -1, -1, 2,  -1, 1, 3,  1, -1, 3, \
                 2, 0, 4,  -2, 0, 4,  0, 2, 5,  0, -2, 5
assert ($ - ns_cfg_uv) = WIENER_NS_TAPS_UV * 8

; Pc_Wiener_Config[ PC_WIENER_TAPS ][ 2 ] (7.20.4) {dy, dx} as window byte
; offsets
macro win_offs [dy, dx] {
forward
        dd      ((dy) * PP_WIN_S + (dx)) * 4
}
align 4
pc_cfg:
        win_offs 1, 0,  -1, 0,  0, 1,  0, -1,  2, 0, \
                 -2, 0,  0, 2,  0, -2,  1, 1,  -1, -1, \
                 -1, 1,  1, -1,  2, 1,  -2, -1,  2, -1, \
                 -2, 1,  1, 2,  -1, -2,  1, -2,  -1, 2, \
                 3, 0,  -3, 0,  0, 3,  0, -3,  0, 0
assert ($ - pc_cfg) = PC_WIENER_TAPS * 4

; Gdf_Coords[ 18 ][ 2 ] (7.20.5) {dy, dx} as window byte offsets
align 4
gdf_cfg:
        win_offs 6, 0,  5, 0,  4, 0,  3, 0, \
                 2, 1,  2, 0,  2, -1, \
                 1, 2,  1, 1,  1, 0,  1, -1,  1, -2, \
                 0, 6,  0, 5,  0, 4,  0, 3,  0, 2,  0, 1
assert ($ - gdf_cfg) = 18 * 4

; Pc_Wiener_Normalizer[ PC_WIENER_NUM_FEATURES + 1 ] (7.20.4), u16
align 2
pc_wiener_normalizer:
        dw      0, 3739, 3273, 3074, 7

; Mode_Weights[ PC_WIENER_NUM_FEATURES ][ 3 ], Mode_Offsets (7.20.4), i32
align 4
mode_weights:
        dd      -527, 15325, 321
        dd      26436, -17705, 17905
        dd      366, -147, -194
        dd      202, -267, -179
mode_offsets:
        dd      -547, -21565, -573, -680

; Wiener_Filters_420[ 2 ][ 2 ][ 2 ] (7.20.3), u8
wiener_filters_420:
        db      1, 1, 1, 1
        db      2, 0, 2, 0

include 'lib/media/av2_post_tables.inc'
