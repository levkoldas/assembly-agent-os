; av1_enc_me.asm - AV1 encoder distortion kernels and motion search.
;
; Part of the encoder (lib/media/av1_enc.asm header; layout
; av1_enc_priv.inc).  r15 = AV1D context of the encoder; E at ENC.
;
;   av1e_sse(rdi = a, rsi = a stride, rdx = b, rcx = b stride, r8d = w,
;       r9d = h) -> rax: sum of squared differences of two u16 blocks
;       (strides in bytes; samples <= 10 bits, so differences fit i16 and
;       pmaddwd pairs fit i32; sums are widened to 64 bits per 8 samples).
;   av1e_satd(rdi = i32 residual, esi = stride (elements), edx = w,
;       ecx = h) -> rax: sum over 4x4 blocks of |4x4 Hadamard| / 2
;       (w, h multiples of 4).
;   av1e_isqrt(rax) -> rax = floor(sqrt(rax)).
;   av1e_motion_search() -> eax = Mv (row low word, col high word, 1/8 pel,
;       even: quarter-pel precision) for the current block (av1_block_setup
;       and av1e_set_block done, RefFrame[0] = LAST_FRAME,
;       av1_find_mv_stack run).
;
; Motion search (decision only, any result is a valid motion vector):
; integer-pel stage on the LAST reference's luma samples with the clamped
; addressing of the spec's block inter prediction (7.11.3.4: at integer
; positions the filter is the identity, so the prediction is exactly the
; clamped reference sample), from the start points 0 and the MV stack
; candidates, then a diamond search with steps 16, 8, 4, 2, 1; then half-
; and quarter-pel refinement over the 8 neighbours, each evaluated with
; av1_predict_inter (the decoder's own prediction).  Cost:
; 16 * SAD + (sqrt(256 * rdmult / dw) * R) >> 9 with R the q9 rate of the
; motion vector difference to RefStackMv[0] (the SAD-domain lambda is the
; square root of the SSE-domain lambda, as HM's motion search).
; Search range: |mv| < 1024 pel in both components (|Mv| < 2^14, 6.10.25).

format ELF64
use64

include 'lib/media/av1_entropy.inc'
include 'lib/media/av1_dec.inc'
include 'lib/media/av1_coeffs.inc'
include 'lib/media/av1_enc_priv.inc'

public av1e_sse
public av1e_satd
public av1e_isqrt
public av1e_motion_search

extrn av1e_mv_cost
extrn av1_predict_inter
extrn av1_block_store_mi_mode
extrn av1e_src_at
extrn av1_num_4x4_w
extrn av1_num_4x4_h

ME_LIMIT = 1023 * 8             ; |mv| bound in 1/8 pel

section '.text' executable

; ------------------------------------------------------------------ kernels
av1e_sse:
        pxor    xmm7, xmm7
        pxor    xmm6, xmm6                      ; u64 accumulator
        xor     eax, eax                        ; scalar tail accumulator
        test    r8d, r8d
        jz      .done
        test    r9d, r9d
        jz      .done
        mov     r10d, r8d
        and     r10d, -8                        ; vector columns
.row:
        xor     r11d, r11d
.v:
        cmp     r11d, r10d
        jae     .tail
        movdqu  xmm0, [rdi + r11 * 2]
        movdqu  xmm1, [rdx + r11 * 2]
        psubw   xmm0, xmm1
        pmaddwd xmm0, xmm0
        movdqa  xmm1, xmm0
        punpckldq xmm0, xmm7
        punpckhdq xmm1, xmm7
        paddq   xmm6, xmm0
        paddq   xmm6, xmm1
        add     r11d, 8
        jmp     .v
.tail:
        cmp     r11d, r8d
        jae     .rn
        movzx   r10d, word [rdi + r11 * 2]
        push    rcx
        movzx   ecx, word [rdx + r11 * 2]
        sub     r10d, ecx
        pop     rcx
        imul    r10d, r10d
        add     rax, r10
        inc     r11d
        mov     r10d, r8d
        and     r10d, -8
        jmp     .tail
.rn:
        add     rdi, rsi
        add     rdx, rcx
        dec     r9d
        jnz     .row
.done:
        movq    r10, xmm6
        add     rax, r10
        psrldq  xmm6, 8
        movq    r10, xmm6
        add     rax, r10
        ret

av1e_satd:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, 64
        xor     r14, r14                        ; total
        mov     r12d, esi                       ; stride
        xor     r13d, r13d                      ; y
.by:
        cmp     r13d, ecx
        jae     .done
        xor     ebp, ebp                        ; x
.bx:
        cmp     ebp, edx
        jae     .bn
        ; load 4x4 into [rsp] (i32), rows: horizontal transform in place
        mov     eax, r13d
        imul    eax, r12d
        add     eax, ebp
        lea     r8, [rdi + rax * 4]
        xor     r9d, r9d
.hr:
        mov     eax, [r8]
        mov     r10d, [r8 + 4]
        mov     r11d, [r8 + 8]
        mov     ebx, [r8 + 12]
        lea     esi, [rax + r10]                ; a + b
        sub     eax, r10d                       ; a - b
        lea     r10d, [r11 + rbx]               ; c + d
        sub     r11d, ebx                       ; c - d
        lea     ebx, [rsi + r10]
        mov     [rsp + r9 * 4], ebx
        sub     esi, r10d
        mov     [rsp + r9 * 4 + 8], esi
        lea     ebx, [rax + r11]
        mov     [rsp + r9 * 4 + 4], ebx
        sub     eax, r11d
        mov     [rsp + r9 * 4 + 12], eax
        mov     eax, r12d
        lea     r8, [r8 + rax * 4]
        add     r9d, 4
        cmp     r9d, 16
        jb      .hr
        ; vertical transform and |.| sum
        xor     r9d, r9d
.vc:
        mov     eax, [rsp + r9 * 4]
        mov     r10d, [rsp + r9 * 4 + 16]
        mov     r11d, [rsp + r9 * 4 + 32]
        mov     ebx, [rsp + r9 * 4 + 48]
        lea     esi, [rax + r10]
        sub     eax, r10d
        lea     r10d, [r11 + rbx]
        sub     r11d, ebx
        lea     ebx, [rsi + r10]
        call    .abs_add
        mov     ebx, esi
        sub     ebx, r10d
        call    .abs_add
        lea     ebx, [rax + r11]
        call    .abs_add
        mov     ebx, eax
        sub     ebx, r11d
        call    .abs_add
        inc     r9d
        cmp     r9d, 4
        jb      .vc
        add     ebp, 4
        jmp     .bx
.bn:
        add     r13d, 4
        jmp     .by
.done:
        mov     rax, r14
        shr     rax, 1
        add     rsp, 64
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
.abs_add:
        mov     r8d, ebx
        neg     r8d
        cmovs   r8d, ebx
        add     r14, r8
        ret

av1e_isqrt:
        test    rax, rax
        jz      .z
        cvtsi2sd xmm0, rax
        sqrtsd  xmm0, xmm0
        cvttsd2si rcx, xmm0
        ; correct the double rounding
.up:
        lea     rdx, [rcx + 1]
        imul    rdx, rdx
        cmp     rdx, rax
        ja      .down
        inc     rcx
        jmp     .up
.down:
        mov     rdx, rcx
        imul    rdx, rdx
        cmp     rdx, rax
        jbe     .d
        dec     rcx
        jmp     .down
.d:
        mov     rax, rcx
.z:
        ret

; ------------------------------------------------------------ motion search
; Frame of av1e_motion_search (stack).
MS_SRC    = 0           ; u16* source block
MS_REF    = 8           ; u16* reference luma plane
MS_SSTR   = 16          ; source stride (bytes)
MS_RSTR   = 20          ; reference stride (bytes)
MS_W      = 24
MS_H      = 28
MS_X      = 32          ; block luma x
MS_Y      = 36
MS_LASTX  = 40
MS_LASTY  = 44
MS_LAM    = 48          ; sqrt(256 * rdmult / dw)
MS_BEST   = 56          ; best cost (u64)
MS_BMV    = 64          ; best mv (row lo, col hi)
MS_PRED   = 68          ; mv prediction for the rate
MS_STEP   = 72
MS_I      = 76
MS_CUR    = 80          ; u16* CurrFrame luma block
MS_CSTR   = 88
MS_FRAME  = 96

av1e_motion_search:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, MS_FRAME
        mov     rbp, rsp
        ; geometry
        mov     eax, [r15 + AV1D.MiCol]
        shl     eax, 2
        mov     [rbp + MS_X], eax
        mov     ecx, [r15 + AV1D.MiRow]
        shl     ecx, 2
        mov     [rbp + MS_Y], ecx
        mov     edx, [r15 + AV1D.bw4]
        shl     edx, 2
        mov     [rbp + MS_W], edx
        mov     edx, [r15 + AV1D.bh4]
        shl     edx, 2
        mov     [rbp + MS_H], edx
        xor     edi, edi
        mov     esi, eax
        mov     edx, ecx
        call    av1e_src_at
        mov     [rbp + MS_SRC], rax
        mov     [rbp + MS_SSTR], ecx
        mov     rax, [r15 + AV1D.cur]
        mov     ecx, [rax + FR.stride_y]
        mov     [rbp + MS_CSTR], ecx
        mov     edx, [rbp + MS_Y]
        imul    rdx, rcx
        add     rdx, [rax + FR.y]
        mov     ecx, [rbp + MS_X]
        lea     rdx, [rdx + rcx * 2]
        mov     [rbp + MS_CUR], rdx
        mov     eax, [r15 + AV1D.ref_frame_idx]          ; LAST
        mov     rax, [r15 + AV1D.slot + rax * 8]
        mov     rcx, [rax + FR.y]
        mov     [rbp + MS_REF], rcx
        mov     ecx, [rax + FR.stride_y]
        mov     [rbp + MS_RSTR], ecx
        mov     ecx, [rax + FR.upscaled_width]
        dec     ecx
        mov     [rbp + MS_LASTX], ecx
        mov     ecx, [rax + FR.frame_height]
        dec     ecx
        mov     [rbp + MS_LASTY], ecx
        ; lambda
        mov     rax, [ENC + E.rdmult]
        shl     rax, 8
        xor     edx, edx
        div     qword [ENC + E.dw]
        call    av1e_isqrt
        mov     [rbp + MS_LAM], rax
        mov     eax, dword [r15 + AV1D.RefStackMv]
        cmp     dword [r15 + AV1D.NumMvFound], 0
        jne     .pred
        mov     eax, dword [r15 + AV1D.GlobalMvs]
.pred:
        mov     [rbp + MS_PRED], eax
        mov     qword [rbp + MS_BEST], -1
        mov     dword [rbp + MS_BMV], 0
        ; integer start points: 0 and the stack candidates
        xor     edi, edi
        call    .eval_int
        mov     dword [rbp + MS_I], 0
.cand:
        mov     eax, [rbp + MS_I]
        cmp     eax, [r15 + AV1D.NumMvFound]
        jge     .diamond
        cmp     eax, 4
        jae     .diamond
        mov     edi, dword [r15 + AV1D.RefStackMv + rax * 8]
        call    round_int_mv
        mov     edi, eax
        call    .eval_int
        inc     dword [rbp + MS_I]
        jmp     .cand
.diamond:
        mov     dword [rbp + MS_STEP], 16 * 8
.dstep:
        mov     r12d, [rbp + MS_BMV]            ; centre of this round
        xor     r13d, r13d                      ; direction
.dir:
        mov     edi, r12d
        mov     ecx, [rbp + MS_STEP]
        call    offset_mv                       ; r13d direction 0..3
        mov     edi, eax
        call    .eval_int
        inc     r13d
        cmp     r13d, 4
        jb      .dir
        cmp     r12d, [rbp + MS_BMV]
        jne     .dstep                          ; moved: same step again
        shr     dword [rbp + MS_STEP], 1
        cmp     dword [rbp + MS_STEP], 8
        jae     .dstep
        ; sub-pel: half then quarter, 8 neighbours each, with the decoder's
        ; prediction (cost re-based on the integer best)
        mov     edi, [rbp + MS_BMV]
        mov     dword [rbp + MS_BMV], 0
        mov     qword [rbp + MS_BEST], -1
        call    .eval_sub
        mov     dword [rbp + MS_STEP], 4
.sstep:
        mov     r12d, [rbp + MS_BMV]
        xor     r13d, r13d
.sdir:
        mov     edi, r12d
        mov     ecx, [rbp + MS_STEP]
        call    offset_mv8                      ; r13d direction 0..7
        mov     edi, eax
        call    .eval_sub
        inc     r13d
        cmp     r13d, 8
        jb      .sdir
        shr     dword [rbp + MS_STEP], 1
        cmp     dword [rbp + MS_STEP], 2
        jae     .sstep
        mov     eax, [rbp + MS_BMV]
        add     rsp, MS_FRAME
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; .eval_int(edi = integer mv): cost by clamped SAD; updates the best.
.eval_int:
        push    rbx
        push    r12
        push    r13
        push    r14
        sub     rsp, 8
        mov     ebx, edi
        call    mv_in_range
        test    eax, eax
        jz      .ei_out
        movsx   eax, bx                         ; row (1/8)
        sar     eax, 3
        add     eax, [rbp + MS_Y]
        mov     r12d, eax                       ; ref top
        mov     eax, ebx
        sar     eax, 16
        sar     eax, 3
        add     eax, [rbp + MS_X]
        mov     r13d, eax                       ; ref left
        xor     r14d, r14d                      ; SAD
        xor     r8d, r8d                        ; i
.ei_row:
        cmp     r8d, [rbp + MS_H]
        jae     .ei_cost
        lea     eax, [r12 + r8]
        xor     ecx, ecx
        test    eax, eax
        cmovs   eax, ecx
        cmp     eax, [rbp + MS_LASTY]
        cmovg   eax, [rbp + MS_LASTY]
        imul    eax, [rbp + MS_RSTR]
        mov     r10, [rbp + MS_REF]
        add     r10, rax                        ; ref row
        mov     eax, r8d
        imul    eax, [rbp + MS_SSTR]
        mov     r11, [rbp + MS_SRC]
        add     r11, rax                        ; src row
        xor     r9d, r9d                        ; j
.ei_col:
        cmp     r9d, [rbp + MS_W]
        jae     .ei_rn
        lea     eax, [r13 + r9]
        xor     ecx, ecx
        test    eax, eax
        cmovs   eax, ecx
        cmp     eax, [rbp + MS_LASTX]
        cmovg   eax, [rbp + MS_LASTX]
        movzx   eax, word [r10 + rax * 2]
        movzx   ecx, word [r11 + r9 * 2]
        sub     eax, ecx
        mov     ecx, eax
        neg     ecx
        cmovs   ecx, eax
        add     r14d, ecx
        inc     r9d
        jmp     .ei_col
.ei_rn:
        inc     r8d
        jmp     .ei_row
.ei_cost:
        mov     edi, r14d
        mov     esi, ebx
        call    .update
.ei_out:
        add     rsp, 8
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; .eval_sub(edi = mv): SAD of av1_predict_inter's luma prediction.
.eval_sub:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     ebx, edi
        call    mv_in_range
        test    eax, eax
        jz      .es_out
        mov     dword [r15 + AV1D.Mv], ebx
        call    av1_block_store_mi_mode
        sub     rsp, 16
        mov     eax, [r15 + AV1D.MiCol]
        mov     [rsp], rax                      ; candCol ([rsp + 8] at entry)
        xor     edi, edi
        mov     esi, [rbp + MS_X]
        mov     edx, [rbp + MS_Y]
        mov     ecx, [rbp + MS_W]
        mov     r8d, [rbp + MS_H]
        mov     r9d, [r15 + AV1D.MiRow]
        call    av1_predict_inter
        add     rsp, 16
        test    eax, eax
        jnz     .es_out
        ; SAD of CurrFrame against the source
        xor     r12d, r12d
        xor     r8d, r8d
.es_row:
        cmp     r8d, [rbp + MS_H]
        jae     .es_cost
        mov     eax, r8d
        imul    eax, [rbp + MS_CSTR]
        mov     r10, [rbp + MS_CUR]
        add     r10, rax
        mov     eax, r8d
        imul    eax, [rbp + MS_SSTR]
        mov     r11, [rbp + MS_SRC]
        add     r11, rax
        xor     r9d, r9d
.es_col:
        cmp     r9d, [rbp + MS_W]
        jae     .es_rn
        movzx   eax, word [r10 + r9 * 2]
        movzx   ecx, word [r11 + r9 * 2]
        sub     eax, ecx
        mov     ecx, eax
        neg     ecx
        cmovs   ecx, eax
        add     r12d, ecx
        inc     r9d
        jmp     .es_col
.es_rn:
        inc     r8d
        jmp     .es_row
.es_cost:
        mov     edi, r12d
        mov     esi, ebx
        call    .update
.es_out:
        add     rsp, 8
        pop     r12
        pop     rbx
        ret

; .update(edi = SAD, esi = mv): cost = 16 SAD + lam * R(mv - pred) >> 9.
.update:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     ebx, esi
        mov     r12d, edi
        shl     r12, 4
        movsx   edi, bx
        movsx   eax, word [rbp + MS_PRED]
        sub     edi, eax
        mov     esi, ebx
        sar     esi, 16
        movsx   eax, word [rbp + MS_PRED + 2]
        sub     esi, eax
        call    av1e_mv_cost
        imul    rax, [rbp + MS_LAM]
        shr     rax, 9
        add     rax, r12
        cmp     rax, [rbp + MS_BEST]
        jae     .u_out
        mov     [rbp + MS_BEST], rax
        mov     [rbp + MS_BMV], ebx
.u_out:
        add     rsp, 8
        pop     r12
        pop     rbx
        ret

; mv_in_range(ebx = mv) -> eax = 1 when both components are within
; ME_LIMIT.  Leaf.
mv_in_range:
        xor     eax, eax
        movsx   ecx, bx
        mov     edx, ecx
        neg     edx
        cmovs   edx, ecx
        cmp     edx, ME_LIMIT
        ja      .no
        mov     ecx, ebx
        sar     ecx, 16
        mov     edx, ecx
        neg     edx
        cmovs   edx, ecx
        cmp     edx, ME_LIMIT
        ja      .no
        inc     eax
.no:    ret

; round_int_mv(edi = mv) -> eax = mv with both components rounded to whole
; pels (multiples of 8).  Leaf.
round_int_mv:
        movsx   eax, di
        add     eax, 4
        and     eax, -8
        mov     ecx, edi
        sar     ecx, 16
        add     ecx, 4
        and     ecx, -8
        shl     ecx, 16
        movzx   eax, ax
        or      eax, ecx
        ret

; offset_mv(edi = mv, ecx = step, r13d = dir 0..3) -> eax: mv moved up,
; down, left or right by step (1/8 units).  Leaf.
offset_mv:
        movsx   eax, di
        mov     edx, edi
        sar     edx, 16
        cmp     r13d, 1
        jb      .up
        je      .down
        cmp     r13d, 2
        je      .left
        add     edx, ecx
        jmp     .pack
.up:    sub     eax, ecx
        jmp     .pack
.down:  add     eax, ecx
        jmp     .pack
.left:  sub     edx, ecx
.pack:
        movzx   eax, ax
        shl     edx, 16
        or      eax, edx
        ret

; offset_mv8(edi = mv, ecx = step, r13d = dir 0..7) -> eax: the 8
; neighbours (row, col offsets in {-1, 0, 1} * step, not both 0).  Leaf.
offset_mv8:
        lea     rax, [nb8_dr]
        movsx   r8d, byte [rax + r13]
        lea     rax, [nb8_dc]
        movsx   r9d, byte [rax + r13]
        imul    r8d, ecx
        imul    r9d, ecx
        movsx   eax, di
        add     eax, r8d
        mov     edx, edi
        sar     edx, 16
        add     edx, r9d
        movzx   eax, ax
        shl     edx, 16
        or      eax, edx
        ret

section '.rodata' align 16
nb8_dr: db -1, -1, -1, 0, 0, 1, 1, 1
nb8_dc: db -1, 0, 1, -1, 1, -1, 0, 1
