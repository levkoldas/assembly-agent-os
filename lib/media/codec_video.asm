; codec_video.asm - standard AV1 video codec: frame layer and decoder API.
;
; Standard: AV1 Bitstream & Decoding Process Specification v1.0.0 with
; errata.  This module is the codec_video.asm owner named in
; lib/media/av1_dec.inc: public decoder API, work-area carve-up, OBU syntax
; (5.3-5.8), sequence header (5.5), frame header (5.9), tile group OBU
; (5.11.1), set_frame_refs (7.8), decode frame wrapup (7.4), reference frame
; update/loading (7.20, 7.21), get_relative_dist (5.9.3), get_qindex
; (7.12.2), operating point selection and output selection (7.18.1 note).
;
; Structure.  Every syntax routine (bit reader, sequence header,
; uncompressed_header and its sub-structures, frame pool and reference
; bookkeeping) lives in '.text' and calls no other decoder module.  The
; temporal-unit driver is one FASM macro (TU_DRIVER) assembled three times:
;   '.text.dec'  av1_dec_send: the full decoding process; each parsed frame
;                becomes a frame context's task graph (av1_dec.inc "frame
;                threading") whose nodes call av1_block, av1_mvpred and
;                av1_post at the points the spec names; av1_dec_decode runs
;                every graph serially.  av1_frame_begin: the encoder's
;                frame setup on the main context.
;   '.text.hdr'  av1_dec_parse_headers: the same OBU/tile-group/wrapup flow
;                with every sample-level process omitted (tile payloads are
;                size-checked and skipped); reference-slot state is updated
;                from the header values so whole streams can be followed.
; A test that links codec_video.o with --gc-sections keeps '.text' and
; '.text.hdr'; of the other modules only the kernel table (av1_dec_init
; calls av1_select_kernels) is referenced.
;
; Output rule (application policy, av1_dec_set_output).  Mode 0 (default):
; one frame per temporal unit, the last shown frame (show_frame = 1 or
; show_existing_frame = 1) of the TU within operating point 0.  OBUs with
; obu_extension_flag appear in non-decreasing spatial_id order (7.5), so
; the last shown frame is the highest spatial layer present (7.18.1 note).
; Mode 1: every shown frame of operating point 0 in decode order (all
; layers).  The shown frames wait in the output queue AV1D.out_q, a ring of
; AV1_OUT_RING entries in output order that holds several units' frames
; while they decode (at most AV1_OUT_QUEUE per unit: 7.5 allows one shown
; frame per spatial layer and spatial_id is 0..3; a further shown frame in
; mode 1 violates 7.5 and fails the TU with AV1_EFORMAT).  av1_dec_frame
; returns the entries one by one once their frames are retired.
;
; Memory.  The caller's work area holds AV1D, the FR pool, the frame
; contexts and every carved array (sizes from av1_dec_work_size).  Frame
; records are reference counted (av1_dec.inc FR; owner of all counts: this
; module, on the submitter).  Before each new frame header the send driver
; requires a free record, a free frame context and a free output ring entry
; (frame_room), else it stops with AV1_WAIT at that OBU; the pool of
; AV1_FRAME_POOL + n_fc records never blocks a serial decode whose caller
; takes every output after each unit.
;
; Frame size limits.  av1_dec_init's max_w x max_h bound the frames the full
; decoding process accepts (UpscaledWidth x FrameHeight, else AV1_ENOMEM);
; the sequence header's max_frame_width/height (up to 65536) need not fit.
; av1_dec_parse_headers touches no frame-sized array, so it accepts every
; frame size; with av1_dec_peak_size it sizes a decoder from the frames a
; stream actually codes.
;
; Errors: AV1_EBOUNDS (read past an OBU or buffer), AV1_EFORMAT (a value or
; conformance requirement violated), AV1_EUNSUPPORTED (seq_profile 1/2, tile
; list OBU), AV1_ENOMEM (frame larger than av1_dec_init limits), AV1_ESTATE
; (missing sequence header or reference).  After an error inside a frame the
; partially decoded frame is released and SeenFrameHeader is cleared.

format ELF64

include 'lib/media/av1_dec.inc'
include 'lib/media/codec_video_priv.inc'
include 'lib/containers/dag.inc'

extrn av_tile_log2
extrn av_inverse_recenter
public av1_dec_work_size
public av1_dec_init
public av1_mi_new_generation
public av1_dec_decode
public av1_dec_send
public av1_dec_send_continue
public av1_dec_ready
public av1_dec_graph
public av1_dec_graph_max
public av1_dec_graph_cells
public av1_dec_deps
public av1_dec_node
public av1_dec_retire
public av1_dec_frame_contexts
public av1_dec_tile_ctx_size
public av1_dec_frame
public av1_dec_set_output
public av1_dec_peak_size
if defined AV1_STAGE_PROFILE
public av1_dec_set_profile
end if
public av1_dec_parse_headers
public av1_frame_begin
public av1_frame_end
public av1_frame_abort
public av1_probe
public av1_tu_length
public av1_get_relative_dist
public av1_get_qidx

extrn av1_decode_sb_row
extrn av1_post_setup
extrn av1_post_lf_begin
extrn av1_post_lf_bands
extrn av1_post_lf_vband
extrn av1_post_lf_hband
extrn av1_post_upscale
extrn av1_post_lr_jobs
extrn av1_post_lr_job
extrn av1_post_cdef_prepare
extrn av1_post_cdef_band
extrn av1_post_cdef_store
extrn av1_cdf_init_non_coeff
extrn av1_cdf_init_coeff
extrn av1_cdf_load
extrn av1_cdf_save
extrn av1_motion_field_estimation
extrn av1_mf_prepare
extrn av1_mf_band
extrn av1_motion_field_storage
extrn av1_output_frame
extrn av1_select_kernels

; Largest av1_dec_init dimension: the spec's FrameWidth/FrameHeight maximum
; (frame_width_bits_minus_1 <= 15).  layout additionally bounds the largest
; arrays below 2^31 bytes.  The largest frames exercised by conformance
; streams are 16640 x 8960 (Argon profile0_core).
AV1_MAX_DIM = 65536
ALL_FRAMES  = (1 shl NUM_REF_FRAMES) - 1

; f(n) into eax (5.9 descriptors); n is an immediate or a 32-bit register
; other than edi.
macro RD n {
        mov     edi, n
        call    br_f
}
; f(n) stored as a dword AV1D field.
macro RDF dst, n {
        RD      n
        mov     dword [r15 + dst], eax
}
; Abort the current routine with status st (jumps to its .fail label, which
; restores registers and returns eax).
macro FAIL st {
        mov     eax, st
        jmp     .fail
}

section '.rodata' align 16

; 5.9.14
seg_feature_bits   db 8, 6, 6, 6, 6, 3, 0, 0
seg_feature_signed db 1, 1, 1, 1, 1, 0, 0, 0
seg_feature_max    dw 255, MAX_LOOP_FILTER, MAX_LOOP_FILTER, MAX_LOOP_FILTER
                   dw MAX_LOOP_FILTER, 7, 0, 0
; 5.9.20 Remap_Lr_Type
remap_lr_type      db RESTORE_NONE, RESTORE_SWITCHABLE, RESTORE_WIENER, RESTORE_SGRPROJ
; 7.8 Ref_Frame_List
ref_frame_list     db LAST2_FRAME, LAST3_FRAME, BWDREF_FRAME, ALTREF2_FRAME, ALTREF_FRAME
; setup_past_independence loop_filter_ref_deltas[INTRA_FRAME..ALTREF_FRAME]
lf_ref_deltas_default db 1, 0, 0, 0, -1, 0, -1, -1

section '.text' executable

; ======================================================== bit reader (4.10)
; br_f: f(n) for edi = n in 0..32 -> eax.  Reading past br_end sets br_err =
; AV1_EBOUNDS and yields zero bits; callers check br_err at the end of each
; syntax structure (and inside loops whose length depends on the bits).
; Clobbers rax, rcx, rdx, rdi, r8-r10.
br_f:
        xor     eax, eax
        test    edi, edi
        jz      .ret
        mov     r8, [r15 + AV1D.br_pos]
        mov     r9, [r15 + AV1D.br_data]
        mov     r10, [r15 + AV1D.br_end]
.bit:
        xor     edx, edx
        cmp     r8, r10
        jae     .past
        mov     rcx, r8
        shr     rcx, 3
        movzx   edx, byte [r9 + rcx]
        mov     ecx, r8d
        and     ecx, 7
        xor     ecx, 7
        shr     edx, cl
        and     edx, 1
        inc     r8
.acc:
        lea     eax, [rax*2 + rdx]
        dec     edi
        jnz     .bit
        mov     [r15 + AV1D.br_pos], r8
.ret:
        ret
.past:
        mov     dword [r15 + AV1D.br_err], AV1_EBOUNDS
        jmp     .acc

; su(n) (4.10.6): edi = n -> eax (sign-extended).
br_su:
        push    rbx
        mov     ebx, edi
        call    br_f
        lea     ecx, [rbx - 1]
        mov     edx, 1
        shl     edx, cl
        test    eax, edx
        jz      .ret
        sub     eax, edx
        sub     eax, edx
.ret:
        pop     rbx
        ret

; ns(n) (4.10.7): edi = n >= 1 -> eax in 0..n-1.
br_ns:
        push    rbx
        push    r12
        push    r13
        mov     ebx, edi                ; n
        bsr     ecx, edi
        inc     ecx                     ; w = FloorLog2(n) + 1
        mov     r12d, 1
        shl     r12d, cl
        sub     r12d, ebx               ; m = (1 << w) - n
        lea     edi, [rcx - 1]
        call    br_f                    ; v = f(w - 1)
        cmp     eax, r12d
        jb      .ret
        mov     r13d, eax
        RD      1                       ; extra_bit
        lea     eax, [rax + r13*2]
        sub     eax, r12d               ; (v << 1) - m + extra_bit
.ret:
        pop     r13
        pop     r12
        pop     rbx
        ret

; uvlc() (4.10.3) -> eax (0xFFFFFFFF for leadingZeros >= 32).
br_uvlc:
        push    rbx
        xor     ebx, ebx                ; leadingZeros
.lz:
        RD      1
        cmp     dword [r15 + AV1D.br_err], 0
        jne     .ret                    ; error is reported by the caller
        test    eax, eax
        jnz     .done
        inc     ebx
        jmp     .lz
.done:
        mov     eax, -1
        cmp     ebx, 32
        jae     .ret
        RD      ebx                     ; value
        mov     ecx, ebx
        mov     edx, 1
        shl     edx, cl
        lea     eax, [rax + rdx - 1]
.ret:
        pop     rbx
        ret

; trailing_bits(nbBits) (5.3.4) with nbBits = br_end - br_pos: requires
; nbBits > 0, trailing_one_bit = 1 and zero trailing_zero_bits.  -> eax.
br_trailing:
        push    rbx
        mov     rbx, [r15 + AV1D.br_end]
        sub     rbx, [r15 + AV1D.br_pos]
        jle     .bad
        RD      1
        cmp     eax, 1
        jne     .bad
        dec     rbx
.zero:
        test    rbx, rbx
        jz      .ok
        mov     edi, 32
        cmp     rbx, 32
        cmovb   edi, ebx
        sub     rbx, rdi
        call    br_f
        test    eax, eax
        jnz     .bad
        jmp     .zero
.ok:
        mov     eax, [r15 + AV1D.br_err]
        pop     rbx
        ret
.bad:
        mov     eax, AV1_EFORMAT
        pop     rbx
        ret

; byte_alignment() (5.3.5): zero_bit until byte aligned.  -> eax.
br_byte_alignment:
.loop:
        test    qword [r15 + AV1D.br_pos], 7
        jz      .done
        RD      1
        test    eax, eax
        jz      .loop
        mov     eax, AV1_EFORMAT
        ret
.done:
        mov     eax, [r15 + AV1D.br_err]
        ret

; Point the bit reader at OBU payload rsi of rdx bytes.
br_start:
        mov     [r15 + AV1D.br_data], rsi
        mov     qword [r15 + AV1D.br_pos], 0
        shl     rdx, 3
        mov     [r15 + AV1D.br_end], rdx
        mov     dword [r15 + AV1D.br_err], 0
        ret

; ====================================================== OBU header (5.3.1)
; obu_header: rdi = OBU record, rsi = data, rdx = bytes available -> eax.
; Parses obu_header(), obu_extension_header() and obu_size (leb128, 4.10.5).
; Without obu_size the OBU extends to the end of the available bytes
; (obu_size = sz - 1 - obu_extension_flag with sz = available bytes).
obu_header:
        test    rdx, rdx
        jz      .ebounds
        movzx   eax, byte [rsi]
        test    eax, 0x80               ; obu_forbidden_bit
        jnz     .eformat
        mov     ecx, eax
        shr     ecx, 3
        and     ecx, 15
        mov     [rdi + OBU.type], ecx
        mov     ecx, eax
        shr     ecx, 2
        and     ecx, 1
        mov     [rdi + OBU.ext], ecx
        mov     dword [rdi + OBU.tid], 0
        mov     dword [rdi + OBU.sid], 0
        mov     r8d, 1                  ; header bytes
        test    ecx, ecx
        jz      .size
        cmp     rdx, 2
        jb      .ebounds
        movzx   ecx, byte [rsi + 1]
        mov     r9d, ecx
        shr     r9d, 5
        mov     [rdi + OBU.tid], r9d
        shr     ecx, 3
        and     ecx, 3
        mov     [rdi + OBU.sid], ecx
        mov     r8d, 2
.size:
        test    eax, 2                  ; obu_has_size_field
        jz      .implicit
        xor     r9d, r9d                ; value
        xor     ecx, ecx                ; 7 * i
.leb:
        cmp     r8, rdx
        jae     .ebounds
        movzx   eax, byte [rsi + r8]
        inc     r8
        mov     r10d, eax
        and     r10d, 0x7f
        shl     r10, cl
        or      r9, r10
        test    eax, 0x80
        jz      .leb_done
        add     ecx, 7
        cmp     ecx, 56
        jb      .leb
        jmp     .eformat                ; leb128_byte 7 with its MSB set
.leb_done:
        mov     rax, 0xFFFFFFFF
        cmp     r9, rax
        ja      .eformat
        mov     rax, rdx
        sub     rax, r8
        cmp     r9, rax
        ja      .ebounds
        jmp     .store
.implicit:
        mov     r9, rdx
        sub     r9, r8
.store:
        lea     rax, [rsi + r8]
        mov     [rdi + OBU.payload], rax
        mov     [rdi + OBU.size], r9
        add     r8, r9
        mov     [rdi + OBU.total], r8
        xor     eax, eax
        ret
.ebounds:
        mov     eax, AV1_EBOUNDS
        ret
.eformat:
        mov     eax, AV1_EFORMAT
        ret

; ============================================ sequence header OBU (5.5)
; seq_header_obu: bit reader at the payload -> eax.  Touches only AV1D bytes
; below AV1D_SEQ_PREFIX (av1_probe runs it on a stack prefix).
seq_header_obu:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     dword [r15 + AV1D.seq_valid], 0
        RDF     AV1D.seq_profile, 3
        cmp     eax, 2
        ja      .eformat                ; 6.4.1: values 3..7 reserved
        test    eax, eax
        jnz     .eunsupported           ; profiles 1 and 2 are outside Main
        RDF     AV1D.still_picture, 1
        RDF     AV1D.reduced_still_picture_header, 1
        mov     dword [r15 + AV1D.equal_picture_interval], 0
        test    eax, eax
        jz      .full
        cmp     dword [r15 + AV1D.still_picture], 0
        je      .eformat                ; 6.4.1
        mov     dword [r15 + AV1D.timing_info_present_flag], 0
        mov     dword [r15 + AV1D.decoder_model_info_present_flag], 0
        mov     dword [r15 + AV1D.operating_points_cnt_minus_1], 0
        mov     dword [r15 + AV1D.operating_point_idc], 0
        RD      5
        mov     [r15 + AV1D.seq_level_idx], al
        mov     byte [r15 + AV1D.seq_tier], 0
        mov     byte [r15 + AV1D.decoder_model_present_for_this_op], 0
        jmp     .op_chosen
.full:
        xor     r12d, r12d              ; buffer_delay_length_minus_1
        mov     dword [r15 + AV1D.decoder_model_info_present_flag], 0
        RDF     AV1D.timing_info_present_flag, 1
        test    eax, eax
        jz      .no_timing
        ; timing_info() 5.5.3
        RD      32                      ; num_units_in_display_tick
        test    eax, eax
        jz      .eformat
        RD      32                      ; time_scale
        test    eax, eax
        jz      .eformat
        RDF     AV1D.equal_picture_interval, 1
        test    eax, eax
        jz      .no_ticks
        call    br_uvlc                 ; num_ticks_per_picture_minus_1
        cmp     eax, -1
        je      .eformat
.no_ticks:
        RDF     AV1D.decoder_model_info_present_flag, 1
        test    eax, eax
        jz      .no_timing
        ; decoder_model_info() 5.5.4
        RD      5
        mov     r12d, eax
        RD      32                      ; num_units_in_decoding_tick
        test    eax, eax
        jz      .eformat
        RDF     AV1D.buffer_removal_time_length_minus_1, 5
        RDF     AV1D.frame_presentation_time_length_minus_1, 5
.no_timing:
        RD      1
        mov     r13d, eax               ; initial_display_delay_present_flag
        RDF     AV1D.operating_points_cnt_minus_1, 5
        xor     ebx, ebx
.op_loop:
        RD      12
        mov     [r15 + AV1D.operating_point_idc + rbx*4], eax
        xor     ecx, ecx                ; 6.4.1: idc values are distinct
.op_unique:
        cmp     ecx, ebx
        jae     .op_level
        cmp     [r15 + AV1D.operating_point_idc + rcx*4], eax
        je      .eformat
        inc     ecx
        jmp     .op_unique
.op_level:
        RD      5
        mov     [r15 + AV1D.seq_level_idx + rbx], al
        xor     ebp, ebp
        cmp     eax, 7
        jbe     .op_tier
        RD      1
        mov     ebp, eax
.op_tier:
        mov     [r15 + AV1D.seq_tier + rbx], bpl
        xor     ebp, ebp
        cmp     dword [r15 + AV1D.decoder_model_info_present_flag], 0
        je      .op_model
        RD      1
        mov     ebp, eax
        test    eax, eax
        jz      .op_model
        lea     r14d, [r12 + 1]         ; operating_parameters_info() 5.5.5
        RD      r14d                    ; decoder_buffer_delay
        RD      r14d                    ; encoder_buffer_delay
        RD      1                       ; low_delay_mode_flag
.op_model:
        mov     [r15 + AV1D.decoder_model_present_for_this_op + rbx], bpl
        test    r13d, r13d
        jz      .op_next
        RD      1
        test    eax, eax
        jz      .op_next
        RD      4                       ; initial_display_delay_minus_1
.op_next:
        inc     ebx
        cmp     ebx, [r15 + AV1D.operating_points_cnt_minus_1]
        jbe     .op_loop
.op_chosen:
        ; choose_operating_point() = 0
        mov     eax, [r15 + AV1D.operating_point_idc]
        mov     [r15 + AV1D.OperatingPointIdc], eax
        RDF     AV1D.frame_width_bits_minus_1, 4
        RDF     AV1D.frame_height_bits_minus_1, 4
        mov     ebx, [r15 + AV1D.frame_width_bits_minus_1]
        inc     ebx
        RDF     AV1D.max_frame_width_minus_1, ebx
        mov     ebx, [r15 + AV1D.frame_height_bits_minus_1]
        inc     ebx
        RDF     AV1D.max_frame_height_minus_1, ebx
        xor     eax, eax
        mov     [r15 + AV1D.frame_id_numbers_present_flag], eax
        mov     [r15 + AV1D.delta_frame_id_length_minus_2], eax
        mov     [r15 + AV1D.additional_frame_id_length_minus_1], eax
        cmp     dword [r15 + AV1D.reduced_still_picture_header], 0
        jne     .no_ids
        RDF     AV1D.frame_id_numbers_present_flag, 1
        test    eax, eax
        jz      .no_ids
        RDF     AV1D.delta_frame_id_length_minus_2, 4
        RDF     AV1D.additional_frame_id_length_minus_1, 3
        add     eax, [r15 + AV1D.delta_frame_id_length_minus_2]
        add     eax, 3                  ; idLen
        cmp     eax, 16
        ja      .eformat                ; 6.8.2: idLen <= 16
.no_ids:
        RDF     AV1D.use_128x128_superblock, 1
        RDF     AV1D.enable_filter_intra, 1
        RDF     AV1D.enable_intra_edge_filter, 1
        cmp     dword [r15 + AV1D.reduced_still_picture_header], 0
        je      .tools
        xor     eax, eax
        mov     [r15 + AV1D.enable_interintra_compound], eax
        mov     [r15 + AV1D.enable_masked_compound], eax
        mov     [r15 + AV1D.enable_warped_motion], eax
        mov     [r15 + AV1D.enable_dual_filter], eax
        mov     [r15 + AV1D.enable_order_hint], eax
        mov     [r15 + AV1D.enable_jnt_comp], eax
        mov     [r15 + AV1D.enable_ref_frame_mvs], eax
        mov     [r15 + AV1D.seq_choose_screen_content_tools], eax
        mov     [r15 + AV1D.OrderHintBits], eax
        mov     dword [r15 + AV1D.seq_force_screen_content_tools], SELECT_SCREEN_CONTENT_TOOLS
        mov     dword [r15 + AV1D.seq_force_integer_mv], SELECT_INTEGER_MV
        jmp     .tools_done
.tools:
        RDF     AV1D.enable_interintra_compound, 1
        RDF     AV1D.enable_masked_compound, 1
        RDF     AV1D.enable_warped_motion, 1
        RDF     AV1D.enable_dual_filter, 1
        RDF     AV1D.enable_order_hint, 1
        mov     dword [r15 + AV1D.enable_jnt_comp], 0
        mov     dword [r15 + AV1D.enable_ref_frame_mvs], 0
        test    eax, eax
        jz      .no_oh
        RDF     AV1D.enable_jnt_comp, 1
        RDF     AV1D.enable_ref_frame_mvs, 1
.no_oh:
        RDF     AV1D.seq_choose_screen_content_tools, 1
        mov     dword [r15 + AV1D.seq_force_screen_content_tools], SELECT_SCREEN_CONTENT_TOOLS
        test    eax, eax
        jnz     .sct_done
        RDF     AV1D.seq_force_screen_content_tools, 1
.sct_done:
        mov     dword [r15 + AV1D.seq_force_integer_mv], SELECT_INTEGER_MV
        cmp     dword [r15 + AV1D.seq_force_screen_content_tools], 0
        je      .imv_done
        RD      1                       ; seq_choose_integer_mv
        test    eax, eax
        jnz     .imv_done
        RDF     AV1D.seq_force_integer_mv, 1
.imv_done:
        mov     dword [r15 + AV1D.OrderHintBits], 0
        cmp     dword [r15 + AV1D.enable_order_hint], 0
        je      .tools_done
        RD      3
        inc     eax
        mov     [r15 + AV1D.OrderHintBits], eax
.tools_done:
        RDF     AV1D.enable_superres, 1
        RDF     AV1D.enable_cdef, 1
        RDF     AV1D.enable_restoration, 1
        ; color_config() 5.5.2 for seq_profile 0
        RD      1                       ; high_bitdepth
        lea     eax, [rax*2 + 8]
        mov     [r15 + AV1D.BitDepth], eax
        RDF     AV1D.mono_chrome, 1
        neg     eax
        and     eax, -2
        add     eax, 3                  ; NumPlanes = mono_chrome ? 1 : 3
        mov     [r15 + AV1D.NumPlanes], eax
        mov     dword [r15 + AV1D.color_primaries], CP_UNSPECIFIED
        mov     dword [r15 + AV1D.transfer_characteristics], TC_UNSPECIFIED
        mov     dword [r15 + AV1D.matrix_coefficients], MC_UNSPECIFIED
        RD      1                       ; color_description_present_flag
        test    eax, eax
        jz      .no_desc
        RDF     AV1D.color_primaries, 8
        RDF     AV1D.transfer_characteristics, 8
        RDF     AV1D.matrix_coefficients, 8
.no_desc:
        cmp     dword [r15 + AV1D.mono_chrome], 0
        je      .color
        RDF     AV1D.color_range, 1
        mov     dword [r15 + AV1D.subsampling_x], 1
        mov     dword [r15 + AV1D.subsampling_y], 1
        mov     dword [r15 + AV1D.chroma_sample_position], CSP_UNKNOWN
        mov     dword [r15 + AV1D.separate_uv_delta_q], 0
        jmp     .color_done
.color:
        ; BT.709 / sRGB / identity selects 4:4:4, which seq_profile 0 cannot
        ; carry (6.4.1 profile table); identity matrix with subsampling is
        ; forbidden by 6.4.2.
        cmp     dword [r15 + AV1D.matrix_coefficients], MC_IDENTITY
        je      .eformat
        RDF     AV1D.color_range, 1
        mov     dword [r15 + AV1D.subsampling_x], 1
        mov     dword [r15 + AV1D.subsampling_y], 1
        RDF     AV1D.chroma_sample_position, 2
        RDF     AV1D.separate_uv_delta_q, 1
.color_done:
        RDF     AV1D.film_grain_params_present, 1
        mov     eax, [r15 + AV1D.br_err]
        test    eax, eax
        jnz     .fail
        mov     dword [r15 + AV1D.seq_valid], 1
        xor     eax, eax
        jmp     .fail
.eformat:
        mov     eax, AV1_EFORMAT
        jmp     .fail
.eunsupported:
        mov     eax, AV1_EUNSUPPORTED
.fail:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ========================================================= metadata (5.8)
; metadata_obu: bit reader at the payload -> eax.  Known metadata types are
; parsed and their trailing bits checked; ITU-T T.35 payloads and reserved or
; user-private types are ignored (6.7.1 notes).
metadata_obu:
        push    rbx
        push    r12
        push    r13
        push    r14
        push    rbp
        ; metadata_type leb128()
        xor     r12d, r12d
        xor     ebx, ebx
.leb:
        RD      8
        mov     edx, eax
        and     edx, 0x7f
        mov     ecx, ebx
        shl     rdx, cl
        or      r12, rdx
        test    eax, 0x80
        jz      .type
        add     ebx, 7
        cmp     ebx, 56
        jb      .leb
        jmp     .eformat
.type:
        cmp     r12, 1
        je      .hdr_cll
        cmp     r12, 2
        je      .hdr_mdcv
        cmp     r12, 3
        je      .scalability
        cmp     r12, 5
        je      .timecode
        mov     eax, [r15 + AV1D.br_err]        ; T.35 / reserved: ignore
        jmp     .fail
.hdr_cll:
        RD      16                      ; max_cll
        RD      16                      ; max_fall
        jmp     .trailing
.hdr_mdcv:
        mov     ebx, 8                  ; 3 x (x, y) + white point x, y
.mdcv:
        RD      16
        dec     ebx
        jnz     .mdcv
        RD      32                      ; luminance_max
        RD      32                      ; luminance_min
        jmp     .trailing
.scalability:
        RD      8                       ; scalability_mode_idc
        cmp     eax, 14                 ; SCALABILITY_SS
        jne     .trailing
        RD      2
        lea     r12d, [rax + 1]         ; spatial layers
        RD      1
        mov     r13d, eax               ; spatial_layer_dimensions_present_flag
        RD      1
        mov     r14d, eax               ; spatial_layer_description_present_flag
        RD      1
        mov     ebp, eax                ; temporal_group_description_present_flag
        RD      3                       ; scalability_structure_reserved_3bits
        test    r13d, r13d
        jz      .ss_desc
        mov     ebx, r12d
.ss_dims:
        RD      16
        RD      16
        dec     ebx
        jnz     .ss_dims
.ss_desc:
        test    r14d, r14d
        jz      .ss_tg
        mov     ebx, r12d
.ss_ref:
        RD      8
        dec     ebx
        jnz     .ss_ref
.ss_tg:
        test    ebp, ebp
        jz      .trailing
        RD      8
        mov     r12d, eax               ; temporal_group_size
.ss_group:
        test    r12d, r12d
        jz      .trailing
        RD      3
        RD      1
        RD      1
        RD      3
        mov     ebx, eax                ; temporal_group_ref_cnt
.ss_diff:
        test    ebx, ebx
        jz      .ss_group_next
        RD      8
        dec     ebx
        jmp     .ss_diff
.ss_group_next:
        dec     r12d
        jmp     .ss_group
.timecode:
        RD      5                       ; counting_type
        RD      1
        mov     ebx, eax                ; full_timestamp_flag
        RD      1                       ; discontinuity_flag
        RD      1                       ; cnt_dropped_flag
        RD      9                       ; n_frames
        test    ebx, ebx
        jz      .tc_partial
        RD      6
        RD      6
        RD      5
        jmp     .tc_offset
.tc_partial:
        RD      1                       ; seconds_flag
        test    eax, eax
        jz      .tc_offset
        RD      6
        RD      1                       ; minutes_flag
        test    eax, eax
        jz      .tc_offset
        RD      6
        RD      1                       ; hours_flag
        test    eax, eax
        jz      .tc_offset
        RD      5
.tc_offset:
        RD      5                       ; time_offset_length
        test    eax, eax
        jz      .trailing
        RD      eax
.trailing:
        mov     eax, [r15 + AV1D.br_err]
        test    eax, eax
        jnz     .fail
        call    br_trailing
        jmp     .fail
.eformat:
        mov     eax, AV1_EFORMAT
.fail:
        pop     rbp
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; ================================================== shared spec functions
; get_relative_dist(a, b) (5.9.3): edi = a, esi = b -> eax.  Clobbers rcx,
; rdx, r8.
av1_get_relative_dist:
        xor     eax, eax
        cmp     dword [r15 + AV1D.enable_order_hint], 0
        je      .ret
        mov     eax, edi
        sub     eax, esi                ; diff
        mov     ecx, [r15 + AV1D.OrderHintBits]
        dec     ecx
        mov     edx, 1
        shl     edx, cl                 ; m
        lea     r8d, [rdx - 1]
        and     r8d, eax
        and     eax, edx
        sub     r8d, eax
        mov     eax, r8d
.ret:
        ret

; get_qindex(ignoreDeltaQ, segmentId) (7.12.2): edi, esi -> eax.
; Clobbers rcx, rdx.
av1_get_qidx:
        cmp     dword [r15 + AV1D.segmentation_enabled], 0
        je      .noseg
        lea     ecx, [rsi*8 + SEG_LVL_ALT_Q]
        cmp     byte [r15 + AV1D.FeatureEnabled + rcx], 0
        je      .noseg
        movsx   edx, word [r15 + AV1D.FeatureData + rcx*2]
        mov     eax, [r15 + AV1D.base_q_idx]
        test    edi, edi
        jnz     .add
        cmp     dword [r15 + AV1D.delta_q_present], 0
        je      .add
        mov     eax, [r15 + AV1D.CurrentQIndex]
.add:
        add     eax, edx
        xor     ecx, ecx
        test    eax, eax
        cmovs   eax, ecx
        mov     ecx, 255
        cmp     eax, ecx
        cmova   eax, ecx
        ret
.noseg:
        mov     eax, [r15 + AV1D.base_q_idx]
        test    edi, edi
        jnz     .ret
        cmp     dword [r15 + AV1D.delta_q_present], 0
        je      .ret
        mov     eax, [r15 + AV1D.CurrentQIndex]
.ret:
        ret

; RefOrderHint[edi] -> eax (0 for a slot that never held a frame, the value
; the spec's key-frame reset leaves).  Clobbers rcx.
ref_hint:
        xor     eax, eax
        mov     ecx, edi
        mov     rcx, [r15 + AV1D.slot + rcx*8]
        test    rcx, rcx
        jz      .ret
        mov     eax, [rcx + FR.order_hint]
.ret:
        ret

; temporal_point_info() (5.9.31) when decoder_model_info_present_flag and
; !equal_picture_interval.
fh_temporal_point_info:
        cmp     dword [r15 + AV1D.decoder_model_info_present_flag], 0
        je      .ret
        cmp     dword [r15 + AV1D.equal_picture_interval], 0
        jne     .ret
        mov     eax, [r15 + AV1D.frame_presentation_time_length_minus_1]
        inc     eax
        RD      eax                     ; frame_presentation_time
.ret:
        ret

; load_grain_params(edi = idx) (6.8.20) -> eax.
fh_load_grain:
        mov     eax, edi
        mov     rsi, [r15 + AV1D.slot + rax*8]
        test    rsi, rsi
        jz      .estate
        add     rsi, FR.grain
        lea     rdi, [r15 + AV1D.grain]
        mov     ecx, FGP_SIZE
        rep     movsb
        xor     eax, eax
        ret
.estate:
        mov     eax, AV1_ESTATE
        ret

; reset_grain_params() (6.8.20)
fh_reset_grain:
        lea     rdi, [r15 + AV1D.grain]
        xor     eax, eax
        mov     ecx, FGP_SIZE
        rep     stosb
        ret

; ---------------------------------------------- frame size (5.9.5 - 5.9.9)
; superres_params() 5.9.8
fh_superres_params:
        mov     dword [r15 + AV1D.use_superres], 0
        cmp     dword [r15 + AV1D.enable_superres], 0
        je      .denom
        RDF     AV1D.use_superres, 1
.denom:
        mov     ecx, SUPERRES_NUM
        cmp     dword [r15 + AV1D.use_superres], 0
        je      .set
        RD      SUPERRES_DENOM_BITS
        lea     ecx, [rax + SUPERRES_DENOM_MIN]
.set:
        mov     [r15 + AV1D.SuperresDenom], ecx
        mov     eax, [r15 + AV1D.FrameWidth]
        mov     [r15 + AV1D.UpscaledWidth], eax
        imul    eax, SUPERRES_NUM
        mov     edx, ecx
        shr     edx, 1
        add     eax, edx
        xor     edx, edx
        div     ecx
        mov     [r15 + AV1D.FrameWidth], eax
        ret

; compute_image_size() 5.9.9 -> eax = AV1_OK.  Also records the largest
; UpscaledWidth / FrameHeight seen (AV1D.peak_w/peak_h, av1_dec_peak_size);
; the av1_dec_init limits are enforced by the full decoding process only.
fh_compute_image_size:
        mov     eax, [r15 + AV1D.FrameWidth]
        add     eax, 7
        shr     eax, 3
        add     eax, eax
        mov     [r15 + AV1D.MiCols], eax
        mov     eax, [r15 + AV1D.FrameHeight]
        add     eax, 7
        shr     eax, 3
        add     eax, eax
        mov     [r15 + AV1D.MiRows], eax
        mov     eax, [r15 + AV1D.UpscaledWidth]
        cmp     eax, [r15 + AV1D.peak_w]
        jbe     .h
        mov     [r15 + AV1D.peak_w], eax
.h:
        mov     eax, [r15 + AV1D.FrameHeight]
        cmp     eax, [r15 + AV1D.peak_h]
        jbe     .ok
        mov     [r15 + AV1D.peak_h], eax
.ok:
        xor     eax, eax
        ret

; frame_size() 5.9.5 -> eax
fh_frame_size:
        push    rbx
        cmp     dword [r15 + AV1D.frame_size_override_flag], 0
        je      .seq
        mov     ebx, [r15 + AV1D.frame_width_bits_minus_1]
        inc     ebx
        RD      ebx
        cmp     eax, [r15 + AV1D.max_frame_width_minus_1]
        ja      .eformat                ; 6.8.4
        inc     eax
        mov     [r15 + AV1D.FrameWidth], eax
        mov     ebx, [r15 + AV1D.frame_height_bits_minus_1]
        inc     ebx
        RD      ebx
        cmp     eax, [r15 + AV1D.max_frame_height_minus_1]
        ja      .eformat
        inc     eax
        mov     [r15 + AV1D.FrameHeight], eax
        jmp     .superres
.seq:
        mov     eax, [r15 + AV1D.max_frame_width_minus_1]
        inc     eax
        mov     [r15 + AV1D.FrameWidth], eax
        mov     eax, [r15 + AV1D.max_frame_height_minus_1]
        inc     eax
        mov     [r15 + AV1D.FrameHeight], eax
.superres:
        call    fh_superres_params
        pop     rbx
        jmp     fh_compute_image_size
.eformat:
        mov     eax, AV1_EFORMAT
        pop     rbx
        ret

; render_size() 5.9.6
fh_render_size:
        RD      1                       ; render_and_frame_size_different
        test    eax, eax
        jz      .same
        RD      16
        inc     eax
        mov     [r15 + AV1D.RenderWidth], eax
        RD      16
        inc     eax
        mov     [r15 + AV1D.RenderHeight], eax
        ret
.same:
        mov     eax, [r15 + AV1D.UpscaledWidth]
        mov     [r15 + AV1D.RenderWidth], eax
        mov     eax, [r15 + AV1D.FrameHeight]
        mov     [r15 + AV1D.RenderHeight], eax
        ret

; frame_size_with_refs() 5.9.7 -> eax (references already validated)
fh_frame_size_with_refs:
        push    rbx
        xor     ebx, ebx
.ref:
        RD      1                       ; found_ref
        test    eax, eax
        jnz     .found
        inc     ebx
        cmp     ebx, REFS_PER_FRAME
        jb      .ref
        call    fh_frame_size
        test    eax, eax
        jnz     .ret
        call    fh_render_size
        xor     eax, eax
        jmp     .ret
.found:
        mov     eax, [r15 + AV1D.ref_frame_idx + rbx*4]
        mov     rcx, [r15 + AV1D.slot + rax*8]
        mov     eax, [rcx + FR.upscaled_width]
        mov     [r15 + AV1D.UpscaledWidth], eax
        mov     [r15 + AV1D.FrameWidth], eax
        mov     eax, [rcx + FR.frame_height]
        mov     [r15 + AV1D.FrameHeight], eax
        mov     eax, [rcx + FR.render_width]
        mov     [r15 + AV1D.RenderWidth], eax
        mov     eax, [rcx + FR.render_height]
        mov     [r15 + AV1D.RenderHeight], eax
        call    fh_superres_params
        call    fh_compute_image_size
.ret:
        pop     rbx
        ret

; Reference scaling limits of 6.8.6 for every ref_frame_idx -> eax.
fh_check_ref_scaling:
        xor     ecx, ecx
.ref:
        mov     eax, [r15 + AV1D.ref_frame_idx + rcx*4]
        mov     rdx, [r15 + AV1D.slot + rax*8]
        mov     eax, [r15 + AV1D.FrameWidth]
        add     eax, eax
        cmp     eax, [rdx + FR.upscaled_width]
        jb      .eformat
        mov     eax, [r15 + AV1D.FrameHeight]
        add     eax, eax
        cmp     eax, [rdx + FR.frame_height]
        jb      .eformat
        mov     eax, [rdx + FR.upscaled_width]
        shl     eax, 4
        cmp     [r15 + AV1D.FrameWidth], eax
        ja      .eformat
        mov     eax, [rdx + FR.frame_height]
        shl     eax, 4
        cmp     [r15 + AV1D.FrameHeight], eax
        ja      .eformat
        inc     ecx
        cmp     ecx, REFS_PER_FRAME
        jb      .ref
        xor     eax, eax
        ret
.eformat:
        mov     eax, AV1_EFORMAT
        ret

; ref_frame_idx[edi] must name a valid reference (6.8.2: RefValid = 1 and
; the same bit depth and subsampling as the current frame) -> eax.
fh_check_ref:
        mov     eax, [r15 + AV1D.ref_frame_idx + rdi*4]
        cmp     byte [r15 + AV1D.RefValid + rax], 0
        je      .estate
        mov     rdx, [r15 + AV1D.slot + rax*8]
        test    rdx, rdx
        jz      .estate
        mov     eax, [rdx + FR.bit_depth]
        cmp     eax, [r15 + AV1D.BitDepth]
        jne     .eformat
        mov     eax, [rdx + FR.subsampling_x]
        cmp     eax, [r15 + AV1D.subsampling_x]
        jne     .eformat
        mov     eax, [rdx + FR.subsampling_y]
        cmp     eax, [r15 + AV1D.subsampling_y]
        jne     .eformat
        xor     eax, eax
        ret
.estate:
        mov     eax, AV1_ESTATE
        ret
.eformat:
        mov     eax, AV1_EFORMAT
        ret

; mark_ref_frames(idLen) 5.9.4
fh_mark_ref_frames:
        push    rbx
        mov     ecx, [r15 + AV1D.delta_frame_id_length_minus_2]
        add     ecx, 2
        mov     r8d, 1
        shl     r8d, cl                 ; 1 << diffLen
        mov     ecx, dword [r15 + AV1D.priv_hdr + HP.idLen]
        mov     r9d, 1
        shl     r9d, cl                 ; 1 << idLen
        mov     r10d, [r15 + AV1D.current_frame_id]
        xor     ebx, ebx
.slot:
        mov     rdx, [r15 + AV1D.slot + rbx*8]
        test    rdx, rdx
        jz      .next                   ; never stored: RefValid is 0
        mov     eax, [rdx + FR.frame_id]
        cmp     r10d, r8d
        jle     .wrap
        cmp     eax, r10d
        jg      .invalid
        mov     ecx, r10d
        sub     ecx, r8d
        cmp     eax, ecx
        jl      .invalid
        jmp     .next
.wrap:
        cmp     eax, r10d
        jle     .next
        lea     ecx, [r9 + r10]
        sub     ecx, r8d
        cmp     eax, ecx
        jge     .next
.invalid:
        mov     byte [r15 + AV1D.RefValid + rbx], 0
.next:
        inc     ebx
        cmp     ebx, NUM_REF_FRAMES
        jb      .slot
        pop     rbx
        ret

; ------------------------------------------------- set_frame_refs (7.8)
; srf_find: edi = 0 find_latest_backward, 1 find_earliest_backward,
; 2 find_latest_forward -> eax = ref or -1.
srf_find:
        mov     eax, -1
        xor     ecx, ecx
        mov     r8d, dword [r15 + AV1D.priv_hdr + HP.curFrameHint]
.loop:
        cmp     dword [r15 + AV1D.priv_hdr + HP.usedFrame + rcx*4], 0
        jne     .next
        mov     edx, dword [r15 + AV1D.priv_hdr + HP.shiftedOrderHints + rcx*4]
        cmp     edi, 2
        je      .forward
        cmp     edx, r8d
        jl      .next
        test    eax, eax
        js      .take
        test    edi, edi
        jnz     .earliest
        cmp     edx, r9d
        jge     .take
        jmp     .next
.earliest:
        cmp     edx, r9d
        jl      .take
        jmp     .next
.forward:
        cmp     edx, r8d
        jge     .next
        test    eax, eax
        js      .take
        cmp     edx, r9d
        jl      .next
.take:
        mov     eax, ecx
        mov     r9d, edx
.next:
        inc     ecx
        cmp     ecx, NUM_REF_FRAMES
        jb      .loop
        ret

; srf_assign: eax = ref from srf_find, edi = ref_frame_idx index.
srf_assign:
        test    eax, eax
        js      .ret
        mov     [r15 + AV1D.ref_frame_idx + rdi*4], eax
        mov     dword [r15 + AV1D.priv_hdr + HP.usedFrame + rax*4], 1
.ret:
        ret

; set_frame_refs(): r12d = last_frame_idx, r13d = gold_frame_idx -> eax.
fh_set_frame_refs:
        push    rbx
        xor     ebx, ebx
.init:
        mov     dword [r15 + AV1D.ref_frame_idx + rbx*4], -1
        inc     ebx
        cmp     ebx, REFS_PER_FRAME
        jb      .init
        mov     [r15 + AV1D.ref_frame_idx + (LAST_FRAME - LAST_FRAME)*4], r12d
        mov     [r15 + AV1D.ref_frame_idx + (GOLDEN_FRAME - LAST_FRAME)*4], r13d
        xor     ebx, ebx
.used:
        mov     dword [r15 + AV1D.priv_hdr + HP.usedFrame + rbx*4], 0
        inc     ebx
        cmp     ebx, NUM_REF_FRAMES
        jb      .used
        mov     dword [r15 + AV1D.priv_hdr + HP.usedFrame + r12*4], 1
        mov     dword [r15 + AV1D.priv_hdr + HP.usedFrame + r13*4], 1
        mov     ecx, [r15 + AV1D.OrderHintBits]
        dec     ecx
        mov     eax, 1
        shl     eax, cl
        mov     dword [r15 + AV1D.priv_hdr + HP.curFrameHint], eax
        xor     ebx, ebx
.shift:
        mov     edi, ebx
        call    ref_hint
        mov     edi, eax
        mov     esi, [r15 + AV1D.OrderHint]
        call    av1_get_relative_dist
        add     eax, dword [r15 + AV1D.priv_hdr + HP.curFrameHint]
        mov     dword [r15 + AV1D.priv_hdr + HP.shiftedOrderHints + rbx*4], eax
        inc     ebx
        cmp     ebx, NUM_REF_FRAMES
        jb      .shift
        mov     eax, dword [r15 + AV1D.priv_hdr + HP.curFrameHint]
        cmp     dword [r15 + AV1D.priv_hdr + HP.shiftedOrderHints + r12*4], eax
        jge     .eformat                ; lastOrderHint < curFrameHint
        cmp     dword [r15 + AV1D.priv_hdr + HP.shiftedOrderHints + r13*4], eax
        jge     .eformat                ; goldOrderHint < curFrameHint
        xor     edi, edi
        call    srf_find
        mov     edi, ALTREF_FRAME - LAST_FRAME
        call    srf_assign
        mov     edi, 1
        call    srf_find
        mov     edi, BWDREF_FRAME - LAST_FRAME
        call    srf_assign
        mov     edi, 1
        call    srf_find
        mov     edi, ALTREF2_FRAME - LAST_FRAME
        call    srf_assign
        xor     ebx, ebx
.fwd:
        lea     rax, [ref_frame_list]
        movzx   eax, byte [rax + rbx]
        cmp     dword [r15 + AV1D.ref_frame_idx + (rax - LAST_FRAME)*4], 0
        jge     .fwd_next
        mov     edi, 2
        call    srf_find
        lea     rdi, [ref_frame_list]
        movzx   edi, byte [rdi + rbx]
        sub     edi, LAST_FRAME
        call    srf_assign
.fwd_next:
        inc     ebx
        cmp     ebx, REFS_PER_FRAME - 2
        jb      .fwd
        mov     eax, -1                 ; ref with the smallest output order
        xor     ecx, ecx
.early:
        mov     edx, dword [r15 + AV1D.priv_hdr + HP.shiftedOrderHints + rcx*4]
        test    eax, eax
        js      .early_take
        cmp     edx, r9d
        jge     .early_next
.early_take:
        mov     eax, ecx
        mov     r9d, edx
.early_next:
        inc     ecx
        cmp     ecx, NUM_REF_FRAMES
        jb      .early
        xor     ecx, ecx
.fill:
        cmp     dword [r15 + AV1D.ref_frame_idx + rcx*4], 0
        jge     .fill_next
        mov     [r15 + AV1D.ref_frame_idx + rcx*4], eax
.fill_next:
        inc     ecx
        cmp     ecx, REFS_PER_FRAME
        jb      .fill
        xor     eax, eax
        pop     rbx
        ret
.eformat:
        mov     eax, AV1_EFORMAT
        pop     rbx
        ret

; ------------------------------------------------------ tile info (5.9.15)
; Increment loop of increment_tile_{cols,rows}_log2: ebx = start value,
; esi = maximum -> ebx.
tile_inc_log2:
        push    r12
        mov     r12d, esi
.loop:
        cmp     ebx, r12d
        jae     .done
        RD      1
        test    eax, eax
        jz      .done
        inc     ebx
        jmp     .loop
.done:
        pop     r12
        ret

; tile_info() -> eax
fh_tile_info:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     ecx, [r15 + AV1D.use_128x128_superblock]
        add     ecx, 4                          ; sbShift
        mov     dword [r15 + AV1D.priv_hdr + HP.sbShift], ecx
        mov     edx, 1
        shl     edx, cl
        dec     edx
        mov     eax, [r15 + AV1D.MiCols]
        add     eax, edx
        shr     eax, cl
        mov     dword [r15 + AV1D.priv_hdr + HP.sbCols], eax
        mov     eax, [r15 + AV1D.MiRows]
        add     eax, edx
        shr     eax, cl
        mov     dword [r15 + AV1D.priv_hdr + HP.sbRows], eax
        add     ecx, 2                          ; sbSize
        mov     eax, MAX_TILE_WIDTH
        shr     eax, cl
        mov     dword [r15 + AV1D.priv_hdr + HP.maxTileWidthSb], eax
        add     ecx, ecx
        mov     eax, MAX_TILE_AREA
        shr     eax, cl
        mov     dword [r15 + AV1D.priv_hdr + HP.maxTileAreaSb], eax
        mov     edi, dword [r15 + AV1D.priv_hdr + HP.maxTileWidthSb]
        mov     esi, dword [r15 + AV1D.priv_hdr + HP.sbCols]
        call    av_tile_log2
        mov     dword [r15 + AV1D.priv_hdr + HP.minLog2TileCols], eax
        mov     esi, dword [r15 + AV1D.priv_hdr + HP.sbCols]
        mov     eax, MAX_TILE_COLS
        cmp     esi, eax
        cmova   esi, eax
        mov     edi, 1
        call    av_tile_log2
        mov     dword [r15 + AV1D.priv_hdr + HP.maxLog2TileCols], eax
        mov     esi, dword [r15 + AV1D.priv_hdr + HP.sbRows]
        mov     eax, MAX_TILE_ROWS
        cmp     esi, eax
        cmova   esi, eax
        mov     edi, 1
        call    av_tile_log2
        mov     dword [r15 + AV1D.priv_hdr + HP.maxLog2TileRows], eax
        mov     esi, dword [r15 + AV1D.priv_hdr + HP.sbRows]
        imul    esi, dword [r15 + AV1D.priv_hdr + HP.sbCols]
        mov     edi, dword [r15 + AV1D.priv_hdr + HP.maxTileAreaSb]
        call    av_tile_log2
        mov     ecx, dword [r15 + AV1D.priv_hdr + HP.minLog2TileCols]
        cmp     eax, ecx
        cmovb   eax, ecx
        mov     dword [r15 + AV1D.priv_hdr + HP.minLog2Tiles], eax
        RD      1                               ; uniform_tile_spacing_flag
        test    eax, eax
        jz      .nonuniform
        mov     ebx, dword [r15 + AV1D.priv_hdr + HP.minLog2TileCols]
        mov     esi, dword [r15 + AV1D.priv_hdr + HP.maxLog2TileCols]
        call    tile_inc_log2
        mov     [r15 + AV1D.TileColsLog2], ebx
        mov     ecx, ebx
        mov     eax, 1
        shl     eax, cl
        dec     eax
        add     eax, dword [r15 + AV1D.priv_hdr + HP.sbCols]
        shr     eax, cl
        mov     r14d, eax                       ; tileWidthSb
        xor     r12d, r12d
        xor     r13d, r13d
.ucol:
        cmp     r13d, dword [r15 + AV1D.priv_hdr + HP.sbCols]
        jae     .ucol_done
        mov     eax, r13d
        mov     ecx, dword [r15 + AV1D.priv_hdr + HP.sbShift]
        shl     eax, cl
        mov     [r15 + AV1D.MiColStarts + r12*4], eax
        inc     r12d
        add     r13d, r14d
        jmp     .ucol
.ucol_done:
        mov     eax, [r15 + AV1D.MiCols]
        mov     [r15 + AV1D.MiColStarts + r12*4], eax
        mov     [r15 + AV1D.TileCols], r12d
        mov     ebx, dword [r15 + AV1D.priv_hdr + HP.minLog2Tiles]
        sub     ebx, [r15 + AV1D.TileColsLog2]
        xor     eax, eax
        test    ebx, ebx
        cmovs   ebx, eax                        ; minLog2TileRows
        mov     esi, dword [r15 + AV1D.priv_hdr + HP.maxLog2TileRows]
        call    tile_inc_log2
        mov     [r15 + AV1D.TileRowsLog2], ebx
        mov     ecx, ebx
        mov     eax, 1
        shl     eax, cl
        dec     eax
        add     eax, dword [r15 + AV1D.priv_hdr + HP.sbRows]
        shr     eax, cl
        mov     ebp, eax                        ; tileHeightSb
        mov     eax, r14d
        imul    eax, ebp
        cmp     eax, dword [r15 + AV1D.priv_hdr + HP.maxTileAreaSb]
        ja      .eformat                        ; 6.8.14 tile area
        xor     r12d, r12d
        xor     r13d, r13d
.urow:
        cmp     r13d, dword [r15 + AV1D.priv_hdr + HP.sbRows]
        jae     .urow_done
        cmp     r12d, MAX_TILE_ROWS
        jae     .eformat                        ; 6.8.14 TileRows limit
        mov     eax, r13d
        mov     ecx, dword [r15 + AV1D.priv_hdr + HP.sbShift]
        shl     eax, cl
        mov     [r15 + AV1D.MiRowStarts + r12*4], eax
        inc     r12d
        add     r13d, ebp
        jmp     .urow
.urow_done:
        mov     eax, [r15 + AV1D.MiRows]
        mov     [r15 + AV1D.MiRowStarts + r12*4], eax
        mov     [r15 + AV1D.TileRows], r12d
        jmp     .context
.nonuniform:
        xor     ebp, ebp                        ; widestTileSb
        xor     r12d, r12d
        xor     r13d, r13d
.ncol:
        cmp     r13d, dword [r15 + AV1D.priv_hdr + HP.sbCols]
        jae     .ncol_done
        cmp     r12d, MAX_TILE_COLS
        jae     .eformat                        ; 6.8.14 TileCols limit
        mov     eax, r13d
        mov     ecx, dword [r15 + AV1D.priv_hdr + HP.sbShift]
        shl     eax, cl
        mov     [r15 + AV1D.MiColStarts + r12*4], eax
        mov     edi, dword [r15 + AV1D.priv_hdr + HP.sbCols]
        sub     edi, r13d
        mov     eax, dword [r15 + AV1D.priv_hdr + HP.maxTileWidthSb]
        cmp     edi, eax
        cmova   edi, eax                        ; maxWidth
        call    br_ns                           ; width_in_sbs_minus_1
        inc     eax
        cmp     eax, ebp
        cmova   ebp, eax
        add     r13d, eax
        inc     r12d
        jmp     .ncol
.ncol_done:
        mov     eax, [r15 + AV1D.MiCols]
        mov     [r15 + AV1D.MiColStarts + r12*4], eax
        mov     [r15 + AV1D.TileCols], r12d
        mov     edi, 1
        mov     esi, r12d
        call    av_tile_log2
        mov     [r15 + AV1D.TileColsLog2], eax
        mov     eax, dword [r15 + AV1D.priv_hdr + HP.sbRows]
        imul    eax, dword [r15 + AV1D.priv_hdr + HP.sbCols]
        mov     ecx, dword [r15 + AV1D.priv_hdr + HP.minLog2Tiles]
        test    ecx, ecx
        jz      .area
        inc     ecx
        shr     eax, cl
.area:
        xor     edx, edx
        div     ebp
        mov     ecx, 1
        cmp     eax, ecx
        cmovb   eax, ecx
        mov     r14d, eax                       ; maxTileHeightSb
        xor     r12d, r12d
        xor     r13d, r13d
.nrow:
        cmp     r13d, dword [r15 + AV1D.priv_hdr + HP.sbRows]
        jae     .nrow_done
        cmp     r12d, MAX_TILE_ROWS
        jae     .eformat
        mov     eax, r13d
        mov     ecx, dword [r15 + AV1D.priv_hdr + HP.sbShift]
        shl     eax, cl
        mov     [r15 + AV1D.MiRowStarts + r12*4], eax
        mov     edi, dword [r15 + AV1D.priv_hdr + HP.sbRows]
        sub     edi, r13d
        cmp     edi, r14d
        cmova   edi, r14d                       ; maxHeight
        call    br_ns                           ; height_in_sbs_minus_1
        inc     eax
        add     r13d, eax
        inc     r12d
        jmp     .nrow
.nrow_done:
        mov     eax, [r15 + AV1D.MiRows]
        mov     [r15 + AV1D.MiRowStarts + r12*4], eax
        mov     [r15 + AV1D.TileRows], r12d
        mov     edi, 1
        mov     esi, r12d
        call    av_tile_log2
        mov     [r15 + AV1D.TileRowsLog2], eax
.context:
        mov     dword [r15 + AV1D.context_update_tile_id], 0
        mov     ebx, [r15 + AV1D.TileColsLog2]
        add     ebx, [r15 + AV1D.TileRowsLog2]
        jz      .ok
        RDF     AV1D.context_update_tile_id, ebx
        mov     ecx, [r15 + AV1D.TileCols]
        imul    ecx, [r15 + AV1D.TileRows]
        cmp     eax, ecx
        jae     .eformat                        ; 6.8.14
        RD      2
        inc     eax
        mov     [r15 + AV1D.TileSizeBytes], eax
.ok:
        xor     eax, eax
        jmp     .fail
.eformat:
        mov     eax, AV1_EFORMAT
.fail:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ------------------------------------------- quantization params (5.9.12)
; read_delta_q() 5.9.13 -> eax
fh_read_delta_q:
        RD      1                               ; delta_coded
        test    eax, eax
        jz      .ret
        mov     edi, 7
        call    br_su
.ret:
        ret

fh_quantization_params:
        push    rbx
        RDF     AV1D.base_q_idx, 8
        call    fh_read_delta_q
        mov     [r15 + AV1D.DeltaQYDc], eax
        cmp     dword [r15 + AV1D.NumPlanes], 1
        jbe     .mono
        xor     ebx, ebx                        ; diff_uv_delta
        cmp     dword [r15 + AV1D.separate_uv_delta_q], 0
        je      .u
        RD      1
        mov     ebx, eax
.u:
        call    fh_read_delta_q
        mov     [r15 + AV1D.DeltaQUDc], eax
        call    fh_read_delta_q
        mov     [r15 + AV1D.DeltaQUAc], eax
        test    ebx, ebx
        jz      .v_same
        call    fh_read_delta_q
        mov     [r15 + AV1D.DeltaQVDc], eax
        call    fh_read_delta_q
        mov     [r15 + AV1D.DeltaQVAc], eax
        jmp     .qm
.v_same:
        mov     eax, [r15 + AV1D.DeltaQUDc]
        mov     [r15 + AV1D.DeltaQVDc], eax
        mov     eax, [r15 + AV1D.DeltaQUAc]
        mov     [r15 + AV1D.DeltaQVAc], eax
        jmp     .qm
.mono:
        xor     eax, eax
        mov     [r15 + AV1D.DeltaQUDc], eax
        mov     [r15 + AV1D.DeltaQUAc], eax
        mov     [r15 + AV1D.DeltaQVDc], eax
        mov     [r15 + AV1D.DeltaQVAc], eax
.qm:
        RDF     AV1D.using_qmatrix, 1
        test    eax, eax
        jz      .ret
        RDF     AV1D.qm_y, 4
        RDF     AV1D.qm_u, 4
        mov     [r15 + AV1D.qm_v], eax
        cmp     dword [r15 + AV1D.separate_uv_delta_q], 0
        je      .ret
        RDF     AV1D.qm_v, 4
.ret:
        pop     rbx
        ret

; ------------------------------------------ segmentation params (5.9.14)
fh_segmentation_params:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        RDF     AV1D.segmentation_enabled, 1
        test    eax, eax
        jz      .disabled
        cmp     dword [r15 + AV1D.primary_ref_frame], PRIMARY_REF_NONE
        jne     .flags
        mov     dword [r15 + AV1D.segmentation_update_map], 1
        mov     dword [r15 + AV1D.segmentation_temporal_update], 0
        mov     dword [r15 + AV1D.segmentation_update_data], 1
        jmp     .data
.flags:
        RDF     AV1D.segmentation_update_map, 1
        mov     dword [r15 + AV1D.segmentation_temporal_update], 0
        test    eax, eax
        jz      .update_data
        RDF     AV1D.segmentation_temporal_update, 1
.update_data:
        RDF     AV1D.segmentation_update_data, 1
.data:
        cmp     dword [r15 + AV1D.segmentation_update_data], 0
        je      .scan
        xor     ebx, ebx                        ; i * SEG_LVL_MAX + j
.feature:
        RD      1                               ; feature_enabled
        mov     [r15 + AV1D.FeatureEnabled + rbx], al
        xor     r12d, r12d                      ; clippedValue
        test    eax, eax
        jz      .store
        mov     r13d, ebx
        and     r13d, SEG_LVL_MAX - 1           ; j
        lea     rbp, [seg_feature_max]
        movzx   r14d, word [rbp + r13*2]        ; limit
        lea     rbp, [seg_feature_bits]
        movzx   edi, byte [rbp + r13]           ; bitsToRead
        lea     rbp, [seg_feature_signed]
        cmp     byte [rbp + r13], 0
        je      .unsigned
        inc     edi
        call    br_su
        mov     r12d, eax
        cmp     r12d, r14d
        cmovg   r12d, r14d
        neg     r14d
        cmp     r12d, r14d
        cmovl   r12d, r14d
        jmp     .store
.unsigned:
        call    br_f
        mov     r12d, eax
        cmp     r12d, r14d
        cmova   r12d, r14d
.store:
        mov     [r15 + AV1D.FeatureData + rbx*2], r12w
        inc     ebx
        cmp     ebx, MAX_SEGMENTS * SEG_LVL_MAX
        jb      .feature
        jmp     .scan
.disabled:
        xor     eax, eax
        xor     ecx, ecx
.clear:
        mov     [r15 + AV1D.FeatureEnabled + rcx], al
        mov     [r15 + AV1D.FeatureData + rcx*2], ax
        inc     ecx
        cmp     ecx, MAX_SEGMENTS * SEG_LVL_MAX
        jb      .clear
.scan:
        xor     eax, eax
        mov     [r15 + AV1D.SegIdPreSkip], eax
        mov     [r15 + AV1D.LastActiveSegId], eax
        xor     ecx, ecx
.scan_loop:
        cmp     byte [r15 + AV1D.FeatureEnabled + rcx], 0
        je      .scan_next
        mov     eax, ecx
        shr     eax, 3
        mov     [r15 + AV1D.LastActiveSegId], eax
        mov     eax, ecx
        and     eax, SEG_LVL_MAX - 1
        cmp     eax, SEG_LVL_REF_FRAME
        jb      .scan_next
        mov     dword [r15 + AV1D.SegIdPreSkip], 1
.scan_next:
        inc     ecx
        cmp     ecx, MAX_SEGMENTS * SEG_LVL_MAX
        jb      .scan_loop
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; -------------------------------------- delta q / lf params (5.9.17-18)
fh_delta_params:
        xor     eax, eax
        mov     [r15 + AV1D.delta_q_res], eax
        mov     [r15 + AV1D.delta_q_present], eax
        mov     [r15 + AV1D.delta_lf_present], eax
        mov     [r15 + AV1D.delta_lf_res], eax
        mov     [r15 + AV1D.delta_lf_multi], eax
        cmp     dword [r15 + AV1D.base_q_idx], 0
        je      .ret
        RDF     AV1D.delta_q_present, 1
        test    eax, eax
        jz      .ret
        RDF     AV1D.delta_q_res, 2
        cmp     dword [r15 + AV1D.allow_intrabc], 0
        jne     .ret
        RDF     AV1D.delta_lf_present, 1
        test    eax, eax
        jz      .ret
        RDF     AV1D.delta_lf_res, 2
        RDF     AV1D.delta_lf_multi, 1
.ret:
        ret

; ----------------------------------------- lossless derivation (5.9.2)
; CodedLossless, LosslessArray, SegQMLevel, AllLossless -> eax
fh_lossless:
        push    rbx
        mov     dword [r15 + AV1D.CodedLossless], 1
        xor     ebx, ebx
.seg:
        mov     edi, 1
        mov     esi, ebx
        call    av1_get_qidx
        xor     ecx, ecx
        test    eax, eax
        jnz     .set
        mov     eax, [r15 + AV1D.DeltaQYDc]
        or      eax, [r15 + AV1D.DeltaQUAc]
        or      eax, [r15 + AV1D.DeltaQUDc]
        or      eax, [r15 + AV1D.DeltaQVAc]
        or      eax, [r15 + AV1D.DeltaQVDc]
        jnz     .set
        inc     ecx
.set:
        mov     [r15 + AV1D.LosslessArray + rbx], cl
        test    ecx, ecx
        jnz     .qm
        mov     dword [r15 + AV1D.CodedLossless], 0
.qm:
        cmp     dword [r15 + AV1D.using_qmatrix], 0
        je      .next
        test    ecx, ecx
        jz      .qm_levels
        mov     byte [r15 + AV1D.SegQMLevel + rbx], 15
        mov     byte [r15 + AV1D.SegQMLevel + MAX_SEGMENTS + rbx], 15
        mov     byte [r15 + AV1D.SegQMLevel + 2*MAX_SEGMENTS + rbx], 15
        jmp     .next
.qm_levels:
        mov     eax, [r15 + AV1D.qm_y]
        mov     [r15 + AV1D.SegQMLevel + rbx], al
        mov     eax, [r15 + AV1D.qm_u]
        mov     [r15 + AV1D.SegQMLevel + MAX_SEGMENTS + rbx], al
        mov     eax, [r15 + AV1D.qm_v]
        mov     [r15 + AV1D.SegQMLevel + 2*MAX_SEGMENTS + rbx], al
.next:
        inc     ebx
        cmp     ebx, MAX_SEGMENTS
        jb      .seg
        xor     eax, eax
        cmp     dword [r15 + AV1D.CodedLossless], 0
        je      .all
        mov     ecx, [r15 + AV1D.FrameWidth]
        cmp     ecx, [r15 + AV1D.UpscaledWidth]
        sete    al
.all:
        mov     [r15 + AV1D.AllLossless], eax
        ; 6.8.2: delta_q_present is 0 when CodedLossless is 1
        xor     eax, eax
        cmp     dword [r15 + AV1D.CodedLossless], 0
        je      .ret
        cmp     dword [r15 + AV1D.delta_q_present], 0
        je      .ret
        mov     eax, AV1_EFORMAT
.ret:
        pop     rbx
        ret

; --------------------------------------------- loop filter params (5.9.11)
; Default loop_filter_ref_deltas / mode deltas (setup_past_independence).
fh_lf_default_deltas:
        lea     rax, [lf_ref_deltas_default]
        mov     rax, [rax]
        mov     qword [r15 + AV1D.loop_filter_ref_deltas], rax
        mov     word [r15 + AV1D.loop_filter_mode_deltas], 0
        ret

fh_loop_filter_params:
        push    rbx
        mov     eax, [r15 + AV1D.CodedLossless]
        or      eax, [r15 + AV1D.allow_intrabc]
        jz      .read
        mov     dword [r15 + AV1D.loop_filter_level], 0
        mov     dword [r15 + AV1D.loop_filter_level + 4], 0
        call    fh_lf_default_deltas
        pop     rbx
        ret
.read:
        RDF     AV1D.loop_filter_level, 6
        RDF     AV1D.loop_filter_level + 4, 6
        cmp     dword [r15 + AV1D.NumPlanes], 1
        jbe     .sharp
        mov     eax, [r15 + AV1D.loop_filter_level]
        or      eax, [r15 + AV1D.loop_filter_level + 4]
        jz      .sharp
        RDF     AV1D.loop_filter_level + 8, 6
        RDF     AV1D.loop_filter_level + 12, 6
.sharp:
        RDF     AV1D.loop_filter_sharpness, 3
        RDF     AV1D.loop_filter_delta_enabled, 1
        test    eax, eax
        jz      .done
        RD      1                               ; loop_filter_delta_update
        test    eax, eax
        jz      .done
        xor     ebx, ebx
.ref:
        RD      1                               ; update_ref_delta
        test    eax, eax
        jz      .ref_next
        mov     edi, 7
        call    br_su
        mov     [r15 + AV1D.loop_filter_ref_deltas + rbx], al
.ref_next:
        inc     ebx
        cmp     ebx, TOTAL_REFS_PER_FRAME
        jb      .ref
        xor     ebx, ebx
.mode:
        RD      1                               ; update_mode_delta
        test    eax, eax
        jz      .mode_next
        mov     edi, 7
        call    br_su
        mov     [r15 + AV1D.loop_filter_mode_deltas + rbx], al
.mode_next:
        inc     ebx
        cmp     ebx, 2
        jb      .mode
.done:
        pop     rbx
        ret

; --------------------------------------------------- cdef params (5.9.19)
fh_cdef_params:
        push    rbx
        mov     eax, [r15 + AV1D.CodedLossless]
        or      eax, [r15 + AV1D.allow_intrabc]
        jnz     .off
        cmp     dword [r15 + AV1D.enable_cdef], 0
        jne     .read
.off:
        mov     dword [r15 + AV1D.cdef_bits], 0
        mov     byte [r15 + AV1D.cdef_y_pri_strength], 0
        mov     byte [r15 + AV1D.cdef_y_sec_strength], 0
        mov     byte [r15 + AV1D.cdef_uv_pri_strength], 0
        mov     byte [r15 + AV1D.cdef_uv_sec_strength], 0
        mov     dword [r15 + AV1D.CdefDamping], 3
        pop     rbx
        ret
.read:
        RD      2
        add     eax, 3
        mov     [r15 + AV1D.CdefDamping], eax
        RDF     AV1D.cdef_bits, 2
        xor     ebx, ebx
.strength:
        RD      4
        mov     [r15 + AV1D.cdef_y_pri_strength + rbx], al
        RD      2
        cmp     eax, 3
        jne     .ysec
        inc     eax
.ysec:
        mov     [r15 + AV1D.cdef_y_sec_strength + rbx], al
        cmp     dword [r15 + AV1D.NumPlanes], 1
        jbe     .next
        RD      4
        mov     [r15 + AV1D.cdef_uv_pri_strength + rbx], al
        RD      2
        cmp     eax, 3
        jne     .uvsec
        inc     eax
.uvsec:
        mov     [r15 + AV1D.cdef_uv_sec_strength + rbx], al
.next:
        inc     ebx
        mov     ecx, [r15 + AV1D.cdef_bits]
        mov     eax, 1
        shl     eax, cl
        cmp     ebx, eax
        jb      .strength
        pop     rbx
        ret

; ---------------------------------------- loop restoration params (5.9.20)
fh_lr_params:
        push    rbx
        push    r12
        mov     eax, [r15 + AV1D.AllLossless]
        or      eax, [r15 + AV1D.allow_intrabc]
        jnz     .off
        cmp     dword [r15 + AV1D.enable_restoration], 0
        jne     .read
.off:
        xor     eax, eax
        mov     [r15 + AV1D.FrameRestorationType], eax
        mov     [r15 + AV1D.FrameRestorationType + 4], eax
        mov     [r15 + AV1D.FrameRestorationType + 8], eax
        mov     [r15 + AV1D.UsesLr], eax
        jmp     .ret
.read:
        xor     eax, eax
        mov     [r15 + AV1D.UsesLr], eax
        mov     [r15 + AV1D.usesChromaLr], eax
        xor     ebx, ebx
.plane:
        RD      2                               ; lr_type
        lea     rcx, [remap_lr_type]
        movzx   eax, byte [rcx + rax]
        mov     [r15 + AV1D.FrameRestorationType + rbx*4], eax
        test    eax, eax
        jz      .plane_next
        mov     dword [r15 + AV1D.UsesLr], 1
        test    ebx, ebx
        jz      .plane_next
        mov     dword [r15 + AV1D.usesChromaLr], 1
.plane_next:
        inc     ebx
        cmp     ebx, [r15 + AV1D.NumPlanes]
        jb      .plane
        cmp     dword [r15 + AV1D.UsesLr], 0
        je      .ret
        RD      1
        mov     r12d, eax                       ; lr_unit_shift
        cmp     dword [r15 + AV1D.use_128x128_superblock], 0
        je      .sb64
        inc     r12d
        jmp     .size
.sb64:
        test    r12d, r12d
        jz      .size
        RD      1                               ; lr_unit_extra_shift
        add     r12d, eax
.size:
        mov     ecx, 2
        sub     ecx, r12d
        mov     eax, RESTORATION_TILESIZE_MAX
        shr     eax, cl
        mov     [r15 + AV1D.LoopRestorationSize], eax
        xor     ebx, ebx                        ; lr_uv_shift
        cmp     dword [r15 + AV1D.subsampling_x], 0
        je      .uv
        cmp     dword [r15 + AV1D.subsampling_y], 0
        je      .uv
        cmp     dword [r15 + AV1D.usesChromaLr], 0
        je      .uv
        RD      1
        mov     ebx, eax
.uv:
        mov     eax, [r15 + AV1D.LoopRestorationSize]
        mov     ecx, ebx
        shr     eax, cl
        mov     [r15 + AV1D.LoopRestorationSize + 4], eax
        mov     [r15 + AV1D.LoopRestorationSize + 8], eax
.ret:
        pop     r12
        pop     rbx
        ret

; ------------------------------------------------ skip mode params (5.9.22)
fh_skip_mode_params:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        cmp     dword [r15 + AV1D.FrameIsIntra], 0
        jne     .not_allowed
        cmp     dword [r15 + AV1D.reference_select], 0
        je      .not_allowed
        cmp     dword [r15 + AV1D.enable_order_hint], 0
        je      .not_allowed
        mov     r12d, -1                        ; forwardIdx
        mov     r14d, -1                        ; backwardIdx
        xor     ebx, ebx
.scan:
        mov     eax, [r15 + AV1D.ref_frame_idx + rbx*4]
        mov     edi, eax
        call    ref_hint
        mov     ebp, eax                        ; refHint
        mov     edi, ebp
        mov     esi, [r15 + AV1D.OrderHint]
        call    av1_get_relative_dist
        test    eax, eax
        jns     .not_fwd
        test    r12d, r12d
        js      .take_fwd
        mov     edi, ebp
        mov     esi, r13d
        call    av1_get_relative_dist
        test    eax, eax
        jle     .next
.take_fwd:
        mov     r12d, ebx
        mov     r13d, ebp                       ; forwardHint
        jmp     .next
.not_fwd:
        test    eax, eax
        jz      .next
        test    r14d, r14d
        js      .take_bwd
        mov     edi, ebp
        mov     esi, dword [r15 + AV1D.priv_hdr + HP.skipHint]
        call    av1_get_relative_dist
        test    eax, eax
        jns     .next
.take_bwd:
        mov     r14d, ebx
        mov     dword [r15 + AV1D.priv_hdr + HP.skipHint], ebp       ; backwardHint
.next:
        inc     ebx
        cmp     ebx, REFS_PER_FRAME
        jb      .scan
        test    r12d, r12d
        js      .not_allowed
        test    r14d, r14d
        js      .second
        mov     eax, r12d
        mov     ecx, r14d
        jmp     .allowed
.second:
        mov     r14d, -1                        ; secondForwardIdx
        xor     ebx, ebx
.scan2:
        mov     edi, [r15 + AV1D.ref_frame_idx + rbx*4]
        call    ref_hint
        mov     ebp, eax
        mov     edi, ebp
        mov     esi, r13d
        call    av1_get_relative_dist
        test    eax, eax
        jns     .next2
        test    r14d, r14d
        js      .take2
        mov     edi, ebp
        mov     esi, dword [r15 + AV1D.priv_hdr + HP.skipHint]
        call    av1_get_relative_dist
        test    eax, eax
        jle     .next2
.take2:
        mov     r14d, ebx
        mov     dword [r15 + AV1D.priv_hdr + HP.skipHint], ebp       ; secondForwardHint
.next2:
        inc     ebx
        cmp     ebx, REFS_PER_FRAME
        jb      .scan2
        test    r14d, r14d
        js      .not_allowed
        mov     eax, r12d
        mov     ecx, r14d
.allowed:
        mov     edx, eax                        ; Min / Max of the two indices
        cmp     eax, ecx
        cmova   eax, ecx
        cmova   ecx, edx
        add     eax, LAST_FRAME
        add     ecx, LAST_FRAME
        mov     [r15 + AV1D.SkipModeFrame], eax
        mov     [r15 + AV1D.SkipModeFrame + 4], ecx
        RDF     AV1D.skip_mode_present, 1
        jmp     .ret
.not_allowed:
        mov     dword [r15 + AV1D.skip_mode_present], 0
.ret:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; --------------------------------------- global motion params (5.9.24-28)
; decode_subexp(numSyms = edi) 5.9.27 -> eax
fh_decode_subexp:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r12d, edi                       ; numSyms
        xor     ebx, ebx                        ; i
        xor     r13d, r13d                      ; mk
.loop:
        mov     r14d, 3                         ; b2 = i ? k + i - 1 : k
        test    ebx, ebx
        jz      .b2
        lea     r14d, [rbx + 2]
.b2:
        mov     ecx, r14d
        mov     ebp, 1
        shl     ebp, cl                         ; a
        lea     eax, [rbp + rbp*2]
        add     eax, r13d
        cmp     r12d, eax
        ja      .more
        mov     edi, r12d
        sub     edi, r13d
        call    br_ns                           ; subexp_final_bits
        add     eax, r13d
        jmp     .ret
.more:
        RD      1                               ; subexp_more_bits
        test    eax, eax
        jz      .bits
        inc     ebx
        add     r13d, ebp
        jmp     .loop
.bits:
        RD      r14d                            ; subexp_bits
        add     eax, r13d
.ret:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; decode_unsigned_subexp_with_ref(mx = edi, r = esi) 5.9.26 -> eax
fh_decode_unsigned_subexp_with_ref:
        push    rbx
        push    r12
        push    r13
        mov     ebx, edi
        mov     r12d, esi
        call    fh_decode_subexp                ; v
        lea     ecx, [r12*2]
        cmp     ecx, ebx
        jg      .high
        mov     edi, r12d
        mov     esi, eax
        call    av_inverse_recenter
        jmp     .ret
.high:
        lea     edi, [rbx - 1]
        sub     edi, r12d
        mov     esi, eax
        call    av_inverse_recenter
        lea     ecx, [rbx - 1]
        sub     ecx, eax
        mov     eax, ecx
.ret:
        pop     r13
        pop     r12
        pop     rbx
        ret

; read_global_param(type = edi, ref = esi, idx = edx) 5.9.25
fh_read_global_param:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     r12d, esi
        mov     r13d, edx
        mov     ebx, GM_ABS_ALPHA_BITS          ; absBits
        mov     ebp, GM_ALPHA_PREC_BITS         ; precBits
        cmp     r13d, 2
        jae     .prec
        cmp     edi, TRANSLATION
        jne     .trans_bits
        mov     eax, [r15 + AV1D.allow_high_precision_mv]
        xor     eax, 1
        mov     ebx, GM_ABS_TRANS_ONLY_BITS
        sub     ebx, eax
        mov     ebp, GM_TRANS_ONLY_PREC_BITS
        sub     ebp, eax
        jmp     .prec
.trans_bits:
        mov     ebx, GM_ABS_TRANS_BITS
        mov     ebp, GM_TRANS_PREC_BITS
.prec:
        mov     r14d, WARPEDMODEL_PREC_BITS
        sub     r14d, ebp                       ; precDiff
        xor     r9d, r9d                        ; sub
        xor     r8d, r8d                        ; round
        cmp     r13d, 2
        je      .diag
        cmp     r13d, 5
        jne     .nodiag
.diag:
        mov     ecx, ebp
        mov     r9d, 1
        shl     r9d, cl
        mov     r8d, 1 shl WARPEDMODEL_PREC_BITS
.nodiag:
        mov     ebp, r8d                        ; keep round
        mov     ecx, ebx
        mov     ebx, 1
        shl     ebx, cl                         ; mx
        imul    eax, r12d, 6
        add     eax, r13d
        mov     eax, [r15 + AV1D.PrevGmParams + rax*4]
        mov     ecx, r14d
        sar     eax, cl
        sub     eax, r9d                        ; r
        ; decode_signed_subexp_with_ref(-mx, mx + 1, r) 5.9.26
        lea     edi, [rbx*2 + 1]                ; high - low
        lea     esi, [rax + rbx]                ; r - low
        call    fh_decode_unsigned_subexp_with_ref
        sub     eax, ebx                        ; + low
        mov     ecx, r14d
        shl     eax, cl
        add     eax, ebp
        imul    ecx, r12d, 6
        add     ecx, r13d
        mov     [r15 + AV1D.gm_params + rcx*4], eax
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; Default parameters of one model: edi = byte offset of a [6] dword array.
gm_default:
        xor     eax, eax
        mov     [r15 + rdi], eax
        mov     [r15 + rdi + 4], eax
        mov     dword [r15 + rdi + 8], 1 shl WARPEDMODEL_PREC_BITS
        mov     [r15 + rdi + 12], eax
        mov     [r15 + rdi + 16], eax
        mov     dword [r15 + rdi + 20], 1 shl WARPEDMODEL_PREC_BITS
        ret

; global_motion_params() 5.9.24
fh_global_motion_params:
        push    rbx
        push    r12
        push    r13
        mov     ebx, LAST_FRAME
.reset:
        mov     dword [r15 + AV1D.GmType + rbx*4], IDENTITY
        imul    edi, ebx, 24
        add     edi, AV1D.gm_params
        call    gm_default
        inc     ebx
        cmp     ebx, ALTREF_FRAME
        jbe     .reset
        cmp     dword [r15 + AV1D.FrameIsIntra], 0
        jne     .ret
        mov     ebx, LAST_FRAME
.ref:
        xor     r12d, r12d                      ; type = IDENTITY
        RD      1                               ; is_global
        test    eax, eax
        jz      .type
        mov     r12d, ROTZOOM
        RD      1                               ; is_rot_zoom
        test    eax, eax
        jnz     .type
        RD      1                               ; is_translation
        mov     r12d, AFFINE
        test    eax, eax
        jz      .type
        mov     r12d, TRANSLATION
.type:
        mov     [r15 + AV1D.GmType + rbx*4], r12d
        imul    r13d, ebx, 24                   ; byte offset of gm_params[ref]
        cmp     r12d, ROTZOOM
        jb      .translation
        mov     edi, r12d
        mov     esi, ebx
        mov     edx, 2
        call    fh_read_global_param
        mov     edi, r12d
        mov     esi, ebx
        mov     edx, 3
        call    fh_read_global_param
        cmp     r12d, AFFINE
        jne     .rotzoom
        mov     edi, r12d
        mov     esi, ebx
        mov     edx, 4
        call    fh_read_global_param
        mov     edi, r12d
        mov     esi, ebx
        mov     edx, 5
        call    fh_read_global_param
        jmp     .translation
.rotzoom:
        mov     eax, [r15 + AV1D.gm_params + r13 + 12]
        neg     eax
        mov     [r15 + AV1D.gm_params + r13 + 16], eax
        mov     eax, [r15 + AV1D.gm_params + r13 + 8]
        mov     [r15 + AV1D.gm_params + r13 + 20], eax
.translation:
        cmp     r12d, TRANSLATION
        jb      .next
        mov     edi, r12d
        mov     esi, ebx
        xor     edx, edx
        call    fh_read_global_param
        mov     edi, r12d
        mov     esi, ebx
        mov     edx, 1
        call    fh_read_global_param
.next:
        inc     ebx
        cmp     ebx, ALTREF_FRAME
        jbe     .ref
.ret:
        pop     r13
        pop     r12
        pop     rbx
        ret

; ------------------------------------------ film grain params (5.9.30)
; fg_points: ebx = count, r12 = FGP offset of the values, r13 = FGP offset of
; the scalings.  Values must increase (6.8.20) -> eax.
fg_points:
        push    rbp
        push    r14
        xor     ebp, ebp
        mov     r14d, -1
.loop:
        cmp     ebp, ebx
        jae     .ok
        RD      8
        cmp     eax, r14d
        jle     .eformat
        mov     r14d, eax
        lea     rcx, [r15 + AV1D.grain + rbp]
        mov     [rcx + r12], al
        RD      8
        lea     rcx, [r15 + AV1D.grain + rbp]
        mov     [rcx + r13], al
        inc     ebp
        jmp     .loop
.ok:
        xor     eax, eax
        jmp     .ret
.eformat:
        mov     eax, AV1_EFORMAT
.ret:
        pop     r14
        pop     rbp
        ret

; fg_coeffs: ebx = count, r12 = FGP offset of the coefficient array.
fg_coeffs:
        push    rbp
        xor     ebp, ebp
.loop:
        cmp     ebp, ebx
        jae     .ret
        RD      8
        lea     rcx, [r15 + AV1D.grain + rbp]
        mov     [rcx + r12], al
        inc     ebp
        jmp     .loop
.ret:
        pop     rbp
        ret

fh_film_grain_params:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        cmp     dword [r15 + AV1D.film_grain_params_present], 0
        je      .reset
        mov     eax, [r15 + AV1D.show_frame]
        or      eax, [r15 + AV1D.showable_frame]
        jz      .reset
        RD      1                               ; apply_grain
        test    eax, eax
        jz      .reset
        RD      16
        mov     ebp, eax                        ; grain_seed
        mov     r14d, 1                         ; update_grain
        cmp     dword [r15 + AV1D.frame_type], INTER_FRAME
        jne     .update
        RD      1
        mov     r14d, eax
.update:
        test    r14d, r14d
        jnz     .new
        RD      3                               ; film_grain_params_ref_idx
        mov     ebx, eax
        xor     ecx, ecx                        ; 6.8.20: one of ref_frame_idx
.find:
        cmp     [r15 + AV1D.ref_frame_idx + rcx*4], ebx
        je      .found
        inc     ecx
        cmp     ecx, REFS_PER_FRAME
        jb      .find
        jmp     .eformat
.found:
        mov     edi, ebx
        call    fh_load_grain
        test    eax, eax
        jnz     .fail
        mov     word [r15 + AV1D.grain + FGP.grain_seed], bp
        jmp     .ok
.new:
        call    fh_reset_grain
        mov     byte [r15 + AV1D.grain + FGP.apply_grain], 1
        mov     word [r15 + AV1D.grain + FGP.grain_seed], bp
        mov     byte [r15 + AV1D.grain + FGP.update_grain], 1
        RD      4
        cmp     eax, 14
        ja      .eformat
        mov     byte [r15 + AV1D.grain + FGP.num_y_points], al
        mov     ebx, eax
        mov     r12d, FGP.point_y_value
        mov     r13d, FGP.point_y_scaling
        call    fg_points
        test    eax, eax
        jnz     .fail
        xor     eax, eax
        cmp     dword [r15 + AV1D.mono_chrome], 0
        jne     .csfl
        RD      1
.csfl:
        mov     byte [r15 + AV1D.grain + FGP.chroma_scaling_from_luma], al
        test    eax, eax
        jnz     .no_chroma
        cmp     dword [r15 + AV1D.mono_chrome], 0
        jne     .no_chroma
        cmp     byte [r15 + AV1D.grain + FGP.num_y_points], 0
        jne     .chroma
        cmp     dword [r15 + AV1D.subsampling_x], 1
        jne     .chroma
        cmp     dword [r15 + AV1D.subsampling_y], 1
        je      .no_chroma
.chroma:
        RD      4
        cmp     eax, 10
        ja      .eformat
        mov     byte [r15 + AV1D.grain + FGP.num_cb_points], al
        mov     ebx, eax
        mov     r12d, FGP.point_cb_value
        mov     r13d, FGP.point_cb_scaling
        call    fg_points
        test    eax, eax
        jnz     .fail
        RD      4
        cmp     eax, 10
        ja      .eformat
        mov     byte [r15 + AV1D.grain + FGP.num_cr_points], al
        mov     ebx, eax
        mov     r12d, FGP.point_cr_value
        mov     r13d, FGP.point_cr_scaling
        call    fg_points
        test    eax, eax
        jnz     .fail
        ; 6.8.20: for 4:2:0, cb and cr points are both present or both absent
        cmp     dword [r15 + AV1D.subsampling_x], 1
        jne     .no_chroma
        cmp     dword [r15 + AV1D.subsampling_y], 1
        jne     .no_chroma
        xor     eax, eax
        cmp     byte [r15 + AV1D.grain + FGP.num_cb_points], 0
        sete    al
        xor     ecx, ecx
        cmp     byte [r15 + AV1D.grain + FGP.num_cr_points], 0
        sete    cl
        cmp     eax, ecx
        jne     .eformat
.no_chroma:
        RD      2
        mov     byte [r15 + AV1D.grain + FGP.grain_scaling_minus_8], al
        RD      2
        mov     byte [r15 + AV1D.grain + FGP.ar_coeff_lag], al
        lea     ebx, [rax + 1]
        imul    ebx, eax
        add     ebx, ebx                        ; numPosLuma
        mov     ebp, ebx                        ; numPosChroma
        cmp     byte [r15 + AV1D.grain + FGP.num_y_points], 0
        je      .cb
        inc     ebp
        mov     r12d, FGP.ar_coeffs_y_plus_128
        call    fg_coeffs
.cb:
        mov     ebx, ebp
        mov     al, [r15 + AV1D.grain + FGP.chroma_scaling_from_luma]
        or      al, byte [r15 + AV1D.grain + FGP.num_cb_points]
        jz      .cr
        mov     r12d, FGP.ar_coeffs_cb_plus_128
        call    fg_coeffs
.cr:
        mov     al, [r15 + AV1D.grain + FGP.chroma_scaling_from_luma]
        or      al, byte [r15 + AV1D.grain + FGP.num_cr_points]
        jz      .shift
        mov     r12d, FGP.ar_coeffs_cr_plus_128
        call    fg_coeffs
.shift:
        RD      2
        mov     byte [r15 + AV1D.grain + FGP.ar_coeff_shift_minus_6], al
        RD      2
        mov     byte [r15 + AV1D.grain + FGP.grain_scale_shift], al
        cmp     byte [r15 + AV1D.grain + FGP.num_cb_points], 0
        je      .crm
        RD      8
        mov     byte [r15 + AV1D.grain + FGP.cb_mult], al
        RD      8
        mov     byte [r15 + AV1D.grain + FGP.cb_luma_mult], al
        RD      9
        mov     word [r15 + AV1D.grain + FGP.cb_offset], ax
.crm:
        cmp     byte [r15 + AV1D.grain + FGP.num_cr_points], 0
        je      .flags
        RD      8
        mov     byte [r15 + AV1D.grain + FGP.cr_mult], al
        RD      8
        mov     byte [r15 + AV1D.grain + FGP.cr_luma_mult], al
        RD      9
        mov     word [r15 + AV1D.grain + FGP.cr_offset], ax
.flags:
        RD      1
        mov     byte [r15 + AV1D.grain + FGP.overlap_flag], al
        RD      1
        mov     byte [r15 + AV1D.grain + FGP.clip_to_restricted_range], al
        jmp     .ok
.reset:
        call    fh_reset_grain
.ok:
        xor     eax, eax
        jmp     .fail
.eformat:
        mov     eax, AV1_EFORMAT
.fail:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ------------------------------------- past independence / load previous
; setup_past_independence() (6.8.2)
fh_setup_past_independence:
        push    rbx
        xor     eax, eax
        xor     ecx, ecx
.seg:
        mov     [r15 + AV1D.FeatureEnabled + rcx], al
        mov     [r15 + AV1D.FeatureData + rcx*2], ax
        inc     ecx
        cmp     ecx, MAX_SEGMENTS * SEG_LVL_MAX
        jb      .seg
        mov     qword [r15 + AV1D.PrevSegmentIds], 0
        mov     ebx, LAST_FRAME
.gm:
        imul    edi, ebx, 24
        add     edi, AV1D.PrevGmParams
        call    gm_default
        inc     ebx
        cmp     ebx, ALTREF_FRAME
        jbe     .gm
        mov     dword [r15 + AV1D.loop_filter_delta_enabled], 1
        call    fh_lf_default_deltas
        pop     rbx
        ret

; load_previous() (6.8.2): PrevGmParams, load_loop_filter_params and
; load_segmentation_params of ref_frame_idx[primary_ref_frame] (7.21).
fh_load_previous:
        mov     eax, [r15 + AV1D.primary_ref_frame]
        mov     eax, [r15 + AV1D.ref_frame_idx + rax*4]
        mov     rdx, [r15 + AV1D.slot + rax*8]
        lea     rsi, [rdx + FR.gm_params]
        lea     rdi, [r15 + AV1D.PrevGmParams]
        mov     ecx, NUM_REF_FRAMES * 6 * 4
        rep     movsb
        mov     rax, qword [rdx + FR.lf_ref_deltas]
        mov     qword [r15 + AV1D.loop_filter_ref_deltas], rax
        mov     ax, word [rdx + FR.lf_mode_deltas]
        mov     word [r15 + AV1D.loop_filter_mode_deltas], ax
        lea     rsi, [rdx + FR.feature_enabled]
        lea     rdi, [r15 + AV1D.FeatureEnabled]
        mov     ecx, MAX_SEGMENTS * SEG_LVL_MAX
        rep     movsb
        lea     rsi, [rdx + FR.feature_data]
        lea     rdi, [r15 + AV1D.FeatureData]
        mov     ecx, MAX_SEGMENTS * SEG_LVL_MAX * 2
        rep     movsb
        ret

; load_previous_segment_ids() (6.8.2) as a pointer: PrevSegmentIds = the
; saved map of the primary reference, or 0 (all zero) when segmentation is
; off or the reference has other MI dimensions.
fh_load_previous_segment_ids:
        mov     qword [r15 + AV1D.PrevSegmentIds], 0
        cmp     dword [r15 + AV1D.segmentation_enabled], 0
        je      .ret
        mov     eax, [r15 + AV1D.primary_ref_frame]
        mov     eax, [r15 + AV1D.ref_frame_idx + rax*4]
        mov     rdx, [r15 + AV1D.slot + rax*8]
        mov     eax, [rdx + FR.mi_cols]
        cmp     eax, [r15 + AV1D.MiCols]
        jne     .ret
        mov     eax, [rdx + FR.mi_rows]
        cmp     eax, [r15 + AV1D.MiRows]
        jne     .ret
        mov     rax, [rdx + FR.segment_ids]
        mov     [r15 + AV1D.PrevSegmentIds], rax
.ret:
        ret

; ================================================ uncompressed_header (5.9.2)
; Bit reader at the first header bit; sequence header valid.  -> eax.  Calls
; no other decoder module: the CDF, motion field and segment-map processes
; that the syntax table names are run by the TU driver after the header
; (none of them is read by the remaining header syntax).
uncompressed_header:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        mov     eax, [r15 + AV1D.additional_frame_id_length_minus_1]
        add     eax, [r15 + AV1D.delta_frame_id_length_minus_2]
        add     eax, 3
        mov     dword [r15 + AV1D.priv_hdr + HP.idLen], eax
        cmp     dword [r15 + AV1D.reduced_still_picture_header], 0
        je      .full
        xor     eax, eax
        mov     [r15 + AV1D.show_existing_frame], eax
        mov     dword [r15 + AV1D.frame_type], KEY_FRAME
        mov     dword [r15 + AV1D.FrameIsIntra], 1
        mov     dword [r15 + AV1D.show_frame], 1
        mov     [r15 + AV1D.showable_frame], eax
        ; error_resilient_mode is not assigned by the reduced header; every
        ; use is gated by FrameIsIntra or the shown key frame's refresh of all
        ; slots, so the value of a shown key frame is used.
        mov     dword [r15 + AV1D.error_resilient_mode], 1
        jmp     .common
.full:
        RDF     AV1D.show_existing_frame, 1
        test    eax, eax
        jz      .new_frame
        RDF     AV1D.frame_to_show_map_idx, 3
        call    fh_temporal_point_info
        mov     dword [r15 + AV1D.refresh_frame_flags], 0
        mov     ebx, [r15 + AV1D.frame_to_show_map_idx]
        mov     r12, [r15 + AV1D.slot + rbx*8]
        test    r12, r12
        jz      .estate
        cmp     dword [r15 + AV1D.frame_id_numbers_present_flag], 0
        je      .show_type
        RD      dword [r15 + AV1D.priv_hdr + HP.idLen]   ; display_frame_id
        cmp     eax, [r12 + FR.frame_id]
        jne     .eformat                        ; 6.8.2
        cmp     byte [r15 + AV1D.RefValid + rbx], 0
        je      .eformat
.show_type:
        mov     eax, [r12 + FR.frame_type]
        mov     [r15 + AV1D.frame_type], eax
        cmp     eax, KEY_FRAME
        jne     .show_grain
        mov     dword [r15 + AV1D.refresh_frame_flags], ALL_FRAMES
.show_grain:
        cmp     dword [r15 + AV1D.film_grain_params_present], 0
        je      .done
        mov     edi, ebx
        call    fh_load_grain
        test    eax, eax
        jnz     .fail
        jmp     .done
.new_frame:
        RDF     AV1D.frame_type, 2
        xor     ecx, ecx
        cmp     eax, INTRA_ONLY_FRAME
        sete    cl
        cmp     eax, KEY_FRAME
        sete    al
        or      cl, al
        mov     [r15 + AV1D.FrameIsIntra], ecx
        RDF     AV1D.show_frame, 1
        test    eax, eax
        jz      .showable
        call    fh_temporal_point_info
        xor     eax, eax
        cmp     dword [r15 + AV1D.frame_type], KEY_FRAME
        setne   al
        mov     [r15 + AV1D.showable_frame], eax
        jmp     .erm
.showable:
        RDF     AV1D.showable_frame, 1
.erm:
        mov     dword [r15 + AV1D.error_resilient_mode], 1
        cmp     dword [r15 + AV1D.frame_type], SWITCH_FRAME
        je      .common
        cmp     dword [r15 + AV1D.frame_type], KEY_FRAME
        jne     .erm_read
        cmp     dword [r15 + AV1D.show_frame], 0
        jne     .common
.erm_read:
        RDF     AV1D.error_resilient_mode, 1
.common:
        ; shown key frame: RefValid[i] = 0, OrderHints[LAST..ALTREF] = 0.
        ; RefOrderHint[i] = 0 is not stored: a shown key frame refreshes
        ; every slot (refresh_frame_flags = allFrames) and no syntax of this
        ; frame reads RefOrderHint.
        cmp     dword [r15 + AV1D.frame_type], KEY_FRAME
        jne     .cdf_update
        cmp     dword [r15 + AV1D.show_frame], 0
        je      .cdf_update
        mov     qword [r15 + AV1D.RefValid], 0
        xor     eax, eax
        mov     ecx, LAST_FRAME
.oh_reset:
        mov     [r15 + AV1D.OrderHints + rcx*4], eax
        inc     ecx
        cmp     ecx, ALTREF_FRAME
        jbe     .oh_reset
.cdf_update:
        RDF     AV1D.disable_cdf_update, 1
        mov     eax, [r15 + AV1D.seq_force_screen_content_tools]
        mov     [r15 + AV1D.allow_screen_content_tools], eax
        cmp     eax, SELECT_SCREEN_CONTENT_TOOLS
        jne     .imv
        RDF     AV1D.allow_screen_content_tools, 1
.imv:
        mov     dword [r15 + AV1D.force_integer_mv], 0
        cmp     dword [r15 + AV1D.allow_screen_content_tools], 0
        je      .imv_intra
        mov     eax, [r15 + AV1D.seq_force_integer_mv]
        mov     [r15 + AV1D.force_integer_mv], eax
        cmp     eax, SELECT_INTEGER_MV
        jne     .imv_intra
        RDF     AV1D.force_integer_mv, 1
.imv_intra:
        cmp     dword [r15 + AV1D.FrameIsIntra], 0
        je      .frame_id
        mov     dword [r15 + AV1D.force_integer_mv], 1
.frame_id:
        cmp     dword [r15 + AV1D.frame_id_numbers_present_flag], 0
        jne     .frame_id_read
        mov     dword [r15 + AV1D.current_frame_id], 0
        jmp     .override
.frame_id_read:
        mov     eax, [r15 + AV1D.current_frame_id]
        mov     [r15 + AV1D.PrevFrameID], eax
        RDF     AV1D.current_frame_id, dword [r15 + AV1D.priv_hdr + HP.idLen]
        ; 6.8.2: frames other than shown key frames differ from PrevFrameID
        ; by less than 1 << (idLen - 1); not checked for the first frame
        ; header seen by this decoder (7.6.5).
        cmp     dword [r15 + AV1D.frame_type], KEY_FRAME
        jne     .id_check
        cmp     dword [r15 + AV1D.show_frame], 0
        jne     .id_valid
.id_check:
        cmp     dword [r15 + AV1D.priv_hdr + HP.prev_id_valid], 0
        je      .id_valid
        mov     eax, [r15 + AV1D.current_frame_id]
        mov     edx, [r15 + AV1D.PrevFrameID]
        cmp     eax, edx
        je      .eformat
        mov     ecx, dword [r15 + AV1D.priv_hdr + HP.idLen]
        mov     r8d, 1
        shl     r8d, cl
        sub     eax, edx                        ; DiffFrameID
        ja      .id_diff
        add     eax, r8d
.id_diff:
        shr     r8d, 1
        cmp     eax, r8d
        jae     .eformat
.id_valid:
        mov     dword [r15 + AV1D.priv_hdr + HP.prev_id_valid], 1
        call    fh_mark_ref_frames
.override:
        mov     dword [r15 + AV1D.frame_size_override_flag], 1
        cmp     dword [r15 + AV1D.frame_type], SWITCH_FRAME
        je      .order_hint
        mov     dword [r15 + AV1D.frame_size_override_flag], 0
        cmp     dword [r15 + AV1D.reduced_still_picture_header], 0
        jne     .order_hint
        RDF     AV1D.frame_size_override_flag, 1
.order_hint:
        RDF     AV1D.OrderHint, dword [r15 + AV1D.OrderHintBits]
        mov     dword [r15 + AV1D.primary_ref_frame], PRIMARY_REF_NONE
        mov     eax, [r15 + AV1D.FrameIsIntra]
        or      eax, [r15 + AV1D.error_resilient_mode]
        jnz     .decoder_model
        RDF     AV1D.primary_ref_frame, 3
.decoder_model:
        cmp     dword [r15 + AV1D.decoder_model_info_present_flag], 0
        je      .refresh
        RD      1                               ; buffer_removal_time_present_flag
        test    eax, eax
        jz      .refresh
        xor     ebx, ebx                        ; opNum
.brt:
        cmp     byte [r15 + AV1D.decoder_model_present_for_this_op + rbx], 0
        je      .brt_next
        mov     eax, [r15 + AV1D.operating_point_idc + rbx*4]
        test    eax, eax
        jz      .brt_read
        mov     ecx, [r15 + AV1D.temporal_id]
        mov     edx, eax
        shr     edx, cl
        test    edx, 1
        jz      .brt_next
        mov     ecx, [r15 + AV1D.spatial_id]
        add     ecx, 8
        shr     eax, cl
        test    eax, 1
        jz      .brt_next
.brt_read:
        mov     eax, [r15 + AV1D.buffer_removal_time_length_minus_1]
        inc     eax
        RD      eax                             ; buffer_removal_time[opNum]
.brt_next:
        inc     ebx
        cmp     ebx, [r15 + AV1D.operating_points_cnt_minus_1]
        jbe     .brt
.refresh:
        xor     eax, eax
        mov     [r15 + AV1D.allow_high_precision_mv], eax
        mov     [r15 + AV1D.use_ref_frame_mvs], eax
        mov     [r15 + AV1D.allow_intrabc], eax
        mov     dword [r15 + AV1D.refresh_frame_flags], ALL_FRAMES
        cmp     dword [r15 + AV1D.frame_type], SWITCH_FRAME
        je      .ref_order
        cmp     dword [r15 + AV1D.frame_type], KEY_FRAME
        jne     .refresh_read
        cmp     dword [r15 + AV1D.show_frame], 0
        jne     .ref_order
.refresh_read:
        RDF     AV1D.refresh_frame_flags, 8
        cmp     dword [r15 + AV1D.frame_type], INTRA_ONLY_FRAME
        jne     .ref_order
        cmp     eax, ALL_FRAMES
        je      .eformat                        ; 6.8.2
.ref_order:
        cmp     dword [r15 + AV1D.FrameIsIntra], 0
        je      .ref_order_check
        cmp     dword [r15 + AV1D.refresh_frame_flags], ALL_FRAMES
        je      .size
.ref_order_check:
        cmp     dword [r15 + AV1D.error_resilient_mode], 0
        je      .size
        cmp     dword [r15 + AV1D.enable_order_hint], 0
        je      .size
        xor     ebx, ebx
.ref_order_loop:
        RD      dword [r15 + AV1D.OrderHintBits]        ; ref_order_hint[i]
        mov     ebp, eax
        mov     edi, ebx
        call    ref_hint
        cmp     eax, ebp
        je      .ref_order_next
        mov     byte [r15 + AV1D.RefValid + rbx], 0
.ref_order_next:
        inc     ebx
        cmp     ebx, NUM_REF_FRAMES
        jb      .ref_order_loop
.size:
        cmp     dword [r15 + AV1D.FrameIsIntra], 0
        je      .inter
        call    fh_frame_size
        test    eax, eax
        jnz     .fail
        call    fh_render_size
        cmp     dword [r15 + AV1D.allow_screen_content_tools], 0
        je      .cdf_end
        mov     eax, [r15 + AV1D.UpscaledWidth]
        cmp     eax, [r15 + AV1D.FrameWidth]
        jne     .cdf_end
        RDF     AV1D.allow_intrabc, 1
        jmp     .cdf_end
.inter:
        mov     dword [r15 + AV1D.frame_refs_short_signaling], 0
        cmp     dword [r15 + AV1D.enable_order_hint], 0
        je      .ref_idx
        RDF     AV1D.frame_refs_short_signaling, 1
        test    eax, eax
        jz      .ref_idx
        RD      3
        mov     r12d, eax                       ; last_frame_idx
        RD      3
        mov     r13d, eax                       ; gold_frame_idx
        call    fh_set_frame_refs
        test    eax, eax
        jnz     .fail
.ref_idx:
        xor     ebx, ebx
.ref_idx_loop:
        cmp     dword [r15 + AV1D.frame_refs_short_signaling], 0
        jne     .ref_idx_check
        RDF     AV1D.ref_frame_idx + rbx*4, 3
.ref_idx_check:
        mov     edi, ebx
        call    fh_check_ref
        test    eax, eax
        jnz     .fail
        cmp     dword [r15 + AV1D.frame_id_numbers_present_flag], 0
        je      .ref_idx_next
        mov     eax, [r15 + AV1D.delta_frame_id_length_minus_2]
        add     eax, 2
        RD      eax                             ; delta_frame_id_minus_1
        inc     eax                             ; DeltaFrameId
        mov     ecx, dword [r15 + AV1D.priv_hdr + HP.idLen]
        mov     edx, 1
        shl     edx, cl
        mov     ecx, [r15 + AV1D.current_frame_id]
        add     ecx, edx
        sub     ecx, eax
        dec     edx
        and     ecx, edx                        ; expectedFrameId[i]
        mov     eax, [r15 + AV1D.ref_frame_idx + rbx*4]
        mov     rdx, [r15 + AV1D.slot + rax*8]
        cmp     ecx, [rdx + FR.frame_id]
        jne     .eformat                        ; 6.8.2
.ref_idx_next:
        inc     ebx
        cmp     ebx, REFS_PER_FRAME
        jb      .ref_idx_loop
        cmp     dword [r15 + AV1D.frame_size_override_flag], 0
        je      .inter_size
        cmp     dword [r15 + AV1D.error_resilient_mode], 0
        jne     .inter_size
        call    fh_frame_size_with_refs
        test    eax, eax
        jnz     .fail
        jmp     .inter_scale
.inter_size:
        call    fh_frame_size
        test    eax, eax
        jnz     .fail
        call    fh_render_size
.inter_scale:
        call    fh_check_ref_scaling
        test    eax, eax
        jnz     .fail
        cmp     dword [r15 + AV1D.force_integer_mv], 0
        jne     .interp
        RDF     AV1D.allow_high_precision_mv, 1
.interp:
        ; read_interpolation_filter() 5.9.10
        RDF     AV1D.is_filter_switchable, 1
        mov     dword [r15 + AV1D.interpolation_filter], SWITCHABLE
        test    eax, eax
        jnz     .mms
        RDF     AV1D.interpolation_filter, 2
.mms:
        RDF     AV1D.is_motion_mode_switchable, 1
        cmp     dword [r15 + AV1D.error_resilient_mode], 0
        jne     .hints
        cmp     dword [r15 + AV1D.enable_ref_frame_mvs], 0
        je      .hints
        RDF     AV1D.use_ref_frame_mvs, 1
.hints:
        xor     ebx, ebx
.hint_loop:
        mov     edi, [r15 + AV1D.ref_frame_idx + rbx*4]
        call    ref_hint
        mov     [r15 + AV1D.OrderHints + LAST_FRAME*4 + rbx*4], eax
        xor     ecx, ecx
        cmp     dword [r15 + AV1D.enable_order_hint], 0
        je      .sign
        mov     edi, eax
        mov     esi, [r15 + AV1D.OrderHint]
        call    av1_get_relative_dist
        xor     ecx, ecx
        test    eax, eax
        setg    cl
.sign:
        mov     [r15 + AV1D.RefFrameSignBias + LAST_FRAME*4 + rbx*4], ecx
        inc     ebx
        cmp     ebx, REFS_PER_FRAME
        jb      .hint_loop
.cdf_end:
        mov     dword [r15 + AV1D.disable_frame_end_update_cdf], 1
        mov     eax, [r15 + AV1D.reduced_still_picture_header]
        or      eax, [r15 + AV1D.disable_cdf_update]
        jnz     .past
        RDF     AV1D.disable_frame_end_update_cdf, 1
.past:
        cmp     dword [r15 + AV1D.primary_ref_frame], PRIMARY_REF_NONE
        jne     .load_previous
        call    fh_setup_past_independence
        jmp     .tile_info
.load_previous:
        call    fh_load_previous
.tile_info:
        call    fh_tile_info
        test    eax, eax
        jnz     .fail
        call    fh_quantization_params
        call    fh_segmentation_params
        call    fh_delta_params
        cmp     dword [r15 + AV1D.primary_ref_frame], PRIMARY_REF_NONE
        je      .lossless
        call    fh_load_previous_segment_ids
.lossless:
        call    fh_lossless
        test    eax, eax
        jnz     .fail
        call    fh_loop_filter_params
        call    fh_cdef_params
        call    fh_lr_params
        ; read_tx_mode() 5.9.21
        mov     dword [r15 + AV1D.TxMode], ONLY_4X4
        cmp     dword [r15 + AV1D.CodedLossless], 0
        jne     .ref_mode
        RD      1                               ; tx_mode_select
        add     eax, TX_MODE_LARGEST
        mov     [r15 + AV1D.TxMode], eax
.ref_mode:
        ; frame_reference_mode() 5.9.23
        mov     dword [r15 + AV1D.reference_select], 0
        cmp     dword [r15 + AV1D.FrameIsIntra], 0
        jne     .skip_mode
        RDF     AV1D.reference_select, 1
.skip_mode:
        call    fh_skip_mode_params
        mov     dword [r15 + AV1D.allow_warped_motion], 0
        mov     eax, [r15 + AV1D.FrameIsIntra]
        or      eax, [r15 + AV1D.error_resilient_mode]
        jnz     .tx_set
        cmp     dword [r15 + AV1D.enable_warped_motion], 0
        je      .tx_set
        RDF     AV1D.allow_warped_motion, 1
.tx_set:
        RDF     AV1D.reduced_tx_set, 1
        call    fh_global_motion_params
        call    fh_film_grain_params
        test    eax, eax
        jnz     .fail
.done:
        mov     eax, [r15 + AV1D.br_err]
        jmp     .fail
.estate:
        mov     eax, AV1_ESTATE
        jmp     .fail
.eformat:
        mov     eax, AV1_EFORMAT
.fail:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ============================================ frame frame header copy (6.8.1)
; frame_header_copy(): the bits of this OBU must repeat the frame header of
; the current frame bit for bit; the bit reader then continues after them.
; -> eax.
frame_header_copy:
        mov     rcx, qword [r15 + AV1D.priv_hdr + HP.fh_bits]
        mov     rax, [r15 + AV1D.br_end]
        sub     rax, [r15 + AV1D.br_pos]
        cmp     rax, rcx
        jb      .ebounds
        mov     rsi, qword [r15 + AV1D.priv_hdr + HP.fh_ptr]
        mov     rdi, [r15 + AV1D.br_pos]
        shr     rdi, 3
        add     rdi, [r15 + AV1D.br_data]
        mov     rdx, rcx
        shr     rdx, 3
        xor     r8d, r8d
.bytes:
        cmp     r8, rdx
        jae     .tail
        mov     al, [rsi + r8]
        cmp     al, [rdi + r8]
        jne     .eformat
        inc     r8
        jmp     .bytes
.tail:
        and     ecx, 7
        jz      .ok
        movzx   eax, byte [rsi + r8]
        movzx   r9d, byte [rdi + r8]
        xor     eax, r9d
        mov     r9d, 0xFF00
        shr     r9d, cl
        and     eax, r9d
        test    al, al
        jnz     .eformat
.ok:
        mov     rax, qword [r15 + AV1D.priv_hdr + HP.fh_bits]
        add     [r15 + AV1D.br_pos], rax
        xor     eax, eax
        ret
.ebounds:
        mov     eax, AV1_EBOUNDS
        ret
.eformat:
        mov     eax, AV1_EFORMAT
        ret

; ================================================ frame pool and references
; acquire_cur: AV1D.cur = a free frame record with refcnt 1 -> eax.
acquire_cur:
        mov     rax, [r15 + AV1D.pool]
        xor     ecx, ecx
.loop:
        cmp     dword [rax + FR.refcnt], 0
        je      .found
        add     rax, FR_SIZE
        inc     ecx
        cmp     ecx, [r15 + AV1D.pool_count]
        jb      .loop
        mov     eax, AV1_ESTATE
        ret
.found:
        mov     dword [rax + FR.refcnt], 1
        mov     dword [rax + FR.fc], -1
        xor     ecx, ecx
        mov     [rax + FR.done], ecx
        mov     [rax + FR.status], ecx
        mov     [rax + FR.saved], ecx
        mov     [rax + FR.progress], ecx
        mov     [r15 + AV1D.cur], rax
        xor     eax, eax
        ret

; frame_room -> eax 1 when a new frame can start: a free frame record, a
; free frame context (free_fc) and a free output ring entry; else 0.
frame_room:
        xor     eax, eax
        cmp     dword [r15 + AV1D.out_count], AV1_OUT_RING
        jae     .ret
        call    free_fc
        xor     eax, eax
        test    ecx, ecx
        js      .ret
        mov     rdx, [r15 + AV1D.pool]
        xor     ecx, ecx
.rec:
        cmp     dword [rdx + FR.refcnt], 0
        je      .room
        add     rdx, FR_SIZE
        inc     ecx
        cmp     ecx, [r15 + AV1D.pool_count]
        jb      .rec
.ret:
        ret
.room:
        inc     eax
        ret

; free_fc -> ecx: the lowest frame context neither decoding a frame
; (fc_busy) nor pinned by a frame whose GATE has not registered its row
; dependencies on it (fc_pins), or -1.  Clobbers eax.
free_fc:
        xor     ecx, ecx
.next:
        cmp     ecx, [r15 + AV1D.n_fc]
        jae     .none
        bt      dword [r15 + AV1D.fc_busy], ecx
        jc      .skip
        mov     eax, [r15 + AV1D.fc_pins + rcx*4]
        test    eax, eax
        jz      .ret
.skip:
        inc     ecx
        jmp     .next
.none:
        mov     ecx, -1
.ret:
        ret

; release_cur: drop AV1D.cur's count.
release_cur:
        mov     rax, [r15 + AV1D.cur]
        test    rax, rax
        jz      .ret
        dec     dword [rax + FR.refcnt]
        mov     qword [r15 + AV1D.cur], 0
.ret:
        ret

; ref_update(rdi = frame): reference frame update process 7.20 for the
; slots in refresh_frame_flags.  The saved values live in the frame record
; (frame_save_state), so refreshing slot i makes it point at the record.
ref_update:
        mov     r8d, [r15 + AV1D.refresh_frame_flags]
        xor     ecx, ecx
.loop:
        bt      r8d, ecx
        jnc     .next
        mov     byte [r15 + AV1D.RefValid + rcx], 1
        mov     rax, [r15 + AV1D.slot + rcx*8]
        cmp     rax, rdi
        je      .next
        inc     dword [rdi + FR.refcnt]
        test    rax, rax
        jz      .set
        dec     dword [rax + FR.refcnt]
.set:
        mov     [r15 + AV1D.slot + rcx*8], rdi
.next:
        inc     ecx
        cmp     ecx, NUM_REF_FRAMES
        jb      .loop
        ret

; set_output(rdi = frame, esi = show_existing_frame) -> eax: the output
; process (7.18) hands the frame to the output queue with the unit's tag.
; Mode 0 replaces the earlier frame of this temporal unit (7.18.1 note);
; mode 1 appends, and a shown frame beyond AV1_OUT_QUEUE in one unit is
; AV1_EFORMAT (7.5: at most one shown frame per spatial layer in a
; temporal unit).  A full ring is AV1_ESTATE (frame_room keeps one entry
; free before every frame header of av1_dec_send).
set_output:
        mov     ecx, [r15 + AV1D.out_tu]
        cmp     dword [r15 + AV1D.out_mode], 0
        jne     .append
        test    ecx, ecx
        jz      .append
        ; the unit's earlier entry is the ring's last
        mov     eax, [r15 + AV1D.out_head]
        add     eax, [r15 + AV1D.out_count]
        dec     eax
        and     eax, AV1_OUT_RING - 1
        mov     rdx, [r15 + AV1D.out_q + rax*8]
        dec     dword [rdx + FR.refcnt]
        jmp     .store
.append:
        cmp     ecx, AV1_OUT_QUEUE
        jae     .eformat
        mov     eax, [r15 + AV1D.out_count]
        cmp     eax, AV1_OUT_RING
        jae     .estate
        add     eax, [r15 + AV1D.out_head]
        and     eax, AV1_OUT_RING - 1
        inc     dword [r15 + AV1D.out_count]
        inc     dword [r15 + AV1D.out_tu]
.store:
        inc     dword [rdi + FR.refcnt]
        mov     [r15 + AV1D.out_q + rax*8], rdi
        mov     [r15 + AV1D.out_q_existing + rax*4], esi
        mov     rdx, [r15 + AV1D.tag]
        mov     [r15 + AV1D.out_q_tag + rax*8], rdx
        shl     eax, 4
        mov     edx, [r15 + AV1D.mono_chrome]
        mov     [r15 + AV1D.out_q_seq + rax], edx
        mov     edx, [r15 + AV1D.matrix_coefficients]
        mov     [r15 + AV1D.out_q_seq + rax + 4], edx
        mov     edx, [r15 + AV1D.color_range]
        mov     [r15 + AV1D.out_q_seq + rax + 8], edx
        mov     edx, [r15 + AV1D.film_grain_params_present]
        mov     [r15 + AV1D.out_q_seq + rax + 12], edx
        xor     eax, eax
        ret
.eformat:
        mov     eax, AV1_EFORMAT
        ret
.estate:
        mov     eax, AV1_ESTATE
        ret

; out_reset: drop every output queue entry and the held output (start of a
; temporal unit of av1_dec_parse_headers and av1_frame_begin).
out_reset:
        mov     ecx, [r15 + AV1D.out_head]
.loop:
        cmp     dword [r15 + AV1D.out_count], 0
        je      .held
        mov     rax, [r15 + AV1D.out_q + rcx*8]
        dec     dword [rax + FR.refcnt]
        inc     ecx
        and     ecx, AV1_OUT_RING - 1
        dec     dword [r15 + AV1D.out_count]
        jmp     .loop
.held:
        xor     eax, eax
        mov     [r15 + AV1D.out_head], eax
        mov     [r15 + AV1D.out_tu], eax
        mov     rcx, [r15 + AV1D.out]
        test    rcx, rcx
        jz      .ret
        dec     dword [rcx + FR.refcnt]
        mov     [r15 + AV1D.out], rax
.ret:
        ret

; frame_save_state(rdi = frame): every value 7.20 saves with a reference,
; plus RefShowableFrame and the frame's film grain parameters.
frame_save_state:
        mov     rdx, rdi
        mov     eax, [r15 + AV1D.current_frame_id]
        mov     [rdx + FR.frame_id], eax
        mov     eax, [r15 + AV1D.UpscaledWidth]
        mov     [rdx + FR.upscaled_width], eax
        mov     eax, [r15 + AV1D.FrameWidth]
        mov     [rdx + FR.frame_width], eax
        mov     eax, [r15 + AV1D.FrameHeight]
        mov     [rdx + FR.frame_height], eax
        mov     eax, [r15 + AV1D.RenderWidth]
        mov     [rdx + FR.render_width], eax
        mov     eax, [r15 + AV1D.RenderHeight]
        mov     [rdx + FR.render_height], eax
        mov     eax, [r15 + AV1D.MiCols]
        mov     [rdx + FR.mi_cols], eax
        mov     eax, [r15 + AV1D.MiRows]
        mov     [rdx + FR.mi_rows], eax
        mov     eax, [r15 + AV1D.frame_type]
        mov     [rdx + FR.frame_type], eax
        mov     eax, [r15 + AV1D.subsampling_x]
        mov     [rdx + FR.subsampling_x], eax
        mov     eax, [r15 + AV1D.subsampling_y]
        mov     [rdx + FR.subsampling_y], eax
        mov     eax, [r15 + AV1D.BitDepth]
        mov     [rdx + FR.bit_depth], eax
        mov     eax, [r15 + AV1D.OrderHint]
        mov     [rdx + FR.order_hint], eax
        mov     eax, [r15 + AV1D.showable_frame]
        mov     [rdx + FR.showable_frame], eax
        lea     rsi, [r15 + AV1D.OrderHints]
        lea     rdi, [rdx + FR.saved_order_hints]
        mov     ecx, TOTAL_REFS_PER_FRAME * 4
        rep     movsb
        lea     rsi, [r15 + AV1D.gm_params]
        lea     rdi, [rdx + FR.gm_params]
        mov     ecx, NUM_REF_FRAMES * 6 * 4
        rep     movsb
        mov     rax, qword [r15 + AV1D.loop_filter_ref_deltas]
        mov     qword [rdx + FR.lf_ref_deltas], rax
        mov     ax, word [r15 + AV1D.loop_filter_mode_deltas]
        mov     word [rdx + FR.lf_mode_deltas], ax
        lea     rsi, [r15 + AV1D.FeatureEnabled]
        lea     rdi, [rdx + FR.feature_enabled]
        mov     ecx, MAX_SEGMENTS * SEG_LVL_MAX
        rep     movsb
        lea     rsi, [r15 + AV1D.FeatureData]
        lea     rdi, [rdx + FR.feature_data]
        mov     ecx, MAX_SEGMENTS * SEG_LVL_MAX * 2
        rep     movsb
        lea     rsi, [r15 + AV1D.grain]
        lea     rdi, [rdx + FR.grain]
        mov     ecx, FGP_SIZE
        rep     movsb
        ret

; frame_load_state(rdx = frame): reference frame loading process 7.21 (the
; samples, motion field, segment ids and CDFs stay in the record; the film
; grain parameters were loaded by the frame header).
frame_load_state:
        mov     eax, [rdx + FR.frame_id]
        mov     [r15 + AV1D.current_frame_id], eax
        mov     eax, [rdx + FR.upscaled_width]
        mov     [r15 + AV1D.UpscaledWidth], eax
        mov     eax, [rdx + FR.frame_width]
        mov     [r15 + AV1D.FrameWidth], eax
        mov     eax, [rdx + FR.frame_height]
        mov     [r15 + AV1D.FrameHeight], eax
        mov     eax, [rdx + FR.render_width]
        mov     [r15 + AV1D.RenderWidth], eax
        mov     eax, [rdx + FR.render_height]
        mov     [r15 + AV1D.RenderHeight], eax
        mov     eax, [rdx + FR.mi_cols]
        mov     [r15 + AV1D.MiCols], eax
        mov     eax, [rdx + FR.mi_rows]
        mov     [r15 + AV1D.MiRows], eax
        mov     eax, [rdx + FR.subsampling_x]
        mov     [r15 + AV1D.subsampling_x], eax
        mov     eax, [rdx + FR.subsampling_y]
        mov     [r15 + AV1D.subsampling_y], eax
        mov     eax, [rdx + FR.bit_depth]
        mov     [r15 + AV1D.BitDepth], eax
        mov     eax, [rdx + FR.order_hint]
        mov     [r15 + AV1D.OrderHint], eax
        lea     rsi, [rdx + FR.saved_order_hints]
        lea     rdi, [r15 + AV1D.OrderHints]
        mov     ecx, TOTAL_REFS_PER_FRAME * 4
        rep     movsb
        lea     rsi, [rdx + FR.gm_params]
        lea     rdi, [r15 + AV1D.gm_params]
        mov     ecx, NUM_REF_FRAMES * 6 * 4
        rep     movsb
        mov     rax, qword [rdx + FR.lf_ref_deltas]
        mov     qword [r15 + AV1D.loop_filter_ref_deltas], rax
        mov     ax, word [rdx + FR.lf_mode_deltas]
        mov     word [r15 + AV1D.loop_filter_mode_deltas], ax
        lea     rsi, [rdx + FR.feature_enabled]
        lea     rdi, [r15 + AV1D.FeatureEnabled]
        mov     ecx, MAX_SEGMENTS * SEG_LVL_MAX
        rep     movsb
        lea     rsi, [rdx + FR.feature_data]
        lea     rdi, [r15 + AV1D.FeatureData]
        mov     ecx, MAX_SEGMENTS * SEG_LVL_MAX * 2
        rep     movsb
        ret

; decode_frame_wrapup (7.4) for show_existing_frame = 1 -> eax.
wrapup_show_existing:
        push    rbx
        mov     eax, [r15 + AV1D.frame_to_show_map_idx]
        mov     rbx, [r15 + AV1D.slot + rax*8]
        cmp     dword [rbx + FR.showable_frame], 0
        je      .eformat                        ; 6.8.2
        cmp     dword [r15 + AV1D.frame_type], KEY_FRAME
        jne     .output
        mov     rdx, rbx
        call    frame_load_state
        ; 6.8.2: a key frame is shown by show_existing_frame at most once
        mov     dword [rbx + FR.showable_frame], 0
        mov     rdi, rbx
        call    ref_update
.output:
        mov     rdi, rbx
        mov     esi, 1
        call    set_output
        pop     rbx
        ret
.eformat:
        mov     eax, AV1_EFORMAT
        pop     rbx
        ret

; Tail of decode_frame_wrapup for a decoded frame: save its state, update
; the references (7.20), output it when shown (7.18) and drop AV1D.cur.
; -> eax (set_output's status).
wrapup_frame_state:
        push    rbx
        mov     rbx, [r15 + AV1D.cur]
        mov     rdi, rbx
        call    frame_save_state
        mov     rdi, rbx
        call    ref_update
        xor     eax, eax
        cmp     dword [r15 + AV1D.show_frame], 0
        je      .release
        mov     rdi, rbx
        xor     esi, esi
        call    set_output
.release:
        mov     ebx, eax
        call    release_cur
        mov     eax, ebx
        pop     rbx
        ret

; av1_mi_new_generation(): before the first tile of a frame (and the
; encoder's bitstream pass), every MI record becomes "not written for this
; frame" (av1_dec.inc MI contract): mi_stamp advances; past 255 the stamp
; array is cleared and the stamp restarts at 1.
av1_mi_new_generation:
        mov     eax, [r15 + AV1D.mi_stamp]
        inc     eax
        cmp     eax, 256
        jb      .set
        mov     rdi, [r15 + AV1D.mi_gen]
        mov     ecx, [r15 + AV1D.mi_rows_alloc]
        imul    ecx, [r15 + AV1D.mi_stride]
        xor     eax, eax
        rep     stosb
        mov     eax, 1
.set:
        mov     [r15 + AV1D.mi_stamp], eax
        ret

; copy_segment_ids(edi = first MI row, esi = end MI row): SavedSegmentIds
; of the current frame (7.20) after 7.4 step 7 over MI rows [first,
; min(end, MiRows)): the decoded MI segment ids, or PrevSegmentIds when
; segmentation_enabled = 1 and segmentation_update_map = 0.
copy_segment_ids:
        push    rbx
        push    r12
        mov     ebx, edi
        mov     r10d, [r15 + AV1D.MiRows]
        cmp     esi, r10d
        cmovb   r10d, esi
        mov     rax, [r15 + AV1D.cur]
        mov     rdi, [rax + FR.segment_ids]
        mov     r8d, [r15 + AV1D.mi_stride]
        mov     r9d, [r15 + AV1D.MiCols]
        cmp     dword [r15 + AV1D.segmentation_enabled], 0
        je      .decoded
        cmp     dword [r15 + AV1D.segmentation_update_map], 0
        jne     .decoded
        mov     rsi, [r15 + AV1D.PrevSegmentIds]
.prev_row:
        cmp     ebx, r10d
        jae     .ret
        mov     ecx, ebx
        imul    ecx, r8d
        xor     edx, edx
.prev_col:
        xor     eax, eax
        test    rsi, rsi
        jz      .prev_store
        lea     r11d, [rcx + rdx]
        movzx   eax, byte [rsi + r11]
.prev_store:
        lea     r11d, [rcx + rdx]
        mov     [rdi + r11], al
        inc     edx
        cmp     edx, r9d
        jb      .prev_col
        inc     ebx
        jmp     .prev_row
.decoded:
        mov     rsi, [r15 + AV1D.mi]
.row:
        cmp     ebx, r10d
        jae     .ret
        mov     ecx, ebx
        imul    ecx, r8d
        xor     edx, edx
.col:
        lea     r11d, [rcx + rdx]
        mov     r12, r11
        shl     r12, 5
        movzx   eax, byte [rsi + r12 + MI.segment_id]
        mov     [rdi + r11], al
        inc     edx
        cmp     edx, r9d
        jb      .col
        inc     ebx
        jmp     .row
.ret:
        pop     r12
        pop     rbx
        ret

; ================================================= work area (av1_dec.inc)
; layout: edi = max_w, esi = max_h (1..AV1_MAX_DIM), edx = n_fc
; (1..AV1_MAX_FC), rcx = work base or 0.  Returns rax = bytes of the work
; area; with a base it also stores every carved pointer and allocation
; dimension in the context, zero-fills each frame context and sets its
; index and first MI stamp.  Order: AV1D, the frame records, the parser's
; tile records, the film grain planes, then per frame context its AV1D
; region and frame arrays (av1_dec.inc AV1D.fa_*) with its graph.
L_PW     = 0
L_PH     = 8
L_LUMA   = 16
L_CHROMA = 24
L_STRIDE = 32
L_ROWS   = 40
L_SEG    = 48
L_MI     = 56
L_MFS    = 64
L_MFR    = 72
L_MF     = 80
L_MFALL  = 88
L_CDEFS  = 96
L_CDEF   = 104
L_LRS    = 112          ; [3]
L_LR     = 136          ; [3]
L_LINES  = 160          ; av1_post line buffer bytes: luma, chroma
L_LINESC = 168
L_NFC    = 176
L_NPOOL  = 184          ; frame records
L_GMAX   = 192          ; graph nodes per frame context
L_K      = 200          ; frame context being carved
L_EMAX   = 208          ; graph edges per frame context
L_ROWSX  = 216          ; tile superblock rows of a frame at most
L_CELLS  = 224          ; external dependencies of a frame graph at most
L_RECW   = 232          ; ENT -> REC record grid: units per row
L_UNITS  = 240          ;   and units
L_SIZE   = 256

macro CARVE dst, bytes {
        local .skip
        test    r12, r12
        jz      .skip
        lea     rax, [r12 + rbx]
        mov     [dst], rax
.skip:
        add     rbx, bytes
        add     rbx, 63
        and     rbx, -64
}

layout:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, L_SIZE
        mov     r12, rcx
        mov     r13d, edi
        mov     r14d, esi
        mov     eax, edx
        mov     [rsp + L_NFC], rax
        add     eax, AV1_FRAME_POOL
        mov     [rsp + L_NPOOL], rax
        lea     eax, [r13 + 15]
        and     eax, -16
        add     eax, AV1_FRAME_PAD
        mov     [rsp + L_PW], rax
        lea     eax, [r14 + 15]
        and     eax, -16
        add     eax, AV1_FRAME_PAD
        mov     [rsp + L_PH], rax
        mov     rax, [rsp + L_PW]
        imul    rax, [rsp + L_PH]
        add     rax, rax
        mov     [rsp + L_LUMA], rax
        mov     rax, [rsp + L_PW]
        shr     rax, 1
        mov     rcx, [rsp + L_PH]
        shr     rcx, 1
        imul    rax, rcx
        add     rax, rax
        mov     [rsp + L_CHROMA], rax
        ; frame graph (frame_graph) over R = ceil(max_h / 64) bands and at
        ; most C = min(MAX_TILE_COLS, ceil(max_w / 64)) tile columns: at
        ; most C * R tile superblock rows (ENT and REC each for two passes),
        ; R each of MF, MFS, LF_V, LF_H, CDEF, STORE and DONE, 3 * (R + 1)
        ; LR stripes and SETUP, JOIN, GATE, UP, SAVE, RCHK, WRAP: below
        ; 2 * C * R + 10 * R + 12 nodes.  Edges: per ENT row at most 4 (the
        ; row above or JOIN, the slot's previous tile, MFS, GATE), per REC or
        ; TILE row 3 (the row above, JOIN or GATE; the slot's previous tile;
        ; LF_V), 2 per MF band, 8 per band (MFS or LF_V -> SAVE, LF_V ->
        ; LF_H, the LF_H chain, LF_H -> CDEF, CDEF -> 3 STOREs, STORE ->
        ; UP), at most 9 into each DONE, 2 per LR stripe and one sink edge
        ; per node: below 7 * C * R + 30 * R + 32 + the nodes.  External
        ; dependencies: SETUP and RCHK on each of the n_fc - 1 other
        ; contexts, and from GATE one per REC row and other context
        mov     eax, r13d
        add     eax, 63
        shr     eax, 6
        mov     ecx, MAX_TILE_COLS
        cmp     eax, ecx
        cmova   eax, ecx                        ; C
        lea     ecx, [r14 + 63]
        shr     ecx, 6                          ; R
        imul    eax, ecx                        ; C * R
        mov     [rsp + L_ROWSX], rax
        imul    edx, ecx, 10
        lea     edx, [rdx + rax*2 + 12]
        mov     [rsp + L_GMAX], rdx
        imul    r8d, eax, 7
        imul    ecx, ecx, 30
        add     ecx, r8d
        lea     ecx, [rcx + rdx + 32]
        mov     [rsp + L_EMAX], rcx
        mov     ecx, [rsp + L_NFC]
        dec     ecx
        imul    eax, ecx
        lea     eax, [rax + rcx*2]
        mov     [rsp + L_CELLS], rax
        ; ENT -> REC records (av1_dec.inc AV1REC): 4x4 units of MiCols and
        ; MiRows rounded up to 128x128 superblocks
        lea     eax, [r13 + 127]
        shr     eax, 7
        shl     eax, 5
        mov     [rsp + L_RECW], rax
        lea     ecx, [r14 + 127]
        shr     ecx, 7
        shl     ecx, 5
        imul    rax, rcx
        mov     [rsp + L_UNITS], rax
        mov     rax, [rsp + L_PH]               ; AV1_POST_LINE_FIXED + 4 * stripes
        add     rax, 71
        shr     rax, 6
        lea     rax, [rax*4 + AV1_POST_LINE_FIXED]
        imul    rax, [rsp + L_PW]
        mov     [rsp + L_LINESC], rax           ; chroma stride = plane_w bytes
        add     rax, rax
        mov     [rsp + L_LINES], rax
        lea     eax, [r13 + 7]                  ; MiCols of max_w
        shr     eax, 3
        add     eax, eax
        add     eax, AV1_MI_PAD + 31
        and     eax, -32
        mov     [rsp + L_STRIDE], rax
        lea     eax, [r14 + 7]
        shr     eax, 3
        add     eax, eax
        add     eax, AV1_MI_PAD + 31
        and     eax, -32
        mov     [rsp + L_ROWS], rax
        mov     rax, [rsp + L_STRIDE]
        imul    rax, [rsp + L_ROWS]
        mov     [rsp + L_SEG], rax
        shl     rax, 5
        mov     [rsp + L_MI], rax
        mov     rax, [rsp + L_STRIDE]
        shr     rax, 1
        mov     [rsp + L_MFS], rax
        mov     rcx, [rsp + L_ROWS]
        shr     rcx, 1
        mov     [rsp + L_MFR], rcx
        imul    rax, rcx
        lea     rcx, [rax*AV1_MF_ENTRY]
        mov     [rsp + L_MF], rcx
        imul    rax, rax, AV1_MF_PROJ           ; one projection record
        mov     [rsp + L_MFALL], rax
        mov     rax, [rsp + L_STRIDE]
        shr     rax, 4                          ; 64x64 units per row
        mov     [rsp + L_CDEFS], rax
        mov     rcx, [rsp + L_ROWS]
        shr     rcx, 4
        imul    rax, rcx
        mov     [rsp + L_CDEF], rax
        ; LR units: minimum unit size 64 (luma) / 32 (chroma), +2 margin
        lea     eax, [r13 + 63]
        shr     eax, 6
        add     eax, 2
        mov     [rsp + L_LRS], rax
        lea     ecx, [r14 + 63]
        shr     ecx, 6
        add     ecx, 2
        imul    rax, rcx
        shl     rax, 4                          ; LRU_SIZE
        mov     [rsp + L_LR], rax
        lea     eax, [r13 + 1]
        shr     eax, 1
        add     eax, 31
        shr     eax, 5
        add     eax, 2
        mov     [rsp + L_LRS + 8], rax
        mov     [rsp + L_LRS + 16], rax
        lea     ecx, [r14 + 1]
        shr     ecx, 1
        add     ecx, 31
        shr     ecx, 5
        add     ecx, 2
        imul    rax, rcx
        shl     rax, 4
        mov     [rsp + L_LR + 8], rax
        mov     [rsp + L_LR + 16], rax
        ; the modules address samples and MI records with signed 32-bit
        ; offsets: the largest arrays (a luma plane, the MI array) must stay
        ; below 2^31 bytes, else the dimensions are not admitted (rax = 0)
        mov     rax, [rsp + L_LUMA]
        mov     rcx, [rsp + L_MI]
        cmp     rax, rcx
        cmovb   rax, rcx
        shr     rax, 31
        jz      .admitted
        xor     eax, eax
        jmp     .ret
.admitted:
        test    r12, r12
        jz      .carve
        mov     [r12 + AV1D.max_w], r13d
        mov     [r12 + AV1D.max_h], r14d
        mov     eax, [rsp + L_PW]
        mov     [r12 + AV1D.plane_w], eax
        mov     eax, [rsp + L_PH]
        mov     [r12 + AV1D.plane_h], eax
        mov     eax, [rsp + L_STRIDE]
        mov     [r12 + AV1D.mi_stride], eax
        mov     [r12 + AV1D.ctx_cols_bytes], eax
        mov     eax, [rsp + L_ROWS]
        mov     [r12 + AV1D.mi_rows_alloc], eax
        mov     [r12 + AV1D.ctx_rows_bytes], eax
        mov     eax, [rsp + L_CDEFS]
        mov     [r12 + AV1D.cdef_stride], eax
        mov     eax, [rsp + L_LRS]
        mov     [r12 + AV1D.lr_stride], eax
        mov     eax, [rsp + L_LRS + 8]
        mov     [r12 + AV1D.lr_stride + 4], eax
        mov     [r12 + AV1D.lr_stride + 8], eax
        mov     eax, [rsp + L_MFS]
        mov     [r12 + AV1D.mf_stride], eax
        mov     eax, [rsp + L_MFR]
        mov     [r12 + AV1D.mf_rows_alloc], eax
        mov     eax, [rsp + L_NFC]
        mov     [r12 + AV1D.n_fc], eax
        mov     eax, [rsp + L_NPOOL]
        mov     [r12 + AV1D.pool_count], eax
        mov     eax, [rsp + L_GMAX]
        mov     [r12 + AV1D.g_max], eax
        mov     eax, [rsp + L_EMAX]
        mov     [r12 + AV1D.g_emax], eax
        mov     eax, [rsp + L_ROWSX]
        mov     [r12 + AV1D.g_rows_max], eax
        mov     eax, [rsp + L_CELLS]
        mov     [r12 + AV1D.g_cells], eax
        mov     eax, [rsp + L_RECW]
        mov     [r12 + AV1D.rec_w], eax
.carve:
        mov     ebx, AV1D_SIZE
        imul    rcx, [rsp + L_NPOOL], FR_SIZE
        CARVE   r12 + AV1D.pool, rcx
        xor     ebp, ebp
.frame:
        imul    r9d, ebp, FR_SIZE
        add     r9d, AV1D_SIZE                  ; record offset (pool first)
        test    r12, r12
        jz      .frame_planes
        mov     [r12 + r9 + FR.index], ebp
        mov     eax, [rsp + L_PW]
        add     eax, eax
        mov     [r12 + r9 + FR.stride_y], eax
        shr     eax, 1
        mov     [r12 + r9 + FR.stride_uv], eax
.frame_planes:
        CARVE   r12 + r9 + FR.y, qword [rsp + L_LUMA]
        CARVE   r12 + r9 + FR.u, qword [rsp + L_CHROMA]
        CARVE   r12 + r9 + FR.v, qword [rsp + L_CHROMA]
        CARVE   r12 + r9 + FR.cdf, AV1_CDF_CTX_BYTES
        CARVE   r12 + r9 + FR.segment_ids, qword [rsp + L_SEG]
        CARVE   r12 + r9 + FR.mf, qword [rsp + L_MF]
        inc     ebp
        cmp     ebp, [rsp + L_NPOOL]
        jb      .frame
        CARVE   r12 + AV1D.tiles, MAX_TILE_ROWS * MAX_TILE_COLS * AV1_TILE_REC
        CARVE   r12 + AV1D.grain_out, qword [rsp + L_LUMA]
        CARVE   r12 + AV1D.grain_out + 8, qword [rsp + L_CHROMA]
        CARVE   r12 + AV1D.grain_out + 16, qword [rsp + L_CHROMA]
        CARVE   r12 + AV1D.grain_work, qword [rsp + L_LUMA]
        mov     qword [rsp + L_K], 0
.fc:
        ; rdi = the frame context (valid with a base)
        lea     rdi, [r12 + rbx]
        test    r12, r12
        jz      .fc_arrays
        mov     rdx, [rsp + L_K]
        mov     [r12 + AV1D.fc + rdx*8], rdi
        push    rdi
        xor     eax, eax
        mov     ecx, AV1D_SIZE
        rep     stosb
        pop     rdi
        mov     [rdi + AV1D.fc_index], edx
        mov     dword [rdi + AV1D.mi_stamp], 255 ; the first frame clears mi_gen
.fc_arrays:
        add     rbx, AV1D_SIZE
        CARVE   rdi + AV1D.mi, qword [rsp + L_MI]
        CARVE   rdi + AV1D.mi_gen, qword [rsp + L_SEG]
        xor     ebp, ebp
.ctx:
        CARVE   rdi + AV1D.LeftLevelContext + rbp*8, qword [rsp + L_ROWS]
        CARVE   rdi + AV1D.LeftDcContext + rbp*8, qword [rsp + L_ROWS]
        CARVE   rdi + AV1D.lr + rbp*8, qword [rsp + L_LR + rbp*8]
        inc     ebp
        cmp     ebp, 3
        jb      .ctx
        CARVE   rdi + AV1D.LeftSegPredContext, qword [rsp + L_ROWS]
        CARVE   rdi + AV1D.cdef_idx, qword [rsp + L_CDEF]
        CARVE   rdi + AV1D.MotionFieldMvs, qword [rsp + L_MFALL]
        CARVE   rdi + AV1D.cdf_frame, AV1_CDF_CTX_BYTES
        CARVE   rdi + AV1D.cdf_saved, AV1_CDF_CTX_BYTES
        ; the tile slots, each with its tile CDFs and above contexts; the
        ; context's own tile CDF / above pointers start at slot 0's (the
        ; encoder's, through the main context)
        CARVE   rdi + AV1D.ts, AV1_TILE_SLOTS * AV1TS_SIZE
        xor     ebp, ebp
.slot:
        xor     esi, esi
        test    r12, r12
        jz      .slot_arrays
        imul    esi, ebp, AV1TS_SIZE
        add     rsi, [rdi + AV1D.ts]
.slot_arrays:
        CARVE   rsi + AV1TS.cdf, AV1_CDF_CTX_BYTES
        xor     r8d, r8d
.slot_above:
        CARVE   rsi + AV1TS.above + r8*8, qword [rsp + L_STRIDE]
        inc     r8d
        cmp     r8d, 7
        jb      .slot_above
        inc     ebp
        cmp     ebp, AV1_TILE_SLOTS
        jb      .slot
        test    r12, r12
        jz      .slot_done
        mov     rsi, [rdi + AV1D.ts]
        mov     rax, [rsi + AV1TS.cdf]
        mov     [rdi + AV1D.cdf_tile], rax
        xor     ecx, ecx
.slot_ptr:
        mov     rax, [rsi + AV1TS.above + rcx*8]
        mov     [rdi + AV1D.AboveLevelContext + rcx*8], rax
        inc     ecx
        cmp     ecx, 7
        jb      .slot_ptr
.slot_done:
        CARVE   rdi + AV1D.tiles, MAX_TILE_ROWS * MAX_TILE_COLS * AV1_TILE_REC
        CARVE   rdi + AV1D.post_lines, qword [rsp + L_LINES]
        CARVE   rdi + AV1D.post_lines + 8, qword [rsp + L_LINESC]
        CARVE   rdi + AV1D.post_lines + 16, qword [rsp + L_LINESC]
        CARVE   rdi + AV1D.cdef_out, qword [rsp + L_LUMA]
        CARVE   rdi + AV1D.cdef_out + 8, qword [rsp + L_CHROMA]
        CARVE   rdi + AV1D.cdef_out + 16, qword [rsp + L_CHROMA]
        mov     rcx, [rsp + L_GMAX]
        shl     rcx, 5                          ; DAG_NODE_SIZE
        CARVE   rdi + AV1D.g_nodes, rcx
        mov     rcx, [rsp + L_EMAX]
        shl     rcx, 2
        CARVE   rdi + AV1D.g_succ, rcx
        mov     rcx, [rsp + L_EMAX]
        shl     rcx, 3
        CARVE   rdi + AV1D.g_edges, rcx
        imul    rcx, [rsp + L_ROWSX], REFS_PER_FRAME * 4
        CARVE   rdi + AV1D.lp, rcx
        imul    rcx, [rsp + L_ROWSX], (AV1_MAX_FC - 1) * 12
        CARVE   rdi + AV1D.g_dep, rcx
        mov     rcx, [rsp + L_ROWSX]
        shl     rcx, 2
        CARVE   rdi + AV1D.g_ndep, rcx
        mov     rcx, [rsp + L_ROWSX]
        shl     rcx, 2
        CARVE   rdi + AV1D.rec_n, rcx
        imul    rcx, [rsp + L_UNITS], AV1_REC_BLK_UNIT
        CARVE   rdi + AV1D.rec_blk, rcx
        imul    rcx, [rsp + L_UNITS], AV1_REC_COEF_UNIT
        CARVE   rdi + AV1D.rec_coef, rcx
        inc     qword [rsp + L_K]
        mov     rax, [rsp + L_K]
        cmp     rax, [rsp + L_NFC]
        jb      .fc
        mov     rax, rbx
        test    r12, r12
        jz      .ret
        lea     rcx, [r12 + rbx]
        mov     [r12 + AV1D.work_end], rcx
.ret:
        add     rsp, L_SIZE
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; av1_dec_work_size(edi = max_w, esi = max_h, edx = n_fc) -> rax bytes (0
; for a dimension of 0 or above AV1_MAX_DIM, n_fc outside 1..AV1_MAX_FC, or
; when a luma plane or the MI array would reach 2^31 bytes).
av1_dec_work_size:
        xor     eax, eax
        lea     ecx, [rdi - 1]
        cmp     ecx, AV1_MAX_DIM
        jae     .ret
        lea     ecx, [rsi - 1]
        cmp     ecx, AV1_MAX_DIM
        jae     .ret
        lea     ecx, [rdx - 1]
        cmp     ecx, AV1_MAX_FC
        jae     .ret
        xor     ecx, ecx
        jmp     layout
.ret:
        ret

; av1_dec_frame_contexts(edi = participants) -> eax: the frame contexts
; for that many concurrent participants, min(AV1_MAX_FC,
; ceil(sqrt(participants))) (dav1d src/lib.c: frame threads ~ sqrt of the
; task threads; the rest of the parallelism is within frames), 1 for 0.
av1_dec_frame_contexts:
        mov     eax, 1
.next:
        cmp     eax, AV1_MAX_FC
        jae     .ret
        mov     ecx, eax
        imul    ecx, eax
        cmp     ecx, edi
        jae     .ret
        inc     eax
        jmp     .next
.ret:
        ret

; av1_dec_init(rdi = work (64-aligned), rsi = bytes, edx = max_w,
; ecx = max_h, r8d = n_fc (1..AV1_MAX_FC), r9d = AV1_SIMD_* flags) -> eax.
; The flags select the context's kernel table once (av1_select_kernels).
av1_dec_init:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, 8
        mov     r15d, r9d
        mov     ebp, r8d
        test    rdi, rdi
        jz      .einval
        test    edi, 63
        jnz     .einval
        lea     eax, [rdx - 1]
        cmp     eax, AV1_MAX_DIM
        jae     .einval
        lea     eax, [rcx - 1]
        cmp     eax, AV1_MAX_DIM
        jae     .einval
        lea     eax, [r8 - 1]
        cmp     eax, AV1_MAX_FC
        jae     .einval
        mov     r12, rdi
        mov     r13, rsi
        mov     r14d, edx
        mov     ebx, ecx
        mov     edi, r14d
        mov     esi, ebx
        mov     edx, ebp
        xor     ecx, ecx
        call    layout
        test    rax, rax
        jz      .einval                 ; dimensions not admitted
        cmp     r13, rax
        jb      .enomem
        ; AV1D and the frame records (the frame contexts: layout)
        lea     eax, [rbp + AV1_FRAME_POOL]
        imul    ecx, eax, FR_SIZE
        add     ecx, AV1D_SIZE
        mov     rdi, r12
        xor     eax, eax
        rep     stosb
        mov     edi, r14d
        mov     esi, ebx
        mov     edx, ebp
        mov     rcx, r12
        call    layout
        lea     rdi, [r12 + AV1D.kt]
        mov     esi, r15d
        call    av1_select_kernels
        ; the main context decodes the encoder's frames in frame context
        ; 0's arrays; its tile records stay its own (the parser's)
        mov     rbx, [r12 + AV1D.tiles]
        lea     rdi, [r12 + AV1D.fa_begin]
        mov     rsi, [r12 + AV1D.fc]
        add     rsi, AV1D.fa_begin
        mov     ecx, AV1D.fa_end - AV1D.fa_begin
        rep     movsb
        mov     [r12 + AV1D.tiles], rbx
        mov     dword [r12 + AV1D.magic], AV1D_MAGIC
        xor     eax, eax
        jmp     .ret
.einval:
        mov     eax, AV1_EINVAL
        jmp     .ret
.enomem:
        mov     eax, AV1_ENOMEM
.ret:
        add     rsp, 8
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ============================================================== av1_probe
; av1_probe(rdi = data, rsi = len, rdx = AV1_PROBE*) -> eax.  Walks the
; OBUs until the first sequence header and reports it; AV1_ESTATE when the
; data holds none, AV1_EUNSUPPORTED (with seq_profile filled) for profiles
; 1 and 2.
PROBE_FRAME = OBU_BYTES + AV1D_SEQ_PREFIX + 8

av1_probe:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, PROBE_FRAME
        test    rdx, rdx
        jz      .einval
        test    rdi, rdi
        jnz     .args
        test    rsi, rsi
        jnz     .einval
.args:
        mov     r12, rdi
        mov     r13, rsi
        mov     r14, rdx
        lea     r15, [rsp + OBU_BYTES]
        mov     rdi, r14
        xor     eax, eax
        mov     ecx, AV1_PROBE_SIZE
        rep     stosb
.obu:
        test    r13, r13
        jz      .estate
        mov     rdi, rsp
        mov     rsi, r12
        mov     rdx, r13
        call    obu_header
        test    eax, eax
        jnz     .ret
        cmp     dword [rsp + OBU.type], OBU_SEQUENCE_HEADER
        je      .seq
        mov     rax, [rsp + OBU.total]
        add     r12, rax
        sub     r13, rax
        jmp     .obu
.seq:
        mov     rsi, [rsp + OBU.payload]
        mov     rdx, [rsp + OBU.size]
        call    br_start
        call    seq_header_obu
        mov     ecx, [r15 + AV1D.seq_profile]
        mov     [r14 + AV1_PROBE.seq_profile], ecx
        test    eax, eax
        jnz     .ret
        call    br_trailing
        test    eax, eax
        jnz     .ret
        mov     eax, [r15 + AV1D.still_picture]
        mov     [r14 + AV1_PROBE.still_picture], eax
        mov     eax, [r15 + AV1D.max_frame_width_minus_1]
        inc     eax
        mov     [r14 + AV1_PROBE.max_frame_width], eax
        mov     eax, [r15 + AV1D.max_frame_height_minus_1]
        inc     eax
        mov     [r14 + AV1_PROBE.max_frame_height], eax
        mov     eax, [r15 + AV1D.BitDepth]
        mov     [r14 + AV1_PROBE.bit_depth], eax
        mov     eax, [r15 + AV1D.mono_chrome]
        mov     [r14 + AV1_PROBE.mono_chrome], eax
        mov     eax, [r15 + AV1D.subsampling_x]
        mov     [r14 + AV1_PROBE.subsampling_x], eax
        mov     eax, [r15 + AV1D.subsampling_y]
        mov     [r14 + AV1_PROBE.subsampling_y], eax
        mov     eax, [r15 + AV1D.operating_points_cnt_minus_1]
        inc     eax
        mov     [r14 + AV1_PROBE.operating_points], eax
        mov     eax, [r15 + AV1D.reduced_still_picture_header]
        mov     [r14 + AV1_PROBE.reduced_still_picture_header], eax
        xor     eax, eax
        jmp     .ret
.estate:
        mov     eax, AV1_ESTATE
        jmp     .ret
.einval:
        mov     eax, AV1_EINVAL
.ret:
        add     rsp, PROBE_FRAME
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ======================================================== av1_tu_length
; av1_tu_length(rdi = data, rsi = len, rdx = u64* tu_len) -> eax.  Splits a
; low-overhead OBU stream (5.2) into temporal units for av1_dec_decode: the
; temporal unit starting at data holds every OBU before the next temporal
; delimiter OBU (7.5: each temporal unit begins with one), else the rest of
; data.  An OBU without obu_size extends to the end of data (obu_header).
; AV1_EBOUNDS / AV1_EFORMAT for a malformed OBU header or size, AV1_EINVAL
; for null arguments or len = 0; *tu_len is written only on success.
TL_FRAME = OBU_BYTES + 8

av1_tu_length:
        push    rbx
        push    rbp
        push    r12
        push    r13
        sub     rsp, TL_FRAME
        test    rdi, rdi
        jz      .einval
        test    rsi, rsi
        jz      .einval
        test    rdx, rdx
        jz      .einval
        mov     r12, rdi
        mov     r13, rsi
        mov     rbx, rdx
        xor     ebp, ebp                ; offset of the next OBU
.obu:
        cmp     rbp, r13
        jae     .done
        mov     rdi, rsp
        lea     rsi, [r12 + rbp]
        mov     rdx, r13
        sub     rdx, rbp
        call    obu_header
        test    eax, eax
        jnz     .ret
        test    rbp, rbp
        jz      .next                   ; the first OBU opens the unit
        cmp     dword [rsp + OBU.type], OBU_TEMPORAL_DELIMITER
        je      .done
.next:
        add     rbp, [rsp + OBU.total]
        jmp     .obu
.done:
        mov     [rbx], rbp
        xor     eax, eax
        jmp     .ret
.einval:
        mov     eax, AV1_EINVAL
.ret:
        add     rsp, TL_FRAME
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ================================================ temporal unit driver
; TU_DRIVER name, full, begin: name(rdi = ctx, rsi = data, rdx = len) -> eax
; decodes one temporal unit (low-overhead OBU stream, 5.2).  full = 1 runs
; the complete decoding process; full = 0 omits every sample-level process
; (see the file header).  With full = 1 and begin = 0 (av1_dec_send, rcx =
; the unit's tag) each frame is submitted to a frame context after its last
; tile group and the driver returns AV1_JOBS; before a new frame header it
; returns AV1_WAIT when frame_room finds no room; name#_continue resumes
; after either.  begin = 1 (with full = 1, rcx = u64* tile offset) stops at
; the first tile group: after its header and byte_alignment the offset of
; the following byte from data is stored and the frame stays open
; (SeenFrameHeader = 1) for av1_frame_end.  Operating point 0 is selected
; (choose_operating_point); OBUs outside it are dropped (drop_obu, 6.2.1).
TU_FRAME = OBU_BYTES + 8

macro TU_DRIVER name, full, begin {
name:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, TU_FRAME
        test    rdi, rdi
        jz      .einval
        cmp     dword [rdi + AV1D.magic], AV1D_MAGIC
        jne     .einval
        test    rsi, rsi
        jnz     .args
        test    rdx, rdx
        jnz     .einval
.args:
        mov     r15, rdi
if begin
        test    rcx, rcx
        jz      .einval
        mov     qword [r15 + AV1D.priv_hdr + HP.tile_out], rcx
        mov     qword [r15 + AV1D.priv_hdr + HP.tu_base], rsi
end if
        mov     r12, rsi
        mov     r13, rdx
if full = 1 & begin = 0
        mov     [r15 + AV1D.tag], rcx
        mov     dword [r15 + AV1D.out_tu], 0
        mov     dword [r15 + AV1D.out_open], 1
else
        call    out_reset
end if
.obu:
        test    r13, r13
        jz      .end
        mov     rdi, rsp
        mov     rsi, r12
        mov     rdx, r13
        call    obu_header
        test    eax, eax
        jnz     .fail
        mov     eax, [rsp + OBU.tid]
        mov     [r15 + AV1D.temporal_id], eax
        mov     eax, [rsp + OBU.sid]
        mov     [r15 + AV1D.spatial_id], eax
        mov     ebx, [rsp + OBU.type]
        ; 5.3.1: sequence headers and temporal delimiters are never dropped,
        ; whatever their extension header says.  6.2.2 says OBUs that are
        ; not layer-specific "must" have obu_extension_flag 0, but it is not
        ; stated as a requirement of bitstream conformance and the AOM
        ; (Argon) conformance streams carry extension headers on sequence
        ; headers and temporal delimiters; their temporal_id/spatial_id have
        ; no effect on decoding.
        cmp     ebx, OBU_SEQUENCE_HEADER
        je      .dispatch
        cmp     ebx, OBU_TEMPORAL_DELIMITER
        je      .dispatch
        cmp     dword [rsp + OBU.ext], 0
        je      .dispatch
        cmp     dword [r15 + AV1D.seq_valid], 0
        je      .dispatch               ; no sequence header: nothing to select
        mov     eax, [r15 + AV1D.OperatingPointIdc]
        test    eax, eax
        jz      .eformat                ; 6.4.1: OperatingPointIdc 0 => no extension
        mov     ecx, [rsp + OBU.tid]
        mov     edx, eax
        shr     edx, cl
        test    edx, 1                  ; inTemporalLayer
        jz      .next
        mov     ecx, [rsp + OBU.sid]
        add     ecx, 8
        shr     eax, cl
        test    eax, 1                  ; inSpatialLayer
        jz      .next
.dispatch:
        mov     rsi, [rsp + OBU.payload]
        mov     rdx, [rsp + OBU.size]
        call    br_start
        cmp     ebx, OBU_SEQUENCE_HEADER
        je      .seq
        cmp     ebx, OBU_TEMPORAL_DELIMITER
        je      .td
        cmp     ebx, OBU_FRAME_HEADER
        je      .fh
        cmp     ebx, OBU_REDUNDANT_FRAME_HEADER
        je      .fh
        cmp     ebx, OBU_TILE_GROUP
        je      .tg
        cmp     ebx, OBU_METADATA
        je      .meta
        cmp     ebx, OBU_FRAME
        je      .frame
        cmp     ebx, OBU_TILE_LIST
        je      .eunsupported           ; large-scale tile decoding (7.3)
        jmp     .next                   ; padding and reserved OBUs
.seq:
        call    seq_header_obu
        test    eax, eax
        jnz     .fail
        call    br_trailing
        test    eax, eax
        jnz     .fail
        jmp     .next
.td:
        cmp     dword [r15 + AV1D.SeenFrameHeader], 0
        jne     .eformat                ; previous frame incomplete
        cmp     qword [rsp + OBU.size], 0
        je      .next
        call    br_trailing
        test    eax, eax
        jnz     .fail
        jmp     .next
.fh:
if full = 1 & begin = 0
        call    .room
        test    eax, eax
        jz      .wait
end if
        xor     ecx, ecx
        call    name#_fho
        test    eax, eax
        jnz     .fail
        call    br_trailing
        test    eax, eax
        jnz     .fail
        jmp     .next
.tg:
        xor     ecx, ecx
        call    name#_tg
if full = 1 & begin = 0
        cmp     eax, AV1_JOBS
        je      .tiles
end if
        test    eax, eax
        jnz     .fail
if begin
        jmp     .ret
else
        jmp     .next
end if
.meta:
        call    metadata_obu
        test    eax, eax
        jnz     .fail
        jmp     .next
.frame:
if full = 1 & begin = 0
        call    .room
        test    eax, eax
        jz      .wait
end if
        mov     ecx, 1
        call    name#_fho
        test    eax, eax
        jnz     .fail
        call    br_byte_alignment
        test    eax, eax
        jnz     .fail
        mov     ecx, 1
        call    name#_tg
if full = 1 & begin = 0
        cmp     eax, AV1_JOBS
        je      .tiles
end if
        test    eax, eax
        jnz     .fail
if begin
        jmp     .ret
end if
.next:
        mov     rax, [rsp + OBU.total]
        add     r12, rax
        sub     r13, rax
        jmp     .obu
.end:
if begin
        jmp     .eformat                ; no tile group in this TU
else
        cmp     dword [r15 + AV1D.SeenFrameHeader], 0
        jne     .eformat                ; frame not complete in this TU
end if
if full = 1 & begin = 0
        mov     dword [r15 + AV1D.out_open], 0
end if
        xor     eax, eax
        jmp     .ret
.einval:
        mov     eax, AV1_EINVAL
        jmp     .ret
.eunsupported:
        mov     eax, AV1_EUNSUPPORTED
        jmp     .fail
.eformat:
        mov     eax, AV1_EFORMAT
.fail:
        mov     ebx, eax
        call    release_cur
        mov     dword [r15 + AV1D.SeenFrameHeader], 0
if full = 1 & begin = 0
        mov     dword [r15 + AV1D.out_open], 0
end if
        mov     eax, ebx
.ret:
        add     rsp, TU_FRAME
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
if full = 1 & begin = 0
.tiles:
        ; the frame is submitted: resume after this OBU
        mov     rax, [rsp + OBU.total]
        lea     rcx, [r12 + rax]
        mov     [r15 + AV1D.resume_ptr], rcx
        mov     rcx, r13
        sub     rcx, rax
        mov     [r15 + AV1D.resume_len], rcx
        mov     eax, AV1_JOBS
        jmp     .ret
.room:
        ; -> eax 1 when the OBU starts no frame or a frame can start
        mov     eax, 1
        cmp     dword [r15 + AV1D.SeenFrameHeader], 0
        jne     .room_ret
        call    frame_room
.room_ret:
        ret
.wait:
        ; resume at this OBU
        mov     [r15 + AV1D.resume_ptr], r12
        mov     [r15 + AV1D.resume_len], r13
        mov     eax, AV1_WAIT
        jmp     .ret

; name#_continue(rdi = ctx) -> eax as name: the rest of the temporal unit
; after AV1_JOBS or AV1_WAIT.
name#_continue:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, TU_FRAME
        test    rdi, rdi
        jz      name#.einval
        cmp     dword [rdi + AV1D.magic], AV1D_MAGIC
        jne     name#.einval
        mov     r15, rdi
        mov     r12, [r15 + AV1D.resume_ptr]
        mov     r13, [r15 + AV1D.resume_len]
        jmp     name#.obu
end if

; frame_header_obu() 5.9.1: ecx = 1 inside an OBU_FRAME -> eax.
name#_fho:
        push    rbx
        mov     ebx, ecx
        cmp     dword [r15 + AV1D.seq_valid], 0
        je      .estate
        cmp     dword [r15 + AV1D.SeenFrameHeader], 0
        je      .new
        call    frame_header_copy
        pop     rbx
        ret
.new:
        mov     dword [r15 + AV1D.SeenFrameHeader], 1
        mov     rax, [r15 + AV1D.br_data]
        mov     qword [r15 + AV1D.priv_hdr + HP.fh_ptr], rax
        AV1_PROF_CALL AV1_PROF_HEADER, uncompressed_header
        test    eax, eax
        jnz     .ret
        mov     rax, [r15 + AV1D.br_pos]
        mov     qword [r15 + AV1D.priv_hdr + HP.fh_bits], rax
        cmp     dword [r15 + AV1D.show_existing_frame], 0
        je      .decode
        test    ebx, ebx
        jnz     .eformat                ; 6.8.2: OBU_FRAME shows no existing frame
        call    wrapup_show_existing
        test    eax, eax
        jnz     .ret
        mov     dword [r15 + AV1D.SeenFrameHeader], 0
        jmp     .ret
.decode:
if full
        ; frame-sized arrays are carved for the av1_dec_init dimensions
        mov     eax, [r15 + AV1D.UpscaledWidth]
        cmp     eax, [r15 + AV1D.max_w]
        ja      .enomem
        mov     eax, [r15 + AV1D.FrameHeight]
        cmp     eax, [r15 + AV1D.max_h]
        ja      .enomem
end if
        mov     dword [r15 + AV1D.TileNum], 0
        call    acquire_cur
        test    eax, eax
        jnz     .ret
if full
if begin
        call    frame_setup
        test    eax, eax
        jnz     .ret
end if
        mov     dword [r15 + AV1D.mf_bands], 0
        cmp     dword [r15 + AV1D.use_ref_frame_mvs], 0
        je      .mf_done
if begin
        AV1_PROF_CALL AV1_PROF_MF, av1_motion_field_estimation
else
        ; the bands run as AV1_NODE_MF nodes after SETUP
        AV1_PROF_CALL AV1_PROF_MF, av1_mf_prepare
end if
        test    eax, eax
        jnz     .ret
.mf_done:
end if
        xor     eax, eax
.ret:
        pop     rbx
        ret
.estate:
        mov     eax, AV1_ESTATE
        pop     rbx
        ret
.enomem:
        mov     eax, AV1_ENOMEM
        pop     rbx
        ret
.eformat:
        mov     eax, AV1_EFORMAT
        pop     rbx
        ret

; tile_group_obu(sz) 5.11.1 with the bit reader at its first bit; sz is the
; rest of the OBU.  ecx = 1 inside an OBU_FRAME.  -> eax.
name#_tg:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        cmp     dword [r15 + AV1D.SeenFrameHeader], 0
        je      .eformat                ; no frame header for this tile group
        mov     r14d, ecx
        mov     eax, [r15 + AV1D.TileCols]
        imul    eax, [r15 + AV1D.TileRows]
        mov     dword [r15 + AV1D.priv_hdr + HP.NumTiles], eax
        xor     ebx, ebx                ; tile_start_and_end_present_flag
        cmp     eax, 1
        jbe     .flag
        RD      1
        mov     ebx, eax
.flag:
        test    r14d, r14d
        jz      .range
        test    ebx, ebx
        jnz     .eformat                ; 6.10.1: not in an OBU_FRAME
.range:
        xor     r12d, r12d              ; tg_start
        mov     r13d, dword [r15 + AV1D.priv_hdr + HP.NumTiles]
        dec     r13d                    ; tg_end
        test    ebx, ebx
        jz      .align
        mov     ebx, [r15 + AV1D.TileColsLog2]
        add     ebx, [r15 + AV1D.TileRowsLog2]
        RD      ebx
        mov     r12d, eax
        RD      ebx
        mov     r13d, eax
.align:
        call    br_byte_alignment
        test    eax, eax
        jnz     .fail
        cmp     r12d, [r15 + AV1D.TileNum]
        jne     .eformat                ; 6.10.1: tg_start == TileNum
        cmp     r13d, r12d
        jb      .eformat
        cmp     r13d, dword [r15 + AV1D.priv_hdr + HP.NumTiles]
        jae     .eformat
        mov     rax, [r15 + AV1D.br_pos]
        shr     rax, 3
        mov     rbp, [r15 + AV1D.br_data]
        add     rbp, rax                ; tile data
        mov     r14, [r15 + AV1D.br_end]
        shr     r14, 3
        sub     r14, rax                ; sz
if begin
        sub     rbp, qword [r15 + AV1D.priv_hdr + HP.tu_base]
        mov     rax, qword [r15 + AV1D.priv_hdr + HP.tile_out]
        mov     [rax], rbp
        jmp     .ok
else
.tile:
        mov     [r15 + AV1D.TileNum], r12d
        mov     rbx, r14                ; last tile: tileSize = sz
        cmp     r12d, r13d
        je      .decode
        mov     ecx, [r15 + AV1D.TileSizeBytes]
        cmp     r14, rcx
        jb      .ebounds
        xor     eax, eax                ; tile_size_minus_1 le(TileSizeBytes)
.le:
        dec     ecx
        shl     eax, 8
        movzx   edx, byte [rbp + rcx]
        or      eax, edx
        test    ecx, ecx
        jnz     .le
        mov     ecx, [r15 + AV1D.TileSizeBytes]
        add     rbp, rcx
        sub     r14, rcx
        lea     rbx, [rax + 1]          ; tileSize
        cmp     rbx, r14
        ja      .ebounds
.decode:
if full
        ; record the tile: av1_dec_tile decodes it
        mov     eax, r12d
        imul    rax, rax, AV1_TILE_REC
        add     rax, [r15 + AV1D.tiles]
        mov     [rax + AV1_TILE_DATA], rbp
        mov     [rax + AV1_TILE_SIZE], rbx
        mov     [rax + AV1_TILE_NUM], r12d
end if
        add     rbp, rbx
        sub     r14, rbx
        inc     r12d
        cmp     r12d, r13d
        jbe     .tile
        mov     [r15 + AV1D.TileNum], r12d
        mov     eax, dword [r15 + AV1D.priv_hdr + HP.NumTiles]
        dec     eax
        cmp     r13d, eax
        jne     .ok
if full
        ; the frame is complete: it decodes in a frame context
        call    frame_submit
        test    eax, eax
        jnz     .fail
        mov     eax, AV1_JOBS
        jmp     .fail
else
        call    wrapup_frame_state
        test    eax, eax
        jnz     .fail
        mov     dword [r15 + AV1D.SeenFrameHeader], 0
end if
end if
.ok:
        xor     eax, eax
        jmp     .fail
.ebounds:
        mov     eax, AV1_EBOUNDS
        jmp     .fail
.eformat:
        mov     eax, AV1_EFORMAT
.fail:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
}

section '.text.dec' executable

; frame_setup: the frame's CDFs - init_non_coeff_cdfs / init_coeff_cdfs or
; load_cdfs (5.9.2) - and a new MI generation (av1_dec.inc MI contract).
frame_setup:
        sub     rsp, 8
        cmp     dword [r15 + AV1D.primary_ref_frame], PRIMARY_REF_NONE
        jne     .load
        AV1_PROF_CALL AV1_PROF_CDF, av1_cdf_init_non_coeff
        AV1_PROF_CALL AV1_PROF_CDF, av1_cdf_init_coeff
        jmp     .mi
.load:
        mov     eax, [r15 + AV1D.primary_ref_frame]
        mov     eax, [r15 + AV1D.ref_frame_idx + rax*4]
        mov     rax, [r15 + AV1D.slot + rax*8]
        mov     rdi, [rax + FR.cdf]
        AV1_PROF_CALL AV1_PROF_CDF, av1_cdf_load
.mi:
        AV1_PROF_CALL AV1_PROF_MI_RESET, av1_mi_new_generation
        xor     eax, eax
        add     rsp, 8
        ret

; frame_refs_rows(edi = first MI row, esi = end MI row): the
; decode_frame_wrapup (7.4) steps that read only the decoded MI records -
; motion field storage (7.19) and saved segment ids - over those rows (an
; even first row): bands run concurrently, alongside the post filters.
frame_refs_rows:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     ebx, edi
        mov     r12d, esi
        shr     edi, 1                  ; 8x8 rows
        inc     esi
        shr     esi, 1
        AV1_PROF_CALL AV1_PROF_WRAPUP, av1_motion_field_storage
        mov     edi, ebx
        mov     esi, r12d
        AV1_PROF_CALL AV1_PROF_WRAPUP, copy_segment_ids
        add     rsp, 8
        pop     r12
        pop     rbx
        ret

; frame_save: the last decode_frame_wrapup (7.4) step on the decoded
; frame's syntax, save_cdfs (fused with frame_end_update_cdf, see
; av1_cdf_save), after every tile and frame_refs_rows of every row; then
; FR.saved (the frame's CDFs, motion field and segment ids are final).
frame_save:
        sub     rsp, 8
        cmp     dword [r15 + AV1D.refresh_frame_flags], 0
        je      .saved
        mov     rax, [r15 + AV1D.cur]
        mov     rdi, [rax + FR.cdf]
        AV1_PROF_CALL AV1_PROF_WRAPUP, av1_cdf_save
.saved:
        mov     rax, [r15 + AV1D.cur]
        mov     dword [rax + FR.saved], 1
        add     rsp, 8
        ret

; frame_finish: frame_save, then the record is done (the encoder's frame,
; after its post filters).
frame_finish:
        sub     rsp, 8
        call    frame_save
        mov     rax, [r15 + AV1D.cur]
        mov     dword [rax + FR.done], 1
        add     rsp, 8
        ret

; frame_wrapup: decode_frame_wrapup (7.4) of the encoder's frame
; (av1_frame_end): frame_refs_rows of the frame, frame_finish, reference
; update and output.
frame_wrapup:
        sub     rsp, 8
        xor     edi, edi
        mov     esi, [r15 + AV1D.MiRows]
        call    frame_refs_rows
        call    frame_finish
        AV1_PROF_CALL AV1_PROF_WRAPUP, wrapup_frame_state
        test    eax, eax
        jnz     .out
        mov     dword [r15 + AV1D.SeenFrameHeader], 0
.out:
        add     rsp, 8
        ret

; frame_submit: the parsed frame (AV1D.cur with its tile records) moves to
; the free frame context frame_room found before its header.  The context
; receives the main context's state except the frame arrays, the tile
; records, the frame's count and a count on each of its 7 references (an
; inter frame), with the frame contexts still decoding them; its post
; filter constants and graph are built there (frame_graph).  Then, on the
; submitter, frame_save_state, the reference update (7.20) and, when shown,
; the output (7.18): the next frame header parses against the updated
; slots at once.  -> eax; nothing changes on failure.
frame_submit:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        ; 7.5 (mode 1) before anything moves; set_output cannot fail below
        ; (frame_room kept an output entry free)
        cmp     dword [r15 + AV1D.show_frame], 0
        je      .ctx
        cmp     dword [r15 + AV1D.out_mode], 0
        je      .ctx
        cmp     dword [r15 + AV1D.out_tu], AV1_OUT_QUEUE
        jae     .eformat
.ctx:
        call    free_fc                 ; frame_room found one
        mov     ebp, ecx
        mov     rbx, [r15 + AV1D.fc + rbp*8]
        mov     rdi, rbx
        mov     rsi, r15
        mov     ecx, AV1D.fa_begin
        rep     movsb
        lea     rdi, [rbx + AV1D.fa_end]
        lea     rsi, [r15 + AV1D.fa_end]
        mov     ecx, AV1D.priv_block - AV1D.fa_end
        rep     movsb
        imul    ecx, dword [r15 + AV1D.priv_hdr + HP.NumTiles], AV1_TILE_REC
        mov     rsi, [r15 + AV1D.tiles]
        mov     rdi, [rbx + AV1D.tiles]
        rep     movsb
        mov     r12, [r15 + AV1D.cur]
        mov     [r12 + FR.fc], ebp
        mov     qword [r15 + AV1D.cur], 0 ; its count moves to the context
        xor     r13d, r13d              ; dependencies
        xor     r14d, r14d              ; reference
.ref:
        xor     eax, eax
        cmp     dword [r15 + AV1D.FrameIsIntra], 0
        jne     .pin
        mov     eax, [r15 + AV1D.ref_frame_idx + r14*4]
        mov     rax, [r15 + AV1D.slot + rax*8]
        test    rax, rax
        jz      .pin
        inc     dword [rax + FR.refcnt]
        mov     edx, [rax + FR.fc]
        cmp     edx, -1
        je      .pin
        xor     ecx, ecx
.dup:
        cmp     ecx, r13d
        jae     .dep
        cmp     [rbx + AV1D.fc_dep + rcx*4], edx
        je      .pin
        inc     ecx
        jmp     .dup
.dep:
        mov     [rbx + AV1D.fc_dep + r13*4], edx
        inc     r13d
.pin:
        mov     [rbx + AV1D.fc_ref + r14*8], rax
        inc     r14d
        cmp     r14d, REFS_PER_FRAME
        jb      .ref
        mov     [rbx + AV1D.fc_ndeps], r13d
        ; a frame with a reference still decoding decodes in two passes
        ; (without screen content tools: av1_dec.inc AV1REC) and pins those
        ; contexts until its GATE: its ENT rows register row dependencies
        xor     eax, eax
        mov     [rbx + AV1D.fc_pinned], eax
        mov     [rbx + AV1D.fc_two], eax
        test    r13d, r13d
        jz      .serial
        cmp     dword [r15 + AV1D.allow_screen_content_tools], 0
        jne     .serial
        mov     dword [rbx + AV1D.fc_two], 1
        mov     dword [rbx + AV1D.fc_pinned], 1
        xor     ecx, ecx
.pin_dep:
        mov     eax, [rbx + AV1D.fc_dep + rcx*4]
        lock inc dword [r15 + AV1D.fc_pins + rax*4]
        inc     ecx
        cmp     ecx, r13d
        jb      .pin_dep
.serial:
        inc     qword [r15 + AV1D.serial]
        mov     rax, [r15 + AV1D.serial]
        mov     [rbx + AV1D.fc_serial], rax
        mov     r14, r15
        mov     r15, rbx
        call    frame_graph
        mov     r15, r14
        mov     rdi, r12
        call    frame_save_state
        mov     rdi, r12
        call    ref_update
        cmp     dword [r15 + AV1D.show_frame], 0
        je      .done
        mov     rdi, r12
        xor     esi, esi
        call    set_output
.done:
        mov     dword [r15 + AV1D.SeenFrameHeader], 0
        bts     dword [r15 + AV1D.fc_busy], ebp
        mov     [r15 + AV1D.ready_fc], ebp
        xor     eax, eax
        jmp     .ret
.eformat:
        mov     eax, AV1_EFORMAT
.ret:
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; G_ROWS kind, first: the tile superblock row nodes of one pass, tile by
; tile, each tile's rows in order: its first row after node [first] and
; after the last row of the slot's previous tile, every other row after the
; row above; arg1 = the row's first MI row (frame_graph's frame).
macro G_ROWS kind, first {
        local .trow, .tcol, .tsb, .tchain, .tnext, .tcol_next, .trow_next, .done
        xor     r13d, r13d              ; TileNum
        xor     ebx, ebx                ; tile row
.trow:
        cmp     ebx, [r15 + AV1D.TileRows]
        jae     .done
        xor     ebp, ebp                ; tile col
.tcol:
        cmp     ebp, [r15 + AV1D.TileCols]
        jae     .trow_next
        mov     ecx, [rsp + FG_SBL]
        mov     r14d, [r15 + AV1D.MiRowStarts + rbx*4]
        shr     r14d, cl                ; superblock row
.tsb:
        mov     ecx, [rsp + FG_SBL]
        mov     eax, [r15 + AV1D.MiRowStarts + rbx*4 + 4]
        mov     edx, 1
        shl     edx, cl
        lea     eax, [rax + rdx - 1]
        shr     eax, cl
        cmp     r14d, eax
        jae     .tcol_next
        mov     edi, kind
        mov     esi, r13d
        call    g_node
        mov     r12d, eax
        mov     edx, r14d
        mov     ecx, [rsp + FG_SBL]
        shl     edx, cl
        shl     rax, 5
        add     rax, [r15 + AV1D.g_nodes]
        mov     [rax + DAG_NODE_ARG1], rdx ; the row's first MI row
        mov     eax, [r15 + AV1D.MiRowStarts + rbx*4]
        shr     eax, cl
        cmp     r14d, eax
        jne     .tchain
        mov     edi, first
        mov     esi, r12d
        call    g_edge
        cmp     r13d, AV1_TILE_SLOTS
        jb      .tnext
        mov     eax, r13d
        and     eax, AV1_TILE_SLOTS - 1
        mov     edi, [rsp + FG_LAST + rax*4]
        mov     esi, r12d
        call    g_edge
        jmp     .tnext
.tchain:
        lea     edi, [r12 - 1]
        mov     esi, r12d
        call    g_edge
.tnext:
        inc     r14d
        jmp     .tsb
.tcol_next:
        mov     eax, r13d
        and     eax, AV1_TILE_SLOTS - 1
        mov     [rsp + FG_LAST + rax*4], r12d
        inc     r13d
        inc     ebp
        jmp     .tcol
.trow_next:
        inc     ebx
        jmp     .trow
.done:
}

; frame_graph (r15 = frame context): its post filter constants
; (av1_post_setup; av1_post_lf_begin when it deblocks;
; av1_post_cdef_prepare; av1_post_lr_jobs - every count is a header value)
; and its graph (av1_dec.inc "frame threading": one pass when fc_ndeps is
; 0, else two), nodes in topological order by stage: SETUP (node 0), MF
; bands, JOIN, then the TILE rows, or the ENT rows, MFS bands, GATE, SAVE
; and the REC rows; LF_V, LF_H, CDEF, STORE, UP, LR, DONE, then SAVE (one
; pass) or RCHK (two), WRAP (the last node).  Successors are laid out by
; node (g_finish).
FG_T0   = 0             ; first TILE / REC row (LF_V's rows)
FG_V0   = 4             ; LF_V(0)
FG_H0   = 8             ; LF_H(0)
FG_C0   = 12            ; CDEF(0)
FG_F0   = 16            ; the last stage before LR of band 0: STORE(0) or LF_H(0)
FG_UP   = 20            ; UP, or -1
FG_B    = 24            ; bands
FG_CB   = 28            ; CDEF bands (0: no CDEF)
FG_SBL  = 32            ; log2 of the superblock size in MI units
FG_NSB  = 36            ; superblock rows
FG_JOIN = 40            ; the first rows' predecessor: JOIN, then GATE
FG_E0   = 44            ; first ENT row
FG_M0   = 48            ; MFS(0)
FG_L0   = 52            ; first LR stripe
FG_LAST = 56            ; u32[AV1_TILE_SLOTS]: last row node of the slot's tile
FG_SIZE = (FG_LAST + AV1_TILE_SLOTS * 4 + 15) and not 15
frame_graph:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        sub     rsp, FG_SIZE
        call    av1_post_setup
        call    av1_post_lf_bands
        test    eax, eax
        jz      .cdef
        call    av1_post_lf_begin
.cdef:
        call    av1_post_cdef_prepare
        mov     [rsp + FG_CB], eax
        call    av1_post_lr_jobs
        mov     eax, [r15 + AV1D.MiRows]
        add     eax, (1 shl AV1_BAND_SHIFT) - 1
        shr     eax, AV1_BAND_SHIFT
        mov     [rsp + FG_B], eax
        mov     ecx, [r15 + AV1D.use_128x128_superblock]
        add     ecx, 4
        mov     [rsp + FG_SBL], ecx
        mov     eax, [r15 + AV1D.MiRows]
        mov     edx, 1
        shl     edx, cl
        lea     eax, [rax + rdx - 1]
        shr     eax, cl
        mov     [rsp + FG_NSB], eax
        xor     eax, eax
        mov     [r15 + AV1D.g_n], eax
        mov     [r15 + AV1D.g_nsucc], eax
        ; SETUP, the MF bands after it, JOIN after them (or SETUP)
        mov     edi, AV1_NODE_SETUP
        xor     esi, esi
        call    g_node
        xor     ebx, ebx
.mf:
        cmp     ebx, [r15 + AV1D.mf_bands]
        jae     .join
        mov     edi, AV1_NODE_MF
        mov     esi, ebx
        call    g_node
        xor     edi, edi
        mov     esi, eax
        call    g_edge
        inc     ebx
        jmp     .mf
.join:
        mov     edi, AV1_NODE_JOIN
        xor     esi, esi
        call    g_node
        mov     [rsp + FG_JOIN], eax
        mov     r12d, eax
        xor     ebx, ebx
        cmp     dword [r15 + AV1D.mf_bands], 0
        je      .join_setup
.join_mf:
        lea     edi, [rbx + 1]
        mov     esi, r12d
        call    g_edge
        inc     ebx
        cmp     ebx, [r15 + AV1D.mf_bands]
        jb      .join_mf
        jmp     .passes
.join_setup:
        xor     edi, edi
        mov     esi, r12d
        call    g_edge
.passes:
        cmp     dword [r15 + AV1D.fc_two], 0
        je      .one_pass
        ; two passes: the ENT rows after JOIN
        mov     eax, [r15 + AV1D.g_n]
        mov     [rsp + FG_E0], eax
        mov     [r15 + AV1D.g_ent0], eax
        G_ROWS  AV1_NODE_ENT, [rsp + FG_JOIN]
        ; MFS(b) after every tile's row holding band b
        mov     eax, [r15 + AV1D.g_n]
        mov     [rsp + FG_M0], eax
        xor     ebx, ebx
.mfs:
        cmp     ebx, [rsp + FG_B]
        jae     .gate
        mov     edi, AV1_NODE_MFS
        mov     esi, ebx
        call    g_node
        mov     r12d, eax
        mov     ecx, [rsp + FG_SBL]
        mov     r13d, ebx
        shl     r13d, AV1_BAND_SHIFT
        shr     r13d, cl                ; its superblock row
        mov     edi, r13d
        call    g_tile_row
        mov     r14d, eax
        xor     ebp, ebp
.mfs_tc:
        cmp     ebp, [r15 + AV1D.TileCols]
        jae     .mfs_next
        mov     edi, r14d
        mov     esi, ebp
        mov     edx, r13d
        mov     ecx, [rsp + FG_SBL]
        mov     r8d, [rsp + FG_E0]
        call    g_tile
        mov     edi, eax
        mov     esi, r12d
        call    g_edge
        inc     ebp
        jmp     .mfs_tc
.mfs_next:
        inc     ebx
        jmp     .mfs
.gate:
        ; GATE after the last ENT row of every tile
        mov     edi, AV1_NODE_GATE
        xor     esi, esi
        call    g_node
        mov     [rsp + FG_JOIN], eax
        xor     ebx, ebx                ; tile row
.gate_tr:
        cmp     ebx, [r15 + AV1D.TileRows]
        jae     .gate_save
        xor     ebp, ebp
.gate_tc:
        cmp     ebp, [r15 + AV1D.TileCols]
        jae     .gate_tr_next
        mov     ecx, [rsp + FG_SBL]
        mov     edx, [r15 + AV1D.MiRowStarts + rbx*4 + 4]
        dec     edx
        shr     edx, cl                 ; the tile's last superblock row
        mov     edi, ebx
        mov     esi, ebp
        mov     r8d, [rsp + FG_E0]
        call    g_tile
        mov     edi, eax
        mov     esi, [rsp + FG_JOIN]
        call    g_edge
        inc     ebp
        jmp     .gate_tc
.gate_tr_next:
        inc     ebx
        jmp     .gate_tr
.gate_save:
        ; SAVE after GATE and every MFS
        mov     edi, AV1_NODE_SAVE
        xor     esi, esi
        call    g_node
        mov     [r15 + AV1D.g_save], eax
        mov     edi, [rsp + FG_JOIN]
        mov     esi, eax
        call    g_edge
        xor     ebx, ebx
.save_mfs:
        mov     edi, [rsp + FG_M0]
        add     edi, ebx
        mov     esi, [r15 + AV1D.g_save]
        call    g_edge
        inc     ebx
        cmp     ebx, [rsp + FG_B]
        jb      .save_mfs
        ; REC(i) after ENT(i) and, inside a tile, REC(i - 1) (in ENT's
        ; order and with its arguments)
        mov     eax, [r15 + AV1D.g_n]
        mov     [rsp + FG_T0], eax
        mov     [r15 + AV1D.g_rec0], eax
        mov     r13d, [rsp + FG_E0]     ; ENT(i)
.rec:
        cmp     r13d, [rsp + FG_M0]     ; the ENT rows end at MFS(0)
        jae     .lfv_stage
        mov     eax, r13d
        shl     rax, 5
        add     rax, [r15 + AV1D.g_nodes]
        mov     ebx, [rax + DAG_NODE_ARG0]
        mov     rbp, [rax + DAG_NODE_ARG1]
        mov     edi, AV1_NODE_REC
        mov     esi, ebx
        call    g_node
        mov     r12d, eax
        shl     rax, 5
        add     rax, [r15 + AV1D.g_nodes]
        mov     [rax + DAG_NODE_ARG1], rbp
        mov     edi, r13d
        mov     esi, r12d
        call    g_edge
        cmp     r13d, [rsp + FG_E0]
        je      .rec_next
        mov     eax, r13d
        dec     eax
        shl     rax, 5
        add     rax, [r15 + AV1D.g_nodes]
        cmp     [rax + DAG_NODE_ARG0], ebx
        jne     .rec_next               ; the tile's first row
        lea     edi, [r12 - 1]
        mov     esi, r12d
        call    g_edge
.rec_next:
        inc     r13d
        jmp     .rec
.one_pass:
        mov     eax, [r15 + AV1D.g_n]
        mov     [rsp + FG_T0], eax
        G_ROWS  AV1_NODE_TILE, [rsp + FG_JOIN]
.lfv_stage:
        ; LF_V(b) after every tile's superblock row holding band b, or the
        ; next row of the tile row when band b ends its superblock row
        mov     eax, [r15 + AV1D.g_n]
        mov     [rsp + FG_V0], eax
        xor     ebx, ebx                ; band
.lfv:
        cmp     ebx, [rsp + FG_B]
        jae     .lfh_stage
        mov     edi, AV1_NODE_LF_V
        mov     esi, ebx
        call    g_node
        mov     r12d, eax
        cmp     dword [r15 + AV1D.fc_two], 0
        je      .lfv_rows
        shl     rax, 5
        add     rax, [r15 + AV1D.g_nodes]
        mov     qword [rax + DAG_NODE_ARG1], 1 ; MFS made the MI saves
.lfv_rows:
        mov     ecx, [rsp + FG_SBL]
        mov     r13d, ebx
        shl     r13d, AV1_BAND_SHIFT
        shr     r13d, cl                ; its superblock row
        mov     edi, r13d
        call    g_tile_row
        mov     r14d, eax
        lea     eax, [rbx + 1]
        shl     eax, AV1_BAND_SHIFT
        shr     eax, cl
        cmp     eax, r13d
        je      .lfv_tiles              ; not the row's last band
        lea     edi, [r13 + 1]
        cmp     edi, [rsp + FG_NSB]
        jae     .lfv_tiles
        call    g_tile_row
        cmp     eax, r14d
        jne     .lfv_tiles
        inc     r13d
.lfv_tiles:
        xor     ebp, ebp
.lfv_tc:
        cmp     ebp, [r15 + AV1D.TileCols]
        jae     .lfv_next
        mov     edi, r14d
        mov     esi, ebp
        mov     edx, r13d
        mov     ecx, [rsp + FG_SBL]
        mov     r8d, [rsp + FG_T0]
        call    g_tile
        mov     edi, eax
        mov     esi, r12d
        call    g_edge
        inc     ebp
        jmp     .lfv_tc
.lfv_next:
        inc     ebx
        jmp     .lfv
.lfh_stage:
        ; LF_H(b) after LF_V(b) and LF_H(b - 1)
        mov     eax, [r15 + AV1D.g_n]
        mov     [rsp + FG_H0], eax
        mov     [rsp + FG_F0], eax
        xor     ebx, ebx
.lfh:
        cmp     ebx, [rsp + FG_B]
        jae     .cdef_stage
        mov     edi, AV1_NODE_LF_H
        mov     esi, ebx
        call    g_node
        mov     r12d, eax
        mov     edi, [rsp + FG_V0]
        add     edi, ebx
        mov     esi, r12d
        call    g_edge
        test    ebx, ebx
        jz      .lfh_next
        lea     edi, [r12 - 1]
        mov     esi, r12d
        call    g_edge
.lfh_next:
        inc     ebx
        jmp     .lfh
.cdef_stage:
        ; CDEF(b) after LF_H(b + 1); STORE(b) after CDEF(b - 1 .. b + 1)
        cmp     dword [rsp + FG_CB], 0
        je      .up_stage
        mov     eax, [r15 + AV1D.g_n]
        mov     [rsp + FG_C0], eax
        xor     ebx, ebx
.cdef_b:
        cmp     ebx, [rsp + FG_B]
        jae     .store_stage
        mov     edi, AV1_NODE_CDEF
        mov     esi, ebx
        call    g_node
        mov     esi, eax
        lea     eax, [rbx + 1]
        mov     ecx, [rsp + FG_B]
        dec     ecx
        cmp     eax, ecx
        cmova   eax, ecx
        mov     edi, [rsp + FG_H0]
        add     edi, eax
        call    g_edge
        inc     ebx
        jmp     .cdef_b
.store_stage:
        mov     eax, [r15 + AV1D.g_n]
        mov     [rsp + FG_F0], eax
        xor     ebx, ebx
.store:
        cmp     ebx, [rsp + FG_B]
        jae     .up_stage
        mov     edi, AV1_NODE_STORE
        mov     esi, ebx
        call    g_node
        mov     r12d, eax
        mov     r13d, [rsp + FG_C0]
        add     r13d, ebx               ; CDEF(b)
        test    ebx, ebx
        jz      .store_mid
        lea     edi, [r13 - 1]
        mov     esi, r12d
        call    g_edge
.store_mid:
        mov     edi, r13d
        mov     esi, r12d
        call    g_edge
        lea     eax, [rbx + 1]
        cmp     eax, [rsp + FG_B]
        jae     .store_next
        lea     edi, [r13 + 1]
        mov     esi, r12d
        call    g_edge
.store_next:
        inc     ebx
        jmp     .store
.up_stage:
        ; UP (superres) after the last stage of every band
        mov     dword [rsp + FG_UP], -1
        cmp     dword [r15 + AV1D.use_superres], 0
        je      .lr_stage
        mov     edi, AV1_NODE_UP
        xor     esi, esi
        call    g_node
        mov     [rsp + FG_UP], eax
        xor     ebx, ebx
.up_b:
        mov     edi, [rsp + FG_F0]
        add     edi, ebx
        mov     esi, [rsp + FG_UP]
        call    g_edge
        inc     ebx
        cmp     ebx, [rsp + FG_B]
        jb      .up_b
.lr_stage:
        ; LR(stripe k of each plane) after UP, or the last stage of bands
        ; k - 1 and k (the stripe's rows, 7.17.1: 64 k - 8 .. 64 k + 55)
        mov     eax, [r15 + AV1D.g_n]
        mov     [rsp + FG_L0], eax
        xor     r13d, r13d              ; job
        xor     r14d, r14d              ; plane
.lr_plane:
        cmp     r14d, 3
        jae     .done_stage
        xor     ebx, ebx                ; stripe
.lr_k:
        cmp     ebx, [r15 + AV1D.lr_jobs + r14*4]
        jae     .lr_plane_next
        mov     edi, AV1_NODE_LR
        mov     esi, r13d
        call    g_node
        mov     r12d, eax
        mov     edi, [rsp + FG_UP]
        cmp     edi, -1
        je      .lr_bands
        mov     esi, r12d
        call    g_edge
        jmp     .lr_next
.lr_bands:
        mov     ebp, [rsp + FG_B]
        dec     ebp
        cmp     ebp, ebx
        cmova   ebp, ebx                ; min(k, B - 1)
        lea     eax, [rbx - 1]
        test    ebx, ebx
        cmovz   eax, ebx                ; max(k - 1, 0)
        cmp     eax, ebp
        je      .lr_last
        mov     edi, [rsp + FG_F0]
        add     edi, eax
        mov     esi, r12d
        call    g_edge
.lr_last:
        mov     edi, [rsp + FG_F0]
        add     edi, ebp
        mov     esi, r12d
        call    g_edge
.lr_next:
        inc     r13d
        inc     ebx
        jmp     .lr_k
.lr_plane_next:
        inc     r14d
        jmp     .lr_plane
.done_stage:
        ; DONE(b) after DONE(b - 1), the last stage of bands b and b + 1
        ; (LF_H(b + 1) changes band b's last rows) or UP, and the stripes b
        ; and b + 1 of every plane (rows 64 b - 8 .. 64 b + 119)
        xor     ebx, ebx                ; band
.done_b:
        cmp     ebx, [rsp + FG_B]
        jae     .tail
        mov     edi, AV1_NODE_DONE
        mov     esi, ebx
        call    g_node
        mov     r12d, eax
        test    ebx, ebx
        jnz     .done_prev
        mov     [r15 + AV1D.g_done0], eax
        jmp     .done_up
.done_prev:
        lea     edi, [r12 - 1]
        mov     esi, r12d
        call    g_edge
.done_up:
        mov     edi, [rsp + FG_UP]
        cmp     edi, -1
        je      .done_fin
        mov     esi, r12d
        call    g_edge
        jmp     .done_lr
.done_fin:
        mov     edi, [rsp + FG_F0]
        add     edi, ebx
        mov     esi, r12d
        call    g_edge
        lea     eax, [rbx + 1]
        cmp     eax, [rsp + FG_B]
        jae     .done_lr
        mov     edi, [rsp + FG_H0]
        add     edi, eax
        mov     esi, r12d
        call    g_edge
.done_lr:
        mov     r13d, [rsp + FG_L0]     ; the plane's first stripe
        xor     r14d, r14d              ; plane
.done_plane:
        xor     ebp, ebp                ; stripe b, then b + 1
.done_k:
        lea     eax, [rbx + rbp]
        cmp     eax, [r15 + AV1D.lr_jobs + r14*4]
        jae     .done_plane_next
        lea     edi, [r13 + rax]
        mov     esi, r12d
        call    g_edge
        inc     ebp
        cmp     ebp, 2
        jb      .done_k
.done_plane_next:
        add     r13d, [r15 + AV1D.lr_jobs + r14*4]
        inc     r14d
        cmp     r14d, 3
        jb      .done_plane
        inc     ebx
        jmp     .done_b
.tail:
        cmp     dword [r15 + AV1D.fc_two], 0
        jne     .rchk
        ; one pass: JOIN checks the references' frames (av1_dec_graph: it
        ; waits for their WRAP), SAVE after every LF_V
        mov     eax, [rsp + FG_JOIN]
        mov     [r15 + AV1D.g_rchk], eax
        mov     edi, AV1_NODE_SAVE
        xor     esi, esi
        call    g_node
        mov     [r15 + AV1D.g_save], eax
        xor     ebx, ebx
.save_b:
        mov     edi, [rsp + FG_V0]
        add     edi, ebx
        mov     esi, [r15 + AV1D.g_save]
        call    g_edge
        inc     ebx
        cmp     ebx, [rsp + FG_B]
        jb      .save_b
        jmp     .finish
.rchk:
        ; two passes: RCHK, a root the references' WRAPs hold (av1_dec_graph)
        mov     edi, AV1_NODE_RCHK
        xor     esi, esi
        call    g_node
        mov     [r15 + AV1D.g_rchk], eax
.finish:
        call    g_finish
        add     rsp, FG_SIZE
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; g_node(edi = kind, esi = arg0) -> eax: a new node of the frame graph
; (arg1 = 0, no edges yet), queued on the frame-priority deque.
g_node:
        mov     eax, [r15 + AV1D.g_n]
        mov     rcx, rax
        shl     rcx, 5
        add     rcx, [r15 + AV1D.g_nodes]
        or      edi, DAG_F_FRAME_PRIO shl 16
        mov     [rcx + DAG_NODE_KIND], edi
        mov     dword [rcx + DAG_NODE_NPRED], 0
        mov     qword [rcx + DAG_NODE_SUCC_OFF], 0
        mov     esi, esi
        mov     [rcx + DAG_NODE_ARG0], rsi
        mov     qword [rcx + DAG_NODE_ARG1], 0
        inc     dword [r15 + AV1D.g_n]
        ret

; g_edge(edi = src node, esi = dst node): dst runs after src.  Clobbers
; rax, rcx, rdx, rdi, rsi.
g_edge:
        mov     eax, [r15 + AV1D.g_nsucc]
        mov     rcx, [r15 + AV1D.g_edges]
        mov     edx, edi
        shl     rdx, 32
        mov     esi, esi
        or      rdx, rsi
        mov     [rcx + rax*8], rdx
        inc     dword [r15 + AV1D.g_nsucc]
        mov     rcx, [r15 + AV1D.g_nodes]
        mov     edi, edi
        shl     rdi, 5
        inc     dword [rcx + rdi + DAG_NODE_NSUCC]
        shl     rsi, 5
        inc     dword [rcx + rsi + DAG_NODE_NPRED]
        ret

; g_finish: WRAP after every node without a successor, then the edge list
; becomes each node's successor range (DAG_NODE_SUCC_OFF / NSUCC, in the
; order the edges were added).
g_finish:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     edi, AV1_NODE_WRAP
        xor     esi, esi
        call    g_node
        mov     r12d, eax               ; WRAP
        xor     ebx, ebx
.sink:
        cmp     ebx, r12d
        jae     .offsets
        mov     eax, ebx
        shl     rax, 5
        add     rax, [r15 + AV1D.g_nodes]
        cmp     dword [rax + DAG_NODE_NSUCC], 0
        jne     .sink_next
        mov     edi, ebx
        mov     esi, r12d
        call    g_edge
.sink_next:
        inc     ebx
        jmp     .sink
.offsets:
        ; SUCC_OFF = the end of each node's range
        mov     rcx, [r15 + AV1D.g_nodes]
        mov     edx, [r15 + AV1D.g_n]
        xor     eax, eax
.off:
        add     eax, [rcx + DAG_NODE_NSUCC]
        mov     [rcx + DAG_NODE_SUCC_OFF], eax
        add     rcx, DAG_NODE_SIZE
        dec     edx
        jnz     .off
        ; the edges from last to first, each one entry down its range
        mov     r8, [r15 + AV1D.g_nodes]
        mov     r9, [r15 + AV1D.g_succ]
        mov     r10, [r15 + AV1D.g_edges]
        mov     edx, [r15 + AV1D.g_nsucc]
.fill:
        test    edx, edx
        jz      .ret
        dec     edx
        mov     rax, [r10 + rdx*8]
        mov     rcx, rax
        shr     rcx, 32
        shl     rcx, 5
        mov     esi, [r8 + rcx + DAG_NODE_SUCC_OFF]
        dec     esi
        mov     [r8 + rcx + DAG_NODE_SUCC_OFF], esi
        mov     [r9 + rsi*4], eax
        jmp     .fill
.ret:
        add     rsp, 8
        pop     r12
        pop     rbx
        ret

; g_tile_row(edi = superblock row, ecx = log2 superblock MI size) -> eax:
; the tile row holding it.  Clobbers edx.
g_tile_row:
        xor     eax, eax
.next:
        lea     edx, [rax + 1]
        cmp     edx, [r15 + AV1D.TileRows]
        jae     .ret
        mov     edx, [r15 + AV1D.MiRowStarts + rax*4 + 4]
        shr     edx, cl
        cmp     edi, edx
        jb      .ret
        inc     eax
        jmp     .next
.ret:
        ret

; g_tile(edi = tile row, esi = tile col, edx = superblock row, ecx = log2
; superblock MI size, r8d = first TILE node) -> eax: the TILE node of that
; row of the tile (frame_graph's order: tile by tile, tile row by tile
; row; the tile rows above hold TileCols * their superblock rows nodes).
; Clobbers rdx, r9, r10.
g_tile:
        mov     eax, [r15 + AV1D.MiRowStarts + rdi*4]
        shr     eax, cl                 ; the tile row's first superblock row
        sub     edx, eax
        mov     r9d, eax
        imul    r9d, [r15 + AV1D.TileCols]
        add     r9d, r8d
        add     r9d, edx
        mov     edx, [r15 + AV1D.MiRowStarts + rdi*4 + 4]
        mov     r10d, 1
        shl     r10d, cl
        lea     edx, [rdx + r10 - 1]
        shr     edx, cl
        sub     edx, eax                ; its superblock rows
        imul    edx, esi
        lea     eax, [r9 + rdx]
        ret

; av1_dec_send(rdi = ctx, rsi = data, rdx = len, rcx = tag) -> eax: parse
; one temporal unit on the submitter.  AV1_JOBS: a frame was submitted to
; frame context av1_dec_ready; the caller takes its graph (av1_dec_graph),
; runs every node (av1_dec_node) once its predecessors ran - and the
; external dependencies av1_dec_graph lists - and calls
; av1_dec_retire on the submitter after the graph completed; meanwhile it
; continues the unit (av1_dec_send_continue).  AV1_WAIT: no frame record,
; frame context or output entry is free; the caller retires a frame or
; takes the finished outputs (av1_dec_frame), then continues.  AV1_OK: the
; unit is parsed.  Every output the unit queues carries the tag
; (AV1_FRAME.tag).  Calls other than av1_dec_node on one context never
; overlap; av1_dec_node calls run concurrently with each other and with
; them.
TU_DRIVER av1_dec_send, 1, 0

; av1_dec_decode(rdi = ctx, rsi = data, rdx = len) -> eax: one temporal unit
; serially: av1_dec_send with tag 0, each frame's nodes in index order on
; its frame context, av1_dec_retire.  A failing frame ends the unit with
; its node's status.  Afterwards av1_dec_frame returns the unit's outputs;
; a caller that takes all of them before the next unit never makes the
; send wait (that would be AV1_ESTATE).
av1_dec_decode:
        push    rbx
        push    r12
        push    r13
        push    r14
        push    r15
        mov     rbx, rdi
        xor     ecx, ecx
        call    av1_dec_send
.frame:
        cmp     eax, AV1_JOBS
        jne     .unit
        mov     r12d, [rbx + AV1D.ready_fc]
        mov     rax, [rbx + AV1D.fc + r12*8]
        mov     r14d, [rax + AV1D.g_n]
        xor     r13d, r13d              ; node
.node:
        mov     rdi, rbx
        mov     esi, r12d
        mov     edx, r13d
        xor     ecx, ecx
        call    av1_dec_node
        mov     r15d, eax
        test    eax, eax
        jnz     .retire
        inc     r13d
        cmp     r13d, r14d
        jb      .node
.retire:
        mov     rdi, rbx
        mov     esi, r12d
        mov     edx, r15d
        call    av1_dec_retire
        mov     eax, r15d
        test    eax, eax
        jnz     .out
        mov     rdi, rbx
        call    av1_dec_send_continue
        jmp     .frame
.unit:
        cmp     eax, AV1_WAIT
        jne     .out
        mov     eax, AV1_ESTATE
.out:
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbx
        ret

; av1_dec_ready(rdi = ctx) -> eax: the frame context of the last AV1_JOBS.
av1_dec_ready:
        mov     eax, [rdi + AV1D.ready_fc]
        ret

; av1_dec_graph_max(rdi = ctx) -> eax: the most nodes of one frame graph
; (after av1_dec_init).
av1_dec_graph_max:
        mov     eax, [rdi + AV1D.g_max]
        ret

; av1_dec_graph_cells(rdi = ctx) -> eax: the most external dependencies of
; one frame graph, av1_dec_graph's and av1_dec_deps' together (the
; executor's continuation cells; after av1_dec_init).
av1_dec_graph_cells:
        mov     eax, [rdi + AV1D.g_cells]
        ret

; av1_dec_deps(rdi = ctx, esi = frame context, edx = ENT node that
; returned AV1_DEPS, rcx = u32** out) -> eax: its REC row's dependencies:
; *out = eax entries {frame context, node of its graph, node of this
; graph} (the REC row after DONE(b) of a reference still decoding, b the
; band of the last reference row the row reads).  The ENT node's caller
; registers each with exec_add_external_dep before the node retires (the
; REC row follows it); the listed contexts' graphs stay unchanged until
; the frame's GATE ran (pinned).  Node context: concurrent with every call
; but av1_dec_retire of this frame context.
av1_dec_deps:
        mov     rax, [rdi + AV1D.fc + rsi*8]
        sub     edx, [rax + AV1D.g_ent0]
        imul    r8d, edx, (AV1_MAX_FC - 1) * 12
        add     r8, [rax + AV1D.g_dep]
        mov     [rcx], r8
        mov     rax, [rax + AV1D.g_ndep]
        mov     eax, [rax + rdx*4]
        ret

; fc_unpin(rdi = ctx, rsi = frame context record): drops the pins the
; frame context holds on the contexts decoding its references, once.
; Clobbers rax, rcx, rdx.
fc_unpin:
        xor     eax, eax
        xchg    [rsi + AV1D.fc_pinned], eax
        test    eax, eax
        jz      .ret
        xor     ecx, ecx
.dep:
        cmp     ecx, [rsi + AV1D.fc_ndeps]
        jae     .ret
        mov     edx, [rsi + AV1D.fc_dep + rcx*4]
        lock dec dword [rdi + AV1D.fc_pins + rdx*4]
        inc     ecx
        jmp     .dep
.ret:
        ret

; av1_dec_graph(rdi = ctx, esi = frame context holding a submitted frame,
; rdx = AV1_GRAPH*) -> eax AV1_OK / AV1_EINVAL: the frame's graph
; (lib/containers/dag.inc nodes, valid until av1_dec_retire; node 0 is
; SETUP, node n - 1 WRAP) and its external dependencies on the graphs of
; the frame contexts that decoded its references at submission: SETUP
; after each one's SAVE, RCHK after each one's WRAP (av1_dec.inc "frame
; threading"; the row dependencies follow from GATE, av1_dec_deps).
av1_dec_graph:
        mov     eax, AV1_EINVAL
        test    rdi, rdi
        jz      .ret
        cmp     dword [rdi + AV1D.magic], AV1D_MAGIC
        jne     .ret
        cmp     esi, AV1_MAX_FC
        jae     .ret
        bt      dword [rdi + AV1D.fc_busy], esi
        jnc     .ret
        mov     r8, [rdi + AV1D.fc + rsi*8]
        mov     rax, [r8 + AV1D.g_nodes]
        mov     [rdx + AV1_GRAPH.nodes], rax
        mov     rax, [r8 + AV1D.g_succ]
        mov     [rdx + AV1_GRAPH.succ], rax
        mov     eax, [r8 + AV1D.g_n]
        mov     [rdx + AV1_GRAPH.n], eax
        mov     eax, [r8 + AV1D.g_nsucc]
        mov     [rdx + AV1_GRAPH.nsucc], eax
        mov     eax, [r8 + AV1D.fc_ndeps]
        add     eax, eax
        mov     [rdx + AV1_GRAPH.ndeps], eax
        xor     ecx, ecx
        lea     r10, [rdx + AV1_GRAPH.deps]
.dep:
        cmp     ecx, [r8 + AV1D.fc_ndeps]
        jae     .ok
        mov     eax, [r8 + AV1D.fc_dep + rcx*4]
        mov     r9, [rdi + AV1D.fc + rax*8]
        mov     [r10], eax
        mov     r11d, [r9 + AV1D.g_save]
        mov     [r10 + 4], r11d
        mov     dword [r10 + 8], 0      ; SETUP
        mov     [r10 + 12], eax
        mov     r11d, [r9 + AV1D.g_n]
        dec     r11d                    ; WRAP
        mov     [r10 + 16], r11d
        mov     r11d, [r8 + AV1D.g_rchk]
        mov     [r10 + 20], r11d
        add     r10, 24
        inc     ecx
        jmp     .dep
.ok:
        xor     eax, eax
.ret:
        ret

; av1_dec_retire(rdi = ctx, esi = frame context, edx = 0 or the status of
; its graph's lowest failing node) -> eax AV1_OK / AV1_EINVAL: on the
; submitter after the frame context's graph completed.  The frame and its
; references drop the context's counts and the context is free.  A failed
; frame stays incomplete with its status: av1_dec_frame reports it, and
; frames depending on it fail in SETUP or REFS.
av1_dec_retire:
        mov     eax, AV1_EINVAL
        test    rdi, rdi
        jz      .ret
        cmp     dword [rdi + AV1D.magic], AV1D_MAGIC
        jne     .ret
        cmp     esi, AV1_MAX_FC
        jae     .ret
        btr     dword [rdi + AV1D.fc_busy], esi
        jnc     .ret
        mov     r8, [rdi + AV1D.fc + rsi*8]
        ; a frame that failed before its GATE still pins
        push    rsi
        push    rdx
        mov     rsi, r8
        call    fc_unpin
        pop     rdx
        pop     rsi
        mov     rax, [r8 + AV1D.cur]
        mov     dword [rax + FR.fc], -1
        test    edx, edx
        jz      .counts
        mov     dword [rax + FR.done], 0
        mov     [rax + FR.status], edx
.counts:
        dec     dword [rax + FR.refcnt]
        xor     ecx, ecx
.ref:
        mov     rax, [r8 + AV1D.fc_ref + rcx*8]
        test    rax, rax
        jz      .next
        dec     dword [rax + FR.refcnt]
.next:
        inc     ecx
        cmp     ecx, REFS_PER_FRAME
        jb      .ref
        xor     eax, eax
.ret:
        ret

; av1_dec_tile_ctx_size(rdi = ctx) -> rax: bytes of one participant context
; for av1_dec_node (after av1_dec_init; 64-byte aligned).
av1_dec_tile_ctx_size:
        ; a tile node's header copy and private regions, then its left
        ; contexts (3 level + 3 dc + seg pred)
        mov     eax, [rdi + AV1D.ctx_rows_bytes]
        add     eax, 63
        and     eax, -64
        imul    eax, eax, 7
        add     rax, AV1D.priv_post
        ; a deblocking or motion field node's header copy and private
        ; regions; a loop restoration node's also its 16 LR rows at the luma
        ; stride after them
        mov     ecx, [rdi + AV1D.plane_w]
        shl     ecx, 5                  ; 16 rows x 2 bytes
        add     rcx, AV1D_SIZE
        cmp     rax, rcx
        cmovb   rax, rcx
        ret

; av1_dec_node(rdi = ctx, esi = frame context, edx = node, rcx = participant
; context of av1_dec_tile_ctx_size bytes, 64-byte aligned, or 0) -> eax
; AV1_OK, AV1_DEPS (a GATE node: av1_dec_deps) or the node's error
; (av1_dec.inc AV1_NODE_*).  With rcx = 0 nodes run on the frame context
; itself, one at a time.  SETUP, JOIN, GATE, UP, DONE, SAVE, RCHK and WRAP
; run on the frame context; CDEF band nodes use the participant context as
; their band record and stores need none, both reading the frame context.
; Deblocking, motion field (MF, MFS) and loop restoration nodes copy the
; frame context's header into the participant context and work there (a
; loop restoration node also uses the LR rows after its AV1D_SIZE bytes);
; each writes only its own rows of the frame-level arrays.  A TILE, ENT or
; REC node works in a participant copy of the frame context's state before
; the private regions, made once per frame and pass (AV1D.part_fc /
; part_serial; every other node kind drops it), with its pass, its own left
; contexts and (TILE, ENT) the tile slot's CDFs and above contexts, ENT and
; REC with the row's records (AV1REC): tiles of one frame run concurrently,
; since each writes only its own MI, CDEF, restoration and sample region
; (and the context_update_tile_id tile alone the saved CDFs), and each row
; only after the tile's previous row.  An ENT node returns AV1_DEPS when
; its REC row has dependencies to register (av1_dec_deps).  SETUP fails
; with AV1_ESTATE when a reference's SAVE did not run (no reference
; decoding: its WRAP), a REC row when a band of a reference it reads is not
; DONE, RCHK (one pass: JOIN) when a reference's WRAP did not run (the
; frame failed).
DN_CTX  = 0             ; the decoder context
DN_NODE = 8             ; the node
DN_PASS = 16            ; a row node's AV1_PASS_*
DN_BLK  = 24            ; a two-pass row's first block record
DN_SIZE = 40
av1_dec_node:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, DN_SIZE
        mov     [rsp + DN_CTX], rdi
        mov     [rsp + DN_NODE], edx
        mov     rbx, [rdi + AV1D.fc + rsi*8]
        mov     r15, rbx
        mov     r14, rcx                ; participant
        mov     eax, edx
        shl     rax, 5
        add     rax, [rbx + AV1D.g_nodes]
        mov     r12d, [rax + DAG_NODE_ARG0]
        mov     r13d, [rax + DAG_NODE_ARG1]
        movzx   ebp, word [rax + DAG_NODE_KIND]
        mov     rdx, rcx
        cmp     ebp, AV1_NODE_REC
        je      .rec
        cmp     ebp, AV1_NODE_TILE
        je      .tile
        cmp     ebp, AV1_NODE_ENT
        je      .ent
        cmp     ebp, AV1_NODE_CDEF
        je      .cdef
        cmp     ebp, AV1_NODE_STORE
        je      .store
        cmp     ebp, AV1_NODE_LF_V
        je      .lf
        cmp     ebp, AV1_NODE_LF_H
        je      .lf_h
        cmp     ebp, AV1_NODE_LR
        je      .lr
        cmp     ebp, AV1_NODE_MF
        je      .mf
        cmp     ebp, AV1_NODE_MFS
        je      .mfs
        cmp     ebp, AV1_NODE_DONE
        je      .done
        cmp     ebp, AV1_NODE_SETUP
        je      .setup
        cmp     ebp, AV1_NODE_GATE
        je      .gate
        cmp     ebp, AV1_NODE_UP
        je      .up
        cmp     ebp, AV1_NODE_SAVE
        je      .save
        cmp     ebp, AV1_NODE_RCHK
        je      .rchk
        cmp     ebp, AV1_NODE_JOIN
        jne     .wrap
        ; one pass: JOIN is the frame's RCHK (av1_dec_graph)
        xor     eax, eax
        mov     ecx, [rsp + DN_NODE]
        cmp     ecx, [rbx + AV1D.g_rchk]
        je      .rchk
        jmp     .out
.wrap:
        mov     rax, [r15 + AV1D.cur]
        mov     dword [rax + FR.done], 1
        xor     eax, eax
        jmp     .out
.rec:
        ; every band of a reference this row reads is final (DONE ran: the
        ; GATE's dependencies held the row until then, unless it failed)
        mov     eax, [rsp + DN_NODE]
        sub     eax, [rbx + AV1D.g_rec0]
        imul    eax, eax, REFS_PER_FRAME * 4
        add     rax, [rbx + AV1D.lp]
        xor     ecx, ecx
.rec_ref:
        mov     edx, [rax + rcx*4]
        test    edx, edx
        jz      .rec_next
        mov     rsi, [rbx + AV1D.fc_ref + rcx*8]
        test    rsi, rsi
        jz      .rec_next
        dec     edx
        shr     edx, 6                  ; the band of the last row read
        mov     edi, [rsi + FR.mi_rows]
        add     edi, (1 shl AV1_BAND_SHIFT) - 1
        shr     edi, AV1_BAND_SHIFT
        dec     edi
        cmp     edx, edi
        cmova   edx, edi
        cmp     [rsi + FR.progress], edx
        jbe     .ref_failed
.rec_next:
        inc     ecx
        cmp     ecx, REFS_PER_FRAME
        jb      .rec_ref
        mov     dword [rsp + DN_PASS], AV1_PASS_RECON
        jmp     .row
.tile:
        mov     dword [rsp + DN_PASS], AV1_PASS_FUSED
        jmp     .row
.ent:
        mov     dword [rsp + DN_PASS], AV1_PASS_ENTROPY
.row:
        mov     eax, [rsp + DN_PASS]
        test    r14, r14
        jz      .row_fc
        mov     r15, r14
        mov     rcx, [rbx + AV1D.fc_serial]
        lea     rcx, [rax + rcx*4]      ; the copy's stamp
        cmp     [r15 + AV1D.part_fc], rbx
        jne     .copy
        cmp     [r15 + AV1D.part_serial], rcx
        je      .run
.copy:
        mov     rdi, r14
        mov     rsi, rbx
        mov     r8, rcx
        mov     ecx, AV1D.priv_hdr / 8
        rep     movsq
        mov     [r15 + AV1D.part_fc], rbx
        mov     [r15 + AV1D.part_serial], r8
        mov     [r15 + AV1D.pass], eax
        ; private left context arrays after the private regions
        lea     rax, [r15 + AV1D.priv_post]
        mov     edx, [rbx + AV1D.ctx_rows_bytes]
        add     edx, 63
        and     edx, -64
        xor     ecx, ecx
.plane:
        mov     [r15 + AV1D.LeftLevelContext + rcx*8], rax
        add     rax, rdx
        mov     [r15 + AV1D.LeftDcContext + rcx*8], rax
        add     rax, rdx
        inc     ecx
        cmp     ecx, 3
        jb      .plane
        mov     [r15 + AV1D.LeftSegPredContext], rax
        jmp     .run
.row_fc:
        mov     [rbx + AV1D.pass], eax  ; on the frame context
.run:
        cmp     dword [rsp + DN_PASS], AV1_PASS_FUSED
        je      .decode
        ; two passes: the row's records (av1_dec.inc AV1REC): units from
        ; MI row * rec_w + MiColStarts[tile col] * sb4
        mov     eax, r12d
        xor     edx, edx
        div     dword [rbx + AV1D.TileCols]
        mov     eax, [rbx + AV1D.MiColStarts + rdx*4]
        mov     ecx, [rbx + AV1D.use_128x128_superblock]
        add     ecx, 4
        shl     eax, cl                 ; c0 * sb4
        mov     ecx, r13d
        imul    ecx, [rbx + AV1D.rec_w]
        add     eax, ecx
        imul    rcx, rax, AV1_REC_BLK_UNIT
        add     rcx, [rbx + AV1D.rec_blk]
        mov     [r15 + AV1D.rec_bp], rcx
        mov     [rsp + DN_BLK], rcx
        imul    rax, rax, AV1_REC_COEF_UNIT
        add     rax, [rbx + AV1D.rec_coef]
        mov     [r15 + AV1D.rec_cp], rax
        mov     eax, [rsp + DN_NODE]
        cmp     dword [rsp + DN_PASS], AV1_PASS_ENTROPY
        je      .ent_run
        sub     eax, [rbx + AV1D.g_rec0]
        mov     rdx, [rbx + AV1D.rec_n]
        mov     eax, [rdx + rax*4]
        add     rcx, rax
        mov     [r15 + AV1D.rec_be], rcx
        jmp     .decode
.ent_run:
        xor     eax, eax
        xor     ecx, ecx
.lp_clear:
        mov     [r15 + AV1D.lp_need + rcx*4], eax
        inc     ecx
        cmp     ecx, REFS_PER_FRAME
        jb      .lp_clear
.decode:
        mov     eax, r12d
        imul    rax, rax, AV1_TILE_REC
        add     rax, [rbx + AV1D.tiles]
        mov     rdi, rax
        mov     esi, r13d
        mov     eax, r12d
        and     eax, AV1_TILE_SLOTS - 1
        imul    eax, eax, AV1TS_SIZE
        add     rax, [rbx + AV1D.ts]
        mov     rdx, rax
        AV1_PROF_CALL AV1_PROF_TILE, av1_decode_sb_row
        cmp     dword [rsp + DN_PASS], AV1_PASS_ENTROPY
        jne     .row_done
        test    eax, eax
        jnz     .row_done
        ; ENT row: the rows its predictions read per reference, its block
        ; records' length, then its REC row's dependencies
        mov     eax, [rsp + DN_NODE]
        sub     eax, [rbx + AV1D.g_ent0]
        mov     r8d, eax                ; the row among the rows
        imul    eax, eax, REFS_PER_FRAME * 4
        add     rax, [rbx + AV1D.lp]
        mov     r9, rax
        xor     ecx, ecx
.lp_store:
        mov     edx, [r15 + AV1D.lp_need + rcx*4]
        mov     [rax + rcx*4], edx
        inc     ecx
        cmp     ecx, REFS_PER_FRAME
        jb      .lp_store
        mov     rcx, [r15 + AV1D.rec_bp]
        sub     rcx, [rsp + DN_BLK]
        mov     rax, [rbx + AV1D.rec_n]
        mov     [rax + r8*4], ecx
        mov     rdi, [rsp + DN_CTX]
        mov     rsi, rbx
        mov     edx, r8d
        mov     ecx, r12d
        mov     r8d, r13d
        call    ent_row_deps
        test    eax, eax
        mov     eax, AV1_DEPS
        jnz     .row_done
        xor     eax, eax
.row_done:
        test    r14, r14
        jnz     .out
        mov     dword [rbx + AV1D.pass], AV1_PASS_FUSED
        jmp     .out
.mfs:
        ; band r12: motion field storage and saved segment ids (after the
        ; band's ENT rows)
        test    r14, r14
        jz      .mfs_run
        mov     r15, r14
        mov     rdi, r14
        mov     rsi, rbx
        mov     ecx, AV1D.priv_hdr / 8
        rep     movsq
.mfs_run:
        mov     edi, r12d
        shl     edi, AV1_BAND_SHIFT
        lea     esi, [rdi + (1 shl AV1_BAND_SHIFT)]
        call    frame_refs_rows
        xor     eax, eax
        jmp     .out
.gate:
        ; every ENT row registered its REC row's dependencies: unpin
        mov     rdi, [rsp + DN_CTX]
        mov     rsi, rbx
        call    fc_unpin
        xor     eax, eax
        jmp     .out
.done:
        mov     rax, [r15 + AV1D.cur]
        lea     ecx, [r12 + 1]
        mov     [rax + FR.progress], ecx
        xor     eax, eax
        jmp     .out
.cdef:
        mov     edi, r12d
        mov     rsi, rdx                ; the band record, or 0
        AV1_PROF_CALL AV1_PROF_CDEF, av1_post_cdef_band
        jmp     .out
.store:
        mov     edi, r12d
        AV1_PROF_CALL AV1_PROF_CDEF, av1_post_cdef_store
        xor     eax, eax
        jmp     .out
.lr:
        xor     esi, esi                ; ctx's own LR rows
        test    rdx, rdx
        jz      .lr_run
        ; the participant gets AV1D's header, its own post filter state and
        ; LR rows after the AV1D_SIZE bytes (av1_dec_tile_ctx_size)
        mov     r15, rdx
        mov     rdi, rdx
        mov     rsi, rbx
        mov     ecx, AV1D.priv_hdr / 8
        rep     movsq
        call    av1_post_setup
        lea     rsi, [r15 + AV1D_SIZE]
.lr_run:
        mov     edi, r12d
        AV1_PROF_CALL AV1_PROF_LR, av1_post_lr_job
        jmp     .out
.mf:
        test    rdx, rdx
        jz      .mf_run
        ; the participant gets AV1D's header (the band's projection scratch
        ; is its own av1_mvpred private region)
        mov     r15, rdx
        mov     rdi, rdx
        mov     rsi, rbx
        mov     ecx, AV1D.priv_hdr / 8
        rep     movsq
.mf_run:
        mov     edi, r12d
        AV1_PROF_CALL AV1_PROF_MF, av1_mf_band
        xor     eax, eax
        jmp     .out
.lf:
        ; band r12: its rows' motion field storage and saved segment ids
        ; (unless MFS made them, arg1 = 1), then its deblocking pass 0 when
        ; the frame deblocks
        call    .lf_part
        test    r13d, r13d
        jnz     .lf_v
        mov     edi, r12d
        shl     edi, AV1_BAND_SHIFT
        lea     esi, [rdi + (1 shl AV1_BAND_SHIFT)]
        call    frame_refs_rows
.lf_v:
        xor     eax, eax
        mov     ecx, [r15 + AV1D.loop_filter_level]
        or      ecx, [r15 + AV1D.loop_filter_level + 4]
        jz      .out
        mov     edi, r12d
        AV1_PROF_CALL AV1_PROF_LF, av1_post_lf_vband
        jmp     .out
.lf_h:
        ; band r12: deblocking pass 1 and the stripe boundary rows below it
        call    .lf_part
        mov     edi, r12d
        AV1_PROF_CALL AV1_PROF_LF, av1_post_lf_hband
        jmp     .out
.lf_part:
        ; rdx: the participant gets the frame context's header and builds
        ; its own post filter state (lf_edge keeps per-edge state there;
        ; the strength record points into it)
        test    rdx, rdx
        jz      .lf_part_ret
        mov     r15, rdx
        mov     rdi, rdx
        mov     rsi, rbx
        mov     ecx, AV1D.priv_hdr / 8
        rep     movsq
        sub     rsp, 8
        call    av1_post_setup
        mov     eax, [r15 + AV1D.loop_filter_level]
        or      eax, [r15 + AV1D.loop_filter_level + 4]
        jz      .lf_part_done
        call    av1_post_lf_begin
.lf_part_done:
        add     rsp, 8
.lf_part_ret:
        ret
.setup:
        ; two passes: every reference's SAVE ran; one pass (no reference
        ; still decoding at submission): every reference's frame is done
        mov     edx, FR.saved
        cmp     dword [r15 + AV1D.fc_ndeps], 0
        jne     .setup_refs
        mov     edx, FR.done
.setup_refs:
        xor     ecx, ecx
.setup_ref:
        mov     rax, [r15 + AV1D.fc_ref + rcx*8]
        test    rax, rax
        jz      .setup_next
        cmp     dword [rax + rdx], 0
        je      .ref_failed
.setup_next:
        inc     ecx
        cmp     ecx, REFS_PER_FRAME
        jb      .setup_ref
        call    frame_setup
        jmp     .out
.rchk:
        ; every reference's WRAP ran (its frame failed otherwise)
        xor     ecx, ecx
.rchk_ref:
        mov     rax, [r15 + AV1D.fc_ref + rcx*8]
        test    rax, rax
        jz      .rchk_next
        cmp     dword [rax + FR.done], 0
        je      .ref_failed
.rchk_next:
        inc     ecx
        cmp     ecx, REFS_PER_FRAME
        jb      .rchk_ref
        xor     eax, eax
        jmp     .out
.ref_failed:
        mov     eax, AV1_ESTATE
        jmp     .out
.up:
        AV1_PROF_CALL AV1_PROF_UPSCALE, av1_post_upscale
        jmp     .out
.save:
        call    frame_save
        xor     eax, eax
.out:
        ; a node other than TILE / ENT / REC leaves the participant without
        ; tile state
        test    r14, r14
        jz      .ret
        cmp     ebp, AV1_NODE_TILE
        je      .ret
        cmp     ebp, AV1_NODE_ENT
        je      .ret
        cmp     ebp, AV1_NODE_REC
        je      .ret
        mov     qword [r14 + AV1D.part_fc], 0
.ret:
        add     rsp, DN_SIZE
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; ent_row_deps(rdi = ctx, rsi = frame context, edx = row (index among the
; ENT rows), ecx = TileNum, r8d = the row's first MI row) -> eax: the REC
; row's dependencies into AV1D.g_dep / g_ndep[row]: for each other frame
; context f decoding a reference the row reads (AV1D.lp), when that
; reference's band b of the last row read is not DONE and above the band
; the tile's earlier REC rows already wait for (AV1TS.dep_band, reset at the
; tile's first row), {f, DONE(b) of f's graph, the REC row}.  A reference
; retired meanwhile (FR.fc = -1) is complete or failed: the REC row checks
; it.  The contexts are pinned (fc_pins), so f's graph is the one decoding
; the reference.
ent_row_deps:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, 8
        mov     [rsp], rdi
        mov     rbx, rsi
        mov     r12d, edx
        mov     eax, ecx
        and     eax, AV1_TILE_SLOTS - 1
        imul    eax, eax, AV1TS_SIZE
        add     rax, [rbx + AV1D.ts]
        mov     rbp, rax                ; slot
        mov     eax, ecx
        xor     edx, edx
        div     dword [rbx + AV1D.TileCols]
        cmp     r8d, [rbx + AV1D.MiRowStarts + rax*4]
        jne     .rows
        xor     ecx, ecx
.reset:
        mov     dword [rbp + AV1TS.dep_band + rcx*4], -1
        inc     ecx
        cmp     ecx, AV1_MAX_FC
        jb      .reset
.rows:
        imul    eax, r12d, (AV1_MAX_FC - 1) * 12
        mov     r14, [rbx + AV1D.g_dep]
        add     r14, rax                ; the row's entries
        imul    eax, r12d, REFS_PER_FRAME * 4
        mov     r15, [rbx + AV1D.lp]
        add     r15, rax                ; the row's reference bounds
        xor     r13d, r13d              ; entries
        xor     r8d, r8d                ; reference
.ref:
        mov     eax, [r15 + r8*4]
        test    eax, eax
        jz      .next
        mov     rsi, [rbx + AV1D.fc_ref + r8*8]
        test    rsi, rsi
        jz      .next
        dec     eax
        shr     eax, 6                  ; band of the last row read
        mov     ecx, [rsi + FR.mi_rows]
        add     ecx, (1 shl AV1_BAND_SHIFT) - 1
        shr     ecx, AV1_BAND_SHIFT
        dec     ecx
        cmp     eax, ecx
        cmova   eax, ecx
        cmp     [rsi + FR.progress], eax
        ja      .next                   ; already DONE
        mov     ecx, [rsi + FR.fc]
        cmp     ecx, -1
        je      .next
        cmp     eax, [rbp + AV1TS.dep_band + rcx*4]
        jle     .next
        mov     [rbp + AV1TS.dep_band + rcx*4], eax
        mov     rdi, [rsp]
        mov     rdi, [rdi + AV1D.fc + rcx*8]
        add     eax, [rdi + AV1D.g_done0]
        lea     r10d, [r13 + r13*2]
        mov     [r14 + r10*4], ecx
        mov     [r14 + r10*4 + 4], eax
        mov     eax, r12d
        add     eax, [rbx + AV1D.g_rec0]
        mov     [r14 + r10*4 + 8], eax
        inc     r13d
.next:
        inc     r8d
        cmp     r8d, REFS_PER_FRAME
        jb      .ref
        mov     rax, [rbx + AV1D.g_ndep]
        mov     [rax + r12*4], r13d
        mov     eax, r13d
        add     rsp, 8
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; av1_frame_begin(rdi = ctx, rsi = data, rdx = len, rcx = u64* tile_off)
; -> eax: encoder entry.  Runs av1_dec_decode's flow over the OBUs of data up
; to the first tile group (sequence header, frame header with acquire_cur,
; CDF init/load, motion field estimation and MI reset, tile group header and
; byte_alignment) and stores in *tile_off the offset from data of the first
; byte after the tile group header (the first tile's data when NumTiles = 1,
; its tile_size_minus_1 otherwise).  Every OBU's obu_size must be final and
; len must cover the whole OBU holding the tile group (the tile bytes are not
; read).  The frame stays open (SeenFrameHeader = 1, TileNum = tg_start)
; until av1_frame_end; on error the frame is released.
TU_DRIVER av1_frame_begin, 1, 1

; av1_frame_abort(rdi = ctx) -> eax: drops the frame opened by
; av1_frame_begin without decode_frame_wrapup (no reference, CDF or output
; change).  AV1_OK also when no frame is open.
av1_frame_abort:
        mov     eax, AV1_EINVAL
        test    rdi, rdi
        jz      .ret
        cmp     dword [rdi + AV1D.magic], AV1D_MAGIC
        jne     .ret
        push    r15
        mov     r15, rdi
        call    release_cur
        mov     dword [r15 + AV1D.SeenFrameHeader], 0
        pop     r15
        xor     eax, eax
.ret:
        ret

; av1_frame_end(rdi = ctx) -> eax: closes the frame opened by
; av1_frame_begin after its tiles were coded and the caller applied the post
; filters (7.4 steps 1-5, av1_post.asm) to AV1D.cur: frame_wrapup.
; AV1_ESTATE without an open frame; on error the frame is released.
av1_frame_end:
        push    rbx
        push    r15
        sub     rsp, 8
        mov     eax, AV1_EINVAL
        test    rdi, rdi
        jz      .ret
        cmp     dword [rdi + AV1D.magic], AV1D_MAGIC
        jne     .ret
        mov     r15, rdi
        mov     eax, AV1_ESTATE
        cmp     dword [r15 + AV1D.SeenFrameHeader], 0
        je      .ret
        cmp     qword [r15 + AV1D.cur], 0
        je      .ret
        call    frame_wrapup
        test    eax, eax
        jz      .ret
        mov     ebx, eax
        call    release_cur
        mov     dword [r15 + AV1D.SeenFrameHeader], 0
        mov     eax, ebx
.ret:
        add     rsp, 8
        pop     r15
        pop     rbx
        ret

; av1_dec_frame(rdi = ctx, rsi = AV1_FRAME*) -> eax: the next output frame
; in output order (7.18 through av1_output_frame) once its frame is retired,
; each once, with the tag of the unit that queued it; AV1_EAGAIN while the
; next output's frame decodes or its unit is still being parsed (after
; AV1_JOBS or AV1_WAIT), AV1_ENOFRAME when none is queued, the
; failure status of a failed frame (its entry is dropped; AV1_ESTATE for
; a frame never decoded).  The described samples stay valid until the next
; av1_dec_frame (the call holds the frame record; film grain is synthesized
; into one scratch plane set per call).
av1_dec_frame:
        push    rbx
        push    r15
        sub     rsp, 8
        test    rdi, rdi
        jz      .einval
        test    rsi, rsi
        jz      .einval
        cmp     dword [rdi + AV1D.magic], AV1D_MAGIC
        jne     .einval
        mov     r15, rdi
        mov     rbx, rsi
        mov     rax, [r15 + AV1D.out]
        test    rax, rax
        jz      .take
        dec     dword [rax + FR.refcnt]
        mov     qword [r15 + AV1D.out], 0
.take:
        mov     eax, AV1_ENOFRAME
        mov     ecx, [r15 + AV1D.out_count]
        test    ecx, ecx
        jz      .ret
        ; the entries of a unit still being parsed wait for its end (mode 0
        ; may still replace its entry)
        mov     eax, AV1_EAGAIN
        cmp     dword [r15 + AV1D.out_open], 0
        je      .head
        cmp     ecx, [r15 + AV1D.out_tu]
        jbe     .ret
.head:
        mov     ecx, [r15 + AV1D.out_head]
        mov     rdx, [r15 + AV1D.out_q + rcx*8]
        mov     eax, AV1_EAGAIN
        cmp     dword [rdx + FR.fc], -1
        jne     .ret
        lea     eax, [rcx + 1]
        and     eax, AV1_OUT_RING - 1
        mov     [r15 + AV1D.out_head], eax
        dec     dword [r15 + AV1D.out_count]
        cmp     dword [rdx + FR.done], 0
        je      .failed
        mov     [r15 + AV1D.out], rdx   ; the entry's count
        mov     eax, [r15 + AV1D.out_q_existing + rcx*4]
        mov     [r15 + AV1D.out_show_existing], eax
        mov     rax, [r15 + AV1D.out_q_tag + rcx*8]
        mov     [r15 + AV1D.out_tag], rax
        shl     ecx, 4
        mov     rax, qword [r15 + AV1D.out_q_seq + rcx]
        mov     qword [r15 + AV1D.out_mono], rax
        mov     rax, qword [r15 + AV1D.out_q_seq + rcx + 8]
        mov     qword [r15 + AV1D.out_range], rax
        mov     rdi, rbx
        AV1_PROF_CALL AV1_PROF_OUTPUT, av1_output_frame
        test    eax, eax
        jnz     .ret
        mov     rcx, [r15 + AV1D.out_tag]
        mov     [rbx + AV1_FRAME.tag], rcx
        jmp     .ret
.failed:
        dec     dword [rdx + FR.refcnt]
        mov     eax, [rdx + FR.status]
        test    eax, eax
        jnz     .ret
        mov     eax, AV1_ESTATE
        jmp     .ret
.einval:
        mov     eax, AV1_EINVAL
.ret:
        add     rsp, 8
        pop     r15
        pop     rbx
        ret

section '.text.hdr' executable

; av1_dec_parse_headers(rdi = ctx, rsi = data, rdx = len) -> eax: the
; temporal unit flow of av1_dec_decode without sample-level processes; the
; header fields of the last frame header stay in the context and the shown
; frames are queued as by av1_dec_decode.  Frames larger than the
; av1_dec_init dimensions are accepted (no frame-sized array is touched).
TU_DRIVER av1_dec_parse_headers, 0, 0

; av1_dec_set_output(rdi = ctx, esi = mode) -> eax: output policy for the
; following temporal units.  0 (the default after av1_dec_init): one frame
; per temporal unit, the last shown one (the highest spatial layer, 7.18.1
; note); 1: every shown frame of operating point 0 in decode order (all
; layers, at most AV1_OUT_QUEUE per temporal unit).  AV1_EINVAL for another
; mode or a bad context.
av1_dec_set_output:
        mov     eax, AV1_EINVAL
        test    rdi, rdi
        jz      .ret
        cmp     dword [rdi + AV1D.magic], AV1D_MAGIC
        jne     .ret
        cmp     esi, 1
        ja      .ret
        mov     [rdi + AV1D.out_mode], esi
        xor     eax, eax
.ret:
        ret

; av1_dec_peak_size(rdi = ctx, rsi = u32[2]) -> eax: the largest
; UpscaledWidth ([0]) and FrameHeight ([1]) of the frame headers parsed since
; av1_dec_init (each maximised separately), by av1_dec_decode or
; av1_dec_parse_headers; AV1_ENOFRAME (zeros stored) before any frame header,
; AV1_EINVAL for a bad context or null output.
if defined AV1_STAGE_PROFILE
; av1_dec_set_profile(rdi = ctx, rsi = u64[AV1_PROF_STAGES] or 0): host-only
; stage profile sink of AV1_STAGE_PROFILE builds (tests/av1_speed --stages).
av1_dec_set_profile:
        mov     [rdi + AV1D.prof], rsi
        ret
end if

av1_dec_peak_size:
        mov     eax, AV1_EINVAL
        test    rdi, rdi
        jz      .ret
        test    rsi, rsi
        jz      .ret
        cmp     dword [rdi + AV1D.magic], AV1D_MAGIC
        jne     .ret
        mov     eax, [rdi + AV1D.peak_w]
        mov     [rsi], eax
        mov     ecx, [rdi + AV1D.peak_h]
        mov     [rsi + 4], ecx
        test    eax, eax
        mov     eax, AV1_OK
        jnz     .ret
        mov     eax, AV1_ENOFRAME
.ret:
        ret

if defined BOOT_DIAGNOSTICS
; ======================================================= video_self_test
; video_self_test(rdi = workspace, 64-byte aligned, of
; video_self_test_workspace_bytes(), esi = AV1_SIMD_* flags of every decoder
; and encoder context it creates) -> eax = 0, or the first failing id:
;   1       workspace not 64-byte aligned
;   1s      (s = 1, 2) conformance stream s: 1 decoder sizing/init,
;           2 IVF framing or av1_dec_decode, 3 av1_dec_frame or an unexpected
;           frame format, 4 frame MD5 differs from the libaom list, 5 frame
;           count differs
;   31-36   encoder round trip: 31 av1_enc_init, 32 av1_enc_frame,
;           33 av1_dec_init, 34 av1_dec_decode, 35 av1_dec_frame, 36 decoded
;           frame differs from the encoder's reconstruction
; Stream 1 is av1-1-b8-01-size-16x16 (8-bit 4:2:0, a key and an inter frame),
; stream 2 av1-1-b10-00-quantizer-63 (10-bit 640x360, two frames), both from
; assets/spec/av1-conformance with libaom's per-frame MD5 (i420 layout: Y, U,
; V rows; u8 samples at BitDepth 8, little-endian u16 at 10).  The round trip
; encodes one 32x32 8-bit frame with every encoder tool flag and requires a
; fresh decoder to output exactly the encoder's reconstruction.  The caller
; owns the workspace; nothing is retained.

extrn md5_init
extrn md5_update
extrn md5_final
extrn av1_enc_work_size
extrn av1_enc_init
extrn av1_enc_frame

public video_self_test
public video_self_test_workspace_bytes

; workspace: scratch records, then the codec work areas at VS_WORK
VS_MD5          = 0                     ; MD5 context (md5.inc, 88 bytes)
VS_DIGEST       = 96
VS_SIMD         = 120                   ; u32 AV1_SIMD_* flags
VS_FRAME        = 128                   ; AV1_FRAME
VS_RECON        = 256                   ; AV1_FRAME
VS_OUT          = 384                   ; AV1_ENC_OUT of the encoded unit
VS_ROW          = 512                   ; u8 row of an 8-bit frame
VS_ROW_BYTES    = 3584
VS_WORK         = 4096
VST_MAX_W       = 640                   ; largest embedded stream
VST_MAX_H       = 360
VST_RT_DIM      = 32                    ; round-trip frame size
VST_SRC_Y       = VST_RT_DIM * VST_RT_DIM * 2
VST_SRC_C       = (VST_RT_DIM / 2) * (VST_RT_DIM / 2) * 2
VST_SRC_BYTES   = VST_SRC_Y + 2 * VST_SRC_C
VST_STREAM_CAP  = 16384

section '.rodata' align 64
vst_ivf1:
        file    'assets/spec/av1-conformance/av1-1-b8-01-size-16x16.ivf'
vst_ivf1_bytes = $ - vst_ivf1
vst_ivf2:
        file    'assets/spec/av1-conformance/av1-1-b10-00-quantizer-63.ivf'
vst_ivf2_bytes = $ - vst_ivf2
align 4
vst_md5_1:
        dd      2
        db      0x63, 0x53, 0xb2, 0x45, 0xc3, 0x05, 0xa5, 0xf4, 0xf2, 0x84, 0x5e, 0xe7, 0xad, 0x2b, 0x12, 0x8b
        db      0xf4, 0xb0, 0x07, 0x8d, 0xfb, 0xc8, 0xb5, 0x81, 0xfa, 0x95, 0x9d, 0x45, 0x12, 0xb9, 0x94, 0x0a
vst_md5_2:
        dd      2
        db      0x9e, 0x97, 0x89, 0x27, 0x2a, 0x15, 0x93, 0xc4, 0x4c, 0x88, 0x4c, 0xc2, 0xce, 0xa5, 0x8c, 0x39
        db      0x2b, 0x4d, 0x2f, 0x99, 0xe5, 0xbb, 0x89, 0xc9, 0x2f, 0x9b, 0xe2, 0x55, 0xe8, 0x6c, 0xe5, 0xea
align 4
vst_enc_params:                         ; AV1_ENC_PARAMS
        dd      VST_RT_DIM, VST_RT_DIM, 8, 0, 100, 0, AV1_ENC_FLAGS_ALL, 0

section '.text' executable

; video_self_test_workspace_bytes() -> rax: VS_WORK plus the larger of the
; decoder for the largest embedded stream and the round trip's encoder,
; decoder, source planes and stream buffer.
video_self_test_workspace_bytes:
        push    rbx
        push    r12
        sub     rsp, 8
        mov     edi, VST_MAX_W
        mov     esi, VST_MAX_H
        mov     edx, 1
        call    av1_dec_work_size
        mov     rbx, rax
        call    vst_rt_sizes
        add     rax, rdx
        add     rax, VST_SRC_BYTES + VST_STREAM_CAP
        cmp     rbx, rax
        cmovb   rbx, rax
        lea     rax, [rbx + VS_WORK]
        add     rsp, 8
        pop     r12
        pop     rbx
        ret

; vst_rt_sizes() -> rax = encoder work bytes, rdx = 32x32 decoder work
; bytes, each rounded up to 64.
vst_rt_sizes:
        push    rbx
        lea     rdi, [vst_enc_params]
        call    av1_enc_work_size
        add     rax, 63
        and     rax, -64
        mov     rbx, rax
        mov     edi, VST_RT_DIM
        mov     esi, VST_RT_DIM
        mov     edx, 1
        call    av1_dec_work_size
        lea     rdx, [rax + 63]
        and     rdx, -64
        mov     rax, rbx
        pop     rbx
        ret

video_self_test:
        push    rbx
        mov     rbx, rdi
        mov     eax, 1
        test    edi, 63
        jnz     .ret
        mov     [rbx + VS_SIMD], esi
        mov     rdi, rbx
        lea     rsi, [vst_ivf1]
        mov     edx, vst_ivf1_bytes
        mov     ecx, 16
        mov     r8d, 16
        lea     r9, [vst_md5_1]
        call    vst_stream
        test    eax, eax
        jz      .s2
        add     eax, 10
        jmp     .ret
.s2:
        mov     rdi, rbx
        lea     rsi, [vst_ivf2]
        mov     edx, vst_ivf2_bytes
        mov     ecx, VST_MAX_W
        mov     r8d, VST_MAX_H
        lea     r9, [vst_md5_2]
        call    vst_stream
        test    eax, eax
        jz      .rt
        add     eax, 20
        jmp     .ret
.rt:
        mov     rdi, rbx
        call    vst_roundtrip
.ret:
        pop     rbx
        ret

; vst_stream(rdi = workspace, rsi = IVF data, rdx = IVF bytes, ecx = max_w,
; r8d = max_h, r9 = expected list: dd count, count x 16-byte MD5) -> eax 0
; or the step id 1-5 of video_self_test.  Every IVF frame is one temporal
; unit; every output frame of av1_dec_frame is hashed in decode order.
vst_stream:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, 8
        mov     rbx, rdi
        lea     r14, [rsi + rdx]        ; end of the IVF data
        movzx   eax, word [rsi + 6]     ; IVF header bytes
        lea     r13, [rsi + rax]        ; first frame header
        mov     r15, r9
        mov     r12d, ecx
        mov     ebp, r8d
        mov     edi, r12d
        mov     esi, ebp
        mov     edx, 1
        call    av1_dec_work_size
        test    rax, rax
        jz      .e1
        lea     rdi, [rbx + VS_WORK]
        mov     rsi, rax
        mov     edx, r12d
        mov     ecx, ebp
        mov     r8d, 1
        mov     r9d, [rbx + VS_SIMD]
        call    av1_dec_init
        test    eax, eax
        jnz     .e1
        lea     rbp, [rbx + VS_WORK]    ; decoder context
        xor     r12d, r12d              ; frames checked
.tu:
        cmp     r13, r14
        je      .end
        lea     rax, [r13 + 12]
        cmp     rax, r14
        ja      .e2
        mov     edx, [r13]              ; IVF frame size
        lea     rsi, [r13 + 12]
        lea     r13, [rsi + rdx]
        cmp     r13, r14
        ja      .e2
        mov     rdi, rbp
        call    av1_dec_decode
        test    eax, eax
        jnz     .e2
.frame:
        mov     rdi, rbp
        lea     rsi, [rbx + VS_FRAME]
        call    av1_dec_frame
        cmp     eax, AV1_ENOFRAME
        je      .tu
        test    eax, eax
        jnz     .e3
        cmp     r12d, [r15]
        jae     .e5
        mov     rdi, rbx
        call    vst_frame_md5
        test    eax, eax
        jnz     .e3
        mov     eax, r12d
        shl     eax, 4
        lea     rsi, [r15 + 4 + rax]
        lea     rdi, [rbx + VS_DIGEST]
        mov     ecx, 16
        repe    cmpsb
        jne     .e4
        inc     r12d
        jmp     .frame
.end:
        xor     eax, eax
        cmp     r12d, [r15]
        je      .ret
        mov     eax, 5
        jmp     .ret
.e1:
        mov     eax, 1
        jmp     .ret
.e2:
        mov     eax, 2
        jmp     .ret
.e3:
        mov     eax, 3
        jmp     .ret
.e4:
        mov     eax, 4
        jmp     .ret
.e5:
        mov     eax, 5
.ret:
        add     rsp, 8
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; vst_frame_md5(rdi = workspace) -> eax 0 / 1: MD5 of the AV1_FRAME at
; VS_FRAME in libaom's i420 layout into VS_DIGEST.  1 for a frame outside
; the embedded set's format (monochrome, BitDepth other than 8/10, an 8-bit
; row wider than VS_ROW_BYTES).
vst_frame_md5:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, 8
        mov     rbx, rdi
        cmp     dword [rbx + VS_FRAME + AV1_FRAME.mono_chrome], 0
        jne     .bad
        mov     eax, [rbx + VS_FRAME + AV1_FRAME.bit_depth]
        cmp     eax, 8
        je      .depth_ok
        cmp     eax, 10
        jne     .bad
.depth_ok:
        lea     rdi, [rbx + VS_MD5]
        call    md5_init
        xor     r12d, r12d              ; plane
.plane:
        mov     r13, [rbx + VS_FRAME + AV1_FRAME.y + r12 * 8]
        mov     r15d, [rbx + VS_FRAME + AV1_FRAME.width]
        mov     r14d, [rbx + VS_FRAME + AV1_FRAME.height]
        mov     ebp, [rbx + VS_FRAME + AV1_FRAME.stride_y]
        test    r12d, r12d
        jz      .rows
        mov     ecx, [rbx + VS_FRAME + AV1_FRAME.subsampling_x]
        add     r15d, ecx
        shr     r15d, cl
        mov     ecx, [rbx + VS_FRAME + AV1_FRAME.subsampling_y]
        add     r14d, ecx
        shr     r14d, cl
        mov     ebp, [rbx + VS_FRAME + AV1_FRAME.stride_uv]
.rows:
        cmp     dword [rbx + VS_FRAME + AV1_FRAME.bit_depth], 8
        jne     .row16
        cmp     r15d, VS_ROW_BYTES
        ja      .bad
.row8:
        lea     rdi, [rbx + VS_ROW]
        mov     rsi, r13
        mov     ecx, r15d
.pack:
        mov     ax, [rsi]
        mov     [rdi], al
        add     rsi, 2
        inc     rdi
        dec     ecx
        jnz     .pack
        lea     rdi, [rbx + VS_MD5]
        lea     rsi, [rbx + VS_ROW]
        mov     edx, r15d
        call    md5_update
        add     r13, rbp
        dec     r14d
        jnz     .row8
        jmp     .next_plane
.row16:
        lea     rdi, [rbx + VS_MD5]
        mov     rsi, r13
        lea     edx, [r15 + r15]
        call    md5_update
        add     r13, rbp
        dec     r14d
        jnz     .row16
.next_plane:
        inc     r12d
        cmp     r12d, 3
        jb      .plane
        lea     rdi, [rbx + VS_MD5]
        lea     rsi, [rbx + VS_DIGEST]
        call    md5_final
        xor     eax, eax
        jmp     .ret
.bad:
        mov     eax, 1
.ret:
        add     rsp, 8
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret

; vst_roundtrip(rdi = workspace) -> eax 0 or 31-36 (video_self_test).
; Source: Y = (7i xor 13j) & 255, U = (9i + 5j) & 255, V = (3i xor 11j) &
; 255 for row i, column j: texture in every plane, so prediction, residual
; and filter decisions all carry data.
vst_roundtrip:
        push    rbx
        push    rbp
        push    r12
        push    r13
        push    r14
        push    r15
        sub     rsp, 8
        mov     rbx, rdi
        call    vst_rt_sizes
        lea     r12, [rbx + VS_WORK]    ; encoder
        lea     r13, [r12 + rax]        ; decoder
        mov     r15, rax                ; encoder bytes
        mov     rbp, rdx                ; decoder bytes
        lea     r14, [r13 + rdx]        ; source planes, then the stream
        ; source planes and descriptor
        mov     rdi, r14
        xor     ecx, ecx                ; i
.y_row:
        xor     edx, edx                ; j
.y_col:
        imul    eax, ecx, 7
        imul    r8d, edx, 13
        xor     eax, r8d
        movzx   eax, al
        mov     [rdi], ax
        add     rdi, 2
        inc     edx
        cmp     edx, VST_RT_DIM
        jb      .y_col
        inc     ecx
        cmp     ecx, VST_RT_DIM
        jb      .y_row
        xor     ecx, ecx
.u_row:
        xor     edx, edx
.u_col:
        imul    eax, ecx, 9
        lea     r8d, [rdx + rdx * 4]
        add     eax, r8d
        movzx   eax, al
        mov     [rdi], ax
        imul    eax, ecx, 3
        imul    r8d, edx, 11
        xor     eax, r8d
        movzx   eax, al
        mov     [rdi + VST_SRC_C], ax
        add     rdi, 2
        inc     edx
        cmp     edx, VST_RT_DIM / 2
        jb      .u_col
        inc     ecx
        cmp     ecx, VST_RT_DIM / 2
        jb      .u_row
        lea     rdi, [rbx + VS_FRAME]
        xor     eax, eax
        mov     ecx, AV1_FRAME_SIZE
        rep     stosb
        mov     [rbx + VS_FRAME + AV1_FRAME.y], r14
        lea     rax, [r14 + VST_SRC_Y]
        mov     [rbx + VS_FRAME + AV1_FRAME.u], rax
        add     rax, VST_SRC_C
        mov     [rbx + VS_FRAME + AV1_FRAME.v], rax
        mov     dword [rbx + VS_FRAME + AV1_FRAME.stride_y], VST_RT_DIM * 2
        mov     dword [rbx + VS_FRAME + AV1_FRAME.stride_uv], VST_RT_DIM
        mov     eax, VST_RT_DIM
        mov     [rbx + VS_FRAME + AV1_FRAME.width], eax
        mov     [rbx + VS_FRAME + AV1_FRAME.height], eax
        mov     [rbx + VS_FRAME + AV1_FRAME.render_width], eax
        mov     [rbx + VS_FRAME + AV1_FRAME.render_height], eax
        mov     dword [rbx + VS_FRAME + AV1_FRAME.bit_depth], 8
        mov     dword [rbx + VS_FRAME + AV1_FRAME.subsampling_x], 1
        mov     dword [rbx + VS_FRAME + AV1_FRAME.subsampling_y], 1
        ; encode
        mov     rdi, r12
        mov     rsi, r15
        lea     rdx, [vst_enc_params]
        mov     ecx, [rbx + VS_SIMD]
        call    av1_enc_init
        test    eax, eax
        mov     eax, 31
        jnz     .ret
        mov     rdi, r12
        lea     rsi, [rbx + VS_FRAME]
        lea     rdx, [r14 + VST_SRC_BYTES]
        mov     ecx, VST_STREAM_CAP
        lea     r8, [rbx + VS_OUT]
        lea     r9, [rbx + VS_RECON]
        call    av1_enc_frame
        test    eax, eax
        mov     eax, 32
        jnz     .ret
        ; decode with a fresh decoder
        mov     rdi, r13
        mov     rsi, rbp
        mov     edx, VST_RT_DIM
        mov     ecx, VST_RT_DIM
        mov     r8d, 1
        mov     r9d, [rbx + VS_SIMD]
        call    av1_dec_init
        test    eax, eax
        mov     eax, 33
        jnz     .ret
        mov     rdi, r13
        mov     rsi, [rbx + VS_OUT + AV1_ENC_OUT.data]
        mov     rdx, [rbx + VS_OUT + AV1_ENC_OUT.len]
        call    av1_dec_decode
        test    eax, eax
        mov     eax, 34
        jnz     .ret
        mov     rdi, r13
        lea     rsi, [rbx + VS_FRAME]
        call    av1_dec_frame
        test    eax, eax
        mov     eax, 35
        jnz     .ret
        ; decoded frame == reconstruction
        mov     eax, 36
        mov     ecx, [rbx + VS_FRAME + AV1_FRAME.width]
        cmp     ecx, [rbx + VS_RECON + AV1_FRAME.width]
        jne     .ret
        mov     ecx, [rbx + VS_FRAME + AV1_FRAME.height]
        cmp     ecx, [rbx + VS_RECON + AV1_FRAME.height]
        jne     .ret
        mov     ecx, [rbx + VS_FRAME + AV1_FRAME.bit_depth]
        cmp     ecx, [rbx + VS_RECON + AV1_FRAME.bit_depth]
        jne     .ret
        xor     r12d, r12d              ; plane
.cmp_plane:
        mov     r13, [rbx + VS_FRAME + AV1_FRAME.y + r12 * 8]
        mov     r14, [rbx + VS_RECON + AV1_FRAME.y + r12 * 8]
        mov     r15d, VST_RT_DIM        ; samples per row and rows
        mov     ebp, [rbx + VS_FRAME + AV1_FRAME.stride_y]
        mov     r8d, [rbx + VS_RECON + AV1_FRAME.stride_y]
        test    r12d, r12d
        jz      .cmp_rows
        mov     r15d, VST_RT_DIM / 2
        mov     ebp, [rbx + VS_FRAME + AV1_FRAME.stride_uv]
        mov     r8d, [rbx + VS_RECON + AV1_FRAME.stride_uv]
.cmp_rows:
        mov     [rsp], r8
        mov     r9d, r15d               ; rows
.cmp_row:
        mov     rsi, r13
        mov     rdi, r14
        mov     ecx, r15d
        repe    cmpsw
        mov     eax, 36
        jne     .ret
        add     r13, rbp
        add     r14, [rsp]
        dec     r9d
        jnz     .cmp_row
        inc     r12d
        cmp     r12d, 3
        jb      .cmp_plane
        xor     eax, eax
.ret:
        add     rsp, 8
        pop     r15
        pop     r14
        pop     r13
        pop     r12
        pop     rbp
        pop     rbx
        ret
end if
