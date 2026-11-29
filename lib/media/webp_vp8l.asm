; webp_vp8l.asm - WebP lossless (VP8L) image stream decoder.
;
; Implements the lossless bitstream of RFC 9649 ("WebP Image Format",
; section 3, "Specification for WebP Lossless Bitstream"):
;   - LSB-first bit reader over the chunk payload (section 3.2);
;   - transforms (section 4): predictor (14 modes, mode 14/15 = black),
;     cross-colour (per-tile int8 multipliers, >> 5), subtract-green and
;     colour indexing (delta-coded palette, 1/2/4/8 bits per index with
;     pixel bundling), each at most once, applied in reverse order;
;   - colour cache (section 5.2.2): hash (0x1e35a7bd * argb) >> (32 - bits);
;   - LZ77 backward references with the 120-entry 2-D distance map
;     (section 5.2.2, "distance mapping");
;   - prefix codes (section 6.2): simple 1/2-symbol codes and normal codes
;     whose lengths are themselves coded with a 19-symbol code-length code
;     (with repeat codes 16/17/18), five codes per group, and the entropy
;     ("meta prefix") image selecting a group per 2^b x 2^b tile.
; Prefix codes are decoded with two-level lookup tables (8-bit root, second
; level sized per root prefix) built by the canonical-code construction of
; zlib's inflate_table (Adler) as specialised by libwebp's
; BuildHuffmanTable: O(alphabet + table) per code; each decoded symbol
; costs one or two table reads.  Incomplete or over-subscribed codes
; (other than a single symbol) are rejected.  Unused group indices of the
; entropy image are remapped away so tables are built only for used groups
; (their codes are still read and validated); a group's slot is the rank
; of its index among the used ones (64Ki-bit set, per-word prefix counts).
;
; Memory: the caller's arena (webp_priv.inc).  The final image (width x
; height u32) is decoded in place: the coded (possibly palette-packed)
; image is entropy-decoded into it, then the inverse transforms run over
; the whole image, the colour-indexing expansion moving the packed rows to
; the buffer's tail first.  Sub-images (transform data, entropy image)
; release their prefix tables when decoded.  Prefix-code table sizes are
; computed (validation pass, no table) before each allocation; when the
; arena is exhausted the remaining codes are still read and measured so
; WA_NEED is the exact requirement.
;
; Time O(pixels + coded bits); peak memory webp_vp8l_work_size() plus the
; prefix tables of entropy groups beyond the first.

format ELF64
use64

include 'lib/media/webp_priv.inc'

public webp_vp8l_decode
public webp_vp8l_work_size

extrn webp_arena_alloc
extrn webp_arena_zero

; ---------------------------------------------------------------------------
; Decoder context (arena).  Module register convention: rbx = context,
; r12 = bit window (next bit in bit 0), r13d = valid bits in the window
; (negative once the stream was over-read = end of stream).  Internal
; functions preserve rbx, rbp, r14, r15 and update r12/r13; they clobber
; rax, rcx, rdx, rsi, rdi, r8-r11.
LC_ARENA        = 0             ; u64 ARENA*
LC_BUF          = 8             ; u64 payload
LC_LEN          = 16            ; u64 payload bytes
LC_POS          = 24            ; u64 next byte to load into the window
LC_MAIN         = 32            ; u64 final image
LC_WIDTH        = 40            ; u32
LC_HEIGHT       = 44            ; u32
LC_NTRANS       = 48            ; u32 transforms read
LC_SEEN         = 52            ; u32 bit per transform type
LC_CACHE_BITS   = 56            ; u32 colour cache bits of the image in flight
LC_HBITS        = 60            ; u32 entropy-image tile bits (0 = one group)
LC_CACHE        = 64            ; u64 colour cache (u32 [1 << bits]) or 0
LC_HIMAGE       = 72            ; u64 entropy image (group index per tile)
LC_GROUPS       = 80            ; u64 group records (0 while measuring)
LC_HXSIZE       = 88            ; u32 entropy image width
LC_TRANS        = 128           ; 4 transform records
LT_TYPE         = 0             ; u32 0 predictor, 1 cross-colour,
                                ;     2 subtract green, 3 colour indexing
LT_BITS         = 4             ; u32 tile bits / pixel bundling bits
LT_XSIZE        = 8             ; u32 width the transform applies to
LT_YSIZE        = 12            ; u32 height
LT_DATA         = 16            ; u64 tile image / expanded palette
LT_SIZE         = 32
LC_LENTAB       = 256           ; u32 [128] code-length code table
LC_CLCL         = 768           ; u8 [19] code-length code lengths
LC_LENGTHS      = 800           ; u8 [2328] code lengths of one code
LC_SORTED       = 3136          ; u16 [2328] symbols sorted by length
LC_COUNT        = 7808          ; u32 [16] codes per length
LC_OFFSET       = 7872          ; u32 [16] sorted offsets per length
LC_SIZE         = 7936

; Group record: table pointers of the five codes.
G_GREEN         = 0             ; green + length prefixes + cache indices
G_RED           = 8
G_BLUE          = 16
G_ALPHA         = 24
G_DIST          = 32
G_SIZE          = 40

ROOT_BITS       = 8
MAX_CODE_LEN    = 15
NUM_LITERALS    = 256
NUM_LENGTH_CODES = 24
NUM_DIST_CODES  = 40
MAX_CACHE_BITS  = 11
; Largest table of one group (root 8): libwebp's kTableSize[11] bound,
; 630 entries for each 256-symbol code, 410 for the distance code and 2704
; for the green code with an 11-bit cache (zlib "enough" counts).
GROUP_TABLE_MAX = (630 * 3 + 410 + 2704) * 4 + 5 * 64
USED_SET_BYTES  = 65536 / 8     ; one bit per possible group index
USED_PREFIX_BYTES = 65536 / 64 * 4 ; used indices below each 64-bit word

section '.rodata' align 64

code_length_order:
    db 17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15
repeat_extra:
    db 2, 3, 7
repeat_offset:
    db 3, 3, 11
; RFC 9649 section 5.2.2: distance codes 1..120 -> (dy, 8 - dx) packed as
; dy << 4 | (8 - dx)'s complement form used below (xoffset = 8 - low nibble).
code_to_plane:
    db 0x18, 0x07, 0x17, 0x19, 0x28, 0x06, 0x27, 0x29, 0x16, 0x1a
    db 0x26, 0x2a, 0x38, 0x05, 0x37, 0x39, 0x15, 0x1b, 0x36, 0x3a
    db 0x25, 0x2b, 0x48, 0x04, 0x47, 0x49, 0x14, 0x1c, 0x35, 0x3b
    db 0x46, 0x4a, 0x24, 0x2c, 0x58, 0x45, 0x4b, 0x34, 0x3c, 0x03
    db 0x57, 0x59, 0x13, 0x1d, 0x56, 0x5a, 0x23, 0x2d, 0x44, 0x4c
    db 0x55, 0x5b, 0x33, 0x3d, 0x68, 0x02, 0x67, 0x69, 0x12, 0x1e
    db 0x66, 0x6a, 0x22, 0x2e, 0x54, 0x5c, 0x43, 0x4d, 0x65, 0x6b
    db 0x32, 0x3e, 0x78, 0x01, 0x77, 0x79, 0x53, 0x5d, 0x11, 0x1f
    db 0x64, 0x6c, 0x42, 0x4e, 0x76, 0x7a, 0x21, 0x2f, 0x75, 0x7b
    db 0x31, 0x3f, 0x63, 0x6d, 0x52, 0x5e, 0x00, 0x74, 0x7c, 0x41
    db 0x4f, 0x10, 0x20, 0x62, 0x6e, 0x30, 0x73, 0x7d, 0x51, 0x5f
    db 0x40, 0x72, 0x7e, 0x61, 0x6f, 0x50, 0x71, 0x7f, 0x60, 0x70

align 16
mask_green:     dd 0x0000ff00, 0x0000ff00, 0x0000ff00, 0x0000ff00

section '.text' executable

; webp_vp8l_work_size(edi=width, esi=height) -> rax bytes
webp_vp8l_work_size:
    mov eax, edi
    mov ecx, esi
    imul rax, rcx
    shl rax, 2                      ; final image
    add rax, LC_SIZE + 64 + 64
    lea edx, [rdi + 3]
    shr edx, 2
    lea ecx, [rsi + 3]
    shr ecx, 2
    imul rdx, rcx
    shl rdx, 2
    add rdx, 64
    lea rdx, [rdx + rdx*2]          ; predictor, cross-colour, entropy images
    add rax, rdx
    add rax, 2 * (256 * 4 + 64)     ; palette image + expanded palette
    add rax, USED_SET_BYTES + USED_PREFIX_BYTES + 64 ; used group set
    add rax, 2 * GROUP_TABLE_MAX    ; one sub-image group + one main group
    add rax, 2 * (G_SIZE + 64)      ; group records
    add rax, 2 * ((4 shl MAX_CACHE_BITS) + 64) ; colour caches
    ret

; ---------------------------------------------------------------------------
; Bit window.

; vp8l_fill: top the window up to >= 32 bits while data remain.
; Clobbers rax, rcx, rdx.
vp8l_fill:
    cmp r13d, 32
    jge .ret
    test r13d, r13d
    js .ret
    mov rax, [rbx + LC_POS]
    mov rdx, [rbx + LC_LEN]
    sub rdx, rax
    cmp rdx, 8
    jb .bytes
    mov rdx, [rbx + LC_BUF]
    mov rdx, [rdx + rax]
    mov ecx, r13d
    shl rdx, cl
    or r12, rdx
    mov edx, 63
    sub edx, r13d
    shr edx, 3
    add rax, rdx
    mov [rbx + LC_POS], rax
    lea r13d, [r13d + edx*8]
.ret:
    ret
.bytes:
    test rdx, rdx
    jz .ret
    mov rdx, [rbx + LC_BUF]
    movzx edx, byte [rdx + rax]
    mov ecx, r13d
    shl rdx, cl
    or r12, rdx
    inc rax
    mov [rbx + LC_POS], rax
    add r13d, 8
    cmp r13d, 56
    jg .ret
    mov rdx, [rbx + LC_LEN]
    sub rdx, rax
    jmp .bytes

; vp8l_read(esi=n, 0..24) -> eax value.  Clobbers rax, rcx, rdx.
vp8l_read:
    cmp r13d, esi
    jge .have
    call vp8l_fill
.have:
    mov ecx, esi
    mov eax, 1
    shl eax, cl
    dec eax
    and eax, r12d
    shr r12, cl
    sub r13d, esi
    ret

; vp8l_symbol(rsi=table) -> eax symbol.  Clobbers rax, rcx, rdx, r8.
vp8l_symbol:
    cmp r13d, 15
    jge .ok
    call vp8l_fill
.ok:
    mov eax, r12d
    and eax, 0xff
    mov edx, [rsi + rax*4]
    movzx ecx, dl
    cmp ecx, ROOT_BITS
    ja .second
    shr r12, cl
    sub r13d, ecx
    shr edx, 16
    mov eax, edx
    ret
.second:
    shr r12, ROOT_BITS
    sub r13d, ROOT_BITS
    sub ecx, ROOT_BITS
    mov r8d, 1
    shl r8d, cl
    dec r8d
    and r8d, r12d
    shr edx, 16
    add eax, edx
    add eax, r8d
    mov edx, [rsi + rax*4]
    movzx ecx, dl
    shr r12, cl
    sub r13d, ecx
    shr edx, 16
    mov eax, edx
    ret

; ---------------------------------------------------------------------------
; webp_vp8l_decode(rdi=payload, rsi=bytes, rdx=ARENA*, ecx=width,
;                  r8d=height, r9d=kind) -> eax status, rdx = pixels
webp_vp8l_decode:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov [rsp + 0], rdi
    mov [rsp + 8], rsi
    mov [rsp + 16], ecx
    mov [rsp + 20], r8d
    mov [rsp + 24], r9d
    mov r14, rdx
    mov rdi, rdx
    mov esi, LC_SIZE
    call webp_arena_alloc
    test rax, rax
    jz .budget
    mov rbx, rax
    mov [rbx + LC_ARENA], r14
    mov rax, [rsp + 0]
    mov [rbx + LC_BUF], rax
    mov rax, [rsp + 8]
    mov [rbx + LC_LEN], rax
    xor eax, eax
    mov [rbx + LC_POS], rax
    mov [rbx + LC_NTRANS], eax
    mov [rbx + LC_SEEN], eax
    mov ecx, [rsp + 16]
    mov [rbx + LC_WIDTH], ecx
    mov ecx, [rsp + 20]
    mov [rbx + LC_HEIGHT], ecx
    xor r12d, r12d
    xor r13d, r13d
    cmp dword [rsp + 24], VP8L_KIND_IMAGE
    jne .stream
    mov esi, 8
    call vp8l_read
    cmp eax, 0x2f
    jne .bitstream
    mov esi, 14
    call vp8l_read
    inc eax
    cmp eax, [rbx + LC_WIDTH]
    jne .bitstream
    mov esi, 14
    call vp8l_read
    inc eax
    cmp eax, [rbx + LC_HEIGHT]
    jne .bitstream
    mov esi, 1
    call vp8l_read                  ; alpha hint (container reports it)
    mov esi, 3
    call vp8l_read
    test eax, eax
    jnz .bitstream
    test r13d, r13d
    js .truncated
.stream:
    mov eax, [rbx + LC_WIDTH]
    mov esi, [rbx + LC_HEIGHT]
    imul rsi, rax
    shl rsi, 2
    mov rdi, r14
    call webp_arena_alloc
    test rax, rax
    jz .budget
    mov [rbx + LC_MAIN], rax
    mov rdi, rax
    mov esi, [rbx + LC_WIDTH]
    mov edx, [rbx + LC_HEIGHT]
    mov ecx, 1
    call vp8l_image_stream
    test eax, eax
    jnz .out
    call vp8l_inverse_transforms
    mov rdx, [rbx + LC_MAIN]
    xor eax, eax
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.budget:
    mov eax, WEBP_E_BUDGET
    jmp .out
.bitstream:
    mov eax, WEBP_E_BITSTREAM
    jmp .out
.truncated:
    mov eax, WEBP_E_TRUNCATED
    jmp .out

; ---------------------------------------------------------------------------
; vp8l_image_stream(rdi=data or 0, esi=xsize, edx=ysize, ecx=level0)
;   -> eax status, rdx = data
; Level 0 (the main image) reads the transforms and may use an entropy
; image; its pixels go to rdi.  Sub-images allocate their pixels, decode,
; and release their prefix tables and cache.
IS_X            = 0
IS_Y            = 4
IS_LEVEL0       = 8
IS_CACHE_BITS   = 12
IS_DATA         = 16
IS_MARK         = 24
IS_FRAME        = 40

vp8l_image_stream:
    push rbp
    push r14
    push r15
    sub rsp, IS_FRAME
    mov [rsp + IS_DATA], rdi
    mov [rsp + IS_X], esi
    mov [rsp + IS_Y], edx
    mov [rsp + IS_LEVEL0], ecx
    test ecx, ecx
    jz .cache
.transforms:
    mov esi, 1
    call vp8l_read
    test eax, eax
    jz .cache
    mov esi, [rsp + IS_X]
    mov edx, [rsp + IS_Y]
    call vp8l_read_transform
    test eax, eax
    jnz .ret
    mov [rsp + IS_X], edx
    jmp .transforms
.cache:
    xor eax, eax
    mov [rsp + IS_CACHE_BITS], eax
    mov esi, 1
    call vp8l_read
    test eax, eax
    jz .data
    mov esi, 4
    call vp8l_read
    test eax, eax
    jz .bitstream
    cmp eax, MAX_CACHE_BITS
    ja .bitstream
    mov [rsp + IS_CACHE_BITS], eax
.data:
    test r13d, r13d
    js .truncated
    cmp dword [rsp + IS_LEVEL0], 0
    jne .mark
    mov eax, [rsp + IS_X]
    mov esi, [rsp + IS_Y]
    imul rsi, rax
    shl rsi, 2
    mov rdi, [rbx + LC_ARENA]
    call webp_arena_alloc
    test rax, rax
    jz .budget
    mov [rsp + IS_DATA], rax
.mark:
    mov rax, [rbx + LC_ARENA]
    mov rax, [rax + WA_CUR]
    mov [rsp + IS_MARK], rax
    mov esi, [rsp + IS_X]
    mov edx, [rsp + IS_Y]
    mov ecx, [rsp + IS_LEVEL0]
    mov r8d, [rsp + IS_CACHE_BITS]
    call vp8l_read_codes
    test eax, eax
    jnz .ret
    ; Colour cache of this image (zeroed: unset entries read as 0).
    mov ecx, [rsp + IS_CACHE_BITS]
    mov [rbx + LC_CACHE_BITS], ecx
    xor eax, eax
    mov [rbx + LC_CACHE], rax
    test ecx, ecx
    jz .cache_done
    mov esi, 4
    shl esi, cl
    mov rdi, [rbx + LC_ARENA]
    call webp_arena_alloc
    mov [rbx + LC_CACHE], rax
    test rax, rax
    jz .cache_done
    mov rdi, rax
    mov ecx, [rbx + LC_CACHE_BITS]
    mov esi, 4
    shl esi, cl
    call webp_arena_zero
.cache_done:
    mov rax, [rbx + LC_ARENA]
    cmp qword [rax + WA_NEED], 0
    jne .budget
    mov rdi, [rsp + IS_DATA]
    mov esi, [rsp + IS_X]
    mov edx, [rsp + IS_Y]
    call vp8l_decode_data
    test eax, eax
    jnz .ret
    cmp dword [rsp + IS_LEVEL0], 0
    jne .done
    mov rax, [rbx + LC_ARENA]
    mov rcx, [rsp + IS_MARK]
    mov [rax + WA_CUR], rcx
.done:
    xor eax, eax
    mov rdx, [rsp + IS_DATA]
.ret:
    add rsp, IS_FRAME
    pop r15
    pop r14
    pop rbp
    ret
.budget:
    mov eax, WEBP_E_BUDGET
    jmp .ret
.bitstream:
    mov eax, WEBP_E_BITSTREAM
    jmp .ret
.truncated:
    mov eax, WEBP_E_TRUNCATED
    jmp .ret

; ---------------------------------------------------------------------------
; vp8l_read_transform(esi=xsize, edx=ysize) -> eax status, edx = xsize for
; the transforms and image read after it.
vp8l_read_transform:
    push rbp
    push r14
    push r15
    mov r14d, esi
    mov r15d, edx
    mov esi, 2
    call vp8l_read
    mov ecx, eax
    mov edx, 1
    shl edx, cl
    test [rbx + LC_SEEN], edx
    jnz .bitstream
    or [rbx + LC_SEEN], edx
    mov edx, [rbx + LC_NTRANS]
    inc dword [rbx + LC_NTRANS]
    shl edx, 5
    lea rbp, [rbx + LC_TRANS + rdx]
    mov [rbp + LT_TYPE], eax
    mov [rbp + LT_XSIZE], r14d
    mov [rbp + LT_YSIZE], r15d
    mov dword [rbp + LT_BITS], 0
    mov qword [rbp + LT_DATA], 0
    cmp eax, 2
    je .ok
    cmp eax, 3
    je .palette
    ; predictor / cross-colour: tile bits 2..9 and the tile image
    mov esi, 3
    call vp8l_read
    add eax, 2
    mov [rbp + LT_BITS], eax
    mov ecx, eax
    mov esi, 1
    shl esi, cl
    dec esi
    mov edx, esi
    add esi, r14d
    shr esi, cl
    add edx, r15d
    shr edx, cl
    xor edi, edi
    xor ecx, ecx
    call vp8l_image_stream
    test eax, eax
    jnz .ret
    mov [rbp + LT_DATA], rdx
.ok:
    xor eax, eax
    mov edx, r14d
.ret:
    pop r15
    pop r14
    pop rbp
    ret
.bitstream:
    mov eax, WEBP_E_BITSTREAM
    jmp .ret
.palette:
    mov esi, 8
    call vp8l_read
    inc eax
    mov r15d, eax                   ; colours (ysize no longer needed)
    xor ecx, ecx
    cmp eax, 16
    ja .bits
    inc ecx
    cmp eax, 4
    ja .bits
    inc ecx
    cmp eax, 2
    ja .bits
    inc ecx
.bits:
    mov [rbp + LT_BITS], ecx
    mov eax, 1
    shl eax, cl
    dec eax
    add r14d, eax
    shr r14d, cl                    ; packed width
    xor edi, edi
    mov esi, r15d
    mov edx, 1
    xor ecx, ecx
    call vp8l_image_stream
    test eax, eax
    jnz .ret
    push rdx
    ; expanded palette: 1 << (8 >> bits) entries, delta-decoded bytewise,
    ; zero (transparent black) beyond the coded colours
    mov ecx, [rbp + LT_BITS]
    mov eax, 8
    shr eax, cl
    mov ecx, eax
    mov esi, 4
    shl esi, cl
    mov rdi, [rbx + LC_ARENA]
    call webp_arena_alloc
    pop rdx
    test rax, rax
    jz .budget
    mov [rbp + LT_DATA], rax
    mov ecx, [rdx]
    mov [rax], ecx
    lea r8d, [r15d*4]               ; coded bytes
    mov r9d, 4
.delta:
    cmp r9d, r8d
    jae .tail
    mov cl, [rdx + r9]
    add cl, [rax + r9 - 4]
    mov [rax + r9], cl
    inc r9d
    jmp .delta
.tail:
    mov ecx, [rbp + LT_BITS]
    mov r8d, 8
    shr r8d, cl
    mov ecx, r8d
    mov r8d, 4
    shl r8d, cl
.zero:
    cmp r9d, r8d
    jae .ok
    mov byte [rax + r9], 0
    inc r9d
    jmp .zero
.budget:
    mov eax, WEBP_E_BUDGET
    jmp .ret

; ---------------------------------------------------------------------------
; vp8l_read_codes(esi=xsize, edx=ysize, ecx=allow entropy image,
;                 r8d=cache bits) -> eax status
; Sets LC_HBITS, LC_HXSIZE, LC_HIMAGE, LC_GROUPS.  With the arena exhausted
; (WA_NEED set) the codes are still read, validated and measured.
RC_X            = 0
RC_Y            = 4
RC_CACHE        = 8
RC_NMAX         = 12
RC_NGROUPS      = 16
RC_I            = 20
RC_J            = 24
RC_MAP          = 32
RC_HIMAGE       = 40
RC_HBITS        = 48
RC_HX           = 52
RC_GROUPS       = 56
RC_SLOT         = 64
RC_FRAME        = 72

vp8l_read_codes:
    push rbp
    push r14
    push r15
    sub rsp, RC_FRAME
    mov [rsp + RC_X], esi
    mov [rsp + RC_Y], edx
    mov [rsp + RC_CACHE], r8d
    mov dword [rsp + RC_NMAX], 1
    mov dword [rsp + RC_NGROUPS], 1
    xor eax, eax
    mov [rsp + RC_MAP], rax
    mov [rsp + RC_HIMAGE], rax
    mov [rsp + RC_HBITS], eax
    mov [rsp + RC_HX], eax
    mov [rsp + RC_SLOT], eax
    test ecx, ecx
    jz .groups
    mov esi, 1
    call vp8l_read
    test eax, eax
    jz .groups
    mov esi, 3
    call vp8l_read
    add eax, 2
    mov [rsp + RC_HBITS], eax
    mov ecx, eax
    mov esi, 1
    shl esi, cl
    dec esi
    mov edx, esi
    add esi, [rsp + RC_X]
    shr esi, cl
    add edx, [rsp + RC_Y]
    shr edx, cl
    mov [rsp + RC_HX], esi
    mov r14d, esi
    imul r14d, edx                  ; tiles
    xor edi, edi
    xor ecx, ecx
    call vp8l_image_stream
    test eax, eax
    jnz .ret
    mov [rsp + RC_HIMAGE], rdx
    ; Group index = red:green bytes.  Used indices are collected in a
    ; 65536-bit set; the slot of index v is the number of used indices
    ; below v (per-word prefix counts + the bits below v in its word), so
    ; tables exist only for used groups, in index order.
    mov rdi, [rbx + LC_ARENA]
    mov esi, USED_SET_BYTES + USED_PREFIX_BYTES
    call webp_arena_alloc
    test rax, rax
    jz .budget
    mov [rsp + RC_MAP], rax
    mov rdi, rax
    mov esi, USED_SET_BYTES
    call webp_arena_zero
    mov rdx, [rsp + RC_HIMAGE]
    xor ecx, ecx
    mov r8d, 1                      ; largest index + 1
.scan:
    cmp ecx, r14d
    jae .scan_done
    mov r9d, [rdx + rcx*4]
    shr r9d, 8
    and r9d, 0xffff
    mov [rdx + rcx*4], r9d
    mov r10d, r9d
    shr r10d, 6
    xor r11d, r11d
    bts r11, r9
    or [rax + r10*8], r11
    inc r9d
    cmp r9d, r8d
    cmova r8d, r9d
    inc ecx
    jmp .scan
.scan_done:
    mov [rsp + RC_NMAX], r8d
    xor ecx, ecx
    xor r9d, r9d                    ; used indices so far
.prefix:
    mov [rax + USED_SET_BYTES + rcx*4], r9d
    mov r11, [rax + rcx*8]
    call vp8l_popcount
    add r9d, r11d
    inc ecx
    cmp ecx, USED_SET_BYTES / 8
    jb .prefix
    mov [rsp + RC_NGROUPS], r9d
    xor r15d, r15d
.remap:
    cmp r15d, r14d
    jae .groups
    mov r9d, [rdx + r15*4]
    mov r10d, r9d
    shr r10d, 6
    mov r11, [rax + r10*8]
    mov ecx, r9d
    and ecx, 63
    mov r8d, 1
    shl r8, cl
    dec r8
    and r11, r8
    call vp8l_popcount
    add r11d, [rax + USED_SET_BYTES + r10*4]
    mov [rdx + r15*4], r11d
    inc r15d
    jmp .remap
.groups:
    test r13d, r13d
    js .truncated
    mov eax, [rsp + RC_HBITS]
    mov [rbx + LC_HBITS], eax
    mov eax, [rsp + RC_HX]
    mov [rbx + LC_HXSIZE], eax
    mov rax, [rsp + RC_HIMAGE]
    mov [rbx + LC_HIMAGE], rax
    mov esi, [rsp + RC_NGROUPS]
    imul esi, G_SIZE
    mov rdi, [rbx + LC_ARENA]
    call webp_arena_alloc
    mov [rsp + RC_GROUPS], rax
    mov [rbx + LC_GROUPS], rax
    mov dword [rsp + RC_I], 0
.group:
    mov eax, [rsp + RC_I]
    cmp eax, [rsp + RC_NMAX]
    jae .ok
    xor r15, r15                    ; group record, 0 = validate only
    mov rcx, [rsp + RC_MAP]
    test rcx, rcx
    jz .unmapped
    mov edx, eax
    shr edx, 6
    mov rdx, [rcx + rdx*8]
    bt rdx, rax
    jnc .codes                      ; unused index
    mov eax, [rsp + RC_SLOT]
    inc dword [rsp + RC_SLOT]
.unmapped:
    mov r15d, 1                     ; build tables
    mov rcx, [rsp + RC_GROUPS]
    test rcx, rcx
    jz .codes
    imul eax, G_SIZE
    lea r15, [rcx + rax]
.codes:
    mov dword [rsp + RC_J], 0
.code:
    mov eax, [rsp + RC_J]
    mov esi, NUM_DIST_CODES
    cmp eax, 4
    je .alphabet
    mov esi, NUM_LITERALS
    test eax, eax
    jnz .alphabet
    mov esi, NUM_LITERALS + NUM_LENGTH_CODES
    mov ecx, [rsp + RC_CACHE]
    test ecx, ecx
    jz .alphabet
    mov edx, 1
    shl edx, cl
    add esi, edx
.alphabet:
    xor edx, edx
    test r15, r15
    setnz dl
    call vp8l_read_code
    test eax, eax
    jnz .ret
    cmp r15, 1
    jbe .next_code                  ; measuring: no record
    mov eax, [rsp + RC_J]
    mov [r15 + rax*8], rdx
.next_code:
    inc dword [rsp + RC_J]
    cmp dword [rsp + RC_J], 5
    jb .code
    inc dword [rsp + RC_I]
    jmp .group
.ok:
    xor eax, eax
.ret:
    add rsp, RC_FRAME
    pop r15
    pop r14
    pop rbp
    ret
.budget:
    mov eax, WEBP_E_BUDGET
    jmp .ret
.truncated:
    mov eax, WEBP_E_TRUNCATED
    jmp .ret

; ---------------------------------------------------------------------------
; vp8l_read_code(esi=alphabet, edx=build) -> eax status, rdx = table (0
; when not built or while measuring).
vp8l_read_code:
    push rbp
    push r14
    push r15
    mov r14d, esi
    mov r15d, edx
    lea rdi, [rbx + LC_LENGTHS]
    mov esi, r14d
    call webp_arena_zero
    mov esi, 1
    call vp8l_read
    test eax, eax
    jz .normal
    mov esi, 1
    call vp8l_read
    mov ebp, eax                    ; second symbol present
    mov esi, 1
    call vp8l_read
    test eax, eax
    mov esi, 1
    jz .first
    mov esi, 8
.first:
    call vp8l_read
    mov byte [rbx + LC_LENGTHS + rax], 1
    test ebp, ebp
    jz .lengths_done
    mov esi, 8
    call vp8l_read
    mov byte [rbx + LC_LENGTHS + rax], 1
    jmp .lengths_done
.normal:
    xor eax, eax
    mov [rbx + LC_CLCL], rax
    mov [rbx + LC_CLCL + 8], rax
    mov [rbx + LC_CLCL + 16], eax
    mov esi, 4
    call vp8l_read
    lea ebp, [eax + 4]              ; code-length codes present
    xor r8d, r8d
.clcl:
    cmp r8d, ebp
    jae .clcl_done
    push r8
    mov esi, 3
    call vp8l_read
    pop r8
    lea rcx, [code_length_order]
    movzx ecx, byte [rcx + r8]
    mov [rbx + LC_CLCL + rcx], al
    inc r8d
    jmp .clcl
.clcl_done:
    lea rdi, [rbx + LC_LENTAB]
    mov esi, 7
    lea rdx, [rbx + LC_CLCL]
    mov ecx, 19
    call vp8l_build
    test eax, eax
    jz .bitstream
    ; optional count of code-length symbols to read
    mov ebp, r14d                   ; max_symbol
    mov esi, 1
    call vp8l_read
    test eax, eax
    jz .read_lengths
    mov esi, 3
    call vp8l_read
    lea esi, [eax*2 + 2]
    call vp8l_read
    lea ebp, [eax + 2]
    cmp ebp, r14d
    ja .bitstream
.read_lengths:
    xor r9d, r9d                    ; symbol
    mov r10d, 8                     ; previous non-zero length
.length:
    cmp r9d, r14d
    jae .lengths_done
    test ebp, ebp
    jz .lengths_done
    dec ebp
    cmp r13d, 7
    jge .peek
    call vp8l_fill
.peek:
    mov eax, r12d
    and eax, 127
    mov edx, [rbx + LC_LENTAB + rax*4]
    movzx ecx, dl
    shr r12, cl
    sub r13d, ecx
    shr edx, 16
    cmp edx, 16
    jae .repeat
    mov [rbx + LC_LENGTHS + r9], dl
    inc r9d
    test edx, edx
    jz .length
    mov r10d, edx
    jmp .length
.repeat:
    sub edx, 16
    lea rcx, [repeat_extra]
    movzx esi, byte [rcx + rdx]
    lea rcx, [repeat_offset]
    movzx r11d, byte [rcx + rdx]
    xor r8d, r8d                    ; repeated length
    test edx, edx
    cmovz r8d, r10d                 ; code 16 repeats the previous length
    push r8
    push r9
    push r10
    push r11
    call vp8l_read
    pop r11
    pop r10
    pop r9
    pop r8
    add eax, r11d
    lea ecx, [r9d + eax]
    cmp ecx, r14d
    ja .bitstream
.rep:
    mov [rbx + LC_LENGTHS + r9], r8b
    inc r9d
    dec eax
    jnz .rep
    jmp .length
.lengths_done:
    test r13d, r13d
    js .truncated
    xor edi, edi
    mov esi, ROOT_BITS
    lea rdx, [rbx + LC_LENGTHS]
    mov ecx, r14d
    call vp8l_build
    test eax, eax
    jz .bitstream
    xor edx, edx
    test r15d, r15d
    jz .ok
    mov r15d, eax
    mov esi, eax
    shl esi, 2
    mov rdi, [rbx + LC_ARENA]
    call webp_arena_alloc
    test rax, rax
    jz .measured
    mov rbp, rax
    mov rdi, rax
    mov esi, ROOT_BITS
    lea rdx, [rbx + LC_LENGTHS]
    mov ecx, r14d
    call vp8l_build
    mov rdx, rbp
.ok:
    xor eax, eax
.ret:
    pop r15
    pop r14
    pop rbp
    ret
.measured:
    xor edx, edx
    jmp .ok
.bitstream:
    mov eax, WEBP_E_BITSTREAM
    jmp .ret
.truncated:
    mov eax, WEBP_E_TRUNCATED
    jmp .ret

; ---------------------------------------------------------------------------
; vp8l_build(rdi=table or 0, esi=root bits, rdx=lengths u8, ecx=symbols)
;   -> eax table entries (root + second level) | 0 for an invalid code.
; Entry: bits in byte 0, value in bits 16..31.  Root entries of long codes
; hold (second-level bits + root bits, offset of the second-level table
; from the entry's own index).  With rdi = 0 only validates and sizes.
BLD_ROOT        = 0
BLD_RBITS       = 8
BLD_N           = 12
BLD_LENGTHS     = 16
BLD_TOTAL       = 24
BLD_KEY         = 28
BLD_LOW         = 32
BLD_TBITS       = 36
BLD_TSIZE       = 40
BLD_NODES       = 44
BLD_OPEN        = 48
BLD_SYM         = 52
BLD_TABLE       = 56
BLD_FRAME       = 72

vp8l_build:
    push rbp
    push r14
    push r15
    sub rsp, BLD_FRAME
    mov [rsp + BLD_ROOT], rdi
    mov [rsp + BLD_RBITS], esi
    mov [rsp + BLD_N], ecx
    mov [rsp + BLD_LENGTHS], rdx
    ; count[len]
    xor eax, eax
    lea rdi, [rbx + LC_COUNT]
    mov [rdi], rax
    mov [rdi + 8], rax
    mov [rdi + 16], rax
    mov [rdi + 24], rax
    mov [rdi + 32], rax
    mov [rdi + 40], rax
    mov [rdi + 48], rax
    mov [rdi + 56], rax
    xor r8d, r8d
.count:
    cmp r8d, ecx
    jae .counted
    movzx eax, byte [rdx + r8]
    inc dword [rdi + rax*4]
    inc r8d
    jmp .count
.counted:
    cmp [rdi], ecx
    je .fail                        ; every length zero
    lea r9, [rbx + LC_OFFSET]
    mov dword [r9 + 4], 0
    mov r8d, 1
.offsets:
    mov eax, [rdi + r8*4]
    mov ecx, r8d
    mov r10d, 1
    shl r10d, cl
    cmp eax, r10d
    ja .fail
    add eax, [r9 + r8*4]
    mov [r9 + r8*4 + 4], eax
    inc r8d
    cmp r8d, MAX_CODE_LEN
    jb .offsets
    ; sort symbols by (length, symbol)
    mov ecx, [rsp + BLD_N]
    xor r8d, r8d
.sort:
    cmp r8d, ecx
    jae .sorted
    movzx eax, byte [rdx + r8]
    test eax, eax
    jz .sort_next
    mov r10d, [r9 + rax*4]
    cmp r10d, ecx
    jae .fail
    mov [rbx + LC_SORTED + r10*2], r8w
    inc dword [r9 + rax*4]
.sort_next:
    inc r8d
    jmp .sort
.sorted:
    mov ecx, [rsp + BLD_RBITS]
    mov eax, 1
    shl eax, cl
    mov [rsp + BLD_TOTAL], eax
    cmp dword [r9 + MAX_CODE_LEN*4], 1
    jne .general
    ; one symbol: every root entry decodes it with 0 bits
    mov rdi, [rsp + BLD_ROOT]
    test rdi, rdi
    jz .done
    movzx edx, word [rbx + LC_SORTED]
    shl edx, 16
    xor ecx, ecx
.single:
    mov [rdi + rcx*4], edx
    inc ecx
    cmp ecx, eax
    jb .single
    jmp .done
.general:
    mov rax, [rsp + BLD_ROOT]
    mov [rsp + BLD_TABLE], rax
    mov dword [rsp + BLD_KEY], 0
    mov dword [rsp + BLD_LOW], -1
    mov ecx, [rsp + BLD_RBITS]
    mov [rsp + BLD_TBITS], ecx
    mov eax, 1
    shl eax, cl
    mov [rsp + BLD_TSIZE], eax
    mov dword [rsp + BLD_NODES], 1
    mov dword [rsp + BLD_OPEN], 1
    mov dword [rsp + BLD_SYM], 0
    ; root table: lengths 1..root_bits
    mov r14d, 1                     ; len
    mov r15d, 2                     ; step
.root_len:
    cmp r14d, [rsp + BLD_RBITS]
    ja .second_start
    mov eax, [rsp + BLD_OPEN]
    add eax, eax
    add [rsp + BLD_NODES], eax
    sub eax, [rbx + LC_COUNT + r14*4]
    mov [rsp + BLD_OPEN], eax
    test eax, eax
    js .fail
    cmp qword [rsp + BLD_ROOT], 0
    je .root_next
.root_sym:
    cmp dword [rbx + LC_COUNT + r14*4], 0
    je .root_next
    dec dword [rbx + LC_COUNT + r14*4]
    mov eax, [rsp + BLD_SYM]
    inc dword [rsp + BLD_SYM]
    movzx edx, word [rbx + LC_SORTED + rax*2]
    shl edx, 16
    or edx, r14d                    ; entry {len, symbol}
    mov rdi, [rsp + BLD_ROOT]
    mov eax, [rsp + BLD_KEY]
    lea rdi, [rdi + rax*4]
    mov ecx, [rsp + BLD_TSIZE]
.root_rep:
    sub ecx, r15d
    mov [rdi + rcx*4], edx
    jnz .root_rep
    mov edi, [rsp + BLD_KEY]
    mov esi, r14d
    call vp8l_next_key
    mov [rsp + BLD_KEY], eax
    jmp .root_sym
.root_next:
    inc r14d
    add r15d, r15d
    jmp .root_len
.second_start:
    mov r14d, [rsp + BLD_RBITS]
    inc r14d
    mov r15d, 2
.second_len:
    cmp r14d, MAX_CODE_LEN
    ja .check
    mov eax, [rsp + BLD_OPEN]
    add eax, eax
    add [rsp + BLD_NODES], eax
    sub eax, [rbx + LC_COUNT + r14*4]
    mov [rsp + BLD_OPEN], eax
    test eax, eax
    js .fail
.second_sym:
    cmp dword [rbx + LC_COUNT + r14*4], 0
    je .second_next
    mov ecx, [rsp + BLD_RBITS]
    mov eax, 1
    shl eax, cl
    dec eax                         ; mask
    and eax, [rsp + BLD_KEY]
    cmp eax, [rsp + BLD_LOW]
    je .fill2
    mov ebp, eax                    ; new low
    mov rdx, [rsp + BLD_TABLE]
    test rdx, rdx
    jz .size2
    mov ecx, [rsp + BLD_TSIZE]
    lea rdx, [rdx + rcx*4]
    mov [rsp + BLD_TABLE], rdx
.size2:
    ; NextTableBitSize(count, len, root_bits)
    mov ecx, r14d
    sub ecx, [rsp + BLD_RBITS]
    mov eax, 1
    shl eax, cl                     ; left
    mov ecx, r14d
.nts:
    cmp ecx, MAX_CODE_LEN
    jae .nts_done
    sub eax, [rbx + LC_COUNT + rcx*4]
    test eax, eax
    jle .nts_done
    inc ecx
    add eax, eax
    jmp .nts
.nts_done:
    sub ecx, [rsp + BLD_RBITS]
    mov [rsp + BLD_TBITS], ecx
    mov eax, 1
    shl eax, cl
    mov [rsp + BLD_TSIZE], eax
    add [rsp + BLD_TOTAL], eax
    mov [rsp + BLD_LOW], ebp
    mov rdi, [rsp + BLD_ROOT]
    test rdi, rdi
    jz .fill2
    mov rax, [rsp + BLD_TABLE]
    sub rax, rdi
    shr rax, 2
    sub eax, ebp                    ; (table - root) - low
    shl eax, 16
    mov edx, [rsp + BLD_TBITS]
    add edx, [rsp + BLD_RBITS]
    or eax, edx
    mov [rdi + rbp*4], eax
.fill2:
    cmp qword [rsp + BLD_ROOT], 0
    je .advance2
    dec dword [rbx + LC_COUNT + r14*4]
    mov eax, [rsp + BLD_SYM]
    inc dword [rsp + BLD_SYM]
    movzx edx, word [rbx + LC_SORTED + rax*2]
    shl edx, 16
    mov eax, r14d
    sub eax, [rsp + BLD_RBITS]
    or edx, eax
    mov eax, [rsp + BLD_KEY]
    mov ecx, [rsp + BLD_RBITS]
    shr eax, cl
    mov rdi, [rsp + BLD_TABLE]
    lea rdi, [rdi + rax*4]
    mov ecx, [rsp + BLD_TSIZE]
.rep2:
    sub ecx, r15d
    mov [rdi + rcx*4], edx
    jnz .rep2
    jmp .key2
.advance2:
    dec dword [rbx + LC_COUNT + r14*4]
.key2:
    mov edi, [rsp + BLD_KEY]
    mov esi, r14d
    call vp8l_next_key
    mov [rsp + BLD_KEY], eax
    jmp .second_sym
.second_next:
    inc r14d
    add r15d, r15d
    jmp .second_len
.check:
    mov eax, [rbx + LC_OFFSET + MAX_CODE_LEN*4]
    lea eax, [eax*2 - 1]
    cmp eax, [rsp + BLD_NODES]
    jne .fail
.done:
    mov eax, [rsp + BLD_TOTAL]
.ret:
    add rsp, BLD_FRAME
    pop r15
    pop r14
    pop rbp
    ret
.fail:
    xor eax, eax
    jmp .ret

; vp8l_next_key(edi=key, esi=len) -> eax: the bit-reversed increment of the
; len-bit reversed code.  Clobbers rax, rcx, rdx.
vp8l_next_key:
    lea ecx, [esi - 1]
    mov edx, 1
    shl edx, cl                     ; step
.scan:
    test edi, edx
    jz .found
    shr edx, 1
    jmp .scan
.found:
    mov eax, edi
    test edx, edx
    jz .ret
    lea ecx, [edx - 1]
    and eax, ecx
    add eax, edx
.ret:
    ret

; vp8l_popcount(r11=x) -> r11 = number of set bits (SWAR; SSE2 baseline
; has no POPCNT).  Clobbers rsi, rdi.
vp8l_popcount:
    mov rsi, r11
    shr rsi, 1
    mov rdi, 0x5555555555555555
    and rsi, rdi
    sub r11, rsi
    mov rdi, 0x3333333333333333
    mov rsi, r11
    and r11, rdi
    shr rsi, 2
    and rsi, rdi
    add r11, rsi
    mov rsi, r11
    shr rsi, 4
    add r11, rsi
    mov rdi, 0x0f0f0f0f0f0f0f0f
    and r11, rdi
    mov rdi, 0x0101010101010101
    imul r11, rdi
    shr r11, 56
    ret

; ---------------------------------------------------------------------------
; vp8l_decode_data(rdi=data, esi=width, edx=height) -> eax status
; Entropy-decodes width x height pixels with the current groups, entropy
; image and colour cache.
DD_WIDTH        = 0
DD_HEIGHT       = 4
DD_TOTAL        = 8
DD_COL          = 16
DD_ROW          = 20
DD_LIMIT        = 24             ; 280 + cache size
DD_GREEN        = 32
DD_RED          = 36
DD_BLUE         = 40
DD_LEN          = 44
DD_FRAME        = 56

vp8l_decode_data:
    push rbp
    push r14
    push r15
    sub rsp, DD_FRAME
    mov r14, rdi
    mov [rsp + DD_WIDTH], esi
    mov [rsp + DD_HEIGHT], edx
    mov eax, esi
    imul rax, rdx
    mov [rsp + DD_TOTAL], rax
    xor eax, eax
    mov [rsp + DD_COL], eax
    mov [rsp + DD_ROW], eax
    mov ecx, [rbx + LC_CACHE_BITS]
    mov edx, NUM_LITERALS + NUM_LENGTH_CODES
    test ecx, ecx
    jz .limit
    mov r8d, 1
    shl r8d, cl
    add edx, r8d
.limit:
    mov [rsp + DD_LIMIT], edx
    xor r15d, r15d                  ; pixel index
    call .group_at
.pixel:
    cmp r15, [rsp + DD_TOTAL]
    jae .done
    mov ecx, [rbx + LC_HBITS]
    test ecx, ecx
    jz .no_meta
    mov eax, 1
    shl eax, cl
    dec eax
    test eax, [rsp + DD_COL]
    jnz .no_meta
    call .group_at
.no_meta:
    call vp8l_fill
    mov rsi, [rbp + G_GREEN]
    call vp8l_symbol
    cmp eax, NUM_LITERALS
    jae .not_literal
    mov [rsp + DD_GREEN], eax
    mov rsi, [rbp + G_RED]
    call vp8l_symbol
    mov [rsp + DD_RED], eax
    call vp8l_fill
    mov rsi, [rbp + G_BLUE]
    call vp8l_symbol
    mov [rsp + DD_BLUE], eax
    mov rsi, [rbp + G_ALPHA]
    call vp8l_symbol
    test r13d, r13d
    js .truncated
    shl eax, 24
    mov ecx, [rsp + DD_RED]
    shl ecx, 16
    or eax, ecx
    mov ecx, [rsp + DD_GREEN]
    shl ecx, 8
    or eax, ecx
    or eax, [rsp + DD_BLUE]
.store_one:
    mov [r14 + r15*4], eax
    call .cache_insert
    inc r15
    mov eax, [rsp + DD_COL]
    inc eax
    cmp eax, [rsp + DD_WIDTH]
    jb .col_ok
    xor eax, eax
    inc dword [rsp + DD_ROW]
.col_ok:
    mov [rsp + DD_COL], eax
    jmp .pixel
.not_literal:
    cmp eax, NUM_LITERALS + NUM_LENGTH_CODES
    jae .cache_code
    sub eax, NUM_LITERALS
    call .copy_value
    mov [rsp + DD_LEN], eax
    call vp8l_fill
    mov rsi, [rbp + G_DIST]
    call vp8l_symbol
    call .copy_value
    ; plane code -> linear distance
    cmp eax, 120
    jbe .plane
    sub eax, 120
    jmp .dist
.plane:
    lea rcx, [code_to_plane]
    movzx eax, byte [rcx + rax - 1]
    mov ecx, eax
    shr ecx, 4                      ; dy
    and eax, 15
    mov edx, 8
    sub edx, eax                    ; dx
    imul ecx, [rsp + DD_WIDTH]
    add ecx, edx
    mov eax, 1
    cmp ecx, 1
    cmovge eax, ecx
.dist:
    test r13d, r13d
    js .truncated
    mov ecx, [rsp + DD_LEN]
    cmp r15, rax
    jb .bitstream
    mov rdx, [rsp + DD_TOTAL]
    sub rdx, r15
    cmp rdx, rcx
    jb .bitstream
    mov rdx, r15
    sub rdx, rax                    ; source index
.copy:
    mov eax, [r14 + rdx*4]
    mov [r14 + r15*4], eax
    push rcx
    push rdx
    call .cache_insert
    pop rdx
    pop rcx
    inc rdx
    inc r15
    dec ecx
    jnz .copy
    mov eax, [rsp + DD_COL]
    add eax, [rsp + DD_LEN]
    mov ecx, [rsp + DD_WIDTH]
.wrap:
    cmp eax, ecx
    jb .wrapped
    sub eax, ecx
    inc dword [rsp + DD_ROW]
    jmp .wrap
.wrapped:
    mov [rsp + DD_COL], eax
    cmp r15, [rsp + DD_TOTAL]
    jae .done
    call .group_at
    jmp .pixel
.cache_code:
    cmp eax, [rsp + DD_LIMIT]
    jae .bitstream
    test r13d, r13d
    js .truncated
    sub eax, NUM_LITERALS + NUM_LENGTH_CODES
    mov rcx, [rbx + LC_CACHE]
    mov eax, [rcx + rax*4]
    jmp .store_one
.done:
    test r13d, r13d
    js .truncated
    xor eax, eax
.ret:
    add rsp, DD_FRAME
    pop r15
    pop r14
    pop rbp
    ret
.bitstream:
    mov eax, WEBP_E_BITSTREAM
    jmp .ret
.truncated:
    mov eax, WEBP_E_TRUNCATED
    jmp .ret

; Local helpers, called from the vp8l_decode_data frame (8 bytes deeper).
; .group_at: rbp = group of (DD_COL, DD_ROW).  Clobbers rax, rcx, rdx.
.group_at:
    mov rbp, [rbx + LC_GROUPS]
    mov ecx, [rbx + LC_HBITS]
    test ecx, ecx
    jz .group_ret
    mov eax, [rsp + 8 + DD_ROW]
    shr eax, cl
    imul eax, [rbx + LC_HXSIZE]
    mov edx, [rsp + 8 + DD_COL]
    shr edx, cl
    add eax, edx
    mov rdx, [rbx + LC_HIMAGE]
    mov eax, [rdx + rax*4]
    imul eax, G_SIZE
    add rbp, rax
.group_ret:
    ret

; .cache_insert: eax = pixel.  Clobbers rcx, rdx.
.cache_insert:
    mov rdx, [rbx + LC_CACHE]
    test rdx, rdx
    jz .ci_ret
    push rax
    imul eax, eax, 0x1e35a7bd
    mov ecx, 32
    sub ecx, [rbx + LC_CACHE_BITS]
    shr eax, cl
    mov ecx, eax
    pop rax
    mov [rdx + rcx*4], eax
.ci_ret:
    ret

; .copy_value: eax = length/distance prefix symbol -> eax value (reads the
; extra bits).  Clobbers rax, rcx, rdx, rsi.
.copy_value:
    cmp eax, 4
    jae .extra
    inc eax
    ret
.extra:
    mov ecx, eax
    sub ecx, 2
    shr ecx, 1                      ; extra bits
    and eax, 1
    add eax, 2
    shl eax, cl                     ; offset
    push rax
    mov esi, ecx
    call vp8l_read
    pop rcx
    add eax, ecx
    inc eax
    ret

; ---------------------------------------------------------------------------
; vp8l_inverse_transforms: undo the transforms on LC_MAIN, last read first.
vp8l_inverse_transforms:
    push rbp
    push r14
    push r15
    mov r15d, [rbx + LC_NTRANS]
.next:
    test r15d, r15d
    jz .done
    dec r15d
    mov eax, r15d
    shl eax, 5
    lea rbp, [rbx + LC_TRANS + rax]
    mov eax, [rbp + LT_TYPE]
    test eax, eax
    jz .predictor
    cmp eax, 1
    je .cross
    cmp eax, 2
    je .green
    call vp8l_inv_palette
    jmp .next
.predictor:
    call vp8l_inv_predictor
    jmp .next
.cross:
    call vp8l_inv_cross_colour
    jmp .next
.green:
    call vp8l_inv_subtract_green
    jmp .next
.done:
    pop r15
    pop r14
    pop rbp
    ret

; Transform helpers: rbp = transform record, LC_MAIN = pixels (in place).

; Subtract green: red += green, blue += green (mod 256).  SSE2, 4 pixels.
vp8l_inv_subtract_green:
    mov rdi, [rbx + LC_MAIN]
    mov eax, [rbp + LT_XSIZE]
    mov ecx, [rbp + LT_YSIZE]
    imul rcx, rax
    movdqa xmm7, [mask_green]
.vec:
    cmp rcx, 4
    jb .tail
    movdqu xmm0, [rdi]
    movdqa xmm1, xmm0
    pand xmm1, xmm7
    movdqa xmm2, xmm1
    psrld xmm1, 8
    pslld xmm2, 8
    por xmm1, xmm2
    paddb xmm0, xmm1
    movdqu [rdi], xmm0
    add rdi, 16
    sub rcx, 4
    jmp .vec
.tail:
    test rcx, rcx
    jz .ret
    mov eax, [rdi]
    mov edx, eax
    shr edx, 8
    and edx, 0xff
    mov esi, edx
    shl esi, 16
    or edx, esi
    mov esi, eax
    and esi, 0x00ff00ff
    add esi, edx
    and esi, 0x00ff00ff
    and eax, 0xff00ff00
    or eax, esi
    mov [rdi], eax
    add rdi, 4
    dec rcx
    jmp .tail
.ret:
    ret

; Cross-colour: per tile multipliers g2r (byte 0), g2b (byte 1), r2b (byte 2)
;   red  += (int8 g2r * int8 green) >> 5
;   blue += (int8 g2b * int8 green) >> 5 + (int8 r2b * int8 new red) >> 5
vp8l_inv_cross_colour:
    push r14
    push r15
    push rbp
    mov rdi, [rbx + LC_MAIN]
    mov r8d, [rbp + LT_XSIZE]
    mov r9d, [rbp + LT_YSIZE]
    mov ecx, [rbp + LT_BITS]
    mov r10d, 1
    shl r10d, cl
    lea r11d, [r10d - 1]
    add r11d, r8d
    shr r11d, cl                    ; tiles per row
    mov rsi, [rbp + LT_DATA]
    xor r14d, r14d                  ; y
.row:
    cmp r14d, r9d
    jae .done
    mov eax, r14d
    mov ecx, [rbp + LT_BITS]
    shr eax, cl
    imul eax, r11d
    lea r15, [rsi + rax*4]          ; tile codes of this row
    xor edx, edx                    ; x
.pix:
    cmp edx, r8d
    jae .row_done
    mov eax, edx
    mov ecx, [rbp + LT_BITS]
    shr eax, cl
    mov ecx, [r15 + rax*4]          ; colour code
    push rdx
    mov eax, [rdi]
    movsx edx, ah                   ; int8 green
    push rbp
    movsx ebp, cl                   ; g2r
    imul ebp, edx
    sar ebp, 5
    mov r10d, eax
    shr r10d, 16
    add r10d, ebp                   ; new red (low 8 bits)
    movsx ebp, ch                   ; g2b
    imul ebp, edx
    sar ebp, 5
    movzx edx, al
    add edx, ebp
    shr ecx, 16
    movsx ecx, cl                   ; r2b
    movsx ebp, r10b
    imul ecx, ebp
    sar ecx, 5
    add edx, ecx                    ; new blue
    pop rbp
    and eax, 0xff00ff00
    movzx r10d, r10b
    shl r10d, 16
    or eax, r10d
    movzx edx, dl
    or eax, edx
    mov [rdi], eax
    pop rdx
    add rdi, 4
    inc edx
    jmp .pix
.row_done:
    inc r14d
    jmp .row
.done:
    pop rbp
    pop r15
    pop r14
    ret

; Colour indexing: expand indices (1, 2, 4 or 8 bits, packed in the green
; byte) through the expanded palette.  Packed rows are first moved to the
; buffer's tail so the forward expansion never overwrites unread input.
vp8l_inv_palette:
    push r14
    push r15
    push rbp
    mov rdi, [rbx + LC_MAIN]
    mov r8d, [rbp + LT_XSIZE]
    mov r9d, [rbp + LT_YSIZE]
    mov r10, [rbp + LT_DATA]
    mov ecx, [rbp + LT_BITS]
    mov eax, r8d
    imul rax, r9
    test ecx, ecx
    jz .wide
    ; packed width and move to the tail (copy backwards: dst > src)
    mov edx, 1
    shl edx, cl
    dec edx
    add edx, r8d
    shr edx, cl                     ; packed width
    imul rdx, r9                    ; packed pixels
    lea rsi, [rdi + rdx*4 - 4]
    lea r11, [rdi + rax*4 - 4]
    mov rcx, rdx
.move:
    mov eax, [rsi]
    mov [r11], eax
    sub rsi, 4
    sub r11, 4
    dec rcx
    jnz .move
    add r11, 4                      ; packed input start
    mov rsi, r11
    mov ecx, [rbp + LT_BITS]
    mov r14d, 8
    shr r14d, cl                    ; bits per index
    mov r15d, 1
    shl r15d, cl
    dec r15d                        ; count mask
    mov ecx, r14d
    mov r11d, 1
    shl r11d, cl
    dec r11d                        ; index mask
    xor ebp, ebp                    ; row
.prow:
    cmp ebp, r9d
    jae .done
    xor edx, edx                    ; x
.ppix:
    cmp edx, r8d
    jae .prow_next
    test edx, r15d
    jnz .unpacked
    mov eax, [rsi]
    add rsi, 4
    shr eax, 8
    and eax, 0xff                   ; packed indices
.unpacked:
    mov ecx, eax
    and ecx, r11d
    mov ecx, [r10 + rcx*4]
    mov [rdi], ecx
    add rdi, 4
    mov ecx, r14d
    shr eax, cl
    inc edx
    jmp .ppix
.prow_next:
    inc ebp
    jmp .prow
.wide:
    mov rcx, rax
.wpix:
    test rcx, rcx
    jz .done
    movzx eax, byte [rdi + 1]
    mov eax, [r10 + rax*4]
    mov [rdi], eax
    add rdi, 4
    dec rcx
    jmp .wpix
.done:
    pop rbp
    pop r15
    pop r14
    ret

; Predictor transform (RFC 9649 section 4.1).  Row 0: pixel 0 adds black
; (0xff000000), the rest add their left neighbour; column 0 adds the top
; neighbour; others add the predictor of their tile's mode:
;  0 black  1 L  2 T  3 TR  4 TL  5 avg(avg(L,TR),T)  6 avg(L,TL)
;  7 avg(L,T)  8 avg(TL,T)  9 avg(T,TR)  10 avg(avg(L,TL),avg(T,TR))
;  11 select(T,L,TL)  12 clamp(L+T-TL)  13 clamp(a+(a-TL)/2), a=avg(L,T)
;  14, 15 black.  avg is the per-byte floor average; arithmetic per channel.
vp8l_inv_predictor:
    push r14
    push r15
    push rbp
    mov rdi, [rbx + LC_MAIN]
    mov r8d, [rbp + LT_XSIZE]       ; width
    mov r9d, [rbp + LT_YSIZE]
    mov rsi, [rbp + LT_DATA]
    mov ecx, [rbp + LT_BITS]
    mov r10d, 1
    shl r10d, cl                    ; tile width
    lea r11d, [r10d - 1]
    add r11d, r8d
    shr r11d, cl                    ; tiles per row
    pxor xmm7, xmm7
    ; row 0
    mov eax, [rdi]
    add eax, 0xff000000             ; alpha + 0xff, other channels + 0
    mov [rdi], eax
    mov ecx, 1
.row0:
    cmp ecx, r8d
    jae .rows
    mov eax, [rdi + rcx*4 - 4]
    mov edx, [rdi + rcx*4]
    call .add_pixels
    mov [rdi + rcx*4], eax
    inc ecx
    jmp .row0
.rows:
    mov r14d, 1                     ; y
.row:
    cmp r14d, r9d
    jae .done
    mov eax, r8d
    imul eax, r14d
    lea r15, [rdi + rax*4]          ; current row
    ; column 0: top
    mov rdx, r15
    sub rdx, r8
    sub rdx, r8
    sub rdx, r8
    sub rdx, r8                     ; previous row
    mov eax, [rdx]
    mov edx, [r15]
    call .add_pixels
    mov [r15], eax
    mov eax, r14d
    mov ecx, [rbp + LT_BITS]
    shr eax, cl
    imul eax, r11d
    lea rax, [rsi + rax*4]
    push rax                        ; tile modes of this row
    mov ecx, 1                      ; x
.tile:
    cmp ecx, r8d
    jae .row_done
    mov rax, [rsp]
    push rcx
    mov edx, ecx
    mov ecx, [rbp + LT_BITS]
    shr edx, cl
    pop rcx
    mov eax, [rax + rdx*4]
    shr eax, 8
    and eax, 15                     ; mode
    lea edx, [r10d - 1]
    not edx
    and edx, ecx
    add edx, r10d                   ; tile end
    cmp edx, r8d
    cmova edx, r8d
    push rdx
    call .run
    pop rcx                         ; x = tile end
    jmp .tile
.row_done:
    pop rax
    inc r14d
    jmp .row
.done:
    pop rbp
    pop r15
    pop r14
    ret

; .run: eax = mode, ecx = x, edx = x end, r15 = row, r8 = width.
; Clobbers rax, rcx, rdx, r11 (restored), xmm0-xmm6.
.run:
    push r11
    push rsi
    lea r11, [r15 + rcx*4]          ; out
    sub edx, ecx                    ; count
    mov esi, edx
    mov rcx, r8
    shl rcx, 2                      ; row bytes
    lea rdx, [.jt]
    movsxd rax, dword [rdx + rax*4]
    add rax, rdx
    jmp rax
.jt:
    dd .m0 - .jt, .m1 - .jt, .m2 - .jt, .m3 - .jt, .m4 - .jt, .m5 - .jt
    dd .m6 - .jt, .m7 - .jt, .m8 - .jt, .m9 - .jt, .m10 - .jt, .m11 - .jt
    dd .m12 - .jt, .m13 - .jt, .m0 - .jt, .m0 - .jt

; Each mode loop: r11 = out pixel, rcx = row bytes, esi = count.
; eax = prediction, then add the residual in [r11].
macro PRED_LOOP name, body {
name:
    body
    mov edx, [r11]
    call .add_pixels
    mov [r11], eax
    add r11, 4
    dec esi
    jnz name
    jmp .run_done
}
PRED_LOOP .m0, <mov eax, 0xff000000>
PRED_LOOP .m1, <mov eax, [r11 - 4]>
.m2:
    mov rax, r11
    sub rax, rcx
    mov eax, [rax]
    mov edx, [r11]
    call .add_pixels
    mov [r11], eax
    add r11, 4
    dec esi
    jnz .m2
    jmp .run_done
.m3:
    mov rax, r11
    sub rax, rcx
    mov eax, [rax + 4]
    mov edx, [r11]
    call .add_pixels
    mov [r11], eax
    add r11, 4
    dec esi
    jnz .m3
    jmp .run_done
.m4:
    mov rax, r11
    sub rax, rcx
    mov eax, [rax - 4]
    mov edx, [r11]
    call .add_pixels
    mov [r11], eax
    add r11, 4
    dec esi
    jnz .m4
    jmp .run_done
.m5:                                ; avg(avg(L, TR), T)
    mov rdx, r11
    sub rdx, rcx
    mov eax, [r11 - 4]
    mov edx, [rdx + 4]
    call .avg2
    mov rdx, r11
    sub rdx, rcx
    mov edx, [rdx]
    call .avg2
    jmp .m_add5
.m_add5:
    mov edx, [r11]
    call .add_pixels
    mov [r11], eax
    add r11, 4
    dec esi
    jnz .m5
    jmp .run_done
.m6:                                ; avg(L, TL)
    mov rdx, r11
    sub rdx, rcx
    mov eax, [r11 - 4]
    mov edx, [rdx - 4]
    call .avg2
    mov edx, [r11]
    call .add_pixels
    mov [r11], eax
    add r11, 4
    dec esi
    jnz .m6
    jmp .run_done
.m7:                                ; avg(L, T)
    mov rdx, r11
    sub rdx, rcx
    mov eax, [r11 - 4]
    mov edx, [rdx]
    call .avg2
    mov edx, [r11]
    call .add_pixels
    mov [r11], eax
    add r11, 4
    dec esi
    jnz .m7
    jmp .run_done
.m8:                                ; avg(TL, T)
    mov rdx, r11
    sub rdx, rcx
    mov eax, [rdx - 4]
    mov edx, [rdx]
    call .avg2
    mov edx, [r11]
    call .add_pixels
    mov [r11], eax
    add r11, 4
    dec esi
    jnz .m8
    jmp .run_done
.m9:                                ; avg(T, TR)
    mov rdx, r11
    sub rdx, rcx
    mov eax, [rdx]
    mov edx, [rdx + 4]
    call .avg2
    mov edx, [r11]
    call .add_pixels
    mov [r11], eax
    add r11, 4
    dec esi
    jnz .m9
    jmp .run_done
.m10:                               ; avg(avg(L, TL), avg(T, TR))
    mov rdx, r11
    sub rdx, rcx
    mov eax, [rdx]
    mov edx, [rdx + 4]
    call .avg2
    push rax
    mov rdx, r11
    sub rdx, rcx
    mov eax, [r11 - 4]
    mov edx, [rdx - 4]
    call .avg2
    pop rdx
    call .avg2
    mov edx, [r11]
    call .add_pixels
    mov [r11], eax
    add r11, 4
    dec esi
    jnz .m10
    jmp .run_done
.m11:                               ; select(T, L, TL)
    mov rdx, r11
    sub rdx, rcx
    movd xmm0, [rdx]                ; T
    movd xmm1, [r11 - 4]            ; L
    movd xmm2, [rdx - 4]            ; TL
    movdqa xmm3, xmm1
    psadbw xmm3, xmm2               ; sum |L - TL|
    movdqa xmm4, xmm0
    psadbw xmm4, xmm2               ; sum |T - TL|
    movd eax, xmm3
    movd edx, xmm4
    cmp eax, edx
    movd eax, xmm0
    jle .m11_add
    movd eax, xmm1
.m11_add:
    mov edx, [r11]
    call .add_pixels
    mov [r11], eax
    add r11, 4
    dec esi
    jnz .m11
    jmp .run_done
.m12:                               ; clamp(L + T - TL) per channel
    mov rdx, r11
    sub rdx, rcx
    movd xmm0, [r11 - 4]
    movd xmm1, [rdx]
    movd xmm2, [rdx - 4]
    punpcklbw xmm0, xmm7
    punpcklbw xmm1, xmm7
    punpcklbw xmm2, xmm7
    paddw xmm0, xmm1
    psubw xmm0, xmm2
    packuswb xmm0, xmm0
    movd eax, xmm0
    mov edx, [r11]
    call .add_pixels
    mov [r11], eax
    add r11, 4
    dec esi
    jnz .m12
    jmp .run_done
.m13:                               ; a = avg(L, T); clamp(a + (a - TL) / 2)
    mov rdx, r11
    sub rdx, rcx
    mov eax, [r11 - 4]
    mov edx, [rdx]
    call .avg2
    movd xmm0, eax
    mov rdx, r11
    sub rdx, rcx
    movd xmm2, [rdx - 4]
    punpcklbw xmm0, xmm7
    punpcklbw xmm2, xmm7
    movdqa xmm1, xmm0
    psubw xmm1, xmm2                ; a - TL
    movdqa xmm3, xmm1
    psrlw xmm3, 15                  ; 1 for negative: truncate toward zero
    paddw xmm1, xmm3
    psraw xmm1, 1
    paddw xmm0, xmm1
    packuswb xmm0, xmm0
    movd eax, xmm0
    mov edx, [r11]
    call .add_pixels
    mov [r11], eax
    add r11, 4
    dec esi
    jnz .m13
.run_done:
    pop rsi
    pop r11
    ret

; .add_pixels: eax = prediction, edx = residual -> eax per-byte sum.
.add_pixels:
    movd xmm5, eax
    movd xmm6, edx
    paddb xmm5, xmm6
    movd eax, xmm5
    ret

; .avg2: eax, edx -> eax per-byte floor average.  Clobbers edx.
.avg2:
    push rdx
    xor edx, eax
    and edx, 0xfefefefe
    shr edx, 1
    and eax, [rsp]
    add eax, edx
    pop rdx
    ret
