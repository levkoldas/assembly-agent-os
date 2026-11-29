; sniff.asm - media type identification by leading bytes.
;
; Algorithm: the WHATWG MIME Sniffing Standard (https://mimesniff.spec.whatwg.org/,
; living standard) byte-pattern matching over the resource header (at most
; 1445 bytes, section 5.2), restricted to the kinds this system decodes and
; extended with the formats WHATWG does not list:
;   PNG   89 50 4E 47 0D 0A 1A 0A                    (WHATWG 6.1 image table)
;   JPEG  FF D8 FF                                   (6.1)
;   GIF   "GIF87a" / "GIF89a"                        (6.1)
;   WEBP  "RIFF" ?? ?? ?? ?? "WEBPVP"                (6.1)
;   WAV   "RIFF" ?? ?? ?? ?? "WAVE"                  (6.2 audio/video table)
;   OGG   "OggS" 00                                  (6.2)
;   WEBM  1A 45 DF A3 then the EBML DocType element (ID 42 82) found at an
;         offset below 38, its EBML variable-size integer length, and the
;         DocType string "webm" (6.2.2 "matches the signature for WebM");
;         extended to accept DocType "matroska" (RFC 9559 section 5.1.1.1:
;         the same EBML header; both feed the one Matroska demuxer).  Trailing
;         NUL bytes of the string are ignored (EBML String padding, RFC 8794
;         section 7.4).
;   FLAC  "fLaC"                                     (RFC 9639 section 6)
;   IVF   "DKIF"                                     (IVF header signature)
;   AV1 low-overhead OBU stream: byte 0 is the obu_header of an
;         OBU_TEMPORAL_DELIMITER ((byte 0 & 0xF8) = 0x10: forbidden bit 0,
;         obu_type 2), required first in every temporal unit (AV1 7.5).
;   AV2 Annex B stream: byte 0 is the obu_length of a temporal delimiter
;         (1, or 2 with obu_extension) and byte 1 its obu_header (0x08, or
;         0x88 with obu_extension: obu_type 2, obu_tlayer_id 0) (AV2 7.3.7,
;         B.2).  The AV1 and AV2 forms are disjoint (an AV1 delimiter header
;         is >= 0x10, an AV2 delimiter length <= 2).
; Text: WHATWG 7.1 "rules for distinguishing if a resource is text or
; binary": text when no binary data byte (00-08, 0B, 0E-1A, 1C-1F) occurs in
; the header.  The UTF-16 byte order marks are not treated as text: this
; system's text model is UTF-8 only, so such resources are UNKNOWN unless a
; binary byte test already said so.  Text resources are MARKDOWN when the
; caller reports a ".md" name, else SVG when, after an optional UTF-8 BOM,
; the XML prolog (whitespace, <?...?> processing instructions including the
; XML declaration, <!-- --> comments and one <!DOCTYPE ...> with an
; optional [...] internal subset and quoted literals; XML 1.0 section 2.8)
; is followed by an "<svg" root start tag (next byte whitespace, '>' or
; '/'), else TEXT.
;
; Complexity O(min(len, 1445)) time, O(1) space; reads only bytes below the
; clamped length.  Contract in sniff.inc.

format ELF64
use64

include 'lib/media/sniff.inc'

public media_sniff

; WHATWG binary data bytes among 00-1F: 00-08, 0B, 0E-1A, 1C-1F.
SNIFF_BINARY_MASK = 0xF7FFC9FF

section '.text' executable

; media_sniff(rdi=bytes, rsi=len, edx=flags) -> eax MEDIA_KIND_*
media_sniff:
    mov r8d, edx
    mov eax, MEDIA_SNIFF_WINDOW
    cmp rsi, rax
    cmova rsi, rax

    cmp rsi, 3
    jb .tiny
    cmp word [rdi], 0xD8FF
    jne .png
    cmp byte [rdi + 2], 0xFF
    je .jpeg
.png:
    cmp rsi, 8
    jb .gif
    mov rax, [rdi]
    mov rcx, 0x0A1A0A0D474E5089
    cmp rax, rcx
    je .is_png
.gif:
    cmp rsi, 6
    jb .ogg
    cmp dword [rdi], 'GIF8'
    jne .riff
    cmp byte [rdi + 5], 'a'
    jne .riff
    mov al, [rdi + 4]
    cmp al, '7'
    je .is_gif
    cmp al, '9'
    je .is_gif
.riff:
    cmp rsi, 12
    jb .ogg
    cmp dword [rdi], 'RIFF'
    jne .ogg
    cmp dword [rdi + 8], 'WAVE'
    je .is_wav
    cmp rsi, 14
    jb .ogg
    cmp dword [rdi + 8], 'WEBP'
    jne .ogg
    cmp word [rdi + 12], 'VP'
    je .is_webp
.ogg:
    cmp rsi, 5
    jb .four
    cmp dword [rdi], 'OggS'
    jne .four
    cmp byte [rdi + 4], 0
    je .is_ogg
.four:
    cmp rsi, 4
    jb .obu
    mov eax, [rdi]
    cmp eax, 'fLaC'
    je .is_flac
    cmp eax, 'DKIF'
    je .is_ivf
    cmp eax, 0xA3DF451A
    jne .obu

    ; EBML header: look for the DocType element ID 42 82 below offset 38.
    mov ecx, 4
.ebml_scan:
    cmp ecx, 38
    jae .obu
    lea eax, [rcx + 1]
    cmp rax, rsi
    jae .obu
    cmp word [rdi + rcx], 0x8242
    jne .ebml_next
    lea edx, [rcx + 2]              ; first byte of the size vint
    cmp rdx, rsi
    jae .obu
    movzx eax, byte [rdi + rdx]
    test eax, eax
    jz .ebml_next                   ; no length marker in 8 bits: not a vint
    bsr r9d, eax                    ; marker bit h; vint length 8 - h
    btr eax, r9d                    ; value bits of the first byte
    mov r10d, 8
    sub r10d, r9d
    lea r9d, [rdx + 1]
    add edx, r10d                   ; string start
    cmp rdx, rsi
    ja .obu
.ebml_vint:
    cmp r9d, edx
    jae .ebml_len
    shl rax, 8
    movzx r11d, byte [rdi + r9]
    or rax, r11
    inc r9d
    jmp .ebml_vint
.ebml_len:
    mov r9, rsi
    sub r9, rdx
    cmp rax, r9
    ja .obu                         ; string runs past the header
.ebml_trim:
    test rax, rax
    jz .ebml_next
    lea r9, [rdi + rdx]
    cmp byte [r9 + rax - 1], 0
    jne .ebml_doctype
    dec rax
    jmp .ebml_trim
.ebml_doctype:
    cmp rax, 4
    jne .ebml_matroska
    cmp dword [r9], 'webm'
    je .is_webm
    jmp .ebml_next
.ebml_matroska:
    cmp rax, 8
    jne .ebml_next
    mov r10, 'matroska'
    cmp [r9], r10
    je .is_webm
.ebml_next:
    inc ecx
    jmp .ebml_scan

.tiny:
    test rsi, rsi
    jz .text_kind
.obu:
    movzx eax, byte [rdi]
    mov ecx, eax
    and ecx, 0xF8
    cmp ecx, 0x10
    je .is_av1
    cmp rsi, 2
    jb .text
    lea ecx, [rax - 1]
    cmp ecx, 1
    ja .text
    shl ecx, 7                      ; obu_extension_flag
    or ecx, 0x08                    ; obu_type 2, obu_tlayer_id 0
    cmp cl, [rdi + 1]
    je .is_av2

.text:
    xor ecx, ecx
    mov edx, SNIFF_BINARY_MASK
.text_scan:
    cmp rcx, rsi
    jae .text_kind
    movzx eax, byte [rdi + rcx]
    inc rcx
    cmp eax, 0x1F
    ja .text_scan
    bt edx, eax
    jnc .text_scan
    mov eax, MEDIA_KIND_UNKNOWN
    ret

.text_kind:
    test r8d, MEDIA_SNIFF_MD
    jnz .is_md
    ; SVG: optional UTF-8 BOM, XML prolog, then the <svg root tag.
    xor ecx, ecx
    cmp rsi, 3
    jb .prolog
    cmp word [rdi], 0xBBEF
    jne .prolog
    cmp byte [rdi + 2], 0xBF
    jne .prolog
    mov ecx, 3
.prolog:
    cmp rcx, rsi
    jae .is_text
    movzx eax, byte [rdi + rcx]
    cmp eax, ' '
    je .prolog_ws
    cmp eax, 9
    je .prolog_ws
    cmp eax, 10
    je .prolog_ws
    cmp eax, 13
    je .prolog_ws
    cmp eax, '<'
    jne .is_text
    lea rdx, [rcx + 1]
    cmp rdx, rsi
    jae .is_text
    movzx eax, byte [rdi + rdx]
    cmp eax, '?'
    je .prolog_pi
    cmp eax, '!'
    je .prolog_bang
    lea rdx, [rcx + 5]
    cmp rdx, rsi
    ja .is_text
    cmp dword [rdi + rcx], '<svg'
    jne .is_text
    movzx eax, byte [rdi + rcx + 4]
    cmp eax, '>'
    je .is_svg
    cmp eax, '/'
    je .is_svg
    cmp eax, ' '
    je .is_svg
    cmp eax, 9
    je .is_svg
    cmp eax, 10
    je .is_svg
    cmp eax, 13
    je .is_svg
    jmp .is_text
.prolog_ws:
    inc rcx
    jmp .prolog

.prolog_pi:                         ; <? ... ?>
    add rcx, 2
.pi_scan:
    lea rdx, [rcx + 1]
    cmp rdx, rsi
    jae .is_text
    cmp word [rdi + rcx], '?>'
    je .pi_end
    inc rcx
    jmp .pi_scan
.pi_end:
    add rcx, 2
    jmp .prolog

.prolog_bang:
    lea rdx, [rcx + 4]
    cmp rdx, rsi
    ja .is_text
    cmp dword [rdi + rcx], '<!--'
    jne .doctype
    mov rcx, rdx
.comment_scan:                      ; ... -->
    lea rdx, [rcx + 2]
    cmp rdx, rsi
    jae .is_text
    cmp word [rdi + rcx], '--'
    jne .comment_next
    cmp byte [rdi + rcx + 2], '>'
    je .comment_end
.comment_next:
    inc rcx
    jmp .comment_scan
.comment_end:
    add rcx, 3
    jmp .prolog

.doctype:                           ; <!DOCTYPE ... [ ... ] ... >
    add rcx, 2
    xor r9d, r9d                    ; open quote byte, 0 outside literals
    xor r10d, r10d                  ; 1 inside the internal subset
.doctype_scan:
    cmp rcx, rsi
    jae .is_text
    movzx eax, byte [rdi + rcx]
    inc rcx
    test r9d, r9d
    jz .doctype_plain
    cmp eax, r9d
    jne .doctype_scan
    xor r9d, r9d
    jmp .doctype_scan
.doctype_plain:
    cmp eax, '"'
    je .doctype_quote
    cmp eax, "'"
    je .doctype_quote
    cmp eax, '['
    je .doctype_open
    cmp eax, ']'
    je .doctype_close
    cmp eax, '>'
    jne .doctype_scan
    test r10d, r10d
    jnz .doctype_scan
    jmp .prolog
.doctype_quote:
    mov r9d, eax
    jmp .doctype_scan
.doctype_open:
    mov r10d, 1
    jmp .doctype_scan
.doctype_close:
    xor r10d, r10d
    jmp .doctype_scan

.jpeg:
    mov eax, MEDIA_KIND_JPEG
    ret
.is_png:
    mov eax, MEDIA_KIND_PNG
    ret
.is_gif:
    mov eax, MEDIA_KIND_GIF
    ret
.is_wav:
    mov eax, MEDIA_KIND_WAV
    ret
.is_webp:
    mov eax, MEDIA_KIND_WEBP
    ret
.is_ogg:
    mov eax, MEDIA_KIND_OGG
    ret
.is_flac:
    mov eax, MEDIA_KIND_FLAC
    ret
.is_ivf:
    mov eax, MEDIA_KIND_IVF
    ret
.is_webm:
    mov eax, MEDIA_KIND_WEBM
    ret
.is_av1:
    mov eax, MEDIA_KIND_AV1_OBU
    ret
.is_av2:
    mov eax, MEDIA_KIND_AV2_OBU
    ret
.is_md:
    mov eax, MEDIA_KIND_MARKDOWN
    ret
.is_svg:
    mov eax, MEDIA_KIND_SVG
    ret
.is_text:
    mov eax, MEDIA_KIND_TEXT
    ret
