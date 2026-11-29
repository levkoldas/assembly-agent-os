; mt_contact.asm - bounded multitouch contact frame and gesture state.
;
; Pure state machine; see mt_contact.inc for layout, protocol, budgets and
; event semantics.  State is caller-owned; no allocation and no globals.

format ELF64
use64

include 'mt_contact.inc'

public mt_contact_config
public mt_contact_reset
public mt_contact_event
public mt_contact_sync
public mt_contact_lost
public mt_contact_count
public mt_contact_get
public mt_contact_event_copy
public mt_contact_history_get
public mt_point_distance2

section '.text' executable

; --------------------------------------------------------------- config ----
; rdi = state, rsi = {i32 slot_min, slot_max, min_x, max_x, min_y, max_y}
; eax = 1 accepted, 0 rejected (state untouched).
mt_contact_config:
    mov eax, [rsi + 0]
    test eax, eax
    js .bad
    mov ecx, [rsi + 4]
    cmp ecx, eax
    jl .bad
    sub ecx, eax
    inc ecx
    cmp ecx, MT_SLOTS
    ja .bad
    mov ecx, [rsi + 8]
    cmp ecx, [rsi + 12]
    jg .bad
    mov ecx, [rsi + 16]
    cmp ecx, [rsi + 20]
    jg .bad
    mov eax, [rsi + 0]
    mov [rdi + MT_SLOT_MIN], eax
    mov eax, [rsi + 4]
    mov [rdi + MT_SLOT_MAX], eax
    mov eax, [rsi + 8]
    mov [rdi + MT_MIN_X], eax
    mov eax, [rsi + 12]
    mov [rdi + MT_MAX_X], eax
    mov eax, [rsi + 16]
    mov [rdi + MT_MIN_Y], eax
    mov eax, [rsi + 20]
    mov [rdi + MT_MAX_Y], eax
    mov eax, [rsi + 24]
    mov [rdi + MT_MIN_TID], eax
    mov eax, [rsi + 28]
    mov [rdi + MT_MAX_TID], eax
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret

; rdi = state.  Clears contacts, pending frame and gesture state, keeps the
; accepted configuration and the monotonic event sequence.
mt_contact_reset:
    mov rdx, rdi
    mov eax, [rdx + MT_SLOT_MIN]
    lea rdi, [rdx + MT_DYN]
    mov ecx, (MT_SIZE - MT_DYN) / 8
    push rax
    xor eax, eax
    rep stosq
    pop rax
    mov [rdx + MT_CUR_SLOT], eax
    ret

; ---------------------------------------------------------------- event ----
; rdi = state, esi = type, edx = code, ecx = value.
; eax = MT_EVENT_ACCEPTED / MT_EVENT_OVERFLOW / MT_EVENT_IGNORED.
mt_contact_event:
    cmp esi, MT_EV_ABS
    je .abs
    cmp esi, MT_EV_KEY
    je .key
    xor eax, eax
    ret

.abs:
    cmp edx, MT_ABS_MT_SLOT
    je .slot
    cmp edx, MT_ABS_MT_TRACKING_ID
    je .tid
    cmp edx, MT_ABS_MT_POSITION_X
    je .pos_x
    cmp edx, MT_ABS_MT_POSITION_Y
    je .pos_y
    xor eax, eax
    ret

.slot:
    mov eax, [rdi + MT_SLOT_MIN]
    cmp ecx, eax
    jl .slot_bad
    mov eax, [rdi + MT_SLOT_MAX]
    cmp ecx, eax
    jg .slot_bad
    mov [rdi + MT_CUR_SLOT], ecx
    mov eax, MT_EVENT_ACCEPTED
    ret
.slot_bad:
    ; Remember that the current slot is invalid so the tracking-id and
    ; position events that follow cannot be attributed to another contact.
    mov dword [rdi + MT_CUR_SLOT], -1
.overflow:
    or dword [rdi + MT_FLAGS], MT_F_OVERFLOW
    inc dword [rdi + MT_OVERFLOW]
    mov eax, MT_EVENT_OVERFLOW
    ret
.overflow_quiet:
    ; Part of an already-rejected slot sequence: reject without double count.
    or dword [rdi + MT_FLAGS], MT_F_OVERFLOW
    mov eax, MT_EVENT_OVERFLOW
    ret

.tid:
    mov eax, [rdi + MT_CUR_SLOT]
    mov r9d, [rdi + MT_SLOT_MIN]
    cmp eax, r9d
    jl .overflow_quiet
    mov r9d, [rdi + MT_SLOT_MAX]
    cmp eax, r9d
    jg .overflow_quiet
    sub eax, [rdi + MT_SLOT_MIN]
    imul eax, MT_CONTACT_SIZE
    lea r8, [rdi + MT_CONTACTS + rax]
    test ecx, ecx
    js .tid_end
    cmp byte [r8 + MT_C_ACTIVE], 0
    jne .tid_active
    ; inactive slot: begin a contact in this frame
    or byte [r8 + MT_C_PEND], MT_PEND_START
    and byte [r8 + MT_C_PEND], 255 - MT_PEND_END
    mov [r8 + MT_C_PTID], ecx
    mov eax, MT_EVENT_ACCEPTED
    ret
.tid_active:
    cmp [r8 + MT_C_TID], ecx
    je .accepted
    ; slot reuse while active: end the old contact, begin the new one
    or byte [r8 + MT_C_PEND], MT_PEND_START + MT_PEND_REPLACE
    and byte [r8 + MT_C_PEND], 255 - MT_PEND_END
    mov [r8 + MT_C_PTID], ecx
    mov eax, MT_EVENT_ACCEPTED
    ret
.tid_end:
    mov al, [r8 + MT_C_PEND]
    test al, MT_PEND_START
    jz .tid_end_active
    ; a start that was never committed is discarded, not ended
    cmp byte [r8 + MT_C_ACTIVE], 0
    je .tid_drop_start
    ; new id announced then ended before commit: keep the old contact
    and byte [r8 + MT_C_PEND], 255 - (MT_PEND_START + MT_PEND_REPLACE)
    mov eax, MT_EVENT_ACCEPTED
    ret
.tid_drop_start:
    and byte [r8 + MT_C_PEND], 255 - (MT_PEND_START + MT_PEND_REPLACE + MT_PEND_END)
    mov eax, MT_EVENT_ACCEPTED
    ret
.tid_end_active:
    cmp byte [r8 + MT_C_ACTIVE], 0
    je .accepted
    or byte [r8 + MT_C_PEND], MT_PEND_END
.accepted:
    mov eax, MT_EVENT_ACCEPTED
    ret

.pos_x:
    mov r9d, 0                      ; axis 0 = x
    mov r11d, ecx
    jmp .position
.pos_y:
    mov r9d, 1
    mov r11d, ecx
    jmp .position
.position:
    mov ecx, [rdi + MT_CUR_SLOT]
    ; ecx = absolute slot, r11d = value, r9d = axis (0 x, 1 y)
    mov eax, [rdi + MT_SLOT_MIN]
    cmp ecx, eax
    jl .overflow_quiet
    mov eax, [rdi + MT_SLOT_MAX]
    cmp ecx, eax
    jg .overflow_quiet
    sub ecx, [rdi + MT_SLOT_MIN]
    imul ecx, MT_CONTACT_SIZE
    lea r8, [rdi + MT_CONTACTS + rcx]
    test r9d, r9d
    jnz .position_y_clamp
.position_x_clamp:
    mov eax, [rdi + MT_MIN_X]
    cmp r11d, eax
    jge .px_hi
    mov r11d, eax
.px_hi:
    mov eax, [rdi + MT_MAX_X]
    cmp r11d, eax
    jle .px_store
    mov r11d, eax
.px_store:
    mov [r8 + MT_C_PX], r11d
    or byte [r8 + MT_C_PEND], MT_PEND_X
    cmp byte [r8 + MT_C_ACTIVE], 0
    je .accepted
    or byte [r8 + MT_C_SEEN], MT_PEND_X
    mov eax, MT_EVENT_ACCEPTED
    ret
.position_y_clamp:
    mov eax, [rdi + MT_MIN_Y]
    cmp r11d, eax
    jge .py_hi
    mov r11d, eax
.py_hi:
    mov eax, [rdi + MT_MAX_Y]
    cmp r11d, eax
    jle .py_store
    mov r11d, eax
.py_store:
    mov [r8 + MT_C_PY], r11d
    or byte [r8 + MT_C_PEND], MT_PEND_Y
    cmp byte [r8 + MT_C_ACTIVE], 0
    je .accepted
    or byte [r8 + MT_C_SEEN], MT_PEND_Y
    mov eax, MT_EVENT_ACCEPTED
    ret

.key:
    cmp edx, MT_BTN_TOUCH
    je .btn_touch
    cmp edx, MT_BTN_TOOL_PEN
    je .btn_pen
    xor eax, eax
    ret
.btn_touch:
    mov r8d, MT_BTN_TOUCH_BIT
    jmp .btn
.btn_pen:
    mov r8d, MT_BTN_PEN_BIT
.btn:
    test ecx, ecx
    jz .btn_clear
    or [rdi + MT_BTN], r8d
    mov eax, MT_EVENT_ACCEPTED
    ret
.btn_clear:
    not r8d
    and [rdi + MT_BTN], r8d
    mov eax, MT_EVENT_ACCEPTED
    ret

; ---------------------------------------------------------------- sync -----
; rdi = state, rsi = monotonic nanoseconds.  Commits one report frame and
; returns MT_GESTURE_* for at most one event (0 when none).
mt_contact_sync:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi

    ; ---- apply pending slot changes atomically
    mov ebx, [r12 + MT_SLOT_MIN]
.apply_loop:
    cmp ebx, [r12 + MT_SLOT_MAX]
    ja .applied
    mov eax, ebx
    sub eax, [r12 + MT_SLOT_MIN]
    imul eax, MT_CONTACT_SIZE
    lea r15, [r12 + MT_CONTACTS + rax]
    movzx eax, byte [r15 + MT_C_PEND]
    test eax, eax
    jz .apply_next
    test al, MT_PEND_END
    jnz .apply_end
    test al, MT_PEND_START
    jnz .apply_start
    ; positions only
    cmp byte [r15 + MT_C_ACTIVE], 0
    je .apply_clear
    mov rdi, r12
    call mt_apply_pos
    jmp .apply_clear
.apply_start:
    cmp byte [r15 + MT_C_ACTIVE], 0
    je .apply_start_new
    mov byte [r15 + MT_C_ACTIVE], 0
.apply_start_new:
    mov eax, [r15 + MT_C_PTID]
    mov [r15 + MT_C_TID], eax
    mov dword [r15 + MT_C_X], 0
    mov dword [r15 + MT_C_Y], 0
    mov byte [r15 + MT_C_SEEN], 0
    mov byte [r15 + MT_C_POSVALID], 0
    mov rdi, r12
    call mt_apply_pos
    cmp byte [r15 + MT_C_SEEN], 3
    jne .apply_start_nopos
    mov byte [r15 + MT_C_POSVALID], 1
.apply_start_nopos:
    mov byte [r15 + MT_C_ACTIVE], 1
    jmp .apply_clear
.apply_end:
    mov byte [r15 + MT_C_ACTIVE], 0
    mov byte [r15 + MT_C_POSVALID], 0
.apply_clear:
    mov byte [r15 + MT_C_PEND], 0
.apply_next:
    inc ebx
    jmp .apply_loop
.applied:

    ; ---- recompute committed counts and pressed state
    xor r14d, r14d
    mov ebx, [r12 + MT_SLOT_MIN]
.recount:
    cmp ebx, [r12 + MT_SLOT_MAX]
    ja .recount_done
    mov eax, ebx
    sub eax, [r12 + MT_SLOT_MIN]
    imul eax, MT_CONTACT_SIZE
    lea r15, [r12 + MT_CONTACTS + rax]
    cmp byte [r15 + MT_C_ACTIVE], 0
    je .recount_next
    inc r14d
    mov eax, [r12 + MT_BTN]
    and eax, 3
    jz .recount_up
    mov byte [r15 + MT_C_PRESSED], 1
    jmp .recount_next
.recount_up:
    mov byte [r15 + MT_C_PRESSED], 0
.recount_next:
    inc ebx
    jmp .recount
.recount_done:
    mov [r12 + MT_COUNT], r14d
    inc dword [r12 + MT_FRAME]

    ; ---- gesture frame
    mov ebx, r14d                   ; active contact count
    test ebx, ebx
    jz .frame_zero
    mov eax, [r12 + MT_G_STATE]
    cmp eax, MT_G_BLOCKED
    je .frame_none
    cmp eax, MT_G_PINCH
    je .p_pinch
    cmp eax, MT_G_DRAG
    je .p_drag
    cmp eax, MT_G_CANDIDATE
    je .p_candidate
    ; idle: start from the current contact count
    cmp ebx, 1
    je .start_candidate
    cmp ebx, 2
    je .start_pinch
    mov dword [r12 + MT_G_STATE], MT_G_BLOCKED
    jmp .frame_none

; ---- start a single-contact tap/drag candidate
.start_candidate:
    mov rdi, r12
    call mt_capture
    cmp dword [r12 + MT_G_POS], 1
    jne .frame_none
    mov dword [r12 + MT_G_STATE], MT_G_CANDIDATE
    mov [r12 + MT_G_START_NS], r13
    mov [r12 + MT_G_LAST_NS], r13
    mov [r12 + MT_G_SAMPLE_NS], r13
    mov dword [r12 + MT_G_SAMPLES], 0
    mov dword [r12 + MT_G_HEAD], 0
    jmp .frame_none

; ---- start a two-contact pinch
.start_pinch:
    mov rdi, r12
    call mt_capture
    cmp dword [r12 + MT_G_POS], 3
    jne .frame_none
    mov edi, [r12 + MT_G_X0]
    mov esi, [r12 + MT_G_Y0]
    mov edx, [r12 + MT_G_X1]
    mov ecx, [r12 + MT_G_Y1]
    call mt_point_distance2
    test rax, rax
    jz .pinch_degenerate
    mov [r12 + MT_G_DIST0], rax
    mov dword [r12 + MT_G_STATE], MT_G_PINCH
    mov dword [r12 + MT_G_RATIO], MT_PINCH_START
    mov [r12 + MT_G_START_NS], r13
    mov [r12 + MT_G_LAST_NS], r13
    mov [r12 + MT_G_SAMPLE_NS], r13
    mov eax, [r12 + MT_G_X0]
    add eax, [r12 + MT_G_X1]
    sar eax, 1
    mov [r12 + MT_G_LASTX], eax
    mov eax, [r12 + MT_G_Y0]
    add eax, [r12 + MT_G_Y1]
    sar eax, 1
    mov [r12 + MT_G_LASTY], eax
    mov rdi, r12
    mov esi, MT_GESTURE_PINCH_BEGIN
    mov edx, [r12 + MT_G_SLOT0]
    mov ecx, [r12 + MT_G_TID0]
    mov r8d, [r12 + MT_G_LASTX]
    mov r9d, [r12 + MT_G_LASTY]
    mov r10, r13
    call mt_emit_base
    mov eax, [r12 + MT_G_X1]
    mov [r12 + MT_EVENT + MT_EV_X2], eax
    mov eax, [r12 + MT_G_Y1]
    mov [r12 + MT_EVENT + MT_EV_Y2], eax
    mov dword [r12 + MT_EVENT + MT_EV_RATIO], MT_PINCH_START
    mov eax, MT_GESTURE_PINCH_BEGIN
    jmp .frame_done
.pinch_degenerate:
    mov dword [r12 + MT_G_REASON], MT_CANCEL_DEGENERATE
    mov dword [r12 + MT_G_STATE], MT_G_BLOCKED
    or dword [r12 + MT_FLAGS], MT_F_DEGENERATE
    mov rdi, r12
    mov esi, MT_GESTURE_CANCEL
    mov edx, [r12 + MT_G_SLOT0]
    mov ecx, [r12 + MT_G_TID0]
    mov r8d, [r12 + MT_G_LASTX]
    mov r9d, [r12 + MT_G_LASTY]
    mov r10, r13
    call mt_emit_base
    mov eax, MT_GESTURE_CANCEL
    jmp .frame_done

; ---- tap candidate or drag continuation
.p_candidate:
    mov esi, [r12 + MT_G_SLOT0]
    mov rdi, r12
    call mt_contact_ptr
    test rax, rax
    jz .cancel_contact
    cmp byte [rax + MT_C_ACTIVE], 0
    je .cancel_contact
    mov edx, [rax + MT_C_TID]
    cmp edx, [r12 + MT_G_TID0]
    jne .cancel_identity
    cmp byte [rax + MT_C_POSVALID], 0
    je .frame_none
    mov r8d, [rax + MT_C_X]
    mov r9d, [rax + MT_C_Y]
    mov [r12 + MT_G_LASTX], r8d
    mov [r12 + MT_G_LASTY], r9d
    mov edi, [r12 + MT_G_X0]
    mov esi, [r12 + MT_G_Y0]
    mov edx, r8d
    mov ecx, r9d
    call mt_point_distance2
    cmp rax, MT_DRAG_SLOP * MT_DRAG_SLOP
    jb .frame_none
    mov dword [r12 + MT_G_STATE], MT_G_DRAG
    mov [r12 + MT_G_LAST_NS], r13
    mov [r12 + MT_G_SAMPLE_NS], r13
    mov dword [r12 + MT_G_SAMPLES], 0
    mov dword [r12 + MT_G_HEAD], 0
    mov rdi, r12
    mov esi, [r12 + MT_G_SLOT0]
    mov r8d, [r12 + MT_G_LASTX]
    mov r9d, [r12 + MT_G_LASTY]
    mov r10, r13
    call mt_hist_push
    mov rdi, r12
    mov esi, MT_GESTURE_DRAG_BEGIN
    mov edx, [r12 + MT_G_SLOT0]
    mov ecx, [r12 + MT_G_TID0]
    mov r8d, [r12 + MT_G_X0]
    mov r9d, [r12 + MT_G_Y0]
    mov r10, r13
    call mt_emit_base
    mov eax, [r12 + MT_G_LASTX]
    mov [r12 + MT_EVENT + MT_EV_X2], eax
    mov eax, [r12 + MT_G_LASTY]
    mov [r12 + MT_EVENT + MT_EV_Y2], eax
    mov eax, MT_GESTURE_DRAG_BEGIN
    jmp .frame_done

.p_drag:
    mov esi, [r12 + MT_G_SLOT0]
    mov rdi, r12
    call mt_contact_ptr
    test rax, rax
    jz .cancel_contact
    cmp byte [rax + MT_C_ACTIVE], 0
    je .cancel_contact
    mov edx, [rax + MT_C_TID]
    cmp edx, [r12 + MT_G_TID0]
    jne .cancel_identity
    cmp byte [rax + MT_C_POSVALID], 0
    je .frame_none
    mov r8d, [rax + MT_C_X]
    mov r9d, [rax + MT_C_Y]
    ; sampling floor
    mov rax, r13
    sub rax, [r12 + MT_G_SAMPLE_NS]
    cmp rax, MT_SAMPLE_MIN_NS
    jb .frame_none
    ; movement floor from the last emitted point
    mov edx, r8d
    sub edx, [r12 + MT_G_LASTX]
    mov ecx, r9d
    sub ecx, [r12 + MT_G_LASTY]
    imul edx, edx
    imul ecx, ecx
    add edx, ecx
    cmp edx, MT_DRAG_STEP * MT_DRAG_STEP
    jb .frame_none
    mov rdi, r12
    mov esi, MT_GESTURE_DRAG_MOVE
    mov edx, [r12 + MT_G_SLOT0]
    mov ecx, [r12 + MT_G_TID0]
    mov r10, r13
    call mt_emit_base
    ; x2/y2 = delta since the previous emitted point
    mov eax, r8d
    sub eax, [r12 + MT_G_LASTX]
    mov [r12 + MT_EVENT + MT_EV_X2], eax
    mov eax, r9d
    sub eax, [r12 + MT_G_LASTY]
    mov [r12 + MT_EVENT + MT_EV_Y2], eax
    mov [r12 + MT_G_LASTX], r8d
    mov [r12 + MT_G_LASTY], r9d
    mov [r12 + MT_G_SAMPLE_NS], r13
    mov [r12 + MT_G_LAST_NS], r13
    mov rdi, r12
    mov esi, [r12 + MT_G_SLOT0]
    mov r10, r13
    call mt_hist_push
    mov eax, MT_GESTURE_DRAG_MOVE
    jmp .frame_done

; ---- pinch continuation
.p_pinch:
    cmp ebx, 2
    jne .pinch_break
    mov esi, [r12 + MT_G_SLOT0]
    mov rdi, r12
    call mt_contact_ptr
    test rax, rax
    jz .pinch_identity
    cmp byte [rax + MT_C_ACTIVE], 0
    je .pinch_identity
    mov edx, [rax + MT_C_TID]
    cmp edx, [r12 + MT_G_TID0]
    jne .pinch_identity
    cmp byte [rax + MT_C_POSVALID], 0
    je .pinch_identity
    mov r14d, [rax + MT_C_X]        ; first contact x
    mov r15d, [rax + MT_C_Y]
    mov esi, [r12 + MT_G_SLOT1]
    mov rdi, r12
    call mt_contact_ptr
    test rax, rax
    jz .pinch_identity
    cmp byte [rax + MT_C_ACTIVE], 0
    je .pinch_identity
    mov edx, [rax + MT_C_TID]
    cmp edx, [r12 + MT_G_TID1]
    jne .pinch_identity
    cmp byte [rax + MT_C_POSVALID], 0
    je .pinch_identity
    mov r8d, [rax + MT_C_X]         ; second contact x
    mov r9d, [rax + MT_C_Y]
    ; centre (kept even when an update is suppressed)
    mov eax, r14d
    add eax, r8d
    sar eax, 1
    mov [r12 + MT_G_LASTX], eax
    mov eax, r15d
    add eax, r9d
    sar eax, 1
    mov [r12 + MT_G_LASTY], eax
    ; ratio = sqrt(d2 / d0) in Q16.16
    mov edi, r14d
    mov esi, r15d
    mov edx, r8d
    mov ecx, r9d
    call mt_point_distance2
    test rax, rax
    jz .pinch_identity
    mov rcx, [r12 + MT_G_DIST0]
    test rcx, rcx
    jz .pinch_identity
    shl rax, 32
    xor edx, edx
    div rcx
    call mt_isqrt_u64
    cmp rax, 0x7FFFFFFF
    jbe .ratio_ok
    mov eax, 0x7FFFFFFF
.ratio_ok:
    mov ebx, eax                    ; new Q16.16 ratio (callee-saved)
    mov eax, ebx
    sub eax, [r12 + MT_G_RATIO]
    jns .ratio_abs
    neg eax
.ratio_abs:
    cmp eax, MT_PINCH_STEP
    jb .frame_none
    mov rax, r13
    sub rax, [r12 + MT_G_SAMPLE_NS]
    cmp rax, MT_SAMPLE_MIN_NS
    jb .frame_none
    mov rdi, r12
    mov esi, MT_GESTURE_PINCH_UPDATE
    mov edx, [r12 + MT_G_SLOT0]
    mov ecx, [r12 + MT_G_TID0]
    mov r8d, [r12 + MT_G_LASTX]
    mov r9d, [r12 + MT_G_LASTY]
    mov r10, r13
    call mt_emit_base
    mov [r12 + MT_EVENT + MT_EV_RATIO], ebx
    mov [r12 + MT_G_RATIO], ebx
    ; second contact position
    mov esi, [r12 + MT_G_SLOT1]
    mov rdi, r12
    call mt_contact_ptr
    test rax, rax
    jz .frame_none
    mov edx, [rax + MT_C_X]
    mov [r12 + MT_EVENT + MT_EV_X2], edx
    mov edx, [rax + MT_C_Y]
    mov [r12 + MT_EVENT + MT_EV_Y2], edx
    mov eax, MT_GESTURE_PINCH_UPDATE
    jmp .frame_done

.pinch_break:
    ; fewer than two contacts: end the pinch and do not fall through to drag
    mov rdi, r12
    mov esi, MT_GESTURE_PINCH_END
    mov edx, [r12 + MT_G_SLOT0]
    mov ecx, [r12 + MT_G_TID0]
    mov r8d, [r12 + MT_G_LASTX]
    mov r9d, [r12 + MT_G_LASTY]
    mov r10, r13
    call mt_emit_base
    mov eax, [r12 + MT_G_RATIO]
    mov [r12 + MT_EVENT + MT_EV_RATIO], eax
    mov byte [r12 + MT_G_STATE], MT_G_BLOCKED
    cmp ebx, 0
    jne .pinch_end_done
    mov dword [r12 + MT_G_STATE], MT_G_NONE
.pinch_end_done:
    mov dword [r12 + MT_G_SAMPLES], 0
    mov dword [r12 + MT_G_HEAD], 0
    mov eax, MT_GESTURE_PINCH_END
    jmp .frame_done

.pinch_identity:
    mov dword [r12 + MT_G_REASON], MT_CANCEL_IDENTITY
    mov dword [r12 + MT_G_STATE], MT_G_BLOCKED
    mov dword [r12 + MT_G_SAMPLES], 0
    mov dword [r12 + MT_G_HEAD], 0
    jmp .cancel_emit

; ---- release boundary
.frame_zero:
    mov eax, [r12 + MT_G_STATE]
    cmp eax, MT_G_CANDIDATE
    je .zero_candidate
    cmp eax, MT_G_DRAG
    je .zero_drag
    cmp eax, MT_G_PINCH
    je .zero_pinch
    mov dword [r12 + MT_G_STATE], MT_G_NONE
    mov dword [r12 + MT_G_SAMPLES], 0
    mov dword [r12 + MT_G_HEAD], 0
    jmp .frame_none

.zero_candidate:
    mov rax, r13
    sub rax, [r12 + MT_G_START_NS]
    cmp rax, MT_TAP_MAX_NS
    ja .zero_hold
    cmp dword [r12 + MT_G_POS], 1
    jne .zero_hold
    mov rdi, r12
    mov esi, MT_GESTURE_TAP
    mov edx, [r12 + MT_G_SLOT0]
    mov ecx, [r12 + MT_G_TID0]
    mov r8d, [r12 + MT_G_X0]
    mov r9d, [r12 + MT_G_Y0]
    mov r10, r13
    call mt_emit_base
    mov eax, [r12 + MT_G_LASTX]
    mov [r12 + MT_EVENT + MT_EV_X2], eax
    mov eax, [r12 + MT_G_LASTY]
    mov [r12 + MT_EVENT + MT_EV_Y2], eax
    mov dword [r12 + MT_G_STATE], MT_G_NONE
    mov dword [r12 + MT_G_SAMPLES], 0
    mov dword [r12 + MT_G_HEAD], 0
    mov eax, MT_GESTURE_TAP
    jmp .frame_done

.zero_hold:
    mov dword [r12 + MT_G_REASON], MT_CANCEL_HOLD
    mov dword [r12 + MT_G_STATE], MT_G_NONE
    mov dword [r12 + MT_G_SAMPLES], 0
    mov dword [r12 + MT_G_HEAD], 0
    jmp .cancel_emit

.zero_drag:
    mov esi, [r12 + MT_G_SLOT0]
    mov rdi, r12
    call mt_contact_ptr
    test rax, rax
    jz .zero_drag_emit
    mov r8d, [rax + MT_C_X]
    mov r9d, [rax + MT_C_Y]
    jmp .zero_drag_pos
.zero_drag_emit:
    mov r8d, [r12 + MT_G_LASTX]
    mov r9d, [r12 + MT_G_LASTY]
.zero_drag_pos:
    mov rdi, r12
    mov esi, MT_GESTURE_DRAG_END
    mov edx, [r12 + MT_G_SLOT0]
    mov ecx, [r12 + MT_G_TID0]
    mov r10, r13
    call mt_emit_base
    mov eax, r8d
    sub eax, [r12 + MT_G_X0]
    mov [r12 + MT_EVENT + MT_EV_X2], eax
    mov eax, r9d
    sub eax, [r12 + MT_G_Y0]
    mov [r12 + MT_EVENT + MT_EV_Y2], eax
    mov dword [r12 + MT_G_STATE], MT_G_NONE
    mov dword [r12 + MT_G_SAMPLES], 0
    mov dword [r12 + MT_G_HEAD], 0
    mov eax, MT_GESTURE_DRAG_END
    jmp .frame_done

.zero_pinch:
    mov rdi, r12
    mov esi, MT_GESTURE_PINCH_END
    mov edx, [r12 + MT_G_SLOT0]
    mov ecx, [r12 + MT_G_TID0]
    mov r8d, [r12 + MT_G_LASTX]
    mov r9d, [r12 + MT_G_LASTY]
    mov r10, r13
    call mt_emit_base
    mov eax, [r12 + MT_G_RATIO]
    mov [r12 + MT_EVENT + MT_EV_RATIO], eax
    mov dword [r12 + MT_G_STATE], MT_G_NONE
    mov dword [r12 + MT_G_SAMPLES], 0
    mov dword [r12 + MT_G_HEAD], 0
    mov eax, MT_GESTURE_PINCH_END
    jmp .frame_done

; ---- cancellation
.cancel_contact:
    mov dword [r12 + MT_G_REASON], MT_CANCEL_CONTACT
    jmp .cancel_state
.cancel_identity:
    mov dword [r12 + MT_G_REASON], MT_CANCEL_IDENTITY
    mov dword [r12 + MT_G_SAMPLES], 0
    mov dword [r12 + MT_G_HEAD], 0
.cancel_state:
    mov eax, [r12 + MT_COUNT]
    cmp eax, 2
    ja .cancel_block
    mov dword [r12 + MT_G_STATE], MT_G_NONE
    jmp .cancel_emit_pre
.cancel_block:
    mov dword [r12 + MT_G_STATE], MT_G_BLOCKED
.cancel_emit_pre:
    mov dword [r12 + MT_G_SAMPLES], 0
    mov dword [r12 + MT_G_HEAD], 0
.cancel_emit:
    mov rdi, r12
    mov esi, MT_GESTURE_CANCEL
    mov edx, [r12 + MT_G_SLOT0]
    mov ecx, [r12 + MT_G_TID0]
    mov r8d, [r12 + MT_G_LASTX]
    mov r9d, [r12 + MT_G_LASTY]
    mov r10, r13
    call mt_emit_base
    mov eax, MT_GESTURE_CANCEL
    jmp .frame_done

.frame_none:
    xor eax, eax
.frame_done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; ---------------------------------------------------------------- loss -----
; rdi = state, rsi = now.  Discards pending updates and all contacts, clears
; pressed state and cancels any gesture.  Returns MT_GESTURE_CANCEL or 0.
mt_contact_lost:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13, rsi
    xor ebx, ebx
    mov eax, [r12 + MT_G_STATE]
    test eax, eax
    jz .lost_clear
    cmp eax, MT_G_BLOCKED
    je .lost_clear
    mov ebx, MT_GESTURE_CANCEL
.lost_clear:
    mov eax, [r12 + MT_SLOT_MIN]
    lea rdi, [r12 + MT_DYN]
    mov ecx, (MT_SIZE - MT_DYN) / 8
    push rbx
    xor eax, eax
    rep stosq
    pop rbx
    mov eax, [r12 + MT_SLOT_MIN]
    mov [r12 + MT_CUR_SLOT], eax
    or dword [r12 + MT_FLAGS], MT_F_LOST
    inc dword [r12 + MT_DROPPED]
    test ebx, ebx
    jz .lost_none
    mov dword [r12 + MT_G_REASON], MT_CANCEL_LOST
    mov rdi, r12
    mov esi, MT_GESTURE_CANCEL
    xor edx, edx
    xor ecx, ecx
    xor r8d, r8d
    xor r9d, r9d
    mov r10, r13
    call mt_emit_base
    mov eax, MT_GESTURE_CANCEL
    jmp .lost_done
.lost_none:
    xor eax, eax
.lost_done:
    pop r13
    pop r12
    pop rbx
    ret

; -------------------------------------------------------------- queries ----
; rdi = state -> eax active contact count
mt_contact_count:
    mov eax, [rdi + MT_COUNT]
    ret

; rdi = state, esi = absolute slot, rdx = out[MT_CONTACT_SIZE].
; eax = 1 when the slot is active, 0 for free or out of range.
mt_contact_get:
    push rbx
    mov rbx, rdx
    call mt_contact_ptr
    test rax, rax
    jz .get_none
    mov rdi, rbx
    mov rsi, rax
    mov ecx, MT_CONTACT_SIZE / 4
    rep movsd
    mov eax, [rbx + MT_C_ACTIVE]
    movzx eax, al
    pop rbx
    ret
.get_none:
    xor eax, eax
    pop rbx
    ret

; rdi = state, rsi = out[MT_EVENT_SIZE] -> eax event kind
mt_contact_event_copy:
    push rdi
    push rsi
    mov rdi, rsi
    mov rsi, [rsp + 8]
    add rsi, MT_EVENT
    mov ecx, MT_EVENT_SIZE / 4
    rep movsd
    mov rdi, [rsp + 8]
    mov eax, [rdi + MT_EVENT + MT_EV_KIND]
    pop rsi
    pop rdi
    ret

; rdi = state, esi = 0-based sample index (0 = oldest), rdx = out[MT_H_SIZE]
; eax = 1 when present.
mt_contact_history_get:
    mov eax, [rdi + MT_G_SAMPLES]
    cmp esi, eax
    jae .hist_none
    mov ecx, [rdi + MT_G_HEAD]
    sub ecx, eax
    add ecx, esi
    and ecx, MT_HISTORY - 1
    imul ecx, MT_H_SIZE
    lea rcx, [rdi + MT_HIST + rcx]
    mov eax, [rcx + MT_H_SLOT]
    mov [rdx + MT_H_SLOT], eax
    mov eax, [rcx + MT_H_X]
    mov [rdx + MT_H_X], eax
    mov eax, [rcx + MT_H_Y]
    mov [rdx + MT_H_Y], eax
    mov rax, [rcx + MT_H_T]
    mov [rdx + MT_H_T], rax
    mov eax, 1
    ret
.hist_none:
    xor eax, eax
    ret

; edi=x0, esi=y0, edx=x1, ecx=y1 -> rax = (x1-x0)^2 + (y1-y0)^2
mt_point_distance2:
    mov eax, edx
    sub eax, edi
    movsxd rax, eax
    imul rax, rax
    mov r8, rax
    mov eax, ecx
    sub eax, esi
    movsxd rax, eax
    imul rax, rax
    add rax, r8
    ret

; --------------------------------------------------------------- helpers ---
; rdi = state, esi = absolute slot -> rax = contact pointer or 0
mt_contact_ptr:
    mov eax, [rdi + MT_SLOT_MIN]
    cmp esi, eax
    jl .ptr_none
    mov eax, [rdi + MT_SLOT_MAX]
    cmp esi, eax
    jg .ptr_none
    mov eax, esi
    sub eax, [rdi + MT_SLOT_MIN]
    imul eax, MT_CONTACT_SIZE
    lea rax, [rdi + MT_CONTACTS + rax]
    ret
.ptr_none:
    xor eax, eax
    ret

; rdi = state, r15 = contact.  Applies pending position bits and records
; which axes have been observed since the contact started.
mt_apply_pos:
    movzx eax, byte [r15 + MT_C_PEND]
    test al, MT_PEND_X
    jz .ap_y
    mov edx, [r15 + MT_C_PX]
    mov [r15 + MT_C_X], edx
    or byte [r15 + MT_C_SEEN], MT_PEND_X
.ap_y:
    test al, MT_PEND_Y
    jz .ap_done
    mov edx, [r15 + MT_C_PY]
    mov [r15 + MT_C_Y], edx
    or byte [r15 + MT_C_SEEN], MT_PEND_Y
.ap_done:
    ret

; rdi = state.  Fills gesture scratch slots/positions for up to two contacts.
; eax = total active contact count (values above two still count).
mt_capture:
    push rbx
    mov r11d, [rdi + MT_SLOT_MIN]
    xor ebx, ebx
    mov dword [rdi + MT_G_POS], 0
.cap_loop:
    cmp r11d, [rdi + MT_SLOT_MAX]
    ja .cap_done
    mov eax, r11d
    sub eax, [rdi + MT_SLOT_MIN]
    imul eax, MT_CONTACT_SIZE
    lea rdx, [rdi + MT_CONTACTS + rax]
    cmp byte [rdx + MT_C_ACTIVE], 0
    je .cap_next
    cmp ebx, 0
    je .cap_first
    cmp ebx, 1
    je .cap_second
    inc ebx
    jmp .cap_next
.cap_first:
    mov [rdi + MT_G_SLOT0], r11d
    mov eax, [rdx + MT_C_TID]
    mov [rdi + MT_G_TID0], eax
    mov eax, [rdx + MT_C_X]
    mov [rdi + MT_G_X0], eax
    mov [rdi + MT_G_LASTX], eax
    mov eax, [rdx + MT_C_Y]
    mov [rdi + MT_G_Y0], eax
    mov [rdi + MT_G_LASTY], eax
    cmp byte [rdx + MT_C_POSVALID], 0
    je .cap_first_done
    or dword [rdi + MT_G_POS], 1
.cap_first_done:
    inc ebx
    jmp .cap_next
.cap_second:
    mov [rdi + MT_G_SLOT1], r11d
    mov eax, [rdx + MT_C_TID]
    mov [rdi + MT_G_TID1], eax
    mov eax, [rdx + MT_C_X]
    mov [rdi + MT_G_X1], eax
    mov eax, [rdx + MT_C_Y]
    mov [rdi + MT_G_Y1], eax
    cmp byte [rdx + MT_C_POSVALID], 0
    je .cap_second_done
    or dword [rdi + MT_G_POS], 2
.cap_second_done:
    inc ebx
.cap_next:
    inc r11d
    jmp .cap_loop
.cap_done:
    mov eax, ebx
    pop rbx
    ret

; rdi = state, esi = kind, edx = slot, ecx = tid, r8d = x, r9d = y,
; r10 = now.  Stores the event record and bumps the event sequence.
mt_emit_base:
    push rbx
    mov ebx, esi
    mov [rdi + MT_EVENT + MT_EV_KIND], esi
    mov [rdi + MT_EVENT + MT_EV_SLOT], edx
    mov [rdi + MT_EVENT + MT_EV_TID], ecx
    mov [rdi + MT_EVENT + MT_EV_X], r8d
    mov [rdi + MT_EVENT + MT_EV_Y], r9d
    mov dword [rdi + MT_EVENT + MT_EV_X2], 0
    mov dword [rdi + MT_EVENT + MT_EV_Y2], 0
    mov dword [rdi + MT_EVENT + MT_EV_RATIO], 0
    mov [rdi + MT_EVENT + MT_EV_TIME], r10
    mov rax, [rdi + MT_EVENT_SEQ]
    inc rax
    mov [rdi + MT_EVENT_SEQ], rax
    mov [rdi + MT_EVENT + MT_EV_SEQ], rax
    mov eax, ebx
    pop rbx
    ret

; rdi = state, esi = slot, r8d = x, r9d = y, r10 = now
mt_hist_push:
    push rbx
    push rcx
    mov ecx, [rdi + MT_G_HEAD]
    mov eax, ecx
    imul eax, MT_H_SIZE
    lea rbx, [rdi + MT_HIST + rax]
    mov [rbx + MT_H_SLOT], esi
    mov [rbx + MT_H_X], r8d
    mov [rbx + MT_H_Y], r9d
    mov [rbx + MT_H_T], r10
    inc ecx
    and ecx, MT_HISTORY - 1
    mov [rdi + MT_G_HEAD], ecx
    mov eax, [rdi + MT_G_SAMPLES]
    cmp eax, MT_HISTORY
    jae .hp_done
    inc eax
    mov [rdi + MT_G_SAMPLES], eax
.hp_done:
    pop rcx
    pop rbx
    ret

; rax -> rax = floor(sqrt(rax)) for u64 input
mt_isqrt_u64:
    push rbx
    mov r8, rax
    xor r9d, r9d
    mov rbx, 1
    shl rbx, 62
.isq_shift:
    test rbx, rbx
    jz .isq_ret
    lea rax, [r9 + rbx]
    cmp r8, rax
    jb .isq_skip
    sub r8, rax
    shr r9, 1
    add r9, rbx
    jmp .isq_next
.isq_skip:
    shr r9, 1
.isq_next:
    shr rbx, 2
    jmp .isq_shift
.isq_ret:
    mov rax, r9
    pop rbx
    ret
