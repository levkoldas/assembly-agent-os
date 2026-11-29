; av1_lr.asm - AV1 normative loop restoration block filter (spec 7.17).
;
; Pure caller-owned kernel: one restoration block, no allocation, no writable
; module state, no libc.  See av1_lr.inc for the record ABI.
;
; Implementation notes:
;   * lr_get_sample transcribes the get source sample process (7.17.6): the
;     coordinate is cropped to PlaneEndX/PlaneEndY and [0, ...], then samples
;     inside the stripe come from UpscaledCdefFrame.  Outside the stripe they
;     come from UpscaledCurrFrame, with the third line above/below folded onto
;     the second line by the Max(StripeStartY-2, y) / Min(StripeEndY+2, y)
;     clamps.
;   * The Wiener temporary and the SGR z/b2 products use 64-bit intermediates.
;   * All lookup tables live in .rodata through av1_lr.inc.

format ELF64
use64

section '.rodata'
include 'lib/media/av1_lr.inc'

; LR_VALIDATE bad: the argument rules of av1_lr.inc for the record at rdi
; (jumps to bad when violated).  Clobbers rax, rcx, rdx, rsi, r8.
macro LR_VALIDATE bad {
    local .bd_ok, .type_ok, .sgr_ptr, .ptrs_ok
    test rdi, rdi
    jz bad
    cmp dword [rdi + LR_PLANE], 2
    ja bad
    mov eax, dword [rdi + LR_BITDEPTH]
    cmp eax, 8
    je .bd_ok
    cmp eax, 10
    jne bad
.bd_ok:
    mov eax, dword [rdi + LR_W]
    dec eax
    cmp eax, 7
    ja bad
    mov eax, dword [rdi + LR_H]
    dec eax
    cmp eax, 7
    ja bad
    mov r8d, dword [rdi + LR_TYPE]
    cmp r8d, LR_RESTORE_NONE
    je .type_ok
    cmp r8d, LR_RESTORE_WIENER
    je .type_ok
    cmp r8d, LR_RESTORE_SGRPROJ
    jne bad
.type_ok:
    cmp dword [rdi + LR_STRIDE], 0
    je bad
    cmp qword [rdi + LR_LR], 0
    je bad
    cmp qword [rdi + LR_CDEF], 0
    je bad
    cmp r8d, LR_RESTORE_NONE
    je .ptrs_ok
    cmp qword [rdi + LR_CURR], 0
    je bad
    cmp qword [rdi + LR_CURR_BELOW], 0
    je bad
    cmp r8d, LR_RESTORE_WIENER
    jne .sgr_ptr
    cmp qword [rdi + LR_WIENER], 0
    je bad
    jmp .ptrs_ok
.sgr_ptr:
    cmp qword [rdi + LR_SGR_XQD], 0
    je bad
    cmp dword [rdi + LR_SGR_SET], 15
    ja bad
.ptrs_ok:
    ; a non-empty block inside the plane extent, stride beyond PlaneEndX
    mov eax, dword [rdi + LR_PLANE_END_X]
    mov ecx, dword [rdi + LR_PLANE_END_Y]
    cmp dword [rdi + LR_STRIDE], eax
    jbe bad
    mov edx, dword [rdi + LR_X]
    cmp edx, eax
    ja bad
    mov esi, dword [rdi + LR_Y]
    cmp esi, ecx
    ja bad
    sub eax, edx
    inc eax
    cmp dword [rdi + LR_W], eax
    ja bad
    sub ecx, esi
    inc ecx
    cmp dword [rdi + LR_H], ecx
    ja bad
    mov eax, dword [rdi + LR_STRIPE_START]
    cmp eax, dword [rdi + LR_STRIPE_END]
    jg bad
}

section '.text' executable

public av1_lr_block
public av1_lr_plane
public LR_SGR_PARAMS

; Context for lr_get_sample, laid out on av1_lr_block's stack.
CTX_CURR    = 0
CTX_CDEF    = 8
CTX_STRIDE  = 16
CTX_PENDX   = 20
CTX_PENDY   = 24
CTX_SSTART  = 28
CTX_SEND    = 32
CTX_CURR_BELOW = 40
CTX_SIZE    = 48

; av1_lr_block stack frame (rbp-relative).  The frame keeps rsp 16-byte
; aligned before helper calls (6 saved registers + 2104 bytes).
SGR_A       = 0                 ; i32 A[10][10], index (i+1)*10 + (j+1)
SGR_B       = 400               ; i32 B[10][10]
SGR_F0      = 800               ; i32 flt0[8][8]
SGR_F1      = 1056              ; i32 flt1[8][8]
WIENER_INT  = 1312              ; i32 intermediate[14][8]
CTX         = 2024              ; CTX_SIZE bytes, below FRAME_SIZE
SAVED_REC   = 1800
L_BD        = 1812
L_X         = 1816
L_Y         = 1820
L_W         = 1824
L_H         = 1828
L_TYPE      = 1832
L_STRIDE    = 1836
L_PENDX     = 1840
L_PENDY     = 1844
L_SSTART    = 1848
L_SEND      = 1852
L_SGRSET    = 1856
L_PASS      = 1860
L_R         = 1864
L_EPS       = 1868
L_N         = 1872
L_S         = 1876              ; u64
L_W0        = 1884
L_W1        = 1888
L_W2        = 1892
L_R0        = 1896
L_R1        = 1900
L_SHIFTA    = 1904
L_SHIFTD    = 1908
L_I         = 1912
L_J         = 1916
FILTER_V    = 1920              ; i32[7]
FILTER_H    = 1952              ; i32[7]
L_OFFSET    = 1984
L_HIGH      = 1988
L_LOW       = 1992
L_DY        = 1996
L_DX        = 2000
L_B64       = 2016              ; u64
FRAME_SIZE  = 2104

; ---------------------------------------------------------------------------
; av1_lr_block(rdi=&record) -> eax 0 success, 1 invalid argument
av1_lr_block:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, FRAME_SIZE
    mov rbp, rsp

    LR_VALIDATE .bad
    mov qword [rbp + SAVED_REC], rdi
    mov eax, dword [rdi + LR_BITDEPTH]
    mov dword [rbp + L_BD], eax
    mov eax, dword [rdi + LR_TYPE]
    mov dword [rbp + L_TYPE], eax
    mov eax, dword [rdi + LR_STRIDE]
    mov dword [rbp + L_STRIDE], eax
    mov eax, dword [rdi + LR_SGR_SET]
    mov dword [rbp + L_SGRSET], eax
    mov eax, dword [rdi + LR_PLANE_END_X]
    mov dword [rbp + L_PENDX], eax
    mov eax, dword [rdi + LR_PLANE_END_Y]
    mov dword [rbp + L_PENDY], eax
    mov eax, dword [rdi + LR_X]
    mov dword [rbp + L_X], eax
    mov eax, dword [rdi + LR_Y]
    mov dword [rbp + L_Y], eax
    mov eax, dword [rdi + LR_W]
    mov dword [rbp + L_W], eax
    mov eax, dword [rdi + LR_H]
    mov dword [rbp + L_H], eax
    mov eax, dword [rdi + LR_STRIPE_START]
    mov dword [rbp + L_SSTART], eax
    mov eax, dword [rdi + LR_STRIPE_END]
    mov dword [rbp + L_SEND], eax

    ; ---- source context --------------------------------------------------
    mov rax, qword [rdi + LR_CURR]
    mov qword [rbp + CTX + CTX_CURR], rax
    mov rax, qword [rdi + LR_CURR_BELOW]
    mov qword [rbp + CTX + CTX_CURR_BELOW], rax
    mov rax, qword [rdi + LR_CDEF]
    mov qword [rbp + CTX + CTX_CDEF], rax
    mov eax, dword [rbp + L_STRIDE]
    mov dword [rbp + CTX + CTX_STRIDE], eax
    mov eax, dword [rbp + L_PENDX]
    mov dword [rbp + CTX + CTX_PENDX], eax
    mov eax, dword [rbp + L_PENDY]
    mov dword [rbp + CTX + CTX_PENDY], eax
    mov eax, dword [rbp + L_SSTART]
    mov dword [rbp + CTX + CTX_SSTART], eax
    mov eax, dword [rbp + L_SEND]
    mov dword [rbp + CTX + CTX_SEND], eax

    mov eax, dword [rbp + L_TYPE]
    cmp eax, LR_RESTORE_NONE
    je .restore_none
    cmp eax, LR_RESTORE_WIENER
    je .restore_wiener
    jmp .restore_sgr

; ---------------------------------------------------------------------------
; TYPE NONE: copy the block from UpscaledCdefFrame to LrFrame.
.restore_none:
    mov rdi, qword [rbp + SAVED_REC]
    mov r8, qword [rdi + LR_CDEF]
    mov r9, qword [rdi + LR_LR]
    xor r10d, r10d
.n_row:
    cmp r10d, dword [rbp + L_H]
    jae .done
    xor r11d, r11d
.n_col:
    cmp r11d, dword [rbp + L_W]
    jae .n_next
    mov eax, dword [rbp + L_Y]
    add eax, r10d
    imul eax, dword [rbp + L_STRIDE]
    mov ecx, dword [rbp + L_X]
    add ecx, r11d
    add eax, ecx
    movzx ecx, word [r8 + rax*2]
    mov word [r9 + rax*2], cx
    inc r11d
    jmp .n_col
.n_next:
    inc r10d
    jmp .n_row

; ---------------------------------------------------------------------------
; TYPE WIENER: spec 7.17.4 with coefficient expansion (7.17.5).
.restore_wiener:
    mov rdi, qword [rbp + SAVED_REC]
    mov rsi, qword [rdi + LR_WIENER]
    ; Expand both coefficient sets.
    mov dword [rbp + FILTER_V + 12], 128
    mov dword [rbp + FILTER_H + 12], 128
    xor ecx, ecx
.wi_expand:
    mov eax, dword [rsi + rcx*4]
    mov dword [rbp + FILTER_V + rcx*4], eax
    mov edx, 6
    sub edx, ecx
    mov dword [rbp + FILTER_V + rdx*4], eax
    lea eax, [rax*2]
    sub dword [rbp + FILTER_V + 12], eax
    mov eax, dword [rsi + 12 + rcx*4]
    mov dword [rbp + FILTER_H + rcx*4], eax
    mov edx, 6
    sub edx, ecx
    mov dword [rbp + FILTER_H + rdx*4], eax
    lea eax, [rax*2]
    sub dword [rbp + FILTER_H + 12], eax
    inc ecx
    cmp ecx, 3
    jl .wi_expand

    ; offset = 1 << (BitDepth + 3), high = (1 << (BitDepth + 5)) - 1 - offset
    mov eax, dword [rbp + L_BD]
    add eax, 3
    mov ecx, eax
    mov eax, 1
    shl eax, cl
    mov dword [rbp + L_OFFSET], eax
    mov ecx, dword [rbp + L_BD]
    add ecx, 5
    mov edx, 1
    shl edx, cl
    dec edx
    sub edx, eax
    mov dword [rbp + L_HIGH], edx
    neg eax
    mov dword [rbp + L_LOW], eax

    ; Horizontal pass: intermediate[r][c] for r in [0, h+6), c in [0, w).
    mov dword [rbp + L_I], 0
.wi_row:
    mov eax, dword [rbp + L_H]
    add eax, 6
    cmp dword [rbp + L_I], eax
    jae .wi_out_rows
    mov dword [rbp + L_J], 0
.wi_col:
    mov eax, dword [rbp + L_J]
    cmp eax, dword [rbp + L_W]
    jae .wi_next_row
    xor r12d, r12d
    xor r14d, r14d
.wi_tap:
    lea rdi, [rbp + CTX]
    mov esi, dword [rbp + L_X]
    add esi, dword [rbp + L_J]
    add esi, r14d
    sub esi, 3
    mov edx, dword [rbp + L_Y]
    add edx, dword [rbp + L_I]
    sub edx, 3
    call lr_get_sample
    movsxd rcx, dword [rbp + FILTER_H + r14*4]
    imul rax, rcx
    add r12, rax
    inc r14d
    cmp r14d, 7
    jl .wi_tap
    ; v = Round2(s, 3)
    add r12, 4
    sar r12, 3
    ; Clip3(-offset, high, v)
    movsxd rcx, dword [rbp + L_LOW]
    cmp r12, rcx
    jge .wi_clip_hi
    mov r12, rcx
.wi_clip_hi:
    movsxd rcx, dword [rbp + L_HIGH]
    cmp r12, rcx
    jle .wi_store
    mov r12, rcx
.wi_store:
    mov eax, dword [rbp + L_I]
    shl eax, 3
    add eax, dword [rbp + L_J]
    mov dword [rbp + WIENER_INT + rax*4], r12d
    inc dword [rbp + L_J]
    jmp .wi_col
.wi_next_row:
    inc dword [rbp + L_I]
    jmp .wi_row

    ; Vertical pass.
.wi_out_rows:
    mov dword [rbp + L_I], 0
.wi_orow:
    mov eax, dword [rbp + L_I]
    cmp eax, dword [rbp + L_H]
    jae .done
    mov dword [rbp + L_J], 0
.wi_ocol:
    mov eax, dword [rbp + L_J]
    cmp eax, dword [rbp + L_W]
    jae .wi_onext
    xor r12d, r12d
    xor r14d, r14d
.wi_vtap:
    mov eax, dword [rbp + L_I]
    add eax, r14d
    shl eax, 3
    add eax, dword [rbp + L_J]
    movsxd rcx, dword [rbp + WIENER_INT + rax*4]
    movsxd rdx, dword [rbp + FILTER_V + r14*4]
    imul rcx, rdx
    add r12, rcx
    inc r14d
    cmp r14d, 7
    jl .wi_vtap
    ; v = Round2(s, 11), then Clip1.
    add r12, 1024
    sar r12, 11
    test r12, r12
    jns .wi_vnonneg
    xor r12d, r12d
.wi_vnonneg:
    mov ecx, dword [rbp + L_BD]
    mov eax, 1
    shl eax, cl
    dec eax
    cmp r12d, eax
    jle .wi_vstore
    movsxd r12, eax
.wi_vstore:
    mov eax, dword [rbp + L_Y]
    add eax, dword [rbp + L_I]
    imul eax, dword [rbp + L_STRIDE]
    mov ecx, dword [rbp + L_X]
    add ecx, dword [rbp + L_J]
    add eax, ecx
    mov rdx, qword [rbp + SAVED_REC]
    mov rdx, qword [rdx + LR_LR]
    mov word [rdx + rax*2], r12w
    inc dword [rbp + L_J]
    jmp .wi_ocol
.wi_onext:
    inc dword [rbp + L_I]
    jmp .wi_orow

; ---------------------------------------------------------------------------
; TYPE SGRPROJ: spec 7.17.2 with box filter 7.17.3.
.restore_sgr:
    mov rdi, qword [rbp + SAVED_REC]
    mov rsi, qword [rdi + LR_SGR_XQD]
    mov eax, dword [rsi]
    mov dword [rbp + L_W0], eax
    mov eax, dword [rsi + 4]
    mov dword [rbp + L_W1], eax
    mov eax, 128
    sub eax, dword [rbp + L_W0]
    sub eax, dword [rbp + L_W1]
    mov dword [rbp + L_W2], eax
    mov ecx, dword [rbp + L_SGRSET]
    shl ecx, 4
    lea rdx, [LR_SGR_PARAMS]
    mov eax, dword [rdx + rcx]
    mov dword [rbp + L_R0], eax
    mov eax, dword [rdx + rcx + 8]
    mov dword [rbp + L_R1], eax

    mov dword [rbp + L_PASS], 0
.sgr_pass:
    mov eax, dword [rbp + L_PASS]
    mov ecx, dword [rbp + L_SGRSET]
    shl ecx, 4
    shl eax, 3
    add ecx, eax
    lea rdx, [LR_SGR_PARAMS]
    mov eax, dword [rdx + rcx]
    mov dword [rbp + L_R], eax
    test eax, eax
    jz .sgr_pass_next
    mov eax, dword [rdx + rcx + 4]
    mov dword [rbp + L_EPS], eax

    ; n = (2*r+1)^2; n2e = n*n*eps; s = ((1<<20) + n2e/2) / n2e
    mov eax, dword [rbp + L_R]
    lea eax, [rax*2 + 1]
    imul eax, eax
    mov dword [rbp + L_N], eax
    movsxd rax, eax
    imul rax, rax
    mov ecx, dword [rbp + L_EPS]
    imul rax, rcx
    mov rdi, rax
    shr rax, 1
    add rax, 1048576
    xor edx, edx
    div rdi
    mov qword [rbp + L_S], rax
    mov eax, dword [rbp + L_BD]
    sub eax, 8
    mov dword [rbp + L_SHIFTD], eax
    shl eax, 1
    mov dword [rbp + L_SHIFTA], eax

    ; A/B arrays for i in [-1, h], j in [-1, w].
    mov dword [rbp + L_I], -1
.sgr_ai:
    mov eax, dword [rbp + L_I]
    cmp eax, dword [rbp + L_H]
    jg .sgr_ai_done
    mov dword [rbp + L_J], -1
.sgr_aj:
    mov eax, dword [rbp + L_J]
    cmp eax, dword [rbp + L_W]
    jg .sgr_aj_done
    xor r12d, r12d
    xor r13d, r13d
    mov eax, dword [rbp + L_R]
    neg eax
    mov dword [rbp + L_DY], eax
.sgr_dy:
    mov eax, dword [rbp + L_DY]
    cmp eax, dword [rbp + L_R]
    jg .sgr_dy_done
    mov eax, dword [rbp + L_R]
    neg eax
    mov dword [rbp + L_DX], eax
.sgr_dx:
    mov eax, dword [rbp + L_DX]
    cmp eax, dword [rbp + L_R]
    jg .sgr_dx_done
    lea rdi, [rbp + CTX]
    mov esi, dword [rbp + L_X]
    add esi, dword [rbp + L_J]
    add esi, dword [rbp + L_DX]
    mov edx, dword [rbp + L_Y]
    add edx, dword [rbp + L_I]
    add edx, dword [rbp + L_DY]
    call lr_get_sample
    mov ecx, eax
    imul rcx, rcx
    add r12, rcx                    ; a += c*c
    add r13, rax                    ; b += c
    inc dword [rbp + L_DX]
    jmp .sgr_dx
.sgr_dx_done:
    inc dword [rbp + L_DY]
    jmp .sgr_dy
.sgr_dy_done:
    ; a = Round2(a, 2*(bd-8)), d = Round2(b, bd-8).  The b2 product below
    ; uses the original (unrounded) b, so keep a copy.
    mov qword [rbp + L_B64], r13
    mov ecx, dword [rbp + L_SHIFTA]
    test ecx, ecx
    jz .sgr_a_rounded
    dec ecx
    mov rax, 1
    shl rax, cl
    add r12, rax
    mov ecx, dword [rbp + L_SHIFTA]
    sar r12, cl
.sgr_a_rounded:
    mov ecx, dword [rbp + L_SHIFTD]
    test ecx, ecx
    jz .sgr_d_rounded
    dec ecx
    mov rax, 1
    shl rax, cl
    add r13, rax
    mov ecx, dword [rbp + L_SHIFTD]
    sar r13, cl
.sgr_d_rounded:
    ; p = Max(0, a*n - d*d)
    mov rax, r12
    movsxd rcx, dword [rbp + L_N]
    imul rax, rcx
    mov rdx, r13
    imul rdx, rdx
    sub rax, rdx
    jns .sgr_p_ok
    xor eax, eax
.sgr_p_ok:
    ; z = Round2(p*s, 20)
    mov rcx, qword [rbp + L_S]
    imul rax, rcx
    add rax, 524288
    sar rax, 20
    ; a2
    cmp rax, 255
    jl .sgr_z_lt255
    mov eax, 256
    jmp .sgr_a2_ready
.sgr_z_lt255:
    test rax, rax
    jnz .sgr_z_pos
    mov eax, 1
    jmp .sgr_a2_ready
.sgr_z_pos:
    mov rcx, rax                    ; z
    shl rax, 8
    mov rdx, rcx
    shr rdx, 1
    add rax, rdx
    lea rdi, [rcx + 1]
    xor edx, edx
    div rdi
.sgr_a2_ready:
    ; A[i+1][j+1] = a2
    mov ecx, dword [rbp + L_I]
    inc ecx
    imul ecx, ecx, 10
    mov edx, dword [rbp + L_J]
    inc edx
    add ecx, edx
    mov dword [rbp + SGR_A + rcx*4], eax
    mov r14d, eax                   ; a2
    ; oneOverN = ((1<<12) + n/2) / n
    mov ecx, dword [rbp + L_N]
    mov eax, ecx
    shr eax, 1
    add eax, 4096
    xor edx, edx
    div ecx
    mov r15d, eax                   ; oneOverN
    ; b2 = (256 - a2) * b * oneOverN, B = Round2(b2, 12)
    mov eax, 256
    sub eax, r14d
    movsxd rax, eax
    imul rax, qword [rbp + L_B64]
    movsxd rcx, r15d
    imul rax, rcx
    add rax, 2048
    sar rax, 12
    mov ecx, dword [rbp + L_I]
    inc ecx
    imul ecx, ecx, 10
    mov edx, dword [rbp + L_J]
    inc edx
    add ecx, edx
    mov dword [rbp + SGR_B + rcx*4], eax

    inc dword [rbp + L_J]
    jmp .sgr_aj
.sgr_aj_done:
    inc dword [rbp + L_I]
    jmp .sgr_ai
.sgr_ai_done:

    ; Generate F[i][j] from the 3x3 A/B neighbourhood.
    mov dword [rbp + L_I], 0
.sgr_fi:
    mov eax, dword [rbp + L_I]
    cmp eax, dword [rbp + L_H]
    jae .sgr_pass_next
    mov dword [rbp + L_J], 0
.sgr_fj:
    mov eax, dword [rbp + L_J]
    cmp eax, dword [rbp + L_W]
    jae .sgr_fi_next
    xor r12d, r12d
    xor r13d, r13d
    mov dword [rbp + L_DY], -1
.sgr_fdy:
    cmp dword [rbp + L_DY], 1
    jg .sgr_fdy_done
    mov dword [rbp + L_DX], -1
.sgr_fdx:
    cmp dword [rbp + L_DX], 1
    jg .sgr_fdx_done
    xor r8d, r8d
    cmp dword [rbp + L_PASS], 0
    jne .sgr_w_pass1
    mov eax, dword [rbp + L_I]
    add eax, dword [rbp + L_DY]
    and eax, 1
    jz .sgr_fdx_next            ; even row weight 0
    mov eax, 5
    cmp dword [rbp + L_DX], 0
    jne .sgr_w_ready
    mov eax, 6
    jmp .sgr_w_ready
.sgr_w_pass1:
    mov eax, 3
    cmp dword [rbp + L_DX], 0
    je .sgr_w4
    cmp dword [rbp + L_DY], 0
    je .sgr_w4
    jmp .sgr_w_ready
.sgr_w4:
    mov eax, 4
.sgr_w_ready:
    mov r8d, eax
    mov ecx, dword [rbp + L_I]
    add ecx, dword [rbp + L_DY]
    inc ecx
    imul ecx, ecx, 10
    mov edx, dword [rbp + L_J]
    add edx, dword [rbp + L_DX]
    inc edx
    add ecx, edx
    movsxd rax, dword [rbp + SGR_A + rcx*4]
    imul rax, r8
    add r12, rax
    movsxd rax, dword [rbp + SGR_B + rcx*4]
    imul rax, r8
    add r13, rax
.sgr_fdx_next:
    inc dword [rbp + L_DX]
    jmp .sgr_fdx
.sgr_fdx_done:
    inc dword [rbp + L_DY]
    jmp .sgr_fdy
.sgr_fdy_done:
    ; v = a*sample + b, F = Round2(v, SGR_BITS + shift - RST_BITS)
    mov ecx, dword [rbp + L_Y]
    add ecx, dword [rbp + L_I]
    imul ecx, dword [rbp + L_STRIDE]
    mov edx, dword [rbp + L_X]
    add edx, dword [rbp + L_J]
    add ecx, edx
    mov rax, qword [rbp + CTX + CTX_CDEF]
    movzx eax, word [rax + rcx*2]
    imul rax, r12
    add rax, r13
    mov ecx, 5
    cmp dword [rbp + L_PASS], 0
    jne .sgr_shift_ok
    mov edx, dword [rbp + L_I]
    and edx, 1
    jz .sgr_shift_ok
    mov ecx, 4
.sgr_shift_ok:
    add ecx, LR_SGR_SGR_BITS - LR_SGR_RST_BITS
    mov r8d, ecx
    dec ecx
    mov edx, 1
    shl edx, cl
    add rax, rdx
    mov ecx, r8d
    sar rax, cl
    cmp dword [rbp + L_PASS], 0
    jne .sgr_dest_f1
    lea rcx, [rbp + SGR_F0]
    jmp .sgr_dest_ok
.sgr_dest_f1:
    lea rcx, [rbp + SGR_F1]
.sgr_dest_ok:
    mov edx, dword [rbp + L_I]
    shl edx, 3
    add edx, dword [rbp + L_J]
    mov dword [rcx + rdx*4], eax
    inc dword [rbp + L_J]
    jmp .sgr_fj
.sgr_fi_next:
    inc dword [rbp + L_I]
    jmp .sgr_fi

.sgr_pass_next:
    inc dword [rbp + L_PASS]
    cmp dword [rbp + L_PASS], 2
    jl .sgr_pass

    ; Projection: v = w1*u + (r0 ? w0*flt0 : w0*u)
    ;                       + (r1 ? w2*flt1 : w2*u)
    mov dword [rbp + L_I], 0
.sgr_ri:
    mov eax, dword [rbp + L_I]
    cmp eax, dword [rbp + L_H]
    jae .done
    mov dword [rbp + L_J], 0
.sgr_rj:
    mov eax, dword [rbp + L_J]
    cmp eax, dword [rbp + L_W]
    jae .sgr_rnext
    mov ecx, dword [rbp + L_Y]
    add ecx, dword [rbp + L_I]
    imul ecx, dword [rbp + L_STRIDE]
    mov edx, dword [rbp + L_X]
    add edx, dword [rbp + L_J]
    add ecx, edx
    mov dword [rbp + L_DX], ecx     ; sample index
    mov rax, qword [rbp + CTX + CTX_CDEF]
    movzx eax, word [rax + rcx*2]
    shl eax, LR_SGR_RST_BITS
    mov r15, rax                    ; u
    ; v = w1 * u
    movsxd rcx, dword [rbp + L_W1]
    imul rcx, rax
    mov r12, rcx
    cmp dword [rbp + L_R0], 0
    je .sgr_r0_zero
    mov eax, dword [rbp + L_I]
    shl eax, 3
    add eax, dword [rbp + L_J]
    movsxd rcx, dword [rbp + SGR_F0 + rax*4]
    movsxd rdx, dword [rbp + L_W0]
    imul rcx, rdx
    add r12, rcx
    jmp .sgr_r0_done
.sgr_r0_zero:
    movsxd rcx, dword [rbp + L_W0]
    imul rcx, r15
    add r12, rcx
.sgr_r0_done:
    cmp dword [rbp + L_R1], 0
    je .sgr_r1_zero
    mov eax, dword [rbp + L_I]
    shl eax, 3
    add eax, dword [rbp + L_J]
    movsxd rcx, dword [rbp + SGR_F1 + rax*4]
    movsxd rdx, dword [rbp + L_W2]
    imul rcx, rdx
    add r12, rcx
    jmp .sgr_r1_done
.sgr_r1_zero:
    movsxd rcx, dword [rbp + L_W2]
    imul rcx, r15
    add r12, rcx
.sgr_r1_done:
    ; s = Round2(v, SGR_RST_BITS + SGR_PRJ_BITS), then Clip1.
    add r12, 1024
    sar r12, LR_SGR_RST_BITS + LR_SGR_PRJ_BITS
    test r12, r12
    jns .sgr_nonneg
    xor r12d, r12d
.sgr_nonneg:
    mov ecx, dword [rbp + L_BD]
    mov eax, 1
    shl eax, cl
    dec eax
    cmp r12d, eax
    jle .sgr_store
    movsxd r12, eax
.sgr_store:
    mov ecx, dword [rbp + L_DX]
    mov rdx, qword [rbp + SAVED_REC]
    mov rdx, qword [rdx + LR_LR]
    mov word [rdx + rcx*2], r12w
    inc dword [rbp + L_J]
    jmp .sgr_rj
.sgr_rnext:
    inc dword [rbp + L_I]
    jmp .sgr_ri

; ---------------------------------------------------------------------------
.done:
    xor eax, eax
    jmp .return
.bad:
    mov eax, 1
.return:
    add rsp, FRAME_SIZE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; lr_get_sample(ctx, x, y) -> eax sample
;   rdi = ctx, esi = x, edx = y (signed).  Clobbers rax, rcx, rdx, rsi, r8, r9.
lr_get_sample:
    mov eax, esi
    test eax, eax
    jns .x_nonneg
    xor eax, eax
.x_nonneg:
    cmp eax, dword [rdi + CTX_PENDX]
    jle .x_ok
    mov eax, dword [rdi + CTX_PENDX]
.x_ok:
    mov r8d, edx
    test r8d, r8d
    jns .y_nonneg
    xor r8d, r8d
.y_nonneg:
    cmp r8d, dword [rdi + CTX_PENDY]
    jle .y_ok
    mov r8d, dword [rdi + CTX_PENDY]
.y_ok:
    mov r9d, dword [rdi + CTX_SSTART]
    cmp r8d, r9d
    jl .above
    mov r9d, dword [rdi + CTX_SEND]
    cmp r8d, r9d
    jg .below
    mov rcx, qword [rdi + CTX_CDEF]
    jmp .fetch
.above:
    sub r9d, 2
    cmp r8d, r9d
    jge .above_ok
    mov r8d, r9d
.above_ok:
    mov rcx, qword [rdi + CTX_CURR]
    jmp .fetch
.below:
    add r9d, 2
    cmp r8d, r9d
    jle .below_ok
    mov r8d, r9d
.below_ok:
    mov rcx, qword [rdi + CTX_CURR_BELOW]
.fetch:
    imul r8d, dword [rdi + CTX_STRIDE]
    add r8d, eax
    movzx eax, word [rcx + r8*2]
    ret


; ---------------------------------------------------------------------------
; av1_lr_plane(rdi=&record) -> eax 0/1
av1_lr_plane:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 224
    test rdi, rdi
    jz .bad
    mov rbx, rdi
    mov qword [rsp + 104], rdi
    mov eax, dword [rbx + LRP_PLANE]
    cmp eax, 2
    ja .bad
    mov eax, dword [rbx + LRP_BITDEPTH]
    cmp eax, 8
    je .bd_ok
    cmp eax, 10
    jne .bad
.bd_ok:
    mov eax, dword [rbx + LRP_SUBX]
    cmp eax, 1
    ja .bad
    mov eax, dword [rbx + LRP_SUBY]
    cmp eax, 1
    ja .bad
    mov eax, dword [rbx + LRP_UNIT_SIZE]
    cmp eax, 64
    je .unit_ok
    cmp eax, 128
    je .unit_ok
    cmp eax, 256
    je .unit_ok
    jmp .bad
.unit_ok:
    bsr ecx, eax
    mov dword [rsp + 200], ecx      ; log2(unitSize)
    cmp qword [rbx + LRP_CURR], 0
    je .bad
    cmp qword [rbx + LRP_CDEF], 0
    je .bad
    cmp qword [rbx + LRP_LR], 0
    je .bad
    cmp dword [rbx + LRP_STRIDE], 0
    je .bad
    cmp qword [rbx + LRP_TYPE], 0
    je .bad
    cmp qword [rbx + LRP_WIENER], 0
    je .bad
    cmp qword [rbx + LRP_SGR_SET], 0
    je .bad
    cmp qword [rbx + LRP_SGR_XQD], 0
    je .bad
    cmp dword [rbx + LRP_UNIT_COLS], 0
    je .bad
    cmp dword [rbx + LRP_UNIT_ROWS], 0
    je .bad
    cmp dword [rbx + LRP_TYPE_STRIDE], 0
    je .bad

    ; PlaneEndX/Y.
    mov eax, dword [rbx + LRP_FRAME_W]
    mov ecx, dword [rbx + LRP_SUBX]
    mov edx, 1
    shl edx, cl
    dec edx
    add eax, edx
    shr eax, cl
    dec eax
    mov dword [rsp + 128], eax      ; endX
    mov eax, dword [rbx + LRP_FRAME_H]
    mov ecx, dword [rbx + LRP_SUBY]
    mov edx, 1
    shl edx, cl
    dec edx
    add eax, edx
    shr eax, cl
    dec eax
    mov dword [rsp + 132], eax      ; endY

    mov dword [rsp + 112], 0        ; y
.y_loop:
    mov eax, dword [rsp + 112]
    cmp eax, dword [rbx + LRP_FRAME_H]
    jae .ok
    mov dword [rsp + 116], 0        ; x
.x_loop:
    mov eax, dword [rsp + 116]
    cmp eax, dword [rbx + LRP_FRAME_W]
    jae .next_y

    mov eax, dword [rsp + 112]
    shr eax, 2
    mov dword [rsp + 120], eax      ; row
    mov eax, dword [rsp + 116]
    shr eax, 2
    mov dword [rsp + 124], eax      ; col
    ; xP/yP
    mov eax, dword [rsp + 124]
    shl eax, 2
    mov ecx, dword [rbx + LRP_SUBX]
    shr eax, cl
    mov dword [rsp + 148], eax      ; xP (temporarily)
    mov eax, dword [rsp + 120]
    shl eax, 2
    mov ecx, dword [rbx + LRP_SUBY]
    shr eax, cl
    mov dword [rsp + 152], eax      ; yP
    ; w/h
    mov eax, 4
    mov ecx, dword [rbx + LRP_SUBX]
    shr eax, cl
    mov edx, dword [rsp + 128]
    sub edx, dword [rsp + 148]
    inc edx
    cmp eax, edx
    jbe .w_ok
    mov eax, edx
.w_ok:
    mov dword [rsp + 156], eax
    mov eax, 4
    mov ecx, dword [rbx + LRP_SUBY]
    shr eax, cl
    mov edx, dword [rsp + 132]
    sub edx, dword [rsp + 152]
    inc edx
    cmp eax, edx
    jbe .h_ok
    mov eax, edx
.h_ok:
    mov dword [rsp + 160], eax
    test eax, eax
    jle .next_x
    cmp dword [rsp + 156], 0
    jle .next_x

    ; Stripe bounds.
    mov eax, dword [rsp + 120]
    shl eax, 2
    add eax, 8
    shr eax, 6
    shl eax, 6
    sub eax, 8
    mov ecx, dword [rbx + LRP_SUBY]
    sar eax, cl
    mov dword [rsp + 136], eax
    mov edx, 64
    shr edx, cl
    dec edx
    add eax, edx
    mov dword [rsp + 140], eax

    ; unitRow = min(unitRows-1, ((row*4+8) >> subY) >> log2(unitSize))
    mov eax, dword [rsp + 120]
    shl eax, 2
    add eax, 8
    mov ecx, dword [rbx + LRP_SUBY]
    shr eax, cl
    mov ecx, dword [rsp + 200]
    shr eax, cl
    mov edx, dword [rbx + LRP_UNIT_ROWS]
    dec edx
    cmp eax, edx
    jbe .ur_ok
    mov eax, edx
.ur_ok:
    mov dword [rsp + 144], eax
    ; unitCol = min(unitCols-1, ((col*4)>>subX) >> log2(unitSize))
    mov eax, dword [rsp + 124]
    shl eax, 2
    mov ecx, dword [rbx + LRP_SUBX]
    shr eax, cl
    mov ecx, dword [rsp + 200]
    shr eax, cl
    mov edx, dword [rbx + LRP_UNIT_COLS]
    dec edx
    cmp eax, edx
    jbe .uc_ok
    mov eax, edx
.uc_ok:
    mov dword [rsp + 148 + 16], eax ; unitCol at 164
    ; index = unitRow * unitCols + unitCol
    mov eax, dword [rsp + 144]
    imul eax, dword [rbx + LRP_UNIT_COLS]
    add eax, dword [rsp + 164]
    mov dword [rsp + 160 + 8], eax  ; idx at 168
    ; type
    mov eax, dword [rsp + 144]
    imul eax, dword [rbx + LRP_TYPE_STRIDE]
    add eax, dword [rsp + 164]
    mov r10, qword [rbx + LRP_TYPE]
    movzx ecx, byte [r10 + rax]
    mov dword [rsp + 172], ecx
    cmp ecx, 0
    je .type_ok
    cmp ecx, 2
    je .type_ok
    cmp ecx, 3
    jne .bad
.type_ok:

    ; Build the LR block record.
    mov eax, dword [rbx + LRP_PLANE]
    mov dword [rsp + LR_PLANE], eax
    mov eax, dword [rbx + LRP_BITDEPTH]
    mov dword [rsp + LR_BITDEPTH], eax
    mov eax, dword [rsp + 148]
    mov dword [rsp + LR_X], eax
    mov eax, dword [rsp + 152]
    mov dword [rsp + LR_Y], eax
    mov eax, dword [rsp + 156]
    mov dword [rsp + LR_W], eax
    mov eax, dword [rsp + 160]
    mov dword [rsp + LR_H], eax
    mov eax, dword [rsp + 172]
    mov dword [rsp + LR_TYPE], eax
    mov eax, dword [rbx + LRP_STRIDE]
    mov dword [rsp + LR_STRIDE], eax
    mov eax, dword [rsp + 128]
    mov dword [rsp + LR_PLANE_END_X], eax
    mov eax, dword [rsp + 132]
    mov dword [rsp + LR_PLANE_END_Y], eax
    mov eax, dword [rsp + 136]
    mov dword [rsp + LR_STRIPE_START], eax
    mov eax, dword [rsp + 140]
    mov dword [rsp + LR_STRIPE_END], eax
    mov ecx, dword [rsp + 168]
    mov r10, qword [rbx + LRP_SGR_SET]
    movzx eax, byte [r10 + rcx]
    mov dword [rsp + LR_SGR_SET], eax
    mov rax, qword [rbx + LRP_CURR]
    mov qword [rsp + LR_CURR], rax
    mov qword [rsp + LR_CURR_BELOW], rax
    mov rax, qword [rbx + LRP_CDEF]
    mov qword [rsp + LR_CDEF], rax
    mov rax, qword [rbx + LRP_LR]
    mov qword [rsp + LR_LR], rax
    imul rcx, 24
    mov rax, qword [rbx + LRP_WIENER]
    add rax, rcx
    mov qword [rsp + LR_WIENER], rax
    mov ecx, dword [rsp + 168]
    shl rcx, 3
    mov rax, qword [rbx + LRP_SGR_XQD]
    add rax, rcx
    mov qword [rsp + LR_SGR_XQD], rax
    lea rdi, [rsp + 0]
    call av1_lr_block
    test eax, eax
    jnz .bad

.next_x:
    add dword [rsp + 116], 4
    jmp .x_loop
.next_y:
    add dword [rsp + 112], 4
    jmp .y_loop
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, 224
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ===========================================================================
; av1_lr_block_avx2(rdi = &record) -> eax 0 / 1: the same block, record ABI
; and results as av1_lr_block.
;
; Method.  The 14 x 16 source window (rows y - 3 .. y + 10, columns x - 3 ..
; x + 12) is gathered once with the 7.17.6 get_source_sample rule: the row
; rule (crop to [0, PlaneEndY], stripe clamps, CDEF / CURR / CURR_BELOW
; base) per row, the column crop per column (one 32-byte load for interior
; blocks).  Wiener (7.17.4): both 7-tap passes as vpmaddwd over pairwise
; interleaved taps, two rows per ymm, i16 intermediate (its clip range
; [-(1 << (BitDepth + 3)), (1 << (BitDepth + 5)) - 1 - (1 << (BitDepth + 3))]
; is inside i16 for BitDepth <= 10).  Self-guided (7.17.3): box sums of
; samples and squares per window row by vpmaddwd of interleaved taps with
; themselves / with ones, vertical sums of 2r + 1 rows, then per lane (16 i32
; lanes per row): a = Round2(a, 2 (BitDepth - 8)), d = Round2(b, BitDepth -
; 8), p = Max(0, a n - d^2), z = Round2(p s, 20), a2 from the 256-entry
; x / (x + 1) table (vpgatherdd), B = Round2((256 - a2) b oneOverN, 12); the
; 3 x 3 weighted sums form F, then the projection.  The unsigned 32-bit
; products are exact: p <= 1023^2 * 20 / 16 + 2^16 and s <= 3236 (r = 1,
; eps >= 4) give p s + 2^19 < 2^32; (256 - a2) b oneOverN <= 255 * 25575 *
; 164 for r = 2 and 255 * 9207 * 455 for r = 1, both < 2^32 (dav1d
; src/looprestoration_tmpl.c relies on the same bounds).
; ===========================================================================

public av1_lr_block_avx2

section '.rodata' align 32
; Spec 7.17.3: a2 = z >= 255 ? 256 : z == 0 ? 1 : ((z << SGR_BITS) + z / 2)
; / (z + 1), tabulated for z = Min(z, 255).
lr_x_by_x1:
    dd 1
z = 1
repeat 254
    dd ((z shl LR_SGR_SGR_BITS) + z / 2) / (z + 1)
    z = z + 1
end repeat
    dd 256
lr_ones16: times 16 dw 1

section '.text' executable

LA_WIN    = 0           ; 14 rows x 32 bytes, element (k, c) = sample (x - 3 + c, y - 3 + k)
LA_WI     = 480         ; Wiener intermediate, 16 rows x 16 bytes (i16)
LA_HA     = 480         ; SGR row box sums of squares, 14 x 16 i32
LA_HB     = 1376        ; SGR row box sums, 14 x 16 i32
LA_A      = 2272        ; A[10][16] i32, row ii = i + 1, lane m = j + 1
LA_B      = 2912        ; B[10][16]
LA_F0     = 3552        ; F of pass 0, 8 x 8 i32
LA_F1     = 3808
LA_OUT    = 4064        ; 16-byte row staging for w < 8
LA_REC    = 4096
LA_X      = 4104
LA_Y      = 4108
LA_W      = 4112
LA_H      = 4116
LA_BD     = 4120
LA_STRIDE = 4124        ; bytes
LA_PASS   = 4128
LA_R      = 4132
LA_R0     = 4136
LA_R1     = 4140
LA_K      = 4144
LA_SIZE   = 4160

; Store the 8 u16 lanes of xmm (row i of the block) at rdi: w samples.
; Clobbers rax, rcx, rdx.
macro LR_STORE_ROW xreg {
    local .part, .loop, .done
    cmp dword [rsp + LA_W], 8
    jne .part
    vmovdqu [rdi], xreg
    jmp .done
.part:
    vmovdqu [rsp + LA_OUT], xreg
    xor ecx, ecx
.loop:
    movzx eax, word [rsp + LA_OUT + rcx * 2]
    mov [rdi + rcx * 2], ax
    inc ecx
    cmp ecx, [rsp + LA_W]
    jb .loop
.done:
}

av1_lr_block_avx2:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbp, rsp
    and rsp, -32
    sub rsp, LA_SIZE
    LR_VALIDATE .bad
    mov [rsp + LA_REC], rdi
    mov rbx, rdi
    mov eax, [rbx + LR_X]
    mov [rsp + LA_X], eax
    mov eax, [rbx + LR_Y]
    mov [rsp + LA_Y], eax
    mov eax, [rbx + LR_W]
    mov [rsp + LA_W], eax
    mov eax, [rbx + LR_H]
    mov [rsp + LA_H], eax
    mov eax, [rbx + LR_BITDEPTH]
    mov [rsp + LA_BD], eax
    mov eax, [rbx + LR_STRIDE]
    add eax, eax
    mov [rsp + LA_STRIDE], eax
    ; rdi = &LrFrame[y][x]
    mov edx, [rsp + LA_STRIDE]
    mov eax, [rsp + LA_Y]
    imul rax, rdx
    mov ecx, [rsp + LA_X]
    lea rax, [rax + rcx * 2]
    mov r12, rax                            ; block byte offset
    cmp dword [rbx + LR_TYPE], LR_RESTORE_NONE
    jne .window
    ; RESTORE_NONE: copy the block from UpscaledCdefFrame
    mov rsi, [rbx + LR_CDEF]
    add rsi, r12
    mov rdi, [rbx + LR_LR]
    add rdi, r12
    mov r13d, [rsp + LA_H]
.none_row:
    vmovdqu xmm0, [rsi]
    LR_STORE_ROW xmm0
    add rsi, rdx
    add rdi, rdx
    dec r13d
    jnz .none_row
    xor eax, eax
    jmp .out

.window:
    ; 14 window rows by the get_source_sample row rule
    xor r13d, r13d                          ; k
    mov r14d, [rsp + LA_X]
    sub r14d, 3                             ; first window column
    mov r15d, 1                             ; interior: every column inside
    test r14d, r14d
    js .win_edge
    lea eax, [r14 + 15]
    cmp eax, [rbx + LR_PLANE_END_X]
    jle .win_row
.win_edge:
    xor r15d, r15d
.win_row:
    mov eax, [rsp + LA_Y]
    lea eax, [rax + r13 - 3]
    xor ecx, ecx
    test eax, eax
    cmovs eax, ecx
    cmp eax, [rbx + LR_PLANE_END_Y]
    cmovg eax, [rbx + LR_PLANE_END_Y]
    mov ecx, [rbx + LR_STRIPE_START]
    cmp eax, ecx
    jl .win_above
    mov ecx, [rbx + LR_STRIPE_END]
    cmp eax, ecx
    jg .win_below
    mov rsi, [rbx + LR_CDEF]
    jmp .win_base
.win_above:
    sub ecx, 2
    cmp eax, ecx
    cmovl eax, ecx
    mov rsi, [rbx + LR_CURR]
    jmp .win_base
.win_below:
    add ecx, 2
    cmp eax, ecx
    cmovg eax, ecx
    mov rsi, [rbx + LR_CURR_BELOW]
.win_base:
    mov ecx, [rsp + LA_STRIDE]
    imul rax, rcx
    add rsi, rax                            ; row base (column 0)
    mov rdi, r13
    shl rdi, 5
    lea rdi, [rsp + LA_WIN + rdi]
    test r15d, r15d
    jz .win_cols
    vmovdqu ymm0, [rsi + r14 * 2]
    vmovdqu [rdi], ymm0
    jmp .win_next
.win_cols:
    xor ecx, ecx
.win_col:
    lea eax, [r14 + rcx]
    xor edx, edx
    test eax, eax
    cmovs eax, edx
    cmp eax, [rbx + LR_PLANE_END_X]
    cmovg eax, [rbx + LR_PLANE_END_X]
    movzx eax, word [rsi + rax * 2]
    mov [rdi + rcx * 2], ax
    inc ecx
    cmp ecx, 16
    jb .win_col
.win_next:
    inc r13d
    cmp r13d, 14
    jb .win_row
    ; Clip1 bound
    mov ecx, [rsp + LA_BD]
    mov eax, 1
    shl eax, cl
    dec eax
    vmovd   xmm7, eax
    vpbroadcastw ymm7, xmm7                 ; pixMax words
    vpxor   ymm8, ymm8, ymm8
    cmp dword [rbx + LR_TYPE], LR_RESTORE_WIENER
    jne .sgr

; ---------------------------------------------------------------- Wiener
    ; tap pairs: f = c0 c1 c2 (128 - 2 (c0 + c1 + c2)) c2 c1 c0 0 as words
    mov rsi, [rbx + LR_WIENER]
    xor r8d, r8d                            ; 0 vertical, 12 horizontal
.wi_taps:
    mov eax, [rsi + r8]
    mov ecx, [rsi + r8 + 4]
    mov edx, [rsi + r8 + 8]
    lea r9d, [rax + rcx]
    add r9d, edx
    add r9d, r9d
    neg r9d
    add r9d, 128                            ; centre tap
    movzx eax, ax
    shl ecx, 16
    or eax, ecx                             ; (c0, c1)
    movzx r10d, dx
    shl r9d, 16
    or r10d, r9d                            ; (c2, centre)
    mov ecx, [rsi + r8 + 4]
    movzx r11d, dx
    shl ecx, 16
    or r11d, ecx                            ; (c2, c1)
    mov ecx, [rsi + r8]
    movzx ecx, cx                           ; (c0, 0)
    test r8d, r8d
    jnz .wi_h
    vmovd   xmm9, eax
    vpbroadcastd ymm9, xmm9
    vmovd   xmm10, r10d
    vpbroadcastd ymm10, xmm10
    vmovd   xmm11, r11d
    vpbroadcastd ymm11, xmm11
    vmovd   xmm12, ecx
    vpbroadcastd ymm12, xmm12
    mov r8d, 12
    jmp .wi_taps
.wi_h:
    vmovd   xmm13, eax
    vpbroadcastd ymm13, xmm13
    vmovd   xmm14, r10d
    vpbroadcastd ymm14, xmm14
    vmovd   xmm15, r11d
    vpbroadcastd ymm15, xmm15
    vmovd   xmm6, ecx
    vpbroadcastd ymm6, xmm6
    ; clip bounds of the horizontal output: low = -(1 << (bd + 3)),
    ; high = (1 << (bd + 5)) - 1 - (1 << (bd + 3))
    mov ecx, [rsp + LA_BD]
    add ecx, 3
    mov eax, 1
    shl eax, cl
    mov edx, eax
    shl edx, 2
    dec edx
    sub edx, eax
    neg eax
    vmovd   xmm4, eax
    vpbroadcastd ymm4, xmm4                 ; low
    vmovd   xmm5, edx
    vpbroadcastd ymm5, xmm5                 ; high
    ; horizontal pass: window rows k, k + 1 -> intermediate rows
    lea rsi, [rsp + LA_WIN]
    lea rdi, [rsp + LA_WI]
    mov ecx, [rsp + LA_H]
    add ecx, 7
    shr ecx, 1                              ; row pairs covering h + 6 rows
.wi_hrow:
    vmovdqu xmm0, [rsi]
    vinserti128 ymm0, ymm0, [rsi + 32], 1
    vmovdqu xmm1, [rsi + 2]
    vinserti128 ymm1, ymm1, [rsi + 34], 1
    vpunpcklwd ymm2, ymm0, ymm1
    vpunpckhwd ymm3, ymm0, ymm1
    vpmaddwd ymm2, ymm2, ymm13
    vpmaddwd ymm3, ymm3, ymm13
    vmovdqu xmm0, [rsi + 4]
    vinserti128 ymm0, ymm0, [rsi + 36], 1
    vmovdqu xmm1, [rsi + 6]
    vinserti128 ymm1, ymm1, [rsi + 38], 1
    vpunpcklwd ymm0, ymm0, ymm1
    vpmaddwd ymm0, ymm0, ymm14
    vpaddd  ymm2, ymm2, ymm0
    vmovdqu xmm0, [rsi + 4]
    vinserti128 ymm0, ymm0, [rsi + 36], 1
    vpunpckhwd ymm0, ymm0, ymm1
    vpmaddwd ymm0, ymm0, ymm14
    vpaddd  ymm3, ymm3, ymm0
    vmovdqu xmm0, [rsi + 8]
    vinserti128 ymm0, ymm0, [rsi + 40], 1
    vmovdqu xmm1, [rsi + 10]
    vinserti128 ymm1, ymm1, [rsi + 42], 1
    vpunpcklwd ymm0, ymm0, ymm1
    vpmaddwd ymm0, ymm0, ymm15
    vpaddd  ymm2, ymm2, ymm0
    vmovdqu xmm0, [rsi + 8]
    vinserti128 ymm0, ymm0, [rsi + 40], 1
    vpunpckhwd ymm0, ymm0, ymm1
    vpmaddwd ymm0, ymm0, ymm15
    vpaddd  ymm3, ymm3, ymm0
    vmovdqu xmm0, [rsi + 12]
    vinserti128 ymm0, ymm0, [rsi + 44], 1
    vmovdqu xmm1, [rsi + 14]
    vinserti128 ymm1, ymm1, [rsi + 46], 1
    vpunpcklwd ymm0, ymm0, ymm1
    vpmaddwd ymm0, ymm0, ymm6
    vpaddd  ymm2, ymm2, ymm0
    vmovdqu xmm0, [rsi + 12]
    vinserti128 ymm0, ymm0, [rsi + 44], 1
    vpunpckhwd ymm0, ymm0, ymm1
    vpmaddwd ymm0, ymm0, ymm6
    vpaddd  ymm3, ymm3, ymm0
    ; Round2(s, 3), Clip3(low, high)
    vpcmpeqd ymm0, ymm0, ymm0
    vpsrld  ymm0, ymm0, 31
    vpslld  ymm0, ymm0, 2                   ; 4
    vpaddd  ymm2, ymm2, ymm0
    vpaddd  ymm3, ymm3, ymm0
    vpsrad  ymm2, ymm2, 3
    vpsrad  ymm3, ymm3, 3
    vpmaxsd ymm2, ymm2, ymm4
    vpmaxsd ymm3, ymm3, ymm4
    vpminsd ymm2, ymm2, ymm5
    vpminsd ymm3, ymm3, ymm5
    vpackssdw ymm2, ymm2, ymm3
    vmovdqu [rdi], xmm2
    vextracti128 [rdi + 16], ymm2, 1
    add rsi, 64
    add rdi, 32
    dec ecx
    jnz .wi_hrow
    ; vertical pass: output rows i, i + 1 from intermediate rows i + t
    mov eax, 1024
    vmovd   xmm4, eax
    vpbroadcastd ymm4, xmm4
    lea rsi, [rsp + LA_WI]
    mov rdi, [rbx + LR_LR]
    add rdi, r12
    mov r13d, [rsp + LA_H]
.wi_vrow:
    vmovdqu xmm0, [rsi]
    vinserti128 ymm0, ymm0, [rsi + 16], 1
    vmovdqu xmm1, [rsi + 16]
    vinserti128 ymm1, ymm1, [rsi + 32], 1
    vpunpcklwd ymm2, ymm0, ymm1
    vpunpckhwd ymm3, ymm0, ymm1
    vpmaddwd ymm2, ymm2, ymm9
    vpmaddwd ymm3, ymm3, ymm9
    vmovdqu xmm0, [rsi + 32]
    vinserti128 ymm0, ymm0, [rsi + 48], 1
    vmovdqu xmm1, [rsi + 48]
    vinserti128 ymm1, ymm1, [rsi + 64], 1
    vpunpcklwd ymm5, ymm0, ymm1
    vpunpckhwd ymm6, ymm0, ymm1
    vpmaddwd ymm5, ymm5, ymm10
    vpmaddwd ymm6, ymm6, ymm10
    vpaddd  ymm2, ymm2, ymm5
    vpaddd  ymm3, ymm3, ymm6
    vmovdqu xmm0, [rsi + 64]
    vinserti128 ymm0, ymm0, [rsi + 80], 1
    vmovdqu xmm1, [rsi + 80]
    vinserti128 ymm1, ymm1, [rsi + 96], 1
    vpunpcklwd ymm5, ymm0, ymm1
    vpunpckhwd ymm6, ymm0, ymm1
    vpmaddwd ymm5, ymm5, ymm11
    vpmaddwd ymm6, ymm6, ymm11
    vpaddd  ymm2, ymm2, ymm5
    vpaddd  ymm3, ymm3, ymm6
    vmovdqu xmm0, [rsi + 96]
    vinserti128 ymm0, ymm0, [rsi + 112], 1
    vmovdqu xmm1, [rsi + 112]
    vinserti128 ymm1, ymm1, [rsi + 128], 1
    vpunpcklwd ymm5, ymm0, ymm1
    vpunpckhwd ymm6, ymm0, ymm1
    vpmaddwd ymm5, ymm5, ymm12
    vpmaddwd ymm6, ymm6, ymm12
    vpaddd  ymm2, ymm2, ymm5
    vpaddd  ymm3, ymm3, ymm6
    vpaddd  ymm2, ymm2, ymm4
    vpaddd  ymm3, ymm3, ymm4
    vpsrad  ymm2, ymm2, 11
    vpsrad  ymm3, ymm3, 11
    vpackusdw ymm2, ymm2, ymm3
    vpminuw ymm2, ymm2, ymm7
    mov edx, [rsp + LA_STRIDE]
    LR_STORE_ROW xmm2
    dec r13d
    jz .done
    add rdi, rdx
    vextracti128 xmm2, ymm2, 1
    LR_STORE_ROW xmm2
    dec r13d
    jz .done
    add rdi, rdx
    add rsi, 32
    jmp .wi_vrow

; ----------------------------------------------------------- self-guided
.sgr:
    mov ecx, [rbx + LR_SGR_SET]
    shl ecx, 4
    mov eax, [LR_SGR_PARAMS + rcx]
    mov [rsp + LA_R0], eax
    mov eax, [LR_SGR_PARAMS + rcx + 8]
    mov [rsp + LA_R1], eax
    vmovdqu ymm6, [lr_ones16]
    mov dword [rsp + LA_PASS], 0
.pass:
    mov ecx, [rbx + LR_SGR_SET]
    shl ecx, 4
    mov eax, [rsp + LA_PASS]
    lea ecx, [rcx + rax * 8]
    mov eax, [LR_SGR_PARAMS + rcx]          ; r
    mov [rsp + LA_R], eax
    test eax, eax
    jz .pass_next
    ; n = (2r + 1)^2, s = ((1 << 20) + n^2 eps / 2) / (n^2 eps),
    ; oneOverN = ((1 << 12) + n / 2) / n
    lea r8d, [rax * 2 + 1]
    imul r8d, r8d                           ; n
    mov eax, r8d
    imul eax, r8d
    imul eax, [LR_SGR_PARAMS + rcx + 4]     ; n2e
    mov r9d, eax
    shr eax, 1
    add eax, 1 shl LR_SGR_MTABLE_BITS
    xor edx, edx
    div r9d                                 ; s
    vmovd   xmm9, eax
    vpbroadcastd ymm9, xmm9
    vmovd   xmm10, r8d
    vpbroadcastd ymm10, xmm10               ; n
    mov eax, r8d
    shr eax, 1
    add eax, 1 shl LR_SGR_RECIP_BITS
    xor edx, edx
    div r8d
    vmovd   xmm11, eax
    vpbroadcastd ymm11, xmm11               ; oneOverN
    ; row box sums for window rows 0 .. h + 5
    lea rsi, [rsp + LA_WIN]
    xor r13d, r13d
.box_row:
    cmp dword [rsp + LA_R], 1
    je .box_r1
    vmovdqu ymm0, [rsi]
    vmovdqu ymm1, [rsi + 2]
    vpunpcklwd ymm2, ymm0, ymm1
    vpunpckhwd ymm3, ymm0, ymm1
    vmovdqu ymm0, [rsi + 4]
    vmovdqu ymm1, [rsi + 6]
    vpunpcklwd ymm4, ymm0, ymm1
    vpunpckhwd ymm5, ymm0, ymm1
    vmovdqu ymm0, [rsi + 8]
    jmp .box_sum
.box_r1:
    vmovdqu ymm0, [rsi + 2]
    vmovdqu ymm1, [rsi + 4]
    vpunpcklwd ymm2, ymm0, ymm1
    vpunpckhwd ymm3, ymm0, ymm1
    vmovdqu ymm0, [rsi + 6]
    vpxor   ymm4, ymm4, ymm4
    vpxor   ymm5, ymm5, ymm5
.box_sum:
    vpunpcklwd ymm12, ymm0, ymm8
    vpunpckhwd ymm13, ymm0, ymm8
    ; squares
    vpmaddwd ymm0, ymm2, ymm2
    vpmaddwd ymm1, ymm4, ymm4
    vpaddd  ymm0, ymm0, ymm1
    vpmaddwd ymm1, ymm12, ymm12
    vpaddd  ymm0, ymm0, ymm1                ; lanes 0-3 | 8-11
    vpmaddwd ymm14, ymm3, ymm3
    vpmaddwd ymm1, ymm5, ymm5
    vpaddd  ymm14, ymm14, ymm1
    vpmaddwd ymm1, ymm13, ymm13
    vpaddd  ymm14, ymm14, ymm1              ; lanes 4-7 | 12-15
    mov rax, r13
    shl rax, 6
    vperm2i128 ymm1, ymm0, ymm14, 0x20
    vmovdqu [rsp + LA_HA + rax], ymm1
    vperm2i128 ymm1, ymm0, ymm14, 0x31
    vmovdqu [rsp + LA_HA + rax + 32], ymm1
    ; sums
    vpmaddwd ymm0, ymm2, ymm6
    vpmaddwd ymm1, ymm4, ymm6
    vpaddd  ymm0, ymm0, ymm1
    vpmaddwd ymm1, ymm12, ymm6
    vpaddd  ymm0, ymm0, ymm1
    vpmaddwd ymm14, ymm3, ymm6
    vpmaddwd ymm1, ymm5, ymm6
    vpaddd  ymm14, ymm14, ymm1
    vpmaddwd ymm1, ymm13, ymm6
    vpaddd  ymm14, ymm14, ymm1
    vperm2i128 ymm1, ymm0, ymm14, 0x20
    vmovdqu [rsp + LA_HB + rax], ymm1
    vperm2i128 ymm1, ymm0, ymm14, 0x31
    vmovdqu [rsp + LA_HB + rax + 32], ymm1
    add rsi, 32
    inc r13d
    mov eax, [rsp + LA_H]
    add eax, 6
    cmp r13d, eax
    jb .box_row
    ; A / B for rows ii = 0 .. h + 1 (i = ii - 1), 16 lanes (m = j + 1)
    mov ecx, [rsp + LA_BD]
    sub ecx, 8
    vmovd   xmm12, ecx                      ; BitDepth - 8
    lea eax, [rcx + rcx]
    vmovd   xmm13, eax                      ; 2 (BitDepth - 8)
    xor r13d, r13d                          ; ii
.ab_row:
    ; window rows ii + 2 - r .. ii + 2 + r
    mov eax, r13d
    add eax, 2
    sub eax, [rsp + LA_R]
    shl eax, 6
    lea rsi, [rsp + rax]
    mov r9d, [rsp + LA_R]
    lea r9d, [r9 * 2 + 1]                   ; rows to sum
    xor r14d, r14d                          ; lane half
.ab_half:
    lea rdx, [rsi + r14]
    vmovdqu ymm0, [rdx + LA_HA]
    vmovdqu ymm1, [rdx + LA_HB]
    mov ecx, r9d
    dec ecx
.ab_vsum:
    add rdx, 64
    vpaddd  ymm0, ymm0, [rdx + LA_HA]
    vpaddd  ymm1, ymm1, [rdx + LA_HB]
    dec ecx
    jnz .ab_vsum
    ; a = Round2(a, 2 (bd - 8)), d = Round2(b, bd - 8)
    vpcmpeqd ymm15, ymm15, ymm15
    vpsrld  ymm15, ymm15, 31                ; 1
    vpslld  ymm2, ymm15, xmm13
    vpsrld  ymm2, ymm2, 1
    vpaddd  ymm2, ymm2, ymm0
    vpsrld  ymm2, ymm2, xmm13               ; a
    vpslld  ymm3, ymm15, xmm12
    vpsrld  ymm3, ymm3, 1
    vpaddd  ymm3, ymm3, ymm1
    vpsrld  ymm3, ymm3, xmm12               ; d
    ; p = Max(0, a n - d d)
    vpmulld ymm2, ymm2, ymm10
    vpmulld ymm3, ymm3, ymm3
    vpsubd  ymm2, ymm2, ymm3
    vpmaxsd ymm2, ymm2, ymm8
    ; z = Min(255, Round2(p s, 20))
    vpmulld ymm2, ymm2, ymm9
    vpslld  ymm3, ymm15, 19
    vpaddd  ymm2, ymm2, ymm3
    vpsrld  ymm2, ymm2, 20
    vpslld  ymm3, ymm15, 8
    vpsubd  ymm3, ymm3, ymm15               ; 255
    vpminud ymm2, ymm2, ymm3
    vpcmpeqd ymm4, ymm4, ymm4
    vpgatherdd ymm5, [lr_x_by_x1 + ymm2 * 4], ymm4   ; a2
    ; B = Round2((256 - a2) * oneOverN * b, 12)
    vpslld  ymm3, ymm15, 8                  ; 256
    vpsubd  ymm3, ymm3, ymm5
    vpmulld ymm3, ymm3, ymm11
    vpmulld ymm3, ymm3, ymm1
    vpslld  ymm4, ymm15, 11
    vpaddd  ymm3, ymm3, ymm4
    vpsrld  ymm3, ymm3, 12
    mov eax, r13d
    shl eax, 6
    add eax, r14d
    vmovdqu [rsp + LA_A + rax], ymm5
    vmovdqu [rsp + LA_B + rax], ymm3
    add r14d, 32
    cmp r14d, 64
    jb .ab_half
    inc r13d
    mov eax, [rsp + LA_H]
    add eax, 2
    cmp r13d, eax
    jb .ab_row
    ; F[i][j], i = 0 .. h - 1
    lea r15, [rsp + LA_F0]
    cmp dword [rsp + LA_PASS], 0
    je .f_dst
    lea r15, [rsp + LA_F1]
.f_dst:
    xor r13d, r13d                          ; i
.f_row:
    mov eax, r13d
    shl eax, 6
    lea rsi, [rsp + LA_A + rax + 64]        ; A row ii = i + 1, lane m = j
    lea rdi, [rsp + LA_B + rax + 64]
    cmp dword [rsp + LA_PASS], 0
    jne .f_pass1
    test r13d, 1
    jnz .f_odd
    ; pass 0, even i: rows ii - 1 and ii + 1, weights 6 (centre), 5
    vmovdqu ymm0, [rsi - 64 + 4]
    vpaddd  ymm0, ymm0, [rsi + 64 + 4]
    vmovdqu ymm1, [rsi - 64]
    vpaddd  ymm1, ymm1, [rsi - 64 + 8]
    vpaddd  ymm1, ymm1, [rsi + 64]
    vpaddd  ymm1, ymm1, [rsi + 64 + 8]
    vmovdqu ymm2, [rdi - 64 + 4]
    vpaddd  ymm2, ymm2, [rdi + 64 + 4]
    vmovdqu ymm3, [rdi - 64]
    vpaddd  ymm3, ymm3, [rdi - 64 + 8]
    vpaddd  ymm3, ymm3, [rdi + 64]
    vpaddd  ymm3, ymm3, [rdi + 64 + 8]
    mov ecx, 9
    jmp .f_w65
.f_odd:
    vmovdqu ymm0, [rsi + 4]
    vmovdqu ymm1, [rsi]
    vpaddd  ymm1, ymm1, [rsi + 8]
    vmovdqu ymm2, [rdi + 4]
    vmovdqu ymm3, [rdi]
    vpaddd  ymm3, ymm3, [rdi + 8]
    mov ecx, 8
.f_w65:
    ; a = 6 ymm0 + 5 ymm1, b = 6 ymm2 + 5 ymm3
    vpslld  ymm4, ymm0, 1
    vpaddd  ymm0, ymm0, ymm4
    vpslld  ymm0, ymm0, 1
    vpslld  ymm4, ymm1, 2
    vpaddd  ymm1, ymm1, ymm4
    vpaddd  ymm0, ymm0, ymm1
    vpslld  ymm4, ymm2, 1
    vpaddd  ymm2, ymm2, ymm4
    vpslld  ymm2, ymm2, 1
    vpslld  ymm4, ymm3, 2
    vpaddd  ymm3, ymm3, ymm4
    vpaddd  ymm2, ymm2, ymm3
    jmp .f_apply
.f_pass1:
    ; weights 4 on the cross, 3 on the corners
    vmovdqu ymm0, [rsi + 4]
    vpaddd  ymm0, ymm0, [rsi - 64 + 4]
    vpaddd  ymm0, ymm0, [rsi + 64 + 4]
    vpaddd  ymm0, ymm0, [rsi]
    vpaddd  ymm0, ymm0, [rsi + 8]
    vmovdqu ymm1, [rsi - 64]
    vpaddd  ymm1, ymm1, [rsi - 64 + 8]
    vpaddd  ymm1, ymm1, [rsi + 64]
    vpaddd  ymm1, ymm1, [rsi + 64 + 8]
    vmovdqu ymm2, [rdi + 4]
    vpaddd  ymm2, ymm2, [rdi - 64 + 4]
    vpaddd  ymm2, ymm2, [rdi + 64 + 4]
    vpaddd  ymm2, ymm2, [rdi]
    vpaddd  ymm2, ymm2, [rdi + 8]
    vmovdqu ymm3, [rdi - 64]
    vpaddd  ymm3, ymm3, [rdi - 64 + 8]
    vpaddd  ymm3, ymm3, [rdi + 64]
    vpaddd  ymm3, ymm3, [rdi + 64 + 8]
    vpslld  ymm0, ymm0, 2
    vpslld  ymm4, ymm1, 1
    vpaddd  ymm1, ymm1, ymm4
    vpaddd  ymm0, ymm0, ymm1
    vpslld  ymm2, ymm2, 2
    vpslld  ymm4, ymm3, 1
    vpaddd  ymm3, ymm3, ymm4
    vpaddd  ymm2, ymm2, ymm3
    mov ecx, 9
.f_apply:
    ; F = Round2(a * sample + b, shift)
    mov eax, r13d
    shl eax, 5
    vpmovzxwd ymm1, [rsp + LA_WIN + rax + 3 * 32 + 3 * 2]
    vpmulld ymm0, ymm0, ymm1
    vpaddd  ymm0, ymm0, ymm2
    vmovd   xmm3, ecx
    dec ecx
    mov edx, 1
    shl edx, cl
    vmovd   xmm4, edx
    vpbroadcastd ymm4, xmm4
    vpaddd  ymm0, ymm0, ymm4
    vpsrad  ymm0, ymm0, xmm3
    vmovdqu [r15 + rax], ymm0
    inc r13d
    cmp r13d, [rsp + LA_H]
    jb .f_row
.pass_next:
    inc dword [rsp + LA_PASS]
    cmp dword [rsp + LA_PASS], 2
    jb .pass
    ; projection: v = w1 u + w0 (r0 ? F0 : u) + w2 (r1 ? F1 : u), u = s << 4
    mov rsi, [rbx + LR_SGR_XQD]
    mov eax, [rsi]                          ; w0
    mov ecx, [rsi + 4]                      ; w1
    mov edx, 128
    sub edx, eax
    sub edx, ecx                            ; w2
    vmovd   xmm9, eax
    vpbroadcastd ymm9, xmm9
    vmovd   xmm10, ecx
    vpbroadcastd ymm10, xmm10
    vmovd   xmm11, edx
    vpbroadcastd ymm11, xmm11
    mov eax, 1024
    vmovd   xmm12, eax
    vpbroadcastd ymm12, xmm12
    mov rdi, [rbx + LR_LR]
    add rdi, r12
    xor r13d, r13d
.proj_row:
    mov eax, r13d
    shl eax, 5
    vpmovzxwd ymm0, [rsp + LA_WIN + rax + 3 * 32 + 3 * 2]
    vpslld  ymm0, ymm0, LR_SGR_RST_BITS     ; u
    vmovdqa ymm1, ymm0
    cmp dword [rsp + LA_R0], 0
    je .proj_f0
    vmovdqu ymm1, [rsp + LA_F0 + rax]
.proj_f0:
    vmovdqa ymm2, ymm0
    cmp dword [rsp + LA_R1], 0
    je .proj_f1
    vmovdqu ymm2, [rsp + LA_F1 + rax]
.proj_f1:
    vpmulld ymm0, ymm0, ymm10
    vpmulld ymm1, ymm1, ymm9
    vpmulld ymm2, ymm2, ymm11
    vpaddd  ymm0, ymm0, ymm1
    vpaddd  ymm0, ymm0, ymm2
    vpaddd  ymm0, ymm0, ymm12
    vpsrad  ymm0, ymm0, LR_SGR_RST_BITS + LR_SGR_PRJ_BITS
    vextracti128 xmm1, ymm0, 1
    vpackusdw xmm0, xmm0, xmm1
    vpminuw xmm0, xmm0, xmm7
    LR_STORE_ROW xmm0
    mov edx, [rsp + LA_STRIDE]
    add rdi, rdx
    inc r13d
    cmp r13d, [rsp + LA_H]
    jb .proj_row
.done:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    vzeroupper
    mov rsp, rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
