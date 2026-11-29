; media_task.asm - the background media job queue (contract: media_task.inc).
;
; Representation.  A FIFO run queue (singly linked through MJ_NEXT, head and
; tail pointers) and an unordered singly linked list of delayed jobs, both
; guarded by media_lock (platform/spinlock.inc ticket lock).  Every
; operation is O(1) except media_take's pass over the delayed list and the
; unlink of a DELAYED job in media_submit, which are O(d) for d delayed
; jobs: d is the number of active players (a handful), so a timer heap
; (lib/containers/heap_timer) would add an index per job for no gain.
; FIFO order with MJ_AGAIN requeueing at the tail is round-robin between
; jobs, so a long image decode split into steps and periodic audio refills
; share the owner fairly.
;
; Concurrency.  media_lock is held only for list updates; no call is made
; under it except time_now_ns (before it is taken) and wait_complete (after
; it is released).  Submitters run on any task; media_take and media_finish
; only on media_task.  A submitter seeing RUNNING sets RERUN under the lock,
; and media_finish reads the state under the same lock, so a submit that
; races the end of a step is never lost.  The owner's WAIT is completed
; after a submit queued a job; media_task prepares its WAIT before calling
; media_take (runtime/wait.inc protocol), so that wake is never lost.

format ELF64
use64

include 'defs.inc'
include 'platform/spinlock.inc'
include 'runtime/wait.inc'
include 'runtime/media_task.inc'

public media_init
public media_submit
public media_take
public media_finish

extrn wait_complete
extrn time_now_ns

section '.text' executable

; rdi = the owner task's WAIT.
media_init:
    mov [media_owner], rdi
    ret

; Append job rdi to the run queue (media_lock held).  Clobbers rax.
media_append:
    mov qword [rdi + MJ_NEXT], 0
    mov dword [rdi + MJ_STATE], MJS_QUEUED
    mov rax, [media_tail]
    test rax, rax
    jz .empty
    mov [rax + MJ_NEXT], rdi
    mov [media_tail], rdi
    ret
.empty:
    mov [media_head], rdi
    mov [media_tail], rdi
    ret

; rdi = job -> eax 0.
media_submit:
    push rbx
    mov rbx, rdi
    ticket_lock media_lock
    mov eax, [rbx + MJ_STATE]
    cmp eax, MJS_IDLE
    je .queue
    cmp eax, MJS_RUNNING
    je .rerun
    cmp eax, MJS_DELAYED
    jne .unlock                     ; QUEUED or RERUN already
    ; unlink from the delayed list
    lea rcx, [media_delayed]
.find:
    mov rax, [rcx]
    cmp rax, rbx
    je .unlink
    lea rcx, [rax + MJ_NEXT]
    jmp .find
.unlink:
    mov rax, [rbx + MJ_NEXT]
    mov [rcx], rax
.queue:
    mov rdi, rbx
    call media_append
    ticket_unlock media_lock
    mov rdi, [media_owner]
    xor esi, esi
    call wait_complete
    xor eax, eax
    pop rbx
    ret
.rerun:
    mov dword [rbx + MJ_STATE], MJS_RERUN
.unlock:
    ticket_unlock media_lock
    xor eax, eax
    pop rbx
    ret

; -> rax job (RUNNING) or 0 with rdx = earliest due or WAIT_FOREVER.
media_take:
    push rbx
    push r12
    sub rsp, 8
    call time_now_ns
    mov r12, rax
    ticket_lock media_lock
    ; release every delayed job that is due
    lea rcx, [media_delayed]
    mov rdx, WAIT_FOREVER
.scan:
    mov rbx, [rcx]
    test rbx, rbx
    jz .scanned
    mov rax, [rbx + MJ_DUE]
    cmp rax, r12
    jbe .due
    cmp rax, rdx
    jae .later
    mov rdx, rax
.later:
    lea rcx, [rbx + MJ_NEXT]
    jmp .scan
.due:
    mov rax, [rbx + MJ_NEXT]
    mov [rcx], rax                  ; unlink; rcx stays on the link
    mov rdi, rbx
    mov r8, rcx
    call media_append
    mov rcx, r8
    jmp .scan
.scanned:
    mov rax, [media_head]
    test rax, rax
    jz .none
    mov rcx, [rax + MJ_NEXT]
    mov [media_head], rcx
    test rcx, rcx
    jnz .took
    mov qword [media_tail], 0
.took:
    mov dword [rax + MJ_STATE], MJS_RUNNING
.none:
    ticket_unlock media_lock
    add rsp, 8
    pop r12
    pop rbx
    ret

; rdi = job, esi = MJ_DONE / MJ_AGAIN / MJ_LATER.
media_finish:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    xor r12d, r12d                  ; WAIT to complete
    ticket_lock media_lock
    cmp esi, MJ_DONE
    jne .not_done
    mov r12, [rbx + MJ_WAIT]
    mov r13, [rbx + MJ_RESULT]
.not_done:
    cmp dword [rbx + MJ_STATE], MJS_RERUN
    je .queue
    cmp esi, MJ_AGAIN
    je .queue
    cmp esi, MJ_LATER
    je .delay
    mov dword [rbx + MJ_STATE], MJS_IDLE
    jmp .unlock
.queue:
    mov rdi, rbx
    call media_append
    jmp .unlock
.delay:
    mov rax, [media_delayed]
    mov [rbx + MJ_NEXT], rax
    mov [media_delayed], rbx
    mov dword [rbx + MJ_STATE], MJS_DELAYED
.unlock:
    ticket_unlock media_lock
    test r12, r12
    jz .out
    mov rdi, r12
    mov rsi, r13
    call wait_complete
.out:
    pop r13
    pop r12
    pop rbx
    ret

section '.bss' writeable align 8
media_lock:     rq 1                ; ticket lock: every field below
media_head:     rq 1                ; run queue
media_tail:     rq 1
media_delayed:  rq 1                ; delayed jobs (MJ_LATER), unordered
media_owner:    rq 1                ; media_task's WAIT (set before it runs)
