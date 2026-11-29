; av1_lf.asm - AV1 normative sample filtering kernel (spec 7.14.6).
;
; Pure caller-owned arithmetic: mask decision, narrow filter and wide filter.
; No allocation, no writable module state, no libc.  See av1_lf.inc for the
; record layout, halo requirement and bit-depth convention.

format ELF64
use64

section '.rodata'
include 'lib/media/av1_lf.inc'

; vpshufb control: byte k of a broadcast dword into the word lanes
; 4k .. 4k + 3 (the per-segment parameters of av1_lf_run4_avx2)
lf_lane_groups:
    db 0, 80h, 0, 80h, 0, 80h, 0, 80h, 1, 80h, 1, 80h, 1, 80h, 1, 80h
    db 2, 80h, 2, 80h, 2, 80h, 2, 80h, 3, 80h, 3, 80h, 3, 80h, 3, 80h

public av1_lf_filter_edge
public av1_lf_filter_size
public av1_lf_strength
public av1_lf_plane

section '.text' executable

; Load a cached sample from the local k=-7..6 window into a 32-bit register.
macro L k, dst {
    mov dst, dword [rsp + 92 + (k)*4]
}

; dst = |src1 - src2|, using r11d as scratch.
macro ABSD dst, src1, src2 {
    mov dst, src1
    sub dst, src2
    mov r11d, dst
    sar r11d, 31
    xor dst, r11d
    sub dst, r11d
}

; Record one "value > limit" mask bit into r8d.
macro MASKGT value, limit {
    xor r9d, r9d
    cmp value, limit
    setg r9b
    movzx r9d, r9b
    or r8d, r9d
}

; av1_lf_filter_edge(rdi=&edge) -> eax 0/1
av1_lf_filter_edge:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 192

    test rdi, rdi
    jz .bad
    mov r12, qword [rdi + LF_PLANE_BASE]
    test r12, r12
    jz .bad
    mov r13d, dword [rdi + LF_STRIDE]
    test r13d, r13d
    jz .bad

    mov eax, dword [rdi + LF_DX]
    mov edx, dword [rdi + LF_DY]
    mov ecx, eax
    or ecx, edx
    cmp ecx, 1
    jne .bad

    mov r15d, dword [rdi + LF_BITDEPTH]
    cmp r15d, 8
    je .bd_ok
    cmp r15d, 10
    jne .bad
.bd_ok:
    mov ebx, dword [rdi + LF_FILTER_SIZE]
    cmp ebx, 4
    je .fs_ok
    cmp ebx, 8
    je .fs_ok
    cmp ebx, 16
    jne .bad
.fs_ok:
    mov ebp, dword [rdi + LF_PLANE]
    cmp ebp, 2
    ja .bad

    ; r14 = base + ((y * stride) + x) * 2, pointing at q0.
    mov r14d, dword [rdi + LF_Y]
    mov rax, r13
    imul r14, rax
    mov eax, dword [rdi + LF_X]
    add r14, rax
    shl r14, 1
    add r14, r12

    ; r13 = step in bytes from p to q, i.e. (dy * stride + dx) * 2.
    mov eax, dword [rdi + LF_DY]
    imul eax, r13d
    add eax, dword [rdi + LF_DX]
    shl eax, 1
    movsxd r13, eax

    ; Derived limits and rounding constants.
    mov eax, r15d
    sub eax, 8
    mov dword [rsp + 0], eax        ; shift
    mov ecx, eax
    mov eax, dword [rdi + LF_LIMIT]
    shl eax, cl
    mov dword [rsp + 4], eax        ; limitBd
    mov eax, dword [rdi + LF_BLIMIT]
    shl eax, cl
    mov dword [rsp + 8], eax        ; blimitBd
    mov eax, dword [rdi + LF_THRESH]
    shl eax, cl
    mov dword [rsp + 12], eax       ; threshBd
    mov eax, 0x80
    shl eax, cl
    mov dword [rsp + 28], eax       ; half of the sample range
    mov eax, 1
    shl eax, cl
    mov dword [rsp + 60], eax       ; flat thresholdBd

    mov eax, 1
    mov ecx, r15d
    dec ecx
    shl eax, cl
    mov edx, eax
    dec eax
    mov dword [rsp + 36], eax       ; clamp max
    neg edx
    mov dword [rsp + 32], edx       ; clamp min

    ; Cache the samples this filter reads (k = -n .. n-1 of the p6..q6
    ; window): n = 2 for filterSize 4, 3 (chroma) or 4 (luma) for 8, and 7
    ; for 16.  Reading only these keeps every access inside the transform
    ; blocks on both sides of the edge, so no plane halo is needed.
    mov r8, 2
    cmp ebx, 4
    je .reach_ready
    mov r8, 7
    cmp ebx, 16
    je .reach_ready
    mov r8, 4
    test ebp, ebp
    jz .reach_ready
    mov r8, 3
.reach_ready:
    mov rcx, r8
    neg rcx
.sample_load:
    movsxd r11, ecx
    imul r11, r13
    movzx eax, word [r14 + r11]
    mov dword [rsp + 92 + rcx*4], eax
    inc rcx
    cmp rcx, r8
    jl .sample_load

    ; hevMask = |p1-p0| > threshBd || |q1-q0| > threshBd.
    L -2, eax
    L -1, ecx
    ABSD edx, eax, ecx
    xor r8d, r8d
    MASKGT edx, dword [rsp + 12]
    L 1, eax
    L 0, ecx
    ABSD edx, eax, ecx
    MASKGT edx, dword [rsp + 12]
    mov dword [rsp + 16], r8d

    ; filterLen from filter size and plane.
    mov eax, 4
    cmp ebx, 4
    je .flen_done
    mov eax, 6
    test ebp, ebp
    jnz .flen_done
    mov eax, 8
    cmp ebx, 8
    je .flen_done
    mov eax, 16
.flen_done:
    mov dword [rsp + 20], eax

    ; filterMask: any deviation beyond limit/blimit suppresses filtering.
    xor r8d, r8d
    L -2, eax
    L -1, ecx
    ABSD edx, eax, ecx
    MASKGT edx, dword [rsp + 4]
    L 1, eax
    L 0, ecx
    ABSD edx, eax, ecx
    MASKGT edx, dword [rsp + 4]
    L -1, eax
    L 0, ecx
    ABSD edx, eax, ecx
    shl edx, 1
    L -2, eax
    L 1, ecx
    ABSD edi, eax, ecx
    shr edi, 1
    add edx, edi
    MASKGT edx, dword [rsp + 8]
    cmp dword [rsp + 20], 6
    jl .mask_short
    L -3, eax
    L -2, ecx
    ABSD edx, eax, ecx
    MASKGT edx, dword [rsp + 4]
    L 2, eax
    L 1, ecx
    ABSD edx, eax, ecx
    MASKGT edx, dword [rsp + 4]
.mask_short:
    cmp dword [rsp + 20], 8
    jl .mask_done
    L -4, eax
    L -3, ecx
    ABSD edx, eax, ecx
    MASKGT edx, dword [rsp + 4]
    L 3, eax
    L 2, ecx
    ABSD edx, eax, ecx
    MASKGT edx, dword [rsp + 4]
.mask_done:
    test r8d, r8d
    jnz .ok

    cmp ebx, 4
    je .narrow

    ; flatMask: inner four samples of each side must be flat.
    xor r8d, r8d
    L -2, eax
    L -1, ecx
    ABSD edx, eax, ecx
    MASKGT edx, dword [rsp + 60]
    L 1, eax
    L 0, ecx
    ABSD edx, eax, ecx
    MASKGT edx, dword [rsp + 60]
    L -3, eax
    L -1, ecx
    ABSD edx, eax, ecx
    MASKGT edx, dword [rsp + 60]
    L 2, eax
    L 0, ecx
    ABSD edx, eax, ecx
    MASKGT edx, dword [rsp + 60]
    cmp dword [rsp + 20], 8
    jl .flat_done
    L -4, eax
    L -1, ecx
    ABSD edx, eax, ecx
    MASKGT edx, dword [rsp + 60]
    L 3, eax
    L 0, ecx
    ABSD edx, eax, ecx
    MASKGT edx, dword [rsp + 60]
.flat_done:
    mov eax, r8d
    xor eax, 1
    mov dword [rsp + 24], eax
    test eax, eax
    jz .narrow
    cmp ebx, 8
    je .wide3

    ; flatMask2: outer six samples of each side compared with p0/q0.
    xor r8d, r8d
    L -7, eax
    L -1, ecx
    ABSD edx, eax, ecx
    MASKGT edx, dword [rsp + 60]
    L 6, eax
    L 0, ecx
    ABSD edx, eax, ecx
    MASKGT edx, dword [rsp + 60]
    L -6, eax
    L -1, ecx
    ABSD edx, eax, ecx
    MASKGT edx, dword [rsp + 60]
    L 5, eax
    L 0, ecx
    ABSD edx, eax, ecx
    MASKGT edx, dword [rsp + 60]
    L -5, eax
    L -1, ecx
    ABSD edx, eax, ecx
    MASKGT edx, dword [rsp + 60]
    L 4, eax
    L 0, ecx
    ABSD edx, eax, ecx
    MASKGT edx, dword [rsp + 60]
    test r8d, r8d
    jz .wide4
.wide3:
    mov dword [rsp + 40], 3
    jmp .wide
.wide4:
    mov dword [rsp + 40], 4
    jmp .wide

; ---------------------------------------------------------------------------
; Narrow filter (7.14.6.3).
.narrow:
    mov r8d, dword [rsp + 32]
    mov r9d, dword [rsp + 36]
    L -2, eax
    sub eax, dword [rsp + 28]
    mov dword [rsp + 44], eax       ; ps1
    L -1, eax
    sub eax, dword [rsp + 28]
    mov dword [rsp + 48], eax       ; ps0
    L 0, eax
    sub eax, dword [rsp + 28]
    mov dword [rsp + 52], eax       ; qs0
    L 1, eax
    sub eax, dword [rsp + 28]
    mov dword [rsp + 56], eax       ; qs1

    cmp dword [rsp + 16], 0
    je .filter_zero
    mov eax, dword [rsp + 44]
    sub eax, dword [rsp + 56]
    call lf_clamp
    jmp .filter_ready
.filter_zero:
    xor eax, eax
.filter_ready:
    mov ecx, dword [rsp + 52]
    sub ecx, dword [rsp + 48]
    imul ecx, 3
    add eax, ecx
    call lf_clamp
    mov ebx, eax                    ; filter
    lea eax, [rbx + 4]
    call lf_clamp
    sar eax, 3
    mov r10d, eax                   ; filter1
    lea eax, [rbx + 3]
    call lf_clamp
    sar eax, 3
    mov r11d, eax                   ; filter2

    mov eax, dword [rsp + 52]
    sub eax, r10d
    call lf_clamp
    add eax, dword [rsp + 28]
    mov word [r14], ax              ; q0
    mov eax, dword [rsp + 48]
    add eax, r11d
    call lf_clamp
    add eax, dword [rsp + 28]
    mov rdx, r13
    neg rdx
    mov word [r14 + rdx], ax        ; p0

    cmp dword [rsp + 16], 0
    jne .ok
    lea eax, [r10 + 1]
    call lf_clamp
    sar eax, 1
    mov ebx, eax                    ; Round2(filter1, 1)
    mov eax, dword [rsp + 56]
    sub eax, ebx
    call lf_clamp
    add eax, dword [rsp + 28]
    mov rdx, r13
    mov word [r14 + rdx], ax        ; q1
    mov eax, dword [rsp + 44]
    add eax, ebx
    call lf_clamp
    add eax, dword [rsp + 28]
    imul rdx, r13, -2
    mov word [r14 + rdx], ax        ; p1
    jmp .ok

; ---------------------------------------------------------------------------
; Wide filter (7.14.6.4).
.wide:
    mov ecx, dword [rsp + 40]       ; log2Size
    cmp ecx, 4
    jne .wide_log2_3
    mov r8d, 6
    mov r9d, 1
    jmp .wide_dims
.wide_log2_3:
    test ebp, ebp
    jz .wide_luma_n3
    mov r8d, 2
    mov r9d, 1
    jmp .wide_dims
.wide_luma_n3:
    mov r8d, 3
    xor r9d, r9d
.wide_dims:
    mov ebp, dword [rsp + 40]       ; log2Size; plane no longer needed
    mov r10d, r8d
    neg r10d                        ; i = -n
.wide_outer:
    xor esi, esi                    ; t = 0
    mov edx, r8d
    neg edx                         ; j = -n
.wide_inner:
    mov eax, r10d
    add eax, edx                    ; p = i + j
    mov edi, r8d
    inc edi
    neg edi                         ; -(n+1)
    cmp eax, edi
    cmovl eax, edi
    cmp eax, r8d
    cmovg eax, r8d
    add eax, 7
    mov eax, dword [rsp + 64 + rax*4]
    mov ebx, edx
    mov edi, edx
    sar edi, 31
    xor ebx, edi
    sub ebx, edi                    ; |j|
    cmp ebx, r9d
    setle bl
    movzx ebx, bl
    add ebx, 1                      ; tap 1 or 2
    imul eax, ebx
    add esi, eax
    inc edx
    cmp edx, r8d
    jle .wide_inner

    mov ecx, ebp
    mov eax, 1
    dec ecx
    shl eax, cl
    add esi, eax                    ; t + (1 << (log2-1))
    mov eax, esi
    mov ecx, ebp
    sar eax, cl                     ; Round2(t, log2Size)
    mov ebx, r10d
    add ebx, 6
    mov dword [rsp + 128 + rbx*4], eax
    inc r10d
    cmp r10d, r8d
    jl .wide_outer

    mov r10d, r8d
    neg r10d
.wide_write:
    mov ebx, r10d
    add ebx, 6
    mov edx, dword [rsp + 128 + rbx*4]
    movsxd rax, r10d
    imul rax, r13
    mov word [r14 + rax], dx
    inc r10d
    cmp r10d, r8d
    jl .wide_write

.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, 192
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Clip eax to the [r8d, r9d] range derived for the current bit depth.
lf_clamp:
    cmp eax, r8d
    jge @f
    mov eax, r8d
@@:
    cmp eax, r9d
    jle @f
    mov eax, r9d
@@:
    ret


; ---------------------------------------------------------------------------
; av1_lf_filter_size(edi=txSz, esi=prevTxSz, edx=pass, ecx=plane) -> eax
av1_lf_filter_size:
    mov eax, edi
    cmp eax, LF_TX_SIZES_ALL
    jae .bad
    mov r8d, esi
    cmp r8d, LF_TX_SIZES_ALL
    jae .bad
    cmp edx, 1
    ja .bad
    cmp ecx, 2
    ja .bad
    lea r9, [LF_TX_WIDTH]
    test edx, edx
    jz .widths
    lea r9, [LF_TX_HEIGHT]
.widths:
    movzx r10d, byte [r9 + rax]
    movzx r11d, byte [r9 + r8]
    cmp r10d, r11d
    jbe .min_ok
    mov r10d, r11d
.min_ok:
    mov eax, 16
    test ecx, ecx
    jz .cap
    mov eax, 8
.cap:
    cmp r10d, eax
    jbe .out
    mov r10d, eax
.out:
    mov eax, r10d
    ret
.bad:
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
; av1_lf_strength(rdi=&record) -> eax 0/1
av1_lf_strength:
    push rbx
    push r12
    push r13
    push r14
    push r15
    test rdi, rdi
    jz .bad
    mov rbx, rdi
    cmp dword [rbx + LFS_SEGMENT], 7
    ja .bad
    cmp dword [rbx + LFS_REF], 7
    ja .bad
    cmp dword [rbx + LFS_MODE], 25
    ja .bad
    cmp dword [rbx + LFS_PLANE], 2
    ja .bad
    cmp dword [rbx + LFS_PASS], 1
    ja .bad
    cmp dword [rbx + LFS_SHARP], 7
    ja .bad
    cmp qword [rbx + LFS_OUT_LVL], 0
    je .bad
    cmp qword [rbx + LFS_OUT_LIMIT], 0
    je .bad
    cmp qword [rbx + LFS_OUT_BLIMIT], 0
    je .bad
    cmp qword [rbx + LFS_OUT_THRESH], 0
    je .bad
    cmp dword [rbx + LFS_DELTA_EN], 0
    je .seg_ptr
    cmp dword [rbx + LFS_DELTA_EN], 1
    ja .bad
.seg_ptr:
    cmp dword [rbx + LFS_SEG_EN], 0
    je .params_ok
    cmp dword [rbx + LFS_SEG_EN], 1
    ja .bad
    cmp qword [rbx + LFS_FEAT_EN], 0
    je .bad
    cmp qword [rbx + LFS_FEAT_VAL], 0
    je .bad
.params_ok:

    ; i = plane ? plane + 1 : pass
    mov r13d, dword [rbx + LFS_PLANE]
    test r13d, r13d
    jz .pass_index
    inc r13d
    jmp .i_ready
.pass_index:
    mov r13d, dword [rbx + LFS_PASS]
.i_ready:
    mov eax, dword [rbx + LFS_LEVEL0 + r13*4]
    add eax, dword [rbx + LFS_DELTA_LF]
    call clip_level
    mov r12d, eax

    cmp dword [rbx + LFS_SEG_EN], 0
    je .seg_done
    mov ecx, dword [rbx + LFS_SEGMENT]
    shl ecx, 3
    add ecx, LF_SEG_ALT_LF_Y_V
    add ecx, r13d
    mov rax, qword [rbx + LFS_FEAT_EN]
    cmp dword [rax + rcx*4], 0
    je .seg_done
    mov rax, qword [rbx + LFS_FEAT_VAL]
    mov eax, dword [rax + rcx*4]
    add eax, r12d
    call clip_level
    mov r12d, eax
.seg_done:

    cmp dword [rbx + LFS_DELTA_EN], 0
    je .no_delta
    mov r14d, r12d
    shr r14d, 5
    mov eax, dword [rbx + LFS_REF]
    mov ecx, r14d
    test eax, eax
    jnz .inter_delta
    mov edx, dword [rbx + LFS_REF_DELTA0]
    shl edx, cl
    add r12d, edx
    jmp .clip_delta
.inter_delta:
    mov edx, dword [rbx + LFS_REF_DELTA0 + rax*4]
    shl edx, cl
    add r12d, edx
    mov eax, dword [rbx + LFS_MODE]
    xor edx, edx
    cmp eax, LF_NEARESTMV
    jb .mode_ready
    cmp eax, LF_GLOBALMV
    je .mode_ready
    cmp eax, LF_GLOBAL_GLOBALMV
    je .mode_ready
    mov edx, 1
.mode_ready:
    mov eax, dword [rbx + LFS_MODE_DELTA0 + rdx*4]
    mov ecx, r14d
    shl eax, cl
    add r12d, eax
.clip_delta:
    mov eax, r12d
    call clip_level
    mov r12d, eax
.no_delta:

    ; shift from sharpness.
    mov eax, dword [rbx + LFS_SHARP]
    xor r14d, r14d
    cmp eax, 4
    jbe .not_gt4
    mov r14d, 2
    jmp .shift_ready
.not_gt4:
    test eax, eax
    jz .shift_ready
    mov r14d, 1
.shift_ready:
    mov ecx, r14d
    mov edx, r12d
    shr edx, cl
    mov eax, dword [rbx + LFS_SHARP]
    test eax, eax
    jz .limit_plain
    mov ecx, 9
    sub ecx, eax
    cmp edx, 1
    jge .limit_lo
    mov edx, 1
.limit_lo:
    cmp edx, ecx
    jle .limit_ready
    mov edx, ecx
    jmp .limit_ready
.limit_plain:
    cmp edx, 1
    jge .limit_ready
    mov edx, 1
.limit_ready:
    ; blimit = 2*(lvl+2) + limit; thresh = lvl >> 4.
    mov eax, r12d
    add eax, 2
    shl eax, 1
    add eax, edx
    mov r15d, eax
    mov eax, r12d
    shr eax, 4
    mov rcx, qword [rbx + LFS_OUT_LVL]
    mov dword [rcx], r12d
    mov rcx, qword [rbx + LFS_OUT_LIMIT]
    mov dword [rcx], edx
    mov rcx, qword [rbx + LFS_OUT_BLIMIT]
    mov dword [rcx], r15d
    mov rcx, qword [rbx + LFS_OUT_THRESH]
    mov dword [rcx], eax
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; eax = Clip3(0, 63, eax)
clip_level:
    test eax, eax
    jns @f
    xor eax, eax
@@:
    cmp eax, AV1_LF_MAX_LEVEL
    jle @f
    mov eax, AV1_LF_MAX_LEVEL
@@:
    ret


; ---------------------------------------------------------------------------
; av1_lf_plane(rdi=&record) -> eax 0/1
av1_lf_plane:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 368
    test rdi, rdi
    jz .bad
    mov rbx, rdi
    mov qword [rsp + 320], rdi
    mov eax, dword [rbx + LFP_BITDEPTH]
    cmp eax, 8
    je .bd_ok
    cmp eax, 10
    jne .bad
.bd_ok:
    mov eax, dword [rbx + LFP_PASS]
    cmp eax, 1
    ja .bad
    mov eax, dword [rbx + LFP_PLANE]
    cmp eax, 2
    ja .bad
    mov eax, dword [rbx + LFP_SUBX]
    cmp eax, 1
    ja .bad
    mov eax, dword [rbx + LFP_SUBY]
    cmp eax, 1
    ja .bad
    cmp qword [rbx + LFP_BASE], 0
    je .bad
    cmp dword [rbx + LFP_STRIDE], 0
    je .bad
    cmp qword [rbx + LFP_BLK_W], 0
    je .bad
    cmp qword [rbx + LFP_BLK_H], 0
    je .bad
    cmp qword [rbx + LFP_SKIPS], 0
    je .bad
    cmp qword [rbx + LFP_REFS], 0
    je .bad
    cmp qword [rbx + LFP_MODES], 0
    je .bad
    cmp qword [rbx + LFP_SEGS], 0
    je .bad
    cmp qword [rbx + LFP_DLF], 0
    je .bad
    cmp qword [rbx + LFP_TXSZ], 0
    je .bad
    cmp dword [rbx + LFP_TXSTRIDE], 0
    je .bad
    mov eax, dword [rbx + LFP_MICOLS]
    test eax, eax
    jz .bad
    mov eax, dword [rbx + LFP_MIROWS]
    test eax, eax
    jz .bad
    mov eax, dword [rbx + LFP_PW]
    test eax, eax
    jz .bad
    mov eax, dword [rbx + LFP_PH]
    test eax, eax
    jz .bad

    ; Direction and steps.
    mov eax, dword [rbx + LFP_PASS]
    test eax, eax
    jz .vertical
    mov dword [rsp + 224], 0       ; dx
    mov dword [rsp + 228], 1       ; dy
    jmp .steps
.vertical:
    mov dword [rsp + 224], 1
    mov dword [rsp + 228], 0
.steps:
    mov ecx, dword [rbx + LFP_SUBX]
    mov eax, 1
    shl eax, cl
    mov dword [rsp + 288], eax     ; subX shift result
    mov ecx, dword [rbx + LFP_SUBY]
    mov eax, 1
    shl eax, cl
    mov dword [rsp + 292], eax
    ; row/col steps: 1 unless chroma.
    mov eax, 1
    cmp dword [rbx + LFP_PLANE], 0
    je .rowstep
    mov eax, dword [rsp + 292]
.rowstep:
    mov dword [rsp + 296], eax     ; rowStep
    mov eax, 1
    cmp dword [rbx + LFP_PLANE], 0
    je .colstep
    mov eax, dword [rsp + 288]
.colstep:
    mov dword [rsp + 300], eax     ; colStep

    xor r12d, r12d                  ; row
.row_loop:
    cmp r12d, dword [rbx + LFP_MIROWS]
    jae .ok
    xor r13d, r13d                  ; col
.col_loop:
    cmp r13d, dword [rbx + LFP_MICOLS]
    jae .next_row

    ; x = col*4, y = row*4
    mov eax, r13d
    shl eax, 2
    mov dword [rsp + 312], eax      ; x
    mov eax, r12d
    shl eax, 2
    mov dword [rsp + 316], eax      ; y
    mov eax, dword [rsp + 312]
    cmp eax, dword [rbx + LFP_FRAME_W]
    jae .next_col
    mov eax, dword [rsp + 316]
    cmp eax, dword [rbx + LFP_FRAME_H]
    jae .next_col
    cmp dword [rbx + LFP_PASS], 0
    jne .edge_y
    cmp dword [rsp + 312], 0
    je .next_col
    jmp .on_screen
.edge_y:
    cmp dword [rsp + 316], 0
    je .next_col
.on_screen:

    ; rr = row | subY, cc = col | subX
    mov eax, r12d
    or eax, dword [rbx + LFP_SUBY]
    mov r14d, eax                   ; rr
    mov eax, r13d
    or eax, dword [rbx + LFP_SUBX]
    mov r15d, eax                   ; cc
    ; xP = x >> subX, yP = y >> subY
    mov eax, dword [rsp + 312]
    mov ecx, dword [rbx + LFP_SUBX]
    shr eax, cl
    mov dword [rsp + 240], eax
    mov eax, dword [rsp + 316]
    mov ecx, dword [rbx + LFP_SUBY]
    shr eax, cl
    mov dword [rsp + 244], eax
    ; prevRow = row - dy*(1<<subY), prevCol = col - dx*(1<<subX)
    mov eax, dword [rsp + 228]
    imul eax, dword [rsp + 292]
    mov ecx, r12d
    sub ecx, eax
    mov dword [rsp + 232], ecx
    mov eax, dword [rsp + 224]
    imul eax, dword [rsp + 288]
    mov ecx, r13d
    sub ecx, eax
    mov dword [rsp + 236], ecx
    test ecx, ecx
    js .err_pcol
    mov eax, dword [rsp + 232]
    test eax, eax
    js .err_prow

    ; Plane grid indices.
    mov eax, r14d
    mov ecx, dword [rbx + LFP_SUBY]
    shr eax, cl
    mov dword [rsp + 280], eax      ; pgRow
    mov eax, r15d
    mov ecx, dword [rbx + LFP_SUBX]
    shr eax, cl
    mov dword [rsp + 284], eax      ; pgCol
    ; blk_w/blk_h
    mov eax, dword [rsp + 280]
    imul eax, dword [rbx + LFP_PW]
    add eax, dword [rsp + 284]
    mov r10, qword [rbx + LFP_BLK_W]
    movzx ecx, word [r10 + rax*2]
    mov dword [rsp + 248], ecx
    mov r10, qword [rbx + LFP_BLK_H]
    movzx ecx, word [r10 + rax*2]
    mov dword [rsp + 252], ecx
    test ecx, ecx
    jz .err_blk
    cmp dword [rsp + 248], 0
    je .err_blk
    ; tx sizes
    mov eax, dword [rsp + 280]
    imul eax, dword [rbx + LFP_TXSTRIDE]
    add eax, dword [rsp + 284]
    mov r10, qword [rbx + LFP_TXSZ]
    movzx ecx, byte [r10 + rax]
    cmp ecx, LF_TX_SIZES_ALL
    jae .err_tx
    mov dword [rsp + 256], ecx
    ; prev plane grid
    mov eax, dword [rsp + 232]
    mov ecx, dword [rbx + LFP_SUBY]
    shr eax, cl
    imul eax, dword [rbx + LFP_TXSTRIDE]
    mov ecx, dword [rsp + 236]
    mov edx, dword [rbx + LFP_SUBX]
    push rcx
    mov ecx, edx
    pop rdx
    shr edx, cl
    add eax, edx
    mov r10, qword [rbx + LFP_TXSZ]
    movzx ecx, byte [r10 + rax]
    cmp ecx, LF_TX_SIZES_ALL
    jae .err_tx
    mov dword [rsp + 260], ecx

    ; isTxEdge
    mov eax, dword [rsp + 256]
    lea r10, [LF_TX_WIDTH]
    cmp dword [rbx + LFP_PASS], 0
    je .txw
    lea r10, [LF_TX_HEIGHT]
.txw:
    movzx ecx, byte [r10 + rax]
    dec ecx
    mov eax, dword [rsp + 240]
    cmp dword [rbx + LFP_PASS], 0
    je .tx_test
    mov eax, dword [rsp + 244]
.tx_test:
    test eax, ecx
    jnz .next_col
    ; isBlockEdge
    mov ecx, dword [rsp + 248]
    cmp dword [rbx + LFP_PASS], 0
    je .be_test
    mov ecx, dword [rsp + 252]
.be_test:
    dec ecx
    test eax, ecx
    setz dl
    movzx edx, dl
    mov dword [rsp + 264], edx      ; isBlockEdge
    ; skip and intra
    mov eax, r14d
    imul eax, dword [rbx + LFP_MICOLS]
    add eax, r15d
    mov r10, qword [rbx + LFP_SKIPS]
    movzx ecx, byte [r10 + rax]
    mov r10, qword [rbx + LFP_REFS]
    movzx edx, byte [r10 + rax]
    test edx, edx
    setz r8b
    movzx r8d, r8b                  ; isIntra
    mov r9d, 1
    cmp dword [rsp + 264], 0
    jne .apply_ready
    test ecx, ecx
    jz .apply_ready
    test r8d, r8d
    jnz .apply_ready
    xor r9d, r9d
.apply_ready:
    mov dword [rsp + 268], r9d

    ; filter size
    mov edi, dword [rsp + 256]
    mov esi, dword [rsp + 260]
    mov edx, dword [rbx + LFP_PASS]
    mov ecx, dword [rbx + LFP_PLANE]
    call av1_lf_filter_size
    test eax, eax
    jz .err_fs
    mov dword [rsp + 272], eax      ; fs

    ; strength for current cell
    lea rdi, [rsp + 0]
    mov rsi, rbx
    mov edx, r14d
    mov ecx, r15d
    mov r8d, dword [rbx + LFP_PLANE]
    mov r9d, dword [rbx + LFP_PASS]
    call build_strength
    test eax, eax
    jnz .err_str
    mov eax, dword [rsp + LFS_VAL_LVL]
    test eax, eax
    jnz .have_strength
    ; retry at the previous MI block
    lea rdi, [rsp + 0]
    mov rsi, rbx
    mov edx, dword [rsp + 232]
    mov ecx, dword [rsp + 236]
    mov r8d, dword [rbx + LFP_PLANE]
    mov r9d, dword [rbx + LFP_PASS]
    call build_strength
    test eax, eax
    jnz .err_str
    mov eax, dword [rsp + LFS_VAL_LVL]
.have_strength:
    test eax, eax
    jz .next_col
    cmp dword [rsp + 268], 0
    je .next_col

    ; Filter the four samples along the boundary.
    xor ebp, ebp
.sample_loop:
    cmp ebp, 4
    jae .next_col
    mov rax, qword [rbx + LFP_BASE]
    mov qword [rsp + 160 + LF_PLANE_BASE], rax
    mov eax, dword [rbx + LFP_STRIDE]
    mov dword [rsp + 160 + LF_STRIDE], eax
    mov eax, dword [rsp + 240]
    mov edx, ebp
    imul edx, dword [rsp + 228]
    add eax, edx
    mov dword [rsp + 160 + LF_X], eax
    mov eax, dword [rsp + 244]
    mov edx, ebp
    imul edx, dword [rsp + 224]
    add eax, edx
    mov dword [rsp + 160 + LF_Y], eax
    mov eax, dword [rsp + 224]
    mov dword [rsp + 160 + LF_DX], eax
    mov eax, dword [rsp + 228]
    mov dword [rsp + 160 + LF_DY], eax
    mov eax, dword [rbx + LFP_PLANE]
    mov dword [rsp + 160 + LF_PLANE], eax
    mov eax, dword [rbx + LFP_BITDEPTH]
    mov dword [rsp + 160 + LF_BITDEPTH], eax
    mov eax, dword [rsp + 272]
    mov dword [rsp + 160 + LF_FILTER_SIZE], eax
    mov eax, dword [rsp + LFS_VAL_LIMIT]
    mov dword [rsp + 160 + LF_LIMIT], eax
    mov eax, dword [rsp + LFS_VAL_BLIMIT]
    mov dword [rsp + 160 + LF_BLIMIT], eax
    mov eax, dword [rsp + LFS_VAL_THRESH]
    mov dword [rsp + 160 + LF_THRESH], eax
    lea rdi, [rsp + 160]
    call av1_lf_filter_edge
    test eax, eax
    jnz .err_edge
    inc ebp
    jmp .sample_loop

.next_col:
    add r13d, dword [rsp + 300]
    jmp .col_loop
.next_row:
    add r12d, dword [rsp + 296]
    jmp .row_loop
.ok:
    xor eax, eax
    jmp .out
.err_pcol:
    mov dword [rbx + LFP_ERR], 7
    jmp .bad
.err_prow:
    mov dword [rbx + LFP_ERR], 8
    jmp .bad
.err_blk:
    mov dword [rbx + LFP_ERR], 2
    jmp .bad
.err_tx:
    mov dword [rbx + LFP_ERR], 3
    jmp .bad
.err_fs:
    mov dword [rbx + LFP_ERR], 4
    jmp .bad
.err_str:
    mov dword [rbx + LFP_ERR], 5
    jmp .bad
.err_edge:
    mov dword [rbx + LFP_ERR], 6
    jmp .bad
.bad:
    mov eax, 1
.out:
    add rsp, 368
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; build_strength(rdi=&lfs, rsi=record, edx=rr, ecx=cc, r8d=plane, r9d=pass)
; Fills the strength record from the side arrays and calls av1_lf_strength.
build_strength:
    push rbx
    push rbp
    push r12
    mov rbx, rdi
    mov rbp, rsi
    mov r12d, edx                   ; rr
    imul r12d, dword [rbp + LFP_MICOLS]
    add r12d, ecx                   ; cell index
    mov rax, qword [rbp + LFP_SEGS]
    movzx eax, byte [rax + r12]
    mov dword [rbx + LFS_SEGMENT], eax
    mov rax, qword [rbp + LFP_REFS]
    movzx eax, byte [rax + r12]
    mov dword [rbx + LFS_REF], eax
    mov rax, qword [rbp + LFP_MODES]
    movzx eax, byte [rax + r12]
    mov dword [rbx + LFS_MODE], eax
    ; delta LF index
    mov eax, dword [rbp + LFP_DLF_MULTI]
    test eax, eax
    jz .dlf_zero
    mov eax, r8d
    test eax, eax
    jz .dlf_pass
    inc eax
    jmp .dlf_idx
.dlf_pass:
    mov eax, r9d
    jmp .dlf_idx
.dlf_zero:
    xor eax, eax
.dlf_idx:
    mov ecx, r12d
    shl ecx, 2
    add ecx, eax
    mov rax, qword [rbp + LFP_DLF]
    movsx eax, byte [rax + rcx]
    mov dword [rbx + LFS_DELTA_LF], eax
    ; plane/pass
    mov dword [rbx + LFS_PLANE], r8d
    mov dword [rbx + LFS_PASS], r9d
    ; copy levels and parameters
    mov eax, dword [rbp + LFP_LEVELS + 0]
    mov dword [rbx + LFS_LEVEL0], eax
    mov eax, dword [rbp + LFP_LEVELS + 4]
    mov dword [rbx + LFS_LEVEL1], eax
    mov eax, dword [rbp + LFP_LEVELS + 8]
    mov dword [rbx + LFS_LEVEL2], eax
    mov eax, dword [rbp + LFP_LEVELS + 12]
    mov dword [rbx + LFS_LEVEL3], eax
    mov eax, dword [rbp + LFP_SHARP]
    mov dword [rbx + LFS_SHARP], eax
    mov eax, dword [rbp + LFP_DELTA_EN]
    mov dword [rbx + LFS_DELTA_EN], eax
    mov rax, qword [rbp + LFP_REF_DELTAS]
    test rax, rax
    jz .refdelts_done
    mov ecx, 0
.refdelts:
    mov edx, dword [rax + rcx*4]
    mov dword [rbx + LFS_REF_DELTA0 + rcx*4], edx
    inc ecx
    cmp ecx, 8
    jl .refdelts
.refdelts_done:
    mov rax, qword [rbp + LFP_MODE_DELTAS]
    test rax, rax
    jz .modedelts_done
    mov edx, dword [rax]
    mov dword [rbx + LFS_MODE_DELTA0], edx
    mov edx, dword [rax + 4]
    mov dword [rbx + LFS_MODE_DELTA1], edx
.modedelts_done:
    mov eax, dword [rbp + LFP_SEG_EN]
    mov dword [rbx + LFS_SEG_EN], eax
    mov rax, qword [rbp + LFP_FEAT_EN]
    mov qword [rbx + LFS_FEAT_EN], rax
    mov rax, qword [rbp + LFP_FEAT_VAL]
    mov qword [rbx + LFS_FEAT_VAL], rax
    lea rax, [rbx + LFS_VAL_LVL]
    mov qword [rbx + LFS_OUT_LVL], rax
    lea rax, [rbx + LFS_VAL_LIMIT]
    mov qword [rbx + LFS_OUT_LIMIT], rax
    lea rax, [rbx + LFS_VAL_BLIMIT]
    mov qword [rbx + LFS_OUT_BLIMIT], rax
    lea rax, [rbx + LFS_VAL_THRESH]
    mov qword [rbx + LFS_OUT_THRESH], rax
    mov rdi, rbx
    call av1_lf_strength
    pop r12
    pop rbp
    pop rbx
    ret

; ===========================================================================
; Edge-run kernels: av1_lf_run4(rdi = &run) and av1_lf_run4_avx2(rdi = &run)
; -> eax 0 / 1 filter LFR_COUNT (1..4) consecutive edge segments of one
; pass: segment k is the MI_SIZE (4) sample lines of one MI column (row) of
; an edge, each with its own filter size (LFR_FSIZE[k], 0 = not filtered)
; and strength (LFR_LIMIT / LFR_BLIMIT / LFR_THRESH[k], 7.14.4-7.14.5), so
; one call covers 16 lines.  Horizontal edges (LFR_VERT = 0): segment k is
; columns 4k .. 4k + 3 right of LFR_BASE (q0 of line 0); vertical edges
; (LFR_VERT = 1): rows 4k .. 4k + 3 below it.  The record is read only.
;
; av1_lf_run4 is the spec transcription (av1_lf_filter_edge per line).  The
; AVX2 kernel is dav1d's loop filter layout (src/x86/loopfilter16_avx2.asm):
; the 16 lines are the 16 i16 lanes of ymm registers, per-lane filter-size
; masks and per-lane limits (each segment's values broadcast to its 4
; lanes) select between the unchanged samples, the narrow filter (7.14.6.3)
; and the wide filters (7.14.6.4, generated at assembly time from the spec's
; tap loop), so every lane gets exactly the scalar result.  i16 lanes are
; exact for BitDepth <= 10: |sample differences| <= 1023, the narrow filter
; works on samples centred in [-512, 511], and a wide filter sum is at most
; 16 * 1023 + 8 < 2^15.  Vertical edges load the 16 rows and transpose them
; with two in-lane 8x8 word transposes (row i in the low and row i + 8 in
; the high 128-bit lane).  The kernel reads, and rewrites unchanged, the
; reach of the largest size in the run: rows (columns) q0 - 2 .. q0 + 1 for
; size 4, q0 - 4 .. q0 + 3 for 8 and q0 - 8 .. q0 + 7 (vertical) or
; q0 - 7 .. q0 + 6 (horizontal) for 16, which lie inside the two transform
; blocks of an edge of that size; along the edge, a vertical run touches only
; the rows of its LFR_COUNT segments and a horizontal run the 16 columns
; from q0 (the caller's plane padding covers columns past the last
; segment).
; ===========================================================================

public av1_lf_run4
public av1_lf_run4_avx2

av1_lf_run4:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    sub rsp, LF_SIZE
    mov rbx, rdi
    mov r12d, [rbx + LFR_COUNT]         ; segments past the count: size 0
.past:
    cmp r12d, 4
    jae .counted
    cmp byte [rbx + LFR_FSIZE + r12], 0
    jne .bad
    inc r12d
    jmp .past
.counted:
    xor r12d, r12d                      ; segment
.seg:
    cmp r12d, [rbx + LFR_COUNT]
    jae .ok
    movzx eax, byte [rbx + LFR_FSIZE + r12]
    test eax, eax
    jz .next
    mov [rsp + LF_FILTER_SIZE], eax
    mov rax, [rbx + LFR_BASE]
    mov [rsp + LF_PLANE_BASE], rax
    mov eax, [rbx + LFR_STRIDE]
    mov [rsp + LF_STRIDE], eax
    mov eax, [rbx + LFR_PLANE]
    mov [rsp + LF_PLANE], eax
    mov eax, [rbx + LFR_BITDEPTH]
    mov [rsp + LF_BITDEPTH], eax
    movzx eax, byte [rbx + LFR_LIMIT + r12]
    mov [rsp + LF_LIMIT], eax
    movzx eax, byte [rbx + LFR_BLIMIT + r12]
    mov [rsp + LF_BLIMIT], eax
    movzx eax, byte [rbx + LFR_THRESH + r12]
    mov [rsp + LF_THRESH], eax
    ; dx = 1 for vertical edges; line i of the segment at (4k + i) along it
    mov eax, [rbx + LFR_VERT]
    mov [rsp + LF_DX], eax
    xor eax, 1
    mov [rsp + LF_DY], eax
    lea r13d, [r12 * 4]                 ; first line
    lea r14d, [r13 + 4]
.line:
    xor eax, eax
    xor ecx, ecx
    cmp dword [rbx + LFR_VERT], 0
    je .along_x
    mov ecx, r13d
    jmp .pos
.along_x:
    mov eax, r13d
.pos:
    mov [rsp + LF_X], eax
    mov [rsp + LF_Y], ecx
    mov rdi, rsp
    call av1_lf_filter_edge
    test eax, eax
    jnz .out
    inc r13d
    cmp r13d, r14d
    jb .line
.next:
    inc r12d
    jmp .seg
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    add rsp, LF_SIZE
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; frame of the AVX2 kernel (rsp 32-aligned); sample areas hold S[k],
; k = -8 .. 7, at (k + 8) * 32, 16 i16 lanes
R_S      = 0            ; samples
R_N      = 512          ; narrow filter outputs
R_W3     = 1024         ; wide filter (log2Size 3) outputs
R_W4     = 1536         ; wide filter (log2Size 4) outputs
R_ROWS   = 2048         ; vertical runs: the 16 rows, 16 words each
R_M8     = 2560         ; lanes of size >= 8
R_M16    = 2592         ; lanes of size 16
R_M4     = 2624         ; lanes taking the log2Size 4 wide filter
R_SIZE   = 2656

; ymm dst = |S[a] - S[b]|
macro R_AD dst, a, b {
    vmovdqa dst, [rsp + R_S + ((a) + 8) * 32]
    vpsubw  dst, dst, [rsp + R_S + ((b) + 8) * 32]
    vpabsw  dst, dst
}

; Wide filter outputs i = -n .. n - 1 into area dst (7.14.6.4): Round2 of
; sum_j (|j| <= m ? 2 : 1) * F[Clip3(-(n + 1), n, i + j)], j = -n .. n.
macro R_WIDE n, m, lg, dst {
    local i, j, p
    i = -(n)
    repeat 2 * (n)
        vpxor   ymm0, ymm0, ymm0
        j = -(n)
        repeat 2 * (n) + 1
            p = i + j
            if p < -((n) + 1)
                p = -((n) + 1)
            end if
            if p > (n)
                p = n
            end if
            vpaddw  ymm0, ymm0, [rsp + R_S + ((p) + 8) * 32]
            if j * j <= (m) * (m)
                vpaddw  ymm0, ymm0, [rsp + R_S + ((p) + 8) * 32]
            end if
            j = j + 1
        end repeat
        if lg = 3
            vpaddw  ymm0, ymm0, ymm14
        else
            vpaddw  ymm0, ymm0, ymm15
        end if
        vpsrlw  ymm0, ymm0, lg
        vmovdqa [rsp + dst + (i + 8) * 32], ymm0
        i = i + 1
    end repeat
}

; Blend into S[k]: mask register msk (all-ones lanes) takes area src[k].
macro R_TAKE msk, src, klo, khi {
    local k
    k = klo
    repeat (khi) - (klo) + 1
        vmovdqa ymm0, [rsp + R_S + ((k) + 8) * 32]
        vpblendvb ymm0, ymm0, [rsp + src + (k + 8) * 32], msk
        vmovdqa [rsp + R_S + ((k) + 8) * 32], ymm0
        k = k + 1
    end repeat
}

; In-lane 8x8 word transpose of the eight ymm vectors at [rsp + src +
; i * sstep] into [rsp + dst + i * dstep] (row i <-> column i in each
; 128-bit lane).  Clobbers ymm0-15.
macro R_T8 src, sstep, dst, dstep {
    vmovdqa ymm0, [rsp + (src)]
    vmovdqa ymm1, [rsp + (src) + (sstep)]
    vmovdqa ymm2, [rsp + (src) + 2 * (sstep)]
    vmovdqa ymm3, [rsp + (src) + 3 * (sstep)]
    vmovdqa ymm4, [rsp + (src) + 4 * (sstep)]
    vmovdqa ymm5, [rsp + (src) + 5 * (sstep)]
    vmovdqa ymm6, [rsp + (src) + 6 * (sstep)]
    vmovdqa ymm7, [rsp + (src) + 7 * (sstep)]
    vpunpcklwd ymm8, ymm0, ymm1
    vpunpckhwd ymm9, ymm0, ymm1
    vpunpcklwd ymm10, ymm2, ymm3
    vpunpckhwd ymm11, ymm2, ymm3
    vpunpcklwd ymm12, ymm4, ymm5
    vpunpckhwd ymm13, ymm4, ymm5
    vpunpcklwd ymm14, ymm6, ymm7
    vpunpckhwd ymm15, ymm6, ymm7
    vpunpckldq ymm0, ymm8, ymm10
    vpunpckhdq ymm1, ymm8, ymm10
    vpunpckldq ymm2, ymm9, ymm11
    vpunpckhdq ymm3, ymm9, ymm11
    vpunpckldq ymm4, ymm12, ymm14
    vpunpckhdq ymm5, ymm12, ymm14
    vpunpckldq ymm6, ymm13, ymm15
    vpunpckhdq ymm7, ymm13, ymm15
    vpunpcklqdq ymm8, ymm0, ymm4
    vpunpckhqdq ymm9, ymm0, ymm4
    vpunpcklqdq ymm10, ymm1, ymm5
    vpunpckhqdq ymm11, ymm1, ymm5
    vpunpcklqdq ymm12, ymm2, ymm6
    vpunpckhqdq ymm13, ymm2, ymm6
    vpunpcklqdq ymm14, ymm3, ymm7
    vpunpckhqdq ymm15, ymm3, ymm7
    vmovdqa [rsp + (dst)], ymm8
    vmovdqa [rsp + (dst) + (dstep)], ymm9
    vmovdqa [rsp + (dst) + 2 * (dstep)], ymm10
    vmovdqa [rsp + (dst) + 3 * (dstep)], ymm11
    vmovdqa [rsp + (dst) + 4 * (dstep)], ymm12
    vmovdqa [rsp + (dst) + 5 * (dstep)], ymm13
    vmovdqa [rsp + (dst) + 6 * (dstep)], ymm14
    vmovdqa [rsp + (dst) + 7 * (dstep)], ymm15
}

; Staged vertical rows: R_ROWS holds rows r = 0 .. 15 as "row r & 7 in lane
; r >> 3" ymm vectors (row r at R_ROWS + (r & 7) * 64 + (r >> 3) * 16 for
; the 8-column half h = 0 / 1 at + h * 32): vector i of half h (i = 0..7)
; is [R_ROWS + i * 64 + h * 32].
R_RV = 64

; ymm dst = the four bytes at [rdi + field] widened to words, byte k in
; lanes 4k .. 4k + 3 (ymm3 holds the lane-group shuffle).
macro R_GROUPS dst, field {
    vpbroadcastd dst, [rdi + field]
    vpshufb dst, dst, ymm3
}

av1_lf_run4_avx2:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbp, rsp
    and rsp, -32
    sub rsp, R_SIZE
    ; the checks of av1_lf_run4: sizes, then (some segment filters) the bit
    ; depth and plane av1_lf_filter_edge checks
    xor ebx, ebx                        ; largest size of the run
    xor ecx, ecx
.sizes:
    movzx eax, byte [rdi + LFR_FSIZE + rcx]
    cmp ecx, [rdi + LFR_COUNT]
    jb .size_on
    test eax, eax                       ; segments past the count: 0
    jnz .bad
.size_on:
    test eax, eax
    jz .size_ok
    cmp eax, 4
    je .size_ok
    cmp eax, 8
    je .size_ok
    cmp eax, 16
    jne .bad
.size_ok:
    cmp eax, ebx
    cmova ebx, eax
    inc ecx
    cmp ecx, 4
    jb .sizes
    test ebx, ebx
    jz .ok
    mov eax, [rdi + LFR_BITDEPTH]
    cmp eax, 8
    je .bd
    cmp eax, 10
    jne .bad
.bd:
    cmp dword [rdi + LFR_PLANE], 2
    ja .bad
    mov r15d, [rdi + LFR_PLANE]
    mov r13d, [rdi + LFR_STRIDE]
    add r13d, r13d                      ; stride bytes
    mov r14, [rdi + LFR_BASE]           ; &q0 of line 0
    mov r12d, [rdi + LFR_COUNT]
    shl r12d, 2                         ; lines
    cmp dword [rdi + LFR_VERT], 0
    je .load_h
    ; vertical: stage the rows (q0 - 8 .. q0 + 7 for size 16, else
    ; q0 - 4 .. q0 + 3 in half 1), zero lines past the count
    vpxor xmm0, xmm0, xmm0
    xor ecx, ecx
    mov rax, r14
.vrow:
    mov edx, ecx
    and edx, 7
    shl edx, 6
    mov esi, ecx
    shr esi, 3
    shl esi, 4
    add edx, esi                        ; (r & 7) * 64 + (r >> 3) * 16
    cmp ecx, r12d
    jae .vzero
    cmp ebx, 16
    jne .v8
    vmovdqu xmm1, [rax - 16]
    vmovdqa [rsp + R_ROWS + rdx], xmm1
    vmovdqu xmm1, [rax]
    vmovdqa [rsp + R_ROWS + rdx + 32], xmm1
    jmp .vnext
.v8:
    vmovdqu xmm1, [rax - 8]
    vmovdqa [rsp + R_ROWS + rdx + 32], xmm1
    jmp .vnext
.vzero:
    vmovdqa [rsp + R_ROWS + rdx], xmm0
    vmovdqa [rsp + R_ROWS + rdx + 32], xmm0
.vnext:
    add rax, r13
    inc ecx
    cmp ecx, 16
    jb .vrow
    ; columns -> S: half 1 is S[-4 .. 3] (size <= 8) or S[0 .. 7]
    cmp ebx, 16
    je .vt16
    R_T8 R_ROWS + 32, R_RV, R_S + 4 * 32, 32
    jmp .load_done
.vt16:
    R_T8 R_ROWS, R_RV, R_S, 32
    R_T8 R_ROWS + 32, R_RV, R_S + 8 * 32, 32
    jmp .load_done
.load_h:
    ; horizontal: rows -n .. n - 1 (n = 2, 4, 7 by the largest size)
    mov ecx, 2
    cmp ebx, 4
    je .reach
    mov ecx, 7
    cmp ebx, 16
    je .reach
    mov ecx, 4
.reach:
    mov edx, ecx
    neg rcx
.hrow:
    mov rax, rcx
    imul rax, r13
    vmovdqu ymm0, [r14 + rax]
    lea rax, [rcx + 8]
    shl rax, 5
    vmovdqa [rsp + R_S + rax], ymm0
    inc rcx
    cmp rcx, rdx
    jl .hrow
.load_done:
    ; per-lane parameters (each segment's value in its 4 lanes), shifted by
    ; BitDepth - 8: ymm4 limit, ymm5 blimit, ymm6 thresh, ymm7 flat
    ; threshold 1 << (BitDepth - 8); sizes -> lane masks
    vmovdqu ymm3, [lf_lane_groups]
    mov ecx, [rdi + LFR_BITDEPTH]
    sub ecx, 8
    vmovd xmm2, ecx
    R_GROUPS ymm4, LFR_LIMIT
    vpsllw ymm4, ymm4, xmm2
    R_GROUPS ymm5, LFR_BLIMIT
    vpsllw ymm5, ymm5, xmm2
    R_GROUPS ymm6, LFR_THRESH
    vpsllw ymm6, ymm6, xmm2
    mov eax, 1
    shl eax, cl
    vmovd xmm7, eax
    vpbroadcastw ymm7, xmm7
    R_GROUPS ymm1, LFR_FSIZE
    vpxor ymm0, ymm0, ymm0
    vpcmpgtw ymm10, ymm1, ymm0          ; lanes of a filtered segment
    mov eax, 4
    vmovd xmm0, eax
    vpbroadcastw ymm0, xmm0
    vpcmpgtw ymm2, ymm1, ymm0
    vmovdqa [rsp + R_M8], ymm2          ; size >= 8
    vpsllw ymm0, ymm0, 1
    vpcmpgtw ymm2, ymm1, ymm0
    vmovdqa [rsp + R_M16], ymm2         ; size 16
    ; hevMask (ymm8), filterMask -> ymm9 = lanes that filter
    R_AD ymm1, -2, -1
    R_AD ymm2, 1, 0
    vpcmpgtw ymm8, ymm1, ymm6
    vpcmpgtw ymm3, ymm2, ymm6
    vpor ymm8, ymm8, ymm3
    vpcmpgtw ymm9, ymm1, ymm4
    vpcmpgtw ymm3, ymm2, ymm4
    vpor ymm9, ymm9, ymm3
    R_AD ymm1, -1, 0
    vpaddw ymm1, ymm1, ymm1
    R_AD ymm2, -2, 1
    vpsrlw ymm2, ymm2, 1
    vpaddw ymm1, ymm1, ymm2
    vpcmpgtw ymm3, ymm1, ymm5
    vpor ymm9, ymm9, ymm3
    ; filterLen 6 / 8 terms on the lanes of size >= 8
    cmp ebx, 4
    je .mask_done
    R_AD ymm1, -3, -2
    vpcmpgtw ymm2, ymm1, ymm4
    R_AD ymm1, 2, 1
    vpcmpgtw ymm3, ymm1, ymm4
    vpor ymm2, ymm2, ymm3
    test r15d, r15d
    jnz .mask_ext
    R_AD ymm1, -4, -3
    vpcmpgtw ymm3, ymm1, ymm4
    vpor ymm2, ymm2, ymm3
    R_AD ymm1, 3, 2
    vpcmpgtw ymm3, ymm1, ymm4
    vpor ymm2, ymm2, ymm3
.mask_ext:
    vpand ymm2, ymm2, [rsp + R_M8]
    vpor ymm9, ymm9, ymm2
.mask_done:
    vpandn ymm9, ymm9, ymm10            ; filter lanes
    vptest ymm9, ymm9
    jz .ok
    ; ymm10 = narrow lanes, ymm11 = wide (log2 3) lanes, R_M4 = wide 4
    vmovdqa ymm10, ymm9
    vpxor ymm11, ymm11, ymm11
    vmovdqa [rsp + R_M4], ymm11
    cmp ebx, 4
    je .narrow
    ; flatMask
    R_AD ymm1, -2, -1
    vpcmpgtw ymm2, ymm1, ymm7
    R_AD ymm1, 1, 0
    vpcmpgtw ymm3, ymm1, ymm7
    vpor ymm2, ymm2, ymm3
    R_AD ymm1, -3, -1
    vpcmpgtw ymm3, ymm1, ymm7
    vpor ymm2, ymm2, ymm3
    R_AD ymm1, 2, 0
    vpcmpgtw ymm3, ymm1, ymm7
    vpor ymm2, ymm2, ymm3
    test r15d, r15d
    jnz .flat_done
    R_AD ymm1, -4, -1
    vpcmpgtw ymm3, ymm1, ymm7
    vpor ymm2, ymm2, ymm3
    R_AD ymm1, 3, 0
    vpcmpgtw ymm3, ymm1, ymm7
    vpor ymm2, ymm2, ymm3
.flat_done:
    ; wide = filter & flat & size >= 8; narrow = the other filter lanes
    vpandn ymm11, ymm2, ymm9
    vpand ymm11, ymm11, [rsp + R_M8]
    vpandn ymm10, ymm11, ymm9
    cmp ebx, 16
    jne .narrow
    ; flatMask2: wide 4 = wide & flat2 & size 16, wide 3 = the rest of wide
    R_AD ymm1, -7, -1
    vpcmpgtw ymm2, ymm1, ymm7
    R_AD ymm1, 6, 0
    vpcmpgtw ymm3, ymm1, ymm7
    vpor ymm2, ymm2, ymm3
    R_AD ymm1, -6, -1
    vpcmpgtw ymm3, ymm1, ymm7
    vpor ymm2, ymm2, ymm3
    R_AD ymm1, 5, 0
    vpcmpgtw ymm3, ymm1, ymm7
    vpor ymm2, ymm2, ymm3
    R_AD ymm1, -5, -1
    vpcmpgtw ymm3, ymm1, ymm7
    vpor ymm2, ymm2, ymm3
    R_AD ymm1, 4, 0
    vpcmpgtw ymm3, ymm1, ymm7
    vpor ymm2, ymm2, ymm3
    vpandn ymm1, ymm2, ymm11
    vpand ymm1, ymm1, [rsp + R_M16]
    vmovdqa [rsp + R_M4], ymm1
    vpandn ymm11, ymm1, ymm11
.narrow:
    ; constants: ymm12 / ymm13 signed clamp bounds, ymm14 4, ymm15 8, ymm7
    ; the half-range offset
    mov ecx, [rdi + LFR_BITDEPTH]
    sub ecx, 8
    mov eax, 0x80
    shl eax, cl
    vmovd xmm7, eax
    vpbroadcastw ymm7, xmm7             ; half range
    neg eax
    vmovd xmm12, eax
    vpbroadcastw ymm12, xmm12           ; -(1 << (bd - 1))
    vpcmpeqw ymm0, ymm0, ymm0
    vpaddw ymm13, ymm7, ymm0            ; (1 << (bd - 1)) - 1
    mov eax, 4
    vmovd xmm14, eax
    vpbroadcastw ymm14, xmm14
    vpaddw ymm15, ymm14, ymm14
    ; narrow filter (7.14.6.3) for every lane into R_N[-2 .. 1]
    vmovdqa ymm1, [rsp + R_S + ((-2) + 8) * 32]
    vpsubw ymm1, ymm1, ymm7             ; ps1
    vmovdqa ymm2, [rsp + R_S + ((-1) + 8) * 32]
    vpsubw ymm2, ymm2, ymm7             ; ps0
    vmovdqa ymm3, [rsp + R_S + ((0) + 8) * 32]
    vpsubw ymm3, ymm3, ymm7             ; qs0
    vmovdqa ymm4, [rsp + R_S + ((1) + 8) * 32]
    vpsubw ymm4, ymm4, ymm7             ; qs1
    ; filter = hev ? clamp(ps1 - qs1) : 0
    vpsubw ymm0, ymm1, ymm4
    vpmaxsw ymm0, ymm0, ymm12
    vpminsw ymm0, ymm0, ymm13
    vpand ymm0, ymm0, ymm8
    ; filter = clamp(filter + 3 * (qs0 - ps0))
    vpsubw ymm5, ymm3, ymm2
    vpaddw ymm0, ymm0, ymm5
    vpaddw ymm5, ymm5, ymm5
    vpaddw ymm0, ymm0, ymm5
    vpmaxsw ymm0, ymm0, ymm12
    vpminsw ymm0, ymm0, ymm13
    ; filter1 = clamp(filter + 4) >> 3, filter2 = clamp(filter + 3) >> 3
    vpaddw ymm5, ymm0, ymm14
    vpminsw ymm5, ymm5, ymm13
    vpsraw ymm5, ymm5, 3                ; filter1
    vpsrlw ymm6, ymm14, 2               ; 1
    vpsubw ymm6, ymm14, ymm6            ; 3
    vpaddw ymm6, ymm0, ymm6
    vpminsw ymm6, ymm6, ymm13
    vpsraw ymm6, ymm6, 3                ; filter2
    ; q0 = clamp(qs0 - filter1) + half, p0 = clamp(ps0 + filter2) + half
    vpsubw ymm0, ymm3, ymm5
    vpmaxsw ymm0, ymm0, ymm12
    vpminsw ymm0, ymm0, ymm13
    vpaddw ymm0, ymm0, ymm7
    vmovdqa [rsp + R_N + 8 * 32], ymm0
    vpaddw ymm0, ymm2, ymm6
    vpmaxsw ymm0, ymm0, ymm12
    vpminsw ymm0, ymm0, ymm13
    vpaddw ymm0, ymm0, ymm7
    vmovdqa [rsp + R_N + 7 * 32], ymm0
    ; !hev: f = clamp(filter1 + 1) >> 1, q1 = clamp(qs1 - f) + half,
    ; p1 = clamp(ps1 + f) + half; hev lanes keep p1 / q1
    vpsrlw ymm6, ymm14, 2               ; 1
    vpaddw ymm5, ymm5, ymm6
    vpminsw ymm5, ymm5, ymm13
    vpsraw ymm5, ymm5, 1
    vpsubw ymm0, ymm4, ymm5
    vpmaxsw ymm0, ymm0, ymm12
    vpminsw ymm0, ymm0, ymm13
    vpaddw ymm0, ymm0, ymm7
    vpblendvb ymm0, ymm0, [rsp + R_S + ((1) + 8) * 32], ymm8
    vmovdqa [rsp + R_N + 9 * 32], ymm0
    vpaddw ymm0, ymm1, ymm5
    vpmaxsw ymm0, ymm0, ymm12
    vpminsw ymm0, ymm0, ymm13
    vpaddw ymm0, ymm0, ymm7
    vpblendvb ymm0, ymm0, [rsp + R_S + ((-2) + 8) * 32], ymm8
    vmovdqa [rsp + R_N + 6 * 32], ymm0
    cmp ebx, 4
    je .blend_narrow
    ; wide filters
    test r15d, r15d
    jnz .wide3_chroma
    R_WIDE 3, 0, 3, R_W3
    cmp ebx, 16
    jne .blend
    R_WIDE 6, 1, 4, R_W4
    jmp .blend
.wide3_chroma:
    R_WIDE 2, 1, 3, R_W3
.blend:
    ; narrow, then wide 3, then wide 4 (disjoint lane sets)
    R_TAKE ymm10, R_N, -2, 1
    test r15d, r15d
    jnz .blend_w3c
    R_TAKE ymm11, R_W3, -3, 2
    jmp .blend_w4
.blend_w3c:
    R_TAKE ymm11, R_W3, -2, 1
.blend_w4:
    cmp ebx, 16
    jne .store
    vmovdqa ymm9, [rsp + R_M4]
    R_TAKE ymm9, R_W4, -6, 5
    jmp .store
.blend_narrow:
    R_TAKE ymm10, R_N, -2, 1
.store:
    cmp dword [rdi + LFR_VERT], 0
    je .store_h
    ; S -> staged rows (the inverse transposes), then the run's rows
    cmp ebx, 16
    je .vs16
    R_T8 R_S + 4 * 32, 32, R_ROWS + 32, R_RV
    jmp .vstore
.vs16:
    R_T8 R_S, 32, R_ROWS, R_RV
    R_T8 R_S + 8 * 32, 32, R_ROWS + 32, R_RV
.vstore:
    xor ecx, ecx
    mov rax, r14
.vsrow:
    mov edx, ecx
    and edx, 7
    shl edx, 6
    mov esi, ecx
    shr esi, 3
    shl esi, 4
    add edx, esi
    cmp ebx, 16
    jne .vs8
    vmovdqa xmm1, [rsp + R_ROWS + rdx]
    vmovdqu [rax - 16], xmm1
    vmovdqa xmm1, [rsp + R_ROWS + rdx + 32]
    vmovdqu [rax], xmm1
    jmp .vsnext
.vs8:
    vmovdqa xmm1, [rsp + R_ROWS + rdx + 32]
    vmovdqu [rax - 8], xmm1
.vsnext:
    add rax, r13
    inc ecx
    cmp ecx, r12d
    jb .vsrow
    jmp .ok
.store_h:
    mov ecx, 2
    cmp ebx, 4
    je .store_reach
    mov ecx, 7
    cmp ebx, 16
    je .store_reach
    mov ecx, 4
.store_reach:
    mov edx, ecx
    neg rcx
.store_row:
    lea rax, [rcx + 8]
    shl rax, 5
    vmovdqa ymm0, [rsp + R_S + rax]
    mov rax, rcx
    imul rax, r13
    vmovdqu [r14 + rax], ymm0
    inc rcx
    cmp rcx, rdx
    jl .store_row
.ok:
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
