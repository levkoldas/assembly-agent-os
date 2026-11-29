; av1_post.asm - AV1 frame post-processing and output (spec 7.14-7.18).
;
; Owner (lib/media/av1_dec.inc): the loop filter process (7.14) over the
; av1_lf.asm sample filters, the CDEF process (7.15) over av1_cdef.asm, the
; upscaling process (7.16) over superres.asm, the loop restoration process
; (7.17) over av1_lr.asm and the output process (7.18) including film grain
; synthesis over film_grain.asm.
;
;   av1_post_frame() -> eax                      (r15 = AV1D)
;       Decode frame wrapup steps 1-5 (7.4) on AV1D.cur, entirely in place:
;       CurrFrame is deblocked, deringed, upscaled and restored inside the
;       frame record's planes, which hold LrFrame at UpscaledWidth x
;       FrameHeight on return.  Work memory is AV1D.post_lines only.
;   av1_output_frame(rdi = AV1_FRAME *) -> eax   (r15 = AV1D)
;       Output process (7.18) for the record AV1D.out (an output queue entry
;       chosen by av1_dec_frame): describes its planes, or - when
;       film_grain_params_present and the record's apply_grain are set -
;       synthesises the grain (7.18.3) from the record straight into
;       AV1D.grain_out (work AV1D.grain_work) and describes those planes.
;       The description stays valid until the next av1_post_frame /
;       av1_output_frame call.
;
; Stage entries (r15 = AV1D), the steps av1_post_frame composes, for a
; caller that chooses the filter parameters between the steps (the AV1
; encoder's filter search, lib/media/av1_enc_filt.asm):
;   av1_post_setup()                plane bases / strides from AV1D.cur
;   av1_post_loop_filter() -> eax   7.14 in place over the frame
;   av1_post_lf_begin()             7.14 frame constants, then
;   av1_post_lf_rows(edi = plane, esi = pass, edx = first MI row, ecx = end
;       MI row, r8 = plane base) -> eax: one pass of one plane over an MI
;       row range on any plane-stride buffer (a caller's band of rows)
;   av1_post_lpf_save()             stripe boundary rows (after 7.14)
;   av1_post_cdef() -> eax          7.15 in place
;   av1_post_lr() -> eax            7.17 in place (no superres)
;   av1_post_lr_plane(edi = plane) -> eax, then per block row
;   av1_post_lr_row(edi = y) -> eax, rdx, ecx: one block row of LrFrame
;       into a line buffer (biased base rdx, ecx rows), not written back
;
; In-place buffer plan.  The spec defines CdefFrame, UpscaledCurrFrame,
; UpscaledCdefFrame and LrFrame as whole frames; each filter here reads
; exactly the samples the spec reads by keeping only the rows its later
; neighbours still need (the approach of dav1d's line buffers,
; https://code.videolan.org/videolan/dav1d src/cdef_apply_tmpl.c and
; src/lr_apply_tmpl.c), with one delayed write-back instead of a copy of
; the frame:
;   - CDEF (7.15) filters 8x8 block row r (8 >> subY plane rows) out of
;     place into line buffer r & 1 and writes row r - 1's filtered 64x64
;     blocks back after row r is done.  A block's taps reach at most 2
;     samples (Cdef_Directions), so row r reads only rows r - 1 .. r + 1 of
;     CurrFrame, none of which has been written back yet.
;   - Loop restoration (7.17) needs CurrFrame (pre-CDEF, upscaled) only at
;     the two rows above and below every 64-row stripe (7.17.6
;     get_source_sample).  Those 4 rows per stripe boundary are saved
;     after deblocking (av1_post_lpf_save) and upscaled with the frame.  Blocks
;     of one row are filtered out of place into line buffer (row & 1) and
;     the previous row's restored units written back after the row: the
;     filter support is 3 rows (Wiener taps, self-guided r = 2 box sums
;     around 3x3 A/B), less than the 4 or 8 rows of a block row.
;   - Superres (7.16) is row-local: each row is copied to a row buffer and
;     upscaled back into the frame row.
; Per plane, AV1D.post_lines holds AV1_POST_LINE_ROWS(nstripes) rows at the
; plane stride (layout PL_* below).  Loop restoration and CDEF run on
; whole blocks of one restoration unit / one stripe at a time (7.17.1 note:
; larger blocks give the same output when all samples share the unit),
; 8 x (8 >> subY) samples: unit rows and stripes start at plane rows that
; are multiples of 8 >> subY, unit columns at multiples of 32.

format ELF64
use64

include 'lib/media/av1_dec.inc'
virtual at 0
include 'lib/media/av1_lf.inc'
include 'lib/media/av1_cdef.inc'
include 'lib/media/av1_lr.inc'
end virtual
include 'lib/media/film_grain.inc'
include 'lib/media/av1_post_priv.inc'

PPB = AV1D.priv_post
; CDEF bands: CDEF_BAND_MI MI rows (one 64x64 block row) per band.  A band
; record holds a CBB copy and its two MI rows of Skips.
CDEF_BAND_SHIFT = AV1_BAND_SHIFT
LF_BAND_SHIFT   = AV1_BAND_SHIFT  ; deblocking bands: 64 luma rows
LF_BAND_MI      = 1 shl LF_BAND_SHIFT
CDEF_BAND_MI    = 1 shl CDEF_BAND_SHIFT
CDEF_BAND_SKIP  = (CBB_SIZE + 15) and not 15
CDEF_BAND_REC   = CDEF_BAND_SKIP + PP_SKIP_MAP_BYTES

; reg = Clip3(0, AV1_LF_MAX_LEVEL, reg)
macro LF_CLIP reg {
    local ..lo, ..hi
    test reg, reg
    jns ..lo
    xor reg, reg
..lo:
    cmp reg, AV1_LF_MAX_LEVEL
    jle ..hi
    mov reg, AV1_LF_MAX_LEVEL
..hi:
}

extrn av_copy_plane
extrn av_count_units
extrn av1_superres_upscale
extrn av1_mi_width_log2
extrn av1_mi_height_log2
extrn av1_subsampled_size
extrn av1_tx_width_log2
extrn av1_tx_height_log2

public av1_post_frame
public av1_post_head
public av1_post_lf_vband
public av1_post_lf_hband
public av1_post_lf_bands
public av1_post_tail
public av1_output_frame
public av1_post_setup
public av1_post_loop_filter
public av1_post_lf_begin
public av1_post_lf_rows
public av1_post_lpf_save
public av1_post_cdef
public av1_post_cdef_prepare
public av1_post_cdef_band
public av1_post_cdef_store
public av1_post_lr
public av1_post_upscale
public av1_post_lr_jobs
public av1_post_lr_job
public av1_post_lr_plane
public av1_post_lr_row

section '.text' executable

; ---------------------------------------------------------------------------
; av1_post_frame() -> eax
; ---------------------------------------------------------------------------
av1_post_frame:
    sub rsp, 8
    call av1_post_head
    test eax, eax
    jnz .out
    AV1_PROF_CALL AV1_PROF_CDEF, av1_post_cdef ; step 2
    test eax, eax
    jnz .out
    call av1_post_tail
.out:
    add rsp, 8
    ret

; av1_post_head() -> eax: 7.4 step 1 (the loop filter when
; loop_filter_level[0] or [1] is nonzero) and the stripe boundary rows the
; restoration needs, after av1_post_setup.  CDEF follows: av1_post_cdef, or
; its band entries (av1_post_cdef_prepare / _band / _store).
av1_post_head:
    sub rsp, 8
    call av1_post_setup
    mov eax, [r15 + AV1D.loop_filter_level]
    or eax, [r15 + AV1D.loop_filter_level + 4]
    jz .lpf
    AV1_PROF_CALL AV1_PROF_LF, av1_post_loop_filter
    test eax, eax
    jnz .out
.lpf:
    AV1_PROF_CALL AV1_PROF_CDEF, av1_post_lpf_save ; stripe boundary rows of CurrFrame
    xor eax, eax
.out:
    add rsp, 8
    ret

; av1_post_tail() -> eax: 7.4 steps 3-5 after CDEF: upscaling and loop
; restoration.
av1_post_tail:
    sub rsp, 8
    AV1_PROF_CALL AV1_PROF_UPSCALE, av1_post_upscale ; steps 3 and 4
    test eax, eax
    jnz .out
    AV1_PROF_CALL AV1_PROF_LR, av1_post_lr ; step 5
.out:
    add rsp, 8
    ret

; av1_post_setup: CurrFrame plane bases, strides (samples) and subsampling.
av1_post_setup:
    mov rax, [r15 + AV1D.cur]
    mov rcx, [rax + FR.y]
    mov [r15 + PPB + PP.cur], rcx
    mov rcx, [rax + FR.u]
    mov [r15 + PPB + PP.cur + 8], rcx
    mov rcx, [rax + FR.v]
    mov [r15 + PPB + PP.cur + 16], rcx
    mov ecx, [rax + FR.stride_y]
    shr ecx, 1
    mov [r15 + PPB + PP.stride], ecx
    mov ecx, [rax + FR.stride_uv]
    shr ecx, 1
    mov [r15 + PPB + PP.stride + 4], ecx
    mov [r15 + PPB + PP.stride + 8], ecx
    xor ecx, ecx
    mov [r15 + PPB + PP.subx], ecx
    mov [r15 + PPB + PP.suby], ecx
    mov ecx, [r15 + AV1D.subsampling_x]
    mov [r15 + PPB + PP.subx + 4], ecx
    mov [r15 + PPB + PP.subx + 8], ecx
    mov ecx, [r15 + AV1D.subsampling_y]
    mov [r15 + PPB + PP.suby + 4], ecx
    mov [r15 + PPB + PP.suby + 8], ecx
    ret

; Line buffer layout of AV1D.post_lines[plane], in rows of the plane
; stride (av1_dec.inc AV1_POST_LINE_ROWS):
PL_LR   = 0                     ; 2 x 8 rows: LR output of block row & 1
PL_ROW  = 16                    ; 1 row: superres source row
PL_LPF  = AV1_POST_LINE_FIXED   ; 4 rows per stripe boundary b >= 1:
                                ; CurrFrame rows SS_b - 2 .. SS_b + 1


; ===========================================================================
; 7.14 Loop filter process
; ===========================================================================
; av1_post_lf_begin(): the frame constants of the edge loop filter (7.14):
; PP.lim_tab[lvl] = limit | blimit << 8 | thresh << 16 of every filter level
; (7.14.4's sharpness rule) and the bit depth of the run record.
av1_post_lf_begin:
    mov ecx, [r15 + AV1D.loop_filter_sharpness]
    xor r8d, r8d                    ; shift = sharpness > 4 ? 2 : sharpness > 0
    test ecx, ecx
    jz .shift
    mov r8d, 1
    cmp ecx, 4
    jbe .shift
    mov r8d, 2
.shift:
    mov r9d, 9
    sub r9d, ecx                    ; 9 - sharpness
    xor r10d, r10d                  ; lvl
.lvl:
    mov edx, r10d
    mov ecx, r8d
    shr edx, cl                     ; lvl >> shift
    cmp dword [r15 + AV1D.loop_filter_sharpness], 0
    je .plain
    cmp edx, r9d
    cmova edx, r9d                  ; Min(9 - sharpness)
.plain:
    mov eax, 1
    cmp edx, eax
    cmovb edx, eax                  ; limit = Max(1, ...)
    lea eax, [r10 * 2 + 4]
    add eax, edx                    ; blimit = 2 * (lvl + 2) + limit
    shl eax, 8
    or eax, edx
    mov ecx, r10d
    shr ecx, 4                      ; thresh = lvl >> 4
    shl ecx, 16
    or eax, ecx
    mov [r15 + PPB + PP.lim_tab + r10*4], eax
    inc r10d
    cmp r10d, AV1_LF_MAX_LEVEL
    jbe .lvl
    mov eax, [r15 + AV1D.BitDepth]
    mov [r15 + PPB + PP.lfr + LFR_BITDEPTH], eax
    ret

; av1_post_lf_rows(edi = plane, esi = pass, edx = first MI row (a multiple
; of 1 << subY), ecx = end MI row, r8 = plane base) -> eax: the edge loop
; filter (7.14.2) of one pass of the plane over MI rows [first, end) and
; every MI column, on the samples at r8 (sample (x, y) at r8 + (y * stride
; + x) * 2, PP.stride).  After av1_post_setup and av1_post_lf_begin.
; The segments go to the KT.lf_run4 kernel four at a time: four MI columns
; of one row for horizontal edges, four MI rows of one column for vertical
; ones; every segment keeps the spec's order relative to the segments its
; samples overlap (vertical edges of a row left to right, rows
; independent; horizontal edges row by row).
av1_post_lf_rows:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov r12d, edi
    mov r13d, esi
    mov ebx, edx                    ; row
    mov r14d, ecx
    mov [r15 + PPB + PP.lf_plane], r12d
    mov [r15 + PPB + PP.lf_pass], r13d
    mov [r15 + PPB + PP.lf_base], r8
    ; i = plane ? plane + 1 : pass; DeltaLFs index delta_lf_multi ? i : 0
    mov eax, r13d
    test r12d, r12d
    jz .i
    lea eax, [r12 + 1]
.i:
    mov [r15 + PPB + PP.lf_i], eax
    cmp dword [r15 + AV1D.delta_lf_multi], 0
    jne .dlf
    xor eax, eax
.dlf:
    mov [r15 + PPB + PP.lf_dlf], eax
    mov [r15 + PPB + PP.lfr + LFR_PLANE], r12d
    mov eax, [r15 + PPB + PP.stride + r12*4]
    mov [r15 + PPB + PP.lfr + LFR_STRIDE], eax
    mov eax, 1
    sub eax, r13d
    mov [r15 + PPB + PP.lfr + LFR_VERT], eax
    test r13d, r13d
    jz .v_row
    ; horizontal edges: four MI columns of a row per run; a column is next
    ; evaluated at the row of its transform block's next edge (PP.lf_next)
    xor ecx, ecx
.h_init:
    mov [r15 + PPB + PP.lf_next + rcx*2], bx
    inc ecx
    cmp ecx, [r15 + AV1D.MiCols]
    jb .h_init
.h_row:
    cmp ebx, r14d
    jae .ok
    xor ebp, ebp                    ; col
.h_run:
    cmp ebp, [r15 + AV1D.MiCols]
    jae .h_next
    mov dword [r15 + PPB + PP.lfr + LFR_FSIZE], 0
    mov dword [r15 + PPB + PP.lf_any], 0
    mov dword [r15 + PPB + PP.lf_k], 0
.h_seg:
    mov eax, [r15 + PPB + PP.lf_k]
    mov ecx, [r15 + PPB + PP.subx + r12*4]
    shl eax, cl
    add eax, ebp                    ; col of segment k
    cmp eax, [r15 + AV1D.MiCols]
    jae .h_count
    mov edx, eax
    shr edx, cl                     ; plane column
    movzx ecx, word [r15 + PPB + PP.lf_next + rdx*2]
    cmp ebx, ecx
    jb .h_seg_next                  ; inside a transform block: no edge
    mov edi, ebx
    mov esi, eax
    call lf_seg_store
    test eax, eax
    js .format
    mov eax, [r15 + PPB + PP.lf_k]
    mov ecx, [r15 + PPB + PP.subx + r12*4]
    shl eax, cl
    add eax, ebp
    shr eax, cl                     ; plane column
    mov edx, [r15 + PPB + PP.lf_step]
    mov ecx, [r15 + PPB + PP.suby + r12*4]
    shl edx, cl
    add edx, ebx
    mov [r15 + PPB + PP.lf_next + rax*2], dx
.h_seg_next:
    inc dword [r15 + PPB + PP.lf_k]
    cmp dword [r15 + PPB + PP.lf_k], 4
    jb .h_seg
.h_count:
    cmp dword [r15 + PPB + PP.lf_any], 0
    je .h_skip
    mov edi, ebx                    ; q0 at (col * 4 >> subX, row * 4 >> subY)
    mov esi, ebp
    call lf_run
    test eax, eax
    jnz .einval
.h_skip:
    mov ecx, [r15 + PPB + PP.subx + r12*4]
    mov eax, 4
    shl eax, cl
    add ebp, eax                    ; four colSteps
    jmp .h_run
.h_next:
    mov ecx, [r15 + PPB + PP.suby + r12*4]
    mov eax, 1
    shl eax, cl
    add ebx, eax                    ; rowStep
    jmp .h_row
    ; vertical edges: four MI rows of a column per run
.v_row:
    cmp ebx, r14d
    jae .ok
    xor ebp, ebp                    ; col
    ; each row of the run is next evaluated at the column of its transform
    ; block's next edge (PP.lf_ncol)
    mov dword [r15 + PPB + PP.lf_ncol], 0
    mov dword [r15 + PPB + PP.lf_ncol + 4], 0
    mov dword [r15 + PPB + PP.lf_ncol + 8], 0
    mov dword [r15 + PPB + PP.lf_ncol + 12], 0
.v_col:
    cmp ebp, [r15 + AV1D.MiCols]
    jae .v_next
    mov dword [r15 + PPB + PP.lfr + LFR_FSIZE], 0
    mov dword [r15 + PPB + PP.lf_any], 0
    mov dword [r15 + PPB + PP.lf_k], 0
.v_seg:
    mov eax, [r15 + PPB + PP.lf_k]
    mov ecx, [r15 + PPB + PP.suby + r12*4]
    shl eax, cl
    add eax, ebx                    ; row of segment k
    cmp eax, r14d
    jae .v_count
    mov ecx, [r15 + PPB + PP.lf_k]
    cmp ebp, [r15 + PPB + PP.lf_ncol + rcx*4]
    jb .v_seg_next                  ; inside a transform block: no edge
    mov edi, eax
    mov esi, ebp
    call lf_seg_store
    test eax, eax
    js .format
    mov edx, [r15 + PPB + PP.lf_step]
    mov ecx, [r15 + PPB + PP.subx + r12*4]
    shl edx, cl
    add edx, ebp
    mov ecx, [r15 + PPB + PP.lf_k]
    mov [r15 + PPB + PP.lf_ncol + rcx*4], edx
.v_seg_next:
    inc dword [r15 + PPB + PP.lf_k]
    cmp dword [r15 + PPB + PP.lf_k], 4
    jb .v_seg
.v_count:
    cmp dword [r15 + PPB + PP.lf_any], 0
    je .v_skip
    mov edi, ebx
    mov esi, ebp
    call lf_run
    test eax, eax
    jnz .einval
.v_skip:
    mov ecx, [r15 + PPB + PP.subx + r12*4]
    mov eax, 1
    shl eax, cl
    add ebp, eax                    ; colStep
    jmp .v_col
.v_next:
    mov ecx, [r15 + PPB + PP.suby + r12*4]
    mov eax, 4
    shl eax, cl
    add ebx, eax                    ; four rowSteps
    jmp .v_row
.ok:
    xor eax, eax
    jmp .out
.format:
    mov eax, AV1_EFORMAT
    jmp .out
.einval:
    mov eax, AV1_EINVAL
.out:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; lf_seg_store(edi = row, esi = col): lf_seg for segment PP.lf_k into the
; run record; PP.lf_any |= filter size, PP.lf_step = its step.  -> eax: -1
; for a corrupt MI record, else >= 0.
lf_seg_store:
    call lf_seg
    test eax, eax
    js .out
    mov [r15 + PPB + PP.lf_step], ecx
    mov ecx, [r15 + PPB + PP.lf_k]
    mov [r15 + PPB + PP.lfr + LFR_FSIZE + rcx], al
    or [r15 + PPB + PP.lf_any], eax
    mov [r15 + PPB + PP.lfr + LFR_LIMIT + rcx], dl
    shr edx, 8
    mov [r15 + PPB + PP.lfr + LFR_BLIMIT + rcx], dl
    shr edx, 8
    mov [r15 + PPB + PP.lfr + LFR_THRESH + rcx], dl
    mov eax, [r15 + PPB + PP.lf_k]
    inc eax
    mov [r15 + PPB + PP.lfr + LFR_COUNT], eax
.out:
    ret

; lf_run(edi = first row, esi = first col): the run record's samples start
; at the q0 of that segment, x = col * 4 >> subX, y = row * 4 >> subY;
; -> eax of the KT.lf_run4 kernel.
lf_run:
    mov eax, [r15 + PPB + PP.lf_plane]
    mov ecx, [r15 + PPB + PP.suby + rax*4]
    lea edx, [rdi * 4]
    shr edx, cl                     ; y
    mov ecx, [r15 + PPB + PP.subx + rax*4]
    lea r8d, [rsi * 4]
    shr r8d, cl                     ; x
    mov eax, [r15 + PPB + PP.lfr + LFR_STRIDE]
    imul rdx, rax
    add rdx, r8
    add rdx, rdx
    add rdx, [r15 + PPB + PP.lf_base]
    mov [r15 + PPB + PP.lfr + LFR_BASE], rdx
    lea rdi, [r15 + PPB + PP.lfr]
    jmp qword [r15 + AV1D.kt + KT.lf_run4]


; av1_post_loop_filter() -> eax: 7.14 over the frame, in place (after
; av1_post_setup).
av1_post_loop_filter:
    push rbx
    push r12
    push r13
    call av1_post_lf_begin
    xor r12d, r12d                  ; plane
.plane:
    cmp r12d, [r15 + AV1D.NumPlanes]
    jae .ok
    test r12d, r12d
    jz .filter_plane
    cmp dword [r15 + AV1D.loop_filter_level + 4 + r12*4], 0
    je .next_plane
.filter_plane:
    xor r13d, r13d                  ; pass
.pass:
    mov edi, r12d
    mov esi, r13d
    xor edx, edx
    mov ecx, [r15 + AV1D.MiRows]
    mov r8, [r15 + PPB + PP.cur + r12*8]
    call av1_post_lf_rows
    test eax, eax
    jnz .out
    inc r13d
    cmp r13d, 2
    jb .pass
.next_plane:
    inc r12d
    jmp .plane
.ok:
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    ret

; av1_post_lf_vband(edi = band) -> eax: the vertical-edge pass (pass 0) of
; every filtered plane over MI rows [band * LF_BAND_MI, +LF_BAND_MI), after
; av1_post_setup and av1_post_lf_begin.  A vertical edge filters along its
; row only, so bands of pass 0 run concurrently, each on its own context
; copy (the PP state lf_seg / the run record keep); pass 1 of the band
; follows (av1_post_lf_hband).
av1_post_lf_vband:
    push rbx
    push r12
    push r13
    mov r13d, edi
    shl r13d, LF_BAND_SHIFT         ; first MI row
    xor r12d, r12d                  ; plane
.plane:
    cmp r12d, [r15 + AV1D.NumPlanes]
    jae .ok
    test r12d, r12d
    jz .filter
    cmp dword [r15 + AV1D.loop_filter_level + 4 + r12*4], 0
    je .next
.filter:
    mov edi, r12d
    xor esi, esi
    mov edx, r13d
    lea ecx, [r13 + LF_BAND_MI]
    cmp ecx, [r15 + AV1D.MiRows]
    jbe .end
    mov ecx, [r15 + AV1D.MiRows]
.end:
    mov r8, [r15 + PPB + PP.cur + r12*8]
    call av1_post_lf_rows
    test eax, eax
    jnz .out
.next:
    inc r12d
    jmp .plane
.ok:
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    ret

; av1_post_lf_hband(edi = band) -> eax: the horizontal-edge pass (pass 1)
; of every filtered plane over MI rows [band * LF_BAND_MI, +LF_BAND_MI)
; when the frame deblocks, then every restored plane's stripe boundary rows
; of boundary band + 1 (lpf_save_boundary), after av1_post_setup and
; av1_post_lf_begin.  A band's horizontal edges read at most 7 rows above
; its top and change at most 6 (filter length 14), inside one transform
; block below (no transform block crosses a 64-luma-row boundary), so band
; b runs after pass 0 of bands b - 1 and b and pass 1 of band b - 1; the
; saved rows SS_(b+1) - 2 .. SS_(b+1) + 1 lie in band b, above every row
; pass 1 of band b + 1 changes.  Bands run in their own context copies
; (the PP state of av1_post_lf_rows).
av1_post_lf_hband:
    push rbx
    push r12
    push r13
    mov r13d, edi
    mov ebx, edi
    shl r13d, LF_BAND_SHIFT         ; first MI row
    xor r12d, r12d                  ; plane
    mov eax, [r15 + AV1D.loop_filter_level]
    or eax, [r15 + AV1D.loop_filter_level + 4]
    jz .lpf
.plane:
    cmp r12d, [r15 + AV1D.NumPlanes]
    jae .lpf
    test r12d, r12d
    jz .filter
    cmp dword [r15 + AV1D.loop_filter_level + 4 + r12*4], 0
    je .next
.filter:
    mov edi, r12d
    mov esi, 1
    mov edx, r13d
    lea ecx, [r13 + LF_BAND_MI]
    cmp ecx, [r15 + AV1D.MiRows]
    jbe .end
    mov ecx, [r15 + AV1D.MiRows]
.end:
    mov r8, [r15 + PPB + PP.cur + r12*8]
    call av1_post_lf_rows
    test eax, eax
    jnz .out
.next:
    inc r12d
    jmp .plane
.lpf:
    xor r12d, r12d
.save:
    cmp r12d, [r15 + AV1D.NumPlanes]
    jae .ok
    mov edi, r12d
    lea esi, [rbx + 1]
    call lpf_save_boundary
    inc r12d
    jmp .save
.ok:
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    ret

; av1_post_lf_bands() -> eax: the pass-0 band count (0 when the frame is
; not deblocked: loop_filter_level[0] and [1] are 0).
av1_post_lf_bands:
    xor eax, eax
    mov ecx, [r15 + AV1D.loop_filter_level]
    or ecx, [r15 + AV1D.loop_filter_level + 4]
    jz .out
    mov eax, [r15 + AV1D.MiRows]
    add eax, LF_BAND_MI - 1
    shr eax, LF_BAND_SHIFT
.out:
    ret

; lf_seg(edi = row, esi = col) -> eax: the edge loop filter process (7.14.2)
; decisions of the segment at MI (row, col) for PP.lf_plane / PP.lf_pass:
; eax = filter size (7.14.3; 0 when the segment is not filtered, -1 for a
; corrupt MI record), edx = PP.lim_tab entry of its level (7.14.4: the
; segment's, or its previous block's when that is 0), ecx = segments
; (across the edge direction) to the next one that can be a transform edge:
; the transform block's remaining width (height) in 4-sample units, as every
; segment of one transform block holds the same LoopfilterTxSizes.  Clobbers
; rsi, rdi, r8-r11.
LS_ROW   = 0
LS_COL   = 4
LS_TXSZ  = 8
LS_STEP  = 12
lf_seg:
    push rbx
    push rbp
    push r12
    sub rsp, 16
    mov r12d, [r15 + PPB + PP.lf_plane]
    mov ebx, [r15 + PPB + PP.subx + r12*4]
    mov ebp, [r15 + PPB + PP.suby + r12*4]
    mov dword [rsp + LS_STEP], 1
    ; onScreen, and not the frame's left / top edge
    lea r8d, [rsi * 4]              ; x
    cmp r8d, [r15 + AV1D.FrameWidth]
    jae .none
    lea r9d, [rdi * 4]              ; y
    cmp r9d, [r15 + AV1D.FrameHeight]
    jae .none
    mov ecx, ebx
    shr r8d, cl                     ; xP
    mov ecx, ebp
    shr r9d, cl                     ; yP
    cmp dword [r15 + PPB + PP.lf_pass], 0
    jne .on_h
    test r8d, r8d
    jz .none
    jmp .on_ok
.on_h:
    test r9d, r9d
    jz .none
    mov r8d, r9d                    ; position across the edge
.on_ok:
    or edi, ebp                     ; row |= subY
    or esi, ebx                     ; col |= subX
    mov [rsp + LS_ROW], edi
    mov [rsp + LS_COL], esi
    ; txSz = LoopfilterTxSizes[plane][row >> subY][col >> subX]
    mov eax, edi
    mov ecx, ebp
    shr eax, cl
    mov edx, esi
    mov ecx, ebx
    shr edx, cl
    AV1_MI_ADDR r10, r10d, eax, edx
    movzx eax, byte [r10 + MI.lf_tx_y + r12]
    cmp eax, TX_SIZES_ALL
    jae .format
    mov [rsp + LS_TXSZ], eax
    ; planeSize = get_plane_residual_size(MiSize, plane)
    AV1_MI_ADDR r11, r11d, edi, esi
    movzx ecx, byte [r11 + MI.size]
    cmp ecx, BLOCK_SIZES
    jae .format
    shl ecx, 2
    lea ecx, [rcx + rbx*2]
    add ecx, ebp
    movzx ecx, byte [av1_subsampled_size + rcx]
    cmp ecx, BLOCK_INVALID
    je .format
    cmp dword [r15 + PPB + PP.lf_pass], 0
    jne .horz
    movzx edx, byte [av1_tx_width_log2 + rax]
    movzx r9d, byte [av1_mi_width_log2 + rcx]
    jmp .edges
.horz:
    movzx edx, byte [av1_tx_height_log2 + rax]
    movzx r9d, byte [av1_mi_height_log2 + rcx]
.edges:
    ; isTxEdge; the step to the transform block's next edge
    mov ecx, edx
    mov r10d, 1
    shl r10d, cl
    dec r10d
    mov eax, r8d
    and eax, r10d                   ; offset inside the transform block
    lea r10d, [r10 + 1]
    sub r10d, eax
    shr r10d, 2
    mov [rsp + LS_STEP], r10d
    test eax, eax
    jnz .none
    ; applyFilter = isBlockEdge || !skip || isIntra
    lea ecx, [r9 + MI_SIZE_LOG2]
    mov r10d, 1
    shl r10d, cl
    dec r10d
    test r8d, r10d
    jz .apply
    cmp byte [r11 + MI.skip], 0
    je .apply
    cmp byte [r11 + MI.ref0], INTRA_FRAME
    jle .apply
    jmp .none
.apply:
    ; prevRow = row - (dy << subY), prevCol = col - (dx << subX)
    mov eax, edi
    mov edx, esi
    cmp dword [r15 + PPB + PP.lf_pass], 0
    jne .prev_h
    mov ecx, ebx
    mov r8d, 1
    shl r8d, cl
    sub edx, r8d
    jmp .prev_ok
.prev_h:
    mov ecx, ebp
    mov r8d, 1
    shl r8d, cl
    sub eax, r8d
.prev_ok:
    mov [rsp + LS_ROW], eax         ; the previous position from here on
    mov [rsp + LS_COL], edx
    mov ecx, ebp
    shr eax, cl
    mov ecx, ebx
    shr edx, cl
    AV1_MI_ADDR r10, r10d, eax, edx
    movzx edx, byte [r10 + MI.lf_tx_y + r12]    ; prevTxSz
    cmp edx, TX_SIZES_ALL
    jae .format
    ; filterSize (7.14.3) = Min(the two sizes across the edge, 16 luma /
    ; 8 chroma)
    mov eax, [rsp + LS_TXSZ]
    lea r8, [av1_tx_width_log2]
    lea r9, [av1_tx_height_log2]
    cmp dword [r15 + PPB + PP.lf_pass], 0
    cmovne r8, r9
    movzx eax, byte [r8 + rax]
    movzx edx, byte [r8 + rdx]
    cmp eax, edx
    cmova eax, edx
    mov edx, 4
    test r12d, r12d
    jz .cap
    mov edx, 3
.cap:
    cmp eax, edx
    cmova eax, edx
    mov ebx, 1
    mov ecx, eax
    shl ebx, cl                     ; filter size
    ; level of the segment, else of the previous block
    mov rax, r11
    call lf_level
    test eax, eax
    jnz .have_lvl
    mov eax, [rsp + LS_ROW]
    mov edx, [rsp + LS_COL]
    AV1_MI_ADDR rax, eax, eax, edx
    call lf_level
    test eax, eax
    jz .none
.have_lvl:
    mov edx, [r15 + PPB + PP.lim_tab + rax*4]
    mov eax, ebx
    jmp .out
.none:
    xor eax, eax
    jmp .out
.format:
    mov eax, -1
.out:
    mov ecx, [rsp + LS_STEP]
    add rsp, 16
    pop r12
    pop rbp
    pop rbx
    ret

; lf_level(rax = MI record) -> eax: the adaptive filter strength process
; (7.14.4) for index i = PP.lf_i (plane ? plane + 1 : pass) with
; DeltaLFs[PP.lf_dlf].  Clobbers rcx, rdx, r9.
lf_level:
    mov r9d, [r15 + PPB + PP.lf_i]
    mov ecx, [r15 + PPB + PP.lf_dlf]
    movsx edx, byte [rax + MI.delta_lf + rcx]
    add edx, [r15 + AV1D.loop_filter_level + r9*4]
    LF_CLIP edx
    cmp dword [r15 + AV1D.segmentation_enabled], 0
    je .seg_done
    movzx ecx, byte [rax + MI.segment_id]
    imul ecx, ecx, SEG_LVL_MAX
    add ecx, SEG_LVL_ALT_LF_Y_V
    add ecx, r9d
    cmp byte [r15 + AV1D.FeatureEnabled + rcx], 0
    je .seg_done
    movsx ecx, word [r15 + AV1D.FeatureData + rcx*2]
    add edx, ecx
    LF_CLIP edx
.seg_done:
    cmp dword [r15 + AV1D.loop_filter_delta_enabled], 0
    je .done
    mov r9d, edx                    ; lvlSeg
    mov ecx, edx
    shr ecx, 5                      ; nShift
    push rbx
    movsx ebx, byte [rax + MI.ref0]
    movsx edx, byte [r15 + AV1D.loop_filter_ref_deltas + rbx]
    shl edx, cl
    add r9d, edx
    test ebx, ebx
    jz .clip                        ; INTRA_FRAME: the ref delta only
    movzx ebx, byte [rax + MI.y_mode]
    xor edx, edx                    ; modeType: 1 unless intra-like
    cmp ebx, NEARESTMV
    jb .mode
    cmp ebx, GLOBALMV
    je .mode
    cmp ebx, GLOBAL_GLOBALMV
    je .mode
    mov edx, 1
.mode:
    movsx edx, byte [r15 + AV1D.loop_filter_mode_deltas + rdx]
    shl edx, cl
    add r9d, edx
.clip:
    pop rbx
    mov edx, r9d
    LF_CLIP edx
.done:
    mov eax, edx
    ret

; ===========================================================================
; 7.15 CDEF process
; ===========================================================================

; cdef_active(edi = r, esi = c) -> eax = cdef_idx[r & ~15][c & ~15] when it
; selects filtering with a nonzero strength, else -1.
cdef_active:
    mov eax, edi
    shr eax, 4
    imul eax, [r15 + AV1D.cdef_stride]
    mov ecx, esi
    shr ecx, 4
    add eax, ecx
    mov rdx, [r15 + AV1D.cdef_idx]
    movsx eax, byte [rdx + rax]
    test eax, eax
    js .none
    movzx ecx, byte [r15 + AV1D.cdef_y_pri_strength + rax]
    or cl, [r15 + AV1D.cdef_y_sec_strength + rax]
    cmp dword [r15 + AV1D.NumPlanes], 1
    je .check
    or cl, [r15 + AV1D.cdef_uv_pri_strength + rax]
    or cl, [r15 + AV1D.cdef_uv_sec_strength + rax]
.check:
    test cl, cl
    jz .none
    ret
.none:
    mov eax, -1
    ret

; av1_post_cdef() -> eax: 7.15 over the frame on the caller, composed of the
; band entries below (every band, then every band's store).
av1_post_cdef:
    push rbx
    push r12
    sub rsp, 8
    call av1_post_cdef_prepare
    test eax, eax
    jz .done                        ; no 64x64 block filters
    mov ebx, eax                    ; bands
    xor r12d, r12d
.band:
    cmp r12d, ebx
    jae .store
    mov edi, r12d
    xor esi, esi                    ; the context's own band record
    call av1_post_cdef_band
    test eax, eax
    jnz .out
    inc r12d
    jmp .band
.store:
    xor r12d, r12d
.stored:
    cmp r12d, ebx
    jae .done
    mov edi, r12d
    call av1_post_cdef_store
    inc r12d
    jmp .stored
.done:
    xor eax, eax
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; av1_post_cdef_prepare() -> eax: 0 when every strength preset of the frame
; (the 1 << cdef_bits entries cdef_idx can select) is zero, so no 64x64
; block filters (CdefFrame = CurrFrame; this also covers CodedLossless,
; allow_intrabc and enable_cdef = 0, which read_cdef maps to one zero
; preset), else the number of bands of CDEF_BAND_MI MI rows, whose filter
; and store skip the blocks cdef_active rejects.  Writes the frame
; constants of the av1_cdef_block record into PP.cbb, the template every
; band copies.  After av1_post_setup and deblocking.
av1_post_cdef_prepare:
    push rbx
    mov ecx, [r15 + AV1D.cdef_bits]
    mov edx, 1
    shl edx, cl                     ; presets
    xor eax, eax
    xor ecx, ecx
.preset:
    or al, [r15 + AV1D.cdef_y_pri_strength + rcx]
    or al, [r15 + AV1D.cdef_y_sec_strength + rcx]
    cmp dword [r15 + AV1D.NumPlanes], 1
    je .preset_next
    or al, [r15 + AV1D.cdef_uv_pri_strength + rcx]
    or al, [r15 + AV1D.cdef_uv_sec_strength + rcx]
.preset_next:
    inc ecx
    cmp ecx, edx
    jb .preset
    test al, al
    jnz .active
    xor eax, eax
    jmp .out
.active:
    lea rbx, [r15 + PPB + PP.cbb]
    mov eax, [r15 + AV1D.CdefDamping]
    mov [rbx + CBB_DAMP], eax
    mov eax, [r15 + AV1D.BitDepth]
    mov [rbx + CBB_BITDEPTH], eax
    mov eax, [r15 + AV1D.subsampling_x]
    mov [rbx + CBB_SUBX], eax
    mov eax, [r15 + AV1D.subsampling_y]
    mov [rbx + CBB_SUBY], eax
    mov eax, [r15 + AV1D.NumPlanes]
    mov [rbx + CBB_NUMPLANES], eax
    xor ecx, ecx
.planes:
    mov rax, [r15 + PPB + PP.cur + rcx*8]
    mov [rbx + CBB_SRC_Y + rcx*8], rax
    mov eax, [r15 + PPB + PP.stride + rcx*4]
    mov [rbx + CBB_STRIDE_Y + rcx*4], eax
    mov rax, [r15 + AV1D.cdef_out + rcx*8] ; CdefFrame, CurrFrame's geometry
    mov [rbx + CBB_DST_Y + rcx*8], rax
    inc ecx
    cmp ecx, 3
    jb .planes
    xor eax, eax
    mov [rbx + CBB_MI_COL_START], eax
    mov [rbx + CBB_MI_ROW_START], eax
    mov [rbx + CBB_DIR_OUT], rax
    mov [rbx + CBB_VAR_OUT], rax
    mov eax, [r15 + AV1D.MiCols]
    mov [rbx + CBB_MI_COL_END], eax
    mov [rbx + CBB_SKIP_STRIDE], eax
    mov eax, [r15 + AV1D.MiRows]
    mov [rbx + CBB_MI_ROW_END], eax
    add eax, CDEF_BAND_MI - 1
    shr eax, CDEF_BAND_SHIFT
.out:
    pop rbx
    ret

; av1_post_cdef_band(edi = band, rsi = band record (CDEF_BAND_REC bytes,
; 8-byte aligned) or 0 for the context's own PP.cbb / PP.skip_map) -> eax
; AV1_OK / AV1_EINVAL: filters the 64x64 blocks of MI rows [band *
; CDEF_BAND_MI, +CDEF_BAND_MI) out of place into AV1D.cdef_out.  Reads
; CurrFrame (unchanged until the stores), MI and the CDEF parameters only,
; so bands with distinct records run concurrently.
av1_post_cdef_band:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov r14d, edi
    lea rbx, [r15 + PPB + PP.cbb]
    lea rbp, [r15 + PPB + PP.skip_map]
    test rsi, rsi
    jz .rows
    mov rdi, rsi                    ; the band's copy of the frame template
    mov r12, rsi
    lea rsi, [r15 + PPB + PP.cbb]
    mov ecx, CBB_SIZE / 8
    rep movsq
    mov rbx, r12
    lea rbp, [r12 + CDEF_BAND_SKIP]
.rows:
    mov r12d, r14d
    shl r12d, CDEF_BAND_SHIFT       ; r
    add r14d, 1
    shl r14d, CDEF_BAND_SHIFT
    cmp r14d, [r15 + AV1D.MiRows]
    jbe .row
    mov r14d, [r15 + AV1D.MiRows]   ; end
.row:
    cmp r12d, r14d
    jae .done
    ; Skips of MI rows r and r + 1; the record's skip base is biased by
    ; -r * MiCols so that the kernel's [r * stride + c] lands in row 0.
    xor r13d, r13d
.map:
    cmp r13d, [r15 + AV1D.MiCols]
    jae .mapped
    AV1_MI_ADDR rax, eax, r12d, r13d
    mov cl, [rax + MI.skip]
    mov [rbp + r13], cl
    mov ecx, [r15 + AV1D.mi_stride]
    shl rcx, 5
    mov cl, [rax + rcx + MI.skip]
    mov eax, [r15 + AV1D.MiCols]
    add eax, r13d
    mov [rbp + rax], cl
    inc r13d
    jmp .map
.mapped:
    mov eax, r12d
    imul eax, [r15 + AV1D.MiCols]
    mov rcx, rbp
    sub rcx, rax
    mov [rbx + CBB_SKIP], rcx
    mov [rbx + CBB_R], r12d
    xor r13d, r13d                  ; c
.col:
    cmp r13d, [r15 + AV1D.MiCols]
    jae .next_row
    mov edi, r12d
    mov esi, r13d
    call cdef_active
    test eax, eax
    js .next_col
    mov [rbx + CBB_C], r13d
    movzx ecx, byte [r15 + AV1D.cdef_y_pri_strength + rax]
    mov [rbx + CBB_Y_PRI], ecx
    movzx ecx, byte [r15 + AV1D.cdef_y_sec_strength + rax]
    mov [rbx + CBB_Y_SEC], ecx
    movzx ecx, byte [r15 + AV1D.cdef_uv_pri_strength + rax]
    mov [rbx + CBB_UV_PRI], ecx
    movzx ecx, byte [r15 + AV1D.cdef_uv_sec_strength + rax]
    mov [rbx + CBB_UV_SEC], ecx
    mov rdi, rbx
    call qword [r15 + AV1D.kt + KT.cdef_block]
    test eax, eax
    jnz .einval
.next_col:
    add r13d, 2
    jmp .col
.next_row:
    add r12d, 2
    jmp .row
.done:
    xor eax, eax
    jmp .out
.einval:
    mov eax, AV1_EINVAL
.out:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; av1_post_cdef_store(edi = band): copies the band's filtered 64x64 blocks
; (every 8x8 block of a filtering 64x64 block; the kernel wrote skipped
; ones unchanged) from AV1D.cdef_out into CurrFrame.  After the band and
; both neighbour bands were filtered (they read its 2 edge rows); stores of
; distinct bands run concurrently.
av1_post_cdef_store:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov r12d, edi
    shl r12d, CDEF_BAND_SHIFT       ; first MI row
    xor r13d, r13d                  ; c
.col:
    cmp r13d, [r15 + AV1D.MiCols]
    jae .done
    mov edi, r12d
    mov esi, r13d
    call cdef_active
    test eax, eax
    js .next
    xor r14d, r14d                  ; plane
.plane:
    cmp r14d, [r15 + AV1D.NumPlanes]
    jae .next
    mov ecx, [r15 + PPB + PP.subx + r14*4]
    mov ebx, r13d
    shl ebx, 2
    shr ebx, cl                     ; x0
    mov eax, [r15 + AV1D.MiCols]
    inc eax
    and eax, -2                     ; 8x8 blocks cover MiCols rounded to 2
    lea edx, [r13 + 16]
    cmp edx, eax
    cmova edx, eax
    shl edx, 2
    shr edx, cl                     ; x1
    sub edx, ebx                    ; width
    mov ecx, [r15 + PPB + PP.suby + r14*4]
    mov eax, [r15 + AV1D.MiRows]
    inc eax
    and eax, -2
    lea ebp, [r12 + 16]
    cmp ebp, eax
    cmova ebp, eax
    sub ebp, r12d
    shl ebp, 2
    shr ebp, cl                     ; rows
    mov eax, r12d
    shl eax, 2
    shr eax, cl                     ; y0
    mov r8d, [r15 + PPB + PP.stride + r14*4]
    add r8d, r8d                    ; stride bytes
    imul rax, r8
    lea r9, [rax + rbx*2]
    mov rdi, [r15 + PPB + PP.cur + r14*8]
    add rdi, r9
    mov rsi, [r15 + AV1D.cdef_out + r14*8]
    add rsi, r9
    mov ecx, ebp
    call av_copy_plane
    inc r14d
    jmp .plane
.next:
    add r13d, 16
    jmp .col
.done:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ===========================================================================
; Stripe boundary rows (7.17.6 UpscaledCurrFrame samples)
; ===========================================================================

; lpf_count(edx = plane) -> eax = number of stripe boundaries b >= 1 with
; StripeStartY_b = (64 * b - 8) >> subY <= PlaneEndY.  Clobbers ecx, r8d.
lpf_count:
    mov ecx, [r15 + PPB + PP.suby + rdx*4]
    mov r8d, [r15 + AV1D.FrameHeight]
    add r8d, ecx
    shr r8d, cl
    dec r8d                         ; PlaneEndY
    xor eax, eax
.next:
    inc eax
    push rax
    shl eax, 6
    sub eax, 8
    shr eax, cl
    cmp eax, r8d
    pop rax
    jbe .next
    dec eax
    ret

; lpf_base(edx = plane, eax = b >= 1) -> rax: plane base for the 4 saved rows
; of boundary b, biased so that row SS_b - 2 is the group's first row.
; Clobbers ecx, r8, r9.
lpf_base:
    mov r9d, [r15 + PPB + PP.stride + rdx*4]
    add r9d, r9d                    ; stride bytes
    lea r8d, [rax*4 + PL_LPF - 4]   ; group row in the line buffer
    shl eax, 6
    sub eax, 8
    mov ecx, [r15 + PPB + PP.suby + rdx*4]
    shr eax, cl
    sub eax, 2                      ; SS_b - 2
    sub r8d, eax
    movsxd rax, r8d
    imul rax, r9
    add rax, [r15 + AV1D.post_lines + rdx*8]
    ret

; av1_post_lpf_save: after deblocking, before CDEF, keeps CurrFrame rows
; SS_b - 2 .. SS_b + 1 of every stripe boundary for each restored plane
; (lpf_save_plane).
av1_post_lpf_save:
    push r12
    xor r12d, r12d
.plane:
    cmp r12d, [r15 + AV1D.NumPlanes]
    jae .done
    mov edi, r12d
    call lpf_save_plane
    inc r12d
    jmp .plane
.done:
    pop r12
    ret

; lpf_save_plane(edi = plane): av1_post_lpf_save of one plane (every
; boundary, lpf_save_boundary).
lpf_save_plane:
    push rbx
    push r12
    push r13
    mov r12d, edi
    mov edx, edi
    call lpf_count
    mov r13d, eax
    mov ebx, 1                      ; b
.group:
    cmp ebx, r13d
    ja .done
    mov edi, r12d
    mov esi, ebx
    call lpf_save_boundary
    inc ebx
    jmp .group
.done:
    pop r13
    pop r12
    pop rbx
    ret

; lpf_save_boundary(edi = plane, esi = b >= 1): CurrFrame rows SS_b - 2 ..
; SS_b + 1 of stripe boundary b into the plane's line buffer when the plane
; is restored and the boundary exists (b <= lpf_count).  Columns: the
; MiCols area the upscaler reads ((MiCols >> subX) * 8).
lpf_save_boundary:
    push rbx
    push rbp
    push r12
    push r13
    sub rsp, 8
    mov r12d, edi
    mov r13d, esi
    cmp dword [r15 + AV1D.UsesLr], 0
    je .done
    cmp dword [r15 + AV1D.FrameRestorationType + r12*4], RESTORE_NONE
    je .done
    mov edx, r12d
    call lpf_count
    cmp r13d, eax
    ja .done
    mov edx, r12d
    mov eax, r13d
    call lpf_base
    mov ebx, r13d
    shl ebx, 6
    sub ebx, 8
    mov ecx, [r15 + PPB + PP.suby + r12*4]
    shr ebx, cl
    sub ebx, 2                      ; first row SS_b - 2
    mov r8d, [r15 + PPB + PP.stride + r12*4]
    add r8d, r8d
    mov ebp, ebx
    imul rbp, r8
    mov rdi, rbp
    add rdi, rax                    ; group start in the line buffer
    mov rsi, [r15 + PPB + PP.cur + r12*8]
    add rsi, rbp
    mov edx, [r15 + AV1D.MiCols]
    mov ecx, [r15 + PPB + PP.subx + r12*4]
    shr edx, cl
    shl edx, MI_SIZE_LOG2
    mov ecx, 4
    call av_copy_plane
.done:
    add rsp, 8
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ===========================================================================
; 7.16 Upscaling process
; ===========================================================================

; upscale_row(rdi = row, edx = plane) -> eax: upscales one plane row in
; place through the row buffer PL_ROW.
upscale_row:
    push rbx
    push r12
    sub rsp, 40
    mov ebx, edx
    mov r12, rdi
    mov r10d, [r15 + PPB + PP.stride + rbx*4]
    add r10d, r10d
    mov [rsp + 0], r10                  ; dst stride (bytes)
    mov [rsp + 8], r10                  ; src stride
    mov eax, [r15 + AV1D.BitDepth]
    mov [rsp + 16], rax
    ; row buffer <- the maxX + 1 source samples
    mov rsi, rdi
    mov rdi, [r15 + AV1D.post_lines + rbx*8]
    imul eax, r10d, PL_ROW
    add rdi, rax
    mov [rsp + 24], rdi
    mov ecx, [r15 + PPB + PP.subx + rbx*4]
    mov edx, [r15 + AV1D.MiCols]
    shr edx, cl
    shl edx, MI_SIZE_LOG2
    mov ecx, edx
    rep movsw
    mov ecx, [r15 + PPB + PP.subx + rbx*4]
    mov edx, [r15 + AV1D.FrameWidth]
    add edx, ecx
    shr edx, cl                         ; downscaledPlaneW
    mov eax, [r15 + AV1D.UpscaledWidth]
    add eax, ecx
    shr eax, cl                         ; upscaledPlaneW
    mov r8d, [r15 + AV1D.MiCols]
    shr r8d, cl
    shl r8d, MI_SIZE_LOG2
    dec r8d                             ; maxX = miW * MI_SIZE - 1
    mov r9d, 1
    mov ecx, eax
    mov rdi, r12
    mov rsi, [rsp + 24]
    call av1_superres_upscale
    test eax, eax
    jz .out
    mov eax, AV1_EFORMAT                ; upscaledPlaneW <= downscaledPlaneW
.out:
    add rsp, 40
    pop r12
    pop rbx
    ret

; av1_post_upscale() -> eax: UpscaledCdefFrame in place of CdefFrame, and the saved
; stripe boundary rows of CurrFrame become rows of UpscaledCurrFrame.
av1_post_upscale:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    xor eax, eax
    cmp dword [r15 + AV1D.use_superres], 0
    je .out
    xor r12d, r12d
.plane:
    cmp r12d, [r15 + AV1D.NumPlanes]
    jae .ok
    mov r13d, [r15 + PPB + PP.stride + r12*4]
    add r13d, r13d                      ; stride bytes
    mov ecx, [r15 + PPB + PP.suby + r12*4]
    mov ebp, [r15 + AV1D.FrameHeight]
    add ebp, ecx
    shr ebp, cl                         ; planeH
    mov rbx, [r15 + PPB + PP.cur + r12*8]
.row:
    test ebp, ebp
    jz .lpf
    mov rdi, rbx
    mov edx, r12d
    call upscale_row
    test eax, eax
    jnz .out
    add rbx, r13
    dec ebp
    jmp .row
.lpf:
    cmp dword [r15 + AV1D.UsesLr], 0
    je .next_plane
    cmp dword [r15 + AV1D.FrameRestorationType + r12*4], RESTORE_NONE
    je .next_plane
    mov edx, r12d
    call lpf_count
    lea ebp, [rax*4]
    mov rbx, [r15 + AV1D.post_lines + r12*8]
    imul eax, r13d, PL_LPF
    add rbx, rax
.lpf_row:
    test ebp, ebp
    jz .next_plane
    mov rdi, rbx
    mov edx, r12d
    call upscale_row
    test eax, eax
    jnz .out
    add rbx, r13
    dec ebp
    jmp .lpf_row
.next_plane:
    inc r12d
    jmp .plane
.ok:
    xor eax, eax
.out:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ===========================================================================
; 7.17 Loop restoration process
; ===========================================================================
LP_PLANE   = 0
LP_W       = 4      ; Round2(UpscaledWidth, subX)
LP_H       = 8      ; Round2(FrameHeight, subY)
LP_UNIT    = 12     ; LoopRestorationSize[plane]
LP_UROWS   = 16
LP_UCOLS   = 20
LP_Y       = 24
LP_X       = 28
LP_BH      = 32     ; 8 >> subY
LP_UROW    = 36
LP_K       = 40     ; line buffer of this block row (0 / 1)
LP_PY      = 44     ; previous block row: y, rows, unit row, line buffer
LP_PH      = 48
LP_PUROW   = 52
LP_PK      = 56
LP_SB      = 60     ; stride bytes
LP_SIZE    = 64
assert LP_SIZE <= PP_LP_BYTES

; av1_post_lr() -> eax: 7.17 over the frame, in place (after av1_post_setup
; and, for the stripe boundary rows, av1_post_lpf_save before CDEF): every
; av1_post_lr_job on the caller.
av1_post_lr:
    push rbx
    push r12
    sub rsp, 8
    call av1_post_lr_jobs
    mov ebx, eax
    xor r12d, r12d
.job:
    cmp r12d, ebx
    jae .ok
    mov edi, r12d
    xor esi, esi
    call av1_post_lr_job
    test eax, eax
    jnz .out
    inc r12d
    jmp .job
.ok:
    xor eax, eax
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; av1_post_lr_jobs() -> eax: the loop restoration jobs of the frame, one per
; 64-luma-row stripe (7.17.1: StripeStartY = 64 * s - 8) of every restored
; plane, plane by plane (AV1D.lr_jobs[plane] each), 0 when UsesLr is 0.
; A stripe's filtering reads CdefFrame only inside the stripe (7.17.6
; get_source_sample takes the rows beyond it from the saved boundary rows,
; av1_post_lpf_save) and writes only the stripe's rows, so the jobs run
; concurrently when each has its own LR rows.  After av1_post_setup.
av1_post_lr_jobs:
    xor eax, eax                    ; total
    xor edx, edx                    ; plane
.plane:
    xor r8d, r8d                    ; stripes of the plane
    cmp dword [r15 + AV1D.UsesLr], 0
    je .store
    cmp edx, [r15 + AV1D.NumPlanes]
    jae .store
    cmp dword [r15 + AV1D.FrameRestorationType + rdx*4], RESTORE_NONE
    je .store
    ; last plane row Round2(FrameHeight, subY) - 1, its stripe + 1
    mov ecx, [r15 + PPB + PP.suby + rdx*4]
    mov r8d, [r15 + AV1D.FrameHeight]
    add r8d, ecx
    shr r8d, cl
    dec r8d
    shl r8d, cl
    add r8d, 8
    shr r8d, 6
    inc r8d
.store:
    mov [r15 + AV1D.lr_jobs + rdx*4], r8d
    add eax, r8d
    inc edx
    cmp edx, 3
    jb .plane
    ret

; av1_post_lr_job(edi = job < av1_post_lr_jobs, rsi = 16 rows of the luma
; plane stride for the LR output rows, or 0 for PP.lr_rows) -> eax: 7.17
; over one stripe of one plane, in place (av1_post_lr_plane, then
; av1_post_lr_row over the stripe's block rows, each written back once the
; next is filtered).  After av1_post_setup and av1_post_lr_jobs.
av1_post_lr_job:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov r14, rsi
    xor r12d, r12d                  ; plane
.find:
    cmp edi, [r15 + AV1D.lr_jobs + r12*4]
    jb .found
    sub edi, [r15 + AV1D.lr_jobs + r12*4]
    inc r12d
    jmp .find
.found:
    mov r13d, edi                   ; stripe
    mov edi, r12d
    call av1_post_lr_plane
    test eax, eax
    jnz .out
    test r14, r14
    jz .rows
    mov [r15 + PPB + PP.lr_rows + r12*8], r14
.rows:
    lea rbp, [r15 + PPB + PP.lp]
    ; plane rows [(64 s - 8) >> subY (0 for s = 0), (64 s + 56) >> subY)
    mov ecx, [r15 + PPB + PP.suby + r12*4]
    mov eax, r13d
    shl eax, 6
    lea r14d, [rax + 56]
    shr r14d, cl
    cmp r14d, [rbp + LP_H]
    cmova r14d, [rbp + LP_H]        ; end row
    sub eax, 8
    xor edx, edx
    test eax, eax
    cmovs eax, edx                  ; stripe 0 starts at row 0
    shr eax, cl
    mov ebx, eax                    ; y
    mov r13d, eax                   ; first row of the stripe
.row:
    cmp ebx, r14d
    jae .flush
    mov edi, ebx
    call av1_post_lr_row
    test eax, eax
    jnz .out
    ; this row is filtered: the previous one is no longer read
    cmp ebx, r13d
    je .remember
    push rcx
    sub rsp, 8
    call lr_write_back
    add rsp, 8
    pop rcx
.remember:
    mov [rbp + LP_PY], ebx
    mov [rbp + LP_PH], ecx
    mov eax, [rbp + LP_UROW]
    mov [rbp + LP_PUROW], eax
    mov eax, [rbp + LP_K]
    mov [rbp + LP_PK], eax
    add ebx, [rbp + LP_BH]
    jmp .row
.flush:
    call lr_write_back
    xor eax, eax
.out:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; av1_post_lr_plane(edi = plane) -> eax: the plane's restoration geometry
; (PP.lp), its LR output rows (PP.lr_rows: the PL_LR rows of
; AV1D.post_lines[plane]) and the plane constants of the av1_lr_block
; record, for av1_post_lr_row.  After av1_post_setup.
av1_post_lr_plane:
    push rbx
    push rbp
    push r12
    mov r12d, edi
    lea rbx, [r15 + PPB + PP.lr]
    lea rbp, [r15 + PPB + PP.lp]
    mov eax, [r15 + AV1D.BitDepth]
    mov [rbx + LR_BITDEPTH], eax
    lea rax, [r15 + PPB + PP.wiener]
    mov [rbx + LR_WIENER], rax
    lea rax, [r15 + PPB + PP.sgr_xqd]
    mov [rbx + LR_SGR_XQD], rax
    mov [rbp + LP_PLANE], r12d
    mov [rbx + LR_PLANE], r12d
    ; the LR output rows: the plane's line buffer (PL_LR), unless a job
    ; replaces them (av1_post_lr_job)
    assert PL_LR = 0
    mov rax, [r15 + AV1D.post_lines + r12*8]
    mov [r15 + PPB + PP.lr_rows + r12*8], rax
    mov ecx, [r15 + PPB + PP.subx + r12*4]
    mov eax, [r15 + AV1D.UpscaledWidth]
    add eax, ecx
    shr eax, cl
    mov [rbp + LP_W], eax
    dec eax
    mov [rbx + LR_PLANE_END_X], eax
    mov ecx, [r15 + PPB + PP.suby + r12*4]
    mov eax, [r15 + AV1D.FrameHeight]
    add eax, ecx
    shr eax, cl
    mov [rbp + LP_H], eax
    dec eax
    mov [rbx + LR_PLANE_END_Y], eax
    mov eax, 8
    shr eax, cl
    mov [rbp + LP_BH], eax
    mov eax, [r15 + AV1D.LoopRestorationSize + r12*4]
    test eax, eax
    jz .format
    mov [rbp + LP_UNIT], eax
    ; unitRows / unitCols = count_units_in_frame(unitSize, size)
    mov edi, eax
    mov esi, [rbp + LP_H]
    call av_count_units
    mov [rbp + LP_UROWS], eax
    mov edi, [rbp + LP_UNIT]
    mov esi, [rbp + LP_W]
    call av_count_units
    mov [rbp + LP_UCOLS], eax
    mov eax, [r15 + PPB + PP.stride + r12*4]
    mov [rbx + LR_STRIDE], eax
    add eax, eax
    mov [rbp + LP_SB], eax
    mov rax, [r15 + PPB + PP.cur + r12*8]
    mov [rbx + LR_CDEF], rax
    xor eax, eax
    jmp .out
.format:
    mov eax, AV1_EFORMAT
.out:
    pop r12
    pop rbp
    pop rbx
    ret

; av1_post_lr_row(edi = y, a multiple of 8 >> subY below LP_H) -> eax,
; rdx, ecx: LrFrame rows y .. y + ecx - 1 of every restored unit of the
; av1_post_lr_plane plane, written into row 8 * ((y / bh) & 1) of the LR
; rows PP.lr_rows; rdx = that buffer's base biased so that sample (x, y) is at rdx +
; (y * stride + x) * 2.  Units with RESTORE_NONE are not written.
av1_post_lr_row:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    lea rbx, [r15 + PPB + PP.lr]
    lea rbp, [r15 + PPB + PP.lp]
    mov r12d, [rbp + LP_PLANE]
    mov [rbp + LP_Y], edi
    mov eax, edi
    xor edx, edx
    div dword [rbp + LP_BH]
    and eax, 1
    mov [rbp + LP_K], eax
    ; stripe of luma row lumaY = y << subY (7.17.1)
    mov eax, [rbp + LP_Y]
    mov ecx, [r15 + PPB + PP.suby + r12*4]
    shl eax, cl
    add eax, 8
    mov r13d, eax                   ; lumaY + 8
    shr eax, 6                      ; stripeNum
    mov r14d, eax
    shl eax, 6
    sub eax, 8
    sar eax, cl                     ; StripeStartY
    mov [rbx + LR_STRIPE_START], eax
    mov edx, 64
    shr edx, cl
    lea eax, [rax + rdx - 1]
    mov [rbx + LR_STRIPE_END], eax
    ; rows above the stripe: boundary stripeNum, below: stripeNum + 1
    ; (a stripe without that neighbour never reads it: pass CurrFrame)
    mov rax, [r15 + PPB + PP.cur + r12*8]
    mov [rbx + LR_CURR], rax
    mov [rbx + LR_CURR_BELOW], rax
    test r14d, r14d
    jz .above_done
    mov edx, r12d
    mov eax, r14d
    call lpf_base
    mov [rbx + LR_CURR], rax
.above_done:
    mov eax, [rbx + LR_STRIPE_END]
    cmp eax, [rbx + LR_PLANE_END_Y]
    jge .below_done
    mov edx, r12d
    lea eax, [r14 + 1]
    call lpf_base
    mov [rbx + LR_CURR_BELOW], rax
.below_done:
    ; LrFrame rows of this block row go to line buffer row 8 * k of the
    ; LR rows (PP.lr_rows)
    mov eax, [rbp + LP_K]
    shl eax, 3
    sub eax, [rbp + LP_Y]
    movsxd rax, eax
    mov ecx, [rbp + LP_SB]
    imul rax, rcx
    add rax, [r15 + PPB + PP.lr_rows + r12*8]
    mov [rbx + LR_LR], rax
    ; unitRow = Min(unitRows - 1, ((lumaY + 8) >> subY) / unitSize)
    mov ecx, [r15 + PPB + PP.suby + r12*4]
    mov eax, r13d
    shr eax, cl
    xor edx, edx
    div dword [rbp + LP_UNIT]
    mov ecx, [rbp + LP_UROWS]
    dec ecx
    cmp eax, ecx
    cmova eax, ecx
    mov [rbp + LP_UROW], eax
    mov eax, [rbp + LP_Y]
    mov [rbx + LR_Y], eax
    mov ecx, [rbp + LP_H]
    sub ecx, eax
    cmp ecx, [rbp + LP_BH]
    cmova ecx, [rbp + LP_BH]
    mov [rbx + LR_H], ecx
    mov dword [rbp + LP_X], 0
.col:
    mov eax, [rbp + LP_X]
    cmp eax, [rbp + LP_W]
    jae .done
    mov [rbx + LR_X], eax
    mov ecx, [rbp + LP_W]
    sub ecx, eax
    mov edx, 8
    cmp ecx, edx
    cmova ecx, edx
    mov [rbx + LR_W], ecx
    xor edx, edx
    div dword [rbp + LP_UNIT]
    mov ecx, [rbp + LP_UCOLS]
    dec ecx
    cmp eax, ecx
    cmova eax, ecx                  ; unitCol
    mov ecx, [rbp + LP_UROW]
    imul ecx, [r15 + AV1D.lr_stride + r12*4]
    add eax, ecx
    shl eax, 4                      ; LRU_SIZE
    mov rsi, [r15 + AV1D.lr + r12*8]
    add rsi, rax
    movzx eax, byte [rsi + LRU.type]
    cmp eax, RESTORE_WIENER
    je .wiener
    cmp eax, RESTORE_SGRPROJ
    je .sgr
    cmp eax, RESTORE_NONE
    je .next_col
    jmp .format
.wiener:
    mov dword [rbx + LR_TYPE], LR_RESTORE_WIENER
    xor ecx, ecx
.wcoef:
    movsx eax, byte [rsi + LRU.wiener + rcx]
    mov [r15 + PPB + PP.wiener + rcx*4], eax
    inc ecx
    cmp ecx, 6
    jb .wcoef
    jmp .filter
.sgr:
    mov dword [rbx + LR_TYPE], LR_RESTORE_SGRPROJ
    movzx eax, byte [rsi + LRU.sgr_set]
    mov [rbx + LR_SGR_SET], eax
    movsx eax, word [rsi + LRU.sgr_xqd]
    mov [r15 + PPB + PP.sgr_xqd], eax
    movsx eax, word [rsi + LRU.sgr_xqd + 2]
    mov [r15 + PPB + PP.sgr_xqd + 4], eax
.filter:
    mov rdi, rbx
    call qword [r15 + AV1D.kt + KT.lr_block]
    test eax, eax
    jnz .einval
.next_col:
    add dword [rbp + LP_X], 8
    jmp .col
.done:
    mov rdx, [rbx + LR_LR]
    mov ecx, [rbx + LR_H]
    xor eax, eax
    jmp .out
.format:
    mov eax, AV1_EFORMAT
    jmp .out
.einval:
    mov eax, AV1_EINVAL
.out:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; lr_write_back (r12d = plane, PP.lp): copies the restored units of the
; previous block row (LP_PY / LP_PH / LP_PUROW, line buffer LP_PK) into the
; frame; RESTORE_NONE units are already final.
lr_write_back:
    push rbx
    push rbp
    push r13
    lea rbx, [r15 + PPB + PP.lp]
    xor ebp, ebp                    ; unit column
.unit:
    cmp ebp, [rbx + LP_UCOLS]
    jae .done
    mov eax, [rbx + LP_PUROW]
    imul eax, [r15 + AV1D.lr_stride + r12*4]
    add eax, ebp
    shl eax, 4                      ; LRU_SIZE
    mov rsi, [r15 + AV1D.lr + r12*8]
    cmp byte [rsi + rax + LRU.type], RESTORE_NONE
    je .next
    mov r13d, ebp
    imul r13d, [rbx + LP_UNIT]      ; x0
    lea edx, [rbp + 1]
    imul edx, [rbx + LP_UNIT]
    mov eax, [rbx + LP_UCOLS]
    dec eax
    cmp ebp, eax
    cmove edx, [rbx + LP_W]
    cmp edx, [rbx + LP_W]
    cmova edx, [rbx + LP_W]         ; x1
    sub edx, r13d
    jbe .next
    mov r8d, [rbx + LP_SB]
    mov eax, [rbx + LP_PY]
    imul rax, r8
    mov rdi, [r15 + PPB + PP.cur + r12*8]
    add rdi, rax
    lea rdi, [rdi + r13*2]
    mov eax, [rbx + LP_PK]
    shl eax, 3
    imul rax, r8
    mov rsi, [r15 + PPB + PP.lr_rows + r12*8]
    add rsi, rax
    lea rsi, [rsi + r13*2]
    mov ecx, [rbx + LP_PH]
    call av_copy_plane
.next:
    inc ebp
    jmp .unit
.done:
    pop r13
    pop rbp
    pop rbx
    ret

; ===========================================================================
; 7.18 Output process
; ===========================================================================
av1_output_frame:
    push rbx
    push r12
    push r13
    test rdi, rdi
    jz .einval
    mov rbx, rdi
    mov r12, [r15 + AV1D.out]
    test r12, r12
    jz .noframe
    ; intermediate output preparation (7.18.2): the held record carries
    ; RefUpscaledWidth / RefFrameHeight / subsampling / BitDepth
    mov rax, [r12 + FR.y]
    mov [rbx + AV1_FRAME.y], rax
    mov rax, [r12 + FR.u]
    mov [rbx + AV1_FRAME.u], rax
    mov rax, [r12 + FR.v]
    mov [rbx + AV1_FRAME.v], rax
    mov eax, [r12 + FR.stride_y]
    mov [rbx + AV1_FRAME.stride_y], eax
    mov eax, [r12 + FR.stride_uv]
    mov [rbx + AV1_FRAME.stride_uv], eax
    mov eax, [r12 + FR.upscaled_width]
    mov [rbx + AV1_FRAME.width], eax
    mov eax, [r12 + FR.frame_height]
    mov [rbx + AV1_FRAME.height], eax
    mov eax, [r12 + FR.render_width]
    mov [rbx + AV1_FRAME.render_width], eax
    mov eax, [r12 + FR.render_height]
    mov [rbx + AV1_FRAME.render_height], eax
    mov eax, [r12 + FR.bit_depth]
    mov [rbx + AV1_FRAME.bit_depth], eax
    mov eax, [r12 + FR.subsampling_x]
    mov [rbx + AV1_FRAME.subsampling_x], eax
    mov eax, [r12 + FR.subsampling_y]
    mov [rbx + AV1_FRAME.subsampling_y], eax
    mov eax, [r15 + AV1D.out_mono]
    mov [rbx + AV1_FRAME.mono_chrome], eax
    mov eax, [r12 + FR.frame_type]
    mov [rbx + AV1_FRAME.frame_type], eax
    mov eax, [r15 + AV1D.out_show_existing]
    mov [rbx + AV1_FRAME.show_existing], eax
    ; colour description of the sequence header (6.4.2)
    mov eax, [r15 + AV1D.out_matrix]
    mov [rbx + AV1_FRAME.matrix], eax
    mov eax, [r15 + AV1D.out_range]
    mov [rbx + AV1_FRAME.range], eax
    cmp dword [r15 + AV1D.out_mono], 0
    je .chroma
    xor eax, eax
    mov [rbx + AV1_FRAME.u], rax
    mov [rbx + AV1_FRAME.v], rax
.chroma:
    cmp dword [r15 + AV1D.out_grain], 0
    je .ok
    cmp byte [r12 + FR.grain + FGP.apply_grain], 0
    je .ok
    ; film grain synthesis (7.18.3) into AV1D.grain_out
    lea r13, [r15 + PPB + PP.fgx]
    lea rax, [r12 + FR.grain]
    mov [r13 + FGX_PARAMS], rax
    xor ecx, ecx
.planes:
    mov rax, [r12 + FR.y + rcx*8]
    mov [r13 + FGX_SRC_Y + rcx*8], rax
    mov rax, [r15 + AV1D.grain_out + rcx*8]
    mov [r13 + FGX_DST_Y + rcx*8], rax
    inc ecx
    cmp ecx, 3
    jb .planes
    mov eax, [r12 + FR.stride_y]
    mov [r13 + FGX_SRC_STRIDE_Y], eax
    mov [r13 + FGX_DST_STRIDE_Y], eax
    mov eax, [r12 + FR.stride_uv]
    mov [r13 + FGX_SRC_STRIDE_UV], eax
    mov [r13 + FGX_DST_STRIDE_UV], eax
    mov eax, [r12 + FR.upscaled_width]
    mov [r13 + FGX_W], eax
    mov eax, [r12 + FR.frame_height]
    mov [r13 + FGX_H], eax
    mov eax, [r12 + FR.bit_depth]
    mov [r13 + FGX_BITDEPTH], eax
    mov eax, [r12 + FR.subsampling_x]
    mov [r13 + FGX_SUBX], eax
    mov eax, [r12 + FR.subsampling_y]
    mov [r13 + FGX_SUBY], eax
    mov eax, [r15 + AV1D.out_mono]
    mov [r13 + FGX_MONO], eax
    xor eax, eax
    cmp dword [r15 + AV1D.out_matrix], MC_IDENTITY
    sete al
    mov [r13 + FGX_MC_IDENTITY], eax
    mov rax, [r15 + AV1D.grain_work]
    mov [r13 + FGX_WORK], rax
    mov eax, [r12 + FR.stride_y]
    mov ecx, [r15 + AV1D.plane_h]
    imul rax, rcx
    mov [r13 + FGX_WORK_SIZE], rax
    mov rdi, r13
    call qword [r15 + AV1D.kt + KT.film_grain]
    cmp eax, FG_OK
    jne .grain_error
    xor ecx, ecx
.described:
    mov rax, [r13 + FGX_DST_Y + rcx*8]
    mov [rbx + AV1_FRAME.y + rcx*8], rax
    inc ecx
    cmp ecx, 3
    jb .described
    cmp dword [r15 + AV1D.out_mono], 0
    je .ok
    xor eax, eax
    mov [rbx + AV1_FRAME.u], rax
    mov [rbx + AV1_FRAME.v], rax
.ok:
    xor eax, eax
    jmp .out
.grain_error:
    mov ecx, AV1_ENOMEM
    cmp eax, FG_ERR_WORK
    je .grain_status
    mov ecx, AV1_EUNSUPPORTED
    cmp eax, FG_ERR_BITDEPTH
    je .grain_status
    mov ecx, AV1_EFORMAT
    cmp eax, FG_ERR_PARAMS
    je .grain_status
    mov ecx, AV1_EINVAL
.grain_status:
    mov eax, ecx
    jmp .out
.noframe:
    mov eax, AV1_ENOFRAME
    jmp .out
.einval:
    mov eax, AV1_EINVAL
.out:
    pop r13
    pop r12
    pop rbx
    ret
