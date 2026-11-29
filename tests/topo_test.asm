; Independent topological-order and cycle-witness tests.

format ELF64
use64

include '../lib/graph/topo_u32.inc'
extrn topo_u32

WORKSPACE_SIZE = 2048

section '.text' executable
public _start
_start:
    cld

    ; Empty graph.
    xor edi, edi
    lea rsi, [off]
    lea rdx, [tgt]
    call run_topo
    test eax, eax
    jnz fail1

    ; Invalid edge target.
    xor edi, edi
    xor esi, esi
    xor ecx, ecx
    mov qword [off + 0], 0
    mov qword [off + 8], 1
    mov qword [off + 16], 1
    mov dword [tgt], 5
    mov edi, 2
    lea rsi, [off]
    lea rdx, [tgt]
    call run_topo
    cmp eax, TOPO_EINVAL
    jne fail2

    ; Non-monotone offsets.
    mov qword [off + 0], 0
    mov qword [off + 8], 2
    mov qword [off + 16], 1
    mov edi, 2
    lea rsi, [off]
    lea rdx, [tgt]
    call run_topo
    cmp eax, TOPO_EINVAL
    jne fail3

    ; Output capacity is mandatory.
    mov qword [off + 0], 0
    mov qword [off + 8], 1
    mov qword [off + 16], 1
    mov dword [tgt], 0
    mov qword [ctx + TOPO_V], 2
    lea rax, [off]
    mov [ctx + TOPO_OFF], rax
    lea rax, [tgt]
    mov [ctx + TOPO_TGT], rax
    lea rax, [order]
    mov [ctx + TOPO_ORDER], rax
    mov qword [ctx + TOPO_ORDER_CAP], 1
    lea rax, [work]
    mov [ctx + TOPO_WORK], rax
    mov qword [ctx + TOPO_WORKCAP], WORKSPACE_SIZE
    lea rax, [cycle]
    mov [ctx + TOPO_CYCLE], rax
    mov qword [ctx + TOPO_CYCLE_CAP], 2
    lea rdi, [ctx]
    call topo_u32
    cmp eax, TOPO_EINVAL
    jne fail4

    ; Random acyclic graphs and semantic order verification.
    mov rax, 0x6a09e667f3bcc909
    mov [seed], rax
    mov r15d, 300
.dag_random:
    call random_u64
    xor edx, edx
    mov ecx, 20
    div rcx
    inc rdx
    mov r12, rdx                  ; V
    xor r13, r13                  ; E

    ; Random permutation and inverse rank define a non-trivial DAG order.
    xor ebx, ebx
.perm_init:
    cmp rbx, r12
    jae .perm_shuffle
    mov [perm + rbx*4], ebx
    inc rbx
    jmp .perm_init
.perm_shuffle:
    xor ebx, ebx
.shuffle:
    cmp rbx, r12
    jae .rank_build
    call random_u64
    xor edx, edx
    mov rcx, rbx
    inc rcx
    div rcx
    mov eax, [perm + rbx*4]
    mov r8d, [perm + rdx*4]
    mov [perm + rbx*4], r8d
    mov [perm + rdx*4], eax
    inc rbx
    jmp .shuffle
.rank_build:
    xor ebx, ebx
.rank_loop:
    cmp rbx, r12
    jae .dag_edges_start
    mov eax, [perm + rbx*4]
    mov [rank + rax*4], ebx
    inc rbx
    jmp .rank_loop
.dag_edges_start:
    mov ebx, 45
.dag_edges:
    test ebx, ebx
    jz .dag_built
    call random_u64
    xor edx, edx
    mov ecx, 20
    div rcx
    mov r8, rdx                   ; u candidate
    call random_u64
    xor edx, edx
    mov ecx, 20
    div rcx
    mov r9, rdx                   ; v candidate
    cmp r8, r12
    jae .dag_next
    cmp r9, r12
    jae .dag_next
    cmp r8, r9
    je .dag_next
    mov eax, [rank + r8*4]
    mov edx, [rank + r9*4]
    cmp eax, edx
    jb .dag_add
    xchg r8, r9
.dag_add:
    lea r10, [edge_u]
    lea r11, [edge_v]
    mov [r10 + r13*4], r8d
    mov [r11 + r13*4], r9d
    inc r13
.dag_next:
    dec ebx
    jmp .dag_edges
.dag_built:
    lea rdi, [edge_u]
    lea rsi, [edge_v]
    mov rdx, r13
    mov rcx, r12
    lea r8, [off]
    lea r9, [tgt]
    call build_csr
    mov rdi, r12
    lea rsi, [off]
    lea rdx, [tgt]
    call run_topo
    test eax, eax
    jnz fail5
    mov rdi, r13
    call verify_dag
    test eax, eax
    jnz fail6
    dec r15
    jnz .dag_random

    ; Random cyclic graphs: a guaranteed chain plus a closing back edge.
    mov r15d, 200
.cycle_random:
    call random_u64
    xor edx, edx
    mov ecx, 20
    div rcx
    inc rdx
    mov r12, rdx                  ; V
    xor r13, r13                  ; E
    ; chain 0 -> 1 -> ... -> V-1
    xor ebx, ebx
.chain:
    mov rax, r12
    dec rax
    cmp rbx, rax
    jae .chain_done
    lea r10, [edge_u]
    lea r11, [edge_v]
    mov [r10 + r13*4], ebx
    mov eax, ebx
    inc eax
    mov [r11 + r13*4], eax
    inc r13
    inc rbx
    jmp .chain
.chain_done:
    ; closing edge V-1 -> 0
    lea r10, [edge_u]
    lea r11, [edge_v]
    mov eax, r12d
    dec eax
    mov [r10 + r13*4], eax
    mov dword [r11 + r13*4], 0
    inc r13
    ; extra forward edges
    mov ebx, 30
.extra:
    test ebx, ebx
    jz .cycle_built
    call random_u64
    xor edx, edx
    mov ecx, 20
    div rcx
    mov r8, rdx
    call random_u64
    xor edx, edx
    mov ecx, 20
    div rcx
    mov r9, rdx
    cmp r8, r12
    jae .extra_next
    cmp r9, r12
    jae .extra_next
    cmp r8, r9
    jae .extra_next
    lea r10, [edge_u]
    lea r11, [edge_v]
    mov [r10 + r13*4], r8d
    mov [r11 + r13*4], r9d
    inc r13
.extra_next:
    dec ebx
    jmp .extra
.cycle_built:
    lea rdi, [edge_u]
    lea rsi, [edge_v]
    mov rdx, r13
    mov rcx, r12
    lea r8, [off]
    lea r9, [tgt]
    call build_csr
    mov rdi, r12
    lea rsi, [off]
    lea rdx, [tgt]
    call run_topo
    cmp eax, TOPO_ECYCLE
    jne fail7
    mov rdi, r13
    call verify_cycle
    test eax, eax
    jnz fail8
    dec r15
    jnz .cycle_random

    xor edi, edi
    mov eax, 60
    syscall

fail1:  mov eax, 1
        jmp exit
fail2:  mov eax, 2
        jmp exit
fail3:  mov eax, 3
        jmp exit
fail4:  mov eax, 4
        jmp exit
fail5:  mov eax, 5
        jmp exit
fail6:  mov eax, 6
        jmp exit
fail7:  mov eax, 7
        jmp exit
fail8:  mov eax, 8
exit:
    mov edi, eax
    mov eax, 60
    syscall

; rdi=V, rsi=offsets, rdx=targets -> topo status.
run_topo:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov [ctx + TOPO_V], rdi
    mov [ctx + TOPO_OFF], rsi
    mov [ctx + TOPO_TGT], rdx
    lea rax, [order]
    mov [ctx + TOPO_ORDER], rax
    mov [ctx + TOPO_ORDER_CAP], rdi
    lea rax, [work]
    mov [ctx + TOPO_WORK], rax
    mov qword [ctx + TOPO_WORKCAP], WORKSPACE_SIZE
    lea rax, [cycle]
    mov [ctx + TOPO_CYCLE], rax
    mov [ctx + TOPO_CYCLE_CAP], rdi
    lea rdi, [ctx]
    call topo_u32
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Build CSR from edge_u/edge_v in r13 edges and r12 vertices.
; rdi=edge_u, rsi=edge_v, rdx=E, rcx=V, r8=off, r9=tgt.
build_csr:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbp, r8
    mov r10, r9
    ; zero offsets
    xor r11, r11
.zero:
    cmp r11, r15
    ja .zero_done
    mov qword [rbp + r11*8], 0
    inc r11
    jmp .zero
.zero_done:
    ; count out-degrees
    xor r11, r11
.count:
    cmp r11, r14
    jae .prefix
    mov eax, [r12 + r11*4]
    inc qword [rbp + rax*8 + 8]
    inc r11
    jmp .count
.prefix:
    mov r11, 1
.prefix_loop:
    cmp r11, r15
    ja .fill_init
    mov rax, [rbp + r11*8 - 8]
    add [rbp + r11*8], rax
    inc r11
    jmp .prefix_loop
.fill_init:
    xor r11, r11
.copy_off:
    cmp r11, r15
    jae .fill
    mov rax, [rbp + r11*8]
    mov [cur + r11*8], rax
    inc r11
    jmp .copy_off
.fill:
    xor r11, r11
.fill_loop:
    cmp r11, r14
    jae .done
    mov eax, [r12 + r11*4]
    mov rdx, [cur + rax*8]
    mov ebx, [r13 + r11*4]
    mov [r10 + rdx*4], ebx
    inc qword [cur + rax*8]
    inc r11
    jmp .fill_loop
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Verify order respects every edge and is a permutation.
verify_dag:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r13, rdi                  ; edge count
    mov r12, [ctx + TOPO_V]
    lea rbx, [order]
    lea rbp, [pos]
    xor rcx, rcx
.init_pos:
    cmp rcx, r12
    jae .fill_pos
    mov dword [rbp + rcx*4], -1
    inc rcx
    jmp .init_pos
.fill_pos:
    xor rcx, rcx
.pos_loop:
    cmp rcx, r12
    jae .edges
    mov eax, [rbx + rcx*4]
    cmp rax, r12
    jae .bad
    cmp dword [rbp + rax*4], -1
    jne .bad
    mov [rbp + rax*4], ecx
    inc rcx
    jmp .pos_loop
.edges:
    xor rcx, rcx
.edge_loop:
    cmp rcx, r13
    jae .ok
    mov eax, [edge_u + rcx*4]
    mov edx, [edge_v + rcx*4]
    mov r8d, [rbp + rax*4]
    mov r9d, [rbp + rdx*4]
    cmp r8d, r9d
    jae .bad
    inc rcx
    jmp .edge_loop
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; Verify every consecutive cycle pair is an edge.
verify_cycle:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r15, rdi                  ; edge count
    mov r12, [ctx + TOPO_CYCLE_LEN]
    test r12, r12
    jz .bad
    lea rbx, [cycle]
    xor r13, r13
.pair_loop:
    cmp r13, r12
    jae .ok
    mov eax, [rbx + r13*4]
    mov r14, r13
    inc r14
    cmp r14, r12
    jb .next_index
    xor r14, r14
.next_index:
    mov edx, [rbx + r14*4]
    ; find edge a -> b
    xor rcx, rcx
.search:
    cmp rcx, r15
    jae .bad
    mov esi, [edge_u + rcx*4]
    cmp esi, eax
    jne .search_next
    mov esi, [edge_v + rcx*4]
    cmp esi, edx
    je .pair_found
.search_next:
    inc rcx
    jmp .search
.pair_found:
    inc r13
    jmp .pair_loop
.ok:
    xor eax, eax
    jmp .out
.bad:
    mov eax, 1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; xorshift64 generator.
random_u64:
    mov rax, [seed]
    mov rdx, rax
    shl rdx, 13
    xor rax, rdx
    mov rdx, rax
    shr rdx, 7
    xor rax, rdx
    mov rdx, rax
    shl rdx, 17
    xor rax, rdx
    mov [seed], rax
    ret

section '.data' writeable
seed: dq 0

section '.bss' writeable align 16
ctx: rb TOPO_SIZE
order: rb 32*4
cycle: rb 32*4
pos: rb 32*4
work: rb WORKSPACE_SIZE
off: rb 33*8
tgt: rb 256*4
cur: rb 32*8
edge_u: rb 128*4
edge_v: rb 128*4
perm: rb 32*4
rank: rb 32*4
