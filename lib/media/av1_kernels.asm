; av1_kernels.asm - kernel table selection of the AV1 decoder.
;
; Owner of the two immutable kernel tables (KT layout, lib/media/av1_dec.inc)
; and of their selection.  av1_select_kernels copies the AVX2 table when the
; caller states AVX2 support (AV1_SIMD_AVX2: CPUID.7.0:EBX bit 5 with the
; YMM state enabled in XCR0, platform/cpu.asm cpu_caps CAP_AVX2 in the OS) and the
; scalar table otherwise.  The selection happens once per decoder context
; (av1_dec_init); every kernel call then goes through [r15 + AV1D.kt + KT.x]
; with no further dispatch, as lib/crypto selects its AES-GCM kernels once.
; The library never executes CPUID itself: the feature decision belongs to
; the caller (the platform owns CPU feature negotiation).
;
;   av1_select_kernels(rdi = KT*, esi = AV1_SIMD_* flags)

format ELF64

include 'lib/media/av1_dec.inc'

public av1_select_kernels

extrn av1_mc_prep_scalar
extrn av1_mc_put_scalar
extrn av1_mc_prep_avx2
extrn av1_mc_put_avx2
extrn av1_mc_scaled_avx2
extrn av1_mc_avg_scalar
extrn av1_mc_avg_avx2
extrn av1_cdef_block
extrn av1_cdef_block_avx2
extrn av1_lr_block
extrn av1_lr_block_avx2
extrn av1_lf_run4
extrn av1_lf_run4_avx2
extrn av1_itx_2d_scalar
extrn av1_itx_2d_avx2
extrn av1_intra_pred
extrn av1_intra_pred_avx2
extrn av1_intra_cfl
extrn av1_intra_cfl_avx2
extrn av1_intra_cfl_ac
extrn av1_intra_cfl_ac_avx2
extrn av1_film_grain_apply16
extrn av1_film_grain_apply16_avx2

section '.rodata' align 8

kt_scalar:
        dq      av1_mc_prep_scalar              ; mc_prep
        dq      av1_mc_put_scalar               ; mc_put
        dq      av1_mc_prep_scalar              ; mc_scaled
        dq      av1_mc_avg_scalar               ; mc_avg
        dq      av1_cdef_block                  ; cdef_block
        dq      av1_lr_block                    ; lr_block
        dq      av1_lf_run4                     ; lf_run4
        dq      av1_itx_2d_scalar               ; itx2d
        dq      av1_intra_pred                  ; intra_pred
        dq      av1_intra_cfl                   ; intra_cfl
        dq      av1_intra_cfl_ac                ; intra_cfl_ac
        dq      av1_film_grain_apply16          ; film_grain
assert $ - kt_scalar = KT_SIZE

kt_avx2:
        dq      av1_mc_prep_avx2
        dq      av1_mc_put_avx2
        dq      av1_mc_scaled_avx2
        dq      av1_mc_avg_avx2
        dq      av1_cdef_block_avx2
        dq      av1_lr_block_avx2
        dq      av1_lf_run4_avx2
        dq      av1_itx_2d_avx2
        dq      av1_intra_pred_avx2
        dq      av1_intra_cfl_avx2
        dq      av1_intra_cfl_ac_avx2
        dq      av1_film_grain_apply16_avx2
assert $ - kt_avx2 = KT_SIZE

section '.text' executable

av1_select_kernels:
        lea     rax, [kt_scalar]
        lea     rcx, [kt_avx2]
        test    esi, AV1_SIMD_AVX2
        cmovnz  rax, rcx
        xor     ecx, ecx
.copy:
        mov     rdx, [rax + rcx]
        mov     [rdi + rcx], rdx
        add     ecx, 8
        cmp     ecx, KT_SIZE
        jb      .copy
        ret
