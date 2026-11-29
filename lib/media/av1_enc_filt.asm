; av1_enc_filt.asm - AV1 encoder in-loop filter search: loop filter levels,
; CDEF strengths and loop restoration units.
;
; Part of the encoder (lib/media/av1_enc.asm header; layout
; av1_enc_priv.inc).  r15 = AV1D context of the encoder; E at ENC.
;
;   After the decision pass, with AV1D.cur holding the unfiltered
;   reconstruction and AV1D.mi the decision MI, the search chooses the
;   frame's loop_filter_level[0..3], CDEF parameters (cdef_damping,
;   cdef_bits, strengths, cdef_idx per 64x64) and loop restoration (types,
;   unit size, per-unit filters); stores them in E (header writer,
;   bitstream writer) and in the AV1D fields the frame header parse would
;   have set from those bits (loop_filter_level, loop_filter_sharpness = 0,
;   loop_filter_delta_enabled = 0, CdefDamping, cdef_bits, cdef_*_strength
;   with secondary 3 -> 4, FrameRestorationType, LoopRestorationSize,
;   UsesLr, usesChromaLr, and the LRU records the tile syntax will carry),
;   and applies each filter in place as soon as it is chosen, through the
;   decoder's own stages (av1_post.asm stage entries): AV1D.cur leaves as
;   the post-filtered frame (7.4 steps 1-5; the encoder uses no superres),
;   which av1_frame_end takes as is.  The search is five job-graph steps
;   (av1_enc.asm build_graph); the serial ones run on the main context:
;   av1e_filter_begin() -> eax       serial: loop filter search, deblocking
;   av1e_cdef_measure(edi = fb) -> eax   one 64x64 block's CDEF candidates
;   av1e_filter_mid() -> eax         serial: CDEF choice and filtering,
;                                    restoration setup and unfiltered SSE
;   av1e_lr_trial(edi = plane, esi = k) -> eax   one restoration candidate
;                                    over the plane (LRU records and line
;                                    buffers of the context at r15)
;   av1e_filter_end() -> eax         serial: restoration choice, filtering
;   Measurements write disjoint E.cdef_sse / E.lr_sse entries; the greedy
;   selections read them all afterwards, so any schedule chooses alike.
;
; Trials are local and exact: every candidate is measured with the
; decoder's own filter code on the samples it would produce, scored by SSE
; against the source over the visible area, without frame copies.
;   Loop filter (7.14): the plane is streamed through a band of
;     64 + 2 * FILT_MARGIN rows (E.band, pool plane stride) per 64-row
;     superblock row: the band keeps the 2 * FILT_MARGIN rows around the
;     previous boundary, takes the next rows from the unfiltered frame,
;     runs the vertical-edge pass on the new rows (av1_post_lf_rows) and the
;     horizontal-edge pass on the superblock row's edges, and scores the
;     rows no later edge can change.  An edge reads at most 7 and changes
;     at most 6 samples on either side (7.14.6: the 16-wide filter), and an
;     edge's vertical-pass inputs are complete once FILT_MARGIN = 8 rows
;     below it are filtered, so each edge sees exactly the samples of the
;     whole-frame order (all vertical edges, then all horizontal edges) and
;     every sample is filtered once (the row streaming of libaom's / dav1d's
;     superblock-row loop filter).  Search: libaom's search_filter_level
;     (av1/encoder/picklpf.c): start at filt_mid = clamp(base_q_idx / 4, 0,
;     63), step = mid < 16 ? 4 : mid / 4, testing mid - step and mid + step
;     (the higher level only when it wins by the bias (err >> (15 - mid /
;     8)) * step), moving to the better level or halving the step.  Luma
;     (both directions, levels [0] = [1]) first, then U ([2]) and V ([3])
;     with the luma level fixed (chroma levels are coded only when a luma
;     level is nonzero, 5.9.11).  The chosen levels then filter AV1D.cur in
;     place (av1_post_loop_filter).
;   CDEF (7.15): damping 3 + (base_q_idx >> 6) (libaom av1/encoder/
;     pickcdef.c); for every 64x64 block that carries cdef_idx and each of
;     the CDEF_NCAND (primary, secondary) pairs, av1_cdef_block filters the
;     block's 8x8 blocks out of place from the deblocked frame into an
;     8-row line buffer (E.band) whose SSE is accumulated per block (luma,
;     chroma).  For cdef_bits 0..3 a greedy selection (libaom
;     joint_strength_search_dual) picks 2^bits (luma, chroma) preset pairs
;     minimising the summed per-block minimum, and the cdef_bits of least J
;     (SSE plus the rate of the cdef_idx literals and the strength syntax)
;     wins.  64x64 blocks whose blocks are all skip carry no cdef_idx
;     (5.11.56) and are not filtered.  With loop restoration searched, the
;     stripe boundary rows are saved first (av1_post_lpf_save); then
;     av1_post_cdef filters AV1D.cur in place.
;   Loop restoration (7.17): unit size 128 (frames up to 352x288 luma
;     samples) or 256 (libaom's choice), chroma units half (lr_uv_shift =
;     1); per plane each of the LR_NCAND unit filters (3 symmetric Wiener
;     filters with the outer tap 0, valid for chroma too, and 3 self-guided
;     parameter sets with the spec's mid projection coefficients) is
;     applied to every unit one block row at a time into the decoder's line
;     buffer (av1_post_lr_row) and scored per unit; each unit keeps
;     RESTORE_NONE or the candidate of least J (SSE plus an approximate
;     syntax rate); the plane's FrameRestorationType is the smallest type
;     covering the unit choices (WIENER, SGRPROJ or SWITCHABLE).  Then
;     av1_post_lr restores AV1D.cur in place.
; Work memory: E.band (one band per plane; a participant's clone has
; CDEF_BAND_ROWS-row CDEF buffers there), the CBB record and a 16 x 16 skip
; map on the stack.  Cost per loop filter trial: one pass of the filter
; over one plane plus 1.25 (luma) / 1.5 (chroma) plane copies into a
; cache-resident band; per CDEF candidate: the CDEF of the coded 64x64
; blocks; per restoration candidate: the restoration of the frame.

format ELF64
use64

include 'lib/media/av1_entropy.inc'
include 'lib/media/av1_dec.inc'
include 'lib/media/av1_coeffs.inc'
include 'lib/media/av1_enc_priv.inc'
virtual at 0
include 'lib/media/av1_cdef.inc'
end virtual

public av1e_filter_begin
public av1e_cdef_measure
public av1e_filter_mid
public av1e_lr_trial
public av1e_filter_end

extrn av1_post_setup
extrn av1_post_loop_filter
extrn av1_post_lf_begin
extrn av1_post_lf_rows
extrn av1_post_lpf_save
extrn av1_post_cdef
extrn av1_post_lr
extrn av1_post_lr_plane
extrn av1_post_lr_row
extrn av1e_vis_sse
extrn av1e_vis_sse_at

LF_PLANE_LUMA = 0

section '.rodata' align 16
; CDEF candidates: primary strength (0..15) * 4 + secondary code (0..3)
cdef_cands:
        db 0*4+2, 1*4+1, 2*4+0, 2*4+2
        db 3*4+1, 4*4+1, 6*4+2, 9*4+1
assert $ - cdef_cands = CDEF_NCAND
; Loop restoration candidates: type, sgr set, wiener taps 1 and 2 (tap 0 = 0)
; or sgr xqd[0], xqd[1] (derived per 5.11.58 for sets with a zero radius).
lr_cands:
        db RESTORE_WIENER, 0, -2, 16
        db RESTORE_WIENER, 0, -4, 24
        db RESTORE_WIENER, 0, -7, 15
        db RESTORE_SGRPROJ, 0, -32, 31
        db RESTORE_SGRPROJ, 5, -32, 31
        db RESTORE_SGRPROJ, 11, 0, 31
assert ($ - lr_cands) / 4 = LR_NCAND
; approximate unit syntax rate in bits: NONE, WIENER, SGRPROJ
lr_rate_bits:
        dd 1, 22, 16

section '.text' executable

; ------------------------------------------------------------------ helpers
; rdcost(rax = q9 rate, rdx = SSE) -> rax.  Leaf.
rdcost:
        imul    rax, [ENC + E.rdmult]
        add     rax, 256
        shr     rax, 9
        imul    rdx, [ENC + E.dw]
        add     rax, rdx
        ret

; set_lf(): AV1D loop filter fields from E.lf_level (sharpness 0, no
; deltas).  Leaf.
set_lf:
        xor     eax, eax
        mov     [r15 + AV1D.loop_filter_sharpness], eax
        mov     [r15 + AV1D.loop_filter_delta_enabled], eax
        mov     ecx, 3
.lf:
        mov     eax, [ENC + E.lf_level + rcx * 4]
        mov     [r15 + AV1D.loop_filter_level + rcx * 4], eax
        dec     ecx
        jns     .lf
        ret

; set_post(edi = with cdef, esi = with lr): AV1D filter fields from E
; (loop filter levels, CDEF parameters / cdef_idx, loop restoration) or off.
set_post:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     ebx, edi
        mov     r12d, esi
        call    set_lf
        ; CDEF
        xor     eax, eax
        mov     dword [r15 + AV1D.CdefDamping], 3
        mov     [r15 + AV1D.cdef_bits], eax
        mov     qword [r15 + AV1D.cdef_y_pri_strength], rax
        mov     qword [r15 + AV1D.cdef_y_sec_strength], rax
        mov     qword [r15 + AV1D.cdef_uv_pri_strength], rax
        mov     qword [r15 + AV1D.cdef_uv_sec_strength], rax
        test    ebx, ebx
        jz      .cdef_idx
        mov     eax, [ENC + E.cdef_damping]
        mov     [r15 + AV1D.CdefDamping], eax
        mov     eax, [ENC + E.cdef_bits]
        mov     [r15 + AV1D.cdef_bits], eax
        xor     ecx, ecx
.cs:
        movzx   eax, byte [ENC + E.cdef_y + rcx]
        call    store_strength
        mov     [r15 + AV1D.cdef_y_pri_strength + rcx], al
        mov     [r15 + AV1D.cdef_y_sec_strength + rcx], dl
        movzx   eax, byte [ENC + E.cdef_uv + rcx]
        call    store_strength
        mov     [r15 + AV1D.cdef_uv_pri_strength + rcx], al
        mov     [r15 + AV1D.cdef_uv_sec_strength + rcx], dl
        inc     ecx
        cmp     ecx, 8
        jb      .cs
.cdef_idx:
        ; cdef_idx per 64x64: the chosen index, -1 without CDEF / all skip
        xor     r8d, r8d                        ; fb row
.cr:
        cmp     r8d, [ENC + E.fb_rows]
        jae     .lr
        xor     r9d, r9d
.cc:
        cmp     r9d, [ENC + E.fb_cols]
        jae     .crn
        mov     eax, r8d
        imul    eax, [ENC + E.fb_cols]
        add     eax, r9d
        mov     rdx, [ENC + E.cdef_fb]
        movsx   edx, byte [rdx + rax]
        test    ebx, ebx
        jnz     .ci
        mov     edx, -1
.ci:
        mov     eax, r8d
        imul    eax, [r15 + AV1D.cdef_stride]
        add     eax, r9d
        add     rax, [r15 + AV1D.cdef_idx]
        mov     [rax], dl
        inc     r9d
        jmp     .cc
.crn:
        inc     r8d
        jmp     .cr
.lr:
        xor     eax, eax
        mov     [r15 + AV1D.UsesLr], eax
        mov     [r15 + AV1D.usesChromaLr], eax
        xor     ecx, ecx
.lrp:
        xor     eax, eax
        test    r12d, r12d
        jz      .lrt
        mov     eax, [ENC + E.lr_type + rcx * 4]
.lrt:
        mov     [r15 + AV1D.FrameRestorationType + rcx * 4], eax
        test    eax, eax
        jz      .lrn
        mov     dword [r15 + AV1D.UsesLr], 1
        test    ecx, ecx
        jz      .lrn
        mov     dword [r15 + AV1D.usesChromaLr], 1
.lrn:
        inc     ecx
        cmp     ecx, 3
        jb      .lrp
        call    lr_sizes
        add     rsp, 8
        pop     r12
        pop     rbx
        ret

; store_strength(eax = pri * 4 + sec code) -> al = pri, dl = sec (3 -> 4).
store_strength:
        mov     edx, eax
        and     edx, 3
        cmp     edx, 3
        jne     .s
        inc     edx
.s:
        shr     eax, 2
        ret

; lr_sizes(): LoopRestorationSize from E.lr_shift / E.lr_uv_shift (5.9.20).
lr_sizes:
        mov     ecx, 2
        sub     ecx, [ENC + E.lr_shift]
        mov     eax, RESTORATION_TILESIZE_MAX
        shr     eax, cl
        mov     [r15 + AV1D.LoopRestorationSize], eax
        mov     ecx, [ENC + E.lr_uv_shift]
        shr     eax, cl
        mov     [r15 + AV1D.LoopRestorationSize + 4], eax
        mov     [r15 + AV1D.LoopRestorationSize + 8], eax
        ret

; ============================================================ entries
; filters_off() -> eax = 1 when no filter is coded (lossless, or no filter
; flag): the off values, nothing to search or apply; else 0.  Leaf.
filters_off:
        mov     eax, 1
        cmp     dword [ENC + E.lossless], 0
        jne     .d
        test    dword [ENC + E.flags], AV1_ENC_DEBLOCK or AV1_ENC_CDEF or AV1_ENC_LR
        jz      .d
        xor     eax, eax
.d:     ret

av1e_filter_begin:
        push    rbx
        xor     eax, eax
        mov     [ENC + E.lf_level], eax
        mov     [ENC + E.lf_level + 4], eax
        mov     [ENC + E.lf_level + 8], eax
        mov     [ENC + E.lf_level + 12], eax
        mov     [ENC + E.cdef_bits], eax
        mov     qword [ENC + E.cdef_y], rax
        mov     qword [ENC + E.cdef_uv], rax
        mov     [ENC + E.lr_type], eax
        mov     [ENC + E.lr_type + 4], eax
        mov     [ENC + E.lr_type + 8], eax
        mov     dword [ENC + E.lr_uv_shift], 0
        mov     dword [ENC + E.lr_shift], 0
        mov     eax, [r15 + AV1D.base_q_idx]
        shr     eax, 6
        add     eax, 3
        mov     [ENC + E.cdef_damping], eax
        call    cdef_fb_map                     ; 0 / -1 per 64x64
        call    filters_off
        test    eax, eax
        jnz     .off
        test    dword [ENC + E.flags], AV1_ENC_DEBLOCK
        jz      .deblock
        call    lf_search
        test    eax, eax
        jnz     .out
.deblock:
        ; 7.4 step 1 with the chosen levels, in place
        xor     edi, edi
        xor     esi, esi
        call    set_post
        call    av1_post_setup
        mov     eax, [r15 + AV1D.loop_filter_level]
        or      eax, [r15 + AV1D.loop_filter_level + 4]
        jz      .out
        call    av1_post_loop_filter
        jmp     .out
.off:
        ; no filter is coded: the off values, nothing to apply
        mov     edi, 1
        mov     esi, 1
        call    set_post
        xor     eax, eax
.out:
        pop     rbx
        ret

av1e_filter_mid:
        push    rbx
        call    filters_off
        test    eax, eax
        jnz     .none
        cmp     dword [ENC + E.cdef_on], 0
        je      .cdef_apply
        call    cdef_select
        test    eax, eax
        jnz     .out
.cdef_apply:
        ; step 2 with the chosen CDEF, in place; the restoration trials read
        ; the stripe boundary rows of the deblocked frame
        mov     edi, 1
        xor     esi, esi
        call    set_post
        cmp     dword [ENC + E.lr_on], 0
        je      .cdef_run
        call    lr_prepare
        call    av1_post_lpf_save
.cdef_run:
        call    av1_post_cdef
        test    eax, eax
        jnz     .out
        cmp     dword [ENC + E.lr_on], 0
        je      .out
        call    lr_measure
.none:
        xor     eax, eax
.out:
        pop     rbx
        ret

av1e_filter_end:
        push    rbx
        call    filters_off
        test    eax, eax
        jnz     .none
        cmp     dword [ENC + E.lr_on], 0
        je      .out
        call    lr_choose
        ; step 5 with the chosen units, in place
        mov     edi, 1
        mov     esi, 1
        call    set_post
        call    av1_post_lr
        jmp     .out
.none:
        xor     eax, eax
.out:
        pop     rbx
        ret

; av1e_lr_trial(edi = plane, esi = candidate k): E.lr_sse[plane][unit][k + 1]
; of the plane restored with candidate k on every unit (lr_trial).
av1e_lr_trial:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     ebx, edi
        mov     ebp, esi
        call    lr_plane_units
        mov     edi, ebx
        mov     esi, ebp
        call    set_lr_units
        mov     edi, ebx
        mov     esi, ebp
        call    lr_trial
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; cdef_fb_map(): E.cdef_fb[fb] = 0 when some block of the 64x64 has
; skip == 0 (it will carry cdef_idx), else -1.
cdef_fb_map:
        push    rbx
        push    r12
        push    r13
        xor     r8d, r8d                        ; MI row
.row:
        cmp     r8d, [r15 + AV1D.MiRows]
        jae     .done
        xor     r9d, r9d
.col:
        cmp     r9d, [r15 + AV1D.MiCols]
        jae     .rn
        mov     eax, r8d
        shr     eax, 4
        imul    eax, [ENC + E.fb_cols]
        mov     ecx, r9d
        shr     ecx, 4
        add     eax, ecx
        mov     rdx, [ENC + E.cdef_fb]
        test    r9d, 15
        jnz     .t
        test    r8d, 15
        jnz     .t
        mov     byte [rdx + rax], -1            ; first MI of the 64x64
.t:
        mov     ecx, r8d
        imul    ecx, [r15 + AV1D.mi_stride]
        add     ecx, r9d
        shl     rcx, 5
        add     rcx, [r15 + AV1D.mi]
        cmp     byte [rcx + MI.skip], 0
        jne     .n
        mov     byte [rdx + rax], 0
.n:
        inc     r9d
        jmp     .col
.rn:
        inc     r8d
        jmp     .row
.done:
        pop     r13
        pop     r12
        pop     rbx
        ret

; ============================================================ loop filter
; lf_plane_sse(edi = plane) -> rax: SSE of the visible plane after the loop
; filter with the AV1D levels (set_lf), the unfiltered AV1D.cur left as is;
; -1 on a filter error.  The plane streams through E.band (file header).
B_PLANE  = 0
B_SUB    = 4            ; subsampling_y of the plane
B_SP     = 8            ; superblock rows in the plane
B_HP     = 12           ; plane rows inside MiRows
B_Y0     = 16           ; first row of the band's superblock row
B_FIN    = 20           ; rows below are scored
B_NEW    = 24           ; first row the band takes from the frame
B_END    = 28
B_BASE   = 32           ; band base biased onto plane rows
B_SUM    = 40
B_FRAME  = 48
lf_plane_sse:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, B_FRAME
        mov     rbp, rsp
        mov     ebx, edi
        mov     [rbp + B_PLANE], edi
        ; a plane whose levels are zero is not filtered (7.14.1, 7.14.4)
        test    ebx, ebx
        jnz     .lv_uv
        mov     eax, [r15 + AV1D.loop_filter_level]
        or      eax, [r15 + AV1D.loop_filter_level + 4]
        jmp     .lv
.lv_uv:
        mov     eax, [r15 + AV1D.loop_filter_level + 4 + rbx * 4]
.lv:
        test    eax, eax
        jnz     .filtered
        mov     edi, ebx
        xor     esi, esi
        xor     edx, edx
        mov     ecx, [ENC + E.vw + rbx * 4]
        mov     r8d, [ENC + E.vh + rbx * 4]
        call    av1e_vis_sse
        jmp     .out
.filtered:
        call    av1_post_setup
        call    av1_post_lf_begin
        xor     ecx, ecx
        test    ebx, ebx
        jz      .sub
        mov     ecx, [r15 + AV1D.subsampling_y]
.sub:
        mov     [rbp + B_SUB], ecx
        mov     eax, 64
        shr     eax, cl
        mov     [rbp + B_SP], eax
        mov     eax, [r15 + AV1D.MiRows]
        shl     eax, MI_SIZE_LOG2
        shr     eax, cl
        mov     [rbp + B_HP], eax
        xor     eax, eax
        mov     [rbp + B_Y0], eax
        mov     [rbp + B_FIN], eax
        mov     [rbp + B_SUM], rax
        mov     r13d, [ENC + E.fstride + rbx * 4]       ; stride bytes
.band:
        mov     eax, [rbp + B_Y0]
        cmp     eax, [rbp + B_HP]
        jae     .done
        ; band row 0 = plane row y0 - FILT_MARGIN
        mov     r12, [ENC + E.band + rbx * 8]
        sub     eax, FILT_MARGIN
        movsxd  rax, eax
        imul    rax, r13
        mov     r14, r12
        sub     r14, rax
        mov     [rbp + B_BASE], r14
        xor     ecx, ecx
        cmp     dword [rbp + B_Y0], 0
        je      .new
        ; keep rows y0 - FILT_MARGIN .. y0 + FILT_MARGIN - 1 (band rows SP ..)
        mov     eax, [rbp + B_SP]
        imul    rax, r13
        lea     rsi, [r12 + rax]
        mov     rdi, r12
        mov     ecx, 2 * FILT_MARGIN
        imul    rcx, r13
        shr     rcx, 3
        rep     movsq
        mov     ecx, [rbp + B_Y0]
        add     ecx, FILT_MARGIN
.new:
        mov     [rbp + B_NEW], ecx
        ; rows new .. Min(y0 + SP + FILT_MARGIN, plane rows) - 1 of AV1D.cur
        mov     eax, [rbp + B_Y0]
        add     eax, [rbp + B_SP]
        add     eax, FILT_MARGIN
        mov     edx, [ENC + E.frows + rbx * 4]
        cmp     eax, edx
        cmova   eax, edx
        mov     [rbp + B_END], eax
        sub     eax, ecx
        jbe     .vert
        imul    rax, r13
        mov     rdx, rcx
        imul    rdx, r13
        mov     rsi, [r15 + AV1D.cur]
        mov     rsi, [rsi + FR.y + rbx * 8]
        add     rsi, rdx
        lea     rdi, [r14 + rdx]
        mov     rcx, rax
        shr     rcx, 3
        rep     movsq
.vert:
        ; vertical edges of the new rows (MI rows of plane rows new .. y0 +
        ; SP + FILT_MARGIN - 1)
        mov     ecx, [rbp + B_SUB]
        mov     edx, [rbp + B_NEW]
        shl     edx, cl
        shr     edx, MI_SIZE_LOG2
        mov     eax, [rbp + B_Y0]
        add     eax, [rbp + B_SP]
        add     eax, FILT_MARGIN
        shl     eax, cl
        shr     eax, MI_SIZE_LOG2
        mov     ecx, [r15 + AV1D.MiRows]
        cmp     eax, ecx
        cmovb   ecx, eax
        mov     edi, ebx
        xor     esi, esi
        mov     r8, r14
        call    av1_post_lf_rows
        test    eax, eax
        jnz     .err
        ; horizontal edges of the superblock row
        mov     ecx, [rbp + B_SUB]
        mov     edx, [rbp + B_Y0]
        shl     edx, cl
        shr     edx, MI_SIZE_LOG2
        lea     eax, [rdx + 16]
        mov     ecx, [r15 + AV1D.MiRows]
        cmp     eax, ecx
        cmovb   ecx, eax
        mov     edi, ebx
        mov     esi, 1
        mov     r8, r14
        call    av1_post_lf_rows
        test    eax, eax
        jnz     .err
        ; rows no later edge changes: below y0 + SP - FILT_MARGIN, all rows
        ; after the last superblock row
        mov     eax, [rbp + B_Y0]
        add     eax, [rbp + B_SP]
        mov     edx, eax
        sub     edx, FILT_MARGIN
        cmp     eax, [rbp + B_HP]
        cmovae  edx, [rbp + B_HP]
        mov     r12d, edx                       ; new FIN
        mov     edi, ebx
        xor     esi, esi
        mov     edx, [rbp + B_FIN]
        mov     ecx, [ENC + E.vw + rbx * 4]
        mov     r8d, r12d
        sub     r8d, edx
        mov     r9, r14
        call    av1e_vis_sse_at
        add     [rbp + B_SUM], rax
        mov     [rbp + B_FIN], r12d
        mov     eax, [rbp + B_SP]
        add     [rbp + B_Y0], eax
        jmp     .band
.done:
        mov     rax, [rbp + B_SUM]
        jmp     .out
.err:
        mov     rax, -1
.out:
        add     rsp, B_FRAME
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; lf_eval(edi = group 0 luma / 1 U / 2 V, esi = level) -> rax = SSE of the
; group's plane after the loop filter, -1 on error.
lf_eval:
        push    rbx
        sub     rsp, 16
        mov     ebx, edi
        ; levels of this trial in E.lf_level (lf_group keeps the chosen ones)
        test    ebx, ebx
        jnz     .ch
        mov     [ENC + E.lf_level], esi
        mov     [ENC + E.lf_level + 4], esi
        jmp     .run
.ch:
        mov     [ENC + E.lf_level + 4 + rbx * 4], esi
.run:
        call    set_lf
        mov     edi, ebx
        call    lf_plane_sse
        add     rsp, 16
        pop     rbx
        ret

; lf_group(edi = group) -> eax status: search_filter_level for the group.
G_GROUP = 0
G_MID   = 4
G_STEP  = 8
G_DIR   = 12
G_BEST  = 16
G_BERR  = 24
G_FRAME = 32
lf_group:
        push    rbx
        push    rbp
        push    r12
        sub     rsp, G_FRAME
        mov     rbp, rsp
        mov     [rbp + G_GROUP], edi
        mov     eax, [r15 + AV1D.base_q_idx]
        shr     eax, 2
        cmp     eax, MAX_LOOP_FILTER
        jbe     .m
        mov     eax, MAX_LOOP_FILTER
.m:
        mov     [rbp + G_MID], eax
        mov     [rbp + G_BEST], eax
        mov     ecx, 4
        cmp     eax, 16
        jb      .st
        mov     ecx, eax
        shr     ecx, 2
.st:
        mov     [rbp + G_STEP], ecx
        mov     dword [rbp + G_DIR], 0
        mov     edi, [rbp + G_GROUP]
        mov     esi, eax
        call    lf_eval
        cmp     rax, -1
        je      .err
        mov     [rbp + G_BERR], rax
.loop:
        cmp     dword [rbp + G_STEP], 0
        je      .done
        ; bias = (best_err >> (15 - mid / 8)) * step
        mov     ecx, [rbp + G_MID]
        shr     ecx, 3
        neg     ecx
        add     ecx, 15
        mov     r12, [rbp + G_BERR]
        shr     r12, cl
        mov     eax, [rbp + G_STEP]
        imul    r12, rax                        ; bias
        cmp     dword [rbp + G_DIR], 0
        jg      .high
        mov     ebx, [rbp + G_MID]
        sub     ebx, [rbp + G_STEP]
        jns     .lo
        xor     ebx, ebx
.lo:
        cmp     ebx, [rbp + G_MID]
        je      .high
        mov     edi, [rbp + G_GROUP]
        mov     esi, ebx
        call    lf_eval
        cmp     rax, -1
        je      .err
        cmp     rax, [rbp + G_BERR]
        jae     .high
        mov     [rbp + G_BERR], rax
        mov     [rbp + G_BEST], ebx
.high:
        cmp     dword [rbp + G_DIR], 0
        jl      .move
        mov     ebx, [rbp + G_MID]
        add     ebx, [rbp + G_STEP]
        cmp     ebx, MAX_LOOP_FILTER
        jbe     .hi
        mov     ebx, MAX_LOOP_FILTER
.hi:
        cmp     ebx, [rbp + G_MID]
        je      .move
        mov     edi, [rbp + G_GROUP]
        mov     esi, ebx
        call    lf_eval
        cmp     rax, -1
        je      .err
        mov     rcx, [rbp + G_BERR]
        sub     rcx, r12
        jb      .move                           ; bias exceeds the error
        cmp     rax, rcx
        jae     .move
        mov     [rbp + G_BERR], rax
        mov     [rbp + G_BEST], ebx
.move:
        mov     eax, [rbp + G_BEST]
        cmp     eax, [rbp + G_MID]
        jne     .moved
        shr     dword [rbp + G_STEP], 1
        mov     dword [rbp + G_DIR], 0
        jmp     .loop
.moved:
        mov     ecx, 1
        mov     edx, -1
        cmovb   ecx, edx
        mov     [rbp + G_DIR], ecx
        mov     [rbp + G_MID], eax
        jmp     .loop
.done:
        ; keep the chosen level in E.lf_level
        mov     ebx, [rbp + G_GROUP]
        mov     eax, [rbp + G_BEST]
        test    ebx, ebx
        jnz     .dc
        mov     [ENC + E.lf_level], eax
        mov     [ENC + E.lf_level + 4], eax
        jmp     .ok
.dc:
        mov     [ENC + E.lf_level + 4 + rbx * 4], eax
.ok:
        xor     eax, eax
        jmp     .out
.err:
        mov     eax, AV1_EINVAL
.out:
        add     rsp, G_FRAME
        pop     r12
        pop     rbp
        pop     rbx
        ret

lf_search:
        sub     rsp, 8
        xor     edi, edi
        call    lf_group
        test    eax, eax
        jnz     .out
        cmp     dword [ENC + E.nplanes], 1
        jbe     .out
        cmp     dword [ENC + E.lf_level], 0
        je      .out                            ; chroma levels are not coded
        mov     edi, 1
        call    lf_group
        test    eax, eax
        jnz     .out
        mov     edi, 2
        call    lf_group
.out:
        add     rsp, 8
        ret

; ============================================================ CDEF
; av1e_cdef_measure(edi = 64x64 filter block) -> eax: E.cdef_sse[fb][k] of
; every candidate k when the block carries cdef_idx (E.cdef_fb >= 0): its
; 8x8 blocks filtered out of place from the deblocked AV1D.cur (av1_post_setup
; done) into the line buffers E.band, scored against the source.  Writes
; only the block's E.cdef_sse entries: blocks are measured concurrently.
C_K     = 0
C_FB    = 4
C_BITS  = 8
C_SLOT  = 12
C_NB    = 16
C_BESTB = 20
C_BJ    = 24
C_TOT   = 32
C_PY    = 40            ; chosen pairs of the current bits (8 x 2 bytes)
C_BPY   = 56            ; pairs of the best bits
C_TRY   = 72
C_TRYJ  = 80
C_R0    = 88            ; 64x64 block origin (MI) and MI ends
C_C0    = 92
C_R1    = 96
C_C1    = 100
C_R     = 104
C_SY    = 112           ; luma / chroma SSE of the block's trial
C_SUV   = 120
C_CBB   = 128           ; av1_cdef_block record
C_SKIP  = C_CBB + ((CBB_SIZE + 15) and not 15) ; 16 x 16 Skips of the block
C_FRAME = C_SKIP + 256
av1e_cdef_measure:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, C_FRAME
        mov     rbp, rsp
        ; frame constants of the av1_cdef_block record
        lea     rbx, [rbp + C_CBB]
        mov     eax, [ENC + E.cdef_damping]
        mov     [rbx + CBB_DAMP], eax
        mov     eax, [r15 + AV1D.BitDepth]
        mov     [rbx + CBB_BITDEPTH], eax
        mov     eax, [r15 + AV1D.subsampling_x]
        mov     [rbx + CBB_SUBX], eax
        mov     eax, [r15 + AV1D.subsampling_y]
        mov     [rbx + CBB_SUBY], eax
        mov     eax, [r15 + AV1D.NumPlanes]
        mov     [rbx + CBB_NUMPLANES], eax
        mov     rax, [r15 + AV1D.cur]
        xor     ecx, ecx
.planes:
        mov     rdx, [rax + FR.y + rcx * 8]
        mov     [rbx + CBB_SRC_Y + rcx * 8], rdx
        mov     edx, [ENC + E.fstride + rcx * 4]
        shr     edx, 1
        mov     [rbx + CBB_STRIDE_Y + rcx * 4], edx
        inc     ecx
        cmp     ecx, 3
        jb      .planes
        xor     eax, eax
        mov     [rbx + CBB_MI_COL_START], eax
        mov     [rbx + CBB_MI_ROW_START], eax
        mov     [rbx + CBB_DIR_OUT], rax
        mov     [rbx + CBB_VAR_OUT], rax
        mov     eax, [r15 + AV1D.MiCols]
        mov     [rbx + CBB_MI_COL_END], eax
        mov     eax, [r15 + AV1D.MiRows]
        mov     [rbx + CBB_MI_ROW_END], eax
        mov     dword [rbx + CBB_SKIP_STRIDE], 16
        mov     [rbp + C_FB], edi
        mov     eax, [ENC + E.fb_cols]
        imul    eax, [ENC + E.fb_rows]
        cmp     [rbp + C_FB], eax
        jae     .einval
        mov     eax, [rbp + C_FB]
        mov     rdx, [ENC + E.cdef_fb]
        cmp     byte [rdx + rax], 0
        jl      .done                           ; all skip: no cdef_idx
        xor     edx, edx
        div     dword [ENC + E.fb_cols]
        shl     eax, 4
        shl     edx, 4
        mov     [rbp + C_R0], eax
        mov     [rbp + C_C0], edx
        add     eax, 16
        mov     ecx, [r15 + AV1D.MiRows]
        cmp     eax, ecx
        cmova   eax, ecx
        mov     [rbp + C_R1], eax
        add     edx, 16
        mov     ecx, [r15 + AV1D.MiCols]
        cmp     edx, ecx
        cmova   edx, ecx
        mov     [rbp + C_C1], edx
        ; Skips of the block, the record's base biased by -(r0 * 16 + c0)
        lea     rdi, [rbp + C_SKIP]
        mov     r12d, [rbp + C_R0]
.sk_r:
        cmp     r12d, [rbp + C_R1]
        jae     .sk_done
        mov     r13d, [rbp + C_C0]
.sk_c:
        cmp     r13d, [rbp + C_C1]
        jae     .sk_rn
        AV1_MI_ADDR rax, eax, r12d, r13d
        mov     cl, [rax + MI.skip]
        mov     eax, r12d
        sub     eax, [rbp + C_R0]
        shl     eax, 4
        add     eax, r13d
        sub     eax, [rbp + C_C0]
        mov     [rdi + rax], cl
        inc     r13d
        jmp     .sk_c
.sk_rn:
        inc     r12d
        jmp     .sk_r
.sk_done:
        mov     eax, [rbp + C_R0]
        shl     eax, 4
        add     eax, [rbp + C_C0]
        sub     rdi, rax
        mov     [rbx + CBB_SKIP], rdi
        mov     dword [rbp + C_K], 0
.cand:
        cmp     dword [rbp + C_K], CDEF_NCAND
        jae     .done
        mov     eax, [rbp + C_K]
        movzx   eax, byte [cdef_cands + rax]
        call    store_strength
        movzx   eax, al
        movzx   edx, dl
        mov     [rbx + CBB_Y_PRI], eax
        mov     [rbx + CBB_UV_PRI], eax
        mov     [rbx + CBB_Y_SEC], edx
        mov     [rbx + CBB_UV_SEC], edx
        xor     eax, eax
        mov     [rbp + C_SY], rax
        mov     [rbp + C_SUV], rax
        mov     eax, [rbp + C_R0]
        mov     [rbp + C_R], eax
.row:
        mov     r12d, [rbp + C_R]
        cmp     r12d, [rbp + C_R1]
        jae     .cand_done
        mov     [rbx + CBB_R], r12d
        ; CdefFrame rows of this 8x8 row into E.band, biased so that plane
        ; row (r * 4) >> subY is the band's first row
        xor     ecx, ecx
.dst:
        mov     eax, r12d
        shl     eax, MI_SIZE_LOG2
        xor     r8d, r8d
        test    ecx, ecx
        jz      .dst_y
        mov     r8d, [r15 + AV1D.subsampling_y]
.dst_y:
        xchg    ecx, r8d
        shr     eax, cl
        xchg    ecx, r8d
        mov     edx, [ENC + E.fstride + rcx * 4]
        imul    rax, rdx
        mov     rdx, [ENC + E.band + rcx * 8]
        sub     rdx, rax
        mov     [rbx + CBB_DST_Y + rcx * 8], rdx
        inc     ecx
        cmp     ecx, [ENC + E.nplanes]
        jb      .dst
        mov     r13d, [rbp + C_C0]
.col:
        cmp     r13d, [rbp + C_C1]
        jae     .score
        mov     [rbx + CBB_C], r13d
        mov     rdi, rbx
        call    qword [r15 + AV1D.kt + KT.cdef_block]
        test    eax, eax
        jnz     .einval
        add     r13d, 2
        jmp     .col
.score:
        xor     edi, edi
        mov     esi, [rbp + C_C0]
        shl     esi, MI_SIZE_LOG2
        mov     edx, r12d
        shl     edx, MI_SIZE_LOG2
        mov     ecx, 64
        mov     r8d, 8
        mov     r9, [rbx + CBB_DST_Y]
        call    av1e_vis_sse_at
        add     [rbp + C_SY], rax
        cmp     dword [ENC + E.nplanes], 1
        jbe     .row_next
        mov     r14d, 1
.score_uv:
        mov     edi, r14d
        mov     esi, [rbp + C_C0]
        shl     esi, MI_SIZE_LOG2
        mov     ecx, [r15 + AV1D.subsampling_x]
        shr     esi, cl
        mov     r8d, 64
        shr     r8d, cl
        mov     edx, r12d
        shl     edx, MI_SIZE_LOG2
        mov     ecx, [r15 + AV1D.subsampling_y]
        shr     edx, cl
        mov     eax, 8
        shr     eax, cl
        mov     ecx, r8d
        mov     r8d, eax
        mov     r9, [rbx + CBB_DST_Y + r14 * 8]
        call    av1e_vis_sse_at
        add     [rbp + C_SUV], rax
        inc     r14d
        cmp     r14d, 3
        jb      .score_uv
.row_next:
        add     dword [rbp + C_R], 2
        jmp     .row
.cand_done:
        mov     eax, [rbp + C_FB]
        imul    eax, CDEF_NCAND
        add     eax, [rbp + C_K]
        shl     eax, 4
        mov     rdx, [ENC + E.cdef_sse]
        mov     rcx, [rbp + C_SY]
        mov     [rdx + rax], rcx                ; [fb][k] (luma, chroma)
        mov     rcx, [rbp + C_SUV]
        mov     [rdx + rax + 8], rcx
        inc     dword [rbp + C_K]
        jmp     .cand
.done:
        xor     eax, eax
        jmp     .out
.einval:
        mov     eax, AV1_EINVAL
.out:
        add     rsp, C_FRAME
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; cdef_select() -> eax: the strength selection over E.cdef_sse (file header)
; and the chosen cdef_idx per 64x64 in E.cdef_fb.
cdef_select:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, C_FRAME
        mov     rbp, rsp
        mov     rax, -1
        mov     [rbp + C_BJ], rax
        mov     dword [rbp + C_BITS], 0
.bits:
        cmp     dword [rbp + C_BITS], 3
        ja      .chosen
        mov     ecx, [rbp + C_BITS]
        mov     eax, 1
        shl     eax, cl
        mov     [rbp + C_NB], eax
        ; greedy: each slot takes the (luma, chroma) pair that minimises
        ; the total given the earlier slots
        mov     dword [rbp + C_SLOT], 0
.slot:
        mov     eax, [rbp + C_SLOT]
        cmp     eax, [rbp + C_NB]
        jae     .bits_cost
        mov     rax, -1
        mov     [rbp + C_TRYJ], rax
        xor     r12d, r12d                      ; luma candidate
.py:
        cmp     r12d, CDEF_NCAND
        jae     .slot_done
        xor     r13d, r13d                      ; chroma candidate
.puv:
        cmp     r13d, CDEF_NCAND
        jae     .pyn
        mov     eax, [rbp + C_SLOT]
        mov     [rbp + C_PY + rax * 2], r12b
        mov     [rbp + C_PY + rax * 2 + 1], r13b
        inc     eax
        mov     edi, eax
        call    cdef_total
        cmp     rax, [rbp + C_TRYJ]
        jae     .puvn
        mov     [rbp + C_TRYJ], rax
        mov     [rbp + C_TRY], r12d
        mov     [rbp + C_TRY + 4], r13d
.puvn:
        inc     r13d
        cmp     dword [ENC + E.nplanes], 1
        ja      .puv
        jmp     .pyn                            ; monochrome: one chroma index
.pyn:
        inc     r12d
        jmp     .py
.slot_done:
        mov     eax, [rbp + C_SLOT]
        mov     ecx, [rbp + C_TRY]
        mov     [rbp + C_PY + rax * 2], cl
        mov     ecx, [rbp + C_TRY + 4]
        mov     [rbp + C_PY + rax * 2 + 1], cl
        inc     dword [rbp + C_SLOT]
        jmp     .slot
.bits_cost:
        mov     edi, [rbp + C_NB]
        call    cdef_total                      ; rax = SSE total
        mov     rdx, rax
        ; rate: cdef_bits per coded 64x64 + strengths (4 + 2 per plane)
        xor     eax, eax
        xor     ecx, ecx
        mov     r8, [ENC + E.cdef_fb]
        mov     r9d, [ENC + E.fb_cols]
        imul    r9d, [ENC + E.fb_rows]
.cnt:
        cmp     ecx, r9d
        jae     .rate
        cmp     byte [r8 + rcx], 0
        jl      .cntn
        add     eax, [rbp + C_BITS]
.cntn:
        inc     ecx
        jmp     .cnt
.rate:
        mov     ecx, 6
        cmp     dword [ENC + E.nplanes], 1
        jbe     .r1
        mov     ecx, 12
.r1:
        imul    ecx, [rbp + C_NB]
        add     eax, ecx
        shl     rax, 9
        call    rdcost
        cmp     rax, [rbp + C_BJ]
        jae     .bitsn
        mov     [rbp + C_BJ], rax
        mov     eax, [rbp + C_BITS]
        mov     [rbp + C_BESTB], eax
        mov     rax, [rbp + C_PY]
        mov     [rbp + C_BPY], rax
        mov     rax, [rbp + C_PY + 8]
        mov     [rbp + C_BPY + 8], rax
.bitsn:
        inc     dword [rbp + C_BITS]
        jmp     .bits
.chosen:
        mov     eax, [rbp + C_BESTB]
        mov     [ENC + E.cdef_bits], eax
        mov     ecx, eax
        mov     r9d, 1
        shl     r9d, cl                         ; presets
        xor     ecx, ecx
.cp:
        cmp     ecx, r9d
        jae     .assign
        movzx   eax, byte [rbp + C_BPY + rcx * 2]
        movzx   eax, byte [cdef_cands + rax]
        mov     [ENC + E.cdef_y + rcx], al
        movzx   eax, byte [rbp + C_BPY + rcx * 2 + 1]
        movzx   eax, byte [cdef_cands + rax]
        mov     [ENC + E.cdef_uv + rcx], al
        inc     ecx
        jmp     .cp
.assign:
        ; each coded 64x64 takes its best preset
        mov     rax, [rbp + C_BPY]
        mov     [rbp + C_PY], rax
        mov     rax, [rbp + C_BPY + 8]
        mov     [rbp + C_PY + 8], rax
        mov     edi, r9d
        mov     esi, 1
        call    cdef_assign
        xor     eax, eax
.out:
        add     rsp, C_FRAME
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; cdef_total(edi = presets n; [rsp + 8 + ...] caller frame rbp = cdef_search
; frame, pairs at C_PY) -> rax = sum over coded 64x64 of the least preset SSE.
cdef_total:
        xor     esi, esi
        jmp     cdef_assign

; cdef_assign(edi = presets n, esi = 1 store the choice in E.cdef_fb)
; -> rax = total SSE (rbp = cdef_search frame).
cdef_assign:
        push    rbx
        push    r12
        push    r13
        push    r14
        xor     r14, r14                        ; total
        mov     r12d, [ENC + E.fb_cols]
        imul    r12d, [ENC + E.fb_rows]
        xor     ebx, ebx                        ; fb
.fb:
        cmp     ebx, r12d
        jae     .done
        mov     rax, [ENC + E.cdef_fb]
        cmp     byte [rax + rbx], 0
        jl      .fbn
        mov     r8, -1                          ; best
        xor     r9d, r9d                        ; best preset
        xor     ecx, ecx
.pre:
        cmp     ecx, edi
        jae     .take
        movzx   eax, byte [rbp + C_PY + rcx * 2]
        imul    r10d, ebx, CDEF_NCAND
        add     eax, r10d
        shl     eax, 4
        mov     r11, [ENC + E.cdef_sse]
        mov     rdx, [r11 + rax]
        movzx   eax, byte [rbp + C_PY + rcx * 2 + 1]
        add     eax, r10d
        shl     eax, 4
        add     rdx, [r11 + rax + 8]
        cmp     rdx, r8
        jae     .pn
        mov     r8, rdx
        mov     r9d, ecx
.pn:
        inc     ecx
        jmp     .pre
.take:
        add     r14, r8
        test    esi, esi
        jz      .fbn
        mov     rax, [ENC + E.cdef_fb]
        mov     [rax + rbx], r9b
.fbn:
        inc     ebx
        jmp     .fb
.done:
        mov     rax, r14
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; ============================================================ restoration
; lr_unit_rect(edi = plane, esi = unit index) -> eax = x0, edx = y0,
; ecx = w, r8d = h of the unit (last row / column take the remainder).
; Needs r12d = unitCols, r13d = unitRows, r14d = unitSize of the plane.
lr_unit_rect:
        mov     eax, esi
        xor     edx, edx
        div     r12d                            ; eax = row, edx = col
        mov     r9d, eax
        mov     r10d, edx
        mov     eax, r10d
        imul    eax, r14d                       ; x0
        mov     ecx, r14d
        lea     r11d, [r12 - 1]
        cmp     r10d, r11d
        jne     .w
        mov     ecx, [ENC + E.vw + rdi * 4]
        sub     ecx, eax
.w:
        mov     edx, r9d
        imul    edx, r14d                       ; y0
        mov     r8d, r14d
        lea     r11d, [r13 - 1]
        cmp     r9d, r11d
        jne     .h
        mov     r8d, [ENC + E.vh + rdi * 4]
        sub     r8d, edx
.h:
        ret

; lr_plane_units(edi = plane) -> r12d = unitCols, r13d = unitRows,
; r14d = unitSize (count_units_in_frame, 7.17 / 5.11.57).
lr_plane_units:
        mov     r14d, [r15 + AV1D.LoopRestorationSize + rdi * 4]
        mov     eax, [ENC + E.vw + rdi * 4]
        call    .count
        mov     r12d, eax
        mov     eax, [ENC + E.vh + rdi * 4]
        call    .count
        mov     r13d, eax
        ret
.count:
        mov     ecx, r14d
        shr     ecx, 1
        add     eax, ecx
        xor     edx, edx
        div     r14d
        mov     ecx, 1
        cmp     eax, ecx
        cmovb   eax, ecx
        ret

; set_lr_units(edi = plane, esi = candidate (-1 = none)): every unit of the
; plane gets the candidate filter.
set_lr_units:
        push    rbx
        push    rbp
        mov     ebx, edi
        mov     ebp, esi
        mov     eax, r13d
        imul    eax, r12d
        mov     r9d, eax                        ; units
        xor     ecx, ecx
.u:
        cmp     ecx, r9d
        jae     .d
        mov     eax, ecx
        xor     edx, edx
        div     r12d
        imul    eax, [r15 + AV1D.lr_stride + rbx * 4]
        add     eax, edx
        shl     rax, 4
        add     rax, [r15 + AV1D.lr + rbx * 8]
        mov     edi, ebp
        mov     rsi, rax
        call    lr_unit_fill
        inc     ecx
        jmp     .u
.d:
        pop     rbp
        pop     rbx
        ret

; lr_unit_fill(edi = candidate or -1, rsi = LRU*): the LRU record of a
; candidate (5.11.58 values).  Leaf; preserves rcx, r9.
lr_unit_fill:
        xor     eax, eax
        mov     [rsi], rax
        mov     [rsi + 8], rax
        test    edi, edi
        js      .ret
        lea     r10, [lr_cands]
        lea     r10, [r10 + rdi * 4]
        movzx   eax, byte [r10]
        mov     [rsi + LRU.type], al
        cmp     eax, RESTORE_WIENER
        jne     .sgr
        mov     al, [r10 + 2]
        mov     [rsi + LRU.wiener + 1], al
        mov     [rsi + LRU.wiener + 4], al
        mov     al, [r10 + 3]
        mov     [rsi + LRU.wiener + 2], al
        mov     [rsi + LRU.wiener + 5], al
        ret
.sgr:
        mov     al, [r10 + 1]
        mov     [rsi + LRU.sgr_set], al
        movsx   eax, byte [r10 + 2]
        mov     [rsi + LRU.sgr_xqd], ax
        movsx   eax, byte [r10 + 3]
        mov     [rsi + LRU.sgr_xqd + 2], ax
.ret:
        ret

; lr_prepare(): unit sizes (libaom: 256 above 352x288 luma samples, else
; 128; chroma half) and, for av1_post_lpf_save and the trials, UsesLr with
; every plane SWITCHABLE.
lr_prepare:
        mov     eax, [ENC + E.width]
        imul    eax, [ENC + E.height]
        mov     ecx, 1
        cmp     eax, 352 * 288
        jbe     .sz
        mov     ecx, 2
.sz:
        mov     [ENC + E.lr_shift], ecx
        xor     eax, eax
        cmp     dword [ENC + E.nplanes], 1
        jbe     .uv
        mov     eax, 1
.uv:
        mov     [ENC + E.lr_uv_shift], eax
        call    lr_sizes
        mov     dword [r15 + AV1D.UsesLr], 1
        xor     ecx, ecx
.p:
        mov     dword [r15 + AV1D.FrameRestorationType + rcx * 4], RESTORE_SWITCHABLE
        inc     ecx
        cmp     ecx, [ENC + E.nplanes]
        jb      .p
        ret

; lr_choose(): per unit of every plane the candidate of least J over
; E.lr_sse (lr_measure, then every av1e_lr_trial), the LRU records of the
; main context, E.lr_type and the unit sizes.
L_N     = 0
L_MASK  = 4
L_U     = 8
L_FRAME = 16
lr_choose:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, L_FRAME
        mov     rbp, rsp
        xor     ebx, ebx
.chp:
        cmp     ebx, [ENC + E.nplanes]
        jae     .done
        mov     edi, ebx
        call    lr_plane_units
        mov     eax, r12d
        imul    eax, r13d
        mov     [rbp + L_N], eax
        mov     dword [rbp + L_MASK], 0         ; used unit types
        mov     dword [rbp + L_U], 0
.cu:
        mov     ecx, [rbp + L_U]
        cmp     ecx, [rbp + L_N]
        jae     .cpt
        mov     edi, ebx
        mov     esi, ecx
        call    lr_best_unit                    ; eax = candidate or -1
        mov     edi, eax
        mov     eax, [rbp + L_U]
        xor     edx, edx
        div     r12d
        imul    eax, [r15 + AV1D.lr_stride + rbx * 4]
        add     eax, edx
        shl     rax, 4
        add     rax, [r15 + AV1D.lr + rbx * 8]
        mov     rsi, rax
        call    lr_unit_fill
        movzx   ecx, byte [rsi + LRU.type]
        mov     eax, 1
        shl     eax, cl
        or      [rbp + L_MASK], eax
        inc     dword [rbp + L_U]
        jmp     .cu
.cpt:
        mov     eax, [rbp + L_MASK]
        and     eax, (1 shl RESTORE_WIENER) or (1 shl RESTORE_SGRPROJ)
        xor     ecx, ecx                        ; RESTORE_NONE
        cmp     eax, 1 shl RESTORE_WIENER
        jne     .t2
        mov     ecx, RESTORE_WIENER
.t2:
        cmp     eax, 1 shl RESTORE_SGRPROJ
        jne     .t3
        mov     ecx, RESTORE_SGRPROJ
.t3:
        cmp     eax, (1 shl RESTORE_WIENER) or (1 shl RESTORE_SGRPROJ)
        jne     .tset
        mov     ecx, RESTORE_SWITCHABLE
.tset:
        mov     [ENC + E.lr_type + rbx * 4], ecx
        inc     ebx
        jmp     .chp
.done:
        xor     eax, eax
        cmp     dword [ENC + E.lr_type + 4], 0
        jne     .uvk
        cmp     dword [ENC + E.lr_type + 8], 0
        jne     .uvk
        mov     [ENC + E.lr_uv_shift], eax      ; no chroma LR: no lr_uv_shift
.uvk:
        call    lr_sizes
        xor     eax, eax
        add     rsp, L_FRAME
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; lr_trial(edi = plane, esi = candidate k) -> eax: E.lr_sse[plane][unit]
; [k + 1] of the plane restored with the LRU records of the context at r15
; (every unit candidate k, set_lr_units): block row by block row through
; av1_post_lr_row, each row scored per unit rectangle (lr_unit_rect rows
; and columns: a block row of 8 >> subY rows lies in one rectangle row).
T_Y     = 0
T_H     = 4
T_UC    = 8             ; unit column
T_K1    = 12            ; SSE column k + 1
T_BASE  = 16
T_FRAME = 32
lr_trial:
        push    rbx
        push    r12
        push    r13
        push    r14
        push    rbp
        sub     rsp, T_FRAME
        mov     rbp, rsp
        mov     ebx, edi
        lea     eax, [rsi + 1]
        mov     [rbp + T_K1], eax
        call    lr_plane_units                  ; r12d cols, r13d rows, r14d size
        ; zero the candidate's SSE of every unit
        mov     eax, r12d
        imul    eax, r13d
        mov     r8d, eax
        mov     ecx, ebx
        imul    ecx, [ENC + E.lr_units]
        imul    ecx, LR_NCAND + 1
        add     ecx, [rbp + T_K1]
        mov     rdx, [ENC + E.lr_sse]
        lea     rdx, [rdx + rcx * 8]
.zero:
        test    r8d, r8d
        jz      .zeroed
        mov     qword [rdx], 0
        add     rdx, (LR_NCAND + 1) * 8
        dec     r8d
        jmp     .zero
.zeroed:
        mov     edi, ebx
        call    av1_post_lr_plane
        test    eax, eax
        jnz     .out
        mov     dword [rbp + T_Y], 0
.row:
        mov     eax, [rbp + T_Y]
        cmp     eax, [ENC + E.vh + rbx * 4]
        jae     .ok
        mov     edi, eax
        call    av1_post_lr_row
        test    eax, eax
        jnz     .out
        mov     [rbp + T_BASE], rdx
        mov     [rbp + T_H], ecx
        mov     dword [rbp + T_UC], 0
.unit:
        mov     esi, [rbp + T_UC]
        cmp     esi, r12d
        jae     .row_next
        ; unit index (rectangle row of y) * unitCols + column
        mov     eax, [rbp + T_Y]
        xor     edx, edx
        div     r14d
        lea     ecx, [r13 - 1]
        cmp     eax, ecx
        cmova   eax, ecx
        imul    eax, r12d
        add     esi, eax
        mov     edi, ebx
        call    lr_unit_rect                    ; eax x0, ecx w
        mov     edi, ebx
        mov     esi, eax
        mov     edx, [rbp + T_Y]
        mov     r8d, [rbp + T_H]
        mov     r9, [rbp + T_BASE]
        call    av1e_vis_sse_at
        mov     r8, rax
        mov     eax, [rbp + T_Y]
        xor     edx, edx
        div     r14d
        lea     ecx, [r13 - 1]
        cmp     eax, ecx
        cmova   eax, ecx
        imul    eax, r12d
        add     eax, [rbp + T_UC]               ; unit
        mov     ecx, ebx
        imul    ecx, [ENC + E.lr_units]
        add     ecx, eax
        imul    ecx, LR_NCAND + 1
        add     ecx, [rbp + T_K1]
        mov     rdx, [ENC + E.lr_sse]
        add     [rdx + rcx * 8], r8
        inc     dword [rbp + T_UC]
        jmp     .unit
.row_next:
        mov     eax, 8
        cmp     ebx, 0
        je      .bh
        mov     ecx, [r15 + AV1D.subsampling_y]
        shr     eax, cl
.bh:
        add     [rbp + T_Y], eax
        jmp     .row
.ok:
        xor     eax, eax
.out:
        add     rsp, T_FRAME
        pop     rbp
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; lr_measure(): SSE of every unit of every plane without restoration into
; E.lr_sse[plane][unit][0].
lr_measure:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        xor     ebx, ebx
.p:
        cmp     ebx, [ENC + E.nplanes]
        jae     .d
        mov     edi, ebx
        call    lr_plane_units
        mov     eax, r12d
        imul    eax, r13d
        mov     [rsp], eax
        mov     dword [rsp + 4], 0
.u:
        mov     esi, [rsp + 4]
        cmp     esi, [rsp]
        jae     .pn
        mov     edi, ebx
        call    lr_unit_rect
        mov     edi, ebx
        mov     esi, eax
        call    av1e_vis_sse
        mov     ecx, ebx
        imul    ecx, [ENC + E.lr_units]
        add     ecx, [rsp + 4]
        imul    ecx, LR_NCAND + 1
        mov     rdx, [ENC + E.lr_sse]
        mov     [rdx + rcx * 8], rax
        inc     dword [rsp + 4]
        jmp     .u
.pn:
        inc     ebx
        jmp     .p
.d:
        add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; lr_best_unit(edi = plane, esi = unit) -> eax = candidate of least J or -1.
lr_best_unit:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        mov     ecx, edi
        imul    ecx, [ENC + E.lr_units]
        add     ecx, esi
        imul    ecx, LR_NCAND + 1
        mov     rbx, [ENC + E.lr_sse]
        lea     rbx, [rbx + rcx * 8]
        mov     eax, [lr_rate_bits]
        shl     rax, 9
        mov     rdx, [rbx]
        call    rdcost
        mov     r12, rax                        ; best J
        mov     r13d, -1
        xor     r14d, r14d
.k:
        cmp     r14d, LR_NCAND
        jae     .d
        movzx   eax, byte [lr_cands + r14 * 4]
        mov     eax, [lr_rate_bits + rax * 4]
        shl     rax, 9
        mov     rdx, [rbx + r14 * 8 + 8]
        call    rdcost
        cmp     rax, r12
        jae     .n
        mov     r12, rax
        mov     r13d, r14d
.n:
        inc     r14d
        jmp     .k
.d:
        mov     eax, r13d
        add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret
