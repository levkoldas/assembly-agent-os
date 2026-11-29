; astar_u32.asm - A* shortest paths over immutable CSR with u32 weights.
;
; The heuristic is a caller-owned u32 array h[V] that must be consistent.
; Every relaxed edge is checked against h(u) <= w(u,v) + h(v); a violation
; returns status 4 rather than a path that may not be shortest. The frontier
; is an indexed binary heap with decrease-key, ordered by (f, node) for
; deterministic ties, so every vertex is present at most once and V heap
; slots suffice.

format ELF64
use64

include 'astar_u32.inc'

public astar_u32

section '.text' executable

; Frame slots; rbp addresses the frame so the internal heap helpers can use
; it after a call pushes their return address.
SQ_GRAPH   = 0
SQ_WORK    = 8
SQ_V       = 16
SQ_START   = 24
SQ_GOAL    = 32
SQ_OUT     = 40
SQ_CAP     = 48
SQ_OFF     = 56
SQ_TARGET  = 64
SQ_WEIGHT  = 72
SQ_HEUR    = 80
SQ_DIST    = 96
SQ_PARENT  = 104
SQ_CLOSED  = 112
SQ_HKEYS   = 120
SQ_HNODES  = 128
SQ_HPOS    = 136
SQ_HCOUNT  = 144
SQ_EDGE    = 152
SQ_ROWEND  = 160
SQ_GU      = 168
SQ_HU      = 176
SQ_GC      = 184
SQ_W       = 192
SQ_HV      = 200
SQ_F       = 208
SQ_PATHLEN = 216
SQ_NODE    = 224
SQ_VN      = 232
SQ_FRAME   = 248

astar_u32:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, SQ_FRAME
    mov rbp, rsp

    mov [rbp + SQ_GRAPH], rdi
    mov [rbp + SQ_WORK], rcx
    mov esi, esi
    mov [rbp + SQ_START], rsi
    mov edx, edx
    mov [rbp + SQ_GOAL], rdx
    mov [rbp + SQ_OUT], r8
    mov [rbp + SQ_CAP], r9

    ; Graph record validation.
    test rdi, rdi
    jz .invalid
    test rcx, rcx
    jz .invalid
    mov rax, [rdi + ASG_V]
    test rax, rax
    jz .invalid
    mov r8d, 0xFFFFFFFF
    cmp rax, r8
    ja .invalid
    mov [rbp + SQ_V], rax
    mov r8, [rdi + ASG_OFFSETS]
    test r8, r8
    jz .invalid
    mov [rbp + SQ_OFF], r8
    mov r8, [rdi + ASG_TARGETS]
    test r8, r8
    jz .invalid
    mov [rbp + SQ_TARGET], r8
    mov r8, [rdi + ASG_WEIGHTS]
    test r8, r8
    jz .invalid
    mov [rbp + SQ_WEIGHT], r8
    mov r8, [rdi + ASG_HEUR]
    test r8, r8
    jz .invalid
    mov [rbp + SQ_HEUR], r8

    mov rsi, [rbp + SQ_START]
    cmp rsi, [rbp + SQ_V]
    jae .invalid
    mov rdx, [rbp + SQ_GOAL]
    cmp rdx, [rbp + SQ_V]
    jae .invalid

    ; Work record validation.
    mov rcx, [rbp + SQ_WORK]
    mov r8, [rcx + ASW_DIST]
    test r8, r8
    jz .invalid
    mov [rbp + SQ_DIST], r8
    mov r8, [rcx + ASW_PARENT]
    test r8, r8
    jz .invalid
    mov [rbp + SQ_PARENT], r8
    mov r8, [rcx + ASW_CLOSED]
    test r8, r8
    jz .invalid
    mov [rbp + SQ_CLOSED], r8
    mov r8, [rcx + ASW_KEYS]
    test r8, r8
    jz .invalid
    mov [rbp + SQ_HKEYS], r8
    mov r8, [rcx + ASW_NODES]
    test r8, r8
    jz .invalid
    mov [rbp + SQ_HNODES], r8
    mov r8, [rcx + ASW_POS]
    test r8, r8
    jz .invalid
    mov [rbp + SQ_HPOS], r8

    mov r8, [rbp + SQ_CAP]
    test r8, r8
    jz .path_ok
    cmp qword [rbp + SQ_OUT], 0
    je .invalid
.path_ok:
    mov r8, [rbp + SQ_OFF]
    cmp qword [r8], 0
    jne .invalid

    mov r12, [rbp + SQ_DIST]
    mov r13, [rbp + SQ_PARENT]
    mov r14, [rbp + SQ_HKEYS]
    mov r15, [rbp + SQ_HNODES]
    mov rbx, [rbp + SQ_HPOS]

    mov rax, [rbp + SQ_WORK]
    inc qword [rax + ASW_GEN]
    mov qword [rax + ASW_PATH_LEN], 0
    mov qword [rbp + SQ_HCOUNT], 0

    ; Reset dist, parent, closed, and heap positions.
    mov rdi, r12
    mov rax, -1
    mov rcx, [rbp + SQ_V]
    rep stosq
    mov rdi, r13
    mov eax, 0xFFFFFFFF
    mov rcx, [rbp + SQ_V]
    rep stosd
    mov rdi, [rbp + SQ_CLOSED]
    xor eax, eax
    mov rcx, [rbp + SQ_V]
    rep stosb
    mov rdi, rbx
    xor eax, eax
    mov rcx, [rbp + SQ_V]
    rep stosd

    mov rdx, [rbp + SQ_START]
    mov qword [r12 + rdx*8], 0
    mov dword [r13 + rdx*4], 0xFFFFFFFF
    mov r8, [rbp + SQ_HEUR]
    mov eax, [r8 + rdx*4]
    mov edx, [rbp + SQ_START]
    call .heap_push
    test eax, eax
    jnz .overflow

.main_loop:
    call .heap_pop
    test r8d, r8d
    jnz .no_path
    mov [rbp + SQ_NODE], rdx
    mov r8, [rbp + SQ_CLOSED]
    cmp byte [r8 + rdx], 0
    jne .main_loop
    mov byte [r8 + rdx], 1
    cmp rdx, [rbp + SQ_GOAL]
    je .found

    mov r8, [rbp + SQ_HEUR]
    mov eax, [r8 + rdx*4]
    mov [rbp + SQ_HU], rax

    mov rdx, [rbp + SQ_NODE]
    mov rax, [r12 + rdx*8]
    mov [rbp + SQ_GU], rax
    mov r8, [rbp + SQ_OFF]
    mov rcx, [r8 + rdx*8]
    mov r9, [r8 + rdx*8 + 8]
    cmp r9, rcx
    jb .invalid
    mov r10, [rbp + SQ_V]
    mov r11, [r8 + r10*8]
    cmp r9, r11
    ja .invalid
    mov [rbp + SQ_EDGE], rcx
    mov [rbp + SQ_ROWEND], r9

.edge_loop:
    mov rax, [rbp + SQ_EDGE]
    cmp rax, [rbp + SQ_ROWEND]
    jae .main_loop
    mov r8, [rbp + SQ_TARGET]
    mov edx, [r8 + rax*4]
    cmp rdx, [rbp + SQ_V]
    jae .invalid
    mov [rbp + SQ_VN], rdx
    mov r8, [rbp + SQ_WEIGHT]
    mov ecx, [r8 + rax*4]
    mov [rbp + SQ_W], rcx
    mov rax, [rbp + SQ_GU]
    add rax, rcx
    jc .overflow
    mov [rbp + SQ_GC], rax

    mov r8, [rbp + SQ_HEUR]
    mov eax, [r8 + rdx*4]
    mov [rbp + SQ_HV], rax
    mov rcx, [rbp + SQ_HU]
    mov r8, [rbp + SQ_W]
    add r8, rax
    cmp rcx, r8
    ja .inconsistent
    mov rax, [rbp + SQ_GC]
    add rax, [rbp + SQ_HV]
    jc .overflow
    mov [rbp + SQ_F], rax

    mov rdx, [rbp + SQ_VN]
    mov rax, [r12 + rdx*8]
    mov r8, [rbp + SQ_GC]
    cmp r8, rax
    jae .edge_next
    mov rax, [rbp + SQ_CLOSED]
    cmp byte [rax + rdx], 0
    jne .inconsistent
    mov [r12 + rdx*8], r8
    mov r9, [rbp + SQ_NODE]
    mov [r13 + rdx*4], r9d
    mov eax, [rbx + rdx*4]
    test eax, eax
    jz .push_v
    mov rax, [rbp + SQ_F]
    call .heap_decrease
    jmp .edge_next
.push_v:
    mov rax, [rbp + SQ_F]
    call .heap_push
    test eax, eax
    jnz .overflow

.edge_next:
    inc qword [rbp + SQ_EDGE]
    jmp .edge_loop

.found:
    ; Walk parent links to measure the path, then fill forward order by
    ; walking the chain a second time from the goal.
    mov rdx, [rbp + SQ_GOAL]
    xor ecx, ecx
.len_loop:
    inc rcx
    cmp rdx, [rbp + SQ_START]
    je .len_done
    mov eax, [r13 + rdx*4]
    cmp eax, 0xFFFFFFFF
    je .invalid
    mov edx, eax
    cmp rcx, [rbp + SQ_V]
    jbe .len_loop
    jmp .invalid
.len_done:
    mov rax, [rbp + SQ_WORK]
    mov [rax + ASW_PATH_LEN], rcx
    cmp rcx, [rbp + SQ_CAP]
    ja .truncated

    mov rdx, [rbp + SQ_GOAL]
    mov r9, rcx
    dec r9
    mov r8, [rbp + SQ_OUT]
.full_loop:
    mov [r8 + r9*4], edx
    test r9, r9
    jz .ok
    mov edx, [r13 + rdx*4]
    dec r9
    jmp .full_loop

.truncated:
    mov rdx, [rbp + SQ_GOAL]
    mov r9, rcx
    dec r9
    mov r10, [rbp + SQ_OUT]
.trunc_loop:
    cmp r9, [rbp + SQ_CAP]
    jae .trunc_skip
    mov [r10 + r9*4], edx
.trunc_skip:
    test r9, r9
    jz .trunc_done
    mov edx, [r13 + rdx*4]
    dec r9
    jmp .trunc_loop
.trunc_done:
    mov eax, 2
    jmp .out

.ok:
    xor eax, eax
    jmp .out
.no_path:
    mov rax, [rbp + SQ_WORK]
    mov qword [rax + ASW_PATH_LEN], 0
    mov eax, 3
    jmp .out
.invalid:
    mov eax, 1
    jmp .out
.overflow:
.inconsistent:
    mov eax, 4
    jmp .out
.out:
    add rsp, SQ_FRAME
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; ---- internal indexed min-heap -------------------------------------------
; Ordering is (key, node), ascending. r12/r13 are unused here; r14 keys,
; r15 nodes, rbx positions, count in [rbp+SQ_HCOUNT], capacity V.

; .heap_push(rax=key, edx=node) -> eax 0 ok, 1 full.
.heap_push:
    mov rcx, [rbp + SQ_HCOUNT]
    cmp rcx, [rbp + SQ_V]
    jae .hpush_full
    mov [r14 + rcx*8], rax
    mov [r15 + rcx*4], edx
    mov r8d, ecx
    inc r8d
    mov [rbx + rdx*4], r8d
    inc rcx
    mov [rbp + SQ_HCOUNT], rcx
    dec rcx
    jmp .sift_up
.hpush_full:
    mov eax, 1
    ret

; .heap_decrease(rax=key, edx=node) -> eax 0.
.heap_decrease:
    mov ecx, [rbx + rdx*4]
    test ecx, ecx
    jz .sift_done
    dec ecx
    mov [r14 + rcx*8], rax
    jmp .sift_up

.sift_up:
    test rcx, rcx
    jz .sift_done
    lea r8, [rcx - 1]
    shr r8, 1
    mov rax, [r14 + rcx*8]
    mov r9d, [r15 + rcx*4]
    mov r10, [r14 + r8*8]
    mov r11d, [r15 + r8*4]
    cmp rax, r10
    jb .sift_swap
    ja .sift_done
    cmp r9d, r11d
    jae .sift_done
.sift_swap:
    mov [r14 + r8*8], rax
    mov [r14 + rcx*8], r10
    mov [r15 + r8*4], r9d
    mov [r15 + rcx*4], r11d
    mov eax, r8d
    inc eax
    mov [rbx + r9*4], eax
    mov eax, ecx
    inc eax
    mov [rbx + r11*4], eax
    mov rcx, r8
    jmp .sift_up
.sift_done:
    xor eax, eax
    ret

; .heap_pop -> rax key, edx node, r8d 0 ok / 1 empty.
.heap_pop:
    mov rcx, [rbp + SQ_HCOUNT]
    test rcx, rcx
    jz .hpop_empty
    mov r10, [r14]
    mov r11d, [r15]
    mov dword [rbx + r11*4], 0
    dec rcx
    mov [rbp + SQ_HCOUNT], rcx
    jz .hpop_done
    mov rax, [r14 + rcx*8]
    mov edx, [r15 + rcx*4]
    mov [r14], rax
    mov [r15], edx
    mov dword [rbx + rdx*4], 1
    xor r8, r8
.hpop_down:
    lea r9, [r8 + r8 + 1]
    cmp r9, [rbp + SQ_HCOUNT]
    jae .hpop_done
    lea rax, [r9 + 1]
    cmp rax, [rbp + SQ_HCOUNT]
    jae .hpop_best
    mov rcx, [r14 + rax*8]
    mov esi, [r15 + rax*4]
    cmp rcx, [r14 + r9*8]
    jb .hpop_right
    ja .hpop_best
    cmp esi, [r15 + r9*4]
    jae .hpop_best
.hpop_right:
    mov r9, rax
.hpop_best:
    mov rcx, [r14 + r9*8]
    mov esi, [r15 + r9*4]
    mov rdi, [r14 + r8*8]
    mov edx, [r15 + r8*4]
    cmp rcx, rdi
    jb .hpop_swap
    ja .hpop_done
    cmp esi, edx
    jae .hpop_done
.hpop_swap:
    mov [r14 + r8*8], rcx
    mov [r14 + r9*8], rdi
    mov [r15 + r8*4], esi
    mov [r15 + r9*4], edx
    mov eax, r8d
    inc eax
    mov [rbx + rsi*4], eax
    mov eax, r9d
    inc eax
    mov [rbx + rdx*4], eax
    mov r8, r9
    jmp .hpop_down
.hpop_done:
    mov rax, r10
    mov edx, r11d
    xor r8d, r8d
    ret
.hpop_empty:
    mov r8d, 1
    ret
