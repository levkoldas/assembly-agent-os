; composition_u32.asm - concrete caller-owned input composition (IME) state.
;
; Pure state machine.  See composition_u32.inc for the record layouts, key
; token convention, budgets and entry-point signatures.  No allocation, no
; globals and no document ownership: the caller supplies the dictionary and
; word table at init and the destination span at commit.

format ELF64
use64

include 'composition_u32.inc'
include 'dict_fst.inc'

public composition_init
public composition_reset
public composition_focus
public composition_key
public composition_text
public composition_select
public composition_move
public composition_backspace
public composition_delete
public composition_set_preedit
public composition_pending_len
public composition_commit
public composition_status

extrn utf8_valid
extrn utf8_encode
extrn grapheme_state_init
extrn grapheme_next
extrn dict_fst_complete

COMP_KEY_PROP_COUNT = 20

section '.text' executable

; --------------------------------------------------------------- helpers ---

; rdi = composition.  Clears preedit, candidates and any pending commit while
; preserving the configuration and focus identity.  Clobbers rax and rdi.
comp_clear_state:
    mov dword [rdi + C_PREEDIT_LEN], 0
    mov dword [rdi + C_CURSOR], 0
    mov dword [rdi + C_CAND_COUNT], 0
    mov dword [rdi + C_SELECTED], -1
    mov dword [rdi + C_COMMIT_MODE], 0
    mov dword [rdi + C_CAND_USED], 0
    mov dword [rdi + C_FLAGS], 0
    ret

; rdi = composition.  Sets or clears COMP_F_ACTIVE from the preedit length
; while preserving candidate-status flags when text remains.  Clobbers eax.
comp_mark_active:
    mov eax, [rdi + C_PREEDIT_LEN]
    test eax, eax
    jz .inactive
    or dword [rdi + C_FLAGS], COMP_F_ACTIVE
    ret
.inactive:
    and dword [rdi + C_FLAGS], COMP_F_CAND_OVERFLOW or COMP_F_CAND_TRUNC
    ret

; rdi = key token -> eax role.  The immutable table is sorted by key; a token
; outside every admitted range is COMP_ROLE_IGNORE.
comp_key_role:
    lea r8, [comp_key_props]
    mov ecx, COMP_KEY_PROP_COUNT
.loop:
    mov eax, [r8 + 0]
    cmp edi, eax
    jb .none
    mov eax, [r8 + 4]
    cmp edi, eax
    jbe .found
    add r8, 12
    dec ecx
    jnz .loop
.none:
    xor eax, eax
    ret
.found:
    mov eax, [r8 + 8]
    ret

; rdi = composition -> rax previous grapheme boundary before the cursor, or -1.
comp_prev_boundary:
    push rbx
    push rbp
    push r12
    push r13
    sub rsp, 32
    mov rbx, rdi
    mov ebp, [rbx + C_CURSOR]
    test ebp, ebp
    jz .none
    lea rdi, [rsp]
    call grapheme_state_init
    xor r12d, r12d                 ; previous boundary
    xor r13d, r13d                 ; scan offset
.loop:
    cmp r13d, ebp
    jae .prev
    lea rdi, [rbx + C_PREEDIT]
    mov esi, [rbx + C_PREEDIT_LEN]
    mov edx, r13d
    lea rcx, [rsp]
    call grapheme_next
    cmp rax, -1
    je .none
    cmp rax, rbp
    jae .prev
    mov r12d, eax
    mov r13d, eax
    jmp .loop
.prev:
    mov rax, r12
    jmp .out
.none:
    mov rax, -1
.out:
    add rsp, 32
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi = composition -> rax next grapheme boundary after the cursor, or -1.
comp_next_boundary:
    push rbx
    push rbp
    push r12
    push r13
    sub rsp, 32
    mov rbx, rdi
    mov ebp, [rbx + C_CURSOR]
    cmp ebp, [rbx + C_PREEDIT_LEN]
    jae .none
    lea rdi, [rsp]
    call grapheme_state_init
    xor r13d, r13d
.scan:
    cmp r13d, ebp
    jae .next
    lea rdi, [rbx + C_PREEDIT]
    mov esi, [rbx + C_PREEDIT_LEN]
    mov edx, r13d
    lea rcx, [rsp]
    call grapheme_next
    cmp rax, -1
    je .none
    cmp rax, rbp
    ja .none                        ; cursor was not a boundary
    mov r13d, eax
    jmp .scan
.next:
    lea rdi, [rbx + C_PREEDIT]
    mov esi, [rbx + C_PREEDIT_LEN]
    mov edx, ebp
    lea rcx, [rsp]
    call grapheme_next
    jmp .out
.none:
    mov rax, -1
.out:
    add rsp, 32
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi = composition.  Recomputes the bounded candidate list from the preedit
; prefix through dict_fst_complete.  The caller's work stack bounds traversal;
; the configured cap bounds emitted completions and text copies.  Clobbers
; caller-saved registers only.
comp_refresh_candidates:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 96
    mov rbx, rdi
    mov dword [rbx + C_CAND_COUNT], 0
    mov dword [rbx + C_SELECTED], -1
    mov dword [rbx + C_CAND_USED], 0
    and dword [rbx + C_FLAGS], COMP_F_ACTIVE
    mov r12d, [rbx + C_PREEDIT_LEN]
    test r12d, r12d
    jz .out
    mov rax, [rbx + C_DICT]
    test rax, rax
    jz .out
    mov rax, [rbx + C_WORK]
    mov [rsp], rax
    mov eax, [rbx + C_WORK_CAP]
    mov [rsp + 8], rax
    mov rdi, [rbx + C_DICT]
    lea rsi, [rbx + C_PREEDIT]
    mov edx, r12d
    lea rcx, [rsp + 16]
    mov r8d, [rbx + C_MAXCAND]
    lea r9, [rsp + 48]
    call dict_fst_complete
    cmp rax, -1
    je .overflow
    mov r13d, [rsp + 48]
    xor r14d, r14d                 ; completion index
    xor r15d, r15d                 ; candidate text bytes used
.loop:
    cmp r14d, r13d
    jae .finish
    mov eax, [rsp + 16 + r14 * 4]
    mov [rsp + 56], eax            ; payload id
    cmp eax, [rbx + C_WORD_COUNT]
    jae .skip
    mov rdx, [rbx + C_WORDS]
    mov ecx, eax
    shl rcx, 4
    add rdx, rcx
    mov ebp, [rdx + DICT_WORD_LEN]
    test ebp, ebp
    jz .skip
    cmp ebp, COMP_CAND_TEXT_MAX
    ja .skip
    mov rdi, [rdx + DICT_WORD_PTR]
    test rdi, rdi
    jz .skip
    cmp ebp, r12d
    jb .skip
    mov rsi, rdi
    lea rdi, [rbx + C_PREEDIT]
    mov ecx, r12d
    repe cmpsb
    jne .skip
    mov rdx, [rbx + C_WORDS]
    mov eax, [rsp + 56]
    mov ecx, eax
    shl rcx, 4
    add rdx, rcx
    mov rdi, [rdx + DICT_WORD_PTR]
    mov esi, ebp
    call utf8_valid
    test eax, eax
    jz .skip
    mov eax, r15d
    add eax, ebp
    cmp eax, COMP_CAND_BYTES
    ja .truncated
    mov rdx, [rbx + C_WORDS]
    mov eax, [rsp + 56]
    mov ecx, eax
    shl rcx, 4
    add rdx, rcx
    mov ecx, r14d
    imul rcx, CE_SIZE
    lea rdi, [rbx + C_CANDS]
    add rdi, rcx
    mov eax, [rsp + 56]
    mov [rdi + CE_ID], eax
    mov [rdi + CE_RANK], r14d
    mov [rdi + CE_OFF], r15d
    mov [rdi + CE_LEN], ebp
    lea rdi, [rbx + C_CAND_BYTES]
    add rdi, r15
    mov rsi, [rdx + DICT_WORD_PTR]
    mov ecx, ebp
    rep movsb
    add r15d, ebp
    inc dword [rbx + C_CAND_COUNT]
    jmp .next
.next:
    inc r14d
    jmp .loop
.skip:
    or dword [rbx + C_FLAGS], COMP_F_CAND_TRUNC
    inc r14d
    jmp .loop
.truncated:
    or dword [rbx + C_FLAGS], COMP_F_CAND_TRUNC
.finish:
    mov [rbx + C_CAND_USED], r15d
    cmp dword [rbx + C_CAND_COUNT], 0
    je .out
    mov dword [rbx + C_SELECTED], 0
    jmp .out
.overflow:
    or dword [rbx + C_FLAGS], COMP_F_CAND_OVERFLOW
    mov dword [rbx + C_CAND_COUNT], 0
    mov dword [rbx + C_SELECTED], -1
    mov dword [rbx + C_CAND_USED], 0
.out:
    add rsp, 96
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi = composition, rsi = source UTF-8 bytes, edx = length 1..4.
; Inserts at the cursor (always a grapheme boundary), refreshes candidates.
comp_insert:
    push rbx
    push rbp
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov ebp, edx
    test ebp, ebp
    jz .args
    cmp ebp, 4
    ja .args
    mov eax, [rbx + C_PREEDIT_LEN]
    add eax, ebp
    cmp eax, COMP_PREEDIT_CAP
    ja .cap
    mov ecx, [rbx + C_PREEDIT_LEN]
    sub ecx, [rbx + C_CURSOR]
    jz .copy
    mov esi, [rbx + C_PREEDIT_LEN]
    lea rsi, [rbx + rsi + C_PREEDIT - 1]
    mov edi, [rbx + C_PREEDIT_LEN]
    dec edi
    add edi, ebp
    lea rdi, [rbx + rdi + C_PREEDIT]
.shift:
    mov al, [rsi]
    mov [rdi], al
    dec rsi
    dec rdi
    dec ecx
    jnz .shift
.copy:
    lea rdi, [rbx + C_PREEDIT]
    mov eax, [rbx + C_CURSOR]
    add rdi, rax
    mov rsi, r12
    mov ecx, ebp
    rep movsb
    add [rbx + C_PREEDIT_LEN], ebp
    add [rbx + C_CURSOR], ebp
    or dword [rbx + C_FLAGS], COMP_F_ACTIVE
    mov dword [rbx + C_COMMIT_MODE], 0
    mov rdi, rbx
    call comp_refresh_candidates
    mov dword [rbx + C_LAST_ACTION], COMP_ACT_UPDATE
    mov eax, COMP_ACT_UPDATE
    jmp .out
.args:
    mov eax, COMP_E_ARGS
    jmp .out
.cap:
    mov eax, COMP_E_CAP
.out:
    pop r12
    pop rbp
    pop rbx
    ret

; rdi = composition -> eax COMP_ACT_COMMIT when a non-empty preedit can be
; committed, COMP_ACT_NONE otherwise.  Selects the candidate when one is
; available, else the raw preedit.
comp_prepare_commit:
    mov eax, [rdi + C_PREEDIT_LEN]
    test eax, eax
    jz .none
    mov dword [rdi + C_COMMIT_MODE], 0
    mov ecx, [rdi + C_CAND_COUNT]
    test ecx, ecx
    jz .ready
    mov edx, [rdi + C_SELECTED]
    cmp edx, ecx
    jae .ready
    mov dword [rdi + C_COMMIT_MODE], 1
.ready:
    mov dword [rdi + C_LAST_ACTION], COMP_ACT_COMMIT
    mov eax, COMP_ACT_COMMIT
    ret
.none:
    xor eax, eax
    ret

; --------------------------------------------------------------- public ----

; rdi = composition, rsi = config or 0.
composition_init:
    push rbx
    push r12
    test rdi, rdi
    jz .args
    mov rbx, rdi
    mov rdi, rbx
    xor eax, eax
    mov ecx, C_SIZE / 8
    rep stosq
    mov dword [rbx + C_SELECTED], -1
    mov dword [rbx + C_MAXCAND], COMP_CAND_MAX
    test rsi, rsi
    jz .ok
    mov r12, rsi
    cmp dword [r12 + CC_FLAGS], 0
    jne .args
    mov eax, [r12 + CC_MAXCAND]
    test eax, eax
    jz .args
    cmp eax, COMP_CAND_MAX
    ja .args
    mov [rbx + C_MAXCAND], eax
    mov rax, [r12 + CC_DICT]
    mov [rbx + C_DICT], rax
    test rax, rax
    jz .ok
    mov rax, [r12 + CC_WORDS]
    test rax, rax
    jz .args
    mov [rbx + C_WORDS], rax
    mov eax, [r12 + CC_WORD_COUNT]
    test eax, eax
    jz .args
    mov [rbx + C_WORD_COUNT], eax
    mov rax, [r12 + CC_WORK]
    test rax, rax
    jz .args
    mov [rbx + C_WORK], rax
    mov eax, [r12 + CC_WORK_CAP]
    test eax, eax
    jz .args
    mov [rbx + C_WORK_CAP], eax
.ok:
    xor eax, eax
    jmp .out
.args:
    mov eax, COMP_E_ARGS
.out:
    pop r12
    pop rbx
    ret

; rdi = composition.  Keeps configuration and focus, clears preedit/candidates.
composition_reset:
    test rdi, rdi
    jz .args
    call comp_clear_state
    inc dword [rdi + C_GENERATION]
    mov dword [rdi + C_LAST_ACTION], COMP_ACT_NONE
    xor eax, eax
    ret
.args:
    mov eax, COMP_E_ARGS
    ret

; rdi = composition, rsi = owner, rdx = token.  A different identity cancels
; any active preedit or pending commit before taking ownership.
composition_focus:
    test rdi, rdi
    jz .args
    mov eax, [rdi + C_FOCUS_OWNER]
    cmp eax, esi
    jne .changed
    mov eax, [rdi + C_FOCUS_TOKEN]
    cmp eax, edx
    jne .changed
    xor eax, eax
    ret
.changed:
    mov [rdi + C_FOCUS_OWNER], esi
    mov [rdi + C_FOCUS_TOKEN], edx
    inc dword [rdi + C_FOCUS_GEN]
    call comp_clear_state
    mov dword [rdi + C_LAST_ACTION], COMP_ACT_FOCUS
    mov eax, COMP_ACT_FOCUS
    ret
.args:
    mov eax, COMP_E_ARGS
    ret

; rdi = composition, esi = key token.
composition_key:
    test rdi, rdi
    jz .args_direct
    push rbx
    push r12
    mov rbx, rdi
    mov r12d, esi
    mov edi, esi
    call comp_key_role
    cmp eax, COMP_ROLE_TEXT
    je .text
    cmp eax, COMP_ROLE_SPACE
    je .space
    cmp eax, COMP_ROLE_ENTER
    je .enter
    cmp eax, COMP_ROLE_ESCAPE
    je .escape
    cmp eax, COMP_ROLE_BACKSPACE
    je .backspace
    cmp eax, COMP_ROLE_DELETE
    je .delete
    cmp eax, COMP_ROLE_CAND_NEXT
    je .cand_next
    cmp eax, COMP_ROLE_CAND_PREV
    je .cand_prev
    cmp eax, COMP_ROLE_LEFT
    je .left
    cmp eax, COMP_ROLE_RIGHT
    je .right
    cmp eax, COMP_ROLE_HOME
    je .home
    cmp eax, COMP_ROLE_END
    je .end
    mov eax, COMP_ACT_IGNORED
    jmp .out
.text:
    mov rdi, rbx
    mov esi, r12d
    call composition_text
    jmp .out
.space:
    cmp dword [rbx + C_CAND_COUNT], 0
    je .literal_space
    mov rdi, rbx
    call comp_prepare_commit
    jmp .out
.literal_space:
    mov rdi, rbx
    mov esi, 0x20
    call composition_text
    jmp .out
.enter:
    mov rdi, rbx
    call comp_prepare_commit
    jmp .out
.escape:
    mov eax, [rbx + C_PREEDIT_LEN]
    or eax, [rbx + C_CAND_COUNT]
    or eax, [rbx + C_COMMIT_MODE]
    test eax, eax
    jz .none
    mov rdi, rbx
    call comp_clear_state
    mov dword [rbx + C_LAST_ACTION], COMP_ACT_CANCEL
    mov eax, COMP_ACT_CANCEL
    jmp .out
.backspace:
    mov rdi, rbx
    call composition_backspace
    jmp .out
.delete:
    mov rdi, rbx
    call composition_delete
    jmp .out
.cand_next:
    mov ecx, [rbx + C_CAND_COUNT]
    test ecx, ecx
    jz .ignored
    mov eax, [rbx + C_SELECTED]
    inc eax
    cmp eax, ecx
    jb .selected
    xor eax, eax
.selected:
    mov [rbx + C_SELECTED], eax
    mov dword [rbx + C_LAST_ACTION], COMP_ACT_CANDIDATES
    mov eax, COMP_ACT_CANDIDATES
    jmp .out
.cand_prev:
    mov ecx, [rbx + C_CAND_COUNT]
    test ecx, ecx
    jz .ignored
    mov eax, [rbx + C_SELECTED]
    test eax, eax
    jz .wrap
    dec eax
    jmp .selected
.wrap:
    lea eax, [ecx - 1]
    jmp .selected
.ignored:
    mov eax, COMP_ACT_IGNORED
    jmp .out
.left:
    mov rdi, rbx
    mov esi, -1
    call composition_move
    jmp .out
.right:
    mov rdi, rbx
    mov esi, 1
    call composition_move
    jmp .out
.home:
    mov eax, [rbx + C_CURSOR]
    test eax, eax
    jz .none
    mov dword [rbx + C_CURSOR], 0
    mov dword [rbx + C_COMMIT_MODE], 0
    mov dword [rbx + C_LAST_ACTION], COMP_ACT_UPDATE
    mov eax, COMP_ACT_UPDATE
    jmp .out
.end:
    mov eax, [rbx + C_PREEDIT_LEN]
    cmp eax, [rbx + C_CURSOR]
    je .none
    mov [rbx + C_CURSOR], eax
    mov dword [rbx + C_COMMIT_MODE], 0
    mov dword [rbx + C_LAST_ACTION], COMP_ACT_UPDATE
    mov eax, COMP_ACT_UPDATE
    jmp .out
.none:
    xor eax, eax
.out:
    pop r12
    pop rbx
    ret
.args_direct:
    mov eax, COMP_E_ARGS
    ret

; rdi = composition, esi = Unicode scalar.
composition_text:
    test rdi, rdi
    jz .args
    cmp esi, 0x10FFFF
    ja .utf8
    cmp esi, 0xD800
    jb .encode
    cmp esi, 0xDFFF
    jbe .utf8
.encode:
    push rbx
    sub rsp, 16
    mov rbx, rdi
    mov edi, esi
    lea rsi, [rsp]
    call utf8_encode
    test eax, eax
    jz .bad
    mov rdi, rbx
    lea rsi, [rsp]
    mov edx, eax
    call comp_insert
    add rsp, 16
    pop rbx
    ret
.bad:
    add rsp, 16
    pop rbx
    mov eax, COMP_E_UTF8
    ret
.args:
    mov eax, COMP_E_ARGS
    ret
.utf8:
    mov eax, COMP_E_UTF8
    ret

; rdi = composition, esi = candidate index.
composition_select:
    test rdi, rdi
    jz .args
    mov eax, esi
    cmp eax, [rdi + C_CAND_COUNT]
    jae .args
    mov [rdi + C_SELECTED], eax
    mov dword [rdi + C_LAST_ACTION], COMP_ACT_CANDIDATES
    mov eax, COMP_ACT_CANDIDATES
    ret
.args:
    mov eax, COMP_E_ARGS
    ret

; rdi = composition, esi = signed cluster delta.
composition_move:
    test rdi, rdi
    jz .args
    push rbx
    push r12
    push r13
    mov rbx, rdi
    xor r13d, r13d
    test esi, esi
    jz .none
    js .back
    mov r12d, esi
    cmp r12d, COMP_PREEDIT_CAP
    jbe .forward_loop
    mov r12d, COMP_PREEDIT_CAP
.forward_loop:
    test r12d, r12d
    jz .changed
    mov rdi, rbx
    call comp_next_boundary
    cmp rax, -1
    je .changed
    mov [rbx + C_CURSOR], eax
    mov r13d, 1
    dec r12d
    jmp .forward_loop
.back:
    cmp esi, -COMP_PREEDIT_CAP
    jge .back_ok
    mov r12d, COMP_PREEDIT_CAP
    jmp .back_loop
.back_ok:
    mov r12d, esi
    neg r12d
.back_loop:
    test r12d, r12d
    jz .changed
    mov rdi, rbx
    call comp_prev_boundary
    cmp rax, -1
    je .changed
    mov [rbx + C_CURSOR], eax
    mov r13d, 1
    dec r12d
    jmp .back_loop
.changed:
    test r13d, r13d
    jz .none
    mov dword [rbx + C_COMMIT_MODE], 0
    mov dword [rbx + C_LAST_ACTION], COMP_ACT_UPDATE
    mov eax, COMP_ACT_UPDATE
    jmp .out
.none:
    xor eax, eax
.out:
    pop r13
    pop r12
    pop rbx
    ret
.args:
    mov eax, COMP_E_ARGS
    ret

; rdi = composition.  Deletes the grapheme before the cursor.
composition_backspace:
    test rdi, rdi
    jz .args
    push rbx
    mov rbx, rdi
    cmp dword [rbx + C_CURSOR], 0
    je .none
    mov rdi, rbx
    call comp_prev_boundary
    cmp rax, -1
    je .state
    mov r9d, eax                   ; previous boundary
    mov r8d, [rbx + C_CURSOR]
    mov ecx, [rbx + C_PREEDIT_LEN]
    sub ecx, r8d
    lea rdi, [rbx + C_PREEDIT]
    add rdi, r9
    lea rsi, [rbx + C_PREEDIT]
    add rsi, r8
    rep movsb
    mov eax, r8d
    sub eax, r9d
    sub [rbx + C_PREEDIT_LEN], eax
    mov [rbx + C_CURSOR], r9d
    mov dword [rbx + C_COMMIT_MODE], 0
    mov rdi, rbx
    call comp_mark_active
    mov rdi, rbx
    call comp_refresh_candidates
    mov dword [rbx + C_LAST_ACTION], COMP_ACT_UPDATE
    mov eax, COMP_ACT_UPDATE
    jmp .out
.state:
    mov eax, COMP_E_STATE
    jmp .out
.none:
    xor eax, eax
.out:
    pop rbx
    ret
.args:
    mov eax, COMP_E_ARGS
    ret

; rdi = composition.  Deletes the grapheme after the cursor.
composition_delete:
    test rdi, rdi
    jz .args
    push rbx
    mov rbx, rdi
    mov eax, [rbx + C_CURSOR]
    cmp eax, [rbx + C_PREEDIT_LEN]
    jae .none
    mov rdi, rbx
    call comp_next_boundary
    cmp rax, -1
    je .state
    mov r9d, eax                   ; next boundary
    mov r8d, [rbx + C_CURSOR]
    mov ecx, [rbx + C_PREEDIT_LEN]
    sub ecx, r9d
    lea rdi, [rbx + C_PREEDIT]
    add rdi, r8
    lea rsi, [rbx + C_PREEDIT]
    add rsi, r9
    rep movsb
    mov eax, r9d
    sub eax, r8d
    sub [rbx + C_PREEDIT_LEN], eax
    mov dword [rbx + C_COMMIT_MODE], 0
    mov rdi, rbx
    call comp_mark_active
    mov rdi, rbx
    call comp_refresh_candidates
    mov dword [rbx + C_LAST_ACTION], COMP_ACT_UPDATE
    mov eax, COMP_ACT_UPDATE
    jmp .out
.state:
    mov eax, COMP_E_STATE
    jmp .out
.none:
    xor eax, eax
.out:
    pop rbx
    ret
.args:
    mov eax, COMP_E_ARGS
    ret

; rdi = composition, rsi = UTF-8 bytes, rdx = length.
composition_set_preedit:
    test rdi, rdi
    jz .args
    cmp rdx, COMP_PREEDIT_CAP
    ja .cap
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    test r13d, r13d
    jz .copy
    test r12, r12
    jz .bad_args
    mov rdi, r12
    mov esi, r13d
    call utf8_valid
    test eax, eax
    jz .bad_utf8
.copy:
    mov rdi, rbx
    call comp_clear_state
    mov ecx, r13d
    test ecx, ecx
    jz .stored
    mov rsi, r12
    lea rdi, [rbx + C_PREEDIT]
    rep movsb
.stored:
    mov [rbx + C_PREEDIT_LEN], r13d
    mov [rbx + C_CURSOR], r13d
    mov rdi, rbx
    call comp_mark_active
    mov rdi, rbx
    call comp_refresh_candidates
    mov dword [rbx + C_LAST_ACTION], COMP_ACT_UPDATE
    mov eax, COMP_ACT_UPDATE
    jmp .out
.bad_args:
    mov eax, COMP_E_ARGS
    jmp .out
.bad_utf8:
    mov eax, COMP_E_UTF8
    jmp .out
.out:
    pop r13
    pop r12
    pop rbx
    ret
.cap:
    mov eax, COMP_E_CAP
    ret
.args:
    mov eax, COMP_E_ARGS
    ret

; rdi = composition -> rax pending commit bytes, -1 when invalid.
composition_pending_len:
    test rdi, rdi
    jz .bad
    cmp dword [rdi + C_COMMIT_MODE], 1
    je .selected
    mov eax, [rdi + C_PREEDIT_LEN]
    ret
.selected:
    mov ecx, [rdi + C_SELECTED]
    cmp ecx, [rdi + C_CAND_COUNT]
    jae .bad
    imul rcx, CE_SIZE
    lea rdx, [rdi + C_CANDS]
    add rdx, rcx
    mov ecx, [rdx + CE_OFF]
    mov eax, [rdx + CE_LEN]
    add ecx, eax
    cmp ecx, COMP_CAND_BYTES
    ja .bad
    ret
.bad:
    mov rax, -1
    ret

; rdi = composition, rsi = destination, rdx = capacity.
composition_commit:
    test rdi, rdi
    jz .args_direct
    push rbx
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, rbx
    call composition_pending_len
    cmp rax, 0
    jl .state
    mov r14, rax
    test rax, rax
    jz .clear
    cmp r13, r14
    jb .cap
    test r12, r12
    jz .args
    cmp dword [rbx + C_COMMIT_MODE], 1
    je .copy_selected
    lea rsi, [rbx + C_PREEDIT]
    mov rdi, r12
    mov ecx, r14d
    rep movsb
    jmp .clear
.copy_selected:
    mov ecx, [rbx + C_SELECTED]
    cmp ecx, [rbx + C_CAND_COUNT]
    jae .state
    imul rcx, CE_SIZE
    lea rdx, [rbx + C_CANDS]
    add rdx, rcx
    mov ecx, [rdx + CE_OFF]
    mov eax, [rdx + CE_LEN]
    cmp eax, r14d
    jne .state
    lea rsi, [rbx + C_CAND_BYTES]
    add rsi, rcx
    mov rdi, r12
    mov ecx, r14d
    rep movsb
.clear:
    mov rdi, rbx
    call comp_clear_state
    inc dword [rbx + C_GENERATION]
    mov dword [rbx + C_LAST_ACTION], COMP_ACT_NONE
    mov rax, r14
    jmp .out
.cap:
    mov rax, COMP_E_CAP
    jmp .out
.state:
    mov rax, COMP_E_STATE
    jmp .out
.args:
    mov rax, COMP_E_ARGS
.out:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.args_direct:
    mov rax, COMP_E_ARGS
    ret

; rdi = composition, rsi = status record.
composition_status:
    test rdi, rdi
    jz .args
    test rsi, rsi
    jz .args
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
    mov eax, [rbx + C_FLAGS]
    and eax, COMP_F_ACTIVE
    mov [r12 + CS_ACTIVE], eax
    mov eax, [rbx + C_FOCUS_OWNER]
    mov [r12 + CS_FOCUS_OWNER], eax
    mov eax, [rbx + C_FOCUS_TOKEN]
    mov [r12 + CS_FOCUS_TOKEN], eax
    mov eax, [rbx + C_PREEDIT_LEN]
    mov [r12 + CS_PREEDIT_LEN], eax
    mov eax, [rbx + C_CURSOR]
    mov [r12 + CS_CURSOR], eax
    mov eax, [rbx + C_SELECTED]
    mov [r12 + CS_SELECTED], eax
    mov eax, [rbx + C_CAND_COUNT]
    mov [r12 + CS_CAND_COUNT], eax
    mov eax, [rbx + C_FLAGS]
    mov [r12 + CS_FLAGS], eax
    mov eax, [rbx + C_LAST_ACTION]
    mov [r12 + CS_LAST_ACTION], eax
    mov eax, [rbx + C_COMMIT_MODE]
    mov [r12 + CS_COMMIT_MODE], eax
    mov rdi, rbx
    call composition_pending_len
    test rax, rax
    jns .store_len
    xor eax, eax
.store_len:
    mov [r12 + CS_COMMIT_LEN], eax
    mov dword [r12 + CS_PREEDIT_CAP], COMP_PREEDIT_CAP
    mov dword [r12 + CS_CAND_CAP], COMP_CAND_MAX
    mov dword [r12 + CS_RESERVED], 0
    xor eax, eax
    jmp .out
.args:
    mov eax, COMP_E_ARGS
    ret
.out:
    pop r12
    pop rbx
    ret

section '.rodata' align 16
; Immutable key-role property table: first key, last key, role.  Sorted and
; non-overlapping; tokens outside the admitted ranges are ignored.
comp_key_props:
    dd 0x00, 0x07, COMP_ROLE_IGNORE
    dd 0x08, 0x08, COMP_ROLE_BACKSPACE
    dd 0x09, 0x09, COMP_ROLE_CAND_NEXT
    dd 0x0A, 0x0A, COMP_ROLE_IGNORE
    dd 0x0B, 0x0C, COMP_ROLE_IGNORE
    dd 0x0D, 0x0D, COMP_ROLE_ENTER
    dd 0x0E, 0x1A, COMP_ROLE_IGNORE
    dd 0x1B, 0x1B, COMP_ROLE_ESCAPE
    dd 0x1C, 0x1F, COMP_ROLE_IGNORE
    dd 0x20, 0x20, COMP_ROLE_SPACE
    dd 0x21, 0x7E, COMP_ROLE_TEXT
    dd 0x7F, 0xFF, COMP_ROLE_IGNORE
    dd 0x101, 0x101, COMP_ROLE_CAND_PREV
    dd 0x102, 0x102, COMP_ROLE_CAND_NEXT
    dd 0x103, 0x103, COMP_ROLE_LEFT
    dd 0x104, 0x104, COMP_ROLE_RIGHT
    dd 0x105, 0x105, COMP_ROLE_HOME
    dd 0x106, 0x106, COMP_ROLE_END
    dd 0x107, 0x107, COMP_ROLE_DELETE
    dd 0x108, 0x109, COMP_ROLE_IGNORE
comp_key_props_end:
assert (comp_key_props_end - comp_key_props) / 12 = COMP_KEY_PROP_COUNT
