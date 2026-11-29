; av2_enc_filt.asm - AV2 encoder in-loop filter search (deblocking, CDEF).
;
; Part of the encoder (lib/media/av2_enc.asm header; layout
; av2_enc_priv.inc).  r15 = AV2D context of the encoder; E at ENC.
;
; With the decision pass's reconstruction in AV2D.cur, the deblocking and
; CDEF parameters are chosen by exact local trials of the decoder's own
; filter code (av2_post stage entries), measuring SSE against the source
; (visible samples); the choices go to E (header writer) and to the AV2D
; fields the frame header parse produces from them (apply_deblocking_filter,
; DfDeltaQ, cdef_frame_enable, CdefDamping, CdefStrengths,
; cdef_on_skip_txfm_frame_enable, cdef_*_strength; the per-superblock index
; in E.cdef_sb, which the bitstream pass codes into cdef_idx), and the chosen
; filters are applied to AV2D.cur in place (7.17, 7.18; the encoder codes no
; CCSO, GDF or loop restoration), so AV2D.cur leaves as the filtered frame
; av2_frame_end takes as is.  Three job-graph steps (av2_enc.asm):
;   av2e_filt_deblock() -> eax         ENK_DEBLOCK (serial, main context)
;   av2e_filt_cdef_sb(edi = sb) -> eax ENK_CDEF (one per 64x64 superblock,
;       concurrent, on a clone after av2_post_setup)
;   av2e_filt_cdef_select() -> eax     ENK_CDEF_SEL (serial, main context)
;
; Trials (no frame copies; each reproduces the decoder's samples exactly):
;   deblocking  each plane streams through a band of 64 + 2 * FILT_MARGIN
;               rows (E.band at the pool plane stride, 32 + ... for chroma)
;               per superblock row, the band's base standing in for the
;               plane's in AV2D.cur: the band keeps the 2 * FILT_MARGIN rows
;               around the previous boundary and takes the next rows from
;               the unfiltered frame, av2_post_deblock_rows runs the
;               vertical edges of the new rows and the horizontal edges of
;               the superblock row, and the rows no later edge changes are
;               scored.  An edge reads at most 8 and changes at most 8
;               samples on either side (luma; chroma 5 / 4, 7.17.7), so
;               with FILT_MARGIN = 8 every edge sees the samples of the
;               whole-frame order (all vertical edges of the plane, then
;               all horizontal edges) and every sample is filtered once.
;   CDEF        av2_post_cdef_block filters each 8x8 block of a superblock
;               out of place from the deblocked frame into an 8-row line
;               buffer (the clone's E.band), scored per superblock and plane
;               group; the superblocks are independent (each writes its own
;               E.cdef_sse entries; cdef_idx is 0 everywhere and read only).
;
; Policy (documented choices):
;   deblocking  one trial with every plane off and one per DfDeltaQ in
;               DF_DELTAS with every plane on (luma vertical and horizontal
;               share the value: df_delta_q_present = 0 for [1]); each plane
;               keeps its best SSE (chroma needs luma on: the off/off and the
;               best on/on combinations are compared by total SSE).  Header
;               bits are not weighed (a few bits per frame).
;   CDEF        damping 3 + Min(3, base_q_idx >> 6) (libaom av1_cdef_search's
;               pri_damping rule); one trial per (primary, secondary)
;               strength pair of CDEF_LADDER (luma and chroma the same pair)
;               on every 64x64 superblock, SSE per superblock and plane
;               group.  The frame's strength list is then grown greedily
;               (libaom's joint strength selection): each step adds the
;               ladder entry that lowers
;                 sum over superblocks of min over the list (SSE * dw +
;                 512 * rdmult * index bits) + 512 * rdmult * 13 bits per
;                 listed strength
;               most, until no entry lowers it or 8 are listed; CDEF is
;               enabled only when that beats the deblocked frame alone.
; Cost: DF_NDELTA deblocking passes over the frame plus 1.25 (luma) / 1.5
; (chroma) plane copies into cache-resident bands, one in-place deblocking,
; CDEF_NCAND CDEF passes over the frame and one in-place CDEF.

format ELF64
use64

include 'lib/media/av2_dec.inc'
include 'lib/media/av2_enc_priv.inc'

public av2e_filt_deblock
public av2e_filt_cdef_sb
public av2e_filt_cdef_select

extrn av2_post_setup
extrn av2_post_deblock
extrn av2_post_deblock_rows
extrn av2_post_cdef
extrn av2_post_cdef_block

DF_NDELTA = 5

section '.rodata' align 16
df_deltas:      dd -4, -2, 0, 2, 4
; (pri << 2) | sec code (sec 0, 1, 2, 4 coded 0..3), weakest first
cdef_ladder:    db 0 shl 2 + 0, 1 shl 2 + 0, 2 shl 2 + 1, 3 shl 2 + 1
                db 4 shl 2 + 2, 6 shl 2 + 2, 8 shl 2 + 3, 12 shl 2 + 3
assert $ - cdef_ladder = CDEF_NCAND
sec_value:      db 0, 1, 2, 4

section '.text' executable

; ============================================================ helpers
; rect_sse(edi = plane, esi = x0, edx = y0, ecx = w, r8d = h, r9 = base of a
; reconstruction plane at the pool plane stride) -> rax: SSE against the
; source over the visible part of the rectangle.
rect_sse:
        push    rbx
        push    rbp
        push    r12
        mov     eax, [ENC + E.vw + rdi * 4]
        sub     eax, esi
        jle     .zero
        cmp     ecx, eax
        cmova   ecx, eax                        ; width
        mov     eax, [ENC + E.vh + rdi * 4]
        sub     eax, edx
        jle     .zero
        cmp     r8d, eax
        cmova   r8d, eax                        ; rows
        lea     eax, [rdi * 2 + rdi]            ; visible: the caller's plane
        mov     r11d, [ENC + E.sregs + rax * 4]
        mov     r10, [ENC + E.sreg + rax * 8]
        mov     ebp, [ENC + E.fstride + rdi * 4]
        mov     eax, edx
        imul    rax, r11
        add     r10, rax
        lea     r10, [r10 + rsi * 2]
        mov     eax, edx
        imul    rax, rbp
        lea     rbx, [r9 + rax]
        lea     rbx, [rbx + rsi * 2]
        mov     r9d, ecx
        xor     eax, eax
.y:     xor     ecx, ecx
.x:     movzx   edx, word [rbx + rcx * 2]
        movzx   r12d, word [r10 + rcx * 2]
        sub     edx, r12d
        imul    edx, edx
        add     rax, rdx
        inc     ecx
        cmp     ecx, r9d
        jb      .x
        add     rbx, rbp
        add     r10, r11
        dec     r8d
        jnz     .y
        jmp     .r
.zero:  xor     eax, eax
.r:     pop     r12
        pop     rbp
        pop     rbx
        ret

; plane_sse(edi = plane) -> rax: SSE of AV2D.cur's visible plane
plane_sse:
        mov     rax, [r15 + AV2D.cur]
        mov     r9, [rax + FR.y + rdi * 8]
        xor     esi, esi
        xor     edx, edx
        mov     ecx, [ENC + E.vw + rdi * 4]
        mov     r8d, [ENC + E.vh + rdi * 4]
        jmp     rect_sse

; set_df(edi = plane mask (bit 0 luma, 1 U, 2 V), esi = DfDeltaQ): the
; AV2D deblocking fields of the frame header parse
set_df:
        xor     eax, eax
        test    edi, 1
        setnz   al
        mov     [r15 + AV2D.apply_deblocking_filter], eax
        mov     [r15 + AV2D.apply_deblocking_filter + 4], eax
        xor     ecx, ecx
        test    edi, 1
        jz      .c
        mov     ecx, esi
.c:     mov     [r15 + AV2D.DfDeltaQ], ecx
        mov     [r15 + AV2D.DfDeltaQ + 4], ecx
        irp i, 2, 3 {
        xor     eax, eax
        xor     ecx, ecx
        test    edi, 1
        jz      @f
        test    edi, 1 shl (i - 1)
        jz      @f
        mov     eax, 1
        mov     ecx, esi
@@:     mov     [r15 + AV2D.apply_deblocking_filter + i * 4], eax
        mov     [r15 + AV2D.DfDeltaQ + i * 4], ecx
        }
        ret

; df_plane_sse(edi = plane) -> rax: SSE of the visible plane after the
; deblocking selected by the AV2D fields, AV2D.cur unchanged (its plane
; pointer stands for the band during each av2_post_deblock_rows call).
B_SUB    = 0            ; subsampling_y of the plane
B_SP     = 4            ; superblock rows in the plane
B_HP     = 8            ; plane rows inside MiRows
B_Y0     = 12           ; first row of the band's superblock row
B_FIN    = 16           ; rows below are scored
B_NEW    = 20           ; first row the band takes from the frame
B_SRC    = 24           ; the unfiltered plane
B_BASE   = 32           ; band base biased onto plane rows
B_SUM    = 40
B_FRAME  = 48
df_plane_sse:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, B_FRAME
        mov     rbp, rsp
        mov     ebx, edi
        mov     rax, [r15 + AV2D.cur]
        mov     rax, [rax + FR.y + rbx * 8]
        mov     [rbp + B_SRC], rax
        xor     ecx, ecx
        test    ebx, ebx
        jz      .sub
        mov     ecx, [r15 + SH + SEQ.SubsamplingY]
.sub:   mov     [rbp + B_SUB], ecx
        mov     eax, 64
        shr     eax, cl
        mov     [rbp + B_SP], eax
        mov     eax, [r15 + AV2D.MiRows]
        shl     eax, MI_SIZE_LOG2
        shr     eax, cl
        mov     [rbp + B_HP], eax
        xor     eax, eax
        mov     [rbp + B_Y0], eax
        mov     [rbp + B_FIN], eax
        mov     [rbp + B_SUM], rax
        mov     r13d, [ENC + E.fstride + rbx * 4]       ; stride bytes
.band:  mov     eax, [rbp + B_Y0]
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
.new:   mov     [rbp + B_NEW], ecx
        ; rows new .. Min(y0 + SP + FILT_MARGIN, plane rows) - 1 of the frame
        mov     eax, [rbp + B_Y0]
        add     eax, [rbp + B_SP]
        add     eax, FILT_MARGIN
        mov     edx, [ENC + E.frows + rbx * 4]
        cmp     eax, edx
        cmova   eax, edx
        sub     eax, ecx
        jbe     .filter
        imul    rax, r13
        mov     rdx, rcx
        imul    rdx, r13
        mov     rsi, [rbp + B_SRC]
        add     rsi, rdx
        lea     rdi, [r14 + rdx]
        mov     rcx, rax
        shr     rcx, 3
        rep     movsq
.filter:
        mov     rax, [r15 + AV2D.cur]
        mov     [rax + FR.y + rbx * 8], r14
        call    av2_post_setup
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
        mov     ecx, [r15 + AV2D.MiRows]
        cmp     eax, ecx
        cmovb   ecx, eax
        mov     edi, ebx
        xor     esi, esi
        call    av2_post_deblock_rows
        test    eax, eax
        jnz     .err
        ; horizontal edges of the superblock row
        mov     ecx, [rbp + B_SUB]
        mov     edx, [rbp + B_Y0]
        shl     edx, cl
        shr     edx, MI_SIZE_LOG2
        lea     eax, [rdx + 16]
        mov     ecx, [r15 + AV2D.MiRows]
        cmp     eax, ecx
        cmovb   ecx, eax
        mov     edi, ebx
        mov     esi, 1
        call    av2_post_deblock_rows
        test    eax, eax
        jnz     .err
        mov     rax, [r15 + AV2D.cur]
        mov     rcx, [rbp + B_SRC]
        mov     [rax + FR.y + rbx * 8], rcx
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
        call    rect_sse
        add     [rbp + B_SUM], rax
        mov     [rbp + B_FIN], r12d
        mov     eax, [rbp + B_SP]
        add     [rbp + B_Y0], eax
        jmp     .band
.done:  mov     rax, [rbp + B_SUM]
        jmp     .out
.err:   mov     rax, [r15 + AV2D.cur]
        mov     rcx, [rbp + B_SRC]
        mov     [rax + FR.y + rbx * 8], rcx
        mov     rax, -1
.out:   add     rsp, B_FRAME
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; sb_trial(edi = superblock index) -> eax status, rax.. : CDEF of the
; superblock with the AV2D strengths (cdef_idx 0), out of place into
; E.band one 8x8 row at a time; luma SSE in [rsi], chroma (U + V) in
; [rsi + 8].
T_R      = 0
T_R0     = 4
T_C0     = 8
T_R1     = 12
T_C1     = 16
T_OUT    = 24
T_BASES  = 32           ; u64 [3] CdefFrame bases of the row
T_FRAME  = 64
sb_trial:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, T_FRAME
        mov     rbp, rsp
        mov     [rbp + T_OUT], rsi
        xor     eax, eax
        mov     [rsi], rax
        mov     [rsi + 8], rax
        mov     eax, edi
        xor     edx, edx
        div     dword [ENC + E.sb_cols]
        shl     eax, 4
        shl     edx, 4
        mov     [rbp + T_R0], eax
        mov     [rbp + T_C0], edx
        add     eax, 16
        mov     ecx, [r15 + AV2D.MiRows]
        cmp     eax, ecx
        cmova   eax, ecx
        mov     [rbp + T_R1], eax
        add     edx, 16
        mov     ecx, [r15 + AV2D.MiCols]
        cmp     edx, ecx
        cmova   edx, ecx
        mov     [rbp + T_C1], edx
        mov     eax, [rbp + T_R0]
        mov     [rbp + T_R], eax
.row:   mov     r12d, [rbp + T_R]
        cmp     r12d, [rbp + T_R1]
        jae     .ok
        ; CdefFrame rows of this 8x8 row: E.band biased so that plane row
        ; (r * 4) >> subY is the band's first row
        xor     ecx, ecx
.dst:   mov     eax, r12d
        shl     eax, MI_SIZE_LOG2
        xor     r8d, r8d
        test    ecx, ecx
        jz      @f
        mov     r8d, [r15 + SH + SEQ.SubsamplingY]
@@:     xchg    ecx, r8d
        shr     eax, cl
        xchg    ecx, r8d
        mov     edx, [ENC + E.fstride + rcx * 4]
        imul    rax, rdx
        mov     rdx, [ENC + E.band + rcx * 8]
        sub     rdx, rax
        mov     [rbp + T_BASES + rcx * 8], rdx
        inc     ecx
        cmp     ecx, [ENC + E.nplanes]
        jb      .dst
        mov     r13d, [rbp + T_C0]
.col:   cmp     r13d, [rbp + T_C1]
        jae     .score
        mov     edi, r12d
        mov     esi, r13d
        lea     rdx, [rbp + T_BASES]
        call    av2_post_cdef_block
        test    eax, eax
        jnz     .out
        add     r13d, 2
        jmp     .col
.score: xor     edi, edi
        mov     esi, [rbp + T_C0]
        shl     esi, MI_SIZE_LOG2
        mov     edx, r12d
        shl     edx, MI_SIZE_LOG2
        mov     ecx, 64
        mov     r8d, 8
        mov     r9, [rbp + T_BASES]
        call    rect_sse
        mov     rdx, [rbp + T_OUT]
        add     [rdx], rax
        cmp     dword [ENC + E.nplanes], 1
        jbe     .next
        mov     r14d, 1
.uv:    mov     edi, r14d
        mov     esi, [rbp + T_C0]
        shl     esi, MI_SIZE_LOG2
        mov     ecx, [r15 + SH + SEQ.SubsamplingX]
        shr     esi, cl
        mov     r8d, 64
        shr     r8d, cl
        mov     edx, r12d
        shl     edx, MI_SIZE_LOG2
        mov     ecx, [r15 + SH + SEQ.SubsamplingY]
        shr     edx, cl
        mov     eax, 8
        shr     eax, cl
        mov     ecx, r8d
        mov     r8d, eax
        mov     r9, [rbp + T_BASES + r14 * 8]
        call    rect_sse
        mov     rdx, [rbp + T_OUT]
        add     [rdx + 8], rax
        inc     r14d
        cmp     r14d, 3
        jb      .uv
.next:  add     dword [rbp + T_R], 2
        jmp     .row
.ok:    xor     eax, eax
.out:   add     rsp, T_FRAME
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ============================================================ search
; av2e_filt_deblock() -> eax (ENK_DEBLOCK, main context): the deblocking
; trials and choice, 7.17 in place, E.dfj, then the CDEF trial state of
; every ENK_CDEF node (cdef_frame_enable, cdef_on_skip_txfm_frame_enable,
; CdefDamping, CdefStrengths = 1, cdef_idx 0 everywhere).
FS_SSE  = 0                     ; qword [1 + DF_NDELTA][3] per-plane SSE
FS_BEST = FS_SSE + (1 + DF_NDELTA) * 24 ; best run per plane (dd [3])
FS_SIZE = (FS_BEST + 16 + 15) and not 15

av2e_filt_deblock:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, FS_SIZE
        mov     dword [r15 + AV2D.cdef_frame_enable], 0
        ; ------------------------------------------ deblocking trials
        xor     ebx, ebx                        ; run (0 = off)
.dr:    cmp     ebx, 1 + DF_NDELTA
        jae     .dpick
        xor     edi, edi
        xor     esi, esi
        test    ebx, ebx
        jz      @f
        mov     edi, 7
        mov     esi, [df_deltas + rbx * 4 - 4]
@@:     call    set_df
        xor     r12d, r12d
.dp:    cmp     r12d, [ENC + E.nplanes]
        jae     .dn
        mov     edi, r12d
        test    ebx, ebx
        jnz     .dtrial
        call    plane_sse                       ; off: the unfiltered plane
        jmp     .dsse
.dtrial:
        call    df_plane_sse
        cmp     rax, -1
        je      .einval
.dsse:  imul    ecx, ebx, 24
        add     rcx, rsp
        mov     [rcx + FS_SSE + r12 * 8], rax
        inc     r12d
        jmp     .dp
.dn:    inc     ebx
        jmp     .dr
.dpick: ; per plane best run
        xor     r12d, r12d
.bp:    cmp     r12d, [ENC + E.nplanes]
        jae     .comb
        xor     ebx, ebx
        xor     ebp, ebp                        ; best run
        mov     r13, [rsp + FS_SSE + r12 * 8]
.br:    inc     ebx
        cmp     ebx, 1 + DF_NDELTA
        jae     .bs
        imul    ecx, ebx, 24
        add     rcx, rsp
        mov     rax, [rcx + FS_SSE + r12 * 8]
        cmp     rax, r13
        jae     .br
        mov     r13, rax
        mov     ebp, ebx
        jmp     .br
.bs:    mov     [rsp + FS_BEST + r12 * 4], ebp
        inc     r12d
        jmp     .bp
.comb:  ; E.df_on / E.df_dq; chroma deblocking needs luma on
        lea     rdi, [ENC + E.df_on]
        xor     eax, eax
        mov     ecx, 8
        rep     stosd
        mov     eax, [rsp + FS_BEST]
        test    eax, eax
        jnz     .lon
        cmp     dword [ENC + E.nplanes], 1
        je      .dset
        ; luma off: chroma only with luma on at its best on-run
        mov     ecx, [rsp + FS_BEST + 4]
        or      ecx, [rsp + FS_BEST + 8]
        jz      .dset
        ; compare all off vs luma best on-run + chroma best
        mov     r13, [rsp + FS_SSE]
        add     r13, [rsp + FS_SSE + 8]
        add     r13, [rsp + FS_SSE + 16]        ; all off
        mov     ebx, 1                          ; best on-run for luma
        mov     r14, -1
        mov     ecx, 1
.lr:    imul    edx, ecx, 24
        mov     rax, [rsp + FS_SSE + rdx]
        cmp     rax, r14
        jae     @f
        mov     r14, rax
        mov     ebx, ecx
@@:     inc     ecx
        cmp     ecx, 1 + DF_NDELTA
        jb      .lr
        mov     rax, r14
        irp p, 1, 2 {
        mov     ecx, [rsp + FS_BEST + p * 4]
        imul    ecx, ecx, 24
        add     rax, [rsp + FS_SSE + rcx + p * 8]
        }
        cmp     rax, r13
        jae     .dset                           ; all off
        mov     [rsp + FS_BEST], ebx
.lon:   mov     ebx, [rsp + FS_BEST]
        mov     dword [ENC + E.df_on], 1
        mov     dword [ENC + E.df_on + 4], 1
        mov     eax, [df_deltas + rbx * 4 - 4]
        mov     [ENC + E.df_dq], eax
        mov     [ENC + E.df_dq + 4], eax
        cmp     dword [ENC + E.nplanes], 1
        je      .dset
        irp p, 1, 2 {
        local .off
        mov     ecx, [rsp + FS_BEST + p * 4]
        test    ecx, ecx
        jz      .off
        mov     dword [ENC + E.df_on + (p + 1) * 4], 1
        mov     eax, [df_deltas + rcx * 4 - 4]
        mov     [ENC + E.df_dq + (p + 1) * 4], eax
.off:
        }
.dset:  call    store_df
        ; 7.17 with the chosen fields, in place; deblocked-frame J (CDEF off)
        call    av2_post_setup
        mov     eax, [r15 + AV2D.apply_deblocking_filter]
        or      eax, [r15 + AV2D.apply_deblocking_filter + 4]
        jz      @f
        call    av2_post_deblock
@@:     xor     r13d, r13d
        xor     r12d, r12d
.ds:    cmp     r12d, [ENC + E.nplanes]
        jae     .dsd
        mov     edi, r12d
        call    plane_sse
        add     r13, rax
        inc     r12d
        jmp     .ds
.dsd:   imul    r13, [ENC + E.dw]
        mov     [ENC + E.dfj], r13
        ; ------------------------------------------ CDEF trial state
        mov     dword [r15 + AV2D.cdef_frame_enable], 1
        mov     dword [r15 + AV2D.cdef_on_skip_txfm_frame_enable], 1
        mov     eax, [ENC + E.qidx]
        shr     eax, 6
        cmp     eax, 3
        jbe     @f
        mov     eax, 3
@@:     add     eax, 3
        mov     [r15 + AV2D.CdefDamping], eax
        mov     [ENC + E.cdef_damping], eax
        mov     dword [r15 + AV2D.CdefStrengths], 1
        call    fill_cdef_idx_zero
        xor     eax, eax
        jmp     .ret
.einval:
        mov     eax, AV2_EINVAL
.ret:   add     rsp, FS_SIZE
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; av2e_filt_cdef_sb(edi = superblock index) -> eax (ENK_CDEF, a clone after
; av2_post_setup, with the trial state of av2e_filt_deblock): every
; CDEF_LADDER candidate as strength 0 on the superblock's 64x64 block, SSE
; into E.cdef_sse[sb][k] (luma, chroma).
av2e_filt_cdef_sb:
        push    rbx
        push    r12
        push    r13
        mov     r12d, edi
        imul    rax, r12, CDEF_NCAND * 16
        mov     r13, [ENC + E.cdef_sse]
        add     r13, rax
        xor     ebx, ebx                        ; ladder entry
.k:     movzx   edi, byte [cdef_ladder + rbx]
        xor     esi, esi
        call    set_cdef_strength
        mov     edi, r12d
        mov     rsi, r13
        call    sb_trial
        test    eax, eax
        jnz     .ret
        add     r13, 16
        inc     ebx
        cmp     ebx, CDEF_NCAND
        jb      .k
        xor     eax, eax
.ret:   pop     r13
        pop     r12
        pop     rbx
        ret

; av2e_filt_cdef_select() -> eax (ENK_CDEF_SEL, main context): the greedy
; strength list over E.cdef_sse against E.dfj, the per-superblock indices
; (E.cdef_sb, cdef_idx), the AV2D / E CDEF fields and 7.18 in place.
CS_J    = 0                     ; qword running total
CS_BJ   = 8                     ; qword
CS_SET  = 16                    ; listed ladder entries (8 bytes)
CS_NSET = 24
CS_BC   = 28
CS_SIZE = 32
av2e_filt_cdef_select:
        push    rbx
        push    r12
        sub     rsp, CS_SIZE + 8
        mov     dword [rsp + CS_NSET], 0
        mov     rax, [ENC + E.dfj]
        mov     [rsp + CS_J], rax               ; the best so far: CDEF off
.gs:    cmp     dword [rsp + CS_NSET], 8
        jae     .gdone
        mov     rax, -1
        mov     [rsp + CS_BJ], rax
        mov     dword [rsp + CS_BC], -1
        xor     ebx, ebx
.gc:    cmp     ebx, CDEF_NCAND
        jae     .gpick
        ; skip listed entries
        xor     ecx, ecx
.gl:    cmp     ecx, [rsp + CS_NSET]
        jae     .gt
        cmp     [rsp + CS_SET + rcx], bl
        je      .gnx
        inc     ecx
        jmp     .gl
.gt:    mov     eax, [rsp + CS_NSET]
        mov     [rsp + CS_SET + rax], bl
        lea     edi, [rax + 1]
        lea     rsi, [rsp + CS_SET]
        call    list_cost                       ; rax J
        cmp     rax, [rsp + CS_BJ]
        jae     .gnx
        mov     [rsp + CS_BJ], rax
        mov     [rsp + CS_BC], ebx
.gnx:   inc     ebx
        jmp     .gc
.gpick: mov     ebx, [rsp + CS_BC]
        test    ebx, ebx
        js      .gdone
        mov     rax, [rsp + CS_BJ]
        cmp     rax, [rsp + CS_J]
        jae     .gdone
        mov     [rsp + CS_J], rax
        mov     eax, [rsp + CS_NSET]
        mov     [rsp + CS_SET + rax], bl
        inc     dword [rsp + CS_NSET]
        jmp     .gs
.gdone: mov     ecx, [rsp + CS_NSET]
        test    ecx, ecx
        jnz     .con
        mov     dword [ENC + E.cdef_on], 0
        mov     dword [r15 + AV2D.cdef_frame_enable], 0
        jmp     .fin
.con:   mov     dword [ENC + E.cdef_on], 1
        mov     [ENC + E.cdef_n], ecx
        mov     [r15 + AV2D.CdefStrengths], ecx
        xor     ebx, ebx
.cl:    cmp     ebx, [rsp + CS_NSET]
        jae     .cidx
        movzx   eax, byte [rsp + CS_SET + rbx]
        movzx   edi, byte [cdef_ladder + rax]
        mov     [ENC + E.cdef_y + rbx], dil
        mov     [ENC + E.cdef_uv + rbx], dil
        mov     esi, ebx
        call    set_cdef_strength
        inc     ebx
        jmp     .cl
.cidx:  ; per superblock: the best listed entry (index into the list)
        mov     edi, [rsp + CS_NSET]
        lea     rsi, [rsp + CS_SET]
        mov     rdx, [ENC + E.cdef_sb]
        call    list_assign
        ; 7.18 with the chosen indices (read_cdef of the bitstream pass
        ; stores the same cdef_idx), in place
        xor     ecx, ecx                        ; superblock row
.ar:    cmp     ecx, [ENC + E.sb_rows]
        jae     .apply
        xor     edx, edx
.ac:    cmp     edx, [ENC + E.sb_cols]
        jae     .arn
        mov     eax, ecx
        imul    eax, [ENC + E.sb_cols]
        add     eax, edx
        mov     rsi, [ENC + E.cdef_sb]
        movzx   r8d, byte [rsi + rax]
        mov     eax, ecx
        imul    eax, [r15 + AV2D.cdef_stride]
        add     eax, edx
        mov     rsi, [r15 + AV2D.cdef_idx]
        mov     [rsi + rax], r8b
        inc     edx
        jmp     .ac
.arn:   inc     ecx
        jmp     .ar
.apply: call    av2_post_setup
        call    av2_post_cdef
        test    eax, eax
        jnz     .ret
.fin:   xor     eax, eax
.ret:   add     rsp, CS_SIZE + 8
        pop     r12
        pop     rbx
        ret

; store_df(): the AV2D deblocking fields from E.df_on / E.df_dq
store_df:
        xor     ecx, ecx
.l:     mov     eax, [ENC + E.df_on + rcx * 4]
        mov     [r15 + AV2D.apply_deblocking_filter + rcx * 4], eax
        mov     eax, [ENC + E.df_dq + rcx * 4]
        mov     [r15 + AV2D.DfDeltaQ + rcx * 4], eax
        inc     ecx
        cmp     ecx, 4
        jb      .l
        ret

; set_cdef_strength(edi = ladder code, esi = index): cdef_y/uv_pri/sec_
; strength[ index ] as cdef_params stores them (sec 3 -> 4)
set_cdef_strength:
        mov     eax, edi
        shr     eax, 2
        mov     [r15 + AV2D.cdef_y_pri_strength + rsi], al
        mov     [r15 + AV2D.cdef_uv_pri_strength + rsi], al
        mov     eax, edi
        and     eax, 3
        movzx   eax, byte [sec_value + rax]
        mov     [r15 + AV2D.cdef_y_sec_strength + rsi], al
        mov     [r15 + AV2D.cdef_uv_sec_strength + rsi], al
        ret

; fill_cdef_idx_zero(): cdef_idx = 0 for every superblock (trials)
fill_cdef_idx_zero:
        xor     ecx, ecx                        ; sb row
.r:     cmp     ecx, [ENC + E.sb_rows]
        jae     .d
        xor     edx, edx
.c:     cmp     edx, [ENC + E.sb_cols]
        jae     .rn
        mov     eax, ecx
        imul    eax, [r15 + AV2D.cdef_stride]
        add     eax, edx
        mov     rsi, [r15 + AV2D.cdef_idx]
        mov     byte [rsi + rax], 0
        inc     edx
        jmp     .c
.rn:    inc     ecx
        jmp     .r
.d:     ret

; idx_bits(eax = index, ecx = list length) -> eax: bits of cdef_index0 /
; cdef_index_minus_1 (approximate: 1 bit per binary decision, the
; minus-one index as CeilLog2(n - 1) bits).  Leaf.
idx_bits:
        cmp     ecx, 1
        jbe     .zero
        test    eax, eax
        jz      .one
        cmp     ecx, 2
        je      .one
        lea     ecx, [rcx - 2]
        bsr     ecx, ecx
        lea     eax, [rcx + 2]                  ; 1 + CeilLog2(n - 1)
        ret
.one:   mov     eax, 1
        ret
.zero:  xor     eax, eax
        ret

; list_cost(edi = n, rsi = ladder entries) -> rax J of the list (see the
; file header)
list_cost:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     ebx, edi
        mov     rbp, rsi
        mov     eax, ebx
        imul    eax, eax, 13 * 512
        imul    rax, [ENC + E.rdmult]
        mov     r13, rax                        ; header bits
        xor     r12d, r12d                      ; superblock
.s:     mov     eax, [ENC + E.sb_cols]
        imul    eax, [ENC + E.sb_rows]
        cmp     r12d, eax
        jae     .d
        imul    ecx, r12d, CDEF_NCAND * 16
        mov     r8, [ENC + E.cdef_sse]
        add     r8, rcx
        mov     r14, -1
        xor     r9d, r9d                        ; list index
.i:     cmp     r9d, ebx
        jae     .sn
        movzx   eax, byte [rbp + r9]
        shl     eax, 4
        mov     r10, [r8 + rax]
        add     r10, [r8 + rax + 8]
        imul    r10, [ENC + E.dw]
        mov     eax, r9d
        mov     ecx, ebx
        call    idx_bits
        imul    eax, eax, 512
        imul    rax, [ENC + E.rdmult]
        add     r10, rax
        cmp     r10, r14
        jae     @f
        mov     r14, r10
@@:     inc     r9d
        jmp     .i
.sn:    add     r13, r14
        inc     r12d
        jmp     .s
.d:     mov     rax, r13
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; list_assign(edi = n, rsi = ladder entries, rdx = E.cdef_sb): each
; superblock's cheapest list index (as list_cost)
list_assign:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, 8
        mov     ebx, edi
        mov     rbp, rsi
        mov     [rsp], rdx
        xor     r12d, r12d
.s:     mov     eax, [ENC + E.sb_cols]
        imul    eax, [ENC + E.sb_rows]
        cmp     r12d, eax
        jae     .d
        imul    ecx, r12d, CDEF_NCAND * 16
        mov     r8, [ENC + E.cdef_sse]
        add     r8, rcx
        mov     r14, -1
        xor     r13d, r13d                      ; best index
        xor     r9d, r9d
.i:     cmp     r9d, ebx
        jae     .sn
        movzx   eax, byte [rbp + r9]
        shl     eax, 4
        mov     r10, [r8 + rax]
        add     r10, [r8 + rax + 8]
        imul    r10, [ENC + E.dw]
        mov     eax, r9d
        mov     ecx, ebx
        call    idx_bits
        imul    eax, eax, 512
        imul    rax, [ENC + E.rdmult]
        add     r10, rax
        cmp     r10, r14
        jae     @f
        mov     r14, r10
        mov     r13d, r9d
@@:     inc     r9d
        jmp     .i
.sn:    mov     rdx, [rsp]
        mov     [rdx + r12], r13b
        inc     r12d
        jmp     .s
.d:     add     rsp, 8
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
