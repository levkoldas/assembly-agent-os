; av1_intra.asm - AV1 intra prediction kernels (spec 7.11.2, 7.11.5).
;
; Pure caller-owned integer kernels: edge derivation, intra edge filtering
; (7.11.2.7, 7.11.2.9-7.11.2.12), directional prediction (7.11.2.4), DC
; (7.11.2.5), smooth (7.11.2.6), basic/PAETH (7.11.2.2), recursive /
; FILTER_INTRA prediction (7.11.2.3) and the chroma-from-luma luma average
; and prediction steps (7.11.5).  No allocation, no writable module state,
; no libc.  See av1_intra.inc for the record layouts.
;
; Each kernel has a scalar entry (the spec transcription) and an AVX2 entry
; with identical results; the caller picks one (KT.intra_pred /
; KT.intra_cfl / KT.intra_cfl_ac).  The AVX2 entries take the approach of
; dav1d's 16-bit-sample x86 intra predictors (src/x86/ipred16_avx2.asm;
; every plane here holds u16 samples): each mode evaluates the spec's
; integer expression for a whole row segment of lanes - PAETH by |.|
; comparisons and blends, SMOOTH by pmaddwd over (sample, edge corner) x
; (weight, 256 - weight) pairs, Z1 by two shifted edge loads per row with
; the row's fraction, FILTER_INTRA by one pmaddwd network per 4x2 block, CFL
; by eight lanes of Round2Signed(alpha * ac, 6) + DC and pmaddwd pair sums
; for the subsampled luma.  Where the edge index varies per lane (Z2, Z3)
; the (edge[base], edge[base + 1]) pairs come from dword gathers
; (vpgatherdd) instead of dav1d's pshufb edge shuffles, and Z2 rows whose
; lanes all read AboveRow load them contiguously.  The spec bounds keep
; every intermediate exact in its lane width: samples are at most 10 bits,
; so a 16-bit 32 * a + (b - a) * shift stays below 2^15 and every weighted
; sum fits 32 bits.

format ELF64
use64

section '.rodata'
include 'lib/media/av1_intra.inc'

; The smooth weight tables are contiguous: the table for size n starts at
; Sm_Weights_Tx_4x4 + n - 4.
assert Sm_Weights_Tx_8x8 = Sm_Weights_Tx_4x4 + 4
assert Sm_Weights_Tx_16x16 = Sm_Weights_Tx_4x4 + 12
assert Sm_Weights_Tx_32x32 = Sm_Weights_Tx_4x4 + 28
assert Sm_Weights_Tx_64x64 = Sm_Weights_Tx_4x4 + 60

; Lane indices 0..7 (dword).
ip_lanes:
    dd 0, 1, 2, 3, 4, 5, 6, 7

; Intra_Filter_Taps rearranged for av1_intra_pred_avx2: per mode four
; vectors of eight (i16, i16) pairs, one pair per output k of the 4x2 block:
; (tap1, tap2), (tap3, tap4), (tap0, tap5), (tap6, 0), each multiplied with
; the broadcast sample pair (p1, p2), (p3, p4), (p0, p5), (p6, 0).
ip_filter_pairs:
repeat AV1_INTRA_FILTER_MODES * 32
    ip_m = (% - 1) / 32
    ip_q = ((% - 1) / 8) mod 4
    ip_k = (% - 1) mod 8
    ip_row = Intra_Filter_Taps + ip_m * 56 + ip_k * 7
    if ip_q = 0
        load ip_t0 byte from ip_row + 1
        load ip_t1 byte from ip_row + 2
    else if ip_q = 1
        load ip_t0 byte from ip_row + 3
        load ip_t1 byte from ip_row + 4
    else if ip_q = 2
        load ip_t0 byte from ip_row + 0
        load ip_t1 byte from ip_row + 5
    else
        load ip_t0 byte from ip_row + 6
        ip_t1 = 0
    end if
    if ip_t0 > 127
        ip_t0 = ip_t0 - 256
    end if
    if ip_t1 > 127
        ip_t1 = ip_t1 - 256
    end if
    dw ip_t0, ip_t1
end repeat

extrn av_mode_to_angle
public av1_intra_pred
public av1_intra_pred_avx2
public av1_intra_edge_filter
public av1_intra_edge_filter_avx2
public av1_intra_cfl
public av1_intra_cfl_avx2
public av1_intra_cfl_ac
public av1_intra_cfl_ac_avx2

section '.text' executable

; Store a 16-bit prediction to plane[i][j] using r8d = row, r9d = column,
; r13 = block base, r14 = stride in bytes.  Clobbers rax and rdx.
macro IP_OUT reg {
    mov eax, r8d
    imul eax, r14d
    add rax, r13
    mov edx, r9d
    mov word [rax + rdx*2], reg
}

; |reg| using tmp as scratch.
macro IP_ABS reg, tmp {
    mov tmp, reg
    sar tmp, 31
    xor reg, tmp
    sub reg, tmp
}

; ---------------------------------------------------------------------------
; Intra edge filter strength selection (7.11.2.9).
;   edi = w, esi = h, edx = filterType, ecx = delta -> eax strength 0..3.
intra_strength:
    mov r8d, edi
    add r8d, esi                    ; blkWh
    mov r9d, ecx
    mov eax, r9d
    sar eax, 31
    xor r9d, eax
    sub r9d, eax                    ; d = Abs(delta)
    xor r10d, r10d
    test edx, edx
    jnz .ft1

    cmp r8d, 8
    ja .s0_12
    cmp r9d, 56
    jb .done
    mov r10d, 1
    jmp .done
.s0_12:
    cmp r8d, 12
    ja .s0_16
    cmp r9d, 40
    jb .done
    mov r10d, 1
    jmp .done
.s0_16:
    cmp r8d, 16
    ja .s0_24
    cmp r9d, 40
    jb .done
    mov r10d, 1
    jmp .done
.s0_24:
    cmp r8d, 24
    ja .s0_32
    cmp r9d, 8
    jb .done
    mov r10d, 1
    cmp r9d, 16
    jb .done
    mov r10d, 2
    cmp r9d, 32
    jb .done
    mov r10d, 3
    jmp .done
.s0_32:
    cmp r8d, 32
    ja .s0_else
    mov r10d, 1
    cmp r9d, 4
    jb .done
    mov r10d, 2
    cmp r9d, 32
    jb .done
    mov r10d, 3
    jmp .done
.s0_else:
    mov r10d, 3
    jmp .done

.ft1:
    cmp r8d, 8
    ja .s1_16
    cmp r9d, 40
    jb .done
    mov r10d, 1
    cmp r9d, 64
    jb .done
    mov r10d, 2
    jmp .done
.s1_16:
    cmp r8d, 16
    ja .s1_24
    cmp r9d, 20
    jb .done
    mov r10d, 1
    cmp r9d, 48
    jb .done
    mov r10d, 2
    jmp .done
.s1_24:
    cmp r8d, 24
    ja .s1_else
    cmp r9d, 4
    jb .done
    mov r10d, 3
    jmp .done
.s1_else:
    mov r10d, 3
.done:
    mov eax, r10d
    ret

; ---------------------------------------------------------------------------
; Intra edge upsample selection (7.11.2.10).
;   edi = w, esi = h, edx = filterType, ecx = delta -> eax 0/1.
intra_upsample_select:
    mov r8d, edi
    add r8d, esi
    mov r9d, ecx
    mov eax, r9d
    sar eax, 31
    xor r9d, eax
    sub r9d, eax
    xor eax, eax
    test r9d, r9d
    jz .no
    cmp r9d, 40
    jge .no
    test edx, edx
    jnz .ft1
    cmp r8d, 16
    ja .no
    mov eax, 1
    ret
.ft1:
    cmp r8d, 8
    ja .no
    mov eax, 1
.no:
    ret

; ---------------------------------------------------------------------------
; Intra edge filter process (7.11.2.12).
;   rdi = buffer index 0, esi = sz, edx = strength, ecx = left flag.
; Modifies buf[-1 .. sz-2] using a snapshot of buf[-1 .. sz-2].
intra_edge_process:
    test edx, edx
    jz .ret
    sub rsp, 264
    xor r8d, r8d
.copy:
    movzx eax, word [rdi + r8*2 - 2]
    mov word [rsp + r8*2], ax
    inc r8d
    cmp r8d, esi
    jb .copy
    mov eax, edx
    dec eax
    imul eax, 5
    lea r11, [Intra_Edge_Kernel]
    add r11, rax                    ; kernel row for strength
    mov r8d, 1
.loop_i:
    xor r10d, r10d
    xor r9d, r9d
.loop_j:
    mov ecx, r8d
    sub ecx, 2
    add ecx, r9d
    test ecx, ecx
    jns .k_hi
    xor ecx, ecx
.k_hi:
    mov eax, esi
    dec eax
    cmp ecx, eax
    jle .k_ok
    mov ecx, eax
.k_ok:
    movsx eax, byte [r11 + r9]
    movzx edx, word [rsp + rcx*2]
    imul eax, edx
    add r10d, eax
    inc r9d
    cmp r9d, 5
    jb .loop_j
    lea eax, [r10d + 8]
    sar eax, 4
    mov word [rdi + r8*2 - 2], ax
    inc r8d
    cmp r8d, esi
    jb .loop_i
    add rsp, 264
.ret:
    ret

; ---------------------------------------------------------------------------
; Intra edge upsample process (7.11.2.11).
;   rdi = buffer index 0, esi = numPx, edx = clip max.
; Modifies buf[-2 .. 2*numPx-2].
intra_upsample_process:
    sub rsp, 272
    mov dword [rsp + 264], edx
    movzx eax, word [rdi - 2]
    mov word [rsp], ax
    mov word [rsp + 2], ax
    xor r8d, r8d
.copy:
    movzx eax, word [rdi + r8*2]
    mov word [rsp + r8*2 + 4], ax
    inc r8d
    cmp r8d, esi
    jb .copy
    movzx eax, word [rdi + rsi*2 - 2]
    mov word [rsp + rsi*2 + 4], ax
    movzx eax, word [rsp]
    mov word [rdi - 4], ax
    xor r8d, r8d
.loop:
    movzx eax, word [rsp + r8*2]
    movzx ecx, word [rsp + r8*2 + 2]
    movzx edx, word [rsp + r8*2 + 4]
    movzx r9d, word [rsp + r8*2 + 6]
    imul ecx, 9
    imul edx, 9
    add ecx, edx
    sub ecx, eax
    sub ecx, r9d
    add ecx, 8
    sar ecx, 4
    test ecx, ecx
    jns .clip_lo
    xor ecx, ecx
.clip_lo:
    cmp ecx, dword [rsp + 264]
    jle .clip_hi
    mov ecx, dword [rsp + 264]
.clip_hi:
    mov word [rdi + r8*4 - 2], cx
    movzx eax, word [rsp + r8*2 + 4]
    mov word [rdi + r8*4], ax
    inc r8d
    cmp r8d, esi
    jb .loop
    add rsp, 272
    ret

; ---------------------------------------------------------------------------
; av1_intra_edge_filter(rdi=&record) -> eax 0/1
;
; Applies 7.11.2.7 and 7.11.2.9-7.11.2.12 to caller-owned AboveRow/LeftCol.
; av1_intra_edge_filter_avx2 is the same driver over the AVX2 edge filter
; and upsample processes (one source, two concrete entries; the caller's
; AV1P_EDGE_FN selects one).
macro INTRA_EDGE name, procfn, upfn {
name:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40

    test rdi, rdi
    jz .bad
    mov r12, rdi

    mov r13, qword [r12 + AV1E_ABOVE]
    test r13, r13
    jz .bad
    mov r14, qword [r12 + AV1E_LEFT]
    test r14, r14
    jz .bad

    mov ebp, dword [r12 + AV1E_W]
    cmp ebp, 4
    jb .bad
    cmp ebp, 64
    ja .bad
    lea eax, [ebp - 1]
    test ebp, eax
    jnz .bad
    mov ebx, dword [r12 + AV1E_H]
    cmp ebx, 4
    jb .bad
    cmp ebx, 64
    ja .bad
    lea eax, [ebx - 1]
    test ebx, eax
    jnz .bad

    mov eax, dword [r12 + AV1E_BITDEPTH]
    cmp eax, 8
    je .bd_ok
    cmp eax, 10
    jne .bad
.bd_ok:
    mov eax, dword [r12 + AV1E_MODE]
    cmp eax, 1
    jb .bad
    cmp eax, 8
    ja .bad
    mov eax, dword [r12 + AV1E_ANGLE_DELTA]
    cmp eax, -3
    jl .bad
    cmp eax, 3
    jg .bad
    cmp dword [r12 + AV1E_PLANE], 2
    ja .bad
    cmp dword [r12 + AV1E_HAVE_ABOVE], 1
    ja .bad
    cmp dword [r12 + AV1E_HAVE_LEFT], 1
    ja .bad
    cmp dword [r12 + AV1E_FILTER_TYPE], 1
    ja .bad
    cmp dword [r12 + AV1E_ENABLE], 1
    ja .bad
    cmp dword [r12 + AV1E_X], 0
    jl .bad
    cmp dword [r12 + AV1E_Y], 0
    jl .bad
    mov eax, dword [r12 + AV1E_X]
    cmp eax, dword [r12 + AV1E_MAX_X]
    ja .bad
    mov eax, dword [r12 + AV1E_Y]
    cmp eax, dword [r12 + AV1E_MAX_Y]
    ja .bad

    cmp dword [r12 + AV1E_ENABLE], 0
    je .ok

    ; pAngle = Mode_To_Angle[mode] + angleDelta * ANGLE_STEP.
    mov ecx, dword [r12 + AV1E_MODE]
    lea r8, [av_mode_to_angle]
    movzx r15d, byte [r8 + rcx]
    mov eax, dword [r12 + AV1E_ANGLE_DELTA]
    imul eax, 3
    add r15d, eax
    cmp r15d, 1
    jl .bad
    cmp r15d, 269
    jg .bad

    mov eax, dword [r12 + AV1E_FILTER_TYPE]
    mov dword [rsp + 0], eax
    mov ecx, dword [r12 + AV1E_BITDEPTH]
    mov eax, 1
    shl eax, cl
    dec eax
    mov dword [rsp + 4], eax        ; clip max

    cmp r15d, 90
    je .no_filter
    cmp r15d, 180
    je .no_filter

    ; Filter corner (7.11.2.7): 90 < pAngle < 180 and w + h >= 24.
    mov eax, ebp
    add eax, ebx
    cmp eax, 24
    jb .no_corner
    cmp r15d, 90
    jle .no_corner
    cmp r15d, 180
    jge .no_corner
    movzx eax, word [r14]
    imul eax, 5
    movzx ecx, word [r13 - 2]
    imul ecx, 6
    add eax, ecx
    movzx ecx, word [r13]
    imul ecx, 5
    add eax, ecx
    add eax, 8
    sar eax, 4
    mov word [r13 - 2], ax
    mov word [r14 - 2], ax
.no_corner:

    ; AboveRow filtering (7.11.2.9 + 7.11.2.12).
    cmp dword [r12 + AV1E_HAVE_ABOVE], 0
    je .above_done
    mov edi, ebp
    mov esi, ebx
    mov edx, dword [rsp + 0]
    mov ecx, r15d
    sub ecx, 90
    call intra_strength
    mov edx, eax
    mov eax, dword [r12 + AV1E_MAX_X]
    sub eax, dword [r12 + AV1E_X]
    inc eax
    cmp eax, ebp
    jbe .na_w
    mov eax, ebp
.na_w:
    cmp r15d, 90
    jae .na_add
    add eax, ebx
.na_add:
    inc eax
    mov esi, eax
    mov rdi, r13
    xor ecx, ecx
    call procfn
.above_done:

    ; LeftCol filtering.
    cmp dword [r12 + AV1E_HAVE_LEFT], 0
    je .left_done
    mov edi, ebp
    mov esi, ebx
    mov edx, dword [rsp + 0]
    mov ecx, r15d
    sub ecx, 180
    call intra_strength
    mov edx, eax
    mov eax, dword [r12 + AV1E_MAX_Y]
    sub eax, dword [r12 + AV1E_Y]
    inc eax
    cmp eax, ebx
    jbe .nl_h
    mov eax, ebx
.nl_h:
    cmp r15d, 180
    jbe .nl_add
    add eax, ebp
.nl_add:
    inc eax
    mov esi, eax
    mov rdi, r14
    mov ecx, 1
    call procfn
.left_done:
.no_filter:

    ; AboveRow upsampling.
    mov edi, ebp
    mov esi, ebx
    mov edx, dword [rsp + 0]
    mov ecx, r15d
    sub ecx, 90
    call intra_upsample_select
    test eax, eax
    jz .no_up_above
    mov esi, ebp
    cmp r15d, 90
    jae .ua_n
    add esi, ebx
.ua_n:
    mov rdi, r13
    mov edx, dword [rsp + 4]
    call upfn
.no_up_above:

    ; LeftCol upsampling.
    mov edi, ebp
    mov esi, ebx
    mov edx, dword [rsp + 0]
    mov ecx, r15d
    sub ecx, 180
    call intra_upsample_select
    test eax, eax
    jz .no_up_left
    mov esi, ebx
    cmp r15d, 180
    jbe .ul_n
    add esi, ebp
.ul_n:
    mov rdi, r14
    mov edx, dword [rsp + 4]
    call upfn
.no_up_left:
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
}

INTRA_EDGE av1_intra_edge_filter, intra_edge_process, intra_upsample_process
INTRA_EDGE av1_intra_edge_filter_avx2, intra_edge_process_avx2, intra_upsample_process_avx2

; ---------------------------------------------------------------------------
; AVX2 forms of the edge filter (7.11.2.12) and upsample (7.11.2.11)
; processes, same register interface and results as the scalar ones.  The
; snapshot is copied into a padded array P with P[m] = buf[Clip3(0, sz - 1,
; m - 2) - 1], so output i = Round2(sum_j Intra_Edge_Kernel[s][j] *
; P[i + j], 4) needs no per-tap clamp; 16 outputs per iteration in u16
; lanes (taps <= 8, samples <= 1023: every partial sum < 2^15), staged and
; copied so that exactly buf[-1 .. sz - 2] is written.  The upsample forms
; 9 (b + c) - a - d in i16 for 8 positions per iteration (|.| < 2^15),
; interleaves the results with the original samples and stages them the
; same way.
intra_edge_process_avx2:
    test edx, edx
    jz .ret
    push rbp
    mov rbp, rsp
    and rsp, -32
    sub rsp, 768
    ; P (from rsp): P[0] = P[1] = snap[0], P[2 + k] = snap[k], then two
    ; copies of snap[sz - 1]; snap[k] = buf[k - 1]
    movzx eax, word [rdi - 2]
    mov [rsp], ax
    mov [rsp + 2], ax
    xor ecx, ecx
.copy:
    vmovdqu ymm0, [rdi + rcx * 2 - 2]
    vmovdqu [rsp + rcx * 2 + 4], ymm0
    add ecx, 16
    cmp ecx, esi
    jb .copy
    movzx eax, word [rdi + rsi * 2 - 4]     ; snap[sz - 1]
    mov [rsp + rsi * 2 + 4], ax
    mov [rsp + rsi * 2 + 6], ax
    ; taps of the strength row
    lea r8, [Intra_Edge_Kernel]
    lea eax, [rdx - 1]
    imul eax, 5
    add r8, rax
    movsx eax, byte [r8]
    vmovd xmm1, eax
    vpbroadcastw ymm1, xmm1
    movsx eax, byte [r8 + 1]
    vmovd xmm2, eax
    vpbroadcastw ymm2, xmm2
    movsx eax, byte [r8 + 2]
    vmovd xmm3, eax
    vpbroadcastw ymm3, xmm3
    movsx eax, byte [r8 + 3]
    vmovd xmm4, eax
    vpbroadcastw ymm4, xmm4
    movsx eax, byte [r8 + 4]
    vmovd xmm5, eax
    vpbroadcastw ymm5, xmm5
    mov eax, 8
    vmovd xmm6, eax
    vpbroadcastw ymm6, xmm6
    ; outputs i = 1 .. sz - 1 into O (rsp + 384), O[k] = output k + 1
    mov ecx, 1
.filter:
    vpmullw ymm0, ymm1, [rsp + rcx * 2]
    vpmullw ymm7, ymm2, [rsp + rcx * 2 + 2]
    vpaddw ymm0, ymm0, ymm7
    vpmullw ymm7, ymm3, [rsp + rcx * 2 + 4]
    vpaddw ymm0, ymm0, ymm7
    vpmullw ymm7, ymm4, [rsp + rcx * 2 + 6]
    vpaddw ymm0, ymm0, ymm7
    vpmullw ymm7, ymm5, [rsp + rcx * 2 + 8]
    vpaddw ymm0, ymm0, ymm7
    vpaddw ymm0, ymm0, ymm6
    vpsrlw ymm0, ymm0, 4
    vmovdqu [rsp + 384 + rcx * 2 - 2], ymm0
    add ecx, 16
    cmp ecx, esi
    jb .filter
    ; buf[i - 1] = O[i - 1] for i = 1 .. sz - 1
    mov ecx, 1
.store:
    movzx eax, word [rsp + 384 + rcx * 2 - 2]
    mov [rdi + rcx * 2 - 2], ax
    inc ecx
    cmp ecx, esi
    jb .store
    vzeroupper
    mov rsp, rbp
    pop rbp
.ret:
    ret

intra_upsample_process_avx2:
    push rbp
    mov rbp, rsp
    and rsp, -32
    sub rsp, 512
    ; dup (from rsp): dup[0] = dup[1] = buf[-1], dup[2 + k] = buf[k],
    ; dup[numPx + 2] = buf[numPx - 1]
    movzx eax, word [rdi - 2]
    mov [rsp], ax
    mov [rsp + 2], ax
    xor ecx, ecx
.copy:
    vmovdqu ymm0, [rdi + rcx * 2]
    vmovdqu [rsp + rcx * 2 + 4], ymm0
    add ecx, 16
    cmp ecx, esi
    jb .copy
    movzx eax, word [rdi + rsi * 2 - 2]
    mov [rsp + rsi * 2 + 4], ax
    movzx eax, word [rsp]
    mov [rdi - 4], ax                       ; buf[-2] = dup[0]
    vmovd xmm6, edx
    vpbroadcastw xmm6, xmm6                 ; clip max
    mov eax, 8
    vmovd xmm5, eax
    vpbroadcastw xmm5, xmm5
    mov eax, 9
    vmovd xmm4, eax
    vpbroadcastw xmm4, xmm4
    vpxor xmm7, xmm7, xmm7
    ; pairs (buf[2i - 1], buf[2i]) for i = 0 .. numPx - 1 into the stage
    ; (rsp + 256), stage[2i] = buf[2i - 1]
    xor ecx, ecx
.up:
    vmovdqu xmm0, [rsp + rcx * 2 + 2]
    vpaddw xmm0, xmm0, [rsp + rcx * 2 + 4]
    vpmullw xmm0, xmm0, xmm4
    vpsubw xmm0, xmm0, [rsp + rcx * 2]
    vpsubw xmm0, xmm0, [rsp + rcx * 2 + 6]
    vpaddw xmm0, xmm0, xmm5
    vpsraw xmm0, xmm0, 4
    vpmaxsw xmm0, xmm0, xmm7
    vpminsw xmm0, xmm0, xmm6
    vmovdqu xmm1, [rsp + rcx * 2 + 4]
    vpunpcklwd xmm2, xmm0, xmm1
    vpunpckhwd xmm3, xmm0, xmm1
    vmovdqu [rsp + 256 + rcx * 4], xmm2
    vmovdqu [rsp + 256 + rcx * 4 + 16], xmm3
    add ecx, 8
    cmp ecx, esi
    jb .up
    xor ecx, ecx
    lea edx, [rsi * 2]
.store:
    movzx eax, word [rsp + 256 + rcx * 2]
    mov [rdi + rcx * 2 - 2], ax
    inc ecx
    cmp ecx, edx
    jb .store
    vzeroupper
    mov rsp, rbp
    pop rbp
    ret

; ---------------------------------------------------------------------------
; Stack frame of av1_intra_pred / av1_intra_pred_avx2.
IP_ABUF    = 0      ; 544 bytes, AboveRow index 0 at +8
IP_LBUF    = 544    ; 544 bytes, LeftCol index 0 at +8
IP_EDGE    = 1088   ; 72-byte edge record
IP_PANGLE  = 1160
IP_UPA     = 1164
IP_UPL     = 1168
IP_DX      = 1172
IP_DY      = 1176
IP_MAXBX   = 1180
IP_CLIPMAX = 1184
IP_LEFTP   = 1192   ; qword
IP_PBUF    = 1200   ; seven p samples
IP_TOTAL   = 1232
IP_W4      = 1236
IP_H2      = 1240
IP_TAPS    = 1248   ; qword
IP_WX      = 1256   ; qword
IP_WY      = 1264   ; qword
IP_LH1     = 1272
IP_AW1     = 1276
IP_SMC     = 1280
IP_FRAME   = 1320

; Entry of both intra predictors: saves the callee-saved registers, checks
; the record, derives AboveRow / LeftCol (7.11.2.1) and pAngle and branches
; to the function's .path_* body.  On entry to a body: r12 = record,
; r13 = block base, r14 = stride in bytes, r15d = w, ebp = h,
; rbx = &AboveRow[0], [rsp + IP_LEFTP] = &LeftCol[0], IP_PANGLE and
; IP_CLIPMAX set.  AboveRow[-1] = LeftCol[-1].  simd = 1 copies the row
; above with 16-sample vector moves.
macro IP_SETUP simd {
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, IP_FRAME

    test rdi, rdi
    jz .bad
    mov r12, rdi
    mov rax, qword [r12 + AV1P_BASE]
    test rax, rax
    jz .bad

    mov r15d, dword [r12 + AV1P_W]
    cmp r15d, 4
    jb .bad
    cmp r15d, 64
    ja .bad
    lea eax, [r15d - 1]
    test r15d, eax
    jnz .bad
    mov ebp, dword [r12 + AV1P_H]
    cmp ebp, 4
    jb .bad
    cmp ebp, 64
    ja .bad
    lea eax, [ebp - 1]
    test ebp, eax
    jnz .bad

    mov eax, dword [r12 + AV1P_STRIDE]
    test eax, eax
    jz .bad
    cmp eax, r15d
    jb .bad

    mov eax, dword [r12 + AV1P_BITDEPTH]
    cmp eax, 8
    je .bd_ok
    cmp eax, 10
    jne .bad
.bd_ok:
    cmp dword [r12 + AV1P_MODE], 12
    ja .bad
    mov eax, dword [r12 + AV1P_ANGLE_DELTA]
    cmp eax, -3
    jl .bad
    cmp eax, 3
    jg .bad
    cmp dword [r12 + AV1P_PLANE], 2
    ja .bad
    cmp dword [r12 + AV1P_HAVE_LEFT], 1
    ja .bad
    cmp dword [r12 + AV1P_HAVE_ABOVE], 1
    ja .bad
    cmp dword [r12 + AV1P_HAVE_ABOVE_RIGHT], 1
    ja .bad
    cmp dword [r12 + AV1P_HAVE_BELOW_LEFT], 1
    ja .bad
    cmp dword [r12 + AV1P_ENABLE_EDGE], 1
    ja .bad
    cmp dword [r12 + AV1P_FILTER_TYPE], 1
    ja .bad
    cmp dword [r12 + AV1P_USE_FILTER_INTRA], 1
    ja .bad

    cmp dword [r12 + AV1P_X], 0
    jl .bad
    cmp dword [r12 + AV1P_Y], 0
    jl .bad
    ; 7.11.2.1: the block starts inside the plane (transform_block skips
    ; blocks at or beyond maxX/maxY) but may extend past maxX/maxY; samples
    ; beyond them are predicted and written like any other.
    mov eax, dword [r12 + AV1P_X]
    cmp eax, dword [r12 + AV1P_MAX_X]
    ja .bad
    mov eax, dword [r12 + AV1P_Y]
    cmp eax, dword [r12 + AV1P_MAX_Y]
    ja .bad

    cmp dword [r12 + AV1P_HAVE_ABOVE], 0
    je .no_above_req
    cmp dword [r12 + AV1P_Y], 0
    je .bad
.no_above_req:
    cmp dword [r12 + AV1P_HAVE_LEFT], 0
    je .no_left_req
    cmp dword [r12 + AV1P_X], 0
    je .bad
.no_left_req:
    cmp dword [r12 + AV1P_HAVE_ABOVE_RIGHT], 0
    je .no_ar_req
    cmp dword [r12 + AV1P_HAVE_ABOVE], 0
    je .bad
.no_ar_req:
    cmp dword [r12 + AV1P_HAVE_BELOW_LEFT], 0
    je .no_bl_req
    cmp dword [r12 + AV1P_HAVE_LEFT], 0
    je .bad
.no_bl_req:
    cmp dword [r12 + AV1P_USE_FILTER_INTRA], 0
    je .no_fi_req
    cmp dword [r12 + AV1P_PLANE], 0
    jne .bad
    cmp dword [r12 + AV1P_FILTER_INTRA_MODE], 4
    ja .bad
.no_fi_req:

    ; Block base, stride in bytes, clip maximum.
    mov r13, qword [r12 + AV1P_BASE]
    mov eax, dword [r12 + AV1P_Y]
    mov ecx, dword [r12 + AV1P_STRIDE]
    imul rax, rcx
    mov ecx, dword [r12 + AV1P_X]
    add rax, rcx
    shl rax, 1
    add r13, rax
    mov r14d, dword [r12 + AV1P_STRIDE]
    shl r14, 1

    mov ecx, dword [r12 + AV1P_BITDEPTH]
    mov eax, 1
    shl eax, cl
    dec eax
    mov dword [rsp + IP_CLIPMAX], eax

    lea rdi, [rsp + IP_ABUF + 8]
    lea rsi, [rsp + IP_LBUF + 8]
    mov rbx, rdi
    mov qword [rsp + IP_LEFTP], rsi
    mov eax, r15d
    add eax, ebp
    mov dword [rsp + IP_TOTAL], eax

    ; AboveRow[-1] and LeftCol[-1] (7.11.2.1).
    mov eax, dword [r12 + AV1P_HAVE_ABOVE]
    mov ecx, dword [r12 + AV1P_HAVE_LEFT]
    test eax, eax
    jz .m1_no_above
    test ecx, ecx
    jz .m1_above_only
    mov r10, r13
    sub r10, r14
    sub r10, 2
    jmp .m1_set
.m1_above_only:
    mov r10, r13
    sub r10, r14
    jmp .m1_set
.m1_no_above:
    test ecx, ecx
    jz .m1_neither
    mov r10, r13
    sub r10, 2
.m1_set:
    movzx eax, word [r10]
    mov word [rdi - 2], ax
    mov word [rsi - 2], ax
    jmp .m1_done
.m1_neither:
    mov eax, 1
    mov ecx, dword [r12 + AV1P_BITDEPTH]
    dec ecx
    shl eax, cl
    mov word [rdi - 2], ax
    mov word [rsi - 2], ax
.m1_done:

    ; AboveRow[0 .. w+h-1]: the row above at x + k clamped to
    ; min(x + (haveAboveRt ? 2w : w) - 1, maxX), i.e. the first
    ; min(that limit - x + 1, w + h) samples copied and the last repeated.
    mov r8d, dword [rsp + IP_TOTAL]
    cmp dword [r12 + AV1P_HAVE_ABOVE], 0
    je .av_absent
    mov ecx, r15d
    cmp dword [r12 + AV1P_HAVE_ABOVE_RIGHT], 0
    je .av_one_w
    add ecx, r15d
.av_one_w:
    mov edx, dword [r12 + AV1P_MAX_X]
    sub edx, dword [r12 + AV1P_X]
    inc edx
    cmp ecx, edx
    jbe .av_lim
    mov ecx, edx
.av_lim:
    cmp ecx, r8d
    jbe .av_cnt
    mov ecx, r8d
.av_cnt:
    mov r9, r13
    sub r9, r14
    xor r11d, r11d
  if simd
    lea edx, [ecx - 16]
.av_vec:
    cmp r11d, edx
    jg .av_tail
    vmovdqu ymm0, [r9 + r11*2]
    vmovdqu [rdi + r11*2], ymm0
    add r11d, 16
    jmp .av_vec
.av_tail:
    cmp r11d, ecx
    jae .av_copied
  end if
.av_copy:
    movzx eax, word [r9 + r11*2]
    mov word [rdi + r11*2], ax
    inc r11d
    cmp r11d, ecx
    jb .av_copy
.av_copied:
    movzx eax, word [rdi + r11*2 - 2]
    jmp .av_fill
.av_absent:
    xor r11d, r11d
    cmp dword [r12 + AV1P_HAVE_LEFT], 0
    je .av_const
    movzx eax, word [r13 - 2]
    jmp .av_fill
.av_const:
    mov eax, 1
    mov ecx, dword [r12 + AV1P_BITDEPTH]
    dec ecx
    shl eax, cl
    dec eax
.av_fill:
  if simd
    vmovd xmm0, eax
    vpbroadcastw ymm0, xmm0
.av_fill_vec:
    cmp r11d, r8d
    jae .av_done
    vmovdqu [rdi + r11*2], ymm0
    add r11d, 16
    jmp .av_fill_vec
  else
.av_fill_loop:
    cmp r11d, r8d
    jae .av_done
    mov word [rdi + r11*2], ax
    inc r11d
    jmp .av_fill_loop
  end if
.av_done:

    ; LeftCol[0 .. w+h-1]: the column left of the block at y + k clamped to
    ; min(y + (haveBelowLft ? 2h : h) - 1, maxY), copied and repeated the
    ; same way.
    xor r11d, r11d
    cmp dword [r12 + AV1P_HAVE_LEFT], 0
    je .lf_absent
    mov ecx, ebp
    cmp dword [r12 + AV1P_HAVE_BELOW_LEFT], 0
    je .lf_one_h
    add ecx, ebp
.lf_one_h:
    mov edx, dword [r12 + AV1P_MAX_Y]
    sub edx, dword [r12 + AV1P_Y]
    inc edx
    cmp ecx, edx
    jbe .lf_lim
    mov ecx, edx
.lf_lim:
    cmp ecx, r8d
    jbe .lf_cnt
    mov ecx, r8d
.lf_cnt:
    lea r9, [r13 - 2]
.lf_copy:
    movzx eax, word [r9]
    mov word [rsi + r11*2], ax
    add r9, r14
    inc r11d
    cmp r11d, ecx
    jb .lf_copy
    jmp .lf_fill
.lf_absent:
    cmp dword [r12 + AV1P_HAVE_ABOVE], 0
    je .lf_const
    mov r10, r13
    sub r10, r14
    movzx eax, word [r10]
    jmp .lf_fill
.lf_const:
    mov eax, 1
    mov ecx, dword [r12 + AV1P_BITDEPTH]
    dec ecx
    shl eax, cl
    inc eax
.lf_fill:
    cmp r11d, r8d
    jae .lf_done
    mov word [rsi + r11*2], ax
    inc r11d
    jmp .lf_fill
.lf_done:

    ; pAngle.
    mov ecx, dword [r12 + AV1P_MODE]
    lea rax, [av_mode_to_angle]
    movzx edx, byte [rax + rcx]
    mov eax, dword [r12 + AV1P_ANGLE_DELTA]
    imul eax, 3
    add edx, eax
    mov dword [rsp + IP_PANGLE], edx

    ; Prediction path.
    cmp dword [r12 + AV1P_USE_FILTER_INTRA], 0
    jne .path_filter_intra
    mov eax, dword [r12 + AV1P_MODE]
    cmp eax, 1
    jb .path_dc
    cmp eax, 8
    jbe .path_directional
    cmp eax, 9
    je .path_smooth
    cmp eax, 10
    je .path_smooth_v
    cmp eax, 11
    je .path_smooth_h
    jmp .path_paeth
}

; Head of the directional path (7.11.2.4 steps 1-3): runs the edge filter
; entry edgefn on AboveRow / LeftCol when enable_intra_edge_filter is set
; and stores upsampleAbove / upsampleLeft in IP_UPA / IP_UPL.
macro IP_DIR_EDGES edgefn {
    cmp dword [r12 + AV1P_ENABLE_EDGE], 0
    je .dir_no_edge
    mov qword [rsp + IP_EDGE + AV1E_ABOVE], rbx
    mov rax, qword [rsp + IP_LEFTP]
    mov qword [rsp + IP_EDGE + AV1E_LEFT], rax
    mov eax, r15d
    mov dword [rsp + IP_EDGE + AV1E_W], eax
    mov eax, ebp
    mov dword [rsp + IP_EDGE + AV1E_H], eax
    mov eax, dword [r12 + AV1P_BITDEPTH]
    mov dword [rsp + IP_EDGE + AV1E_BITDEPTH], eax
    mov eax, dword [r12 + AV1P_MODE]
    mov dword [rsp + IP_EDGE + AV1E_MODE], eax
    mov eax, dword [r12 + AV1P_ANGLE_DELTA]
    mov dword [rsp + IP_EDGE + AV1E_ANGLE_DELTA], eax
    mov eax, dword [r12 + AV1P_PLANE]
    mov dword [rsp + IP_EDGE + AV1E_PLANE], eax
    mov eax, dword [r12 + AV1P_HAVE_ABOVE]
    mov dword [rsp + IP_EDGE + AV1E_HAVE_ABOVE], eax
    mov eax, dword [r12 + AV1P_HAVE_LEFT]
    mov dword [rsp + IP_EDGE + AV1E_HAVE_LEFT], eax
    mov eax, dword [r12 + AV1P_FILTER_TYPE]
    mov dword [rsp + IP_EDGE + AV1E_FILTER_TYPE], eax
    mov eax, dword [r12 + AV1P_X]
    mov dword [rsp + IP_EDGE + AV1E_X], eax
    mov eax, dword [r12 + AV1P_Y]
    mov dword [rsp + IP_EDGE + AV1E_Y], eax
    mov eax, dword [r12 + AV1P_MAX_X]
    mov dword [rsp + IP_EDGE + AV1E_MAX_X], eax
    mov eax, dword [r12 + AV1P_MAX_Y]
    mov dword [rsp + IP_EDGE + AV1E_MAX_Y], eax
    mov dword [rsp + IP_EDGE + AV1E_ENABLE], 1
    lea rdi, [rsp + IP_EDGE]
    call edgefn
    test eax, eax
    jnz .bad
    mov edi, r15d
    mov esi, ebp
    mov edx, dword [r12 + AV1P_FILTER_TYPE]
    mov ecx, dword [rsp + IP_PANGLE]
    sub ecx, 90
    call intra_upsample_select
    mov dword [rsp + IP_UPA], eax
    mov edi, r15d
    mov esi, ebp
    mov edx, dword [r12 + AV1P_FILTER_TYPE]
    mov ecx, dword [rsp + IP_PANGLE]
    sub ecx, 180
    call intra_upsample_select
    mov dword [rsp + IP_UPL], eax
    jmp .dir_flags_done
.dir_no_edge:
    mov dword [rsp + IP_UPA], 0
    mov dword [rsp + IP_UPL], 0
.dir_flags_done:
}

; Common exit: .done returns 0, .bad 1.
macro IP_RETURN simd {
.done:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
  if simd
    vzeroupper
  end if
    add rsp, IP_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
}

; av1_intra_pred(rdi=&record) -> eax 0/1
av1_intra_pred:
    IP_SETUP 0

; --- directional (7.11.2.4) ------------------------------------------------
.path_directional:
    IP_DIR_EDGES av1_intra_edge_filter

    mov eax, dword [rsp + IP_PANGLE]
    cmp eax, 90
    jl .angle_lt90
    je .angle_90
    cmp eax, 180
    je .angle_180
    jl .angle_mid
    ; pAngle > 180: dy = Dr[270 - pAngle].
    mov ecx, 270
    sub ecx, eax
    lea rdx, [Dr_Intra_Derivative]
    movzx ecx, word [rdx + rcx*2]
    mov dword [rsp + IP_DY], ecx
    jmp .angle_gt180

.angle_lt90:
    lea rdx, [Dr_Intra_Derivative]
    movzx ecx, word [rdx + rax*2]
    mov dword [rsp + IP_DX], ecx

    mov eax, r15d
    add eax, ebp
    dec eax
    mov ecx, dword [rsp + IP_UPA]
    shl eax, cl
    mov dword [rsp + IP_MAXBX], eax
    xor r8d, r8d
.lt90_row:
    mov eax, r8d
    inc eax
    imul eax, dword [rsp + IP_DX]
    mov r10d, eax
    mov ecx, dword [rsp + IP_UPA]
    mov edx, 6
    sub edx, ecx
    mov ecx, edx
    sar eax, cl
    mov r11d, eax
    mov eax, r10d
    mov ecx, dword [rsp + IP_UPA]
    shl eax, cl
    sar eax, 1
    and eax, 31
    mov r10d, eax
    xor r9d, r9d
.lt90_col:
    mov eax, r9d
    mov ecx, dword [rsp + IP_UPA]
    shl eax, cl
    add eax, r11d
    cmp eax, dword [rsp + IP_MAXBX]
    jge .lt90_copy
    movzx ecx, word [rbx + rax*2]
    movzx edx, word [rbx + rax*2 + 2]
    mov esi, 32
    sub esi, r10d
    imul ecx, esi
    imul edx, r10d
    add ecx, edx
    add ecx, 16
    sar ecx, 5
    jmp .lt90_store
.lt90_copy:
    mov ecx, dword [rsp + IP_MAXBX]
    movzx ecx, word [rbx + rcx*2]
.lt90_store:
    IP_OUT cx
    inc r9d
    cmp r9d, r15d
    jb .lt90_col
    inc r8d
    cmp r8d, ebp
    jb .lt90_row
    jmp .done

.angle_90:
    xor r8d, r8d
.a90_row:
    xor r9d, r9d
.a90_col:
    movzx ecx, word [rbx + r9*2]
    IP_OUT cx
    inc r9d
    cmp r9d, r15d
    jb .a90_col
    inc r8d
    cmp r8d, ebp
    jb .a90_row
    jmp .done

.angle_180:
    mov rdi, qword [rsp + IP_LEFTP]
    xor r8d, r8d
.a180_row:
    movzx ecx, word [rdi + r8*2]
    xor r9d, r9d
.a180_col:
    IP_OUT cx
    inc r9d
    cmp r9d, r15d
    jb .a180_col
    inc r8d
    cmp r8d, ebp
    jb .a180_row
    jmp .done

.angle_mid:
    lea rdx, [Dr_Intra_Derivative]
    mov ecx, 180
    sub ecx, eax
    movzx ecx, word [rdx + rcx*2]
    mov dword [rsp + IP_DX], ecx
    mov ecx, eax
    sub ecx, 90
    movzx ecx, word [rdx + rcx*2]
    mov dword [rsp + IP_DY], ecx
    xor r8d, r8d
.mid_row:
    xor r9d, r9d
.mid_col:
    mov eax, r9d
    shl eax, 6
    mov ecx, r8d
    inc ecx
    imul ecx, dword [rsp + IP_DX]
    sub eax, ecx
    mov r10d, eax
    mov ecx, dword [rsp + IP_UPA]
    mov edx, 6
    sub edx, ecx
    mov ecx, edx
    sar eax, cl
    mov r11d, eax
    mov eax, r10d
    mov ecx, dword [rsp + IP_UPA]
    shl eax, cl
    sar eax, 1
    and eax, 31
    mov r10d, eax
    mov edx, 1
    mov ecx, dword [rsp + IP_UPA]
    shl edx, cl
    neg edx
    cmp r11d, edx
    jl .mid_left
    movsxd rax, r11d
    movzx ecx, word [rbx + rax*2]
    movzx edx, word [rbx + rax*2 + 2]
    mov esi, 32
    sub esi, r10d
    imul ecx, esi
    imul edx, r10d
    add ecx, edx
    add ecx, 16
    sar ecx, 5
    jmp .mid_store
.mid_left:
    mov eax, r8d
    shl eax, 6
    mov ecx, r9d
    inc ecx
    imul ecx, dword [rsp + IP_DY]
    sub eax, ecx
    mov r10d, eax
    mov ecx, dword [rsp + IP_UPL]
    mov edx, 6
    sub edx, ecx
    mov ecx, edx
    sar eax, cl
    mov r11d, eax
    mov eax, r10d
    mov ecx, dword [rsp + IP_UPL]
    shl eax, cl
    sar eax, 1
    and eax, 31
    mov r10d, eax
    mov rdi, qword [rsp + IP_LEFTP]
    movsxd rax, r11d
    movzx ecx, word [rdi + rax*2]
    movzx edx, word [rdi + rax*2 + 2]
    mov esi, 32
    sub esi, r10d
    imul ecx, esi
    imul edx, r10d
    add ecx, edx
    add ecx, 16
    sar ecx, 5
.mid_store:
    IP_OUT cx
    inc r9d
    cmp r9d, r15d
    jb .mid_col
    inc r8d
    cmp r8d, ebp
    jb .mid_row
    jmp .done

.angle_gt180:
    xor r8d, r8d
.gt_row:
    xor r9d, r9d
.gt_col:
    mov eax, r9d
    inc eax
    imul eax, dword [rsp + IP_DY]
    mov r10d, eax
    mov ecx, dword [rsp + IP_UPL]
    mov edx, 6
    sub edx, ecx
    mov ecx, edx
    sar eax, cl
    mov ecx, dword [rsp + IP_UPL]
    mov edx, r8d
    shl edx, cl
    add eax, edx
    mov r11d, eax
    mov eax, r10d
    mov ecx, dword [rsp + IP_UPL]
    shl eax, cl
    sar eax, 1
    and eax, 31
    mov r10d, eax
    mov rdi, qword [rsp + IP_LEFTP]
    movsxd rax, r11d
    movzx ecx, word [rdi + rax*2]
    movzx edx, word [rdi + rax*2 + 2]
    mov esi, 32
    sub esi, r10d
    imul ecx, esi
    imul edx, r10d
    add ecx, edx
    add ecx, 16
    sar ecx, 5
    IP_OUT cx
    inc r9d
    cmp r9d, r15d
    jb .gt_col
    inc r8d
    cmp r8d, ebp
    jb .gt_row
    jmp .done

; --- DC (7.11.2.5) ---------------------------------------------------------
.path_dc:
    cmp dword [r12 + AV1P_HAVE_LEFT], 0
    je .dc_no_left
    cmp dword [r12 + AV1P_HAVE_ABOVE], 0
    je .dc_left_only
    ; Both sides: avg over w + h samples.
    xor eax, eax
    mov rdi, qword [rsp + IP_LEFTP]
    xor ecx, ecx
.dc_lsum:
    movzx edx, word [rdi + rcx*2]
    add eax, edx
    inc ecx
    cmp ecx, ebp
    jb .dc_lsum
    xor ecx, ecx
.dc_asum:
    movzx edx, word [rbx + rcx*2]
    add eax, edx
    inc ecx
    cmp ecx, r15d
    jb .dc_asum
    mov ecx, r15d
    add ecx, ebp
    mov edx, ecx
    shr edx, 1
    add eax, edx
    xor edx, edx
    div ecx
    mov ecx, eax
    jmp .dc_fill
.dc_left_only:
    xor eax, eax
    mov rdi, qword [rsp + IP_LEFTP]
    xor ecx, ecx
.dc_lonly_sum:
    movzx edx, word [rdi + rcx*2]
    add eax, edx
    inc ecx
    cmp ecx, ebp
    jb .dc_lonly_sum
    mov edx, ebp
    shr edx, 1
    add eax, edx
    bsf ecx, ebp
    sar eax, cl
    mov ecx, eax
    jmp .dc_fill
.dc_no_left:
    cmp dword [r12 + AV1P_HAVE_ABOVE], 0
    je .dc_neither
    xor eax, eax
    xor ecx, ecx
.dc_aonly_sum:
    movzx edx, word [rbx + rcx*2]
    add eax, edx
    inc ecx
    cmp ecx, r15d
    jb .dc_aonly_sum
    mov edx, r15d
    shr edx, 1
    add eax, edx
    bsf ecx, r15d
    sar eax, cl
    mov ecx, eax
    jmp .dc_fill
.dc_neither:
    mov ecx, 1
    mov eax, dword [r12 + AV1P_BITDEPTH]
    dec eax
    mov edx, ecx
    mov ecx, eax
    shl edx, cl
    mov ecx, edx
.dc_fill:
    xor r8d, r8d
.dc_row:
    xor r9d, r9d
.dc_col:
    IP_OUT cx
    inc r9d
    cmp r9d, r15d
    jb .dc_col
    inc r8d
    cmp r8d, ebp
    jb .dc_row
    jmp .done

; --- smooth (7.11.2.6) -----------------------------------------------------
.path_smooth:
    mov eax, r15d
    bsf eax, eax
    lea r10, [Sm_Weights_Tx_4x4]
    cmp eax, 2
    je .sm_wx_done
    lea r10, [Sm_Weights_Tx_8x8]
    cmp eax, 3
    je .sm_wx_done
    lea r10, [Sm_Weights_Tx_16x16]
    cmp eax, 4
    je .sm_wx_done
    lea r10, [Sm_Weights_Tx_32x32]
    cmp eax, 5
    je .sm_wx_done
    lea r10, [Sm_Weights_Tx_64x64]
.sm_wx_done:
    mov qword [rsp + IP_WX], r10
    mov eax, ebp
    bsf eax, eax
    lea r10, [Sm_Weights_Tx_4x4]
    cmp eax, 2
    je .sm_wy_done
    lea r10, [Sm_Weights_Tx_8x8]
    cmp eax, 3
    je .sm_wy_done
    lea r10, [Sm_Weights_Tx_16x16]
    cmp eax, 4
    je .sm_wy_done
    lea r10, [Sm_Weights_Tx_32x32]
    cmp eax, 5
    je .sm_wy_done
    lea r10, [Sm_Weights_Tx_64x64]
.sm_wy_done:
    mov qword [rsp + IP_WY], r10
    mov rdi, qword [rsp + IP_LEFTP]
    mov ecx, ebp
    dec ecx
    movzx eax, word [rdi + rcx*2]
    mov dword [rsp + IP_LH1], eax
    mov ecx, r15d
    dec ecx
    movzx eax, word [rbx + rcx*2]
    mov dword [rsp + IP_AW1], eax
    xor r8d, r8d
.sm_row:
    mov rax, qword [rsp + IP_WY]
    movzx r10d, byte [rax + r8]
    mov edx, 256
    sub edx, r10d
    mov rdi, qword [rsp + IP_LEFTP]
    movzx r11d, word [rdi + r8*2]
    mov ecx, edx
    imul ecx, dword [rsp + IP_LH1]
    mov dword [rsp + IP_SMC], ecx
    xor r9d, r9d
.sm_col:
    mov rax, qword [rsp + IP_WX]
    movzx esi, byte [rax + r9]
    mov eax, 256
    sub eax, esi
    imul eax, dword [rsp + IP_AW1]
    add eax, dword [rsp + IP_SMC]
    movzx edx, word [rbx + r9*2]
    imul edx, r10d
    add eax, edx
    mov edx, esi
    imul edx, r11d
    add eax, edx
    add eax, 256
    sar eax, 9
    mov ecx, eax
    IP_OUT cx
    inc r9d
    cmp r9d, r15d
    jb .sm_col
    inc r8d
    cmp r8d, ebp
    jb .sm_row
    jmp .done

.path_smooth_v:
    mov eax, ebp
    bsf eax, eax
    lea r10, [Sm_Weights_Tx_4x4]
    cmp eax, 2
    je .sv_wy_done
    lea r10, [Sm_Weights_Tx_8x8]
    cmp eax, 3
    je .sv_wy_done
    lea r10, [Sm_Weights_Tx_16x16]
    cmp eax, 4
    je .sv_wy_done
    lea r10, [Sm_Weights_Tx_32x32]
    cmp eax, 5
    je .sv_wy_done
    lea r10, [Sm_Weights_Tx_64x64]
.sv_wy_done:
    mov qword [rsp + IP_WY], r10
    mov rdi, qword [rsp + IP_LEFTP]
    mov ecx, ebp
    dec ecx
    movzx eax, word [rdi + rcx*2]
    mov dword [rsp + IP_LH1], eax
    xor r8d, r8d
.sv_row:
    mov rax, qword [rsp + IP_WY]
    movzx r10d, byte [rax + r8]
    mov eax, 256
    sub eax, r10d
    imul eax, dword [rsp + IP_LH1]
    mov ecx, eax
    xor r9d, r9d
.sv_col:
    movzx eax, word [rbx + r9*2]
    imul eax, r10d
    add eax, ecx
    add eax, 128
    sar eax, 8
    mov ecx, eax
    IP_OUT cx
    mov rax, qword [rsp + IP_WY]
    movzx r10d, byte [rax + r8]
    mov eax, 256
    sub eax, r10d
    imul eax, dword [rsp + IP_LH1]
    mov ecx, eax
    inc r9d
    cmp r9d, r15d
    jb .sv_col
    inc r8d
    cmp r8d, ebp
    jb .sv_row
    jmp .done

.path_smooth_h:
    mov eax, r15d
    bsf eax, eax
    lea r10, [Sm_Weights_Tx_4x4]
    cmp eax, 2
    je .sh_wx_done
    lea r10, [Sm_Weights_Tx_8x8]
    cmp eax, 3
    je .sh_wx_done
    lea r10, [Sm_Weights_Tx_16x16]
    cmp eax, 4
    je .sh_wx_done
    lea r10, [Sm_Weights_Tx_32x32]
    cmp eax, 5
    je .sh_wx_done
    lea r10, [Sm_Weights_Tx_64x64]
.sh_wx_done:
    mov qword [rsp + IP_WX], r10
    mov ecx, r15d
    dec ecx
    movzx eax, word [rbx + rcx*2]
    mov dword [rsp + IP_AW1], eax
    xor r8d, r8d
.sh_row:
    mov rdi, qword [rsp + IP_LEFTP]
    movzx r11d, word [rdi + r8*2]
    xor r9d, r9d
.sh_col:
    mov rax, qword [rsp + IP_WX]
    movzx esi, byte [rax + r9]
    mov eax, 256
    sub eax, esi
    imul eax, dword [rsp + IP_AW1]
    mov ecx, esi
    imul ecx, r11d
    add eax, ecx
    add eax, 128
    sar eax, 8
    mov ecx, eax
    IP_OUT cx
    inc r9d
    cmp r9d, r15d
    jb .sh_col
    inc r8d
    cmp r8d, ebp
    jb .sh_row
    jmp .done

; --- PAETH / basic (7.11.2.2) ----------------------------------------------
.path_paeth:
    xor r8d, r8d
.pa_row:
    xor r9d, r9d
.pa_col:
    movzx r10d, word [rbx + r9*2]
    movzx r11d, word [rbx - 2]
    mov rdi, qword [rsp + IP_LEFTP]
    movzx edx, word [rdi + r8*2]
    mov eax, r10d
    add eax, edx
    sub eax, r11d
    mov ecx, eax
    sub ecx, edx
    mov esi, ecx
    sar esi, 31
    xor ecx, esi
    sub ecx, esi
    mov edi, eax
    sub edi, r10d
    mov esi, edi
    sar esi, 31
    xor edi, esi
    sub edi, esi
    mov esi, eax
    sub esi, r11d
    mov r11d, esi
    sar r11d, 31
    xor esi, r11d
    sub esi, r11d
    cmp ecx, edi
    jg .pa_nleft
    cmp ecx, esi
    jg .pa_nleft
    mov ecx, edx
    jmp .pa_store
.pa_nleft:
    cmp edi, esi
    jg .pa_tl
    mov ecx, r10d
    jmp .pa_store
.pa_tl:
    movzx ecx, word [rbx - 2]
.pa_store:
    IP_OUT cx
    inc r9d
    cmp r9d, r15d
    jb .pa_col
    inc r8d
    cmp r8d, ebp
    jb .pa_row
    jmp .done

; --- recursive / filter intra (7.11.2.3) -----------------------------------
.path_filter_intra:
    mov eax, r15d
    shr eax, 2
    mov dword [rsp + IP_W4], eax
    mov eax, ebp
    shr eax, 1
    mov dword [rsp + IP_H2], eax
    mov eax, dword [r12 + AV1P_FILTER_INTRA_MODE]
    imul eax, 56
    lea r11, [Intra_Filter_Taps]
    add r11, rax
    mov qword [rsp + IP_TAPS], r11
    xor r8d, r8d
.fi_i2:
    cmp r8d, dword [rsp + IP_H2]
    jae .done
    xor r9d, r9d
.fi_j4:
    cmp r9d, dword [rsp + IP_W4]
    jae .fi_next
    xor r10d, r10d
.fi_p:
    cmp r10d, 5
    jae .fi_p_high
    test r8d, r8d
    jnz .fi_p_nonzero
    mov eax, r9d
    shl eax, 2
    add eax, r10d
    dec eax
    movsxd rax, eax
    movzx eax, word [rbx + rax*2]
    jmp .fi_p_store
.fi_p_nonzero:
    test r9d, r9d
    jnz .fi_p_prev
    test r10d, r10d
    jnz .fi_p_prev
    mov eax, r8d
    shl eax, 1
    dec eax
    mov rdi, qword [rsp + IP_LEFTP]
    movzx eax, word [rdi + rax*2]
    jmp .fi_p_store
.fi_p_prev:
    mov eax, r8d
    shl eax, 1
    dec eax
    imul eax, r14d
    add rax, r13
    mov edx, r9d
    shl edx, 2
    add edx, r10d
    dec edx
    movzx eax, word [rax + rdx*2]
    jmp .fi_p_store
.fi_p_high:
    test r9d, r9d
    jnz .fi_p_high_prev
    mov eax, r8d
    shl eax, 1
    add eax, r10d
    sub eax, 5
    mov rdi, qword [rsp + IP_LEFTP]
    movzx eax, word [rdi + rax*2]
    jmp .fi_p_store
.fi_p_high_prev:
    mov eax, r8d
    shl eax, 1
    add eax, r10d
    sub eax, 5
    imul eax, r14d
    add rax, r13
    mov edx, r9d
    shl edx, 2
    dec edx
    movzx eax, word [rax + rdx*2]
.fi_p_store:
    mov dword [rsp + IP_PBUF + r10*4], eax
    inc r10d
    cmp r10d, 7
    jb .fi_p
    xor r10d, r10d
.fi_i1:
    xor r11d, r11d
.fi_j1:
    mov eax, r10d
    shl eax, 2
    add eax, r11d
    imul eax, 7
    mov rdi, qword [rsp + IP_TAPS]
    add rdi, rax
    xor ecx, ecx
    xor edx, edx
.fi_sum:
    movsx eax, byte [rdi + rdx]
    imul eax, dword [rsp + IP_PBUF + rdx*4]
    add ecx, eax
    inc edx
    cmp edx, 7
    jb .fi_sum
    test ecx, ecx
    js .fi_neg
    lea eax, [ecx + 8]
    sar eax, 4
    jmp .fi_clip
.fi_neg:
    mov eax, ecx
    neg eax
    add eax, 8
    sar eax, 4
    neg eax
.fi_clip:
    test eax, eax
    jns .fi_chi
    xor eax, eax
.fi_chi:
    cmp eax, dword [rsp + IP_CLIPMAX]
    jle .fi_cdone
    mov eax, dword [rsp + IP_CLIPMAX]
.fi_cdone:
    mov ecx, r8d
    shl ecx, 1
    add ecx, r10d
    imul ecx, r14d
    add rcx, r13
    mov edx, r9d
    shl edx, 2
    add edx, r11d
    mov word [rcx + rdx*2], ax
    inc r11d
    cmp r11d, 4
    jb .fi_j1
    inc r10d
    cmp r10d, 2
    jb .fi_i1
    inc r9d
    jmp .fi_j4
.fi_next:
    inc r8d
    jmp .fi_i2

    IP_RETURN 0

; ---------------------------------------------------------------------------
; AVX2 bodies.  Store helpers (rdi = output row):
; ST16 r stores the 16 words of ymm<r> at column rax: all for w >= 16, the
; low 8 for w = 8, the low 4 for w = 4.
macro ST16 r {
    local ..w8, ..w4, ..e
    cmp r15d, 8
    jb ..w4
    je ..w8
    vmovdqu [rdi + rax*2], ymm#r
    jmp ..e
..w8:
    vmovdqu [rdi + rax*2], xmm#r
    jmp ..e
..w4:
    vmovq [rdi + rax*2], xmm#r
..e:
}

; ST8 r stores the 8 words of xmm<r> at [rdi]: the low 4 for w = 4.
macro ST8 r {
    local ..w4, ..e
    cmp r15d, 4
    je ..w4
    vmovdqu [rdi], xmm#r
    jmp ..e
..w4:
    vmovq [rdi], xmm#r
..e:
}

; Eight dword results of ymm<r> (each 0..2^16-1) -> eight words in xmm<r>;
; clobbers xmm<t>.
macro PACK8 r, t {
    vextracti128 xmm#t, ymm#r, 1
    vpackusdw xmm#r, xmm#r, xmm#t
}

; ymm<r> = dword constant value in every lane (eax clobbered).
macro BCASTD r, value {
    mov eax, value
    vmovd xmm#r, eax
    vpbroadcastd ymm#r, xmm#r
}

; DC sum of the n = edx samples at rsi into the dword lanes of ymm0
; (ymm7 = words of 1); clobbers ymm1, r11.
macro DC_SUM {
    local ..l16, ..s8, ..s4, ..e
    cmp edx, 8
    jb ..s4
    je ..s8
    xor r11d, r11d
..l16:
    vpmaddwd ymm1, ymm7, [rsi + r11*2]
    vpaddd ymm0, ymm0, ymm1
    add r11d, 16
    cmp r11d, edx
    jb ..l16
    jmp ..e
..s8:
    vpmaddwd xmm1, xmm7, [rsi]
    vpaddd ymm0, ymm0, ymm1
    jmp ..e
..s4:
    vmovq xmm1, [rsi]
    vpmaddwd xmm1, xmm1, xmm7
    vpaddd ymm0, ymm0, ymm1
..e:
}

; av1_intra_pred_avx2(rdi=&record) -> eax 0/1
av1_intra_pred_avx2:
    IP_SETUP 1

; --- directional (7.11.2.4) ------------------------------------------------
.path_directional:
    IP_DIR_EDGES av1_intra_edge_filter_avx2
    mov eax, dword [rsp + IP_PANGLE]
    cmp eax, 90
    jl .z1
    je .v
    cmp eax, 180
    je .h
    jl .z2
    jmp .z3

; pAngle = 90: every row is AboveRow[0 .. w-1].
.v:
    mov rdi, r13
    mov ecx, ebp
.v_row:
    xor eax, eax
.v_col:
    vmovdqu ymm0, [rbx + rax*2]
    ST16 0
    add eax, 16
    cmp eax, r15d
    jb .v_col
    add rdi, r14
    dec ecx
    jnz .v_row
    jmp .done

; pAngle = 180: row i is LeftCol[i].
.h:
    mov rsi, qword [rsp + IP_LEFTP]
    mov rdi, r13
    xor ecx, ecx
.h_row:
    vpbroadcastw ymm0, word [rsi + rcx*2]
    xor eax, eax
.h_col:
    ST16 0
    add eax, 16
    cmp eax, r15d
    jb .h_col
    add rdi, r14
    inc ecx
    cmp ecx, ebp
    jb .h_row
    jmp .done

; pAngle < 90 (Z1): row i reads AboveRow[idx + (j << upA)] and the next
; sample, idx = ((i + 1) * dx) >> (6 - upA), with one fraction per row.
; Samples at or beyond maxBaseX = (w + h - 1) << upA predict
; AboveRow[maxBaseX]: AboveRow[maxBaseX + 1 .. maxBaseX + 64] is padded
; with that sample, so the interpolation of two padded samples reproduces
; it exactly.  The largest index read stays inside the padding: pAngle >= 36
; (D45_PRED - 3 * ANGLE_STEP) gives dx <= 90, idx <= 90 * h / 64, and the
; reads end at idx + max(w, 16) + 1 <= maxBaseX + 64.
.z1:
    lea rdx, [Dr_Intra_Derivative]
    movzx r9d, word [rdx + rax*2]          ; dx
    mov ecx, dword [rsp + IP_UPA]
    lea r10d, [r15 + rbp - 1]
    shl r10d, cl                           ; maxBaseX
    vpbroadcastw ymm0, word [rbx + r10*2]
    vmovdqu [rbx + r10*2 + 2], ymm0
    vmovdqu [rbx + r10*2 + 34], ymm0
    vmovdqu [rbx + r10*2 + 66], ymm0
    vmovdqu [rbx + r10*2 + 98], ymm0
    mov r8d, r9d                           ; (i + 1) * dx
    mov rdi, r13
    mov r11d, ebp
    test ecx, ecx
    jnz .z1_up
    mov eax, 16
    vmovd xmm7, eax
    vpbroadcastw ymm7, xmm7
.z1_row:
    mov edx, r8d
    shr edx, 6
    lea rsi, [rbx + rdx*2]                 ; &AboveRow[idx]
    mov ecx, r8d
    shr ecx, 1
    and ecx, 31                            ; shift
    vmovd xmm6, ecx
    vpbroadcastw ymm6, xmm6
    xor eax, eax
.z1_col:
    ; Round2(a * (32 - shift) + b * shift, 5) = (32 a + (b - a) shift + 16) >> 5
    vmovdqu ymm0, [rsi + rax*2]
    vmovdqu ymm1, [rsi + rax*2 + 2]
    vpsubw ymm1, ymm1, ymm0
    vpmullw ymm1, ymm1, ymm6
    vpsllw ymm0, ymm0, 5
    vpaddw ymm0, ymm0, ymm1
    vpaddw ymm0, ymm0, ymm7
    vpsrlw ymm0, ymm0, 5
    ST16 0
    add eax, 16
    cmp eax, r15d
    jb .z1_col
    add rdi, r14
    add r8d, r9d
    dec r11d
    jnz .z1_row
    jmp .done

; Z1 with upsampleAbove (w + h <= 16, so w <= 8: one 8-lane chunk).  The 16
; words at AboveRow[idx] are exactly the pairs (AboveRow[idx + 2j],
; AboveRow[idx + 2j + 1]) of lanes j = 0..7.
.z1_up:
    BCASTD 7, 16
.z1u_row:
    mov edx, r8d
    shr edx, 5                             ; idx = x >> (6 - 1)
    mov ecx, r8d
    and ecx, 31                            ; shift = ((x << 1) >> 1) & 31
    mov eax, 32
    sub eax, ecx
    shl ecx, 16
    or eax, ecx
    vmovd xmm6, eax
    vpbroadcastd ymm6, xmm6                ; (32 - shift, shift)
    vmovdqu ymm0, [rbx + rdx*2]
    vpmaddwd ymm0, ymm0, ymm6
    vpaddd ymm0, ymm0, ymm7
    vpsrld ymm0, ymm0, 5
    PACK8 0, 1
    ST8 0
    add rdi, r14
    add r8d, r9d
    dec r11d
    jnz .z1u_row
    jmp .done

; 90 < pAngle < 180 (Z2), eight lanes j per step: the above candidate
; xA = (j << 6) - (i + 1) * dx, baseA = xA >> (6 - upA) is used when
; baseA >= -(1 << upA), the left candidate yL = (i << 6) - (j + 1) * dy,
; baseL = yL >> (6 - upL) otherwise; each lane gathers its (edge[base],
; edge[base + 1]) dword from its edge (masked, so unused lanes read
; nothing) and blends with (32 - shift, shift), shift = ((t << up) >> 1) & 31.
.z2:
    lea rdx, [Dr_Intra_Derivative]
    mov ecx, 180
    sub ecx, eax
    movzx r8d, word [rdx + rcx*2]          ; dx
    lea ecx, [rax - 90]
    movzx r9d, word [rdx + rcx*2]          ; dy
    mov ecx, dword [rsp + IP_UPA]
    vmovd xmm14, ecx                       ; upsampleAbove
    mov eax, 6
    sub eax, ecx
    vmovd xmm13, eax                       ; 6 - upsampleAbove
    mov eax, -1
    shl eax, cl
    dec eax
    vmovd xmm12, eax
    vpbroadcastd ymm12, xmm12              ; -(1 << upsampleAbove) - 1
    mov ecx, dword [rsp + IP_UPL]
    vmovd xmm11, ecx                       ; upsampleLeft
    mov eax, 6
    sub eax, ecx
    vmovd xmm10, eax                       ; 6 - upsampleLeft
    BCASTD 7, 16
    BCASTD 6, 32
    BCASTD 5, 31
    mov rsi, qword [rsp + IP_LEFTP]
    xor r10d, r10d                         ; first lane j
.z2_chunk:
    vmovd xmm0, r10d
    vpbroadcastd ymm0, xmm0
    vpaddd ymm0, ymm0, [ip_lanes]          ; j
    vpslld ymm8, ymm0, 6                   ; j << 6
    vpcmpeqd ymm1, ymm1, ymm1
    vpsubd ymm0, ymm0, ymm1                ; j + 1
    vmovd xmm1, r9d
    vpbroadcastd ymm1, xmm1
    vpmulld ymm9, ymm0, ymm1               ; (j + 1) * dy
    lea rdi, [r13 + r10*2]
    mov edx, r8d                           ; (i + 1) * dx
    xor eax, eax                           ; i << 6
    mov r11d, ebp
.z2_row:
    vmovd xmm0, edx
    vpbroadcastd ymm0, xmm0
    vpsubd ymm0, ymm8, ymm0                ; xA
    vpsrad ymm1, ymm0, xmm13               ; baseA
    vpslld ymm0, ymm0, xmm14
    vpsrld ymm0, ymm0, 1
    vpand ymm0, ymm0, ymm5                 ; shiftA
    vpcmpgtd ymm3, ymm1, ymm12             ; lanes predicted from above
    vmovd xmm2, eax
    vpbroadcastd ymm2, xmm2
    vpsubd ymm2, ymm2, ymm9                ; yL
    vpsrad ymm4, ymm2, xmm10               ; baseL
    vpslld ymm2, ymm2, xmm11
    vpsrld ymm2, ymm2, 1
    vpand ymm2, ymm2, ymm5                 ; shiftL
    vpblendvb ymm0, ymm2, ymm0, ymm3       ; shift
    vmovmskps ecx, ymm3
    cmp ecx, 0xFF
    je .z2_above
    vpxor xmm15, xmm15, xmm15
    test ecx, ecx
    jz .z2_left
    vmovdqa ymm2, ymm3
    vpgatherdd ymm15, [rbx + ymm1*2], ymm2
.z2_left:
    vpcmpeqd ymm2, ymm2, ymm2
    vpxor ymm2, ymm2, ymm3
    vpgatherdd ymm15, [rsi + ymm4*2], ymm2
    jmp .z2_blend
.z2_above:
    ; every lane above: base(j) = base(0) + (j << upA), so the pairs are
    ; contiguous (interleaved by hand without upsampling)
    vmovd ecx, xmm1
    movsxd rcx, ecx
    cmp dword [rsp + IP_UPA], 0
    jne .z2_above_up
    vmovdqu xmm15, [rbx + rcx*2]
    vmovdqu xmm2, [rbx + rcx*2 + 2]
    vpunpckhwd xmm4, xmm15, xmm2
    vpunpcklwd xmm15, xmm15, xmm2
    vinserti128 ymm15, ymm15, xmm4, 1
    jmp .z2_blend
.z2_above_up:
    vmovdqu ymm15, [rbx + rcx*2]
.z2_blend:
    vpsubd ymm2, ymm6, ymm0
    vpslld ymm0, ymm0, 16
    vpor ymm0, ymm0, ymm2                  ; (32 - shift, shift)
    vpmaddwd ymm0, ymm15, ymm0
    vpaddd ymm0, ymm0, ymm7
    vpsrld ymm0, ymm0, 5
    PACK8 0, 1
    ST8 0
    add rdi, r14
    add edx, r8d
    add eax, 64
    dec r11d
    jnz .z2_row
    add r10d, 8
    cmp r10d, r15d
    jb .z2_chunk
    jmp .done

; pAngle > 180 (Z3): lane j of row i reads LeftCol[base] and the next
; sample, base = (((j + 1) * dy) >> (6 - upL)) + (i << upL), with one
; fraction per column: eight columns per step, rows advancing the gather
; index by 1 << upL.
.z3:
    lea rdx, [Dr_Intra_Derivative]
    mov ecx, 270
    sub ecx, eax
    movzx ecx, word [rdx + rcx*2]
    vmovd xmm11, ecx
    vpbroadcastd ymm11, xmm11              ; dy
    mov ecx, dword [rsp + IP_UPL]
    vmovd xmm13, ecx                       ; upsampleLeft
    mov eax, 6
    sub eax, ecx
    vmovd xmm12, eax                       ; 6 - upsampleLeft
    mov eax, 1
    shl eax, cl
    vmovd xmm10, eax
    vpbroadcastd ymm10, xmm10              ; 1 << upsampleLeft
    BCASTD 7, 16
    BCASTD 6, 32
    BCASTD 5, 31
    mov rsi, qword [rsp + IP_LEFTP]
    xor r10d, r10d                         ; first lane j
.z3_chunk:
    lea eax, [r10 + 1]
    vmovd xmm0, eax
    vpbroadcastd ymm0, xmm0
    vpaddd ymm0, ymm0, [ip_lanes]          ; j + 1
    vpmulld ymm0, ymm0, ymm11              ; x = (j + 1) * dy
    vpsrad ymm8, ymm0, xmm12               ; base of row 0
    vpslld ymm1, ymm0, xmm13
    vpsrld ymm1, ymm1, 1
    vpand ymm1, ymm1, ymm5                 ; shift
    vpsubd ymm2, ymm6, ymm1
    vpslld ymm1, ymm1, 16
    vpor ymm9, ymm2, ymm1                  ; (32 - shift, shift)
    lea rdi, [r13 + r10*2]
    mov r11d, ebp
.z3_row:
    vpcmpeqd ymm2, ymm2, ymm2
    vpxor xmm0, xmm0, xmm0
    vpgatherdd ymm0, [rsi + ymm8*2], ymm2
    vpmaddwd ymm0, ymm0, ymm9
    vpaddd ymm0, ymm0, ymm7
    vpsrld ymm0, ymm0, 5
    PACK8 0, 1
    ST8 0
    vpaddd ymm8, ymm8, ymm10
    add rdi, r14
    dec r11d
    jnz .z3_row
    add r10d, 8
    cmp r10d, r15d
    jb .z3_chunk
    jmp .done

; --- DC (7.11.2.5) ---------------------------------------------------------
.path_dc:
    vpcmpeqw ymm7, ymm7, ymm7
    vpsrlw ymm7, ymm7, 15                  ; words of 1
    vpxor xmm0, xmm0, xmm0
    xor ecx, ecx                           ; samples summed
    cmp dword [r12 + AV1P_HAVE_LEFT], 0
    je .dc_above
    mov rsi, qword [rsp + IP_LEFTP]
    mov edx, ebp
    DC_SUM
    add ecx, ebp
.dc_above:
    cmp dword [r12 + AV1P_HAVE_ABOVE], 0
    je .dc_total
    mov rsi, rbx
    mov edx, r15d
    DC_SUM
    add ecx, r15d
.dc_total:
    vextracti128 xmm1, ymm0, 1
    vpaddd xmm0, xmm0, xmm1
    vpshufd xmm1, xmm0, 0x4E
    vpaddd xmm0, xmm0, xmm1
    vpshufd xmm1, xmm0, 0xB1
    vpaddd xmm0, xmm0, xmm1
    vmovd eax, xmm0
    test ecx, ecx
    jz .dc_neither
    mov edx, ecx
    shr edx, 1
    add eax, edx                           ; sum + count / 2
    lea edx, [ecx - 1]
    test ecx, edx
    jnz .dc_div
    bsf ecx, ecx
    shr eax, cl
    jmp .dc_fill
.dc_div:
    xor edx, edx
    div ecx
    jmp .dc_fill
.dc_neither:
    mov ecx, dword [r12 + AV1P_BITDEPTH]
    dec ecx
    mov eax, 1
    shl eax, cl
.dc_fill:
    vmovd xmm0, eax
    vpbroadcastw ymm0, xmm0
    mov rdi, r13
    mov ecx, ebp
.dc_row:
    xor eax, eax
.dc_col:
    ST16 0
    add eax, 16
    cmp eax, r15d
    jb .dc_col
    add rdi, r14
    dec ecx
    jnz .dc_row
    jmp .done

; --- smooth (7.11.2.6) -----------------------------------------------------
; Eight columns per step, all rows: column constants (AboveRow[j],
; LeftCol[h - 1]) and (wx[j], 256 - wx[j]) as word pairs, row constants
; (wy[i], 256 - wy[i]) and (LeftCol[i], AboveRow[w - 1]); one pmaddwd per
; pair of terms.  The weight table of size n is Sm_Weights_Tx_4x4 + n - 4.
.path_smooth:
    lea r8, [Sm_Weights_Tx_4x4 - 4]
    lea r9, [r8 + rbp]                     ; wy
    add r8, r15                            ; wx
    mov rsi, qword [rsp + IP_LEFTP]
    movzx eax, word [rsi + rbp*2 - 2]
    shl eax, 16
    vmovd xmm14, eax
    vpbroadcastd ymm14, xmm14              ; (0, LeftCol[h - 1])
    movzx eax, word [rbx + r15*2 - 2]
    shl eax, 16
    vmovd xmm13, eax
    vpbroadcastd ymm13, xmm13              ; (0, AboveRow[w - 1])
    BCASTD 12, 256 shl 16
    BCASTD 11, 256
    xor r10d, r10d
.sm_chunk:
    vpmovzxwd ymm8, [rbx + r10*2]
    vpor ymm8, ymm8, ymm14                 ; (AboveRow[j], LeftCol[h - 1])
    vpmovzxbd ymm9, [r8 + r10]
    vpslld ymm1, ymm9, 16
    vpsubd ymm1, ymm12, ymm1
    vpor ymm9, ymm9, ymm1                  ; (wx[j], 256 - wx[j])
    lea rdi, [r13 + r10*2]
    xor ecx, ecx
.sm_row:
    movzx eax, byte [r9 + rcx]
    mov edx, 256
    sub edx, eax
    shl edx, 16
    or eax, edx
    vmovd xmm0, eax
    vpbroadcastd ymm0, xmm0                ; (wy[i], 256 - wy[i])
    vpmaddwd ymm0, ymm0, ymm8
    movzx eax, word [rsi + rcx*2]
    vmovd xmm1, eax
    vpbroadcastd ymm1, xmm1
    vpor ymm1, ymm1, ymm13                 ; (LeftCol[i], AboveRow[w - 1])
    vpmaddwd ymm1, ymm1, ymm9
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm0, ymm0, ymm11
    vpsrld ymm0, ymm0, 9
    PACK8 0, 1
    ST8 0
    add rdi, r14
    inc ecx
    cmp ecx, ebp
    jb .sm_row
    add r10d, 8
    cmp r10d, r15d
    jb .sm_chunk
    jmp .done

.path_smooth_v:
    lea r9, [Sm_Weights_Tx_4x4 - 4]
    add r9, rbp                            ; wy
    mov rsi, qword [rsp + IP_LEFTP]
    movzx eax, word [rsi + rbp*2 - 2]
    shl eax, 16
    vmovd xmm14, eax
    vpbroadcastd ymm14, xmm14              ; (0, LeftCol[h - 1])
    BCASTD 11, 128
    xor r10d, r10d
.sv_chunk:
    vpmovzxwd ymm8, [rbx + r10*2]
    vpor ymm8, ymm8, ymm14                 ; (AboveRow[j], LeftCol[h - 1])
    lea rdi, [r13 + r10*2]
    xor ecx, ecx
.sv_row:
    movzx eax, byte [r9 + rcx]
    mov edx, 256
    sub edx, eax
    shl edx, 16
    or eax, edx
    vmovd xmm0, eax
    vpbroadcastd ymm0, xmm0                ; (wy[i], 256 - wy[i])
    vpmaddwd ymm0, ymm0, ymm8
    vpaddd ymm0, ymm0, ymm11
    vpsrld ymm0, ymm0, 8
    PACK8 0, 1
    ST8 0
    add rdi, r14
    inc ecx
    cmp ecx, ebp
    jb .sv_row
    add r10d, 8
    cmp r10d, r15d
    jb .sv_chunk
    jmp .done

.path_smooth_h:
    lea r8, [Sm_Weights_Tx_4x4 - 4]
    add r8, r15                            ; wx
    mov rsi, qword [rsp + IP_LEFTP]
    movzx eax, word [rbx + r15*2 - 2]
    shl eax, 16
    vmovd xmm13, eax
    vpbroadcastd ymm13, xmm13              ; (0, AboveRow[w - 1])
    BCASTD 12, 256 shl 16
    BCASTD 11, 128
    xor r10d, r10d
.sh_chunk:
    vpmovzxbd ymm9, [r8 + r10]
    vpslld ymm1, ymm9, 16
    vpsubd ymm1, ymm12, ymm1
    vpor ymm9, ymm9, ymm1                  ; (wx[j], 256 - wx[j])
    lea rdi, [r13 + r10*2]
    xor ecx, ecx
.sh_row:
    movzx eax, word [rsi + rcx*2]
    vmovd xmm0, eax
    vpbroadcastd ymm0, xmm0
    vpor ymm0, ymm0, ymm13                 ; (LeftCol[i], AboveRow[w - 1])
    vpmaddwd ymm0, ymm0, ymm9
    vpaddd ymm0, ymm0, ymm11
    vpsrld ymm0, ymm0, 8
    PACK8 0, 1
    ST8 0
    add rdi, r14
    inc ecx
    cmp ecx, ebp
    jb .sh_row
    add r10d, 8
    cmp r10d, r15d
    jb .sh_chunk
    jmp .done

; --- PAETH / basic (7.11.2.2) ----------------------------------------------
; pLeft = |A - TL|, pTop = |L - TL|, pTopLeft = |A + L - 2 TL| (all within
; i16); L when pLeft <= pTop and pLeft <= pTopLeft, else A when
; pTop <= pTopLeft, else TL.
.path_paeth:
    vpbroadcastw ymm6, word [rbx - 2]      ; TL
    vpaddw ymm5, ymm6, ymm6                ; 2 TL
    mov rsi, qword [rsp + IP_LEFTP]
    mov rdi, r13
    xor ecx, ecx
.pa_row:
    vpbroadcastw ymm4, word [rsi + rcx*2]  ; L
    vpsubw ymm3, ymm4, ymm6
    vpabsw ymm3, ymm3                      ; pTop
    vpsubw ymm2, ymm4, ymm5                ; L - 2 TL
    xor eax, eax
.pa_col:
    vmovdqu ymm0, [rbx + rax*2]            ; A
    vpaddw ymm1, ymm0, ymm2
    vpabsw ymm1, ymm1                      ; pTopLeft
    vpsubw ymm8, ymm0, ymm6
    vpabsw ymm8, ymm8                      ; pLeft
    vpcmpgtw ymm9, ymm3, ymm1              ; pTop > pTopLeft
    vpblendvb ymm9, ymm0, ymm6, ymm9       ; A or TL
    vpcmpgtw ymm10, ymm8, ymm3
    vpcmpgtw ymm11, ymm8, ymm1
    vpor ymm10, ymm10, ymm11               ; not (pLeft <= pTop, pTopLeft)
    vpblendvb ymm0, ymm4, ymm9, ymm10
    ST16 0
    add eax, 16
    cmp eax, r15d
    jb .pa_col
    add rdi, r14
    inc ecx
    cmp ecx, ebp
    jb .pa_row
    jmp .done

; --- recursive / filter intra (7.11.2.3) -----------------------------------
; One 4x2 block per step in raster order: the seven p samples as broadcast
; pairs (p1, p2), (p3, p4) (one dword load each from the row above),
; (p0, p5), (p6, 0); four pmaddwd with ip_filter_pairs give the eight sums,
; then Round2Signed(sum, 4) (|.| + 8 >> 4 with the sign restored) and the
; clip to 0..(1 << BitDepth) - 1.
.path_filter_intra:
    mov eax, dword [r12 + AV1P_FILTER_INTRA_MODE]
    shl eax, 7
    lea rdx, [ip_filter_pairs]
    add rdx, rax
    vmovdqu ymm12, [rdx]
    vmovdqu ymm13, [rdx + 32]
    vmovdqu ymm14, [rdx + 64]
    vmovdqu ymm15, [rdx + 96]
    BCASTD 11, 8
    vpbroadcastd ymm10, dword [rsp + IP_CLIPMAX]
    vpxor xmm9, xmm9, xmm9
    mov rsi, qword [rsp + IP_LEFTP]
    mov rdi, rbx                           ; row above: AboveRow, then row 2i - 1
    mov r10, r13                           ; row 2i
    xor r8d, r8d                           ; i
.fi_row:
    lea r11, [r10 + r14]                   ; row 2i + 1
    xor r9d, r9d                           ; 4j
.fi_blk:
    vpbroadcastd ymm0, dword [rdi + r9*2]      ; (p1, p2)
    vpbroadcastd ymm1, dword [rdi + r9*2 + 4]  ; (p3, p4)
    test r9d, r9d
    jnz .fi_inner
    movzx edx, word [rsi + r8*4 - 2]       ; p0 = LeftCol[2i - 1]
    movzx eax, word [rsi + r8*4]           ; p5 = LeftCol[2i]
    movzx ecx, word [rsi + r8*4 + 2]       ; p6 = LeftCol[2i + 1]
    jmp .fi_sum
.fi_inner:
    movzx edx, word [rdi + r9*2 - 2]       ; p0
    movzx eax, word [r10 + r9*2 - 2]       ; p5 = pred[2i][4j - 1]
    movzx ecx, word [r11 + r9*2 - 2]       ; p6 = pred[2i + 1][4j - 1]
.fi_sum:
    shl eax, 16
    or eax, edx
    vmovd xmm2, eax
    vpbroadcastd ymm2, xmm2                ; (p0, p5)
    vmovd xmm3, ecx
    vpbroadcastd ymm3, xmm3                ; (p6, 0)
    vpmaddwd ymm0, ymm0, ymm12
    vpmaddwd ymm1, ymm1, ymm13
    vpmaddwd ymm2, ymm2, ymm14
    vpmaddwd ymm3, ymm3, ymm15
    vpaddd ymm0, ymm0, ymm1
    vpaddd ymm2, ymm2, ymm3
    vpaddd ymm0, ymm0, ymm2
    vpabsd ymm1, ymm0
    vpaddd ymm1, ymm1, ymm11
    vpsrld ymm1, ymm1, 4
    vpsignd ymm1, ymm1, ymm0
    vpmaxsd ymm1, ymm1, ymm9
    vpminsd ymm1, ymm1, ymm10
    PACK8 1, 2
    vmovq [r10 + r9*2], xmm1
    vmovhps [r11 + r9*2], xmm1
    add r9d, 4
    cmp r9d, r15d
    jb .fi_blk
    mov rdi, r11
    lea r10, [r11 + r14]
    inc r8d
    lea eax, [r8*2]
    cmp eax, ebp
    jb .fi_row
    jmp .done

    IP_RETURN 1

; ---------------------------------------------------------------------------
; av1_intra_cfl(rdi=&record): 7.11.5 prediction step, scalar.
av1_intra_cfl:
    push rbx
    push r12
    mov r8, qword [rdi + AV1C_DST]
    mov r9, qword [rdi + AV1C_AC]
    mov r10d, dword [rdi + AV1C_STRIDE]
    shl r10, 1
    mov ecx, dword [rdi + AV1C_BITDEPTH]
    mov r11d, 1
    shl r11d, cl
    dec r11d                               ; (1 << BitDepth) - 1
    mov ebx, dword [rdi + AV1C_ALPHA]
    mov r12d, dword [rdi + AV1C_W]
    mov esi, dword [rdi + AV1C_H]
.row:
    xor ecx, ecx
.col:
    mov eax, dword [r9 + rcx*4]
    imul eax, ebx                          ; alpha * (L - lumaAvg)
    test eax, eax
    js .neg
    add eax, 32
    sar eax, 6
    jmp .add
.neg:
    neg eax
    add eax, 32
    sar eax, 6
    neg eax
.add:
    movzx edx, word [r8 + rcx*2]
    add eax, edx
    xor edx, edx
    test eax, eax
    cmovs eax, edx
    cmp eax, r11d
    cmovg eax, r11d
    mov word [r8 + rcx*2], ax
    inc ecx
    cmp ecx, r12d
    jb .col
    add r8, r10
    add r9, 32 * 4
    dec esi
    jnz .row
    pop r12
    pop rbx
    ret

; av1_intra_cfl_avx2(rdi=&record): the same, eight samples per step
; (Round2Signed as |.| + 32 >> 6 with the sign restored by vpsignd).
av1_intra_cfl_avx2:
    mov r8, qword [rdi + AV1C_DST]
    mov r9, qword [rdi + AV1C_AC]
    mov r10d, dword [rdi + AV1C_STRIDE]
    shl r10, 1
    mov ecx, dword [rdi + AV1C_BITDEPTH]
    mov eax, 1
    shl eax, cl
    dec eax
    vmovd xmm5, eax
    vpbroadcastd ymm5, xmm5                ; (1 << BitDepth) - 1
    vpbroadcastd ymm7, dword [rdi + AV1C_ALPHA]
    mov eax, 32
    vmovd xmm6, eax
    vpbroadcastd ymm6, xmm6
    vpxor xmm4, xmm4, xmm4
    mov edx, dword [rdi + AV1C_W]
    mov esi, dword [rdi + AV1C_H]
    cmp edx, 4
    je .w4
.row:
    xor ecx, ecx
.col:
    vpmulld ymm0, ymm7, [r9 + rcx*4]
    vpabsd ymm1, ymm0
    vpaddd ymm1, ymm1, ymm6
    vpsrld ymm1, ymm1, 6
    vpsignd ymm1, ymm1, ymm0
    vpmovzxwd ymm2, [r8 + rcx*2]
    vpaddd ymm1, ymm1, ymm2
    vpmaxsd ymm1, ymm1, ymm4
    vpminsd ymm1, ymm1, ymm5
    vextracti128 xmm2, ymm1, 1
    vpackusdw xmm1, xmm1, xmm2
    vmovdqu [r8 + rcx*2], xmm1
    add ecx, 8
    cmp ecx, edx
    jb .col
    add r8, r10
    add r9, 32 * 4
    dec esi
    jnz .row
    vzeroupper
    ret
.w4:
    vpmulld xmm0, xmm7, [r9]
    vpabsd xmm1, xmm0
    vpaddd xmm1, xmm1, xmm6
    vpsrld xmm1, xmm1, 6
    vpsignd xmm1, xmm1, xmm0
    vpmovzxwd xmm2, qword [r8]
    vpaddd xmm1, xmm1, xmm2
    vpmaxsd xmm1, xmm1, xmm4
    vpminsd xmm1, xmm1, xmm5
    vpackusdw xmm1, xmm1, xmm1
    vmovq [r8], xmm1
    add r8, r10
    add r9, 32 * 4
    dec esi
    jnz .w4
    vzeroupper
    ret

; ---------------------------------------------------------------------------
; av1_intra_cfl_ac(rdi=&record): luma part of 7.11.5, scalar.
av1_intra_cfl_ac:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, qword [r12 + AV1L_LUMA]
    mov r14d, dword [r12 + AV1L_STRIDE]
    shl r14, 1                             ; luma stride (bytes)
    mov r15, qword [r12 + AV1L_OUT]
    xor ebx, ebx                           ; sum of L
    xor r8d, r8d                           ; i
.l_row:
    mov ecx, dword [r12 + AV1L_SUBY]
    mov eax, dword [r12 + AV1L_Y]
    add eax, r8d
    shl eax, cl
    cmp eax, dword [r12 + AV1L_MAX_Y]
    jle .l_y_ok
    mov eax, dword [r12 + AV1L_MAX_Y]
.l_y_ok:
    imul rax, r14
    lea r10, [r13 + rax]                   ; luma row lumaY
    xor r9d, r9d                           ; j
.l_col:
    mov ecx, dword [r12 + AV1L_SUBX]
    mov eax, dword [r12 + AV1L_X]
    add eax, r9d
    shl eax, cl
    cmp eax, dword [r12 + AV1L_MAX_X]
    jle .l_x_ok
    mov eax, dword [r12 + AV1L_MAX_X]
.l_x_ok:
    lea rsi, [r10 + rax*2]                 ; &luma[lumaY][lumaX]
    movzx eax, word [rsi]
    cmp dword [r12 + AV1L_SUBX], 0
    je .l_no_dx
    movzx edx, word [rsi + 2]
    add eax, edx
.l_no_dx:
    cmp dword [r12 + AV1L_SUBY], 0
    je .l_no_dy
    movzx edx, word [rsi + r14]
    add eax, edx
    cmp dword [r12 + AV1L_SUBX], 0
    je .l_no_dy
    movzx edx, word [rsi + r14 + 2]
    add eax, edx
.l_no_dy:
    mov ecx, 3
    sub ecx, dword [r12 + AV1L_SUBX]
    sub ecx, dword [r12 + AV1L_SUBY]
    shl eax, cl                            ; L = t << (3 - subX - subY)
    mov edx, r8d
    shl edx, 5
    add edx, r9d
    mov dword [r15 + rdx*4], eax
    add ebx, eax
    inc r9d
    cmp r9d, dword [r12 + AV1L_W]
    jb .l_col
    inc r8d
    cmp r8d, dword [r12 + AV1L_H]
    jb .l_row
    ; lumaAvg = Round2(sum, log2(w * h))
    bsf ecx, dword [r12 + AV1L_W]
    bsf edx, dword [r12 + AV1L_H]
    add ecx, edx
    mov eax, 1
    shl eax, cl
    shr eax, 1
    add ebx, eax
    shr ebx, cl
    xor r8d, r8d
.s_row:
    mov rdx, r8
    shl rdx, 7                             ; i * 32 * 4
    add rdx, r15
    xor r9d, r9d
.s_col:
    sub dword [rdx + r9*4], ebx
    inc r9d
    cmp r9d, dword [r12 + AV1L_W]
    jb .s_col
    inc r8d
    cmp r8d, dword [r12 + AV1L_H]
    jb .s_row
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; av1_intra_cfl_ac_avx2(rdi=&record): the same.  Per row, the first
; nv = Min(w, Max(0, (max_x >> subX) - x + 1)) columns are unclamped: eight
; (four for w = 4) at a time from contiguous luma (vpmaddwd with words of 1
; sums the horizontal pairs when subX), any remainder one at a time; the
; columns from nv on all read lumaX = max_x and take that one value.
av1_intra_cfl_ac_avx2:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, qword [r12 + AV1L_LUMA]
    mov r14d, dword [r12 + AV1L_STRIDE]
    shl r14, 1                             ; luma stride (bytes)
    mov r15, qword [r12 + AV1L_OUT]
    mov ecx, dword [r12 + AV1L_SUBX]
    mov ebp, dword [r12 + AV1L_MAX_X]
    shr ebp, cl
    sub ebp, dword [r12 + AV1L_X]
    inc ebp                                ; (max_x >> subX) - x + 1
    jns .nv_pos
    xor ebp, ebp
.nv_pos:
    cmp ebp, dword [r12 + AV1L_W]
    jbe .nv_ok
    mov ebp, dword [r12 + AV1L_W]
.nv_ok:                                    ; ebp = nv
    mov eax, 3
    sub eax, ecx
    sub eax, dword [r12 + AV1L_SUBY]
    vmovd xmm15, eax                       ; 3 - subX - subY
    vpcmpeqw ymm13, ymm13, ymm13
    vpsrlw ymm13, ymm13, 15                ; words of 1
    vpxor xmm14, xmm14, xmm14              ; vector part of the sum
    xor ebx, ebx                           ; scalar part of the sum
    xor r8d, r8d                           ; i
.a_row:
    mov ecx, dword [r12 + AV1L_SUBY]
    mov eax, dword [r12 + AV1L_Y]
    add eax, r8d
    shl eax, cl
    cmp eax, dword [r12 + AV1L_MAX_Y]
    jle .a_y_ok
    mov eax, dword [r12 + AV1L_MAX_Y]
.a_y_ok:
    imul rax, r14
    lea r10, [r13 + rax]                   ; luma row lumaY
    mov ecx, dword [r12 + AV1L_SUBX]
    mov eax, dword [r12 + AV1L_X]
    shl eax, cl
    lea r11, [r10 + rax*2]                 ; luma of chroma column x
    lea rsi, [r11 + r14]                   ; the row below it
    mov rdi, r8
    shl rdi, 7
    add rdi, r15                           ; &out[i][0]
    xor r9d, r9d                           ; j
    cmp dword [r12 + AV1L_W], 4
    jne .a_vec
    cmp ebp, 4
    jb .a_scalar
    ; w = 4, all four unclamped
    cmp dword [r12 + AV1L_SUBX], 0
    je .a4_nx
    vmovdqu xmm0, [r11]
    vpmaddwd xmm0, xmm0, xmm13
    cmp dword [r12 + AV1L_SUBY], 0
    je .a4_done
    vmovdqu xmm1, [rsi]
    vpmaddwd xmm1, xmm1, xmm13
    vpaddd xmm0, xmm0, xmm1
    jmp .a4_done
.a4_nx:
    vpmovzxwd xmm0, qword [r11]
    cmp dword [r12 + AV1L_SUBY], 0
    je .a4_done
    vpmovzxwd xmm1, qword [rsi]
    vpaddd xmm0, xmm0, xmm1
.a4_done:
    vpslld xmm0, xmm0, xmm15
    vmovdqu [rdi], xmm0
    vpaddd ymm14, ymm14, ymm0
    mov r9d, 4
    jmp .a_next
.a_vec:
    lea eax, [r9 + 8]
    cmp eax, ebp
    ja .a_scalar
    cmp dword [r12 + AV1L_SUBX], 0
    je .a8_nx
    vmovdqu ymm0, [r11 + r9*4]
    vpmaddwd ymm0, ymm0, ymm13
    cmp dword [r12 + AV1L_SUBY], 0
    je .a8_done
    vmovdqu ymm1, [rsi + r9*4]
    vpmaddwd ymm1, ymm1, ymm13
    vpaddd ymm0, ymm0, ymm1
    jmp .a8_done
.a8_nx:
    vpmovzxwd ymm0, [r11 + r9*2]
    cmp dword [r12 + AV1L_SUBY], 0
    je .a8_done
    vpmovzxwd ymm1, [rsi + r9*2]
    vpaddd ymm0, ymm0, ymm1
.a8_done:
    vpslld ymm0, ymm0, xmm15
    vmovdqu [rdi + r9*4], ymm0
    vpaddd ymm14, ymm14, ymm0
    add r9d, 8
    jmp .a_vec
.a_scalar:                                 ; unclamped columns j < nv one at a time
    cmp r9d, ebp
    jae .a_clamp
    mov ecx, dword [r12 + AV1L_SUBX]
    mov eax, r9d
    shl eax, cl
    lea rsi, [r11 + rax*2]
    call .a_sample
    mov dword [rdi + r9*4], eax
    add ebx, eax
    inc r9d
    jmp .a_scalar
.a_clamp:                                  ; columns nv .. w - 1: lumaX = max_x
    cmp r9d, dword [r12 + AV1L_W]
    jae .a_next
    mov eax, dword [r12 + AV1L_MAX_X]
    lea rsi, [r10 + rax*2]
    call .a_sample
.a_fill:
    mov dword [rdi + r9*4], eax
    add ebx, eax
    inc r9d
    cmp r9d, dword [r12 + AV1L_W]
    jb .a_fill
.a_next:
    inc r8d
    cmp r8d, dword [r12 + AV1L_H]
    jb .a_row
    ; lumaAvg = Round2(sum, log2(w * h))
    vextracti128 xmm1, ymm14, 1
    vpaddd xmm0, xmm14, xmm1
    vpshufd xmm1, xmm0, 0x4E
    vpaddd xmm0, xmm0, xmm1
    vpshufd xmm1, xmm0, 0xB1
    vpaddd xmm0, xmm0, xmm1
    vmovd eax, xmm0
    add ebx, eax
    bsf ecx, dword [r12 + AV1L_W]
    bsf edx, dword [r12 + AV1L_H]
    add ecx, edx
    mov eax, 1
    shl eax, cl
    shr eax, 1
    add ebx, eax
    shr ebx, cl
    vmovd xmm0, ebx
    vpbroadcastd ymm0, xmm0
    mov rdi, r15
    mov r8d, dword [r12 + AV1L_H]
    cmp dword [r12 + AV1L_W], 4
    je .s4
.s_row:
    xor r9d, r9d
.s_col:
    vmovdqu ymm1, [rdi + r9*4]
    vpsubd ymm1, ymm1, ymm0
    vmovdqu [rdi + r9*4], ymm1
    add r9d, 8
    cmp r9d, dword [r12 + AV1L_W]
    jb .s_col
    add rdi, 32 * 4
    dec r8d
    jnz .s_row
    jmp .out
.s4:
    vmovdqu xmm1, [rdi]
    vpsubd xmm1, xmm1, xmm0
    vmovdqu [rdi], xmm1
    add rdi, 32 * 4
    dec r8d
    jnz .s4
.out:
    vzeroupper
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; L of one column: rsi = &luma[lumaY][lumaX], r14 = stride (bytes)
; -> eax = sum of the 1, 2 or 4 samples << (3 - subX - subY).  Clobbers
; ecx, edx.
.a_sample:
    movzx eax, word [rsi]
    cmp dword [r12 + AV1L_SUBX], 0
    je .as_no_dx
    movzx edx, word [rsi + 2]
    add eax, edx
.as_no_dx:
    cmp dword [r12 + AV1L_SUBY], 0
    je .as_no_dy
    movzx edx, word [rsi + r14]
    add eax, edx
    cmp dword [r12 + AV1L_SUBX], 0
    je .as_no_dy
    movzx edx, word [rsi + r14 + 2]
    add eax, edx
.as_no_dy:
    mov ecx, 3
    sub ecx, dword [r12 + AV1L_SUBX]
    sub ecx, dword [r12 + AV1L_SUBY]
    shl eax, cl
    ret
