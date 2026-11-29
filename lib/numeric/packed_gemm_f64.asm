; packed_gemm_f64.asm - packed f64 GEMM parts, TRSM, SYRK and transpose.
; See packed_gemm_f64.inc for the packed layouts, result and API contracts.

format ELF64
use64

include '../../defs.inc'
include 'packed_gemm_f64.inc'

public gemm_packed_f64_plan
public gemm_packed_f64_part
public gemm_packed_f64_merge
public trsm_lower_f64
public syrk_lower_f64
public transpose_f64

section '.text' executable

GEMM_FMA_CAPS = CAP_AVX2 or CAP_FMA
GEMM_TILE_BYTES = GEMM_MR * GEMM_NR * 8

; ---------------------------------------------------------------------------
; gemm_packed_f64_plan(rdi=ctx, esi=parts) -> eax PG_OK/PG_EINVAL
gemm_packed_f64_plan:
    test rdi, rdi
    jz .bad_early
    test esi, esi
    jz .bad_early
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov rbx, rdi
    mov r15d, esi                   ; parts
    cmp qword [rbx + GEMM_A], 0
    je .bad
    cmp qword [rbx + GEMM_B], 0
    je .bad
    cmp qword [rbx + GEMM_C], 0
    je .bad
    mov r12, [rbx + GEMM_M]
    test r12, r12
    jz .bad
    mov r13, [rbx + GEMM_N]
    test r13, r13
    jz .bad
    mov r14, [rbx + GEMM_K]
    test r14, r14
    jz .bad
    cmp [rbx + GEMM_LDA], r14       ; lda >= k
    jb .bad
    cmp [rbx + GEMM_LDB], r13       ; ldb >= n
    jb .bad
    cmp [rbx + GEMM_LDC], r13       ; ldc >= n
    jb .bad
    ; Spans end at ptr + ((rows - 1)*ld + cols)*8; C may meet neither A nor B.
    mov rbp, r12
    dec rbp
    imul rbp, [rbx + GEMM_LDC]
    add rbp, r13
    shl rbp, 3
    add rbp, [rbx + GEMM_C]         ; C end
    mov rax, r12
    dec rax
    imul rax, [rbx + GEMM_LDA]
    add rax, r14
    shl rax, 3
    add rax, [rbx + GEMM_A]         ; A end
    cmp [rbx + GEMM_C], rax
    jae .a_ok
    cmp [rbx + GEMM_A], rbp
    jb .bad
.a_ok:
    mov rax, r14
    dec rax
    imul rax, [rbx + GEMM_LDB]
    add rax, r13
    shl rax, 3
    add rax, [rbx + GEMM_B]         ; B end
    cmp [rbx + GEMM_C], rax
    jae .b_ok
    cmp [rbx + GEMM_B], rbp
    jb .bad
.b_ok:
    ; Micro-tile rows MB = ceil(m/MR) and columns NB = ceil(n/NR).
    lea rax, [r12 + GEMM_MR - 1]
    xor edx, edx
    mov ecx, GEMM_MR
    div rcx
    mov r8, rax                     ; MB
    lea r9, [r13 + GEMM_NR - 1]
    shr r9, 3                       ; NB
    ; Grid search over row tiles pr <= min(parts, MB) with column tiles
    ; pc = min(parts / pr, NB): most tiles first, then the fewest packed
    ; elements pr*n*k + pc*m*k (k is common and dropped).
    mov r11, r15
    cmp r11, r8
    jbe .pr_max_ok
    mov r11, r8
.pr_max_ok:
    xor esi, esi                    ; best tile count
    mov r10d, 1                     ; pr
.grid:
    cmp r10, r11
    ja .grid_done
    mov rax, r15
    xor edx, edx
    div r10
    cmp rax, r9
    jbe .pc_ok
    mov rax, r9
.pc_ok:
    mov rcx, rax                    ; pc
    imul rax, r10                   ; tiles
    mov rdx, r10
    imul rdx, r13
    mov rdi, rcx
    imul rdi, r12
    add rdx, rdi                    ; packing cost
    cmp rax, rsi
    jb .grid_next
    ja .grid_take
    cmp rdx, rbp
    jae .grid_next
.grid_take:
    mov rsi, rax
    mov rbp, rdx
    mov [rsp + 0], r10
    mov [rsp + 8], rcx
.grid_next:
    inc r10
    jmp .grid
.grid_done:
    mov [rbx + PT_PARTS], esi
    mov dword [rbx + PT_PHASE], 0
    mov rax, [rsp + 0]
    mov [rbx + GEMM_ROW_TILES], eax
    mov rcx, [rsp + 8]
    mov [rbx + GEMM_COL_TILES], ecx
    ; mc = min(MC, MR*ceil(MB/pr)), nc = min(NC, NR*ceil(NB/pc)).
    mov r10, rax
    lea rax, [r8 + r10 - 1]
    xor edx, edx
    div r10
    imul rax, GEMM_MR
    cmp rax, GEMM_MC
    jbe .mc_ok
    mov eax, GEMM_MC
.mc_ok:
    mov rdi, rax                    ; mc
    lea rax, [r9 + rcx - 1]
    xor edx, edx
    div rcx
    shl rax, 3
    cmp rax, GEMM_NC
    jbe .nc_ok
    mov eax, GEMM_NC
.nc_ok:
    add rdi, rax                    ; mc + nc
    mov rax, r14
    cmp rax, GEMM_KC
    jbe .kc_ok
    mov eax, GEMM_KC
.kc_ok:
    imul rax, rdi
    shl rax, 3
    add rax, GEMM_TILE_BYTES + 64
    mov [rbx + PT_PART_WORK], rax
    mov qword [rbx + PT_SHARED_WORK], 0
    xor eax, eax
    jmp .out
.bad:
    mov eax, PG_EINVAL
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad_early:
    mov eax, PG_EINVAL
    ret

; gemm_packed_f64_merge(rdi=ctx) -> eax 0
gemm_packed_f64_merge:
    xor eax, eax
    ret

; ---------------------------------------------------------------------------
; Microkernels: C[0..5][0..7] (row stride r9 bytes at r8) = (r10 != 0 ? C :
; +0) plus the rcx >= 1 rank-1 updates of A micro-panel rsi (6 doubles per
; step) times B micro-panel rdx (8 doubles per step, 64-byte aligned), in
; ascending step order.  Preserve rbx, rbp, rsi, rdx, r8-r10, r12-r15;
; clobber rax, rcx, rdi, r11 and the vector registers.

; One k step of the 6x8 FMA tile: ymm0/ymm1 = B row, ymm2/ymm3 = A
; broadcasts, ymm4..ymm15 = accumulators (row r in ymm(4+2r), ymm(5+2r)).
macro gemm_fma_step a, b
{
    vmovapd ymm0, [r11 + b]
    vmovapd ymm1, [r11 + b + 32]
    vbroadcastsd ymm2, [rdi + a]
    vfmadd231pd ymm4, ymm0, ymm2
    vfmadd231pd ymm5, ymm1, ymm2
    vbroadcastsd ymm3, [rdi + a + 8]
    vfmadd231pd ymm6, ymm0, ymm3
    vfmadd231pd ymm7, ymm1, ymm3
    vbroadcastsd ymm2, [rdi + a + 16]
    vfmadd231pd ymm8, ymm0, ymm2
    vfmadd231pd ymm9, ymm1, ymm2
    vbroadcastsd ymm3, [rdi + a + 24]
    vfmadd231pd ymm10, ymm0, ymm3
    vfmadd231pd ymm11, ymm1, ymm3
    vbroadcastsd ymm2, [rdi + a + 32]
    vfmadd231pd ymm12, ymm0, ymm2
    vfmadd231pd ymm13, ymm1, ymm2
    vbroadcastsd ymm3, [rdi + a + 40]
    vfmadd231pd ymm14, ymm0, ymm3
    vfmadd231pd ymm15, ymm1, ymm3
}

gemm_kernel_fma:
    lea rax, [r9 + r9*2]
    lea rdi, [r8 + r9*4]
    test r10, r10
    jz .zero
    vmovupd ymm4, [r8]
    vmovupd ymm5, [r8 + 32]
    vmovupd ymm6, [r8 + r9]
    vmovupd ymm7, [r8 + r9 + 32]
    vmovupd ymm8, [r8 + r9*2]
    vmovupd ymm9, [r8 + r9*2 + 32]
    vmovupd ymm10, [r8 + rax]
    vmovupd ymm11, [r8 + rax + 32]
    vmovupd ymm12, [rdi]
    vmovupd ymm13, [rdi + 32]
    vmovupd ymm14, [rdi + r9]
    vmovupd ymm15, [rdi + r9 + 32]
    jmp .run
.zero:
    vxorpd ymm4, ymm4, ymm4
    vxorpd ymm5, ymm5, ymm5
    vxorpd ymm6, ymm6, ymm6
    vxorpd ymm7, ymm7, ymm7
    vxorpd ymm8, ymm8, ymm8
    vxorpd ymm9, ymm9, ymm9
    vxorpd ymm10, ymm10, ymm10
    vxorpd ymm11, ymm11, ymm11
    vxorpd ymm12, ymm12, ymm12
    vxorpd ymm13, ymm13, ymm13
    vxorpd ymm14, ymm14, ymm14
    vxorpd ymm15, ymm15, ymm15
.run:
    mov rdi, rsi
    mov r11, rdx
    mov rax, rcx
    shr rax, 2
    jz .tail
.step4:
    gemm_fma_step 0, 0
    gemm_fma_step 48, 64
    gemm_fma_step 96, 128
    gemm_fma_step 144, 192
    add rdi, 192
    add r11, 256
    dec rax
    jnz .step4
.tail:
    and ecx, 3
    jz .store
.step1:
    gemm_fma_step 0, 0
    add rdi, 48
    add r11, 64
    dec ecx
    jnz .step1
.store:
    lea rax, [r9 + r9*2]
    lea rdi, [r8 + r9*4]
    vmovupd [r8], ymm4
    vmovupd [r8 + 32], ymm5
    vmovupd [r8 + r9], ymm6
    vmovupd [r8 + r9 + 32], ymm7
    vmovupd [r8 + r9*2], ymm8
    vmovupd [r8 + r9*2 + 32], ymm9
    vmovupd [r8 + rax], ymm10
    vmovupd [r8 + rax + 32], ymm11
    vmovupd [rdi], ymm12
    vmovupd [rdi + 32], ymm13
    vmovupd [rdi + r9], ymm14
    vmovupd [rdi + r9 + 32], ymm15
    vzeroupper
    ret

; One row of a 6x4 SSE2 half tile: xmm12/xmm13 = B columns, acc0/acc1 the
; row's accumulators; the product is rounded (MULPD) before the ADDPD.
macro gemm_sse2_row a, acc0, acc1
{
    movsd xmm14, [rdi + a]
    unpcklpd xmm14, xmm14
    movapd xmm15, xmm14
    mulpd xmm15, xmm12
    addpd acc0, xmm15
    mulpd xmm14, xmm13
    addpd acc1, xmm14
}

; Columns off/8 .. off/8+3 of the tile.
macro gemm_sse2_half off
{
    local ..zero, ..run, ..step, ..store
    lea rax, [r9 + r9*2]
    lea rdi, [r8 + r9*4]
    test r10, r10
    jz ..zero
    movupd xmm0, [r8 + off]
    movupd xmm1, [r8 + off + 16]
    movupd xmm2, [r8 + r9 + off]
    movupd xmm3, [r8 + r9 + off + 16]
    movupd xmm4, [r8 + r9*2 + off]
    movupd xmm5, [r8 + r9*2 + off + 16]
    movupd xmm6, [r8 + rax + off]
    movupd xmm7, [r8 + rax + off + 16]
    movupd xmm8, [rdi + off]
    movupd xmm9, [rdi + off + 16]
    movupd xmm10, [rdi + r9 + off]
    movupd xmm11, [rdi + r9 + off + 16]
    jmp ..run
..zero:
    xorpd xmm0, xmm0
    xorpd xmm1, xmm1
    xorpd xmm2, xmm2
    xorpd xmm3, xmm3
    xorpd xmm4, xmm4
    xorpd xmm5, xmm5
    xorpd xmm6, xmm6
    xorpd xmm7, xmm7
    xorpd xmm8, xmm8
    xorpd xmm9, xmm9
    xorpd xmm10, xmm10
    xorpd xmm11, xmm11
..run:
    mov rdi, rsi
    mov r11, rdx
    mov rax, rcx
..step:
    movapd xmm12, [r11 + off]
    movapd xmm13, [r11 + off + 16]
    gemm_sse2_row 0, xmm0, xmm1
    gemm_sse2_row 8, xmm2, xmm3
    gemm_sse2_row 16, xmm4, xmm5
    gemm_sse2_row 24, xmm6, xmm7
    gemm_sse2_row 32, xmm8, xmm9
    gemm_sse2_row 40, xmm10, xmm11
    add rdi, 48
    add r11, 64
    dec rax
    jnz ..step
..store:
    lea rax, [r9 + r9*2]
    lea rdi, [r8 + r9*4]
    movupd [r8 + off], xmm0
    movupd [r8 + off + 16], xmm1
    movupd [r8 + r9 + off], xmm2
    movupd [r8 + r9 + off + 16], xmm3
    movupd [r8 + r9*2 + off], xmm4
    movupd [r8 + r9*2 + off + 16], xmm5
    movupd [r8 + rax + off], xmm6
    movupd [r8 + rax + off + 16], xmm7
    movupd [rdi + off], xmm8
    movupd [rdi + off + 16], xmm9
    movupd [rdi + r9 + off], xmm10
    movupd [rdi + r9 + off + 16], xmm11
}

gemm_kernel_sse2:
    gemm_sse2_half 0
    gemm_sse2_half 32
    ret

; ---------------------------------------------------------------------------
; gemm_packed_f64_part(rdi=ctx, esi=part, rdx=part work) -> eax 0/PG_EINVAL

GP_R0     = 0                       ; tile rows [r0, r1)
GP_R1     = 8
GP_C0     = 16                      ; tile columns [c0, c1)
GP_C1     = 24
GP_TMP    = 32                      ; edge micro-tile (64-byte rows)
GP_BBUF   = 40                      ; packed B panel
GP_ABUF   = 48                      ; packed A block
GP_JC     = 56
GP_NCV    = 64                      ; current panel columns
GP_PC     = 72
GP_KCV    = 80                      ; current k block
GP_IC     = 88
GP_MCV    = 96                      ; current block rows
GP_LDA8   = 104
GP_LDB8   = 112
GP_LDC8   = 120
GP_FMA    = 128                     ; nonzero: FMA kernel
GP_ER     = 136                     ; edge rows
GP_EC     = 144                     ; edge columns
GP_FRAME  = 152

; Run the kernel chosen for this part on C tile r8 (row bytes r9).
macro gemm_run_kernel
{
    local ..sse2, ..done
    mov rcx, [rsp + GP_KCV]
    mov r10, [rsp + GP_PC]
    cmp qword [rsp + GP_FMA], 0
    je ..sse2
    call gemm_kernel_fma
    jmp ..done
..sse2:
    call gemm_kernel_sse2
..done:
}

gemm_packed_f64_part:
    cmp esi, [rdi + PT_PARTS]
    jae .bad_early
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, GP_FRAME
    mov rbx, rdi
    mov r12, rdx                    ; part work
    mov eax, esi
    xor edx, edx
    div dword [rbx + GEMM_COL_TILES]
    mov r13d, eax                   ; tile row
    mov r14d, edx                   ; tile column
    ; Row tile tr covers micro-rows [tr*MB/RT, (tr+1)*MB/RT).
    mov rax, [rbx + GEMM_M]
    add rax, GEMM_MR - 1
    xor edx, edx
    mov ecx, GEMM_MR
    div rcx
    mov r15, rax                    ; MB
    mov ecx, [rbx + GEMM_ROW_TILES]
    mov rax, r13
    mul r15
    div rcx
    imul rax, GEMM_MR
    mov [rsp + GP_R0], rax
    lea rax, [r13 + 1]
    mul r15
    div rcx
    imul rax, GEMM_MR
    cmp rax, [rbx + GEMM_M]
    jbe .r1_ok
    mov rax, [rbx + GEMM_M]
.r1_ok:
    mov [rsp + GP_R1], rax
    mov r15, [rbx + GEMM_N]
    add r15, GEMM_NR - 1
    shr r15, 3                      ; NB
    mov ecx, [rbx + GEMM_COL_TILES]
    mov rax, r14
    mul r15
    div rcx
    shl rax, 3
    mov [rsp + GP_C0], rax
    lea rax, [r14 + 1]
    mul r15
    div rcx
    shl rax, 3
    cmp rax, [rbx + GEMM_N]
    jbe .c1_ok
    mov rax, [rbx + GEMM_N]
.c1_ok:
    mov [rsp + GP_C1], rax
    ; Part work: edge tile, B panel (kc x min(NC, columns rounded to NR)),
    ; then the A block, from the first 64-byte boundary.
    add r12, 63
    and r12, -64
    mov [rsp + GP_TMP], r12
    add r12, GEMM_TILE_BYTES
    mov [rsp + GP_BBUF], r12
    mov rax, [rsp + GP_C1]
    sub rax, [rsp + GP_C0]
    add rax, GEMM_NR - 1
    and rax, -GEMM_NR
    cmp rax, GEMM_NC
    jbe .bnc_ok
    mov eax, GEMM_NC
.bnc_ok:
    mov rcx, [rbx + GEMM_K]
    cmp rcx, GEMM_KC
    jbe .bkc_ok
    mov ecx, GEMM_KC
.bkc_ok:
    imul rax, rcx
    lea r12, [r12 + rax*8]
    mov [rsp + GP_ABUF], r12
    mov rax, [rbx + GEMM_LDA]
    shl rax, 3
    mov [rsp + GP_LDA8], rax
    mov rax, [rbx + GEMM_LDB]
    shl rax, 3
    mov [rsp + GP_LDB8], rax
    mov rax, [rbx + GEMM_LDC]
    shl rax, 3
    mov [rsp + GP_LDC8], rax
    mov eax, [rbx + GEMM_CAPS]
    and eax, GEMM_FMA_CAPS
    xor ecx, ecx
    cmp eax, GEMM_FMA_CAPS
    sete cl
    mov [rsp + GP_FMA], rcx

    mov rax, [rsp + GP_C0]
    mov [rsp + GP_JC], rax
.jc_loop:
    mov rax, [rsp + GP_JC]
    cmp rax, [rsp + GP_C1]
    jae .ok
    mov rcx, [rsp + GP_C1]
    sub rcx, rax
    cmp rcx, GEMM_NC
    jbe .ncv_ok
    mov ecx, GEMM_NC
.ncv_ok:
    mov [rsp + GP_NCV], rcx
    mov qword [rsp + GP_PC], 0
.pc_loop:
    mov rax, [rsp + GP_PC]
    cmp rax, [rbx + GEMM_K]
    jae .jc_next
    mov rcx, [rbx + GEMM_K]
    sub rcx, rax
    cmp rcx, GEMM_KC
    jbe .kcv_ok
    mov ecx, GEMM_KC
.kcv_ok:
    mov [rsp + GP_KCV], rcx

    ; Pack B[pc .. pc+kc)[jc .. jc+nc) into NR-column micro-panels.
    mov rsi, [rsp + GP_PC]
    imul rsi, [rsp + GP_LDB8]
    mov rax, [rsp + GP_JC]
    lea rsi, [rsi + rax*8]
    add rsi, [rbx + GEMM_B]         ; B[pc][jc]
    mov rdi, [rsp + GP_BBUF]
    xor r8d, r8d                    ; panel column offset
.pb_panel:
    cmp r8, [rsp + GP_NCV]
    jae .pb_done
    mov r9, [rsp + GP_NCV]
    sub r9, r8                      ; columns left
    mov r10, rsi
    mov r11, [rsp + GP_KCV]
    cmp r9, GEMM_NR
    jb .pb_short
.pb_full:
    movupd xmm0, [r10]
    movupd xmm1, [r10 + 16]
    movupd xmm2, [r10 + 32]
    movupd xmm3, [r10 + 48]
    movapd [rdi], xmm0
    movapd [rdi + 16], xmm1
    movapd [rdi + 32], xmm2
    movapd [rdi + 48], xmm3
    add r10, [rsp + GP_LDB8]
    add rdi, 64
    dec r11
    jnz .pb_full
    jmp .pb_next
.pb_short:
    xorpd xmm0, xmm0
.pb_srow:
    movapd [rdi], xmm0
    movapd [rdi + 16], xmm0
    movapd [rdi + 32], xmm0
    movapd [rdi + 48], xmm0
    xor ecx, ecx
.pb_scol:
    movsd xmm1, [r10 + rcx*8]
    movsd [rdi + rcx*8], xmm1
    inc rcx
    cmp rcx, r9
    jb .pb_scol
    add r10, [rsp + GP_LDB8]
    add rdi, 64
    dec r11
    jnz .pb_srow
.pb_next:
    add rsi, GEMM_NR * 8
    add r8, GEMM_NR
    jmp .pb_panel
.pb_done:

    mov rax, [rsp + GP_R0]
    mov [rsp + GP_IC], rax
.ic_loop:
    mov rax, [rsp + GP_IC]
    cmp rax, [rsp + GP_R1]
    jae .pc_next
    mov rcx, [rsp + GP_R1]
    sub rcx, rax
    cmp rcx, GEMM_MC
    jbe .mcv_ok
    mov ecx, GEMM_MC
.mcv_ok:
    mov [rsp + GP_MCV], rcx

    ; Pack A[ic .. ic+mc)[pc .. pc+kc) into MR-row micro-panels.
    mov rsi, [rsp + GP_IC]
    imul rsi, [rsp + GP_LDA8]
    mov rax, [rsp + GP_PC]
    lea rsi, [rsi + rax*8]
    add rsi, [rbx + GEMM_A]         ; A[ic][pc]
    mov rdi, [rsp + GP_ABUF]
    xor r8d, r8d                    ; panel row offset
.pa_panel:
    cmp r8, [rsp + GP_MCV]
    jae .pa_done
    xor r9d, r9d                    ; row in panel
.pa_row:
    lea rax, [r8 + r9]
    lea rdx, [rdi + r9*8]
    mov r11, [rsp + GP_KCV]
    cmp rax, [rsp + GP_MCV]
    jae .pa_zero
    imul rax, [rsp + GP_LDA8]
    lea r10, [rsi + rax]
.pa_copy:
    movsd xmm0, [r10]
    movsd [rdx], xmm0
    add r10, 8
    add rdx, GEMM_MR * 8
    dec r11
    jnz .pa_copy
    jmp .pa_row_next
.pa_zero:
    xorpd xmm0, xmm0
.pa_zrow:
    movsd [rdx], xmm0
    add rdx, GEMM_MR * 8
    dec r11
    jnz .pa_zrow
.pa_row_next:
    inc r9
    cmp r9, GEMM_MR
    jb .pa_row
    mov rax, [rsp + GP_KCV]
    imul rax, GEMM_MR * 8
    add rdi, rax
    add r8, GEMM_MR
    jmp .pa_panel
.pa_done:

    xor r12d, r12d                  ; jr
.jr_loop:
    cmp r12, [rsp + GP_NCV]
    jae .ic_next
    mov rdx, r12
    imul rdx, [rsp + GP_KCV]
    shl rdx, 3
    add rdx, [rsp + GP_BBUF]        ; B micro-panel
    xor r13d, r13d                  ; ir
.ir_loop:
    cmp r13, [rsp + GP_MCV]
    jae .jr_next
    mov rsi, r13
    imul rsi, [rsp + GP_KCV]
    shl rsi, 3
    add rsi, [rsp + GP_ABUF]        ; A micro-panel
    mov rbp, [rsp + GP_IC]
    add rbp, r13
    imul rbp, [rsp + GP_LDC8]
    mov rax, [rsp + GP_JC]
    add rax, r12
    lea rbp, [rbp + rax*8]
    add rbp, [rbx + GEMM_C]         ; C[ic+ir][jc+jr]
    mov rax, [rsp + GP_MCV]
    sub rax, r13                    ; rows left
    mov rcx, [rsp + GP_NCV]
    sub rcx, r12                    ; columns left
    cmp rax, GEMM_MR
    jb .edge
    cmp rcx, GEMM_NR
    jb .edge
    mov r8, rbp
    mov r9, [rsp + GP_LDC8]
    gemm_run_kernel
    jmp .ir_next
.edge:
    ; Partial micro-tile: run the kernel on the zero-padded copy in work.
    cmp rax, GEMM_MR
    jbe .er_ok
    mov eax, GEMM_MR
.er_ok:
    mov [rsp + GP_ER], rax
    cmp rcx, GEMM_NR
    jbe .ec_ok
    mov ecx, GEMM_NR
.ec_ok:
    mov [rsp + GP_EC], rcx
    cmp qword [rsp + GP_PC], 0
    je .edge_run
    mov rdi, [rsp + GP_TMP]
    xorpd xmm0, xmm0
    mov ecx, GEMM_TILE_BYTES / 16
.edge_clear:
    movapd [rdi], xmm0
    add rdi, 16
    dec ecx
    jnz .edge_clear
    mov r8, rbp
    mov rdi, [rsp + GP_TMP]
    mov r9, [rsp + GP_ER]
.edge_in_row:
    xor ecx, ecx
.edge_in_col:
    movsd xmm0, [r8 + rcx*8]
    movsd [rdi + rcx*8], xmm0
    inc rcx
    cmp rcx, [rsp + GP_EC]
    jb .edge_in_col
    add r8, [rsp + GP_LDC8]
    add rdi, GEMM_NR * 8
    dec r9
    jnz .edge_in_row
.edge_run:
    mov r8, [rsp + GP_TMP]
    mov r9d, GEMM_NR * 8
    gemm_run_kernel
    mov r8, rbp
    mov rdi, [rsp + GP_TMP]
    mov r9, [rsp + GP_ER]
.edge_out_row:
    xor ecx, ecx
.edge_out_col:
    movsd xmm0, [rdi + rcx*8]
    movsd [r8 + rcx*8], xmm0
    inc rcx
    cmp rcx, [rsp + GP_EC]
    jb .edge_out_col
    add r8, [rsp + GP_LDC8]
    add rdi, GEMM_NR * 8
    dec r9
    jnz .edge_out_row
.ir_next:
    add r13, GEMM_MR
    jmp .ir_loop
.jr_next:
    add r12, GEMM_NR
    jmp .jr_loop
.ic_next:
    add qword [rsp + GP_IC], GEMM_MC
    jmp .ic_loop
.pc_next:
    add qword [rsp + GP_PC], GEMM_KC
    jmp .pc_loop
.jc_next:
    add qword [rsp + GP_JC], GEMM_NC
    jmp .jc_loop
.ok:
    xor eax, eax
    add rsp, GP_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad_early:
    mov eax, PG_EINVAL
    ret

; ---------------------------------------------------------------------------
; eax = 0/1. In-place forward substitution, non-unit diagonal.
; rdi=A, rsi=lda, rdx=B, rcx=ldb, r8=n, r9=rhs_cols.
trsm_lower_f64:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 120
    mov rbx, rdi                    ; A
    mov rbp, rdx                    ; B
    mov r12, rsi                    ; lda
    mov r13, rcx                    ; ldb
    mov r14, r8                     ; n
    mov r15, r9                     ; rhs_cols
    test rbx, rbx
    jz .bad
    test rbp, rbp
    jz .bad
    test r14, r14
    jz .bad
    test r15, r15
    jz .bad
    cmp r12, r14                    ; lda >= n
    jb .bad
    cmp r13, r15                    ; ldb >= rhs_cols
    jb .bad
    ; A and B spans must not overlap.
    mov rax, r14
    dec rax
    imul rax, r12
    add rax, r14
    shl rax, 3
    add rax, rbx                    ; A end
    mov rdx, r14
    dec rdx
    imul rdx, r13
    add rdx, r15
    shl rdx, 3
    add rdx, rbp                    ; B end
    cmp rbp, rax
    jae .ab_ok
    cmp rbx, rdx
    jb .bad
.ab_ok:
    mov rax, r12
    shl rax, 3
    mov r12, rax                    ; lda bytes
    mov rax, r13
    shl rax, 3
    mov r13, rax                    ; ldb bytes
    mov qword [rsp + 0], 0          ; jb
.jb_loop:
    mov rax, [rsp + 0]
    cmp rax, r15
    jae .ok
    mov rdx, r15
    sub rdx, rax
    cmp rdx, PG_TRSM_NC
    jbe .nc_ok
    mov edx, PG_TRSM_NC
.nc_ok:
    mov [rsp + 8], rdx              ; nc
    mov qword [rsp + 16], 0         ; ib
.ib_loop:
    mov rax, [rsp + 16]
    cmp rax, r14
    jae .jb_next
    mov rdx, r14
    sub rdx, rax
    cmp rdx, PG_TRSM_MB
    jbe .mb_ok
    mov edx, PG_TRSM_MB
.mb_ok:
    mov [rsp + 24], rdx             ; mb
    mov rcx, rax
    add rcx, rdx
    mov [rsp + 64], rcx             ; block end row
    mov qword [rsp + 32], 0         ; j within panel
.j_loop:
    mov rax, [rsp + 32]
    cmp rax, [rsp + 8]
    jae .diag_done
    mov rdx, [rsp + 0]
    add rdx, rax
    mov [rsp + 40], rdx             ; column
    mov r8, [rsp + 16]              ; i = ib
.diag_i_loop:
    cmp r8, [rsp + 64]
    jae .j_next
    mov rax, r8
    imul rax, r13
    add rax, rbp
    mov rdx, [rsp + 40]
    lea rax, [rax + rdx*8]
    movsd xmm0, [rax]               ; s = B[i][col]
    mov r9, [rsp + 16]              ; t = ib
.sub_t_loop:
    cmp r9, r8
    jae .sub_done
    mov rax, r8
    imul rax, r12
    add rax, rbx
    lea rax, [rax + r9*8]
    movsd xmm1, [rax]               ; A[i][t]
    mov rax, r9
    imul rax, r13
    add rax, rbp
    mov rdx, [rsp + 40]
    mulsd xmm1, [rax + rdx*8]       ; * B[t][col]
    subsd xmm0, xmm1
    inc r9
    jmp .sub_t_loop
.sub_done:
    mov rax, r8
    imul rax, r12
    add rax, rbx
    lea rax, [rax + r8*8]
    movsd xmm1, [rax]               ; diagonal
    xorpd xmm2, xmm2
    ucomisd xmm1, xmm2
    je .bad
    divsd xmm0, xmm1
    mov rax, r8
    imul rax, r13
    add rax, rbp
    mov rdx, [rsp + 40]
    movsd [rax + rdx*8], xmm0
    inc r8
    jmp .diag_i_loop
.j_next:
    inc qword [rsp + 32]
    jmp .j_loop
.diag_done:
    ; Right-looking update of the trailing rows with the solved block.
    mov r10, [rsp + 64]
.upd_r_loop:
    cmp r10, r14
    jae .ib_next
    mov qword [rsp + 32], 0
.upd_j_loop:
    mov rax, [rsp + 32]
    cmp rax, [rsp + 8]
    jae .upd_next_r
    mov rdx, [rsp + 0]
    add rdx, rax
    mov [rsp + 40], rdx             ; column
    mov rax, r10
    imul rax, r13
    add rax, rbp
    mov rdx, [rsp + 40]
    lea rax, [rax + rdx*8]
    movsd xmm0, [rax]               ; s = B[rr][col]
    mov r9, [rsp + 16]              ; t = ib
.upd_t_loop:
    cmp r9, [rsp + 64]
    jae .upd_store
    mov rax, r10
    imul rax, r12
    add rax, rbx
    lea rax, [rax + r9*8]
    movsd xmm1, [rax]               ; A[rr][t]
    mov rax, r9
    imul rax, r13
    add rax, rbp
    mov rdx, [rsp + 40]
    mulsd xmm1, [rax + rdx*8]       ; * B[t][col]
    subsd xmm0, xmm1
    inc r9
    jmp .upd_t_loop
.upd_store:
    mov rax, r10
    imul rax, r13
    add rax, rbp
    mov rdx, [rsp + 40]
    movsd [rax + rdx*8], xmm0
    inc qword [rsp + 32]
    jmp .upd_j_loop
.upd_next_r:
    inc r10
    jmp .upd_r_loop
.ib_next:
    add qword [rsp + 16], PG_TRSM_MB
    jmp .ib_loop
.jb_next:
    add qword [rsp + 0], PG_TRSM_NC
    jmp .jb_loop
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, PG_EINVAL
.out:
    add rsp, 120
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; eax = 0/1. Lower triangle of C = A*A^T.
; rdi=A, rsi=lda, rdx=C, rcx=ldc, r8=n, r9=k.
syrk_lower_f64:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 120
    mov rbx, rdi                    ; A
    mov rbp, rdx                    ; C
    mov r12, rsi                    ; lda
    mov r13, rcx                    ; ldc
    mov r14, r8                     ; n
    mov r15, r9                     ; k
    test rbx, rbx
    jz .bad
    test rbp, rbp
    jz .bad
    test r14, r14
    jz .bad
    test r15, r15
    jz .bad
    cmp r12, r15                    ; lda >= k
    jb .bad
    cmp r13, r14                    ; ldc >= n
    jb .bad
    mov rax, r14
    dec rax
    imul rax, r12
    add rax, r15
    shl rax, 3
    add rax, rbx                    ; A end
    mov rdx, r14
    dec rdx
    imul rdx, r13
    add rdx, r14
    shl rdx, 3
    add rdx, rbp                    ; C end
    cmp rbp, rax
    jae .ca_ok
    cmp rbx, rdx
    jb .bad
.ca_ok:
    mov rax, r12
    shl rax, 3
    mov r12, rax                    ; lda bytes
    mov rax, r13
    shl rax, 3
    mov r13, rax                    ; ldc bytes
    mov qword [rsp + 0], 0          ; tbase
.kb_loop:
    mov rax, [rsp + 0]
    cmp rax, r15
    jae .ok
    mov rdx, r15
    sub rdx, rax
    cmp rdx, PG_SYRK_KB
    jbe .tlen_ok
    mov edx, PG_SYRK_KB
.tlen_ok:
    mov [rsp + 8], rdx              ; tlen
    xor r8d, r8d                    ; ii
.ii_loop:
    cmp r8, r14
    jae .kb_next
    mov rax, r8
    add rax, PG_SYRK_TILE
    cmp rax, r14
    jbe .ie_ok
    mov rax, r14
.ie_ok:
    mov [rsp + 64], rax             ; i end
    xor r9d, r9d                    ; jj
.jj_loop:
    cmp r9, [rsp + 64]
    jae .ii_next
    mov rax, r9
    add rax, PG_SYRK_TILE
    cmp rax, [rsp + 64]
    jbe .je_ok
    mov rax, [rsp + 64]
.je_ok:
    mov [rsp + 72], rax             ; j end
    mov r11, r9                     ; j
.j_loop:
    cmp r11, [rsp + 72]
    jae .jj_next
    mov rax, r11
    imul rax, r12
    add rax, rbx
    mov rdx, [rsp + 0]
    shl rdx, 3
    add rax, rdx
    mov [rsp + 80], rax             ; A row j segment
    mov r10, r8
    cmp r10, r11
    jae .i_start_ok
    mov r10, r11
.i_start_ok:
.i_loop:
    cmp r10, [rsp + 64]
    jae .j_next
    mov rax, r10
    imul rax, r12
    add rax, rbx
    mov rdx, [rsp + 0]
    shl rdx, 3
    add rax, rdx
    mov rdx, [rsp + 80]
    mov rcx, [rsp + 8]
    shr rcx, 1
    pxor xmm0, xmm0
.pair:
    test rcx, rcx
    jz .tail
    movupd xmm1, [rax]
    movupd xmm2, [rdx]
    mulpd xmm1, xmm2
    addpd xmm0, xmm1
    add rax, 16
    add rdx, 16
    dec rcx
    jmp .pair
.tail:
    test qword [rsp + 8], 1
    jz .reduce
    movsd xmm1, [rax]
    mulsd xmm1, [rdx]
    addsd xmm0, xmm1
.reduce:
    movapd xmm1, xmm0
    unpckhpd xmm1, xmm1
    addsd xmm0, xmm1
    mov rax, r10
    imul rax, r13
    add rax, rbp
    lea rdx, [rax + r11*8]
    cmp qword [rsp + 0], 0
    jne .acc
    movsd [rdx], xmm0
    jmp .i_next
.acc:
    addsd xmm0, [rdx]
    movsd [rdx], xmm0
.i_next:
    inc r10
    jmp .i_loop
.j_next:
    inc r11
    jmp .j_loop
.jj_next:
    add r9, PG_SYRK_TILE
    jmp .jj_loop
.ii_next:
    add r8, PG_SYRK_TILE
    jmp .ii_loop
.kb_next:
    add qword [rsp + 0], PG_SYRK_KB
    jmp .kb_loop
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, PG_EINVAL
.out:
    add rsp, 120
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; eax = 0/1. dst = src^T, exactly.
; rdi=src, rsi=ld, rdx=dst, rcx=ld_out, r8=rows, r9=cols.
transpose_f64:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 72
    mov rbx, rdi                    ; src
    mov rbp, rdx                    ; dst
    mov r12, rsi                    ; ld
    mov r13, rcx                    ; ld_out
    mov r14, r8                     ; rows
    mov r15, r9                     ; cols
    test rbx, rbx
    jz .bad
    test rbp, rbp
    jz .bad
    test r14, r14
    jz .bad
    test r15, r15
    jz .bad
    cmp r12, r15                    ; ld >= cols
    jb .bad
    cmp r13, r14                    ; ld_out >= rows
    jb .bad
    mov rax, r14
    dec rax
    imul rax, r12
    add rax, r15
    shl rax, 3
    add rax, rbx                    ; src end
    mov rdx, r15
    dec rdx
    imul rdx, r13
    add rdx, r14
    shl rdx, 3
    add rdx, rbp                    ; dst end
    cmp rbp, rax
    jae .no_ov
    cmp rbx, rdx
    jb .bad
.no_ov:
    mov rax, r12
    shl rax, 3
    mov r12, rax                    ; ld bytes
    mov rax, r13
    shl rax, 3
    mov r13, rax                    ; ld_out bytes
    xor r8d, r8d                    ; i0
.i0_loop:
    cmp r8, r14
    jae .ok
    mov rax, r8
    add rax, PG_TR_TILE
    cmp rax, r14
    jbe .ie_ok
    mov rax, r14
.ie_ok:
    mov [rsp + 0], rax              ; i end
    xor r9d, r9d                    ; j0
.j0_loop:
    cmp r9, r15
    jae .i0_next
    mov rax, r9
    add rax, PG_TR_TILE
    cmp rax, r15
    jbe .je_ok
    mov rax, r15
.je_ok:
    mov [rsp + 8], rax              ; j end
    mov r10, r9                     ; j
.j_loop:
    cmp r10, [rsp + 8]
    jae .j0_next
    mov rax, r8
    imul rax, r12
    add rax, rbx
    lea rax, [rax + r10*8]          ; src[i0][j]
    mov rdx, r10
    imul rdx, r13
    add rdx, rbp
    lea rdx, [rdx + r8*8]           ; dst[j][i0]
    mov r11, r8                     ; i
.i_loop:
    cmp r11, [rsp + 0]
    jae .j_next
    movsd xmm0, [rax]
    movsd [rdx], xmm0
    add rax, r12
    add rdx, 8
    inc r11
    jmp .i_loop
.j_next:
    inc r10
    jmp .j_loop
.j0_next:
    add r9, PG_TR_TILE
    jmp .j0_loop
.i0_next:
    add r8, PG_TR_TILE
    jmp .i0_loop
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, PG_EINVAL
.out:
    add rsp, 72
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
