; dijkstra_u32.asm - Dijkstra with indexed decrease-key heap over CSR.

format ELF64
use64

include 'dijkstra_u32.inc'
include '../containers/indexed_heap_u64.inc'

extrn indexed_heap_push
extrn indexed_heap_pop
extrn indexed_heap_decrease
extrn indexed_heap_count

public graph_csr_dijkstra

section '.text' executable

graph_csr_dijkstra:
    test rdi, rdi
    jz .bad
    mov rbx, rdi
    cmp qword [rbx + GD_V], 0
    je .bad
    cmp qword [rbx + GD_OFFSETS], 0
    je .bad
    cmp qword [rbx + GD_TARGETS], 0
    je .bad
    cmp qword [rbx + GD_WEIGHTS], 0
    je .bad
    cmp qword [rbx + GD_DIST], 0
    je .bad
    mov r8, [rbx + GD_HEAP]
    test r8, r8
    jz .bad
    cmp dword [r8 + IHEAP_U64_VALID], 1
    jne .bad
    mov r9, [rbx + GD_START]
    cmp r9, [rbx + GD_V]
    jae .bad
    mov r10, [rbx + GD_V]
    cmp [r8 + IHEAP_U64_N], r10
    jb .bad
    cmp [r8 + IHEAP_U64_CAP], r10
    jb .bad

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 56
    mov rbx, rdi
    mov r12, [rbx + GD_V]
    mov r13, [rbx + GD_DIST]
    mov r14, [rbx + GD_HEAP]
    mov rbp, 0                      ; settled count
    mov rax, [rbx + GD_OFFSETS]
    mov [rsp + 16], rax
    mov rax, [rbx + GD_TARGETS]
    mov [rsp + 24], rax
    mov rax, [rbx + GD_WEIGHTS]
    mov [rsp + 32], rax
    mov rax, [rbx + GD_PREV]
    mov [rsp + 40], rax
    mov rax, [rbx + GD_OFFSETS]
    mov rax, [rax + r12*8]
    mov [rsp + 48], rax             ; E

    ; dist = UINT64_MAX, prev = UINT32_MAX if present.
    mov rdi, r13
    mov rax, -1
    mov rcx, r12
    rep stosq
    mov rdi, [rsp + 40]
    test rdi, rdi
    jz .after_prev
    mov eax, 0xFFFFFFFF
    mov rcx, r12
    rep stosd
.after_prev:
    mov r15, [rbx + GD_START]
    mov qword [r13 + r15*8], 0
    mov rdi, r14
    xor esi, esi
    mov edx, r15d
    call indexed_heap_push
    test eax, eax
    jnz .bad_pop

.loop:
    mov rdi, r14
    lea rsi, [rsp]
    lea rdx, [rsp + 8]
    call indexed_heap_pop
    test eax, eax
    jnz .done
    mov r15d, [rsp + 8]
    mov rax, [rsp]
    cmp rax, [r13 + r15*8]
    jne .loop
    inc rbp

    mov r8, [rsp + 16]              ; offsets
    mov rax, [r8 + r15*8]
    mov r11, [r8 + r15*8 + 8]
    cmp rax, r11
    ja .bad_pop
    cmp r11, [rsp + 48]
    ja .bad_pop
    mov r9, [rsp + 24]              ; targets
    mov r10, [rsp + 32]             ; weights
    mov [rsp], rax                  ; current edge index
    mov [rsp + 8], r11              ; row end
.edge:
    mov rax, [rsp]
    cmp rax, [rsp + 8]
    jae .loop
    mov r9, [rsp + 24]
    mov r10, [rsp + 32]
    mov edx, [r9 + rax*4]
    cmp rdx, r12
    jae .bad_pop
    mov ecx, [r10 + rax*4]
    mov rsi, -1
    sub rsi, rcx                    ; UINT64_MAX - weight
    mov rdi, [r13 + r15*8]
    cmp rdi, rsi
    ja .edge_next
    add rdi, rcx                    ; candidate distance
    cmp rdi, [r13 + rdx*8]
    jae .edge_next
    mov [r13 + rdx*8], rdi
    mov rsi, [rsp + 40]
    test rsi, rsi
    jz .no_prev
    mov [rsi + rdx*4], r15d
.no_prev:
    mov rsi, [r14 + IHEAP_U64_POSITIONS]
    cmp dword [rsi + rdx*4], 0
    je .push_new
    mov rcx, rdx                    ; vertex
    mov rsi, [r13 + rcx*8]          ; key
    mov rdx, rcx                    ; value
    mov rdi, r14
    call indexed_heap_decrease
    jmp .update_done
.push_new:
    mov rcx, rdx
    mov rsi, [r13 + rcx*8]
    mov rdx, rcx
    mov rdi, r14
    call indexed_heap_push
.update_done:
    test eax, eax
    jnz .bad_pop
.edge_next:
    inc qword [rsp]
    jmp .edge

.done:
    mov rax, rbp
    jmp .out
.bad_pop:
    mov rax, -1
.out:
    add rsp, 56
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
