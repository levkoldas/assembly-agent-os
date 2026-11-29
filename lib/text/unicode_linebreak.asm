; unicode_linebreak.asm - Unicode 18.0.0 line break opportunities (UAX #14).

format ELF64
use64

include 'unicode_linebreak.inc'

public linebreak_scan
public unicode_east_asian_wide

section '.text' executable

; Generic 12-byte range lookup. rdi=table, esi=count, edx=cp -> eax value/-1.
lb_range12:
    mov eax, edx
    xor r8d, r8d
    mov r9d, esi
    dec r9d
.loop:
    cmp r8d, r9d
    jg .miss
    mov r11d, r8d
    add r11d, r9d
    shr r11d, 1
    mov ecx, r11d
    imul ecx, 12
    mov edx, [rdi + rcx + 0]
    cmp eax, edx
    jb .lower
    mov edx, [rdi + rcx + 4]
    cmp eax, edx
    ja .higher
    mov eax, [rdi + rcx + 8]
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

; eax = LB class of edi (XX if absent).
lb_class:
    mov edx, edi
    lea rdi, [lb_ranges]
    mov esi, LB_RANGE_COUNT
    call lb_range12
    cmp eax, -1
    jne .done
    mov eax, LB_XX
.done:
    ret

; eax = EAW flags of edi: bit0 ambiguous (A), bit1 halfwidth (H), bit2
; wide or fullwidth (W/F).
lb_eaw:
    mov edx, edi
    lea rdi, [eaw_ranges]
    mov esi, EAW_RANGE_COUNT
    call lb_range12
    cmp eax, -1
    jne .done
    xor eax, eax
.done:
    ret

; eax=1 if edi is a Pi code point.
lb_is_pi:
    mov edx, edi
    lea rdi, [pi_ranges]
    mov esi, PI_RANGE_COUNT
    xor ecx, ecx
.loop:
    cmp ecx, esi
    jae .no
    mov eax, ecx
    add eax, esi
    shr eax, 1
    mov r8d, [rdi + rax*8 + 0]
    cmp edx, r8d
    jb .lower
    mov r8d, [rdi + rax*8 + 4]
    cmp edx, r8d
    ja .higher
    mov eax, 1
    ret
.lower:
    mov esi, eax
    jmp .loop
.higher:
    lea ecx, [eax + 1]
    jmp .loop
.no:
    xor eax, eax
    ret

; eax=1 if edi is a Pf code point.
lb_is_pf:
    mov edx, edi
    lea rdi, [pf_ranges]
    mov esi, PF_RANGE_COUNT
    xor ecx, ecx
.loop:
    cmp ecx, esi
    jae .no
    mov eax, ecx
    add eax, esi
    shr eax, 1
    mov r8d, [rdi + rax*8 + 0]
    cmp edx, r8d
    jb .lower
    mov r8d, [rdi + rax*8 + 4]
    cmp edx, r8d
    ja .higher
    mov eax, 1
    ret
.lower:
    mov esi, eax
    jmp .loop
.higher:
    lea ecx, [eax + 1]
    jmp .loop
.no:
    xor eax, eax
    ret

; eax=1 if edi is an Mn/Mc code point used by LB1 to resolve SA.
lb_is_samark:
    mov edx, edi
    lea rdi, [samark_ranges]
    mov esi, SAMARK_RANGE_COUNT
    xor ecx, ecx
.loop:
    cmp ecx, esi
    jae .no
    mov eax, ecx
    add eax, esi
    shr eax, 1
    mov r8d, [rdi + rax*8 + 0]
    cmp edx, r8d
    jb .lower
    mov r8d, [rdi + rax*8 + 4]
    cmp edx, r8d
    ja .higher
    mov eax, 1
    ret
.lower:
    mov esi, eax
    jmp .loop
.higher:
    lea ecx, [eax + 1]
    jmp .loop
.no:
    xor eax, eax
    ret

; eax=1 if edi is an unassigned Extended_Pictographic code point.
lb_is_cnep:
    mov edx, edi
    lea rdi, [cnep_ranges]
    mov esi, CNEP_RANGE_COUNT
    xor ecx, ecx
.loop:
    cmp ecx, esi
    jae .no
    mov eax, ecx
    add eax, esi
    shr eax, 1
    mov r8d, [rdi + rax*8 + 0]
    cmp edx, r8d
    jb .lower
    mov r8d, [rdi + rax*8 + 4]
    cmp edx, r8d
    ja .higher
    mov eax, 1
    ret
.lower:
    mov esi, eax
    jmp .loop
.higher:
    lea ecx, [eax + 1]
    jmp .loop
.no:
    xor eax, eax
    ret

; eax=1 if edi is an East Asian width F/W/H code point.
lb_eastasian:
    call lb_eaw
    and eax, 6
    setnz al
    movzx eax, al
    ret

; edi = scalar -> eax 1 iff its East_Asian_Width (UAX #11) is Wide or
; Fullwidth.  Clobbers rcx, rdx, rsi, rdi, r8-r11.
unicode_east_asian_wide:
    call lb_eaw
    and eax, 4
    setnz al
    movzx eax, al
    ret

; eax=1 if edi is U+25CC DOTTED CIRCLE.
lb_is_dotted:
    xor eax, eax
    cmp edi, 0x25CC
    sete al
    ret

; Previous non-attached index. rdi=raw classes, rsi=resolved classes,
; edx=index -> eax index of previous significant character, or -1.
lb_prev_sig:
    mov eax, edx
.loop:
    test eax, eax
    js .done
    movzx ecx, byte [rdi + rax]
    cmp ecx, LB_CM
    je .maybe_attached
    cmp ecx, LB_ZWJ
    jne .done
.maybe_attached:
    test eax, eax
    jz .done
    movzx ecx, byte [rsi + rax]
    cmp cl, [rsi + rax - 1]
    jne .done
    dec eax
    jmp .loop
.done:
    ret

; Decide one boundary. rdi=resolved classes, rsi=code points, edx=index,
; ecx=count, r8=raw classes. eax=1 break, 0 no break.
lb_decide:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov rbx, rdi
    mov rbp, rsi
    mov r12d, edx
    mov r13d, ecx
    mov r14, r8
    movzx r15d, byte [rbx + r12 - 1]   ; left class
    movzx r10d, byte [rbx + r12]       ; right class
    mov [rsp], r10d
    mov rdi, r14
    mov rsi, rbx
    lea edx, [r12 - 1]
    call lb_prev_sig
    mov [rsp + 8], eax                 ; immediate non-CM base index
    mov edx, eax
    dec edx
    mov rdi, r14
    mov rsi, rbx
    call lb_prev_sig
    mov [rsp + 16], eax                ; base before that

; LB4: mandatory break after BK.
    cmp r15d, LB_BK
    je .yes
; LB5.
    cmp r15d, LB_CR
    jne .lb5_crlf_done
    cmp byte [rsp], LB_LF
    je .no
.lb5_crlf_done:
    cmp r15d, LB_CR
    je .yes
    cmp r15d, LB_LF
    je .yes
    cmp r15d, LB_NL
    je .yes
; LB6.
    cmp byte [rsp], LB_BK
    je .no
    cmp byte [rsp], LB_CR
    je .no
    cmp byte [rsp], LB_LF
    je .no
    cmp byte [rsp], LB_NL
    je .no
; LB7.
    cmp byte [rsp], LB_SP
    je .no
    cmp byte [rsp], LB_ZW
    je .no
; LB8.
    mov ecx, r12d
    dec ecx
.lb8_loop:
    test ecx, ecx
    js .lb8_done
    movzx eax, byte [rbx + rcx]
    cmp eax, LB_SP
    jne .lb8_check
    dec ecx
    jmp .lb8_loop
.lb8_check:
    cmp eax, LB_ZW
    je .yes
.lb8_done:
; LB8a.
    cmp byte [r14 + r12 - 1], LB_ZWJ
    je .no
; LB9: no break before an attached combining mark / ZWJ.
    movzx eax, byte [r14 + r12]
    cmp eax, LB_CM
    je .lb9_attached
    cmp eax, LB_ZWJ
    je .lb9_attached
    cmp eax, LB_SA
    jne .lb11
    mov edi, [rbp + r12*4]
    call lb_is_samark
    test eax, eax
    jz .lb11
.lb9_attached:
    movzx eax, byte [rbx + r12 - 1]
    cmp al, [rbx + r12]
    je .no
.lb11:
    cmp byte [rsp], LB_WJ
    je .no
    cmp r15d, LB_WJ
    je .no
; LB12.
    cmp r15d, LB_GL
    je .no
; LB12a.
    cmp byte [rsp], LB_GL
    jne .lb13
    cmp r15d, LB_SP
    je .lb13
    cmp r15d, LB_HY
    je .lb13
    cmp r15d, LB_HH
    je .lb13
    jmp .no
.lb13:
    cmp byte [rsp], LB_CL
    je .no
    cmp byte [rsp], LB_CP
    je .no
    cmp byte [rsp], LB_EX
    je .no
    cmp byte [rsp], LB_SY
    je .no
; LB14.
    mov ecx, r12d
    dec ecx
.lb14_loop:
    test ecx, ecx
    js .lb15a
    movzx eax, byte [rbx + rcx]
    cmp eax, LB_SP
    jne .lb14_check
    dec ecx
    jmp .lb14_loop
.lb14_check:
    cmp eax, LB_OP
    je .no
.lb15a:
; (sot|BK|CR|LF|NL|OP|QU|GL|SP|ZW) Pi-QU SP* x
    mov ecx, r12d
    dec ecx
.lb15a_skip:
    test ecx, ecx
    js .lb15b
    movzx eax, byte [rbx + rcx]
    cmp eax, LB_SP
    je .lb15a_dec
    movzx eax, byte [r14 + rcx]
    cmp eax, LB_CM
    je .lb15a_cm
    cmp eax, LB_ZWJ
    jne .lb15a_check
.lb15a_cm:
    test ecx, ecx
    jz .lb15a_check
    movzx eax, byte [rbx + rcx]
    cmp al, [rbx + rcx - 1]
    jne .lb15a_check
.lb15a_dec:
    dec ecx
    jmp .lb15a_skip
.lb15a_check:
    cmp eax, LB_QU
    jne .lb15b
    mov [rsp + 24], ecx
    mov edi, [rbp + rcx*4]
    call lb_is_pi
    mov ecx, [rsp + 24]
    test eax, eax
    jz .lb15b
    dec ecx
    js .no
    movzx eax, byte [rbx + rcx]
    cmp eax, LB_BK
    je .no
    cmp eax, LB_CR
    je .no
    cmp eax, LB_LF
    je .no
    cmp eax, LB_NL
    je .no
    cmp eax, LB_OP
    je .no
    cmp eax, LB_QU
    je .no
    cmp eax, LB_GL
    je .no
    cmp eax, LB_SP
    je .no
    cmp eax, LB_ZW
    je .no
.lb15b:
    cmp byte [rsp], LB_QU
    jne .lb15c
    mov edi, [rbp + r12*4]
    call lb_is_pf
    test eax, eax
    jz .lb15c
    mov ecx, r12d
    inc ecx
    cmp ecx, r13d
    jae .no
    movzx eax, byte [rbx + rcx]
    cmp eax, LB_SP
    je .no
    cmp eax, LB_GL
    je .no
    cmp eax, LB_WJ
    je .no
    cmp eax, LB_CL
    je .no
    cmp eax, LB_QU
    je .no
    cmp eax, LB_CP
    je .no
    cmp eax, LB_EX
    je .no
    cmp eax, LB_IS
    je .no
    cmp eax, LB_SY
    je .no
    cmp eax, LB_BK
    je .no
    cmp eax, LB_CR
    je .no
    cmp eax, LB_LF
    je .no
    cmp eax, LB_NL
    je .no
    cmp eax, LB_ZW
    je .no
.lb15c:
    cmp r15d, LB_SP
    jne .lb15d
    cmp byte [rsp], LB_IS
    jne .lb15d
    lea ecx, [r12 + 1]
    cmp ecx, r13d
    jae .lb15d
    cmp byte [rbx + rcx], LB_NU
    je .yes
.lb15d:
    cmp byte [rsp], LB_IS
    je .no
; LB16.
    mov ecx, r12d
    dec ecx
.lb16_loop:
    test ecx, ecx
    js .lb17
    movzx eax, byte [rbx + rcx]
    cmp eax, LB_SP
    jne .lb16_check
    dec ecx
    jmp .lb16_loop
.lb16_check:
    cmp eax, LB_CL
    je .lb16_ns
    cmp eax, LB_CP
    jne .lb17
.lb16_ns:
    cmp byte [rsp], LB_NS
    je .no
.lb17:
    mov ecx, r12d
    dec ecx
.lb17_loop:
    test ecx, ecx
    js .lb18
    movzx eax, byte [rbx + rcx]
    cmp eax, LB_SP
    jne .lb17_check
    dec ecx
    jmp .lb17_loop
.lb17_check:
    cmp eax, LB_B2
    jne .lb18
    cmp byte [rsp], LB_B2
    je .no
.lb18:
    cmp r15d, LB_SP
    je .yes
; LB19.
    cmp byte [rsp], LB_QU
    jne .lb19_left
    mov edi, [rbp + r12*4]
    call lb_is_pi
    test eax, eax
    jz .no
.lb19_left:
    cmp r15d, LB_QU
    jne .lb19a
    mov eax, [rsp + 8]
    test eax, eax
    js .no
    mov edi, [rbp + rax*4]
    call lb_is_pf
    test eax, eax
    jz .no
.lb19a:
    ; Quotations adjacent to non-East-Asian text.
    cmp byte [rsp], LB_QU
    jne .lb19a_left
    mov eax, [rsp + 8]
    test eax, eax
    js .no
    mov edi, [rbp + rax*4]
    call lb_eastasian
    test eax, eax
    jz .no
    lea ecx, [r12 + 1]
    cmp ecx, r13d
    jae .no
    mov edi, [rbp + rcx*4]
    call lb_eastasian
    test eax, eax
    jz .no
.lb19a_left:
    cmp r15d, LB_QU
    jne .lb20
    mov edi, [rbp + r12*4]
    call lb_eastasian
    test eax, eax
    jz .no
    mov ecx, [rsp + 16]
    test ecx, ecx
    js .no
    mov edi, [rbp + rcx*4]
    call lb_eastasian
    test eax, eax
    jz .no
.lb20:
    cmp byte [rsp], LB_CB
    je .yes
    cmp r15d, LB_CB
    je .yes
; LB20a.
    cmp r15d, LB_HY
    je .lb20a_check
    cmp r15d, LB_HH
    jne .lb21
.lb20a_check:
    cmp byte [rsp], LB_AL
    je .lb20a_left
    cmp byte [rsp], LB_HL
    jne .lb21
.lb20a_left:
    mov ecx, [rsp + 16]
    test ecx, ecx
    js .no
    movzx eax, byte [rbx + rcx]
    cmp eax, LB_BK
    je .no
    cmp eax, LB_CR
    je .no
    cmp eax, LB_LF
    je .no
    cmp eax, LB_NL
    je .no
    cmp eax, LB_SP
    je .no
    cmp eax, LB_ZW
    je .no
    cmp eax, LB_CB
    je .no
    cmp eax, LB_GL
    je .no
.lb21:
    cmp byte [rsp], LB_BA
    je .no
    cmp byte [rsp], LB_HH
    je .no
    cmp byte [rsp], LB_HY
    je .no
    cmp byte [rsp], LB_NS
    je .no
    cmp r15d, LB_BB
    je .no
; LB21a.
    cmp r15d, LB_HY
    je .lb21a_check
    cmp r15d, LB_HH
    jne .lb21b
.lb21a_check:
    mov ecx, [rsp + 16]
    test ecx, ecx
    js .lb21b
    cmp byte [rbx + rcx], LB_HL
    jne .lb21b
    cmp byte [rsp], LB_HL
    jne .no
.lb21b:
    cmp r15d, LB_SY
    jne .lb22
    cmp byte [rsp], LB_HL
    je .no
.lb22:
    cmp byte [rsp], LB_IN
    je .no
; LB23.
    cmp r15d, LB_AL
    je .lb23_al
    cmp r15d, LB_HL
    jne .lb23_nu
.lb23_al:
    cmp byte [rsp], LB_NU
    je .no
.lb23_nu:
    cmp r15d, LB_NU
    jne .lb23a
    cmp byte [rsp], LB_AL
    je .no
    cmp byte [rsp], LB_HL
    je .no
.lb23a:
    cmp r15d, LB_PR
    jne .lb23a_post
    cmp byte [rsp], LB_ID
    je .no
    cmp byte [rsp], LB_EB
    je .no
    cmp byte [rsp], LB_EM
    je .no
.lb23a_post:
    cmp r15d, LB_ID
    je .lb23a_post_check
    cmp r15d, LB_EB
    je .lb23a_post_check
    cmp r15d, LB_EM
    jne .lb24
.lb23a_post_check:
    cmp byte [rsp], LB_PO
    je .no
.lb24:
    cmp r15d, LB_PR
    je .lb24_l
    cmp r15d, LB_PO
    jne .lb24_r
.lb24_l:
    cmp byte [rsp], LB_AL
    je .no
    cmp byte [rsp], LB_HL
    je .no
.lb24_r:
    cmp r15d, LB_AL
    je .lb24_r_check
    cmp r15d, LB_HL
    jne .lb25
.lb24_r_check:
    cmp byte [rsp], LB_PR
    je .no
    cmp byte [rsp], LB_PO
    je .no
.lb25:
    cmp byte [rsp], LB_NU
    je .lb25_right_nu
    cmp byte [rsp], LB_PO
    je .lb25_post
    cmp byte [rsp], LB_PR
    je .lb25_post
    jmp .lb25_prefix
.lb25_right_nu:
    cmp r15d, LB_HY
    je .no
    cmp r15d, LB_IS
    je .no
    cmp r15d, LB_NU
    je .no
    cmp r15d, LB_PR
    je .no
    cmp r15d, LB_PO
    je .no
    cmp r15d, LB_SY
    jne .lb25_prefix
    mov ecx, r12d
    dec ecx
.lb25_nu_scan:
    test ecx, ecx
    js .lb25_prefix
    movzx eax, byte [rbx + rcx]
    cmp eax, LB_SY
    je .lb25_nu_dec
    cmp eax, LB_IS
    jne .lb25_nu_check
.lb25_nu_dec:
    dec ecx
    jmp .lb25_nu_scan
.lb25_nu_check:
    cmp eax, LB_NU
    je .no
    jmp .lb25_prefix
.lb25_post:
    mov ecx, r12d
    dec ecx
    js .lb25_prefix
    movzx eax, byte [rbx + rcx]
    cmp eax, LB_CL
    je .lb25_post_dec
    cmp eax, LB_CP
    jne .lb25_post_scan
.lb25_post_dec:
    dec ecx
.lb25_post_scan:
    test ecx, ecx
    js .lb25_prefix
    movzx eax, byte [rbx + rcx]
    cmp eax, LB_SY
    je .lb25_post_step
    cmp eax, LB_IS
    jne .lb25_post_check
.lb25_post_step:
    dec ecx
    jmp .lb25_post_scan
.lb25_post_check:
    cmp eax, LB_NU
    je .no
.lb25_prefix:
    cmp r15d, LB_PR
    je .lb25_prefix_check
    cmp r15d, LB_PO
    jne .lb26
.lb25_prefix_check:
    cmp byte [rsp], LB_NU
    je .no
    cmp byte [rsp], LB_OP
    jne .lb26
    lea ecx, [r12 + 1]
    cmp ecx, r13d
    jae .lb26
    cmp byte [rbx + rcx], LB_NU
    je .no
    inc ecx
    cmp ecx, r13d
    jae .lb26
    cmp byte [rbx + rcx - 1], LB_IS
    jne .lb26
    cmp byte [rbx + rcx], LB_NU
    je .no
.lb26:
    cmp r15d, LB_JL
    jne .lb26_jv
    cmp byte [rsp], LB_JL
    je .no
    cmp byte [rsp], LB_JV
    je .no
    cmp byte [rsp], LB_H2
    je .no
    cmp byte [rsp], LB_H3
    je .no
.lb26_jv:
    cmp r15d, LB_JV
    je .lb26_jv_check
    cmp r15d, LB_H2
    jne .lb26_jt
.lb26_jv_check:
    cmp byte [rsp], LB_JV
    je .no
    cmp byte [rsp], LB_JT
    je .no
.lb26_jt:
    cmp r15d, LB_JT
    je .lb26_jt_check
    cmp r15d, LB_H3
    jne .lb27
.lb26_jt_check:
    cmp byte [rsp], LB_JT
    je .no
.lb27:
    cmp r15d, LB_JL
    je .lb27_hangul
    cmp r15d, LB_JV
    je .lb27_hangul
    cmp r15d, LB_JT
    je .lb27_hangul
    cmp r15d, LB_H2
    je .lb27_hangul
    cmp r15d, LB_H3
    jne .lb27_pr
.lb27_hangul:
    cmp byte [rsp], LB_PO
    je .no
.lb27_pr:
    cmp r15d, LB_PR
    jne .lb28
    cmp byte [rsp], LB_JL
    je .no
    cmp byte [rsp], LB_JV
    je .no
    cmp byte [rsp], LB_JT
    je .no
    cmp byte [rsp], LB_H2
    je .no
    cmp byte [rsp], LB_H3
    je .no
.lb28:
    cmp r15d, LB_AL
    je .lb28_l
    cmp r15d, LB_HL
    jne .lb28a
.lb28_l:
    cmp byte [rsp], LB_AL
    je .no
    cmp byte [rsp], LB_HL
    je .no
.lb28a:
    ; (AK|dotted|AS) x (AK|dotted|AS) VF.
    mov eax, [rsp + 8]
    test eax, eax
    js .lb28a_ap
    movzx edx, byte [rbx + rax]
    cmp edx, LB_AK
    je .lb28a_left_base
    cmp edx, LB_AS
    je .lb28a_left_base
    mov edi, [rbp + rax*4]
    call lb_is_dotted
    test eax, eax
    jz .lb28a_ap
.lb28a_left_base:
    cmp byte [rsp], LB_AK
    je .lb28a_right_base
    cmp byte [rsp], LB_AS
    je .lb28a_right_base
    mov edi, [rbp + r12*4]
    call lb_is_dotted
    test eax, eax
    jz .lb28a_ap
.lb28a_right_base:
    lea ecx, [r12 + 1]
    cmp ecx, r13d
    jae .lb28a_ap
    cmp byte [rbx + rcx], LB_VF
    je .no
.lb28a_ap:
    cmp r15d, LB_AP
    jne .lb28a_vi
    cmp byte [rsp], LB_AK
    je .no
    cmp byte [rsp], LB_AS
    je .no
    mov edi, [rbp + r12*4]
    call lb_is_dotted
    test eax, eax
    jnz .no
.lb28a_vi:
    cmp r15d, LB_AK
    je .lb28a_base
    cmp r15d, LB_AS
    je .lb28a_base
    mov eax, [rsp + 8]
    test eax, eax
    js .lb28a_before_vf
    mov edi, [rbp + rax*4]
    call lb_is_dotted
    test eax, eax
    jz .lb28a_before_vf
.lb28a_base:
    cmp byte [rsp], LB_VF
    je .no
    cmp byte [rsp], LB_VI
    je .no
.lb28a_before_vf:
    cmp byte [rsp], LB_VF
    jne .lb28a_vi_right
    cmp r15d, LB_AK
    je .lb28a_vf_prev
    cmp r15d, LB_AS
    je .lb28a_vf_prev
    mov eax, [rsp + 8]
    test eax, eax
    js .lb28a_vi_right
    mov edi, [rbp + rax*4]
    call lb_is_dotted
    test eax, eax
    jz .lb28a_vi_right
.lb28a_vf_prev:
    mov ecx, [rsp + 16]
    test ecx, ecx
    js .lb28a_vi_right
    movzx eax, byte [rbx + rcx]
    cmp eax, LB_AK
    je .no
    cmp eax, LB_AS
    je .no
    mov edi, [rbp + rcx*4]
    call lb_is_dotted
    test eax, eax
    jnz .no
.lb28a_vi_right:
    cmp r15d, LB_VI
    jne .lb29
    mov ecx, [rsp + 16]
    test ecx, ecx
    js .lb29
    movzx eax, byte [rbx + rcx]
    cmp eax, LB_AK
    je .lb28a_vi_right_check
    cmp eax, LB_AS
    je .lb28a_vi_right_check
    mov edi, [rbp + rcx*4]
    call lb_is_dotted
    test eax, eax
    jz .lb29
.lb28a_vi_right_check:
    cmp byte [rsp], LB_AK
    je .no
    mov edi, [rbp + r12*4]
    call lb_is_dotted
    test eax, eax
    jnz .no
.lb29:
    cmp r15d, LB_IS
    jne .lb30
    cmp byte [rsp], LB_AL
    je .no
    cmp byte [rsp], LB_HL
    je .no
.lb30:
    cmp byte [rsp], LB_OP
    jne .lb30_cp
    cmp r15d, LB_AL
    je .lb30_op
    cmp r15d, LB_HL
    je .lb30_op
    cmp r15d, LB_NU
    jne .lb30_cp
.lb30_op:
    mov edi, [rbp + r12*4]
    call lb_eastasian
    test eax, eax
    jz .no
.lb30_cp:
    cmp r15d, LB_CP
    jne .lb30a
    mov eax, [rsp + 8]
    test eax, eax
    js .lb30a
    mov edi, [rbp + rax*4]
    call lb_eastasian
    test eax, eax
    jnz .lb30a
    cmp byte [rsp], LB_AL
    je .no
    cmp byte [rsp], LB_HL
    je .no
    cmp byte [rsp], LB_NU
    je .no
.lb30a:
    cmp r15d, LB_RI
    jne .lb30b
    cmp byte [rsp], LB_RI
    jne .lb30b
    mov ecx, r12d
    xor edx, edx
.lb30a_count:
    dec ecx
    js .lb30a_done
    movzx eax, byte [r14 + rcx]
    cmp eax, LB_CM
    je .lb30a_cm
    cmp eax, LB_ZWJ
    jne .lb30a_class
.lb30a_cm:
    test ecx, ecx
    jz .lb30a_class
    movzx eax, byte [rbx + rcx]
    cmp al, [rbx + rcx - 1]
    je .lb30a_count
.lb30a_class:
    cmp byte [rbx + rcx], LB_RI
    jne .lb30a_done
    inc edx
    jmp .lb30a_count
.lb30a_done:
    test edx, 1
    jnz .no
    jmp .yes
.lb30b:
    cmp r15d, LB_EB
    jne .lb30b_ep
    cmp byte [rsp], LB_EM
    je .no
.lb30b_ep:
    cmp byte [rsp], LB_EM
    jne .yes
    mov eax, [rsp + 8]
    test eax, eax
    js .yes
    mov edi, [rbp + rax*4]
    call lb_is_cnep
    test eax, eax
    jnz .no

.yes:
    mov eax, 1
    jmp .out
.no:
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

; linebreak_scan(rdi=context)
linebreak_scan:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    test rdi, rdi
    jz .invalid_noc
    mov rbx, rdi
    mov r12, [rbx + LBX_CP]
    mov r13d, [rbx + LBX_COUNT]
    mov r14, [rbx + LBX_BREAKS]
    mov r15, [rbx + LBX_WORK]
    test r14, r14
    jz .invalid
    test r13d, r13d
    jz .empty
    test r12, r12
    jz .invalid
    test r15, r15
    jz .ework
    mov eax, [rbx + LBX_WORKCAP]
    mov rcx, r13
    shl rcx, 1
    cmp rcx, rax
    ja .ework

    xor ecx, ecx
.classify:
    cmp ecx, r13d
    jae .resolve
    mov edi, [r12 + rcx*4]
    mov [rsp], ecx
    call lb_class
    mov ecx, [rsp]
    mov [r15 + rcx], al
    ; LB1 defaults.
    cmp al, LB_AI
    je .to_al
    cmp al, LB_SG
    je .to_al
    cmp al, LB_XX
    je .to_al
    cmp al, LB_CJ
    je .to_ns
    cmp al, LB_SA
    jne .class_done
    mov edi, [r12 + rcx*4]
    mov [rsp], ecx
    call lb_is_samark
    mov ecx, [rsp]
    test eax, eax
    jz .to_al
    mov al, LB_CM
    jmp .class_done
.to_al:
    mov al, LB_AL
    jmp .class_done
.to_ns:
    mov al, LB_NS
.class_done:
    lea rdx, [r15 + r13]
    mov [rdx + rcx], al
    inc ecx
    jmp .classify
    ; LB9/LB10: combining marks inherit the base class unless after a
    ; break/space/ZW class, in which case they become AL.
.resolve:
    xor ecx, ecx
.lb9:
    cmp ecx, r13d
    jae .scan
    lea rdx, [r15 + r13]
    movzx eax, byte [rdx + rcx]
    cmp eax, LB_CM
    je .lb9_comb
    cmp eax, LB_ZWJ
    jne .lb9_next
.lb9_comb:
    lea rdx, [r15 + r13]
    test ecx, ecx
    jz .lb9_al
    movzx r8d, byte [rdx + rcx - 1]
    cmp r8d, LB_BK
    je .lb9_al
    cmp r8d, LB_CR
    je .lb9_al
    cmp r8d, LB_LF
    je .lb9_al
    cmp r8d, LB_NL
    je .lb9_al
    cmp r8d, LB_SP
    je .lb9_al
    cmp r8d, LB_ZW
    je .lb9_al
    mov [rdx + rcx], r8b
    jmp .lb9_next
.lb9_al:
    lea rdx, [r15 + r13]
    mov byte [rdx + rcx], LB_AL
.lb9_next:
    inc ecx
    jmp .lb9

.scan:
    mov byte [r14], 0
    mov byte [r14 + r13], 1
    mov ecx, 1
.boundary:
    cmp ecx, r13d
    jae .done
    mov [rsp], ecx
    lea rdi, [r15 + r13]
    mov rsi, r12
    mov edx, ecx
    mov ecx, r13d
    mov r8, r15
    call lb_decide
    mov ecx, [rsp]
    mov [r14 + rcx], al
    inc ecx
    jmp .boundary
.done:
    mov dword [rbx + LBX_STATUS], LB_OK
    mov eax, r13d
    jmp .out
.empty:
    mov dword [rbx + LBX_STATUS], LB_OK
    mov byte [r14], 0
    xor eax, eax
    jmp .out
.invalid:
    mov dword [rbx + LBX_STATUS], LB_EINVAL
    jmp .error
.ework:
    mov dword [rbx + LBX_STATUS], LB_EWORK
.error:
    mov rax, -1
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.invalid_noc:
    mov rax, -1
    jmp .out

section '.rodata' align 16
include 'unicode_linebreak_data.inc'
