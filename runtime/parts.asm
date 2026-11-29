; parts.asm - run a planned library operation (lib/base/parts.inc) on the
; executor: one graph of PT_PARTS independent nodes per phase, then the
; library's merge on the caller, repeated while merge returns PARTS_MORE.
;
; Record layout and contract: runtime/parts.inc.

format ELF64
use64

include 'runtime/exec.inc'
include 'lib/containers/dag.inc'
include 'lib/base/parts.inc'
include 'runtime/wait.inc'
include 'runtime/parts.inc'

extrn exec_run

public parts_run
public parts_node


section '.text' executable
parts_run:
    push rbx
    push r12
    push r13
    mov rbx, rdi
.phase:
    mov r12, [rbx + PR_CTX]
    mov r13d, [r12 + PT_PARTS]
    cmp r13d, [rbx + PR_MAX]
    ja .cap
    mov rax, [r12 + PT_PART_WORK]
    cmp rax, [rbx + PR_STRIDE]
    ja .cap
    ; r13d independent nodes, no edges
    mov rdi, [rbx + PR_NODES]
    mov ecx, r13d
    shl ecx, 2                      ; DAG_NODE_SIZE / 8 qwords per node
    xor eax, eax
    rep stosq
    lea rdi, [rbx + PR_GRAPH]
    mov rax, [rbx + PR_NODES]
    mov [rdi + EXG_NODES], rax
    mov [rdi + EXG_SUCC], rax       ; no successors are read
    mov rax, [rbx + PR_REMAIN]
    mov [rdi + EXG_REMAINING], rax
    mov [rdi + EXG_NNODES], r13d
    mov qword [rdi + EXG_SCRATCH], 0
    mov qword [rdi + EXG_STRIDE], 0
    mov qword [rdi + EXG_RUN], parts_node
    mov [rdi + EXG_CTX], rbx
    mov dword [rdi + EXG_OWNER_KIND], EXO_WAIT
    lea rax, [rbx + PR_WAIT]
    mov [rdi + EXG_OWNER_REF], rax
    mov qword [rdi + EXG_CONT], 0
    mov qword [rdi + EXG_CELLS], 0
    mov dword [rdi + EXG_NCELLS], 0
    call exec_run
    cmp rax, EXEC_OK
    jne .part_failed
    mov rdi, r12
    call qword [rbx + PR_MERGE]
    cmp eax, PARTS_MORE
    je .phase
    jmp .out
.part_failed:
    mov eax, eax                    ; the lowest failing part's status
    jmp .out
.cap:
    mov eax, PARTS_E_CAP
.out:
    pop r13
    pop r12
    pop rbx
    ret

; Node runner (runtime/exec.inc): rdi = graph, esi = part.
parts_node:
    mov rax, [rdi + EXG_CTX]
    mov edx, esi
    imul rdx, [rax + PR_STRIDE]
    add rdx, [rax + PR_WORK]
    mov rdi, [rax + PR_CTX]
    jmp qword [rax + PR_PART]
