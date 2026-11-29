; media_cmds_test.asm - host probe for the media command module.
;
; Phase 1 runs app_media_self_test (pure conversions and metadata paths).
; Phase 2 builds an in-memory FLAC stream with flac_encode, serves it through
; inert filesystem stubs, and runs app_media_analyze on it.
; Phase 3 writes the AV1 sample with app_media_video_sample, then runs
; app_media_videoinfo and app_media_video_export to an RGBA PNG; a 10-bit
; monochrome conformance stream (IVF frames joined into a low-overhead OBU
; stream) checks the presentation conversion; heap refusal must surface as
; MEDIA_E_NOMEM.  Phase 4 does the same for AV2 Annex B conformance streams
; (10-bit 4:2:0 and monochrome): codec identification, the exported planes
; against an independent av2_dec_* decode of the first output frame, heap
; refusal, a header outside Main_420_10_IP0 (MEDIA_E_VIDEO_FORMAT) and a
; stream without its leading temporal delimiter (MEDIA_E_PROBE), then writes
; the AV2 sample with app_media_video_sample_av2 and inspects and exports
; it.  The TLSF
; test double (tests/host_tlsf.o) verifies that every codec work area is
; released.
;
; Exit status 0 means every check passed; otherwise the failing id.

format ELF64
use64

include '../apps/media_cmds.inc'
include '../lib/media/av2_dec.inc'
extrn app_media_self_test
extrn app_media_record_flac
extrn app_media_analyze
extrn app_media_videoinfo
extrn app_media_video_sample
extrn app_media_video_sample_av2
extrn app_media_video_export
extrn flac_encode
extrn host_tlsf_live
extrn host_tlsf_fail
extrn av2_dec_work_size
extrn av2_dec_init
extrn av2_dec_decode
extrn av2_dec_frame
extrn yuv420u16_to_bgrx

public _start

public fs_find
public fs_stat
public fs_read
public fs_replace
public fs_create
public ui_fs_op

public snd_capture_ready
public snd_capture_read
public audio_capture_open
public audio_capture_stop

public time_now_ns
public cpu_caps
public time_sleep_ns

FRAMES       = 4096
FLAC_CAP     = 65536
IN_CAP       = 1048576
PCM_SLOTS    = FRAMES * 2
SCRATCH_CAP  = MEDIA_ANALYZE_SCRATCH_BYTES
VID_W        = MEDIA_SAMPLE_DIM
VID_H        = MEDIA_SAMPLE_DIM
MONO_W       = 320              ; av1-1-b10-24-monochrome
MONO_H       = 180
VID_STREAM_CAP = 1048576
VID_WORK_CAP = 2097152
RGBA_CAP     = MONO_W * MONO_H * 4
OUT_CAP      = 262144
AV2_W        = 64               ; intra_64x64_10b
AV2_H        = 64
AV2_SEQ_PAYLOAD = 4             ; first payload byte of its sequence header
AV2_MONO_W   = 176              ; mono_176x144_10b
AV2_MONO_H   = 144
AV2_REF_WORK_CAP = 23068672     ; av2_dec_work_size(64, 64) + alignment

section '.text' executable
_start:
    cld
    call detect_avx2
    call app_media_self_test
    test eax, eax
    jnz .exit

    ; ---------------------------------------------------- FLAC fixture ----
    xor ebx, ebx
.gen_pcm:
    imul eax, ebx, 97
    and eax, 0xFFFF
    sub eax, 32768
    mov [pcm_s16 + rbx * 4], ax
    add eax, 1000
    mov [pcm_s16 + rbx * 4 + 2], ax
    inc ebx
    cmp ebx, FRAMES
    jb .gen_pcm

    sub rsp, 32
    lea rax, [flac_written]
    mov [rsp + 0], rax
    mov qword [rsp + 8], MEDIA_FLAC_BLOCK
    lea rdi, [pcm_s16]
    mov esi, FRAMES
    mov edx, 2
    mov ecx, 48000
    lea r8, [flac_buf]
    mov r9d, FLAC_CAP
    call flac_encode
    add rsp, 32
    test eax, eax
    jnz .e10
    cmp qword [flac_written], 0
    je .e10
    lea rax, [flac_buf]
    mov [fs_cur_buf], rax
    mov rax, [flac_written]
    mov [fs_cur_len], rax

    ; ------------------------------------------------------- analyze ---- 
    sub rsp, 32
    mov qword [rsp + 0], SCRATCH_CAP
    lea rax, [ana_res]
    mov [rsp + 8], rax
    lea rdi, [path_flac]
    lea rsi, [in_buf]
    mov edx, IN_CAP
    lea rcx, [pcm_slots]
    mov r8d, PCM_SLOTS
    lea r9, [scratch]
    call app_media_analyze
    add rsp, 32
    test eax, eax
    jnz .e11
    cmp dword [ana_res + MAN_CHANNELS], 2
    jne .e11
    cmp dword [ana_res + MAN_RATE], 48000
    jne .e11
    cmp dword [ana_res + MAN_BPS], 16
    jne .e11
    cmp qword [ana_res + MAN_FRAMES], FRAMES
    jne .e11
    cmp qword [ana_res + MAN_DURATION_MS], 85
    jne .e11
    cmp dword [ana_res + MAN_STFT_FRAMES], 0
    jbe .e11
    cmp dword [fs_read_calls], 0
    je .e19
    ; A failing fs_read must surface as an analyze error, not a result.
    mov byte [fs_fail_read], 1
    sub rsp, 32
    mov qword [rsp + 0], SCRATCH_CAP
    lea rax, [ana_res]
    mov [rsp + 8], rax
    lea rdi, [path_flac]
    lea rsi, [in_buf]
    mov edx, IN_CAP
    lea rcx, [pcm_slots]
    mov r8d, PCM_SLOTS
    lea r9, [scratch]
    call app_media_analyze
    add rsp, 32
    mov byte [fs_fail_read], 0
    test eax, eax
    jz .e18

    ; ------------------------------------------------ record no device ---
    lea rdi, [path_flac]
    mov esi, 64
    lea rdx, [pcm_s16]
    mov ecx, 128
    lea r8, [flac_buf]
    mov r9d, FLAC_CAP
    sub rsp, 32
    lea rax, [rec_res]
    mov [rsp + 0], rax
    mov qword [rsp + 8], 100
    call app_media_record_flac
    add rsp, 32
    cmp eax, MEDIA_E_CAPTURE
    jne .e17

    ; --------------------------------------------------- video sample ---
    lea rdi, [path_vid]
    lea rsi, [vid_written]
    call app_media_video_sample
    test eax, eax
    jnz .e13
    mov rcx, [vid_written]
    test rcx, rcx
    jz .e13
    cmp rcx, [fs_out_len]
    jne .e13
    cmp qword [host_tlsf_live], 0
    jne .e13
    lea rsi, [fs_out_buf]
    lea rdi, [vid_stream]
    rep movsb
    lea rax, [vid_stream]
    mov [fs_cur_buf], rax
    mov rax, [vid_written]
    mov [fs_cur_len], rax

    ; ------------------------------------------------------ videoinfo ---
    lea rdi, [path_vid]
    lea rsi, [in_buf]
    mov edx, IN_CAP
    lea rcx, [vinfo_res]
    call app_media_videoinfo
    test eax, eax
    jnz .e14
    cmp dword [vinfo_res + MVI_KIND], MVI_KIND_AV1
    jne .e14
    cmp dword [vinfo_res + MVI_WIDTH], VID_W
    jne .e14
    cmp dword [vinfo_res + MVI_HEIGHT], VID_H
    jne .e14
    cmp dword [vinfo_res + MVI_BITDEPTH], 8
    jne .e14
    cmp dword [vinfo_res + MVI_FORMAT], MVI_FMT_420
    jne .e14
    cmp dword [vinfo_res + MVI_PROFILE], 0
    jne .e14
    mov eax, [vid_written]
    cmp [vinfo_res + MVI_FILE_BYTES], eax
    jne .e14

    ; ------------------------------------------- export to RGBA PNG ---
    lea rax, [in_buf]
    mov [vid_io + MVIO_IN_BUF], rax
    mov qword [vid_io + MVIO_IN_CAP], IN_CAP
    lea rax, [rgba_buf]
    mov [vid_io + MVIO_RGBA_BUF], rax
    mov qword [vid_io + MVIO_RGBA_CAP], RGBA_CAP
    lea rax, [out_buf]
    mov [vid_io + MVIO_OUT_BUF], rax
    mov qword [vid_io + MVIO_OUT_CAP], OUT_CAP
    lea rax, [vid_work]
    mov [vid_io + MVIO_WORK_BUF], rax
    mov qword [vid_io + MVIO_WORK_CAP], VID_WORK_CAP

    call export_png
    test eax, eax
    jnz .e15
    cmp qword [host_tlsf_live], 0
    jne .e15
    cmp dword [vexp_res + MVR_WIDTH], VID_W
    jne .e15
    cmp dword [vexp_res + MVR_HEIGHT], VID_H
    jne .e15
    cmp dword [vexp_res + MVR_BITDEPTH], 8
    jne .e15
    cmp dword [vexp_res + MVR_SRC_FORMAT], MVI_FMT_420
    jne .e15
    ; The AV1 encoder's sequence header carries no colour description:
    ; matrix unspecified, limited range.
    cmp dword [vexp_res + MVR_MATRIX], 2
    jne .e15
    cmp dword [vexp_res + MVR_FLAGS], MVR_F_KEY
    jne .e15
    cmp qword [vexp_res + MVR_RGBA_BYTES], VID_W * VID_H * 4
    jne .e15
    mov ecx, VID_W * VID_H
    call check_opaque
    test eax, eax
    jnz .e15

    cmp byte [out_buf + 0], 0x89
    jne .e16
    cmp byte [out_buf + 1], 'P'
    jne .e16
    cmp byte [out_buf + 2], 'N'
    jne .e16
    cmp byte [out_buf + 3], 'G'
    jne .e16
    cmp byte [out_buf + 4], 0x0D
    jne .e16
    cmp byte [out_buf + 5], 0x0A
    jne .e16
    cmp byte [out_buf + 6], 0x1A
    jne .e16
    cmp byte [out_buf + 7], 0x0A
    jne .e16
    cmp byte [out_buf + 25], 6      ; IHDR colour type 6: RGBA
    jne .e16
    mov rax, [vexp_res + MVR_OUT_BYTES]
    cmp rax, [fs_out_len]
    jne .e16

    ; ------------------------------------------ heap refusal -> NOMEM ---
    mov dword [host_tlsf_fail], 1
    call export_png
    mov dword [host_tlsf_fail], 0
    cmp eax, MEDIA_E_NOMEM
    jne .e20
    cmp qword [host_tlsf_live], 0
    jne .e20

    ; ------------------------- 10-bit monochrome: IVF frames -> OBU stream ---
    lea rsi, [mono_ivf]
    movzx eax, word [rsi + 6]
    add rsi, rax                    ; first IVF frame header
    lea rdi, [vid_stream]
.ivf_frame:
    lea rax, [mono_ivf + mono_ivf_bytes]
    cmp rsi, rax
    jae .ivf_done
    mov ecx, [rsi]
    add rsi, 12
    rep movsb
    jmp .ivf_frame
.ivf_done:
    lea rax, [vid_stream]
    mov [fs_cur_buf], rax
    sub rdi, rax
    mov [fs_cur_len], rdi

    lea rdi, [path_vid]
    lea rsi, [in_buf]
    mov edx, IN_CAP
    lea rcx, [vinfo_res]
    call app_media_videoinfo
    test eax, eax
    jnz .e21
    cmp dword [vinfo_res + MVI_KIND], MVI_KIND_AV1
    jne .e21
    cmp dword [vinfo_res + MVI_BITDEPTH], 10
    jne .e21
    cmp dword [vinfo_res + MVI_FORMAT], MVI_FMT_MONO
    jne .e21

    call export_png
    test eax, eax
    jnz .e22
    cmp qword [host_tlsf_live], 0
    jne .e22
    cmp dword [vexp_res + MVR_WIDTH], MONO_W
    jne .e22
    cmp dword [vexp_res + MVR_HEIGHT], MONO_H
    jne .e22
    cmp dword [vexp_res + MVR_BITDEPTH], 10
    jne .e22
    cmp dword [vexp_res + MVR_SRC_FORMAT], MVI_FMT_MONO
    jne .e22
    cmp qword [vexp_res + MVR_RGBA_BYTES], MONO_W * MONO_H * 4
    jne .e22
    mov ecx, MONO_W * MONO_H
    call check_grey_rgba
    test eax, eax
    jnz .e23

    ; ------------------------------------------------- AV2: 10-bit 4:2:0 ---
    lea rsi, [av2_obu]
    mov ecx, av2_obu_bytes
    call serve_stream
    lea rdi, [path_vid]
    lea rsi, [in_buf]
    mov edx, IN_CAP
    lea rcx, [vinfo_res]
    call app_media_videoinfo
    test eax, eax
    jnz .e24
    cmp dword [vinfo_res + MVI_KIND], MVI_KIND_AV2
    jne .e24
    cmp dword [vinfo_res + MVI_WIDTH], AV2_W
    jne .e24
    cmp dword [vinfo_res + MVI_HEIGHT], AV2_H
    jne .e24
    cmp dword [vinfo_res + MVI_BITDEPTH], 10
    jne .e24
    cmp dword [vinfo_res + MVI_FORMAT], MVI_FMT_420
    jne .e24
    cmp dword [vinfo_res + MVI_PROFILE], 0
    jne .e24
    cmp dword [vinfo_res + MVI_FILE_BYTES], av2_obu_bytes
    jne .e24

    call export_png
    test eax, eax
    jnz .e25
    cmp qword [host_tlsf_live], 0
    jne .e25
    cmp dword [vexp_res + MVR_KIND], MVI_KIND_AV2
    jne .e25
    cmp dword [vexp_res + MVR_WIDTH], AV2_W
    jne .e25
    cmp dword [vexp_res + MVR_HEIGHT], AV2_H
    jne .e25
    cmp dword [vexp_res + MVR_BITDEPTH], 10
    jne .e25
    cmp dword [vexp_res + MVR_SRC_FORMAT], MVI_FMT_420
    jne .e25
    cmp dword [vexp_res + MVR_FLAGS], 0
    jne .e25
    cmp qword [vexp_res + MVR_RGBA_BYTES], AV2_W * AV2_H * 4
    jne .e25
    mov rax, [vexp_res + MVR_OUT_BYTES]
    cmp rax, [fs_out_len]
    jne .e25
    ; The exported pixels are the presentation conversion of the first
    ; output frame of an independent decode of the same stream.
    call av2_ref_first_frame
    test eax, eax
    jnz .e26
    call check_av2_rgba
    test eax, eax
    jnz .e26

    ; Heap refusal: MEDIA_E_NOMEM, nothing left allocated.
    mov dword [host_tlsf_fail], 1
    call export_png
    mov dword [host_tlsf_fail], 0
    cmp eax, MEDIA_E_NOMEM
    jne .e27
    cmp qword [host_tlsf_live], 0
    jne .e27

    ; seq_profile_idc 1 (bit 5 of the sequence header payload's first
    ; byte): a valid header outside Main_420_10_IP0.
    lea rsi, [av2_obu]
    mov ecx, av2_obu_bytes
    call serve_stream
    cmp byte [vid_stream + AV2_SEQ_PAYLOAD], 0x80
    jne .e28
    or byte [vid_stream + AV2_SEQ_PAYLOAD], 0x04
    lea rdi, [path_vid]
    lea rsi, [in_buf]
    mov edx, IN_CAP
    lea rcx, [vinfo_res]
    call app_media_videoinfo
    cmp eax, MEDIA_E_VIDEO_FORMAT
    jne .e28
    call export_png
    cmp eax, MEDIA_E_VIDEO_FORMAT
    jne .e28
    cmp qword [host_tlsf_live], 0
    jne .e28

    ; Without its leading temporal delimiter the stream is no recognized
    ; codec: MEDIA_E_PROBE, no decoder is tried.
    lea rsi, [av2_obu + 2]
    mov ecx, av2_obu_bytes - 2
    call serve_stream
    lea rdi, [path_vid]
    lea rsi, [in_buf]
    mov edx, IN_CAP
    lea rcx, [vinfo_res]
    call app_media_videoinfo
    cmp eax, MEDIA_E_PROBE
    jne .e29
    call export_png
    cmp eax, MEDIA_E_PROBE
    jne .e29
    cmp qword [host_tlsf_live], 0
    jne .e29

    ; ------------------------------------------------ AV2: monochrome ---
    lea rsi, [av2_mono_obu]
    mov ecx, av2_mono_obu_bytes
    call serve_stream
    lea rdi, [path_vid]
    lea rsi, [in_buf]
    mov edx, IN_CAP
    lea rcx, [vinfo_res]
    call app_media_videoinfo
    test eax, eax
    jnz .e30
    cmp dword [vinfo_res + MVI_KIND], MVI_KIND_AV2
    jne .e30
    cmp dword [vinfo_res + MVI_BITDEPTH], 10
    jne .e30
    cmp dword [vinfo_res + MVI_FORMAT], MVI_FMT_MONO
    jne .e30
    call export_png
    test eax, eax
    jnz .e31
    cmp qword [host_tlsf_live], 0
    jne .e31
    cmp dword [vexp_res + MVR_WIDTH], AV2_MONO_W
    jne .e31
    cmp dword [vexp_res + MVR_HEIGHT], AV2_MONO_H
    jne .e31
    cmp dword [vexp_res + MVR_SRC_FORMAT], MVI_FMT_MONO
    jne .e31
    mov ecx, AV2_MONO_W * AV2_MONO_H
    call check_grey_rgba
    test eax, eax
    jnz .e31

    ; ------------------------------------------------ AV2 video sample ---
    lea rdi, [path_vid]
    lea rsi, [vid_written]
    call app_media_video_sample_av2
    test eax, eax
    jnz .e32
    mov rcx, [vid_written]
    test rcx, rcx
    jz .e32
    cmp rcx, [fs_out_len]
    jne .e32
    cmp qword [host_tlsf_live], 0
    jne .e32
    lea rsi, [fs_out_buf]
    call serve_stream
    lea rdi, [path_vid]
    lea rsi, [in_buf]
    mov edx, IN_CAP
    lea rcx, [vinfo_res]
    call app_media_videoinfo
    test eax, eax
    jnz .e33
    cmp dword [vinfo_res + MVI_KIND], MVI_KIND_AV2
    jne .e33
    cmp dword [vinfo_res + MVI_WIDTH], VID_W
    jne .e33
    cmp dword [vinfo_res + MVI_HEIGHT], VID_H
    jne .e33
    cmp dword [vinfo_res + MVI_BITDEPTH], 10
    jne .e33
    cmp dword [vinfo_res + MVI_FORMAT], MVI_FMT_420
    jne .e33
    call export_png
    test eax, eax
    jnz .e33
    cmp qword [host_tlsf_live], 0
    jne .e33
    cmp dword [vexp_res + MVR_KIND], MVI_KIND_AV2
    jne .e33
    cmp dword [vexp_res + MVR_WIDTH], VID_W
    jne .e33
    cmp dword [vexp_res + MVR_BITDEPTH], 10
    jne .e33
    ; The exported luma is the sample's ramp up to coding error: the first
    ; pixel (Y = 0) is dark, the last (Y = 1008 of 1023) bright.
    cmp qword [vexp_res + MVR_RGBA_BYTES], VID_W * VID_H * 4
    jne .e33
    cmp byte [rgba_buf], 40
    ja .e33
    cmp byte [rgba_buf + VID_W * VID_H * 4 - 4], 200
    jb .e33
    mov dword [host_tlsf_fail], 1
    lea rdi, [path_vid]
    lea rsi, [vid_written]
    call app_media_video_sample_av2
    mov dword [host_tlsf_fail], 0
    cmp eax, MEDIA_E_NOMEM
    jne .e34
    cmp qword [vid_written], 0
    jne .e34
    cmp qword [host_tlsf_live], 0
    jne .e34

    xor eax, eax
.exit:
    mov edi, eax
    mov eax, 60
    syscall

.e10: mov eax, 10
      jmp .exit
.e11: mov eax, 11
      jmp .exit
      jmp .exit
.e13: mov eax, 13
      jmp .exit
.e14: mov eax, 14
      jmp .exit
.e15: mov eax, 15
      jmp .exit
.e16: mov eax, 16
      jmp .exit
.e17: mov eax, 17
      jmp .exit
.e18: mov eax, 18
      jmp .exit
.e19: mov eax, 19
      jmp .exit
.e20: mov eax, 20
      jmp .exit
.e21: mov eax, 21
      jmp .exit
.e22: mov eax, 22
      jmp .exit
.e23: mov eax, 23
      jmp .exit
.e24: mov eax, 24
      jmp .exit
.e25: mov eax, 25
      jmp .exit
.e26: mov eax, 26
      jmp .exit
.e27: mov eax, 27
      jmp .exit
.e28: mov eax, 28
      jmp .exit
.e29: mov eax, 29
      jmp .exit
.e30: mov eax, 30
      jmp .exit
.e31: mov eax, 31
      jmp .exit
.e32: mov eax, 32
      jmp .exit
.e33: mov eax, 33
      jmp .exit
.e34: mov eax, 34
      jmp .exit

; serve_stream(rsi=data, ecx=bytes): copies a fixture into vid_stream and
; serves it as the file every fs_read returns.
serve_stream:
    lea rdi, [vid_stream]
    mov [fs_cur_buf], rdi
    mov [fs_cur_len], rcx
    rep movsb
    ret

; export_png() -> eax: app_media_video_export of the served stream to
; out.png with the buffers of vid_io.
export_png:
    sub rsp, 8
    lea rdi, [path_vid]
    lea rsi, [path_png]
    lea rdx, [vid_io]
    lea rcx, [vexp_res]
    call app_media_video_export
    add rsp, 8
    ret

; check_opaque(ecx=pixels) -> eax 0 when every RGBA pixel in rgba_buf has
; alpha 255.
check_opaque:
    lea rsi, [rgba_buf]
.px:
    cmp byte [rsi + 3], 255
    jne .bad
    add rsi, 4
    dec ecx
    jnz .px
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; check_grey_rgba(ecx=pixels) -> eax 0 when every RGBA pixel in rgba_buf is
; opaque grey (R = G = B, A = 255) and the picture is not flat (neutral
; chroma of a monochrome source).
check_grey_rgba:
    lea rsi, [rgba_buf]
    movzx r8d, byte [rsi]
    xor r9d, r9d                    ; pixels differing from the first
.px:
    mov al, [rsi]
    cmp al, [rsi + 1]
    jne .bad
    cmp al, [rsi + 2]
    jne .bad
    cmp byte [rsi + 3], 255
    jne .bad
    cmp al, r8b
    je .next
    inc r9d
.next:
    add rsi, 4
    dec ecx
    jnz .px
    test r9d, r9d
    jz .bad
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; detect_avx2: sets cpu_caps CAP_AVX2 as platform/cpu.asm does (AVX and OSXSAVE,
; XCR0 enabling XMM and YMM state, CPUID.7.0:EBX.AVX2), so the export runs
; the kernel the guest would select on this CPU.
detect_avx2:
    push rbx
    mov dword [cpu_caps], 0
    mov eax, 1
    cpuid
    mov eax, ecx
    and eax, (1 shl 27) or (1 shl 28)
    cmp eax, (1 shl 27) or (1 shl 28)
    jne .done
    xor ecx, ecx
    xgetbv
    and eax, 6
    cmp eax, 6
    jne .done
    mov eax, 7
    xor ecx, ecx
    cpuid
    test ebx, 1 shl 5
    jz .done
    mov dword [cpu_caps], 1         ; defs.inc CAP_AVX2
.done:
    pop rbx
    ret

; av2_ref_first_frame() -> eax 0: decodes av2_obu with the AV2 decoder API
; directly (Annex B OBUs one per call) into av2_ref_work and leaves its
; first output frame in av2_ref_frame.
av2_ref_first_frame:
    push rbx
    push r12
    push r13
    mov edi, AV2_W
    mov esi, AV2_H
    call av2_dec_work_size
    test rax, rax
    jz .bad
    cmp rax, AV2_REF_WORK_CAP - 64
    ja .bad
    mov rsi, rax
    lea rdi, [av2_ref_work + 63]
    and rdi, -64
    mov r12, rdi
    mov edx, AV2_W
    mov ecx, AV2_H
    call av2_dec_init
    test eax, eax
    jnz .bad
    lea rbx, [av2_obu]
.obu:
    lea rax, [av2_obu + av2_obu_bytes]
    cmp rbx, rax
    jae .bad
    mov rsi, rbx                    ; Annex B obu_length (leb128)
    xor edx, edx
    xor ecx, ecx
.leb:
    movzx eax, byte [rsi]
    inc rsi
    mov r8d, eax
    and r8d, 0x7f
    shl r8d, cl
    or edx, r8d
    add ecx, 7
    test eax, 0x80
    jnz .leb
    sub rsi, rbx
    add rdx, rsi                    ; obu_length field and the OBU
    mov rsi, rbx
    add rbx, rdx
    mov rdi, r12
    call av2_dec_decode
    test eax, eax
    jnz .bad
    mov rdi, r12
    lea rsi, [av2_ref_frame]
    call av2_dec_frame
    cmp eax, AV2_ENOFRAME
    je .obu
    test eax, eax
    jnz .bad
    xor eax, eax
    jmp .ret
.bad:
    mov eax, 1
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; check_av2_rgba() -> eax 0 when the export reported av2_ref_frame's matrix
; and its RGBA pixels (rgba_buf) equal yuv420u16_to_bgrx of av2_ref_frame
; with R and B exchanged: the presentation conversion of an independent
; decode.  The reference uses the SSE2 kernel; the export used the kernel
; cpu_caps CAP_AVX2 selects, which produces identical bytes.
check_av2_rgba:
    sub rsp, 72
    mov eax, [av2_ref_frame + AV2_FRAME.matrix]
    cmp [vexp_res + MVR_MATRIX], eax
    jne .bad
    lea rdi, [bgrx_ref]
    mov esi, AV2_W * 4
    mov rdx, [av2_ref_frame + AV2_FRAME.y]
    mov ecx, [av2_ref_frame + AV2_FRAME.stride_y]
    mov r8, [av2_ref_frame + AV2_FRAME.u]
    mov r9, [av2_ref_frame + AV2_FRAME.v]
    mov eax, [av2_ref_frame + AV2_FRAME.stride_uv]
    mov [rsp], rax
    mov qword [rsp + 8], AV2_W
    mov qword [rsp + 16], AV2_H
    mov eax, [av2_ref_frame + AV2_FRAME.bit_depth]
    mov [rsp + 24], rax
    mov eax, [av2_ref_frame + AV2_FRAME.matrix]
    mov [rsp + 32], rax
    mov eax, [av2_ref_frame + AV2_FRAME.range]
    mov [rsp + 40], rax
    mov qword [rsp + 48], 0         ; SSE2
    mov qword [rsp + 56], 0         ; rows [0, AV2_H)
    mov qword [rsp + 64], AV2_H
    call yuv420u16_to_bgrx
    test eax, eax
    jnz .bad
    lea rsi, [bgrx_ref]
    lea rdi, [rgba_buf]
    mov ecx, AV2_W * AV2_H
.px:
    mov al, [rsi]
    cmp al, [rdi + 2]
    jne .bad
    mov al, [rsi + 1]
    cmp al, [rdi + 1]
    jne .bad
    mov al, [rsi + 2]
    cmp al, [rdi]
    jne .bad
    cmp byte [rdi + 3], 255
    jne .bad
    add rsi, 4
    add rdi, 4
    dec ecx
    jnz .px
    xor eax, eax
    jmp .ret
.bad:
    mov eax, 1
.ret:
    add rsp, 72
    ret

; --------------------------------------------------------- fs stubs ------
; fs_cur_buf/fs_cur_len select the one fixture each command reads.  Writes
; are captured into fs_out_buf so exports can be inspected.
fs_find:
    mov rax, 1
    ret

fs_stat:
    test rsi, rsi
    jz .ok
    mov rax, [fs_cur_len]
    mov [rsi], rax
.ok:
    xor eax, eax
    ret

fs_read:
    ; rdi=id rsi=offset rdx=buf ecx=len -> eax bytes, -1 when injected
    inc dword [fs_read_calls]
    cmp byte [fs_fail_read], 0
    jne .fail
    mov r8, rsi
    mov r9, rdx
    mov r10d, ecx
    mov rax, [fs_cur_len]
    sub rax, r8
    jbe .zero
    cmp rax, r10
    jae .len_ok
    mov r10, rax
.len_ok:
    mov rsi, [fs_cur_buf]
    add rsi, r8
    mov rdi, r9
    mov rcx, r10
    rep movsb
    mov eax, r10d
    ret
.zero:
    xor eax, eax
    ret
.fail:
    mov eax, -1
    ret

fs_replace:
    ; rdi=id rsi=buf edx=len -> eax bytes
    cmp edx, OUT_CAP
    ja .bad
    lea rdi, [fs_out_buf]
    mov ecx, edx
    rep movsb
    mov [fs_out_len], rdx
    mov eax, edx
    ret
.bad:
    mov eax, -1
    ret

fs_create:
    mov eax, -1
    ret

snd_capture_ready:
    xor eax, eax
    ret

audio_capture_open:
    mov eax, 1
    ret

snd_capture_read:
    xor eax, eax
    ret

audio_capture_stop:
    xor eax, eax
    ret

time_now_ns:
    xor eax, eax
    ret

time_sleep_ns:
    ret

section '.rodata'
path_flac: db 'test.flac', 0
path_vid:  db 'vid.av1', 0
mono_ivf:
    file '../assets/spec/av1-conformance/av1-1-b10-24-monochrome.ivf'
mono_ivf_bytes = $ - mono_ivf
av2_obu:
    file '../assets/spec/av2-conformance/intra_64x64_10b.obu'
av2_obu_bytes = $ - av2_obu
av2_mono_obu:
    file '../assets/spec/av2-conformance/mono_176x144_10b.obu'
av2_mono_obu_bytes = $ - av2_mono_obu
path_png:  db 'out.png', 0

section '.bss' writeable align 16
pcm_s16:      rb FRAMES * 4
ui_fs_op:     rb 4096           ; FS_OP media_cmds passes in r9; the fs doubles never use it
flac_buf:     rb FLAC_CAP
flac_written: rq 1
in_buf:       rb IN_CAP
pcm_slots:    rb PCM_SLOTS * 4
scratch:      rb SCRATCH_CAP
ana_res:      rb MAN_SIZE
rec_res:      rb MAR_SIZE
vid_stream:   rb VID_STREAM_CAP
vid_work:     rb VID_WORK_CAP
vid_written:  rq 1
bgrx_ref:     rb AV2_W * AV2_H * 4
rgba_buf:     rb RGBA_CAP
out_buf:      rb OUT_CAP
vid_io:       rb MVIO_SIZE
vinfo_res:    rb MVI_SIZE
vexp_res:     rb MVR_SIZE
fs_cur_buf:   rq 1
fs_cur_len:   rq 1
fs_out_len:   rq 1
fs_out_buf:   rb OUT_CAP
fs_read_calls: rd 1
fs_fail_read: rb 1
cpu_caps: rd 1
align 8
align 8
av2_ref_frame: rb AV2_FRAME_SIZE
av2_ref_work: rb AV2_REF_WORK_CAP
