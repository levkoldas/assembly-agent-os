; av1_frame_layout.asm - test-side view of the AV1D layout for
; tests/av1_frame_test.c: field offsets/sizes from lib/media/av1_dec.inc and
; SysV thunks for the r15-context entry points of codec_video.asm.

format ELF64

include 'lib/media/av1_dec.inc'
include 'lib/media/codec_video_priv.inc'

public av1t_fields
public av1t_field_count
public av1t_ctx_size
public av1t_fr_offsets
public av1t_reldist
public av1t_qidx

extrn av1_get_relative_dist
extrn av1_get_qidx

section '.rodata' align 16

; (offset, size) in the field order of kat_field in av1_frame_test.c
av1t_fields:
        dd AV1D.show_existing_frame, 4
        dd AV1D.frame_to_show_map_idx, 4
        dd AV1D.frame_type, 4
        dd AV1D.show_frame, 4
        dd AV1D.showable_frame, 4
        dd AV1D.error_resilient_mode, 4
        dd AV1D.disable_cdf_update, 4
        dd AV1D.allow_screen_content_tools, 4
        dd AV1D.OrderHint, 4
        dd AV1D.primary_ref_frame, 4
        dd AV1D.refresh_frame_flags, 4
        dd AV1D.FrameWidth, 4
        dd AV1D.FrameHeight, 4
        dd AV1D.UpscaledWidth, 4
        dd AV1D.RenderWidth, 4
        dd AV1D.RenderHeight, 4
        dd AV1D.use_superres, 4
        dd AV1D.allow_intrabc, 4
        dd AV1D.interpolation_filter, 4
        dd AV1D.use_ref_frame_mvs, 4
        dd AV1D.TileCols, 4
        dd AV1D.TileRows, 4
        dd AV1D.base_q_idx, 4
        dd AV1D.segmentation_enabled, 4
        dd AV1D.delta_q_present, 4
        dd AV1D.loop_filter_level, 4
        dd AV1D.loop_filter_level + 4, 4
        dd AV1D.CdefDamping, 4
        dd AV1D.cdef_bits, 4
        dd AV1D.FrameRestorationType, 4
        dd AV1D.FrameRestorationType + 4, 4
        dd AV1D.FrameRestorationType + 8, 4
        dd AV1D.TxMode, 4
        dd AV1D.reference_select, 4
        dd AV1D.skip_mode_present, 4
        dd AV1D.allow_warped_motion, 4
        dd AV1D.reduced_tx_set, 4
        dd AV1D.grain + FGP.apply_grain, 1
        dd AV1D.grain + FGP.grain_seed, 2
        rept 7 i:0 { dd AV1D.ref_frame_idx + i * 4, 4 }
        rept 7 i:1 { dd AV1D.GmType + i * 4, 4 }
        dd AV1D.out_count, 4
        dd 0, 0                 ; out width (through AV1D.out_q[0])
        dd 0, 0                 ; out height
        dd AV1D.temporal_id, 4
        dd AV1D.spatial_id, 4
av1t_fields_end:
av1t_field_count dd (av1t_fields_end - av1t_fields) / 8
av1t_ctx_size    dq AV1D_SIZE
; AV1D.out_q, FR.upscaled_width, FR.frame_height, FR.refcnt, AV1D.slot,
; AV1D.pool, FR_SIZE, AV1D.cur, frame header length in bits (HP.fh_bits),
; AV1D.out_count, frame records of one frame context (AV1_FRAME_POOL + 1),
; AV1_OUT_QUEUE
av1t_fr_offsets  dd AV1D.out_q, FR.upscaled_width, FR.frame_height, FR.refcnt
                 dd AV1D.slot, AV1D.pool, FR_SIZE, AV1D.cur
                 dd AV1D.priv_hdr + HP.fh_bits, AV1D.out_count, AV1_FRAME_POOL + 1
                 dd AV1_OUT_QUEUE

section '.text' executable

; av1t_reldist(ctx, a, b) -> get_relative_dist(a, b)
av1t_reldist:
        push    r15
        mov     r15, rdi
        mov     edi, esi
        mov     esi, edx
        call    av1_get_relative_dist
        pop     r15
        ret

; av1t_qidx(ctx, ignoreDeltaQ, segmentId) -> get_qindex
av1t_qidx:
        push    r15
        mov     r15, rdi
        mov     edi, esi
        mov     esi, edx
        call    av1_get_qidx
        pop     r15
        ret
