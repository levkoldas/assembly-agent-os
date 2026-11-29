; font.asm - first-party OpenType face reader, outline producer and flattener.
;
; Formats (OpenType 1.9.1, https://learn.microsoft.com/typography/opentype/spec/):
;   * sfnt 0x00010000/'true' with glyf/loca ('glyf', 'loca' chapters) and
;     'OTTO' with CFF (Adobe TN #5176 "The Compact Font Format Specification",
;     TN #5177 "The Type 2 Charstring Format") or CFF2 ('CFF2' chapter).
;   * cmap: best Unicode subtable in HarfBuzz's priority order -- (3,10),
;     (0,6), (0,4) format 12, else (3,1), (0,3) format 4 ('cmap' chapter).
;     Format 12 lookup is a binary search over sequential groups, format 4 a
;     binary search over segment end codes: O(log n) per code point.
;   * Variations: fvar axes, user->normalized coordinates (clamped linear map
;     around the default) followed by avar segment maps ('fvar', 'avar'),
;     F2.14 results rounded half up like HarfBuzz's _hb_roundf
;     (floor(x + 1/2)); ItemVariationStore evaluation with
;     VariationRegionList scalars and word/long delta sets
;     ('otvarcommonformats') in single precision, HarfBuzz's evaluation
;     order; HVAR advance deltas ('HVAR', advance + floor(delta + 1/2)) and
;     CFF2 blend / vsindex.  gvar is not implemented: a glyf face carrying
;     gvar is rejected for every non-default instance by font_set_variation.
;   * glyf top-level glyphs move by -(left phantom x) = lsb - xMin (OpenType
;     phantom points; HarfBuzz/FreeType), USE_MY_METRICS adopting the
;     component's untransformed phantom.
;
; Outline stage (font_outline_work): unflattened move/line/quad/cubic/close
; segments in signed 16.16 font units, y up, emitted through a draw session
; that has HarfBuzz hb_draw_session_t semantics (a move is deferred until the
; first drawing segment; close emits a line back to the start when the pen is
; elsewhere), so the result is comparable segment-for-segment with
; hb_font_draw_glyph at scale = upem.
;   * glyf: simple glyphs decode flags (with repeat) and delta coordinates
;     with every byte bounds-checked; implied on-curve midpoints are produced
;     exactly as HarfBuzz's glyf path builder does.  Composites apply
;     WE_HAVE_A_SCALE / X_AND_Y_SCALE / TWO_BY_TWO F2.14 matrices to the
;     component's fully loaded (already transformed) point set, so matrices
;     compose down the component tree; ARGS_ARE_XY_VALUES offsets are applied
;     after the matrix unless SCALED_COMPONENT_OFFSET is set without
;     UNSCALED_COMPONENT_OFFSET (HarfBuzz CompositeGlyphRecord::scaled_offsets
;     and FreeType's default, which both treat "neither flag" as unscaled);
;     point matching (ARGS_ARE_XY_VALUES = 0) translates the component so its
;     point arg2 lands on the parent's point arg1, counting raw TrueType
;     points of the parent gathered so far; indices out of range leave the
;     component untranslated (HarfBuzz behaviour).  USE_MY_METRICS is
;     informative only: advances always come from hmtx/HVAR.  The component
;     graph is validated: a bitset marks the glyphs on the active path, so a
;     reference to an ancestor is a cycle (FONT_ERR_CYCLE) even below the
;     depth limit; depth <= FT_DEPTH, components <= FT_MAX_COMPONENTS,
;     points <= FT_MAX_RAW and contours <= FT_MAX_RAW_ENDS bound DAG blow-up.
;   * CFF/CFF2: lib/graphics/font_cff.inc (Type 2 interpreter).
; Cost: O(points + components) for glyf; O(charstring operations) <=
; FT_CFF_MAX_OPS for CFF.  Peak memory is the caller's FONT_WORK record.
;
; Flattening (font_flatten_work): segments are scaled to signed 24.8 pixels
; and curves flattened by path_quadratic / path_cubic with Wang's bound at an
; error of 1/8 pixel (32 units of 24.8).  O(segments + output points).

format ELF64
use64
include 'defs.inc'
include 'graphics.inc'
include 'font.inc'

extrn path_quadratic
extrn path_cubic

public font_work_init
public font_init
public font_table
public font_glyph_index
public font_advance
public font_set_variation
public font_ivs_delta
public font_outline_work
public font_flatten_work
public font_glyph_extents
if defined BOOT_DIAGNOSTICS
public font_self_test_work
public font_self_test
public font_test_data
public font_test_size
end if

; Big-endian loads into a 32-bit register.
macro ldu16 d, s {
    movzx d, word s
    bswap d
    shr d, 16
}
macro lds16 d, s {
    movzx d, word s
    bswap d
    sar d, 16
}
macro ldu32 d, s {
    mov d, dword s
    bswap d
}

; Overflow-free midpoint of two i32 values: d = (a + b) >> 1.  Clobbers rax, r11.
macro mid32 d, a, b {
    movsxd rax, a
    movsxd r11, b
    add rax, r11
    sar rax, 1
    mov d, eax
}
FLATTEN_EPS = 32                    ; 1/8 pixel in 24.8

section '.text' executable

; rdi=work, rsi=bytes -> eax 0 ok, FONT_ERR_ARG when the record is too small.
; Zeroes the record once; the composite path bitset is kept clear by every
; outline call, so no per-call clearing is needed.
font_work_init:
    test rdi, rdi
    jz .bad
    cmp rsi, FONT_WORK_SIZE
    jb .bad
    xor eax, eax
    mov ecx, FONT_WORK_SIZE / 8
    rep stosq
    ret
.bad:
    mov eax, FONT_ERR_ARG
    ret

; ------------------------------------------------------------------ face --
; rdi=data, rsi=size, rdx=face -> eax 0 ok, FONT_ERR_MALFORMED or
; FONT_ERR_UNSUPPORTED.  O(tables + cmap records + CFF header INDEXes).
font_init:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov rdi, r14
    xor eax, eax
    mov ecx, FONT_RECSIZE / 8
    rep stosq
    cmp r13, 12
    jb .malformed
    ldu32 eax, [r12]
    xor ebp, ebp                     ; 0 glyf, 1 OTTO
    cmp eax, 0x00010000
    je .sfnt
    cmp eax, 0x74727565              ; 'true'
    je .sfnt
    inc ebp
    cmp eax, 0x4F54544F              ; 'OTTO'
    jne .unsupported
.sfnt:
    mov [r14 + FONT_DATA], r12
    mov [r14 + FONT_SIZE], r13
    ldu16 r15d, [r12 + 4]
    test r15d, r15d
    jz .malformed
    mov [r14 + FONT_NTABLES], r15w
    mov eax, r15d
    shl eax, 4
    add eax, 12
    cmp rax, r13
    ja .malformed
    xor ebx, ebx
.table:
    cmp ebx, r15d
    jae .tables_done
    mov eax, ebx
    shl eax, 4
    lea r8, [r12 + 12 + rax]
    ldu32 eax, [r8 + 8]
    ldu32 edx, [r8 + 12]
    lea rcx, [rax + rdx]
    cmp rcx, r13
    ja .malformed
    lea rcx, [r12 + rax]             ; table start
    lea r9, [rcx + rdx]              ; table end
    mov eax, [r8]
    cmp eax, 'cmap'
    jne .t_head
    mov [r14 + FONT_CMAP], rcx
    mov [r14 + FONT_CMAP_END], r9
    jmp .next
.t_head:
    cmp eax, 'head'
    jne .t_maxp
    cmp edx, 54
    jb .malformed
    mov [r14 + FONT_HEAD], rcx
    jmp .next
.t_maxp:
    cmp eax, 'maxp'
    jne .t_hhea
    cmp edx, 6
    jb .malformed
    mov [r14 + FONT_MAXP], rcx
    jmp .next
.t_hhea:
    cmp eax, 'hhea'
    jne .t_hmtx
    cmp edx, 36
    jb .malformed
    mov [r14 + FONT_HHEA], rcx
    jmp .next
.t_hmtx:
    cmp eax, 'hmtx'
    jne .t_loca
    mov [r14 + FONT_HMTX], rcx
    mov [r14 + FONT_HMTX_END], r9
    jmp .next
.t_loca:
    cmp eax, 'loca'
    jne .t_glyf
    mov [r14 + FONT_LOCA], rcx
    mov [r14 + FONT_LOCA_END], r9
    jmp .next
.t_glyf:
    cmp eax, 'glyf'
    jne .t_gvar
    mov [r14 + FONT_GLYF], rcx
    mov [r14 + FONT_GLYF_END], r9
    jmp .next
.t_gvar:
    cmp eax, 'gvar'
    jne .t_fvar
    mov byte [r14 + FONT_HAS_GVAR], 1
    jmp .next
.t_fvar:
    cmp eax, 'fvar'
    jne .t_avar
    mov [r14 + FONT_FVAR], rcx
    mov [r14 + FONT_FVAR_END], r9
    jmp .next
.t_avar:
    cmp eax, 'avar'
    jne .t_hvar
    mov [r14 + FONT_AVAR], rcx
    mov [r14 + FONT_AVAR_END], r9
    jmp .next
.t_hvar:
    cmp eax, 'HVAR'
    jne .t_cff
    mov [r14 + FONT_HVAR], rcx
    mov [r14 + FONT_HVAR_END], r9
    jmp .next
.t_cff:
    cmp eax, 'CFF '
    jne .t_cff2
    test ebp, ebp
    jz .next
    cmp byte [r14 + FONT_OUTLINE], FONT_OUTLINE_CFF2
    je .next                         ; CFF2 takes precedence
    mov byte [r14 + FONT_OUTLINE], FONT_OUTLINE_CFF
    mov [r14 + FONT_CFF], rcx
    mov [r14 + FONT_CFF_END], r9
    jmp .next
.t_cff2:
    cmp eax, 'CFF2'
    jne .next
    test ebp, ebp
    jz .next
    mov byte [r14 + FONT_OUTLINE], FONT_OUTLINE_CFF2
    mov [r14 + FONT_CFF], rcx
    mov [r14 + FONT_CFF_END], r9
.next:
    inc ebx
    jmp .table
.tables_done:
    cmp qword [r14 + FONT_CMAP], 0
    je .malformed
    cmp qword [r14 + FONT_HEAD], 0
    je .malformed
    cmp qword [r14 + FONT_MAXP], 0
    je .malformed
    cmp qword [r14 + FONT_HHEA], 0
    je .malformed
    cmp qword [r14 + FONT_HMTX], 0
    je .malformed
    mov rax, [r14 + FONT_HEAD]
    ldu16 ecx, [rax + 18]
    cmp ecx, 16
    jb .malformed
    cmp ecx, 16384
    ja .malformed
    mov [r14 + FONT_UPEM], cx
    mov rax, [r14 + FONT_MAXP]
    ldu16 ecx, [rax + 4]
    test ecx, ecx
    jz .malformed
    mov [r14 + FONT_NGLYPHS], cx
    mov rax, [r14 + FONT_HHEA]
    ldu16 edx, [rax + 34]
    test edx, edx
    jz .malformed
    cmp edx, ecx
    ja .malformed
    mov [r14 + FONT_NHMETR], dx
    mov rax, [r14 + FONT_HMTX_END]
    sub rax, [r14 + FONT_HMTX]
    shl edx, 2
    cmp rax, rdx
    jb .malformed
    test ebp, ebp
    jnz .otto
    ; TrueType outlines: loca must cover numGlyphs + 1 offsets
    cmp qword [r14 + FONT_LOCA], 0
    je .malformed
    cmp qword [r14 + FONT_GLYF], 0
    je .malformed
    mov byte [r14 + FONT_OUTLINE], FONT_OUTLINE_GLYF
    mov rax, [r14 + FONT_HEAD]
    lds16 eax, [rax + 50]
    test eax, eax
    jz .loca_short
    cmp eax, 1
    jne .malformed
    mov byte [r14 + FONT_LONGLOCA], 1
    movzx eax, word [r14 + FONT_NGLYPHS]
    lea eax, [rax*4 + 4]
    jmp .loca_check
.loca_short:
    movzx eax, word [r14 + FONT_NGLYPHS]
    lea eax, [rax*2 + 2]
.loca_check:
    mov rcx, [r14 + FONT_LOCA_END]
    sub rcx, [r14 + FONT_LOCA]
    cmp rcx, rax
    jb .malformed
    jmp .outline_ok
.otto:
    cmp byte [r14 + FONT_OUTLINE], FONT_OUTLINE_CFF
    je .cff1
    cmp byte [r14 + FONT_OUTLINE], FONT_OUTLINE_CFF2
    jne .malformed
    call cff2_init
    test eax, eax
    jnz .out
    jmp .outline_ok
.cff1:
    call cff1_init
    test eax, eax
    jnz .out
.outline_ok:
    call font_cmap_select
    test eax, eax
    jnz .out
    ; fvar: axes array of 20-byte records, at most FONT_MAX_AXES
    mov rax, [r14 + FONT_FVAR]
    test rax, rax
    jz .done
    mov rcx, [r14 + FONT_FVAR_END]
    sub rcx, rax
    cmp rcx, 16
    jb .malformed
    ldu16 edx, [rax]
    cmp edx, 1
    jne .unsupported
    ldu16 edx, [rax + 10]
    cmp edx, 20
    jne .malformed
    ldu16 edx, [rax + 8]
    cmp edx, FONT_MAX_AXES
    ja .unsupported
    mov [r14 + FONT_NAXES], dx
    ldu16 r8d, [rax + 4]
    imul edx, edx, 20
    add edx, r8d
    cmp rdx, rcx
    ja .malformed
.done:
    xor eax, eax
    jmp .out
.malformed:
    mov eax, FONT_ERR_MALFORMED
    jmp .out
.unsupported:
    mov eax, FONT_ERR_UNSUPPORTED
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; r14=face -> eax 0 / error.  Selects the first available subtable in
; cmap_priority order whose format matches the required one.
font_cmap_select:
    push rbx
    push rbp
    push r12
    push r13
    sub rsp, 8
    mov r12, [r14 + FONT_CMAP]
    mov r13, [r14 + FONT_CMAP_END]
    mov rax, r13
    sub rax, r12
    cmp rax, 4
    jb .malformed
    ldu16 ebx, [r12 + 2]
    lea ecx, [rbx*8 + 4]
    cmp rcx, rax
    ja .malformed
    xor ebp, ebp                     ; priority index
.prio:
    cmp ebp, CMAP_PRIORITIES
    jae .unsupported
    xor r8d, r8d                     ; record index
.rec:
    cmp r8d, ebx
    jae .prio_next
    lea r9, [r12 + 4 + r8*8]
    ldu16 eax, [r9]
    cmp ax, [cmap_priority + rbp*8]
    jne .rec_next
    ldu16 eax, [r9 + 2]
    cmp ax, [cmap_priority + rbp*8 + 2]
    jne .rec_next
    ldu32 eax, [r9 + 4]
    lea r10, [r12 + rax]             ; subtable
    lea rax, [r10 + 16]
    cmp rax, r13
    ja .rec_next
    ldu16 eax, [r10]
    cmp ax, [cmap_priority + rbp*8 + 4]
    jne .rec_next
    cmp eax, 12
    je .f12
    ; format 4: length, segCountX2, 16 + 8*segCount bytes
    ldu16 ecx, [r10 + 2]
    lea rdx, [r10 + rcx]
    cmp rdx, r13
    ja .rec_next
    ldu16 eax, [r10 + 6]
    test eax, 1
    jnz .rec_next
    lea eax, [rax*4 + 16]
    cmp eax, ecx
    ja .rec_next
    jmp .chosen
.f12:
    ldu32 ecx, [r10 + 4]
    lea rdx, [r10 + rcx]
    cmp rdx, r13
    ja .rec_next
    ldu32 eax, [r10 + 12]
    imul rax, rax, 12
    add rax, 16
    cmp rax, rcx
    ja .rec_next
    mov eax, 12
.chosen:
    mov [r14 + FONT_CMAP], r10
    mov [r14 + FONT_CMAP_END], rdx
    mov [r14 + FONT_CMAP_FORMAT], ax
    xor eax, eax
    jmp .out
.rec_next:
    inc r8d
    jmp .rec
.prio_next:
    inc ebp
    jmp .prio
.malformed:
    mov eax, FONT_ERR_MALFORMED
    jmp .out
.unsupported:
    mov eax, FONT_ERR_UNSUPPORTED
.out:
    add rsp, 8
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi=face, esi=tag as stored bytes (FASM dword 'GSUB') -> rax table address,
; rdx byte length; rax = rdx = 0 when the face has no such table.  font_init
; validated every directory entry against the font size.  O(FONT_NTABLES).
font_table:
    mov r8, [rdi + FONT_DATA]
    movzx ecx, word [rdi + FONT_NTABLES]
    lea r9, [r8 + 12]
.scan:
    test ecx, ecx
    jz .absent
    cmp [r9], esi
    je .found
    add r9, 16
    dec ecx
    jmp .scan
.found:
    ldu32 eax, [r9 + 8]
    ldu32 edx, [r9 + 12]
    add rax, r8
    ret
.absent:
    xor eax, eax
    xor edx, edx
    ret

; rdi=face, esi=codepoint -> eax gid (0 = missing).  O(log subtable entries).
font_glyph_index:
    mov r8, [rdi + FONT_CMAP]
    mov r9, [rdi + FONT_CMAP_END]
    cmp word [rdi + FONT_CMAP_FORMAT], 12
    je .f12
    cmp esi, 0xFFFF
    ja .miss
    ldu16 r10d, [r8 + 6]
    shr r10d, 1                      ; segCount
    jz .miss
    xor ecx, ecx                     ; lo
    lea edx, [r10 - 1]               ; hi
.bs4:
    cmp ecx, edx
    jg .miss
    lea eax, [rcx + rdx]
    shr eax, 1
    ldu16 r11d, [r8 + 14 + rax*2]    ; endCode[mid]
    cmp esi, r11d
    jbe .le_end
    lea ecx, [rax + 1]
    jmp .bs4
.le_end:
    lea r11, [r8 + 16 + r10*2]       ; startCode[]
    push rbx
    ldu16 ebx, [r11 + rax*2]
    cmp esi, ebx
    jae .seg
    pop rbx
    lea edx, [rax - 1]
    jmp .bs4
.seg:
    ; rax = segment, ebx = startCode
    lea rdi, [r11 + r10*2]           ; idDelta[]
    ldu16 ecx, [rdi + rax*2]         ; delta (mod 65536)
    lea rdi, [rdi + r10*2]           ; idRangeOffset[]
    ldu16 edx, [rdi + rax*2]
    test edx, edx
    jnz .range
    lea eax, [rsi + rcx]
    pop rbx
    jmp .mask
.range:
    shr edx, 1
    sub esi, ebx
    add edx, esi
    add edx, eax
    sub edx, r10d                    ; index into glyphIdArray
    pop rbx
    js .miss
    lea rdi, [rdi + r10*2]           ; glyphIdArray
    lea rax, [rdi + rdx*2 + 2]
    cmp rax, r9
    ja .miss
    ldu16 eax, [rdi + rdx*2]
    test eax, eax
    jz .miss
    add eax, ecx
.mask:
    and eax, 0xFFFF
    ret
.f12:
    ldu32 r10d, [r8 + 12]            ; numGroups
    xor ecx, ecx
    mov edx, r10d
.bs12:
    cmp ecx, edx
    jae .miss
    lea eax, [rcx + rdx]
    shr eax, 1
    imul r11, rax, 12
    lea r11, [r8 + 16 + r11]
    ldu32 edi, [r11 + 4]             ; endCharCode
    cmp esi, edi
    jbe .le12
    lea ecx, [rax + 1]
    jmp .bs12
.le12:
    ldu32 edi, [r11]                 ; startCharCode
    cmp esi, edi
    jae .hit12
    mov edx, eax
    jmp .bs12
.hit12:
    sub esi, edi
    ldu32 eax, [r11 + 8]
    add eax, esi
    ret
.miss:
    xor eax, eax
    ret

; rdi=face, esi=gid -> eax advance in font units: hmtx advance plus the HVAR
; delta of the face instance rounded half up (HarfBuzz _hb_roundf) (HarfBuzz
; hmtx get_advance_with_var_unscaled).  O(regions) with variations.
font_advance:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov ebx, esi
    movzx eax, word [r12 + FONT_NGLYPHS]
    cmp ebx, eax
    jae .zero
    movzx ecx, word [r12 + FONT_NHMETR]
    mov esi, ebx
    cmp esi, ecx
    jb .ok
    lea esi, [rcx - 1]
.ok:
    mov rax, [r12 + FONT_HMTX]
    ldu16 r13d, [rax + rsi*4]
    cmp byte [r12 + FONT_VARIED], 0
    je .plain
    mov rdi, [r12 + FONT_HVAR]
    test rdi, rdi
    jz .plain
    mov rsi, [r12 + FONT_HVAR_END]
    mov rax, rsi
    sub rax, rdi
    cmp rax, 20
    jb .plain
    ldu32 eax, [rdi + 8]             ; advanceWidthMapping
    mov ecx, 0                       ; outer
    mov r8d, ebx                     ; inner
    test eax, eax
    jz .mapped
    lea rdx, [rdi + rax]
    push rdi
    push rsi
    mov rdi, rdx
    mov edx, ebx
    call delta_set_map
    pop rsi
    pop rdi
    test eax, eax
    js .plain
    mov ecx, eax
    shr ecx, 16
    movzx r8d, ax
.mapped:
    ldu32 eax, [rdi + 4]             ; itemVariationStore
    test eax, eax
    jz .plain
    add rdi, rax
    call ivs_delta_d
    call round_half_up
    add r13d, eax
.plain:
    mov eax, r13d
    jmp .out
.zero:
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    ret

; xmm0 -> eax = floor(x + 1/2), HarfBuzz's _hb_roundf (round half up), which
; HarfBuzz uses for normalization, avar, HVAR and extents rounding.
round_half_up:
    addsd xmm0, [dbl_half]
    cvttsd2si eax, xmm0
    cvtsi2sd xmm1, eax
    comisd xmm1, xmm0
    jbe .floor
    dec eax
.floor:
    ret

; DeltaSetIndexMap lookup ('otvarcommonformats').  rdi=map, rsi=table end,
; edx=index -> eax (outer << 16) | inner, or -1 when malformed.  Indices past
; the map repeat its last entry.
delta_set_map:
    lea rax, [rdi + 4]
    cmp rax, rsi
    ja .bad
    movzx r9d, byte [rdi + 1]        ; entryFormat
    cmp byte [rdi], 0
    je .f0
    cmp byte [rdi], 1
    jne .bad
    lea rax, [rdi + 6]
    cmp rax, rsi
    ja .bad
    ldu32 ecx, [rdi + 2]
    add rdi, 6
    jmp .have
.f0:
    ldu16 ecx, [rdi + 2]
    add rdi, 4
.have:
    test ecx, ecx
    jz .bad
    cmp edx, ecx
    jb .in
    lea edx, [rcx - 1]
.in:
    mov r10d, r9d
    shr r10d, 4
    and r10d, 3
    inc r10d                         ; entry size
    mov eax, edx
    imul rax, r10
    add rdi, rax
    lea rax, [rdi + r10]
    cmp rax, rsi
    ja .bad
    xor eax, eax
.rd:
    shl eax, 8
    mov al, [rdi]
    inc rdi
    dec r10d
    jnz .rd
    mov ecx, r9d
    and ecx, 15
    inc ecx                          ; inner bit count
    mov edx, eax
    shr edx, cl
    mov r8d, 1
    shl r8d, cl
    dec r8d
    and eax, r8d
    shl edx, 16
    or eax, edx
    ret
.bad:
    mov eax, -1
    ret

; rdi=face, rsi=user coordinates (16.16 Fixed, fvar axis order), edx=count
; -> eax 0 ok / FONT_ERR_ARG (count > FONT_NAXES) / FONT_ERR_UNSUPPORTED (glyf
; face with gvar at a non-default instance; the face is left unchanged).
; Axes past count take their default.  O(axes * avar map entries).
font_set_variation:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    sub rsp, 48                      ; 16 x i16 coordinates + spill
    mov r12, rdi
    mov r13, rsi
    mov r14d, edx
    movzx eax, word [r12 + FONT_NAXES]
    cmp r14d, eax
    ja .arg
    xor ebx, ebx
.axis:
    movzx eax, word [r12 + FONT_NAXES]
    cmp ebx, eax
    jae .avar
    mov rax, [r12 + FONT_FVAR]
    ldu16 ecx, [rax + 4]
    add rax, rcx
    imul ecx, ebx, 20
    add rax, rcx                     ; axis record
    ldu32 ecx, [rax + 4]             ; min
    ldu32 edx, [rax + 8]             ; default
    ldu32 r8d, [rax + 12]            ; max
    ; HarfBuzz: min = min(default, min), max = max(default, max)
    cmp ecx, edx
    cmovg ecx, edx
    cmp r8d, edx
    cmovl r8d, edx
    mov r9d, edx                     ; value
    cmp ebx, r14d
    jae .have_v
    mov r9d, [r13 + rbx*4]
.have_v:
    cmp r9d, ecx
    cmovl r9d, ecx
    cmp r9d, r8d
    cmovg r9d, r8d
    xorpd xmm0, xmm0
    cmp r9d, edx
    je .store
    movsxd rax, r9d
    movsxd r10, edx
    sub rax, r10
    cvtsi2sd xmm0, rax               ; v - default
    cmp r9d, edx
    jl .below
    movsxd rax, r8d
    sub rax, r10
    jmp .div
.below:
    movsxd rcx, ecx
    mov rax, r10
    sub rax, rcx
.div:
    cvtsi2sd xmm1, rax
    divsd xmm0, xmm1
    mulsd xmm0, [dbl_f214]
.store:
    call round_half_up
    mov [rsp + rbx*2], ax
    inc ebx
    jmp .axis
.avar:
    mov rbp, [r12 + FONT_AVAR]
    test rbp, rbp
    jz .commit
    mov r13, [r12 + FONT_AVAR_END]
    lea rax, [rbp + 8]
    cmp rax, r13
    ja .commit
    ldu16 eax, [rbp]
    cmp eax, 1
    jb .commit
    cmp eax, 2
    ja .commit
    ldu16 r14d, [rbp + 6]            ; axisCount
    add rbp, 8
    xor ebx, ebx
.map_axis:
    cmp ebx, r14d
    jae .commit
    lea rax, [rbp + 2]
    cmp rax, r13
    ja .commit
    ldu16 ecx, [rbp]                 ; positionMapCount
    lea rax, [rbp + 2 + rcx*4]
    cmp rax, r13
    ja .commit
    movzx eax, word [r12 + FONT_NAXES]
    cmp ebx, eax
    jae .map_next
    movsx edi, word [rsp + rbx*2]
    lea rsi, [rbp + 2]
    mov edx, ecx
    call avar_map
    mov [rsp + rbx*2], ax
.map_next:
    ldu16 ecx, [rbp]
    lea rbp, [rbp + 2 + rcx*4]
    inc ebx
    jmp .map_axis
.commit:
    xor ecx, ecx
    xor edx, edx                     ; any nonzero
    movzx r8d, word [r12 + FONT_NAXES]
.chk:
    cmp ecx, r8d
    jae .chk_done
    or dx, [rsp + rcx*2]
    inc ecx
    jmp .chk
.chk_done:
    test dx, dx
    jz .write
    cmp byte [r12 + FONT_OUTLINE], FONT_OUTLINE_GLYF
    jne .write
    cmp byte [r12 + FONT_HAS_GVAR], 0
    jne .unsupported
.write:
    xor ecx, ecx
.wr:
    cmp ecx, FONT_MAX_AXES
    jae .wr_done
    xor eax, eax
    cmp ecx, r8d
    jae .wr_store
    mov ax, [rsp + rcx*2]
.wr_store:
    mov [r12 + FONT_COORDS + rcx*2], ax
    inc ecx
    jmp .wr
.wr_done:
    test dx, dx
    setnz byte [r12 + FONT_VARIED]
    xor eax, eax
    jmp .out
.arg:
    mov eax, FONT_ERR_ARG
    jmp .out
.unsupported:
    mov eax, FONT_ERR_UNSUPPORTED
.out:
    add rsp, 48
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; avar SegmentMaps::map (HarfBuzz order of special cases).  edi=F2.14 value,
; rsi=AxisValueMap array (big-endian fromCoord,toCoord), edx=count -> eax.
avar_map:
    test edx, edx
    jz .identity
    lds16 r8d, [rsi]                 ; from[0]
    lds16 r9d, [rsi + 2]             ; to[0]
    cmp edx, 1
    je .shift
    cmp edi, r8d
    jle .shift
    mov ecx, 1
    lea r10d, [rdx - 1]
.find:
    cmp ecx, r10d
    jae .found
    lds16 r8d, [rsi + rcx*4]
    cmp edi, r8d
    jle .found
    inc ecx
    jmp .find
.found:
    lds16 r8d, [rsi + rcx*4]
    lds16 r9d, [rsi + rcx*4 + 2]
    cmp edi, r8d
    jge .shift
    lds16 r10d, [rsi + rcx*4 - 4]    ; from[i-1]
    lds16 r11d, [rsi + rcx*4 - 2]    ; to[i-1]
    cmp r10d, r8d
    jne .interp
    mov eax, r11d
    ret
.interp:
    ; to[i-1] + (to[i]-to[i-1]) * (v - from[i-1]) / (from[i]-from[i-1])
    sub r9d, r11d
    cvtsi2sd xmm0, r9d
    mov eax, edi
    sub eax, r10d
    cvtsi2sd xmm1, eax
    mulsd xmm0, xmm1
    sub r8d, r10d
    cvtsi2sd xmm1, r8d
    divsd xmm0, xmm1
    cvtsi2sd xmm1, r11d
    addsd xmm0, xmm1
    jmp round_half_up
.shift:
    mov eax, edi
    sub eax, r8d
    add eax, r9d
    ret
.identity:
    mov eax, edi
    ret

; rdi=face, rsi=ItemVariationStore, rdx=its byte length, ecx=outer,
; r8d=inner -> rax signed delta in 16.16 font units (0 at the default
; instance or for indices outside the store).  Region scalars and the delta
; sum are evaluated in single precision in HarfBuzz order (VarRegionAxis::
; evaluate, ItemVariationData::get_delta) and the sum is rounded to 16.16.
font_ivs_delta:
    push r12
    mov r12, rdi
    mov rdi, rsi
    lea rsi, [rsi + rdx]
    call ivs_delta_d
    mulsd xmm0, [dbl_65536]
    cvtsd2si rax, xmm0
    pop r12
    ret

; r12=face, rdi=ItemVariationStore, rsi=end, edx=outer -> rax
; ItemVariationData (6-byte header in bounds) and rdx VariationRegionList, or
; rax = 0.
ivs_data:
    lea rax, [rdi + 8]
    cmp rax, rsi
    ja .bad
    ldu16 eax, [rdi]
    cmp eax, 1
    jne .bad
    ldu16 ecx, [rdi + 6]
    cmp edx, ecx
    jae .bad
    lea rax, [rdi + 8 + rdx*4 + 4]
    cmp rax, rsi
    ja .bad
    ldu32 ecx, [rdi + 2]
    lea r9, [rdi + rcx]
    lea rax, [r9 + 4]
    cmp rax, rsi
    ja .bad
    ldu32 eax, [rdi + 8 + rdx*4]
    test eax, eax
    jz .bad
    add rax, rdi
    lea rcx, [rax + 6]
    cmp rcx, rsi
    ja .bad
    mov rdx, r9
    ret
.bad:
    xor eax, eax
    ret

; Region scalar per 'otvarcommonformats' / HarfBuzz VarRegionAxis::evaluate.
; r12=face, rdi=VariationRegionList, rsi=store end, edx=region -> xmm0.
ivs_region_scalar:
    ldu16 r8d, [rdi]                 ; axisCount
    ldu16 ecx, [rdi + 2]             ; regionCount
    xorpd xmm0, xmm0
    cmp edx, ecx
    jae .ret
    imul eax, r8d, 6
    imul rax, rdx
    lea r9, [rdi + 4 + rax]
    imul eax, r8d, 6
    lea rax, [r9 + rax]
    cmp rax, rsi
    ja .ret
    movss xmm0, [flt_one]
    xor ecx, ecx
.axis:
    cmp ecx, r8d
    jae .product
    xor r10d, r10d                   ; coordinate
    movzx eax, word [r12 + FONT_NAXES]
    cmp ecx, eax
    jae .coord
    movsx r10d, word [r12 + FONT_COORDS + rcx*2]
.coord:
    lds16 r11d, [r9 + 2]             ; peak
    test r11d, r11d
    jz .one
    cmp r10d, r11d
    je .one
    test r10d, r10d
    jz .zero
    lds16 eax, [r9]                  ; start
    lds16 edx, [r9 + 4]              ; end
    cmp eax, r11d
    jg .one
    cmp r11d, edx
    jg .one
    test eax, eax
    jns .ordered
    test edx, edx
    jg .one
.ordered:
    cmp r10d, eax
    jle .zero
    cmp r10d, edx
    jge .zero
    cmp r10d, r11d
    jge .falling
    sub r10d, eax
    sub r11d, eax
    jmp .factor
.falling:
    sub edx, r10d
    mov r10d, edx
    lds16 edx, [r9 + 4]
    sub edx, r11d
    mov r11d, edx
.factor:
    cvtsi2ss xmm1, r10d
    cvtsi2ss xmm2, r11d
    divss xmm1, xmm2
    mulss xmm0, xmm1
.one:
    add r9, 6
    inc ecx
    jmp .axis
.zero:
    xorpd xmm0, xmm0
.ret:
    ret
.product:
    cvtss2sd xmm0, xmm0
    ret

; r12=face, rdi=ItemVariationStore, rsi=end, ecx=outer, r8d=inner -> xmm0
; delta in font units (double), 0 when not varied or out of range.
ivs_delta_d:
    push rbx
    push rbp
    push r13
    push r14
    push r15
    sub rsp, 16
    xorpd xmm0, xmm0
    movsd [rsp], xmm0
    cmp byte [r12 + FONT_VARIED], 0
    je .done
    mov r13, rsi
    mov r14d, r8d
    mov edx, ecx
    call ivs_data
    test rax, rax
    jz .done
    mov rbx, rax                     ; ItemVariationData
    mov r15, rdx                     ; region list
    ldu16 eax, [rbx]                 ; itemCount
    cmp r14d, eax
    jae .done
    ldu16 ebp, [rbx + 4]             ; regionIndexCount
    ldu16 ecx, [rbx + 2]             ; wordDeltaCount | LONG_WORDS
    mov r9d, ecx
    and r9d, 0x7FFF                  ; word count
    cmp r9d, ebp
    ja .done
    mov edx, ebp
    sub edx, r9d                     ; short count
    test ecx, 0x8000
    jz .short_rows
    lea eax, [r9*4]
    lea eax, [rax + rdx*2]
    mov r10d, 1                      ; long
    jmp .rows
.short_rows:
    lea eax, [r9*2]
    add eax, edx
    xor r10d, r10d
.rows:
    lea r11, [rbx + 6 + rbp*2]       ; delta sets
    imul rax, r14
    add r11, rax                     ; row
    mov eax, ebp
    lea rax, [rbx + 6 + rax*2]
    cmp rax, r13
    ja .done
    ; row end check: r11 + row size
    mov eax, r9d
    test r10d, r10d
    jz .rs_short
    shl eax, 2
    lea eax, [rax + rdx*2]
    jmp .rs_chk
.rs_short:
    shl eax, 1
    add eax, edx
.rs_chk:
    lea rax, [r11 + rax]
    cmp rax, r13
    ja .done
    xor ecx, ecx                     ; region slot
.slot:
    cmp ecx, ebp
    jae .done
    test r10d, r10d
    jnz .long_d
    cmp ecx, r9d
    jae .s8
    lds16 eax, [r11]
    add r11, 2
    jmp .have
.s8:
    movsx eax, byte [r11]
    inc r11
    jmp .have
.long_d:
    cmp ecx, r9d
    jae .s16
    ldu32 eax, [r11]
    add r11, 4
    jmp .have
.s16:
    lds16 eax, [r11]
    add r11, 2
.have:
    test eax, eax
    jz .next
    push rcx
    push rax
    push r9
    push r10
    push r11
    sub rsp, 8
    ldu16 edx, [rbx + 6 + rcx*2]
    mov rdi, r15
    mov rsi, r13
    call ivs_region_scalar
    add rsp, 8
    pop r11
    pop r10
    pop r9
    pop rax
    pop rcx
    cvtsi2ss xmm1, eax
    cvtsd2ss xmm0, xmm0
    mulss xmm1, xmm0
    addss xmm1, [rsp]
    movss [rsp], xmm1
.next:
    inc ecx
    jmp .slot
.done:
    cvtss2sd xmm0, [rsp]
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop rbp
    pop rbx
    ret

; ----------------------------------------------------------- draw session --
; HarfBuzz hb_draw_session_t semantics over the work record's segment list.
; Inputs are i32 16.16 font units.  Overflow sets FONT_ERR_BUDGET and drops
; further segments; callers check FONT_WORK_ERROR once at the end.

; eax=kind, edi..r9d = up to three points.  Clobbers r10.
fs_emit:
    mov r10d, [r15 + FONT_WORK_SEG_COUNT]
    cmp r10d, FT_MAX_SEGS
    jae .full
    shl r10, 5
    lea r10, [r15 + FONT_WORK_SEGS + r10]
    mov [r10 + FONT_SEG_KIND], eax
    mov [r10 + FONT_SEG_X1], edi
    mov [r10 + FONT_SEG_Y1], esi
    mov [r10 + FONT_SEG_X2], edx
    mov [r10 + FONT_SEG_Y2], ecx
    mov [r10 + FONT_SEG_X3], r8d
    mov [r10 + FONT_SEG_Y3], r9d
    inc dword [r15 + FONT_WORK_SEG_COUNT]
    ret
.full:
    cmp dword [r15 + FONT_WORK_ERROR], 0
    jne .ret
    mov dword [r15 + FONT_WORK_ERROR], FONT_ERR_BUDGET
.ret:
    ret

; Opens the deferred contour at the current point; preserves argument regs.
fs_start:
    cmp dword [r15 + FONT_WORK_OPEN], 0
    jne .ret
    push rdi
    push rsi
    mov eax, FONT_SEG_MOVE
    mov edi, [r15 + FONT_WORK_CURX]
    mov esi, [r15 + FONT_WORK_CURY]
    mov [r15 + FONT_WORK_STARTX], edi
    mov [r15 + FONT_WORK_STARTY], esi
    call fs_emit
    mov dword [r15 + FONT_WORK_OPEN], 1
    pop rsi
    pop rdi
.ret:
    ret

; edi,esi = point
fs_move:
    cmp dword [r15 + FONT_WORK_OPEN], 0
    je .set
    push rdi
    push rsi
    call fs_close
    pop rsi
    pop rdi
.set:
    mov [r15 + FONT_WORK_CURX], edi
    mov [r15 + FONT_WORK_CURY], esi
    ret

fs_line:
    call fs_start
    mov eax, FONT_SEG_LINE
    call fs_emit
    mov [r15 + FONT_WORK_CURX], edi
    mov [r15 + FONT_WORK_CURY], esi
    ret

; edi,esi control; edx,ecx end
fs_quad:
    call fs_start
    mov eax, FONT_SEG_QUAD
    call fs_emit
    mov [r15 + FONT_WORK_CURX], edx
    mov [r15 + FONT_WORK_CURY], ecx
    ret

; edi,esi / edx,ecx controls; r8d,r9d end
fs_cubic:
    call fs_start
    mov eax, FONT_SEG_CUBIC
    call fs_emit
    mov [r15 + FONT_WORK_CURX], r8d
    mov [r15 + FONT_WORK_CURY], r9d
    ret

fs_close:
    cmp dword [r15 + FONT_WORK_OPEN], 0
    je .reset
    mov edi, [r15 + FONT_WORK_STARTX]
    mov esi, [r15 + FONT_WORK_STARTY]
    cmp edi, [r15 + FONT_WORK_CURX]
    jne .line
    cmp esi, [r15 + FONT_WORK_CURY]
    je .close
.line:
    mov eax, FONT_SEG_LINE
    call fs_emit
.close:
    mov eax, FONT_SEG_CLOSE
    call fs_emit
.reset:
    xor eax, eax
    mov [r15 + FONT_WORK_OPEN], eax
    mov [r15 + FONT_WORK_CURX], eax
    mov [r15 + FONT_WORK_CURY], eax
    mov [r15 + FONT_WORK_STARTX], eax
    mov [r15 + FONT_WORK_STARTY], eax
    ret

; ------------------------------------------------------------------ glyf --
; rdi=face, esi=gid -> rax glyph data, edx length; rax = 0 when the loca
; entries are out of order or outside glyf.  An empty glyph has edx = 0.
font_glyph_data:
    movzx eax, word [rdi + FONT_NGLYPHS]
    cmp esi, eax
    jae .bad
    mov r8, [rdi + FONT_LOCA]
    cmp byte [rdi + FONT_LONGLOCA], 0
    jne .long
    ldu16 eax, [r8 + rsi*2]
    shl eax, 1
    ldu16 ecx, [r8 + rsi*2 + 2]
    shl ecx, 1
    jmp .have
.long:
    ldu32 eax, [r8 + rsi*4]
    ldu32 ecx, [r8 + rsi*4 + 4]
.have:
    cmp ecx, eax
    jb .bad
    sub ecx, eax
    mov rdx, [rdi + FONT_GLYF_END]
    sub rdx, [rdi + FONT_GLYF]
    mov r9, rax
    add r9, rcx
    cmp r9, rdx
    ja .bad
    add rax, [rdi + FONT_GLYF]
    mov edx, ecx
    ret
.bad:
    xor eax, eax
    xor edx, edx
    ret

; Phantom left point x of a glyph (OpenType 'glyf' phantom points; HarfBuzz
; glyf Glyph::get_points): xMin - lsb, 0 when hmtx has no bearing for gid.
; r12=face, esi=gid, rdi=glyph header or 0 for an empty glyph -> eax.
ft_hdelta:
    xor r8d, r8d
    test rdi, rdi
    jz .xmin
    lds16 r8d, [rdi + 2]
.xmin:
    movzx eax, word [r12 + FONT_NHMETR]
    mov rcx, [r12 + FONT_HMTX]
    cmp esi, eax
    jae .array
    lds16 eax, [rcx + rsi*4 + 2]
    jmp .have
.array:
    mov edx, esi
    sub edx, eax
    lea rcx, [rcx + rax*4]
    lea r9, [rcx + rdx*2 + 2]
    cmp r9, [r12 + FONT_HMTX_END]
    ja .none
    lds16 eax, [rcx + rdx*2]
.have:
    sub r8d, eax
    mov eax, r8d
    ret
.none:
    xor eax, eax
    ret

; r12=face, r15=work, esi=gid -> eax 0 / FONT_ERR_*.  Appends the glyph's
; transformed raw points and contour ends to the work record.
ft_load:
    push rbx
    push rbp
    push r13
    push r14
    sub rsp, 8
    mov r13d, esi
    mov eax, FONT_ERR_DEPTH
    cmp dword [r15 + FONT_WORK_DEPTH], FT_DEPTH
    ja .ret
    mov eax, FONT_ERR_GID
    movzx ecx, word [r12 + FONT_NGLYPHS]
    cmp r13d, ecx
    jae .ret
    mov eax, FONT_ERR_CYCLE
    bts [r15 + FONT_WORK_SEEN], r13
    jc .ret
    mov rdi, r12
    mov esi, r13d
    call font_glyph_data
    test rax, rax
    jz .mal
    mov rbp, rax
    mov r14d, edx
    xor edi, edi
    cmp r14d, 10
    jb .hdelta
    mov rdi, rbp
.hdelta:
    mov esi, r13d
    call ft_hdelta
    shl eax, 16
    mov [r15 + FONT_WORK_PHX], eax
    mov dword [r15 + FONT_WORK_PHY], 0
    test r14d, r14d
    jz .ok
    cmp r14d, 10
    jb .mal
    lds16 ecx, [rbp]
    test ecx, ecx
    js .comp
    jz .ok
    mov rdi, rbp
    mov esi, r14d
    call ft_simple
    jmp .shift
.comp:
    mov rdi, rbp
    mov esi, r14d
    call ft_composite
.shift:
    ; HarfBuzz/FreeType: the top-level glyph moves by -phantom_left.x so
    ; its left side bearing comes from hmtx rather than the outline.
    test eax, eax
    jnz .clear
    cmp dword [r15 + FONT_WORK_DEPTH], 0
    jne .clear
    xor ecx, ecx
    mov edx, [r15 + FONT_WORK_RAW_COUNT]
    mov r8d, [r15 + FONT_WORK_PHX]
    neg r8d
    xor r9d, r9d
    call ft_shift
    xor eax, eax
    jmp .clear
.ok:
    xor eax, eax
    jmp .clear
.mal:
    mov eax, FONT_ERR_MALFORMED
.clear:
    btr [r15 + FONT_WORK_SEEN], r13
.ret:
    add rsp, 8
    pop r14
    pop r13
    pop rbp
    pop rbx
    ret

; rdi=glyph, esi=length, ecx=numberOfContours (> 0) -> eax 0 / error.
ft_simple:
    push rbx
    push rbp
    push r13
    push r14
    push r12
    mov rbx, rdi
    mov r14d, esi
    mov ebp, ecx
    mov eax, [r15 + FONT_WORK_RAW_CONTOURS]
    add eax, ebp
    cmp eax, FT_MAX_RAW_ENDS
    ja .budget
    lea eax, [rbp*2 + 12]
    cmp eax, r14d
    ja .mal
    mov r13d, [r15 + FONT_WORK_RAW_COUNT]   ; base point index
    mov r12d, [r15 + FONT_WORK_RAW_CONTOURS]
    xor ecx, ecx
    mov edx, -1
.ends:
    cmp ecx, ebp
    jae .ends_done
    ldu16 eax, [rbx + 10 + rcx*2]
    cmp eax, edx
    jle .mal
    mov edx, eax
    add eax, r13d
    lea r8d, [r12 + rcx]
    mov [r15 + FONT_WORK_RAW_ENDS + r8*4], eax
    inc ecx
    jmp .ends
.ends_done:
    lea r9d, [rdx + 1]               ; point count
    lea eax, [r13 + r9]
    cmp eax, FT_MAX_RAW
    ja .budget
    ldu16 eax, [rbx + 10 + rbp*2]    ; instructionLength
    lea eax, [rax + rbp*2 + 12]
    cmp eax, r14d
    ja .mal
    lea r8, [rbx + rax]              ; cursor
    lea r11, [rbx + r14]             ; end
    lea r10, [r15 + FONT_WORK_RAW_FLAGS + r13]
    ; flags with repeat (count clamped to the point count, as HarfBuzz)
    xor edx, edx
.flags:
    cmp edx, r9d
    jae .flags_done
    cmp r8, r11
    jae .mal
    movzx eax, byte [r8]
    inc r8
    mov [r10 + rdx], al
    inc edx
    test al, 8
    jz .flags
    cmp r8, r11
    jae .mal
    movzx ecx, byte [r8]
    inc r8
.rep:
    test ecx, ecx
    jz .flags
    cmp edx, r9d
    jae .flags
    mov [r10 + rdx], al
    inc edx
    dec ecx
    jmp .rep
.flags_done:
    ; x deltas
    lea rdi, [r15 + FONT_WORK_RAW_X + r13*4]
    mov esi, 2                       ; short bit
    call .coords
    test eax, eax
    jnz .mal
    lea rdi, [r15 + FONT_WORK_RAW_Y + r13*4]
    mov esi, 4
    call .coords
    test eax, eax
    jnz .mal
    add [r15 + FONT_WORK_RAW_COUNT], r9d
    add [r15 + FONT_WORK_RAW_CONTOURS], ebp
    xor eax, eax
    jmp .out
; rdi=destination, esi=short flag bit (2 x, 4 y; same/positive bit = esi*8)
; r8 cursor, r11 end, r10 flags, r9d count -> eax 0 / 1 truncated
.coords:
    xor edx, edx
    xor ecx, ecx                     ; accumulated value
    lea ebx, [rsi*8]
.c_loop:
    cmp edx, r9d
    jae .c_done
    movzx eax, byte [r10 + rdx]
    test eax, esi
    jz .c_long
    cmp r8, r11
    jae .c_bad
    movzx eax, byte [r10 + rdx]
    test eax, ebx
    movzx eax, byte [r8]
    jnz .c_pos
    neg eax
.c_pos:
    inc r8
    add ecx, eax
    jmp .c_store
.c_long:
    test eax, ebx
    jnz .c_store
    lea rax, [r8 + 2]
    cmp rax, r11
    ja .c_bad
    lds16 eax, [r8]
    add r8, 2
    add ecx, eax
.c_store:
    mov eax, ecx
    shl eax, 16
    mov [rdi + rdx*4], eax
    inc edx
    jmp .c_loop
.c_done:
    xor eax, eax
    ret
.c_bad:
    mov eax, 1
    ret
.budget:
    mov eax, FONT_ERR_BUDGET
    jmp .out
.mal:
    mov eax, FONT_ERR_MALFORMED
.out:
    pop r12
    pop r14
    pop r13
    pop rbp
    pop rbx
    ret

; Point-set helpers over raw indices [ecx, edx).
; ft_xform: rsi = 4 x i32 F2.14 matrix {xx, yx, xy, yy} (file order
; xscale, scale01, scale10, yscale): x' = x*xx + y*xy, y' = x*yx + y*yy.
ft_xform:
    cmp dword [rsi], 16384
    jne .go
    cmp dword [rsi + 4], 0
    jne .go
    cmp dword [rsi + 8], 0
    jne .go
    cmp dword [rsi + 12], 16384
    je .ret
.go:
    push rbx
.loop:
    cmp ecx, edx
    jae .done
    movsxd r8, dword [r15 + FONT_WORK_RAW_X + rcx*4]
    movsxd r9, dword [r15 + FONT_WORK_RAW_Y + rcx*4]
    movsxd rax, dword [rsi]
    imul rax, r8
    movsxd rbx, dword [rsi + 8]
    imul rbx, r9
    add rax, rbx
    add rax, 8192
    sar rax, 14
    mov [r15 + FONT_WORK_RAW_X + rcx*4], eax
    movsxd rax, dword [rsi + 4]
    imul rax, r8
    movsxd rbx, dword [rsi + 12]
    imul rbx, r9
    add rax, rbx
    add rax, 8192
    sar rax, 14
    mov [r15 + FONT_WORK_RAW_Y + rcx*4], eax
    inc ecx
    jmp .loop
.done:
    pop rbx
.ret:
    ret

; r8d, r9d = 16.16 translation
ft_shift:
    cmp ecx, edx
    jae .ret
    add [r15 + FONT_WORK_RAW_X + rcx*4], r8d
    add [r15 + FONT_WORK_RAW_Y + rcx*4], r9d
    inc ecx
    jmp ft_shift
.ret:
    ret

; rdi=glyph, esi=length -> eax 0 / error.
; Frame: [rsp+0] gid, +4 arg1, +8 arg2, +16..+28 matrix, +32 child base.
ft_composite:
    push rbx
    push rbp
    push r13
    push r14
    sub rsp, 56
    lea rbx, [rdi + 10]
    mov eax, esi
    lea rbp, [rdi + rax]
    mov r13d, [r15 + FONT_WORK_RAW_COUNT]   ; this glyph's first point
    mov eax, [r15 + FONT_WORK_PHX]      ; own phantom unless USE_MY_METRICS
    mov [rsp + 40], eax
    mov eax, [r15 + FONT_WORK_PHY]
    mov [rsp + 44], eax
.next:
    lea rax, [rbx + 4]
    cmp rax, rbp
    ja .mal
    ldu16 r14d, [rbx]
    ldu16 eax, [rbx + 2]
    mov [rsp + 0], eax
    add rbx, 4
    test r14d, 1                     ; ARG_1_AND_2_ARE_WORDS
    jz .args8
    lea rax, [rbx + 4]
    cmp rax, rbp
    ja .mal
    test r14d, 2
    jz .w_unsigned
    lds16 eax, [rbx]
    lds16 ecx, [rbx + 2]
    jmp .args_have4
.w_unsigned:
    ldu16 eax, [rbx]
    ldu16 ecx, [rbx + 2]
.args_have4:
    add rbx, 4
    jmp .args_have
.args8:
    lea rax, [rbx + 2]
    cmp rax, rbp
    ja .mal
    test r14d, 2
    jz .b_unsigned
    movsx eax, byte [rbx]
    movsx ecx, byte [rbx + 1]
    jmp .args_have2
.b_unsigned:
    movzx eax, byte [rbx]
    movzx ecx, byte [rbx + 1]
.args_have2:
    add rbx, 2
.args_have:
    mov [rsp + 4], eax
    mov [rsp + 8], ecx
    mov dword [rsp + 16], 16384
    mov dword [rsp + 20], 0
    mov dword [rsp + 24], 0
    mov dword [rsp + 28], 16384
    test r14d, 0x8                   ; WE_HAVE_A_SCALE
    jz .xy_scale
    lea rax, [rbx + 2]
    cmp rax, rbp
    ja .mal
    lds16 eax, [rbx]
    mov [rsp + 16], eax
    mov [rsp + 28], eax
    add rbx, 2
    jmp .matrix_done
.xy_scale:
    test r14d, 0x40                  ; WE_HAVE_AN_X_AND_Y_SCALE
    jz .two
    lea rax, [rbx + 4]
    cmp rax, rbp
    ja .mal
    lds16 eax, [rbx]
    mov [rsp + 16], eax
    lds16 eax, [rbx + 2]
    mov [rsp + 28], eax
    add rbx, 4
    jmp .matrix_done
.two:
    test r14d, 0x80                  ; WE_HAVE_A_TWO_BY_TWO
    jz .matrix_done
    lea rax, [rbx + 8]
    cmp rax, rbp
    ja .mal
    lds16 eax, [rbx]
    mov [rsp + 16], eax
    lds16 eax, [rbx + 2]
    mov [rsp + 20], eax
    lds16 eax, [rbx + 4]
    mov [rsp + 24], eax
    lds16 eax, [rbx + 6]
    mov [rsp + 28], eax
    add rbx, 8
.matrix_done:
    inc dword [r15 + FONT_WORK_COMPONENTS]
    cmp dword [r15 + FONT_WORK_COMPONENTS], FT_MAX_COMPONENTS
    ja .budget
    mov eax, [r15 + FONT_WORK_RAW_COUNT]
    mov [rsp + 32], eax
    inc dword [r15 + FONT_WORK_DEPTH]
    mov esi, [rsp + 0]
    call ft_load
    dec dword [r15 + FONT_WORK_DEPTH]
    test eax, eax
    jnz .out
    ; append the child's left phantom point so it is transformed with the
    ; component (and addressable by point matching), as in HarfBuzz
    mov eax, [r15 + FONT_WORK_RAW_COUNT]
    cmp eax, FT_MAX_RAW
    jae .budget
    mov ecx, [r15 + FONT_WORK_PHX]
    mov [r15 + FONT_WORK_RAW_X + rax*4], ecx
    mov ecx, [r15 + FONT_WORK_PHY]
    mov [r15 + FONT_WORK_RAW_Y + rax*4], ecx
    inc dword [r15 + FONT_WORK_RAW_COUNT]
    ; USE_MY_METRICS adopts the child's phantoms before the component
    ; transform (HarfBuzz glyf get_points order)
    test r14d, 0x200
    jz .phantom_kept
    mov ecx, [r15 + FONT_WORK_PHX]
    mov [rsp + 40], ecx
    mov ecx, [r15 + FONT_WORK_PHY]
    mov [rsp + 44], ecx
.phantom_kept:
    test r14d, 2                     ; ARGS_ARE_XY_VALUES
    jz .anchored
    mov r8d, [rsp + 4]
    shl r8d, 16
    mov r9d, [rsp + 8]
    shl r9d, 16
    mov eax, r14d
    and eax, 0x1800
    cmp eax, 0x800                   ; SCALED without UNSCALED
    jne .unscaled
    mov ecx, [rsp + 32]
    mov edx, [r15 + FONT_WORK_RAW_COUNT]
    call ft_shift
    mov ecx, [rsp + 32]
    mov edx, [r15 + FONT_WORK_RAW_COUNT]
    lea rsi, [rsp + 16]
    call ft_xform
    jmp .more
.unscaled:
    mov ecx, [rsp + 32]
    mov edx, [r15 + FONT_WORK_RAW_COUNT]
    lea rsi, [rsp + 16]
    call ft_xform
    mov r8d, [rsp + 4]
    shl r8d, 16
    mov r9d, [rsp + 8]
    shl r9d, 16
    mov ecx, [rsp + 32]
    mov edx, [r15 + FONT_WORK_RAW_COUNT]
    call ft_shift
    jmp .more
.anchored:
    mov ecx, [rsp + 32]
    mov edx, [r15 + FONT_WORK_RAW_COUNT]
    lea rsi, [rsp + 16]
    call ft_xform
    mov eax, [rsp + 4]               ; parent point
    add eax, r13d
    cmp eax, [r15 + FONT_WORK_RAW_COUNT]   ; HarfBuzz: any point gathered so far
    jae .more
    mov ecx, [rsp + 8]               ; child point
    add ecx, [rsp + 32]
    cmp ecx, [r15 + FONT_WORK_RAW_COUNT]
    jae .more
    mov r8d, [r15 + FONT_WORK_RAW_X + rax*4]
    sub r8d, [r15 + FONT_WORK_RAW_X + rcx*4]
    mov r9d, [r15 + FONT_WORK_RAW_Y + rax*4]
    sub r9d, [r15 + FONT_WORK_RAW_Y + rcx*4]
    mov ecx, [rsp + 32]
    mov edx, [r15 + FONT_WORK_RAW_COUNT]
    call ft_shift
.more:
    ; take the child's phantom off the point set
    dec dword [r15 + FONT_WORK_RAW_COUNT]
    test r14d, 0x20                  ; MORE_COMPONENTS
    jnz .next
    mov eax, [rsp + 40]
    mov [r15 + FONT_WORK_PHX], eax
    mov eax, [rsp + 44]
    mov [r15 + FONT_WORK_PHY], eax
    xor eax, eax
    jmp .out
.budget:
    mov eax, FONT_ERR_BUDGET
    jmp .out
.mal:
    mov eax, FONT_ERR_MALFORMED
.out:
    add rsp, 56
    pop r14
    pop r13
    pop rbp
    pop rbx
    ret

; Converts the gathered raw points to segments with HarfBuzz's glyf path
; builder rules.  Frame: +0 fon_v,+4 fon_x,+8 fon_y, +12 foff_v.., +24 loff_v..
ft_segments:
    push rbx
    push rbp
    push r13
    push r14
    sub rsp, 56
    xor r13d, r13d                   ; contour
    xor ebx, ebx                     ; point
.contour:
    cmp r13d, [r15 + FONT_WORK_RAW_CONTOURS]
    jae .done
    mov ebp, [r15 + FONT_WORK_RAW_ENDS + r13*4]
    xor eax, eax
    mov [rsp + 0], eax
    mov [rsp + 12], eax
    mov [rsp + 24], eax
    mov [rsp + 40], ebp              ; last point fed to the builder
    ; A contour starting off-curve begins at its last point when that is
    ; on-curve, else at mid(last, first) (HarfBuzz/FreeType convention).
    test byte [r15 + FONT_WORK_RAW_FLAGS + rbx], 1
    jnz .point
    test byte [r15 + FONT_WORK_RAW_FLAGS + rbp], 1
    jz .implied_mid
    mov r8d, [r15 + FONT_WORK_RAW_X + rbp*4]
    mov r9d, [r15 + FONT_WORK_RAW_Y + rbp*4]
    dec dword [rsp + 40]
    jmp .virtual
.implied_mid:
    mid32 r8d, dword [r15 + FONT_WORK_RAW_X + rbp*4], dword [r15 + FONT_WORK_RAW_X + rbx*4]
    mid32 r9d, dword [r15 + FONT_WORK_RAW_Y + rbp*4], dword [r15 + FONT_WORK_RAW_Y + rbx*4]
.virtual:
    mov r14d, 1
    dec ebx                          ; .advance returns to the first point
    jmp .process
.point:
    cmp ebx, [rsp + 40]
    jg .end_contour
    mov r8d, [r15 + FONT_WORK_RAW_X + rbx*4]
    mov r9d, [r15 + FONT_WORK_RAW_Y + rbx*4]
    movzx r14d, byte [r15 + FONT_WORK_RAW_FLAGS + rbx]
    and r14d, 1
.process:
    cmp dword [rsp + 0], 0
    jne .have_first
    test r14d, r14d
    jz .first_off
    mov dword [rsp + 0], 1
    mov [rsp + 4], r8d
    mov [rsp + 8], r9d
    mov edi, r8d
    mov esi, r9d
    call fs_move
    jmp .advance
.first_off:
    cmp dword [rsp + 12], 0
    jne .second_off
    mov dword [rsp + 12], 1
    mov [rsp + 16], r8d
    mov [rsp + 20], r9d
    jmp .advance
.second_off:
    mid32 edi, dword [rsp + 16], r8d
    mid32 esi, dword [rsp + 20], r9d
    mov dword [rsp + 0], 1
    mov [rsp + 4], edi
    mov [rsp + 8], esi
    mov dword [rsp + 24], 1
    mov [rsp + 28], r8d
    mov [rsp + 32], r9d
    call fs_move
    jmp .advance
.have_first:
    cmp dword [rsp + 24], 0
    je .no_last
    mov edi, [rsp + 28]
    mov esi, [rsp + 32]
    test r14d, r14d
    jz .off_off
    mov edx, r8d
    mov ecx, r9d
    call fs_quad
    mov dword [rsp + 24], 0
    jmp .advance
.off_off:
    mid32 edx, edi, r8d
    mid32 ecx, esi, r9d
    mov [rsp + 28], r8d
    mov [rsp + 32], r9d
    call fs_quad
    jmp .advance
.no_last:
    test r14d, r14d
    jz .set_last
    mov edi, r8d
    mov esi, r9d
    call fs_line
    jmp .advance
.set_last:
    mov dword [rsp + 24], 1
    mov [rsp + 28], r8d
    mov [rsp + 32], r9d
.advance:
    inc ebx
    jmp .point
.end_contour:
    cmp dword [rsp + 12], 0
    je .ec2
    cmp dword [rsp + 24], 0
    je .ec2
    mov edi, [rsp + 28]
    mov esi, [rsp + 32]
    mid32 edx, dword [rsp + 16], edi
    mid32 ecx, dword [rsp + 20], esi
    call fs_quad
    mov dword [rsp + 24], 0
.ec2:
    cmp dword [rsp + 0], 0
    je .no_on
    cmp dword [rsp + 12], 0
    je .ec3
    mov edi, [rsp + 16]
    mov esi, [rsp + 20]
    mov edx, [rsp + 4]
    mov ecx, [rsp + 8]
    call fs_quad
    jmp .ec_close
.ec3:
    cmp dword [rsp + 24], 0
    je .ec4
    mov edi, [rsp + 28]
    mov esi, [rsp + 32]
    mov edx, [rsp + 4]
    mov ecx, [rsp + 8]
    call fs_quad
    jmp .ec_close
.ec4:
    mov edi, [rsp + 4]
    mov esi, [rsp + 8]
    call fs_line
    jmp .ec_close
.no_on:
    cmp dword [rsp + 12], 0
    je .ec_close
    mov edi, [rsp + 16]
    mov esi, [rsp + 20]
    call fs_move
    mov edi, [rsp + 16]
    mov esi, [rsp + 20]
    mov edx, edi
    mov ecx, esi
    call fs_quad
.ec_close:
    call fs_close
    lea ebx, [rbp + 1]
    inc r13d
    jmp .contour
.done:
    add rsp, 56
    pop r14
    pop r13
    pop rbp
    pop rbx
    ret

; --------------------------------------------------------------- outlines --
; rdi=work, rsi=face, edx=gid -> eax segment count (0 for an empty glyph) or
; -1 with FONT_WORK_ERROR.  Segments: FONT_WORK_SEGS[0..count).
font_outline_work:
    push rbx
    push r12
    push r15
    mov r15, rdi
    mov r12, rsi
    mov ebx, edx
    mov [r15 + FONT_WORK_FACE], r12
    xor eax, eax
    mov [r15 + FONT_WORK_SEG_COUNT], eax
    mov [r15 + FONT_WORK_ERROR], eax
    mov [r15 + FONT_WORK_OPEN], eax
    mov [r15 + FONT_WORK_CURX], eax
    mov [r15 + FONT_WORK_CURY], eax
    mov [r15 + FONT_WORK_STARTX], eax
    mov [r15 + FONT_WORK_STARTY], eax
    mov [r15 + FONT_WORK_DEPTH], eax
    mov [r15 + FONT_WORK_OPS], eax
    mov [r15 + FONT_WORK_COMPONENTS], eax
    mov [r15 + FONT_WORK_RAW_COUNT], eax
    mov [r15 + FONT_WORK_RAW_CONTOURS], eax
    mov [r15 + FONT_WORK_OFFX], eax
    mov [r15 + FONT_WORK_OFFY], eax
    mov [r15 + FONT_WORK_IN_SEAC], eax
    mov eax, FONT_ERR_GID
    movzx ecx, word [r12 + FONT_NGLYPHS]
    cmp ebx, ecx
    jae .err
    cmp byte [r12 + FONT_OUTLINE], FONT_OUTLINE_GLYF
    jne .cff
    mov esi, ebx
    call ft_load
    test eax, eax
    jnz .err
    call ft_segments
    jmp .finish
.cff:
    mov esi, ebx
    call cff_glyph
    test eax, eax
    jnz .err
.finish:
    call fs_close
    cmp dword [r15 + FONT_WORK_ERROR], 0
    jne .fail
    mov eax, [r15 + FONT_WORK_SEG_COUNT]
    jmp .out
.err:
    cmp dword [r15 + FONT_WORK_ERROR], 0
    jne .fail
    mov [r15 + FONT_WORK_ERROR], eax
.fail:
    mov eax, -1
.out:
    pop r15
    pop r12
    pop rbx
    ret

; rdi=work, rsi=face, edx=gid, ecx=scale (16.16 pixels per font unit, > 0)
; -> eax flattened point count, 0 for an empty glyph, -1 with
; FONT_WORK_ERROR.  Output: FONT_WORK_POINTS_X/Y signed 24.8 pixels (x right,
; y up, glyph origin), FONT_WORK_CONTOUR_ENDS exclusive counts and
; FONT_WORK_POINT_COUNT/CONTOUR_COUNT.  Curves stay within 1/8 pixel.
font_flatten_work:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 88
    mov r15, rdi
    mov [r15 + FONT_WORK_POINT_COUNT], dword 0
    mov [r15 + FONT_WORK_CONTOUR_COUNT], dword 0
    test ecx, ecx
    jle .arg
    mov [r15 + FONT_WORK_SCALE], ecx
    call font_outline_work
    test eax, eax
    js .fail
    mov r13d, eax
    xor ebx, ebx
    xor r14d, r14d                   ; contour start point
.seg:
    cmp ebx, r13d
    jae .done
    mov rax, rbx
    shl rax, 5
    lea rbp, [r15 + FONT_WORK_SEGS + rax]
    mov eax, [rbp + FONT_SEG_KIND]
    cmp eax, FONT_SEG_CLOSE
    je .close
    cmp eax, FONT_SEG_QUAD
    je .quad
    cmp eax, FONT_SEG_CUBIC
    je .cubic
    ; move or line: one point
    mov edi, [rbp + FONT_SEG_X1]
    call .conv
    mov r12d, eax
    mov edi, [rbp + FONT_SEG_Y1]
    call .conv
    mov [rsp + 80], eax              ; cury
    cmp dword [rbp + FONT_SEG_KIND], FONT_SEG_MOVE
    jne .line
    mov r14d, [r15 + FONT_WORK_POINT_COUNT]
.line:
    mov edi, r12d
    mov esi, eax
    call .point
    jc .budget
    jmp .next
.quad:
    mov edi, [rbp + FONT_SEG_X2]
    call .conv
    mov [rsp + 0], eax
    mov edi, [rbp + FONT_SEG_Y2]
    call .conv
    mov [rsp + 8], eax
    mov dword [rsp + 16], FLATTEN_EPS
    mov edi, [rbp + FONT_SEG_X1]
    call .conv
    mov [rsp + 64], eax
    mov edi, [rbp + FONT_SEG_Y1]
    call .conv
    mov r9d, eax
    mov r8d, [rsp + 64]
    mov edx, r12d
    mov ecx, [rsp + 80]
    lea rdi, [r15 + FONT_WORK_CURVE_PTS]
    mov esi, FT_CURVE_POINTS
    call path_quadratic
    jmp .samples
.cubic:
    mov [rsp + 0], r12d
    mov eax, [rsp + 80]
    mov [rsp + 8], eax
    mov edi, [rbp + FONT_SEG_X1]
    call .conv
    mov [rsp + 16], eax
    mov edi, [rbp + FONT_SEG_Y1]
    call .conv
    mov [rsp + 24], eax
    mov edi, [rbp + FONT_SEG_X2]
    call .conv
    mov [rsp + 32], eax
    mov edi, [rbp + FONT_SEG_Y2]
    call .conv
    mov [rsp + 40], eax
    mov edi, [rbp + FONT_SEG_X3]
    call .conv
    mov [rsp + 48], eax
    mov edi, [rbp + FONT_SEG_Y3]
    call .conv
    mov [rsp + 56], eax
    mov dword [rsp + 64], FLATTEN_EPS
    lea rdi, [r15 + FONT_WORK_CURVE_PTS]
    mov esi, FT_CURVE_POINTS
    call path_cubic
.samples:
    cmp eax, 2
    jl .budget
    mov [rsp + 72], eax
    mov ecx, 1
.sample:
    cmp ecx, [rsp + 72]
    jae .sampled
    mov edi, [r15 + FONT_WORK_CURVE_PTS + rcx*8]
    mov esi, [r15 + FONT_WORK_CURVE_PTS + rcx*8 + 4]
    mov r12d, edi
    mov [rsp + 80], esi
    mov [rsp + 76], ecx
    call .point
    jc .budget
    mov ecx, [rsp + 76]
    inc ecx
    jmp .sample
.sampled:
    jmp .next
.close:
    ; drop the explicit return point when it repeats the contour start
    mov eax, [r15 + FONT_WORK_POINT_COUNT]
    mov ecx, eax
    sub ecx, r14d
    cmp ecx, 2
    jb .end_contour
    mov edx, [r15 + FONT_WORK_POINTS_X + rax*4 - 4]
    cmp edx, [r15 + FONT_WORK_POINTS_X + r14*4]
    jne .end_contour
    mov edx, [r15 + FONT_WORK_POINTS_Y + rax*4 - 4]
    cmp edx, [r15 + FONT_WORK_POINTS_Y + r14*4]
    jne .end_contour
    dec dword [r15 + FONT_WORK_POINT_COUNT]
.end_contour:
    mov eax, [r15 + FONT_WORK_CONTOUR_COUNT]
    cmp eax, FT_MAX_END
    jae .budget
    mov ecx, [r15 + FONT_WORK_POINT_COUNT]
    mov [r15 + FONT_WORK_CONTOUR_ENDS + rax*4], ecx
    inc dword [r15 + FONT_WORK_CONTOUR_COUNT]
.next:
    inc ebx
    jmp .seg
.done:
    mov eax, [r15 + FONT_WORK_POINT_COUNT]
    jmp .out
; edi = 16.16 font units -> eax 24.8 pixels, rounded
.conv:
    movsxd rax, edi
    mov ecx, [r15 + FONT_WORK_SCALE]
    imul rax, rcx
    add rax, 1 shl 23
    sar rax, 24
    ret
; edi, esi -> appended point; CF on overflow
.point:
    mov eax, [r15 + FONT_WORK_POINT_COUNT]
    cmp eax, FT_MAX_POINTS
    jae .point_full
    mov [r15 + FONT_WORK_POINTS_X + rax*4], edi
    mov [r15 + FONT_WORK_POINTS_Y + rax*4], esi
    inc dword [r15 + FONT_WORK_POINT_COUNT]
    clc
    ret
.point_full:
    stc
    ret
.arg:
    mov dword [r15 + FONT_WORK_ERROR], FONT_ERR_ARG
    jmp .fail
.budget:
    mov dword [r15 + FONT_WORK_ERROR], FONT_ERR_BUDGET
.fail:
    mov eax, -1
.out:
    add rsp, 88
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi=work, rsi=face, edx=gid, rcx=out 4 x i32 {x_bearing, y_bearing, width,
; height} in font units -> eax 0 / FONT_ERR_*.  HarfBuzz
; hb_ot_get_glyph_extents semantics: glyf (default instance) from the glyph
; header with the hmtx left side bearing; CFF/CFF2 from every outline point
; including curve controls at the face instance, rounded half up (HarfBuzz _hb_roundf).
font_glyph_extents:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r15, rdi
    mov r12, rsi
    mov ebx, edx
    mov r13, rcx
    xor eax, eax
    mov [r13], rax
    mov [r13 + 8], rax
    cmp byte [r12 + FONT_OUTLINE], FONT_OUTLINE_GLYF
    jne .cff
    mov eax, FONT_ERR_GID
    movzx ecx, word [r12 + FONT_NGLYPHS]
    cmp ebx, ecx
    jae .out
    mov rdi, r12
    mov esi, ebx
    call font_glyph_data
    test rax, rax
    jz .mal
    test edx, edx
    jz .ok
    cmp edx, 10
    jb .mal
    lds16 ecx, [rax + 2]             ; xMin
    lds16 edx, [rax + 4]             ; yMin
    lds16 r8d, [rax + 6]             ; xMax
    lds16 r9d, [rax + 8]             ; yMax
    mov r10d, ecx                    ; lsb default min(xMin, xMax)
    cmp r10d, r8d
    cmovg r10d, r8d
    movzx eax, word [r12 + FONT_NHMETR]
    mov rdi, [r12 + FONT_HMTX]
    cmp ebx, eax
    jae .lsb_array
    lds16 r10d, [rdi + rbx*4 + 2]
    jmp .lsb_done
.lsb_array:
    mov esi, ebx
    sub esi, eax
    lea rdi, [rdi + rax*4]
    lea rax, [rdi + rsi*2 + 2]
    cmp rax, [r12 + FONT_HMTX_END]
    ja .lsb_done
    lds16 r10d, [rdi + rsi*2]
.lsb_done:
    mov [r13], r10d
    mov eax, r9d
    cmp eax, edx
    cmovl eax, edx
    mov [r13 + 4], eax               ; max(yMin, yMax)
    mov eax, r8d
    sub eax, ecx
    jns .w
    neg eax
.w:
    mov [r13 + 8], eax
    mov eax, edx
    sub eax, r9d
    jle .h
    neg eax
.h:
    mov [r13 + 12], eax              ; min - max
    jmp .ok
.cff:
    mov rdi, r15
    mov rsi, r12
    mov edx, ebx
    call font_outline_work
    test eax, eax
    js .werr
    mov r8d, 0x7FFFFFFF              ; min x
    mov r9d, 0x7FFFFFFF              ; min y
    mov r10d, 0x80000000             ; max x
    mov r11d, 0x80000000             ; max y
    xor ecx, ecx
.seg:
    cmp ecx, eax
    jae .bounds
    mov rdx, rcx
    shl rdx, 5
    lea rdx, [r15 + FONT_WORK_SEGS + rdx]
    mov esi, [rdx + FONT_SEG_KIND]
    cmp esi, FONT_SEG_CLOSE
    je .seg_next
    mov ebp, 1
    cmp esi, FONT_SEG_QUAD
    jne .k3
    mov ebp, 2
.k3:
    cmp esi, FONT_SEG_CUBIC
    jne .pts
    mov ebp, 3
.pts:
    mov edi, [rdx + FONT_SEG_X1]
    cmp edi, r8d
    cmovl r8d, edi
    cmp edi, r10d
    cmovg r10d, edi
    mov edi, [rdx + FONT_SEG_Y1]
    cmp edi, r9d
    cmovl r9d, edi
    cmp edi, r11d
    cmovg r11d, edi
    add rdx, 8
    dec ebp
    jnz .pts
.seg_next:
    inc ecx
    jmp .seg
.bounds:
    cmp r8d, r10d
    jge .ydim
    mov edi, r8d
    call .round
    mov [r13], edi
    mov r14d, edi
    mov edi, r10d
    call .round
    sub edi, r14d
    mov [r13 + 8], edi
.ydim:
    cmp r9d, r11d
    jge .ok
    mov edi, r11d
    call .round
    mov [r13 + 4], edi
    mov r14d, edi
    mov edi, r9d
    call .round
    sub edi, r14d
    mov [r13 + 12], edi
.ok:
    xor eax, eax
    jmp .out
; edi 16.16 -> edi = floor(v + 1/2) (HarfBuzz _hb_roundf)
.round:
    add edi, 0x8000
    sar edi, 16
    ret
.werr:
    mov eax, [r15 + FONT_WORK_ERROR]
    jmp .out
.mal:
    mov eax, FONT_ERR_MALFORMED
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

include 'font_cff.inc'

if defined BOOT_DIAGNOSTICS
; ---------------------------------------------------------------- test -----
; rdi=work (font_work_init'ed) -> eax 0 ok, else the failing step.
font_self_test_work:
    push rbx
    push r12
    push r15
    sub rsp, FONT_RECSIZE + 16
    mov r15, rdi
    lea rbx, [rsp]
    mov rdi, font_test_data
    mov esi, font_test_size
    mov rdx, rbx
    call font_init
    test eax, eax
    jnz .fail1
    mov rdi, rbx
    mov esi, 'A'
    call font_glyph_index
    test eax, eax
    jz .fail2
    mov r12d, eax
    mov rdi, rbx
    mov esi, r12d
    call font_advance
    test eax, eax
    jz .fail3
    ; outline starts with a move and ends with a close
    mov rdi, r15
    mov rsi, rbx
    mov edx, r12d
    call font_outline_work
    cmp eax, 3
    jl .fail4
    cmp dword [r15 + FONT_WORK_SEGS + FONT_SEG_KIND], FONT_SEG_MOVE
    jne .fail4
    dec eax
    shl eax, 5
    cmp dword [r15 + FONT_WORK_SEGS + rax + FONT_SEG_KIND], FONT_SEG_CLOSE
    jne .fail4
    mov rdi, r15
    mov rsi, rbx
    mov edx, r12d
    mov ecx, 1280                    ; 40 px at 2048 upem
    call font_flatten_work
    cmp eax, 3
    jl .fail5
    cmp dword [r15 + FONT_WORK_CONTOUR_COUNT], 0
    je .fail5
    ; every point lies inside the 40 px em box (with descender margin)
    xor ecx, ecx
.bound:
    cmp ecx, [r15 + FONT_WORK_POINT_COUNT]
    jae .bounded
    mov edx, [r15 + FONT_WORK_POINTS_X + rcx*4]
    cmp edx, -10 * 256
    jl .fail5
    cmp edx, 50 * 256
    jg .fail5
    mov edx, [r15 + FONT_WORK_POINTS_Y + rcx*4]
    cmp edx, -20 * 256
    jl .fail5
    cmp edx, 50 * 256
    jg .fail5
    inc ecx
    jmp .bound
.bounded:
    ; composite Aacute
    mov rdi, rbx
    mov esi, 0xC1
    call font_glyph_index
    test eax, eax
    jz .fail6
    mov rdi, r15
    mov rsi, rbx
    mov edx, eax
    mov ecx, 1280
    call font_flatten_work
    cmp eax, 0
    jle .fail7
    ; zero scale and out-of-range glyph ids fail
    mov rdi, r15
    mov rsi, rbx
    mov edx, r12d
    xor ecx, ecx
    call font_flatten_work
    cmp eax, -1
    jne .fail8
    mov rdi, r15
    mov rsi, rbx
    mov edx, 0xFFFF
    call font_outline_work
    cmp eax, -1
    jne .fail8
    cmp dword [r15 + FONT_WORK_ERROR], FONT_ERR_GID
    jne .fail8
    ; malformed and truncated headers are rejected
    lea rdi, [font_test_data]
    xor esi, esi
    lea rdx, [font_bad_rec]
    call font_init
    test eax, eax
    jz .fail9
    lea rdi, [font_test_data]
    mov esi, 200
    lea rdx, [font_bad_rec]
    call font_init
    test eax, eax
    jz .fail9
    lea rdi, [font_bad_header]
    mov esi, 16
    lea rdx, [font_bad_rec]
    call font_init
    test eax, eax
    jz .fail9
    xor eax, eax
    jmp .out
.fail1:
    or eax, 0x100
    jmp .out
.fail2:
    mov eax, 2
    jmp .out
.fail3:
    mov eax, 3
    jmp .out
.fail4:
    mov eax, 4
    jmp .out
.fail5:
    mov eax, 5
    jmp .out
.fail6:
    mov eax, 6
    jmp .out
.fail7:
    mov eax, [r15 + FONT_WORK_ERROR]
    or eax, 0x700
    jmp .out
.fail8:
    mov eax, 8
    jmp .out
.fail9:
    mov eax, 9
.out:
    add rsp, FONT_RECSIZE + 16
    pop r15
    pop r12
    pop rbx
    ret

; Boot/probe entry with one static record.
font_self_test:
    lea rdi, [font_default_work]
    mov esi, FONT_WORK_SIZE
    call font_work_init
    lea rdi, [font_default_work]
    jmp font_self_test_work
end if

section '.rodata' align 8
dbl_half:   dq 0.5
dbl_one:    dq 1.0
dbl_f214:   dq 16384.0
dbl_65536:  dq 65536.0
flt_one:    dd 1.0
; cmap subtable priority: platform, encoding, required format, pad
cmap_priority:
    dw 3, 10, 12, 0
    dw 0, 6, 12, 0
    dw 0, 4, 12, 0
    dw 3, 1, 4, 0
    dw 0, 3, 4, 0
CMAP_PRIORITIES = ($ - cmap_priority) / 8
cff_std_encoding:
    db 32 dup 0
repeat 95
    db %
end repeat
    db 33 dup 0
    db 0, 96, 97, 98, 99, 100, 101, 102, 103, 104, 105, 106, 107, 108, 109, 110
    db 0, 111, 112, 113, 114, 0, 115, 116, 117, 118, 119, 120, 121, 122, 0, 123
    db 0, 124, 125, 126, 127, 128, 129, 130, 131, 0, 132, 133, 0, 134, 135, 136
    db 137, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
    db 0, 138, 0, 139, 0, 0, 0, 0, 140, 141, 142, 143, 0, 0, 0, 0
    db 0, 144, 0, 0, 0, 145, 0, 0, 146, 147, 148, 149, 0, 0, 0, 0

if defined BOOT_DIAGNOSTICS
section '.data'
font_test_data: file 'assets/testfont.ttf'
font_test_size = $ - font_test_data
font_bad_header: dd 0xDEADBEEF, 0, 0, 0

section '.bss' writeable align 16
font_default_work: rb FONT_WORK_SIZE
font_bad_rec: rb FONT_RECSIZE
end if
