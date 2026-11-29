; av1_cdef.asm - AV1 normative CDEF direction search and deringing filter.
;
; Pure caller-owned kernels (spec 7.15.2 and 7.15.3).  No allocation, no
; writable module state, no libc.  See av1_cdef.inc for the record layouts,
; u16 sample convention and filter-region coordinates.

format ELF64
use64

section '.rodata'
include 'lib/media/av1_cdef.inc'

; CDF_VALIDATE bad: the argument checks of av1_cdef_filter on the record at
; rdi (jumps to bad when the record is outside the ABI).  Clobbers rax, rcx,
; rdx, r8.
macro CDF_VALIDATE bad {
    local .bd, .np
    test rdi, rdi
    jz bad
    mov rax, qword [rdi + CDF_SRC_Y]
    test rax, rax
    jz bad
    mov rcx, qword [rdi + CDF_DST_Y]
    test rcx, rcx
    jz bad
    mov eax, dword [rdi + CDF_BITDEPTH]
    cmp eax, 8
    je .bd
    cmp eax, 10
    jne bad
.bd:
    mov ecx, dword [rdi + CDF_SUBX]
    cmp ecx, 1
    ja bad
    mov edx, dword [rdi + CDF_SUBY]
    cmp edx, 1
    ja bad
    mov r8d, dword [rdi + CDF_NUMPLANES]
    cmp r8d, 1
    je .np
    cmp r8d, 3
    jne bad
    mov rax, qword [rdi + CDF_SRC_U]
    test rax, rax
    jz bad
    mov rax, qword [rdi + CDF_SRC_V]
    test rax, rax
    jz bad
    mov rax, qword [rdi + CDF_DST_U]
    test rax, rax
    jz bad
    mov rax, qword [rdi + CDF_DST_V]
    test rax, rax
    jz bad
.np:
    mov eax, dword [rdi + CDF_DIR]
    cmp eax, 7
    ja bad
    mov eax, dword [rdi + CDF_YDIR]
    cmp eax, 7
    ja bad
    mov eax, dword [rdi + CDF_MI_COL_START]
    cmp eax, dword [rdi + CDF_MI_COL_END]
    jae bad
    mov eax, dword [rdi + CDF_MI_ROW_START]
    cmp eax, dword [rdi + CDF_MI_ROW_END]
    jae bad
}

section '.text' executable

public av1_cdef_direction
public av1_cdef_filter
public av1_cdef_block
public av1_cdef_block_avx2
public av1_cdef_direction_avx2
public av1_cdef_frame

; ---------------------------------------------------------------------------
; av1_cdef_direction(rdi=&record) -> eax 0/1
;
; Stack locals:
;   0..479   partial[8][15] (s32)
;   480..543 cost[8] (u64)
;   544      x0 (u32)
;   548      y0 (u32)
;   552      bitdepth (u32)
;   560      dir_out (u64)
;   568      var_out (u64)
av1_cdef_direction:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 608

    test rdi, rdi
    jz .bad
    mov r12, qword [rdi + CDD_SRC]
    test r12, r12
    jz .bad
    mov r13d, dword [rdi + CDD_STRIDE]
    test r13d, r13d
    jz .bad
    mov r14d, dword [rdi + CDD_BITDEPTH]
    cmp r14d, 8
    je .bd_ok
    cmp r14d, 10
    jne .bad
.bd_ok:
    mov eax, dword [rdi + CDD_X0]
    mov dword [rsp + 544], eax
    mov eax, dword [rdi + CDD_Y0]
    mov dword [rsp + 548], eax
    mov rax, qword [rdi + CDD_DIR]
    test rax, rax
    jz .bad
    mov qword [rsp + 560], rax
    mov rax, qword [rdi + CDD_VAR]
    test rax, rax
    jz .bad
    mov qword [rsp + 568], rax

    ; Clear partial[][] and cost[].
    xor eax, eax
    mov ecx, 480 / 8
    lea rdi, [rsp]
    rep stosq
    mov ecx, 64 / 8
    lea rdi, [rsp + 480]
    rep stosq

    ; Direction measurement over the 8x8 luma block.
    xor r8d, r8d                    ; i
.row:
    xor r9d, r9d                    ; j
.col:
    ; x = (src[(y0+i)*stride + x0+j] >> (bd-8)) - 128
    mov eax, dword [rsp + 548]
    add eax, r8d
    imul rax, r13
    mov ecx, dword [rsp + 544]
    add ecx, r9d
    add rax, rcx
    movzx eax, word [r12 + rax*2]
    mov ecx, r14d
    sub ecx, 8
    shr eax, cl
    sub eax, 128
    mov r10d, eax                   ; x

    ; Half indices use truncating division of non-negative i and j.
    mov r11d, r9d
    shr r11d, 1                     ; j/2
    mov ebx, r8d
    shr ebx, 1                      ; i/2

    lea eax, [r8d + r9d]
    add dword [rsp + rax*4], r10d           ; partial[0][i+j]
    lea eax, [r8d + r11d]
    add dword [rsp + 60 + rax*4], r10d      ; partial[1][i + j/2]
    add dword [rsp + 120 + r8*4], r10d      ; partial[2][i]
    mov eax, 3
    add eax, r8d
    sub eax, r11d
    add dword [rsp + 180 + rax*4], r10d     ; partial[3][3+i - j/2]
    mov eax, 7
    add eax, r8d
    sub eax, r9d
    add dword [rsp + 240 + rax*4], r10d     ; partial[4][7+i-j]
    mov eax, 3
    sub eax, ebx
    add eax, r9d
    add dword [rsp + 300 + rax*4], r10d     ; partial[5][3-i/2+j]
    add dword [rsp + 360 + r9*4], r10d      ; partial[6][j]
    mov eax, ebx
    add eax, r9d
    add dword [rsp + 420 + rax*4], r10d     ; partial[7][i/2+j]

    inc r9d
    cmp r9d, 8
    jl .col
    inc r8d
    cmp r8d, 8
    jl .row

    ; cost[2] and cost[6].
    xor eax, eax                    ; i
.cost26:
    movsxd rcx, dword [rsp + 120 + rax*4]
    imul rcx, rcx
    add qword [rsp + 480 + 2*8], rcx
    movsxd rcx, dword [rsp + 360 + rax*4]
    imul rcx, rcx
    add qword [rsp + 480 + 6*8], rcx
    inc eax
    cmp eax, 8
    jl .cost26
    mov rax, qword [rsp + 480 + 2*8]
    imul rax, 105
    mov qword [rsp + 480 + 2*8], rax
    mov rax, qword [rsp + 480 + 6*8]
    imul rax, 105
    mov qword [rsp + 480 + 6*8], rax

    ; cost[0] and cost[4].
    xor eax, eax
.cost04:
    movsxd rcx, dword [rsp + rax*4]
    imul rcx, rcx
    mov edx, 14
    sub edx, eax
    movsxd rdx, dword [rsp + rdx*4]
    imul rdx, rdx
    add rcx, rdx
    mov edx, dword [CDEF_DIV + 4 + rax*4]
    imul rcx, rdx
    add qword [rsp + 480], rcx

    movsxd rcx, dword [rsp + 240 + rax*4]
    imul rcx, rcx
    mov edx, 14
    sub edx, eax
    movsxd rdx, dword [rsp + 240 + rdx*4]
    imul rdx, rdx
    add rcx, rdx
    mov edx, dword [CDEF_DIV + 4 + rax*4]
    imul rcx, rdx
    add qword [rsp + 480 + 4*8], rcx

    inc eax
    cmp eax, 7
    jl .cost04
    movsxd rcx, dword [rsp + 7*4]
    imul rcx, rcx
    imul rcx, 105
    add qword [rsp + 480], rcx
    movsxd rcx, dword [rsp + 240 + 7*4]
    imul rcx, rcx
    imul rcx, 105
    add qword [rsp + 480 + 4*8], rcx

    ; cost[1], cost[3], cost[5], cost[7].
    mov edi, 1
.costodd:
    xor eax, eax
.odd_center:
    imul ecx, edi, 60
    lea rcx, [rsp + rcx]            ; &partial[i][0]
    movsxd rdx, dword [rcx + 3*4 + rax*4]
    imul rdx, rdx
    add qword [rsp + 480 + rdi*8], rdx
    inc eax
    cmp eax, 5
    jl .odd_center
    mov rax, qword [rsp + 480 + rdi*8]
    imul rax, 105
    mov qword [rsp + 480 + rdi*8], rax
    xor eax, eax
.odd_edges:
    imul ecx, edi, 60
    lea rcx, [rsp + rcx]            ; &partial[i][0]
    movsxd rdx, dword [rcx + rax*4]
    imul rdx, rdx
    mov esi, 10
    sub esi, eax
    movsxd rsi, dword [rcx + rsi*4]
    imul rsi, rsi
    add rdx, rsi
    lea esi, [rax*2 + 2]
    mov esi, dword [CDEF_DIV + rsi*4]
    imul rdx, rsi
    add qword [rsp + 480 + rdi*8], rdx
    inc eax
    cmp eax, 3
    jl .odd_edges
    add edi, 2
    cmp edi, 8
    jl .costodd

    ; Pick the largest cost; ties keep the earlier direction.
    xor r8d, r8d                    ; best dir
    xor r9d, r9d                    ; best cost
    xor eax, eax
.select:
    mov rcx, qword [rsp + 480 + rax*8]
    cmp rcx, r9
    jbe .next
    mov r9, rcx
    mov r8d, eax
.next:
    inc eax
    cmp eax, 8
    jl .select

    mov eax, r8d
    add eax, 4
    and eax, 7
    mov rcx, qword [rsp + 480 + rax*8]
    mov rdx, r9
    sub rdx, rcx
    shr rdx, 10
    mov rax, qword [rsp + 560]
    mov dword [rax], r8d
    mov rax, qword [rsp + 568]
    mov dword [rax], edx
    xor eax, eax
    jmp .done
.bad:
    mov eax, 1
.done:
    add rsp, 608
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; av1_cdef_filter(rdi=&record) -> eax 0/1
;
; Stack locals:
;   0   src pointer
;   8   dst pointer
;   16  stride (u32)
;   20  w (u32)
;   24  h (u32)
;   28  x0 (u32)
;   32  y0 (u32)
;   36  plane (u32)
;   40  dirP (u32)
;   44  pri (i32)
;   48  sec (i32)
;   52  damping (i32)
;   56  coeffShift (u32)
;   60  subX (u32)
;   64  subY (u32)
;   68  i (u32)
;   72  j (u32)
;   76  x (i32)
;   80  max (i32)
;   84  min (i32)
;   88  sum (i32)
;   92  ripple (i32)
;   96  fetch context: src u64
;   104 stride u32
;   108 subX u32
;   112 subY u32
;   116 rowStart
;   120 rowEnd
;   124 colStart
;   128 colEnd
;   132 record pointer (u64)
;   140 numplanes (u32)
av1_cdef_filter:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 160

    mov qword [rsp + 132], rdi
    CDF_VALIDATE .f_bad
    mov eax, dword [rdi + CDF_BITDEPTH]
    sub eax, 8
    mov dword [rsp + 56], eax
    mov eax, dword [rdi + CDF_NUMPLANES]
    mov dword [rsp + 140], eax

    xor ebp, ebp                    ; plane
.plane:
    mov rbx, qword [rsp + 132]
    test ebp, ebp
    jnz .plane_chroma
    mov rax, qword [rbx + CDF_SRC_Y]
    mov qword [rsp + 0], rax
    mov rax, qword [rbx + CDF_DST_Y]
    mov qword [rsp + 8], rax
    mov eax, dword [rbx + CDF_STRIDE_Y]
    mov dword [rsp + 16], eax
    xor ecx, ecx                    ; subX
    xor edx, edx                    ; subY
    mov eax, dword [rbx + CDF_PRI_Y]
    mov dword [rsp + 44], eax
    mov eax, dword [rbx + CDF_SEC_Y]
    mov dword [rsp + 48], eax
    mov eax, dword [rbx + CDF_DAMP_Y]
    mov dword [rsp + 52], eax
    mov eax, dword [rbx + CDF_DIR]
    mov dword [rsp + 40], eax
    jmp .plane_common
.plane_chroma:
    cmp ebp, 1
    jne .plane_v
    mov rax, qword [rbx + CDF_SRC_U]
    mov qword [rsp + 0], rax
    mov rax, qword [rbx + CDF_DST_U]
    mov qword [rsp + 8], rax
    mov eax, dword [rbx + CDF_STRIDE_U]
    mov dword [rsp + 16], eax
    jmp .plane_chroma_dims
.plane_v:
    mov rax, qword [rbx + CDF_SRC_V]
    mov qword [rsp + 0], rax
    mov rax, qword [rbx + CDF_DST_V]
    mov qword [rsp + 8], rax
    mov eax, dword [rbx + CDF_STRIDE_V]
    mov dword [rsp + 16], eax
.plane_chroma_dims:
    mov ecx, dword [rbx + CDF_SUBX]
    mov edx, dword [rbx + CDF_SUBY]
    mov eax, dword [rbx + CDF_PRI_UV]
    mov dword [rsp + 44], eax
    mov eax, dword [rbx + CDF_SEC_UV]
    mov dword [rsp + 48], eax
    mov eax, dword [rbx + CDF_DAMP_UV]
    mov dword [rsp + 52], eax
    mov eax, dword [rbx + CDF_PRI_UV]
    test eax, eax
    jz .uv_dir_zero
    ; Cdef_Uv_Dir[subX][subY][yDir]
    mov r8d, dword [rbx + CDF_YDIR]
    mov eax, ecx
    shl eax, 1
    add eax, edx
    shl eax, 3
    add eax, r8d
    movzx eax, byte [CDEF_UV_DIR + rax]
    mov dword [rsp + 40], eax
    jmp .plane_common
.uv_dir_zero:
    mov dword [rsp + 40], 0

.plane_common:
    mov dword [rsp + 60], ecx
    mov dword [rsp + 64], edx
    ; x0 = (c*4) >> subX, y0 = (r*4) >> subY
    mov eax, dword [rbx + CDF_C]
    shl eax, 2
    mov ecx, dword [rsp + 60]
    shr eax, cl
    mov dword [rsp + 28], eax
    mov eax, dword [rbx + CDF_R]
    shl eax, 2
    mov ecx, dword [rsp + 64]
    shr eax, cl
    mov dword [rsp + 32], eax
    ; w = 8 >> subX, h = 8 >> subY
    mov eax, 8
    mov ecx, dword [rsp + 60]
    shr eax, cl
    mov dword [rsp + 20], eax
    mov eax, 8
    mov ecx, dword [rsp + 64]
    shr eax, cl
    mov dword [rsp + 24], eax

    ; Copy context for cdef_fetch.
    mov rax, qword [rsp + 0]
    mov qword [rsp + 96], rax
    mov eax, dword [rsp + 16]
    mov dword [rsp + 104], eax
    mov eax, dword [rsp + 60]
    mov dword [rsp + 108], eax
    mov eax, dword [rsp + 64]
    mov dword [rsp + 112], eax
    mov eax, dword [rbx + CDF_MI_ROW_START]
    mov dword [rsp + 116], eax
    mov eax, dword [rbx + CDF_MI_ROW_END]
    mov dword [rsp + 120], eax
    mov eax, dword [rbx + CDF_MI_COL_START]
    mov dword [rsp + 124], eax
    mov eax, dword [rbx + CDF_MI_COL_END]
    mov dword [rsp + 128], eax

    ; Skipped block: copy the block unchanged.
    cmp dword [rbx + CDF_SKIP], 0
    jne .copy_block

    mov dword [rsp + 68], 0
.f_row:
    mov eax, dword [rsp + 68]
    cmp eax, dword [rsp + 24]
    jae .plane_done
    mov dword [rsp + 72], 0
.f_col:
    mov eax, dword [rsp + 72]
    cmp eax, dword [rsp + 20]
    jae .f_next_row

    ; x = src[y0+i][x0+j]
    mov ecx, dword [rsp + 32]
    add ecx, dword [rsp + 68]
    mov edx, dword [rsp + 16]
    imul rcx, rdx
    mov edx, dword [rsp + 28]
    add edx, dword [rsp + 72]
    add rcx, rdx
    mov r12, qword [rsp + 0]
    movzx eax, word [r12 + rcx*2]
    mov dword [rsp + 76], eax
    mov dword [rsp + 80], eax       ; max
    mov dword [rsp + 84], eax       ; min
    mov dword [rsp + 88], 0         ; sum

    xor r14d, r14d                  ; k = 0, 1
.f_k:
    xor r15d, r15d                  ; sign index 0 => -1, 1 => +1
.f_sign:
    ; Primary tap along dir.
    lea rdi, [rsp + 96]
    mov esi, dword [rsp + 28]
    add esi, dword [rsp + 72]
    mov edx, dword [rsp + 32]
    add edx, dword [rsp + 68]
    mov ecx, dword [rsp + 40]
    mov r8d, r14d
    mov r9d, -1
    test r15d, r15d
    jz .pri_sign_ready
    mov r9d, 1
.pri_sign_ready:
    call cdef_fetch
    test edx, edx
    jz .pri_done
    mov dword [rsp + 92], eax
    sub eax, dword [rsp + 76]
    mov edx, dword [rsp + 44]
    mov ecx, dword [rsp + 52]
    call cdef_constrain
    mov r10d, dword [rsp + 44]
    mov ecx, dword [rsp + 56]
    sar r10d, cl
    and r10d, 1
    shl r10d, 1
    add r10d, r14d
    imul eax, dword [CDEF_PRI_TAPS + r10*4]
    add dword [rsp + 88], eax
    mov eax, dword [rsp + 92]
    cmp eax, dword [rsp + 80]
    jle @f
    mov dword [rsp + 80], eax
@@:
    cmp eax, dword [rsp + 84]
    jge @f
    mov dword [rsp + 84], eax
@@:
.pri_done:
    ; Secondary taps at dir-2 and dir+2.
    mov r13d, 0
.f_secoff:
    mov ecx, dword [rsp + 40]
    test r13d, r13d
    jz .off_minus
    add ecx, 2
    jmp .off_done
.off_minus:
    sub ecx, 2
.off_done:
    and ecx, 7
    lea rdi, [rsp + 96]
    mov esi, dword [rsp + 28]
    add esi, dword [rsp + 72]
    mov edx, dword [rsp + 32]
    add edx, dword [rsp + 68]
    mov r8d, r14d
    mov r9d, -1
    test r15d, r15d
    jz .sec_sign_ready
    mov r9d, 1
.sec_sign_ready:
    call cdef_fetch
    test edx, edx
    jz .sec_done
    mov dword [rsp + 92], eax
    sub eax, dword [rsp + 76]
    mov edx, dword [rsp + 48]
    mov ecx, dword [rsp + 52]
    call cdef_constrain
    mov r10d, dword [rsp + 44]
    mov ecx, dword [rsp + 56]
    sar r10d, cl
    and r10d, 1
    shl r10d, 1
    add r10d, r14d
    imul eax, dword [CDEF_SEC_TAPS + r10*4]
    add dword [rsp + 88], eax
    mov eax, dword [rsp + 92]
    cmp eax, dword [rsp + 80]
    jle @f
    mov dword [rsp + 80], eax
@@:
    cmp eax, dword [rsp + 84]
    jge @f
    mov dword [rsp + 84], eax
@@:
.sec_done:
    inc r13d
    cmp r13d, 2
    jl .f_secoff

    inc r15d
    cmp r15d, 2
    jl .f_sign
    inc r14d
    cmp r14d, 2
    jl .f_k

    ; val = Clip3(min, max, x + ((8 + sum - (sum < 0)) >> 4))
    mov eax, dword [rsp + 88]
    add eax, 8
    xor ecx, ecx
    cmp dword [rsp + 88], 0
    setl cl
    sub eax, ecx
    sar eax, 4
    add eax, dword [rsp + 76]
    cmp eax, dword [rsp + 84]
    jge .clip_hi
    mov eax, dword [rsp + 84]
    jmp .clip_done
.clip_hi:
    cmp eax, dword [rsp + 80]
    jle .clip_done
    mov eax, dword [rsp + 80]
.clip_done:
    ; dst[y0+i][x0+j] = val
    mov ecx, dword [rsp + 32]
    add ecx, dword [rsp + 68]
    mov edx, dword [rsp + 16]
    imul rcx, rdx
    mov edx, dword [rsp + 28]
    add edx, dword [rsp + 72]
    add rcx, rdx
    mov rdx, qword [rsp + 8]
    mov word [rdx + rcx*2], ax

    inc dword [rsp + 72]
    jmp .f_col
.f_next_row:
    inc dword [rsp + 68]
    jmp .f_row

.copy_block:
    mov dword [rsp + 68], 0
.c_row:
    mov eax, dword [rsp + 68]
    cmp eax, dword [rsp + 24]
    jae .plane_done
    mov dword [rsp + 72], 0
.c_col:
    mov eax, dword [rsp + 72]
    cmp eax, dword [rsp + 20]
    jae .c_next_row
    mov ecx, dword [rsp + 32]
    add ecx, dword [rsp + 68]
    mov edx, dword [rsp + 16]
    imul rcx, rdx
    mov edx, dword [rsp + 28]
    add edx, dword [rsp + 72]
    add rcx, rdx
    mov r12, qword [rsp + 0]
    mov ax, word [r12 + rcx*2]
    mov r13, qword [rsp + 8]
    mov word [r13 + rcx*2], ax
    inc dword [rsp + 72]
    jmp .c_col
.c_next_row:
    inc dword [rsp + 68]
    jmp .c_row

.plane_done:
    inc ebp
    cmp ebp, dword [rsp + 140]
    jl .plane
    xor eax, eax
    jmp .f_done
.f_bad:
    mov eax, 1
.f_done:
    add rsp, 160
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; cdef_fetch(ctx, x, y, dir, k, sign) -> eax sample, edx availability
;   rdi=ctx, esi=x, edx=y, ecx=dir, r8d=k, r9d=sign
;   ctx: +0 src, +8 stride, +12 subX, +16 subY, +20 rowStart,
;        +24 rowEnd, +28 colStart, +32 colEnd
cdef_fetch:
    mov eax, ecx
    shl eax, 4                      ; dir * 16
    lea r10d, [r8d*8]
    add eax, r10d
    mov r10d, dword [CDEF_DIRECTIONS + rax]
    imul r10d, r9d
    add edx, r10d                   ; y
    mov r10d, dword [CDEF_DIRECTIONS + rax + 4]
    imul r10d, r9d
    add esi, r10d                   ; x

    ; candidateR = (y << subY) >> 2
    mov eax, edx
    mov ecx, dword [rdi + 16]
    shl eax, cl
    sar eax, 2
    cmp eax, dword [rdi + 20]
    jl .fetch_no
    cmp eax, dword [rdi + 24]
    jge .fetch_no
    ; candidateC = (x << subX) >> 2
    mov eax, esi
    mov ecx, dword [rdi + 12]
    shl eax, cl
    sar eax, 2
    cmp eax, dword [rdi + 28]
    jl .fetch_no
    cmp eax, dword [rdi + 32]
    jge .fetch_no

    mov rax, qword [rdi + 0]
    movsxd r10, edx
    mov r11d, dword [rdi + 8]
    imul r10, r11
    movsxd r11, esi
    add r10, r11
    movzx eax, word [rax + r10*2]
    mov edx, 1
    ret
.fetch_no:
    xor eax, eax
    xor edx, edx
    ret

; ---------------------------------------------------------------------------
; cdef_constrain(diff=eax, threshold=edx, damping=ecx) -> eax
cdef_constrain:
    test edx, edx
    jz .zero
    bsr r10d, edx                   ; FloorLog2(threshold)
    mov r11d, ecx
    sub r11d, r10d
    jns @f
    xor r11d, r11d
@@:
    mov r10d, eax
    mov r8d, eax
    sar r8d, 31
    xor r10d, r8d
    sub r10d, r8d                   ; Abs(diff)
    mov ecx, r11d
    mov r8d, r10d
    shr r8d, cl
    mov ecx, edx
    sub ecx, r8d                    ; threshold - (Abs >> dampingAdj)
    jns @f
    xor ecx, ecx
@@:
    cmp ecx, r10d
    jle @f
    mov ecx, r10d
@@:
    test eax, eax
    jns @f
    neg ecx
@@:
    mov eax, ecx
    ret
.zero:
    xor eax, eax
    ret


; ---------------------------------------------------------------------------
; av1_cdef_block(rdi=&record) -> eax 0/1  (section 7.15.1), and
; av1_cdef_block_avx2: the same driver over the AVX2 direction and filter
; kernels (one source, two concrete entries; the decoder's kernel table
; selects one per context).
macro CDEF_BLOCK name, dirfn, filtfn {
name:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 224
    test rdi, rdi
    jz .bad
    mov qword [rsp + 192], rdi
    mov rbx, rdi
    mov eax, dword [rbx + CBB_BITDEPTH]
    cmp eax, 8
    je .bd_ok
    cmp eax, 10
    jne .bad
.bd_ok:
    mov ecx, dword [rbx + CBB_SUBX]
    cmp ecx, 1
    ja .bad
    mov edx, dword [rbx + CBB_SUBY]
    cmp edx, 1
    ja .bad
    mov eax, dword [rbx + CBB_NUMPLANES]
    cmp eax, 1
    je .np_ok
    cmp eax, 3
    jne .bad
.np_ok:
    mov eax, dword [rbx + CBB_DAMP]
    cmp eax, 3
    jb .bad
    cmp eax, 6
    ja .bad
    mov eax, dword [rbx + CBB_Y_PRI]
    cmp eax, 15
    ja .bad
    mov eax, dword [rbx + CBB_UV_PRI]
    cmp eax, 15
    ja .bad
    mov eax, dword [rbx + CBB_Y_SEC]
    call valid_sec
    test eax, eax
    jz .bad
    mov eax, dword [rbx + CBB_UV_SEC]
    call valid_sec
    test eax, eax
    jz .bad
    cmp qword [rbx + CBB_SKIP], 0
    je .bad
    cmp qword [rbx + CBB_SRC_Y], 0
    je .bad
    cmp qword [rbx + CBB_DST_Y], 0
    je .bad
    mov eax, dword [rbx + CBB_MI_COL_START]
    cmp eax, dword [rbx + CBB_MI_COL_END]
    jae .bad
    mov eax, dword [rbx + CBB_MI_ROW_START]
    cmp eax, dword [rbx + CBB_MI_ROW_END]
    jae .bad

    ; skip = AND of the four 4x4 MI blocks.
    mov r12, qword [rbx + CBB_SKIP]
    mov r13d, dword [rbx + CBB_SKIP_STRIDE]
    mov eax, dword [rbx + CBB_R]
    imul rax, r13
    mov ecx, dword [rbx + CBB_C]
    add rax, rcx
    movzx r14d, byte [r12 + rax]
    movzx ecx, byte [r12 + rax + 1]
    and r14d, ecx
    add rax, r13
    movzx ecx, byte [r12 + rax]
    and r14d, ecx
    movzx ecx, byte [r12 + rax + 1]
    and r14d, ecx
    xor eax, eax
    test r14d, r14d
    setnz al
    mov dword [rsp + 188], eax      ; skip
    mov dword [rsp + 184], 0        ; dir
    mov dword [rsp + 180], 0        ; var

    mov ecx, dword [rbx + CBB_BITDEPTH]
    sub ecx, 8
    mov dword [rsp + 204], ecx      ; coeffShift

    test r14d, r14d
    jnz .skip_dir
    ; Direction over the 8x8 luma block at MI (r,c).
    mov rax, qword [rbx + CBB_SRC_Y]
    mov qword [rsp + 0], rax
    mov eax, dword [rbx + CBB_STRIDE_Y]
    mov dword [rsp + 8], eax
    mov eax, dword [rbx + CBB_C]
    shl eax, 2
    mov dword [rsp + 12], eax
    mov eax, dword [rbx + CBB_R]
    shl eax, 2
    mov dword [rsp + 16], eax
    mov eax, dword [rbx + CBB_BITDEPTH]
    mov dword [rsp + 20], eax
    lea rax, [rsp + 184]
    mov qword [rsp + 24], rax
    lea rax, [rsp + 180]
    mov qword [rsp + 32], rax
    lea rdi, [rsp + 0]
    call dirfn
    test eax, eax
    jnz .bad
.skip_dir:
    mov rax, qword [rbx + CBB_DIR_OUT]
    test rax, rax
    jz .no_diro
    mov ecx, dword [rsp + 184]
    mov dword [rax], ecx
.no_diro:
    mov rax, qword [rbx + CBB_VAR_OUT]
    test rax, rax
    jz .no_varo
    mov ecx, dword [rsp + 180]
    mov dword [rax], ecx
.no_varo:

    ; Luma strengths.
    mov ecx, dword [rsp + 204]      ; coeffShift
    mov eax, dword [rbx + CBB_Y_PRI]
    shl eax, cl
    mov r8d, eax                    ; priStr
    mov eax, dword [rbx + CBB_Y_SEC]
    shl eax, cl
    mov r9d, eax                    ; secStr
    mov eax, dword [rsp + 184]
    test r8d, r8d
    jnz .dir_pri
    xor eax, eax
.dir_pri:
    mov r10d, eax                   ; dir
    mov eax, dword [rsp + 180]      ; var
    shr eax, 6
    jz .varstr_zero
    bsr ecx, eax
    cmp ecx, 12
    jbe .varstr_ok
    mov ecx, 12
.varstr_ok:
    mov eax, r8d
    lea edx, [rcx + 4]
    imul eax, edx
    add eax, 8
    sar eax, 4
    mov r8d, eax
    jmp .varstr_done
.varstr_zero:
    mov eax, r8d
    shl eax, 2
    add eax, 8
    sar eax, 4
    mov r8d, eax
.varstr_done:
    cmp dword [rsp + 180], 0
    jne .pri_keep
    xor r8d, r8d
.pri_keep:
    mov ecx, dword [rsp + 204]
    mov eax, dword [rbx + CBB_UV_PRI]
    shl eax, cl
    mov r11d, eax                   ; uv pri
    mov eax, dword [rbx + CBB_UV_SEC]
    shl eax, cl
    mov r15d, eax                   ; uv sec
    mov eax, dword [rbx + CBB_DAMP]
    add eax, ecx                    ; damping
    mov dword [rsp + 208], eax
    dec eax
    mov dword [rsp + 212], eax      ; uv damping

    ; Build the filter record at rsp+48.
    mov rax, qword [rbx + CBB_SRC_Y]
    mov qword [rsp + 48 + CDF_SRC_Y], rax
    mov rax, qword [rbx + CBB_SRC_U]
    mov qword [rsp + 48 + CDF_SRC_U], rax
    mov rax, qword [rbx + CBB_SRC_V]
    mov qword [rsp + 48 + CDF_SRC_V], rax
    mov rax, qword [rbx + CBB_DST_Y]
    mov qword [rsp + 48 + CDF_DST_Y], rax
    mov rax, qword [rbx + CBB_DST_U]
    mov qword [rsp + 48 + CDF_DST_U], rax
    mov rax, qword [rbx + CBB_DST_V]
    mov qword [rsp + 48 + CDF_DST_V], rax
    mov eax, dword [rbx + CBB_STRIDE_Y]
    mov dword [rsp + 48 + CDF_STRIDE_Y], eax
    mov eax, dword [rbx + CBB_STRIDE_U]
    mov dword [rsp + 48 + CDF_STRIDE_U], eax
    mov eax, dword [rbx + CBB_STRIDE_V]
    mov dword [rsp + 48 + CDF_STRIDE_V], eax
    mov eax, dword [rbx + CBB_BITDEPTH]
    mov dword [rsp + 48 + CDF_BITDEPTH], eax
    mov eax, dword [rbx + CBB_SUBX]
    mov dword [rsp + 48 + CDF_SUBX], eax
    mov eax, dword [rbx + CBB_SUBY]
    mov dword [rsp + 48 + CDF_SUBY], eax
    mov eax, dword [rbx + CBB_NUMPLANES]
    mov dword [rsp + 48 + CDF_NUMPLANES], eax
    mov eax, dword [rbx + CBB_R]
    mov dword [rsp + 48 + CDF_R], eax
    mov eax, dword [rbx + CBB_C]
    mov dword [rsp + 48 + CDF_C], eax
    mov dword [rsp + 48 + CDF_DIR], r10d
    mov dword [rsp + 48 + CDF_PRI_Y], r8d
    mov dword [rsp + 48 + CDF_SEC_Y], r9d
    mov dword [rsp + 48 + CDF_PRI_UV], r11d
    mov dword [rsp + 48 + CDF_SEC_UV], r15d
    mov eax, dword [rsp + 208]
    mov dword [rsp + 48 + CDF_DAMP_Y], eax
    mov eax, dword [rsp + 212]
    mov dword [rsp + 48 + CDF_DAMP_UV], eax
    mov eax, dword [rsp + 188]
    mov dword [rsp + 48 + CDF_SKIP], eax
    mov eax, dword [rbx + CBB_MI_COL_START]
    mov dword [rsp + 48 + CDF_MI_COL_START], eax
    mov eax, dword [rbx + CBB_MI_ROW_START]
    mov dword [rsp + 48 + CDF_MI_ROW_START], eax
    mov eax, dword [rbx + CBB_MI_COL_END]
    mov dword [rsp + 48 + CDF_MI_COL_END], eax
    mov eax, dword [rbx + CBB_MI_ROW_END]
    mov dword [rsp + 48 + CDF_MI_ROW_END], eax
    mov eax, dword [rsp + 184]      ; yDir (the var local below is dead)
    mov dword [rsp + 48 + CDF_YDIR], eax

    lea rdi, [rsp + 48]
    call filtfn
    test eax, eax
    jnz .bad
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
}

CDEF_BLOCK av1_cdef_block, av1_cdef_direction, av1_cdef_filter
CDEF_BLOCK av1_cdef_block_avx2, av1_cdef_direction_avx2, av1_cdef_filter_avx2

; eax in {0,1,2,4} -> eax 1/0
valid_sec:
    cmp eax, 0
    je .yes
    cmp eax, 1
    je .yes
    cmp eax, 2
    je .yes
    cmp eax, 4
    je .yes
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret


; ---------------------------------------------------------------------------
; av1_cdef_frame(rdi=&record) -> eax 0/1
av1_cdef_frame:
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
    mov qword [rsp + 192], rdi
    mov eax, dword [rbx + CFB_BITDEPTH]
    cmp eax, 8
    je .bd_ok
    cmp eax, 10
    jne .bad
.bd_ok:
    mov eax, dword [rbx + CFB_BITS]
    cmp eax, 2
    ja .bad
    mov ecx, eax
    mov eax, 1
    shl eax, cl
    mov dword [rsp + 200], eax      ; strength count
    mov eax, dword [rbx + CFB_DAMP]
    cmp eax, 3
    jb .bad
    cmp eax, 6
    ja .bad
    cmp dword [rbx + CFB_MICOLS], 0
    je .bad
    cmp dword [rbx + CFB_MIROWS], 0
    je .bad
    mov eax, dword [rbx + CFB_MICOLS]
    test eax, 1
    jnz .bad
    mov eax, dword [rbx + CFB_MIROWS]
    test eax, 1
    jnz .bad
    cmp qword [rbx + CFB_SKIP], 0
    je .bad
    cmp qword [rbx + CFB_IDX], 0
    je .bad
    cmp qword [rbx + CFB_YPRI], 0
    je .bad
    cmp qword [rbx + CFB_YSEC], 0
    je .bad
    cmp qword [rbx + CFB_UVPRI], 0
    je .bad
    cmp qword [rbx + CFB_UVSEC], 0
    je .bad
    cmp qword [rbx + CFB_SRC_Y], 0
    je .bad
    cmp qword [rbx + CFB_DST_Y], 0
    je .bad

    mov dword [rsp + 204], 0        ; r
.row_loop:
    mov eax, dword [rsp + 204]
    cmp eax, dword [rbx + CFB_MIROWS]
    jae .ok
    mov dword [rsp + 208], 0        ; c
.col_loop:
    mov eax, dword [rsp + 208]
    cmp eax, dword [rbx + CFB_MICOLS]
    jae .next_row
    ; idx = cdef_idx[r & ~15][c & ~15]
    mov eax, dword [rsp + 204]
    and eax, -16
    imul eax, dword [rbx + CFB_IDX_STRIDE]
    mov ecx, dword [rsp + 208]
    and ecx, -16
    add eax, ecx
    mov r10, qword [rbx + CFB_IDX]
    movsx eax, byte [r10 + rax]
    mov dword [rsp + 212], eax
    cmp eax, -1
    je .copy_block
    test eax, eax
    js .bad
    cmp eax, dword [rsp + 200]
    jae .bad

    ; Build a block record at rsp+0 (cleared so optional outputs are null).
    lea rdi, [rsp + 0]
    xor eax, eax
    mov ecx, 19
    rep stosq
    mov eax, dword [rsp + 204]
    mov dword [rsp + CBB_R], eax
    mov eax, dword [rsp + 208]
    mov dword [rsp + CBB_C], eax
    mov rax, qword [rbx + CFB_SKIP]
    mov qword [rsp + CBB_SKIP], rax
    mov eax, dword [rbx + CFB_SKIP_STRIDE]
    mov dword [rsp + CBB_SKIP_STRIDE], eax
    mov ecx, dword [rsp + 212]
    mov rax, qword [rbx + CFB_YPRI]
    mov eax, dword [rax + rcx*4]
    mov dword [rsp + CBB_Y_PRI], eax
    mov rax, qword [rbx + CFB_YSEC]
    mov eax, dword [rax + rcx*4]
    mov dword [rsp + CBB_Y_SEC], eax
    mov rax, qword [rbx + CFB_UVPRI]
    mov eax, dword [rax + rcx*4]
    mov dword [rsp + CBB_UV_PRI], eax
    mov rax, qword [rbx + CFB_UVSEC]
    mov eax, dword [rax + rcx*4]
    mov dword [rsp + CBB_UV_SEC], eax
    mov eax, dword [rbx + CFB_DAMP]
    mov dword [rsp + CBB_DAMP], eax
    mov eax, dword [rbx + CFB_BITDEPTH]
    mov dword [rsp + CBB_BITDEPTH], eax
    mov eax, dword [rbx + CFB_SUBX]
    mov dword [rsp + CBB_SUBX], eax
    mov eax, dword [rbx + CFB_SUBY]
    mov dword [rsp + CBB_SUBY], eax
    mov eax, dword [rbx + CFB_NUMPLANES]
    mov dword [rsp + CBB_NUMPLANES], eax
    mov rax, qword [rbx + CFB_SRC_Y]
    mov qword [rsp + CBB_SRC_Y], rax
    mov rax, qword [rbx + CFB_SRC_U]
    mov qword [rsp + CBB_SRC_U], rax
    mov rax, qword [rbx + CFB_SRC_V]
    mov qword [rsp + CBB_SRC_V], rax
    mov rax, qword [rbx + CFB_DST_Y]
    mov qword [rsp + CBB_DST_Y], rax
    mov rax, qword [rbx + CFB_DST_U]
    mov qword [rsp + CBB_DST_U], rax
    mov rax, qword [rbx + CFB_DST_V]
    mov qword [rsp + CBB_DST_V], rax
    mov eax, dword [rbx + CFB_STRIDE_Y]
    mov dword [rsp + CBB_STRIDE_Y], eax
    mov eax, dword [rbx + CFB_STRIDE_U]
    mov dword [rsp + CBB_STRIDE_U], eax
    mov eax, dword [rbx + CFB_STRIDE_V]
    mov dword [rsp + CBB_STRIDE_V], eax
    mov eax, dword [rbx + CFB_MI_COL_START]
    mov dword [rsp + CBB_MI_COL_START], eax
    mov eax, dword [rbx + CFB_MI_ROW_START]
    mov dword [rsp + CBB_MI_ROW_START], eax
    mov eax, dword [rbx + CFB_MI_COL_END]
    mov dword [rsp + CBB_MI_COL_END], eax
    mov eax, dword [rbx + CFB_MI_ROW_END]
    mov dword [rsp + CBB_MI_ROW_END], eax
    lea rdi, [rsp + 0]
    call av1_cdef_block
    test eax, eax
    jnz .bad
    jmp .next_col

.copy_block:
    ; Copy the 8x8 luma and 4x4 chroma blocks unchanged.
    mov r12d, dword [rsp + 204]
    shl r12d, 2
    mov r13d, dword [rsp + 208]
    shl r13d, 2
    xor r14d, r14d                  ; i
.copy_y:
    cmp r14d, 8
    jae .copy_c
    mov eax, r12d
    add eax, r14d
    imul eax, dword [rbx + CFB_STRIDE_Y]
    add eax, r13d
    mov r10, qword [rbx + CFB_SRC_Y]
    mov r11, qword [rbx + CFB_DST_Y]
    mov ecx, 8
    xor r15d, r15d
.copy_y_col:
    mov dx, word [r10 + rax*2]
    mov word [r11 + rax*2], dx
    inc eax
    inc r15d
    cmp r15d, ecx
    jl .copy_y_col
    inc r14d
    jmp .copy_y
.copy_c:
    cmp dword [rbx + CFB_NUMPLANES], 1
    je .next_col
    mov eax, dword [rbx + CFB_SUBY]
    mov ecx, eax
    mov eax, 1
    shl eax, cl
    mov dword [rsp + 216], eax      ; subY scale
    mov eax, dword [rbx + CFB_SUBX]
    mov ecx, eax
    mov eax, 1
    shl eax, cl
    mov dword [rsp + 220], eax      ; subX scale
    ; chroma origin
    mov r12d, dword [rsp + 204]
    shl r12d, 2
    mov ecx, dword [rbx + CFB_SUBY]
    shr r12d, cl
    mov r13d, dword [rsp + 208]
    shl r13d, 2
    mov ecx, dword [rbx + CFB_SUBX]
    shr r13d, cl
    mov edi, 0
.plane_c:
    cmp edi, 2
    jae .next_col
    mov eax, edi
    test eax, eax
    jnz .plane_u
    mov r10, qword [rbx + CFB_SRC_U]
    mov r11, qword [rbx + CFB_DST_U]
    mov r9d, dword [rbx + CFB_STRIDE_U]
    jmp .plane_ready
.plane_u:
    mov r10, qword [rbx + CFB_SRC_V]
    mov r11, qword [rbx + CFB_DST_V]
    mov r9d, dword [rbx + CFB_STRIDE_V]
.plane_ready:
    xor r14d, r14d
.copy_c_row:
    mov eax, 8
    mov ecx, dword [rbx + CFB_SUBY]
    shr eax, cl
    cmp r14d, eax
    jae .next_plane
    mov eax, r12d
    add eax, r14d
    imul eax, r9d
    add eax, r13d
    mov ecx, 8
    cmp dword [rbx + CFB_SUBX], 0
    je .copy_c_width
    mov ecx, 4
.copy_c_width:
    xor r15d, r15d
.copy_c_col:
    mov dx, word [r10 + rax*2]
    mov word [r11 + rax*2], dx
    inc eax
    inc r15d
    cmp r15d, ecx
    jl .copy_c_col
    inc r14d
    jmp .copy_c_row
.next_plane:
    inc edi
    jmp .plane_c

.next_col:
    add dword [rsp + 208], 2
    jmp .col_loop
.next_row:
    add dword [rsp + 204], 2
    jmp .row_loop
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
; AVX2 deringing filter (7.15.3), same record ABI as av1_cdef_filter.
;
; Method (dav1d src/x86/cdef_avx2.asm, cdef_filter_8x8 / 4x4): each plane
; block is first copied into a 12 x 32-byte i16 work area with a 2-sample
; border; every border sample the spec treats as unavailable (CdefAvailable
; false, the 7.15.2 filter-region rule evaluated once per row and per
; column - it is separable) holds the marker CDEF_UNAVAIL = 0xC000.  Then
; two rows (w = 8) or four rows (w = 4) form one ymm of 16 lanes and the 12
; taps are applied with fixed byte offsets:
;   constrain(d, t, s) = sign(d) * Clip3(0, |d|, t - (|d| >> s))
; (vpabsw / vpsrlw / vpmaxsw / vpminsw / vpsignw).  The marker is exact:
; |0xC000 - x| >= 16384 - 1023 and s <= 8 give |d| >> s >= 63 > t (t <=
; 15 << 2), so an unavailable tap contributes 0; as i16 it is the smallest
; value (never the vpmaxsw maximum) and as u16 the largest (never the
; vpminuw minimum), so min/max see only available taps as the spec's do.
; The sum of the 12 weighted terms is at most 6 * 60 * 2 + 3 * 16 * 2 <
; 2^15 in i16.
; ===========================================================================

public av1_cdef_filter_avx2

CDEF_UNAVAIL = 0xC000

; frame (rbp-relative is avoided: rsp is 32-aligned, locals above the tile)
CA_TMP     = 0      ; 12 rows x 32 bytes, element (i, j) i, j >= -2 at
                    ; (i + 2) * 32 + (j + 2) * 2
CA_REC     = 384
CA_SRC     = 392
CA_DST     = 400
CA_STRIDE  = 408    ; bytes
CA_X0      = 412
CA_Y0      = 416
CA_W       = 420
CA_H       = 424
CA_SUBX    = 428
CA_SUBY    = 432
CA_PRI     = 436
CA_SEC     = 440
CA_DAMP    = 444
CA_DIR     = 448
CA_CSHIFT  = 452
CA_NP      = 456
CA_PLANE   = 460
CA_ROWAV   = 464    ; 12 bytes
CA_COLAV   = 480    ; 12 bytes
CA_OFF     = 496    ; 12 x i64 tap byte offsets
CA_CEN     = 608    ; the block's own samples, same layout as CA_TMP: the
                    ; centre is read even where the filter-region rule would
                    ; call it unavailable (a block reaching past the region)
CA_SIZE    = 992

; ymm1 = tap, ymm0 = centre; ymm5 += weight(constrain(tap - centre)); ymm6 =
; max, ymm15 = min.  thr = threshold words, sh = xmm shift count, wop = the
; weighting instruction(s) on ymm4.  Clobbers ymm2-4.
macro CDEF_TAP thr, sh, wop {
    vpsubw  ymm2, ymm1, ymm0
    vpabsw  ymm3, ymm2
    vpsrlw  ymm4, ymm3, sh
    vpsubw  ymm4, thr, ymm4
    vpmaxsw ymm4, ymm4, ymm8
    vpminsw ymm4, ymm4, ymm3
    vpsignw ymm4, ymm4, ymm2
    wop
    vpaddw  ymm5, ymm5, ymm4
    vpmaxsw ymm6, ymm6, ymm1
    vpminuw ymm15, ymm15, ymm1
}

; Load the 16 lanes of tap offset reg (bytes, relative to rsi = work row i,
; block column 0) into ymm1: w = 8 two rows, w = 4 four rows.  Clobbers xmm2.
macro CDEF_LOAD W, reg {
if W = 8
    vmovdqu xmm1, [rsi + reg]
    vinserti128 ymm1, ymm1, [rsi + reg + 32], 1
else
    vmovq   xmm1, [rsi + reg]
    vmovhps xmm1, xmm1, [rsi + reg + 32]
    vmovq   xmm2, [rsi + reg + 64]
    vmovhps xmm2, xmm2, [rsi + reg + 96]
    vinserti128 ymm1, ymm1, xmm2, 1
end if
}

; Filter rows of one plane block from the work area into rdi (dst row 0),
; rdx = dst stride bytes, ecx = rows.
macro CDEF_ROWS W {
    local .loop
    lea rsi, [rsp + CA_TMP + 2 * 32 + 2 * 2]
.loop:
    mov rax, CA_CEN - CA_TMP
    CDEF_LOAD W, rax
    vmovdqa ymm0, ymm1
    vmovdqa ymm6, ymm1
    vmovdqa ymm15, ymm1
    vpxor   ymm5, ymm5, ymm5
    mov rax, [rsp + CA_OFF + 0 * 8]
    CDEF_LOAD W, rax
    CDEF_TAP ymm14, xmm13, <vpmullw ymm4, ymm4, ymm10>
    mov rax, [rsp + CA_OFF + 1 * 8]
    CDEF_LOAD W, rax
    CDEF_TAP ymm14, xmm13, <vpmullw ymm4, ymm4, ymm10>
    mov rax, [rsp + CA_OFF + 2 * 8]
    CDEF_LOAD W, rax
    CDEF_TAP ymm14, xmm13, <vpmullw ymm4, ymm4, ymm9>
    mov rax, [rsp + CA_OFF + 3 * 8]
    CDEF_LOAD W, rax
    CDEF_TAP ymm14, xmm13, <vpmullw ymm4, ymm4, ymm9>
    mov rax, [rsp + CA_OFF + 4 * 8]
    CDEF_LOAD W, rax
    CDEF_TAP ymm12, xmm11, <vpaddw ymm4, ymm4, ymm4>
    mov rax, [rsp + CA_OFF + 5 * 8]
    CDEF_LOAD W, rax
    CDEF_TAP ymm12, xmm11, <vpaddw ymm4, ymm4, ymm4>
    mov rax, [rsp + CA_OFF + 6 * 8]
    CDEF_LOAD W, rax
    CDEF_TAP ymm12, xmm11, <vpaddw ymm4, ymm4, ymm4>
    mov rax, [rsp + CA_OFF + 7 * 8]
    CDEF_LOAD W, rax
    CDEF_TAP ymm12, xmm11, <vpaddw ymm4, ymm4, ymm4>
    mov rax, [rsp + CA_OFF + 8 * 8]
    CDEF_LOAD W, rax
    CDEF_TAP ymm12, xmm11, <>
    mov rax, [rsp + CA_OFF + 9 * 8]
    CDEF_LOAD W, rax
    CDEF_TAP ymm12, xmm11, <>
    mov rax, [rsp + CA_OFF + 10 * 8]
    CDEF_LOAD W, rax
    CDEF_TAP ymm12, xmm11, <>
    mov rax, [rsp + CA_OFF + 11 * 8]
    CDEF_LOAD W, rax
    CDEF_TAP ymm12, xmm11, <>
    ; y = Clip3(min, max, x + ((8 + sum - (sum < 0)) >> 4))
    vpsraw  ymm1, ymm5, 15
    vpaddw  ymm5, ymm5, ymm1
    vpaddw  ymm5, ymm5, ymm7
    vpsraw  ymm5, ymm5, 4
    vpaddw  ymm5, ymm5, ymm0
    vpminsw ymm5, ymm5, ymm6
    vpmaxsw ymm5, ymm5, ymm15
if W = 8
    vmovdqu [rdi], xmm5
    vextracti128 [rdi + rdx], ymm5, 1
    lea rdi, [rdi + rdx * 2]
    add rsi, 2 * 32
    sub ecx, 2
else
    vmovq   [rdi], xmm5
    vmovhps [rdi + rdx], xmm5
    lea rdi, [rdi + rdx * 2]
    vextracti128 xmm1, ymm5, 1
    vmovq   [rdi], xmm1
    vmovhps [rdi + rdx], xmm1
    lea rdi, [rdi + rdx * 2]
    add rsi, 4 * 32
    sub ecx, 4
end if
    jnz .loop
}

av1_cdef_filter_avx2:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov rbp, rsp
    and rsp, -32
    sub rsp, CA_SIZE
    CDF_VALIDATE .bad
    mov [rsp + CA_REC], rdi
    mov eax, [rdi + CDF_BITDEPTH]
    sub eax, 8
    mov [rsp + CA_CSHIFT], eax
    mov eax, [rdi + CDF_NUMPLANES]
    mov [rsp + CA_NP], eax
    vpxor ymm8, ymm8, ymm8
    vpcmpeqw ymm7, ymm7, ymm7
    vpsrlw  ymm7, ymm7, 15
    vpsllw  ymm7, ymm7, 3                   ; words 8
    mov dword [rsp + CA_PLANE], 0
.plane:
    mov rbx, [rsp + CA_REC]
    mov r14d, [rsp + CA_PLANE]
    test r14d, r14d
    jnz .chroma
    mov rax, [rbx + CDF_SRC_Y]
    mov rcx, [rbx + CDF_DST_Y]
    mov edx, [rbx + CDF_STRIDE_Y]
    xor r8d, r8d                            ; subX
    xor r9d, r9d                            ; subY
    mov r10d, [rbx + CDF_PRI_Y]
    mov r11d, [rbx + CDF_SEC_Y]
    mov r12d, [rbx + CDF_DAMP_Y]
    mov r13d, [rbx + CDF_DIR]
    jmp .plane_set
.chroma:
    mov rax, [rbx + CDF_SRC_U]
    mov rcx, [rbx + CDF_DST_U]
    mov edx, [rbx + CDF_STRIDE_U]
    cmp r14d, 1
    je .chroma_u
    mov rax, [rbx + CDF_SRC_V]
    mov rcx, [rbx + CDF_DST_V]
    mov edx, [rbx + CDF_STRIDE_V]
.chroma_u:
    mov r8d, [rbx + CDF_SUBX]
    mov r9d, [rbx + CDF_SUBY]
    mov r10d, [rbx + CDF_PRI_UV]
    mov r11d, [rbx + CDF_SEC_UV]
    mov r12d, [rbx + CDF_DAMP_UV]
    xor r13d, r13d
    test r10d, r10d
    jz .plane_set
    ; Cdef_Uv_Dir[subX][subY][yDir]
    lea r13d, [r8 * 2 + r9]
    shl r13d, 3
    add r13d, [rbx + CDF_YDIR]
    movzx r13d, byte [CDEF_UV_DIR + r13]
.plane_set:
    mov [rsp + CA_SRC], rax
    mov [rsp + CA_DST], rcx
    add edx, edx
    mov [rsp + CA_STRIDE], edx
    mov [rsp + CA_SUBX], r8d
    mov [rsp + CA_SUBY], r9d
    mov [rsp + CA_PRI], r10d
    mov [rsp + CA_SEC], r11d
    mov [rsp + CA_DAMP], r12d
    mov [rsp + CA_DIR], r13d
    ; x0 = (c * 4) >> subX, y0 = (r * 4) >> subY, w = 8 >> subX, h = 8 >> subY
    mov ecx, r8d
    mov eax, [rbx + CDF_C]
    shl eax, 2
    shr eax, cl
    mov [rsp + CA_X0], eax
    mov eax, 8
    shr eax, cl
    mov [rsp + CA_W], eax
    mov ecx, r9d
    mov eax, [rbx + CDF_R]
    shl eax, 2
    shr eax, cl
    mov [rsp + CA_Y0], eax
    mov eax, 8
    shr eax, cl
    mov [rsp + CA_H], eax
    cmp dword [rbx + CDF_SKIP], 0
    jne .copy
    ; availability of the work rows / columns (7.15.2 is_inside_filter_region)
    xor esi, esi
.rowav:
    mov eax, [rsp + CA_Y0]
    lea eax, [rax + rsi - 2]
    mov ecx, [rsp + CA_SUBY]
    shl eax, cl
    sar eax, 2
    xor ecx, ecx
    cmp eax, [rbx + CDF_MI_ROW_START]
    jl .rowav_set
    cmp eax, [rbx + CDF_MI_ROW_END]
    jge .rowav_set
    inc ecx
.rowav_set:
    mov [rsp + CA_ROWAV + rsi], cl
    inc esi
    mov eax, [rsp + CA_H]
    add eax, 4
    cmp esi, eax
    jb .rowav
    xor esi, esi
    mov r15d, 1                             ; every work column available
.colav:
    mov eax, [rsp + CA_X0]
    lea eax, [rax + rsi - 2]
    mov ecx, [rsp + CA_SUBX]
    shl eax, cl
    sar eax, 2
    xor ecx, ecx
    cmp eax, [rbx + CDF_MI_COL_START]
    jl .colav_set
    cmp eax, [rbx + CDF_MI_COL_END]
    jge .colav_set
    inc ecx
.colav_set:
    mov [rsp + CA_COLAV + rsi], cl
    and r15d, ecx
    inc esi
    mov eax, [rsp + CA_W]
    add eax, 4
    cmp esi, eax
    jb .colav
    ; work rows: source row y0 - 2 + i from column x0 - 2
    mov r12d, [rsp + CA_STRIDE]
    mov eax, [rsp + CA_Y0]
    sub eax, 2
    movsxd rax, eax
    imul rax, r12
    mov r13, [rsp + CA_SRC]
    add r13, rax
    mov eax, [rsp + CA_X0]
    lea r13, [r13 + rax * 2 - 4]            ; &src[y0 - 2][x0 - 2]
    mov eax, CDEF_UNAVAIL
    vmovd   xmm3, eax
    vpbroadcastw ymm3, xmm3
    lea rdi, [rsp + CA_TMP]
    xor esi, esi
.fill_row:
    cmp byte [rsp + CA_ROWAV + rsi], 0
    je .fill_marker
    test r15d, r15d
    jz .fill_cols
    cmp dword [rsp + CA_W], 8
    jne .fill_w4
    vmovdqu ymm1, [r13]
    vmovdqu [rdi], ymm1
    jmp .fill_next
.fill_w4:
    vmovdqu xmm1, [r13]
    vmovdqu [rdi], xmm1
    jmp .fill_next
.fill_cols:
    xor ecx, ecx
.fill_col:
    mov eax, CDEF_UNAVAIL
    cmp byte [rsp + CA_COLAV + rcx], 0
    je .fill_put
    movzx eax, word [r13 + rcx * 2]
.fill_put:
    mov [rdi + rcx * 2], ax
    inc ecx
    mov eax, [rsp + CA_W]
    add eax, 4
    cmp ecx, eax
    jb .fill_col
    jmp .fill_next
.fill_marker:
    vmovdqu [rdi], ymm3
.fill_next:
    add r13, r12
    add rdi, 32
    inc esi
    mov eax, [rsp + CA_H]
    add eax, 4
    cmp esi, eax
    jb .fill_row
    ; centre samples (rows y0 .. y0 + h - 1, columns x0 .. x0 + w - 1)
    mov eax, [rsp + CA_Y0]
    imul rax, r12
    mov rsi, [rsp + CA_SRC]
    add rsi, rax
    mov eax, [rsp + CA_X0]
    lea rsi, [rsi + rax * 2]
    lea rdi, [rsp + CA_CEN + 2 * 32 + 2 * 2]
    mov ecx, [rsp + CA_H]
.cen_row:
    cmp dword [rsp + CA_W], 8
    jne .cen4
    vmovdqu xmm1, [rsi]
    vmovdqu [rdi], xmm1
    jmp .cen_next
.cen4:
    vmovq xmm1, [rsi]
    vmovq [rdi], xmm1
.cen_next:
    add rsi, r12
    add rdi, 32
    dec ecx
    jnz .cen_row
    ; thresholds, damping shifts, tap weights
    mov eax, [rsp + CA_PRI]
    vmovd   xmm14, eax
    vpbroadcastw ymm14, xmm14
    xor edx, edx
    test eax, eax
    jz .pri_shift
    bsr ecx, eax
    mov edx, [rsp + CA_DAMP]
    sub edx, ecx
    mov ecx, 0
    cmovs edx, ecx
.pri_shift:
    vmovd   xmm13, edx
    mov eax, [rsp + CA_SEC]
    vmovd   xmm12, eax
    vpbroadcastw ymm12, xmm12
    xor edx, edx
    test eax, eax
    jz .sec_shift
    bsr ecx, eax
    mov edx, [rsp + CA_DAMP]
    sub edx, ecx
    mov ecx, 0
    cmovs edx, ecx
.sec_shift:
    vmovd   xmm11, edx
    ; Cdef_Pri_Taps[(priStr >> coeffShift) & 1]
    mov eax, [rsp + CA_PRI]
    mov ecx, [rsp + CA_CSHIFT]
    shr eax, cl
    and eax, 1
    mov ecx, [CDEF_PRI_TAPS + rax * 8]
    vmovd   xmm10, ecx
    vpbroadcastw ymm10, xmm10
    mov ecx, [CDEF_PRI_TAPS + rax * 8 + 4]
    vmovd   xmm9, ecx
    vpbroadcastw ymm9, xmm9
    ; tap offsets: primary k = 0 (+, -), k = 1 (+, -) along dir, secondary
    ; k = 0 at dir + 2 (+, -), dir - 2 (+, -), then k = 1 likewise
    mov r8d, [rsp + CA_DIR]
    mov edi, r8d
    mov esi, 0
    call cdef_tap_off
    mov [rsp + CA_OFF + 0 * 8], rax
    neg rax
    mov [rsp + CA_OFF + 1 * 8], rax
    mov esi, 1
    call cdef_tap_off
    mov [rsp + CA_OFF + 2 * 8], rax
    neg rax
    mov [rsp + CA_OFF + 3 * 8], rax
    lea edi, [r8 + 2]
    and edi, 7
    mov esi, 0
    call cdef_tap_off
    mov [rsp + CA_OFF + 4 * 8], rax
    neg rax
    mov [rsp + CA_OFF + 5 * 8], rax
    mov esi, 1
    call cdef_tap_off
    mov [rsp + CA_OFF + 8 * 8], rax
    neg rax
    mov [rsp + CA_OFF + 9 * 8], rax
    lea edi, [r8 - 2]
    and edi, 7
    mov esi, 0
    call cdef_tap_off
    mov [rsp + CA_OFF + 6 * 8], rax
    neg rax
    mov [rsp + CA_OFF + 7 * 8], rax
    mov esi, 1
    call cdef_tap_off
    mov [rsp + CA_OFF + 10 * 8], rax
    neg rax
    mov [rsp + CA_OFF + 11 * 8], rax
    ; destination block
    mov edx, [rsp + CA_STRIDE]
    mov eax, [rsp + CA_Y0]
    imul rax, rdx
    mov rdi, [rsp + CA_DST]
    add rdi, rax
    mov eax, [rsp + CA_X0]
    lea rdi, [rdi + rax * 2]
    mov ecx, [rsp + CA_H]
    cmp dword [rsp + CA_W], 8
    jne .w4
    CDEF_ROWS 8
    jmp .plane_done
.w4:
    CDEF_ROWS 4
    jmp .plane_done
.copy:
    mov edx, [rsp + CA_STRIDE]
    mov eax, [rsp + CA_Y0]
    imul rax, rdx
    mov ecx, [rsp + CA_X0]
    lea rax, [rax + rcx * 2]
    mov rsi, [rsp + CA_SRC]
    add rsi, rax
    mov rdi, [rsp + CA_DST]
    add rdi, rax
    mov ecx, [rsp + CA_H]
.copy_row:
    cmp dword [rsp + CA_W], 8
    jne .copy4
    vmovdqu xmm1, [rsi]
    vmovdqu [rdi], xmm1
    jmp .copy_next
.copy4:
    vmovq   xmm1, [rsi]
    vmovq   [rdi], xmm1
.copy_next:
    add rsi, rdx
    add rdi, rdx
    dec ecx
    jnz .copy_row
.plane_done:
    inc dword [rsp + CA_PLANE]
    mov eax, [rsp + CA_PLANE]
    cmp eax, [rsp + CA_NP]
    jb .plane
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

; cdef_tap_off(edi = direction, esi = k) -> rax = byte offset of the tap
; (+1 sign) in the 32-byte-row work area: (Cdef_Directions[dir][k][0] * 16 +
; Cdef_Directions[dir][k][1]) * 2.  Clobbers rcx.
cdef_tap_off:
    mov eax, edi
    shl eax, 4
    lea eax, [rax + rsi * 8]
    movsxd rcx, dword [CDEF_DIRECTIONS + rax]
    shl rcx, 5
    movsxd rax, dword [CDEF_DIRECTIONS + rax + 4]
    lea rax, [rcx + rax * 2]
    ret

; ===========================================================================
; AVX2 direction search (7.15.2), same record ABI as av1_cdef_direction.
;
; The eight rows x = (s >> (BitDepth - 8)) - 128 are kept as i16 vectors;
; each partial[d][] line sum is formed by shifting whole rows (or row-pair
; sums, or column-pair sums from vphaddw) by their diagonal offset with
; vpslldq / vpsrldq into a 16-lane (lo, hi) accumulator, the scheme of
; dav1d's cdef_dir SSE/AVX2 kernels (src/x86/cdef_sse.asm).  Every line sum
; covers at most 8 samples (|sum| <= 1024, exact in i16).  The costs
; sum_k partial^2 * Div_Table weight are formed with vpmulld in i32: the
; largest cost is below 128^2 * 840 * 56 + 128^2 * 64 * 105 < 2^30, so
; the u32 lanes hold the exact values the scalar kernel forms in 64 bits.
; Ties keep the earlier direction (strict greater-than scan, as the spec).
; ===========================================================================

section '.rodata' align 32
cdir_w04_lo: dd 840, 420, 280, 210, 168, 140, 120, 105
cdir_w04_hi: dd 120, 140, 168, 210, 280, 420, 840, 0
cdir_w26:    dd 105, 105, 105, 105, 105, 105, 105, 105
cdir_wodd_lo: dd 420, 210, 140, 105, 105, 105, 105, 105
cdir_wodd_hi: dd 140, 210, 420, 0, 0, 0, 0, 0
cdir_rev8:   db 14, 15, 12, 13, 10, 11, 8, 9, 6, 7, 4, 5, 2, 3, 0, 1
cdir_rev4:   db 6, 7, 4, 5, 2, 3, 0, 1
             db 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80

section '.text' executable

; cost of one direction: lo / hi = the 16 line sums (i16), weights wlo / whi
; (whi = 0: no high half) -> [rsp + slot * 32] 8 x u32 to be summed.
macro CDIR_COST lo, hi, wlo, whi, slot {
    vpmovsxwd ymm14, lo
    vpmulld ymm14, ymm14, ymm14
    vpmulld ymm14, ymm14, [wlo]
if whi eq 0
else
    vpmovsxwd ymm15, hi
    vpmulld ymm15, ymm15, ymm15
    vpmulld ymm15, ymm15, [whi]
    vpaddd  ymm14, ymm14, ymm15
end if
    vmovdqa [rsp + slot * 32], ymm14
}

; lo (xmm12) / hi (xmm13) = sum over n of the vectors V(n) shifted up by
; S(n) lanes; V(n) / S(n) are given by the macro arguments as eight
; (vector, shift) pairs.  Clobbers xmm11.
macro CDIR_DIAG v0, s0, v1, s1, v2, s2, v3, s3, v4, s4, v5, s5, v6, s6, v7, s7 {
    vpxor   xmm12, xmm12, xmm12
    vpxor   xmm13, xmm13, xmm13
    irp p, <v0, s0>, <v1, s1>, <v2, s2>, <v3, s3>, <v4, s4>, <v5, s5>, <v6, s6>, <v7, s7> \{
        CDIR_SHIFT_ADD p
    \}
}
macro CDIR_SHIFT_ADD v, sh {
if v eq
else if sh = 0
    vpaddw  xmm12, xmm12, v
else
    vpslldq xmm11, v, 2 * (sh)
    vpaddw  xmm12, xmm12, xmm11
    vpsrldq xmm11, v, 16 - 2 * (sh)
    vpaddw  xmm13, xmm13, xmm11
end if
}

av1_cdef_direction_avx2:
    push rbp
    mov rbp, rsp
    and rsp, -32
    sub rsp, 8 * 32 + 64
    test rdi, rdi
    jz .bad
    mov rsi, [rdi + CDD_SRC]
    test rsi, rsi
    jz .bad
    mov edx, [rdi + CDD_STRIDE]
    test edx, edx
    jz .bad
    mov ecx, [rdi + CDD_BITDEPTH]
    cmp ecx, 8
    je .bd_ok
    cmp ecx, 10
    jne .bad
.bd_ok:
    cmp qword [rdi + CDD_DIR], 0
    je .bad
    cmp qword [rdi + CDD_VAR], 0
    je .bad
    sub ecx, 8
    vmovd   xmm15, ecx
    add edx, edx                            ; stride bytes
    mov eax, [rdi + CDD_Y0]
    imul rax, rdx
    add rsi, rax
    mov eax, [rdi + CDD_X0]
    lea rsi, [rsi + rax * 2]
    mov eax, 128
    vmovd   xmm14, eax
    vpbroadcastw xmm14, xmm14
    ; rows xmm0..xmm7 = (s >> coeffShift) - 128
    irp r, xmm0, xmm1, xmm2, xmm3, xmm4, xmm5, xmm6, xmm7 {
        vmovdqu r, [rsi]
        vpsrlw  r, r, xmm15
        vpsubw  r, r, xmm14
        add     rsi, rdx
    }
    ; partial[0][i + j]
    CDIR_DIAG xmm0, 0, xmm1, 1, xmm2, 2, xmm3, 3, xmm4, 4, xmm5, 5, xmm6, 6, xmm7, 7
    CDIR_COST xmm12, xmm13, cdir_w04_lo, cdir_w04_hi, 0
    ; partial[6][j] = column sums, partial[2][i] = row sums
    vpaddw  xmm8, xmm0, xmm1
    vpaddw  xmm9, xmm2, xmm3
    vpaddw  xmm8, xmm8, xmm9
    vpaddw  xmm9, xmm4, xmm5
    vpaddw  xmm10, xmm6, xmm7
    vpaddw  xmm9, xmm9, xmm10
    vpaddw  xmm8, xmm8, xmm9
    CDIR_COST xmm8, 0, cdir_w26, 0, 6
    vphaddw xmm8, xmm0, xmm1
    vphaddw xmm9, xmm2, xmm3
    vphaddw xmm10, xmm4, xmm5
    vphaddw xmm11, xmm6, xmm7
    vphaddw xmm8, xmm8, xmm9
    vphaddw xmm10, xmm10, xmm11
    vphaddw xmm8, xmm8, xmm10
    CDIR_COST xmm8, 0, cdir_w26, 0, 2
    ; partial[7][i/2 + j] and partial[5][3 - i/2 + j] over row pairs
    vpaddw  xmm8, xmm0, xmm1
    vpaddw  xmm9, xmm2, xmm3
    vpaddw  xmm10, xmm4, xmm5
    vpaddw  xmm15, xmm6, xmm7
    CDIR_DIAG xmm8, 0, xmm9, 1, xmm10, 2, xmm15, 3, , , , , , , ,
    CDIR_COST xmm12, xmm13, cdir_wodd_lo, cdir_wodd_hi, 7
    vpaddw  xmm8, xmm0, xmm1
    vpaddw  xmm9, xmm2, xmm3
    vpaddw  xmm10, xmm4, xmm5
    vpaddw  xmm15, xmm6, xmm7
    CDIR_DIAG xmm8, 3, xmm9, 2, xmm10, 1, xmm15, 0, , , , , , , ,
    CDIR_COST xmm12, xmm13, cdir_wodd_lo, cdir_wodd_hi, 5
    ; partial[4][7 + i - j]: reversed rows
    vmovdqa xmm8, [cdir_rev8]
    irp r, xmm0, xmm1, xmm2, xmm3, xmm4, xmm5, xmm6, xmm7 {
        vpshufb r, r, xmm8
    }
    CDIR_DIAG xmm0, 0, xmm1, 1, xmm2, 2, xmm3, 3, xmm4, 4, xmm5, 5, xmm6, 6, xmm7, 7
    CDIR_COST xmm12, xmm13, cdir_w04_lo, cdir_w04_hi, 4
    ; column pairs of the reversed rows: rcp_i[m] = pair (3 - m) of row i,
    ; so partial[3][3 + i - j/2] = sum_i rcp_i shifted by i; reversing them
    ; again gives the pairs in order for partial[1][i + j/2]
    vpxor   xmm9, xmm9, xmm9
    irp r, xmm0, xmm1, xmm2, xmm3, xmm4, xmm5, xmm6, xmm7 {
        vphaddw r, r, xmm9
    }
    CDIR_DIAG xmm0, 0, xmm1, 1, xmm2, 2, xmm3, 3, xmm4, 4, xmm5, 5, xmm6, 6, xmm7, 7
    CDIR_COST xmm12, xmm13, cdir_wodd_lo, cdir_wodd_hi, 3
    vmovdqa xmm8, [cdir_rev4]
    irp r, xmm0, xmm1, xmm2, xmm3, xmm4, xmm5, xmm6, xmm7 {
        vpshufb r, r, xmm8
    }
    CDIR_DIAG xmm0, 0, xmm1, 1, xmm2, 2, xmm3, 3, xmm4, 4, xmm5, 5, xmm6, 6, xmm7, 7
    CDIR_COST xmm12, xmm13, cdir_wodd_lo, cdir_wodd_hi, 1
    ; cost[d] = horizontal sums of the eight slots
    vmovdqa ymm0, [rsp + 0 * 32]
    vmovdqa ymm1, [rsp + 1 * 32]
    vmovdqa ymm2, [rsp + 2 * 32]
    vmovdqa ymm3, [rsp + 3 * 32]
    vphaddd ymm0, ymm0, ymm1
    vphaddd ymm2, ymm2, ymm3
    vphaddd ymm0, ymm0, ymm2
    vmovdqa ymm4, [rsp + 4 * 32]
    vmovdqa ymm5, [rsp + 5 * 32]
    vmovdqa ymm6, [rsp + 6 * 32]
    vmovdqa ymm7, [rsp + 7 * 32]
    vphaddd ymm4, ymm4, ymm5
    vphaddd ymm6, ymm6, ymm7
    vphaddd ymm4, ymm4, ymm6
    vperm2i128 ymm1, ymm0, ymm4, 0x20
    vperm2i128 ymm2, ymm0, ymm4, 0x31
    vpaddd  ymm1, ymm1, ymm2                ; cost[0..7]
    vmovdqa [rsp], ymm1
    xor r8d, r8d                            ; best dir
    xor r9d, r9d                            ; best cost
    xor eax, eax
.select:
    mov ecx, [rsp + rax * 4]
    cmp ecx, r9d
    jbe .next
    mov r9d, ecx
    mov r8d, eax
.next:
    inc eax
    cmp eax, 8
    jb .select
    lea eax, [r8 + 4]
    and eax, 7
    mov edx, r9d
    sub edx, [rsp + rax * 4]
    shr edx, 10
    mov rax, [rdi + CDD_DIR]
    mov [rax], r8d
    mov rax, [rdi + CDD_VAR]
    mov [rax], edx
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    vzeroupper
    mov rsp, rbp
    pop rbp
    ret
