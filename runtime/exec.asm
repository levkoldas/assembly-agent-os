; exec.asm - work-stealing task-graph executor (contract: exec.inc).
;
; Ownership:
;   exec_graphs[i], exec_graph_kind[i], EXG_INDEX: written by the
;       exec_prepare that claimed slot i (LOCK BTS on exec_graph_busy)
;       before its graph's start token is queued; exec_graphs[i] is read by
;       workers holding an EXREF of slot i, which exist only while that
;       graph has pending nodes; exec_graph_kind[i] by exec_owner_idle.
;   remaining[], EXG_PENDING, EXG_ERR, EXG_CELL_NEXT, EXG_CONT heads: LOCK
;       read-modify-write during a run (protocols in exec.inc).
;   CPU deques: bottom and slots written by the CPU's exec_worker only;
;       top by LOCK CMPXCHG from any worker.
;   exec_inject_*: exec_inject_lock (ticket).  exec_sleepers,
;       exec_spinning: LOCK operations.
; Workers are the only node runners, so participant scratch p = worker CPU
; id.  The injector holds only start tokens, at most one per table slot,
; so it never overflows.

format ELF64
use64

include 'defs.inc'
include 'runtime/wait.inc'
include 'platform/spinlock.inc'
include 'lib/containers/dag.inc'
include 'runtime/exec.inc'

extrn cpu_data
extrn cpu_count
extrn dag_reset
extrn wait_prepare
extrn wait_park
extrn wait_complete
extrn media_submit
extrn sched_started

public exec_prepare
public exec_add_external_dep
public exec_start
public exec_submit
public exec_run
public exec_run_serial
public exec_owner_idle
public exec_worker

EXREF_SHIFT = 32

section '.text' executable

; ------------------------------------------------------------ deque ops ---
; rdi = deque, rsi = EXREF -> eax 1 pushed | 0 full.  Owner only.
exq_push:
    mov rax, [rdi + EXQ_BOTTOM]
    mov rcx, [rdi + EXQ_TOP]
    mov rdx, rax
    sub rdx, rcx
    cmp rdx, EXQ_CAP
    jge .full
    mov ecx, eax
    and ecx, EXQ_CAP - 1
    mov [rdi + EXQ_SLOTS + rcx*8], rsi
    inc rax
    mov [rdi + EXQ_BOTTOM], rax     ; TSO: the slot store is visible first
    mov eax, 1
    ret
.full:
    xor eax, eax
    ret

; rdi = deque -> rax EXREF | -1.  Owner only.
exq_pop:
    mov rax, [rdi + EXQ_BOTTOM]
    dec rax
    mov rdx, rax
    xchg [rdi + EXQ_BOTTOM], rdx    ; store bottom, full barrier
    mov rcx, [rdi + EXQ_TOP]
    cmp rcx, rax
    jg .empty
    mov edx, eax
    and edx, EXQ_CAP - 1
    mov rdx, [rdi + EXQ_SLOTS + rdx*8]
    cmp rcx, rax
    jne .got                        ; more than one element: no race
    ; last element: the thieves' CMPXCHG decides it
    mov r8, rax
    mov rax, rcx
    lea r9, [rcx + 1]
    lock cmpxchg [rdi + EXQ_TOP], r9
    lea r9, [r8 + 1]
    mov [rdi + EXQ_BOTTOM], r9      ; bottom = top + 1 = old bottom (flags kept)
    jne .lost
.got:
    mov rax, rdx
    ret
.empty:
    inc rax
    mov [rdi + EXQ_BOTTOM], rax
.lost:
    mov rax, -1
    ret

; rdi = deque -> rax EXREF | -1 (empty or lost the race).  Any worker.
exq_steal:
    mov rcx, [rdi + EXQ_TOP]
    mov rdx, [rdi + EXQ_BOTTOM]     ; TSO: loaded after top
    cmp rcx, rdx
    jge .none
    mov eax, ecx
    and eax, EXQ_CAP - 1
    mov r8, [rdi + EXQ_SLOTS + rax*8]
    mov rax, rcx
    lea r9, [rcx + 1]
    lock cmpxchg [rdi + EXQ_TOP], r9
    jne .none
    mov rax, r8
    ret
.none:
    mov rax, -1
    ret

; ------------------------------------------------------------- injector ---
; rsi = EXREF: append (at most EXEC_GRAPHS entries are ever queued).
inject_put:
    ticket_lock exec_inject_lock
    mov ecx, [exec_inject_tail]
    mov [exec_inject_ring + rcx*8], rsi
    inc ecx
    and ecx, EXEC_GRAPHS - 1
    mov [exec_inject_tail], ecx
    lock inc dword [exec_inject_count]
    ticket_unlock exec_inject_lock
    ret

; -> rax EXREF | -1
inject_take:
    cmp dword [exec_inject_count], 0
    je .none
    ticket_lock exec_inject_lock
    cmp dword [exec_inject_count], 0
    je .unlock_none
    mov ecx, [exec_inject_head]
    mov rdx, [exec_inject_ring + rcx*8]
    inc ecx
    and ecx, EXEC_GRAPHS - 1
    mov [exec_inject_head], ecx
    lock dec dword [exec_inject_count]
    ticket_unlock exec_inject_lock
    mov rax, rdx
    ret
.unlock_none:
    ticket_unlock exec_inject_lock
.none:
    mov rax, -1
    ret

; ----------------------------------------------------------------- wake ---
; After queuing work: wake the lowest sleeping worker unless one spins.
wake_one:
    mfence                          ; the queued work before the loads below
    cmp dword [exec_spinning], 0
    jne .out
.retry:
    mov rax, [exec_sleepers]
    test rax, rax
    jz .out
    bsf rcx, rax
    lock btr [exec_sleepers], rcx
    jnc .retry                      ; another waker took it
    imul rcx, rcx, CPU_SIZE
    mov rdi, [cpu_data + rcx + CPU_EXEC_WAIT]
    xor esi, esi
    jmp wait_complete
.out:
    ret

; ------------------------------------------------------------ graph run ---
; rdi = graph -> eax 0 | EXEC_E_BUSY
exec_prepare:
    push rbx
    mov rbx, rdi
.claim:
    mov rax, [exec_graph_busy]
    not rax
    test rax, rax
    jz .busy
    bsf rcx, rax
    lock bts [exec_graph_busy], rcx
    jc .claim
    mov [exec_graphs + rcx*8], rbx
    mov eax, [rbx + EXG_OWNER_KIND]
    mov [exec_graph_kind + rcx*4], eax
    mov [rbx + EXG_INDEX], ecx
    mov qword [rbx + EXG_ERR], EXEC_OK
    mov dword [rbx + EXG_CELL_NEXT], 0
    mov dword [rbx + EXG_DONE], 0
    mov eax, [rbx + EXG_NNODES]
    mov [rbx + EXG_PENDING], rax
    mov rdi, [rbx + EXG_NODES]
    mov esi, [rbx + EXG_NNODES]
    mov rdx, [rbx + EXG_REMAINING]
    call dag_reset
    ; one start token on every root (released by the start token's worker)
    mov rdi, [rbx + EXG_NODES]
    mov rdx, [rbx + EXG_REMAINING]
    mov r8, [rbx + EXG_CONT]
    xor ecx, ecx
.node:
    cmp ecx, [rbx + EXG_NNODES]
    jae .done
    test r8, r8
    jz .roots
    mov qword [r8 + rcx*8], 0
.roots:
    mov eax, ecx
    shl rax, 5
    cmp dword [rdi + rax + DAG_NODE_NPRED], 0
    jne .next
    mov dword [rdx + rcx*4], 1
.next:
    inc ecx
    jmp .node
.done:
    xor eax, eax
    pop rbx
    ret
.busy:
    mov eax, EXEC_E_BUSY
    pop rbx
    ret

; rdi = src graph, esi = src node, rdx = dst graph, ecx = dst node
; -> eax 1 | 0 | EXEC_E_CELLS
exec_add_external_dep:
    mov eax, 1
    lock xadd [rdx + EXG_CELL_NEXT], eax
    cmp eax, [rdx + EXG_NCELLS]
    jae .cells
    shl rax, 4
    add rax, [rdx + EXG_CELLS]      ; the cell
    mov r8d, [rdx + EXG_INDEX]
    shl r8, EXREF_SHIFT
    mov r9d, ecx
    or r8, r9
    mov [rax + EXC_REF], r8
    mov r10, [rdx + EXG_REMAINING]
    lock inc dword [r10 + r9*4]     ; dst waits for one more retirement
    mov r11, [rdi + EXG_CONT]
    mov esi, esi
    lea r11, [r11 + rsi*8]          ; src continuation head
    mov r8, rax
.link:
    mov rax, [r11]
    bt rax, 63
    jc .retired
    mov [r8 + EXC_NEXT], rax
    lock cmpxchg [r11], r8
    jne .link
    mov eax, 1
    ret
.retired:
    lock dec dword [r10 + r9*4]     ; dst not started, or a running predecessor
                                    ; still holds it: no release here
    xor eax, eax
    ret
.cells:
    mov eax, EXEC_E_CELLS
    ret

; rdi = graph
exec_start:
    cmp dword [rdi + EXG_NNODES], 0
    je finish_graph
    sub rsp, 8
    mov esi, [rdi + EXG_INDEX]
    shl rsi, EXREF_SHIFT
    mov eax, EXEC_START
    or rsi, rax
    call inject_put
    call wake_one
    add rsp, 8
    ret

; rdi = graph -> eax 0 | EXEC_E_BUSY
exec_submit:
    push rbx
    mov rbx, rdi
    call exec_prepare
    test eax, eax
    jnz .out
    mov rdi, rbx
    call exec_start
    xor eax, eax
.out:
    pop rbx
    ret

; rdi = graph (EXO_WAIT) -> rax EXG_ERR.  In boot context (no scheduler on
; this CPU yet, so the caller cannot park) the graph runs serially.
exec_run:
    push rbx
    mov rbx, rdi
    call sched_started
    test eax, eax
    jz .serial
    mov rdi, [rbx + EXG_OWNER_REF]
    call wait_prepare               ; before submit: no lost completion
    mov rdi, rbx
    call exec_submit
    test eax, eax
    jnz .serial
    mov rdi, [rbx + EXG_OWNER_REF]
    mov rsi, WAIT_FOREVER
    call wait_park
    mov rax, [rbx + EXG_ERR]
    pop rbx
    ret
.serial:
    mov rdi, rbx
    pop rbx
    jmp exec_run_serial

; edi = EXO_* -> eax 1 when no graph of that owner kind holds a slot, else 0
exec_owner_idle:
    mov rdx, [exec_graph_busy]
.slot:
    test rdx, rdx
    jz .idle
    bsf rcx, rdx
    btr rdx, rcx
    cmp [exec_graph_kind + rcx*4], edi
    jne .slot
    xor eax, eax
    ret
.idle:
    mov eax, 1
    ret

; rdi = graph -> rax EXG_ERR
exec_run_serial:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov qword [rbx + EXG_ERR], EXEC_OK
    xor r12d, r12d
.node:
    cmp r12d, [rbx + EXG_NNODES]
    jae .done
    cmp qword [rbx + EXG_ERR], EXEC_OK
    jne .done
    mov rdi, rbx
    mov esi, r12d
    mov rdx, [rbx + EXG_SCRATCH]
    call qword [rbx + EXG_RUN]
    test eax, eax
    jz .next
    mov rdi, rbx
    mov esi, r12d
    mov edx, eax
    call record_error
.next:
    inc r12d
    jmp .node
.done:
    mov rax, [rbx + EXG_ERR]
    add rsp, 8
    pop r12
    pop rbx
    ret

; rdi = graph, esi = node, edx = status: EXG_ERR = min(EXG_ERR, node:status)
record_error:
    mov r8d, esi
    shl r8, 32
    or r8, rdx
.retry:
    mov rax, [rdi + EXG_ERR]
    cmp r8, rax
    jae .out
    lock cmpxchg [rdi + EXG_ERR], r8
    jne .retry
.out:
    ret

; rdi = graph whose last node retired (or an empty graph): free the slot,
; then complete the owner.  The record is the owner's after the slot frees.
finish_graph:
    sub rsp, 8
    mov eax, [rdi + EXG_OWNER_KIND]
    mov r8, [rdi + EXG_OWNER_REF]
    mov rsi, [rdi + EXG_ERR]
    mov ecx, [rdi + EXG_INDEX]
    lock btr [exec_graph_busy], rcx
    mov dword [rdi + EXG_DONE], 1   ; the record is the owner's from here
    mov rdi, r8
    add rsp, 8
    cmp eax, EXO_MEDIA
    je media_submit
    jmp wait_complete

; ------------------------------------------------------------- workers ---
; Release one ready node (internal; worker context): rdi = graph, esi =
; node.  r14 = bypass EXREF of the running release batch (-1 none): the
; first ready node becomes it, the rest go to this CPU's deque by priority
; (a full deque runs the node now).  r15b = 1 once anything was pushed.
release_node:
    mov eax, [rdi + EXG_INDEX]
    shl rax, EXREF_SHIFT
    mov ecx, esi
    or rax, rcx
    cmp r14, -1
    jne .push
    mov r14, rax
    ret
.push:
    push rbx
    mov rbx, rax
    shl rcx, 5
    add rcx, [rdi + EXG_NODES]
    mov rdi, [gs:CPU_SELF]
    add rdi, CPU_EXQ_BULK
    test word [rcx + DAG_NODE_FLAGS], DAG_F_FRAME_PRIO
    jz .queue
    sub rdi, CPU_EXQ_BULK - CPU_EXQ_FRAME
.queue:
    mov rsi, rbx
    call exq_push
    test eax, eax
    jz .inline
    mov r15b, 1
    pop rbx
    ret
.inline:
    mov rdi, rbx
    call run_ref
    pop rbx
    ret

; Retire node esi of graph rdi after it ran: release successors and
; external dependents, then the pending count.  -> rax bypass EXREF | -1.
complete_node:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12d, esi
    mov r14, -1
    xor r15d, r15d
    mov eax, r12d
    shl rax, 5
    add rax, [rbx + EXG_NODES]
    mov r13d, [rax + DAG_NODE_SUCC_OFF]
    mov eax, [rax + DAG_NODE_NSUCC]
    add eax, r13d                   ; end of the successor range
    push rax
    sub rsp, 8
.succ:
    cmp r13d, [rsp + 8]
    jae .cont
    mov rax, [rbx + EXG_SUCC]
    mov esi, [rax + r13*4]
    mov rax, [rbx + EXG_REMAINING]
    inc r13d
    lock dec dword [rax + rsi*4]
    jnz .succ
    mov rdi, rbx
    call release_node
    jmp .succ
.cont:
    add rsp, 16
    mov rax, [rbx + EXG_CONT]
    test rax, rax
    jz .retire
    mov rcx, EXEC_CONT_DONE
    xchg [rax + r12*8], rcx         ; seal: later registrations see retired
    mov r13, rcx
.cell:
    btr r13, 63
    test r13, r13
    jz .retire
    mov rax, [r13 + EXC_REF]
    mov r13, [r13 + EXC_NEXT]       ; read before the release frees the cell
    mov rcx, rax
    shr rcx, EXREF_SHIFT
    mov rdi, [exec_graphs + rcx*8]
    mov esi, eax
    mov rax, [rdi + EXG_REMAINING]
    lock dec dword [rax + rsi*4]
    jnz .cell
    call release_node
    jmp .cell
.retire:
    test r15b, r15b
    jz .pending
    call wake_one
.pending:
    lock dec qword [rbx + EXG_PENDING]
    jnz .out
    mov rdi, rbx
    call finish_graph
.out:
    mov rax, r14
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; Start token of graph rdi: release every root (index order, stopping at
; the last root, after which the graph may finish and be reused).
; -> rax bypass EXREF | -1
start_graph:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r14, -1
    xor r15d, r15d
    mov r13d, -1                    ; last root
    mov rdi, [rbx + EXG_NODES]
    xor ecx, ecx
.find:
    cmp ecx, [rbx + EXG_NNODES]
    jae .release
    mov eax, ecx
    shl rax, 5
    cmp dword [rdi + rax + DAG_NODE_NPRED], 0
    jne .find_next
    mov r13d, ecx
.find_next:
    inc ecx
    jmp .find
.release:
    cmp r13d, -1
    je .done                        ; no root: nothing to release
    xor r12d, r12d
.root:
    cmp r12d, r13d
    ja .done
    mov eax, r12d
    shl rax, 5
    add rax, [rbx + EXG_NODES]
    cmp dword [rax + DAG_NODE_NPRED], 0
    jne .root_next
    mov rax, [rbx + EXG_REMAINING]
    lock dec dword [rax + r12*4]    ; drop the start token
    jnz .root_next                  ; an external dependency still holds it
    mov rdi, rbx
    mov esi, r12d
    call release_node
.root_next:
    inc r12d
    jmp .root
.done:
    test r15b, r15b
    jz .out
    call wake_one
.out:
    mov rax, r14
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; rdi = EXREF: run it and every bypass node that follows.  Worker only.
run_ref:
    push rbx
    push r12
    push r13
.next:
    mov rax, rdi
    shr rax, EXREF_SHIFT
    mov rbx, [exec_graphs + rax*8]
    mov r12d, edi
    cmp r12d, EXEC_START
    jne .node
    mov rdi, rbx
    call start_graph
    jmp .chain
.node:
    cmp qword [rbx + EXG_ERR], EXEC_OK
    jne .retire                     ; failed graph: retire without running
    mov eax, [gs:CPU_ID]
    imul rax, [rbx + EXG_STRIDE]
    mov rdx, [rbx + EXG_SCRATCH]
    add rdx, rax
    mov rdi, rbx
    mov esi, r12d
    call qword [rbx + EXG_RUN]
    test eax, eax
    jz .retire
    mov rdi, rbx
    mov esi, r12d
    mov edx, eax
    call record_error
.retire:
    mov rdi, rbx
    mov esi, r12d
    call complete_node
.chain:
    cmp rax, -1
    je .out
    mov rdi, rax
    jmp .next
.out:
    pop r13
    pop r12
    pop rbx
    ret

; -> rax EXREF | -1: own frame deque, own bulk deque, injector.
find_local:
    mov rdi, [gs:CPU_SELF]
    add rdi, CPU_EXQ_FRAME
    call exq_pop
    cmp rax, -1
    jne .out
    mov rdi, [gs:CPU_SELF]
    add rdi, CPU_EXQ_BULK
    call exq_pop
    cmp rax, -1
    jne .out
    jmp inject_take
.out:
    ret

; One steal round from a random victim onward, frame deques of every other
; CPU before any bulk deque.  rbx = xorshift64 state (worker register).
; -> rax EXREF | -1
steal_round:
    push r12
    push r13
    push r14
    mov rax, rbx
    shl rax, 13
    xor rbx, rax
    mov rax, rbx
    shr rax, 7
    xor rbx, rax
    mov rax, rbx
    shl rax, 17
    xor rbx, rax
    mov rax, rbx
    xor edx, edx
    mov ecx, [cpu_count]
    div rcx
    mov r12d, edx                   ; first victim
    mov r14d, CPU_EXQ_FRAME
.pass:
    xor r13d, r13d                  ; victims tried
.victim:
    cmp r13d, [cpu_count]
    jae .pass_done
    mov eax, r12d
    add eax, r13d
    xor edx, edx
    div dword [cpu_count]
    inc r13d
    cmp edx, [gs:CPU_ID]
    je .victim
    imul rdi, rdx, CPU_SIZE
    add rdi, cpu_data
    add rdi, r14
    call exq_steal
    cmp rax, -1
    je .victim
    jmp .out
.pass_done:
    cmp r14d, CPU_EXQ_BULK
    je .none
    mov r14d, CPU_EXQ_BULK
    jmp .pass
.none:
    mov rax, -1
.out:
    pop r14
    pop r13
    pop r12
    ret

; Task entry: one pinned worker per CPU.  Never returns.
exec_worker:
    sub rsp, W_SIZE + 8
    mov [gs:CPU_EXEC_WAIT], rsp
    rdtsc
    shl rdx, 32
    or rax, rdx
    or rax, 1
    mov rbx, rax                    ; steal_round victim state
    mov r12d, [gs:CPU_ID]
.loop:
    call find_local
    cmp rax, -1
    jne .run
    lock inc dword [exec_spinning]
    mov r13d, EXEC_SPIN
.spin:
    call steal_round
    cmp rax, -1
    jne .spun
    call find_local
    cmp rax, -1
    jne .spun
    pause
    dec r13d
    jnz .spin
    lock dec dword [exec_spinning]
    ; sleep: publish the WAIT, then one more scan (exec.inc wake protocol)
    mov rdi, rsp
    call wait_prepare
    lock bts [exec_sleepers], r12
    call find_local
    cmp rax, -1
    jne .unsleep
    call steal_round
    cmp rax, -1
    jne .unsleep
    mov rdi, rsp
    mov rsi, WAIT_FOREVER
    call wait_park
    jmp .loop
.unsleep:
    lock btr [exec_sleepers], r12   ; clear: a waker that took it completed our WAIT
    jmp .run
.spun:
    lock dec dword [exec_spinning]
    jnz .run
    mov r13, rax
    call wake_one                   ; the last spinner found work: ramp up
    mov rax, r13
.run:
    mov rdi, rax
    call run_ref
    jmp .loop

section '.data' writeable align 64

exec_graph_busy:  dq 0
align 64
exec_sleepers:    dq 0
align 64
exec_spinning:    dd 0
align 64
exec_inject_lock: dq 0
exec_inject_head: dd 0
exec_inject_tail: dd 0
exec_inject_count: dd 0

section '.bss' writeable align 64

exec_graphs:      rq EXEC_GRAPHS
exec_graph_kind:  rd EXEC_GRAPHS        ; EXG_OWNER_KIND of slot i's graph
exec_inject_ring: rq EXEC_GRAPHS
