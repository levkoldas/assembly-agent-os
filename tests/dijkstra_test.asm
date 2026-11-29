; Independent Dijkstra tests over CSR.
format ELF64
use64
include '../lib/graph/dijkstra_u32.inc'
include '../lib/containers/indexed_heap_u64.inc'
extrn graph_csr_dijkstra
extrn indexed_heap_init

section '.text' executable
public _start
_start:
    cld
    ; Heap workspace.
    lea rax, [dijk_heap]
    mov qword [rax + IHEAP_U64_CAP], 6
    mov qword [rax + IHEAP_U64_N], 6
    lea rcx, [dijk_heap_keys]
    mov [rax + IHEAP_U64_KEYS], rcx
    lea rcx, [dijk_heap_values]
    mov [rax + IHEAP_U64_VALUES], rcx
    lea rcx, [dijk_heap_positions]
    mov [rax + IHEAP_U64_POSITIONS], rcx
    lea rdi, [dijk_heap]
    call indexed_heap_init
    test eax, eax
    jnz fail1

    lea rax, [rec]
    lea rcx, [offsets]
    mov [rax + GD_OFFSETS], rcx
    lea rcx, [targets]
    mov [rax + GD_TARGETS], rcx
    lea rcx, [weights]
    mov [rax + GD_WEIGHTS], rcx
    mov qword [rax + GD_V], 6
    mov qword [rax + GD_START], 0
    lea rcx, [dist]
    mov [rax + GD_DIST], rcx
    lea rcx, [prev]
    mov [rax + GD_PREV], rcx
    lea rcx, [dijk_heap]
    mov [rax + GD_HEAP], rcx

    lea rdi, [rec]
    call graph_csr_dijkstra
    cmp rax, 4
    jne fail1
    cmp qword [dist + 0*8], 0
    jne fail1
    cmp qword [dist + 1*8], 2
    jne fail1
    cmp qword [dist + 2*8], 3
    jne fail1
    cmp qword [dist + 3*8], 6
    jne fail1
    cmp qword [dist + 4*8], -1
    jne fail1
    cmp qword [dist + 5*8], -1
    jne fail1
    cmp dword [prev + 1*4], 0
    jne fail1
    cmp dword [prev + 2*4], 1
    jne fail1
    cmp dword [prev + 3*4], 2
    jne fail1
    cmp dword [prev + 4*4], 0xFFFFFFFF
    jne fail1

    ; Restart from 4 reaches only 4 and 5.
    lea rax, [dijk_heap]
    lea rdi, [dijk_heap]
    call indexed_heap_init
    test eax, eax
    jnz fail2
    lea rax, [rec]
    mov qword [rax + GD_START], 4
    lea rdi, [rec]
    call graph_csr_dijkstra
    cmp rax, 2
    jne fail2
    cmp qword [dist + 4*8], 0
    jne fail2
    cmp qword [dist + 5*8], 4
    jne fail2
    cmp qword [dist + 0*8], -1
    jne fail2

    ; Invalid target is an error.
    lea rax, [rec]
    lea rcx, [bad_offsets]
    mov [rax + GD_OFFSETS], rcx
    lea rcx, [bad_targets]
    mov [rax + GD_TARGETS], rcx
    mov qword [rax + GD_V], 2
    mov qword [rax + GD_START], 0
    lea rdi, [dijk_heap]
    call indexed_heap_init
    test eax, eax
    jnz fail3
    lea rdi, [rec]
    call graph_csr_dijkstra
    cmp rax, -1
    jne fail3

    ; Null record and out-of-range start.
    xor edi, edi
    call graph_csr_dijkstra
    cmp rax, -1
    jne fail4
    lea rax, [rec]
    lea rcx, [offsets]
    mov [rax + GD_OFFSETS], rcx
    lea rcx, [targets]
    mov [rax + GD_TARGETS], rcx
    mov qword [rax + GD_V], 6
    mov qword [rax + GD_START], 6
    lea rdi, [rec]
    call graph_csr_dijkstra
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
offsets:     dq 0,2,3,4,4,5,5
targets:     dd 1,2,2,3,5
weights:     dd 2,5,1,3,4
bad_offsets: dq 0,1
bad_targets: dd 5

section '.bss' writeable align 64
rec:  rb GD_SIZE
dijk_heap: rb IHEAP_U64_SIZE
dijk_heap_keys: rq 6
dijk_heap_values: rd 6
dijk_heap_positions: rd 6
dist: rq 6
prev: rd 6
