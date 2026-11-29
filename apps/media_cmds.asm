; media_cmds.asm - bounded native media application commands.
;
; Direct entry points for the workspace shell (or any guest caller) that
; load a file through runtime/fs, run a first-party media codec, and return
; a compact result.  There is no command registry, no process/stream layer
; and no module-owned persistent state: every buffer is caller-owned except
; the AV1 and AV2 codec work areas, which the video entry points take from
; the TLSF heap and release before returning; every limit is checked before
; use.  The AV2 steps live in apps/media_av2.asm because the AV1 and AV2
; decoder contracts (av1_dec.inc, av2_dec.inc) define the same names with
; different values and cannot share one source.
;
; Playback is not here: audio-play and the notebook's audio blocks open
; players (apps/player.inc) from the notebook view.  Capture
; goes through the engine's capture client API (audio_capture_open/stop)
; and the driver's capture ring (snd_capture_read).
;
; See apps/media_cmds.inc for the public signatures, result layouts, limits
; and required buffer sizes.

format ELF64
use64

include 'defs.inc'
include 'apps/media_cmds.inc'
include 'apps/player.inc'
include 'runtime/audio.inc'
include 'lib/media/av1_dec.inc'
include 'lib/media/sniff.inc'
include 'lib/compression/deflate.inc'
include 'lib/media/codec_png.inc'

public app_media_record_flac
public app_media_analyze
public app_media_videoinfo
public app_media_video_sample
public media_sample_planes
public app_media_video_export
public app_media_write_file
if defined BOOT_DIAGNOSTICS
public app_media_self_test
end if

extrn fs_find
extrn fs_stat
extrn fs_read
extrn ui_fs_op
extrn fs_replace
extrn fs_create

extrn snd_capture_ready
extrn snd_capture_read
extrn audio_capture_open
extrn audio_capture_stop

extrn time_now_ns
extrn time_sleep_ns

extrn flac_decode
extrn flac_encode

extrn tlsf_alloc
extrn tlsf_free

extrn av1_probe
extrn av1_tu_length
extrn av1_dec_work_size
extrn av1_dec_init
extrn av1_dec_decode
extrn av1_dec_frame
extrn av1_enc_work_size
extrn av1_enc_init
extrn av1_enc_frame
extrn media_av2_info
extrn media_av2_first_frame
extrn yuv420u16_to_bgrx
extrn cpu_caps
extrn png_encode
extrn media_sniff

extrn window_generate_f32
extrn stft_init
extrn stft_analyze_f32
extrn stft_magnitude_f32
extrn spectral_summary_f32

extrn f64_sin
extrn f64_cos

section '.text' executable

; ===========================================================================
; Pure helpers
; ===========================================================================

; media_path_len(rdi=path) -> eax length, or -1 when no NUL within the
; filesystem's 24-byte name limit.
media_path_len:
    xor eax, eax
.loop:
    cmp byte [rdi + rax], 0
    je .ok
    inc eax
    cmp eax, MEDIA_PATH_MAX
    jbe .loop
    mov eax, -1
.ok:
    ret

; media_load_file(rdi=path, rsi=buf, rdx=cap, rcx=&len) -> eax status
; Resolves path in collection 1, checks the size cap, and reads the complete
; object.  Empty objects are rejected as malformed media containers.
media_load_file:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    test r12, r12
    jz .bad_args
    test r13, r13
    jz .bad_args
    test r15, r15
    jz .bad_args
    test r14, r14
    jz .file_cap

    mov rdi, r12
    call media_path_len
    cmp eax, 0
    jl .bad_path
    mov [rsp + 16], rax

    mov edi, MEDIA_FS_COLLECTION
    mov rsi, r12
    mov edx, eax
    call fs_find
    test rax, rax
    jz .notfound
    mov [rsp + 0], rax

    mov rdi, rax
    lea rsi, [rsp + 8]
    xor edx, edx
    xor ecx, ecx
    call fs_stat
    test eax, eax
    jnz .read_err

    mov rax, [rsp + 8]
    test rax, rax
    jz .format_err
    cmp rax, MEDIA_FILE_MAX
    ja .file_cap
    cmp rax, r14
    ja .file_cap

    mov rdi, [rsp + 0]
    xor esi, esi
    mov rdx, r13
    mov ecx, dword [rsp + 8]
    lea r9, [ui_fs_op]
    call fs_read
    cmp eax, dword [rsp + 8]
    jne .read_err
    mov rax, [rsp + 8]
    mov [r15], rax
    xor eax, eax
    jmp .out

.bad_args:
    mov eax, MEDIA_E_ARGS
    jmp .out
.bad_path:
    mov eax, MEDIA_E_PATH
    jmp .out
.file_cap:
    mov eax, MEDIA_E_FILE_CAP
    jmp .out
.notfound:
    mov eax, MEDIA_E_NOTFOUND
    jmp .out
.read_err:
    mov eax, MEDIA_E_READ
    jmp .out
.format_err:
    mov eax, MEDIA_E_FORMAT
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; app_media_write_file(rdi=path, rsi=buf, rdx=len) -> eax status
app_media_write_file:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    test r12, r12
    jz .bad_args
    test r13, r13
    jz .bad_args
    test r14, r14
    jz .bad_args
    cmp r14, MEDIA_FILE_MAX
    ja .file_cap

    mov rdi, r12
    call media_path_len
    cmp eax, 0
    jl .bad_path
    mov [rsp + 0], rax

    mov edi, MEDIA_FS_COLLECTION
    mov rsi, r12
    mov edx, eax
    call fs_find
    test rax, rax
    jz .create
    mov [rsp + 8], rax
    jmp .have_id

.create:
    mov edi, MEDIA_FS_COLLECTION
    mov rsi, r12
    mov edx, dword [rsp + 0]
    mov ecx, 1
    lea r8, [rsp + 8]
    lea r9, [ui_fs_op]
    call fs_create
    test eax, eax
    jnz .create_err

.have_id:
    mov rdi, [rsp + 8]
    mov rsi, r13
    mov edx, r14d
    lea r9, [ui_fs_op]
    call fs_replace
    cmp eax, r14d
    jne .write_err
    xor eax, eax
    jmp .out

.bad_args:
    mov eax, MEDIA_E_ARGS
    jmp .out
.bad_path:
    mov eax, MEDIA_E_PATH
    jmp .out
.file_cap:
    mov eax, MEDIA_E_FILE_CAP
    jmp .out
.create_err:
    mov eax, MEDIA_E_CREATE
    jmp .out
.write_err:
    mov eax, MEDIA_E_WRITE
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; media_decode_flac(rdi=src, rsi=len, rdx=pcm, rcx=cap_slots, r8=info)
; -> eax status.  info is a zeroed 96-byte flac_info owned by the caller.
media_decode_flac:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbx, r8
    mov rdi, rbx
    xor eax, eax
    mov ecx, MEDIA_FLAC_INFO_SIZE / 8
    rep stosq
    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    mov rcx, r15
    mov r8, rbx
    call flac_decode
    test eax, eax
    jz .out
    cmp eax, 1
    je .args
    cmp eax, 3
    je .cap
    cmp eax, 4
    je .unsup
    mov eax, MEDIA_E_DECODE
    jmp .out
.args:
    mov eax, MEDIA_E_ARGS
    jmp .out
.cap:
    mov eax, MEDIA_E_PCM_CAP
    jmp .out
.unsup:
    mov eax, MEDIA_E_UNSUPPORTED
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; media_mono_f32(rdi=pcm, rsi=frames, edx=channels, ecx=bits) -> eax 0/1
; Mixes 1..8 interleaved s32 channels down to one normalized f32 stream in
; place at the start of the buffer (forward conversion is safe because the
; write index never exceeds the read index).
media_mono_f32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp edx, 1
    jb .bad
    cmp edx, 8
    ja .bad
    cmp ecx, 8
    je .s8
    cmp ecx, 16
    je .s16
    cmp ecx, 24
    je .s24
    jmp .bad
.s8:
    mov r9d, 0x3c000000
    jmp .scale_ok
.s16:
    mov r9d, 0x38000000
    jmp .scale_ok
.s24:
    mov r9d, 0x34000000
.scale_ok:
    movd xmm2, r9d
    cvtsi2ss xmm3, edx
    xor r10, r10
.frame_loop:
    xorps xmm0, xmm0
    xor r11d, r11d
.ch_loop:
    cmp r11d, edx
    jae .ch_done
    mov eax, r10d
    imul eax, edx
    add eax, r11d
    mov eax, [rdi + rax * 4]
    cvtsi2ss xmm1, eax
    addss xmm0, xmm1
    inc r11d
    jmp .ch_loop
.ch_done:
    divss xmm0, xmm3
    mulss xmm0, xmm2
    movss [rdi + r10 * 4], xmm0
    inc r10
    cmp r10, rsi
    jb .frame_loop
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; media_build_twiddles(rdi=out, esi=n) -> eax 0
; Fills n/2 interleaved complex f32 exp(-2*pi*i*j/n) values (n floats).
media_build_twiddles:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov r13, rdi
    mov r12d, esi
    shr r12d, 1
    cvtsi2sd xmm0, esi
    movsd xmm1, [media_two_pi]
    divsd xmm1, xmm0
    movsd [rsp + 0], xmm1
    xor ebx, ebx
.loop:
    cmp ebx, r12d
    jae .done
    cvtsi2sd xmm0, ebx
    mulsd xmm0, [rsp + 0]
    movq rax, xmm0
    btc rax, 63
    movq xmm0, rax
    call f64_sin
    movsd [rsp + 8], xmm0
    cvtsi2sd xmm0, ebx
    mulsd xmm0, [rsp + 0]
    movq rax, xmm0
    btc rax, 63
    movq xmm0, rax
    call f64_cos
    cvtsd2ss xmm1, xmm0
    movss [r13 + rbx * 8], xmm1
    cvtsd2ss xmm1, qword [rsp + 8]
    movss [r13 + rbx * 8 + 4], xmm1
    inc ebx
    jmp .loop
.done:
    xor eax, eax
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ===========================================================================
; Playback
; ===========================================================================

; ===========================================================================
; Capture and encode
; ===========================================================================
L_REC_BYTES    = 32
L_REC_ID       = 40
L_REC_NAMELEN  = 48
L_REC_DEADLINE = 56
L_REC_RESULT   = 64
L_REC_TIMEOUT  = 72
L_REC_TARGET   = 80
L_REC_DSTCAP   = 88
L_REC_GOT      = 96
L_REC_LOCAL    = 104

app_media_record_flac:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, L_REC_LOCAL
    mov r12, rdi                    ; path
    mov r13, rsi                    ; frames
    mov r14, rdx                    ; pcm buffer
    mov r15, rcx                    ; pcm cap slots
    mov rbx, r8                     ; encoded destination
    mov [rsp + L_REC_DSTCAP], r9
    mov rax, [rbp + 16]
    mov [rsp + L_REC_RESULT], rax
    mov rax, [rbp + 24]
    mov [rsp + L_REC_TIMEOUT], rax

    test r12, r12
    jz .args
    test r13, r13
    jz .args
    test r14, r14
    jz .args
    test rbx, rbx
    jz .args
    cmp qword [rsp + L_REC_DSTCAP], 0
    jbe .args
    cmp r13, MEDIA_RECORD_MAX_FRAMES
    ja .unsupported
    mov rax, r13
    shl rax, 1
    jc .pcm_cap
    cmp r15, rax
    jb .pcm_cap

    mov rdi, r12
    call media_path_len
    cmp eax, 0
    jl .path_err
    mov [rsp + L_REC_NAMELEN], rax

    mov rdi, [rsp + L_REC_RESULT]
    test rdi, rdi
    jz .timeout_ready
    xor eax, eax
    mov ecx, MAR_SIZE / 8
    rep stosq
.timeout_ready:
    mov rax, [rsp + L_REC_TIMEOUT]
    test rax, rax
    jnz .timeout_given
    mov eax, MEDIA_RECORD_TIMEOUT_MS
.timeout_given:
    cmp rax, MEDIA_RECORD_TIMEOUT_MAX
    jbe .timeout_ok
    mov eax, MEDIA_RECORD_TIMEOUT_MAX
.timeout_ok:
    mov [rsp + L_REC_TIMEOUT], rax

    call snd_capture_ready
    test eax, eax
    jz .capture_err
    call audio_capture_open
    test eax, eax
    jnz .capture_err

    mov rax, r13
    shl rax, 2                      ; stereo s16 bytes
    mov [rsp + L_REC_TARGET], rax
    mov qword [rsp + L_REC_GOT], 0

    call time_now_ns
    mov rcx, [rsp + L_REC_TIMEOUT]
    imul rcx, rcx, 1000000
    add rax, rcx
    mov [rsp + L_REC_DEADLINE], rax

.capture_loop:
    mov rax, [rsp + L_REC_GOT]
    cmp rax, [rsp + L_REC_TARGET]
    jae .capture_done
    mov rdi, r14
    add rdi, rax
    mov rsi, [rsp + L_REC_TARGET]
    sub rsi, rax
    mov esi, esi
    call snd_capture_read
    test eax, eax
    jle .capture_wait
    mov eax, eax
    add [rsp + L_REC_GOT], rax
    call time_now_ns
    mov rcx, [rsp + L_REC_TIMEOUT]
    imul rcx, rcx, 1000000
    add rax, rcx
    mov [rsp + L_REC_DEADLINE], rax
    jmp .capture_loop

.capture_wait:
    call time_now_ns
    cmp rax, [rsp + L_REC_DEADLINE]
    jae .capture_timeout
    mov rdi, 1000000
    call time_sleep_ns
    jmp .capture_loop

.capture_timeout:
    call audio_capture_stop
    mov rdi, [rsp + L_REC_RESULT]
    test rdi, rdi
    jz .timeout_ret
    mov rax, [rsp + L_REC_GOT]
    shr rax, 2
    mov [rdi + MAR_FRAMES], rax
    mov rdx, [rsp + L_REC_GOT]
    shr rdx, 1
    mov [rdi + MAR_SLOTS], rdx
    mov dword [rdi + MAR_CHANNELS], MEDIA_DEVICE_CHANNELS
    mov dword [rdi + MAR_RATE], MEDIA_DEVICE_RATE
    mov dword [rdi + MAR_BPS], 16
    mov dword [rdi + MAR_FLAGS], MAR_F_TRUNCATED
.timeout_ret:
    mov eax, MEDIA_E_CAPTURE_TIMEOUT
    jmp .fail

.capture_done:
    call audio_capture_stop

    lea rax, [rsp + L_REC_BYTES]
    mov [rsp + 0], rax
    mov qword [rsp + 8], MEDIA_FLAC_BLOCK
    mov rdi, r14
    mov rsi, r13
    mov edx, MEDIA_DEVICE_CHANNELS
    mov ecx, MEDIA_DEVICE_RATE
    mov r8, rbx
    mov r9, [rsp + L_REC_DSTCAP]
    call flac_encode
    test eax, eax
    jz .encoded
    cmp eax, 3
    je .encode_cap
    mov eax, MEDIA_E_ENCODE
    jmp .fail
.encode_cap:
    mov eax, MEDIA_E_ENCODE_CAP
    jmp .fail
.encoded:
    mov rax, [rsp + L_REC_BYTES]
    test rax, rax
    jz .encode_err
    cmp rax, MEDIA_FILE_MAX
    ja .encode_cap

    mov rdi, r12
    mov rsi, rbx
    mov rdx, [rsp + L_REC_BYTES]
    call app_media_write_file
    test eax, eax
    jnz .fail

    mov rdi, [rsp + L_REC_RESULT]
    test rdi, rdi
    jz .record_ok
    mov [rdi + MAR_FRAMES], r13
    mov rax, r13
    shl rax, 1
    mov [rdi + MAR_SLOTS], rax
    mov rax, [rsp + L_REC_BYTES]
    mov [rdi + MAR_BYTES], rax
    mov dword [rdi + MAR_CHANNELS], MEDIA_DEVICE_CHANNELS
    mov dword [rdi + MAR_RATE], MEDIA_DEVICE_RATE
    mov dword [rdi + MAR_BPS], 16
    mov dword [rdi + MAR_FLAGS], MAR_F_ENCODED
.record_ok:
    xor eax, eax
    jmp .out

.args:
    mov eax, MEDIA_E_ARGS
    jmp .fail
.path_err:
    mov eax, MEDIA_E_PATH
    jmp .fail
.unsupported:
    mov eax, MEDIA_E_UNSUPPORTED
    jmp .fail
.pcm_cap:
    mov eax, MEDIA_E_PCM_CAP
    jmp .fail
.capture_err:
    mov eax, MEDIA_E_CAPTURE
    jmp .fail
.encode_err:
    mov eax, MEDIA_E_ENCODE
.fail:
.out:
    add rsp, L_REC_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; ===========================================================================
; Spectral analysis
; ===========================================================================
L_AN_FILELEN   = 32
L_AN_INFO      = 40
L_AN_CTX       = 136
L_AN_REC       = 176
L_AN_SUMC      = 192
L_AN_SUMR      = 200
L_AN_SUMF      = 208
L_AN_SUME      = 216
L_AN_COUNT     = 224
L_AN_FRAMES    = 232
L_AN_RESULT    = 240
L_AN_SCRATCH   = 248
L_AN_SCRATCHCAP = 256
L_AN_OFF       = 264
L_AN_I         = 272
L_AN_LOCAL     = 280

app_media_analyze:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, L_AN_LOCAL
    mov r12, rdi                    ; path
    mov r13, rsi                    ; file buffer
    mov r14, rdx                    ; file cap
    mov r15, rcx                    ; pcm buffer
    mov rbx, r8                     ; pcm cap slots
    mov [rsp + L_AN_SCRATCH], r9
    mov rax, [rbp + 16]
    mov [rsp + L_AN_SCRATCHCAP], rax
    mov rax, [rbp + 24]
    mov [rsp + L_AN_RESULT], rax

    test r12, r12
    jz .args
    test r13, r13
    jz .args
    test r15, r15
    jz .args
    test rbx, rbx
    jz .args
    cmp qword [rsp + L_AN_SCRATCH], 0
    je .args
    cmp qword [rsp + L_AN_SCRATCHCAP], MEDIA_ANALYZE_SCRATCH_BYTES
    jb .work_cap
    cmp qword [rsp + L_AN_RESULT], 0
    je .args

    mov rdi, [rsp + L_AN_RESULT]
    xor eax, eax
    mov ecx, MAN_SIZE / 8
    rep stosq

    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    lea rcx, [rsp + L_AN_FILELEN]
    call media_load_file
    test eax, eax
    jnz .fail

    mov rdi, r13
    mov rsi, [rsp + L_AN_FILELEN]
    mov rdx, r15
    mov rcx, rbx
    lea r8, [rsp + L_AN_INFO]
    call media_decode_flac
    test eax, eax
    jnz .fail

    mov eax, [rsp + L_AN_INFO + MEDIA_FLAC_RATE]
    test eax, eax
    jz .decode_err
    mov ecx, [rsp + L_AN_INFO + MEDIA_FLAC_CH]
    cmp ecx, 1
    jb .decode_err
    cmp ecx, 8
    ja .unsupported
    mov eax, [rsp + L_AN_INFO + MEDIA_FLAC_BPS]
    cmp eax, 8
    je .bps_ok
    cmp eax, 16
    je .bps_ok
    cmp eax, 24
    je .bps_ok
    jmp .unsupported
.bps_ok:
    mov rax, [rsp + L_AN_INFO + MEDIA_FLAC_INFO_SAMPLES]
    test rax, rax
    jz .decode_err
    mov [rsp + L_AN_FRAMES], rax

    mov rdi, [rsp + L_AN_RESULT]
    mov [rdi + MAN_FRAMES], rax
    mov rax, [rsp + L_AN_INFO + MEDIA_FLAC_INFO_USED]
    mov [rdi + MAN_SLOTS], rax
    mov rax, [rsp + L_AN_FILELEN]
    mov [rdi + MAN_FILE_BYTES], rax
    mov eax, [rsp + L_AN_INFO + MEDIA_FLAC_CH]
    mov [rdi + MAN_CHANNELS], eax
    mov eax, [rsp + L_AN_INFO + MEDIA_FLAC_RATE]
    mov [rdi + MAN_RATE], eax
    mov eax, [rsp + L_AN_INFO + MEDIA_FLAC_BPS]
    mov [rdi + MAN_BPS], eax

    mov rax, [rsp + L_AN_FRAMES]
    imul rax, rax, 1000
    mov ecx, [rsp + L_AN_INFO + MEDIA_FLAC_RATE]
    xor edx, edx
    div rcx
    mov rdi, [rsp + L_AN_RESULT]
    mov [rdi + MAN_DURATION_MS], rax

    mov rax, [rsp + L_AN_FRAMES]
    cmp rax, MEDIA_ANALYZE_N
    jb .short

    mov rdi, r15
    mov rsi, rax
    mov edx, [rsp + L_AN_INFO + MEDIA_FLAC_CH]
    mov ecx, [rsp + L_AN_INFO + MEDIA_FLAC_BPS]
    call media_mono_f32
    test eax, eax
    jnz .analyze_err

    ; Window and twiddles.
    mov rdi, 0                      ; WINDOW_HANN
    mov esi, MEDIA_ANALYZE_N
    mov rdx, [rsp + L_AN_SCRATCH]
    add rdx, MAS_WINDOW
    mov ecx, MEDIA_ANALYZE_N
    call window_generate_f32
    test eax, eax
    jnz .analyze_err

    mov rdi, [rsp + L_AN_SCRATCH]
    add rdi, MAS_TWID
    mov esi, MEDIA_ANALYZE_N
    call media_build_twiddles
    test eax, eax
    jnz .analyze_err

    lea rdi, [rsp + L_AN_CTX]
    mov esi, MEDIA_ANALYZE_N
    mov edx, MEDIA_ANALYZE_HOP
    mov rcx, [rsp + L_AN_SCRATCH]
    add rcx, MAS_WINDOW
    mov r8, [rsp + L_AN_SCRATCH]
    add r8, MAS_TWID
    mov r9, [rsp + L_AN_SCRATCH]
    add r9, MAS_FRAME
    call stft_init
    test eax, eax
    jnz .analyze_err

    mov rax, [rsp + L_AN_FRAMES]
    sub rax, MEDIA_ANALYZE_N
    xor edx, edx
    mov ecx, MEDIA_ANALYZE_HOP
    div rcx
    inc rax
    cmp rax, MEDIA_ANALYZE_MAX_FRAMES
    jbe .count_ok
    mov eax, MEDIA_ANALYZE_MAX_FRAMES
.count_ok:
    mov [rsp + L_AN_COUNT], rax

    xor eax, eax
    mov [rsp + L_AN_SUMC], rax
    mov [rsp + L_AN_SUMR], rax
    mov [rsp + L_AN_SUMF], rax
    mov [rsp + L_AN_SUME], rax
    mov [rsp + L_AN_I], rax

.frame_loop:
    mov rax, [rsp + L_AN_I]
    cmp rax, [rsp + L_AN_COUNT]
    jae .frames_done
    imul rax, rax, MEDIA_ANALYZE_HOP * 4
    mov [rsp + L_AN_OFF], rax

    lea rdi, [rsp + L_AN_CTX]
    mov rsi, r15
    add rsi, rax
    mov edx, MEDIA_ANALYZE_N
    mov rcx, [rsp + L_AN_SCRATCH]
    add rcx, MAS_COMPLEX
    mov r8d, 1
    call stft_analyze_f32
    cmp rax, 1
    jne .analyze_err

    lea rdi, [rsp + L_AN_CTX]
    mov rsi, [rsp + L_AN_SCRATCH]
    add rsi, MAS_COMPLEX
    mov edx, 1
    mov rcx, [rsp + L_AN_SCRATCH]
    add rcx, MAS_MAG
    mov r8d, MEDIA_ANALYZE_BINS
    call stft_magnitude_f32
    cmp rax, MEDIA_ANALYZE_BINS
    jne .analyze_err

    mov rdi, [rsp + L_AN_SCRATCH]
    add rdi, MAS_MAG
    mov esi, MEDIA_ANALYZE_BINS
    lea rdx, [rsp + L_AN_REC]
    mov ecx, 4
    call spectral_summary_f32
    test eax, eax
    jnz .analyze_err

    movss xmm0, [rsp + L_AN_REC + 0]
    cvtss2sd xmm0, xmm0
    addsd xmm0, [rsp + L_AN_SUMC]
    movsd [rsp + L_AN_SUMC], xmm0
    movss xmm0, [rsp + L_AN_REC + 4]
    cvtss2sd xmm0, xmm0
    addsd xmm0, [rsp + L_AN_SUMR]
    movsd [rsp + L_AN_SUMR], xmm0
    movss xmm0, [rsp + L_AN_REC + 8]
    cvtss2sd xmm0, xmm0
    addsd xmm0, [rsp + L_AN_SUMF]
    movsd [rsp + L_AN_SUMF], xmm0
    movss xmm0, [rsp + L_AN_REC + 12]
    cvtss2sd xmm0, xmm0
    addsd xmm0, [rsp + L_AN_SUME]
    movsd [rsp + L_AN_SUME], xmm0

    inc qword [rsp + L_AN_I]
    jmp .frame_loop

.frames_done:
    mov rdi, [rsp + L_AN_RESULT]
    mov eax, [rsp + L_AN_COUNT]
    mov [rdi + MAN_STFT_FRAMES], eax
    cvtsi2sd xmm3, qword [rsp + L_AN_COUNT]
    movsd xmm0, [rsp + L_AN_SUMC]
    divsd xmm0, xmm3
    cvtsd2ss xmm0, xmm0
    movss [rdi + MAN_CENTROID], xmm0
    movsd xmm0, [rsp + L_AN_SUMR]
    divsd xmm0, xmm3
    cvtsd2ss xmm0, xmm0
    movss [rdi + MAN_ROLLOFF], xmm0
    movsd xmm0, [rsp + L_AN_SUMF]
    divsd xmm0, xmm3
    cvtsd2ss xmm0, xmm0
    movss [rdi + MAN_FLATNESS], xmm0
    movsd xmm0, [rsp + L_AN_SUME]
    cvtsd2ss xmm0, xmm0
    movss [rdi + MAN_ENERGY], xmm0
    xor eax, eax
    jmp .out

.short:
    mov eax, MEDIA_E_SHORT
    jmp .fail

.args:
    mov eax, MEDIA_E_ARGS
    jmp .fail
.work_cap:
    mov eax, MEDIA_E_WORK_CAP
    jmp .fail
.decode_err:
    mov eax, MEDIA_E_DECODE
    jmp .fail
.unsupported:
    mov eax, MEDIA_E_UNSUPPORTED
    jmp .fail
.analyze_err:
    mov eax, MEDIA_E_ANALYZE
.fail:
.out:
    add rsp, L_AN_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; ===========================================================================
; Video sample
; ===========================================================================
; media_sample_planes(rdi=dst, ecx=shift): the synthetic sample frame of
; apps/media_cmds.inc as u16 planes at dst (Y, then U and V, tightly packed;
; MEDIA_SAMPLE_SRC_BYTES): Y = (2x + 2y) << shift, U = 96 << shift,
; V = 160 << shift.  Shift 0 is the 8-bit AV1 sample, 2 the 10-bit AV2
; sample.  Leaf; clobbers rax, rcx, rdx, rdi, r9, r10.
media_sample_planes:
    mov r9d, ecx                    ; shift
    xor r10d, r10d                  ; y
.y_row:
    xor edx, edx                    ; x
.y_col:
    lea eax, [r10 + rdx]
    add eax, eax
    mov ecx, r9d
    shl eax, cl
    mov [rdi], ax
    add rdi, 2
    inc edx
    cmp edx, MEDIA_SAMPLE_DIM
    jb .y_col
    inc r10d
    cmp r10d, MEDIA_SAMPLE_DIM
    jb .y_row
    mov ecx, r9d
    mov eax, 96
    shl eax, cl
    mov ecx, MEDIA_SAMPLE_C_BYTES / 2
    rep stosw
    mov ecx, r9d
    mov eax, 160
    shl eax, cl
    mov ecx, MEDIA_SAMPLE_C_BYTES / 2
    rep stosw
    ret

; Heap block (aligned to 64): encoder work, source planes, encoded stream.
L_VS_PARAMS   = 0               ; AV1_ENC_PARAMS
L_VS_SRC      = 32              ; AV1_FRAME
L_VS_RECON    = L_VS_SRC + AV1_FRAME_SIZE    ; AV1_FRAME
L_VS_OUT      = L_VS_RECON + AV1_FRAME_SIZE  ; AV1_ENC_OUT
L_VS_BLOCK    = L_VS_OUT + 16
L_VS_OUTP     = L_VS_BLOCK + 8
L_VS_LOCAL    = L_VS_OUTP + 16  ; = 8 mod 16 below the six pushes
assert L_VS_LOCAL mod 16 = 8

app_media_video_sample:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, L_VS_LOCAL
    mov r12, rdi                    ; path
    mov [rsp + L_VS_OUTP], rsi
    mov qword [rsp + L_VS_BLOCK], 0
    test rsi, rsi
    jz .args
    mov qword [rsi], 0
    test r12, r12
    jz .args

    mov dword [rsp + L_VS_PARAMS + AV1_ENC_PARAMS.width], MEDIA_SAMPLE_DIM
    mov dword [rsp + L_VS_PARAMS + AV1_ENC_PARAMS.height], MEDIA_SAMPLE_DIM
    mov dword [rsp + L_VS_PARAMS + AV1_ENC_PARAMS.bit_depth], 8
    mov dword [rsp + L_VS_PARAMS + AV1_ENC_PARAMS.mono_chrome], 0
    mov dword [rsp + L_VS_PARAMS + AV1_ENC_PARAMS.base_q_idx], MEDIA_SAMPLE_QIDX
    mov dword [rsp + L_VS_PARAMS + AV1_ENC_PARAMS.kf_interval], 0
    mov dword [rsp + L_VS_PARAMS + AV1_ENC_PARAMS.flags], AV1_ENC_FLAGS_ALL
    mov dword [rsp + L_VS_PARAMS + AV1_ENC_PARAMS.pad], 0
    lea rdi, [rsp + L_VS_PARAMS]
    call av1_enc_work_size
    test rax, rax
    jz .encode_err
    add rax, 63
    and rax, -64
    mov r13, rax                    ; encoder bytes
    lea rdi, [rax + MEDIA_SAMPLE_SRC_BYTES + MEDIA_SAMPLE_CAP + 48]
    call tlsf_alloc
    test rax, rax
    jz .nomem
    mov [rsp + L_VS_BLOCK], rax
    add rax, 63
    and rax, -64
    mov r14, rax                    ; encoder context
    lea r15, [rax + r13]            ; source planes, then the stream

    mov rdi, r15
    xor ecx, ecx                    ; 8-bit samples
    call media_sample_planes

    lea rdi, [rsp + L_VS_SRC]
    xor eax, eax
    mov ecx, AV1_FRAME_SIZE
    rep stosb
    mov [rsp + L_VS_SRC + AV1_FRAME.y], r15
    lea rax, [r15 + MEDIA_SAMPLE_Y_BYTES]
    mov [rsp + L_VS_SRC + AV1_FRAME.u], rax
    add rax, MEDIA_SAMPLE_C_BYTES
    mov [rsp + L_VS_SRC + AV1_FRAME.v], rax
    mov dword [rsp + L_VS_SRC + AV1_FRAME.stride_y], MEDIA_SAMPLE_DIM * 2
    mov dword [rsp + L_VS_SRC + AV1_FRAME.stride_uv], MEDIA_SAMPLE_DIM
    mov eax, MEDIA_SAMPLE_DIM
    mov [rsp + L_VS_SRC + AV1_FRAME.width], eax
    mov [rsp + L_VS_SRC + AV1_FRAME.height], eax
    mov [rsp + L_VS_SRC + AV1_FRAME.render_width], eax
    mov [rsp + L_VS_SRC + AV1_FRAME.render_height], eax
    mov dword [rsp + L_VS_SRC + AV1_FRAME.bit_depth], 8
    mov dword [rsp + L_VS_SRC + AV1_FRAME.subsampling_x], 1
    mov dword [rsp + L_VS_SRC + AV1_FRAME.subsampling_y], 1

    mov rdi, r14
    mov rsi, r13
    lea rdx, [rsp + L_VS_PARAMS]
    mov ecx, [cpu_caps]
    and ecx, CAP_AVX2               ; AV1_SIMD_AVX2 = CAP_AVX2 = 1
    call av1_enc_init
    test eax, eax
    jnz .encode_err
    mov rdi, r14
    lea rsi, [rsp + L_VS_SRC]
    lea rdx, [r15 + MEDIA_SAMPLE_SRC_BYTES]
    mov ecx, MEDIA_SAMPLE_CAP
    lea r8, [rsp + L_VS_OUT]
    lea r9, [rsp + L_VS_RECON]
    call av1_enc_frame
    cmp eax, AV1_ENOMEM
    je .encode_cap
    test eax, eax
    jnz .encode_err

    mov rdi, r12
    mov rsi, [rsp + L_VS_OUT + AV1_ENC_OUT.data]
    mov rdx, [rsp + L_VS_OUT + AV1_ENC_OUT.len]
    call app_media_write_file
    test eax, eax
    jnz .out
    mov rdx, [rsp + L_VS_OUTP]
    mov rax, [rsp + L_VS_OUT + AV1_ENC_OUT.len]
    mov [rdx], rax
    xor eax, eax
    jmp .out

.args:
    mov eax, MEDIA_E_ARGS
    jmp .out
.nomem:
    mov eax, MEDIA_E_NOMEM
    jmp .out
.encode_cap:
    mov eax, MEDIA_E_ENCODE_CAP
    jmp .out
.encode_err:
    mov eax, MEDIA_E_ENCODE
.out:
    mov ebx, eax
    mov rdi, [rsp + L_VS_BLOCK]
    test rdi, rdi
    jz .freed
    call tlsf_free
.freed:
    mov eax, ebx
    add rsp, L_VS_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; ===========================================================================
; Video probe
; ===========================================================================
L_VI_FILELEN = 32
L_VI_AV1     = 40               ; AV1_PROBE
L_VI_LOCAL   = 88

app_media_videoinfo:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, L_VI_LOCAL
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx

    test r12, r12
    jz .args
    test r13, r13
    jz .args
    test r15, r15
    jz .args

    mov rdi, r15
    xor eax, eax
    mov ecx, MVI_SIZE / 8
    rep stosq

    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    lea rcx, [rsp + L_VI_FILELEN]
    call media_load_file
    test eax, eax
    jnz .out

    mov rdi, r13
    mov rsi, [rsp + L_VI_FILELEN]
    xor edx, edx
    call media_sniff
    cmp eax, MEDIA_KIND_AV2_OBU
    je .av2
    cmp eax, MEDIA_KIND_AV1_OBU
    jne .probe_err
    mov rdi, r13
    mov rsi, [rsp + L_VI_FILELEN]
    lea rdx, [rsp + L_VI_AV1]
    call av1_probe
    cmp eax, AV1_EUNSUPPORTED
    je .format_err
    test eax, eax
    jnz .probe_err
    mov dword [r15 + MVI_KIND], MVI_KIND_AV1
    mov eax, [rsp + L_VI_AV1 + AV1_PROBE.max_frame_width]
    mov [r15 + MVI_WIDTH], eax
    mov eax, [rsp + L_VI_AV1 + AV1_PROBE.max_frame_height]
    mov [r15 + MVI_HEIGHT], eax
    mov eax, [rsp + L_VI_AV1 + AV1_PROBE.bit_depth]
    mov [r15 + MVI_BITDEPTH], eax
    mov eax, MVI_FMT_420
    mov ecx, MVI_FMT_MONO
    cmp dword [rsp + L_VI_AV1 + AV1_PROBE.mono_chrome], 0
    cmovne eax, ecx
    mov [r15 + MVI_FORMAT], eax
    mov eax, [rsp + L_VI_AV1 + AV1_PROBE.seq_profile]
    mov [r15 + MVI_PROFILE], eax
    xor eax, eax
    mov ecx, MVI_F_STILL
    cmp dword [rsp + L_VI_AV1 + AV1_PROBE.still_picture], 0
    cmovne eax, ecx
    mov [r15 + MVI_FLAGS], eax
    jmp .bytes
.av2:
    mov rdi, r13
    mov rsi, [rsp + L_VI_FILELEN]
    mov rdx, r15
    call media_av2_info
    test eax, eax
    jnz .out
.bytes:
    mov eax, [rsp + L_VI_FILELEN]
    mov [r15 + MVI_FILE_BYTES], eax
    xor eax, eax
    jmp .out

.probe_err:
    mov eax, MEDIA_E_PROBE
    jmp .out
.format_err:
    mov eax, MEDIA_E_VIDEO_FORMAT
    jmp .out
.args:
    mov eax, MEDIA_E_ARGS
.out:
    add rsp, L_VI_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; ===========================================================================
; Video frame export
; ===========================================================================
; Outgoing stack arguments (yuv420u16_to_bgrx: 9, png_encode: 4) occupy
; [rsp + 0, rsp + 72).
L_VX_FILELEN  = 80
L_VX_OUTLEN   = 88
L_VX_STRIDE   = 96              ; RGBA row bytes
L_VX_RGBANEED = 104             ; RGBA bytes
L_VX_BLOCK    = 112             ; TLSF block holding the decoder work area
L_VX_KIND     = 120             ; u32 MVI_KIND_*
L_VX_VIEW     = 128             ; media_video_frame
L_VX_LOCAL    = L_VX_VIEW + MVF_SIZE
assert L_VX_LOCAL mod 16 = 8

app_media_video_export:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, L_VX_LOCAL
    mov qword [rsp + L_VX_BLOCK], 0
    mov r12, rdi                    ; input path
    mov r13, rsi                    ; output path
    mov r14, rdx                    ; media_video_io
    mov r15, rcx                    ; media_video_result

    test r12, r12
    jz .args
    test r13, r13
    jz .args
    test r14, r14
    jz .args
    test r15, r15
    jz .args

    mov rdi, r15
    xor eax, eax
    mov ecx, MVR_SIZE / 8
    rep stosq

    cmp qword [r14 + MVIO_IN_BUF], 0
    je .args
    cmp qword [r14 + MVIO_RGBA_BUF], 0
    je .args
    cmp qword [r14 + MVIO_OUT_BUF], 0
    je .args
    cmp qword [r14 + MVIO_WORK_BUF], 0
    je .args
    mov rdi, r13
    call media_path_len
    cmp eax, 0
    jl .path_err

    mov rdi, r12
    mov rsi, [r14 + MVIO_IN_BUF]
    mov rdx, [r14 + MVIO_IN_CAP]
    lea rcx, [rsp + L_VX_FILELEN]
    call media_load_file
    test eax, eax
    jnz .fail

    ; The first output frame, decoded by the identified codec; its work
    ; area is the TLSF block recorded in L_VX_BLOCK.
    mov rdi, [r14 + MVIO_IN_BUF]
    mov rsi, [rsp + L_VX_FILELEN]
    xor edx, edx
    call media_sniff
    mov dword [rsp + L_VX_KIND], MVI_KIND_AV1
    cmp eax, MEDIA_KIND_AV1_OBU
    je .identified
    mov dword [rsp + L_VX_KIND], MVI_KIND_AV2
    cmp eax, MEDIA_KIND_AV2_OBU
    jne .probe_err
.identified:
    mov rdi, [r14 + MVIO_IN_BUF]
    mov rsi, [rsp + L_VX_FILELEN]
    lea rdx, [rsp + L_VX_VIEW]
    lea rcx, [rsp + L_VX_BLOCK]
    cmp eax, MEDIA_KIND_AV1_OBU
    je .av1
    call media_av2_first_frame
    jmp .decoded
.av1:
    call media_av1_first_frame
.decoded:
    test eax, eax
    jnz .fail

    mov eax, [rsp + L_VX_KIND]
    mov [r15 + MVR_KIND], eax
    mov eax, [rsp + L_VX_VIEW + MVF_WIDTH]
    mov [r15 + MVR_WIDTH], eax
    mov eax, [rsp + L_VX_VIEW + MVF_HEIGHT]
    mov [r15 + MVR_HEIGHT], eax
    mov eax, [rsp + L_VX_VIEW + MVF_BITDEPTH]
    mov [r15 + MVR_BITDEPTH], eax
    mov eax, [rsp + L_VX_VIEW + MVF_MATRIX]
    mov [r15 + MVR_MATRIX], eax
    mov eax, MVI_FMT_420
    mov ecx, MVI_FMT_MONO
    cmp qword [rsp + L_VX_VIEW + MVF_U], 0
    cmove eax, ecx
    mov [r15 + MVR_SRC_FORMAT], eax
    mov eax, [rsp + L_VX_FILELEN]
    mov [r15 + MVR_IN_BYTES], eax
    mov eax, [rsp + L_VX_VIEW + MVF_FLAGS]
    xor ecx, ecx
    mov edx, MVR_F_FULL_RANGE
    cmp dword [rsp + L_VX_VIEW + MVF_RANGE], 0
    cmovne ecx, edx
    or eax, ecx
    mov [r15 + MVR_FLAGS], eax

    ; RGBA stride and size.
    mov eax, [rsp + L_VX_VIEW + MVF_WIDTH]
    shl rax, 2
    mov [rsp + L_VX_STRIDE], rax
    mov ecx, [rsp + L_VX_VIEW + MVF_HEIGHT]
    imul rax, rcx
    mov [rsp + L_VX_RGBANEED], rax
    mov [r15 + MVR_RGBA_BYTES], rax
    cmp rax, [r14 + MVIO_RGBA_CAP]
    ja .rgba_cap

    ; The decoder's u16 planes become BGRX in rgba_buf through the frame's
    ; matrix and range (left-sited bilinear chroma), with the AVX2 kernel
    ; when the platform enabled it.
    mov rdi, [r14 + MVIO_RGBA_BUF]
    mov rsi, [rsp + L_VX_STRIDE]
    mov rdx, [rsp + L_VX_VIEW + MVF_Y]
    mov ecx, [rsp + L_VX_VIEW + MVF_STRIDE_Y]
    mov r8, [rsp + L_VX_VIEW + MVF_U]
    mov r9, [rsp + L_VX_VIEW + MVF_V]
    mov eax, [rsp + L_VX_VIEW + MVF_STRIDE_UV]
    mov [rsp + 0], rax
    mov eax, [rsp + L_VX_VIEW + MVF_WIDTH]
    mov [rsp + 8], rax
    mov eax, [rsp + L_VX_VIEW + MVF_HEIGHT]
    mov [rsp + 16], rax
    mov eax, [rsp + L_VX_VIEW + MVF_BITDEPTH]
    mov [rsp + 24], rax
    mov eax, [rsp + L_VX_VIEW + MVF_MATRIX]
    mov [rsp + 32], rax
    mov eax, [rsp + L_VX_VIEW + MVF_RANGE]
    mov [rsp + 40], rax
    mov eax, [cpu_caps]
    and eax, CAP_AVX2               ; YUV_SIMD_AVX2 = 1
    mov [rsp + 48], rax
    mov qword [rsp + 56], 0         ; rows [0, height)
    mov eax, [rsp + L_VX_VIEW + MVF_HEIGHT]
    mov [rsp + 64], rax
    call yuv420u16_to_bgrx
    test eax, eax
    jnz .format_err
    ; The frame's samples are consumed: release the decoder now.
    mov rdi, [rsp + L_VX_BLOCK]
    mov qword [rsp + L_VX_BLOCK], 0
    call tlsf_free

    ; BGRX -> RGBA in place: the dword X:R:G:B becomes X:B:G:R (X = 255).
    mov rdi, [r14 + MVIO_RGBA_BUF]
    mov rcx, [rsp + L_VX_RGBANEED]
    shr rcx, 2
.swizzle:
    mov eax, [rdi]
    bswap eax
    ror eax, 8
    mov [rdi], eax
    add rdi, 4
    dec rcx
    jnz .swizzle

    ; PNG work requirement (codec_png.inc):
    ; PNG_ENCODE_WORK_BASE + (stride + 1) * height + stride.
    mov rax, [rsp + L_VX_STRIDE]
    inc rax
    mov ecx, [rsp + L_VX_VIEW + MVF_HEIGHT]
    imul rax, rcx
    add rax, [rsp + L_VX_STRIDE]
    add rax, PNG_ENCODE_WORK_BASE
    mov [r15 + MVR_WORK_NEEDED], rax
    cmp rax, [r14 + MVIO_WORK_CAP]
    ja .work_cap
    cmp qword [r14 + MVIO_OUT_CAP], 63
    jb .out_cap

    mov rdi, [r14 + MVIO_RGBA_BUF]
    mov esi, [rsp + L_VX_VIEW + MVF_WIDTH]
    mov edx, [rsp + L_VX_VIEW + MVF_HEIGHT]
    mov rcx, [rsp + L_VX_STRIDE]
    mov r8, [r14 + MVIO_OUT_BUF]
    mov r9, [r14 + MVIO_OUT_CAP]
    lea rax, [rsp + L_VX_OUTLEN]
    mov [rsp + 0], rax
    mov qword [rsp + 8], 1          ; RGBA8888
    mov rax, [r14 + MVIO_WORK_BUF]
    mov [rsp + 16], rax
    mov rax, [r14 + MVIO_WORK_CAP]
    mov [rsp + 24], rax
    call png_encode
    test eax, eax
    jz .png_ok
    cmp eax, CODEC_EBUDGET
    je .out_cap
    jmp .encode_err
.png_ok:
    mov rax, [rsp + L_VX_OUTLEN]
    test rax, rax
    jz .encode_err
    cmp rax, [r14 + MVIO_OUT_CAP]
    ja .out_cap

    mov rdi, r13
    mov rsi, [r14 + MVIO_OUT_BUF]
    mov rdx, [rsp + L_VX_OUTLEN]
    call app_media_write_file
    test eax, eax
    jnz .fail

    mov rax, [rsp + L_VX_OUTLEN]
    mov [r15 + MVR_OUT_BYTES], rax
    xor eax, eax
    jmp .out

.args:
    mov eax, MEDIA_E_ARGS
    jmp .fail
.probe_err:
    mov eax, MEDIA_E_PROBE
    jmp .fail
.format_err:
    mov eax, MEDIA_E_VIDEO_FORMAT
    jmp .fail
.path_err:
    mov eax, MEDIA_E_PATH
    jmp .fail
.rgba_cap:
    mov eax, MEDIA_E_RGBA_CAP
    jmp .fail
.work_cap:
    mov eax, MEDIA_E_WORK_CAP
    jmp .fail
.out_cap:
    mov eax, MEDIA_E_OUT_CAP
    jmp .fail
.encode_err:
    mov eax, MEDIA_E_ENCODE
.fail:
.out:
    mov ebx, eax
    mov rdi, [rsp + L_VX_BLOCK]
    test rdi, rdi
    jz .freed
    call tlsf_free
.freed:
    mov eax, ebx
    add rsp, L_VX_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; media_av1_first_frame(rdi=data, rsi=len, rdx=media_video_frame*,
; rcx=u64* block) -> eax MEDIA_*.  The AV1 step of app_media_video_export:
; av1_probe, a decoder for the sequence header's maximum frame size in a
; TLSF block (stored at *block as soon as it is allocated; the caller frees
; it on every path), temporal units in order until av1_dec_frame returns
; the first output frame, which fills the view.
L_A1_PROBE    = 0               ; AV1_PROBE
L_A1_FRAME    = 48              ; AV1_FRAME
L_A1_TULEN    = L_A1_FRAME + AV1_FRAME_SIZE
L_A1_LOCAL    = L_A1_TULEN + 16 ; = 8 mod 16 below the six pushes
assert L_A1_LOCAL mod 16 = 8

media_av1_first_frame:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, L_A1_LOCAL
    mov r12, rdi                    ; data
    mov r13, rsi                    ; len
    mov r14, rdx                    ; view
    mov r15, rcx                    ; block slot

    lea rdx, [rsp + L_A1_PROBE]
    call av1_probe
    cmp eax, AV1_EUNSUPPORTED
    je .format_err
    test eax, eax
    jnz .probe_err
    mov edi, [rsp + L_A1_PROBE + AV1_PROBE.max_frame_width]
    cmp edi, MEDIA_MAX_DIM
    ja .format_err
    mov esi, [rsp + L_A1_PROBE + AV1_PROBE.max_frame_height]
    cmp esi, MEDIA_MAX_DIM
    ja .format_err
    mov edx, 1                      ; one frame context: serial decode
    call av1_dec_work_size
    test rax, rax
    jz .format_err
    mov rbx, rax
    lea rdi, [rax + 48]             ; TLSF payloads are 16-byte aligned
    call tlsf_alloc
    test rax, rax
    jz .nomem
    mov [r15], rax
    add rax, 63
    and rax, -64
    mov rbp, rax                    ; decoder context
    mov rdi, rax
    mov rsi, rbx
    mov edx, [rsp + L_A1_PROBE + AV1_PROBE.max_frame_width]
    mov ecx, [rsp + L_A1_PROBE + AV1_PROBE.max_frame_height]
    mov r8d, 1
    mov r9d, [cpu_caps]
    and r9d, CAP_AVX2               ; AV1_SIMD_AVX2 = 1
    call av1_dec_init
    test eax, eax
    jnz .decode_err

    xor ebx, ebx                    ; position of the next temporal unit
.tu:
    mov rsi, r13
    sub rsi, rbx
    jz .decode_err                  ; stream ended without an output frame
    lea rdi, [r12 + rbx]
    lea rdx, [rsp + L_A1_TULEN]
    call av1_tu_length
    test eax, eax
    jnz .decode_err
    mov rdi, rbp
    lea rsi, [r12 + rbx]
    mov rdx, [rsp + L_A1_TULEN]
    call av1_dec_decode
    test eax, eax
    jnz .decode_err
    add rbx, [rsp + L_A1_TULEN]
    mov rdi, rbp
    lea rsi, [rsp + L_A1_FRAME]
    call av1_dec_frame
    cmp eax, AV1_ENOFRAME
    je .tu
    test eax, eax
    jnz .decode_err

    mov rax, [rsp + L_A1_FRAME + AV1_FRAME.y]
    mov [r14 + MVF_Y], rax
    mov rax, [rsp + L_A1_FRAME + AV1_FRAME.u]
    mov [r14 + MVF_U], rax
    mov rax, [rsp + L_A1_FRAME + AV1_FRAME.v]
    mov [r14 + MVF_V], rax
    mov eax, [rsp + L_A1_FRAME + AV1_FRAME.stride_y]
    mov [r14 + MVF_STRIDE_Y], eax
    mov eax, [rsp + L_A1_FRAME + AV1_FRAME.stride_uv]
    mov [r14 + MVF_STRIDE_UV], eax
    mov eax, [rsp + L_A1_FRAME + AV1_FRAME.width]
    mov [r14 + MVF_WIDTH], eax
    mov eax, [rsp + L_A1_FRAME + AV1_FRAME.height]
    mov [r14 + MVF_HEIGHT], eax
    mov eax, [rsp + L_A1_FRAME + AV1_FRAME.bit_depth]
    mov [r14 + MVF_BITDEPTH], eax
    mov eax, [rsp + L_A1_FRAME + AV1_FRAME.matrix]
    mov [r14 + MVF_MATRIX], eax
    mov eax, [rsp + L_A1_FRAME + AV1_FRAME.range]
    mov [r14 + MVF_RANGE], eax
    xor eax, eax
    mov ecx, MVR_F_KEY
    cmp dword [rsp + L_A1_FRAME + AV1_FRAME.frame_type], KEY_FRAME
    cmove eax, ecx
    mov [r14 + MVF_FLAGS], eax
    xor eax, eax
    jmp .ret
.probe_err:
    mov eax, MEDIA_E_PROBE
    jmp .ret
.format_err:
    mov eax, MEDIA_E_VIDEO_FORMAT
    jmp .ret
.nomem:
    mov eax, MEDIA_E_NOMEM
    jmp .ret
.decode_err:
    mov eax, MEDIA_E_VIDEO_DECODE
.ret:
    add rsp, L_A1_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ===========================================================================
; Pure-path self test
; ===========================================================================
if defined BOOT_DIAGNOSTICS
app_media_self_test:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 520

    ; 1: bounded path lengths.
    lea rdi, [self_abc]
    call media_path_len
    cmp eax, 3
    jne .fail1
    lea rdi, [self_24]
    call media_path_len
    cmp eax, MEDIA_PATH_MAX
    jne .fail2
    lea rdi, [self_25]
    call media_path_len
    cmp eax, -1
    jne .fail3

    xor eax, eax
    jmp .out
.fail1:
    mov eax, 1
    jmp .out
.fail2:
    mov eax, 2
    jmp .out
.fail3:
    mov eax, 3
.out:
    add rsp, 520
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret
end if


; app_media_trim_flac(rdi=in_path, rsi=out_path, rdx=start_frame,
;                     rcx=frames, r8=file_buf, r9=file_cap,
;                     [rsp+8]=pcm_buf, [rsp+16]=pcm_cap_slots) -> eax MEDIA_*
; Decodes the complete 16-bit FLAC file before reusing file_buf as the
; encoded output. The selected s32 samples are compacted into s16 pcm_buf
; and the new stream replaces out_path through the native filesystem.
public app_media_trim_flac
app_media_trim_flac:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 144
    mov r12, rdi                    ; in path
    mov r13, rsi                    ; out path
    mov r14, rdx                    ; start frame
    mov r15, rcx                    ; requested frames
    mov rbx, r8                     ; file buffer
    mov [rsp + 112], r9             ; file cap
    mov r10, [rbp + 16]             ; pcm buffer
    mov [rsp + 120], r10
    mov r11, [rbp + 24]             ; pcm cap slots
    mov [rsp + 128], r11
    mov [rsp + 136], rbx           ; reusable file buffer
    test r12, r12
    jz .args
    test r13, r13
    jz .args
    test rbx, rbx
    jz .args
    cmp qword [rsp + 120], 0
    je .args
    mov rdi, r12
    mov rsi, rbx
    mov rdx, [rsp + 112]
    lea rcx, [rsp + 0]             ; file length
    call media_load_file
    test eax, eax
    jnz .out
    mov rdi, rbx
    mov rsi, [rsp + 0]
    mov rdx, [rsp + 120]
    mov rcx, [rsp + 128]
    lea r8, [rsp + 8]              ; flac_info
    call media_decode_flac
    test eax, eax
    jnz .out
    mov eax, [rsp + 8 + MEDIA_FLAC_BPS]
    cmp eax, 16
    jne .unsupported
    mov eax, [rsp + 8 + MEDIA_FLAC_CH]
    cmp eax, 1
    jb .unsupported
    cmp eax, 2
    ja .unsupported
    mov ebx, eax                   ; channels
    mov rax, [rsp + 8 + MEDIA_FLAC_INFO_USED]
    xor edx, edx
    div rbx                        ; rax = decoded frames
    test rax, rax
    jz .unsupported
    cmp r14, rax
    ja .args
    sub rax, r14
    cmp r15, rax
    jbe .have_frames
    mov r15, rax
.have_frames:
    test r15, r15
    jz .args
    ; compact selected s32 slots to s16 at the start of pcm_buf
    mov rsi, [rsp + 120]
    mov rax, r14
    imul rax, rbx
    lea rsi, [rsi + rax*4]
    mov rdi, [rsp + 120]
    mov rcx, r15
    imul rcx, rbx
.compact:
    mov ax, [rsi]
    mov [rdi], ax
    add rsi, 4
    add rdi, 2
    dec rcx
    jnz .compact
    ; flac_encode(pcm, frames, channels, rate, dst, cap, &bytes, block)
    mov rdi, [rsp + 120]
    mov rsi, r15
    mov edx, ebx
    mov ecx, [rsp + 8 + MEDIA_FLAC_RATE]
    mov r8, [rsp + 136]
    mov r9, [rsp + 112]
    lea rax, [rsp + 0]             ; &bytes, reuse the dead input length
    push 0                         ; block size
    push rax
    call flac_encode
    add rsp, 16
    test eax, eax
    jz .encode_ok
    cmp eax, 3
    je .encode_cap
    mov eax, MEDIA_E_ENCODE
    jmp .out
.encode_cap:
    mov eax, MEDIA_E_ENCODE_CAP
    jmp .out
.encode_ok:
    mov rdi, r13
    mov rsi, [rsp + 136]
    mov rdx, [rsp + 0]             ; bytes written
    call app_media_write_file
    jmp .out
.args:
    mov eax, MEDIA_E_ARGS
    jmp .out
.unsupported:
    mov eax, MEDIA_E_UNSUPPORTED
.out:
    add rsp, 144
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

section '.rodata' align 16
media_two_pi:   dq 6.28318530717958647692
if defined BOOT_DIAGNOSTICS
self_abc:       db 'abc', 0
self_24:        db '123456789012345678901234', 0
self_25:        db '1234567890123456789012345', 0
end if
