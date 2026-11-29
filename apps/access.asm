; access.asm - semantic accessibility controls, actions and focus traversal.
;
; A control records a stable handle, label, role, enabled state, one semantic
; operation (ACCESS_OP_*) with a payload, bounds/view, owner and workspace.
; The same access_activate path is used by pointer hit testing, keyboard
; activation and direct semantic handles, and returns a concrete operation
; record to the caller.  No I/O or upward callback is performed here.
;
; Contexts and record arrays are caller-owned; access_ctx_* never allocates.
; Concurrent use of one context must be serialized by its owner.  The shell
; workspace entries at the end (access_shell_*, access_add_view, access_reset
; and the slot accessors) operate on the one static workspace context.
;
; Entry points (System V AMD64; status is ACCESS_OK on success):
;   access_ctx_init(ctx, recs, cap, owner, ws)          -> eax status
;   access_ctx_add(ctx, spec)                           -> eax status, rdx handle
;   access_ctx_bounds(ctx, handle, out4)                -> eax status
;   access_activate(ctx, handle, result)                -> eax status
;   access_activate_at(ctx, x, y, result)               -> eax status
;   access_focus_next(ctx, delta)                       -> eax status, rdx handle
;   access_focus_get(ctx)                               -> eax handle
;   access_capture_set(ctx, handle) / access_capture_get(ctx)
;   access_retire(ctx, handle)                          -> eax status
;   access_search_labels(ctx, prefix, out, cap)         -> eax status, rdx count
;   access_action_for_key(ctx, key, result)             -> eax status
;
; A result is a caller-owned AR_* operation record (operation, payload, handle,
; owner and workspace); the shared code performs no I/O and calls nothing up.

format ELF64
use64
include 'defs.inc'
include 'access.inc'

extrn str_prefix_ci
extrn str_eq

public access_ctx_init
public access_ctx_count
public access_ctx_add
public access_ctx_bounds
public access_activate
public access_activate_at
public access_focus_next
public access_focus_get
public access_capture_set
public access_capture_get
public access_retire
public access_search_labels
public access_action_for_key

public access_reset
public access_count
public access_next
public access_handle
public access_label
public access_role
public access_state
public access_set_state
public access_bounds
public access_add_view
public access_shell_sync


section '.text' executable

; ------------------------------------------------------------- context -----

; rdi ctx, rsi records, edx capacity, ecx owner, r8d workspace -> eax status
access_ctx_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test edx, edx
    jz .bad
    cmp edx, ACCESS_MAX_SLOTS
    ja .bad
    mov [rdi + AC_RECS], rsi
    mov [rdi + AC_CAP], edx
    mov dword [rdi + AC_N], 0
    mov [rdi + AC_OWNER], ecx
    mov [rdi + AC_WS], r8d
    mov dword [rdi + AC_FOCUS], 0
    mov dword [rdi + AC_CAPTURE], 0
    mov r9, rsi
    mov r10d, edx
.clear:
    mov dword [r9 + A_FLAGS], 0
    mov dword [r9 + A_GEN], 0
    add r9, A_SIZE
    dec r10d
    jnz .clear
    xor eax, eax
    ret
.bad:
    mov eax, ACCESS_EINVAL
    ret

; rdi ctx -> eax live count (0 when the context is invalid)
access_ctx_count:
    test rdi, rdi
    jz .zero
    mov eax, [rdi + AC_N]
    ret
.zero:
    xor eax, eax
    ret

; rdi ctx, rsi specification -> eax status, rdx handle
access_ctx_add:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    mov r8, [rdi + AC_RECS]
    test r8, r8
    jz .bad
    mov r9d, [rdi + AC_CAP]
    test r9d, r9d
    jz .bad
    mov eax, [rdi + AC_N]
    cmp eax, r9d
    jae .full
    xor ecx, ecx
.find:
    cmp ecx, r9d
    jae .full
    mov eax, ecx
    imul rax, A_SIZE
    lea r10, [r8 + rax]
    test dword [r10 + A_FLAGS], A_FLAG_LIVE
    jnz .advance
    cmp dword [r10 + A_GEN], 0xffff
    jb .found
.advance:
    inc ecx
    jmp .find
.found:
    mov eax, [r10 + A_GEN]
    inc eax
    mov [r10 + A_GEN], eax
    shl eax, 16
    or eax, ecx
    mov r11d, eax                   ; stable handle
    mov rax, [rsi + AS_LABEL]
    mov [r10 + A_LABEL], rax
    mov eax, [rsi + AS_ROLE]
    mov [r10 + A_ROLE], eax
    mov eax, [rsi + AS_STATE]
    mov [r10 + A_STATE], eax
    mov eax, [rsi + AS_OP]
    mov [r10 + A_OP], eax
    mov eax, [rsi + AS_X]
    mov [r10 + A_X], eax
    mov eax, [rsi + AS_Y]
    mov [r10 + A_Y], eax
    mov eax, [rsi + AS_W]
    mov [r10 + A_W], eax
    mov eax, [rsi + AS_H]
    mov [r10 + A_H], eax
    mov rax, [rsi + AS_PAYLOAD]
    mov [r10 + A_PAYLOAD], rax
    mov rax, [rsi + AS_VIEW]
    mov [r10 + A_VIEW], rax
    mov eax, [rsi + AS_OWNER]
    mov [r10 + A_OWNER], eax
    mov eax, [rsi + AS_WS]
    mov [r10 + A_WS], eax
    mov eax, [rsi + AS_CFLAGS]
    mov [r10 + A_CFLAGS], eax
    mov dword [r10 + A_FLAGS], A_FLAG_LIVE
    inc dword [rdi + AC_N]
    xor eax, eax
    mov edx, r11d
    ret
.full:
    mov eax, ACCESS_EFULL
    xor edx, edx
    ret
.bad:
    mov eax, ACCESS_EINVAL
    xor edx, edx
    ret

; rdi ctx, esi handle -> rax record pointer or 0
access_ctx_find:
    test rdi, rdi
    jz .none
    test esi, esi
    jz .none
    mov r8, [rdi + AC_RECS]
    test r8, r8
    jz .none
    mov eax, esi
    and eax, 0xFFFF
    cmp eax, [rdi + AC_CAP]
    jae .none
    mov ecx, esi
    shr ecx, 16
    imul rax, A_SIZE
    lea rax, [r8 + rax]
    test dword [rax + A_FLAGS], A_FLAG_LIVE
    jz .none
    cmp [rax + A_GEN], ecx
    jne .none
    ret
.none:
    xor eax, eax
    ret

; rdi record, rsi out (4 dwords x,y,w,h); clobbers rax, rcx, rdx
access_rec_bounds:
    mov r8, [rdi + A_VIEW]
    test r8, r8
    jz .stored
    mov eax, [r8 + 0]
    mov [rsi + 0], eax
    mov eax, [r8 + 8]
    mov [rsi + 4], eax
    mov eax, [r8 + 16]
    mov [rsi + 8], eax
    mov eax, [r8 + 24]
    mov [rsi + 12], eax
    ret
.stored:
    mov eax, [rdi + A_X]
    mov [rsi + 0], eax
    mov eax, [rdi + A_Y]
    mov [rsi + 4], eax
    mov eax, [rdi + A_W]
    mov [rsi + 8], eax
    mov eax, [rdi + A_H]
    mov [rsi + 12], eax
    ret

; rdi ctx, esi handle, rdx out (4 dwords) -> eax status
access_ctx_bounds:
    test rdx, rdx
    jz .bad
    call access_ctx_find
    test rax, rax
    jz .stale
    mov rdi, rax
    mov rsi, rdx
    call access_rec_bounds
    xor eax, eax
    ret
.stale:
    mov eax, ACCESS_ESTALE
    ret
.bad:
    mov eax, ACCESS_EINVAL
    ret

; ------------------------------------------------------------ activation ---

; rdi ctx, esi handle, rdx action result -> eax status
access_activate:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .bad
    call access_ctx_find
    test rax, rax
    jz .stale
    mov r10, rax
    test dword [r10 + A_CFLAGS], ACCESS_CTL_ENABLED
    jz .disabled
    mov eax, [r10 + A_OP]
    test eax, eax
    jz .noaction
    mov dword [rdx + AR_STATUS], ACCESS_OK
    mov [rdx + AR_OP], eax
    mov eax, esi
    mov [rdx + AR_HANDLE], eax
    mov eax, [r10 + A_OWNER]
    mov [rdx + AR_OWNER], eax
    mov eax, [r10 + A_WS]
    mov [rdx + AR_WS], eax
    mov dword [rdx + AR_RESERVED], 0
    mov rax, [r10 + A_PAYLOAD]
    mov [rdx + AR_PAYLOAD], rax
    mov rax, [r10 + A_LABEL]
    mov [rdx + AR_LABEL], rax
    xor eax, eax
    ret
.stale:
    mov dword [rdx + AR_STATUS], ACCESS_ESTALE
    mov eax, ACCESS_ESTALE
    ret
.disabled:
    mov dword [rdx + AR_STATUS], ACCESS_EDISABLED
    mov eax, ACCESS_EDISABLED
    ret
.noaction:
    mov dword [rdx + AR_STATUS], ACCESS_ENOACTION
    mov eax, ACCESS_ENOACTION
    ret
.bad:
    mov eax, ACCESS_EINVAL
    ret

; rdi ctx, esi x, edx y, rcx action result -> eax status
; The highest live slot containing the point wins, matching paint order.
access_activate_at:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov rbx, rdi
    mov r12d, esi
    mov r13d, edx
    mov r14, rcx
    test rbx, rbx
    jz .bad
    test r14, r14
    jz .bad
    mov rax, [rbx + AC_RECS]
    test rax, rax
    jz .bad
    mov r15d, [rbx + AC_CAP]
    test r15d, r15d
    jz .nohit
    dec r15d
.hit_loop:
    mov eax, r15d
    imul rax, A_SIZE
    add rax, [rbx + AC_RECS]
    test dword [rax + A_FLAGS], A_FLAG_LIVE
    jz .next
    mov r10, rax
    mov rdi, rax
    lea rsi, [rsp]
    call access_rec_bounds
    mov ecx, [rsp + 8]
    test ecx, ecx
    jz .next
    mov eax, [rsp + 0]
    cmp r12d, eax
    jb .next
    add eax, ecx
    cmp r12d, eax
    jae .next
    mov ecx, [rsp + 12]
    test ecx, ecx
    jz .next
    mov eax, [rsp + 4]
    cmp r13d, eax
    jb .next
    add eax, ecx
    cmp r13d, eax
    jae .next
    mov esi, [r10 + A_GEN]
    shl esi, 16
    or esi, r15d
    mov rdi, rbx
    mov rdx, r14
    call access_activate
    jmp .out
.next:
    test r15d, r15d
    jz .nohit
    dec r15d
    jmp .hit_loop
.nohit:
    mov dword [r14 + AR_STATUS], ACCESS_ENOHIT
    mov eax, ACCESS_ENOHIT
    jmp .out
.bad:
    mov eax, ACCESS_EINVAL
.out:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; --------------------------------------------------------------- focus -----

; rdi ctx, esi delta -> eax status, rdx new focus handle
access_focus_next:
    test rdi, rdi
    jz .bad
    test esi, esi
    jnz .nonzero
    ; delta 0 validates and returns the current target.
    mov esi, [rdi + AC_FOCUS]
    test esi, esi
    jz .none_ok
    call access_ctx_find
    test rax, rax
    jz .clear_none
    xor eax, eax
    mov edx, esi
    ret
.clear_none:
    mov dword [rdi + AC_FOCUS], 0
.none_ok:
    xor eax, eax
    xor edx, edx
    ret
.nonzero:
    mov r8, [rdi + AC_RECS]
    test r8, r8
    jz .bad
    mov r10d, [rdi + AC_CAP]
    test r10d, r10d
    jz .none_ok
    mov r11d, esi                   ; direction
    mov r9d, esi                    ; magnitude (saturates at capacity)
    test r9d, r9d
    jns .mag_ok
    neg r9d
.mag_ok:
    cmp r9d, r10d
    jbe .mag_capped
    mov r9d, r10d
.mag_capped:
    mov esi, [rdi + AC_FOCUS]
    test esi, esi
    jz .start_fresh
    call access_ctx_find
    test rax, rax
    jz .start_clear
    mov ecx, esi
    and ecx, 0xFFFF
    jmp .scan
.start_clear:
    mov dword [rdi + AC_FOCUS], 0
.start_fresh:
    mov ecx, -1
    test r11d, r11d
    js .start_back
    jmp .scan
.start_back:
    mov ecx, r10d
.scan:
    mov r8d, r10d
.scan_loop:
    test r8d, r8d
    jz .none_ok
    test r11d, r11d
    js .step_back
    inc ecx
    cmp ecx, r10d
    jb .slot_ok
    xor ecx, ecx
    jmp .slot_ok
.step_back:
    test ecx, ecx
    jnz .step_back_dec
    mov ecx, r10d
.step_back_dec:
    dec ecx
.slot_ok:
    mov eax, ecx
    imul rax, A_SIZE
    add rax, [rdi + AC_RECS]
    test dword [rax + A_FLAGS], A_FLAG_LIVE
    jz .scan_continue
    test dword [rax + A_CFLAGS], ACCESS_CTL_ENABLED
    jz .scan_continue
    cmp dword [rax + A_OP], 0
    je .scan_continue
    dec r9d
    jz .commit
    mov r8d, r10d
    jmp .scan_loop
.commit:
    mov edx, [rax + A_GEN]
    shl edx, 16
    or edx, ecx
    mov [rdi + AC_FOCUS], edx
    xor eax, eax
    ret
.scan_continue:
    dec r8d
    jmp .scan_loop
.bad:
    mov eax, ACCESS_EINVAL
    xor edx, edx
    ret

; rdi ctx -> eax focus handle, 0 when none
access_focus_get:
    test rdi, rdi
    jz .zero
    mov eax, [rdi + AC_FOCUS]
    ret
.zero:
    xor eax, eax
    ret

; rdi ctx, esi handle (0 clears) -> eax status
access_capture_set:
    test rdi, rdi
    jz .bad
    test esi, esi
    jz .clear
    call access_ctx_find
    test rax, rax
    jz .stale
    mov [rdi + AC_CAPTURE], esi
    xor eax, eax
    ret
.clear:
    mov dword [rdi + AC_CAPTURE], 0
    xor eax, eax
    ret
.stale:
    mov eax, ACCESS_ESTALE
    ret
.bad:
    mov eax, ACCESS_EINVAL
    ret

; rdi ctx -> eax capture handle, 0 when none
access_capture_get:
    test rdi, rdi
    jz .zero
    mov eax, [rdi + AC_CAPTURE]
    ret
.zero:
    xor eax, eax
    ret

; rdi ctx, esi handle -> eax status.  Clears focus/capture pointing at it.
access_retire:
    test rdi, rdi
    jz .bad
    call access_ctx_find
    test rax, rax
    jz .stale
    mov dword [rax + A_FLAGS], 0
    mov qword [rax + A_LABEL], 0
    mov dword [rax + A_OP], 0
    mov qword [rax + A_PAYLOAD], 0
    mov qword [rax + A_VIEW], 0
    mov dword [rax + A_OWNER], 0
    mov dword [rax + A_WS], 0
    mov dword [rax + A_CFLAGS], 0
    mov dword [rax + A_ROLE], 0
    mov dword [rax + A_STATE], 0
    mov dword [rax + A_X], 0
    mov dword [rax + A_Y], 0
    mov dword [rax + A_W], 0
    mov dword [rax + A_H], 0
    cmp [rdi + AC_FOCUS], esi
    jne .focus_ok
    mov dword [rdi + AC_FOCUS], 0
.focus_ok:
    cmp [rdi + AC_CAPTURE], esi
    jne .capture_ok
    mov dword [rdi + AC_CAPTURE], 0
.capture_ok:
    dec dword [rdi + AC_N]
    xor eax, eax
    ret
.stale:
    mov eax, ACCESS_ESTALE
    ret
.bad:
    mov eax, ACCESS_EINVAL
    ret

; --------------------------------------------------------- label search ----

; rdi ctx, rsi prefix, rdx out (ASR_* entries), ecx capacity
; -> eax status, rdx match count.  Deterministic ascending slot order.
; On ACCESS_EFULL no output entries are written; rdx holds the needed count.
access_search_labels:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov r14d, ecx
    test rbx, rbx
    jz .bad
    test r12, r12
    jz .bad
    mov rax, [rbx + AC_RECS]
    test rax, rax
    jz .bad
    test r14d, r14d
    jz .pass1
    test r13, r13
    jz .bad
.pass1:
    xor r15d, r15d
    xor r10d, r10d
.pass1_loop:
    cmp r10d, [rbx + AC_CAP]
    jae .capacity
    mov eax, r10d
    imul rax, A_SIZE
    add rax, [rbx + AC_RECS]
    test dword [rax + A_FLAGS], A_FLAG_LIVE
    jz .pass1_next
    mov rdi, [rax + A_LABEL]
    test rdi, rdi
    jz .pass1_next
    mov rsi, r12
    call str_prefix_ci
    test eax, eax
    jz .pass1_next
    inc r15d
.pass1_next:
    inc r10d
    jmp .pass1_loop
.capacity:
    cmp r15d, r14d
    ja .full
    xor r9d, r9d
    xor r10d, r10d
.pass2_loop:
    cmp r10d, [rbx + AC_CAP]
    jae .done
    mov r11d, r10d
    imul r11, A_SIZE
    add r11, [rbx + AC_RECS]
    test dword [r11 + A_FLAGS], A_FLAG_LIVE
    jz .pass2_next
    mov rdi, [r11 + A_LABEL]
    test rdi, rdi
    jz .pass2_next
    mov rsi, r12
    call str_prefix_ci
    test eax, eax
    jz .pass2_next
    mov edx, [r11 + A_GEN]
    shl edx, 16
    or edx, r10d
    mov eax, r9d
    imul rax, ASR_SIZE
    mov [r13 + rax + ASR_HANDLE], edx
    mov edx, [r11 + A_ROLE]
    mov [r13 + rax + ASR_ROLE], edx
    mov rdx, [r11 + A_LABEL]
    mov [r13 + rax + ASR_LABEL], rdx
    inc r9d
.pass2_next:
    inc r10d
    jmp .pass2_loop
.done:
    xor eax, eax
    mov edx, r15d
    jmp .out
.full:
    mov eax, ACCESS_EFULL
    mov edx, r15d
    jmp .out
.bad:
    mov eax, ACCESS_EINVAL
    xor edx, edx
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; --------------------------------------------------------- key dispatch ----

; rdi ctx, esi key, rdx action result -> eax status.
; Enter/Space activate the focused control through access_activate, so the
; returned operation record is identical to pointer or semantic activation.
; Tab/Down, Up and Escape return an ACCESS_OP_FOCUS record.
access_action_for_key:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12d, esi
    mov r13, rdx
    test rbx, rbx
    jz .bad
    test r13, r13
    jz .bad
    cmp r12d, ACCESS_KEY_ENTER
    je .activate
    cmp r12d, ACCESS_KEY_SPACE
    je .activate
    cmp r12d, ACCESS_KEY_TAB
    je .forward
    cmp r12d, ACCESS_KEY_DOWN
    je .forward
    cmp r12d, ACCESS_KEY_UP
    je .back
    cmp r12d, ACCESS_KEY_ESCAPE
    je .clear
    mov eax, ACCESS_EKEY
    jmp .out
.activate:
    mov esi, [rbx + AC_FOCUS]
    test esi, esi
    jz .nofocus
    mov rdi, rbx
    mov rdx, r13
    call access_activate
    jmp .out
.nofocus:
    mov dword [r13 + AR_STATUS], ACCESS_ENOFOCUS
    mov eax, ACCESS_ENOFOCUS
    jmp .out
.forward:
    mov esi, 1
    jmp .focus
.back:
    mov esi, -1
.focus:
    mov rdi, rbx
    call access_focus_next
    test eax, eax
    jnz .out
    mov dword [r13 + AR_STATUS], ACCESS_OK
    mov dword [r13 + AR_OP], ACCESS_OP_FOCUS
    mov [r13 + AR_HANDLE], edx
    mov dword [r13 + AR_RESERVED], 0
    mov qword [r13 + AR_PAYLOAD], 0
    mov qword [r13 + AR_LABEL], 0
    mov eax, [rbx + AC_OWNER]
    mov [r13 + AR_OWNER], eax
    mov eax, [rbx + AC_WS]
    mov [r13 + AR_WS], eax
    test edx, edx
    jz .focus_done
    mov rdi, rbx
    mov esi, edx
    call access_ctx_find
    test rax, rax
    jz .focus_done
    mov rdx, [rax + A_LABEL]
    mov [r13 + AR_LABEL], rdx
    mov edx, [rax + A_OWNER]
    mov [r13 + AR_OWNER], edx
    mov edx, [rax + A_WS]
    mov [r13 + AR_WS], edx
.focus_done:
    xor eax, eax
    jmp .out
.clear:
    mov dword [rbx + AC_FOCUS], 0
    mov dword [r13 + AR_STATUS], ACCESS_OK
    mov dword [r13 + AR_OP], ACCESS_OP_FOCUS
    mov dword [r13 + AR_HANDLE], 0
    mov dword [r13 + AR_RESERVED], 0
    mov qword [r13 + AR_PAYLOAD], 0
    mov qword [r13 + AR_LABEL], 0
    mov eax, [rbx + AC_OWNER]
    mov [r13 + AR_OWNER], eax
    mov eax, [rbx + AC_WS]
    mov [r13 + AR_WS], eax
    xor eax, eax
    jmp .out
.bad:
    mov eax, ACCESS_EINVAL
.out:
    pop r13
    pop r12
    pop rbx
    ret

; ----------------------------------------------------- shell workspace ----
;
; The workspace shell's context (shell_ctx over access_recs), owned by the
; UI/workspace thread; not thread-safe.  access_reset keeps only view-bound
; records (ui.asm binds live views) and retires application records,
; invalidating their handles.

access_shell_ensure:
    cmp dword [shell_ctx + AC_CAP], ACCESS_SHELL_CAP
    je .done
    push rdi
    push rsi
    push rdx
    push rcx
    push r8
    push r9
    lea rdi, [shell_ctx]
    lea rsi, [access_recs]
    mov edx, ACCESS_SHELL_CAP
    xor ecx, ecx
    xor r8d, r8d
    call access_ctx_init
    pop r9
    pop r8
    pop rcx
    pop rdx
    pop rsi
    pop rdi
.done:
    ret

; Activate one handle in the shell workspace context.  rdi handle,
; rsi result record -> eax ACCESS_OK or an ACCESS_E* status.
public access_shell_activate
access_shell_activate:
    push rsi
    mov rsi, rdi
    call access_shell_ensure
    lea rdi, [shell_ctx]
    pop rdx
    jmp access_activate

; Add one caller-built AS_SIZE spec to the shell workspace context.
; rdi = spec -> eax = slot index or -1.
public access_shell_add_spec
access_shell_add_spec:
    call access_shell_ensure
    mov rsi, rdi
    lea rdi, [shell_ctx]
    call access_ctx_add
    test eax, eax
    jnz .fail
    mov eax, edx
    and eax, 0xFFFF
    ret
.fail:
    mov eax, -1
    ret

; Activate the highest live control containing a mapped display point.
; edi=x, esi=y, rdx=AR_SIZE result -> eax ACCESS_* status.
public access_shell_activate_at
access_shell_activate_at:
    mov ecx, edx
    mov edx, esi
    mov esi, edi
    call access_shell_ensure
    lea rdi, [shell_ctx]
    call access_activate_at
    ret

access_reset:
    push rbx
    call access_shell_ensure
    mov ebx, -1
.loop:
    mov edi, ebx
    call access_next
    test eax, eax
    js .done
    mov ebx, eax
    imul rax, A_SIZE
    cmp qword [access_recs + rax + A_VIEW], 0
    jne .loop
    ; This slot was just observed live in the single-owner context.
    mov edi, ebx
    call access_handle
    mov esi, eax
    lea rdi, [shell_ctx]
    call access_retire
    jmp .loop
.done:
    pop rbx
    ret

; rdi label, esi role, edx state, ecx ACCESS_OP_*, r8 view pointer
; -> eax slot index or -1.  Bounds come from the live view.
access_add_view:
    push rbp
    mov rbp, rsp
    sub rsp, AS_SIZE
    mov [rsp + AS_LABEL], rdi
    mov [rsp + AS_ROLE], esi
    mov [rsp + AS_STATE], edx
    mov [rsp + AS_OP], ecx
    mov dword [rsp + AS_PAD], 0
    mov dword [rsp + AS_X], 0
    mov dword [rsp + AS_Y], 0
    mov dword [rsp + AS_W], 0
    mov dword [rsp + AS_H], 0
    mov qword [rsp + AS_PAYLOAD], 0
    mov [rsp + AS_VIEW], r8
    mov dword [rsp + AS_OWNER], 0
    mov dword [rsp + AS_WS], 0
    mov dword [rsp + AS_CFLAGS], ACCESS_CTL_ENABLED
    call access_shell_ensure
    lea rdi, [shell_ctx]
    mov rsi, rsp
    call access_ctx_add
    test eax, eax
    jnz .full
    mov eax, edx
    and eax, 0xFFFF
    jmp .out
.full:
    mov eax, -1
.out:
    add rsp, AS_SIZE
    pop rbp
    ret

; access_shell_sync(rdi = AS_SIZE spec array, esi = count): the controls
; of one presented frame replace every record without a live view.  A
; record whose operation, payload and label equal an unmatched spec's keeps
; its slot, generation and handle and takes that spec's bounds and label
; pointer (the caller's newer label copy); every other such record is
; retired, and each unmatched spec is added.  Handles therefore survive
; repaints and scrolling of the same element, and a slot's generation only
; advances when the element it names goes away.  O(records x specs) label
; comparisons, at most ACCESS_SHELL_CAP each.
access_shell_sync:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, ACCESS_SHELL_CAP + 16
    mov rbx, rdi
    mov r12d, esi
    cmp r12d, ACCESS_SHELL_CAP
    jbe .count
    mov r12d, ACCESS_SHELL_CAP
.count:
    call access_shell_ensure
    lea rdi, [rsp]
    xor eax, eax
    mov ecx, ACCESS_SHELL_CAP
    rep stosb                       ; matched flags per spec
    mov r13d, -1
.slot:
    mov edi, r13d
    call access_next
    test eax, eax
    js .add
    mov r13d, eax
    imul r14, rax, A_SIZE
    lea r14, [access_recs + r14]
    cmp qword [r14 + A_VIEW], 0
    jne .slot
    xor r15d, r15d
.spec:
    cmp r15d, r12d
    jae .retire
    cmp byte [rsp + r15], 0
    jne .spec_next
    imul rax, r15, AS_SIZE
    add rax, rbx
    mov ecx, [rax + AS_OP]
    cmp ecx, [r14 + A_OP]
    jne .spec_next
    mov rcx, [rax + AS_PAYLOAD]
    cmp rcx, [r14 + A_PAYLOAD]
    jne .spec_next
    mov rdi, [rax + AS_LABEL]
    mov rsi, [r14 + A_LABEL]
    call str_eq
    test eax, eax
    jz .spec_next
    ; same element: refresh in place
    mov byte [rsp + r15], 1
    imul rax, r15, AS_SIZE
    add rax, rbx
    mov rcx, [rax + AS_LABEL]
    mov [r14 + A_LABEL], rcx
    mov ecx, [rax + AS_X]
    mov [r14 + A_X], ecx
    mov ecx, [rax + AS_Y]
    mov [r14 + A_Y], ecx
    mov ecx, [rax + AS_W]
    mov [r14 + A_W], ecx
    mov ecx, [rax + AS_H]
    mov [r14 + A_H], ecx
    mov ecx, [rax + AS_STATE]
    mov [r14 + A_STATE], ecx
    jmp .slot
.spec_next:
    inc r15d
    jmp .spec
.retire:
    mov edi, r13d
    call access_handle
    mov esi, eax
    lea rdi, [shell_ctx]
    call access_retire
    jmp .slot
.add:
    xor r15d, r15d
.add_loop:
    cmp r15d, r12d
    jae .out
    cmp byte [rsp + r15], 0
    jne .add_next
    imul rsi, r15, AS_SIZE
    add rsi, rbx
    lea rdi, [shell_ctx]
    call access_ctx_add
.add_next:
    inc r15d
    jmp .add_loop
.out:
    add rsp, ACCESS_SHELL_CAP + 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

access_count:
    test dword [shell_ctx + AC_CAP], -1
    jz .zero
    mov eax, [shell_ctx + AC_N]
    ret
.zero:
    xor eax, eax
    ret

; EDI = previous slot, or -1 to begin. EAX = next live slot or -1.
access_next:
    lea eax, [edi + 1]
    mov ecx, [shell_ctx + AC_CAP]
    cmp eax, ecx
    jae .end
    imul rdx, rax, A_SIZE
    lea rdx, [access_recs + rdx]
.scan:
    test dword [rdx + A_FLAGS], A_FLAG_LIVE
    jnz .found
    add rdx, A_SIZE
    inc eax
    cmp eax, ecx
    jb .scan
.end:
    mov eax, -1
.found:
    ret

; edi live facade slot -> eax generation-qualified activation handle.
access_handle:
    mov eax, edi
    imul rax, A_SIZE
    mov eax, [access_recs + rax + A_GEN]
    shl eax, 16
    or eax, edi
    ret

; edi slot -> rax label / eax role/state
access_label:
    mov eax, edi
    imul rax, A_SIZE
    mov rax, [access_recs + rax + A_LABEL]
    ret

access_role:
    mov eax, edi
    imul rax, A_SIZE
    mov eax, [access_recs + rax + A_ROLE]
    ret

access_state:
    mov eax, edi
    imul rax, A_SIZE
    mov eax, [access_recs + rax + A_STATE]
    ret

; EDI = live workspace slot, ESI = presentation state.
access_set_state:
    mov eax, edi
    imul rax, A_SIZE
    mov [access_recs + rax + A_STATE], esi
    ret

; edi slot, rsi points to 4 dwords x,y,w,h
access_bounds:
    mov eax, edi
    imul rax, A_SIZE
    lea rdi, [access_recs + rax]
    jmp access_rec_bounds

section '.bss' writeable align 16
shell_ctx: rb AC_SIZE
access_recs: rb ACCESS_SHELL_CAP * A_SIZE
