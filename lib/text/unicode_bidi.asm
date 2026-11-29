; unicode_bidi.asm - Unicode 18.0.0 Bidirectional Algorithm (UAX #9).
;
; Pure library: no writable module state.  The caller supplies decoded code
; points, the resolved-level output, an optional reorder output, and a
; 12-bytes-per-code-point work area.

format ELF64
use64

include 'unicode_bidi.inc'

public unicode_bidi
public unicode_bidi_mirror
public unicode_bidi_class

section '.text' executable

; unicode_bidi_class(edi=code point) -> eax Bidi_Class (BC_*).
; Clobbers rax, rcx, rdx, r8-r11.
unicode_bidi_class:
    mov eax, edi
    xor r8d, r8d
    mov r9d, BIDI_RANGE_COUNT - 1
    lea r10, [bidi_ranges]
.loop:
    cmp r8d, r9d
    jg .miss
    mov r11d, r8d
    add r11d, r9d
    shr r11d, 1
    mov ecx, r11d
    imul ecx, 12
    mov edx, [r10 + rcx + 0]
    cmp eax, edx
    jb .lower
    mov edx, [r10 + rcx + 4]
    cmp eax, edx
    ja .higher
    mov eax, [r10 + rcx + 8]
    ret
.lower:
    lea r9d, [r11d - 1]
    jmp .loop
.higher:
    lea r8d, [r11d + 1]
    jmp .loop
.miss:
    mov eax, BC_L
    ret

; Canonical-equivalence normalization for the two CJK-compatible brackets.
bidi_bracket_cp:
    mov eax, edi
    cmp eax, 0x2329
    jne .not_2329
    mov eax, 0x3008
    ret
.not_2329:
    cmp eax, 0x232A
    jne .done
    mov eax, 0x3009
.done:
    ret

; edi = normalized code point.
; eax = paired code point, edx = 0 open / 1 close; eax=-1 if absent.
bidi_bracket:
    mov eax, edi
    xor r8d, r8d
    mov r9d, BIDI_BRACKET_COUNT - 1
    lea r10, [bidi_brackets]
.loop:
    cmp r8d, r9d
    jg .miss
    mov r11d, r8d
    add r11d, r9d
    shr r11d, 1
    mov ecx, r11d
    imul ecx, 12
    mov edx, [r10 + rcx + 0]
    cmp eax, edx
    jb .lower
    ja .higher
    mov eax, [r10 + rcx + 4]
    mov edx, [r10 + rcx + 8]
    ret
.lower:
    lea r9d, [r11d - 1]
    jmp .loop
.higher:
    lea r8d, [r11d + 1]
    jmp .loop
.miss:
    mov eax, -1
    ret

; eax=1 if edi is an NI type for N1/N2.
bidi_is_ni:
    cmp edi, BC_B
    je .yes
    cmp edi, BC_S
    je .yes
    cmp edi, BC_WS
    je .yes
    cmp edi, BC_ON
    je .yes
    cmp edi, BC_LRI
    je .yes
    cmp edi, BC_RLI
    je .yes
    cmp edi, BC_FSI
    je .yes
    cmp edi, BC_PDI
    je .yes
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret

; edi=index, rsi=count, rdx=class-array base, rcx=match-array base.
; eax=0 for LTR, 1 for RTL.
bidi_fsi_direction:
    push rbx
    mov ebx, edi
    inc ebx
    mov r8d, [rcx + rdi*4]
    xor r9d, r9d
.loop:
    cmp ebx, esi
    jae .ltr
    cmp r8d, -1
    je .no_limit
    cmp ebx, r8d
    jae .ltr
.no_limit:
    movzx eax, byte [rdx + rbx]
    cmp eax, BC_LRI
    je .nested
    cmp eax, BC_RLI
    je .nested
    cmp eax, BC_FSI
    je .nested
    cmp eax, BC_PDI
    jne .strong
    test r9d, r9d
    jz .next
    dec r9d
    jmp .next
.nested:
    inc r9d
    jmp .next
.strong:
    test r9d, r9d
    jnz .next
    cmp eax, BC_L
    je .ltr
    cmp eax, BC_R
    je .rtl
    cmp eax, BC_AL
    je .rtl
.next:
    inc ebx
    jmp .loop
.ltr:
    xor eax, eax
    pop rbx
    ret
.rtl:
    mov eax, 1
    pop rbx
    ret

; unicode_bidi_mirror(edi=cp) -> eax mirrored cp or -1.
unicode_bidi_mirror:
    mov eax, edi
    xor r8d, r8d
    mov r9d, BIDI_MIRROR_COUNT - 1
    lea r10, [bidi_mirror_map]
.loop:
    cmp r8d, r9d
    jg .miss
    mov r11d, r8d
    add r11d, r9d
    shr r11d, 1
    mov ecx, r11d
    shl ecx, 3
    mov edx, [r10 + rcx + 0]
    cmp eax, edx
    jb .lower
    ja .higher
    mov eax, [r10 + rcx + 4]
    ret
.lower:
    lea r9d, [r11d - 1]
    jmp .loop
.higher:
    lea r8d, [r11d + 1]
    jmp .loop
.miss:
    mov eax, -1
    ret

; unicode_bidi(rdi=context)
unicode_bidi:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 2568

    test rdi, rdi
    jz .no_context
    mov rbx, rdi
    mov eax, [rbx + BIDI_BASE]
    cmp eax, 1
    jbe .base_ok
    cmp eax, BIDI_AUTO
    jne .einvalid
.base_ok:
    mov r12, [rbx + BIDI_CP]
    mov r14d, [rbx + BIDI_COUNT]
    mov r13, [rbx + BIDI_LEVELS]
    test r14d, r14d
    jz .empty
    test r12, r12
    jz .einvalid
    test r13, r13
    jz .einvalid
    mov r15, [rbx + BIDI_WORK]
    test r15, r15
    jz .ework
    mov ecx, [rbx + BIDI_WORKCAP]
    mov rax, r14
    imul rax, 12
    cmp rax, rcx
    ja .ework
    mov rax, [rbx + BIDI_ORDER]
    mov [rsp + 0], rax

    xor ecx, ecx
.init:
    cmp ecx, r14d
    jae .init_done
    mov edi, [r12 + rcx*4]
    mov [rsp + 100], ecx
    call unicode_bidi_class
    mov ecx, [rsp + 100]
    mov [r15 + rcx], al
    lea rdx, [r15 + r14]
    mov [rdx + rcx], al
    lea rdx, [r15 + r14*2]
    mov byte [rdx + rcx], 0
    lea rdx, [r15 + r14*4]
    mov dword [rdx + rcx*4], -1
    mov byte [r13 + rcx], 0
    inc ecx
    jmp .init
.init_done:

; P2/P3 determination of the paragraph level.
    mov eax, [rbx + BIDI_BASE]
    cmp eax, BIDI_AUTO
    jne .base_fixed
    xor edx, edx
    xor ecx, ecx
.scan_base:
    cmp ecx, r14d
    jae .base_default
    movzx eax, byte [r15 + rcx]
    cmp eax, BC_LRI
    je .base_nested
    cmp eax, BC_RLI
    je .base_nested
    cmp eax, BC_FSI
    je .base_nested
    cmp eax, BC_PDI
    jne .base_strong
    test edx, edx
    jz .base_next
    dec edx
    jmp .base_next
.base_nested:
    inc edx
    jmp .base_next
.base_strong:
    test edx, edx
    jnz .base_next
    cmp eax, BC_L
    je .base_ltr
    cmp eax, BC_R
    je .base_rtl
    cmp eax, BC_AL
    je .base_rtl
.base_next:
    inc ecx
    jmp .scan_base
.base_ltr:
    xor eax, eax
    jmp .base_fixed
.base_rtl:
    mov eax, 1
    jmp .base_fixed
.base_default:
    xor eax, eax
.base_fixed:
    mov [rbx + BIDI_PARALEVEL], eax
    mov [rsp + 120], eax

; Textual isolate matching, used by BD13 and by FSI direction.
    xor ecx, ecx
    xor edx, edx
.match_scan:
    cmp edx, r14d
    jae .match_done
    movzx eax, byte [r15 + rdx]
    cmp eax, BC_LRI
    je .match_push
    cmp eax, BC_RLI
    je .match_push
    cmp eax, BC_FSI
    je .match_push
    cmp eax, BC_PDI
    jne .match_next
    test ecx, ecx
    jz .match_next
    dec ecx
    lea r8, [r15 + r14*8]
    mov r9d, [r8 + rcx*4]
    lea r10, [r15 + r14*4]
    mov [r10 + r9*4], edx
    mov [r10 + rdx*4], r9d
    lea r10, [r15 + r14*2]
    or byte [r10 + r9], BIDI_F_MATCHED
    or byte [r10 + rdx], BIDI_F_MATCHED
    jmp .match_next
.match_push:
    lea r8, [r15 + r14*8]
    mov [r8 + rcx*4], edx
    inc ecx
.match_next:
    inc edx
    jmp .match_scan
.match_done:

; X1-X8 explicit levels.
    mov eax, [rsp + 120]
    mov [rsp + 76], eax
    mov dword [rsp + 80], 0
    mov dword [rsp + 84], 1
    mov dword [rsp + 88], 0
    mov dword [rsp + 92], 0
    mov dword [rsp + 96], 0
    mov byte [rsp + 256], al
    mov byte [rsp + 257], 0
    mov byte [rsp + 258], 0
    xor ecx, ecx
.explicit:
    cmp ecx, r14d
    jae .explicit_done
    mov [rsp + 100], ecx
    movzx eax, byte [r15 + rcx]
    cmp eax, BC_B
    je .ex_b
    cmp eax, BC_BN
    je .ex_removed
    cmp eax, BC_RLE
    je .ex_embed
    cmp eax, BC_LRE
    je .ex_embed
    cmp eax, BC_RLO
    je .ex_embed
    cmp eax, BC_LRO
    je .ex_embed
    cmp eax, BC_RLI
    je .ex_isolate
    cmp eax, BC_LRI
    je .ex_isolate
    cmp eax, BC_FSI
    je .ex_isolate
    cmp eax, BC_PDI
    je .ex_pdi
    cmp eax, BC_PDF
    je .ex_pdf
    mov eax, [rsp + 76]
    mov [r13 + rcx], al
    mov edx, [rsp + 80]
    test edx, edx
    jz .ex_next
    cmp edx, 1
    jne .ex_override_r
    mov byte [r15 + rcx], BC_L
    jmp .ex_next
.ex_override_r:
    mov byte [r15 + rcx], BC_R
    jmp .ex_next
.ex_b:
    mov eax, [rsp + 120]
    mov [r13 + rcx], al
    jmp .ex_next
.ex_removed:
    lea rdx, [r15 + r14*2]
    or byte [rdx + rcx], BIDI_F_REMOVED
    mov eax, [rsp + 76]
    mov [r13 + rcx], al
    jmp .ex_next

.ex_embed:
    lea rdx, [r15 + r14*2]
    or byte [rdx + rcx], BIDI_F_REMOVED
    mov r8d, [rsp + 76]
    mov [r13 + rcx], r8b
    movzx edx, byte [r15 + rcx]
    cmp edx, BC_RLE
    je .embed_odd
    cmp edx, BC_RLO
    je .embed_odd
    lea r9d, [r8d + 2]
    and r9d, -2
    jmp .embed_level
.embed_odd:
    lea r9d, [r8d + 1]
    or r9d, 1
.embed_level:
    mov eax, [rsp + 92]
    or eax, [rsp + 96]
    jnz .embed_overflow
    cmp r9d, 125
    ja .embed_overflow
    mov r11d, 0
    movzx edx, byte [r15 + rcx]
    cmp edx, BC_LRO
    jne .embed_not_l
    mov r11d, 1
.embed_not_l:
    cmp edx, BC_RLO
    jne .embed_not_r
    mov r11d, 2
.embed_not_r:
    mov eax, [rsp + 84]
    lea r10, [rsp + 256]
    mov [r10 + rax*8 + 0], r9b
    mov [r10 + rax*8 + 1], r11b
    mov byte [r10 + rax*8 + 2], 0
    inc dword [rsp + 84]
    mov [rsp + 76], r9d
    mov [rsp + 80], r11d
    jmp .ex_next
.embed_overflow:
    cmp dword [rsp + 92], 0
    jne .ex_next
    inc dword [rsp + 96]
    jmp .ex_next

.ex_isolate:
    mov r8d, [rsp + 76]
    mov [r13 + rcx], r8b
    ; Resolve the isolate direction before an override changes the type.
    xor r11d, r11d
    lea rdx, [r15 + r14]
    movzx eax, byte [rdx + rcx]
    cmp eax, BC_FSI
    jne .iso_plain_dir
    mov edi, ecx
    mov esi, r14d
    lea rdx, [r15]
    lea rcx, [r15 + r14*4]
    call bidi_fsi_direction
    mov ecx, [rsp + 100]
    mov r8d, [rsp + 76]
    mov r11d, eax
    jmp .iso_apply_override
.iso_plain_dir:
    movzx eax, byte [r15 + rcx]
    cmp eax, BC_RLI
    jne .iso_apply_override
    mov r11d, 1
.iso_apply_override:
    mov edx, [rsp + 80]
    test edx, edx
    jz .iso_override_done
    cmp edx, 1
    jne .iso_set_r
    mov byte [r15 + rcx], BC_L
    jmp .iso_override_done
.iso_set_r:
    mov byte [r15 + rcx], BC_R
.iso_override_done:
    test r11d, r11d
    jnz .iso_odd
    lea r9d, [r8d + 2]
    and r9d, -2
    jmp .iso_level
.iso_odd:
    lea r9d, [r8d + 1]
    or r9d, 1
.iso_level:
    mov eax, [rsp + 92]
    or eax, [rsp + 96]
    jnz .iso_overflow
    cmp r9d, 125
    ja .iso_overflow
    inc dword [rsp + 88]
    lea r10, [r15 + r14*2]
    or byte [r10 + rcx], BIDI_F_VALID
    mov eax, [rsp + 84]
    lea r10, [rsp + 256]
    mov [r10 + rax*8 + 0], r9b
    mov byte [r10 + rax*8 + 1], 0
    mov byte [r10 + rax*8 + 2], 1
    inc dword [rsp + 84]
    mov [rsp + 76], r9d
    mov dword [rsp + 80], 0
    jmp .ex_next
.iso_overflow:
    inc dword [rsp + 92]
    jmp .ex_next

.ex_pdi:
    cmp dword [rsp + 92], 0
    jle .pdi_valid_check
    dec dword [rsp + 92]
    jmp .pdi_set
.pdi_valid_check:
    cmp dword [rsp + 88], 0
    jle .pdi_set
    mov dword [rsp + 96], 0
.pdi_pop_embed:
    cmp dword [rsp + 84], 1
    jle .pdi_pop_isolate
    mov eax, [rsp + 84]
    lea r10, [rsp + 256]
    cmp byte [r10 + rax*8 - 6], 0
    jne .pdi_pop_isolate
    dec dword [rsp + 84]
    jmp .pdi_pop_embed
.pdi_pop_isolate:
    dec dword [rsp + 84]
    dec dword [rsp + 88]
.pdi_set:
    mov eax, [rsp + 84]
    lea r10, [rsp + 256]
    movzx edx, byte [r10 + rax*8 - 8]
    mov [r13 + rcx], dl
    mov [rsp + 76], edx
    movzx edx, byte [r10 + rax*8 - 7]
    mov [rsp + 80], edx
    test edx, edx
    jz .ex_next
    cmp edx, 1
    jne .pdi_r
    mov byte [r15 + rcx], BC_L
    jmp .ex_next
.pdi_r:
    mov byte [r15 + rcx], BC_R
    jmp .ex_next

.ex_pdf:
    lea rdx, [r15 + r14*2]
    or byte [rdx + rcx], BIDI_F_REMOVED
    cmp dword [rsp + 92], 0
    jne .pdf_done
    cmp dword [rsp + 96], 0
    jle .pdf_try_pop
    dec dword [rsp + 96]
    jmp .pdf_done
.pdf_try_pop:
    cmp dword [rsp + 84], 1
    jle .pdf_done
    mov eax, [rsp + 84]
    lea r10, [rsp + 256]
    cmp byte [r10 + rax*8 - 6], 0
    jne .pdf_done
    dec dword [rsp + 84]
    mov eax, [rsp + 84]
    movzx edx, byte [r10 + rax*8 - 8]
    mov [rsp + 76], edx
    movzx edx, byte [r10 + rax*8 - 7]
    mov [rsp + 80], edx
.pdf_done:
    mov eax, [rsp + 76]
    mov [r13 + rcx], al
.ex_next:
    inc dword [rsp + 100]
    mov ecx, [rsp + 100]
    jmp .explicit
.explicit_done:

; Preserve the explicit levels for sos/eos and for implicit-level arithmetic.
; The final level array is mutated per isolating run sequence, but X10 requires
; boundary directions from the levels assigned before that mutation.
    lea rdx, [r15 + r14*2]
    add rdx, r14
    xor ecx, ecx
.copy_xlevels:
    cmp ecx, r14d
    jae .xlevels_done
    mov al, [r13 + rcx]
    mov [rdx + rcx], al
    inc ecx
    jmp .copy_xlevels
.xlevels_done:

; BD13 isolating run sequences.
    lea rax, [r15 + r14*2]
    add rax, r14
    mov [rsp + 112], rax
    mov dword [rsp + 100], 0
.sequence_scan:
    mov ecx, [rsp + 100]
    cmp ecx, r14d
    jae .sequences_done
    lea rdx, [r15 + r14*2]
    test byte [rdx + rcx], BIDI_F_REMOVED
    jnz .seq_next_i
    test byte [rdx + rcx], BIDI_F_DONE
    jnz .seq_next_i
    mov edx, ecx
    dec edx
.prev_nr:
    test edx, edx
    js .run_start
    lea r8, [r15 + r14*2]
    test byte [r8 + rdx], BIDI_F_REMOVED
    jz .prev_found
    dec edx
    jmp .prev_nr
.prev_found:
    mov r9, [rsp + 112]
    movzx eax, byte [r9 + rdx]
    movzx r8d, byte [r9 + rcx]
    cmp eax, r8d
    je .seq_next_i
.run_start:
    xor eax, eax
    mov r11d, ecx
.run_append:
    mov rsi, [rsp + 112]
    movzx r8d, byte [rsi + r11]
    mov r9d, r11d
.append_char:
    cmp r9d, r14d
    jae .append_end
    lea r10, [r15 + r14*2]
    test byte [r10 + r9], BIDI_F_REMOVED
    jnz .append_skip
    mov rsi, [rsp + 112]
    movzx edx, byte [rsi + r9]
    cmp edx, r8d
    jne .append_end
    test byte [r10 + r9], BIDI_F_DONE
    jnz .append_end
    or byte [r10 + r9], BIDI_F_DONE
    lea r10, [r15 + r14*8]
    mov [r10 + rax*4], r9d
    inc eax
.append_skip:
    inc r9d
    jmp .append_char
.append_end:
    test eax, eax
    jz .seq_next_i
    lea r10, [r15 + r14*8]
    mov edx, [r10 + rax*4 - 4]
    movzx r8d, byte [r15 + rdx]
    cmp r8d, BC_LRI
    je .maybe_continue
    cmp r8d, BC_RLI
    je .maybe_continue
    cmp r8d, BC_FSI
    jne .sequence_ready
.maybe_continue:
    lea r10, [r15 + r14*2]
    test byte [r10 + rdx], BIDI_F_VALID
    jz .sequence_ready
    lea r10, [r15 + r14*4]
    mov edx, [r10 + rdx*4]
    test edx, edx
    js .sequence_ready
    lea r10, [r15 + r14*2]
    test byte [r10 + rdx], BIDI_F_DONE
    jnz .sequence_ready
    mov r11d, edx
    jmp .run_append
.sequence_ready:
    mov [rsp + 64], eax

    lea r10, [r15 + r14*8]
    mov edx, [r10 + 0]
    mov rax, [rsp + 112]
    movzx r8d, byte [rax + rdx]
    mov ecx, edx
    dec ecx
.find_prev:
    test ecx, ecx
    js .sos_para
    lea r9, [r15 + r14*2]
    test byte [r9 + rcx], BIDI_F_REMOVED
    jz .sos_prev
    dec ecx
    jmp .find_prev
.sos_prev:
    mov rdx, [rsp + 112]
    movzx eax, byte [rdx + rcx]
    cmp eax, r8d
    jbe .sos_choose
    mov r8d, eax
    jmp .sos_choose
.sos_para:
    mov eax, [rsp + 120]
    cmp eax, r8d
    jbe .sos_choose
    mov r8d, eax
.sos_choose:
    and r8d, 1
    mov [rsp + 68], r8d

    mov eax, [rsp + 64]
    lea r10, [r15 + r14*8]
    mov edx, [r10 + rax*4 - 4]
    mov rax, [rsp + 112]
    movzx r8d, byte [rax + rdx]
    movzx eax, byte [r15 + rdx]
    cmp eax, BC_LRI
    je .eos_lacking
    cmp eax, BC_RLI
    je .eos_lacking
    cmp eax, BC_FSI
    jne .eos_find_next
.eos_lacking:
    lea r9, [r15 + r14*4]
    cmp dword [r9 + rdx*4], 0
    jl .eos_para
.eos_find_next:
    mov ecx, edx
    inc ecx
.eos_next_loop:
    cmp ecx, r14d
    jae .eos_para
    lea r9, [r15 + r14*2]
    test byte [r9 + rcx], BIDI_F_REMOVED
    jz .eos_next
    inc ecx
    jmp .eos_next_loop
.eos_next:
    mov rdx, [rsp + 112]
    movzx eax, byte [rdx + rcx]
    cmp eax, r8d
    jbe .eos_choose
    mov r8d, eax
    jmp .eos_choose
.eos_para:
    mov eax, [rsp + 120]
    cmp eax, r8d
    jbe .eos_choose
    mov r8d, eax
.eos_choose:
    and r8d, 1
    mov [rsp + 72], r8d

    lea rdi, [r15 + r14*8]
    mov esi, [rsp + 64]
    mov edx, [rsp + 68]
    mov ecx, [rsp + 72]
    call bidi_resolve_sequence
    jmp .seq_next_i
.seq_next_i:
    inc dword [rsp + 100]
    jmp .sequence_scan
.sequences_done:

; L1.
    xor ecx, ecx
.l1_scan:
    cmp ecx, r14d
    jae .l1_trailing
    lea rdx, [r15 + r14]
    movzx eax, byte [rdx + rcx]
    cmp eax, BC_B
    je .l1_reset_sep
    cmp eax, BC_S
    jne .l1_next
.l1_reset_sep:
    mov eax, [rsp + 120]
    mov [r13 + rcx], al
    mov edx, ecx
    dec edx
.l1_back:
    test edx, edx
    js .l1_next
    lea r8, [r15 + r14]
    movzx eax, byte [r8 + rdx]
    cmp eax, BC_WS
    je .l1_reset_back
    cmp eax, BC_LRI
    je .l1_reset_back
    cmp eax, BC_RLI
    je .l1_reset_back
    cmp eax, BC_FSI
    je .l1_reset_back
    cmp eax, BC_PDI
    jne .l1_next
.l1_reset_back:
    mov eax, [rsp + 120]
    mov [r13 + rdx], al
    dec edx
    jmp .l1_back
.l1_next:
    inc ecx
    jmp .l1_scan
.l1_trailing:
    mov ecx, r14d
    dec ecx
.l1_trail_loop:
    test ecx, ecx
    js .l1_done
    lea rdx, [r15 + r14]
    movzx eax, byte [rdx + rcx]
    cmp eax, BC_WS
    je .l1_trail_reset
    cmp eax, BC_LRI
    je .l1_trail_reset
    cmp eax, BC_RLI
    je .l1_trail_reset
    cmp eax, BC_FSI
    je .l1_trail_reset
    cmp eax, BC_PDI
    jne .l1_done
.l1_trail_reset:
    mov eax, [rsp + 120]
    mov [r13 + rcx], al
    dec ecx
    jmp .l1_trail_loop
.l1_done:

; L2.
    mov rax, [rsp + 0]
    test rax, rax
    jz .success
    xor ecx, ecx
    xor edx, edx
.order_init:
    cmp ecx, r14d
    jae .order_ready
    lea r8, [r15 + r14*2]
    test byte [r8 + rcx], BIDI_F_REMOVED
    jnz .order_init_next
    mov [rax + rdx*4], ecx
    inc edx
.order_init_next:
    inc ecx
    jmp .order_init
.order_ready:
    mov [rsp + 124], edx
    xor r8d, r8d
    mov r9d, 127
    xor ecx, ecx
.order_levels:
    cmp ecx, [rsp + 124]
    jae .reverse_outer
    mov rax, [rsp + 0]
    mov edx, [rax + rcx*4]
    movzx edx, byte [r13 + rdx]
    cmp edx, r8d
    jbe .not_high
    mov r8d, edx
.not_high:
    test edx, 1
    jz .not_odd
    cmp edx, r9d
    jae .not_odd
    mov r9d, edx
.not_odd:
    inc ecx
    jmp .order_levels
.reverse_outer:
    cmp r8d, r9d
    jb .success
    mov ecx, 0
.reverse_scan:
    cmp ecx, [rsp + 124]
    jae .reverse_next_level
    mov rax, [rsp + 0]
    mov edx, [rax + rcx*4]
    movzx edx, byte [r13 + rdx]
    cmp edx, r8d
    jb .reverse_skip
    mov esi, ecx
.reverse_find_end:
    inc ecx
    cmp ecx, [rsp + 124]
    jae .reverse_run
    mov rax, [rsp + 0]
    mov edx, [rax + rcx*4]
    movzx edx, byte [r13 + rdx]
    cmp edx, r8d
    jae .reverse_find_end
.reverse_run:
    mov edi, ecx
    dec edi
.reverse_swap:
    cmp esi, edi
    jae .reverse_scan
    mov rax, [rsp + 0]
    mov edx, [rax + rsi*4]
    mov r10d, [rax + rdi*4]
    mov [rax + rsi*4], r10d
    mov [rax + rdi*4], edx
    inc esi
    dec edi
    jmp .reverse_swap
.reverse_skip:
    inc ecx
    jmp .reverse_scan
.reverse_next_level:
    dec r8d
    jmp .reverse_outer

.success:
    mov dword [rbx + BIDI_STATUS], BIDI_OK
    mov eax, r14d
    jmp .out
.empty:
    mov dword [rbx + BIDI_STATUS], BIDI_OK
    mov dword [rbx + BIDI_PARALEVEL], 0
    xor eax, eax
    jmp .out
.einvalid:
    mov dword [rbx + BIDI_STATUS], BIDI_EINVAL
    jmp .error
.ework:
    mov dword [rbx + BIDI_STATUS], BIDI_EWORK
.error:
    mov rax, -1
.out:
    add rsp, 2568
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.no_context:
    mov rax, -1
    jmp .out

include 'unicode_bidi_impl.inc'

section '.rodata' align 16
include 'unicode_bidi_data.inc'
