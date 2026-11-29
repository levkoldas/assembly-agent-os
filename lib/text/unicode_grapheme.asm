; unicode_grapheme.asm - UTF-8 grapheme cluster segmentation (UAX #29).

format ELF64
use64

include 'unicode_grapheme.inc'
include 'unicode_ep.inc'

public grapheme_state_init
public grapheme_next
public grapheme_prev
public grapheme_count
public grapheme_gcb
public unicode_ep

extrn utf8_decode

section '.text' executable

; eax = GCB class of edi.  Clobbers rcx/rdx/rsi/r8-r11.
grapheme_gcb:
    mov eax, edi
    xor r8d, r8d                   ; low
    mov r9d, GCB_RANGE_COUNT - 1  ; high
    lea r10, [gcb_ranges]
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
    mov eax, GCB_OTHER
    ret

; eax = 1 if edi is Extended_Pictographic, else 0.
unicode_ep:
    mov eax, edi
    xor r8d, r8d
    mov r9d, EP_RANGE_COUNT - 1
    lea r10, [ep_ranges]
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
    mov eax, 1
    ret
.lower:
    lea r9d, [r11d - 1]
    jmp .loop
.higher:
    lea r8d, [r11d + 1]
    jmp .loop
.miss:
    xor eax, eax
    ret

; eax = InCB class of edi.
grapheme_incb:
    mov eax, edi
    xor r8d, r8d
    mov r9d, INCB_RANGE_COUNT - 1
    lea r10, [incb_ranges]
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
    xor eax, eax
    ret

; eax=0.  rdi=state.
grapheme_state_init:
    test rdi, rdi
    jz .bad
    xor eax, eax
    mov ecx, 6
    rep stosd
    mov dword [rdi - 24 + GCS_SOT], 1
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; Update state after consuming a scalar.
; rdi=state, esi=cur_gcb, edx=cur_ep, ecx=cur_incb.
grapheme_update:
    mov r8d, [rdi + GCS_PREV]      ; old previous
    ; RI run length.
    cmp esi, GCB_RI
    jne .ri_clear
    cmp r8d, GCB_RI
    jne .ri_one
    inc dword [rdi + GCS_RI]
    jmp .ep
.ri_one:
    mov dword [rdi + GCS_RI], 1
    jmp .ep
.ri_clear:
    mov dword [rdi + GCS_RI], 0
.ep:
    test edx, edx
    jz .ep_not_pict
    mov dword [rdi + GCS_EP_READY], 1
    mov dword [rdi + GCS_EP_ZWJ], 0
    jmp .incb
.ep_not_pict:
    cmp esi, GCB_EXTEND
    jne .ep_not_extend
    cmp dword [rdi + GCS_EP_ZWJ], 0
    je .incb                       ; EP Extend* still ready
    mov dword [rdi + GCS_EP_READY], 0
    mov dword [rdi + GCS_EP_ZWJ], 0
    jmp .incb
.ep_not_extend:
    cmp esi, GCB_ZWJ
    jne .ep_other
    cmp dword [rdi + GCS_EP_READY], 0
    je .ep_zwj_clear
    mov dword [rdi + GCS_EP_READY], 0
    mov dword [rdi + GCS_EP_ZWJ], 1
    jmp .incb
.ep_zwj_clear:
    mov dword [rdi + GCS_EP_READY], 0
    mov dword [rdi + GCS_EP_ZWJ], 0
    jmp .incb
.ep_other:
    mov dword [rdi + GCS_EP_READY], 0
    mov dword [rdi + GCS_EP_ZWJ], 0
.incb:
    cmp ecx, INCB_CONSONANT
    je .incb_consonant
    cmp ecx, INCB_LINKER
    je .incb_linker
    cmp ecx, INCB_EXTEND
    je .incb_done
    mov dword [rdi + GCS_INCB], 0
    jmp .incb_done
.incb_consonant:
    mov dword [rdi + GCS_INCB], 1
    jmp .incb_done
.incb_linker:
    cmp dword [rdi + GCS_INCB], 1
    jb .incb_linker_clear
    mov dword [rdi + GCS_INCB], 2
    jmp .incb_done
.incb_linker_clear:
    mov dword [rdi + GCS_INCB], 0
.incb_done:
    mov [rdi + GCS_PREV], esi
    ret

; eax=1 break, 0 no break.
; rdi=state, esi=prev, edx=cur, ecx=cur_ep, r8d=cur_incb.
grapheme_break:
    ; GB3
    cmp esi, GCB_CR
    jne .gb4
    cmp edx, GCB_LF
    je .no
.gb4:
    cmp esi, GCB_CONTROL
    je .yes
    cmp esi, GCB_CR
    je .yes
    cmp esi, GCB_LF
    je .yes
    ; GB5
    cmp edx, GCB_CONTROL
    je .yes
    cmp edx, GCB_CR
    je .yes
    cmp edx, GCB_LF
    je .yes
    ; GB6
    cmp esi, GCB_L
    jne .gb7
    cmp edx, GCB_L
    je .no
    cmp edx, GCB_V
    je .no
    cmp edx, GCB_LV
    je .no
    cmp edx, GCB_LVT
    je .no
.gb7:
    cmp esi, GCB_LV
    je .gb7_v
    cmp esi, GCB_V
    jne .gb8
.gb7_v:
    cmp edx, GCB_V
    je .no
    cmp edx, GCB_T
    je .no
.gb8:
    cmp esi, GCB_LVT
    je .gb8_t
    cmp esi, GCB_T
    jne .gb9
.gb8_t:
    cmp edx, GCB_T
    je .no
.gb9:
    cmp edx, GCB_EXTEND
    je .no
    cmp edx, GCB_ZWJ
    je .no
    ; GB9a
    cmp edx, GCB_SPACINGMARK
    je .no
    ; GB9b
    cmp esi, GCB_PREPEND
    je .no
    ; GB9c
    cmp dword [rdi + GCS_INCB], 2
    jne .gb11
    cmp r8d, INCB_CONSONANT
    je .no
.gb11:
    test ecx, ecx
    jz .gb12
    cmp dword [rdi + GCS_EP_ZWJ], 0
    jne .no
.gb12:
    cmp esi, GCB_RI
    jne .yes
    cmp edx, GCB_RI
    jne .yes
    mov eax, [rdi + GCS_RI]
    and eax, 1
    jz .yes
.no:
    xor eax, eax
    ret
.yes:
    mov eax, 1
    ret

; rax=end offset or -1.  rdi=utf8, rsi=len, rdx=start, rcx=state.
grapheme_next:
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
    ; Fresh state.
    cmp dword [r13 + GCS_SOT], 0
    je .have_state
    mov dword [r13 + GCS_PREV], GCB_OTHER
    mov dword [r13 + GCS_RI], 0
    mov dword [r13 + GCS_EP_READY], 0
    mov dword [r13 + GCS_EP_ZWJ], 0
    mov dword [r13 + GCS_INCB], 0
    mov dword [r13 + GCS_SOT], 0
.have_state:
    ; Decode first scalar.
    lea rdi, [rbx + r12]
    mov rsi, rbp
    sub rsi, r12
    call utf8_decode
    cmp rax, -1
    je .bad
    mov [rsp + 0], rax             ; first cp
    mov [rsp + 8], rdx             ; consumed
    mov edi, eax
    call grapheme_gcb
    mov [rsp + 16], eax            ; class
    mov edi, [rsp + 0]
    call unicode_ep
    mov [rsp + 20], eax
    mov edi, [rsp + 0]
    call grapheme_incb
    mov [rsp + 24], eax
    mov rdi, r13
    mov esi, [rsp + 16]
    mov edx, [rsp + 20]
    mov ecx, [rsp + 24]
    call grapheme_update
    mov r14, r12
    add r14, [rsp + 8]             ; position after first scalar
.loop:
    cmp r14, rbp
    jae .end
    lea rdi, [rbx + r14]
    mov rsi, rbp
    sub rsi, r14
    call utf8_decode
    cmp rax, -1
    je .bad
    mov [rsp + 32], rax            ; cp
    mov [rsp + 40], rdx            ; consumed
    mov edi, eax
    call grapheme_gcb
    mov [rsp + 48], eax
    mov edi, [rsp + 32]
    call unicode_ep
    mov [rsp + 52], eax
    mov edi, [rsp + 32]
    call grapheme_incb
    mov [rsp + 56], eax
    mov rdi, r13
    mov esi, [r13 + GCS_PREV]
    mov edx, [rsp + 48]
    mov ecx, [rsp + 52]
    mov r8d, [rsp + 56]
    call grapheme_break
    test eax, eax
    jnz .boundary
    mov rdi, r13
    mov esi, [rsp + 48]
    mov edx, [rsp + 52]
    mov ecx, [rsp + 56]
    call grapheme_update
    add r14, [rsp + 40]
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

; rax=greatest cluster boundary below offset, or -1.  rdi=utf8, rsi=len,
; rdx=offset (1..len; it need not be a scalar boundary).
;
; Backward iteration (UAX #29 section 6.4, random access): step back one
; scalar at a time to the nearest position whose break is decided by the two
; adjacent scalars alone and after which segmentation restarts from fresh
; state, then segment forward from there to offset.  A position q between
; scalars A and B is such a safe break when
;   A is Control or LF (GB4), or A is CR and B is not LF (GB4 after GB3);
;   B is Control or CR (GB5), or B is LF and A is not CR (GB5 after GB3);
;   A and B are both GCB Other (GB999: no rule GB6-GB13 or GB9c joins them,
;   because each needs A or B to be Hangul, Extend, ZWJ, SpacingMark,
;   Prepend or RI, and an RI or InCB run cannot cross a non-RI Other scalar).
; The start of text is always safe.  Cost is O(d + c) for d bytes back to
; the safe break and c bytes of the clusters up to offset; O(1) state.
grapheme_prev:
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
    test rbx, rbx
    jz .bad
    test r12, r12
    jz .bad
    cmp r12, rbp
    ja .bad
    lea rdx, [r12 - 1]
    call grapheme_scalar_start
    cmp rax, -1
    je .bad
    mov r13, rax                   ; B: scalar containing offset-1
    mov rdx, r13
    call grapheme_class_at
    cmp eax, -1
    je .bad
    mov r14d, eax                  ; class of B
.back:
    test r13, r13
    jz .safe
    lea rdx, [r13 - 1]
    call grapheme_scalar_start
    cmp rax, -1
    je .bad
    mov r15, rax                   ; A: scalar before B
    mov rdx, r15
    call grapheme_class_at
    cmp eax, -1
    je .bad
    add rdx, r15
    cmp rdx, r13                   ; A must end exactly where B starts
    jne .bad
    cmp eax, GCB_CONTROL
    je .safe
    cmp eax, GCB_LF
    je .safe
    cmp r14d, GCB_CONTROL
    je .safe
    cmp r14d, GCB_CR
    je .safe
    cmp eax, GCB_CR
    jne .a_not_cr
    cmp r14d, GCB_LF
    jne .safe
    jmp .step
.a_not_cr:
    cmp r14d, GCB_LF
    je .safe
    cmp eax, GCB_OTHER
    jne .step
    cmp r14d, GCB_OTHER
    je .safe
.step:
    mov r13, r15
    mov r14d, eax
    jmp .back
.safe:
    lea rdi, [rsp]
    call grapheme_state_init
.forward:
    mov rdi, rbx
    mov rsi, rbp
    mov rdx, r13
    lea rcx, [rsp]
    call grapheme_next
    cmp rax, -1
    je .bad
    cmp rax, r12
    jae .found
    mov r13, rax
    jmp .forward
.found:
    mov rax, r13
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

; rax=start of the scalar containing byte rdx, or -1 when more than three
; continuation bytes (or text start) precede a lead byte.  rbx=utf8.
grapheme_scalar_start:
    mov rax, rdx
    mov ecx, 3
.loop:
    movzx edx, byte [rbx + rax]
    and edx, 0xC0
    cmp edx, 0x80
    jne .done
    test rax, rax
    jz .bad
    test ecx, ecx
    jz .bad
    dec rax
    dec ecx
    jmp .loop
.done:
    ret
.bad:
    mov rax, -1
    ret

; eax=GCB class of the scalar at byte rdx and rdx=its length, or eax=-1 for
; ill-formed UTF-8.  rbx=utf8, rbp=len.  Clobbers rcx/rsi/rdi/r8-r11.
grapheme_class_at:
    lea rdi, [rbx + rdx]
    mov rsi, rbp
    sub rsi, rdx
    call utf8_decode
    cmp rax, -1
    je .bad
    push rdx
    mov edi, eax
    call grapheme_gcb
    pop rdx
    ret
.bad:
    mov eax, -1
    ret

; rax=cluster count or -1.  rdi=utf8, rsi=len.
grapheme_count:
    push rbx
    push rbp
    push r12
    push r13
    sub rsp, 40
    mov rbx, rdi
    mov rbp, rsi
    lea rdi, [rsp + 0]
    call grapheme_state_init
    test eax, eax
    jnz .bad
    xor r12d, r12d                 ; offset
    xor r13d, r13d                 ; count
.loop:
    cmp r12, rbp
    jae .ok
    mov rdi, rbx
    mov rsi, rbp
    mov rdx, r12
    lea rcx, [rsp + 0]
    call grapheme_next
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
include 'unicode_grapheme_data.inc'
