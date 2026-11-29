; Independent Kruskal minimum spanning forest tests.
format ELF64
use64
include '../lib/graph/mst_kruskal_u64.inc'
extrn graph_mst_kruskal

section '.text' executable
public _start
_start:
    cld
    lea rax, [rec]
    lea rcx, [edges]
    mov [rax + KM_EDGES], rcx
    mov qword [rax + KM_COUNT], 5
    mov qword [rax + KM_VERTICES], 4
    lea rcx, [parent]
    mov [rax + KM_PARENT], rcx
    lea rcx, [sizes]
    mov [rax + KM_SIZE], rcx
    lea rcx, [work]
    mov [rax + KM_WORK], rcx
    lea rcx, [selected]
    mov [rax + KM_OUT], rcx
    mov qword [rax + KM_OUT_CAP], 3

    lea rdi, [rec]
    call graph_mst_kruskal
    cmp rax, 3
    jne fail1
    cmp qword [rec + KM_SELECTED], 3
    jne fail1
    cmp qword [rec + KM_TOTAL], 6
    jne fail1
    ; Kruskal extracts ascending weights, so selections are 1, 2, 3.
    cmp qword [selected + 0*16 + KM_EDGE_WEIGHT], 1
    jne fail1
    cmp qword [selected + 1*16 + KM_EDGE_WEIGHT], 2
    jne fail1
    cmp qword [selected + 2*16 + KM_EDGE_WEIGHT], 3
    jne fail1

    ; Disconnected graph yields a spanning forest.
    lea rax, [rec]
    lea rcx, [disconnected]
    mov [rax + KM_EDGES], rcx
    mov qword [rax + KM_COUNT], 2
    mov qword [rax + KM_VERTICES], 4
    mov qword [rax + KM_OUT_CAP], 3
    lea rdi, [rec]
    call graph_mst_kruskal
    cmp rax, 2
    jne fail2
    cmp qword [rec + KM_TOTAL], 9
    jne fail2

    ; Invalid endpoint is an error.
    lea rax, [rec]
    lea rcx, [bad_edge]
    mov [rax + KM_EDGES], rcx
    mov qword [rax + KM_COUNT], 1
    mov qword [rax + KM_VERTICES], 2
    mov qword [rax + KM_OUT_CAP], 1
    lea rdi, [rec]
    call graph_mst_kruskal
    cmp rax, -1
    jne fail3

    ; Output capacity below vertices-1 is rejected.
    lea rax, [rec]
    lea rcx, [edges]
    mov [rax + KM_EDGES], rcx
    mov qword [rax + KM_COUNT], 5
    mov qword [rax + KM_VERTICES], 4
    mov qword [rax + KM_OUT_CAP], 2
    lea rdi, [rec]
    call graph_mst_kruskal
    cmp rax, -1
    jne fail4

    ; Null record is rejected.
    xor edi, edi
    call graph_mst_kruskal
    cmp rax, -1
    jne fail5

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
    jmp fail
fail5:
    mov eax, 5
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
edges:
    dd 0,1
    dq 1
    dd 1,2
    dq 2
    dd 0,2
    dq 5
    dd 2,3
    dq 3
    dd 1,3
    dq 6
disconnected:
    dd 0,1
    dq 4
    dd 2,3
    dq 5
bad_edge:
    dd 0,2
    dq 1

section '.bss' writeable align 64
rec:  rb KM_SIZE_CTX
parent: rd 4
sizes:  rd 4
work:   rb 80
selected: rb 48
