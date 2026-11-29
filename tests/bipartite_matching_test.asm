; Independent maximum bipartite matching tests.
format ELF64
use64
include '../lib/graph/bipartite_matching.inc'
extrn graph_bipartite_matching

section '.text' executable
public _start
_start:
    cld
    lea rax, [rec]
    lea rcx, [offsets]
    mov [rax + BM_OFFSETS], rcx
    lea rcx, [targets]
    mov [rax + BM_TARGETS], rcx
    mov qword [rax + BM_LEFT], 3
    mov qword [rax + BM_RIGHT], 3
    lea rcx, [match_l]
    mov [rax + BM_MATCH_L], rcx
    lea rcx, [match_r]
    mov [rax + BM_MATCH_R], rcx
    lea rcx, [dist]
    mov [rax + BM_DIST], rcx
    lea rcx, [queue]
    mov [rax + BM_QUEUE], rcx
    lea rcx, [stack_u]
    mov [rax + BM_STACK_U], rcx
    lea rcx, [stack_e]
    mov [rax + BM_STACK_E], rcx
    lea rcx, [stack_v]
    mov [rax + BM_STACK_V], rcx

    lea rdi, [rec]
    call graph_bipartite_matching
    cmp rax, 3
    jne fail1
    cmp qword [rec + BM_MATCHED], 3
    jne fail1
    cmp dword [rec + BM_VALID], 1
    jne fail1
    ; Every reported edge exists in the CSR exactly.
    xor r12d, r12d
.lcheck:
    cmp r12d, 3
    jae .rcheck
    mov eax, [match_l + r12*4]
    cmp eax, -1
    je fail1
    cmp eax, 3
    jae fail1
    cmp dword [match_r + rax*4], r12d
    jne fail1
    ; Verify (r12, eax) is an adjacency.
    mov r13, [offsets + r12*8]
    mov r14, [offsets + r12*8 + 8]
.find:
    cmp r13, r14
    jae fail1
    cmp dword [targets + r13*4], eax
    je .found
    inc r13
    jmp .find
.found:
    inc r12d
    jmp .lcheck
.rcheck:
    xor r12d, r12d
.rloop:
    cmp r12d, 3
    jae .second
    mov eax, [match_r + r12*4]
    cmp eax, -1
    je fail1
    cmp dword [match_l + rax*4], r12d
    jne fail1
    inc r12d
    jmp .rloop

.second:
    ; [[0,1],[0]] has maximum matching 2.
    lea rax, [rec]
    lea rcx, [offsets2]
    mov [rax + BM_OFFSETS], rcx
    lea rcx, [targets2]
    mov [rax + BM_TARGETS], rcx
    mov qword [rax + BM_LEFT], 2
    mov qword [rax + BM_RIGHT], 2
    lea rdi, [rec]
    call graph_bipartite_matching
    cmp rax, 2
    jne fail2

    ; No edges.
    lea rax, [rec]
    lea rcx, [empty_offsets]
    mov [rax + BM_OFFSETS], rcx
    lea rcx, [targets2]
    mov [rax + BM_TARGETS], rcx
    mov qword [rax + BM_LEFT], 2
    mov qword [rax + BM_RIGHT], 2
    lea rdi, [rec]
    call graph_bipartite_matching
    test rax, rax
    jnz fail3

    ; Invalid right endpoint is rejected during validation.
    lea rax, [rec]
    lea rcx, [bad_offsets]
    mov [rax + BM_OFFSETS], rcx
    lea rcx, [bad_targets]
    mov [rax + BM_TARGETS], rcx
    mov qword [rax + BM_LEFT], 1
    mov qword [rax + BM_RIGHT], 2
    lea rdi, [rec]
    call graph_bipartite_matching
    cmp rax, -1
    jne fail4

    ; Null record.
    xor edi, edi
    call graph_bipartite_matching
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
offsets:      dq 0,2,3,5
targets:      dd 0,1,0,1,2
offsets2:     dq 0,2,3
targets2:     dd 0,1,0
empty_offsets: dq 0,0,0
bad_offsets:  dq 0,1
bad_targets:  dd 5

section '.bss' writeable align 64
rec:  rb BM_SIZE
match_l: rd 4
match_r: rd 4
dist:    rd 4
queue:   rd 4
stack_u: rd 4
stack_e: rq 4
stack_v: rd 4
