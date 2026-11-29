; av_common.asm - helpers and constant tables shared by the AV1 and AV2
; codec module sets (single emitting owner).  Contract: av_common.inc.
;
; Every table here has identical values in the AV1 specification
; (https://aomediacodec.github.io/av1-spec/) and the AV2 Bitstream &
; Decoding Process Specification v1.0.0 (https://av2.aomedia.org/v1.0.0/):
;   av_gaussian_sequence  Gaussian_Sequence[2048] i16, AV1 7.18.3.3 / AV2
;                         7.21.7 (generated: tools/gen_av1_grain.c ->
;                         av1_grain.inc, checked by tables-verify)
;   av_mode_to_angle      Mode_To_Angle[13] u8, AV1 7.11.2.4 / AV2 9.2
;                         attachment mode_to_angle.h
;   av_subpel_filters     Subpel_Filters[6][16][8] i16, AV1 7.11.3.4 / AV2
;                         7.13.3.4 (spec text)
; The identity of the AV1 and AV2 values was checked before this module
; replaced the per-codec copies; av1-pred-test / av2-pred-test / av2-itx-test
; / av1-post-test / av2-post-test compare their users against independent
; C references.
; Read-only; no writable state; the helpers are leaves.

format ELF64

public av_inverse_recenter
public av_ceil_log2
public av_count_units
public av_tile_log2
public av_copy_plane
public av_gaussian_sequence
public av_mode_to_angle
public av_subpel_filters

section '.text' executable

; av_inverse_recenter(edi = r, esi = v) -> eax (AV1 5.9.28, AV2 5.18.9.6)
av_inverse_recenter:
        lea     eax, [rdi + rdi]
        cmp     esi, eax
        jle     .near
        mov     eax, esi
        ret
.near:  test    esi, 1
        jz      .even
        lea     eax, [rsi + 1]
        sar     eax, 1
        neg     eax
        add     eax, edi
        ret
.even:  mov     eax, esi
        sar     eax, 1
        add     eax, edi
        ret

; av_ceil_log2(edi = x) -> eax: CeilLog2 (AV1 4.7, AV2 4.8); 0 for x < 2.
; Clobbers ecx.
av_ceil_log2:
        xor     eax, eax
        cmp     edi, 2
        jl      .r
        lea     ecx, [rdi - 1]
        bsr     eax, ecx
        inc     eax
.r:     ret

; av_count_units(edi = unitSize, esi = frameSize) -> eax:
; count_units_in_frame = Max((frameSize + (unitSize >> 1)) / unitSize, 1)
; (AV1 5.9.20, AV2 5.20.10.3).  Clobbers ecx, edx.
av_count_units:
        mov     eax, edi
        shr     eax, 1
        add     eax, esi
        xor     edx, edx
        div     edi
        mov     ecx, 1
        cmp     eax, ecx
        cmovb   eax, ecx
        ret

; av_tile_log2(edi = blkSize, esi = target) -> eax: smallest k with
; blkSize << k >= target (AV1 5.9.16, AV2 5.18.7.7).  Clobbers ecx, edx.
av_tile_log2:
        xor     eax, eax
.l:     mov     ecx, eax
        mov     edx, edi
        shl     rdx, cl
        cmp     rdx, rsi
        jae     .r
        inc     eax
        jmp     .l
.r:     ret

; av_copy_plane(rdi = dst, rsi = src, edx = width samples, ecx = rows,
;               r8d = stride bytes of both): u16 rectangle copy.
; Clobbers rcx, rdi, rsi, r9, r10, r11.
av_copy_plane:
        test    ecx, ecx
        jz      .done
        test    edx, edx
        jz      .done
        mov     r9d, ecx
        mov     r10, rdi
        mov     r11, rsi
        mov     r8d, r8d
.row:   mov     rdi, r10
        mov     rsi, r11
        mov     ecx, edx
        rep     movsw
        add     r10, r8
        add     r11, r8
        dec     r9d
        jnz     .row
.done:  ret

section '.rodata' align 16

include 'lib/media/av1_grain.inc'
assert $ - av_gaussian_sequence = AV_GAUSSIAN_COUNT * 2

av_mode_to_angle:
        db 0, 90, 180, 45, 135, 113, 157, 203, 67, 0, 0, 0, 0
assert $ - av_mode_to_angle = 13

align 16
av_subpel_filters:
        dw 0, 0, 0, 128, 0, 0, 0, 0
        dw 0, 2, -6, 126, 8, -2, 0, 0
        dw 0, 2, -10, 122, 18, -4, 0, 0
        dw 0, 2, -12, 116, 28, -8, 2, 0
        dw 0, 2, -14, 110, 38, -10, 2, 0
        dw 0, 2, -14, 102, 48, -12, 2, 0
        dw 0, 2, -16, 94, 58, -12, 2, 0
        dw 0, 2, -14, 84, 66, -12, 2, 0
        dw 0, 2, -14, 76, 76, -14, 2, 0
        dw 0, 2, -12, 66, 84, -14, 2, 0
        dw 0, 2, -12, 58, 94, -16, 2, 0
        dw 0, 2, -12, 48, 102, -14, 2, 0
        dw 0, 2, -10, 38, 110, -14, 2, 0
        dw 0, 2, -8, 28, 116, -12, 2, 0
        dw 0, 0, -4, 18, 122, -10, 2, 0
        dw 0, 0, -2, 8, 126, -6, 2, 0
        dw 0, 0, 0, 128, 0, 0, 0, 0
        dw 0, 2, 28, 62, 34, 2, 0, 0
        dw 0, 0, 26, 62, 36, 4, 0, 0
        dw 0, 0, 22, 62, 40, 4, 0, 0
        dw 0, 0, 20, 60, 42, 6, 0, 0
        dw 0, 0, 18, 58, 44, 8, 0, 0
        dw 0, 0, 16, 56, 46, 10, 0, 0
        dw 0, -2, 16, 54, 48, 12, 0, 0
        dw 0, -2, 14, 52, 52, 14, -2, 0
        dw 0, 0, 12, 48, 54, 16, -2, 0
        dw 0, 0, 10, 46, 56, 16, 0, 0
        dw 0, 0, 8, 44, 58, 18, 0, 0
        dw 0, 0, 6, 42, 60, 20, 0, 0
        dw 0, 0, 4, 40, 62, 22, 0, 0
        dw 0, 0, 4, 36, 62, 26, 0, 0
        dw 0, 0, 2, 34, 62, 28, 2, 0
        dw 0, 0, 0, 128, 0, 0, 0, 0
        dw -2, 2, -6, 126, 8, -2, 2, 0
        dw -2, 6, -12, 124, 16, -6, 4, -2
        dw -2, 8, -18, 120, 26, -10, 6, -2
        dw -4, 10, -22, 116, 38, -14, 6, -2
        dw -4, 10, -22, 108, 48, -18, 8, -2
        dw -4, 10, -24, 100, 60, -20, 8, -2
        dw -4, 10, -24, 90, 70, -22, 10, -2
        dw -4, 12, -24, 80, 80, -24, 12, -4
        dw -2, 10, -22, 70, 90, -24, 10, -4
        dw -2, 8, -20, 60, 100, -24, 10, -4
        dw -2, 8, -18, 48, 108, -22, 10, -4
        dw -2, 6, -14, 38, 116, -22, 10, -4
        dw -2, 6, -10, 26, 120, -18, 8, -2
        dw -2, 4, -6, 16, 124, -12, 6, -2
        dw 0, 2, -2, 8, 126, -6, 2, -2
        dw 0, 0, 0, 128, 0, 0, 0, 0
        dw 0, 0, 0, 120, 8, 0, 0, 0
        dw 0, 0, 0, 112, 16, 0, 0, 0
        dw 0, 0, 0, 104, 24, 0, 0, 0
        dw 0, 0, 0, 96, 32, 0, 0, 0
        dw 0, 0, 0, 88, 40, 0, 0, 0
        dw 0, 0, 0, 80, 48, 0, 0, 0
        dw 0, 0, 0, 72, 56, 0, 0, 0
        dw 0, 0, 0, 64, 64, 0, 0, 0
        dw 0, 0, 0, 56, 72, 0, 0, 0
        dw 0, 0, 0, 48, 80, 0, 0, 0
        dw 0, 0, 0, 40, 88, 0, 0, 0
        dw 0, 0, 0, 32, 96, 0, 0, 0
        dw 0, 0, 0, 24, 104, 0, 0, 0
        dw 0, 0, 0, 16, 112, 0, 0, 0
        dw 0, 0, 0, 8, 120, 0, 0, 0
        dw 0, 0, 0, 128, 0, 0, 0, 0
        dw 0, 0, -4, 126, 8, -2, 0, 0
        dw 0, 0, -8, 122, 18, -4, 0, 0
        dw 0, 0, -10, 116, 28, -6, 0, 0
        dw 0, 0, -12, 110, 38, -8, 0, 0
        dw 0, 0, -12, 102, 48, -10, 0, 0
        dw 0, 0, -14, 94, 58, -10, 0, 0
        dw 0, 0, -12, 84, 66, -10, 0, 0
        dw 0, 0, -12, 76, 76, -12, 0, 0
        dw 0, 0, -10, 66, 84, -12, 0, 0
        dw 0, 0, -10, 58, 94, -14, 0, 0
        dw 0, 0, -10, 48, 102, -12, 0, 0
        dw 0, 0, -8, 38, 110, -12, 0, 0
        dw 0, 0, -6, 28, 116, -10, 0, 0
        dw 0, 0, -4, 18, 122, -8, 0, 0
        dw 0, 0, -2, 8, 126, -4, 0, 0
        dw 0, 0, 0, 128, 0, 0, 0, 0
        dw 0, 0, 30, 62, 34, 2, 0, 0
        dw 0, 0, 26, 62, 36, 4, 0, 0
        dw 0, 0, 22, 62, 40, 4, 0, 0
        dw 0, 0, 20, 60, 42, 6, 0, 0
        dw 0, 0, 18, 58, 44, 8, 0, 0
        dw 0, 0, 16, 56, 46, 10, 0, 0
        dw 0, 0, 14, 54, 48, 12, 0, 0
        dw 0, 0, 12, 52, 52, 12, 0, 0
        dw 0, 0, 12, 48, 54, 14, 0, 0
        dw 0, 0, 10, 46, 56, 16, 0, 0
        dw 0, 0, 8, 44, 58, 18, 0, 0
        dw 0, 0, 6, 42, 60, 20, 0, 0
        dw 0, 0, 4, 40, 62, 22, 0, 0
        dw 0, 0, 4, 36, 62, 26, 0, 0
        dw 0, 0, 2, 34, 62, 30, 0, 0
assert $ - av_subpel_filters = 6 * 16 * 8 * 2
