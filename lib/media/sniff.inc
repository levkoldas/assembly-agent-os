; sniff.inc - media type identification by leading bytes (lib/media/sniff.asm).
;
;   media_sniff(rdi=bytes, rsi=len, edx=flags) -> eax MEDIA_KIND_*
;       Examines at most MEDIA_SNIFF_WINDOW leading bytes (the WHATWG MIME
;       Sniffing "resource header" bound, 1445 bytes); callers pass that many
;       bytes when the object is at least that long.  flags bit 0
;       (MEDIA_SNIFF_MD) says the object name ends in ".md".  Never fails:
;       an unrecognised header is MEDIA_KIND_UNKNOWN.  Leaf, SysV
;       clobbers only (rax, rcx, rdx, rsi, rdi, r8-r11).
;
; Kind order of the decision (first match wins):
;   binary signatures (PNG, JPEG, GIF, WEBP, WAV, OGG, FLAC, IVF, WEBM,
;   AV1_OBU, AV2_OBU), then for text (no WHATWG binary data byte in the
;   window): MARKDOWN when MEDIA_SNIFF_MD, else SVG when the XML prolog is
;   followed by an <svg root, else TEXT; anything else UNKNOWN.

MEDIA_KIND_UNKNOWN  = 0
MEDIA_KIND_PNG      = 1
MEDIA_KIND_JPEG     = 2
MEDIA_KIND_GIF      = 3
MEDIA_KIND_WEBP     = 4
MEDIA_KIND_SVG      = 5
MEDIA_KIND_IVF      = 6
MEDIA_KIND_WEBM     = 7
MEDIA_KIND_OGG      = 8
MEDIA_KIND_WAV      = 9
MEDIA_KIND_FLAC     = 10
MEDIA_KIND_AV1_OBU  = 11
MEDIA_KIND_AV2_OBU  = 12
MEDIA_KIND_MARKDOWN = 13
MEDIA_KIND_TEXT     = 14

MEDIA_SNIFF_MD      = 1
MEDIA_SNIFF_WINDOW  = 1445
