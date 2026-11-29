; mst_kruskal_u64.asm - weight-ordered Kruskal with radix heap and union-find.

format ELF64
use64

include 'mst_kruskal_u64.inc'
include '../containers/union_find_u32.inc'
include '../containers/radix_heap_u64.inc'

extrn uf_u32_init
extrn uf_u32_union
extrn radix_heap_u64_init
extrn radix_heap_u64_push
extrn radix_heap_u64_pop

public graph_mst_kruskal

section '.text' executable

graph_mst_kruskal:
    test rdi, rdi
    jz .bad
    mov rbx, rdi
    cmp qword [rbx + KM_COUNT], 0
    je .bad
    cmp qword [rbx + KM_VERTICES], 0
    je .bad
    cmp qword [rbx + KM_EDGES], 0
    je .bad
    cmp qword [rbx + KM_PARENT], 0
    je .bad
    cmp qword [rbx + KM_SIZE], 0
    je .bad
    cmp qword [rbx + KM_WORK], 0
    je .bad
    mov rax, [rbx + KM_VERTICES]
    dec rax
    cmp [rbx + KM_OUT_CAP], rax
    jb .bad
    cmp qword [rbx + KM_OUT_CAP], 0
    je .out_ok
    cmp qword [rbx + KM_OUT], 0
    je .bad
.out_ok:

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 344
    mov rbx, rdi
    mov qword [rbx + KM_SELECTED], 0
    mov qword [rbx + KM_TOTAL], 0

    ; Union-find context at rsp+0.
    lea r12, [rsp]
    mov rax, [rbx + KM_VERTICES]
    mov [r12 + UF_U32_N], rax
    mov rax, [rbx + KM_PARENT]
    mov [r12 + UF_U32_PARENT], rax
    mov rax, [rbx + KM_SIZE]
    mov [r12 + UF_U32_SIZE], rax
    mov rdi, r12
    call uf_u32_init
    test eax, eax
    jnz .bad_pop

    ; Radix heap context at rsp+40.
    lea r13, [rsp + 40]
    mov rdi, r13
    mov rsi, [rbx + KM_WORK]
    mov rdx, [rbx + KM_COUNT]
    call radix_heap_u64_init
    test eax, eax
    jnz .bad_pop

    ; Push every edge by weight.
    xor r14d, r14d
.push:
    cmp r14, [rbx + KM_COUNT]
    jae .merge_loop
    mov rax, r14
    shl rax, 4
    add rax, [rbx + KM_EDGES]
    mov rsi, [rax + KM_EDGE_WEIGHT]
    mov rdi, r13
    mov edx, r14d
    call radix_heap_u64_push
    test eax, eax
    jnz .bad_pop
    inc r14
    jmp .push

.merge_loop:
    xor r14d, r14d                  ; selected
.merge:
    mov rax, [rbx + KM_VERTICES]
    dec rax
    cmp r14, rax
    jae .done
    mov rdi, r13
    lea rsi, [rsp + 336]
    call radix_heap_u64_pop
    test eax, eax
    jz .done
    mov eax, [rsp + 336]
    shl rax, 4
    add rax, [rbx + KM_EDGES]
    mov r15, rax                    ; edge pointer
    mov rdi, r12
    mov esi, [r15 + KM_EDGE_U]
    mov edx, [r15 + KM_EDGE_V]
    call uf_u32_union
    cmp eax, 1
    je .merge
    test eax, eax
    jnz .bad_pop
    ; Copy selected edge and accumulate weight.
    mov rax, [rbx + KM_OUT]
    mov rcx, r14
    shl rcx, 4
    lea rbp, [rax + rcx]
    mov eax, [r15 + KM_EDGE_U]
    mov [rbp + KM_EDGE_U], eax
    mov eax, [r15 + KM_EDGE_V]
    mov [rbp + KM_EDGE_V], eax
    mov rax, [r15 + KM_EDGE_WEIGHT]
    mov [rbp + KM_EDGE_WEIGHT], rax
    add [rbx + KM_TOTAL], rax
    jc .bad_pop
    inc r14
    jmp .merge

.done:
    mov [rbx + KM_SELECTED], r14
    mov dword [rbx + KM_VALID], 1
    mov rax, r14
    jmp .out
.bad_pop:
    mov rax, -1
.out:
    add rsp, 344
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov rax, -1
    ret
