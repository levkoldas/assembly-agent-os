; unicode_sentence.asm - UTF-8 sentence segmentation (UAX #29).

format ELF64
use64

include 'unicode_sentence.inc'

public sentence_state_init
public sentence_next
public sentence_count

extrn utf8_decode

section '.text' executable

; eax = Sentence_Break class of edi.
sentence_class:
    mov eax, edi
    xor r8d, r8d
    mov r9d, SB_RANGE_COUNT - 1
    lea r10, [sb_ranges]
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
    mov eax, SB_ANY
    ret

; eax=1 if edi is a paragraph separator class.
sentence_is_parasep:
    cmp edi, SB_CR
    je .yes
    cmp edi, SB_LF
    je .yes
    cmp edi, SB_SEP
    je .yes
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret

; eax=1 if edi is ATerm or STerm.
sentence_is_saterm:
    cmp edi, SB_ATERM
    je .yes
    cmp edi, SB_STERM
    je .yes
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret

; Update state after consuming one scalar.
; rdi=state, esi=class.
sentence_update:
    mov eax, [rdi + SS_FLAGS]
    and eax, 0xFFFFFFFE
    cmp esi, SB_EXTEND
    je .ignored
    cmp esi, SB_FORMAT
    jne .significant
.ignored:
    mov [rdi + SS_IMM], esi
    mov [rdi + SS_FLAGS], eax
    ret
.significant:
    mov edx, [rdi + SS_PREV]
    mov [rdi + SS_PREV2], edx
    mov [rdi + SS_PREV], esi
    mov [rdi + SS_IMM], esi
    ; Recompute the terminator context.
    cmp esi, SB_ATERM
    je .new_aterm
    cmp esi, SB_STERM
    je .new_sterm
    cmp esi, SB_CLOSE
    jne .not_close
    test eax, SF_CLOSE
    jz .reset
    and eax, SF_ATERM
    or eax, SF_CLOSE
    jmp .store
.not_close:
    cmp esi, SB_SP
    jne .not_sp
    test eax, SF_TERMSEQ
    jz .reset
    and eax, SF_ATERM
    or eax, SF_SP
    jmp .store
.not_sp:
    cmp esi, SB_LOWER
    je .reset
    cmp esi, SB_CR
    je .reset
    cmp esi, SB_LF
    je .reset
    cmp esi, SB_SEP
    je .reset
    cmp esi, SB_ATERM
    je .reset
    cmp esi, SB_STERM
    je .reset
    cmp esi, SB_OLETTER
    je .reset
    cmp esi, SB_UPPER
    je .reset
    mov eax, [rdi + SS_FLAGS]
    test eax, SF_ATERM
    jz .reset
    mov eax, SF_ATERM
    jmp .store
.new_aterm:
    mov eax, 10
    jmp .store
.new_sterm:
    mov eax, SF_CLOSE
    jmp .store
.reset:
    xor eax, eax
.store:
    mov [rdi + SS_FLAGS], eax
    ret

; Decide whether there is a sentence boundary before the current character.
; edi=prev, esi=prev2, edx=imm, ecx=flags, r8d=cur,
; r9=pointer to following character, r10=bytes remaining after current.
; eax=1 boundary, 0 no boundary, -1 invalid lookahead UTF-8.
sentence_decide:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov r14d, r8d                 ; current class
    mov r12d, r8d
    mov r13d, ecx                 ; context flags
    mov rbx, r9                   ; lookahead pointer
    mov rbp, r10                  ; lookahead bytes

    ; SB3: CR x LF.
    cmp edx, SB_CR
    jne .sb4
    cmp r12d, SB_LF
    je .no

.sb4:
    ; Break after a paragraph separator.
    mov eax, edi
    call sentence_is_parasep
    test eax, eax
    jnz .yes

    ; SB5: ignore Extend/Format.
    cmp r12d, SB_EXTEND
    je .no
    cmp r12d, SB_FORMAT
    je .no

    ; SB6: ATerm x Numeric.
    cmp edi, SB_ATERM
    jne .sb7
    cmp r12d, SB_NUMERIC
    je .no

.sb7:
    ; (Upper | Lower) ATerm x Upper.
    cmp edi, SB_ATERM
    jne .sb8
    cmp r12d, SB_UPPER
    jne .sb8
    cmp esi, SB_UPPER
    je .no
    cmp esi, SB_LOWER
    je .no

.sb8:
    ; ATerm Close* Sp* (not OLetter/Upper/Lower/ParaSep/SATerm)* x Lower.
    mov eax, r13d
    and eax, SF_ATERM
    jz .sb8a
    cmp r14d, SB_LOWER
    je .no
    cmp r14d, SB_OLETTER
    je .sb8a
    cmp r14d, SB_UPPER
    je .sb8a
    mov edi, r14d
    call sentence_is_parasep
    test eax, eax
    jnz .sb8a
    mov edi, r14d
    call sentence_is_saterm
    test eax, eax
    jnz .sb8a
.sb8_look:
    test rbp, rbp
    jz .sb8a
    mov rdi, rbx
    mov rsi, rbp
    call utf8_decode
    cmp rax, -1
    je .bad
    lea rbx, [rbx + rdx]
    sub rbp, rdx
    mov edi, eax
    call sentence_class
    cmp eax, SB_LOWER
    je .no
    cmp eax, SB_OLETTER
    je .sb8a
    cmp eax, SB_UPPER
    je .sb8a
    mov r12d, eax
    mov edi, eax
    call sentence_is_parasep
    test eax, eax
    jnz .sb8a
    mov edi, r12d
    call sentence_is_saterm
    test eax, eax
    jnz .sb8a
    jmp .sb8_look

.sb8a:
    ; SATerm Close* Sp* x (SContinue | SATerm).
    mov eax, r13d
    and eax, SF_TERMSEQ
    jz .sb9
    cmp r14d, SB_SCONT
    je .no
    cmp r14d, SB_ATERM
    je .no
    cmp r14d, SB_STERM
    je .no

.sb9:
    ; SATerm Close* x (Close | Sp | ParaSep).
    test r13d, SF_CLOSE
    jz .sb10
    cmp r14d, SB_CLOSE
    je .no
    cmp r14d, SB_SP
    je .no
    mov edi, r14d
    call sentence_is_parasep
    test eax, eax
    jnz .no

.sb10:
    ; SATerm Close* Sp* x (Sp | ParaSep).
    test r13d, SF_SP
    jz .sb11
    cmp r14d, SB_SP
    je .no
    mov edi, r14d
    call sentence_is_parasep
    test eax, eax
    jnz .no

.sb11:
    ; Break after a completed terminator sequence.
    mov eax, r13d
    and eax, SF_TERMSEQ
    jnz .yes

.no:
    xor eax, eax
    jmp .out
.yes:
    mov eax, 1
    jmp .out
.bad:
    mov eax, -1
.out:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; sentence_state_init(rdi=state) -> eax=0
sentence_state_init:
    test rdi, rdi
    jz .bad
    mov dword [rdi + SS_PREV], SB_ANY
    mov dword [rdi + SS_PREV2], SB_ANY
    mov dword [rdi + SS_IMM], SB_ANY
    mov dword [rdi + SS_FLAGS], SF_SOT
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; sentence_next(rdi=utf8, rsi=len, rdx=start, rcx=state) -> end or -1
sentence_next:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov rbx, rdi
    mov rbp, rsi
    mov r12, rdx
    mov r13, rcx
    test r13, r13
    jz .bad
    cmp r12, rbp
    ja .bad
    jae .at_end

    mov rdi, rbx
    add rdi, r12
    mov rsi, rbp
    sub rsi, r12
    call utf8_decode
    cmp rax, -1
    je .bad
    mov [rsp + 0], rdx            ; bytes of first scalar
    mov edi, eax
    call sentence_class
    mov esi, eax
    mov rdi, r13
    call sentence_update
    add r12, [rsp + 0]
    cmp r12, rbp
    jae .at_end

.loop:
    mov rdi, rbx
    add rdi, r12
    mov rsi, rbp
    sub rsi, r12
    call utf8_decode
    cmp rax, -1
    je .bad
    mov [rsp + 0], rdx            ; current bytes
    mov [rsp + 8], rax            ; current cp
    mov [rsp + 16], r12           ; current offset
    mov edi, eax
    call sentence_class
    mov [rsp + 24], eax           ; current class

    mov edi, [r13 + SS_PREV]
    mov esi, [r13 + SS_PREV2]
    mov edx, [r13 + SS_IMM]
    mov ecx, [r13 + SS_FLAGS]
    mov r8d, [rsp + 24]
    mov r9, rbx
    add r9, r12
    add r9, [rsp + 0]
    mov r10, rbp
    sub r10, r12
    sub r10, [rsp + 0]
    call sentence_decide
    cmp eax, -1
    je .bad
    test eax, eax
    jnz .boundary

    mov esi, [rsp + 24]
    mov rdi, r13
    call sentence_update
    add r12, [rsp + 0]
    cmp r12, rbp
    jb .loop
.at_end:
    mov rax, rbp
    jmp .out
.boundary:
    ; A sentence boundary starts a fresh rule context.  In particular, an
    ; Extend/Format at the start of the next sentence must not inherit the
    ; ignored history of the sentence that just ended.
    mov dword [r13 + SS_PREV], SB_ANY
    mov dword [r13 + SS_PREV2], SB_ANY
    mov dword [r13 + SS_IMM], SB_ANY
    mov dword [r13 + SS_FLAGS], SF_SOT
    mov rax, [rsp + 16]
    jmp .out
.bad:
    mov rax, -1
.out:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; sentence_count(rdi=utf8, rsi=len) -> count or -1
sentence_count:
    push rbx
    push rbp
    push r12
    push r13
    sub rsp, 24
    mov rbx, rdi
    mov rbp, rsi
    lea rdi, [rsp]
    call sentence_state_init
    xor r12, r12                  ; offset
    xor r13, r13                  ; count
    test rbp, rbp
    jz .done
.loop:
    cmp r12, rbp
    jae .done
    mov rdi, rbx
    mov rsi, rbp
    mov rdx, r12
    lea rcx, [rsp]
    call sentence_next
    cmp rax, -1
    je .bad
    cmp rax, r12
    jbe .bad
    mov r12, rax
    inc r13
    jmp .loop
.done:
    mov rax, r13
    jmp .out
.bad:
    mov rax, -1
.out:
    add rsp, 24
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
include 'unicode_sentence_data.inc'
