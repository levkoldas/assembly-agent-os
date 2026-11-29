; codec_webp.asm - WebP container, frame iterator, alpha planes, chroma
; upsampling/colour conversion and animation composition.
;
; Container: RFC 9649 "WebP Image Format" sections 2.6-2.7 (RIFF header,
; simple lossy 'VP8 ', simple lossless 'VP8L', extended 'VP8X' with
; 'ALPH', 'ANIM', 'ANMF' and skipped 'ICCP'/'EXIF'/'XMP '/unknown chunks).
; Lossy frames: RFC 6386 key frames decoded by webp_vp8.asm; lossless
; frames and lossless alpha: webp_vp8l.asm.
;
; Alpha ('ALPH', RFC 9649 section 2.7.1.2): compression 0 (raw) or 1
; (lossless image stream; alpha = green), then the spatial predictor named
; by the filtering method is undone row by row: horizontal (left, the first
; pixel of a row predicted from the pixel above), vertical (above), gradient
; (clip(left + above - above-left)); the first row is always horizontal
; from 0.  Pre-processing (level reduction) needs no decoder action.
;
; Chroma upsampling and RGB conversion reproduce libwebp's default
; ("fancy") path bit-exactly (src/dsp/upsampling.c, src/dsp/yuv.h,
; src/dec/io_dec.c EmitFancyRGB): each output row pair (2k-1, 2k) is
; interpolated between chroma rows k-1 and k with the 9-3-3-1 kernel
;   near = (9a + 3b + 3c + d + 8) / 16 evaluated as
;   diag = (a + b + c + d + 8 + 2(b + c)) >> 3, out = (diag + a) >> 1,
; the first row and the last row of an even-height picture use their own
; chroma row twice, columns 0 and the last of an even width use
; (3a + b + 2) >> 2; then BT.601 limited range in 14-bit fixed point
;   R = clip((19077 y >> 8) + (26149 v >> 8) - 14234) >> 6
;   G = clip((19077 y >> 8) - (6419 u >> 8) - (13320 v >> 8) + 8708) >> 6
;   B = clip((19077 y >> 8) + (33050 u >> 8) - 17685) >> 6
; (SSE2: PMULHUW on y << 8, eight pixels per step, B in unsigned
; saturating arithmetic exactly as the C reference).
;
; Animation composition follows libwebp's WebPAnimDecoder (see
; codec_webp.inc for the key-frame rule and the blend operator).  The
; canvas holds the previous frame; frame n's pixels are decoded into work
; memory first, so an out-of-budget frame leaves the canvas untouched.
;
; Work memory (per frame): frame context + graph arrays + lossy: alpha
; plane + lossless alpha decode (the alpha node runs beside the VP8 nodes)
; + VP8 planes, contexts and row slots + one upsampling-row participant
; block + blend source; lossless: webp_vp8l_work_size.  Complexity O(file bytes) for the structural pass,
; O(pixels) per frame.

format ELF64
use64

include 'lib/media/webp_priv.inc'
include 'lib/containers/dag.inc'

public webp_info
public webp_begin
public webp_frame_start
public webp_frame_node
public webp_frame_next
public webp_rebind
public webp_arena_alloc
public webp_arena_zero

extrn webp_vp8_setup
extrn webp_vp8_chunk
extrn webp_vp8_work_size
extrn webp_vp8l_decode
extrn webp_vp8l_work_size

TAG_RIFF        = 'RIFF'
TAG_WEBP        = 'WEBP'
TAG_VP8         = 'VP8 '
TAG_VP8L        = 'VP8L'
TAG_VP8X        = 'VP8X'
TAG_ALPH        = 'ALPH'
TAG_ANIM        = 'ANIM'
TAG_ANMF        = 'ANMF'

; Frame descriptor (internal).
FD_X            = 0             ; u32 rectangle on the canvas
FD_Y            = 4
FD_W            = 8
FD_H            = 12
FD_DURATION     = 16            ; u32 ms
FD_FLAGS        = 20            ; u32 WEBP_FF_BLEND | WEBP_FF_DISPOSE |
                                ;     WEBP_FF_ALPHA | WEBP_FF_LOSSLESS
FD_ALPH         = 24            ; u64 ALPH payload or 0
FD_ALPH_LEN     = 32            ; u64
FD_IMG          = 40            ; u64 VP8 / VP8L payload
FD_IMG_LEN      = 48            ; u64
FD_NEXT         = 56            ; u64 first byte after the frame
FD_WORK         = 64            ; u64 work bytes
FD_CW           = 72            ; u32 canvas width (input for ANMF)
FD_CH           = 76            ; u32 canvas height
FD_SIZE         = 80

; Structural scan result (internal): WEBP_INFO + iterator start.
SC_FIRST        = WEBPI_SIZE    ; u64 first frame's first chunk
SC_END          = WEBPI_SIZE + 8 ; u64 end of the RIFF payload
SC_ANIM         = WEBPI_SIZE + 16 ; u32 1 = ANMF frames
SC_SIZE         = WEBPI_SIZE + 24

section '.rodata' align 64

; webp_yuv_row multipliers and offsets (libwebp yuv_sse2.c constants).
yuv_k19077:     times 8 dw 19077
yuv_k26149:     times 8 dw 26149
yuv_k14234:     times 8 dw 14234
yuv_k33050:     times 8 dw 33050
yuv_k17685:     times 8 dw 17685
yuv_k6419:      times 8 dw 6419
yuv_k13320:     times 8 dw 13320
yuv_k8708:      times 8 dw 8708
yuv_ones:       times 16 db 0xff
ups_k8:         times 8 dw 8

section '.text' executable

; webp_rebind(rdi = WEBP_DEC, rsi = canvas holding the current composition)
webp_rebind:
    mov [rdi + WEBPD_CANVAS], rsi
    ret

; ---------------------------------------------------------------------------
; Work arena (webp_priv.inc).

; webp_arena_alloc(rdi=ARENA*, rsi=bytes) -> rax ptr | 0
webp_arena_alloc:
    push rcx
    lea rcx, [rsi + 63]
    and rcx, -64
    cmp qword [rdi + WA_NEED], 0
    jne .measure
    mov rax, [rdi + WA_CUR]
    add rcx, rax
    cmp rcx, [rdi + WA_END]
    ja .fail
    mov [rdi + WA_CUR], rcx
    pop rcx
    ret
.fail:
    sub rcx, [rdi + WA_BASE]
    mov [rdi + WA_NEED], rcx
    pop rcx
    xor eax, eax
    ret
.measure:
    add [rdi + WA_NEED], rcx
    pop rcx
    xor eax, eax
    ret

; webp_arena_zero(rdi=ptr, rsi=bytes)
webp_arena_zero:
    push rdi
    push rcx
    push rax
    mov rcx, rsi
    xor eax, eax
    rep stosb
    pop rax
    pop rcx
    pop rdi
    ret

; ---------------------------------------------------------------------------
; Structural parsing.

; webp_chunk(rdi=chunk, rsi=end) -> eax status, ecx = fourcc,
;   rdx = payload bytes, r8 = next chunk (payload padded to even size).
webp_chunk:
    mov rax, rsi
    sub rax, rdi
    cmp rax, 8
    jb .truncated
    mov ecx, [rdi]
    mov edx, [rdi + 4]
    lea r8, [rdx + 1]
    and r8, -2
    sub rax, 8
    cmp r8, rax
    ja .truncated
    lea r8, [rdi + 8 + r8]
    xor eax, eax
    ret
.truncated:
    mov eax, WEBP_E_TRUNCATED
    ret

; webp_image_desc(rdi=payload, rsi=bytes, ecx=fourcc, rdx=FD*) -> eax
; Validates a VP8 frame tag / VP8L header, records the payload and the
; bitstream size in FD_W/FD_H, sets WEBP_FF_LOSSLESS and the VP8L alpha
; hint.  Preserves rdx, rsi, rdi.
webp_image_desc:
    mov [rdx + FD_IMG], rdi
    mov [rdx + FD_IMG_LEN], rsi
    cmp ecx, TAG_VP8L
    je .lossless
    cmp rsi, 10
    jb .truncated
    movzx eax, word [rdi]
    movzx ecx, byte [rdi + 2]
    shl ecx, 16
    or eax, ecx                     ; frame tag
    test eax, 1
    jnz .format                     ; not a key frame
    mov ecx, eax
    shr ecx, 1
    and ecx, 7
    cmp ecx, 3
    ja .format                      ; profile
    test eax, 0x10
    jz .format                      ; invisible
    shr eax, 5                      ; first partition size
    cmp rax, rsi
    jae .format
    cmp word [rdi + 3], 0x019d
    jne .format
    cmp byte [rdi + 5], 0x2a
    jne .format
    movzx eax, word [rdi + 6]
    and eax, 0x3fff
    jz .format
    mov [rdx + FD_W], eax
    movzx eax, word [rdi + 8]
    and eax, 0x3fff
    jz .format
    mov [rdx + FD_H], eax
    xor eax, eax
    ret
.lossless:
    cmp rsi, 5
    jb .truncated
    cmp byte [rdi], 0x2f
    jne .format
    mov eax, [rdi + 1]
    test eax, 0xe0000000
    jnz .format                     ; version
    mov ecx, eax
    and ecx, 0x3fff
    inc ecx
    mov [rdx + FD_W], ecx
    mov ecx, eax
    shr ecx, 14
    and ecx, 0x3fff
    inc ecx
    mov [rdx + FD_H], ecx
    or dword [rdx + FD_FLAGS], WEBP_FF_LOSSLESS
    test eax, 0x10000000
    jz .ok
    or dword [rdx + FD_FLAGS], WEBP_FF_ALPHA
.ok:
    xor eax, eax
    ret
.truncated:
    mov eax, WEBP_E_TRUNCATED
    ret
.format:
    mov eax, WEBP_E_FORMAT
    ret

; webp_frame_desc(rdi=first chunk, rsi=end, rdx=FD*, ecx=anim) -> eax
; anim = 0: a still image - chunks up to the first VP8/VP8L, the first ALPH
; before it is the lossy alpha (ignored for VP8L), others are skipped.
; anim = 1: rdi is an ANMF chunk; its header gives the rectangle, which must
; lie inside FD_CW x FD_CH and match the bitstream size.
; Sets every FD field but FD_CW/FD_CH, including FD_NEXT and FD_WORK.
webp_frame_desc:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdx
    mov r12, rdi
    mov r13, rsi
    mov r14d, ecx
    xor eax, eax
    mov [rbx + FD_X], rax
    mov [rbx + FD_DURATION], eax
    mov [rbx + FD_FLAGS], eax
    mov [rbx + FD_ALPH], rax
    mov [rbx + FD_ALPH_LEN], rax
    mov [rbx + FD_IMG], rax
    test r14d, r14d
    jz .chunks
    mov rdi, r12
    mov rsi, r13
    call webp_chunk
    test eax, eax
    jnz .ret
    mov [rbx + FD_NEXT], r8
    cmp rdx, 16
    jb .format
    lea r12, [rdi + 8 + 16]         ; sub-chunks
    lea r13, [rdi + 8 + rdx]        ; ANMF payload end
    mov eax, [rdi + 8]
    and eax, 0xffffff
    add eax, eax
    mov [rbx + FD_X], eax
    mov eax, [rdi + 11]
    and eax, 0xffffff
    add eax, eax
    mov [rbx + FD_Y], eax
    mov eax, [rdi + 14]
    and eax, 0xffffff
    inc eax
    mov [rsp], eax                  ; ANMF width (checked below)
    mov eax, [rdi + 17]
    and eax, 0xffffff
    inc eax
    mov [rsp + 4], eax
    mov eax, [rdi + 20]
    and eax, 0xffffff
    mov [rbx + FD_DURATION], eax
    movzx eax, byte [rdi + 23]
    xor ecx, ecx
    test eax, 1
    jz .no_dispose
    or ecx, WEBP_FF_DISPOSE
.no_dispose:
    test eax, 2
    jnz .no_blend
    or ecx, WEBP_FF_BLEND
.no_blend:
    mov [rbx + FD_FLAGS], ecx
.chunks:
    cmp r12, r13
    jae .format                     ; no image chunk
    mov rdi, r12
    mov rsi, r13
    call webp_chunk
    test eax, eax
    jnz .ret
    mov r12, r8
    lea r15, [rdi + 8]
    cmp ecx, TAG_ALPH
    je .alph
    cmp ecx, TAG_VP8
    je .image
    cmp ecx, TAG_VP8L
    je .image
    jmp .chunks
.alph:
    cmp qword [rbx + FD_ALPH], 0
    jne .chunks
    mov [rbx + FD_ALPH], r15
    mov [rbx + FD_ALPH_LEN], rdx
    jmp .chunks
.image:
    test r14d, r14d
    jnz .image_desc
    mov [rbx + FD_NEXT], r8
.image_desc:
    mov rdi, r15
    mov rsi, rdx
    mov ebp, ecx
    mov rdx, rbx
    call webp_image_desc
    test eax, eax
    jnz .ret
    cmp ebp, TAG_VP8L
    jne .lossy_alpha
    cmp qword [rbx + FD_ALPH], 0
    je .dims
    test r14d, r14d
    jnz .format                     ; VP8L carries its own alpha
    mov qword [rbx + FD_ALPH], 0
    jmp .dims
.lossy_alpha:
    mov rdi, [rbx + FD_ALPH]
    test rdi, rdi
    jz .dims
    cmp qword [rbx + FD_ALPH_LEN], 1
    jbe .format
    movzx eax, byte [rdi]
    test eax, 0xc0
    jnz .format                     ; reserved bits
    mov ecx, eax
    and ecx, 3
    cmp ecx, 1
    ja .format                      ; compression method
    mov edx, eax
    shr edx, 4
    and edx, 3
    cmp edx, 1
    ja .format                      ; pre-processing
    or dword [rbx + FD_FLAGS], WEBP_FF_ALPHA
    test ecx, ecx
    jnz .dims
    mov eax, [rbx + FD_W]
    mov ecx, [rbx + FD_H]
    imul rax, rcx
    mov rcx, [rbx + FD_ALPH_LEN]
    dec rcx
    cmp rcx, rax
    jb .truncated
.dims:
    test r14d, r14d
    jz .work
    mov eax, [rbx + FD_W]
    cmp eax, [rsp]
    jne .format
    add eax, [rbx + FD_X]
    cmp eax, [rbx + FD_CW]
    ja .format
    mov eax, [rbx + FD_H]
    cmp eax, [rsp + 4]
    jne .format
    add eax, [rbx + FD_Y]
    cmp eax, [rbx + FD_CH]
    ja .format
.work:
    mov edi, [rbx + FD_W]
    mov esi, [rbx + FD_H]
    test dword [rbx + FD_FLAGS], WEBP_FF_LOSSLESS
    jz .lossy_work
    call webp_vp8l_work_size
    add rax, WX_SIZE + 64 + 64 + 64 ; frame context, one-node graph
    jmp .work_done
.lossy_work:
    call webp_vp8_work_size
    lea r15, [rax + WX_SIZE]        ; + frame context
    mov eax, [rbx + FD_W]
    lea rax, [rax*4 + 64 + 64]
    add r15, rax                    ; upsampling rows (participant block)
    mov edi, [rbx + FD_W]
    mov esi, [rbx + FD_H]
    call webp_graph_bytes
    lea r15, [r15 + rax + 64]       ; graph arrays
    test r14d, r14d
    jz .no_blend_buf
    mov eax, [rbx + FD_W]
    mov ecx, [rbx + FD_H]
    imul rax, rcx
    lea r15, [r15 + rax*4 + 64]     ; blend source
.no_blend_buf:
    mov rdi, [rbx + FD_ALPH]
    test rdi, rdi
    jz .no_alpha_work
    test byte [rdi], 3
    jz .alpha_plane
    mov edi, [rbx + FD_W]
    mov esi, [rbx + FD_H]
    call webp_vp8l_work_size
    add r15, rax                    ; the alpha node runs beside the VP8 nodes
.alpha_plane:
    mov eax, [rbx + FD_W]
    mov ecx, [rbx + FD_H]
    imul rax, rcx
    lea r15, [r15 + rax + 16 + 64]
.no_alpha_work:
    mov rax, r15
.work_done:
    add rax, 64                     ; work pointer alignment
    mov [rbx + FD_WORK], rax
    xor eax, eax
.ret:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.format:
    mov eax, WEBP_E_FORMAT
    jmp .ret
.truncated:
    mov eax, WEBP_E_TRUNCATED
    jmp .ret

; webp_scan(rdi=src, rsi=len, rdx=SCAN*) -> eax status
webp_scan:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, FD_SIZE + 8
    mov rbx, rdx
    mov r12, rdi
    xor eax, eax
    mov [rbx + WEBPI_FRAMES], eax
    mov [rbx + WEBPI_BGCOLOR], eax
    mov [rbx + WEBPI_FLAGS], eax
    mov [rbx + WEBPI_DURATION], rax
    mov [rbx + WEBPI_WORK], rax
    mov [rbx + SC_ANIM], eax
    mov dword [rbx + WEBPI_LOOP], 1
    cmp rsi, 20
    jb .truncated
    cmp dword [rdi], TAG_RIFF
    jne .format
    cmp dword [rdi + 8], TAG_WEBP
    jne .format
    mov eax, [rdi + 4]
    cmp eax, 12
    jb .format
    add rax, 8
    cmp rax, rsi
    ja .truncated
    lea r13, [rdi + rax]            ; RIFF end
    mov [rbx + SC_END], r13
    lea r14, [rdi + 12]
    mov [rbx + SC_FIRST], r14
    mov rdi, r14
    mov rsi, r13
    call webp_chunk
    test eax, eax
    jnz .ret
    cmp ecx, TAG_VP8X
    je .extended
    cmp ecx, TAG_VP8
    je .simple
    cmp ecx, TAG_VP8L
    jne .format
.simple:
    mov rdi, r14
    mov rsi, r13
    mov rdx, rsp
    xor ecx, ecx
    call webp_frame_desc
    test eax, eax
    jnz .ret
    mov eax, [rsp + FD_W]
    mov [rbx + WEBPI_WIDTH], eax
    mov eax, [rsp + FD_H]
    mov [rbx + WEBPI_HEIGHT], eax
    jmp .one_frame
.extended:
    cmp rdx, 10
    jne .format
    movzx ebp, byte [rdi + 8]       ; VP8X flags
    mov eax, [rdi + 12]
    and eax, 0xffffff
    inc eax
    mov [rbx + WEBPI_WIDTH], eax
    mov [rsp + FD_CW], eax
    mov ecx, [rdi + 15]
    and ecx, 0xffffff
    inc ecx
    mov [rbx + WEBPI_HEIGHT], ecx
    mov [rsp + FD_CH], ecx
    imul rax, rcx
    shr rax, 32
    jnz .format                     ; canvas area >= 2^32
    test ebp, 0x10
    jz .no_vp8x_alpha
    or dword [rbx + WEBPI_FLAGS], WEBP_F_ALPHA
.no_vp8x_alpha:
    mov r14, r8                     ; first chunk after VP8X
    mov [rbx + SC_FIRST], r14
    test ebp, 2
    jnz .animated
    mov rdi, r14
    mov rsi, r13
    mov rdx, rsp
    xor ecx, ecx
    call webp_frame_desc
    test eax, eax
    jnz .ret
    mov eax, [rsp + FD_W]
    cmp eax, [rbx + WEBPI_WIDTH]
    jne .format
    mov eax, [rsp + FD_H]
    cmp eax, [rbx + WEBPI_HEIGHT]
    jne .format
.one_frame:
    mov dword [rbx + WEBPI_FRAMES], 1
    call .account
    xor eax, eax
    jmp .ret
.animated:
    mov dword [rbx + SC_ANIM], 1
    or dword [rbx + WEBPI_FLAGS], WEBP_F_ANIMATION
    xor r15d, r15d                  ; ANIM seen
.anim_chunk:
    cmp r14, r13
    jae .anim_end
    mov rdi, r14
    mov rsi, r13
    call webp_chunk
    test eax, eax
    jnz .ret
    cmp ecx, TAG_ANIM
    je .anim
    cmp ecx, TAG_ANMF
    je .anmf
    cmp ecx, TAG_ALPH
    je .format
    cmp ecx, TAG_VP8
    je .format
    cmp ecx, TAG_VP8L
    je .format
    cmp ecx, TAG_VP8X
    je .format
    mov r14, r8
    jmp .anim_chunk
.anim:
    cmp rdx, 6
    jb .format
    test r15d, r15d
    jnz .anim_skip
    mov r15d, 1
    mov eax, [rdi + 8]
    mov [rbx + WEBPI_BGCOLOR], eax
    movzx eax, word [rdi + 12]
    mov [rbx + WEBPI_LOOP], eax
.anim_skip:
    mov r14, r8
    jmp .anim_chunk
.anmf:
    test r15d, r15d
    jz .format
    mov rdi, r14
    mov rsi, r13
    mov rdx, rsp
    mov ecx, 1
    call webp_frame_desc
    test eax, eax
    jnz .ret
    cmp dword [rbx + WEBPI_FRAMES], 0
    jne .not_first
    mov [rbx + SC_FIRST], r14
.not_first:
    inc dword [rbx + WEBPI_FRAMES]
    mov eax, [rsp + FD_DURATION]
    add [rbx + WEBPI_DURATION], rax
    call .account
    mov r14, [rsp + FD_NEXT]
    jmp .anim_chunk
.anim_end:
    cmp dword [rbx + WEBPI_FRAMES], 0
    je .format
    xor eax, eax
.ret:
    add rsp, FD_SIZE + 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.format:
    mov eax, WEBP_E_FORMAT
    jmp .ret
.truncated:
    mov eax, WEBP_E_TRUNCATED
    jmp .ret
; .account: fold the frame descriptor at [rsp + 8] into the info record.
.account:
    mov rax, [rsp + 8 + FD_WORK]
    cmp rax, [rbx + WEBPI_WORK]
    jbe .work_kept
    mov [rbx + WEBPI_WORK], rax
.work_kept:
    mov eax, [rsp + 8 + FD_FLAGS]
    test eax, WEBP_FF_ALPHA
    jz .no_alpha
    or dword [rbx + WEBPI_FLAGS], WEBP_F_ALPHA
.no_alpha:
    test eax, WEBP_FF_LOSSLESS
    jz .account_ret
    or dword [rbx + WEBPI_FLAGS], WEBP_F_LOSSLESS
.account_ret:
    ret

; ---------------------------------------------------------------------------
; webp_info(rdi=src, rsi=len, rdx=WEBP_INFO*) -> eax
webp_info:
    push rbx
    sub rsp, SC_SIZE
    mov rbx, rdx
    mov rdx, rsp
    call webp_scan
    test eax, eax
    jnz .ret
    mov ecx, WEBPI_SIZE / 8
    xor edx, edx
.copy:
    mov r8, [rsp + rdx*8]
    mov [rbx + rdx*8], r8
    inc edx
    cmp edx, ecx
    jb .copy
.ret:
    add rsp, SC_SIZE
    pop rbx
    ret

; webp_begin(rdi=WEBP_DEC*, rsi=src, rdx=len, rcx=canvas, r8=stride) -> eax
webp_begin:
    push rbx
    push r12
    push r13
    push r14
    sub rsp, SC_SIZE + 8
    mov rbx, rdi
    mov r12, rsi
    mov r13, rcx
    mov r14, r8
    mov rdi, rsi
    mov rsi, rdx
    mov rdx, rsp
    call webp_scan
    test eax, eax
    jnz .ret
    mov eax, [rsp + WEBPI_WIDTH]
    shl rax, 2
    cmp r14, rax
    jb .arg
    mov [rbx + WEBPD_SRC], r12
    mov rax, [rsp + SC_END]
    mov [rbx + WEBPD_END], rax
    mov [rbx + WEBPD_CANVAS], r13
    mov [rbx + WEBPD_STRIDE], r14
    mov rax, [rsp + SC_FIRST]
    mov [rbx + WEBPD_NEXT], rax
    mov rax, [rsp + WEBPI_WORK]
    mov [rbx + WEBPD_NEED], rax
    mov eax, [rsp + WEBPI_WIDTH]
    mov [rbx + WEBPD_WIDTH], eax
    mov eax, [rsp + WEBPI_HEIGHT]
    mov [rbx + WEBPD_HEIGHT], eax
    mov eax, [rsp + WEBPI_FRAMES]
    mov [rbx + WEBPD_FRAMES], eax
    mov eax, [rsp + SC_ANIM]
    mov [rbx + WEBPD_ANIM], eax
    xor eax, eax
    mov [rbx + WEBPD_INDEX], eax
    mov [rbx + WEBPD_STATE], eax
    mov [rbx + WEBPD_PREV_X], rax
    mov [rbx + WEBPD_PREV_W], rax
    mov [rbx + WEBPD_PREV_DISPOSE], rax
.ret:
    add rsp, SC_SIZE + 8
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.arg:
    mov eax, WEBP_E_ARG
    jmp .ret

; ---------------------------------------------------------------------------
; Frame graphs.  The frame context WX is the first allocation of the frame's
; arena (at the 64-aligned work start) and holds everything the nodes share.
WX_PIXELS       = WG_SIZE       ; u64 lossless pixels / blend source
WX_ALPHA        = WG_SIZE + 8   ; u64 alpha plane or 0
WX_ROWS0        = WG_SIZE + 16  ; u64 a participant block (webp_frame_next)
WX_DST          = WG_SIZE + 24  ; u64 conversion target (frame origin)
WX_DSTR         = WG_SIZE + 32  ; u64 its stride
WX_DEC          = WG_SIZE + 40  ; u64 WEBP_DEC*
WX_FRAME        = WG_SIZE + 48  ; u64 WEBP_FRAME*
WX_KEY          = WG_SIZE + 56  ; u32 key frame
WX_BLEND        = WG_SIZE + 60  ; u32 blend this frame
WX_FULL         = WG_SIZE + 64  ; u32 the frame covers the canvas
WX_CHUNKS       = WG_SIZE + 68  ; u32 wavefront chunks per macroblock row
WX_NALPHA       = WG_SIZE + 72  ; u32 1 with an alpha node
WX_ARENA        = 128           ; WA_SIZE
WX_FD           = WX_ARENA + WA_SIZE ; FD_SIZE
WX_PLANES       = WX_FD + FD_SIZE    ; VP8P_SIZE
WX_SIZE         = (WX_PLANES + VP8P_SIZE + 63) and not 63

if WX_NALPHA + 4 > WX_ARENA
    err "codec_webp: WX layout"
end if

; Node kinds (DAG_NODE_KIND; ARG0 = row, ARG1 = chunk)
WN_LOSSLESS     = 0             ; decode, compose and advance a VP8L frame
WN_ALPHA        = 1             ; ALPH plane
WN_CLEAR        = 2             ; canvas clearing before the frame
WN_MB           = 3             ; one wavefront chunk (webp_vp8_chunk)
WN_ROWS         = 4             ; output rows of a macroblock row
WN_DONE         = 5             ; iterator advance, WEBP_FRAME

; webp_graph_bytes(edi=width, esi=height) -> rax: graph arrays of a lossy
; frame: n = 3 + R (C + 1) nodes and 4 R C + 2 R + 1 successors for R
; macroblock rows and at most C = ceil(mbw / WEBP_MB_CHUNK) chunks a row.
; Clobbers rcx, rdx, r8.
webp_graph_bytes:
    lea eax, [rdi + 16 * WEBP_MB_CHUNK - 1]
    shr eax, 7                      ; C
    lea ecx, [rsi + 15]
    shr ecx, 4                      ; R
    lea edx, [rax + 1]
    imul edx, ecx
    add edx, 3                      ; nodes
    imul eax, ecx
    lea r8d, [rax*4 + 1]
    lea r8d, [r8 + rcx*2]           ; successors
    mov eax, edx
    shl rax, 5
    add rax, 63
    and rax, -64
    lea rcx, [r8*4 + 63]
    and rcx, -64
    add rax, rcx
    lea rcx, [rdx*4 + 63]
    and rcx, -64
    add rax, rcx
    ret
if WEBP_MB_CHUNK <> 8
    err "webp_graph_bytes divides by 16 * WEBP_MB_CHUNK"
end if

; ---------------------------------------------------------------------------
; webp_frame_start(rdi=WEBP_DEC*, rsi=WEBP_FRAME*, rdx=work, rcx=bytes)
;   -> eax: the next frame's graph in the WG header at (work + 63) & ~63
;   (codec_webp.inc).
FS_DEC          = 0
FS_FRAME        = 8
FS_WORK         = 16
FS_BYTES        = 24
FS_SIZE         = 32

webp_frame_start:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, FS_SIZE + 8
    mov rbx, rdi
    mov [rsp + FS_FRAME], rsi
    mov eax, [rbx + WEBPD_STATE]
    test eax, eax
    jnz .ret
    mov eax, [rbx + WEBPD_INDEX]
    cmp eax, [rbx + WEBPD_FRAMES]
    jb .more
    mov eax, WEBP_END
    mov [rbx + WEBPD_STATE], eax
    jmp .ret
.more:
    cmp rcx, [rbx + WEBPD_NEED]
    jb .budget
    ; the arena, then the context as its first allocation
    lea rbp, [rdx + 63]
    and rbp, -64                    ; WX
    add rcx, rdx
    lea rax, [rbp + WX_SIZE]
    cmp rax, rcx
    ja .budget
    mov rdi, rbp
    push rcx
    mov ecx, WX_SIZE / 8
    xor eax, eax
    rep stosq
    pop rcx
    mov [rbp + WX_ARENA + WA_BASE], rbp
    lea rax, [rbp + WX_SIZE]
    mov [rbp + WX_ARENA + WA_CUR], rax
    mov [rbp + WX_ARENA + WA_END], rcx
    mov [rbp + WX_DEC], rbx
    mov rax, [rsp + FS_FRAME]
    mov [rbp + WX_FRAME], rax
    ; locate the frame
    mov r12, [rbx + WEBPD_NEXT]
    mov r13, [rbx + WEBPD_END]
    mov eax, [rbx + WEBPD_WIDTH]
    mov [rbp + WX_FD + FD_CW], eax
    mov eax, [rbx + WEBPD_HEIGHT]
    mov [rbp + WX_FD + FD_CH], eax
    mov r15d, [rbx + WEBPD_ANIM]
    test r15d, r15d
    jz .describe
.find_anmf:
    mov rdi, r12
    mov rsi, r13
    call webp_chunk
    test eax, eax
    jnz .error
    cmp ecx, TAG_ANMF
    je .describe
    mov r12, r8
    jmp .find_anmf
.describe:
    mov rdi, r12
    mov rsi, r13
    lea rdx, [rbp + WX_FD]
    mov ecx, r15d
    call webp_frame_desc
    test eax, eax
    jnz .error
    ; key frame rule (libwebp anim_decode.c IsKeyFrame)
    mov r12d, [rbp + WX_FD + FD_X]
    mov r13d, [rbp + WX_FD + FD_Y]
    mov r14d, [rbp + WX_FD + FD_W]
    mov r15d, [rbp + WX_FD + FD_H]
    xor ecx, ecx                    ; full canvas
    cmp r14d, [rbx + WEBPD_WIDTH]
    jne .full_known
    cmp r15d, [rbx + WEBPD_HEIGHT]
    jne .full_known
    inc ecx
.full_known:
    mov [rbp + WX_FULL], ecx
    mov edx, 1                      ; key
    cmp dword [rbx + WEBPD_INDEX], 0
    je .key_known
    test ecx, ecx
    jz .not_full_key
    mov eax, [rbp + WX_FD + FD_FLAGS]
    test eax, WEBP_FF_ALPHA
    jz .key_known
    test eax, WEBP_FF_BLEND
    jz .key_known
.not_full_key:
    xor edx, edx
    cmp dword [rbx + WEBPD_PREV_DISPOSE], 0
    je .key_known
    cmp dword [rbx + WEBPD_PREV_KEY], 0
    jne .prev_key
    mov eax, [rbx + WEBPD_PREV_W]
    cmp eax, [rbx + WEBPD_WIDTH]
    jne .key_known
    mov eax, [rbx + WEBPD_PREV_H]
    cmp eax, [rbx + WEBPD_HEIGHT]
    jne .key_known
.prev_key:
    mov edx, 1
.key_known:
    mov [rbp + WX_KEY], edx
    xor eax, eax
    test edx, edx
    jnz .blend_known
    test dword [rbp + WX_FD + FD_FLAGS], WEBP_FF_BLEND
    setnz al
.blend_known:
    mov [rbp + WX_BLEND], eax
    ; the graph arrays are the next allocation
    test dword [rbp + WX_FD + FD_FLAGS], WEBP_FF_LOSSLESS
    jz .lossy
    lea rdi, [rbp + WX_ARENA]
    mov esi, 64 + 64 + 64           ; one node, one remaining entry
    call webp_arena_alloc
    test rax, rax
    jz .budget_arena
    mov [rbp + WG_NODES], rax
    mov [rbp + WG_SUCC], rax
    lea rcx, [rax + 64]
    mov [rbp + WG_REMAIN], rcx
    mov rdi, rax
    xor eax, eax
    mov ecx, DAG_NODE_SIZE / 8
    rep stosq                       ; WN_LOSSLESS, no edges
    mov dword [rbp + WG_NNODES], 1
    xor eax, eax
    jmp .ret
.lossy:
    mov edi, r14d
    mov esi, r15d
    call webp_graph_bytes
    mov rsi, rax
    lea rdi, [rbp + WX_ARENA]
    call webp_arena_alloc
    test rax, rax
    jz .budget_arena
    mov [rbp + WG_NODES], rax
    cmp qword [rbp + WX_FD + FD_ALPH], 0
    je .vp8
    mov eax, r14d
    imul rax, r15
    lea rsi, [rax + 16]
    lea rdi, [rbp + WX_ARENA]
    call webp_arena_alloc
    test rax, rax
    jz .budget_arena
    mov [rbp + WX_ALPHA], rax
    mov dword [rbp + WX_NALPHA], 1
.vp8:
    mov rdi, [rbp + WX_FD + FD_IMG]
    mov rsi, [rbp + WX_FD + FD_IMG_LEN]
    lea rdx, [rbp + WX_ARENA]
    lea rcx, [rbp + WX_PLANES]
    call webp_vp8_setup
    test eax, eax
    jnz .decode_error
    ; participant block 0: upsampling rows
    mov eax, r14d
    lea rax, [rax*4 + 64]
    mov [rbp + WG_PART], rax
    mov rsi, rax
    lea rdi, [rbp + WX_ARENA]
    call webp_arena_alloc
    test rax, rax
    jz .budget_arena
    mov [rbp + WX_ROWS0], rax
    ; conversion target: the canvas at the frame, or the blend source
    mov rdx, [rbx + WEBPD_CANVAS]
    mov eax, r13d
    imul rax, [rbx + WEBPD_STRIDE]
    add rdx, rax
    lea rdx, [rdx + r12*4]
    mov rcx, [rbx + WEBPD_STRIDE]
    cmp dword [rbp + WX_BLEND], 0
    je .target
    mov eax, r14d
    mov esi, r15d
    imul rsi, rax
    shl rsi, 2
    lea rdi, [rbp + WX_ARENA]
    call webp_arena_alloc
    test rax, rax
    jz .budget_arena
    mov [rbp + WX_PIXELS], rax
    mov rdx, rax
    mov ecx, r14d
    shl ecx, 2
.target:
    mov [rbp + WX_DST], rdx
    mov [rbp + WX_DSTR], rcx
    mov eax, 1
    cmp dword [rbp + WX_PLANES + VP8P_NPARTS], 1
    je .chunks
    mov eax, [rbp + WX_PLANES + VP8P_MBW]
    add eax, WEBP_MB_CHUNK - 1
    shr eax, 3
.chunks:
    mov [rbp + WX_CHUNKS], eax
    call webp_emit_lossy
    xor eax, eax
    jmp .ret
.budget:
    mov eax, WEBP_E_BUDGET
    jmp .ret
.budget_arena:
    mov eax, WEBP_E_BUDGET
.decode_error:
    mov rdi, rbx
    lea rsi, [rbp + WX_ARENA]
    call webp_fail
    jmp .ret
.error:
    mov [rbx + WEBPD_STATE], eax
.ret:
    add rsp, FS_SIZE + 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; webp_fail(rdi=WEBP_DEC*, rsi=ARENA*, eax=status) -> eax status: a frame
; failed.  WEBP_E_BUDGET raises WEBPD_NEED to the measured bytes (the
; canvas and the iterator are unchanged); any other status becomes the
; decoder's sticky state - the first failure wins (LOCK CMPXCHG: graph
; nodes may fail concurrently).
webp_fail:
    cmp eax, WEBP_E_BUDGET
    jne .sticky
    mov rcx, [rsi + WA_NEED]
    add rcx, 64
    cmp rcx, [rdi + WEBPD_NEED]
    jbe .ret
    mov [rdi + WEBPD_NEED], rcx
.ret:
    ret
.sticky:
    mov edx, eax
    xor eax, eax
    lock cmpxchg [rdi + WEBPD_STATE], edx
    mov eax, edx
    ret

; webp_emit_lossy (rbp = WX): the lossy frame's graph.  Indices: alpha 0
; (when present, a = 1), clear a, chunk (r, c) a + 1 + r C + c, rows r
; a + 1 + R C + r, done a + 1 + R C + R.  Edges: alpha -> clear; clear ->
; every rows node; chunk (r, c) -> (r, c+1), -> (r+1, c-1) (c >= 1), the
; last chunk -> (r+1, C-1) and -> (r+N, 0) (token partition order; omitted
; where it equals one of the others: N = 1, C <= 2); the last chunk of row
; r -> rows r-1 (and rows R-1 for the last row); rows -> done.
EM_A            = 0             ; u32 a
EM_W            = 4             ; u32 first chunk index
EM_Y            = 8             ; u32 first rows index
EM_R            = 12            ; u32 R
EM_C            = 16            ; u32 C
EM_N            = 20            ; u32 N
EM_PART         = 24            ; u32 1: emit partition edges
EM_SIZE         = 32
webp_emit_lossy:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, EM_SIZE
    mov eax, [rbp + WX_NALPHA]
    mov [rsp + EM_A], eax
    lea ecx, [rax + 1]
    mov [rsp + EM_W], ecx
    mov edx, [rbp + WX_PLANES + VP8P_MBH]
    mov [rsp + EM_R], edx
    mov r8d, [rbp + WX_CHUNKS]
    mov [rsp + EM_C], r8d
    imul r8d, edx
    add ecx, r8d
    mov [rsp + EM_Y], ecx
    mov eax, [rbp + WX_PLANES + VP8P_NPARTS]
    mov [rsp + EM_N], eax
    mov dword [rsp + EM_PART], 1
    cmp eax, 1
    jne .part_set
    cmp dword [rsp + EM_C], 2
    ja .part_set
    mov dword [rsp + EM_PART], 0
.part_set:
    ; arrays: nodes, successors, remaining (webp_graph_bytes layout)
    mov r8, [rbp + WG_NODES]
    mov eax, [rsp + EM_Y]
    add eax, edx
    inc eax                         ; n
    mov [rbp + WG_NNODES], eax
    mov ecx, [rbp + WX_FD + FD_W]
    add ecx, 16 * WEBP_MB_CHUNK - 1
    shr ecx, 7
    mov r10d, ecx
    inc r10d
    imul r10d, edx
    add r10d, 3                     ; capacity n
    shl r10, 5
    add r10, 63
    and r10, -64
    lea r9, [r8 + r10]              ; successors
    mov [rbp + WG_SUCC], r9
    imul ecx, edx
    lea ecx, [rcx*4 + 1]
    lea ecx, [rcx + rdx*2]
    lea rcx, [rcx*4 + 63]
    and rcx, -64
    lea rax, [r9 + rcx]
    mov [rbp + WG_REMAIN], rax
    xor r10d, r10d                  ; successor cursor
    ; alpha
    cmp dword [rsp + EM_A], 0
    je .clear
    mov rdi, r8
    mov ecx, WN_ALPHA
    xor edx, edx
    xor esi, esi
    call webp_enode
    xor eax, eax
    inc eax
    call webp_esucc                 ; -> clear (index 1)
.clear:
    mov eax, [rsp + EM_A]
    shl eax, 5
    lea rdi, [r8 + rax]
    mov ecx, WN_CLEAR
    xor edx, edx
    mov esi, [rsp + EM_A]
    call webp_enode
    xor r12d, r12d
.clear_s:
    mov eax, [rsp + EM_Y]
    add eax, r12d
    call webp_esucc
    inc r12d
    cmp r12d, [rsp + EM_R]
    jb .clear_s
    ; chunks
    xor r12d, r12d                  ; r
.row:
    xor r13d, r13d                  ; c
.chunk:
    mov eax, r12d
    imul eax, [rsp + EM_C]
    add eax, r13d
    add eax, [rsp + EM_W]
    shl eax, 5
    lea rdi, [r8 + rax]
    ; predecessors: (r, c-1); row r-1; partition (r-N, C-1) into c = 0
    xor esi, esi
    test r13d, r13d
    jz .p1
    inc esi
.p1:
    test r12d, r12d
    jz .p2
    inc esi
.p2:
    test r13d, r13d
    jnz .p3
    cmp dword [rsp + EM_PART], 0
    je .p3
    cmp r12d, [rsp + EM_N]
    jb .p3
    inc esi
.p3:
    mov ecx, WN_MB
    mov edx, r12d
    call webp_enode
    mov [rdi + DAG_NODE_ARG1], r13
    mov r14d, [rsp + EM_C]
    dec r14d                        ; C - 1
    lea r15d, [r12 + 1]             ; r + 1
    ; (r, c+1)
    cmp r13d, r14d
    jae .s1
    call .idx_rc
    inc eax
    call webp_esucc
.s1:
    cmp r15d, [rsp + EM_R]
    jae .s4
    ; (r+1, c-1)
    test r13d, r13d
    jz .s2
    mov eax, r15d
    imul eax, [rsp + EM_C]
    add eax, r13d
    dec eax
    add eax, [rsp + EM_W]
    call webp_esucc
.s2:
    cmp r13d, r14d
    jne .s4
    ; last chunk: (r+1, C-1)
    mov eax, r15d
    imul eax, [rsp + EM_C]
    add eax, r14d
    add eax, [rsp + EM_W]
    call webp_esucc
.s4:
    cmp r13d, r14d
    jne .next_chunk
    ; last chunk: partition successor (r+N, 0)
    cmp dword [rsp + EM_PART], 0
    je .s5
    mov eax, r12d
    add eax, [rsp + EM_N]
    cmp eax, [rsp + EM_R]
    jae .s5
    imul eax, [rsp + EM_C]
    add eax, [rsp + EM_W]
    call webp_esucc
.s5:
    ; last chunk: rows r-1, and rows r for the last row
    test r12d, r12d
    jz .s6
    mov eax, [rsp + EM_Y]
    add eax, r12d
    dec eax
    call webp_esucc
.s6:
    cmp r15d, [rsp + EM_R]
    jb .next_chunk
    mov eax, [rsp + EM_Y]
    add eax, r12d
    call webp_esucc
.next_chunk:
    inc r13d
    cmp r13d, [rsp + EM_C]
    jb .chunk
    inc r12d
    cmp r12d, [rsp + EM_R]
    jb .row
    ; rows: clear and the macroblock row below's last chunk; -> done
    xor r12d, r12d
.rows:
    mov eax, [rsp + EM_Y]
    add eax, r12d
    shl eax, 5
    lea rdi, [r8 + rax]
    mov ecx, WN_ROWS
    mov edx, r12d
    mov esi, 2
    call webp_enode
    mov eax, [rsp + EM_Y]
    add eax, [rsp + EM_R]
    call webp_esucc
    inc r12d
    cmp r12d, [rsp + EM_R]
    jb .rows
    mov eax, [rsp + EM_Y]
    add eax, r12d
    shl eax, 5
    lea rdi, [r8 + rax]
    mov ecx, WN_DONE
    xor edx, edx
    mov esi, r12d
    call webp_enode
    mov [rbp + WG_NSUCC], r10d
    add rsp, EM_SIZE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
; eax = index of chunk (r12d, r13d)
.idx_rc:
    mov eax, r12d
    imul eax, [rsp + 8 + EM_C]
    add eax, r13d
    add eax, [rsp + 8 + EM_W]
    ret

; webp_enode(rdi=node, ecx=kind, edx=arg0, esi=npred): successors start at
; the cursor r10d.  webp_esucc(eax=successor) appends to node rdi
; (r9 = successor array).
webp_enode:
    mov [rdi + DAG_NODE_KIND], ecx  ; kind, flags 0
    mov [rdi + DAG_NODE_NPRED], esi
    mov [rdi + DAG_NODE_SUCC_OFF], r10d
    mov dword [rdi + DAG_NODE_NSUCC], 0
    mov edx, edx
    mov [rdi + DAG_NODE_ARG0], rdx
    mov qword [rdi + DAG_NODE_ARG1], 0
    ret

webp_esucc:
    mov [r9 + r10*4], eax
    inc r10d
    inc dword [rdi + DAG_NODE_NSUCC]
    ret

; ---------------------------------------------------------------------------
; webp_frame_node(rdi=frame context, esi=node, rdx=participant work) -> eax
webp_frame_node:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbp, rdi
    mov r12, rdx
    mov rbx, [rbp + WX_DEC]
    mov eax, esi
    shl rax, 5
    add rax, [rbp + WG_NODES]
    movzx ecx, word [rax + DAG_NODE_KIND]
    mov r13d, [rax + DAG_NODE_ARG0]
    mov r14d, [rax + DAG_NODE_ARG1]
    cmp ecx, WN_MB
    je .mb
    cmp ecx, WN_ROWS
    je .rows
    cmp ecx, WN_ALPHA
    je .alpha
    cmp ecx, WN_CLEAR
    je .clear
    cmp ecx, WN_DONE
    je .done
    call webp_lossless
    jmp .status
.alpha:
    mov rdi, [rbp + WX_FD + FD_ALPH]
    mov rsi, [rbp + WX_FD + FD_ALPH_LEN]
    lea rdx, [rbp + WX_ARENA]
    mov ecx, [rbp + WX_FD + FD_W]
    mov r8d, [rbp + WX_FD + FD_H]
    mov r9, [rbp + WX_ALPHA]
    call webp_alpha_decode
    jmp .status
.clear:
    call webp_clear
    xor eax, eax
    jmp .ret
.mb:
    mov rdi, [rbp + WX_PLANES + VP8P_CTX]
    mov esi, r13d
    mov edx, r14d
    mov ecx, [rbp + WX_CHUNKS]
    call webp_vp8_chunk
    jmp .status
.rows:
    mov esi, r13d
    mov rdx, r12
    call webp_rows
    xor eax, eax
    jmp .ret
.done:
    call webp_advance
    xor eax, eax
    jmp .ret
.status:
    test eax, eax
    jz .ret
    mov rdi, rbx
    lea rsi, [rbp + WX_ARENA]
    call webp_fail
.ret:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; webp_frame_next(rdi=WEBP_DEC*, rsi=WEBP_FRAME*, rdx=work, rcx=bytes) -> eax
; webp_frame_start, then the graph's nodes in index order on the frame's
; own participant block.
webp_frame_next:
    push rbx
    push r12
    push r13
    mov rbx, rdx
    call webp_frame_start
    test eax, eax
    jnz .ret
    add rbx, 63
    and rbx, -64                    ; WX
    xor r12d, r12d
.node:
    cmp r12d, [rbx + WG_NNODES]
    jae .ok
    mov rdi, rbx
    mov esi, r12d
    mov rdx, [rbx + WX_ROWS0]
    call webp_frame_node
    test eax, eax
    jnz .ret
    inc r12d
    jmp .node
.ok:
    xor eax, eax
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; ---------------------------------------------------------------------------
; Node bodies: rbp = WX, rbx = WEBP_DEC.

; webp_lossless -> eax status: decode the VP8L frame into work memory, then
; clear, copy or blend it onto the canvas and advance.
webp_lossless:
    sub rsp, 8
    mov rdi, [rbp + WX_FD + FD_IMG]
    mov rsi, [rbp + WX_FD + FD_IMG_LEN]
    lea rdx, [rbp + WX_ARENA]
    mov ecx, [rbp + WX_FD + FD_W]
    mov r8d, [rbp + WX_FD + FD_H]
    mov r9d, VP8L_KIND_IMAGE
    call webp_vp8l_decode
    test eax, eax
    jnz .ret
    mov [rbp + WX_PIXELS], rdx
    call webp_clear
    xor esi, esi
    mov edx, [rbp + WX_FD + FD_H]
    call webp_compose_rows
    call webp_advance
    xor eax, eax
.ret:
    add rsp, 8
    ret

; webp_clear: whole canvas for a key frame that does not cover it, else
; the disposed previous rectangle (transparent black).
webp_clear:
    cmp dword [rbp + WX_KEY], 0
    je .dispose_prev
    cmp dword [rbp + WX_FULL], 0
    jne .ret
    xor edi, edi
    xor esi, esi
    mov edx, [rbx + WEBPD_WIDTH]
    mov ecx, [rbx + WEBPD_HEIGHT]
    jmp .clear_rect
.dispose_prev:
    cmp dword [rbx + WEBPD_PREV_DISPOSE], 0
    je .ret
    mov edi, [rbx + WEBPD_PREV_X]
    mov esi, [rbx + WEBPD_PREV_Y]
    mov edx, [rbx + WEBPD_PREV_W]
    mov ecx, [rbx + WEBPD_PREV_H]
; edi=x, esi=y, edx=w, ecx=h
.clear_rect:
    mov r8, [rbx + WEBPD_STRIDE]
    mov r9, [rbx + WEBPD_CANVAS]
    mov eax, esi
    imul rax, r8
    add r9, rax
    lea r9, [r9 + rdi*4]
    mov r10d, ecx
    mov r11d, edx
.clear_row:
    test r10d, r10d
    jz .ret
    mov rdi, r9
    mov ecx, r11d
    xor eax, eax
    rep stosd
    add r9, r8
    dec r10d
    jmp .clear_row
.ret:
    ret

; webp_rows(esi=macroblock row r, rdx=participant work): output rows
; [16 r + 1, 16 r + 17) of the visible frame (and row 0 for r = 0):
; converted into WX_DST, then composed onto the canvas when blending.
webp_rows:
    push r12
    push r13
    sub rsp, 8
    mov r12d, esi
    mov r8, rdx
    lea rdi, [rbp + WX_PLANES]
    mov rsi, [rbp + WX_ALPHA]
    mov rdx, [rbp + WX_DST]
    mov rcx, [rbp + WX_DSTR]
    mov r9d, r12d
    call webp_yuv_band
    cmp dword [rbp + WX_BLEND], 0
    je .ret
    mov esi, r12d
    shl esi, 4
    test esi, esi
    jz .first
    inc esi
.first:
    lea edx, [r12*8]
    lea edx, [rdx*2 + 17]
    cmp edx, [rbp + WX_FD + FD_H]
    jbe .end_ok
    mov edx, [rbp + WX_FD + FD_H]
.end_ok:
    cmp esi, edx
    jae .ret
    call webp_compose_rows
.ret:
    add rsp, 8
    pop r13
    pop r12
    ret

; webp_compose_rows(esi=first row, edx=end row): copy or blend rows of
; WX_PIXELS (stride 4 * width) onto the canvas at the frame's rectangle.
webp_compose_rows:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12d, [rbp + WX_FD + FD_X]
    mov r13d, [rbp + WX_FD + FD_Y]
    mov r14d, [rbp + WX_FD + FD_W]
    mov [rsp], edx
    mov r15d, esi                   ; row
    mov rbx, [rbp + WX_DEC]
.row:
    cmp r15d, [rsp]
    jae .done
    mov eax, r14d
    imul eax, r15d
    mov rsi, [rbp + WX_PIXELS]
    lea rsi, [rsi + rax*4]          ; source row
    lea eax, [r13d + r15d]
    mov rdi, [rbx + WEBPD_CANVAS]
    imul rax, [rbx + WEBPD_STRIDE]
    add rdi, rax
    lea rdi, [rdi + r12*4]          ; canvas row at the frame's left
    cmp dword [rbp + WX_BLEND], 0
    jne .blend_row
    mov ecx, r14d
    rep movsd
    jmp .row_next
.blend_row:
    ; libwebp FindBlendRangeAtRow: with a disposed previous frame, the
    ; part of the row inside its rectangle is copied, the rest blended
    cmp dword [rbx + WEBPD_PREV_DISPOSE], 0
    je .blend_all
    lea eax, [r13d + r15d]
    mov ecx, [rbx + WEBPD_PREV_Y]
    cmp eax, ecx
    jb .blend_all
    add ecx, [rbx + WEBPD_PREV_H]
    cmp eax, ecx
    jae .blend_all
    mov eax, [rbx + WEBPD_PREV_X]   ; prev left
    mov ecx, eax
    add ecx, [rbx + WEBPD_PREV_W]   ; prev right
    lea edx, [r12d + r14d]          ; frame right
    cmp r12d, ecx
    jae .blend_all
    cmp edx, eax
    jbe .blend_all
    ; [x, max(x, pl)) blend, [max(x, pl), min(r, pr)) copy, rest blend
    mov r8d, eax
    cmp r8d, r12d
    cmovb r8d, r12d                 ; a
    mov r9d, ecx
    cmp r9d, edx
    cmova r9d, edx                  ; b
    sub r8d, r12d                   ; a - x
    sub r9d, r12d                   ; b - x
    push r8
    push r9
    mov ecx, r8d
    call webp_blend_span
    pop r9
    pop r8
    mov ecx, r9d
    sub ecx, r8d
    rep movsd
    mov ecx, r14d
    sub ecx, r9d
    call webp_blend_span
    jmp .row_next
.blend_all:
    mov ecx, r14d
    call webp_blend_span
.row_next:
    inc r15d
    jmp .row
.done:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; webp_advance: the frame is on the canvas - iterator state and WEBP_FRAME.
webp_advance:
    mov eax, [rbp + WX_FD + FD_X]
    mov [rbx + WEBPD_PREV_X], eax
    mov eax, [rbp + WX_FD + FD_Y]
    mov [rbx + WEBPD_PREV_Y], eax
    mov eax, [rbp + WX_FD + FD_W]
    mov [rbx + WEBPD_PREV_W], eax
    mov eax, [rbp + WX_FD + FD_H]
    mov [rbx + WEBPD_PREV_H], eax
    mov eax, [rbp + WX_FD + FD_FLAGS]
    and eax, WEBP_FF_DISPOSE
    shr eax, 1
    mov [rbx + WEBPD_PREV_DISPOSE], eax
    mov eax, [rbp + WX_KEY]
    mov [rbx + WEBPD_PREV_KEY], eax
    mov rax, [rbp + WX_FD + FD_NEXT]
    mov [rbx + WEBPD_NEXT], rax
    mov rdi, [rbp + WX_FRAME]
    mov eax, [rbx + WEBPD_INDEX]
    mov [rdi + WEBPF_INDEX], eax
    inc dword [rbx + WEBPD_INDEX]
    mov eax, [rbp + WX_FD + FD_DURATION]
    mov [rdi + WEBPF_DURATION], eax
    mov eax, [rbp + WX_FD + FD_X]
    mov [rdi + WEBPF_X], eax
    mov eax, [rbp + WX_FD + FD_Y]
    mov [rdi + WEBPF_Y], eax
    mov eax, [rbp + WX_FD + FD_W]
    mov [rdi + WEBPF_W], eax
    mov eax, [rbp + WX_FD + FD_H]
    mov [rdi + WEBPF_H], eax
    mov eax, [rbp + WX_FD + FD_FLAGS]
    cmp dword [rbp + WX_KEY], 0
    je .flags
    or eax, WEBP_FF_KEY
.flags:
    mov [rdi + WEBPF_FLAGS], eax
    ret

; webp_blend_span(rsi=src, rdi=dst, ecx=pixels): non-premultiplied "over"
; (libwebp BlendPixelNonPremult); advances rsi/rdi.  Clobbers rax, rcx,
; rdx, r10, r11.
webp_blend_span:
    test ecx, ecx
    jz .ret
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12d, ecx
.pixel:
    mov r10d, [rsi]                 ; src
    mov r13d, r10d
    shr r13d, 24                    ; src alpha
    cmp r13d, 255
    je .copy
    test r13d, r13d
    jz .next                        ; keep the canvas pixel
    mov ebx, [rdi]                  ; dst
    mov r14d, ebx
    shr r14d, 24
    mov eax, 256
    sub eax, r13d
    imul r14d, eax
    shr r14d, 8                     ; dst factor
    lea ebp, [r13d + r14d]          ; blend alpha (1..255)
    mov eax, 1 shl 24
    xor edx, edx
    div ebp
    mov r15d, eax                   ; scale
    mov r11d, ebp
    shl r11d, 24
    xor ecx, ecx                    ; channel shift
.channel:
    mov eax, r10d
    shr eax, cl
    movzx eax, al
    imul eax, r13d
    mov edx, ebx
    shr edx, cl
    movzx edx, dl
    imul edx, r14d
    add eax, edx
    imul rax, r15
    shr rax, 24
    shl eax, cl
    or r11d, eax
    add ecx, 8
    cmp ecx, 24
    jb .channel
    mov [rdi], r11d
    jmp .next
.copy:
    mov [rdi], r10d
.next:
    add rsi, 4
    add rdi, 4
    dec r12d
    jnz .pixel
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
.ret:
    ret

; ---------------------------------------------------------------------------
; webp_alpha_decode(rdi=ALPH payload, rsi=bytes, rdx=ARENA*, ecx=width,
;                   r8d=height, r9=plane) -> eax status
webp_alpha_decode:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdx
    mov r12d, ecx
    mov r13d, r8d
    mov r14, r9
    movzx ebp, byte [rdi]           ; header
    inc rdi
    dec rsi
    mov eax, r12d
    imul rax, r13
    mov r15, rax                    ; pixels
    test ebp, 3
    jnz .lossless
    mov rcx, r15
    mov rsi, rdi
    mov rdi, r14
    rep movsb
    jmp .unfilter
.lossless:
    mov rax, [rbx + WA_CUR]
    mov [rsp], rax
    mov rdx, rbx
    mov ecx, r12d
    mov r8d, r13d
    mov r9d, VP8L_KIND_ALPHA
    call webp_vp8l_decode
    test eax, eax
    jnz .ret
    xor ecx, ecx
.green:
    cmp rcx, r15
    jae .release
    mov al, [rdx + rcx*4 + 1]
    mov [r14 + rcx], al
    inc rcx
    jmp .green
.release:
    mov rax, [rsp]
    mov [rbx + WA_CUR], rax
.unfilter:
    mov eax, ebp
    shr eax, 2
    and eax, 3
    jz .ok
    ; first row: horizontal from 0 for every method
    mov rdi, r14
    xor edx, edx
    xor ecx, ecx
.first:
    add dl, [rdi + rcx]
    mov [rdi + rcx], dl
    inc ecx
    cmp ecx, r12d
    jb .first
    mov r8d, 1                      ; row
.rows:
    cmp r8d, r13d
    jae .ok
    mov rsi, rdi                    ; previous row
    add rdi, r12
    cmp eax, 2
    je .vertical
    cmp eax, 3
    je .gradient
    mov dl, [rsi]                   ; horizontal: first from above
    xor ecx, ecx
.horizontal:
    add dl, [rdi + rcx]
    mov [rdi + rcx], dl
    inc ecx
    cmp ecx, r12d
    jb .horizontal
    jmp .row_next
.vertical:
    xor ecx, ecx
.vert:
    mov dl, [rsi + rcx]
    add [rdi + rcx], dl
    inc ecx
    cmp ecx, r12d
    jb .vert
    jmp .row_next
.gradient:
    movzx r9d, byte [rsi]           ; left
    mov r10d, r9d                   ; top-left
    xor ecx, ecx
.grad:
    movzx r11d, byte [rsi + rcx]    ; top
    mov edx, r9d
    add edx, r11d
    sub edx, r10d
    cmp edx, 0
    jge .grad_lo
    xor edx, edx
.grad_lo:
    cmp edx, 255
    jle .grad_hi
    mov edx, 255
.grad_hi:
    add dl, [rdi + rcx]
    mov [rdi + rcx], dl
    movzx r9d, dl
    mov r10d, r11d
    inc ecx
    cmp ecx, r12d
    jb .grad
.row_next:
    inc r8d
    jmp .rows
.ok:
    xor eax, eax
.ret:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---------------------------------------------------------------------------
; webp_yuv_band(rdi=VP8_PLANES*, rsi=alpha plane or 0, rdx=dst,
;               rcx=dst stride, r8=row scratch (4 * width + 64 bytes),
;               r9d=macroblock row r)
; Fancy upsampling + BT.601 conversion of the visible rows [16 r + 1,
; 16 r + 17) (row pairs 8 r + 1 .. 8 r + 8, which read chroma rows 8 r ..
; 8 r + 8 and luma rows up to 16 r + 16: macroblock rows r and r + 1),
; plus row 0 for r = 0 and the lone last row of an even height in its
; band.  The bands of r = 0 .. mbh-1 partition the picture; each row is
; computed exactly as the whole-picture pass computes it.
YB_PLANES       = 0
YB_ALPHA        = 8
YB_DST          = 16
YB_STRIDE       = 24
YB_ROWS         = 32
YB_K            = 40
YB_BAND         = 44
YB_FRAME        = 48

webp_yuv_band:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, YB_FRAME + 8
    mov [rsp + YB_PLANES], rdi
    mov [rsp + YB_ALPHA], rsi
    mov [rsp + YB_DST], rdx
    mov [rsp + YB_STRIDE], rcx
    mov [rsp + YB_ROWS], r8
    mov [rsp + YB_BAND], r9d
    mov rbx, rdi
    test r9d, r9d
    jnz .band
    ; row 0: chroma row 0 twice
    mov rdi, [rbx + VP8P_U]
    mov rsi, rdi
    mov rdx, [rbx + VP8P_V]
    mov rcx, rdx
    xor r8d, r8d
    mov r9d, -1
    call .pair
.band:
    mov eax, [rsp + YB_BAND]
    shl eax, 3
    inc eax
    mov [rsp + YB_K], eax
.pairs:
    mov eax, [rsp + YB_K]
    mov ecx, [rsp + YB_BAND]
    lea ecx, [rcx*8 + 8]
    cmp eax, ecx
    ja .last
    lea eax, [eax*2]
    cmp eax, [rbx + VP8P_HEIGHT]
    jae .last
    mov eax, [rsp + YB_K]
    mov ecx, [rbx + VP8P_UVSTRIDE]
    imul ecx, eax
    mov rsi, [rbx + VP8P_U]
    add rsi, rcx                    ; chroma row k
    mov rdi, rsi
    mov edx, [rbx + VP8P_UVSTRIDE]
    sub rdi, rdx                    ; chroma row k-1
    mov rcx, [rbx + VP8P_V]
    mov r8d, [rbx + VP8P_UVSTRIDE]
    imul r8d, eax
    add rcx, r8
    mov rdx, rcx
    mov r8d, [rbx + VP8P_UVSTRIDE]
    sub rdx, r8
    lea r8d, [eax*2 - 1]
    lea r9d, [eax*2]
    call .pair
    inc dword [rsp + YB_K]
    jmp .pairs
.last:
    mov eax, [rbx + VP8P_HEIGHT]
    test eax, 1
    jnz .done
    cmp eax, 2
    jb .done
    lea ecx, [rax - 2]
    shr ecx, 4
    cmp ecx, [rsp + YB_BAND]
    jne .done
    shr eax, 1
    dec eax
    imul eax, [rbx + VP8P_UVSTRIDE]
    mov rdi, [rbx + VP8P_U]
    add rdi, rax
    mov rsi, rdi
    mov rdx, [rbx + VP8P_V]
    add rdx, rax
    mov rcx, rdx
    mov r8d, [rbx + VP8P_HEIGHT]
    dec r8d
    mov r9d, -1
    call .pair
.done:
    add rsp, YB_FRAME + 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; .pair(rdi=U top row, rsi=U current row, rdx=V top row, rcx=V current
; row, r8d=top output row, r9d=bottom output row or -1).
; Row scratch: u_top, u_bottom, v_top, v_bottom, each width + 16 bytes.
.pair:
    push r8
    push r9
    push rdx
    push rcx
    mov r12, [rsp + 32 + 8 + YB_ROWS]
    mov r13d, [rbx + VP8P_WIDTH]
    lea r14, [r12 + r13 + 16]       ; u_bottom
    mov rdx, r12
    mov rcx, r14
    call webp_upsample_line
    pop rsi
    pop rdi
    lea rdx, [r14 + r13 + 16]       ; v_top
    lea rcx, [rdx + r13 + 16]       ; v_bottom
    call webp_upsample_line
    pop r9
    pop r8
    mov r15d, r9d
    ; top row
    mov edi, r8d
    mov rsi, r12
    lea rdx, [r14 + r13 + 16]
    call .row
    cmp r15d, -1
    je .pair_ret
    mov edi, r15d
    mov rsi, r14
    lea rdx, [r14 + r13 + 16]
    lea rdx, [rdx + r13 + 16]
    call .row
.pair_ret:
    ret

; .row(edi=output row, rsi=upsampled U, rdx=upsampled V)
.row:
    mov eax, edi
    mov ecx, [rbx + VP8P_YSTRIDE]
    imul rcx, rax
    mov r8, [rbx + VP8P_Y]
    add r8, rcx                     ; Y row
    mov r9, [rsp + 16 + YB_ALPHA]
    test r9, r9
    jz .opaque
    mov ecx, r13d
    imul rcx, rax
    add r9, rcx                     ; alpha row
.opaque:
    mov rcx, [rsp + 16 + YB_STRIDE]
    imul rcx, rax
    add rcx, [rsp + 16 + YB_DST]    ; destination row
    mov rdi, r8
    mov r8, r9
    mov r9d, r13d
    jmp webp_yuv_row

; webp_upsample_line(rdi=top chroma row, rsi=current chroma row,
;   rdx=out top, rcx=out bottom; r13d=luma width) - one plane of the
; 9-3-3-1 kernel, eight pixel pairs per SSE2 step.  Clobbers rax, r8-r11,
; xmm0-xmm7.
webp_upsample_line:
    push rbx
    push rbp
    push r12
    push r14
    movzx r8d, byte [rdi]           ; tl
    movzx r9d, byte [rsi]           ; l
    lea rax, [r8 + r8*2 + 2]
    add rax, r9
    shr eax, 2
    mov [rdx], al
    lea rax, [r9 + r9*2 + 2]
    add rax, r8
    shr eax, 2
    mov [rcx], al
    lea ebx, [r13d - 1]
    shr ebx, 1                      ; last pixel pair
    mov ebp, 1
    pxor xmm7, xmm7
.vec:
    ; eight pixel pairs per step in 16-bit lanes (same arithmetic)
    lea eax, [ebp + 7]
    cmp eax, ebx
    ja .x
    movq xmm0, [rdi + rbp - 1]      ; tl
    movq xmm1, [rdi + rbp]          ; t
    movq xmm2, [rsi + rbp - 1]      ; l
    movq xmm3, [rsi + rbp]          ; c
    punpcklbw xmm0, xmm7
    punpcklbw xmm1, xmm7
    punpcklbw xmm2, xmm7
    punpcklbw xmm3, xmm7
    movdqa xmm4, xmm0
    paddw xmm4, xmm1
    paddw xmm4, xmm2
    paddw xmm4, xmm3
    paddw xmm4, [ups_k8]            ; avg
    movdqa xmm5, xmm1
    paddw xmm5, xmm2
    psllw xmm5, 1
    paddw xmm5, xmm4
    psrlw xmm5, 3                   ; diag_12
    movdqa xmm6, xmm0
    paddw xmm6, xmm3
    psllw xmm6, 1
    paddw xmm6, xmm4
    psrlw xmm6, 3                   ; diag_03
    movdqa xmm4, xmm5
    paddw xmm4, xmm0
    psrlw xmm4, 1                   ; top 2x - 1
    paddw xmm1, xmm6
    psrlw xmm1, 1                   ; top 2x
    packuswb xmm4, xmm4
    packuswb xmm1, xmm1
    punpcklbw xmm4, xmm1
    movdqu [rdx + rbp*2 - 1], xmm4
    paddw xmm2, xmm6
    psrlw xmm2, 1                   ; bottom 2x - 1
    paddw xmm3, xmm5
    psrlw xmm3, 1                   ; bottom 2x
    packuswb xmm2, xmm2
    packuswb xmm3, xmm3
    punpcklbw xmm2, xmm3
    movdqu [rcx + rbp*2 - 1], xmm2
    add ebp, 8
    movzx r8d, byte [rdi + rbp - 1]
    movzx r9d, byte [rsi + rbp - 1]
    jmp .vec
.x:
    cmp ebp, ebx
    ja .edge
    movzx r10d, byte [rdi + rbp]    ; t
    movzx r11d, byte [rsi + rbp]    ; c
    lea rax, [r8 + r10 + 8]
    add rax, r9
    add rax, r11                    ; avg
    lea r12, [r10 + r9]
    lea r12, [rax + r12*2]
    shr r12d, 3                     ; diag_12
    lea r14, [r8 + r11]
    lea r14, [rax + r14*2]
    shr r14d, 3                     ; diag_03
    lea rax, [r12 + r8]
    shr eax, 1
    mov [rdx + rbp*2 - 1], al
    lea rax, [r14 + r10]
    shr eax, 1
    mov [rdx + rbp*2], al
    lea rax, [r14 + r9]
    shr eax, 1
    mov [rcx + rbp*2 - 1], al
    lea rax, [r12 + r11]
    shr eax, 1
    mov [rcx + rbp*2], al
    mov r8d, r10d                   ; tl = t
    mov r9d, r11d                   ; l = c
    inc ebp
    jmp .x
.edge:
    test r13d, 1
    jnz .ret
    lea rax, [r8 + r8*2 + 2]
    add rax, r9
    shr eax, 2
    mov [rdx + r13 - 1], al
    lea rax, [r9 + r9*2 + 2]
    add rax, r8
    shr eax, 2
    mov [rcx + r13 - 1], al
.ret:
    pop r14
    pop r12
    pop rbp
    pop rbx
    ret

; webp_yuv_row(rdi=Y row, rsi=U, rdx=V (upsampled), rcx=dst BGRA,
;   r8=alpha row or 0, r9d=width) - SSE2, eight pixels per step.
; Clobbers rax, r10, r11, xmm0-xmm7.

webp_yuv_row:
    push rbx
    sub rsp, 64                     ; tail staging: 8 pixels + 3 x 8 bytes
    xor r10d, r10d                  ; x
.vec:
    mov eax, r9d
    sub eax, r10d
    jle .ret
    cmp eax, 8
    jb .tail
    movq xmm0, [rdi + r10]
    movq xmm1, [rsi + r10]
    movq xmm2, [rdx + r10]
    movq xmm6, [yuv_ones]
    test r8, r8
    jz .convert
    movq xmm6, [r8 + r10]
.convert:
    call .kernel
    lea rax, [rcx + r10*4]
    movdqu [rax], xmm0
    movdqu [rax + 16], xmm1
    add r10d, 8
    jmp .vec
.tail:
    ; stage the remaining 1..7 samples, convert, store eax pixels
    mov ebx, eax
    xor r11d, r11d
.stage:
    mov al, [rdi + r10]
    mov [rsp + 32 + r11], al
    mov al, [rsi + r10]
    mov [rsp + 40 + r11], al
    mov al, [rdx + r10]
    mov [rsp + 48 + r11], al
    mov al, 0xff
    test r8, r8
    jz .stage_a
    mov al, [r8 + r10]
.stage_a:
    mov [rsp + 56 + r11], al
    inc r10d
    inc r11d
    cmp r11d, ebx
    jb .stage
    sub r10d, ebx
    movq xmm0, [rsp + 32]
    movq xmm1, [rsp + 40]
    movq xmm2, [rsp + 48]
    movq xmm6, [rsp + 56]
    call .kernel
    movdqu [rsp], xmm0
    movdqu [rsp + 16], xmm1
    xor r11d, r11d
.store:
    mov eax, [rsp + r11*4]
    push rcx
    lea rcx, [rcx + r10*4]
    mov [rcx + r11*4], eax
    pop rcx
    inc r11d
    cmp r11d, ebx
    jb .store
.ret:
    add rsp, 64
    pop rbx
    ret

; .kernel: xmm0 = 8 Y, xmm1 = 8 U, xmm2 = 8 V, xmm6 = 8 A (bytes)
;   -> xmm0 = pixels 0..3, xmm1 = pixels 4..7 (B, G, R, A bytes).
.kernel:
    pxor xmm7, xmm7
    punpcklbw xmm7, xmm0            ; y << 8
    movdqa xmm0, xmm7
    pxor xmm7, xmm7
    punpcklbw xmm7, xmm1            ; u << 8
    movdqa xmm1, xmm7
    pxor xmm7, xmm7
    punpcklbw xmm7, xmm2            ; v << 8
    movdqa xmm2, xmm7
    pmulhuw xmm0, [yuv_k19077]      ; Y1
    ; R = Y1 - 14234 + (v * 26149 >> 8)
    movdqa xmm3, xmm2
    pmulhuw xmm3, [yuv_k26149]
    movdqa xmm5, xmm0
    psubw xmm5, [yuv_k14234]
    paddw xmm5, xmm3
    psraw xmm5, 6                   ; R
    ; G = (Y1 + 8708) - ((u * 6419 >> 8) + (v * 13320 >> 8))
    movdqa xmm3, xmm1
    pmulhuw xmm3, [yuv_k6419]
    pmulhuw xmm2, [yuv_k13320]
    paddw xmm3, xmm2
    movdqa xmm4, xmm0
    paddw xmm4, [yuv_k8708]
    psubw xmm4, xmm3
    psraw xmm4, 6                   ; G
    ; B = sat_u16(sat_u16((u * 33050 >> 8) + Y1) - 17685) >> 6 (logical)
    pmulhuw xmm1, [yuv_k33050]
    paddusw xmm1, xmm0
    psubusw xmm1, [yuv_k17685]
    psrlw xmm1, 6                   ; B
    packuswb xmm1, xmm1             ; B bytes
    packuswb xmm4, xmm4             ; G bytes
    packuswb xmm5, xmm5             ; R bytes
    punpcklbw xmm1, xmm4            ; B G
    punpcklbw xmm5, xmm6            ; R A
    movdqa xmm0, xmm1
    punpcklwd xmm0, xmm5            ; pixels 0..3
    punpckhwd xmm1, xmm5            ; pixels 4..7
    ret
