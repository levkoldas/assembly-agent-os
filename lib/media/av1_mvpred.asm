; av1_mvpred.asm - AV1 motion vector prediction (spec 7.9, 7.10, 7.19).
;
; Direct transcription of the AV1 Bitstream & Decoding Process Specification
; v1.0.0 with errata:
;   7.9    motion field estimation (projection, get mv projection, get block
;          position, Div_Mult)                  -> av1_motion_field_estimation
;   7.10.2 find MV stack                        -> av1_find_mv_stack
;   7.10.3 has overlappable candidates          -> av1_has_overlappable_candidates
;   7.10.4 find warp samples / add sample       -> av1_find_warp_samples
;   7.19   motion field motion vector storage   -> av1_motion_field_storage
;
; Contract: lib/media/av1_dec.inc (r15 = AV1D context, preserved; SysV).
; All inputs and outputs are AV1D fields under their spec names; scratch is
; the private region AV1D.priv_mvpred (av1_mvpred_priv.inc).  No allocation
; and no writable module state.
;
; Representation: a motion vector is kept in one 32-bit register "packed"
; exactly as in memory (row i16 in the low word, col i16 in the high word),
; so equality of motion vectors (and of compound pairs as 64-bit) is a single
; compare.  Arithmetic unpacks with movsx / sar.
;
; Cost: find_mv_stack visits at most ~40 neighbour MI records and 16+3
; motion field entries per block (bounded by the spec's scan limits);
; motion field estimation is O(4 * MiRows/2 * MiCols/2) with one stored
; record per position (the 7 per-dst projections are made on use); storage is
; O(MiRows/2 * MiCols/2) because only the odd MI positions are read back by
; 7.9 (spec 7.19 note), see AV1_MF_ENTRY in av1_dec.inc.

format ELF64
use64

include 'lib/media/av1_dec.inc'
include 'lib/media/av1_mvpred_priv.inc'

extrn av1_get_relative_dist
extrn av1_num_4x4_w
extrn av1_num_4x4_h

public av1_find_mv_stack
public av1_has_overlappable_candidates
public av1_find_warp_samples
public av1_motion_field_estimation
public av1_mf_prepare
public av1_mf_band
public av1_motion_field_storage

PV = AV1D.priv_mvpred

; has_newmv(mode) (7.10.2.9) as a bit set over YMode values.
NEWMV_MASK = (1 shl NEWMV) or (1 shl NEW_NEWMV) or (1 shl NEAR_NEWMV) or \
             (1 shl NEW_NEARMV) or (1 shl NEAREST_NEWMV) or (1 shl NEW_NEARESTMV)

INVALID_MV_PACKED = 0x80008000  ; both components -1 << 15 (7.9.1)

; is_inside(r, c) (5.11.x "Is inside function"): jumps to fail when outside.
macro IS_INSIDE r, c, fail {
        cmp     c, [r15 + AV1D.MiColStart]
        jl      fail
        cmp     c, [r15 + AV1D.MiColEnd]
        jge     fail
        cmp     r, [r15 + AV1D.MiRowStart]
        jl      fail
        cmp     r, [r15 + AV1D.MiRowEnd]
        jge     fail
}

; Jumps to fail unless MI[r][c] was written for this frame (av1_dec.inc MI
; contract: its mi_gen stamp is mi_stamp).  Clobbers rax, rcx.
macro MI_WRITTEN r, c, fail {
        mov     eax, r
        imul    eax, [r15 + AV1D.mi_stride]
        add     eax, c
        cdqe
        mov     rcx, [r15 + AV1D.mi_gen]
        movzx   ecx, byte [rcx + rax]
        cmp     ecx, [r15 + AV1D.mi_stamp]
        jne     fail
}

; reg = Abs(reg); tmp clobbered.
macro ABS32 reg, tmp {
        mov     tmp, reg
        neg     tmp
        cmovns  reg, tmp
}

; reg = Round2Signed(reg, n) on 64 bits.
macro ROUND2SIGNED64 reg, n {
        local .neg, .done
        test    reg, reg
        js      .neg
        add     reg, 1 shl (n - 1)
        sar     reg, n
        jmp     .done
.neg:
        neg     reg
        add     reg, 1 shl (n - 1)
        sar     reg, n
        neg     reg
.done:
}

section '.rodata' align 16

; Div_Mult[32] (7.9.3)
div_mult:
        dd 0,    16384, 8192, 5461, 4096, 3276, 2730, 2340, 2048, 1820, 1638
        dd 1489, 1365,  1260, 1170, 1092, 1024, 963,  910,  862,  819,  780
        dd 744,  712,   682,  655,  630,  606,  585,  564,  546,  528

section '.text' executable

; ---------------------------------------------------------------------------
; Lower precision process (7.10.2.10) on one component.
; In/out eax; clobbers r8d only.
lower_comp:
        cmp     dword [r15 + AV1D.force_integer_mv], 0
        je      .hp
        mov     r8d, eax                ; a = Abs(candMv[i])
        neg     r8d
        cmovs   r8d, eax
        add     r8d, 3                  ; aInt = (a + 3) >> 3
        shr     r8d, 3
        shl     r8d, 3
        test    eax, eax
        jg      .pos
        neg     r8d                     ; -(aInt << 3)
.pos:
        mov     eax, r8d
        ret
.hp:
        test    eax, 1
        jz      .ret
        test    eax, eax
        jg      .dec
        inc     eax
        ret
.dec:
        dec     eax
.ret:
        ret

; lower_mv_precision(candMv) on a packed mv: eax in/out.
; Clobbers ecx, edx, r8.
lower_mv32:
        cmp     dword [r15 + AV1D.allow_high_precision_mv], 0
        jne     .ret
        movsx   edx, ax                 ; row
        sar     eax, 16                 ; col
        call    lower_comp
        mov     ecx, eax
        mov     eax, edx
        call    lower_comp
        shl     ecx, 16
        movzx   eax, ax
        or      eax, ecx
.ret:
        ret

; Packed mv negation: eax in/out, clobbers ecx.
neg_mv32:
        movsx   ecx, ax
        neg     ecx
        sar     eax, 16
        neg     eax
        shl     eax, 16
        movzx   ecx, cx
        or      eax, ecx
        ret

; ecx = 1 when Abs(a.row - b.row) >= 16 || Abs(a.col - b.col) >= 16
; (7.10.2.6), a = eax, b = edx (both preserved).  Clobbers r8, r9.
mv_far:
        movsx   r8d, ax
        movsx   r9d, dx
        sub     r8d, r9d
        ABS32   r8d, r9d
        mov     ecx, 1
        cmp     r8d, 16
        jge     .ret
        mov     r8d, eax
        sar     r8d, 16
        mov     r9d, edx
        sar     r9d, 16
        sub     r8d, r9d
        ABS32   r8d, r9d
        cmp     r8d, 16
        jge     .ret
        xor     ecx, ecx
.ret:
        ret

; ---------------------------------------------------------------------------
; Setup global mv process (7.10.2.1): edi = refList -> eax packed mv.
; Clobbers rcx, rdx, rsi, r8-r11.
setup_global_mv:
        mov     edi, edi
        mov     esi, [r15 + AV1D.RefFrame + rdi*4]
        xor     eax, eax
        test    esi, esi                ; ref == INTRA_FRAME
        jz      .ret
        mov     ecx, [r15 + AV1D.GmType + rsi*4]
        cmp     ecx, IDENTITY
        je      .ret
        imul    r8d, esi, 24
        lea     r8, [r15 + AV1D.gm_params + r8]
        cmp     ecx, TRANSLATION
        jne     .model
        mov     eax, [r8]
        sar     eax, WARPEDMODEL_PREC_BITS - 3
        mov     edx, [r8 + 4]
        sar     edx, WARPEDMODEL_PREC_BITS - 3
        jmp     .pack
.model:
        mov     eax, [r15 + AV1D.MiSize]
        lea     r9, [av1_num_4x4_w]
        movzx   r10d, byte [r9 + rax]   ; bw4 (bw / 2 = bw4 * 2)
        lea     r9, [av1_num_4x4_h]
        movzx   r11d, byte [r9 + rax]
        mov     r9d, [r15 + AV1D.MiCol] ; x = MiCol * MI_SIZE + bw / 2 - 1
        shl     r9d, MI_SIZE_LOG2
        lea     r9d, [r9 + r10*2 - 1]
        mov     r10d, [r15 + AV1D.MiRow] ; y = MiRow * MI_SIZE + bh / 2 - 1
        shl     r10d, MI_SIZE_LOG2
        lea     r10d, [r10 + r11*2 - 1]
        movsxd  r9, r9d
        movsxd  r10, r10d
        ; xc = (gm[2] - (1 << 16)) * x + gm[3] * y + gm[0]
        movsxd  rax, dword [r8 + 8]
        sub     rax, 1 shl WARPEDMODEL_PREC_BITS
        imul    rax, r9
        movsxd  rcx, dword [r8 + 12]
        imul    rcx, r10
        add     rax, rcx
        movsxd  rcx, dword [r8]
        add     rax, rcx
        ; yc = gm[4] * x + (gm[5] - (1 << 16)) * y + gm[1]
        movsxd  rdx, dword [r8 + 16]
        imul    rdx, r9
        movsxd  rcx, dword [r8 + 20]
        sub     rcx, 1 shl WARPEDMODEL_PREC_BITS
        imul    rcx, r10
        add     rdx, rcx
        movsxd  rcx, dword [r8 + 4]
        add     rdx, rcx
        cmp     dword [r15 + AV1D.allow_high_precision_mv], 0
        je      .lowp
        ROUND2SIGNED64 rdx, WARPEDMODEL_PREC_BITS - 3
        ROUND2SIGNED64 rax, WARPEDMODEL_PREC_BITS - 3
        jmp     .swap
.lowp:
        ROUND2SIGNED64 rdx, WARPEDMODEL_PREC_BITS - 2
        ROUND2SIGNED64 rax, WARPEDMODEL_PREC_BITS - 2
        add     edx, edx
        add     eax, eax
.swap:
        mov     ecx, eax                ; mv[0] = from yc, mv[1] = from xc
        mov     eax, edx
        mov     edx, ecx
.pack:                                  ; eax = row, edx = col
        movzx   eax, ax
        shl     edx, 16
        or      eax, edx
        jmp     lower_mv32
.ret:
        ret

; ---------------------------------------------------------------------------
; Search stack process (7.10.2.8).
; rbx = MI record at (mvRow, mvCol), ecx = candList, r12d = weight.
; Clobbers rax, rcx, rdx, r8, r9.
search_stack:
        movzx   eax, byte [rbx + MI.y_mode]          ; candMode
        mov     edx, NEWMV_MASK
        bt      edx, eax
        jnc     @f
        inc     dword [r15 + AV1D.NewMvCount]
@@:
        mov     r9d, dword [rbx + MI.mv0 + rcx*4]          ; Mvs[][][candList]
        cmp     eax, GLOBALMV
        je      .glob
        cmp     eax, GLOBAL_GLOBALMV
        jne     .have
.glob:
        mov     edx, [r15 + AV1D.RefFrame]
        cmp     dword [r15 + AV1D.GmType + rdx*4], TRANSLATION
        jle     .have
        movzx   edx, byte [rbx + MI.size]            ; large: Min(w, h) >= 8
        lea     r8, [av1_num_4x4_w]
        cmp     byte [r8 + rdx], 2
        jb      .have
        lea     r8, [av1_num_4x4_h]
        cmp     byte [r8 + rdx], 2
        jb      .have
        mov     r9d, dword [r15 + AV1D.GlobalMvs]
.have:
        mov     eax, r9d
        call    lower_mv32
        mov     dword [r15 + PV + MVP.FoundMatch], 1
        mov     ecx, [r15 + AV1D.NumMvFound]
        xor     edx, edx
.find:
        cmp     edx, ecx
        jae     .new
        cmp     eax, dword [r15 + AV1D.RefStackMv + rdx*8]
        je      .hit
        inc     edx
        jmp     .find
.hit:
        add     [r15 + AV1D.WeightStack + rdx*4], r12d
        ret
.new:
        cmp     ecx, MAX_REF_MV_STACK_SIZE
        jae     .ret
        mov     dword [r15 + AV1D.RefStackMv + rcx*8], eax
        mov     [r15 + AV1D.WeightStack + rcx*4], r12d
        inc     dword [r15 + AV1D.NumMvFound]
.ret:
        ret

; Compound search stack process (7.10.2.9).
; rbx = MI record, r12d = weight.  Clobbers rax, rcx, rdx, r8-r11.
compound_search_stack:
        mov     r9d, dword [rbx + MI.mv0]
        mov     r10d, dword [rbx + MI.mv1]
        movzx   r11d, byte [rbx + MI.y_mode]
        cmp     r11d, GLOBAL_GLOBALMV
        jne     .low
        mov     edx, [r15 + AV1D.RefFrame]
        cmp     dword [r15 + AV1D.GmType + rdx*4], TRANSLATION
        jle     @f
        mov     r9d, dword [r15 + AV1D.GlobalMvs]
@@:
        mov     edx, [r15 + AV1D.RefFrame + 4]
        cmp     dword [r15 + AV1D.GmType + rdx*4], TRANSLATION
        jle     .low
        mov     r10d, dword [r15 + AV1D.GlobalMvs + 4]
.low:
        mov     eax, r9d
        call    lower_mv32
        mov     r9d, eax
        mov     eax, r10d
        call    lower_mv32
        shl     rax, 32
        or      rax, r9                 ; candMvs[0] | candMvs[1] << 32
        mov     dword [r15 + PV + MVP.FoundMatch], 1
        mov     ecx, [r15 + AV1D.NumMvFound]
        xor     edx, edx
.find:
        cmp     edx, ecx
        jae     .new
        cmp     rax, qword [r15 + AV1D.RefStackMv + rdx*8]
        je      .hit
        inc     edx
        jmp     .find
.hit:
        add     [r15 + AV1D.WeightStack + rdx*4], r12d
        jmp     .newmv
.new:
        cmp     ecx, MAX_REF_MV_STACK_SIZE
        jae     .newmv
        mov     qword [r15 + AV1D.RefStackMv + rcx*8], rax
        mov     [r15 + AV1D.WeightStack + rcx*4], r12d
        inc     dword [r15 + AV1D.NumMvFound]
.newmv:
        mov     edx, NEWMV_MASK
        bt      edx, r11d
        jnc     .ret
        inc     dword [r15 + AV1D.NewMvCount]
.ret:
        ret

; Add reference motion vector process (7.10.2.7).
; edi = mvRow, esi = mvCol (inside the tile), edx = weight.
add_ref_mv_candidate:
        push    rbx
        push    r12
        push    r13
        mov     r12d, edx
        AV1_MI_ADDR rbx, ebx, edi, esi
        cmp     byte [rbx + MI.is_inter], 0
        je      .done
        cmp     dword [r15 + PV + MVP.isCompound], 0
        jne     .comp
        xor     r13d, r13d              ; candList
.list:
        movsx   eax, byte [rbx + MI.ref0 + r13]
        cmp     eax, [r15 + AV1D.RefFrame]
        jne     .next
        mov     ecx, r13d
        call    search_stack
.next:
        inc     r13d
        cmp     r13d, 2
        jb      .list
        jmp     .done
.comp:
        movsx   eax, byte [rbx + MI.ref0]
        cmp     eax, [r15 + AV1D.RefFrame]
        jne     .done
        movsx   eax, byte [rbx + MI.ref1]
        cmp     eax, [r15 + AV1D.RefFrame + 4]
        jne     .done
        call    compound_search_stack
.done:
        pop     r13
        pop     r12
        pop     rbx
        ret

; Scan row process (7.10.2.2): edi = deltaRow.
scan_row:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r12d, edi               ; deltaRow
        mov     eax, [r15 + PV + MVP.bw4]
        mov     r14d, [r15 + AV1D.MiCols] ; end4 = Min(Min(bw4, MiCols - MiCol), 16)
        sub     r14d, [r15 + AV1D.MiCol]
        cmp     r14d, eax
        cmovg   r14d, eax
        mov     ecx, 16
        cmp     r14d, ecx
        cmovg   r14d, ecx
        xor     r13d, r13d              ; deltaCol
        xor     ebp, ebp                ; bit0: Abs(deltaRow) > 1, bit1: useStep16
        cmp     eax, 16
        jb      @f
        or      ebp, 2
@@:
        mov     eax, r12d
        ABS32   eax, ecx
        cmp     eax, 1
        jle     .scan
        or      ebp, 1
        mov     eax, [r15 + AV1D.MiRow]
        and     eax, 1
        add     r12d, eax               ; deltaRow += MiRow & 1
        mov     eax, [r15 + AV1D.MiCol]
        and     eax, 1
        mov     r13d, 1
        sub     r13d, eax               ; deltaCol = 1 - (MiCol & 1)
.scan:
        xor     ebx, ebx                ; i
.loop:
        cmp     ebx, r14d
        jge     .done
        mov     edi, [r15 + AV1D.MiRow]
        add     edi, r12d
        mov     esi, [r15 + AV1D.MiCol]
        add     esi, r13d
        add     esi, ebx
        IS_INSIDE edi, esi, .done
        AV1_MI_ADDR rax, eax, edi, esi
        movzx   eax, byte [rax + MI.size]
        lea     rcx, [av1_num_4x4_w]
        movzx   eax, byte [rcx + rax]
        mov     ecx, [r15 + PV + MVP.bw4] ; len = Min(bw4, Num_4x4_Blocks_Wide[...])
        cmp     eax, ecx
        cmova   eax, ecx
        test    ebp, 1
        jz      @f
        mov     ecx, 2
        cmp     eax, ecx
        cmovb   eax, ecx
@@:
        test    ebp, 2
        jz      @f
        mov     ecx, 4
        cmp     eax, ecx
        cmovb   eax, ecx
@@:
        add     ebx, eax                ; i += len
        lea     edx, [rax*2]            ; weight = len * 2
        call    add_ref_mv_candidate
        jmp     .loop
.done:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; Scan col process (7.10.2.3): edi = deltaCol.
scan_col:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r13d, edi               ; deltaCol
        mov     eax, [r15 + PV + MVP.bh4]
        mov     r14d, [r15 + AV1D.MiRows] ; end4 = Min(Min(bh4, MiRows - MiRow), 16)
        sub     r14d, [r15 + AV1D.MiRow]
        cmp     r14d, eax
        cmovg   r14d, eax
        mov     ecx, 16
        cmp     r14d, ecx
        cmovg   r14d, ecx
        xor     r12d, r12d              ; deltaRow
        xor     ebp, ebp
        cmp     eax, 16
        jb      @f
        or      ebp, 2
@@:
        mov     eax, r13d
        ABS32   eax, ecx
        cmp     eax, 1
        jle     .scan
        or      ebp, 1
        mov     eax, [r15 + AV1D.MiRow]
        and     eax, 1
        mov     r12d, 1
        sub     r12d, eax               ; deltaRow = 1 - (MiRow & 1)
        mov     eax, [r15 + AV1D.MiCol]
        and     eax, 1
        add     r13d, eax               ; deltaCol += MiCol & 1
.scan:
        xor     ebx, ebx
.loop:
        cmp     ebx, r14d
        jge     .done
        mov     edi, [r15 + AV1D.MiRow]
        add     edi, r12d
        add     edi, ebx
        mov     esi, [r15 + AV1D.MiCol]
        add     esi, r13d
        IS_INSIDE edi, esi, .done
        AV1_MI_ADDR rax, eax, edi, esi
        movzx   eax, byte [rax + MI.size]
        lea     rcx, [av1_num_4x4_h]
        movzx   eax, byte [rcx + rax]
        mov     ecx, [r15 + PV + MVP.bh4]
        cmp     eax, ecx
        cmova   eax, ecx
        test    ebp, 1
        jz      @f
        mov     ecx, 2
        cmp     eax, ecx
        cmovb   eax, ecx
@@:
        test    ebp, 2
        jz      @f
        mov     ecx, 4
        cmp     eax, ecx
        cmovb   eax, ecx
@@:
        add     ebx, eax
        lea     edx, [rax*2]
        call    add_ref_mv_candidate
        jmp     .loop
.done:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; Scan point process (7.10.2.4): edi = deltaRow, esi = deltaCol.
scan_point:
        add     edi, [r15 + AV1D.MiRow]
        add     esi, [r15 + AV1D.MiCol]
        IS_INSIDE edi, esi, .ret
        MI_WRITTEN edi, esi, .ret
        AV1_MI_ADDR rax, eax, edi, esi
        mov     edx, 4
        jmp     add_ref_mv_candidate
.ret:
        ret

; Temporal candidate MotionFieldMvs[eax = ref][y8][x8] of 7.9.2 with
; r12d = y8 * mf_stride + x8 (see AV1_MF_PROJ) -> eax packed mv, or
; INVALID_MV_PACKED when no source block projected there.  Clobbers rcx,
; rdx, rdi, rsi, r8, r9.
mf_cand:
        mov     edi, [r15 + AV1D.mf_ref_to_dst + rax*4]
        mov     rcx, [r15 + AV1D.MotionFieldMvs]
        mov     esi, [rcx + r12*AV1_MF_PROJ + 4]
        mov     eax, [rcx + r12*AV1_MF_PROJ]
        test    esi, esi
        jnz     get_mv_projection
        mov     eax, INVALID_MV_PACKED
        ret

; Temporal sample process (7.10.2.6): edi = deltaRow, esi = deltaCol.
add_tpl_ref_mv:
        mov     eax, [r15 + AV1D.MiRow]
        add     eax, edi
        or      eax, 1                  ; mvRow
        mov     ecx, [r15 + AV1D.MiCol]
        add     ecx, esi
        or      ecx, 1                  ; mvCol
        IS_INSIDE eax, ecx, .ret0
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        xor     ebx, ebx                ; deltaRow == 0 && deltaCol == 0
        or      edi, esi
        jnz     @f
        mov     ebx, 1
        mov     dword [r15 + AV1D.ZeroMvContext], 1
@@:
        shr     eax, 1                  ; y8
        imul    eax, [r15 + AV1D.mf_stride]
        shr     ecx, 1                  ; x8
        add     eax, ecx
        mov     r12d, eax
        mov     eax, [r15 + AV1D.RefFrame]
        call    mf_cand
        mov     r13d, eax               ; candMv / candMv0
        cmp     r13w, 0x8000
        je      .done
        cmp     dword [r15 + PV + MVP.isCompound], 0
        jne     .comp
        mov     eax, r13d
        call    lower_mv32
        mov     r13d, eax
        test    ebx, ebx
        jz      .s_search
        mov     edx, dword [r15 + AV1D.GlobalMvs]
        call    mv_far
        mov     [r15 + AV1D.ZeroMvContext], ecx
.s_search:
        mov     ecx, [r15 + AV1D.NumMvFound]
        xor     edx, edx
.s_find:
        cmp     edx, ecx
        jae     .s_new
        cmp     r13d, dword [r15 + AV1D.RefStackMv + rdx*8]
        je      .hit
        inc     edx
        jmp     .s_find
.s_new:
        cmp     ecx, MAX_REF_MV_STACK_SIZE
        jae     .done
        mov     dword [r15 + AV1D.RefStackMv + rcx*8], r13d
        jmp     .add
.comp:
        mov     eax, [r15 + AV1D.RefFrame + 4]
        call    mf_cand
        mov     r14d, eax               ; candMv1
        cmp     r14w, 0x8000
        je      .done
        mov     eax, r13d
        call    lower_mv32
        mov     r13d, eax
        mov     eax, r14d
        call    lower_mv32
        mov     r14d, eax
        test    ebx, ebx
        jz      .c_search
        mov     eax, r13d
        mov     edx, dword [r15 + AV1D.GlobalMvs]
        call    mv_far
        mov     ebx, ecx
        mov     eax, r14d
        mov     edx, dword [r15 + AV1D.GlobalMvs + 4]
        call    mv_far
        or      ecx, ebx
        mov     [r15 + AV1D.ZeroMvContext], ecx
.c_search:
        shl     r14, 32
        or      r13, r14                ; candMv0 | candMv1 << 32
        mov     ecx, [r15 + AV1D.NumMvFound]
        xor     edx, edx
.c_find:
        cmp     edx, ecx
        jae     .c_new
        cmp     r13, qword [r15 + AV1D.RefStackMv + rdx*8]
        je      .hit
        inc     edx
        jmp     .c_find
.c_new:
        cmp     ecx, MAX_REF_MV_STACK_SIZE
        jae     .done
        mov     qword [r15 + AV1D.RefStackMv + rcx*8], r13
.add:
        mov     dword [r15 + AV1D.WeightStack + rcx*4], 2
        inc     dword [r15 + AV1D.NumMvFound]
        jmp     .done
.hit:
        add     dword [r15 + AV1D.WeightStack + rdx*4], 2
.done:
        add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
.ret0:
        ret

; check_sb_border(deltaRow = edi, deltaCol = esi) then add_tpl_ref_mv.
tpl_border_add:
        mov     eax, [r15 + AV1D.MiRow]
        and     eax, 15
        add     eax, edi
        cmp     eax, 16
        jae     .ret                    ; unsigned: also rejects row < 0
        mov     eax, [r15 + AV1D.MiCol]
        and     eax, 15
        add     eax, esi
        cmp     eax, 16
        jae     .ret
        jmp     add_tpl_ref_mv
.ret:
        ret

; Temporal scan process (7.10.2.5).
temporal_scan:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r12d, [r15 + PV + MVP.bw4]
        mov     r13d, [r15 + PV + MVP.bh4]
        mov     ecx, 16
        mov     eax, r12d
        cmp     eax, ecx
        cmova   eax, ecx
        mov     [r15 + PV + MVP.tsMinW], eax
        mov     eax, r13d
        cmp     eax, ecx
        cmova   eax, ecx
        mov     [r15 + PV + MVP.tsMinH], eax
        mov     eax, 2                  ; stepW4 = bw4 >= 16 ? 4 : 2
        mov     edx, 4
        cmp     r12d, 16
        cmovae  eax, edx
        mov     [r15 + PV + MVP.tsStepW], eax
        mov     eax, 2
        cmp     r13d, 16
        cmovae  eax, edx
        mov     [r15 + PV + MVP.tsStepH], eax
        xor     ebx, ebx                ; deltaRow
.row:
        cmp     ebx, [r15 + PV + MVP.tsMinH]
        jge     .ext
        xor     ebp, ebp                ; deltaCol
.col:
        cmp     ebp, [r15 + PV + MVP.tsMinW]
        jge     .nrow
        mov     edi, ebx
        mov     esi, ebp
        call    add_tpl_ref_mv
        add     ebp, [r15 + PV + MVP.tsStepW]
        jmp     .col
.nrow:
        add     ebx, [r15 + PV + MVP.tsStepH]
        jmp     .row
.ext:
        ; allowExtension: 8x8 <= block dimensions < 64 in both directions
        cmp     r13d, 2
        jb      .done
        cmp     r13d, 16
        jae     .done
        cmp     r12d, 2
        jb      .done
        cmp     r12d, 16
        jae     .done
        mov     edi, r13d               ; tplSamplePos[0] = { bh4, -2 }
        mov     esi, -2
        call    tpl_border_add
        mov     edi, r13d               ; tplSamplePos[1] = { bh4, bw4 }
        mov     esi, r12d
        call    tpl_border_add
        lea     edi, [r13 - 2]          ; tplSamplePos[2] = { bh4 - 2, bw4 }
        mov     esi, r12d
        call    tpl_border_add
.done:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; Sorting process (7.10.2.11): edi = start, esi = end.
sort_stack:
.outer:
        cmp     esi, edi
        jle     .ret
        mov     r8d, edi                ; newEnd = start
        lea     ecx, [rdi + 1]
.inner:
        cmp     ecx, esi
        jge     .next
        mov     eax, [r15 + AV1D.WeightStack + rcx*4 - 4]
        mov     edx, [r15 + AV1D.WeightStack + rcx*4]
        cmp     eax, edx
        jge     .noswap
        mov     [r15 + AV1D.WeightStack + rcx*4 - 4], edx ; swap_stack(idx - 1, idx)
        mov     [r15 + AV1D.WeightStack + rcx*4], eax
        mov     eax, dword [r15 + AV1D.RefStackMv + rcx*8 - 8]
        mov     edx, dword [r15 + AV1D.RefStackMv + rcx*8]
        mov     dword [r15 + AV1D.RefStackMv + rcx*8 - 8], edx
        mov     dword [r15 + AV1D.RefStackMv + rcx*8], eax
        cmp     dword [r15 + PV + MVP.isCompound], 0
        je      @f
        mov     eax, dword [r15 + AV1D.RefStackMv + rcx*8 - 4]
        mov     edx, dword [r15 + AV1D.RefStackMv + rcx*8 + 4]
        mov     dword [r15 + AV1D.RefStackMv + rcx*8 - 4], edx
        mov     dword [r15 + AV1D.RefStackMv + rcx*8 + 4], eax
@@:
        mov     r8d, ecx                ; newEnd = idx
.noswap:
        inc     ecx
        jmp     .inner
.next:
        mov     esi, r8d
        jmp     .outer
.ret:
        ret

; Add extra mv candidate process (7.10.2.13): rbp = MI record at
; (mvRow, mvCol).  Clobbers rax, rcx, rdx, rsi, rdi, r8-r10.
add_extra_mv_candidate:
        cmp     dword [r15 + PV + MVP.isCompound], 0
        je      .single
        xor     ecx, ecx                ; candList
.c_list:
        movsx   eax, byte [rbp + MI.ref0 + rcx]      ; candRef
        test    eax, eax
        jle     .c_next
        xor     edx, edx                ; list
.c_ref:
        mov     r8d, dword [rbp + MI.mv0 + rcx*4]          ; candMv
        mov     esi, [r15 + PV + MVP.RefIdCount + rdx*4]
        cmp     eax, [r15 + AV1D.RefFrame + rdx*4]
        jne     .c_diff
        cmp     esi, 2
        jae     .c_diff
        lea     rdi, [rdx*2 + rsi]
        mov     [r15 + PV + MVP.RefIdMvs + rdi*4], r8d
        inc     dword [r15 + PV + MVP.RefIdCount + rdx*4]
        jmp     .c_nref
.c_diff:
        mov     esi, [r15 + PV + MVP.RefDiffCount + rdx*4]
        cmp     esi, 2
        jae     .c_nref
        mov     edi, [r15 + AV1D.RefFrame + rdx*4]
        mov     r9d, [r15 + AV1D.RefFrameSignBias + rdi*4]
        cmp     r9d, [r15 + AV1D.RefFrameSignBias + rax*4]
        je      @f
        push    rax
        push    rcx
        mov     eax, r8d
        call    neg_mv32
        mov     r8d, eax
        pop     rcx
        pop     rax
@@:
        lea     rdi, [rdx*2 + rsi]
        mov     [r15 + PV + MVP.RefDiffMvs + rdi*4], r8d
        inc     dword [r15 + PV + MVP.RefDiffCount + rdx*4]
.c_nref:
        inc     edx
        cmp     edx, 2
        jb      .c_ref
.c_next:
        inc     ecx
        cmp     ecx, 2
        jb      .c_list
        ret
.single:
        xor     r10d, r10d              ; candList
.s_list:
        movsx   eax, byte [rbp + MI.ref0 + r10]
        test    eax, eax
        jle     .s_next
        mov     r8d, dword [rbp + MI.mv0 + r10*4]
        mov     edi, [r15 + AV1D.RefFrame]
        mov     r9d, [r15 + AV1D.RefFrameSignBias + rdi*4]
        cmp     r9d, [r15 + AV1D.RefFrameSignBias + rax*4]
        je      @f
        mov     eax, r8d
        call    neg_mv32
        mov     r8d, eax
@@:
        mov     esi, [r15 + AV1D.NumMvFound]
        xor     edx, edx
.s_find:
        cmp     edx, esi
        jae     .s_add
        cmp     r8d, dword [r15 + AV1D.RefStackMv + rdx*8]
        je      .s_next
        inc     edx
        jmp     .s_find
.s_add:
        mov     dword [r15 + AV1D.RefStackMv + rsi*8], r8d
        mov     dword [r15 + AV1D.WeightStack + rsi*4], 2
        inc     dword [r15 + AV1D.NumMvFound]
.s_next:
        inc     r10d
        cmp     r10d, 2
        jb      .s_list
        ret

; Extra search process (7.10.2.12).
extra_search:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        xor     eax, eax
        mov     [r15 + PV + MVP.RefIdCount], eax
        mov     [r15 + PV + MVP.RefIdCount + 4], eax
        mov     [r15 + PV + MVP.RefDiffCount], eax
        mov     [r15 + PV + MVP.RefDiffCount + 4], eax
        mov     ecx, 16
        mov     eax, [r15 + PV + MVP.bw4] ; w4 = Min(Min(16, bw4), MiCols - MiCol)
        cmp     eax, ecx
        cmova   eax, ecx
        mov     edx, [r15 + AV1D.MiCols]
        sub     edx, [r15 + AV1D.MiCol]
        cmp     eax, edx
        cmovg   eax, edx
        mov     r14d, [r15 + PV + MVP.bh4] ; h4
        cmp     r14d, ecx
        cmova   r14d, ecx
        mov     edx, [r15 + AV1D.MiRows]
        sub     edx, [r15 + AV1D.MiRow]
        cmp     r14d, edx
        cmovg   r14d, edx
        cmp     r14d, eax               ; num4x4 = Min(w4, h4)
        cmovg   r14d, eax
        xor     r13d, r13d              ; pass
.pass:
        xor     ebx, ebx                ; idx
.loop:
        cmp     ebx, r14d
        jge     .npass
        cmp     dword [r15 + AV1D.NumMvFound], 2
        jge     .npass
        test    r13d, r13d
        jnz     .left
        mov     edi, [r15 + AV1D.MiRow]
        dec     edi
        mov     esi, [r15 + AV1D.MiCol]
        add     esi, ebx
        jmp     .pos
.left:
        mov     edi, [r15 + AV1D.MiRow]
        add     edi, ebx
        mov     esi, [r15 + AV1D.MiCol]
        dec     esi
.pos:
        IS_INSIDE edi, esi, .npass
        AV1_MI_ADDR rbp, ebp, edi, esi
        call    add_extra_mv_candidate
        movzx   eax, byte [rbp + MI.size]
        lea     rcx, [av1_num_4x4_w]
        lea     rdx, [av1_num_4x4_h]
        test    r13d, r13d
        cmovnz  rcx, rdx
        movzx   eax, byte [rcx + rax]
        add     ebx, eax
        jmp     .loop
.npass:
        inc     r13d
        cmp     r13d, 2
        jb      .pass

        cmp     dword [r15 + PV + MVP.isCompound], 0
        je      .single
        ; combinedMvs[compCount][list]
        xor     edx, edx                ; list
.cb_list:
        xor     ecx, ecx                ; compCount
        xor     eax, eax
.cb_id:
        cmp     eax, [r15 + PV + MVP.RefIdCount + rdx*4]
        jae     .cb_diff0
        lea     rsi, [rdx*2 + rax]
        mov     r8d, [r15 + PV + MVP.RefIdMvs + rsi*4]
        lea     rsi, [rcx*2 + rdx]
        mov     [r15 + PV + MVP.combinedMvs + rsi*4], r8d
        inc     ecx
        inc     eax
        jmp     .cb_id
.cb_diff0:
        xor     eax, eax
.cb_diff:
        cmp     eax, [r15 + PV + MVP.RefDiffCount + rdx*4]
        jae     .cb_glob
        cmp     ecx, 2
        jae     .cb_glob
        lea     rsi, [rdx*2 + rax]
        mov     r8d, [r15 + PV + MVP.RefDiffMvs + rsi*4]
        lea     rsi, [rcx*2 + rdx]
        mov     [r15 + PV + MVP.combinedMvs + rsi*4], r8d
        inc     ecx
        inc     eax
        jmp     .cb_diff
.cb_glob:
        cmp     ecx, 2
        jae     .cb_nlist
        mov     r8d, dword [r15 + AV1D.GlobalMvs + rdx*4]
        lea     rsi, [rcx*2 + rdx]
        mov     [r15 + PV + MVP.combinedMvs + rsi*4], r8d
        inc     ecx
        jmp     .cb_glob
.cb_nlist:
        inc     edx
        cmp     edx, 2
        jb      .cb_list
        mov     ecx, [r15 + AV1D.NumMvFound]
        cmp     ecx, 1
        jne     .two
        mov     rax, qword [r15 + PV + MVP.combinedMvs]
        cmp     rax, qword [r15 + AV1D.RefStackMv]
        jne     @f
        mov     rax, qword [r15 + PV + MVP.combinedMvs + 8]
@@:
        mov     qword [r15 + AV1D.RefStackMv + 8], rax
        mov     dword [r15 + AV1D.WeightStack + 4], 2
        mov     dword [r15 + AV1D.NumMvFound], 2
        jmp     .done
.two:
        mov     rax, qword [r15 + PV + MVP.combinedMvs]
        mov     qword [r15 + AV1D.RefStackMv + rcx*8], rax
        mov     dword [r15 + AV1D.WeightStack + rcx*4], 2
        mov     rax, qword [r15 + PV + MVP.combinedMvs + 8]
        mov     qword [r15 + AV1D.RefStackMv + rcx*8 + 8], rax
        mov     dword [r15 + AV1D.WeightStack + rcx*4 + 4], 2
        add     dword [r15 + AV1D.NumMvFound], 2
        jmp     .done
.single:
        mov     ecx, [r15 + AV1D.NumMvFound]
        mov     eax, dword [r15 + AV1D.GlobalMvs]
.s_fill:
        cmp     ecx, 2
        jge     .done
        mov     dword [r15 + AV1D.RefStackMv + rcx*8], eax
        inc     ecx
        jmp     .s_fill
.done:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; Context and clamping process (7.10.2.14): edi = numNew.
context_and_clamping:
        push    rbx
        push    rdi
        mov     ecx, [r15 + AV1D.NumMvFound]
        xor     edx, edx
.drl:
        cmp     edx, ecx
        jae     .clamp
        xor     eax, eax                ; z
        lea     r8d, [rdx + 1]
        cmp     r8d, ecx
        jae     .drl_st
        cmp     dword [r15 + AV1D.WeightStack + rdx*4], REF_CAT_LEVEL
        jl      .drl_two
        cmp     dword [r15 + AV1D.WeightStack + rdx*4 + 4], REF_CAT_LEVEL
        jge     .drl_st
        mov     eax, 1
        jmp     .drl_st
.drl_two:
        mov     eax, 2
.drl_st:
        mov     [r15 + AV1D.DrlCtxStack + rdx*4], eax
        inc     edx
        jmp     .drl
.clamp:
        ; clamp_mv_row(mv, MV_BORDER + bh * 8) with bh * 8 = bh4 * 32:
        ; [mbToTopEdge - border, mbToBottomEdge + border] -> [r9d, r10d]
        mov     r8d, [r15 + PV + MVP.bh4]
        shl     r8d, 5
        add     r8d, MV_BORDER
        mov     r9d, [r15 + AV1D.MiRow]
        shl     r9d, 5
        neg     r9d
        sub     r9d, r8d
        mov     r10d, [r15 + AV1D.MiRows]
        sub     r10d, [r15 + PV + MVP.bh4]
        sub     r10d, [r15 + AV1D.MiRow]
        shl     r10d, 5
        add     r10d, r8d
        ; clamp_mv_col(mv, MV_BORDER + bw * 8) -> [r11d, esi]
        mov     r8d, [r15 + PV + MVP.bw4]
        shl     r8d, 5
        add     r8d, MV_BORDER
        mov     r11d, [r15 + AV1D.MiCol]
        shl     r11d, 5
        neg     r11d
        sub     r11d, r8d
        mov     esi, [r15 + AV1D.MiCols]
        sub     esi, [r15 + PV + MVP.bw4]
        sub     esi, [r15 + AV1D.MiCol]
        shl     esi, 5
        add     esi, r8d
        mov     edx, [r15 + PV + MVP.isCompound]
        lea     edx, [rdx*4 + 4]        ; numLists * 4 bytes
        xor     r8d, r8d                ; list * 4
.cl_list:
        cmp     r8d, edx
        jae     .ctx
        xor     eax, eax                ; idx
.cl_idx:
        cmp     eax, ecx
        jae     .cl_nlist
        lea     rdi, [r15 + AV1D.RefStackMv + rax*8]
        add     rdi, r8
        movsx   ebx, word [rdi]
        cmp     ebx, r9d
        cmovl   ebx, r9d
        cmp     ebx, r10d
        cmovg   ebx, r10d
        mov     [rdi], bx
        movsx   ebx, word [rdi + 2]
        cmp     ebx, r11d
        cmovl   ebx, r11d
        cmp     ebx, esi
        cmovg   ebx, esi
        mov     [rdi + 2], bx
        inc     eax
        jmp     .cl_idx
.cl_nlist:
        add     r8d, 4
        jmp     .cl_list
.ctx:
        pop     rdi
        mov     eax, [r15 + PV + MVP.CloseMatches]
        mov     ecx, [r15 + PV + MVP.TotalMatches]
        mov     r8d, 1
        mov     edx, edi                ; Min(numNew, 1)
        cmp     edx, r8d
        cmova   edx, r8d
        test    eax, eax
        jnz     .close1
        mov     eax, ecx                ; NewMvContext = Min(TotalMatches, 1)
        cmp     eax, r8d
        cmova   eax, r8d
        mov     [r15 + AV1D.NewMvContext], eax
        mov     [r15 + AV1D.RefMvContext], ecx
        jmp     .out
.close1:
        cmp     eax, 1
        jne     .close2
        mov     eax, 3
        sub     eax, edx
        mov     [r15 + AV1D.NewMvContext], eax
        add     ecx, 2
        mov     [r15 + AV1D.RefMvContext], ecx
        jmp     .out
.close2:
        mov     eax, 5
        sub     eax, edx
        mov     [r15 + AV1D.NewMvContext], eax
        mov     dword [r15 + AV1D.RefMvContext], 5
.out:
        pop     rbx
        ret

; ---------------------------------------------------------------------------
; av1_find_mv_stack(edi = isCompound) - find MV stack process (7.10.2).
av1_find_mv_stack:
        push    rbx                     ; foundAboveMatch
        push    rbp                     ; foundLeftMatch
        push    r12                     ; numNearest
        push    r13                     ; numNew
        push    r14
        mov     [r15 + PV + MVP.isCompound], edi
        mov     r14d, edi
        mov     eax, [r15 + AV1D.MiSize]
        lea     rcx, [av1_num_4x4_w]
        movzx   ecx, byte [rcx + rax]
        mov     [r15 + PV + MVP.bw4], ecx
        lea     rcx, [av1_num_4x4_h]
        movzx   ecx, byte [rcx + rax]
        mov     [r15 + PV + MVP.bh4], ecx
        xor     eax, eax                ; steps 1-2
        mov     [r15 + AV1D.NumMvFound], eax
        mov     [r15 + AV1D.NewMvCount], eax
        xor     edi, edi                ; step 3
        call    setup_global_mv
        mov     dword [r15 + AV1D.GlobalMvs], eax
        test    r14d, r14d              ; step 4
        jz      @f
        mov     edi, 1
        call    setup_global_mv
        mov     dword [r15 + AV1D.GlobalMvs + 4], eax
@@:
        mov     dword [r15 + PV + MVP.FoundMatch], 0 ; step 5
        mov     edi, -1                 ; step 6
        call    scan_row
        mov     ebx, [r15 + PV + MVP.FoundMatch] ; step 7
        mov     dword [r15 + PV + MVP.FoundMatch], 0
        mov     edi, -1                 ; step 8
        call    scan_col
        mov     ebp, [r15 + PV + MVP.FoundMatch] ; step 9
        mov     dword [r15 + PV + MVP.FoundMatch], 0
        mov     eax, [r15 + PV + MVP.bw4] ; step 10
        mov     esi, eax
        cmp     eax, [r15 + PV + MVP.bh4]
        cmovb   eax, [r15 + PV + MVP.bh4]
        cmp     eax, 16
        ja      @f
        mov     edi, -1
        call    scan_point
@@:
        mov     eax, 1                  ; step 11
        cmp     dword [r15 + PV + MVP.FoundMatch], 1
        cmove   ebx, eax
        lea     eax, [rbx + rbp]        ; step 12
        mov     [r15 + PV + MVP.CloseMatches], eax
        mov     r12d, [r15 + AV1D.NumMvFound] ; step 13
        mov     r13d, [r15 + AV1D.NewMvCount] ; step 14
        xor     ecx, ecx                ; step 15
@@:
        cmp     ecx, r12d
        jae     @f
        add     dword [r15 + AV1D.WeightStack + rcx*4], REF_CAT_LEVEL
        inc     ecx
        jmp     @b
@@:
        mov     dword [r15 + AV1D.ZeroMvContext], 0 ; step 16
        cmp     dword [r15 + AV1D.use_ref_frame_mvs], 1 ; step 17
        jne     @f
        call    temporal_scan
@@:
        mov     edi, -1                 ; step 18
        mov     esi, -1
        call    scan_point
        mov     eax, 1                  ; step 19
        cmp     dword [r15 + PV + MVP.FoundMatch], 1
        cmove   ebx, eax
        mov     dword [r15 + PV + MVP.FoundMatch], 0 ; step 20
        mov     edi, -3                 ; step 21
        call    scan_row
        mov     eax, 1                  ; step 22
        cmp     dword [r15 + PV + MVP.FoundMatch], 1
        cmove   ebx, eax
        mov     dword [r15 + PV + MVP.FoundMatch], 0 ; step 23
        mov     edi, -3                 ; step 24
        call    scan_col
        mov     eax, 1                  ; step 25
        cmp     dword [r15 + PV + MVP.FoundMatch], 1
        cmove   ebp, eax
        mov     dword [r15 + PV + MVP.FoundMatch], 0 ; step 26
        cmp     dword [r15 + PV + MVP.bh4], 1 ; step 27
        jbe     @f
        mov     edi, -5
        call    scan_row
@@:
        mov     eax, 1                  ; step 28
        cmp     dword [r15 + PV + MVP.FoundMatch], 1
        cmove   ebx, eax
        mov     dword [r15 + PV + MVP.FoundMatch], 0 ; step 29
        cmp     dword [r15 + PV + MVP.bw4], 1 ; step 30
        jbe     @f
        mov     edi, -5
        call    scan_col
@@:
        mov     eax, 1                  ; step 31
        cmp     dword [r15 + PV + MVP.FoundMatch], 1
        cmove   ebp, eax
        lea     eax, [rbx + rbp]        ; step 32
        mov     [r15 + PV + MVP.TotalMatches], eax
        xor     edi, edi                ; step 33
        mov     esi, r12d
        call    sort_stack
        mov     edi, r12d               ; step 34
        mov     esi, [r15 + AV1D.NumMvFound]
        call    sort_stack
        cmp     dword [r15 + AV1D.NumMvFound], 2 ; step 35
        jae     @f
        call    extra_search
@@:
        mov     edi, r13d               ; step 36
        call    context_and_clamping
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ---------------------------------------------------------------------------
; av1_has_overlappable_candidates() -> eax (7.10.3).
av1_has_overlappable_candidates:
        mov     r8d, [r15 + AV1D.MiSize]
        cmp     dword [r15 + AV1D.AvailU], 0
        je      .left
        lea     rax, [av1_num_4x4_w]
        movzx   edx, byte [rax + r8]
        add     edx, [r15 + AV1D.MiCol] ; Min(MiCols, MiCol + w4)
        cmp     edx, [r15 + AV1D.MiCols]
        cmovg   edx, [r15 + AV1D.MiCols]
        mov     ecx, [r15 + AV1D.MiCol] ; x4
        mov     edi, [r15 + AV1D.MiRow]
        dec     edi
.above:
        cmp     ecx, edx
        jge     .left
        mov     esi, ecx
        or      esi, 1
        AV1_MI_ADDR rax, eax, edi, esi
        cmp     byte [rax + MI.ref0], INTRA_FRAME
        jg      .yes
        add     ecx, 2
        jmp     .above
.left:
        cmp     dword [r15 + AV1D.AvailL], 0
        je      .no
        lea     rax, [av1_num_4x4_h]
        movzx   edx, byte [rax + r8]
        add     edx, [r15 + AV1D.MiRow] ; Min(MiRows, MiRow + h4)
        cmp     edx, [r15 + AV1D.MiRows]
        cmovg   edx, [r15 + AV1D.MiRows]
        mov     ecx, [r15 + AV1D.MiRow] ; y4
        mov     esi, [r15 + AV1D.MiCol]
        dec     esi
.lloop:
        cmp     ecx, edx
        jge     .no
        mov     edi, ecx
        or      edi, 1
        AV1_MI_ADDR rax, eax, edi, esi
        cmp     byte [rax + MI.ref0], INTRA_FRAME
        jg      .yes
        add     ecx, 2
        jmp     .lloop
.yes:
        mov     eax, 1
        ret
.no:
        xor     eax, eax
        ret

; ---------------------------------------------------------------------------
; Add sample process (7.10.4.2): edi = deltaRow, esi = deltaCol.
; Clobbers rax, rcx, rdx, rsi, rdi, r8-r11.
add_sample:
        cmp     dword [r15 + AV1D.NumSamplesScanned], LEAST_SQUARES_SAMPLES_MAX
        jae     .ret
        add     edi, [r15 + AV1D.MiRow] ; mvRow
        add     esi, [r15 + AV1D.MiCol] ; mvCol
        IS_INSIDE edi, esi, .ret
        MI_WRITTEN edi, esi, .ret
        AV1_MI_ADDR rax, eax, edi, esi
        movsx   ecx, byte [rax + MI.ref0]
        cmp     ecx, [r15 + AV1D.RefFrame]
        jne     .ret
        cmp     byte [rax + MI.ref1], NONE and 0xFF
        jne     .ret
        movzx   ecx, byte [rax + MI.size] ; candSz
        lea     rdx, [av1_num_4x4_w]
        movzx   r8d, byte [rdx + rcx]   ; candW4
        lea     rdx, [av1_num_4x4_h]
        movzx   r9d, byte [rdx + rcx]   ; candH4
        lea     ecx, [r9 - 1]           ; candRow = mvRow & ~(candH4 - 1)
        not     ecx
        and     edi, ecx
        lea     ecx, [r8 - 1]           ; candCol = mvCol & ~(candW4 - 1)
        not     ecx
        and     esi, ecx
        lea     r10d, [rdi*4]           ; midY = candRow * 4 + candH4 * 2 - 1
        lea     r10d, [r10 + r9*2 - 1]
        lea     r11d, [rsi*4]           ; midX = candCol * 4 + candW4 * 2 - 1
        lea     r11d, [r11 + r8*2 - 1]
        AV1_MI_ADDR rax, eax, edi, esi
        movsx   r8d, word [rax + MI.mv0]     ; Mvs[candRow][candCol][0]
        movsx   r9d, word [rax + MI.mv0 + 2]
        ; threshold = Clip3(16, 112, Max(Block_Width, Block_Height))
        mov     ecx, [r15 + AV1D.MiSize]
        lea     rdx, [av1_num_4x4_w]
        movzx   edx, byte [rdx + rcx]
        lea     rax, [av1_num_4x4_h]
        movzx   eax, byte [rax + rcx]
        cmp     edx, eax
        cmovb   edx, eax
        shl     edx, 2
        mov     eax, 16
        cmp     edx, eax
        cmovl   edx, eax
        mov     eax, 112
        cmp     edx, eax
        cmovg   edx, eax
        movsx   eax, word [r15 + AV1D.Mv]     ; mvDiffRow
        mov     ecx, r8d
        sub     ecx, eax
        ABS32   ecx, eax
        movsx   eax, word [r15 + AV1D.Mv + 2] ; mvDiffCol
        mov     edi, r9d
        sub     edi, eax
        ABS32   edi, eax
        add     ecx, edi
        xor     esi, esi                ; valid
        cmp     ecx, edx
        setle   sil
        inc     dword [r15 + AV1D.NumSamplesScanned] ; step 1
        test    esi, esi                ; step 2
        jnz     .store
        cmp     dword [r15 + AV1D.NumSamplesScanned], 1
        ja      .ret
.store:                                 ; step 3
        mov     eax, [r15 + AV1D.NumSamples]
        shl     eax, 4
        lea     rax, [r15 + AV1D.CandList + rax]
        lea     ecx, [r10*8]
        mov     [rax], ecx
        add     ecx, r8d
        mov     [rax + 8], ecx
        lea     ecx, [r11*8]
        mov     [rax + 4], ecx
        add     ecx, r9d
        mov     [rax + 12], ecx
        add     [r15 + AV1D.NumSamples], esi ; step 4
.ret:
        ret

; av1_find_warp_samples() - find warp samples process (7.10.4.1).
av1_find_warp_samples:
        push    rbx                     ; w4
        push    rbp                     ; h4
        push    r12                     ; i
        push    r13                     ; doTopLeft
        push    r14                     ; doTopRight
        xor     eax, eax
        mov     [r15 + AV1D.NumSamples], eax
        mov     [r15 + AV1D.NumSamplesScanned], eax
        mov     eax, [r15 + AV1D.MiSize]
        lea     rcx, [av1_num_4x4_w]
        movzx   ebx, byte [rcx + rax]
        lea     rcx, [av1_num_4x4_h]
        movzx   ebp, byte [rcx + rax]
        mov     r13d, 1
        mov     r14d, 1
        cmp     dword [r15 + AV1D.AvailU], 0
        je      .left
        mov     edi, [r15 + AV1D.MiRow]
        dec     edi
        mov     esi, [r15 + AV1D.MiCol]
        AV1_MI_ADDR rax, eax, edi, esi
        movzx   eax, byte [rax + MI.size]
        lea     rcx, [av1_num_4x4_w]
        movzx   eax, byte [rcx + rax]   ; srcW
        cmp     ebx, eax
        ja      .above_multi
        lea     ecx, [rax - 1]          ; colOffset = -(MiCol & (srcW - 1))
        and     ecx, [r15 + AV1D.MiCol]
        neg     ecx
        jns     @f
        xor     r13d, r13d
@@:
        add     ecx, eax                ; colOffset + srcW > w4
        cmp     ecx, ebx
        jle     @f
        xor     r14d, r14d
@@:
        mov     edi, -1
        xor     esi, esi
        call    add_sample
        jmp     .left
.above_multi:
        mov     eax, [r15 + AV1D.MiCols]
        sub     eax, [r15 + AV1D.MiCol]
        cmp     eax, ebx
        cmovg   eax, ebx
        mov     [r15 + PV + MVP.wsLimit], eax
        xor     r12d, r12d
.am_loop:
        cmp     r12d, [r15 + PV + MVP.wsLimit]
        jge     .left
        mov     edi, [r15 + AV1D.MiRow]
        dec     edi
        mov     esi, [r15 + AV1D.MiCol]
        add     esi, r12d
        AV1_MI_ADDR rax, eax, edi, esi
        movzx   eax, byte [rax + MI.size]
        lea     rcx, [av1_num_4x4_w]
        movzx   eax, byte [rcx + rax]
        cmp     eax, ebx                ; miStep = Min(w4, srcW)
        cmova   eax, ebx
        mov     esi, r12d
        add     r12d, eax
        mov     edi, -1
        call    add_sample
        jmp     .am_loop
.left:
        cmp     dword [r15 + AV1D.AvailL], 0
        je      .corners
        mov     edi, [r15 + AV1D.MiRow]
        mov     esi, [r15 + AV1D.MiCol]
        dec     esi
        AV1_MI_ADDR rax, eax, edi, esi
        movzx   eax, byte [rax + MI.size]
        lea     rcx, [av1_num_4x4_h]
        movzx   eax, byte [rcx + rax]   ; srcH
        cmp     ebp, eax
        ja      .left_multi
        lea     ecx, [rax - 1]          ; rowOffset = -(MiRow & (srcH - 1))
        and     ecx, [r15 + AV1D.MiRow]
        neg     ecx
        jns     @f
        xor     r13d, r13d
@@:
        xor     edi, edi
        mov     esi, -1
        call    add_sample
        jmp     .corners
.left_multi:
        mov     eax, [r15 + AV1D.MiRows]
        sub     eax, [r15 + AV1D.MiRow]
        cmp     eax, ebp
        cmovg   eax, ebp
        mov     [r15 + PV + MVP.wsLimit], eax
        xor     r12d, r12d
.lm_loop:
        cmp     r12d, [r15 + PV + MVP.wsLimit]
        jge     .corners
        mov     edi, [r15 + AV1D.MiRow]
        add     edi, r12d
        mov     esi, [r15 + AV1D.MiCol]
        dec     esi
        AV1_MI_ADDR rax, eax, edi, esi
        movzx   eax, byte [rax + MI.size]
        lea     rcx, [av1_num_4x4_h]
        movzx   eax, byte [rcx + rax]
        cmp     eax, ebp                ; miStep = Min(h4, srcH)
        cmova   eax, ebp
        mov     edi, r12d
        add     r12d, eax
        mov     esi, -1
        call    add_sample
        jmp     .lm_loop
.corners:
        test    r13d, r13d
        jz      @f
        mov     edi, -1
        mov     esi, -1
        call    add_sample
@@:
        test    r14d, r14d
        jz      @f
        mov     eax, ebx
        cmp     eax, ebp
        cmovb   eax, ebp
        cmp     eax, 16
        ja      @f
        mov     edi, -1
        mov     esi, ebx
        call    add_sample
@@:
        cmp     dword [r15 + AV1D.NumSamples], 0
        jne     @f
        cmp     dword [r15 + AV1D.NumSamplesScanned], 0
        je      @f
        mov     dword [r15 + AV1D.NumSamples], 1
@@:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ---------------------------------------------------------------------------
; Get mv projection process (7.9.3).
; eax = mv (packed), edi = numerator, esi = denominator -> eax projMv.
; Clobbers rcx, rdx, rdi, rsi, r8, r9.
get_mv_projection:
        mov     ecx, MAX_FRAME_DISTANCE ; clippedDenominator
        cmp     esi, ecx
        cmovg   esi, ecx
        cmp     edi, ecx                ; clippedNumerator
        cmovg   edi, ecx
        neg     ecx
        cmp     edi, ecx
        cmovl   edi, ecx
        mov     esi, esi
        lea     rcx, [div_mult]
        mov     r8d, [rcx + rsi*4]
        imul    r8d, edi                ; clippedNumerator * Div_Mult[]
        movsxd  r8, r8d
        movsx   r9, ax                  ; mv[0]
        imul    r9, r8
        ROUND2SIGNED64 r9, 14
        mov     rcx, -(1 shl 14) + 1
        cmp     r9, rcx
        cmovl   r9, rcx
        mov     rcx, (1 shl 14) - 1
        cmp     r9, rcx
        cmovg   r9, rcx
        sar     eax, 16                 ; mv[1]
        movsxd  rax, eax
        imul    rax, r8
        ROUND2SIGNED64 rax, 14
        mov     rcx, -(1 shl 14) + 1
        cmp     rax, rcx
        cmovl   rax, rcx
        mov     rcx, (1 shl 14) - 1
        cmp     rax, rcx
        cmovg   rax, rcx
        shl     eax, 16
        movzx   r9d, r9w
        or      eax, r9d
        ret

; project(v8 = edi, delta = esi, dstSign = edx, max8 = ecx, maxOff8 = r8d)
; (7.9.4) -> eax = v8, r9d = 1 unless posValid was cleared.
; Clobbers r10, r11.
project_pos:
        mov     r10d, edi               ; base8 = (v8 >> 3) << 3
        and     r10d, not 7
        mov     eax, esi
        test    eax, eax
        js      .neg
        sar     eax, 3 + 1 + MI_SIZE_LOG2
        jmp     .add
.neg:
        neg     eax
        shr     eax, 3 + 1 + MI_SIZE_LOG2
        neg     eax
.add:
        imul    eax, edx
        add     eax, edi
        mov     r9d, 1
        test    eax, eax
        js      .inv
        cmp     eax, ecx
        jge     .inv
        mov     r11d, r10d
        sub     r11d, r8d
        cmp     eax, r11d
        jl      .inv
        lea     r11d, [r10 + 8]
        add     r11d, r8d
        cmp     eax, r11d
        jge     .inv
        ret
.inv:
        xor     r9d, r9d
        ret

; Get block position process (7.9.4): eax = projMv, r12d = y8, r13d = x8,
; dstSign in MVP.pjSign -> eax = posValid, ecx = PosY8, edx = PosX8.
; Clobbers rdi, rsi, r8-r11.
get_block_position:
        mov     [r15 + PV + MVP.pjMv], eax
        mov     edi, r12d
        movsx   esi, ax
        mov     edx, [r15 + PV + MVP.pjSign]
        mov     ecx, [r15 + AV1D.MiRows]
        shr     ecx, 1
        mov     r8d, MAX_OFFSET_HEIGHT
        call    project_pos
        mov     [r15 + PV + MVP.pjPosY8], eax
        mov     [r15 + PV + MVP.pjValid], r9d
        mov     edi, r13d
        mov     esi, [r15 + PV + MVP.pjMv]
        sar     esi, 16
        mov     edx, [r15 + PV + MVP.pjSign]
        mov     ecx, [r15 + AV1D.MiCols]
        shr     ecx, 1
        mov     r8d, MAX_OFFSET_WIDTH
        call    project_pos
        mov     edx, eax
        mov     ecx, [r15 + PV + MVP.pjPosY8]
        mov     eax, r9d
        and     eax, [r15 + PV + MVP.pjValid]
        ret

; Projection process (7.9.2): edi = src (one av1_mf_prepare listed, so its
; size and frame type allow the projection), esi = dstSign, over the source
; rows y8 in [MVP.pjY0, MVP.pjY1).
; The loop-invariant get_relative_dist values (refToCur, refOffset per
; srcRef) are evaluated once before the loop.  A projected block stores its
; mv and refOffset (AV1_MF_PROJ); the per-dst projection of 7.9.2 is
; evaluated when a temporal candidate reads it (mf_cand).
mf_project:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     [r15 + PV + MVP.pjSign], esi
        mov     r14d, edi               ; src
        mov     eax, [r15 + AV1D.ref_frame_idx + rdi*4 - 4] ; srcIdx
        mov     rbx, [r15 + AV1D.slot + rax*8]
        mov     rax, [rbx + FR.mf]
        mov     [r15 + PV + MVP.pjMf], rax
        ; refToCur = get_relative_dist(OrderHints[src], OrderHint)
        mov     edi, [r15 + AV1D.OrderHints + r14*4]
        mov     esi, [r15 + AV1D.OrderHint]
        call    av1_get_relative_dist
        mov     ecx, eax
        ABS32   ecx, edx
        xor     edx, edx
        cmp     ecx, MAX_FRAME_DISTANCE
        setle   dl
        mov     [r15 + PV + MVP.pjRefToCurOk], edx
        imul    eax, [r15 + PV + MVP.pjSign]
        mov     [r15 + PV + MVP.pjNumer], eax
        ; refOffset[srcRef]; 0 when posValid's distance terms fail
        mov     ebp, LAST_FRAME
.ro:
        mov     edi, [r15 + AV1D.OrderHints + r14*4]
        mov     esi, [rbx + FR.saved_order_hints + rbp*4]
        call    av1_get_relative_dist
        cmp     eax, 0
        jle     .ro_inv
        cmp     eax, MAX_FRAME_DISTANCE
        jg      .ro_inv
        cmp     dword [r15 + PV + MVP.pjRefToCurOk], 0
        jne     .ro_st
.ro_inv:
        xor     eax, eax
.ro_st:
        mov     [r15 + PV + MVP.refOffset + rbp*4], eax
        inc     ebp
        cmp     ebp, ALTREF_FRAME
        jbe     .ro
        mov     r12d, [r15 + PV + MVP.pjY0] ; y8
.y:
        cmp     r12d, [r15 + PV + MVP.pjY1]
        jae     .out
        xor     r13d, r13d              ; x8
.x:
        mov     eax, [r15 + AV1D.MiCols]
        shr     eax, 1
        cmp     r13d, eax
        jae     .ny
        mov     eax, r12d               ; SavedRefFrames/SavedMvs[srcIdx][row][col]
        imul    eax, [r15 + AV1D.mf_stride]
        add     eax, r13d
        mov     rcx, [r15 + PV + MVP.pjMf]
        lea     rcx, [rcx + rax*AV1_MF_ENTRY]
        movsx   eax, byte [rcx + 4]     ; srcRef
        cmp     eax, INTRA_FRAME
        jle     .nx
        mov     r14d, [r15 + PV + MVP.refOffset + rax*4]
        test    r14d, r14d              ; posValid
        jz      .nx
        mov     ebx, [rcx]              ; mv
        mov     eax, ebx
        mov     edi, [r15 + PV + MVP.pjNumer]
        mov     esi, r14d
        call    get_mv_projection
        call    get_block_position
        test    eax, eax
        jz      .nx
        imul    ecx, [r15 + AV1D.mf_stride]
        add     ecx, edx
        mov     rdx, [r15 + AV1D.MotionFieldMvs]
        mov     [rdx + rcx*AV1_MF_PROJ], ebx        ; mv
        mov     [rdx + rcx*AV1_MF_PROJ + 4], r14d   ; refOffset
.nx:
        inc     r13d
        jmp     .x
.ny:
        inc     r12d
        jmp     .y
.out:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; Motion field estimation (7.9.1) in 64-luma-row bands.  get_block_position
; keeps a projected block in its source row group of 8 8x8 rows
; (MAX_OFFSET_HEIGHT = 0), so band b's records (rows y8 in [8b, 8b + 8))
; come only from the same rows of every source: bands are independent, and
; each one applies the sources in the spec's order.
;   av1_mf_prepare() -> eax: the frame-level part: AV1_ESTATE when a
;       reference slot named by ref_frame_idx is empty (the process is only
;       invoked for inter frames, whose 7 references must exist); the
;       refToDst values, the sources 7.9.1 projects with their dstSigns
;       (the useLast / refStamp rules; a source projects unless its size or
;       frame type rules it out, 7.9.2) and AV1D.mf_bands.
;   av1_mf_band(edi = band): the band's records: none, then every source's
;       projection of the band's rows.
;   av1_motion_field_estimation() -> eax: both, every band on the caller.
av1_motion_field_estimation:
        push    rbx
        call    av1_mf_prepare
        test    eax, eax
        jnz     .out
        xor     ebx, ebx
.band:
        cmp     ebx, [r15 + AV1D.mf_bands]
        jae     .ok
        mov     edi, ebx
        call    av1_mf_band
        inc     ebx
        jmp     .band
.ok:
        xor     eax, eax
.out:
        pop     rbx
        ret

; mf_src_ok(edi = src) -> eax 1 when 7.9.2 projects the source: same
; MiRows / MiCols, neither INTRA_ONLY_FRAME nor KEY_FRAME.
mf_src_ok:
        mov     eax, [r15 + AV1D.ref_frame_idx + rdi*4 - 4]
        mov     rcx, [r15 + AV1D.slot + rax*8]
        xor     eax, eax
        mov     edx, [rcx + FR.mi_rows]
        cmp     edx, [r15 + AV1D.MiRows]
        jne     .out
        mov     edx, [rcx + FR.mi_cols]
        cmp     edx, [r15 + AV1D.MiCols]
        jne     .out
        mov     edx, [rcx + FR.frame_type]
        cmp     edx, INTRA_ONLY_FRAME
        je      .out
        cmp     edx, KEY_FRAME
        je      .out
        inc     eax
.out:
        ret

; mf_add(edi = src, esi = dstSign) -> eax 1 when the source projects (and
; is appended to AV1D.mf_src), else 0.
mf_add:
        push    rsi
        push    rdi
        call    mf_src_ok
        pop     rdi
        pop     rsi
        test    eax, eax
        jz      .out
        mov     ecx, [r15 + AV1D.mf_nsrc]
        mov     [r15 + AV1D.mf_src + rcx*4], edi
        mov     [r15 + AV1D.mf_sign + rcx*4], esi
        inc     ecx
        mov     [r15 + AV1D.mf_nsrc], ecx
.out:
        ret

av1_mf_prepare:
        push    rbx                     ; refStamp
        push    r12
        push    r13
        xor     ecx, ecx
.chk:
        mov     eax, [r15 + AV1D.ref_frame_idx + rcx*4]
        cmp     eax, NUM_REF_FRAMES
        jae     .estate
        cmp     qword [r15 + AV1D.slot + rax*8], 0
        je      .estate
        inc     ecx
        cmp     ecx, REFS_PER_FRAME
        jb      .chk
        ; refToDst[dst] = get_relative_dist(OrderHint, OrderHints[dst])
        mov     r12d, LAST_FRAME
.rd:
        mov     edi, [r15 + AV1D.OrderHint]
        mov     esi, [r15 + AV1D.OrderHints + r12*4]
        call    av1_get_relative_dist
        mov     [r15 + AV1D.mf_ref_to_dst + r12*4], eax
        inc     r12d
        cmp     r12d, ALTREF_FRAME
        jbe     .rd
        mov     dword [r15 + AV1D.mf_nsrc], 0
        ; useLast = SavedOrderHints[lastIdx][ALTREF_FRAME] != OrderHints[GOLDEN_FRAME]
        mov     eax, [r15 + AV1D.ref_frame_idx]
        mov     rax, [r15 + AV1D.slot + rax*8]
        mov     eax, [rax + FR.saved_order_hints + ALTREF_FRAME*4]
        cmp     eax, [r15 + AV1D.OrderHints + GOLDEN_FRAME*4]
        je      @f
        mov     edi, LAST_FRAME
        mov     esi, -1
        call    mf_add
@@:
        mov     ebx, MFMV_STACK_SIZE - 2
        mov     edi, [r15 + AV1D.OrderHints + BWDREF_FRAME*4]
        mov     esi, [r15 + AV1D.OrderHint]
        call    av1_get_relative_dist
        test    eax, eax
        jle     @f
        mov     edi, BWDREF_FRAME
        mov     esi, 1
        call    mf_add
        sub     ebx, eax
@@:
        mov     edi, [r15 + AV1D.OrderHints + ALTREF2_FRAME*4]
        mov     esi, [r15 + AV1D.OrderHint]
        call    av1_get_relative_dist
        test    eax, eax
        jle     @f
        mov     edi, ALTREF2_FRAME
        mov     esi, 1
        call    mf_add
        sub     ebx, eax
@@:
        mov     edi, [r15 + AV1D.OrderHints + ALTREF_FRAME*4]
        mov     esi, [r15 + AV1D.OrderHint]
        call    av1_get_relative_dist
        test    eax, eax
        jle     @f
        test    ebx, ebx
        js      @f
        mov     edi, ALTREF_FRAME
        mov     esi, 1
        call    mf_add
        sub     ebx, eax
@@:
        test    ebx, ebx
        js      @f
        mov     edi, LAST2_FRAME
        mov     esi, -1
        call    mf_add
@@:
        ; bands of 8 8x8 rows
        mov     eax, [r15 + AV1D.MiRows]
        shr     eax, 1
        add     eax, 7
        shr     eax, 3
        mov     [r15 + AV1D.mf_bands], eax
        xor     eax, eax
        jmp     .out
.estate:
        mov     eax, AV1_ESTATE
.out:
        pop     r13
        pop     r12
        pop     rbx
        ret

av1_mf_band:
        push    rbx
        push    r12
        push    r13
        lea     eax, [rdi * 8]
        mov     [r15 + PV + MVP.pjY0], eax
        add     eax, 8
        mov     ecx, [r15 + AV1D.MiRows]
        shr     ecx, 1
        cmp     eax, ecx
        cmova   eax, ecx
        mov     [r15 + PV + MVP.pjY1], eax
        ; no projection yet: refOffset 0 at every position of the band
        ; (MotionFieldMvs = -1 << 15 in every plane)
        mov     r13d, [r15 + PV + MVP.pjY0]
.init_row:
        cmp     r13d, [r15 + PV + MVP.pjY1]
        jae     .project
        mov     eax, r13d
        imul    eax, [r15 + AV1D.mf_stride]
        mov     rdi, [r15 + AV1D.MotionFieldMvs]
        lea     rdi, [rdi + rax*AV1_MF_PROJ]
        mov     ecx, [r15 + AV1D.MiCols]
        shr     ecx, 1
        xor     eax, eax
        rep     stosq
        inc     r13d
        jmp     .init_row
.project:
        xor     ebx, ebx
.src:
        cmp     ebx, [r15 + AV1D.mf_nsrc]
        jae     .out
        mov     edi, [r15 + AV1D.mf_src + rbx*4]
        mov     esi, [r15 + AV1D.mf_sign + rbx*4]
        call    mf_project
        inc     ebx
        jmp     .src
.out:
        pop     r13
        pop     r12
        pop     rbx
        ret

; ---------------------------------------------------------------------------
; av1_motion_field_storage(edi = first 8x8 row, esi = end 8x8 row) (7.19)
; into AV1D.cur->mf over 8x8 rows [first, min(end, MiRows / 2)), odd MI
; positions only: each row reads only the MI records of its own position,
; so row ranges run concurrently.  RefOrderHint[ref_frame_idx[r -
; LAST_FRAME]] is OrderHints[r] (5.9.2).
av1_motion_field_storage:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    rdi
        push    rsi
        mov     ebp, LAST_FRAME
.ok:
        xor     eax, eax
        cmp     dword [r15 + AV1D.FrameIsIntra], 0
        jne     .ok_st
        mov     edi, [r15 + AV1D.OrderHints + rbp*4]
        mov     esi, [r15 + AV1D.OrderHint]
        call    av1_get_relative_dist
        shr     eax, 31                 ; dist < 0
.ok_st:
        mov     [r15 + PV + MVP.mfOk + rbp*4], eax
        inc     ebp
        cmp     ebp, ALTREF_FRAME
        jbe     .ok
        mov     rax, [r15 + AV1D.cur]
        mov     rbx, [rax + FR.mf]
        pop     rax                     ; end
        pop     r12                     ; y8
        mov     ecx, [r15 + AV1D.MiRows]
        shr     ecx, 1
        cmp     eax, ecx
        cmova   eax, ecx
        mov     [r15 + PV + MVP.mfEnd], eax
.y:
        cmp     r12d, [r15 + PV + MVP.mfEnd]
        jae     .done
        xor     r13d, r13d              ; x8
.x:
        mov     eax, [r15 + AV1D.MiCols]
        shr     eax, 1
        cmp     r13d, eax
        jae     .ny
        lea     edi, [r12*2 + 1]
        lea     esi, [r13*2 + 1]
        AV1_MI_ADDR rbp, ebp, edi, esi
        mov     r14d, NONE and 0xFF     ; MfRefFrames
        xor     r8d, r8d                ; MfMvs
        xor     ecx, ecx                ; list
.list:
        movsx   eax, byte [rbp + MI.ref0 + rcx]
        cmp     eax, INTRA_FRAME
        jle     .nlist
        cmp     dword [r15 + PV + MVP.mfOk + rax*4], 0
        je      .nlist
        movsx   edx, word [rbp + MI.mv0 + rcx*4]
        ABS32   edx, edi
        cmp     edx, REFMVS_LIMIT
        jg      .nlist
        movsx   edx, word [rbp + MI.mv0 + rcx*4 + 2]
        ABS32   edx, edi
        cmp     edx, REFMVS_LIMIT
        jg      .nlist
        mov     r14d, eax
        mov     r8d, dword [rbp + MI.mv0 + rcx*4]
.nlist:
        inc     ecx
        cmp     ecx, 2
        jb      .list
        mov     eax, r12d
        imul    eax, [r15 + AV1D.mf_stride]
        add     eax, r13d
        mov     [rbx + rax*AV1_MF_ENTRY], r8d
        movzx   r14d, r14b
        mov     [rbx + rax*AV1_MF_ENTRY + 4], r14d
        inc     r13d
        jmp     .x
.ny:
        inc     r12d
        jmp     .y
.done:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
