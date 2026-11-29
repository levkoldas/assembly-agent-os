; Host tests for semantic accessibility actions, focus traversal, label
; prefix search and the workspace shell context.  The test owns every other
; context and record array; no guest hardware is involved.
format ELF64
use64
include '../apps/access.inc'

extrn access_ctx_init
extrn access_ctx_count
extrn access_ctx_add
extrn access_ctx_bounds
extrn access_activate
extrn access_activate_at
extrn access_focus_next
extrn access_focus_get
extrn access_capture_set
extrn access_capture_get
extrn access_retire
extrn access_search_labels
extrn access_action_for_key

extrn access_reset
extrn access_add_view
extrn access_count
extrn access_next
extrn access_handle
extrn access_shell_activate
extrn access_shell_add_spec
extrn access_label
extrn access_role
extrn access_state
extrn access_bounds

macro ctl lbl, role, state, op, x, y, w, h, payload, owner, ws, cflags
{
    lea rax, [lbl]
    mov [spec + AS_LABEL], rax
    mov dword [spec + AS_ROLE], role
    mov dword [spec + AS_STATE], state
    mov dword [spec + AS_PAD], 0
    mov dword [spec + AS_OP], op
    mov dword [spec + AS_X], x
    mov dword [spec + AS_Y], y
    mov dword [spec + AS_W], w
    mov dword [spec + AS_H], h
    push rax
    mov rax, payload
    mov [spec + AS_PAYLOAD], rax
    pop rax
    mov qword [spec + AS_VIEW], 0
    mov dword [spec + AS_OWNER], owner
    mov dword [spec + AS_WS], ws
    mov dword [spec + AS_CFLAGS], cflags
}

section '.text' executable
public _start
_start:
    cld

    ; ---------------------------------------------------- two contexts ----
    lea rdi, [ctxa]
    lea rsi, [recs_a]
    mov edx, 8
    mov ecx, 7
    mov r8d, 3
    call access_ctx_init
    cmp eax, ACCESS_OK
    jne .f1
    lea rdi, [ctxb]
    lea rsi, [recs_b]
    mov edx, 8
    mov ecx, 9
    mov r8d, 4
    call access_ctx_init
    cmp eax, ACCESS_OK
    jne .f1

    ; Control 0: Open File, semantic OPEN with payload.
    ctl lbl_open, 2, 0, ACCESS_OP_OPEN, 10, 20, 100, 20, 0x1111, 7, 3, ACCESS_CTL_ENABLED
    lea rdi, [ctxa]
    lea rsi, [spec]
    call access_ctx_add
    cmp eax, ACCESS_OK
    jne .f2
    test edx, edx
    jz .f2
    mov [h_open], edx

    ; Control 1: Save As.
    ctl lbl_save, 3, 0, ACCESS_OP_SELECT, 10, 50, 100, 20, 0x2222, 7, 3, ACCESS_CTL_ENABLED
    lea rdi, [ctxa]
    lea rsi, [spec]
    call access_ctx_add
    cmp eax, ACCESS_OK
    jne .f2
    mov [h_save], edx

    ; Control 2: disabled, must never activate or take focus.
    ctl lbl_disabled, 4, 0, ACCESS_OP_TOGGLE, 10, 80, 100, 20, 0x3333, 7, 3, 0
    lea rdi, [ctxa]
    lea rsi, [spec]
    call access_ctx_add
    cmp eax, ACCESS_OK
    jne .f2
    mov [h_disabled], edx

    ; Control 3: enabled but no semantic operation, skipped by focus.
    ctl lbl_noaction, 5, 0, ACCESS_OP_NONE, 10, 110, 100, 20, 0, 7, 3, ACCESS_CTL_ENABLED
    lea rdi, [ctxa]
    lea rsi, [spec]
    call access_ctx_add
    cmp eax, ACCESS_OK
    jne .f2
    mov [h_noaction], edx

    ; Control 4: Close, used for retirement and capture tests.
    ctl lbl_close, 6, 0, ACCESS_OP_RUN, 200, 20, 50, 20, 0x4444, 7, 3, ACCESS_CTL_ENABLED
    lea rdi, [ctxa]
    lea rsi, [spec]
    call access_ctx_add
    cmp eax, ACCESS_OK
    jne .f2
    mov [h_close], edx

    lea rdi, [ctxa]
    call access_ctx_count
    cmp eax, 5
    jne .f2

    ; Independent context B.
    ctl lbl_bonly, 7, 0, ACCESS_OP_RUN, 0, 0, 50, 50, 0x9999, 9, 4, ACCESS_CTL_ENABLED
    lea rdi, [ctxb]
    lea rsi, [spec]
    call access_ctx_add
    cmp eax, ACCESS_OK
    jne .f3
    mov [h_b], edx
    lea rdi, [ctxb]
    call access_ctx_count
    cmp eax, 1
    jne .f3
    lea rdi, [ctxa]
    call access_ctx_count
    cmp eax, 5
    jne .f3

    ; ------------------------------- semantic / pointer / keyboard ------
    ; Semantic activation.
    lea rdi, [ctxa]
    mov esi, [h_open]
    lea rdx, [res1]
    call access_activate
    cmp eax, ACCESS_OK
    jne .f4
    cmp dword [res1 + AR_STATUS], ACCESS_OK
    jne .f4
    cmp dword [res1 + AR_OP], ACCESS_OP_OPEN
    jne .f4
    mov eax, [res1 + AR_HANDLE]
    cmp eax, [h_open]
    jne .f4
    cmp dword [res1 + AR_OWNER], 7
    jne .f4
    cmp dword [res1 + AR_WS], 3
    jne .f4
    cmp qword [res1 + AR_PAYLOAD], 0x1111
    jne .f4
    mov rax, [res1 + AR_LABEL]
    lea rdx, [lbl_open]
    cmp rax, rdx
    jne .f4

    lea rdi, [ctxa]
    mov esi, [h_open]
    lea rdx, [bnds]
    call access_ctx_bounds
    cmp eax, ACCESS_OK
    jne .f4
    cmp dword [bnds + 0], 10
    jne .f4
    cmp dword [bnds + 4], 20
    jne .f4
    cmp dword [bnds + 8], 100
    jne .f4
    cmp dword [bnds + 12], 20
    jne .f4

    ; Pointer activation inside the same control yields the same record.
    lea rdi, [ctxa]
    mov esi, 15
    mov edx, 25
    lea rcx, [res2]
    call access_activate_at
    cmp eax, ACCESS_OK
    jne .f4
    lea rdi, [res1]
    lea rsi, [res2]
    call result_equal
    test eax, eax
    jnz .f4

    ; Disabled and operation-less controls answer honestly.
    lea rdi, [ctxa]
    mov esi, [h_disabled]
    lea rdx, [res2]
    call access_activate
    cmp eax, ACCESS_EDISABLED
    jne .f5
    lea rdi, [ctxa]
    mov esi, [h_noaction]
    lea rdx, [res2]
    call access_activate
    cmp eax, ACCESS_ENOACTION
    jne .f5
    lea rdi, [ctxa]
    mov esi, 900
    mov edx, 900
    lea rcx, [res2]
    call access_activate_at
    cmp eax, ACCESS_ENOHIT
    jne .f5

    ; Keyboard: Tab focuses first actionable control, Enter activates it.
    lea rdi, [ctxa]
    call access_focus_get
    test eax, eax
    jnz .f6
    lea rdi, [ctxa]
    mov esi, 1
    call access_focus_next
    cmp eax, ACCESS_OK
    jne .f6
    cmp edx, [h_open]
    jne .f6
    ; A delta steps through the same ordered, enabled, actionable controls.
    lea rdi, [ctxa]
    mov esi, 2
    call access_focus_next
    cmp eax, ACCESS_OK
    jne .f6
    cmp edx, [h_close]
    jne .f6
    lea rdi, [ctxa]
    mov esi, -2
    call access_focus_next
    cmp eax, ACCESS_OK
    jne .f6
    cmp edx, [h_open]
    jne .f6
    lea rdi, [ctxa]
    mov esi, ACCESS_KEY_ENTER
    lea rdx, [res3]
    call access_action_for_key
    cmp eax, ACCESS_OK
    jne .f6
    lea rdi, [res1]
    lea rsi, [res3]
    call result_equal
    test eax, eax
    jnz .f6

    ; Focus order skips disabled and operation-less records.
    lea rdi, [ctxa]
    mov esi, 1
    call access_focus_next
    cmp edx, [h_save]
    jne .f6
    lea rdi, [ctxa]
    mov esi, 1
    call access_focus_next
    cmp edx, [h_close]
    jne .f6
    lea rdi, [ctxa]
    mov esi, 1
    call access_focus_next
    cmp edx, [h_open]
    jne .f6
    lea rdi, [ctxa]
    mov esi, -1
    call access_focus_next
    cmp edx, [h_close]
    jne .f6
    lea rdi, [ctxa]
    xor esi, esi
    call access_focus_next
    cmp edx, [h_close]
    jne .f6

    ; Arrow keys traverse, Escape clears focus, unknown keys are rejected.
    lea rdi, [ctxa]
    mov esi, ACCESS_KEY_DOWN
    lea rdx, [res2]
    call access_action_for_key
    cmp eax, ACCESS_OK
    jne .f6
    cmp dword [res2 + AR_OP], ACCESS_OP_FOCUS
    jne .f6
    mov eax, [res2 + AR_HANDLE]
    cmp eax, [h_open]
    jne .f6
    lea rdi, [ctxa]
    mov esi, ACCESS_KEY_ESCAPE
    lea rdx, [res2]
    call access_action_for_key
    cmp eax, ACCESS_OK
    jne .f6
    cmp dword [res2 + AR_HANDLE], 0
    jne .f6
    lea rdi, [ctxa]
    call access_focus_get
    test eax, eax
    jnz .f6
    lea rdi, [ctxa]
    mov esi, ACCESS_KEY_ENTER
    lea rdx, [res2]
    call access_action_for_key
    cmp eax, ACCESS_ENOFOCUS
    jne .f6
    lea rdi, [ctxa]
    mov esi, 'x'
    lea rdx, [res2]
    call access_action_for_key
    cmp eax, ACCESS_EKEY
    jne .f6

    ; ----------------------------------- retirement and stale handles ----
    ; Capture Save As, retire it, and verify capture and handle are cleared.
    lea rdi, [ctxa]
    mov esi, [h_save]
    call access_capture_set
    cmp eax, ACCESS_OK
    jne .f7
    lea rdi, [ctxa]
    call access_capture_get
    cmp eax, [h_save]
    jne .f7
    lea rdi, [ctxa]
    mov esi, [h_save]
    call access_retire
    cmp eax, ACCESS_OK
    jne .f7
    lea rdi, [ctxa]
    mov esi, [h_save]
    lea rdx, [res2]
    call access_activate
    cmp eax, ACCESS_ESTALE
    jne .f7
    cmp dword [res2 + AR_STATUS], ACCESS_ESTALE
    jne .f7
    lea rdi, [ctxa]
    call access_capture_get
    test eax, eax
    jnz .f7
    lea rdi, [ctxa]
    call access_ctx_count
    cmp eax, 4
    jne .f7

    ; Focus skips the retired slot.
    lea rdi, [ctxa]
    mov esi, 1
    call access_focus_next
    cmp edx, [h_open]
    jne .f7
    lea rdi, [ctxa]
    mov esi, 1
    call access_focus_next
    cmp edx, [h_close]
    jne .f7

    ; Retiring the focused and captured target clears both without dangling.
    lea rdi, [ctxa]
    mov esi, [h_close]
    call access_capture_set
    cmp eax, ACCESS_OK
    jne .f8
    lea rdi, [ctxa]
    mov esi, [h_close]
    call access_retire
    cmp eax, ACCESS_OK
    jne .f8
    lea rdi, [ctxa]
    call access_focus_get
    test eax, eax
    jnz .f8
    lea rdi, [ctxa]
    call access_capture_get
    test eax, eax
    jnz .f8
    lea rdi, [ctxa]
    mov esi, [h_close]
    lea rdx, [res2]
    call access_activate
    cmp eax, ACCESS_ESTALE
    jne .f8

    ; Slot reuse invalidates the old handle and issues a distinct new one.
    ctl lbl_repl, 8, 0, ACCESS_OP_SELECT, 10, 80, 100, 20, 0x5555, 7, 3, ACCESS_CTL_ENABLED
    lea rdi, [ctxa]
    lea rsi, [spec]
    call access_ctx_add
    cmp eax, ACCESS_OK
    jne .f8
    mov [h_repl], edx
    mov eax, edx
    and eax, 0xFFFF
    cmp eax, 1
    jne .f8
    mov eax, [h_repl]
    cmp eax, [h_save]
    je .f8
    lea rdi, [ctxa]
    mov esi, [h_save]
    lea rdx, [res2]
    call access_activate
    cmp eax, ACCESS_ESTALE
    jne .f8
    lea rdi, [ctxa]
    mov esi, [h_repl]
    lea rdx, [res2]
    call access_activate
    cmp eax, ACCESS_OK
    jne .f8
    cmp dword [res2 + AR_OP], ACCESS_OP_SELECT
    jne .f8
    cmp qword [res2 + AR_PAYLOAD], 0x5555
    jne .f8

    ; -------------------------------------------- label prefix search -----
    ; Add duplicate case variants; slot 4 and 5 are free.
    ctl lbl_open_lower, 2, 0, ACCESS_OP_OPEN, 10, 20, 100, 20, 0x6666, 7, 3, ACCESS_CTL_ENABLED
    lea rdi, [ctxa]
    lea rsi, [spec]
    call access_ctx_add
    cmp eax, ACCESS_OK
    jne .f9
    ctl lbl_open_upper, 2, 0, ACCESS_OP_OPEN, 10, 20, 100, 20, 0x7777, 7, 3, ACCESS_CTL_ENABLED
    lea rdi, [ctxa]
    lea rsi, [spec]
    call access_ctx_add
    cmp eax, ACCESS_OK
    jne .f9

    lea rdi, [ctxa]
    lea rsi, [p_open]
    lea rdx, [srch_out]
    mov ecx, 8
    call access_search_labels
    cmp eax, ACCESS_OK
    jne .f9
    cmp edx, 3
    jne .f9
    ; indices must be ascending: slots 0, 4, 5
    mov eax, [srch_out + 0 * ASR_SIZE]
    and eax, 0xFFFF
    cmp eax, 0
    jne .f9
    mov eax, [srch_out + 1 * ASR_SIZE]
    and eax, 0xFFFF
    cmp eax, 4
    jne .f9
    mov eax, [srch_out + 2 * ASR_SIZE]
    and eax, 0xFFFF
    cmp eax, 5
    jne .f9
    mov eax, [srch_out + 0 * ASR_SIZE + ASR_HANDLE]
    cmp eax, [h_open]
    jne .f9
    mov rax, [srch_out + 0 * ASR_SIZE + ASR_LABEL]
    lea rdx, [lbl_open]
    cmp rax, rdx
    jne .f9

    ; Case-insensitive prefix with a space.
    lea rdi, [ctxa]
    lea rsi, [p_open_f]
    lea rdx, [srch_out]
    mov ecx, 8
    call access_search_labels
    cmp eax, ACCESS_OK
    jne .f9
    cmp edx, 3
    jne .f9

    ; Capacity rejection writes nothing and reports the needed count.
    mov dword [srch_out + ASR_HANDLE], 0xDEADBEEF
    lea rdi, [ctxa]
    lea rsi, [p_open]
    lea rdx, [srch_out]
    mov ecx, 2
    call access_search_labels
    cmp eax, ACCESS_EFULL
    jne .f9
    cmp edx, 3
    jne .f9
    cmp dword [srch_out + ASR_HANDLE], 0xDEADBEEF
    jne .f9

    lea rdi, [ctxa]
    lea rsi, [p_empty]
    lea rdx, [srch_out]
    mov ecx, 8
    call access_search_labels
    cmp eax, ACCESS_OK
    jne .f9
    cmp edx, 6
    jne .f9
    lea rdi, [ctxa]
    lea rsi, [p_none]
    lea rdx, [srch_out]
    mov ecx, 8
    call access_search_labels
    cmp eax, ACCESS_OK
    jne .f9
    cmp edx, 0
    jne .f9
    lea rdi, [ctxa]
    xor esi, esi
    lea rdx, [srch_out]
    mov ecx, 8
    call access_search_labels
    cmp eax, ACCESS_EINVAL
    jne .f9

    ; Context B is independent: activation, focus, search and retirement
    ; in B leave A untouched.
    lea rdi, [ctxb]
    mov esi, [h_b]
    lea rdx, [resb1]
    call access_activate
    cmp eax, ACCESS_OK
    jne .f11
    cmp dword [resb1 + AR_OWNER], 9
    jne .f11
    cmp dword [resb1 + AR_WS], 4
    jne .f11
    cmp qword [resb1 + AR_PAYLOAD], 0x9999
    jne .f11
    lea rdi, [ctxb]
    mov esi, 10
    mov edx, 10
    lea rcx, [resb2]
    call access_activate_at
    cmp eax, ACCESS_OK
    jne .f11
    lea rdi, [resb1]
    lea rsi, [resb2]
    call result_equal
    test eax, eax
    jnz .f11
    lea rdi, [ctxb]
    mov esi, 1
    call access_focus_next
    cmp edx, [h_b]
    jne .f11
    lea rdi, [ctxb]
    mov esi, ACCESS_KEY_ENTER
    lea rdx, [resb3]
    call access_action_for_key
    cmp eax, ACCESS_OK
    jne .f11
    lea rdi, [resb1]
    lea rsi, [resb3]
    call result_equal
    test eax, eax
    jnz .f11
    lea rdi, [ctxb]
    lea rsi, [p_b]
    lea rdx, [srch_out]
    mov ecx, 8
    call access_search_labels
    cmp eax, ACCESS_OK
    jne .f11
    cmp edx, 1
    jne .f11
    lea rdi, [ctxb]
    mov esi, [h_b]
    call access_retire
    cmp eax, ACCESS_OK
    jne .f11
    lea rdi, [ctxa]
    call access_ctx_count
    cmp eax, 6
    jne .f11
    lea rdi, [ctxa]
    mov esi, [h_open]
    lea rdx, [res2]
    call access_activate
    cmp eax, ACCESS_OK
    jne .f11

    ; ------------------------------------- workspace shell context ---
    ; A view-bound record survives reset; an application record does not.
    lea rdi, [lbl_shell_view]
    mov esi, 2
    mov edx, 1
    mov ecx, 1
    lea r8, [fake_view]
    call access_add_view
    cmp eax, 0
    jne .f12
    ctl lbl_shell_app, 3, 0, ACCESS_OP_OPEN, 10, 20, 100, 20, 0x8888, 0, 0, ACCESS_CTL_ENABLED
    lea rdi, [spec]
    call access_shell_add_spec
    cmp eax, 1
    jne .f12
    call access_count
    cmp eax, 2
    jne .f12
    xor edi, edi
    call access_label
    lea rdx, [lbl_shell_view]
    cmp rax, rdx
    jne .f12
    xor edi, edi
    call access_role
    cmp eax, 2
    jne .f12
    xor edi, edi
    call access_state
    cmp eax, 1
    jne .f12
    xor edi, edi
    call access_handle
    mov edi, eax
    lea rsi, [res1]
    call access_shell_activate
    cmp eax, ACCESS_OK
    jne .f12
    cmp dword [res1 + AR_OP], ACCESS_OP_OPEN
    jne .f12
    xor edi, edi
    lea rsi, [bnds]
    call access_bounds
    cmp dword [bnds + 0], 5
    jne .f12
    cmp dword [bnds + 4], 6
    jne .f12
    cmp dword [bnds + 8], 70
    jne .f12
    cmp dword [bnds + 12], 8
    jne .f12
    call access_reset
    call access_count
    cmp eax, 1
    jne .f12
    xor edi, edi
    call access_label
    lea rdx, [lbl_shell_view]
    cmp rax, rdx
    jne .f12
    xor edi, edi
    lea rsi, [bnds]
    call access_bounds
    cmp dword [bnds + 0], 5
    jne .f12
    call access_reset
    call access_count
    cmp eax, 1
    jne .f12

    ; Retiring slot 1 must not relocate the live view in slot 2.
    ctl lbl_shell_app, 3, 0, ACCESS_OP_OPEN, 10, 20, 100, 20, 0x8888, 0, 0, ACCESS_CTL_ENABLED
    lea rdi, [spec]
    call access_shell_add_spec
    cmp eax, 1
    jne .f12
    mov edi, 1
    call access_handle
    mov r12d, eax
    lea rdi, [lbl_shell_view2]
    mov esi, 2
    mov edx, 1
    mov ecx, 1
    lea r8, [fake_view2]
    call access_add_view
    cmp eax, 2
    jne .f12
    mov edi, 2
    call access_handle
    mov r13d, eax
    call access_reset
    call access_count
    cmp eax, 2
    jne .f12
    or edi, -1
    call access_next
    test eax, eax
    jnz .f12
    mov edi, eax
    call access_next
    cmp eax, 2
    jne .f12
    mov edi, eax
    call access_next
    cmp eax, -1
    jne .f12
    mov edi, r12d
    lea rsi, [res1]
    call access_shell_activate
    cmp eax, ACCESS_ESTALE
    jne .f12
    mov edi, 2
    call access_handle
    cmp eax, r13d
    jne .f12
    mov edi, 2
    call access_label
    lea rdx, [lbl_shell_view2]
    cmp rax, rdx
    jne .f12
    mov edi, 2
    lea rsi, [bnds]
    call access_bounds
    cmp dword [bnds + 0], 1
    jne .f12
    cmp dword [bnds + 4], 2
    jne .f12
    cmp dword [bnds + 8], 3
    jne .f12
    cmp dword [bnds + 12], 4
    jne .f12

    ; Exercise the real generation boundary without altering record bytes.
    lea rdi, [ctxa]
    lea rsi, [recs_a]
    mov edx, 2
    xor ecx, ecx
    xor r8d, r8d
    call access_ctx_init
    test eax, eax
    jnz .generation_fail
    mov ebx, 1
.cycle_slot:
    lea rdi, [ctxa]
    lea rsi, [spec]
    call access_ctx_add
    test eax, eax
    jnz .generation_fail
    mov eax, ebx
    shl eax, 16
    cmp edx, eax
    jne .generation_fail
    lea rdi, [ctxa]
    mov esi, edx
    call access_retire
    test eax, eax
    jnz .generation_fail
    inc ebx
    cmp ebx, 0x10000
    jb .cycle_slot
    lea rdi, [ctxa]
    lea rsi, [spec]
    call access_ctx_add
    test eax, eax
    jnz .generation_fail
    cmp edx, 0x10001
    jne .generation_fail
    lea rdi, [ctxa]
    mov esi, 0x10000
    lea rdx, [res1]
    call access_activate
    cmp eax, ACCESS_ESTALE
    jne .generation_fail

    mov eax, 60
    xor edi, edi
    syscall

.f1:  mov eax, 1
      jmp fail
.f2:  mov eax, 2
      jmp fail
.f3:  mov eax, 3
      jmp fail
.f4:  mov eax, 4
      jmp fail
.f5:  mov eax, 5
      jmp fail
.f6:  mov eax, 6
      jmp fail
.f7:  mov eax, 7
      jmp fail
.f8:  mov eax, 8
      jmp fail
.f9:  mov eax, 9
      jmp fail
.f11: mov eax, 11
      jmp fail
.f12: mov eax, 12
      jmp fail
.generation_fail:
    mov eax, 13
    jmp fail

; rdi a, rsi b -> eax 0 equal, 1 different
result_equal:
    mov eax, [rdi + AR_STATUS]
    cmp eax, [rsi + AR_STATUS]
    jne .no
    mov eax, [rdi + AR_OP]
    cmp eax, [rsi + AR_OP]
    jne .no
    mov eax, [rdi + AR_HANDLE]
    cmp eax, [rsi + AR_HANDLE]
    jne .no
    mov eax, [rdi + AR_OWNER]
    cmp eax, [rsi + AR_OWNER]
    jne .no
    mov eax, [rdi + AR_WS]
    cmp eax, [rsi + AR_WS]
    jne .no
    mov rax, [rdi + AR_PAYLOAD]
    cmp rax, [rsi + AR_PAYLOAD]
    jne .no
    mov rax, [rdi + AR_LABEL]
    cmp rax, [rsi + AR_LABEL]
    jne .no
    xor eax, eax
    ret
.no:
    mov eax, 1
    ret

fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
lbl_open:       db 'Open File', 0
lbl_save:       db 'Save As', 0
lbl_disabled:   db 'Disabled', 0
lbl_noaction:   db 'No Action', 0
lbl_close:      db 'Close', 0
lbl_bonly:      db 'B Only', 0
lbl_repl:       db 'Replacement', 0
lbl_open_lower: db 'open file', 0
lbl_open_upper: db 'OPEN FILE', 0
lbl_shell_view: db 'Shell View', 0
lbl_shell_view2: db 'Shell View 2', 0
lbl_shell_app:  db 'Shell App', 0

p_open:    db 'open', 0
p_open_f:  db 'OPEN F', 0
p_empty:   db 0
p_none:    db 'zzz', 0
p_b:       db 'b', 0


section '.bss' writeable align 16
ctxa:       rb AC_SIZE
ctxb:       rb AC_SIZE
recs_a:     rb A_SIZE * 8
recs_b:     rb A_SIZE * 8
spec:       rb AS_SIZE
res1:       rb AR_SIZE
res2:       rb AR_SIZE
res3:       rb AR_SIZE
resb1:      rb AR_SIZE
resb2:      rb AR_SIZE
resb3:      rb AR_SIZE
srch_out:   rb ASR_SIZE * 8
bnds:       rb 16
fake_view:  dd 5, 0, 6, 0, 70, 0, 8, 0
fake_view2: dd 1, 0, 2, 0, 3, 0, 4, 0
h_open:     rd 1
h_save:     rd 1
h_disabled: rd 1
h_noaction: rd 1
h_close:    rd 1
h_repl:     rd 1
h_b:        rd 1
