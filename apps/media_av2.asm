; media_av2.asm - AV2 steps of the bounded native media commands.
;
; apps/media_cmds.asm owns the video commands (file loading, codec
; identification, presentation conversion, PNG output); this module is
; the part that speaks the AV2 codec contract (lib/media/av2_dec.inc).  It
; is a separate source because av1_dec.inc and av2_dec.inc define the same
; names (OBU types, CDF context layout, ...) with different values.  Status
; values, records and limits are those of apps/media_cmds.inc; nothing here
; keeps state.

format ELF64
use64

include 'apps/media_cmds.inc'
include 'lib/media/av2_dec.inc'

public media_av2_info
public media_av2_first_frame
public app_media_video_sample_av2

extrn tlsf_alloc
extrn tlsf_free
extrn app_media_write_file
extrn media_sample_planes

extrn av2_probe
extrn av2_dec_work_size
extrn av2_dec_init
extrn av2_dec_decode
extrn av2_dec_frame
extrn av2_enc_work_size
extrn av2_enc_init
extrn av2_enc_frame

section '.text' executable

; media_av2_info(rdi=data, rsi=len, rdx=media_videoinfo_result*) -> eax
; MEDIA_*.  The AV2 step of app_media_videoinfo: av2_probe's first sequence
; header fills every field except MVI_FILE_BYTES (on success only).
; Outside Main_420_10_IP0 (AV2_EUNSUPPORTED) is MEDIA_E_VIDEO_FORMAT; any
; other probe failure MEDIA_E_PROBE.
L_I2_PROBE    = 0               ; AV2_PROBE
L_I2_LOCAL    = 48

media_av2_info:
    push rbx
    sub rsp, L_I2_LOCAL
    mov rbx, rdx
    lea rdx, [rsp + L_I2_PROBE]
    call av2_probe
    cmp eax, AV2_EUNSUPPORTED
    je .format_err
    test eax, eax
    jnz .probe_err
    mov dword [rbx + MVI_KIND], MVI_KIND_AV2
    mov eax, [rsp + L_I2_PROBE + AV2_PROBE.max_width]
    mov [rbx + MVI_WIDTH], eax
    mov eax, [rsp + L_I2_PROBE + AV2_PROBE.max_height]
    mov [rbx + MVI_HEIGHT], eax
    mov eax, [rsp + L_I2_PROBE + AV2_PROBE.bit_depth]
    mov [rbx + MVI_BITDEPTH], eax
    mov eax, MVI_FMT_420
    mov ecx, MVI_FMT_MONO
    cmp dword [rsp + L_I2_PROBE + AV2_PROBE.monochrome], 0
    cmovne eax, ecx
    mov [rbx + MVI_FORMAT], eax
    mov eax, [rsp + L_I2_PROBE + AV2_PROBE.seq_profile_idc]
    mov [rbx + MVI_PROFILE], eax
    xor eax, eax
    mov ecx, MVI_F_STILL
    cmp dword [rsp + L_I2_PROBE + AV2_PROBE.still_picture], 0
    cmovne eax, ecx
    mov [rbx + MVI_FLAGS], eax
    xor eax, eax
    jmp .ret
.probe_err:
    mov eax, MEDIA_E_PROBE
    jmp .ret
.format_err:
    mov eax, MEDIA_E_VIDEO_FORMAT
.ret:
    add rsp, L_I2_LOCAL
    pop rbx
    ret

; media_av2_first_frame(rdi=data, rsi=len, rdx=media_video_frame*,
; rcx=u64* block) -> eax MEDIA_*.  The AV2 step of app_media_video_export:
; av2_probe, a decoder for the sequence header's maximum frame size in a
; TLSF block (stored at *block as soon as it is allocated; the caller frees
; it on every path), then the Annex B OBUs one per av2_dec_decode call (the
; output queue is drained after each, so it never fills) until
; av2_dec_frame returns the first output frame; when the data ends first,
; the end-of-bitstream flush (av2_dec_decode with len 0, spec 7.1) may
; output it.  The frame fills the view (MVF_FLAGS 0).  A malformed
; obu_length, a decoder error or a stream without an output frame is
; MEDIA_E_VIDEO_DECODE.
L_F2_PROBE    = 0               ; AV2_PROBE
L_F2_FRAME    = 48              ; AV2_FRAME
L_F2_LOCAL    = L_F2_FRAME + AV2_FRAME_SIZE  ; = 8 mod 16 below six pushes
assert L_F2_LOCAL mod 16 = 8

media_av2_first_frame:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, L_F2_LOCAL
    mov r12, rdi                    ; data
    mov r13, rsi                    ; len
    mov r14, rdx                    ; view
    mov r15, rcx                    ; block slot

    lea rdx, [rsp + L_F2_PROBE]
    call av2_probe
    cmp eax, AV2_EUNSUPPORTED
    je .format_err
    test eax, eax
    jnz .probe_err
    mov edi, [rsp + L_F2_PROBE + AV2_PROBE.max_width]
    cmp edi, MEDIA_MAX_DIM
    ja .format_err
    mov esi, [rsp + L_F2_PROBE + AV2_PROBE.max_height]
    cmp esi, MEDIA_MAX_DIM
    ja .format_err
    call av2_dec_work_size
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
    mov edx, [rsp + L_F2_PROBE + AV2_PROBE.max_width]
    mov ecx, [rsp + L_F2_PROBE + AV2_PROBE.max_height]
    call av2_dec_init
    test eax, eax
    jnz .decode_err

    xor ebx, ebx                    ; position of the next OBU
.obu:
    cmp rbx, r13
    jae .flush
    ; Annex B obu_length (leb128), then the OBU of that many bytes.
    lea rsi, [r12 + rbx]
    mov rdx, r13
    sub rdx, rbx                    ; bytes available
    xor eax, eax                    ; obu_length
    xor ecx, ecx                    ; 7 * i
    xor r8d, r8d                    ; leb128 bytes
.leb:
    cmp r8, rdx
    jae .decode_err
    movzx r9d, byte [rsi + r8]
    inc r8
    mov r10d, r9d
    and r10d, 0x7f
    shl r10, cl
    or rax, r10
    test r9d, 0x80
    jz .leb_done
    add ecx, 7
    cmp ecx, 56
    jb .leb
    jmp .decode_err                 ; leb128 longer than 8 bytes
.leb_done:
    sub rdx, r8
    cmp rax, rdx
    ja .decode_err
    lea rdx, [rax + r8]             ; obu_length field and the OBU
    add rbx, rdx
    mov rdi, rbp
    call av2_dec_decode
    test eax, eax
    jnz .decode_err
    mov rdi, rbp
    lea rsi, [rsp + L_F2_FRAME]
    call av2_dec_frame
    cmp eax, AV2_ENOFRAME
    je .obu
    test eax, eax
    jnz .decode_err
    jmp .frame
.flush:
    mov rdi, rbp
    xor esi, esi
    xor edx, edx
    call av2_dec_decode
    test eax, eax
    jnz .decode_err
    mov rdi, rbp
    lea rsi, [rsp + L_F2_FRAME]
    call av2_dec_frame
    test eax, eax
    jnz .decode_err                 ; AV2_ENOFRAME: no output frame at all

.frame:
    mov rax, [rsp + L_F2_FRAME + AV2_FRAME.y]
    mov [r14 + MVF_Y], rax
    mov rax, [rsp + L_F2_FRAME + AV2_FRAME.u]
    mov [r14 + MVF_U], rax
    mov rax, [rsp + L_F2_FRAME + AV2_FRAME.v]
    mov [r14 + MVF_V], rax
    mov eax, [rsp + L_F2_FRAME + AV2_FRAME.stride_y]
    mov [r14 + MVF_STRIDE_Y], eax
    mov eax, [rsp + L_F2_FRAME + AV2_FRAME.stride_uv]
    mov [r14 + MVF_STRIDE_UV], eax
    mov eax, [rsp + L_F2_FRAME + AV2_FRAME.width]
    mov [r14 + MVF_WIDTH], eax
    mov eax, [rsp + L_F2_FRAME + AV2_FRAME.height]
    mov [r14 + MVF_HEIGHT], eax
    mov eax, [rsp + L_F2_FRAME + AV2_FRAME.bit_depth]
    mov [r14 + MVF_BITDEPTH], eax
    mov eax, [rsp + L_F2_FRAME + AV2_FRAME.matrix]
    mov [r14 + MVF_MATRIX], eax
    mov eax, [rsp + L_F2_FRAME + AV2_FRAME.range]
    mov [r14 + MVF_RANGE], eax
    mov dword [r14 + MVF_FLAGS], 0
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
    add rsp, L_F2_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; app_media_video_sample_av2(rdi=path, rsi=u64* bytes) -> eax MEDIA_*.
; See apps/media_cmds.inc.  Heap block (aligned to 64): encoder work, source
; planes (media_sample_planes), encoded stream.
L_S2_PARAMS   = 0               ; AV2_ENC_PARAMS
L_S2_SRC      = 32              ; AV2_FRAME
L_S2_RECON    = L_S2_SRC + AV2_FRAME_SIZE    ; AV2_FRAME
L_S2_OUT      = L_S2_RECON + AV2_FRAME_SIZE  ; AV2_ENC_OUT
L_S2_BLOCK    = L_S2_OUT + 16
L_S2_OUTP     = L_S2_BLOCK + 8
L_S2_LOCAL    = L_S2_OUTP + 16  ; = 8 mod 16 below the six pushes
assert L_S2_LOCAL mod 16 = 8

app_media_video_sample_av2:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, L_S2_LOCAL
    mov r12, rdi                    ; path
    mov [rsp + L_S2_OUTP], rsi
    mov qword [rsp + L_S2_BLOCK], 0
    test rsi, rsi
    jz .args
    mov qword [rsi], 0
    test r12, r12
    jz .args

    mov dword [rsp + L_S2_PARAMS + AV2_ENC_PARAMS.width], MEDIA_SAMPLE_DIM
    mov dword [rsp + L_S2_PARAMS + AV2_ENC_PARAMS.height], MEDIA_SAMPLE_DIM
    mov dword [rsp + L_S2_PARAMS + AV2_ENC_PARAMS.bit_depth], 10
    mov dword [rsp + L_S2_PARAMS + AV2_ENC_PARAMS.mono_chrome], 0
    mov dword [rsp + L_S2_PARAMS + AV2_ENC_PARAMS.base_q_idx], MEDIA_SAMPLE_AV2_QIDX
    mov dword [rsp + L_S2_PARAMS + AV2_ENC_PARAMS.flags], AV2_ENC_FLAGS_ALL
    lea rdi, [rsp + L_S2_PARAMS]
    call av2_enc_work_size
    test rax, rax
    jz .encode_err
    add rax, 63
    and rax, -64
    mov r13, rax                    ; encoder bytes
    lea rdi, [rax + MEDIA_SAMPLE_SRC_BYTES + MEDIA_SAMPLE_CAP + 48]
    call tlsf_alloc
    test rax, rax
    jz .nomem
    mov [rsp + L_S2_BLOCK], rax
    add rax, 63
    and rax, -64
    mov r14, rax                    ; encoder context
    lea r15, [rax + r13]            ; source planes, then the stream

    mov rdi, r15
    mov ecx, 2                      ; 10-bit samples
    call media_sample_planes

    lea rdi, [rsp + L_S2_SRC]
    xor eax, eax
    mov ecx, AV2_FRAME_SIZE
    rep stosb
    mov [rsp + L_S2_SRC + AV2_FRAME.y], r15
    lea rax, [r15 + MEDIA_SAMPLE_Y_BYTES]
    mov [rsp + L_S2_SRC + AV2_FRAME.u], rax
    add rax, MEDIA_SAMPLE_C_BYTES
    mov [rsp + L_S2_SRC + AV2_FRAME.v], rax
    mov dword [rsp + L_S2_SRC + AV2_FRAME.stride_y], MEDIA_SAMPLE_DIM * 2
    mov dword [rsp + L_S2_SRC + AV2_FRAME.stride_uv], MEDIA_SAMPLE_DIM
    mov eax, MEDIA_SAMPLE_DIM
    mov [rsp + L_S2_SRC + AV2_FRAME.width], eax
    mov [rsp + L_S2_SRC + AV2_FRAME.height], eax
    mov dword [rsp + L_S2_SRC + AV2_FRAME.bit_depth], 10
    mov dword [rsp + L_S2_SRC + AV2_FRAME.subsampling_x], 1
    mov dword [rsp + L_S2_SRC + AV2_FRAME.subsampling_y], 1
    mov dword [rsp + L_S2_SRC + AV2_FRAME.num_planes], 3

    mov rdi, r14
    mov rsi, r13
    lea rdx, [rsp + L_S2_PARAMS]
    call av2_enc_init
    test eax, eax
    jnz .encode_err
    mov rdi, r14
    lea rsi, [rsp + L_S2_SRC]
    lea rdx, [r15 + MEDIA_SAMPLE_SRC_BYTES]
    mov ecx, MEDIA_SAMPLE_CAP
    lea r8, [rsp + L_S2_OUT]
    lea r9, [rsp + L_S2_RECON]
    call av2_enc_frame
    cmp eax, AV2_ENOMEM
    je .encode_cap
    test eax, eax
    jnz .encode_err

    mov rdi, r12
    mov rsi, [rsp + L_S2_OUT + AV2_ENC_OUT.data]
    mov rdx, [rsp + L_S2_OUT + AV2_ENC_OUT.len]
    call app_media_write_file
    test eax, eax
    jnz .out
    mov rdx, [rsp + L_S2_OUTP]
    mov rax, [rsp + L_S2_OUT + AV2_ENC_OUT.len]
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
    mov rdi, [rsp + L_S2_BLOCK]
    test rdi, rdi
    jz .freed
    call tlsf_free
.freed:
    mov eax, ebx
    add rsp, L_S2_LOCAL
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret
