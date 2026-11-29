; codec_gif.asm - GIF87a/GIF89a decoder and animation composer.
;
; Format: W3C/CompuServe "Graphics Interchange Format Version 89a" (1990):
; header and logical screen descriptor (sections 17-18), global and local
; colour tables (19, 21), image descriptor with interlace (20, Appendix E
; row order: rows 0+8k, 4+8k, 2+4k, 1+2k), Graphic Control Extension
; (23: disposal method, delay, transparent index), Plain Text and
; Application Extensions (25, 26; the NETSCAPE2.0 / ANIMEXTS1.0 loop
; sub-block 01 nn nn), table-based image data (22) and the variable-length
; LZW code of Appendix F.
;
; LZW (Welch 1984, "A Technique for High-Performance Data Compression",
; IEEE Computer 17(6); GIF variant of Appendix F): codes are read LSB first
; across the data sub-blocks, starting at min_code_size + 1 bits.  Clear
; (2^min) resets the table and width, End of Information (clear + 1) ends
; the image.  Each code after the first adds the entry prev + first(cur)
; (prev + first(prev) when cur is the entry being defined, the KwKwK case);
; the width grows when the next free code reaches 2^width, up to 12 bits.
; When all 4096 codes are defined, codes keep their 12-bit width and no
; entries are added until a Clear ("deferred clear", as GIF89a permits).
; The dictionary is the prefix/suffix tree (u16 prefix, u8 suffix per code);
; a string is expanded backwards into a 4096-byte stack and emitted in
; order straight to the canvas through the active colour table.  A code
; above the next free code is GIF_E_LZW.  Decoding stops at End of
; Information, at the last pixel of the image, or at the block terminator;
; pixels the data does not reach stay unchanged.
;
; Composition and the caller contract are specified in codec_gif.inc.
; Complexity: O(file bytes + image pixels) time per pass; work memory is the
; GIF_DEC_SIZE (18560-byte) caller record plus the caller's canvas and
; 4 * width * height save buffer; no allocation, no global state.

format ELF64
use64

include 'lib/media/codec_gif.inc'

public gif_info
public gif_begin
public gif_frame_next
public gif_rebind

LZW_CODES = 4096

section '.text' executable

; gif_rebind(rdi = GIF_DEC, rsi = canvas holding the current composition)
gif_rebind:
    mov [rdi + GD_CANVAS], rsi
    ret

; ---------------------------------------------------------------------------
; Internal helpers.  r15 = GIF_DEC (gif_info uses the 128-byte header part on
; its stack).  Each returns eax GIF_OK or an error; clobbers rax, rcx, rdx,
; rsi, rdi, r8-r11.
; ---------------------------------------------------------------------------

; gif_header - signature, logical screen descriptor, global table size.
; Leaves GD_POS after the global colour table; the table itself starts at 13.
gif_header:
    mov rsi, [r15 + GD_SRC]
    mov rdx, [r15 + GD_LEN]
    cmp rdx, 6
    jb .trunc
    cmp dword [rsi], 'GIF8'
    jne .format
    cmp byte [rsi + 5], 'a'
    jne .format
    mov al, [rsi + 4]
    cmp al, '7'
    je .sig_ok
    cmp al, '9'
    jne .format
.sig_ok:
    cmp rdx, 13
    jb .trunc
    movzx eax, word [rsi + 6]
    movzx ecx, word [rsi + 8]
    test eax, eax
    jz .format
    test ecx, ecx
    jz .format
    mov [r15 + GD_WIDTH], eax
    mov [r15 + GD_HEIGHT], ecx
    xor eax, eax
    movzx ecx, byte [rsi + 10]
    test ecx, 0x80
    jz .no_gct
    and ecx, 7
    mov eax, 2
    shl eax, cl
.no_gct:
    mov [r15 + GD_GCT_COUNT], eax
    lea rax, [rax + rax * 2 + 13]
    cmp rax, rdx
    ja .trunc
    mov [r15 + GD_POS], rax
    xor eax, eax
    mov [r15 + GD_FRAME], eax
    mov [r15 + GD_STATUS], eax
    mov [r15 + GD_PREV_DISP], eax
    mov [r15 + GD_GCE], eax
    mov [r15 + GD_DURATION], rax
    mov dword [r15 + GD_LOOP], GIF_LOOP_NONE
    ret
.format:
    mov eax, GIF_E_FORMAT
    ret
.trunc:
    mov eax, GIF_E_TRUNCATED
    ret

; gif_skip_blocks - skips data sub-blocks at GD_POS through the terminator.
gif_skip_blocks:
    mov rsi, [r15 + GD_SRC]
    mov rdx, [r15 + GD_LEN]
    mov rcx, [r15 + GD_POS]
.next:
    cmp rcx, rdx
    jae .trunc
    movzx eax, byte [rsi + rcx]
    inc rcx
    add rcx, rax
    test eax, eax
    jnz .next
    mov [r15 + GD_POS], rcx
    xor eax, eax
    ret
.trunc:
    mov eax, GIF_E_TRUNCATED
    ret

; gif_extension - one extension block; GD_POS is just after the 0x21.
gif_extension:
    mov rsi, [r15 + GD_SRC]
    mov rdx, [r15 + GD_LEN]
    mov rcx, [r15 + GD_POS]
    cmp rcx, rdx
    jae .trunc
    movzx eax, byte [rsi + rcx]
    inc rcx
    mov [r15 + GD_POS], rcx
    cmp eax, 0xF9
    je .gce
    cmp eax, 0xFF
    je .app
    cmp eax, 0x01
    jne gif_skip_blocks
    mov dword [r15 + GD_GCE], 0     ; plain text consumes the control block
    jmp gif_skip_blocks

.gce:
    lea rax, [rcx + 5]
    cmp rax, rdx
    ja .trunc
    cmp byte [rsi + rcx], 4
    jne .format
    movzx eax, byte [rsi + rcx + 1]
    mov r8d, eax
    shr r8d, 2
    and r8d, 7
    mov [r15 + GD_GCE_DISP], r8d
    mov r8d, 256
    test eax, 1
    jz .gce_trans
    movzx r8d, byte [rsi + rcx + 4]
.gce_trans:
    mov [r15 + GD_GCE_TRANS], r8d
    movzx eax, word [rsi + rcx + 2]
    mov [r15 + GD_GCE_DELAY], eax
    mov dword [r15 + GD_GCE], 1
    add rcx, 5
    mov [r15 + GD_POS], rcx
    jmp gif_skip_blocks

.app:
    lea rax, [rcx + 12]
    cmp rax, rdx
    ja gif_skip_blocks              ; reports the truncation
    cmp byte [rsi + rcx], 11
    jne gif_skip_blocks
    mov r8, [rsi + rcx + 1]
    mov r9d, [rsi + rcx + 8]        ; bytes 8..11 of the identifier block
    shr r9d, 8                      ; authentication code (3 bytes)
    mov r10, 'NETSCAPE'
    cmp r8, r10
    jne .app_anim
    cmp r9d, 0x302E32               ; "2.0"
    je .app_loop
    jmp gif_skip_blocks
.app_anim:
    mov r10, 'ANIMEXTS'
    cmp r8, r10
    jne gif_skip_blocks
    cmp r9d, 0x302E31               ; "1.0"
    jne gif_skip_blocks
.app_loop:
    mov rcx, rax                    ; first data sub-block
    mov [r15 + GD_POS], rcx
    cmp rcx, rdx
    jae gif_skip_blocks
    movzx eax, byte [rsi + rcx]
    cmp eax, 3
    jb gif_skip_blocks
    lea r8, [rcx + rax + 1]
    cmp r8, rdx
    ja gif_skip_blocks
    cmp byte [rsi + rcx + 1], 1
    jne gif_skip_blocks
    movzx eax, word [rsi + rcx + 2]
    mov [r15 + GD_LOOP], eax
    jmp gif_skip_blocks

.format:
    mov eax, GIF_E_FORMAT
    ret
.trunc:
    mov eax, GIF_E_TRUNCATED
    ret

; gif_palette(rdi=dst u32[256], rsi=rgb triplets, ecx=count) - expands a
; colour table to opaque 0xAARRGGBB; entries past count are opaque black.
gif_palette:
    xor edx, edx
.entry:
    cmp edx, ecx
    jae .pad
    movzx eax, byte [rsi]
    shl eax, 8
    mov al, [rsi + 1]
    shl eax, 8
    mov al, [rsi + 2]
    or eax, 0xFF000000
    mov [rdi + rdx * 4], eax
    add rsi, 3
    inc edx
    jmp .entry
.pad:
    cmp edx, 256
    jae .done
    mov dword [rdi + rdx * 4], 0xFF000000
    inc edx
    jmp .pad
.done:
    ret

; ---------------------------------------------------------------------------
; gif_info(rdi=src, rsi=len, rdx=GIF_INFO*) -> eax
; ---------------------------------------------------------------------------
gif_info:
    push rbx
    push r14
    push r15
    sub rsp, 128
    mov r15, rsp
    mov r14, rdx
    mov [r15 + GD_SRC], rdi
    mov [r15 + GD_LEN], rsi
    call gif_header
    test eax, eax
    jnz .out
    xor ebx, ebx                    ; images
.block:
    mov rsi, [r15 + GD_SRC]
    mov rdx, [r15 + GD_LEN]
    mov rcx, [r15 + GD_POS]
    cmp rcx, rdx
    jae .trunc
    movzx eax, byte [rsi + rcx]
    inc rcx
    mov [r15 + GD_POS], rcx
    cmp eax, 0x21
    je .ext
    cmp eax, 0x2C
    je .image
    cmp eax, 0x3B
    jne .format
    test ebx, ebx
    jz .format
    mov eax, [r15 + GD_WIDTH]
    mov [r14 + GIFI_WIDTH], eax
    mov eax, [r15 + GD_HEIGHT]
    mov [r14 + GIFI_HEIGHT], eax
    mov [r14 + GIFI_FRAMES], ebx
    mov eax, [r15 + GD_LOOP]
    mov [r14 + GIFI_LOOP], eax
    mov rax, [r15 + GD_DURATION]
    mov [r14 + GIFI_DURATION], rax
    xor eax, eax
    jmp .out
.ext:
    call gif_extension
    test eax, eax
    jnz .out
    jmp .block
.image:
    lea rax, [rcx + 9]
    cmp rax, rdx
    ja .trunc
    movzx r8d, byte [rsi + rcx + 8]
    test r8d, 0x80
    jnz .lct
    cmp dword [r15 + GD_GCT_COUNT], 0
    je .format
    jmp .code_size
.lct:
    mov ecx, r8d
    and ecx, 7
    mov r9d, 6
    shl r9d, cl                     ; 3 * (2 << n) table bytes
    add rax, r9
.code_size:
    cmp rax, rdx
    jae .trunc
    movzx r8d, byte [rsi + rax]
    cmp r8d, 2
    jb .format
    cmp r8d, 8
    ja .format
    inc rax
    mov [r15 + GD_POS], rax
    call gif_skip_blocks
    test eax, eax
    jnz .out
    inc ebx
    cmp dword [r15 + GD_GCE], 0
    je .block
    mov eax, [r15 + GD_GCE_DELAY]
    add [r15 + GD_DURATION], rax
    mov dword [r15 + GD_GCE], 0
    jmp .block
.format:
    mov eax, GIF_E_FORMAT
    jmp .out
.trunc:
    mov eax, GIF_E_TRUNCATED
.out:
    add rsp, 128
    pop r15
    pop r14
    pop rbx
    ret

; ---------------------------------------------------------------------------
; gif_begin(rdi=GIF_DEC*, rsi=src, rdx=len, rcx=canvas, r8=stride, r9=saved)
; ---------------------------------------------------------------------------
gif_begin:
    push r15
    mov r15, rdi
    mov [r15 + GD_SRC], rsi
    mov [r15 + GD_LEN], rdx
    mov [r15 + GD_CANVAS], rcx
    mov [r15 + GD_STRIDE], r8
    mov [r15 + GD_SAVED], r9
    call gif_header
    mov [r15 + GD_STATUS], eax
    test eax, eax
    jnz .out
    lea rdi, [r15 + GD_GCT]
    mov rsi, [r15 + GD_SRC]
    add rsi, 13
    mov ecx, [r15 + GD_GCT_COUNT]
    call gif_palette
    mov rdx, [r15 + GD_CANVAS]
    mov r8d, [r15 + GD_HEIGHT]
    xor eax, eax
.row:
    mov rdi, rdx
    mov ecx, [r15 + GD_WIDTH]
    rep stosd
    add rdx, [r15 + GD_STRIDE]
    dec r8d
    jnz .row
.out:
    pop r15
    ret

; ---------------------------------------------------------------------------
; gif_frame_next(rdi=GIF_DEC*, rsi=GIF_FRAME*) -> eax
; LZW registers: rsi src, r8 len, r9 pos, r10d bytes left in the sub-block,
; rbx bit buffer, r11d bits in it, r12d code width, r13d next free code,
; r14d previous code (-1 after Clear), ebp pixel column in the image row.
; ---------------------------------------------------------------------------
L_OUT    = 0
L_PAL    = 8
L_DSTROW = 16
L_FW     = 24
L_FH     = 28
L_Y      = 32
L_PASS   = 36
L_STEP   = 40
L_INTER  = 44
L_LEFT   = 48
L_TOP    = 52
L_VISW   = 56
L_CURVIS = 60
L_TRANS  = 64
L_CLEAR  = 68
L_MIN    = 72
L_FIRST  = 76
L_DISP   = 80
L_DELAY  = 84
L_VH     = 88
L_SIZE   = 104

; Points L_DSTROW at image row L_Y and sets the visible width of that row
; (0 when the row is below the logical screen).  Clobbers eax, ecx, rdx.
macro gif_set_row {
    mov eax, [rsp + L_TOP]
    add eax, [rsp + L_Y]
    xor ecx, ecx
    cmp eax, [r15 + GD_HEIGHT]
    jae @f
    mov ecx, [rsp + L_VISW]
    imul rax, [r15 + GD_STRIDE]
    add rax, [r15 + GD_CANVAS]
    mov edx, [rsp + L_LEFT]
    lea rax, [rax + rdx * 4]
    mov [rsp + L_DSTROW], rax
@@:
    mov [rsp + L_CURVIS], ecx
}

gif_frame_next:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, L_SIZE
    mov r15, rdi
    mov [rsp + L_OUT], rsi
    mov eax, [r15 + GD_STATUS]
    test eax, eax
    jnz .ret

    ; Disposal of the previous image (codec_gif.inc).
    mov eax, [r15 + GD_PREV_DISP]
    mov dword [r15 + GD_PREV_DISP], 0
    cmp eax, 2
    je .dispose_clear
    cmp eax, 3
    jne .blocks
    mov ebx, [r15 + GD_PREV_H]
    test ebx, ebx
    jz .blocks
    mov edx, [r15 + GD_PREV_Y]
    imul rdx, [r15 + GD_STRIDE]
    add rdx, [r15 + GD_CANVAS]
    mov eax, [r15 + GD_PREV_X]
    lea rdx, [rdx + rax * 4]
    mov rsi, [r15 + GD_SAVED]
.restore_row:
    mov rdi, rdx
    mov ecx, [r15 + GD_PREV_W]
    rep movsd
    add rdx, [r15 + GD_STRIDE]
    dec ebx
    jnz .restore_row
    jmp .blocks
.dispose_clear:
    mov ebx, [r15 + GD_PREV_H]
    test ebx, ebx
    jz .blocks
    mov edx, [r15 + GD_PREV_Y]
    imul rdx, [r15 + GD_STRIDE]
    add rdx, [r15 + GD_CANVAS]
    mov eax, [r15 + GD_PREV_X]
    lea rdx, [rdx + rax * 4]
    xor eax, eax
.clear_row:
    mov rdi, rdx
    mov ecx, [r15 + GD_PREV_W]
    rep stosd
    add rdx, [r15 + GD_STRIDE]
    dec ebx
    jnz .clear_row

.blocks:
    mov rsi, [r15 + GD_SRC]
    mov rdx, [r15 + GD_LEN]
    mov rcx, [r15 + GD_POS]
    cmp rcx, rdx
    jae .trunc
    movzx eax, byte [rsi + rcx]
    inc rcx
    mov [r15 + GD_POS], rcx
    cmp eax, 0x2C
    je .image
    cmp eax, 0x21
    je .ext
    cmp eax, 0x3B
    jne .format
    mov eax, GIF_END
    jmp .fail
.ext:
    call gif_extension
    test eax, eax
    jnz .fail
    jmp .blocks

.image:
    lea rax, [rcx + 9]
    cmp rax, rdx
    ja .trunc
    movzx r8d, word [rsi + rcx]
    mov [rsp + L_LEFT], r8d
    movzx r8d, word [rsi + rcx + 2]
    mov [rsp + L_TOP], r8d
    movzx r8d, word [rsi + rcx + 4]
    mov [rsp + L_FW], r8d
    movzx r8d, word [rsi + rcx + 6]
    mov [rsp + L_FH], r8d
    movzx ebx, byte [rsi + rcx + 8]
    mov [r15 + GD_POS], rax
    mov r8d, ebx
    shr r8d, 6
    and r8d, 1
    mov [rsp + L_INTER], r8d
    lea rdi, [r15 + GD_GCT]
    test ebx, 0x80
    jnz .lct
    cmp dword [r15 + GD_GCT_COUNT], 0
    je .format
    jmp .pal_done
.lct:
    mov ecx, ebx
    and ecx, 7
    mov r8d, 2
    shl r8d, cl                     ; entries
    lea r9, [r8 + r8 * 2]
    add r9, rax
    cmp r9, rdx
    ja .trunc
    mov [r15 + GD_POS], r9
    lea rdi, [r15 + GD_LCT]
    lea rsi, [rsi + rax]
    mov ecx, r8d
    call gif_palette
    lea rdi, [r15 + GD_LCT]
    mov rsi, [r15 + GD_SRC]
    mov rdx, [r15 + GD_LEN]
.pal_done:
    mov [rsp + L_PAL], rdi
    mov rcx, [r15 + GD_POS]
    cmp rcx, rdx
    jae .trunc
    movzx eax, byte [rsi + rcx]
    cmp eax, 2
    jb .format
    cmp eax, 8
    ja .format
    mov [rsp + L_MIN], eax
    inc rcx
    mov [r15 + GD_POS], rcx

    ; Graphic control for this image.
    xor eax, eax
    mov ecx, 256
    xor edx, edx
    cmp dword [r15 + GD_GCE], 0
    je .gce_set
    mov eax, [r15 + GD_GCE_DISP]
    mov ecx, [r15 + GD_GCE_TRANS]
    mov edx, [r15 + GD_GCE_DELAY]
.gce_set:
    mov [rsp + L_DISP], eax
    mov [rsp + L_TRANS], ecx
    mov [rsp + L_DELAY], edx
    mov dword [r15 + GD_GCE], 0

    ; Image rectangle clipped to the logical screen.
    mov eax, [r15 + GD_WIDTH]
    sub eax, [rsp + L_LEFT]
    jg @f
    xor eax, eax
@@:
    cmp eax, [rsp + L_FW]
    jbe @f
    mov eax, [rsp + L_FW]
@@:
    mov [rsp + L_VISW], eax
    mov ecx, [r15 + GD_HEIGHT]
    sub ecx, [rsp + L_TOP]
    jg @f
    xor ecx, ecx
@@:
    cmp ecx, [rsp + L_FH]
    jbe @f
    mov ecx, [rsp + L_FH]
@@:
    test eax, eax
    jnz @f
    xor ecx, ecx
@@:
    mov [rsp + L_VH], ecx

    ; Disposal 3 keeps the rectangle as it is before this image is drawn.
    cmp dword [rsp + L_DISP], 3
    jne .lzw_start
    mov ebx, [rsp + L_VH]
    test ebx, ebx
    jz .lzw_start
    mov edx, [rsp + L_TOP]
    imul rdx, [r15 + GD_STRIDE]
    add rdx, [r15 + GD_CANVAS]
    mov eax, [rsp + L_LEFT]
    lea rdx, [rdx + rax * 4]
    mov rdi, [r15 + GD_SAVED]
.save_row:
    mov rsi, rdx
    mov ecx, [rsp + L_VISW]
    rep movsd
    add rdx, [r15 + GD_STRIDE]
    dec ebx
    jnz .save_row

.lzw_start:
    mov rsi, [r15 + GD_SRC]
    mov r8, [r15 + GD_LEN]
    mov r9, [r15 + GD_POS]
    xor r10d, r10d
    xor ebx, ebx
    xor r11d, r11d
    xor ebp, ebp
    mov ecx, [rsp + L_MIN]
    mov eax, 1
    shl eax, cl
    mov [rsp + L_CLEAR], eax
    lea r12d, [rcx + 1]
    lea r13d, [rax + 2]
    mov r14d, -1
    xor eax, eax
    mov [rsp + L_Y], eax
    mov [rsp + L_PASS], eax
    mov dword [rsp + L_STEP], 1
    cmp dword [rsp + L_INTER], 0
    je @f
    mov dword [rsp + L_STEP], 8
@@:
    cmp dword [rsp + L_FW], 0
    je .finish
    cmp dword [rsp + L_FH], 0
    je .finish
    gif_set_row

.code:
    cmp r11d, r12d
    jae .have_bits
    test r10d, r10d
    jnz .load_byte
    cmp r9, r8
    jae .trunc_lzw
    movzx r10d, byte [rsi + r9]
    inc r9
    test r10d, r10d
    jz .terminated                  ; block terminator before End of Information
.load_byte:
    cmp r9, r8
    jae .trunc_lzw
    movzx eax, byte [rsi + r9]
    inc r9
    dec r10d
    mov ecx, r11d
    shl rax, cl
    or rbx, rax
    add r11d, 8
    jmp .code
.have_bits:
    mov ecx, r12d
    mov eax, 1
    shl eax, cl
    dec eax
    and eax, ebx
    shr rbx, cl
    sub r11d, r12d
    mov edx, [rsp + L_CLEAR]
    cmp eax, edx
    je .clear_code
    lea ecx, [rdx + 1]
    cmp eax, ecx
    je .finish                      ; End of Information
    lea rdi, [r15 + GD_STACK + LZW_CODES]
    cmp r14d, -1
    je .first_code
    cmp eax, r13d
    ja .lzw_error
    mov ecx, eax
    jb .walk
    dec rdi                         ; KwKwK: prev string + first(prev)
    mov ecx, [rsp + L_FIRST]
    mov [rdi], cl
    mov ecx, r14d
.walk:
    cmp ecx, [rsp + L_CLEAR]
    jb .root
    dec rdi
    movzx edx, byte [r15 + GD_SUFFIX + rcx]
    mov [rdi], dl
    movzx ecx, word [r15 + GD_PREFIX + rcx * 2]
    jmp .walk
.root:
    dec rdi
    mov [rdi], cl
    mov [rsp + L_FIRST], ecx
    cmp r13d, LZW_CODES
    jae .no_add
    mov [r15 + GD_PREFIX + r13 * 2], r14w
    mov [r15 + GD_SUFFIX + r13], cl
    inc r13d
    cmp r12d, 12
    jae .no_add
    mov ecx, r12d
    mov edx, 1
    shl edx, cl
    cmp r13d, edx
    jne .no_add
    inc r12d
.no_add:
    mov r14d, eax
    jmp .emit
.first_code:
    cmp eax, edx
    ja .lzw_error
    dec rdi
    mov [rdi], al
    mov [rsp + L_FIRST], eax
    mov r14d, eax
.emit:
    mov rdx, [rsp + L_DSTROW]
    mov rcx, [rsp + L_PAL]
.emit_pixel:
    movzx eax, byte [rdi]
    cmp ebp, [rsp + L_CURVIS]
    jae .emit_skip
    cmp eax, [rsp + L_TRANS]
    je .emit_skip
    mov eax, [rcx + rax * 4]
    mov [rdx + rbp * 4], eax
.emit_skip:
    inc ebp
    cmp ebp, [rsp + L_FW]
    jne .emit_next
    xor ebp, ebp
    mov eax, [rsp + L_Y]
    add eax, [rsp + L_STEP]
.next_row:
    cmp eax, [rsp + L_FH]
    jb .row_ok
    cmp dword [rsp + L_INTER], 0
    je .finish
    mov ecx, [rsp + L_PASS]
    inc ecx
    cmp ecx, 4
    jae .finish
    mov [rsp + L_PASS], ecx
    mov edx, 16                     ; passes 1..3: step 16 >> pass,
    shr edx, cl                     ; first row step / 2
    mov [rsp + L_STEP], edx
    mov eax, edx
    shr eax, 1
    jmp .next_row
.row_ok:
    mov [rsp + L_Y], eax
    gif_set_row
    mov rdx, [rsp + L_DSTROW]
    mov rcx, [rsp + L_PAL]
.emit_next:
    inc rdi
    lea rax, [r15 + GD_STACK + LZW_CODES]
    cmp rdi, rax
    jb .emit_pixel
    jmp .code

.clear_code:
    mov ecx, [rsp + L_MIN]
    lea r12d, [rcx + 1]
    lea r13d, [rdx + 2]
    mov r14d, -1
    jmp .code

.finish:                            ; skip the rest of the image data
    add r9, r10
    mov [r15 + GD_POS], r9
    call gif_skip_blocks
    test eax, eax
    jnz .fail
    jmp .image_done
.terminated:
    mov [r15 + GD_POS], r9

.image_done:
    mov eax, [rsp + L_DISP]
    mov [r15 + GD_PREV_DISP], eax
    mov eax, [rsp + L_LEFT]
    mov [r15 + GD_PREV_X], eax
    mov eax, [rsp + L_TOP]
    mov [r15 + GD_PREV_Y], eax
    mov eax, [rsp + L_VISW]
    mov [r15 + GD_PREV_W], eax
    mov eax, [rsp + L_VH]
    mov [r15 + GD_PREV_H], eax

    mov rdi, [rsp + L_OUT]
    mov eax, [r15 + GD_FRAME]
    mov [rdi + GIFF_INDEX], eax
    inc eax
    mov [r15 + GD_FRAME], eax
    mov eax, [rsp + L_DELAY]
    mov [rdi + GIFF_DELAY], eax
    mov eax, [rsp + L_DISP]
    mov [rdi + GIFF_DISPOSAL], eax
    mov eax, [rsp + L_LEFT]
    mov [rdi + GIFF_X], eax
    mov eax, [rsp + L_TOP]
    mov [rdi + GIFF_Y], eax
    mov eax, [rsp + L_FW]
    mov [rdi + GIFF_W], eax
    mov eax, [rsp + L_FH]
    mov [rdi + GIFF_H], eax
    mov eax, [rsp + L_TRANS]
    mov ecx, -1
    cmp eax, 256
    cmove eax, ecx
    mov [rdi + GIFF_TRANSPARENT], eax
    mov eax, [rsp + L_INTER]
    mov [rdi + GIFF_INTERLACED], eax
    mov eax, [r15 + GD_LOOP]
    mov [rdi + GIFF_LOOP], eax
    xor eax, eax
    jmp .ret

.lzw_error:
    mov eax, GIF_E_LZW
    jmp .fail
.trunc_lzw:
.trunc:
    mov eax, GIF_E_TRUNCATED
    jmp .fail
.format:
    mov eax, GIF_E_FORMAT
.fail:
    mov [r15 + GD_STATUS], eax
.ret:
    add rsp, L_SIZE
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
