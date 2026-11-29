; Independent CDCL CNF solver tests (assembly API and context layout).
format ELF64
use64
include '../lib/optimization/sat_cnf.inc'
extrn sat_cnf_init
extrn sat_cnf_solve
extrn sat_cnf_check_proof

section '.text' executable
public _start
_start:
    cld
    lea rdi, [ctx]
    call sat_cnf_init
    test eax, eax
    jnz fail1
    cmp qword [ctx + SAT_READY], 1
    jne fail1

    lea rdi, [ctx]
    call sat_cnf_solve
    cmp eax, SAT_SAT
    jne fail2
    cmp byte [assign1], 1
    jne fail3
    cmp byte [assign1 + 1], 1
    jne fail3

    ; A SAT answer with no current UNSAT record has no empty-clause proof.
    lea rdi, [ctx]
    call sat_cnf_check_proof
    test eax, eax
    jnz fail4

    ; Invalid context.
    xor edi, edi
    call sat_cnf_solve
    cmp eax, SAT_INVALID
    jne fail5

    ; --- second context: unsatisfiable unit contradiction ---
    lea rdi, [ctx2]
    call sat_cnf_init
    test eax, eax
    jnz fail6
    lea rdi, [ctx2]
    call sat_cnf_solve
    test eax, eax
    jnz fail7
    lea rdi, [ctx2]
    call sat_cnf_check_proof
    cmp eax, 1
    jne fail8

    xor edi, edi
    mov eax, 60
    syscall

fail1: mov eax, 1
    jmp fail
fail2: mov eax, 2
    jmp fail
fail3: mov eax, 3
    jmp fail
fail4: mov eax, 4
    jmp fail
fail5: mov eax, 5
    jmp fail
fail6: mov eax, 6
    jmp fail
fail7: mov eax, 7
    jmp fail
fail8: mov eax, 8
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' align 16
lits1: dd 1,2, -1,2, 1,-2
offs1: dd 0,2,4,6
ctx:
    dq 2                       ; nvars
    dq 3                       ; nclauses
    dq lits1                   ; lits
    dq offs1                   ; offs
    dq assign1
    dq trail1
    dq 0                       ; trailn
    dq 0                       ; assumptions
    dq 0                       ; nassum
    dd 0, 0                    ; status, pad
    dq arena1
    dq 64                      ; arena capacity
    dq off21
    dq 16                      ; max clauses
    dq 0, 0                    ; arena_used, ntotal
    dq level1
    dq reason1
    dq activity1
    dq phase1
    dq seen1
    dq heap1
    dq hpos1
    dq limits1
    dq whead1
    dq watch1
    dq cstate1
    dq poff1
    dq learn1
    dq hints1
    dq proof1
    dq 4096                    ; proof capacity
    dq 0, 0                    ; proof_used, proof_nrec
    dq 0, 0, 0                 ; dlevel, qhead, heapsz
    dd 0, 0                    ; varinc, restart_lim
    dq 0, 0                    ; conflict_limit, conflicts
    dq 0                       ; ready
    dd 0, 0, 0, 0, 0           ; analysis scratch
    dd 0                       ; padding
    dq 0                       ; proof_base

lits2: dd 1, -1
offs2: dd 0,1,2
ctx2:
    dq 2
    dq 2
    dq lits2
    dq offs2
    dq assign2
    dq trail2
    dq 0
    dq 0
    dq 0
    dd 0, 0
    dq arena2
    dq 64
    dq off22
    dq 16
    dq 0, 0
    dq level2
    dq reason2
    dq activity2
    dq phase2
    dq seen2
    dq heap2
    dq hpos2
    dq limits2
    dq whead2
    dq watch2
    dq cstate2
    dq poff2
    dq learn2
    dq hints2
    dq proof2
    dq 4096
    dq 0, 0
    dq 0, 0, 0
    dd 0, 0
    dq 0, 0
    dq 0
    dd 0, 0, 0, 0, 0
    dd 0
    dq 0

assert SAT_SIZE = 360

section '.bss' writeable align 16
assign1: rb 2
trail1: rd 2
level1: rd 2
reason1: rd 2
activity1: rd 2
phase1: rb 2
seen1: rb 2
heap1: rd 2
hpos1: rd 2
limits1: rd 3
whead1: rd 4
watch1: rd 32
cstate1: rb 16
poff1: rd 16
learn1: rd 2
hints1: rd 2
arena1: rd 64
proof1: rb 4096
off21: rd 17

assign2: rb 2
trail2: rd 2
level2: rd 2
reason2: rd 2
activity2: rd 2
phase2: rb 2
seen2: rb 2
heap2: rd 2
hpos2: rd 2
limits2: rd 3
whead2: rd 4
watch2: rd 32
cstate2: rb 16
poff2: rd 16
learn2: rd 2
hints2: rd 2
arena2: rd 64
proof2: rb 4096
off22: rd 17
