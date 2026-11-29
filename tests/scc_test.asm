; Independent Kosaraju SCC tests.
format ELF64
use64
include '../lib/graph/scc_u32.inc'
extrn graph_csr_scc

section '.text' executable
public _start
_start:
    cld
    lea rax, [rec]
    lea rcx, [offsets]
    mov [rax + SCC_OFFSETS], rcx
    lea rcx, [targets]
    mov [rax + SCC_TARGETS], rcx
    lea rcx, [roffsets]
    mov [rax + SCC_ROFFSETS], rcx
    lea rcx, [rtargets]
    mov [rax + SCC_RTARGETS], rcx
    mov qword [rax + SCC_V], 5
    lea rcx, [visited]
    mov [rax + SCC_VISITED], rcx
    lea rcx, [order]
    mov [rax + SCC_ORDER], rcx
    lea rcx, [scc_stack]
    mov [rax + SCC_STACK], rcx
    lea rcx, [edges]
    mov [rax + SCC_EDGES], rcx
    lea rcx, [comp]
    mov [rax + SCC_COMP], rcx

    lea rdi, [rec]
    call graph_csr_scc
    cmp rax, 2
    jne fail1
    cmp dword [comp + 0*4], 0
    jne fail1
    cmp dword [comp + 1*4], 0
    jne fail1
    cmp dword [comp + 2*4], 0
    jne fail1
    cmp dword [comp + 3*4], 1
    jne fail1
    cmp dword [comp + 4*4], 1
    jne fail1

    ; Acyclic graph: one component per vertex.
    lea rax, [rec]
    lea rcx, [chain_offsets]
    mov [rax + SCC_OFFSETS], rcx
    lea rcx, [chain_targets]
    mov [rax + SCC_TARGETS], rcx
    lea rcx, [chain_roffsets]
    mov [rax + SCC_ROFFSETS], rcx
    lea rcx, [chain_rtargets]
    mov [rax + SCC_RTARGETS], rcx
    mov qword [rax + SCC_V], 3
    lea rdi, [rec]
    call graph_csr_scc
    cmp rax, 3
    jne fail2
    mov eax, [comp + 0*4]
    cmp eax, [comp + 1*4]
    je fail2
    mov eax, [comp + 1*4]
    cmp eax, [comp + 2*4]
    je fail2

    ; Invalid target is rejected.
    lea rax, [rec]
    lea rcx, [bad_offsets]
    mov [rax + SCC_OFFSETS], rcx
    lea rcx, [bad_targets]
    mov [rax + SCC_TARGETS], rcx
    lea rcx, [bad_roffsets]
    mov [rax + SCC_ROFFSETS], rcx
    lea rcx, [bad_rtargets]
    mov [rax + SCC_RTARGETS], rcx
    mov qword [rax + SCC_V], 2
    lea rdi, [rec]
    call graph_csr_scc
    cmp rax, -1
    jne fail3

    ; NULL record and missing work array.
    xor edi, edi
    call graph_csr_scc
    cmp rax, -1
    jne fail4
    lea rax, [rec]
    mov qword [rax + SCC_COMP], 0
    lea rdi, [rec]
    call graph_csr_scc
    cmp rax, -1
    jne fail4

    mov eax, 60
    xor edi, edi
    syscall

fail1:
    mov eax, 1
    jmp fail
fail2:
    mov eax, 2
    jmp fail
fail3:
    mov eax, 3
    jmp fail
fail4:
    mov eax, 4
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
offsets:       dq 0,1,2,4,5,6
targets:       dd 1,2,0,4,4,3
roffsets:      dq 0,1,2,3,4,6
rtargets:      dd 2,0,1,4,2,3
chain_offsets: dq 0,1,2,3
chain_targets: dd 1,2
chain_roffsets: dq 0,0,1,2
chain_rtargets: dd 0,1
bad_offsets:   dq 0,1
bad_targets:   dd 5
bad_roffsets:  dq 0,0
bad_rtargets:  dd 0

section '.bss' writeable align 64
rec:  rb SCC_SIZE
visited: rb 8
order:   rd 8
scc_stack:   rd 8
edges:   rq 8
comp:    rd 8
