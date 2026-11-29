; debugger.asm - native debugger sessions: load a toolchain-linked image
; into session-owned memory, run it in a dedicated scheduler task, stop it
; at INT3 breakpoints and single steps, inspect and edit its registers, and
; retire it.  Contract and record layouts: debugger.inc; stop/resume
; protocol: runtime/sched.inc; breakpoint table: debugger_bp.asm.
;
; Design decision
; ---------------
; Breakpoints are INT3 (0xCC) byte patches (Intel SDM vol. 2A "INT3"; vol.
; 3B 18.3.1.3 "Breakpoint exception"): unlimited in number (bounded here by
; DBG_BP_MAX) where the debug-address registers DR0-DR3 give only four
; (SDM 3B 18.2.4); the trap leaves RIP one past the INT3, so the stop
; rewinds it to the breakpoint address.  Single step uses RFLAGS.TF (SDM 3B
; 18.3.1.4): the #DB trap is taken after one instruction with DR6.BS set.
; Continuing from a breakpoint is "step over": restore the original byte,
; step one instruction with TF, write INT3 again, then run without TF (the
; method of classical debuggers, e.g. Rosenberg, "How Debuggers Work",
; Wiley 1996, ch. 6).  Rejected: DR0-DR3 execution breakpoints (four slots,
; RF handling on resume, per-CPU registers that would have to follow the
; task across migrations); emulating the displaced instruction (needs a
; full decoder and RIP-relative fixups).
;
; Memory and W^X: the image is linked at the base of a vmap_reserve window
; and each linked page is then mapped once with vmap_map_frame: executable
; pages PG_P (read-only, executable), writable pages PG_P|PG_RW|PG_NX,
; others PG_P|PG_NX.  A page that a W and an X section share is refused
; (DBG_E_LAYOUT).  The frames come from pmm_alloc_contig and are written
; only through their identity (RW, NX) alias, only by this debugger task,
; and only while the debuggee is not executing: before the task exists, or
; while it is parked in a debug stop.  CR0.WP stays set.  Cross-modifying
; code is safe because the debuggee resumes through IRETQ, a serialising
; instruction (SDM 3A 9.1.3 "Handling Self- and Cross-Modifying Code"),
; and the executable mapping itself never changes, so no TLB shootdown is
; needed until vmap_unreserve.
;
; Debuggee task: dbg_debuggee_main runs in a task from sched_spawn (any
; CPU), attaches DBGS_EVENT, calls the entry and reports its return through
; DBGS_EVENT (DBG_EV_EXIT) before the task's normal sched_exit.  While the
; debuggee runs, the debugger task is parked on DBGS_EVENT (WAIT_FOREVER):
; every entry is synchronous.  A debuggee that neither stops nor returns
; keeps its debugger parked; interrupting a running debuggee needs the CPU
; rendezvous stop request of the design and is not provided here.
;
; Complexity: breakpoint lookup O(log B), insert/remove O(B), B <= 64;
; load is one link plus O(pages * sections) for the page permissions;
; symbol lookup is linear in the TCDB symbol table.  Peak memory per
; session: DBGS_SIZE bytes plus the image frames (at most
; DBG_IMAGE_MAX_PAGES pages); no other allocation.

format ELF64
use64

include 'defs.inc'
include 'runtime/wait.inc'
include 'runtime/sched.inc'
include 'debugger.inc'
include 'toolchain.inc'

public debugger_load
public debugger_break_addr
public debugger_break_name
public debugger_clear
public debugger_run
public debugger_continue
public debugger_step
public debugger_reg_get
public debugger_reg_set
public debugger_symbolize
public debugger_close

extrn toolchain_link
extrn toolchain_debug_lookup_addr
extrn pmm_alloc_contig
extrn pmm_free_contig
extrn vmap_reserve
extrn vmap_map_frame
extrn vmap_unreserve
extrn sched_spawn
extrn sched_debug_attach
extrn sched_debug_detach
extrn sched_debug_context
extrn sched_debug_resume
extrn wait_prepare
extrn wait_park
extrn wait_complete
extrn dbg_bp_init
extrn dbg_bp_find
extrn dbg_bp_insert
extrn dbg_bp_remove
extrn dbg_bp_arm
extrn dbg_bp_clear_all
extrn dbg_symbolize
extrn dbg_resolve

if DBGS_EVENT + W_SIZE > DBGS_BPT
    err "DBGS_EVENT overlaps the breakpoint table"
end if

TCDB_SEC_EXEC  = 1                  ; TCDB section flags (toolchain.asm header)
TCDB_SEC_WRITE = 2

section '.text' executable

; ------------------------------------------------------------------ load ---
; rdi = session, rsi = TC_LINK_REQ -> eax status
debugger_load:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rbx
    mov ecx, DBGS_SIZE / 8
    xor eax, eax
    rep stosq
    mov rax, [r12 + TC_LINK_REQ_IMAGE_CAP]
    test rax, rax
    jz .layout
    add rax, 4095
    shr rax, 12
    cmp rax, DBG_IMAGE_MAX_PAGES
    ja .layout
    mov r13, rax                    ; pages
    mov rdi, r13
    call pmm_alloc_contig
    test rax, rax
    jz .nomem
    mov [rbx + DBGS_PHYS], rax
    mov [rbx + DBGS_PAGES], r13
    mov rdi, r13
    call vmap_reserve
    test rax, rax
    jz .nomem_frames
    mov [rbx + DBGS_BASE], rax
    mov [r12 + TC_LINK_REQ_BASE], rax
    mov rax, [rbx + DBGS_PHYS]
    mov [r12 + TC_LINK_REQ_IMAGE], rax
    mov rax, r13
    shl rax, 12
    mov [r12 + TC_LINK_REQ_IMAGE_CAP], rax
    lea rax, [rbx + DBGS_IMAGE_SIZE]
    mov [r12 + TC_LINK_REQ_OUT_IMAGE], rax
    mov rdi, r12
    call toolchain_link
    test eax, eax
    jnz .link_failed
    mov rax, [r12 + TC_LINK_REQ_DEBUG]
    mov [rbx + DBGS_DEBUG], rax
    cmp qword [rbx + DBGS_IMAGE_SIZE], 0
    je .layout_release
    ; map every image page with the permissions of the sections in it
    xor r14d, r14d                  ; page index
.page:
    mov rax, [rbx + DBGS_IMAGE_SIZE]
    add rax, 4095
    shr rax, 12
    cmp r14, rax
    jae .mapped
    mov rdi, rbx
    mov rsi, r14
    call page_flags
    test rax, rax
    jz .layout_release
    mov rdx, rax
    mov rdi, r14
    shl rdi, 12
    mov rsi, rdi
    add rdi, [rbx + DBGS_BASE]
    add rsi, [rbx + DBGS_PHYS]
    call vmap_map_frame
    test eax, eax
    jz .nomem_release
    inc r14
    mov [rbx + DBGS_MAPPED], r14
    jmp .page
.mapped:
    lea rdi, [rbx + DBGS_BPT]
    mov rsi, [rbx + DBGS_BASE]
    mov rdx, [rbx + DBGS_PHYS]
    mov rcx, [rbx + DBGS_IMAGE_SIZE]
    call dbg_bp_init
    mov dword [rbx + DBGS_STATE], DBG_ST_LOADED
    xor eax, eax
    jmp .out
.link_failed:
    mov [rbx + DBGS_TC_STATUS], eax
    mov r15d, DBG_E_LINK
    jmp .release
.layout_release:
    mov r15d, DBG_E_LAYOUT
    jmp .release
.nomem_release:
    mov r15d, DBG_E_NOMEM
.release:
    mov rdi, rbx
    call release_image
    mov eax, r15d
    jmp .out
.nomem_frames:
    mov rdi, [rbx + DBGS_PHYS]
    mov rsi, r13
    call pmm_free_contig
    mov qword [rbx + DBGS_PHYS], 0
.nomem:
    mov eax, DBG_E_NOMEM
    jmp .out
.layout:
    mov eax, DBG_E_LAYOUT
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi = session, rsi = image page index -> rax PTE flags, 0 when a writable
; and an executable section share the page.  O(sections).
page_flags:
    mov r8, [rdi + DBGS_DEBUG]
    shl rsi, 12
    add rsi, [rdi + DBGS_BASE]      ; page start
    lea r9, [rsi + 4096]            ; page end
    xor r10d, r10d                  ; union of TCDB section flags
    mov ecx, [r8 + DB_SECS]
    lea r11, [r8 + DB_HDR]
.sec:
    test ecx, ecx
    jz .done
    mov rax, [r11 + DS_SIZE]
    test rax, rax
    jz .next
    mov rdx, [r11 + DS_BASE]
    cmp rdx, r9
    jae .next
    add rax, rdx
    cmp rax, rsi
    jbe .next
    or r10d, [r11 + DS_FLAGS]
.next:
    add r11, DS_REC
    dec ecx
    jmp .sec
.done:
    mov eax, r10d
    and eax, TCDB_SEC_EXEC + TCDB_SEC_WRITE
    cmp eax, TCDB_SEC_EXEC + TCDB_SEC_WRITE
    je .wx
    mov eax, PG_P
    test r10d, TCDB_SEC_EXEC
    jnz .out
    mov rax, PG_P + PG_NX
    test r10d, TCDB_SEC_WRITE
    jz .out
    mov rax, PG_P + PG_RW + PG_NX
.out:
    ret
.wx:
    xor eax, eax
    ret

; rdi = session: unreserve the window, free the frames.  Not while a
; debuggee task exists.
release_image:
    push rbx
    mov rbx, rdi
    mov rdi, [rbx + DBGS_BASE]
    test rdi, rdi
    jz .frames
    mov rsi, [rbx + DBGS_PAGES]
    call vmap_unreserve
    mov qword [rbx + DBGS_BASE], 0
    mov qword [rbx + DBGS_MAPPED], 0
.frames:
    mov rdi, [rbx + DBGS_PHYS]
    test rdi, rdi
    jz .done
    mov rsi, [rbx + DBGS_PAGES]
    call pmm_free_contig
    mov qword [rbx + DBGS_PHYS], 0
.done:
    pop rbx
    ret

; rdi = session, rsi = address -> eax DBG_OK or DBG_E_ADDR when the address
; is outside every executable section of the image.
code_addr_check:
    sub rsp, TC_DBL_SIZE
    mov rdi, [rdi + DBGS_DEBUG]
    mov rdx, rsp
    call toolchain_debug_lookup_addr
    mov rax, [rsp + TC_DBL_SEC]
    test rax, rax
    jz .bad
    test dword [rax + DS_FLAGS], TCDB_SEC_EXEC
    jz .bad
    xor eax, eax
    jmp .out
.bad:
    mov eax, DBG_E_ADDR
.out:
    add rsp, TC_DBL_SIZE
    ret

; ----------------------------------------------------------- breakpoints ---
; rdi = session, rsi = address -> eax status
debugger_break_addr:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    mov eax, [rbx + DBGS_STATE]
    cmp eax, DBG_ST_LOADED
    je .ok
    cmp eax, DBG_ST_STOPPED
    jne .state
.ok:
    mov rdi, rbx
    mov rsi, r12
    call code_addr_check
    test eax, eax
    jnz .out
    lea rdi, [rbx + DBGS_BPT]
    mov rsi, r12
    call dbg_bp_insert
    jmp .out
.state:
    mov eax, DBG_E_STATE
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; rdi = session, rsi = name, rdx = length -> eax status, rdx = address
debugger_break_name:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov eax, [rbx + DBGS_STATE]
    cmp eax, DBG_ST_LOADED
    je .ok
    cmp eax, DBG_ST_STOPPED
    jne .state
.ok:
    mov rdi, [rbx + DBGS_DEBUG]
    call dbg_resolve
    test eax, eax
    jnz .out
    mov r12, rdx
    mov rdi, rbx
    mov rsi, r12
    call debugger_break_addr
    mov rdx, r12
    jmp .out
.state:
    xor edx, edx
    mov eax, DBG_E_STATE
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; rdi = session, rsi = address -> eax status
debugger_clear:
    mov eax, [rdi + DBGS_STATE]
    cmp eax, DBG_ST_CLOSED
    je .state
    add rdi, DBGS_BPT
    jmp dbg_bp_remove
.state:
    mov eax, DBG_E_STATE
    ret

; ----------------------------------------------------------- run control ---
; Debuggee task body: rdi = session.  The stack slot at DBGS_TRAMP_RSP
; holds the session, the slot above it this frame's entry RSP; the
; debugger may resume a stopped debuggee at dbg_debuggee_exit with RSP =
; DBGS_TRAMP_RSP to retire it.
dbg_debuggee_main:
    push rbx
    mov rbx, rdi
    mov rax, rsp
    and rsp, -16
    push rax
    push rbx
    mov [rbx + DBGS_TRAMP_RSP], rsp
    lea rdi, [rbx + DBGS_EVENT]
    call sched_debug_attach
    call qword [rbx + DBGS_ENTRY]
    mov rbx, [rsp]
    mov [rbx + DBGS_EXIT_VALUE], rax
    mov dword [rbx + DBGS_EXIT_KIND], DBG_EXIT_RETURN
dbg_debuggee_exit:
    call sched_debug_detach         ; -> the debugger's prepared WAIT
    mov rdi, rax
    mov esi, DBG_EV_EXIT
    call wait_complete              ; last access to the session
    mov rsp, [rsp + 8]
    pop rbx
    ret                             ; to the scheduler's task exit

; rdi = session after DBGS_EVENT completed with rsi = its result: record an
; exit, or classify the stop.  -> eax DBG_OK
take_event:
    push rbx
    mov rbx, rdi
    cmp rsi, DBG_EV_EXIT
    jne .stop
    mov qword [rbx + DBGS_TASK], 0
    mov qword [rbx + DBGS_CTX], 0
    mov dword [rbx + DBGS_STATE], DBG_ST_EXITED
    jmp .done
.stop:
    mov rdi, [rbx + DBGS_TASK]
    call sched_debug_context
    mov [rbx + DBGS_CTX], rax
    mov dword [rbx + DBGS_STATE], DBG_ST_STOPPED
    mov rcx, [rax + SCTX_RIP]
    mov [rbx + DBGS_STOP_PC], rcx
    cmp qword [rax + SCTX_VECTOR], 3
    jne .debug
    ; #BP: RIP is one past the INT3
    dec rcx
    lea rdi, [rbx + DBGS_BPT]
    mov rsi, rcx
    push rax
    push rcx
    call dbg_bp_find
    pop rcx
    pop rdx
    test rax, rax
    jz .program_int3
    test byte [rax + DBE_FLAGS], DBE_INSERTED
    jz .program_int3
    mov [rdx + SCTX_RIP], rcx
    mov [rbx + DBGS_STOP_PC], rcx
    mov dword [rbx + DBGS_REASON], DBG_STOP_BREAK
    jmp .done
.program_int3:
    mov dword [rbx + DBGS_REASON], DBG_STOP_INT3
    jmp .done
.debug:
    and qword [rax + SCTX_RFLAGS], not RFLAGS_TF
    mov dword [rbx + DBGS_REASON], DBG_STOP_DEBUG
    test qword [rax + SCTX_DR6], DR6_BS
    jz .done
    mov dword [rbx + DBGS_REASON], DBG_STOP_STEP
.done:
    xor eax, eax
    pop rbx
    ret

; rdi = session (stopped), esi = 1 to single-step -> eax DBG_OK; waits for
; the next stop or the exit.
resume_wait:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov rax, [rbx + DBGS_CTX]
    and qword [rax + SCTX_RFLAGS], not RFLAGS_TF
    test esi, esi
    jz .flags
    or qword [rax + SCTX_RFLAGS], RFLAGS_TF
.flags:
    lea rdi, [rbx + DBGS_EVENT]
    call wait_prepare
    mov qword [rbx + DBGS_CTX], 0
    mov rdi, [rbx + DBGS_TASK]
    lea rsi, [rbx + DBGS_EVENT]
    call sched_debug_resume
    lea rdi, [rbx + DBGS_EVENT]
    mov rsi, WAIT_FOREVER
    call wait_park
    mov rdi, rbx
    mov rsi, rdx
    call take_event
    add rsp, 8
    pop r12
    pop rbx
    ret

; rdi = session, rsi = entry -> eax status
debugger_run:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    cmp dword [rbx + DBGS_STATE], DBG_ST_LOADED
    jne .state
    mov rdi, rbx
    mov rsi, r12
    call code_addr_check
    test eax, eax
    jnz .out
    mov [rbx + DBGS_ENTRY], r12
    lea rdi, [rbx + DBGS_EVENT]
    call wait_prepare
    lea rdi, [dbg_debuggee_main]
    mov rsi, rbx
    xor edx, edx
    mov ecx, -1
    lea r8, [name_debuggee]
    call sched_spawn
    test rax, rax
    jz .nomem
    mov [rbx + DBGS_TASK], rax
    lea rdi, [rbx + DBGS_EVENT]
    mov rsi, WAIT_FOREVER
    call wait_park
    mov rdi, rbx
    mov rsi, rdx
    call take_event
    jmp .out
.nomem:
    mov eax, DBG_E_NOMEM
    jmp .out
.state:
    mov eax, DBG_E_STATE
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; rdi = session -> rax the inserted breakpoint at the stopped RIP, else 0
bp_at_rip:
    mov rax, [rdi + DBGS_CTX]
    mov rsi, [rax + SCTX_RIP]
    add rdi, DBGS_BPT
    sub rsp, 8
    call dbg_bp_find
    add rsp, 8
    test rax, rax
    jz .out
    test byte [rax + DBE_FLAGS], DBE_INSERTED
    jnz .out
    xor eax, eax
.out:
    ret

; rdi = session -> eax status.  One instruction; a breakpoint at RIP is
; lifted for that instruction and written back afterwards.
debugger_step:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    cmp dword [rbx + DBGS_STATE], DBG_ST_STOPPED
    jne .state
    mov rdi, rbx
    call bp_at_rip
    mov r12, rax
    test r12, r12
    jz .go
    lea rdi, [rbx + DBGS_BPT]
    mov rsi, r12
    xor edx, edx
    call dbg_bp_arm
.go:
    mov rdi, rbx
    mov esi, 1
    call resume_wait
    test r12, r12
    jz .ok
    lea rdi, [rbx + DBGS_BPT]
    mov rsi, r12
    mov edx, 1
    call dbg_bp_arm
.ok:
    xor eax, eax
    jmp .out
.state:
    mov eax, DBG_E_STATE
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

; rdi = session -> eax status.  Steps over a breakpoint at RIP first.
debugger_continue:
    push rbx
    sub rsp, 16
    mov rbx, rdi
    cmp dword [rbx + DBGS_STATE], DBG_ST_STOPPED
    jne .state
    mov rdi, rbx
    call bp_at_rip
    test rax, rax
    jz .run
    mov rdi, rbx
    call debugger_step
    cmp dword [rbx + DBGS_STATE], DBG_ST_STOPPED
    jne .ok
    cmp dword [rbx + DBGS_REASON], DBG_STOP_STEP
    jne .ok
.run:
    mov rdi, rbx
    xor esi, esi
    call resume_wait
.ok:
    xor eax, eax
    jmp .out
.state:
    mov eax, DBG_E_STATE
.out:
    add rsp, 16
    pop rbx
    ret

; ------------------------------------------------------------- registers ---
; rdi = session, esi = index -> eax status, rdx = value
debugger_reg_get:
    xor edx, edx
    cmp dword [rdi + DBGS_STATE], DBG_ST_STOPPED
    jne .state
    cmp esi, SCTX_REGS
    jae .reg
    mov rax, [rdi + DBGS_CTX]
    mov rdx, [rax + rsi*8]
    xor eax, eax
    ret
.reg:
    mov eax, DBG_E_REG
    ret
.state:
    mov eax, DBG_E_STATE
    ret

; rdi = session, esi = index, rdx = value -> eax status
debugger_reg_set:
    cmp dword [rdi + DBGS_STATE], DBG_ST_STOPPED
    jne .state
    cmp esi, SCTX_REGS
    jae .reg
    mov rax, [rdi + DBGS_CTX]
    mov [rax + rsi*8], rdx
    xor eax, eax
    ret
.reg:
    mov eax, DBG_E_REG
    ret
.state:
    mov eax, DBG_E_STATE
    ret

; rdi = session, rsi = address, rdx = DBY -> eax 1 symbol found / 0
debugger_symbolize:
    cmp dword [rdi + DBGS_STATE], DBG_ST_CLOSED
    je .none
    mov rdi, [rdi + DBGS_DEBUG]
    jmp dbg_symbolize
.none:
    xor eax, eax
    ret

; ----------------------------------------------------------------- close ---
; rdi = session -> eax status.  A stopped debuggee is resumed at
; dbg_debuggee_exit on its trampoline frame, so it reports DBG_EXIT_KILLED
; and leaves through the scheduler's normal task exit; the patched bytes
; are restored first and the image is released after the exit report.
debugger_close:
    push rbx
    sub rsp, 16
    mov rbx, rdi
    mov eax, [rbx + DBGS_STATE]
    cmp eax, DBG_ST_CLOSED
    je .state
    lea rdi, [rbx + DBGS_BPT]
    call dbg_bp_clear_all
    cmp dword [rbx + DBGS_STATE], DBG_ST_STOPPED
    jne .release
    mov rax, [rbx + DBGS_CTX]
    lea rcx, [dbg_debuggee_exit]
    mov [rax + SCTX_RIP], rcx
    mov rcx, [rbx + DBGS_TRAMP_RSP]
    mov [rax + SCTX_RSP], rcx
    mov dword [rbx + DBGS_EXIT_KIND], DBG_EXIT_KILLED
    mov qword [rbx + DBGS_EXIT_VALUE], 0
    mov rdi, rbx
    xor esi, esi
    call resume_wait
.release:
    mov rdi, rbx
    call release_image
    mov dword [rbx + DBGS_STATE], DBG_ST_CLOSED
    xor eax, eax
    jmp .out
.state:
    mov eax, DBG_E_STATE
.out:
    add rsp, 16
    pop rbx
    ret

section '.rodata'
name_debuggee: db "debuggee", 0
