; unicode_word.asm - UTF-8 word boundary segmentation (UAX #29).

format ELF64
use64

include 'unicode_word.inc'
include 'unicode_ep.inc'

public word_state_init
public word_next
public word_count

extrn utf8_decode
extrn unicode_ep

section '.text' executable

; eax = Word_Break class of edi.
word_wb:
    mov eax, edi
    xor r8d, r8d
    mov r9d, WB_RANGE_COUNT - 1
    lea r10, [wb_ranges]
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
    mov eax, WB_OTHER
    ret

; eax = next significant Word_Break class at or after edx, or WB_NONE at end.
; -1 on invalid UTF-8.  rdi=utf8, rsi=len, rdx=pos.
word_next_significant:
    push rbx
    push rbp
    push r12
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
.loop:
    cmp r12, rbp
    jae .none
    lea rdi, [rbx + r12]
    mov rsi, rbp
    sub rsi, r12
    call utf8_decode
    cmp rax, -1
    je .bad
    mov rdi, rax
    call word_wb
    cmp eax, WB_EXTEND
    je .skip
    cmp eax, WB_FORMAT
    je .skip
    cmp eax, WB_ZWJ
    je .skip
    jmp .out
.skip:
    add r12, rdx
    jmp .loop
.none:
    mov eax, WB_NONE
    jmp .out
.bad:
    mov eax, -1
.out:
    pop r12
    pop rbp
    pop rbx
    ret

; eax=0.  rdi=state.
word_state_init:
    test rdi, rdi
    jz .bad
    xor eax, eax
    mov ecx, 6
    rep stosd
    mov dword [rdi - 24 + WS_SOT], 1
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; eax=1 break, 0 no break.
; rdi=state, esi=cur class, edx=cur Extended_Pictographic, ecx=next significant.
word_should_break:
    mov r8d, [rdi + WS_PREV]
    mov r9d, [rdi + WS_PREV2]
    mov r10d, [rdi + WS_IMM]
    ; WB3
    cmp r8d, WB_CR
    jne .wb3a
    cmp esi, WB_LF
    je .no
.wb3a:
    cmp r8d, WB_NEWLINE
    je .yes
    cmp r8d, WB_CR
    je .yes
    cmp r8d, WB_LF
    je .yes
    ; WB3b
    cmp esi, WB_NEWLINE
    je .yes
    cmp esi, WB_CR
    je .yes
    cmp esi, WB_LF
    je .yes
    ; WB3c
    test edx, edx
    jz .wb3d
    cmp r10d, WB_ZWJ
    je .no
.wb3d:
    cmp r8d, WB_WSEGSPACE
    jne .wb4
    cmp esi, WB_WSEGSPACE
    je .no
.wb4:
    ; Ignored classes attach to the preceding significant character.
    cmp esi, WB_EXTEND
    je .ignored
    cmp esi, WB_FORMAT
    je .ignored
    cmp esi, WB_ZWJ
    je .ignored
    ; WB5 AHLetter x AHLetter
    cmp r8d, WB_ALETTER
    je .ah_prev
    cmp r8d, WB_HEBREW
    je .ah_prev
    jmp .wb5_done
.ah_prev:
    cmp esi, WB_ALETTER
    je .no
    cmp esi, WB_HEBREW
    je .no
.wb5_done:
    ; WB6 AHLetter x MidLetter/MidNumLetQ AHLetter
    cmp esi, WB_MIDLETTER
    je .wb6
    cmp esi, WB_MIDNUMLET
    je .wb6
    cmp esi, WB_SINGLEQUOTE
    je .wb6
    jmp .wb7
.wb6:
    cmp r8d, WB_ALETTER
    je .wb6_look
    cmp r8d, WB_HEBREW
    jne .wb7
.wb6_look:
    cmp ecx, WB_ALETTER
    je .no
    cmp ecx, WB_HEBREW
    je .no
    jmp .wb7
.wb7:
    ; WB7 AHLetter (MidLetter|MidNumLetQ) x AHLetter
    cmp esi, WB_ALETTER
    je .wb7_cur_ah
    cmp esi, WB_HEBREW
    je .wb7_cur_ah
    jmp .wb7a
.wb7_cur_ah:
    cmp r8d, WB_MIDLETTER
    je .wb7_check
    cmp r8d, WB_MIDNUMLET
    je .wb7_check
    cmp r8d, WB_SINGLEQUOTE
    jne .wb7a
.wb7_check:
    cmp r9d, WB_ALETTER
    je .no
    cmp r9d, WB_HEBREW
    je .no
.wb7a:
    ; WB7a Hebrew_Letter x Single_Quote
    cmp esi, WB_SINGLEQUOTE
    jne .wb7b
    cmp r8d, WB_HEBREW
    je .no
.wb7b:
    ; WB7b Hebrew_Letter x Double_Quote Hebrew_Letter
    cmp esi, WB_DOUBLEQUOTE
    jne .wb7c
    cmp r8d, WB_HEBREW
    jne .wb8
    cmp ecx, WB_HEBREW
    je .no
    jmp .wb8
.wb7c:
    ; WB7c Hebrew_Letter Double_Quote x Hebrew_Letter
    cmp esi, WB_HEBREW
    jne .wb8
    cmp r8d, WB_DOUBLEQUOTE
    jne .wb8
    cmp r9d, WB_HEBREW
    je .no
.wb8:
    cmp r8d, WB_NUMERIC
    jne .wb9
    cmp esi, WB_NUMERIC
    je .no
.wb9:
    cmp r8d, WB_ALETTER
    je .wb9_ah
    cmp r8d, WB_HEBREW
    jne .wb10
.wb9_ah:
    cmp esi, WB_NUMERIC
    je .no
.wb10:
    cmp r8d, WB_NUMERIC
    jne .wb11
    cmp esi, WB_ALETTER
    je .no
    cmp esi, WB_HEBREW
    je .no
.wb11:
    ; WB11 Numeric (MidNum|MidNumLetQ) x Numeric
    cmp esi, WB_MIDNUM
    je .wb11_sep
    cmp esi, WB_MIDNUMLET
    je .wb11_sep
    cmp esi, WB_SINGLEQUOTE
    je .wb11_sep
    jmp .wb12
.wb11_sep:
    cmp r8d, WB_NUMERIC
    jne .wb12
    cmp ecx, WB_NUMERIC
    je .no
    jmp .wb12
.wb12:
    cmp esi, WB_NUMERIC
    jne .wb13
    cmp r8d, WB_MIDNUM
    je .wb12_check
    cmp r8d, WB_MIDNUMLET
    je .wb12_check
    cmp r8d, WB_SINGLEQUOTE
    jne .wb13
.wb12_check:
    cmp r9d, WB_NUMERIC
    je .no
.wb13:
    cmp r8d, WB_KATAKANA
    jne .wb13a
    cmp esi, WB_KATAKANA
    je .no
.wb13a:
    cmp esi, WB_EXTENDNUMLET
    jne .wb13b
    cmp r8d, WB_ALETTER
    je .no
    cmp r8d, WB_HEBREW
    je .no
    cmp r8d, WB_NUMERIC
    je .no
    cmp r8d, WB_KATAKANA
    je .no
    cmp r8d, WB_EXTENDNUMLET
    je .no
.wb13b:
    cmp r8d, WB_EXTENDNUMLET
    jne .wb15
    cmp esi, WB_ALETTER
    je .no
    cmp esi, WB_HEBREW
    je .no
    cmp esi, WB_NUMERIC
    je .no
    cmp esi, WB_KATAKANA
    je .no
.wb15:
    cmp r8d, WB_RI
    jne .yes
    cmp esi, WB_RI
    jne .yes
    mov eax, [rdi + WS_RI]
    and eax, 1
    jz .yes
.no:
    xor eax, eax
    ret
.ignored:
    ; WB4 exception: after sot/CR/LF/Newline, ignored classes start a word.
    cmp r8d, WB_NONE
    je .no
    cmp r8d, WB_NEWLINE
    je .yes
    cmp r8d, WB_CR
    je .yes
    cmp r8d, WB_LF
    je .yes
    jmp .no
.yes:
    mov eax, 1
    ret

; rdi=state, esi=cur class.
word_update:
    cmp esi, WB_EXTEND
    je .ignored
    cmp esi, WB_FORMAT
    je .ignored
    cmp esi, WB_ZWJ
    je .ignored
    mov eax, [rdi + WS_PREV]
    mov [rdi + WS_PREV2], eax
    mov [rdi + WS_PREV], esi
    mov [rdi + WS_IMM], esi
    cmp esi, WB_RI
    jne .ri_clear
    cmp eax, WB_RI
    jne .ri_one
    inc dword [rdi + WS_RI]
    ret
.ri_one:
    mov dword [rdi + WS_RI], 1
    ret
.ri_clear:
    mov dword [rdi + WS_RI], 0
    ret
.ignored:
    mov [rdi + WS_IMM], esi
    ret

; rax=end offset or -1.  rdi=utf8, rsi=len, rdx=start, rcx=state.
word_next:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 72
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    test rbx, rbx
    jz .bad
    test r13, r13
    jz .bad
    cmp r12, rbp
    jae .bad
    cmp dword [r13 + WS_SOT], 0
    je .have_state
    mov dword [r13 + WS_PREV], WB_NONE
    mov dword [r13 + WS_PREV2], WB_NONE
    mov dword [r13 + WS_RI], 0
    mov dword [r13 + WS_IMM], WB_NONE
    mov dword [r13 + WS_SOT], 0
.have_state:
    lea rdi, [rbx + r12]
    mov rsi, rbp
    sub rsi, r12
    call utf8_decode
    cmp rax, -1
    je .bad
    mov [rsp + 0], rax
    mov [rsp + 8], rdx
    mov rdi, rax
    call word_wb
    mov [rsp + 16], eax
    mov rdi, r13
    mov esi, eax
    call word_update
    mov r14, r12
    add r14, [rsp + 8]
.loop:
    cmp r14, rbp
    jae .end
    lea rdi, [rbx + r14]
    mov rsi, rbp
    sub rsi, r14
    call utf8_decode
    cmp rax, -1
    je .bad
    mov [rsp + 24], rax
    mov [rsp + 32], rdx
    mov rdi, rax
    call word_wb
    mov [rsp + 40], eax            ; current class
    mov edi, [rsp + 24]
    call unicode_ep
    mov [rsp + 44], eax            ; current EP
    ; Look ahead past ignored classes for separator rules.
    mov rdi, rbx
    mov rsi, rbp
    mov rdx, r14
    add rdx, [rsp + 32]
    call word_next_significant
    cmp eax, -1
    je .bad
    mov [rsp + 48], eax
    mov rdi, r13
    mov esi, [rsp + 40]
    mov edx, [rsp + 44]
    mov ecx, [rsp + 48]
    call word_should_break
    test eax, eax
    jnz .boundary
    mov rdi, r13
    mov esi, [rsp + 40]
    call word_update
    add r14, [rsp + 32]
    jmp .loop
.boundary:
    mov rax, r14
    jmp .out
.end:
    mov rax, rbp
    jmp .out
.bad:
    mov rax, -1
.out:
    add rsp, 72
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rax=word count or -1.  rdi=utf8, rsi=len.
word_count:
    push rbx
    push rbp
    push r12
    push r13
    sub rsp, 40
    mov rbx, rdi
    mov rbp, rsi
    lea rdi, [rsp + 0]
    call word_state_init
    test eax, eax
    jnz .bad
    xor r12d, r12d
    xor r13d, r13d
.loop:
    cmp r12, rbp
    jae .ok
    mov rdi, rbx
    mov rsi, rbp
    mov rdx, r12
    lea rcx, [rsp + 0]
    call word_next
    cmp rax, -1
    je .bad
    cmp rax, r12
    jbe .bad
    mov r12, rax
    inc r13
    jmp .loop
.ok:
    mov rax, r13
    jmp .out
.bad:
    mov rax, -1
.out:
    add rsp, 40
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
include 'unicode_word_data.inc'
