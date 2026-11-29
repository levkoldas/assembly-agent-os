; av2_block_priv.inc - private state of the AV2 block syntax module
; (av2_block.asm, av2_block_inter.asm, av2_block_cdf.asm) inside
; AV2D.priv_block, plus the macros shared by those files.  Spec variables
; keep their spec names (AV2 v1.0.0 section 5.20 / 8.3.2); all are i32
; unless stated.  Layout owned by av2_block only.

; mv_joint values (6.19.7.18)
MV_JOINT_ZERO   = 0
MV_JOINT_HNZVZ  = 1
MV_JOINT_HZVNZ  = 2
MV_JOINT_HNZVNZ = 3

virtual at 0
BPRIV:
.status                 dd ?    ; first conformance error of the tile
.sbSize4                dd ?
.bw4                    dd ?    ; decode_block locals
.bh4                    dd ?
; intra block copy buffers (5.20.4.1 update_ibc_buffers)
.IBCBufferValid         rd IBC_NUM_BUFFERS
.IBCBufferRow           rd IBC_NUM_BUFFERS
.IBCBufferCol           rd IBC_NUM_BUFFERS
.IBCBufferCurRow        dd ?
.IBCBufferCurCol        dd ?
.AllowExtraIBCRange     dd ?
; bank hit counters (5.20.2.2)
.WarpBankHits           dd ?
.RefMvBankHits          dd ?
.RefMvRemainHits        dd ?
.RefMvUnitHits          dd ?
; SDP state (5.20.3.1)
.TopLumaHorz            dd ?
.TopLumaVert            dd ?
.TopLumaUnevenHorz      dd ?
.TopLumaUnevenVert      dd ?
.ChromaFollowsLuma      dd ?
; neighbours (5.20.4.1 add_neighbor)
.NNum                   dd ?
.NNumBuf                dd ?
.NPos                   rd 2 * 2        ; [n][0 row, 1 col]
.NPosBuf                rd 2 * 2
.NRefFrame              rd 2 * 2        ; [n][list]
.NIntra                 rd 2
.NSingle                rd 2
; segment id (5.20.5.8)
.prevUL                 dd ?
.prevU                  dd ?
.prevL                  dd ?
.seg_id_ext_flag        dd ?
.seg_id_predicted       dd ?
; mode info locals
.use_most_probable_precision dd ?
.isCompound             dd ?
.comp_mode              dd ?
.nFound                 dd ?
.is_cfl                 dd ?
.intrabc_mode           dd ?
.use_extend_warp        dd ?
.use_local_warp         dd ?
.warp_delta_precision   dd ?
.AllowedMotionModes     rd MOTION_MODES
.RefMvIdx0              dd ?
.RefMvIdx1              dd ?
.RefStack0Mvs           rq MAX_REF_MV_STACK_SIZE ; i32 row, i32 col
.RefStack1Mvs           rq MAX_REF_MV_STACK_SIZE
; assign_mv / read_mv (5.20.7.13, 5.20.7.20)
.MvCtx                  dd ?
.shellClass             dd ?
.baseList               dd ?
.firstDist              dd ?
.secondDist             dd ?
.mvdRead                rd 2
.PredMvs                rd 2 * 2        ; [i][comp]
.diffMvs                rd 2 * 2
; palette (5.20.8)
.PaletteCache           rd 2 * PALETTE_COLORS
.ColorOrder             rd PALETTE_COLORS
.ColorContextHash       dd ?
.prevIdentityRow        dd ?
; partition ctx argument (do_ext_partition / do_uneven_4way_partition)
.rectType               dd ?
; CCSO / GDF shift locals
.ccsoShift              dd ?
.end:
end virtual
assert BPRIV.end <= AV2_PRIV_BLOCK_BYTES

BPRIV_BASE = AV2D.priv_block + 0
BP equ r15 + BPRIV_BASE

; Non-leaf routines save rbx, rbp, r12-r14 (odd count keeps rsp 16-aligned
; after the return address).
macro BENTER {
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
}
macro BLEAVE {
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
}

; Read one symbol whose cdf is chosen by av2_cdf_sel_<sel> on the tile CDFs.
; Element arguments must already be in esi/edx/ecx/r8d.  Result in eax.
macro SYM sel {
        mov     rdi, [r15 + AV2D.cdf_tile]
        call    av2_cdf_sel_#sel
        mov     rdi, rax
        mov     esi, edx
        call    av2_read_symbol
}

; L(n): literal of n bits (n register or immediate).  Result in eax.
macro LIT n {
        mov     edi, n
        call    av2_read_literal
}

; Record a bitstream conformance error for the tile (first error wins).
macro BLOCK_FAIL code {
        local .keep
        cmp     dword [BP + BPRIV.status], AV2_OK
        jne     .keep
        mov     dword [BP + BPRIV.status], code
.keep:
}

; dst64 = address of MI record (row, col) (32-bit regs; clobbers dst only)
macro MIADDR dst64, dst32, row, col {
        mov     dst32, row
        imul    dst32, [r15 + AV2D.mi_stride]
        add     dst32, col
        imul    dst64, dst64, MI_SIZE_BYTES
        add     dst64, [r15 + AV2D.mi]
}

; Block_Width / Block_Height of a block size held in a 64-bit register
macro BLKW dst32, bs64 {
        movzx   dst32, byte [av2_num_4x4_blocks_wide + bs64]
        shl     dst32, 2
}
macro BLKH dst32, bs64 {
        movzx   dst32, byte [av2_num_4x4_blocks_high + bs64]
        shl     dst32, 2
}
