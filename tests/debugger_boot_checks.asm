; debugger_boot_checks.asm - BOOT_DIAGNOSTICS check of the native debugger
; (system/toolchain/debugger.asm) on the real scheduler, exception entry and
; page tables.
;
; debugger_self_test (kmain, before the BSP run queue starts) spawns the
; check task pinned to CPU 1, because debugger entries park on a WAIT, and
; polls for its result.  The task assembles and links a small program
; in-guest, then:
;   session 1: breakpoint by name at dbg_bp, run -> stop exactly at dbg_bp,
;     symbolized as dbg_bp+0; RAX = 5; single step -> RIP = dbg_after (the
;     instruction length), RAX = 12; continue -> normal return with 12; the
;     INT3 is still in the image until cleared, after which the image is
;     byte-identical to the linked one; no task is parked in a debug stop.
;   session 2: stop at dbg_bp, set RAX = 100, step -> RAX = 107 (the edited
;     context is what resumes), close while stopped -> the debuggee is
;     retired through its exit path (DBG_EXIT_KILLED), nothing parked.
; -> eax 0 pass, BOOT_ONE_CPU, else the failing step id.

format ELF64
use64

include 'defs.inc'
include 'runtime/sched.inc'
include 'system/toolchain/toolchain.inc'
include 'system/toolchain/debugger.inc'

public debugger_self_test

extrn cpu_count
extrn sched_spawn
extrn sched_debug_stopped
extrn time_sleep_ns
extrn pmm_alloc_contig
extrn pmm_free_contig
extrn serial_print
extrn serial_print_len
extrn serial_hex64
extrn serial_putc
extrn toolchain_assemble
extrn toolchain_debug_lookup_name
extrn debugger_load
extrn debugger_break_name
extrn debugger_clear
extrn debugger_run
extrn debugger_continue
extrn debugger_step
extrn debugger_reg_get
extrn debugger_reg_set
extrn debugger_symbolize
extrn debugger_close

DT_WS      = 0
DT_OBJ     = (TOOLCHAIN_WORKSPACE_BYTES + 4095) and not 4095
DT_LDBG    = DT_OBJ + 16384
DT_DIAG    = DT_LDBG + 16384
DT_SESS    = DT_DIAG + 4096
DT_PRIS    = DT_SESS + ((DBGS_SIZE + 4095) and not 4095)
DT_REQ     = DT_PRIS + 4096
DT_TOTAL   = DT_REQ + 4096
DT_PAGES   = DT_TOTAL / 4096
; inside DT_REQ
RQ_ASM     = 0
RQ_LINK    = 128
RQ_OBJS    = 256
RQ_SIZES   = 264
RQ_OBJSIZE = 272
RQ_NDIAG   = 280
RQ_DBGSIZE = 288
RQ_DBY     = 320
RQ_START   = 352
RQ_BP      = 360
RQ_AFTER   = 368

DT_POLL_NS = 1000000
DT_POLLS   = 10000                  ; 10 s bound

section '.text' executable

debugger_self_test:
    push rbx
    mov eax, BOOT_ONE_CPU
    cmp dword [cpu_count], 2
    jb .out
    mov dword [dt_done], 0
    lea rdi, [dt_task]
    xor esi, esi
    xor edx, edx
    mov ecx, 1
    lea r8, [dt_name]
    call sched_spawn
    test rax, rax
    mov eax, 18
    jz .out
    mov ebx, DT_POLLS
.poll:
    cmp dword [dt_done], 0
    jne .done
    mov rdi, DT_POLL_NS
    call time_sleep_ns
    dec ebx
    jnz .poll
    mov eax, 17
    jmp .out
.done:
    mov eax, [dt_result]
.out:
    pop rbx
    ret

macro dt_fail id {
    mov eax, id
    jmp .fail
}

; Check task: r15 = scratch region, r14 = session.
dt_task:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov edi, DT_PAGES
    call pmm_alloc_contig
    test rax, rax
    jnz .have
    mov eax, 1
    jmp .report
.have:
    mov r15, rax
    lea r14, [r15 + DT_SESS]

    ; assemble
    lea rbx, [r15 + DT_REQ + RQ_ASM]
    lea rax, [dt_src]
    mov [rbx + TC_ASM_REQ_SRC], rax
    mov qword [rbx + TC_ASM_REQ_LEN], dt_src_len
    mov qword [rbx + TC_ASM_REQ_REV], 1
    lea rax, [r15 + DT_OBJ]
    mov [rbx + TC_ASM_REQ_OBJ], rax
    mov qword [rbx + TC_ASM_REQ_OBJ_CAP], 16384
    lea rax, [r15 + DT_DIAG]
    mov [rbx + TC_ASM_REQ_DIAG], rax
    mov qword [rbx + TC_ASM_REQ_DIAG_CAP], 64
    lea rax, [r15 + DT_REQ + RQ_OBJSIZE]
    mov [rbx + TC_ASM_REQ_OUT_OBJ], rax
    lea rax, [r15 + DT_REQ + RQ_NDIAG]
    mov [rbx + TC_ASM_REQ_OUT_DIAGS], rax
    mov [rbx + TC_ASM_REQ_WS], r15
    mov qword [rbx + TC_ASM_REQ_WS_CAP], TOOLCHAIN_WORKSPACE_BYTES
    mov rdi, rbx
    call toolchain_assemble
    test eax, eax
    jz .assembled
    dt_fail 2
.assembled:
    lea rax, [r15 + DT_OBJ]
    mov [r15 + DT_REQ + RQ_OBJS], rax
    mov rax, [r15 + DT_REQ + RQ_OBJSIZE]
    mov [r15 + DT_REQ + RQ_SIZES], rax

    ; ---------------------------------------------------------- session 1
    call dt_load
    test eax, eax
    jz .loaded
    dt_fail 3
.loaded:
    ; pristine copy of the linked image
    mov rsi, [r14 + DBGS_PHYS]
    lea rdi, [r15 + DT_PRIS]
    mov rcx, [r14 + DBGS_IMAGE_SIZE]
    cmp rcx, 4096
    jbe .copy
    dt_fail 4
.copy:
    rep movsb
    call dt_symbols
    test eax, eax
    jz .symbols
    dt_fail 4
.symbols:
    mov rdi, r14
    lea rsi, [dt_name_bp]
    mov edx, dt_name_bp_len
    call debugger_break_name
    test eax, eax
    jnz .f5
    cmp rdx, [r15 + DT_REQ + RQ_BP]
    je .run1
.f5:
    dt_fail 5
.run1:
    mov rdi, r14
    mov rsi, [r15 + DT_REQ + RQ_START]
    call debugger_run
    test eax, eax
    jnz .f6
    cmp dword [r14 + DBGS_STATE], DBG_ST_STOPPED
    jne .f6
    cmp dword [r14 + DBGS_REASON], DBG_STOP_BREAK
    jne .f6
    mov rax, [r15 + DT_REQ + RQ_BP]
    cmp [r14 + DBGS_STOP_PC], rax
    jne .f6
    mov rdi, r14
    mov esi, 16                     ; RIP
    call debugger_reg_get
    test eax, eax
    jnz .f6
    cmp rdx, [r15 + DT_REQ + RQ_BP]
    je .stopped
.f6:
    dt_fail 6
.stopped:
    mov rdi, r14
    mov rsi, [r14 + DBGS_STOP_PC]
    lea rdx, [r15 + DT_REQ + RQ_DBY]
    call debugger_symbolize
    test eax, eax
    jz .f7
    lea rbx, [r15 + DT_REQ + RQ_DBY]
    cmp qword [rbx + DBY_OFFSET], 0
    jne .f7
    cmp qword [rbx + DBY_LEN], dt_name_bp_len
    jne .f7
    mov rsi, [rbx + DBY_NAME]
    lea rdi, [dt_name_bp]
    mov ecx, dt_name_bp_len
    repe cmpsb
    je .named
.f7:
    dt_fail 7
.named:
    mov rsi, msg_stop
    call serial_print
    mov rsi, [rbx + DBY_NAME]
    mov ecx, [rbx + DBY_LEN]
    call serial_print_len
    mov al, '+'
    call serial_putc
    mov rax, [rbx + DBY_OFFSET]
    call serial_hex64
    mov al, ' '
    call serial_putc
    mov rax, [r14 + DBGS_STOP_PC]
    call serial_hex64
    mov al, 10
    call serial_putc
    mov rdi, r14
    xor esi, esi                    ; RAX
    call debugger_reg_get
    test eax, eax
    jnz .f8
    cmp rdx, 5
    je .step1
.f8:
    dt_fail 8
.step1:
    mov rdi, r14
    call debugger_step
    test eax, eax
    jnz .f9
    cmp dword [r14 + DBGS_STATE], DBG_ST_STOPPED
    jne .f9
    cmp dword [r14 + DBGS_REASON], DBG_STOP_STEP
    jne .f9
    mov rdi, r14
    mov esi, 16
    call debugger_reg_get
    cmp rdx, [r15 + DT_REQ + RQ_AFTER]
    je .stepped
.f9:
    dt_fail 9
.stepped:
    mov rdi, r14
    xor esi, esi
    call debugger_reg_get
    cmp rdx, 12
    je .cont
    dt_fail 10
.cont:
    mov rdi, r14
    call debugger_continue
    test eax, eax
    jnz .f11
    cmp dword [r14 + DBGS_STATE], DBG_ST_EXITED
    jne .f11
    cmp dword [r14 + DBGS_EXIT_KIND], DBG_EXIT_RETURN
    jne .f11
    cmp qword [r14 + DBGS_EXIT_VALUE], 12
    je .exited
.f11:
    dt_fail 11
.exited:
    call sched_debug_stopped
    test eax, eax
    jz .bytes
    dt_fail 12
.bytes:
    ; the INT3 stays until the breakpoint is cleared
    mov rax, [r15 + DT_REQ + RQ_BP]
    sub rax, [r14 + DBGS_BASE]
    add rax, [r14 + DBGS_PHYS]
    cmp byte [rax], DBG_INT3
    jne .f13
    mov rdi, r14
    mov rsi, [r15 + DT_REQ + RQ_BP]
    call debugger_clear
    test eax, eax
    jnz .f13
    mov rsi, [r14 + DBGS_PHYS]
    lea rdi, [r15 + DT_PRIS]
    mov rcx, [r14 + DBGS_IMAGE_SIZE]
    repe cmpsb
    je .restored
.f13:
    dt_fail 13
.restored:
    mov rdi, r14
    call debugger_close
    test eax, eax
    jnz .f14
    cmp dword [r14 + DBGS_STATE], DBG_ST_CLOSED
    je .session2
.f14:
    dt_fail 14

    ; ---------------------------------------------------------- session 2
.session2:
    call dt_load
    test eax, eax
    jnz .f15
    call dt_symbols
    test eax, eax
    jnz .f15
    mov rdi, r14
    lea rsi, [dt_name_bp]
    mov edx, dt_name_bp_len
    call debugger_break_name
    test eax, eax
    jnz .f15
    mov rdi, r14
    mov rsi, [r15 + DT_REQ + RQ_START]
    call debugger_run
    test eax, eax
    jnz .f15
    cmp dword [r14 + DBGS_REASON], DBG_STOP_BREAK
    jne .f15
    mov rdi, r14
    xor esi, esi
    mov edx, 100
    call debugger_reg_set
    test eax, eax
    jnz .f15
    mov rdi, r14
    call debugger_step
    test eax, eax
    jnz .f15
    mov rdi, r14
    xor esi, esi
    call debugger_reg_get
    cmp rdx, 107
    jne .f15
    call sched_debug_stopped
    cmp eax, 1
    jne .f15
    mov rdi, r14
    call debugger_close
    test eax, eax
    jnz .f15
    cmp dword [r14 + DBGS_EXIT_KIND], DBG_EXIT_KILLED
    jne .f15
    call sched_debug_stopped
    test eax, eax
    jz .pass
.f15:
    dt_fail 15
.pass:
    xor eax, eax
.fail:
    mov ebx, eax
    mov rdi, r15
    mov esi, DT_PAGES
    call pmm_free_contig
    mov eax, ebx
.report:
    mov [dt_result], eax
    mov dword [dt_done], 1
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; r15 = scratch, r14 = session -> eax debugger_load status
dt_load:
    lea rsi, [r15 + DT_REQ + RQ_LINK]
    lea rax, [r15 + DT_REQ + RQ_OBJS]
    mov [rsi + TC_LINK_REQ_OBJECTS], rax
    lea rax, [r15 + DT_REQ + RQ_SIZES]
    mov [rsi + TC_LINK_REQ_SIZES], rax
    mov dword [rsi + TC_LINK_REQ_COUNT], 1
    mov dword [rsi + TC_LINK_REQ_FLAGS], 0
    lea rax, [r15 + DT_LDBG]
    mov [rsi + TC_LINK_REQ_DEBUG], rax
    mov qword [rsi + TC_LINK_REQ_DEBUG_CAP], 16384
    lea rax, [r15 + DT_DIAG]
    mov [rsi + TC_LINK_REQ_DIAG], rax
    mov qword [rsi + TC_LINK_REQ_DIAG_CAP], 64
    lea rax, [r15 + DT_REQ + RQ_NDIAG]
    mov [rsi + TC_LINK_REQ_OUT_DIAGS], rax
    lea rax, [r15 + DT_REQ + RQ_DBGSIZE]
    mov [rsi + TC_LINK_REQ_OUT_DEBUG], rax
    mov qword [rsi + TC_LINK_REQ_OUT_ENTRY], 0
    mov [rsi + TC_LINK_REQ_WS], r15
    mov qword [rsi + TC_LINK_REQ_WS_CAP], TOOLCHAIN_WORKSPACE_BYTES
    mov qword [rsi + TC_LINK_REQ_IMAGE_CAP], 4096
    mov rdi, r14
    jmp debugger_load

; r15 = scratch, r14 = loaded session: resolve dbg_start, dbg_bp and
; dbg_after through the session's TCDB -> eax 0 or 1 when one is missing.
dt_symbols:
    push rbx
    push r12
    sub rsp, 8
    xor ebx, ebx
.next:
    cmp ebx, 3
    jae .ok
    mov rdi, [r14 + DBGS_DEBUG]
    mov rsi, [dt_names + rbx*8]
    movzx edx, byte [dt_name_lens + rbx]
    call toolchain_debug_lookup_name
    test rax, rax
    jz .missing
    mov rax, [rax + DBS_ADDR]
    mov [r15 + DT_REQ + RQ_START + rbx*8], rax
    inc ebx
    jmp .next
.ok:
    xor eax, eax
    jmp .out
.missing:
    mov eax, 1
.out:
    add rsp, 8
    pop r12
    pop rbx
    ret

section '.rodata'
; FASM-subset program (labels, mov, add, nop, ret; .text by default).
dt_src:
    db "dbg_start:", 10
    db "    mov rax, 5", 10
    db "    nop", 10
    db "dbg_bp:", 10
    db "    add rax, 7", 10
    db "dbg_after:", 10
    db "    nop", 10
    db "    ret", 10
dt_src_len = $ - dt_src
dt_name_start: db "dbg_start"
dt_name_start_len = $ - dt_name_start
dt_name_bp:    db "dbg_bp"
dt_name_bp_len = $ - dt_name_bp
dt_name_after: db "dbg_after"
dt_name_after_len = $ - dt_name_after
align 8
dt_names:     dq dt_name_start, dt_name_bp, dt_name_after
dt_name_lens: db dt_name_start_len, dt_name_bp_len, dt_name_after_len
dt_name:      db "debugger check", 0
msg_stop:     db "debugger stop ", 0

section '.bss' writeable align 8
dt_result: rd 1
dt_done:   rd 1
