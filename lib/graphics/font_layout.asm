; font_layout.asm - OpenType Layout engine: GDEF glyph properties, GSUB
; lookup types 1-8 and GPOS lookup types 1-9 applied to a caller-owned glyph
; buffer (contract and record layouts in font_layout.inc).
;
; Algorithms (OpenType 1.9 chapter 2/GDEF/GSUB/GPOS; HarfBuzz 15.1.0 buffer
; semantics, see font_layout.inc):
;   - Coverage format 1/2 and ClassDef format 2 lookups are binary searches,
;     O(log n); ClassDef format 1 is O(1).
;   - A lookup is applied by one forward pass over the buffer (GSUB writes an
;     output buffer and swaps, GPOS works in place; reverse chaining type 8
;     walks backwards in place).  At each position the subtables are tried in
;     order; contextual rules match input with the skipping iterator (lookup
;     flags, mark filtering sets, default-ignorable/ZWJ/ZWNJ rules), then
;     lookahead, then backtrack, and apply nested lookups at recorded match
;     positions, adjusting positions after nested length changes exactly as
;     HarfBuzz apply_lookup does.
;   - Work per lookup is O(len * subtables * rule work); the operation budget
;     in LB_OPS and LB_MAX_NESTING bound the total including recursion;
;     context lengths are capped at LB_MAX_CONTEXT; the buffer never grows
;     beyond LB_CAP glyphs.  Exhaustion sets LB_FAIL (sticky) and stops.
;   - Mark-to-base searches backwards with HarfBuzz's last_base cache, so a
;     run of n marks after one base costs O(n) rather than O(n^2).
;
; Register conventions inside the apply machinery: rbx = LB record,
; r15 = end of the table being applied.  Helpers preserve rbx, rbp, r12-r15.

format ELF64
use64
include 'defs.inc'
include 'graphics.inc'
include 'lib/graphics/font.inc'
include 'lib/graphics/font_layout.inc'

extrn font_table
extrn font_ivs_delta

public layout_begin
public layout_select
public layout_has_feature
public layout_compile
public layout_feature
public layout_glyph_props
public layout_substitute
public layout_position
public layout_finish_offsets
public buf_clear_output as 'layout_buf_clear_output'
public buf_next_glyph as 'layout_buf_next_glyph'
public buf_output_glyph as 'layout_buf_output_glyph'
public buf_sync as 'layout_buf_sync'
public buf_merge_clusters as 'layout_buf_merge_clusters'
public buf_merge_out_clusters as 'layout_buf_merge_out_clusters'
public layout_reset_ops
public layout_round_fixed

TAG_GDEF = 'GDEF'
TAG_GSUB = 'GSUB'
TAG_GPOS = 'GPOS'
TAG_DFLT = 'DFLT'
TAG_dflt = 'dflt'
TAG_latn = 'latn'

macro rd16 d, a
{
    movzx d, word [a]
    bswap d
    shr d, 16
}
macro rd16s d, a
{
    movzx d, word [a]
    bswap d
    sar d, 16
}
macro rd32 d, a
{
    mov d, dword [a]
    bswap d
}
; jump to fail unless [p, p+n) lies before end register e
macro need p, n, e, fail
{
    lea r11, [p + n]
    cmp r11, e
    ja fail
}

section '.text' executable

; ------------------------------------------------------------ primitives ---

; layout_round_fixed(rdi=16.16 signed) -> rax floor(x + 1/2), HarfBuzz's
; _hb_roundf used for every layout coordinate rounding.
layout_round_fixed:
    mov rax, rdi
round_fixed_rax:
    add rax, 0x8000
    sar rax, 16
    ret

; cov_get(rsi=coverage or 0, edi=glyph, rdx=end) -> eax index or -1.
; Clobbers rcx, r8-r11.
cov_get:
    test rsi, rsi
    jz .miss
    need rsi, 4, rdx, .miss
    rd16 ecx, rsi + 2
    movzx eax, word [rsi]
    cmp eax, 0x0100
    je .f1
    cmp eax, 0x0200
    jne .miss
    lea r8, [rcx + rcx*2]
    lea r8, [rsi + 4 + r8*2]
    cmp r8, rdx
    ja .miss
    xor r8d, r8d
    mov r9d, ecx
.f2:
    cmp r8d, r9d
    jae .miss
    lea r10d, [r8 + r9]
    shr r10d, 1
    lea r11, [r10 + r10*2]
    lea r11, [rsi + 4 + r11*2]
    rd16 eax, r11
    cmp edi, eax
    jb .f2lo
    rd16 ecx, r11 + 2
    cmp edi, ecx
    ja .f2hi
    rd16 ecx, r11 + 4
    sub ecx, eax
    lea eax, [rcx + rdi]
    ret
.f2lo:
    mov r9d, r10d
    jmp .f2
.f2hi:
    lea r8d, [r10 + 1]
    jmp .f2
.f1:
    lea r8, [rsi + 4 + rcx*2]
    cmp r8, rdx
    ja .miss
    xor r8d, r8d
    mov r9d, ecx
.f1l:
    cmp r8d, r9d
    jae .miss
    lea r10d, [r8 + r9]
    shr r10d, 1
    rd16 eax, rsi + 4 + r10*2
    cmp edi, eax
    jb .f1lo
    ja .f1hi
    mov eax, r10d
    ret
.f1lo:
    mov r9d, r10d
    jmp .f1l
.f1hi:
    lea r8d, [r10 + 1]
    jmp .f1l
.miss:
    mov eax, -1
    ret

; class_get(rsi=ClassDef or 0, edi=glyph, rdx=end) -> eax class (0 default).
; Clobbers rcx, r8-r11.
class_get:
    test rsi, rsi
    jz .zero
    need rsi, 6, rdx, .zero
    movzx eax, word [rsi]
    cmp eax, 0x0100
    je .f1
    cmp eax, 0x0200
    jne .zero
    rd16 ecx, rsi + 2
    lea r8, [rcx + rcx*2]
    lea r8, [rsi + 4 + r8*2]
    cmp r8, rdx
    ja .zero
    xor r8d, r8d
    mov r9d, ecx
.f2:
    cmp r8d, r9d
    jae .zero
    lea r10d, [r8 + r9]
    shr r10d, 1
    lea r11, [r10 + r10*2]
    lea r11, [rsi + 4 + r11*2]
    rd16 eax, r11
    cmp edi, eax
    jb .f2lo
    rd16 eax, r11 + 2
    cmp edi, eax
    ja .f2hi
    rd16 eax, r11 + 4
    ret
.f2lo:
    mov r9d, r10d
    jmp .f2
.f2hi:
    lea r8d, [r10 + 1]
    jmp .f2
.f1:
    rd16 eax, rsi + 2
    rd16 ecx, rsi + 4
    lea r8, [rsi + 6 + rcx*2]
    cmp r8, rdx
    ja .zero
    mov r8d, edi
    sub r8d, eax
    jb .zero
    cmp r8d, ecx
    jae .zero
    rd16 eax, rsi + 6 + r8*2
    ret
.zero:
    xor eax, eax
    ret

; gdef_props(edi=glyph) -> eax HarfBuzz glyph props from GDEF.
gdef_props:
    mov rsi, [rbx + LB_GDEF_CLASS]
    mov rdx, [rbx + LB_GDEF_END]
    push rdi
    call class_get
    pop rdi
    cmp eax, 1
    je .base
    cmp eax, 2
    je .lig
    cmp eax, 3
    je .mark
    xor eax, eax
    ret
.base:
    mov eax, GP_BASE
    ret
.lig:
    mov eax, GP_LIGATURE
    ret
.mark:
    mov rsi, [rbx + LB_GDEF_MAC]
    mov rdx, [rbx + LB_GDEF_END]
    call class_get
    shl eax, 8
    or eax, GP_MARK
    movzx eax, ax
    ret

; mark_set_covers(esi=set index, edi=glyph) -> eax 1/0
mark_set_covers:
    cmp esi, [rbx + LB_GDEF_MGSN]
    jae .no
    mov r8, [rbx + LB_GDEF_MGS]
    mov rdx, [rbx + LB_GDEF_END]
    rd32 eax, r8 + 4 + rsi*4
    test eax, eax
    jz .no
    lea rsi, [r8 + rax]
    cmp rsi, rdx
    jae .no
    call cov_get
    cmp eax, -1
    je .no
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; Charge ecx operations; sets LB_FAIL when the budget is exhausted.
charge_ops:
    movsxd rcx, ecx
    sub [rbx + LB_OPS], rcx
    jns .ok
    mov dword [rbx + LB_FAIL], LBE_BUDGET
.ok:
    ret

; layout_reset_ops(rdi=lb)
layout_reset_ops:
    mov eax, [rdi + LB_LEN]
    shl rax, 12
    cmp rax, 65536
    jae .set
    mov eax, 65536
.set:
    mov [rdi + LB_OPS], rax
    ret

; ------------------------------------------------------------ setup --------

; layout_begin(rdi=lb, rsi=face) -> eax 0 / LBE_FONT
layout_begin:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov [rbx + LB_FACE], rsi
    xor eax, eax
    mov [rbx + LB_GDEF], rax
    mov [rbx + LB_GDEF_END], rax
    mov [rbx + LB_GDEF_CLASS], rax
    mov [rbx + LB_GDEF_MAC], rax
    mov [rbx + LB_GDEF_MGS], rax
    mov [rbx + LB_GDEF_MGSN], rax
    mov [rbx + LB_GDEF_IVS], rax
    mov [rbx + LB_GDEF_IVS_LEN], rax
    mov [rbx + LB_HASCLASSES], eax
    mov [rbx + LB_FAIL], eax
    mov [rbx + LB_SCRATCH], eax
    mov [rbx + LB_SERIAL], eax
    mov dword [rbx + LB_RANDOM], 1
    ; GDEF
    mov rdi, [rbx + LB_FACE]
    mov esi, TAG_GDEF
    call font_table
    test rax, rax
    jz .gsub
    cmp rdx, 12
    jb .gsub
    lea r12, [rax + rdx]
    mov [rbx + LB_GDEF], rax
    mov [rbx + LB_GDEF_END], r12
    mov r13, rax
    rd16 ecx, r13
    cmp ecx, 1
    jne .gdef_null
    rd16 ecx, r13 + 4
    test ecx, ecx
    jz .nocls
    lea rax, [r13 + rcx]
    cmp rax, r12
    jae .nocls
    mov [rbx + LB_GDEF_CLASS], rax
    mov dword [rbx + LB_HASCLASSES], 1
.nocls:
    rd16 ecx, r13 + 10
    test ecx, ecx
    jz .nomac
    lea rax, [r13 + rcx]
    cmp rax, r12
    jae .nomac
    mov [rbx + LB_GDEF_MAC], rax
.nomac:
    rd16 ecx, r13 + 2
    cmp ecx, 2
    jb .gsub
    need r13, 14, r12, .gsub
    rd16 ecx, r13 + 12
    test ecx, ecx
    jz .noset
    lea rax, [r13 + rcx]
    need rax, 4, r12, .noset
    rd16 edx, rax
    cmp edx, 1
    jne .noset
    rd16 edx, rax + 2
    lea rcx, [rax + 4 + rdx*4]
    cmp rcx, r12
    ja .noset
    mov [rbx + LB_GDEF_MGS], rax
    mov [rbx + LB_GDEF_MGSN], rdx
.noset:
    rd16 ecx, r13 + 2
    cmp ecx, 3
    jb .gsub
    need r13, 18, r12, .gsub
    rd32 ecx, r13 + 14
    test ecx, ecx
    jz .gsub
    lea rax, [r13 + rcx]
    cmp rax, r12
    jae .gsub
    mov [rbx + LB_GDEF_IVS], rax
    mov rcx, r12
    sub rcx, rax
    mov [rbx + LB_GDEF_IVS_LEN], rcx
    jmp .gsub
.gdef_null:
    xor eax, eax
    mov [rbx + LB_GDEF], rax
.gsub:
    xor r13d, r13d
.tables:
    xor eax, eax
    mov [rbx + LB_TABLE + r13*8], rax
    mov [rbx + LB_TABLE_END + r13*8], rax
    mov rdi, [rbx + LB_FACE]
    mov esi, TAG_GSUB
    test r13d, r13d
    jz .tagok
    mov esi, TAG_GPOS
.tagok:
    call font_table
    test rax, rax
    jz .next
    cmp rdx, 10
    jb .next
    rd16 ecx, rax
    cmp ecx, 1
    jne .next
    lea rcx, [rax + rdx]
    mov [rbx + LB_TABLE + r13*8], rax
    mov [rbx + LB_TABLE_END + r13*8], rcx
.next:
    inc r13d
    cmp r13d, 2
    jb .tables
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret

; Find a record tag in a {tag, off16} record list.  rsi=list, edi=tag,
; rdx=end -> rax record address or 0 (first match, OpenType lists are sorted).
find_tag_record:
    need rsi, 2, rdx, .none
    rd16 ecx, rsi
    lea r8, [rsi + 2]
    lea rax, [rcx + rcx*2]
    lea rax, [r8 + rax*2]
    cmp rax, rdx
    ja .none
.loop:
    test ecx, ecx
    jz .none
    cmp [r8], edi
    je .found
    add r8, 6
    dec ecx
    jmp .loop
.found:
    mov rax, r8
    ret
.none:
    xor eax, eax
    ret

; layout_select(rdi=lb, esi=script tag) -> eax chosen GSUB script tag (0 none)
layout_select:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r14d, esi
    xor r13d, r13d
.table:
    mov dword [rbx + LB_SCRIPT + r13*4], 0
    mov qword [rbx + LB_LANGSYS + r13*8], 0
    mov dword [rbx + LB_REQFEAT + r13*4], LB_NO_FEATURE
    mov dword [rbx + LB_VARIDX + r13*4], -1
    mov r12, [rbx + LB_TABLE + r13*8]
    test r12, r12
    jz .next
    mov r15, [rbx + LB_TABLE_END + r13*8]
    rd16 ecx, r12 + 4
    lea rsi, [r12 + rcx]
    mov edi, r14d
    mov rdx, r15
    push rsi
    call find_tag_record
    pop rsi
    mov edi, r14d
    test rax, rax
    jnz .have
    mov edi, TAG_DFLT
    push rsi
    call find_tag_record
    pop rsi
    test rax, rax
    jnz .have
    mov edi, TAG_dflt
    push rsi
    call find_tag_record
    pop rsi
    test rax, rax
    jnz .have
    mov edi, TAG_latn
    call find_tag_record
    test rax, rax
    jz .vars
.have:
    mov [rbx + LB_SCRIPT + r13*4], edi
    ; Script table: rsi = ScriptList, rax = record
    rd16 ecx, rax + 4
    lea r8, [rsi + rcx]
    test ecx, ecx
    jz .vars
    need r8, 4, r15, .vars
    ; LangSys: 'dflt' record, else defaultLangSys
    push r8
    mov rsi, r8
    add rsi, 2
    mov edi, TAG_dflt
    mov rdx, r15
    call find_tag_record
    pop r8
    test rax, rax
    jz .deflang
    rd16 ecx, rax + 4
    jmp .lang
.deflang:
    rd16 ecx, r8
.lang:
    test ecx, ecx
    jz .vars
    lea rax, [r8 + rcx]
    need rax, 6, r15, .vars
    rd16 edx, rax + 4
    lea rcx, [rax + 6 + rdx*2]
    cmp rcx, r15
    ja .vars
    mov [rbx + LB_LANGSYS + r13*8], rax
    rd16 edx, rax + 2
    mov [rbx + LB_REQFEAT + r13*4], edx
.vars:
    ; FeatureVariations (table version 1.1)
    rd16 ecx, r12 + 2
    test ecx, ecx
    jz .next
    need r12, 14, r15, .next
    rd32 ecx, r12 + 10
    test ecx, ecx
    jz .next
    lea r8, [r12 + rcx]
    need r8, 8, r15, .next
    rd32 r9d, r8 + 4
    lea rax, [r8 + 8 + r9*8]
    cmp rax, r15
    ja .next
    xor r10d, r10d
.vrec:
    cmp r10d, r9d
    jae .next
    rd32 ecx, r8 + 8 + r10*8
    test ecx, ecx
    jz .match
    lea rsi, [r8 + rcx]
    call condition_set_true
    test eax, eax
    jnz .match
    inc r10d
    jmp .vrec
.match:
    mov [rbx + LB_VARIDX + r13*4], r10d
.next:
    inc r13d
    cmp r13d, 2
    jb .table
    mov eax, [rbx + LB_SCRIPT]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; condition_set_true(rsi=ConditionSet) -> eax 1/0.  Condition format 1 only
; (axis range); other formats evaluate false.  Preserves r8-r10.
condition_set_true:
    need rsi, 2, r15, .false
    rd16 ecx, rsi
    lea rax, [rsi + 2 + rcx*4]
    cmp rax, r15
    ja .false
    xor edx, edx
.cond:
    cmp edx, ecx
    jae .true
    rd32 eax, rsi + 2 + rdx*4
    lea rdi, [rsi + rax]
    lea r11, [rdi + 8]
    cmp r11, r15
    ja .false
    movzx eax, word [rdi]
    cmp eax, 0x0100
    jne .false
    rd16 eax, rdi + 2
    xor r11d, r11d
    push rdx
    mov rdx, [rbx + LB_FACE]
    movzx r11d, word [rdx + FONT_NAXES]
    cmp eax, r11d
    mov r11d, 0
    jae .coord
    movsx r11d, word [rdx + FONT_COORDS + rax*2]
.coord:
    pop rdx
    rd16s eax, rdi + 4
    cmp r11d, eax
    jl .false
    rd16s eax, rdi + 6
    cmp r11d, eax
    jg .false
    inc edx
    jmp .cond
.true:
    mov eax, 1
    ret
.false:
    xor eax, eax
    ret

; feature_tag(r13=table, ecx=feature index) -> eax tag or 0, rdx Feature
; table address (after FeatureVariations substitution) or 0.
feature_lookup:
    push r12
    push r15
    mov r12, [rbx + LB_TABLE + r13*8]
    mov r15, [rbx + LB_TABLE_END + r13*8]
    rd16 eax, r12 + 6
    lea r8, [r12 + rax]
    need r8, 2, r15, .none
    rd16 eax, r8
    cmp ecx, eax
    jae .none
    lea r9, [rcx + rcx*2]
    lea r9, [r8 + 2 + r9*2]
    need r9, 6, r15, .none
    mov eax, [r9]
    rd16 edx, r9 + 4
    lea rdx, [r8 + rdx]
    ; substitution?
    mov r10d, [rbx + LB_VARIDX + r13*4]
    cmp r10d, -1
    je .check
    push rax
    rd32 eax, r12 + 10
    lea r8, [r12 + rax]
    rd32 eax, r8 + 12 + r10*8
    test eax, eax
    jz .nosub
    lea r9, [r8 + rax]
    need r9, 6, r15, .nosub
    rd16 r10d, r9 + 4
    lea rax, [r10 + r10*2]
    lea rax, [r9 + 6 + rax*2]
    cmp rax, r15
    ja .nosub
    xor r11d, r11d
.sub:
    cmp r11d, r10d
    jae .nosub
    lea rax, [r11 + r11*2]
    lea rax, [r9 + 6 + rax*2]
    movzx edi, word [rax]
    bswap edi
    shr edi, 16
    cmp edi, ecx
    je .subst
    inc r11d
    jmp .sub
.subst:
    rd32 edx, rax + 2
    lea rdx, [r9 + rdx]
.nosub:
    pop rax
.check:
    need rdx, 4, r15, .none
    rd16 ecx, rdx + 2
    lea r8, [rdx + 4 + rcx*2]
    cmp r8, r15
    ja .none
    pop r15
    pop r12
    ret
.none:
    xor eax, eax
    xor edx, edx
    pop r15
    pop r12
    ret

; langsys_find(r13=table, edi=tag) -> eax feature index or LB_NO_FEATURE;
; the first listed index whose tag matches wins.
langsys_find:
    push r14
    push r12
    mov r14d, edi
    mov r12, [rbx + LB_LANGSYS + r13*8]
    test r12, r12
    jz .none
    rd16 eax, r12 + 4
    xor r9d, r9d
    push rax
.loop:
    cmp r9d, [rsp]
    jae .none_pop
    rd16 ecx, r12 + 6 + r9*2
    push r9
    push rcx
    call feature_lookup
    pop rcx
    pop r9
    cmp eax, r14d
    je .found
    inc r9d
    jmp .loop
.found:
    pop rax
    mov eax, ecx
    pop r12
    pop r14
    ret
.none_pop:
    pop rax
.none:
    mov eax, LB_NO_FEATURE
    pop r12
    pop r14
    ret

; layout_has_feature(rdi=lb, esi=tag) -> eax 1/0
layout_has_feature:
    push rbx
    push r13
    mov rbx, rdi
    xor r13d, r13d
.t:
    mov edi, esi
    push rsi
    call langsys_find
    pop rsi
    cmp eax, LB_NO_FEATURE
    jne .yes
    inc r13d
    cmp r13d, 2
    jb .t
    xor eax, eax
    pop r13
    pop rbx
    ret
.yes:
    mov eax, 1
    pop r13
    pop rbx
    ret

; ------------------------------------------------------------ map compile --

; lookup_count(r13=table) -> eax LookupList count (0 when absent), rdx list
lookup_count:
    mov r8, [rbx + LB_TABLE + r13*8]
    test r8, r8
    jz .zero
    mov r9, [rbx + LB_TABLE_END + r13*8]
    rd16 eax, r8 + 8
    lea rdx, [r8 + rax]
    need rdx, 2, r9, .zero
    rd16 eax, rdx
    lea rcx, [rdx + 2 + rax*2]
    cmp rcx, r9
    ja .zero
    ret
.zero:
    xor eax, eax
    xor edx, edx
    ret

; add_lookups(r13=table, ecx=feature index, r12d=mask, r14d=flags byte:
; bit0 auto_zwnj, bit1 auto_zwj, bit2 random)
add_lookups:
    cmp ecx, LB_NO_FEATURE
    je .done
    call feature_lookup
    test rdx, rdx
    jz .done
    mov rsi, rdx
    call lookup_count
    mov r10d, eax
    rd16 r9d, rsi + 2
    xor r8d, r8d
.loop:
    cmp r8d, r9d
    jae .done
    rd16 eax, rsi + 4 + r8*2
    inc r8d
    cmp eax, r10d
    jae .loop
    mov ecx, [rbx + LB_NLOOK + r13*4]
    cmp ecx, LB_MAX_LOOKUPS
    jae .full
    inc dword [rbx + LB_NLOOK + r13*4]
    mov rdx, r13
    imul rdx, LB_MAX_LOOKUPS * CL_SIZE
    imul ecx, CL_SIZE
    add rdx, rcx
    lea rdx, [rbx + LB_LOOKUPS + rdx]
    mov [rdx + CL_INDEX], eax
    mov [rdx + CL_MASK], r12d
    mov eax, r14d
    and eax, 1
    mov [rdx + CL_ZWNJ], al
    mov eax, r14d
    shr eax, 1
    and eax, 1
    mov [rdx + CL_ZWJ], al
    mov eax, r14d
    shr eax, 2
    and eax, 1
    mov [rdx + CL_RANDOM], al
    jmp .loop
.full:
    mov dword [rbx + LB_FAIL], LBE_BUDGET
.done:
    ret

; tag_key(eax=tag as loaded from the file) -> eax numeric hb_tag_t order
macro tagkey r
{
    bswap r
}

; layout_compile(rdi=lb, rsi=requests, edx=count, ecx=gsub stages,
;                r8d=gpos stages, r9d=is_simple) -> eax 0 / LBE_*
layout_compile:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov rbx, rdi
    mov [rsp + 0], ecx
    mov [rsp + 4], r8d
    mov [rsp + 8], r9d
    cmp edx, LB_MAX_FEATURES
    ja .toomany
    mov [rbx + LB_NFEAT], edx
    ; copy requests
    xor ecx, ecx
    lea rdi, [rbx + LB_FEAT]
.copy:
    cmp ecx, edx
    jae .copied
    mov eax, [rsi + FR_TAG]
    mov [rdi + CF_TAG], eax
    mov eax, [rsi + FR_FLAGS]
    mov [rdi + CF_FLAGS], eax
    mov r8d, [rsi + FR_VALUE]
    mov [rdi + CF_MAX], r8d
    xor r9d, r9d
    test eax, FF_GLOBAL
    cmovnz r9d, r8d
    mov [rdi + CF_DEFAULT], r9d
    mov eax, [rsi + FR_STAGE0]
    mov [rdi + CF_STAGE0], eax
    mov eax, [rsi + FR_STAGE1]
    mov [rdi + CF_STAGE1], eax
    lea eax, [rcx + 1]
    mov [rdi + CF_SEQ], eax
    add rsi, FR_SIZE
    add rdi, CF_SIZE
    inc ecx
    jmp .copy
.copied:
    cmp dword [rsp + 8], 0
    jne .merge
    ; insertion sort by (tag, seq)
    mov r12d, 1
.isort:
    cmp r12d, [rbx + LB_NFEAT]
    jae .merge
    mov r13d, r12d
.ins:
    test r13d, r13d
    jz .insdone
    imul eax, r13d, CF_SIZE
    lea rsi, [rbx + LB_FEAT + rax]
    lea rdi, [rsi - CF_SIZE]
    mov eax, [rdi + CF_TAG]
    tagkey eax
    mov ecx, [rsi + CF_TAG]
    tagkey ecx
    cmp eax, ecx
    jb .insdone
    ja .swap
    mov eax, [rdi + CF_SEQ]
    cmp eax, [rsi + CF_SEQ]
    jbe .insdone
.swap:
    xor ecx, ecx
.sw:
    mov eax, [rsi + rcx]
    mov edx, [rdi + rcx]
    mov [rsi + rcx], edx
    mov [rdi + rcx], eax
    add ecx, 4
    cmp ecx, CF_SIZE
    jb .sw
    dec r13d
    jmp .ins
.insdone:
    inc r12d
    jmp .isort
.merge:
    ; merge duplicates (HarfBuzz hb_ot_map_builder_t::compile)
    mov ecx, [rbx + LB_NFEAT]
    test ecx, ecx
    jz .merged
    xor r12d, r12d          ; j
    mov r13d, 1             ; i
.mloop:
    cmp r13d, [rbx + LB_NFEAT]
    jae .mend
    imul eax, r12d, CF_SIZE
    lea rdi, [rbx + LB_FEAT + rax]
    imul eax, r13d, CF_SIZE
    lea rsi, [rbx + LB_FEAT + rax]
    mov eax, [rsi + CF_TAG]
    cmp eax, [rdi + CF_TAG]
    je .dup
    inc r12d
    imul eax, r12d, CF_SIZE
    lea rdi, [rbx + LB_FEAT + rax]
    xor ecx, ecx
.cp:
    mov eax, [rsi + rcx]
    mov [rdi + rcx], eax
    add ecx, 4
    cmp ecx, CF_SIZE
    jb .cp
    inc r13d
    jmp .mloop
.dup:
    test dword [rsi + CF_FLAGS], FF_GLOBAL
    jz .dup_nonglobal
    or dword [rdi + CF_FLAGS], FF_GLOBAL
    mov eax, [rsi + CF_MAX]
    mov [rdi + CF_MAX], eax
    mov eax, [rsi + CF_DEFAULT]
    mov [rdi + CF_DEFAULT], eax
    jmp .dup_common
.dup_nonglobal:
    and dword [rdi + CF_FLAGS], not FF_GLOBAL
    mov eax, [rsi + CF_MAX]
    cmp eax, [rdi + CF_MAX]
    jbe .dup_common
    mov [rdi + CF_MAX], eax
.dup_common:
    mov eax, [rsi + CF_FLAGS]
    and eax, FF_HAS_FALLBACK
    or [rdi + CF_FLAGS], eax
    mov eax, [rsi + CF_STAGE0]
    cmp eax, [rdi + CF_STAGE0]
    jae .s1
    mov [rdi + CF_STAGE0], eax
.s1:
    mov eax, [rsi + CF_STAGE1]
    cmp eax, [rdi + CF_STAGE1]
    jae .s2
    mov [rdi + CF_STAGE1], eax
.s2:
    inc r13d
    jmp .mloop
.mend:
    inc r12d
    mov [rbx + LB_NFEAT], r12d
.merged:
    ; required features
    mov dword [rsp + 16], 0          ; required stage GSUB
    mov dword [rsp + 20], 0          ; required stage GPOS
    xor r13d, r13d
.req:
    mov dword [rsp + 24 + r13*4], 0  ; required tag
    mov ecx, [rbx + LB_REQFEAT + r13*4]
    cmp ecx, LB_NO_FEATURE
    je .reqn
    call feature_lookup
    mov [rsp + 24 + r13*4], eax
.reqn:
    inc r13d
    cmp r13d, 2
    jb .req
    ; allocate bits
    mov dword [rbx + LB_GLOBALMASK], 0x80000000
    mov ebp, 4                       ; next_bit
    xor r12d, r12d                   ; i
    xor r14d, r14d                   ; kept count
.alloc:
    cmp r12d, [rbx + LB_NFEAT]
    jae .alloc_done
    imul eax, r12d, CF_SIZE
    lea r15, [rbx + LB_FEAT + rax]
    inc r12d
    mov eax, [r15 + CF_MAX]
    test eax, eax
    jz .alloc
    xor ecx, ecx                     ; bits_needed
    test dword [r15 + CF_FLAGS], FF_GLOBAL
    jz .bits
    cmp eax, 1
    je .bitsok
.bits:
    bsr ecx, eax
    inc ecx
    cmp ecx, 8
    jbe .bitsok
    mov ecx, 8
.bitsok:
    lea eax, [rbp + rcx]
    cmp eax, 31
    jae .alloc
    mov [rsp + 32], ecx
    ; find feature indices
    xor r13d, r13d
    mov dword [rsp + 36], 0          ; found
.find:
    mov eax, [r15 + CF_TAG]
    cmp eax, [rsp + 24 + r13*4]
    jne .notreq
    mov eax, [r15 + CF_STAGE0 + r13*4]
    mov [rsp + 16 + r13*4], eax
.notreq:
    mov edi, [r15 + CF_TAG]
    call langsys_find
    mov [r15 + CF_INDEX0 + r13*4], eax
    cmp eax, LB_NO_FEATURE
    je .nf
    mov dword [rsp + 36], 1
.nf:
    inc r13d
    cmp r13d, 2
    jb .find
    cmp dword [rsp + 36], 0
    jne .found
    test dword [r15 + CF_FLAGS], FF_GLOBAL_SEARCH
    jz .nosearch
    xor r13d, r13d
.gs:
    mov edi, [r15 + CF_TAG]
    call table_find_feature
    mov [r15 + CF_INDEX0 + r13*4], eax
    cmp eax, LB_NO_FEATURE
    je .gsn
    mov dword [rsp + 36], 1
.gsn:
    inc r13d
    cmp r13d, 2
    jb .gs
    cmp dword [rsp + 36], 0
    jne .found
.nosearch:
    test dword [r15 + CF_FLAGS], FF_HAS_FALLBACK
    jz .alloc
.found:
    ; keep: compact into slot r14
    imul eax, r14d, CF_SIZE
    lea rdi, [rbx + LB_FEAT + rax]
    inc r14d
    cmp rdi, r15
    je .kept
    xor ecx, ecx
.kc:
    mov eax, [r15 + rcx]
    mov [rdi + rcx], eax
    add ecx, 4
    cmp ecx, CF_SIZE
    jb .kc
.kept:
    mov ecx, [rsp + 32]
    test dword [rdi + CF_FLAGS], FF_GLOBAL
    jz .ownbits
    cmp dword [rdi + CF_MAX], 1
    jne .ownbits
    mov dword [rdi + CF_SHIFT], 31
    mov dword [rdi + CF_MASK], 0x80000000
    jmp .masked
.ownbits:
    mov [rdi + CF_SHIFT], ebp
    mov eax, 1
    lea edx, [rbp + rcx]
    mov r8d, eax
    mov r9d, ecx
    mov ecx, edx
    shl eax, cl
    mov ecx, ebp
    shl r8d, cl
    sub eax, r8d
    mov [rdi + CF_MASK], eax
    add ebp, r9d
    mov edx, [rdi + CF_DEFAULT]
    shl edx, cl
    and edx, eax
    or [rbx + LB_GLOBALMASK], edx
.masked:
    mov ecx, [rdi + CF_SHIFT]
    mov eax, 1
    shl eax, cl
    and eax, [rdi + CF_MASK]
    mov [rdi + CF_ONEMASK], eax
    xor eax, eax
    cmp dword [rsp + 36], 0
    sete al
    mov [rdi + CF_NEEDFB], eax
    jmp .alloc
.alloc_done:
    mov [rbx + LB_NFEAT], r14d
    ; collect lookups per table and stage
    xor r13d, r13d
.ltable:
    mov dword [rbx + LB_NLOOK + r13*4], 0
    mov ebp, [rsp + r13*4]            ; stages before the final pause
    xor r12d, r12d
    mov dword [rsp + 32], 0           ; stage
.lstage:
    mov eax, [rsp + 32]
    cmp eax, ebp
    ja .lnext
    mov r15d, [rbx + LB_NLOOK + r13*4] ; stage start
    cmp eax, [rsp + 16 + r13*4]
    jne .noreqadd
    mov ecx, [rbx + LB_REQFEAT + r13*4]
    mov r12d, 0x80000000
    mov r14d, 3
    call add_lookups
.noreqadd:
    xor eax, eax
    mov [rsp + 36], eax
.lfeat:
    mov eax, [rsp + 36]
    cmp eax, [rbx + LB_NFEAT]
    jae .lsort
    imul eax, CF_SIZE
    lea rsi, [rbx + LB_FEAT + rax]
    inc dword [rsp + 36]
    mov eax, [rsi + CF_STAGE0 + r13*4]
    cmp eax, [rsp + 32]
    jne .lfeat
    mov ecx, [rsi + CF_INDEX0 + r13*4]
    mov r12d, [rsi + CF_MASK]
    xor r14d, r14d
    test dword [rsi + CF_FLAGS], FF_MANUAL_ZWNJ
    jnz .z1
    or r14d, 1
.z1:
    test dword [rsi + CF_FLAGS], FF_MANUAL_ZWJ
    jnz .z2
    or r14d, 2
.z2:
    test dword [rsi + CF_FLAGS], FF_RANDOM
    jz .z3
    or r14d, 4
.z3:
    call add_lookups
    jmp .lfeat
.lsort:
    ; insertion sort [r15, NLOOK) by index, then merge equal indices
    mov rdx, r13
    imul rdx, LB_MAX_LOOKUPS * CL_SIZE
    lea r14, [rbx + LB_LOOKUPS + rdx]
    mov r12d, [rbx + LB_NLOOK + r13*4]
    lea r8d, [r15 + 1]
.ls:
    cmp r8d, r12d
    jae .lmerge
    mov r9d, r8d
.lsi:
    cmp r9d, r15d
    jbe .lsn
    imul eax, r9d, CL_SIZE
    lea rsi, [r14 + rax]
    mov eax, [rsi - CL_SIZE + CL_INDEX]
    cmp eax, [rsi + CL_INDEX]
    jbe .lsn
    mov rax, [rsi]
    mov rcx, [rsi - CL_SIZE]
    mov [rsi], rcx
    mov [rsi - CL_SIZE], rax
    mov eax, [rsi + 8]
    mov ecx, [rsi - CL_SIZE + 8]
    mov [rsi + 8], ecx
    mov [rsi - CL_SIZE + 8], eax
    dec r9d
    jmp .lsi
.lsn:
    inc r8d
    jmp .ls
.lmerge:
    lea eax, [r15 + 1]
    cmp eax, r12d
    jae .lstagedone
    mov r9d, r15d                     ; j
    lea r8d, [r15 + 1]                ; i
.lm:
    cmp r8d, r12d
    jae .lmend
    imul eax, r9d, CL_SIZE
    lea rdi, [r14 + rax]
    imul eax, r8d, CL_SIZE
    lea rsi, [r14 + rax]
    mov eax, [rsi + CL_INDEX]
    cmp eax, [rdi + CL_INDEX]
    je .lmdup
    inc r9d
    add rdi, CL_SIZE
    mov rax, [rsi]
    mov [rdi], rax
    mov eax, [rsi + 8]
    mov [rdi + 8], eax
    inc r8d
    jmp .lm
.lmdup:
    mov eax, [rsi + CL_MASK]
    or [rdi + CL_MASK], eax
    mov al, [rsi + CL_ZWNJ]
    and [rdi + CL_ZWNJ], al
    mov al, [rsi + CL_ZWJ]
    and [rdi + CL_ZWJ], al
    inc r8d
    jmp .lm
.lmend:
    inc r9d
    mov [rbx + LB_NLOOK + r13*4], r9d
.lstagedone:
    inc dword [rsp + 32]
    jmp .lstage
.lnext:
    inc r13d
    cmp r13d, 2
    jb .ltable
    mov eax, [rbx + LB_FAIL]
    jmp .out
.toomany:
    mov eax, LBE_BUDGET
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; table_find_feature(r13=table, edi=tag) -> eax first FeatureList index with
; the tag (any script), or LB_NO_FEATURE.
table_find_feature:
    mov r8, [rbx + LB_TABLE + r13*8]
    test r8, r8
    jz .none
    mov r9, [rbx + LB_TABLE_END + r13*8]
    rd16 eax, r8 + 6
    lea rsi, [r8 + rax]
    mov rdx, r9
    call find_tag_record
    test rax, rax
    jz .none
    sub rax, rsi
    sub rax, 2
    xor edx, edx
    mov ecx, 6
    div ecx
    ret
.none:
    mov eax, LB_NO_FEATURE
    ret

; layout_feature(rdi=lb, esi=tag) -> eax mask, edx 1-mask, ecx needs_fallback
; (all 0 when the feature was not kept).
layout_feature:
    xor ecx, ecx
    lea r8, [rdi + LB_FEAT]
.l:
    cmp ecx, [rdi + LB_NFEAT]
    jae .none
    cmp [r8 + CF_TAG], esi
    je .f
    add r8, CF_SIZE
    inc ecx
    jmp .l
.f:
    mov eax, [r8 + CF_MASK]
    mov edx, [r8 + CF_ONEMASK]
    mov ecx, [r8 + CF_NEEDFB]
    ret
.none:
    xor eax, eax
    xor edx, edx
    xor ecx, ecx
    ret

; ------------------------------------------------------------ buffer -------

set_budget_fail:
    mov dword [rbx + LB_FAIL], LBE_BUDGET
    ret

; next_glyph: copy info[idx] to output (when outputting) and advance.  An
; aliased output at out_len == idx already holds the glyph.
buf_next_glyph:
    mov ecx, [rbx + LB_IDX]
    cmp dword [rbx + LB_HAVEOUT], 0
    je .adv
    mov edx, [rbx + LB_OUTLEN]
    cmp edx, [rbx + LB_CAP]
    jae .full
    cmp edx, ecx
    jne .copy
    mov rax, [rbx + LB_OUT]
    cmp rax, [rbx + LB_INFO]
    je .kept
.copy:
    info_at rsi, rcx
    out_at rdi, rdx
    copy32 rdi, rsi
.kept:
    inc dword [rbx + LB_OUTLEN]
.adv:
    inc dword [rbx + LB_IDX]
    ret
.full:
    call set_budget_fail
    jmp .adv

; next_glyphs(ecx=n)
buf_next_glyphs:
    test ecx, ecx
    jz .done
    push r12
    mov r12d, ecx
.l:
    call buf_next_glyph
    dec r12d
    jnz .l
    pop r12
.done:
    ret

; replace_glyph(edi=glyph): cur -> output with new glyph id
buf_replace_glyph:
    mov edx, [rbx + LB_OUTLEN]
    cmp edx, [rbx + LB_CAP]
    jae .full
    mov ecx, [rbx + LB_IDX]
    info_at rsi, rcx
    out_at r8, rdx
    copy32 r8, rsi
    mov [r8 + LI_CP], edi
    inc dword [rbx + LB_OUTLEN]
    inc dword [rbx + LB_IDX]
    ret
.full:
    call set_budget_fail
    inc dword [rbx + LB_IDX]
    ret

; make_room(ecx=num_in, edx=num_out) (HarfBuzz make_room_for): an aliased
; output that would overtake the unread input (out_len + num_out > idx +
; num_in) moves to LB_SPARE with one block copy of its out_len glyphs.
; Preserves rdi.
buf_make_room:
    mov rax, [rbx + LB_OUT]
    cmp rax, [rbx + LB_INFO]
    jne .ret
    add edx, [rbx + LB_OUTLEN]
    add ecx, [rbx + LB_IDX]
    cmp edx, ecx
    jbe .ret
    mov r8, rdi
    mov rsi, rax
    mov rdi, [rbx + LB_SPARE]
    mov [rbx + LB_OUT], rdi
    mov ecx, [rbx + LB_OUTLEN]
    shl rcx, LI_SHIFT
    rep movsb
    mov rdi, r8
.ret:
    ret

; output_glyph(edi=glyph): copy of cur (or the previous glyph at the end)
buf_output_glyph:
    mov edx, [rbx + LB_OUTLEN]
    cmp edx, [rbx + LB_CAP]
    jae set_budget_fail
    xor ecx, ecx
    mov edx, 1
    call buf_make_room
    mov edx, [rbx + LB_OUTLEN]
    mov ecx, [rbx + LB_IDX]
    cmp ecx, [rbx + LB_LEN]
    jb .cur
    dec ecx
.cur:
    info_at rsi, rcx
    out_at r8, rdx
    copy32 r8, rsi
    mov [r8 + LI_CP], edi
    inc dword [rbx + LB_OUTLEN]
    ret

; merge_clusters(esi=start, edi=end) over the input array (HarfBuzz
; merge_clusters_impl, monotone cluster level).
buf_merge_clusters:
    mov eax, edi
    sub eax, esi
    cmp eax, 2
    jb .ret
    push r12
    push r13
    mov r12d, esi
    mov r13d, edi
    mov r8, [rbx + LB_INFO]
    ; cluster = min over [start, end)
    info_at r9, r12
    mov eax, [r9 + LI_CLUSTER]
    lea ecx, [r12 + 1]
.min:
    cmp ecx, r13d
    jae .mind
    info_at r9, rcx
    cmp [r9 + LI_CLUSTER], eax
    jae .mn
    mov eax, [r9 + LI_CLUSTER]
.mn:
    inc ecx
    jmp .min
.mind:
    cmp dword [rbx + LB_FAIL], 0
    jne .set
    ; extend end
    lea ecx, [r13 - 1]
    info_at r9, rcx
    cmp eax, [r9 + LI_CLUSTER]
    je .ext_start
.ee:
    cmp r13d, [rbx + LB_LEN]
    jae .ext_start
    lea ecx, [r13 - 1]
    info_at r9, rcx
    mov edx, [r9 + LI_CLUSTER]
    cmp edx, [r9 + LI_SIZE + LI_CLUSTER]
    jne .ext_start
    inc r13d
    jmp .ee
.ext_start:
    info_at r9, r12
    cmp eax, [r9 + LI_CLUSTER]
    je .outbuf
.es:
    cmp [rbx + LB_IDX], r12d
    jae .outbuf
    info_at r9, r12
    mov edx, [r9 + LI_CLUSTER]
    cmp edx, [r9 - LI_SIZE + LI_CLUSTER]
    jne .outbuf
    dec r12d
    jmp .es
.outbuf:
    cmp [rbx + LB_IDX], r12d
    jne .set
    info_at r9, r12
    mov edx, [r9 + LI_CLUSTER]
    cmp edx, eax
    je .set
    cmp dword [rbx + LB_HAVEOUT], 0
    je .set
    mov ecx, [rbx + LB_OUTLEN]
    xor r10d, r10d
.ob:
    test ecx, ecx
    jz .obd
    lea r11d, [rcx - 1]
    out_at r9, r11
    cmp [r9 + LI_CLUSTER], edx
    jne .obd
    mov [r9 + LI_CLUSTER], eax
    inc r10d
    dec ecx
    jmp .ob
.obd:
    push rax
    mov ecx, r10d
    call charge_ops
    pop rax
.set:
    push rax
    mov ecx, r13d
    sub ecx, r12d
    call charge_ops
    pop rax
    mov ecx, r12d
.st:
    cmp ecx, r13d
    jae .done
    info_at r9, rcx
    mov [r9 + LI_CLUSTER], eax
    inc ecx
    jmp .st
.done:
    pop r13
    pop r12
.ret:
    ret

; merge_out_clusters(esi=start, edi=end) over the output array.
buf_merge_out_clusters:
    mov eax, edi
    sub eax, esi
    cmp eax, 2
    jb .ret
    push r12
    push r13
    mov r12d, esi
    mov r13d, edi
    out_at r9, r12
    mov eax, [r9 + LI_CLUSTER]
    lea ecx, [r12 + 1]
.min:
    cmp ecx, r13d
    jae .mind
    out_at r9, rcx
    cmp [r9 + LI_CLUSTER], eax
    jae .mn
    mov eax, [r9 + LI_CLUSTER]
.mn:
    inc ecx
    jmp .min
.mind:
    cmp dword [rbx + LB_FAIL], 0
    jne .set
    out_at r9, r12
    cmp eax, [r9 + LI_CLUSTER]
    je .ee0
.es:
    test r12d, r12d
    jz .ee0
    out_at r9, r12
    mov edx, [r9 + LI_CLUSTER]
    cmp edx, [r9 - LI_SIZE + LI_CLUSTER]
    jne .ee0
    dec r12d
    jmp .es
.ee0:
    lea ecx, [r13 - 1]
    out_at r9, rcx
    cmp eax, [r9 + LI_CLUSTER]
    je .inbuf
.ee:
    cmp r13d, [rbx + LB_OUTLEN]
    jae .inbuf
    lea ecx, [r13 - 1]
    out_at r9, rcx
    mov edx, [r9 + LI_CLUSTER]
    cmp edx, [r9 + LI_SIZE + LI_CLUSTER]
    jne .inbuf
    inc r13d
    jmp .ee
.inbuf:
    cmp r13d, [rbx + LB_OUTLEN]
    jne .set
    lea ecx, [r13 - 1]
    out_at r9, rcx
    mov edx, [r9 + LI_CLUSTER]
    cmp edx, eax
    je .set
    mov ecx, [rbx + LB_IDX]
    xor r10d, r10d
.ib:
    cmp ecx, [rbx + LB_LEN]
    jae .ibd
    info_at r9, rcx
    cmp [r9 + LI_CLUSTER], edx
    jne .ibd
    mov [r9 + LI_CLUSTER], eax
    inc r10d
    inc ecx
    jmp .ib
.ibd:
    push rax
    mov ecx, r10d
    call charge_ops
    pop rax
.set:
    push rax
    mov ecx, r13d
    sub ecx, r12d
    call charge_ops
    pop rax
    mov ecx, r12d
.st:
    cmp ecx, r13d
    jae .done
    out_at r9, rcx
    mov [r9 + LI_CLUSTER], eax
    inc ecx
    jmp .st
.done:
    pop r13
    pop r12
.ret:
    ret

; delete_glyph: drop cur, merging its cluster (HarfBuzz delete_glyph).
buf_delete_glyph:
    mov ecx, [rbx + LB_IDX]
    info_at rsi, rcx
    mov eax, [rsi + LI_CLUSTER]
    lea edx, [rcx + 1]
    cmp edx, [rbx + LB_LEN]
    jae .c2
    cmp eax, [rsi + LI_SIZE + LI_CLUSTER]
    je .skip
.c2:
    mov edx, [rbx + LB_OUTLEN]
    test edx, edx
    jz .fwd
    dec edx
    out_at rdi, rdx
    mov r8d, [rdi + LI_CLUSTER]
    cmp eax, r8d
    je .skip
    jae .skip
    cmp dword [rbx + LB_FAIL], 0
    jne .skip
    mov ecx, [rbx + LB_OUTLEN]
    xor r10d, r10d
.bk:
    test ecx, ecx
    jz .bkd
    lea r11d, [rcx - 1]
    out_at rdi, r11
    cmp [rdi + LI_CLUSTER], r8d
    jne .bkd
    mov [rdi + LI_CLUSTER], eax
    inc r10d
    dec ecx
    jmp .bk
.bkd:
    mov ecx, r10d
    call charge_ops
    jmp .skip
.fwd:
    mov ecx, [rbx + LB_IDX]
    lea edx, [rcx + 1]
    cmp edx, [rbx + LB_LEN]
    jae .skip
    mov esi, ecx
    lea edi, [rcx + 2]
    call buf_merge_clusters
.skip:
    inc dword [rbx + LB_IDX]
    ret

buf_clear_output:
    mov dword [rbx + LB_HAVEOUT], 1
    mov dword [rbx + LB_IDX], 0
    mov dword [rbx + LB_OUTLEN], 0
    mov rax, [rbx + LB_INFO]
    mov [rbx + LB_OUT], rax
    ret

; sync (HarfBuzz hb_buffer_t::sync): the unread input info[idx, len) is
; appended to the output with one block copy (a forward move within the
; array when aliased; nothing when the output already ends at idx), then
; the output becomes the input.
buf_sync:
    mov ecx, [rbx + LB_LEN]
    sub ecx, [rbx + LB_IDX]
    mov edx, [rbx + LB_OUTLEN]
    lea eax, [rdx + rcx]
    cmp eax, [rbx + LB_CAP]
    jbe .fits
    call set_budget_fail
    mov ecx, [rbx + LB_CAP]
    sub ecx, [rbx + LB_OUTLEN]
.fits:
    mov rax, [rbx + LB_OUT]
    cmp rax, [rbx + LB_INFO]
    jne .copy
    cmp edx, [rbx + LB_IDX]
    je .appended
.copy:
    add [rbx + LB_OUTLEN], ecx
    mov eax, [rbx + LB_IDX]
    info_at rsi, rax
    out_at rdi, rdx
    shl rcx, LI_SHIFT
    rep movsb                        ; dst <= src when aliased: forward-safe
    jmp .swap
.appended:
    add [rbx + LB_OUTLEN], ecx
.swap:
    mov rax, [rbx + LB_OUT]
    mov rcx, [rbx + LB_INFO]
    cmp rax, rcx
    je .same
    mov [rbx + LB_INFO], rax
    mov [rbx + LB_SPARE], rcx
.same:
    mov eax, [rbx + LB_OUTLEN]
    mov [rbx + LB_LEN], eax
    xor eax, eax
    mov [rbx + LB_HAVEOUT], eax
    mov [rbx + LB_OUTLEN], eax
    mov [rbx + LB_IDX], eax
    ret

; move_to(edi=i) -> eax 1 ok / 0 failed (HarfBuzz hb_buffer_t::move_to)
buf_move_to:
    cmp dword [rbx + LB_HAVEOUT], 0
    jne .out
    mov [rbx + LB_IDX], edi
    mov eax, 1
    ret
.out:
    cmp dword [rbx + LB_FAIL], 0
    jne .fail
    push r12
    push r13
    mov r12d, edi
    mov eax, [rbx + LB_OUTLEN]
    cmp eax, r12d
    je .ok
    ja .rewind
    mov r13d, r12d
    sub r13d, eax                    ; count
    lea ecx, [rax + r13]
    cmp ecx, [rbx + LB_CAP]
    ja .budget
    mov ecx, r13d
    call charge_ops
    cmp dword [rbx + LB_FAIL], 0
    jne .failp
.fw:
    mov ecx, [rbx + LB_IDX]
    mov edx, [rbx + LB_OUTLEN]
    info_at rsi, rcx
    out_at rdi, rdx
    copy32 rdi, rsi
    inc dword [rbx + LB_IDX]
    inc dword [rbx + LB_OUTLEN]
    dec r13d
    jnz .fw
    jmp .ok
.rewind:
    mov r13d, eax
    sub r13d, r12d                   ; count
    mov eax, [rbx + LB_IDX]
    cmp eax, r13d
    jae .noshift
    mov ecx, r13d
    sub ecx, eax
    call buf_shift_forward
    cmp dword [rbx + LB_FAIL], 0
    jne .failp
.noshift:
    mov ecx, r13d
    call charge_ops
    cmp dword [rbx + LB_FAIL], 0
    jne .failp
    sub [rbx + LB_IDX], r13d
    sub [rbx + LB_OUTLEN], r13d
    ; out[out_len, +count) -> info[idx, +count), last glyph first: with an
    ; aliased output the destination is at or above the source (memmove).
    mov r8d, r13d
.rw:
    test r8d, r8d
    jz .ok
    dec r8d
    mov ecx, [rbx + LB_OUTLEN]
    add ecx, r8d
    mov edx, [rbx + LB_IDX]
    add edx, r8d
    out_at rsi, rcx
    info_at rdi, rdx
    copy32 rdi, rsi
    jmp .rw
.ok:
    mov eax, 1
    pop r13
    pop r12
    ret
.budget:
    call set_budget_fail
.failp:
    pop r13
    pop r12
.fail:
    xor eax, eax
    ret

; shift_forward(ecx=count): open count slots at idx in the input array.
buf_shift_forward:
    mov eax, [rbx + LB_LEN]
    add eax, ecx
    cmp eax, [rbx + LB_CAP]
    ja set_budget_fail
    mov r8d, ecx
    mov edx, [rbx + LB_LEN]
.mv:
    cmp edx, [rbx + LB_IDX]
    jbe .moved
    dec edx
    info_at rsi, rdx
    lea ecx, [rdx + r8]
    info_at rdi, rcx
    copy32 rdi, rsi
    jmp .mv
.moved:
    mov eax, [rbx + LB_IDX]
    add eax, r8d
    mov edx, [rbx + LB_LEN]
.zero:
    cmp edx, eax
    jae .zd
    info_at rdi, rdx
    pxor xmm0, xmm0
    movdqu [rdi], xmm0
    movdqu [rdi + 16], xmm0
    inc edx
    jmp .zero
.zd:
    add [rbx + LB_LEN], r8d
    add [rbx + LB_IDX], r8d
    ret

; set_glyph_class(edi=new glyph, esi=class guess, edx=bit0 ligature,
; bit1 component) on info[idx] (HarfBuzz _set_glyph_class)
set_glyph_class:
    push r12
    mov ecx, [rbx + LB_IDX]
    info_at r12, rcx
    movzx eax, word [r12 + LI_GPROPS]
    or eax, GP_SUBSTITUTED
    test edx, 1
    jz .nl
    or eax, GP_LIGATED
    and eax, not GP_MULTIPLIED
.nl:
    test edx, 2
    jz .nc
    or eax, GP_MULTIPLIED
.nc:
    cmp dword [rbx + LB_HASCLASSES], 0
    je .noclass
    and eax, GP_PRESERVE
    push rax
    call gdef_props
    pop rcx
    or eax, ecx
    jmp .store
.noclass:
    test esi, esi
    jz .store
    and eax, GP_PRESERVE
    or eax, esi
.store:
    mov [r12 + LI_GPROPS], ax
    pop r12
    ret

; ------------------------------------------------------------ iterator -----

; check_glyph_property(rsi=info, ecx=match props) -> eax 1/0
check_glyph_property:
    movzx eax, word [rsi + LI_GPROPS]
    mov edx, eax
    and edx, ecx
    test edx, LF_IGNORE_FLAGS
    jnz .no
    test eax, GP_MARK
    jz .yes
    test ecx, LF_USE_MFS
    jz .mat
    push rsi
    mov edi, [rsi + LI_CP]
    mov esi, ecx
    shr esi, 16
    call mark_set_covers
    pop rsi
    ret
.mat:
    test ecx, LF_MAT
    jz .yes
    and ecx, LF_MAT
    and eax, LF_MAT
    cmp eax, ecx
    jne .no
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; it_init(r12=iterator, esi=context_match)
it_init:
    mov eax, [rbx + LB_LPROPS]
    mov [r12 + IT_PROPS], eax
    mov ecx, [rbx + LB_TINDEX]
    xor eax, eax
    cmp ecx, 1
    sete al
    mov [r12 + IT_IGNHID], al
    test esi, esi
    jz .zwnj
    or al, [rbx + LB_AZWNJ]
.zwnj:
    mov [r12 + IT_IGNZWNJ], al
    mov al, 1
    test esi, esi
    jnz .zwj
    mov al, [rbx + LB_AZWJ]
.zwj:
    mov [r12 + IT_IGNZWJ], al
    mov eax, -1
    test esi, esi
    jnz .mask
    mov eax, [rbx + LB_LMASK]
.mask:
    mov [r12 + IT_MASK], eax
    mov byte [r12 + IT_MFUNC], 0
    mov qword [r12 + IT_GDATA], 0
    mov qword [r12 + IT_MDATA], 0
    mov eax, [rbx + LB_LEN]
    mov [r12 + IT_END], eax
    ret

init_iters:
    push r12
    lea r12, [rbx + LB_ITIN]
    xor esi, esi
    call it_init
    lea r12, [rbx + LB_ITCTX]
    mov esi, 1
    call it_init
    pop r12
    ret

; it_may_skip(r12, rsi=info) -> eax 0 NO, 1 YES, 2 MAYBE
it_may_skip:
    mov ecx, [r12 + IT_PROPS]
    push rsi
    call check_glyph_property
    pop rsi
    test eax, eax
    jz .yes
    movzx eax, word [rsi + LI_UPROPS]
    test eax, UP_IGNORABLE
    jz .no
    test word [rsi + LI_GPROPS], GP_SUBSTITUTED
    jnz .no
    mov ecx, eax
    and ecx, UP_GC
    cmp ecx, GC_CF
    jne .fmtno
    cmp byte [r12 + IT_IGNZWNJ], 0
    jne .z1
    test eax, UP_ZWNJ
    jnz .no
.z1:
    cmp byte [r12 + IT_IGNZWJ], 0
    jne .fmtno
    test eax, UP_ZWJ
    jnz .no
.fmtno:
    cmp byte [r12 + IT_IGNHID], 0
    jne .maybe
    test eax, UP_HIDDEN
    jnz .no
.maybe:
    mov eax, 2
    ret
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; it_match(r12, rsi=info) -> eax 0 MATCH, 1 NOT_MATCH, 2 SKIP
it_match:
    push r13
    push r14
    mov r14, rsi
    call it_may_skip
    cmp eax, 1
    je .skip
    mov r13d, eax                   ; skip result
    mov eax, [r14 + LI_MASK]
    test eax, [r12 + IT_MASK]
    jz .mno
    movzx eax, byte [r12 + IT_MFUNC]
    test eax, eax
    jz .mmaybe
    xor edi, edi
    mov rcx, [r12 + IT_GDATA]
    test rcx, rcx
    jz .val
    rd16 edi, rcx
.val:
    cmp eax, 1
    je .glyph
    cmp eax, 2
    je .class
    ; coverage at mdata + value
    mov rsi, [r12 + IT_MDATA]
    add rsi, rdi
    mov edi, [r14 + LI_CP]
    mov rdx, r15
    call cov_get
    cmp eax, -1
    je .mno
    jmp .myes
.class:
    push rdi
    mov rsi, [r12 + IT_MDATA]
    mov edi, [r14 + LI_CP]
    mov rdx, r15
    call class_get
    pop rdi
    cmp eax, edi
    jne .mno
    jmp .myes
.glyph:
    cmp [r14 + LI_CP], edi
    jne .mno
.myes:
    xor eax, eax
    jmp .out
.mmaybe:
    test r13d, r13d
    jz .myes
    jmp .skip
.mno:
    test r13d, r13d
    jnz .skip
    mov eax, 1
    jmp .out
.skip:
    mov eax, 2
.out:
    pop r14
    pop r13
    ret

; it_next(r12) -> eax 1 matched at IT_IDX / 0
it_next:
.loop:
    mov eax, [r12 + IT_IDX]
    mov ecx, [r12 + IT_END]
    dec ecx
    cmp eax, ecx
    jge .no
    inc eax
    mov [r12 + IT_IDX], eax
    info_at rsi, rax
    call it_match
    test eax, eax
    jz .yes
    cmp eax, 1
    je .no
    jmp .loop
.yes:
    mov rax, [r12 + IT_GDATA]
    test rax, rax
    jz .ret1
    add qword [r12 + IT_GDATA], 2
.ret1:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; it_prev(r12) -> eax 1 matched at IT_IDX (backtrack array) / 0
it_prev:
.loop:
    mov eax, [r12 + IT_IDX]
    test eax, eax
    jz .no
    dec eax
    mov [r12 + IT_IDX], eax
    shl rax, LI_SHIFT
    mov rsi, [rbx + LB_INFO]
    cmp dword [rbx + LB_HAVEOUT], 0
    je .arr
    mov rsi, [rbx + LB_OUT]
.arr:
    add rsi, rax
    call it_match
    test eax, eax
    jz .yes
    cmp eax, 1
    je .no
    jmp .loop
.yes:
    mov rax, [r12 + IT_GDATA]
    test rax, rax
    jz .ret1
    add qword [r12 + IT_GDATA], 2
.ret1:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; layout_glyph_props(rdi=lb)
layout_glyph_props:
    push rbx
    push r12
    mov rbx, rdi
    xor r12d, r12d
.l:
    cmp r12d, [rbx + LB_LEN]
    jae .d
    info_at rax, r12
    push rax
    mov edi, [rax + LI_CP]
    call gdef_props
    pop rcx
    mov [rcx + LI_GPROPS], ax
    mov byte [rcx + LI_LIGPROPS], 0
    inc r12d
    jmp .l
.d:
    pop r12
    pop rbx
    ret

; ------------------------------------------------------------ lookups ------

; lookup_ptr(ecx=index) -> rax Lookup table (header + offsets validated) or 0
lookup_ptr:
    mov r8, [rbx + LB_TBASE]
    rd16 eax, r8 + 8
    lea r9, [r8 + rax]
    need r9, 2, r15, .none
    rd16 eax, r9
    cmp ecx, eax
    jae .none
    rd16 eax, r9 + 2 + rcx*2
    lea rax, [r9 + rax]
    need rax, 6, r15, .none
    rd16 edx, rax + 4
    lea r10, [rax + 6 + rdx*2]
    cmp r10, r15
    ja .none
    rd16 edx, rax + 2
    test edx, LF_USE_MFS
    jz .ok
    need r10, 2, r15, .none
.ok:
    ret
.none:
    xor eax, eax
    ret

; lookup_props(rax=lookup) -> eax props with the mark filtering set in the
; high half, UseMarkFilteringSet cleared when the set does not exist.
lookup_props:
    rd16 ecx, rax + 2
    test ecx, LF_USE_MFS
    jz .done
    rd16 edx, rax + 4
    rd16 edx, rax + 6 + rdx*2
    cmp edx, [rbx + LB_GDEF_MGSN]
    jae .clear
    shl edx, 16
    or ecx, edx
    jmp .done
.clear:
    and ecx, not LF_USE_MFS
.done:
    mov eax, ecx
    ret

; lookup_type(rax=lookup) -> ecx effective type (extension resolved through
; its first subtable; used only to detect reverse chaining).
lookup_is_reverse:
    cmp dword [rbx + LB_TINDEX], 0
    jne .no
    rd16 ecx, rax
    cmp ecx, 8
    je .yes
    cmp ecx, 7
    jne .no
    rd16 edx, rax + 4
    test edx, edx
    jz .no
    rd16 edx, rax + 6
    lea rdx, [rax + rdx]
    need rdx, 8, r15, .no
    rd16 ecx, rdx + 2
    cmp ecx, 8
    jne .no
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; apply_subtables(rsi=lookup) -> eax 1 if a subtable applied at idx
apply_subtables:
    push r12
    push r13
    push r14
    mov r12, rsi
    rd16 r13d, r12                   ; type
    rd16 eax, r12 + 4
    mov r14d, eax                    ; count
    xor eax, eax
    push rax                         ; subtable index
.st:
    mov ecx, [rsp]
    cmp ecx, r14d
    jae .none
    inc dword [rsp]
    rd16 eax, r12 + 6 + rcx*2
    lea rsi, [r12 + rax]
    mov edx, r13d
    ; extension?
    mov ecx, 7
    cmp dword [rbx + LB_TINDEX], 0
    je .ext
    mov ecx, 9
.ext:
    cmp edx, ecx
    jne .dispatch
    need rsi, 8, r15, .st
    rd16 eax, rsi
    cmp eax, 1
    jne .st
    rd16 edx, rsi + 2
    cmp edx, ecx
    je .st
    rd32 eax, rsi + 4
    add rsi, rax
    cmp rsi, r15
    jae .st
.dispatch:
    need rsi, 2, r15, .st
    cmp dword [rbx + LB_TINDEX], 0
    jne .gpos
    cmp edx, 8
    ja .st
    lea rax, [gsub_handlers]
    jmp .call
.gpos:
    cmp edx, 8
    ja .st
    lea rax, [gpos_handlers]
.call:
    mov rax, [rax + rdx*8]
    test rax, rax
    jz .st
    call rax
    test eax, eax
    jz .st
    pop rcx
    mov eax, 1
    jmp .out
.none:
    pop rcx
    xor eax, eax
.out:
    pop r14
    pop r13
    pop r12
    ret

; recurse(ecx=lookup index) -> eax (HarfBuzz hb_ot_apply_context_t::recurse)
recurse:
    cmp dword [rbx + LB_NEST], 0
    je .fail
    push rcx
    mov ecx, 1
    call charge_ops
    pop rcx
    cmp dword [rbx + LB_FAIL], 0
    jne .zero
    push r12
    push r13
    mov r13d, [rbx + LB_LPROPS]
    dec dword [rbx + LB_NEST]
    inc dword [rbx + LB_DEPTH]
    call lookup_ptr
    xor r12d, r12d
    test rax, rax
    jz .restore
    push rax
    call lookup_props
    mov [rbx + LB_LPROPS], eax
    call init_iters
    pop rsi
    call apply_subtables
    mov r12d, eax
.restore:
    mov [rbx + LB_LPROPS], r13d
    call init_iters
    inc dword [rbx + LB_NEST]
    dec dword [rbx + LB_DEPTH]
    mov eax, r12d
    pop r13
    pop r12
    ret
.fail:
    call set_budget_fail
.zero:
    xor eax, eax
    ret

; rax = address of the current depth's match position array
macro match_array r
{
    movsxd r, dword [rbx + LB_DEPTH]
    shl r, 8
    lea r, [rbx + LB_MATCH + r]
}

; apply_string(ecx=lookup index): run one lookup over the whole buffer.
apply_string:
    cmp dword [rbx + LB_LEN], 0
    je .ret
    cmp dword [rbx + LB_LMASK], 0
    je .ret
    push r12
    push r13
    call lookup_ptr
    test rax, rax
    jz .done
    mov r12, rax
    call lookup_props
    mov [rbx + LB_LPROPS], eax
    call init_iters
    mov rax, r12
    call lookup_is_reverse
    test eax, eax
    jnz .reverse
    cmp dword [rbx + LB_TINDEX], 0
    jne .fwd
    call buf_clear_output
.fwd:
    mov dword [rbx + LB_IDX], 0
.floop:
    cmp dword [rbx + LB_FAIL], 0
    jne .fend
    mov r13d, [rbx + LB_IDX]
.scan:
    cmp r13d, [rbx + LB_LEN]
    jae .scanned
    info_at rsi, r13
    mov eax, [rsi + LI_MASK]
    test eax, [rbx + LB_LMASK]
    jz .snext
    mov ecx, [rbx + LB_LPROPS]
    call check_glyph_property
    test eax, eax
    jnz .scanned
.snext:
    inc r13d
    jmp .scan
.scanned:
    mov ecx, r13d
    sub ecx, [rbx + LB_IDX]
    call buf_next_glyphs
    mov eax, [rbx + LB_IDX]
    cmp eax, [rbx + LB_LEN]
    jae .fend
    mov rsi, r12
    call apply_subtables
    test eax, eax
    jnz .floop
    call buf_next_glyph
    jmp .floop
.fend:
    cmp dword [rbx + LB_TINDEX], 0
    jne .done
    call buf_sync
    jmp .done
.reverse:
    mov eax, [rbx + LB_LEN]
    dec eax
    mov [rbx + LB_IDX], eax
.rloop:
    mov eax, [rbx + LB_IDX]
    info_at rsi, rax
    mov eax, [rsi + LI_MASK]
    test eax, [rbx + LB_LMASK]
    jz .rnext
    mov ecx, [rbx + LB_LPROPS]
    call check_glyph_property
    test eax, eax
    jz .rnext
    mov rsi, r12
    call apply_subtables
.rnext:
    dec dword [rbx + LB_IDX]
    cmp dword [rbx + LB_IDX], 0
    jge .rloop
.done:
    pop r13
    pop r12
.ret:
    ret

; ---- ligature property helpers (HarfBuzz lig_props) ----
; in: rsi=info; out eax
lig_id:
    movzx eax, byte [rsi + LI_LIGPROPS]
    shr eax, 5
    ret
lig_comp:
    movzx eax, byte [rsi + LI_LIGPROPS]
    test eax, IS_LIG_BASE
    jnz .z
    and eax, 0x0F
    ret
.z:
    xor eax, eax
    ret
lig_num_comps:
    test word [rsi + LI_GPROPS], GP_LIGATURE
    jz .one
    movzx eax, byte [rsi + LI_LIGPROPS]
    test eax, IS_LIG_BASE
    jz .one
    and eax, 0x0F
    ret
.one:
    mov eax, 1
    ret
lig_num_comps_in_ligation:
    test word [rsi + LI_GPROPS], GP_MULTIPLIED
    jz lig_num_comps
    call lig_comp
    test eax, eax
    jz lig_num_comps
    xor eax, eax
    ret

allocate_lig_id:
    mov eax, [rbx + LB_SERIAL]
.again:
    inc eax
    and eax, 0xFF
    jz .again
    mov [rbx + LB_SERIAL], eax
    and eax, 7
    jz allocate_lig_id
    ret

; Rule descriptor (built on the caller's stack, pointed to by r13).
R_INCOUNT = 0
R_BTCOUNT = 4
R_LACOUNT = 8
R_LKCOUNT = 12
R_INDATA  = 16
R_BTDATA  = 24
R_LADATA  = 32
R_LKDATA  = 40
R_MFBT    = 48
R_MFIN    = 49
R_MFLA    = 50
R_CHAIN   = 51
R_MDBT    = 56
R_MDIN    = 64
R_MDLA    = 72
R_SIZE    = 80

; match_input(r13=rule) -> eax ok, edx end position; match positions and
; LB_TOTALCOMP set.  (HarfBuzz match_input)
match_input:
    push r12
    push r14
    push rbp
    sub rsp, 16
    mov ecx, [r13 + R_INCOUNT]
    mov eax, [rbx + LB_IDX]
    match_array r14
    mov [r14], eax
    cmp ecx, 1
    ja .multi
    lea edx, [rax + 1]
    info_at rsi, rax
    call lig_num_comps
    mov [rbx + LB_TOTALCOMP], eax
    mov eax, 1
    jmp .out
.multi:
    cmp ecx, LB_MAX_CONTEXT
    ja .fail
    lea r12, [rbx + LB_ITIN]
    mov eax, [rbx + LB_IDX]
    mov [r12 + IT_IDX], eax
    mov eax, [rbx + LB_LEN]
    mov [r12 + IT_END], eax
    mov al, [r13 + R_MFIN]
    mov [r12 + IT_MFUNC], al
    mov rax, [r13 + R_MDIN]
    mov [r12 + IT_MDATA], rax
    mov rax, [r13 + R_INDATA]
    mov [r12 + IT_GDATA], rax
    mov eax, [rbx + LB_IDX]
    info_at rsi, rax
    call lig_id
    mov [rsp], eax                   ; first_lig_id
    call lig_comp
    mov [rsp + 4], eax               ; first_lig_comp
    mov dword [rsp + 8], 0           ; ligbase state 0 unchecked 1 may-not 2 may
    mov dword [rbx + LB_TOTALCOMP], 0
    mov ebp, 1
.loop:
    cmp ebp, [r13 + R_INCOUNT]
    jae .matched
    call it_next
    test eax, eax
    jz .fail
    mov eax, [r12 + IT_IDX]
    mov [r14 + rbp*4], eax
    info_at rsi, rax
    call lig_id
    mov ecx, eax                     ; this_lig_id
    call lig_comp
    mov edx, eax                     ; this_lig_comp
    cmp dword [rsp], 0
    je .notattached
    cmp dword [rsp + 4], 0
    je .notattached
    cmp ecx, [rsp]
    jne .differs
    cmp edx, [rsp + 4]
    je .count
.differs:
    cmp dword [rsp + 8], 0
    jne .ligbase_known
    push rsi
    call ligbase_check
    pop rsi
    mov [rsp + 8], eax
.ligbase_known:
    cmp dword [rsp + 8], 1
    je .fail
    jmp .count
.notattached:
    test ecx, ecx
    jz .count
    test edx, edx
    jz .count
    cmp ecx, [rsp]
    jne .fail
.count:
    call lig_num_comps_in_ligation
    add [rbx + LB_TOTALCOMP], eax
    inc ebp
    jmp .loop
.matched:
    mov edx, [r12 + IT_IDX]
    inc edx
    push rdx
    mov eax, [rbx + LB_IDX]
    info_at rsi, rax
    call lig_num_comps
    add [rbx + LB_TOTALCOMP], eax
    pop rdx
    mov eax, 1
    jmp .out
.fail:
    xor eax, eax
.out:
    add rsp, 16
    pop rbp
    pop r14
    pop r12
    ret

; ligbase_check (first_lig_id at the caller's [rsp]) -> eax
; 2 when the ligature base the first component is attached to may be
; skipped, else 1.  r12 = input iterator.
ligbase_check:
    mov r8d, [rsp + 16]              ; caller's first_lig_id
    cmp dword [rbx + LB_HAVEOUT], 0
    je .maynot
    mov ecx, [rbx + LB_OUTLEN]
.scan:
    test ecx, ecx
    jz .maynot
    lea edx, [rcx - 1]
    out_at rsi, rdx
    movzx eax, byte [rsi + LI_LIGPROPS]
    shr eax, 5
    cmp eax, r8d
    jne .maynot
    movzx eax, byte [rsi + LI_LIGPROPS]
    test eax, IS_LIG_BASE
    jnz .found
    test eax, 0x0F
    jz .found
    dec ecx
    jmp .scan
.found:
    call it_may_skip
    cmp eax, 1
    jne .maynot
    mov eax, 2
    ret
.maynot:
    mov eax, 1
    ret

; ligate_input(r13=rule, r8d=match_end, r9d=ligature glyph)
; (HarfBuzz ligate_input)
ligate_input:
    push r12
    push r14
    push rbp
    sub rsp, 48
    mov [rsp + 0], r8d              ; match_end
    mov [rsp + 4], r9d              ; lig glyph
    match_array r14
    mov esi, [rbx + LB_IDX]
    mov edi, r8d
    call buf_merge_clusters
    ; classify
    mov eax, [r14]
    info_at rsi, rax
    movzx eax, word [rsi + LI_GPROPS]
    xor ecx, ecx
    test eax, GP_BASE
    setnz cl                         ; is_base_ligature
    xor edx, edx
    test eax, GP_MARK
    setnz dl                         ; is_mark_ligature
    mov ebp, 1
.cls:
    cmp ebp, [r13 + R_INCOUNT]
    jae .clsd
    mov eax, [r14 + rbp*4]
    info_at rsi, rax
    test word [rsi + LI_GPROPS], GP_MARK
    jnz .cn
    xor ecx, ecx
    xor edx, edx
    jmp .clsd
.cn:
    inc ebp
    jmp .cls
.clsd:
    mov [rsp + 8], edx              ; is_mark_ligature
    or ecx, edx
    xor eax, eax
    test ecx, ecx
    sete al
    mov [rsp + 12], eax             ; is_ligature
    xor eax, eax
    mov [rsp + 16], eax             ; lig_id
    cmp dword [rsp + 12], 0
    je .noid
    call allocate_lig_id
    mov [rsp + 16], eax
.noid:
    mov eax, [rbx + LB_IDX]
    info_at r12, rax
    mov rsi, r12
    call lig_id
    mov [rsp + 20], eax             ; last_lig_id
    call lig_num_comps
    mov [rsp + 24], eax             ; last_num_components
    mov [rsp + 28], eax             ; components_so_far
    cmp dword [rsp + 12], 0
    je .repl
    mov eax, [rsp + 16]
    shl eax, 5
    or eax, IS_LIG_BASE
    mov ecx, [rbx + LB_TOTALCOMP]
    and ecx, 0x0F
    or eax, ecx
    mov [r12 + LI_LIGPROPS], al
    movzx eax, word [r12 + LI_UPROPS]
    mov ecx, eax
    and ecx, UP_GC
    cmp ecx, GC_MN
    jne .repl
    and eax, 0xFF and not UP_GC
    or eax, GC_LO
    mov [r12 + LI_UPROPS], ax
.repl:
    mov edi, [rsp + 4]
    xor esi, esi
    cmp dword [rsp + 12], 0
    je .k
    mov esi, GP_LIGATURE
.k:
    mov edx, 1
    call set_glyph_class
    mov edi, [rsp + 4]
    call buf_replace_glyph
    mov ebp, 1
.comp:
    cmp ebp, [r13 + R_INCOUNT]
    jae .after
.inner:
    mov eax, [rbx + LB_IDX]
    cmp eax, [r14 + rbp*4]
    jae .base
    cmp dword [rbx + LB_FAIL], 0
    jne .base
    cmp dword [rsp + 12], 0
    je .nx
    info_at rsi, rax
    call lig_comp
    test eax, eax
    jnz .hc
    mov eax, [rsp + 24]
.hc:
    cmp eax, [rsp + 24]
    jbe .mn
    mov eax, [rsp + 24]
.mn:
    add eax, [rsp + 28]
    sub eax, [rsp + 24]
    and eax, 0x0F
    mov ecx, [rsp + 16]
    shl ecx, 5
    or eax, ecx
    mov [rsi + LI_LIGPROPS], al
.nx:
    call buf_next_glyph
    jmp .inner
.base:
    mov eax, [rbx + LB_IDX]
    cmp eax, [rbx + LB_LEN]
    jae .skipbase
    info_at rsi, rax
    call lig_id
    mov [rsp + 20], eax
    call lig_num_comps_in_ligation
    mov [rsp + 24], eax
    add [rsp + 28], eax
.skipbase:
    inc dword [rbx + LB_IDX]
    inc ebp
    jmp .comp
.after:
    cmp dword [rsp + 8], 0
    jne .done
    cmp dword [rsp + 20], 0
    je .done
    mov ebp, [rbx + LB_IDX]
.fix:
    cmp ebp, [rbx + LB_LEN]
    jae .done
    info_at rsi, rbp
    call lig_id
    cmp eax, [rsp + 20]
    jne .done
    call lig_comp
    test eax, eax
    jz .done
    cmp eax, [rsp + 24]
    jbe .fmn
    mov eax, [rsp + 24]
.fmn:
    add eax, [rsp + 28]
    sub eax, [rsp + 24]
    and eax, 0x0F
    mov ecx, [rsp + 16]
    shl ecx, 5
    or eax, ecx
    mov [rsi + LI_LIGPROPS], al
    inc ebp
    jmp .fix
.done:
    add rsp, 48
    pop rbp
    pop r14
    pop r12
    ret

; match_backtrack(r13=rule) -> eax
match_backtrack:
    mov ecx, [r13 + R_BTCOUNT]
    test ecx, ecx
    jz .yes
    push r12
    push rbp
    lea r12, [rbx + LB_ITCTX]
    mov eax, [rbx + LB_IDX]
    cmp dword [rbx + LB_HAVEOUT], 0
    je .bl
    mov eax, [rbx + LB_OUTLEN]
.bl:
    mov [r12 + IT_IDX], eax
    mov al, [r13 + R_MFBT]
    mov [r12 + IT_MFUNC], al
    mov rax, [r13 + R_MDBT]
    mov [r12 + IT_MDATA], rax
    mov rax, [r13 + R_BTDATA]
    mov [r12 + IT_GDATA], rax
    mov ebp, [r13 + R_BTCOUNT]
.l:
    call it_prev
    test eax, eax
    jz .no
    dec ebp
    jnz .l
    mov eax, 1
.no:
    pop rbp
    pop r12
    ret
.yes:
    mov eax, 1
    ret

; match_lookahead(r13=rule, r8d=start) -> eax ok, edx end
match_lookahead:
    mov ecx, [r13 + R_LACOUNT]
    mov edx, r8d
    test ecx, ecx
    jz .yes
    push r12
    push rbp
    lea r12, [rbx + LB_ITCTX]
    lea eax, [r8 - 1]
    mov [r12 + IT_IDX], eax
    mov eax, [rbx + LB_LEN]
    mov [r12 + IT_END], eax
    mov al, [r13 + R_MFLA]
    mov [r12 + IT_MFUNC], al
    mov rax, [r13 + R_MDLA]
    mov [r12 + IT_MDATA], rax
    mov rax, [r13 + R_LADATA]
    mov [r12 + IT_GDATA], rax
    mov ebp, ecx
.l:
    call it_next
    test eax, eax
    jz .no
    dec ebp
    jnz .l
    mov edx, [r12 + IT_IDX]
    inc edx
    mov eax, 1
.no:
    pop rbp
    pop r12
    ret
.yes:
    mov eax, 1
    ret

; apply_lookup(r13=rule, r8d=match_end) (HarfBuzz apply_lookup)
apply_lookup:
    push r12
    push r14
    push rbp
    sub rsp, 48
    match_array r14
    mov ebp, [r13 + R_INCOUNT]       ; count
    ; backtrack_len
    mov eax, [rbx + LB_IDX]
    cmp dword [rbx + LB_HAVEOUT], 0
    je .bl
    mov eax, [rbx + LB_OUTLEN]
.bl:
    mov ecx, eax
    add ecx, r8d
    sub ecx, [rbx + LB_IDX]
    mov [rsp + 0], ecx               ; end
    sub eax, [rbx + LB_IDX]          ; delta
    xor ecx, ecx
.adj:
    cmp ecx, ebp
    jae .adjd
    add [r14 + rcx*4], eax
    inc ecx
    jmp .adj
.adjd:
    mov dword [rsp + 4], 0           ; i
.rec:
    mov eax, [rsp + 4]
    cmp eax, [r13 + R_LKCOUNT]
    jae .finish
    cmp dword [rbx + LB_FAIL], 0
    jne .finish
    inc dword [rsp + 4]
    mov rsi, [r13 + R_LKDATA]
    rd16 r12d, rsi + rax*4           ; sequence index
    rd16 ecx, rsi + rax*4 + 2
    mov [rsp + 8], ecx               ; lookup index
    cmp r12d, ebp
    jae .rec
    call backlook_len
    mov [rsp + 12], eax              ; orig_len
    mov edi, [r14 + r12*4]
    cmp edi, eax
    jae .rec
    call buf_move_to
    test eax, eax
    jz .finish
    cmp qword [rbx + LB_OPS], 0
    jle .finish
    mov ecx, [rsp + 8]
    call recurse
    test eax, eax
    jz .rec
    call backlook_len
    sub eax, [rsp + 12]              ; delta
    jz .rec
    add [rsp + 0], eax               ; end += delta
    mov ecx, [rsp + 0]
    cmp ecx, [r14 + r12*4]
    jge .endok
    mov edx, [r14 + r12*4]
    sub edx, ecx
    add eax, edx
    mov ecx, [r14 + r12*4]
    mov [rsp + 0], ecx
.endok:
    lea ecx, [r12 + 1]               ; next
    test eax, eax
    jle .neg
    lea edx, [rax + rbp]
    cmp edx, LB_MAX_CONTEXT
    ja .finish
    jmp .shift
.neg:
    mov edx, ecx
    sub edx, ebp                     ; next - count
    cmp eax, edx
    jge .dk
    mov eax, edx
.dk:
    sub ecx, eax
.shift:
    ; memmove(mp + next + delta, mp + next, (count - next) * 4)
    mov [rsp + 16], eax              ; delta
    mov [rsp + 20], ecx              ; next
    test eax, eax
    js .fwdcopy
    ; delta >= 0: copy from the end
    lea edx, [rbp - 1]
.bc:
    cmp edx, ecx
    jl .copied
    mov r9d, [r14 + rdx*4]
    lea r10d, [rdx + rax]
    mov [r14 + r10*4], r9d
    dec edx
    jmp .bc
.fwdcopy:
    mov edx, ecx
.fc:
    cmp edx, ebp
    jae .copied
    mov r9d, [r14 + rdx*4]
    lea r10d, [rdx + rax]
    mov [r14 + r10*4], r9d
    inc edx
    jmp .fc
.copied:
    mov eax, [rsp + 16]
    mov ecx, [rsp + 20]
    add ecx, eax                     ; next += delta
    add ebp, eax                     ; count += delta
    lea edx, [r12 + 1]
.fill:
    cmp edx, ecx
    jae .fixrest
    mov r9d, [r14 + rdx*4 - 4]
    inc r9d
    mov [r14 + rdx*4], r9d
    inc edx
    jmp .fill
.fixrest:
    cmp ecx, ebp
    jae .rec
    add [r14 + rcx*4], eax
    inc ecx
    jmp .fixrest
.finish:
    mov edi, [rsp + 0]
    call buf_move_to
    add rsp, 48
    pop rbp
    pop r14
    pop r12
    ret

; backlook_len -> eax backtrack_len + lookahead_len
backlook_len:
    mov eax, [rbx + LB_IDX]
    cmp dword [rbx + LB_HAVEOUT], 0
    je .b
    mov eax, [rbx + LB_OUTLEN]
.b:
    add eax, [rbx + LB_LEN]
    sub eax, [rbx + LB_IDX]
    ret

; rule_apply(r13=rule) -> eax (context_apply_lookup / chain_context_apply_lookup)
rule_apply:
    call match_input
    test eax, eax
    jz .no
    mov r8d, edx
    cmp byte [r13 + R_CHAIN], 0
    je .apply
    push r8
    call match_lookahead
    pop r8
    test eax, eax
    jz .no
    push r8
    call match_backtrack
    pop r8
    test eax, eax
    jz .no
.apply:
    call apply_lookup
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; ------------------------------------------------------------ GSUB ---------

; cur_cov(rsi=subtable, ecx=offset of the Coverage offset field) ->
; eax coverage index of info[idx] or -1
cur_cov:
    rd16 eax, rsi + rcx
    test eax, eax
    jz .miss
    add rsi, rax
    cmp rsi, r15
    jae .miss
    mov eax, [rbx + LB_IDX]
    info_at rdi, rax
    mov edi, [rdi + LI_CP]
    mov rdx, r15
    jmp cov_get
.miss:
    mov eax, -1
    ret

; off16(rsi=base, field address in rdi) -> rax target or 0
off16:
    rd16 eax, rdi
    test eax, eax
    jz .z
    add rax, rsi
    cmp rax, r15
    jae .z
    ret
.z:
    xor eax, eax
    ret

macro cur_glyph r
{
    movsxd r, dword [rbx + LB_IDX]
    shl r, LI_SHIFT
    add r, [rbx + LB_INFO]
}

; replace_cur(edi=glyph): set_glyph_class + replace_glyph
replace_cur:
    push rdi
    xor esi, esi
    xor edx, edx
    call set_glyph_class
    pop rdi
    jmp buf_replace_glyph

gsub_single:
    push r12
    mov r12, rsi
    need r12, 6, r15, .no
    mov ecx, 2
    call cur_cov
    cmp eax, -1
    je .no
    rd16 ecx, r12
    cmp ecx, 1
    je .f1
    cmp ecx, 2
    jne .no
    rd16 ecx, r12 + 4
    cmp eax, ecx
    jae .no
    lea rdx, [r12 + 6 + rax*2]
    need rdx, 2, r15, .no
    rd16 edi, rdx
    jmp .rep
.f1:
    cur_glyph rax
    mov edi, [rax + LI_CP]
    rd16 ecx, r12 + 4
    add edi, ecx
    and edi, 0xFFFF
.rep:
    call replace_cur
    mov eax, 1
    pop r12
    ret
.no:
    xor eax, eax
    pop r12
    ret

gsub_multiple:
    push r12
    push r13
    push r14
    push rbp
    mov r12, rsi
    need r12, 6, r15, .no
    rd16 ecx, r12
    cmp ecx, 1
    jne .no
    mov ecx, 2
    call cur_cov
    cmp eax, -1
    je .no
    xor r13d, r13d                   ; sequence (0 = null)
    rd16 ecx, r12 + 4
    cmp eax, ecx
    jae .seq
    lea rdi, [r12 + 6 + rax*2]
    need rdi, 2, r15, .seq
    mov rsi, r12
    call off16
    mov r13, rax
.seq:
    xor r14d, r14d                   ; count
    test r13, r13
    jz .count
    need r13, 2, r15, .no
    rd16 r14d, r13
    lea rax, [r13 + 2 + r14*2]
    cmp rax, r15
    ja .no
.count:
    cmp r14d, 1
    je .one
    test r14d, r14d
    jz .del
    ; multiply
    cur_glyph rax
    xor ecx, ecx
    test word [rax + LI_GPROPS], GP_LIGATURE
    jz .kl
    mov ecx, GP_BASE
.kl:
    push rcx                          ; klass
    mov rsi, rax
    call lig_id
    push rax                          ; lig_id
    xor ebp, ebp
.mloop:
    cmp ebp, r14d
    jae .mdone
    cmp dword [rsp], 0
    jne .attached
    cur_glyph rax
    mov ecx, ebp
    and ecx, 0x0F
    mov [rax + LI_LIGPROPS], cl
.attached:
    rd16 edi, r13 + 2 + rbp*2
    push rdi
    mov esi, [rsp + 16]
    mov edx, 2
    call set_glyph_class
    pop rdi
    call buf_output_glyph
    inc ebp
    jmp .mloop
.mdone:
    add rsp, 16
    inc dword [rbx + LB_IDX]
    jmp .yes
.one:
    rd16 edi, r13 + 2
    call replace_cur
    jmp .yes
.del:
    call buf_delete_glyph
.yes:
    mov eax, 1
    jmp .out
.no:
    xor eax, eax
.out:
    pop rbp
    pop r14
    pop r13
    pop r12
    ret

gsub_alternate:
    push r12
    mov r12, rsi
    need r12, 6, r15, .no
    rd16 ecx, r12
    cmp ecx, 1
    jne .no
    mov ecx, 2
    call cur_cov
    cmp eax, -1
    je .no
    rd16 ecx, r12 + 4
    cmp eax, ecx
    jae .no
    lea rdi, [r12 + 6 + rax*2]
    need rdi, 2, r15, .no
    mov rsi, r12
    call off16
    test rax, rax
    jz .no
    mov r12, rax
    need r12, 2, r15, .no
    rd16 r8d, r12                     ; count
    test r8d, r8d
    jz .no
    lea rax, [r12 + 2 + r8*2]
    cmp rax, r15
    ja .no
    cur_glyph rax
    mov edx, [rbx + LB_LMASK]
    mov eax, [rax + LI_MASK]
    and eax, edx
    bsf ecx, edx
    shr eax, cl                       ; alt_index
    cmp eax, 255
    jne .chk
    cmp byte [rbx + LB_RANDOMF], 0
    je .chk
    mov eax, [rbx + LB_RANDOM]
    imul rax, rax, 48271
    xor edx, edx
    mov ecx, 2147483647
    div rcx
    mov [rbx + LB_RANDOM], edx
    mov eax, edx
    xor edx, edx
    div r8d
    lea eax, [rdx + 1]
.chk:
    test eax, eax
    jz .no
    cmp eax, r8d
    ja .no
    rd16 edi, r12 + rax*2
    call replace_cur
    mov eax, 1
    pop r12
    ret
.no:
    xor eax, eax
    pop r12
    ret

gsub_ligature:
    push r12
    push r13
    push r14
    push rbp
    sub rsp, R_SIZE + 8
    mov r13, rsp
    mov r12, rsi
    need r12, 6, r15, .no
    rd16 ecx, r12
    cmp ecx, 1
    jne .no
    mov ecx, 2
    call cur_cov
    cmp eax, -1
    je .no
    rd16 ecx, r12 + 4
    cmp eax, ecx
    jae .no
    lea rdi, [r12 + 6 + rax*2]
    need rdi, 2, r15, .no
    mov rsi, r12
    call off16
    test rax, rax
    jz .no
    mov r12, rax                      ; LigatureSet
    need r12, 2, r15, .no
    rd16 r14d, r12
    lea rax, [r12 + 2 + r14*2]
    cmp rax, r15
    ja .no
    xor ebp, ebp
.lig:
    cmp ebp, r14d
    jae .no
    lea rdi, [r12 + 2 + rbp*2]
    inc ebp
    mov rsi, r12
    call off16
    test rax, rax
    jz .lig
    need rax, 4, r15, .lig
    rd16 ecx, rax + 2                 ; component count
    test ecx, ecx
    jz .lig
    lea rdx, [rax + 2 + rcx*2]
    cmp rdx, r15
    ja .lig
    rd16 edi, rax                     ; ligature glyph
    cmp ecx, 1
    je .single
    cmp ecx, LB_MAX_CONTEXT
    ja .lig
    mov [r13 + R_INCOUNT], ecx
    lea rdx, [rax + 4]
    mov [r13 + R_INDATA], rdx
    mov byte [r13 + R_MFIN], 1
    mov qword [r13 + R_MDIN], 0
    push rdi
    sub rsp, 8
    call match_input
    add rsp, 8
    pop r9
    test eax, eax
    jz .lig
    mov r8d, edx
    call ligate_input
    jmp .yes
.single:
    call replace_cur
.yes:
    mov eax, 1
    jmp .out
.no:
    xor eax, eax
.out:
    add rsp, R_SIZE + 8
    pop rbp
    pop r14
    pop r13
    pop r12
    ret

; Reverse chaining single substitution (type 8, never nested).
gsub_reverse:
    cmp dword [rbx + LB_NEST], LB_MAX_NESTING
    jne .zero
    push r12
    push r13
    push r14
    push rbp
    sub rsp, R_SIZE + 8
    mov r13, rsp
    mov r12, rsi
    need r12, 6, r15, .no
    rd16 ecx, r12
    cmp ecx, 1
    jne .no
    mov ecx, 2
    call cur_cov
    cmp eax, -1
    je .no
    mov r14d, eax
    rd16 ecx, r12 + 4                 ; backtrack count
    lea rax, [r12 + 6]
    mov [r13 + R_BTCOUNT], ecx
    mov [r13 + R_BTDATA], rax
    lea rax, [rax + rcx*2]
    need rax, 2, r15, .no
    rd16 ecx, rax
    add rax, 2
    mov [r13 + R_LACOUNT], ecx
    mov [r13 + R_LADATA], rax
    lea rax, [rax + rcx*2]
    need rax, 2, r15, .no
    rd16 ecx, rax                     ; glyph count
    cmp r14d, ecx
    jae .no
    lea rbp, [rax + 2 + r14*2]
    need rbp, 2, r15, .no
    mov byte [r13 + R_MFBT], 3
    mov byte [r13 + R_MFLA], 3
    mov [r13 + R_MDBT], r12
    mov [r13 + R_MDLA], r12
    call match_backtrack
    test eax, eax
    jz .no
    mov r8d, [rbx + LB_IDX]
    inc r8d
    call match_lookahead
    test eax, eax
    jz .no
    rd16 edi, rbp
    xor esi, esi
    xor edx, edx
    push rdi
    sub rsp, 8
    call set_glyph_class
    add rsp, 8
    pop rdi
    cur_glyph rax
    mov [rax + LI_CP], edi
    mov eax, 1
    jmp .out
.no:
    xor eax, eax
.out:
    add rsp, R_SIZE + 8
    pop rbp
    pop r14
    pop r13
    pop r12
    ret
.zero:
    xor eax, eax
    ret

; ------------------------------------------------------------ contexts -----

; rule_from_context(rax=Rule (format 1/2), r13 rule) -> eax ok
parse_rule:
    need rax, 4, r15, .bad
    rd16 ecx, rax                     ; glyph count
    rd16 edx, rax + 2                 ; lookup count
    mov [r13 + R_INCOUNT], ecx
    mov [r13 + R_LKCOUNT], edx
    lea r8, [rax + 4]
    mov [r13 + R_INDATA], r8
    test ecx, ecx
    jz .nin
    lea r8, [r8 + rcx*2 - 2]
.nin:
    mov [r13 + R_LKDATA], r8
    lea r8, [r8 + rdx*4]
    cmp r8, r15
    ja .bad
    mov byte [r13 + R_CHAIN], 0
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret

; parse_chain_rule(rax=ChainRule, r13) -> eax ok
parse_chain_rule:
    need rax, 2, r15, .bad
    rd16 ecx, rax
    mov [r13 + R_BTCOUNT], ecx
    lea r8, [rax + 2]
    mov [r13 + R_BTDATA], r8
    lea r8, [r8 + rcx*2]
    need r8, 2, r15, .bad
    rd16 ecx, r8
    mov [r13 + R_INCOUNT], ecx
    add r8, 2
    mov [r13 + R_INDATA], r8
    test ecx, ecx
    jz .nin
    lea r8, [r8 + rcx*2 - 2]
.nin:
    need r8, 2, r15, .bad
    rd16 ecx, r8
    mov [r13 + R_LACOUNT], ecx
    add r8, 2
    mov [r13 + R_LADATA], r8
    lea r8, [r8 + rcx*2]
    need r8, 2, r15, .bad
    rd16 ecx, r8
    mov [r13 + R_LKCOUNT], ecx
    add r8, 2
    mov [r13 + R_LKDATA], r8
    lea r8, [r8 + rcx*4]
    cmp r8, r15
    ja .bad
    mov byte [r13 + R_CHAIN], 1
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret

; apply_ruleset(rax=RuleSet or 0, r13 rule with match functions preset,
; r14b=chain) -> eax
apply_ruleset:
    test rax, rax
    jz .no
    push r12
    push rbp
    push r14
    mov r12, rax
    need r12, 2, r15, .nop
    rd16 ebp, r12
    lea rax, [r12 + 2 + rbp*2]
    cmp rax, r15
    ja .nop
    xor ecx, ecx
    push rcx
.rule:
    mov ecx, [rsp]
    cmp ecx, ebp
    jae .none
    inc dword [rsp]
    lea rdi, [r12 + 2 + rcx*2]
    mov rsi, r12
    call off16
    test rax, rax
    jz .rule
    cmp byte [rsp + 8], 0
    jne .chain
    call parse_rule
    jmp .parsed
.chain:
    call parse_chain_rule
.parsed:
    test eax, eax
    jz .rule
    call rule_apply
    test eax, eax
    jz .rule
    pop rcx
    pop r14
    pop rbp
    pop r12
    mov eax, 1
    ret
.none:
    pop rcx
.nop:
    pop r14
    pop rbp
    pop r12
.no:
    xor eax, eax
    ret

; ruleset_at(rsi=subtable, ecx=count field offset, eax=index) -> rax set or 0
ruleset_at:
    lea rdi, [rsi + rcx]
    need rdi, 2, r15, .z
    rd16 edx, rdi
    cmp eax, edx
    jae .z
    lea rdi, [rdi + 2 + rax*2]
    need rdi, 2, r15, .z
    jmp off16
.z:
    xor eax, eax
    ret

; Context (GSUB 5 / GPOS 7)
context_apply:
    push r12
    push r13
    push r14
    sub rsp, R_SIZE
    mov r13, rsp
    mov r12, rsi
    xor r14d, r14d
    need r12, 6, r15, .no
    rd16 ecx, r12
    cmp ecx, 1
    je .f1
    cmp ecx, 2
    je .f2
    cmp ecx, 3
    je .f3
    jmp .no
.f1:
    mov ecx, 2
    call cur_cov
    cmp eax, -1
    je .no
    mov byte [r13 + R_MFIN], 1
    mov rsi, r12
    mov ecx, 4
    call ruleset_at
    call apply_ruleset
    jmp .out
.f2:
    need r12, 8, r15, .no
    mov ecx, 2
    call cur_cov
    cmp eax, -1
    je .no
    lea rdi, [r12 + 4]
    mov rsi, r12
    call off16
    mov [r13 + R_MDIN], rax
    mov rsi, rax
    cur_glyph rax
    mov edi, [rax + LI_CP]
    mov rdx, r15
    call class_get
    mov byte [r13 + R_MFIN], 2
    mov rsi, r12
    mov ecx, 6
    call ruleset_at
    call apply_ruleset
    jmp .out
.f3:
    rd16 ecx, r12 + 2                 ; glyph count
    test ecx, ecx
    jz .no
    rd16 edx, r12 + 4                 ; lookup count
    lea rax, [r12 + 6 + rcx*2]
    lea rax, [rax + rdx*4]
    cmp rax, r15
    ja .no
    mov [r13 + R_INCOUNT], ecx
    mov [r13 + R_LKCOUNT], edx
    lea rax, [r12 + 8]
    mov [r13 + R_INDATA], rax
    lea rax, [r12 + 6 + rcx*2]
    mov [r13 + R_LKDATA], rax
    mov byte [r13 + R_MFIN], 3
    mov [r13 + R_MDIN], r12
    mov byte [r13 + R_CHAIN], 0
    mov ecx, 6
    mov rsi, r12
    call cur_cov
    cmp eax, -1
    je .no
    call rule_apply
    jmp .out
.no:
    xor eax, eax
.out:
    add rsp, R_SIZE
    pop r14
    pop r13
    pop r12
    ret

; Chained context (GSUB 6 / GPOS 8)
chain_apply:
    push r12
    push r13
    push r14
    sub rsp, R_SIZE
    mov r13, rsp
    mov r12, rsi
    mov r14d, 1
    need r12, 4, r15, .no
    rd16 ecx, r12
    cmp ecx, 1
    je .f1
    cmp ecx, 2
    je .f2
    cmp ecx, 3
    je .f3
    jmp .no
.f1:
    need r12, 6, r15, .no
    mov ecx, 2
    call cur_cov
    cmp eax, -1
    je .no
    mov byte [r13 + R_MFBT], 1
    mov byte [r13 + R_MFIN], 1
    mov byte [r13 + R_MFLA], 1
    mov rsi, r12
    mov ecx, 4
    call ruleset_at
    call apply_ruleset
    jmp .out
.f2:
    need r12, 12, r15, .no
    mov ecx, 2
    call cur_cov
    cmp eax, -1
    je .no
    lea rdi, [r12 + 4]
    mov rsi, r12
    call off16
    mov [r13 + R_MDBT], rax
    lea rdi, [r12 + 6]
    mov rsi, r12
    call off16
    mov [r13 + R_MDIN], rax
    lea rdi, [r12 + 8]
    mov rsi, r12
    call off16
    mov [r13 + R_MDLA], rax
    mov byte [r13 + R_MFBT], 2
    mov byte [r13 + R_MFIN], 2
    mov byte [r13 + R_MFLA], 2
    mov rsi, [r13 + R_MDIN]
    cur_glyph rax
    mov edi, [rax + LI_CP]
    mov rdx, r15
    call class_get
    mov rsi, r12
    mov ecx, 10
    call ruleset_at
    call apply_ruleset
    jmp .out
.f3:
    rd16 ecx, r12 + 2
    mov [r13 + R_BTCOUNT], ecx
    lea rax, [r12 + 4]
    mov [r13 + R_BTDATA], rax
    lea rax, [rax + rcx*2]
    need rax, 2, r15, .no
    rd16 ecx, rax
    test ecx, ecx
    jz .no
    mov [r13 + R_INCOUNT], ecx
    lea rdx, [rax + 2]
    lea r8, [rax + 4]
    mov [r13 + R_INDATA], r8
    lea rax, [rdx + rcx*2]
    need rax, 2, r15, .no
    rd16 ecx, rax
    mov [r13 + R_LACOUNT], ecx
    add rax, 2
    mov [r13 + R_LADATA], rax
    lea rax, [rax + rcx*2]
    need rax, 2, r15, .no
    rd16 ecx, rax
    mov [r13 + R_LKCOUNT], ecx
    add rax, 2
    mov [r13 + R_LKDATA], rax
    lea rax, [rax + rcx*4]
    cmp rax, r15
    ja .no
    mov byte [r13 + R_MFBT], 3
    mov byte [r13 + R_MFIN], 3
    mov byte [r13 + R_MFLA], 3
    mov [r13 + R_MDBT], r12
    mov [r13 + R_MDIN], r12
    mov [r13 + R_MDLA], r12
    mov byte [r13 + R_CHAIN], 1
    ; coverage = input[0]
    mov rsi, r12
    sub rdx, r12
    mov ecx, edx
    call cur_cov
    cmp eax, -1
    je .no
    call rule_apply
    jmp .out
.no:
    xor eax, eax
.out:
    add rsp, R_SIZE
    pop r14
    pop r13
    pop r12
    ret

; ------------------------------------------------------------ GPOS ---------

; device_delta(rsi=Device/VariationIndex or 0) -> rax 16.16 delta (0 unless
; a VariationIndex table at a non-default instance; hinting Device tables
; apply only at a pixel size and shaping runs unscaled).
device_delta:
    test rsi, rsi
    jz .zero
    mov rax, [rbx + LB_FACE]
    cmp byte [rax + FONT_VARIED], 0
    je .zero
    need rsi, 6, r15, .zero
    rd16 eax, rsi + 4
    cmp eax, 0x8000
    jne .zero
    mov rdx, [rbx + LB_GDEF_IVS]
    test rdx, rdx
    jz .zero
    rd16 ecx, rsi
    rd16 r8d, rsi + 2
    push rbp
    mov rbp, rsp
    and rsp, -16
    mov rdi, [rbx + LB_FACE]
    mov rsi, rdx
    mov rdx, [rbx + LB_GDEF_IVS_LEN]
    call font_ivs_delta
    mov rsp, rbp
    pop rbp
    ret
.zero:
    xor eax, eax
    ret

; device_at(r8=base, rdi=offset field) -> rsi device or 0
device_at:
    rd16 eax, rdi
    xor esi, esi
    test eax, eax
    jz .r
    lea rsi, [r8 + rax]
    cmp rsi, r15
    jb .r
    xor esi, esi
.r:
    ret

; value_len(esi=format) -> eax bytes of one ValueRecord
value_len:
    mov eax, esi
    and eax, 0xFF
    popcnt eax, eax
    add eax, eax
    ret

; apply_value(esi=format, rdi=values, r8=base, r9=position)
apply_value:
    push r12
    push r13
    push r14
    mov r12d, esi
    mov r13, rdi
    mov r14, r9
    test r12d, 1
    jz .ypl
    rd16s eax, r13
    add [r14 + LP_XO], eax
    add r13, 2
.ypl:
    test r12d, 2
    jz .xad
    rd16s eax, r13
    add [r14 + LP_YO], eax
    add r13, 2
.xad:
    test r12d, 4
    jz .yad
    rd16s eax, r13
    add [r14 + LP_XA], eax
    add r13, 2
.yad:
    test r12d, 8
    jz .dev
    add r13, 2
.dev:
    test r12d, 0xF0
    jz .done
    mov rax, [rbx + LB_FACE]
    cmp byte [rax + FONT_VARIED], 0
    je .done
    test r12d, 0x10
    jz .d2
    mov rdi, r13
    call device_at
    push r8
    call device_delta
    pop r8
    call round_fixed_rax
    add [r14 + LP_XO], eax
    add r13, 2
.d2:
    test r12d, 0x20
    jz .d3
    mov rdi, r13
    call device_at
    push r8
    call device_delta
    pop r8
    call round_fixed_rax
    add [r14 + LP_YO], eax
    add r13, 2
.d3:
    test r12d, 0x40
    jz .done
    mov rdi, r13
    call device_at
    push r8
    call device_delta
    pop r8
    call round_fixed_rax
    add [r14 + LP_XA], eax
.done:
    pop r14
    pop r13
    pop r12
    ret

; anchor_get(rsi=Anchor or 0) -> rax x, rcx y (16.16)
anchor_get:
    xor eax, eax
    xor ecx, ecx
    test rsi, rsi
    jz .r
    need rsi, 6, r15, .r
    rd16 edx, rsi
    cmp edx, 1
    jb .r
    cmp edx, 3
    ja .r
    push r12
    push r13
    push r14
    mov r14, rsi
    rd16s eax, r14 + 2
    movsxd r12, eax
    shl r12, 16
    rd16s eax, r14 + 4
    movsxd r13, eax
    shl r13, 16
    cmp edx, 3
    jne .done
    need r14, 10, r15, .done
    mov r8, r14
    lea rdi, [r14 + 6]
    call device_at
    call device_delta
    add r12, rax
    mov r8, r14
    lea rdi, [r14 + 8]
    call device_at
    call device_delta
    add r13, rax
.done:
    mov rax, r12
    mov rcx, r13
    pop r14
    pop r13
    pop r12
.r:
    ret

gpos_single:
    push r12
    mov r12, rsi
    need r12, 6, r15, .no
    mov ecx, 2
    call cur_cov
    cmp eax, -1
    je .no
    rd16 esi, r12 + 4
    rd16 ecx, r12
    cmp ecx, 1
    je .f1
    cmp ecx, 2
    jne .no
    rd16 ecx, r12 + 6
    cmp eax, ecx
    jae .no
    mov ecx, eax
    call value_len
    imul eax, ecx
    lea rdi, [r12 + 8 + rax]
    jmp .apply
.f1:
    lea rdi, [r12 + 6]
.apply:
    push rsi
    push rdi
    call value_len
    pop rdi
    pop rsi
    lea rcx, [rdi + rax]
    cmp rcx, r15
    ja .no
    mov r8, r12
    mov eax, [rbx + LB_IDX]
    pos_at r9, rax
    call apply_value
    inc dword [rbx + LB_IDX]
    mov eax, 1
    pop r12
    ret
.no:
    xor eax, eax
    pop r12
    ret

; gpos_next_input -> eax 1 and IT_IDX of the input iterator at the next
; non-skipped glyph after idx
gpos_next_input:
    push r12
    lea r12, [rbx + LB_ITIN]
    mov eax, [rbx + LB_IDX]
    mov [r12 + IT_IDX], eax
    mov byte [r12 + IT_MFUNC], 0
    mov qword [r12 + IT_GDATA], 0
    call it_next
    pop r12
    ret

gpos_pair:
    push r12
    push r13
    push r14
    push rbp
    sub rsp, 24
    mov r12, rsi
    need r12, 10, r15, .no
    mov ecx, 2
    call cur_cov
    cmp eax, -1
    je .no
    mov [rsp], eax
    call gpos_next_input
    test eax, eax
    jz .no
    mov r13d, [rbx + LB_ITIN + IT_IDX]   ; second glyph position
    rd16 esi, r12 + 4
    call value_len
    mov [rsp + 4], eax                   ; len1 bytes
    rd16 esi, r12 + 6
    call value_len
    mov [rsp + 8], eax                   ; len2 bytes
    rd16 ecx, r12
    cmp ecx, 1
    je .f1
    cmp ecx, 2
    jne .no
    need r12, 16, r15, .no
    lea rdi, [r12 + 8]
    mov rsi, r12
    call off16
    mov rsi, rax
    cur_glyph rax
    mov edi, [rax + LI_CP]
    mov rdx, r15
    call class_get
    mov r14d, eax                        ; class1
    lea rdi, [r12 + 10]
    mov rsi, r12
    call off16
    mov rsi, rax
    info_at rax, r13
    mov edi, [rax + LI_CP]
    mov rdx, r15
    call class_get                       ; class2
    rd16 ecx, r12 + 12
    cmp r14d, ecx
    jae .no
    rd16 ecx, r12 + 14
    cmp eax, ecx
    jae .no
    imul r14d, ecx
    add r14d, eax
    mov eax, [rsp + 4]
    add eax, [rsp + 8]
    imul r14, rax
    lea rbp, [r12 + 16 + r14]            ; record
    lea rcx, [rbp + rax]
    cmp rcx, r15
    ja .no
    mov r14, r12                         ; value base
    jmp .apply
.f1:
    mov eax, [rsp]
    rd16 ecx, r12 + 8
    cmp eax, ecx
    jae .no
    lea rdi, [r12 + 10 + rax*2]
    need rdi, 2, r15, .no
    mov rsi, r12
    call off16
    test rax, rax
    jz .no
    mov r14, rax                         ; PairSet (value base)
    need r14, 2, r15, .no
    rd16 r8d, r14                        ; count
    mov ecx, [rsp + 4]
    add ecx, [rsp + 8]
    add ecx, 2                           ; record size
    mov eax, ecx
    imul eax, r8d
    lea rax, [r14 + 2 + rax]
    cmp rax, r15
    ja .no
    info_at rax, r13
    mov edi, [rax + LI_CP]
    xor r9d, r9d                         ; lo
.bs:
    cmp r9d, r8d
    jae .no
    lea r10d, [r9 + r8]
    shr r10d, 1
    mov eax, r10d
    imul eax, ecx
    lea rbp, [r14 + 2 + rax]
    rd16 eax, rbp
    cmp edi, eax
    je .found
    jb .bslo
    lea r9d, [r10 + 1]
    jmp .bs
.bslo:
    mov r8d, r10d
    jmp .bs
.found:
    add rbp, 2
.apply:
    cmp dword [rsp + 4], 0
    je .second
    rd16 esi, r12 + 4
    mov rdi, rbp
    mov r8, r14
    mov eax, [rbx + LB_IDX]
    pos_at r9, rax
    call apply_value
.second:
    cmp dword [rsp + 8], 0
    je .done
    rd16 esi, r12 + 6
    mov edi, [rsp + 4]
    add rdi, rbp
    mov r8, r14
    pos_at r9, r13
    call apply_value
    inc r13d
.done:
    mov [rbx + LB_IDX], r13d
    mov eax, 1
    jmp .out
.no:
    xor eax, eax
.out:
    add rsp, 24
    pop rbp
    pop r14
    pop r13
    pop r12
    ret

; entry_exit(r12=CursivePos, edi=glyph, ecx=0 entry / 2 exit) -> rax anchor or 0
entry_exit:
    push rcx
    lea rsi, [r12 + 2]
    rd16 eax, rsi
    lea rsi, [r12 + rax]
    test eax, eax
    jz .none
    mov rdx, r15
    call cov_get
    pop rcx
    cmp eax, -1
    je .z
    rd16 edx, r12 + 4
    cmp eax, edx
    jae .z
    lea rdi, [r12 + 6 + rax*4]
    add rdi, rcx
    need rdi, 2, r15, .z
    mov rsi, r12
    jmp off16
.none:
    pop rcx
.z:
    xor eax, eax
    ret

; reverse_cursive_minor_offset(ecx=i, edx=new parent, r8d=nesting)
reverse_cursive:
    cmp r8d, LB_MAX_NESTING
    ja .r
    pos_at rsi, rcx
    mov eax, [rsi + LP_CHAIN]
    test eax, eax
    jz .r
    test dword [rsi + LP_ATYPE], ATTACH_CURSIVE
    jz .r
    mov dword [rsi + LP_CHAIN], 0
    lea edi, [rcx + rax]
    cmp edi, [rbx + LB_LEN]
    jae .r
    cmp edi, edx
    je .r
    push rcx
    push rax
    push rdi
    push rsi
    mov ecx, edi
    inc r8d
    call reverse_cursive
    pop rsi
    pop rdi
    pop rax
    pop rcx
    pos_at r9, rdi
    mov r10d, [rsi + LP_YO]
    neg r10d
    mov [r9 + LP_YO], r10d
    neg eax
    mov [r9 + LP_CHAIN], eax
    mov r10d, [rsi + LP_ATYPE]
    mov [r9 + LP_ATYPE], r10d
.r:
    ret

gpos_cursive:
    push r12
    push r13
    push r14
    push rbp
    sub rsp, 40
    mov r12, rsi
    need r12, 6, r15, .no
    rd16 ecx, r12
    cmp ecx, 1
    jne .no
    cur_glyph rax
    mov edi, [rax + LI_CP]
    xor ecx, ecx
    call entry_exit
    test rax, rax
    jz .no
    mov r13, rax                          ; entry anchor of cur
    push r12
    lea r12, [rbx + LB_ITIN]
    mov eax, [rbx + LB_IDX]
    mov [r12 + IT_IDX], eax
    mov byte [r12 + IT_MFUNC], 0
    mov qword [r12 + IT_GDATA], 0
    call it_prev
    mov ebp, [r12 + IT_IDX]               ; i
    pop r12
    test eax, eax
    jz .no
    info_at rax, rbp
    mov edi, [rax + LI_CP]
    mov ecx, 2
    call entry_exit
    test rax, rax
    jz .no
    mov rsi, rax
    call anchor_get
    mov [rsp + 0], rax                    ; exit_x
    mov [rsp + 8], rcx                    ; exit_y
    mov rsi, r13
    call anchor_get
    mov [rsp + 16], rax                   ; entry_x
    mov [rsp + 24], rcx                   ; entry_y
    mov r14d, [rbx + LB_IDX]              ; j
    pos_at r8, rbp
    pos_at r9, r14
    cmp dword [rbx + LB_DIR], 0
    jne .rtl
    mov rax, [rsp + 0]
    call round_fixed_rax
    add eax, [r8 + LP_XO]
    mov [r8 + LP_XA], eax
    mov rax, [rsp + 16]
    call round_fixed_rax
    add eax, [r9 + LP_XO]
    sub [r9 + LP_XA], eax
    sub [r9 + LP_XO], eax
    jmp .cross
.rtl:
    mov rax, [rsp + 0]
    call round_fixed_rax
    add eax, [r8 + LP_XO]
    sub [r8 + LP_XA], eax
    sub [r8 + LP_XO], eax
    mov rax, [rsp + 16]
    call round_fixed_rax
    add eax, [r9 + LP_XO]
    mov [r9 + LP_XA], eax
.cross:
    mov rax, [rsp + 24]
    sub rax, [rsp + 8]
    call round_fixed_rax
    mov [rsp + 32], eax                   ; y_offset
    mov ecx, ebp                          ; child
    mov edx, r14d                         ; parent
    test dword [rbx + LB_LPROPS], LF_RTL
    jnz .keep
    xchg ecx, edx
    neg dword [rsp + 32]
.keep:
    push rcx
    push rdx
    xor r8d, r8d
    call reverse_cursive
    pop rdx
    pop rcx
    pos_at r8, rcx
    pos_at r9, rdx
    mov eax, edx
    sub eax, ecx
    mov [r8 + LP_CHAIN], eax
    mov dword [r8 + LP_ATYPE], ATTACH_CURSIVE
    or dword [rbx + LB_SCRATCH], LBS_ATTACHMENT
    mov eax, [rsp + 32]
    mov [r8 + LP_YO], eax
    mov eax, [r9 + LP_CHAIN]
    add eax, [r8 + LP_CHAIN]
    jnz .sep
    cmp dword [r9 + LP_CHAIN], 0
    je .sep
    mov dword [r9 + LP_CHAIN], 0
    mov dword [r9 + LP_YO], 0
.sep:
    inc dword [rbx + LB_IDX]
    mov eax, 1
    jmp .out
.no:
    xor eax, eax
.out:
    add rsp, 40
    pop rbp
    pop r14
    pop r13
    pop r12
    ret

; mark_attach(r12=MarkArray, eax=mark index, rdx=AnchorMatrix, ecx=row,
; r8d=class count, r9d=glyph position) -> eax (MarkArray::apply)
mark_attach:
    push r13
    push r14
    push rbp
    sub rsp, 48
    mov [rsp + 0], r9d
    test r12, r12
    jz .no
    test rdx, rdx
    jz .no
    need r12, 2, r15, .no
    rd16 r10d, r12
    cmp eax, r10d
    jae .no
    lea r10, [r12 + 2 + rax*4]
    need r10, 4, r15, .no
    rd16 r11d, r10                         ; mark class
    cmp r11d, r8d
    jae .no
    mov [rsp + 40], r11d
    mov r13, rdx
    need r13, 2, r15, .no
    rd16 eax, r13                          ; rows
    cmp ecx, eax
    jae .no
    imul ecx, r8d
    add ecx, [rsp + 40]
    lea rdi, [r13 + 2 + rcx*2]
    need rdi, 2, r15, .no
    mov rsi, r13
    call off16
    test rax, rax
    jz .no
    mov r14, rax                           ; base anchor
    lea rdi, [r10 + 2]
    mov rsi, r12
    call off16
    mov rsi, rax
    call anchor_get                        ; mark anchor
    mov [rsp + 8], rax
    mov [rsp + 16], rcx
    mov rsi, r14
    call anchor_get                        ; base anchor
    mov [rsp + 24], rax
    mov [rsp + 32], rcx
    ; resolve_cross_offset
    mov ecx, [rsp + 0]
    pos_at rsi, rcx
    mov ebp, [rsi + LP_YO]
    mov edx, 1
.cross:
    cmp edx, [rbx + LB_LEN]
    jae .crossd
    test dword [rsi + LP_ATYPE], ATTACH_CURSIVE
    jz .crossd
    mov eax, [rsi + LP_CHAIN]
    test eax, eax
    jz .crossd
    add ecx, eax
    cmp ecx, [rbx + LB_LEN]
    jae .crossd
    pos_at rsi, rcx
    add ebp, [rsi + LP_YO]
    inc edx
    jmp .cross
.crossd:
    mov eax, [rbx + LB_IDX]
    pos_at r9, rax
    mov ecx, [rsp + 0]
    sub ecx, eax
    mov [r9 + LP_CHAIN], ecx
    mov dword [r9 + LP_ATYPE], ATTACH_MARK
    mov rax, [rsp + 24]
    sub rax, [rsp + 8]
    call round_fixed_rax
    mov [r9 + LP_XO], eax
    mov rax, [rsp + 32]
    sub rax, [rsp + 16]
    call round_fixed_rax
    add eax, ebp
    mov [r9 + LP_YO], eax
    or dword [rbx + LB_SCRATCH], LBS_ATTACHMENT
    inc dword [rbx + LB_IDX]
    mov eax, 1
    jmp .out
.no:
    xor eax, eax
.out:
    add rsp, 48
    pop rbp
    pop r14
    pop r13
    ret

; accept(ecx=index) -> eax (HarfBuzz MarkBasePosFormat1::accept)
mark_base_accept:
    info_at rsi, rcx
    test word [rsi + LI_GPROPS], GP_MULTIPLIED
    jz .yes
    call lig_comp
    test eax, eax
    jz .yes
    test ecx, ecx
    jz .yes
    lea rdi, [rsi - LI_SIZE]
    test word [rdi + LI_GPROPS], GP_MARK
    jnz .yes
    test word [rdi + LI_GPROPS], GP_MULTIPLIED
    jz .yes
    mov r8d, eax                           ; comp(idx)
    movzx eax, byte [rsi + LI_LIGPROPS]
    shr eax, 5
    movzx edx, byte [rdi + LI_LIGPROPS]
    shr edx, 5
    cmp eax, edx
    jne .yes
    push rsi
    mov rsi, rdi
    call lig_comp
    pop rsi
    inc eax
    cmp r8d, eax
    jne .yes
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret

; find_last_base(r13=base/ligature coverage) -> eax index or -1
find_last_base:
    push r12
    push rbp
    lea r12, [rbx + LB_ITIN]
    mov dword [r12 + IT_PROPS], LF_IGNORE_MARKS
    mov byte [r12 + IT_MFUNC], 0
    mov qword [r12 + IT_GDATA], 0
    mov eax, [rbx + LB_IDX]
    cmp [rbx + LB_LASTBASEU], eax
    jbe .scan0
    mov dword [rbx + LB_LASTBASEU], 0
    mov dword [rbx + LB_LASTBASE], -1
.scan0:
    mov ebp, [rbx + LB_IDX]
.scan:
    cmp ebp, [rbx + LB_LASTBASEU]
    jbe .done
    lea ecx, [rbp - 1]
    info_at rsi, rcx
    call it_match
    test eax, eax
    jnz .next
    lea ecx, [rbp - 1]
    call mark_base_accept
    test eax, eax
    jnz .match
    lea ecx, [rbp - 1]
    info_at rax, rcx
    mov edi, [rax + LI_CP]
    mov rsi, r13
    mov rdx, r15
    call cov_get
    cmp eax, -1
    je .next
.match:
    lea eax, [rbp - 1]
    mov [rbx + LB_LASTBASE], eax
    jmp .done
.next:
    dec ebp
    jmp .scan
.done:
    mov eax, [rbx + LB_IDX]
    mov [rbx + LB_LASTBASEU], eax
    mov eax, [rbx + LB_LASTBASE]
    pop rbp
    pop r12
    ret

; mark_common(rsi=subtable) -> eax mark coverage index or -1; r13 = second
; coverage, r14 = second array; [rbx] state; ecx = class count
gpos_markbase:
    push r12
    push r13
    push r14
    push rbp
    mov rbp, rsi
    need rbp, 12, r15, .no
    rd16 ecx, rbp
    cmp ecx, 1
    jne .no
    mov rsi, rbp
    mov ecx, 2
    call cur_cov
    cmp eax, -1
    je .no
    push rax
    lea rdi, [rbp + 4]
    mov rsi, rbp
    call off16
    mov r13, rax
    call find_last_base
    pop r14                               ; mark index
    cmp eax, -1
    je .no
    mov r12d, eax                         ; base position
    info_at rax, r12
    mov edi, [rax + LI_CP]
    mov rsi, r13
    mov rdx, r15
    call cov_get
    cmp eax, -1
    je .no
    mov ecx, eax                          ; row
    push rcx
    lea rdi, [rbp + 10]
    mov rsi, rbp
    call off16
    mov rdx, rax                          ; base array
    lea rdi, [rbp + 8]
    mov rsi, rbp
    push rdx
    call off16
    pop rdx
    pop rcx
    mov r9d, r12d
    mov r12, rax                          ; mark array
    rd16 r8d, rbp + 6
    mov eax, r14d
    call mark_attach
    jmp .out
.no:
    xor eax, eax
.out:
    pop rbp
    pop r14
    pop r13
    pop r12
    ret

gpos_marklig:
    push r12
    push r13
    push r14
    push rbp
    mov rbp, rsi
    need rbp, 12, r15, .no
    rd16 ecx, rbp
    cmp ecx, 1
    jne .no
    mov rsi, rbp
    mov ecx, 2
    call cur_cov
    cmp eax, -1
    je .no
    push rax
    lea rdi, [rbp + 4]
    mov rsi, rbp
    call off16
    mov r13, rax
    call find_last_base
    pop r14
    cmp eax, -1
    je .no
    mov r12d, eax
    info_at rax, r12
    mov edi, [rax + LI_CP]
    mov rsi, r13
    mov rdx, r15
    call cov_get
    cmp eax, -1
    je .no
    mov r13d, eax                         ; ligature index
    lea rdi, [rbp + 10]
    mov rsi, rbp
    call off16
    test rax, rax
    jz .no
    need rax, 2, r15, .no
    rd16 ecx, rax
    cmp r13d, ecx
    jae .no
    lea rdi, [rax + 2 + r13*2]
    need rdi, 2, r15, .no
    mov rsi, rax
    call off16
    test rax, rax
    jz .no
    mov r13, rax                          ; LigatureAttach
    need r13, 2, r15, .no
    rd16 ecx, r13                         ; component count
    test ecx, ecx
    jz .no
    ; component index
    info_at rsi, r12
    call lig_id
    mov r8d, eax                          ; lig_id of the ligature
    cur_glyph rsi
    call lig_id
    mov r9d, eax                          ; mark lig id
    call lig_comp                         ; mark comp
    test r8d, r8d
    jz .last
    cmp r8d, r9d
    jne .last
    test eax, eax
    jz .last
    cmp eax, ecx
    jbe .mc
    mov eax, ecx
.mc:
    lea ecx, [rax - 1]
    jmp .attach
.last:
    dec ecx
.attach:
    push rcx
    lea rdi, [rbp + 8]
    mov rsi, rbp
    call off16
    pop rcx
    mov rdx, r13
    mov r9d, r12d
    mov r12, rax
    rd16 r8d, rbp + 6
    mov eax, r14d
    call mark_attach
    jmp .out
.no:
    xor eax, eax
.out:
    pop rbp
    pop r14
    pop r13
    pop r12
    ret

gpos_markmark:
    push r12
    push r13
    push r14
    push rbp
    mov rbp, rsi
    need rbp, 12, r15, .no
    rd16 ecx, rbp
    cmp ecx, 1
    jne .no
    mov rsi, rbp
    mov ecx, 2
    call cur_cov
    cmp eax, -1
    je .no
    mov r14d, eax                         ; mark1 index
    lea r12, [rbx + LB_ITIN]
    mov eax, [rbx + LB_IDX]
    mov [r12 + IT_IDX], eax
    mov eax, [rbx + LB_LPROPS]
    and eax, not LF_IGNORE_FLAGS
    mov [r12 + IT_PROPS], eax
    mov byte [r12 + IT_MFUNC], 0
    mov qword [r12 + IT_GDATA], 0
    call it_prev
    test eax, eax
    jz .no
    mov r13d, [r12 + IT_IDX]              ; j
    info_at rsi, r13
    test word [rsi + LI_GPROPS], GP_MARK
    jz .no
    call lig_id
    mov r8d, eax                          ; id2
    call lig_comp
    mov r9d, eax                          ; comp2
    cur_glyph rsi
    call lig_id
    mov r10d, eax                         ; id1
    call lig_comp                         ; comp1
    cmp r10d, r8d
    jne .diff
    test r10d, r10d
    jz .good
    cmp eax, r9d
    je .good
    jmp .no
.diff:
    test r10d, r10d
    jz .d2
    test eax, eax
    jz .good
.d2:
    test r8d, r8d
    jz .no
    test r9d, r9d
    jz .good
    jmp .no
.good:
    lea rdi, [rbp + 4]
    mov rsi, rbp
    call off16
    mov rsi, rax
    info_at rax, r13
    mov edi, [rax + LI_CP]
    mov rdx, r15
    call cov_get
    cmp eax, -1
    je .no
    mov ecx, eax
    push rcx
    lea rdi, [rbp + 10]
    mov rsi, rbp
    call off16
    push rax
    lea rdi, [rbp + 8]
    mov rsi, rbp
    call off16
    pop rdx
    pop rcx
    mov r12, rax
    mov r9d, r13d
    rd16 r8d, rbp + 6
    mov eax, r14d
    call mark_attach
    jmp .out
.no:
    xor eax, eax
.out:
    pop rbp
    pop r14
    pop r13
    pop r12
    ret

; propagate(ecx=i, edx=nesting) (HarfBuzz propagate_attachment_offsets)
propagate:
    pos_at rsi, rcx
    mov eax, [rsi + LP_CHAIN]
    mov r8d, [rsi + LP_ATYPE]
    mov dword [rsi + LP_CHAIN], 0
    lea edi, [rcx + rax]
    cmp edi, [rbx + LB_LEN]
    jae .r
    test edx, edx
    jz .r
    pos_at r9, rdi
    cmp dword [r9 + LP_CHAIN], 0
    je .self
    push rcx
    push rdx
    push rdi
    push r8
    mov ecx, edi
    dec edx
    call propagate
    pop r8
    pop rdi
    pop rdx
    pop rcx
    pos_at rsi, rcx
    pos_at r9, rdi
.self:
    test r8d, ATTACH_CURSIVE
    jz .mark
    mov eax, [r9 + LP_YO]
    add [rsi + LP_YO], eax
    ret
.mark:
    mov eax, [r9 + LP_XO]
    add [rsi + LP_XO], eax
    cmp edi, ecx
    jae .after
    cmp dword [rbx + LB_DIR], 0
    jne .bk
    mov edx, edi
.f:
    cmp edx, ecx
    jae .r
    pos_at r9, rdx
    mov eax, [r9 + LP_XA]
    sub [rsi + LP_XO], eax
    inc edx
    jmp .f
.bk:
    lea edx, [rdi + 1]
.b:
    cmp edx, ecx
    ja .r
    pos_at r9, rdx
    mov eax, [r9 + LP_XA]
    add [rsi + LP_XO], eax
    inc edx
    jmp .b
.after:
    cmp dword [rbx + LB_DIR], 0
    jne .bk2
    mov edx, ecx
.f2:
    cmp edx, edi
    jae .r
    pos_at r9, rdx
    mov eax, [r9 + LP_XA]
    add [rsi + LP_XO], eax
    inc edx
    jmp .f2
.bk2:
    lea edx, [rcx + 1]
.b2:
    cmp edx, edi
    ja .r
    pos_at r9, rdx
    mov eax, [r9 + LP_XA]
    sub [rsi + LP_XO], eax
    inc edx
    jmp .b2
.r:
    ret

; run_table(r13d=table index) -> applies the compiled lookups in order
run_table:
    mov rax, [rbx + LB_TABLE + r13*8]
    test rax, rax
    jz .done
    mov [rbx + LB_TBASE], rax
    mov r15, [rbx + LB_TABLE_END + r13*8]
    mov [rbx + LB_TEND], r15
    mov [rbx + LB_TINDEX], r13d
    mov dword [rbx + LB_NEST], LB_MAX_NESTING
    mov dword [rbx + LB_DEPTH], 0
    xor r12d, r12d
.l:
    cmp r12d, [rbx + LB_NLOOK + r13*4]
    jae .done
    cmp dword [rbx + LB_FAIL], 0
    jne .done
    mov rax, r13
    imul rax, LB_MAX_LOOKUPS * CL_SIZE
    imul ecx, r12d, CL_SIZE
    add rax, rcx
    lea rsi, [rbx + LB_LOOKUPS + rax]
    inc r12d
    mov eax, [rsi + CL_MASK]
    mov [rbx + LB_LMASK], eax
    mov al, [rsi + CL_ZWJ]
    mov [rbx + LB_AZWJ], al
    mov al, [rsi + CL_ZWNJ]
    mov [rbx + LB_AZWNJ], al
    mov al, [rsi + CL_RANDOM]
    mov [rbx + LB_RANDOMF], al
    mov dword [rbx + LB_LASTBASE], -1
    mov dword [rbx + LB_LASTBASEU], 0
    mov ecx, [rsi + CL_INDEX]
    call apply_string
    jmp .l
.done:
    ret

; layout_substitute(rdi=lb) -> eax 0 / LBE_*
layout_substitute:
    push rbx
    push r12
    push r13
    push r15
    mov rbx, rdi
    xor r13d, r13d
    call run_table
    mov eax, [rbx + LB_FAIL]
    pop r15
    pop r13
    pop r12
    pop rbx
    ret

; layout_position(rdi=lb) -> eax 0 / LBE_*.  Positions must hold default
; advances with zero offsets and chains; offsets of attached glyphs are
; relative to their parents until layout_finish_offsets.
layout_position:
    push rbx
    push r12
    push r13
    push r15
    mov rbx, rdi
    and dword [rbx + LB_SCRATCH], not LBS_ATTACHMENT
    mov r13d, 1
    call run_table
    mov eax, [rbx + LB_FAIL]
    pop r15
    pop r13
    pop r12
    pop rbx
    ret

; layout_finish_offsets(rdi=lb): accumulate attachment offsets (cursive
; chains and marks onto their bases) after mark advances were zeroed.
layout_finish_offsets:
    push rbx
    push r12
    push r13
    push r15
    mov rbx, rdi
    test dword [rbx + LB_SCRATCH], LBS_ATTACHMENT
    jz .done
    cmp dword [rbx + LB_DIR], 0
    jne .rev
    xor r12d, r12d
.fw:
    cmp r12d, [rbx + LB_LEN]
    jae .done
    pos_at rax, r12
    cmp dword [rax + LP_CHAIN], 0
    je .fn
    mov ecx, r12d
    mov edx, LB_MAX_NESTING
    call propagate
.fn:
    inc r12d
    jmp .fw
.rev:
    mov r12d, [rbx + LB_LEN]
.rv:
    test r12d, r12d
    jz .done
    dec r12d
    pos_at rax, r12
    cmp dword [rax + LP_CHAIN], 0
    je .rv
    mov ecx, r12d
    mov edx, LB_MAX_NESTING
    call propagate
    jmp .rv
.done:
    mov eax, [rbx + LB_FAIL]
    pop r15
    pop r13
    pop r12
    pop rbx
    ret

section '.rodata' align 8
align 8
gsub_handlers:
    dq 0, gsub_single, gsub_multiple, gsub_alternate, gsub_ligature
    dq context_apply, chain_apply, 0, gsub_reverse
gpos_handlers:
    dq 0, gpos_single, gpos_pair, gpos_cursive, gpos_markbase
    dq gpos_marklig, gpos_markmark, context_apply, chain_apply
