include 'sat_cnf.inc'

format ELF64
use64

section '.text' executable

public sat_cnf_work_bytes
public sat_cnf_init
public sat_cnf_solve
public sat_cnf_check_proof

;-------------------------------------------------------------------------------
; sat_cnf_work_bytes(rdi=nvars, rsi=max_clauses, rdx=arena_cap, rcx=proof_cap)
;   -> rax bytes of solver-owned arrays, 0 on overflow/invalid.
sat_cnf_work_bytes:
    test rdi, rdi
    jz .bad
    mov rax, rdi
    imul rax, 47
    jo .bad
    mov r8, rsi
    imul r8, 25
    jo .bad
    add rax, r8
    jc .bad
    add rax, 8
    jc .bad
    mov r8, rdx
    imul r8, 4
    jo .bad
    add rax, r8
    jc .bad
    add rax, rcx
    jc .bad
    ret
.bad:
    xor eax, eax
    ret

;-------------------------------------------------------------------------------
; sat_lit_idx(edi=literal) -> eax = 2*(abs(lit)-1) + (lit<0)
sat_lit_idx:
    mov eax, edi
    test eax, eax
    jns .pos
    neg eax
    dec eax
    shl eax, 1
    or eax, 1
    ret
.pos:
    dec eax
    shl eax, 1
    ret

;-------------------------------------------------------------------------------
; sat_eval_lit(rdi=context, esi=literal) -> eax 0 unassigned, 1 true, 2 false
sat_eval_lit:
    mov eax, esi
    test eax, eax
    js .neg
    dec eax
    mov rdx, [rdi + SAT_ASSIGN]
    movzx ecx, byte [rdx + rax]
    test ecx, ecx
    jz .un
    cmp ecx, 1
    je .tr
    mov eax, 2
    ret
.neg:
    neg eax
    dec eax
    mov rdx, [rdi + SAT_ASSIGN]
    movzx ecx, byte [rdx + rax]
    test ecx, ecx
    jz .un
    cmp ecx, 2
    je .tr
    mov eax, 2
    ret
.tr:
    mov eax, 1
    ret
.un:
    xor eax, eax
    ret

;-------------------------------------------------------------------------------
; sat_heap_up(rdi=context, esi=position)
sat_heap_up:
    push rbx
    mov r8, [rdi + SAT_HEAP]
    mov r9, [rdi + SAT_HPOS]
    mov r10, [rdi + SAT_ACTIVITY]
.loop:
    test esi, esi
    jz .done
    mov eax, esi
    dec eax
    shr eax, 1
    mov ecx, [r8 + rsi*4]
    mov edx, [r8 + rax*4]
    mov ebx, [r10 + rcx*4]
    cmp ebx, [r10 + rdx*4]
    jbe .done
    mov [r8 + rsi*4], edx
    mov [r8 + rax*4], ecx
    lea ebx, [rax + 1]
    mov [r9 + rcx*4], ebx
    lea ebx, [rsi + 1]
    mov [r9 + rdx*4], ebx
    mov esi, eax
    jmp .loop
.done:
    pop rbx
    ret

;-------------------------------------------------------------------------------
; sat_heap_down(rdi=context, esi=position)
sat_heap_down:
    push rbx
    mov r8, [rdi + SAT_HEAP]
    mov r9, [rdi + SAT_HPOS]
    mov r10, [rdi + SAT_ACTIVITY]
    mov r11, [rdi + SAT_HEAPSZ]
.loop:
    lea eax, [rsi + rsi + 1]
    cmp rax, r11
    jae .done
    mov edx, eax
    lea ecx, [rax + 1]
    cmp rcx, r11
    jae .compare
    mov ebx, [r8 + rax*4]
    mov ebx, [r10 + rbx*4]
    mov eax, [r8 + rcx*4]
    mov eax, [r10 + rax*4]
    cmp eax, ebx
    jbe .compare
    mov edx, ecx
.compare:
    mov eax, [r8 + rsi*4]
    mov ecx, [r8 + rdx*4]
    mov eax, [r10 + rax*4]
    cmp eax, [r10 + rcx*4]
    jae .done
    mov eax, [r8 + rsi*4]
    mov [r8 + rsi*4], ecx
    mov [r8 + rdx*4], eax
    lea ebx, [rsi + 1]
    mov [r9 + rcx*4], ebx
    lea ebx, [rdx + 1]
    mov [r9 + rax*4], ebx
    mov esi, edx
    jmp .loop
.done:
    pop rbx
    ret

;-------------------------------------------------------------------------------
; sat_heap_remove(rdi=context, esi=var)
sat_heap_remove:
    push rbx
    push r12
    mov r12, rdi
    mov r8, [r12 + SAT_HPOS]
    mov eax, [r8 + rsi*4]
    test eax, eax
    jz .done
    dec eax
    mov ebx, eax
    mov r9, [r12 + SAT_HEAP]
    mov r10, [r12 + SAT_HEAPSZ]
    dec r10
    mov [r12 + SAT_HEAPSZ], r10
    mov dword [r8 + rsi*4], 0
    cmp rax, r10
    jae .done
    mov ecx, [r9 + r10*4]
    mov [r9 + rax*4], ecx
    lea edx, [rax + 1]
    mov [r8 + rcx*4], edx
    mov rdi, r12
    mov esi, ebx
    call sat_heap_down
    mov rdi, r12
    mov esi, ebx
    call sat_heap_up
.done:
    pop r12
    pop rbx
    ret

;-------------------------------------------------------------------------------
; sat_heap_insert(rdi=context, esi=var)
sat_heap_insert:
    push rbx
    push r12
    mov r12, rdi
    mov r8, [r12 + SAT_HPOS]
    mov eax, [r8 + rsi*4]
    test eax, eax
    jnz .done
    mov r9, [r12 + SAT_HEAP]
    mov r10, [r12 + SAT_HEAPSZ]
    mov ebx, r10d
    mov [r9 + r10*4], esi
    lea edx, [r10 + 1]
    mov [r8 + rsi*4], edx
    inc r10
    mov [r12 + SAT_HEAPSZ], r10
    mov rdi, r12
    mov esi, ebx
    call sat_heap_up
.done:
    pop r12
    pop rbx
    ret

;-------------------------------------------------------------------------------
; sat_bump(rdi=context, esi=var): VSIDS activity bump and heap repair.
sat_bump:
    mov r8, [rdi + SAT_ACTIVITY]
    mov eax, [r8 + rsi*4]
    mov edx, [rdi + SAT_VARINC]
    add eax, edx
    jc .rescale
    cmp eax, 0x80000000
    jae .rescale
.store:
    mov [r8 + rsi*4], eax
    mov r9, [rdi + SAT_HPOS]
    mov ecx, [r9 + rsi*4]
    test ecx, ecx
    jz .done
    dec ecx
    mov esi, ecx
    jmp sat_heap_up
.done:
    ret
.rescale:
    mov r10, [rdi + SAT_NVARS]
    mov ecx, [rdi + SAT_VARINC]
    shr ecx, 1
    jnz .haveinc
    mov ecx, 1
.haveinc:
    mov [rdi + SAT_VARINC], ecx
    xor edx, edx
.rloop:
    cmp rdx, r10
    jae .rdone
    mov eax, [r8 + rdx*4]
    shr eax, 1
    mov [r8 + rdx*4], eax
    inc rdx
    jmp .rloop
.rdone:
    mov eax, [r8 + rsi*4]
    add eax, ecx
    jmp .store

;-------------------------------------------------------------------------------
; sat_enqueue(rdi=context, esi=literal, edx=reason clause id + 1)
;   -> eax 1 success/already true, 0 conflicting assignment.
sat_enqueue:
    push rbx
    push r12
    mov r12, rdi
    mov ebx, edx
    mov eax, esi
    test eax, eax
    js .neg
    dec eax
    jmp .havevar
.neg:
    neg eax
    dec eax
.havevar:
    mov r8, [r12 + SAT_ASSIGN]
    movzx ecx, byte [r8 + rax]
    test ecx, ecx
    jz .new
    test esi, esi
    js .assigned_neg
    cmp ecx, 1
    je .ok
    jmp .conflict
.assigned_neg:
    cmp ecx, 2
    je .ok
    jmp .conflict
.new:
    mov edx, 2
    test esi, esi
    js .store
    mov edx, 1
.store:
    mov [r8 + rax], dl
    mov r9, [r12 + SAT_LEVEL]
    mov ecx, [r12 + SAT_DLEVEL]
    mov [r9 + rax*4], ecx
    mov r9, [r12 + SAT_REASON]
    mov [r9 + rax*4], ebx
    mov r9, [r12 + SAT_PHASE]
    mov edx, 1
    test esi, esi
    js .phase
    mov edx, 0
.phase:
    mov [r9 + rax], dl
    mov r9, [r12 + SAT_TRAIL]
    mov rcx, [r12 + SAT_TRAILN]
    mov [r9 + rcx*4], eax
    inc rcx
    mov [r12 + SAT_TRAILN], rcx
    mov rdi, r12
    mov esi, eax
    call sat_heap_remove
.ok:
    mov eax, 1
    jmp .out
.conflict:
    xor eax, eax
.out:
    pop r12
    pop rbx
    ret

;-------------------------------------------------------------------------------
; sat_propagate(rdi=context) -> eax conflict clause id, or -1 if none.
sat_propagate:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    mov r12, rdi
.loop:
    mov rax, [r12 + SAT_QHEAD]
    cmp rax, [r12 + SAT_TRAILN]
    jae .none
    mov rdx, [r12 + SAT_TRAIL]
    mov r13d, [rdx + rax*4]
    inc rax
    mov [r12 + SAT_QHEAD], rax
    mov rdx, [r12 + SAT_ASSIGN]
    movzx ecx, byte [rdx + r13]
    lea eax, [r13 + r13]
    cmp ecx, 1
    jne .idx_ready
    inc eax
.idx_ready:
    mov [rsp + 24], eax
    mov rdx, [r12 + SAT_WHEAD]
    mov ebx, [rdx + rax*4]
    mov ebp, -1
.rec_loop:
    cmp ebx, 0xFFFFFFFF
    je .loop
    mov rax, [r12 + SAT_WATCH]
    mov r14, [rax + rbx*8]
    mov r15d, r14d
    mov r8d, ebx
    shr r8d, 1
    mov [rsp + 12], r8d
    mov rax, [r12 + SAT_CSTATE]
    cmp byte [rax + r8], 1
    jne .advance
    mov r9, r14
    shr r9, 32
    mov [rsp + 16], r9d
    mov r10d, ebx
    xor r10d, 1
    mov rax, [r12 + SAT_WATCH]
    mov r11, [rax + r10*8]
    shr r11, 32
    mov [rsp + 20], r11d
    mov rax, [r12 + SAT_OFF2]
    mov ecx, [rax + r8*4]
    mov edx, [rax + r8*4 + 4]
    sub edx, ecx
    mov [rsp + 8], edx
    mov rax, [r12 + SAT_ARENA]
    lea rax, [rax + rcx*4]
    mov [rsp + 0], rax
    mov ecx, [rsp + 20]
    mov esi, [rax + rcx*4]
    mov [rsp + 32], esi
    mov rdi, r12
    call sat_eval_lit
    cmp eax, 1
    je .advance
    xor r13d, r13d
.search:
    cmp r13d, [rsp + 8]
    jae .no_replace
    cmp r13d, [rsp + 16]
    je .search_next
    cmp r13d, [rsp + 20]
    je .search_next
    mov rax, [rsp + 0]
    mov esi, [rax + r13*4]
    mov rdi, r12
    call sat_eval_lit
    cmp eax, 2
    jne .found
.search_next:
    inc r13d
    jmp .search
.found:
    cmp ebp, -1
    jne .prev_link
    mov eax, [rsp + 24]
    mov rdx, [r12 + SAT_WHEAD]
    mov [rdx + rax*4], r15d
    jmp .removed
.prev_link:
    mov rax, [r12 + SAT_WATCH]
    mov r8, [rax + rbp*8]
    shr r8, 32
    shl r8, 32
    mov ecx, r15d
    or r8, rcx
    mov [rax + rbp*8], r8
.removed:
    mov rax, [rsp + 0]
    mov edi, [rax + r13*4]
    call sat_lit_idx
    mov [rsp + 40], eax
    mov rdx, [r12 + SAT_WHEAD]
    mov ecx, [rdx + rax*4]
    mov r10d, r13d
    shl r10, 32
    or r10, rcx
    mov rax, [r12 + SAT_WATCH]
    mov [rax + rbx*8], r10
    mov rdx, [r12 + SAT_WHEAD]
    mov eax, [rsp + 40]
    mov [rdx + rax*4], ebx
    mov ebx, r15d
    jmp .rec_loop
.advance:
    mov ebp, ebx
    mov ebx, r15d
    jmp .rec_loop
.no_replace:
    mov rax, [rsp + 0]
    mov ecx, [rsp + 20]
    mov esi, [rax + rcx*4]
    mov rdi, r12
    call sat_eval_lit
    cmp eax, 0
    jne .conflict
    mov rax, [rsp + 0]
    mov ecx, [rsp + 20]
    mov esi, [rax + rcx*4]
    mov edx, [rsp + 12]
    inc edx
    mov rdi, r12
    call sat_enqueue
    test eax, eax
    jz .conflict
    jmp .advance
.conflict:
    mov eax, [rsp + 12]
    jmp .out
.none:
    mov eax, -1
.out:
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

;-------------------------------------------------------------------------------
; sat_analyze(rdi=context, esi=conflict clause)
;   -> eax 0 ok, -2 analysis failure.  Results in SAT_AN_*.
sat_analyze:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    mov r12, rdi
    mov r13d, esi
    mov [rsp + 20], esi
    mov dword [rsp + 0], -1
    mov r14d, 0
    mov r15d, 0
    xor ebp, ebp
    mov rdi, [r12 + SAT_SEEN]
    mov rcx, [r12 + SAT_NVARS]
    xor eax, eax
    cld
    rep stosb
.process_clause:
    mov rax, [r12 + SAT_OFF2]
    mov ecx, [rax + r13*4]
    mov edx, [rax + r13*4 + 4]
    mov [rsp + 12], ecx
    mov [rsp + 16], edx
.mark_loop:
    mov ecx, [rsp + 12]
    cmp ecx, [rsp + 16]
    jae .after_process
    inc dword [rsp + 12]
    mov rax, [r12 + SAT_ARENA]
    mov esi, [rax + rcx*4]
    mov [rsp + 8], esi
    mov eax, esi
    test eax, eax
    jns .vpos
    neg eax
.vpos:
    dec eax
    mov [rsp + 4], eax
    cmp eax, [rsp + 0]
    je .mark_loop
    mov rdx, [r12 + SAT_SEEN]
    cmp byte [rdx + rax], 0
    jne .mark_loop
    mov byte [rdx + rax], 1
    mov rdi, r12
    mov esi, eax
    call sat_bump
    mov eax, [rsp + 4]
    mov rdx, [r12 + SAT_LEVEL]
    mov ecx, [rdx + rax*4]
    mov edx, [r12 + SAT_DLEVEL]
    cmp ecx, edx
    jne .lower
    inc ebp
    jmp .mark_loop
.lower:
    test ecx, ecx
    jz .mark_loop
    mov rax, [r12 + SAT_LEARN]
    mov edx, [rsp + 8]
    mov [rax + r14*4 + 4], edx
    inc r14d
    jmp .mark_loop
.after_process:
    test ebp, ebp
    jz .error
.find:
    mov rcx, [r12 + SAT_TRAILN]
.find_loop:
    test rcx, rcx
    jz .error
    dec rcx
    mov rax, [r12 + SAT_TRAIL]
    mov edx, [rax + rcx*4]
    mov rax, [r12 + SAT_SEEN]
    cmp byte [rax + rdx], 1
    jne .find_loop
    mov rax, [r12 + SAT_LEVEL]
    mov eax, [rax + rdx*4]
    cmp eax, [r12 + SAT_DLEVEL]
    jne .find_loop
    cmp ebp, 1
    jne .resolve
    mov rax, [r12 + SAT_ASSIGN]
    movzx eax, byte [rax + rdx]
    lea ecx, [rdx + 1]
    cmp eax, 1
    jne .uip_ready
    neg ecx
.uip_ready:
    mov [rsp + 24], edx
    mov rdx, [r12 + SAT_LEARN]
    mov [rdx], ecx
    mov [r12 + SAT_AN_UIP], ecx
    jmp .done
.resolve:
    dec ebp
    mov rax, [r12 + SAT_SEEN]
    mov byte [rax + rdx], 2
    mov rax, [r12 + SAT_REASON]
    mov eax, [rax + rdx*4]
    test eax, eax
    jz .error
    dec eax
    mov [rsp + 0], edx
    mov r13d, eax
    jmp .process_clause
.done:
    ; Expand the proof cone through level-0 reasons.  Level-0 literals are
    ; not part of the learned clause, so their whole unit-propagation chain
    ; must be present in the RUP hints.
    mov r8, [r12 + SAT_HINTS]
    xor r9d, r9d
    xor ebx, ebx
.root_scan:
    cmp rbx, [r12 + SAT_TRAILN]
    jae .root_scan_done
    mov rax, [r12 + SAT_TRAIL]
    mov edx, [rax + rbx*4]
    mov rax, [r12 + SAT_SEEN]
    cmp byte [rax + rdx], 0
    je .root_scan_next
    mov rax, [r12 + SAT_LEVEL]
    cmp dword [rax + rdx*4], 0
    jne .root_scan_next
    mov rax, [r12 + SAT_REASON]
    cmp dword [rax + rdx*4], 0
    je .root_scan_next
    mov [r8 + r9*4], edx
    inc r9d
.root_scan_next:
    inc rbx
    jmp .root_scan
.root_scan_done:
    xor r10d, r10d
.root_bfs:
    cmp r10d, r9d
    jae .root_bfs_done
    mov edx, [r8 + r10*4]
    inc r10d
    mov rax, [r12 + SAT_REASON]
    mov eax, [rax + rdx*4]
    dec eax
    mov rcx, [r12 + SAT_OFF2]
    mov r11d, [rcx + rax*4]
    mov edi, [rcx + rax*4 + 4]
.root_bfs_lit:
    cmp r11d, edi
    jae .root_bfs
    mov rax, [r12 + SAT_ARENA]
    mov esi, [rax + r11*4]
    inc r11d
    mov eax, esi
    test eax, eax
    jns .root_bfs_abs
    neg eax
.root_bfs_abs:
    dec eax
    mov rcx, [r12 + SAT_SEEN]
    cmp byte [rcx + rax], 0
    jne .root_bfs_lit
    mov byte [rcx + rax], 1
    mov rcx, [r12 + SAT_LEVEL]
    cmp dword [rcx + rax*4], 0
    jne .root_bfs_lit
    mov rcx, [r12 + SAT_REASON]
    cmp dword [rcx + rax*4], 0
    je .root_bfs_lit
    mov [r8 + r9*4], eax
    inc r9d
    jmp .root_bfs_lit
.root_bfs_done:
    xor r15d, r15d
    xor ebx, ebx
.gen_loop:
    cmp rbx, [r12 + SAT_TRAILN]
    jae .gen_done
    mov rax, [r12 + SAT_TRAIL]
    mov edx, [rax + rbx*4]
    mov rax, [r12 + SAT_SEEN]
    movzx ecx, byte [rax + rdx]
    test ecx, ecx
    jz .gen_next
    mov rax, [r12 + SAT_LEVEL]
    mov esi, [rax + rdx*4]
    test esi, esi
    jz .gen_emit
    cmp ecx, 2
    jne .gen_next
    cmp edx, [rsp + 24]
    je .gen_next
.gen_emit:
    mov rax, [r12 + SAT_REASON]
    mov eax, [rax + rdx*4]
    test eax, eax
    jz .gen_next
    dec eax
    mov rcx, [r12 + SAT_HINTS]
    mov [rcx + r15*4], eax
    inc r15d
.gen_next:
    inc rbx
    jmp .gen_loop
.gen_done:
    xor eax, eax
    xor ecx, ecx
.back_loop:
    cmp ecx, r14d
    jae .back_done
    mov rdx, [r12 + SAT_LEARN]
    mov edx, [rdx + rcx*4 + 4]
    mov esi, edx
    test esi, esi
    jns .bvar
    neg esi
.bvar:
    dec esi
    mov rdi, [r12 + SAT_LEVEL]
    mov esi, [rdi + rsi*4]
    cmp esi, eax
    jbe .back_next
    mov eax, esi
.back_next:
    inc ecx
    jmp .back_loop
.back_done:
    mov [r12 + SAT_AN_BACK], eax
    mov eax, [rsp + 20]
    mov [r12 + SAT_AN_CONFL], eax
    lea eax, [r14d + 1]
    mov [r12 + SAT_AN_N], eax
    lea eax, [r15d + 1]
    mov [r12 + SAT_AN_H], eax
    mov dword [r12 + SAT_AN_OK], 1
    mov rdi, [r12 + SAT_SEEN]
    mov rcx, [r12 + SAT_NVARS]
    xor eax, eax
    rep stosb
    xor eax, eax
    jmp .out
.error:
    mov dword [r12 + SAT_AN_OK], 0
    mov rdi, [r12 + SAT_SEEN]
    mov rcx, [r12 + SAT_NVARS]
    xor eax, eax
    rep stosb
    mov eax, -2
.out:
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

;-------------------------------------------------------------------------------
; sat_cancel_until(rdi=context, esi=target level)
sat_cancel_until:
    push rbx
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13d, esi
    mov rbx, [r12 + SAT_DLEVEL]
    cmp rbx, r13
    jbe .done
.loop:
    mov rax, [r12 + SAT_LIMITS]
    mov r14d, [rax + rbx*4]
    mov rax, [r12 + SAT_TRAILN]
    cmp rax, r14
    jbe .level_done
.pop:
    dec rax
    mov [r12 + SAT_TRAILN], rax
    mov rdx, [r12 + SAT_TRAIL]
    mov ecx, [rdx + rax*4]
    mov rdx, [r12 + SAT_ASSIGN]
    mov byte [rdx + rcx], 0
    mov rdi, r12
    mov esi, ecx
    call sat_heap_insert
    mov rax, [r12 + SAT_TRAILN]
    cmp rax, r14
    ja .pop
.level_done:
    dec rbx
    mov [r12 + SAT_DLEVEL], rbx
    cmp rbx, r13
    ja .loop
    mov rax, [r12 + SAT_TRAILN]
    mov [r12 + SAT_QHEAD], rax
.done:
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

;-------------------------------------------------------------------------------
; sat_assump_ref(edi=literal) -> eax high-bit encoded assumption ref.
sat_assump_ref:
    mov eax, edi
    xor r8d, r8d
    test eax, eax
    jns .abs
    neg eax
    mov r8d, 1
.abs:
    shl eax, 1
    or eax, r8d
    or eax, SAT_ASSUMP_BIT
    ret

;-------------------------------------------------------------------------------
; sat_apply_assumptions(rdi=context)
;   -> eax -1 no conflict, otherwise conflict clause id or encoded assumption.
sat_apply_assumptions:
    push rbx
    push r12
    mov r12, rdi
.loop:
    mov rax, [r12 + SAT_DLEVEL]
    cmp rax, [r12 + SAT_ASSUMP_N]
    jae .none
    mov rdx, [r12 + SAT_ASSUMP]
    mov ebx, [rdx + rax*4]
    inc rax
    mov [r12 + SAT_DLEVEL], rax
    mov rdx, [r12 + SAT_LIMITS]
    mov rcx, [r12 + SAT_TRAILN]
    mov [rdx + rax*4], ecx
    mov rdi, r12
    mov esi, ebx
    call sat_eval_lit
    cmp eax, 1
    je .loop
    cmp eax, 0
    jne .false
    mov rdi, r12
    mov esi, ebx
    xor edx, edx
    call sat_enqueue
    test eax, eax
    jz .false
    jmp .loop
.false:
    mov edi, ebx
    call sat_assump_ref
    jmp .out
.none:
    mov eax, -1
.out:
    pop r12
    pop rbx
    ret

;-------------------------------------------------------------------------------
; sat_record_unsat(rdi=context, esi=conflict reference)
;   Appends a final empty-clause record. -> eax 0 ok, -2 no proof space.
sat_record_unsat:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13d, esi
    mov rax, [r12 + SAT_TRAILN]
    lea r14, [rax + 1]
    mov rax, r14
    shl rax, 2
    add rax, 16
    jc .nos
    mov rcx, [r12 + SAT_PROOF_USED]
    add rcx, rax
    jc .nos
    cmp rcx, [r12 + SAT_PROOF_CAP]
    ja .nos
    xor ebx, ebx
.check_dec:
    cmp rbx, [r12 + SAT_TRAILN]
    jae .write
    mov rax, [r12 + SAT_REASON]
    mov rdx, [r12 + SAT_TRAIL]
    mov ecx, [rdx + rbx*4]
    cmp dword [rax + rcx*4], 0
    jne .check_next
    mov rax, [r12 + SAT_ASSIGN]
    movzx eax, byte [rax + rcx]
    lea edx, [rcx + 1]
    cmp eax, 1
    je .have_lit
    neg edx
.have_lit:
    xor r15d, r15d
.find_assum:
    cmp r15, [r12 + SAT_ASSUMP_N]
    jae .nos
    mov rax, [r12 + SAT_ASSUMP]
    cmp edx, [rax + r15*4]
    je .check_next
    inc r15
    jmp .find_assum
.check_next:
    inc rbx
    jmp .check_dec
.write:
    mov r8, [r12 + SAT_PROOF]
    mov r9, [r12 + SAT_PROOF_USED]
    add r8, r9
    mov dword [r8 + 0], 0
    mov eax, r14d
    mov [r8 + 4], eax
    mov dword [r8 + 8], SAT_RECORD_END
    mov dword [r8 + 12], 0
    lea r10, [r8 + 16]
    xor ebx, ebx
.hint_loop:
    cmp rbx, [r12 + SAT_TRAILN]
    jae .final_hint
    mov rax, [r12 + SAT_REASON]
    mov rdx, [r12 + SAT_TRAIL]
    mov ecx, [rdx + rbx*4]
    mov eax, [rax + rcx*4]
    test eax, eax
    jz .decision_hint
    dec eax
    mov [r10 + rbx*4], eax
    inc rbx
    jmp .hint_loop
.decision_hint:
    mov rax, [r12 + SAT_ASSIGN]
    movzx eax, byte [rax + rcx]
    lea edi, [rcx + 1]
    cmp eax, 1
    je .dh_lit
    neg edi
.dh_lit:
    call sat_assump_ref
    mov [r10 + rbx*4], eax
    inc rbx
    jmp .hint_loop
.final_hint:
    mov [r10 + rbx*4], r13d
    mov rax, r14
    shl rax, 2
    add rax, 16
    add [r12 + SAT_PROOF_USED], rax
    xor eax, eax
    jmp .out
.nos:
    mov eax, -2
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

;-------------------------------------------------------------------------------
; sat_reduce_learned(rdi=context): deactivate alternate long learned clauses.
sat_reduce_learned:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13, [r12 + SAT_NCLAUSES]
    xor ebx, ebx
.loop:
    cmp r13, [r12 + SAT_NTOTAL]
    jae .done
    mov rax, [r12 + SAT_CSTATE]
    cmp byte [rax + r13], SAT_CSTATE_LIVE
    jne .next
    mov rax, [r12 + SAT_OFF2]
    mov ecx, [rax + r13*4]
    mov edx, [rax + r13*4 + 4]
    sub edx, ecx
    cmp edx, 2
    jbe .next
    test ebx, ebx
    jz .keep
    mov rax, [r12 + SAT_CSTATE]
    mov byte [rax + r13], SAT_CSTATE_REDUCED
    xor ebx, ebx
    jmp .next
.keep:
    mov ebx, 1
.next:
    inc r13
    jmp .loop
.done:
    pop r13
    pop r12
    pop rbx
    ret

;-------------------------------------------------------------------------------
; sat_add_watch_pair(rdi=context, esi=clause id): watch positions 0 and 1.
sat_add_watch_pair:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov ebx, esi
    mov rax, [r12 + SAT_OFF2]
    mov ecx, [rax + rbx*4]
    mov rdx, [r12 + SAT_ARENA]
    lea r13, [rdx + rcx*4]
    mov edi, [r13]
    call sat_lit_idx
    mov r8, [r12 + SAT_WHEAD]
    mov ecx, [r8 + rax*4]
    lea r10d, [rbx + rbx]
    mov rdx, [r12 + SAT_WATCH]
    mov [rdx + r10*8], rcx
    mov [r8 + rax*4], r10d
    mov edi, [r13 + 4]
    call sat_lit_idx
    mov r8, [r12 + SAT_WHEAD]
    mov ecx, [r8 + rax*4]
    lea r10d, [rbx + rbx + 1]
    mov r11d, 1
    shl r11, 32
    or r11, rcx
    mov rdx, [r12 + SAT_WATCH]
    mov [rdx + r10*8], r11
    mov [r8 + rax*4], r10d
    pop r13
    pop r12
    pop rbx
    ret

;-------------------------------------------------------------------------------
; sat_write_learned(rdi=context, esi=clause id): append learned proof record.
sat_write_learned:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13d, esi
    mov r14d, [r12 + SAT_AN_N]
    mov r15d, [r12 + SAT_AN_H]
    mov r8, [r12 + SAT_PROOF]
    mov r9, [r12 + SAT_PROOF_USED]
    add r8, r9
    mov [r8 + 0], r14d
    mov [r8 + 4], r15d
    mov [r8 + 8], r13d
    mov dword [r8 + 12], 0
    lea rdi, [r8 + 16]
    mov rsi, [r12 + SAT_LEARN]
    mov ecx, r14d
    cld
    rep movsd
    mov rbx, r15
    dec rbx
    xor ecx, ecx
.hint_loop:
    cmp ecx, ebx
    jae .hints_done
    mov rdx, [r12 + SAT_HINTS]
    mov eax, [rdx + rcx*4]
    mov [rdi + rcx*4], eax
    inc ecx
    jmp .hint_loop
.hints_done:
    mov eax, [r12 + SAT_AN_CONFL]
    mov [rdi + rcx*4], eax
    mov rax, r14
    shl rax, 2
    mov rdx, r15
    shl rdx, 2
    add rax, rdx
    add rax, 16
    add [r12 + SAT_PROOF_USED], rax
    inc qword [r12 + SAT_PROOF_NREC]
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

;-------------------------------------------------------------------------------
; sat_pick(rdi=context) -> eax variable, or -1 when the heap is empty.
sat_pick:
    push rbx
    push r12
    mov r12, rdi
.loop:
    mov rax, [r12 + SAT_HEAPSZ]
    test rax, rax
    jz .none
    mov r8, [r12 + SAT_HEAP]
    mov ebx, [r8]
    mov rdi, r12
    mov esi, ebx
    call sat_heap_remove
    mov rax, [r12 + SAT_ASSIGN]
    cmp byte [rax + rbx], 0
    je .found
    jmp .loop
.found:
    mov eax, ebx
    jmp .out
.none:
    mov eax, -1
.out:
    pop r12
    pop rbx
    ret

;-------------------------------------------------------------------------------
; sat_decay(rdi=context): VSIDS increment growth, halving on overflow.
sat_decay:
    mov eax, [rdi + SAT_VARINC]
    mov ecx, eax
    shr ecx, 4
    add eax, ecx
    inc eax
    cmp eax, 0x40000000
    jae .rescale
    mov [rdi + SAT_VARINC], eax
    ret
.rescale:
    mov r8, [rdi + SAT_ACTIVITY]
    mov r9, [rdi + SAT_NVARS]
    xor ecx, ecx
.rloop:
    cmp rcx, r9
    jae .rdone
    mov eax, [r8 + rcx*4]
    shr eax, 1
    mov [r8 + rcx*4], eax
    inc rcx
    jmp .rloop
.rdone:
    mov eax, [rdi + SAT_VARINC]
    shr eax, 1
    jnz .store
    mov eax, 1
.store:
    mov [rdi + SAT_VARINC], eax
    ret

;-------------------------------------------------------------------------------
; sat_cnf_init(rdi=context) -> eax 0 ok, -1 invalid, -2 resource exhausted.
sat_cnf_init:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 64
    mov r12, rdi
    test r12, r12
    jz .bad_ret
    mov qword [r12 + SAT_READY], 0
    mov dword [r12 + SAT_STATUS], SAT_INVALID
    mov r13, [r12 + SAT_NVARS]
    mov r14, [r12 + SAT_NCLAUSES]
    test r13, r13
    jz .bad
    mov rax, 0x3fffffff
    cmp r13, rax
    ja .bad
    cmp r14, rax
    ja .bad
    mov r15, [r12 + SAT_MAXCLAUSES]
    cmp r15, rax
    ja .bad
    cmp r15, r14
    jb .bad
    mov rax, [r12 + SAT_ARENA_CAP]
    mov rcx, 0xffffffff
    cmp rax, rcx
    ja .bad
    ; pointer validation
    cmp qword [r12 + SAT_LITS], 0
    je .bad
    cmp qword [r12 + SAT_OFFS], 0
    je .bad
    cmp qword [r12 + SAT_ASSIGN], 0
    je .bad
    cmp qword [r12 + SAT_TRAIL], 0
    je .bad
    cmp qword [r12 + SAT_LEVEL], 0
    je .bad
    cmp qword [r12 + SAT_REASON], 0
    je .bad
    cmp qword [r12 + SAT_ACTIVITY], 0
    je .bad
    cmp qword [r12 + SAT_PHASE], 0
    je .bad
    cmp qword [r12 + SAT_SEEN], 0
    je .bad
    cmp qword [r12 + SAT_HEAP], 0
    je .bad
    cmp qword [r12 + SAT_HPOS], 0
    je .bad
    cmp qword [r12 + SAT_LIMITS], 0
    je .bad
    cmp qword [r12 + SAT_WHEAD], 0
    je .bad
    cmp qword [r12 + SAT_WATCH], 0
    je .bad
    cmp qword [r12 + SAT_CSTATE], 0
    je .bad
    cmp qword [r12 + SAT_POFF], 0
    je .bad
    cmp qword [r12 + SAT_LEARN], 0
    je .bad
    cmp qword [r12 + SAT_HINTS], 0
    je .bad
    cmp qword [r12 + SAT_ARENA], 0
    je .bad
    cmp qword [r12 + SAT_OFF2], 0
    je .bad
    cmp qword [r12 + SAT_PROOF], 0
    je .bad
    ; input literal count must fit the arena
    mov rax, [r12 + SAT_OFFS]
    mov eax, [rax + r14*4]
    cmp rax, [r12 + SAT_ARENA_CAP]
    ja .nomem
    ; clear watch heads
    mov rdi, [r12 + SAT_WHEAD]
    mov rcx, r13
    shl rcx, 1
    mov eax, 0xffffffff
    cld
    rep stosd
    ; copy and normalize input clauses
    xor r15, r15
    xor ebx, ebx
.copy_clause:
    cmp rbx, r14
    jae .copy_done
    mov rax, [r12 + SAT_OFFS]
    mov ecx, [rax + rbx*4]
    mov edx, [rax + rbx*4 + 4]
    cmp edx, ecx
    jb .bad
    mov [rsp + 0], ecx
    mov [rsp + 4], edx
    mov dword [rsp + 16], 0
    mov dword [rsp + 20], 0
    mov rax, [r12 + SAT_OFF2]
    mov [rax + rbx*4], r15d
.lit_loop:
    mov ecx, [rsp + 0]
    cmp ecx, [rsp + 4]
    jae .clause_end
    inc dword [rsp + 0]
    mov rax, [r12 + SAT_LITS]
    mov esi, [rax + rcx*4]
    test esi, esi
    jz .bad
    mov eax, esi
    test eax, eax
    jns .lit_abs
    neg eax
.lit_abs:
    cmp rax, [r12 + SAT_NVARS]
    ja .bad
    xor ecx, ecx
.cmp_loop:
    cmp ecx, [rsp + 16]
    jae .new_lit
    mov r8, r15
    add r8, rcx
    mov rax, [r12 + SAT_ARENA]
    mov edx, [rax + r8*4]
    cmp edx, esi
    je .next_lit
    mov eax, esi
    neg eax
    cmp edx, eax
    jne .cmp_next
    mov dword [rsp + 20], 1
    jmp .next_lit
.cmp_next:
    inc ecx
    jmp .cmp_loop
.new_lit:
    cmp dword [rsp + 20], 0
    jne .next_lit
    mov r8, r15
    mov eax, [rsp + 16]
    add r8, rax
    mov rax, [r12 + SAT_ARENA]
    mov [rax + r8*4], esi
    inc dword [rsp + 16]
.next_lit:
    jmp .lit_loop
.clause_end:
    cmp dword [rsp + 20], 0
    jne .taut
    mov rax, [r12 + SAT_CSTATE]
    mov byte [rax + rbx], SAT_CSTATE_LIVE
    mov ecx, [rsp + 16]
    cmp ecx, 2
    jb .no_watch
    mov rdi, r12
    mov esi, ebx
    call sat_add_watch_pair
.no_watch:
    mov eax, [rsp + 16]
    add r15, rax
    mov rax, [r12 + SAT_OFF2]
    mov [rax + rbx*4 + 4], r15d
    inc rbx
    jmp .copy_clause
.taut:
    mov rax, [r12 + SAT_CSTATE]
    mov byte [rax + rbx], SAT_CSTATE_DEAD
    mov rax, [r12 + SAT_OFF2]
    mov [rax + rbx*4 + 4], r15d
    inc rbx
    jmp .copy_clause
.copy_done:
    mov rax, [r12 + SAT_OFF2]
    mov [rax + r14*4], r15d
    mov [r12 + SAT_ARENA_USED], r15
    mov [r12 + SAT_NTOTAL], r14
    ; clear per-solve state
    mov rdi, [r12 + SAT_ASSIGN]
    mov rcx, r13
    xor eax, eax
    cld
    rep stosb
    mov rdi, [r12 + SAT_ACTIVITY]
    lea rcx, [r13*4]
    xor eax, eax
    rep stosb
    mov rdi, [r12 + SAT_PHASE]
    mov rcx, r13
    xor eax, eax
    rep stosb
    mov rdi, [r12 + SAT_SEEN]
    mov rcx, r13
    xor eax, eax
    rep stosb
    mov qword [r12 + SAT_TRAILN], 0
    mov qword [r12 + SAT_DLEVEL], 0
    mov qword [r12 + SAT_QHEAD], 0
    mov qword [r12 + SAT_CONFLICTS], 0
    mov qword [r12 + SAT_PROOF_USED], 0
    mov qword [r12 + SAT_PROOF_NREC], 0
    mov qword [r12 + SAT_PROOF_BASE], 0
    mov dword [r12 + SAT_VARINC], 1
    mov dword [r12 + SAT_RESTART_LIM], 64
    mov rax, [r12 + SAT_LIMITS]
    mov dword [rax], 0
    ; heap initialization
    mov r8, [r12 + SAT_HEAP]
    mov r9, [r12 + SAT_HPOS]
    xor ebx, ebx
.heap_init:
    cmp rbx, r13
    jae .heap_built
    mov [r8 + rbx*4], ebx
    lea eax, [rbx + 1]
    mov [r9 + rbx*4], eax
    inc rbx
    jmp .heap_init
.heap_built:
    mov [r12 + SAT_HEAPSZ], r13
    mov rbx, r13
    shr rbx, 1
.heapify:
    test rbx, rbx
    jz .heap_done
    dec rbx
    mov rdi, r12
    mov esi, ebx
    call sat_heap_down
    jmp .heapify
.heap_done:
    mov qword [r12 + SAT_READY], 1
    mov dword [r12 + SAT_STATUS], 0
    xor eax, eax
    jmp .out
.bad:
    mov dword [r12 + SAT_STATUS], SAT_INVALID
    mov eax, -1
    jmp .out
.nomem:
    mov dword [r12 + SAT_STATUS], SAT_UNKNOWN
    mov eax, -2
    jmp .out
.bad_ret:
    mov eax, -1
.out:
    add rsp, 64
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

;-------------------------------------------------------------------------------
; sat_cnf_solve(rdi=context) -> eax SAT_SAT / SAT_UNSAT / SAT_INVALID / SAT_UNKNOWN
sat_cnf_solve:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 96
    mov r12, rdi
    test r12, r12
    jz .bad_ret
    cmp qword [r12 + SAT_READY], 1
    jne .bad
    mov r13, [r12 + SAT_NVARS]
    mov r14, [r12 + SAT_ASSUMP_N]
    test r14, r14
    jz .assum_ok
    cmp qword [r12 + SAT_ASSUMP], 0
    je .bad
    xor ebx, ebx
.assum_check:
    cmp rbx, r14
    jae .assum_ok
    mov rax, [r12 + SAT_ASSUMP]
    mov esi, [rax + rbx*4]
    test esi, esi
    jz .bad
    mov eax, esi
    test eax, eax
    jns .ac_abs
    neg eax
.ac_abs:
    cmp rax, r13
    ja .bad
    inc rbx
    jmp .assum_check
.assum_ok:
    mov rax, [r12 + SAT_PROOF_USED]
    mov [r12 + SAT_PROOF_BASE], rax
    ; clear per-solve state
    mov rdi, [r12 + SAT_ASSIGN]
    mov rcx, r13
    xor eax, eax
    cld
    rep stosb
    mov qword [r12 + SAT_TRAILN], 0
    mov qword [r12 + SAT_DLEVEL], 0
    mov qword [r12 + SAT_QHEAD], 0
    mov qword [r12 + SAT_CONFLICTS], 0
    mov dword [r12 + SAT_RESTART_LIM], 64
    ; heap rebuild
    mov r8, [r12 + SAT_HEAP]
    mov r9, [r12 + SAT_HPOS]
    xor ebx, ebx
.heap_init:
    cmp rbx, r13
    jae .heap_built
    mov [r8 + rbx*4], ebx
    lea eax, [rbx + 1]
    mov [r9 + rbx*4], eax
    inc rbx
    jmp .heap_init
.heap_built:
    mov [r12 + SAT_HEAPSZ], r13
    mov rbx, r13
    shr rbx, 1
.heapify:
    test rbx, rbx
    jz .heap_done
    dec rbx
    mov rdi, r12
    mov esi, ebx
    call sat_heap_down
    jmp .heapify
.heap_done:
    ; enqueue active unit clauses and detect empty clauses
    xor ebx, ebx
.unit_loop:
    cmp rbx, [r12 + SAT_NTOTAL]
    jae .unit_done
    mov rax, [r12 + SAT_CSTATE]
    cmp byte [rax + rbx], SAT_CSTATE_LIVE
    jne .unit_next
    mov rax, [r12 + SAT_OFF2]
    mov ecx, [rax + rbx*4]
    mov edx, [rax + rbx*4 + 4]
    sub edx, ecx
    test edx, edx
    jz .unsat_rbx
    cmp edx, 1
    jne .unit_next
    mov rax, [r12 + SAT_ARENA]
    mov esi, [rax + rcx*4]
    lea edx, [rbx + 1]
    mov rdi, r12
    call sat_enqueue
    test eax, eax
    jz .unsat_rbx
.unit_next:
    inc rbx
    jmp .unit_loop
.unit_done:
    mov rdi, r12
    call sat_propagate
    cmp eax, -1
    jne .unsat_eax
    ; assumptions
    mov rdi, r12
    call sat_apply_assumptions
    cmp eax, -1
    jne .unsat_eax
    mov rdi, r12
    call sat_propagate
    cmp eax, -1
    jne .unsat_eax
    mov rax, [r12 + SAT_NCLAUSES]
    add rax, 64
    jc .reduce_max
    mov [rsp + 0], rax
    jmp .search
.reduce_max:
    mov rax, 0x3fffffff
    mov [rsp + 0], rax
.search:
    mov rdi, r12
    call sat_propagate
    cmp eax, -1
    jne .conflict
    mov rax, [r12 + SAT_DLEVEL]
    cmp rax, r14
    jae .branch
    mov rdi, r12
    call sat_apply_assumptions
    cmp eax, -1
    jne .unsat_eax
    mov rdi, r12
    call sat_propagate
    cmp eax, -1
    jne .unsat_eax
.branch:
    mov rdi, r12
    call sat_pick
    cmp eax, -1
    je .sat
    mov ebx, eax
    mov rax, [r12 + SAT_DLEVEL]
    inc rax
    mov [r12 + SAT_DLEVEL], rax
    mov rdx, [r12 + SAT_LIMITS]
    mov rcx, [r12 + SAT_TRAILN]
    mov [rdx + rax*4], ecx
    mov rdx, [r12 + SAT_PHASE]
    movzx edi, byte [rdx + rbx]
    lea esi, [rbx + 1]
    test edi, edi
    jnz .decision_lit
    neg esi
.decision_lit:
    mov rdi, r12
    xor edx, edx
    call sat_enqueue
    jmp .search
.conflict:
    mov [rsp + 8], eax
    mov rcx, [r12 + SAT_CONFLICT_LIM]
    test rcx, rcx
    jz .no_budget
    mov rdx, [r12 + SAT_CONFLICTS]
    cmp rdx, rcx
    jae .unknown
.no_budget:
    mov rax, [r12 + SAT_CONFLICTS]
    inc rax
    mov [r12 + SAT_CONFLICTS], rax
    cmp qword [r12 + SAT_DLEVEL], 0
    je .unsat_conf
    mov rdi, r12
    mov esi, [rsp + 8]
    call sat_analyze
    test eax, eax
    jnz .unknown
    mov eax, [r12 + SAT_AN_N]
    mov [rsp + 12], eax
    mov eax, [r12 + SAT_AN_H]
    mov [rsp + 16], eax
    mov eax, [r12 + SAT_AN_BACK]
    mov [rsp + 20], eax
    mov r8, [r12 + SAT_NTOTAL]
    cmp r8, [r12 + SAT_MAXCLAUSES]
    jae .unknown
    mov [rsp + 24], r8d
    mov r9, [r12 + SAT_ARENA_USED]
    mov eax, [rsp + 12]
    add r9, rax
    jc .unknown
    cmp r9, [r12 + SAT_ARENA_CAP]
    ja .unknown
    mov eax, [rsp + 12]
    shl rax, 2
    mov edx, [rsp + 16]
    shl rdx, 2
    add rax, rdx
    add rax, 16
    jc .unknown
    mov [rsp + 32], rax
    mov rdx, [r12 + SAT_PROOF_USED]
    add rdx, rax
    jc .unknown
    cmp rdx, [r12 + SAT_PROOF_CAP]
    ja .unknown
    mov rdi, r12
    mov esi, [rsp + 20]
    call sat_cancel_until
    mov rbx, [r12 + SAT_NTOTAL]
    mov r8, [r12 + SAT_OFF2]
    mov eax, [r12 + SAT_ARENA_USED]
    mov [r8 + rbx*4], eax
    mov rdi, [r12 + SAT_ARENA]
    lea rdi, [rdi + rax*4]
    mov rsi, [r12 + SAT_LEARN]
    mov ecx, [rsp + 12]
    cld
    rep movsd
    mov eax, [r12 + SAT_ARENA_USED]
    add eax, [rsp + 12]
    mov [r12 + SAT_ARENA_USED], rax
    mov r8, [r12 + SAT_OFF2]
    mov [r8 + rbx*4 + 4], eax
    mov rax, [r12 + SAT_CSTATE]
    mov byte [rax + rbx], SAT_CSTATE_LIVE
    inc qword [r12 + SAT_NTOTAL]
    cmp dword [rsp + 12], 2
    jb .no_learned_watch
    mov rdi, r12
    mov esi, ebx
    call sat_add_watch_pair
.no_learned_watch:
    mov rdi, r12
    mov esi, ebx
    call sat_write_learned
    mov esi, [r12 + SAT_AN_UIP]
    lea edx, [rbx + 1]
    mov rdi, r12
    call sat_enqueue
    test eax, eax
    jz .unsat_rbx
    mov rdi, r12
    call sat_decay
    ; learned-clause reduction bound
    mov rax, [r12 + SAT_NTOTAL]
    sub rax, [r12 + SAT_NCLAUSES]
    cmp rax, [rsp + 0]
    jb .no_reduce
    mov rdi, r12
    call sat_reduce_learned
    mov rax, [r12 + SAT_NTOTAL]
    sub rax, [r12 + SAT_NCLAUSES]
    mov rcx, rax
    shr rcx, 1
    add rax, rcx
    add rax, 16
    jc .reduce_max2
    mov [rsp + 0], rax
    jmp .no_reduce
.reduce_max2:
    mov rax, 0x3fffffff
    mov [rsp + 0], rax
.no_reduce:
    ; restart bound
    mov rax, [r12 + SAT_CONFLICTS]
    mov ecx, [r12 + SAT_RESTART_LIM]
    cmp rax, rcx
    jb .no_restart
    mov rdi, r12
    mov esi, r14d
    call sat_cancel_until
    mov eax, [r12 + SAT_RESTART_LIM]
    mov ecx, eax
    shr ecx, 1
    add eax, ecx
    inc eax
    cmp eax, 0x3fffffff
    jbe .restart_store
    mov eax, 0x3fffffff
.restart_store:
    mov [r12 + SAT_RESTART_LIM], eax
.no_restart:
    jmp .search
.sat:
    mov r8, [r12 + SAT_ASSIGN]
    xor ebx, ebx
.flatten:
    cmp rbx, r13
    jae .sat_done
    movzx eax, byte [r8 + rbx]
    test eax, eax
    jz .unknown
    cmp eax, 2
    jne .flatten_next
    mov byte [r8 + rbx], 0
.flatten_next:
    inc rbx
    jmp .flatten
.sat_done:
    mov dword [r12 + SAT_STATUS], SAT_SAT
    mov eax, SAT_SAT
    jmp .out
.unsat_conf:
    mov esi, [rsp + 8]
    jmp .record_unsat
.unsat_eax:
    mov esi, eax
    jmp .record_unsat
.unsat_rbx:
    mov esi, ebx
.record_unsat:
    mov rdi, r12
    call sat_record_unsat
    test eax, eax
    jnz .unknown
    mov dword [r12 + SAT_STATUS], SAT_UNSAT
    xor eax, eax
    jmp .out
.unknown:
    mov dword [r12 + SAT_STATUS], SAT_UNKNOWN
    mov eax, SAT_UNKNOWN
    jmp .out
.bad:
    mov dword [r12 + SAT_STATUS], SAT_INVALID
    mov eax, SAT_INVALID
    jmp .out
.bad_ret:
    mov eax, SAT_INVALID
.out:
    add rsp, 96
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

;-------------------------------------------------------------------------------
; sat_cnf_check_proof(rdi=context) -> eax 1 valid, 0 invalid, -1 bad arguments
sat_cnf_check_proof:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 128
    mov r12, rdi
    test r12, r12
    jz .badargs
    cmp qword [r12 + SAT_READY], 1
    jne .badargs
    mov r13, [r12 + SAT_NVARS]
    mov rax, [r12 + SAT_PROOF_USED]
    cmp rax, [r12 + SAT_PROOF_CAP]
    ja .invalid
    mov rdx, [r12 + SAT_PROOF_BASE]
    cmp rdx, rax
    ja .invalid
    ; mark every clause id as not yet proven
    mov rdi, [r12 + SAT_POFF]
    mov rcx, [r12 + SAT_MAXCLAUSES]
    mov eax, 0xffffffff
    cld
    rep stosd
    xor r14, r14
    xor r15d, r15d
.parse:
    cmp r14, [r12 + SAT_PROOF_USED]
    jae .finish
    mov rax, [r12 + SAT_PROOF_USED]
    sub rax, r14
    cmp rax, 16
    jb .invalid
    mov r8, [r12 + SAT_PROOF]
    add r8, r14
    mov [rsp + 16], r8
    mov eax, [r8 + 0]
    mov [rsp + 24], eax
    mov eax, [r8 + 4]
    mov [rsp + 28], eax
    mov eax, [r8 + 8]
    mov [rsp + 32], eax
    mov eax, [rsp + 24]
    cmp rax, r13
    ja .invalid
    mov eax, [rsp + 24]
    shl rax, 2
    mov edx, [rsp + 28]
    shl rdx, 2
    add rax, rdx
    jc .invalid
    add rax, 16
    jc .invalid
    mov [rsp + 8], rax
    mov rcx, [r12 + SAT_PROOF_USED]
    sub rcx, r14
    cmp rax, rcx
    ja .invalid
    cmp dword [rsp + 24], 0
    jne .learned_record
    cmp dword [rsp + 32], SAT_RECORD_END
    jne .invalid
    mov rax, [r12 + SAT_PROOF_BASE]
    cmp r14, rax
    jb .record_ok
    jmp .rup
.learned_record:
    mov eax, [rsp + 32]
    cmp rax, [r12 + SAT_NCLAUSES]
    jb .invalid
    cmp rax, [r12 + SAT_NTOTAL]
    jae .invalid
    mov rdx, [r12 + SAT_CSTATE]
    movzx ecx, byte [rdx + rax]
    test ecx, ecx
    jz .invalid
    mov rdx, [r12 + SAT_POFF]
    cmp dword [rdx + rax*4], 0xffffffff
    jne .invalid
    mov ecx, r14d
    mov [rdx + rax*4], ecx
    mov rdx, [r12 + SAT_OFF2]
    mov ecx, [rdx + rax*4]
    mov esi, [rdx + rax*4 + 4]
    sub esi, ecx
    cmp esi, [rsp + 24]
    jne .invalid
    xor ebx, ebx
.cmp_lits:
    cmp ebx, [rsp + 24]
    jae .rup
    lea r8, [rcx + rbx]
    mov rdx, [r12 + SAT_ARENA]
    mov edx, [rdx + r8*4]
    mov r9, [rsp + 16]
    cmp edx, [r9 + 16 + rbx*4]
    jne .invalid
    inc ebx
    jmp .cmp_lits
.rup:
    mov rdi, [r12 + SAT_SEEN]
    mov rcx, r13
    xor eax, eax
    cld
    rep stosb
    mov dword [rsp + 76], 0
    xor ebx, ebx
.assign_lits:
    cmp ebx, [rsp + 24]
    jae .hints
    mov r8, [rsp + 16]
    mov esi, [r8 + 16 + rbx*4]
    test esi, esi
    jz .invalid
    mov eax, esi
    test eax, eax
    jns .al_abs
    neg eax
.al_abs:
    dec eax
    cmp rax, r13
    jae .invalid
    mov edx, 2
    test esi, esi
    jns .al_want
    mov edx, 1
.al_want:
    cmp dword [rsp + 76], 0
    jne .al_next
    mov r9, [r12 + SAT_SEEN]
    movzx ecx, byte [r9 + rax]
    test ecx, ecx
    jz .al_set
    cmp ecx, edx
    je .al_next
    mov dword [rsp + 76], 1
    jmp .al_next
.al_set:
    mov [r9 + rax], dl
.al_next:
    inc ebx
    jmp .assign_lits
.hints:
    cmp dword [rsp + 76], 0
    jne .record_ok
    mov dword [rsp + 72], 0
    mov dword [rsp + 40], 0
.hint_loop:
    mov eax, [rsp + 40]
    cmp eax, [rsp + 28]
    jae .hints_done
    mov r8, [rsp + 16]
    mov ecx, [rsp + 24]
    lea rdx, [rcx*4 + 16]
    add rdx, r8
    mov r9d, [rsp + 40]
    mov eax, [rdx + r9*4]
    mov [rsp + 36], eax
    test eax, SAT_ASSUMP_BIT
    jz .clause_ref
    mov edx, eax
    and edx, 0x7fffffff
    test edx, edx
    jz .invalid
    mov ecx, edx
    shr ecx, 1
    test ecx, ecx
    jz .invalid
    cmp ecx, r13d
    ja .invalid
    mov eax, ecx
    test edx, 1
    jz .assum_lit
    neg eax
.assum_lit:
    mov [rsp + 80], eax
    xor ebx, ebx
.find_assum:
    cmp rbx, [r12 + SAT_ASSUMP_N]
    jae .invalid
    mov rdx, [r12 + SAT_ASSUMP]
    cmp eax, [rdx + rbx*4]
    je .assum_found
    inc rbx
    jmp .find_assum
.assum_found:
    lea rdx, [rsp + 80]
    mov [rsp + 48], rdx
    mov dword [rsp + 56], 1
    jmp .eval_clause
.clause_ref:
    mov eax, [rsp + 36]
    cmp rax, [r12 + SAT_NTOTAL]
    jae .invalid
    mov rdx, [r12 + SAT_CSTATE]
    cmp byte [rdx + rax], 0
    je .invalid
    cmp rax, [r12 + SAT_NCLAUSES]
    jb .clause_ok
    mov rdx, [r12 + SAT_POFF]
    cmp dword [rdx + rax*4], 0xffffffff
    je .invalid
.clause_ok:
    mov rdx, [r12 + SAT_OFF2]
    mov ecx, [rdx + rax*4]
    mov edx, [rdx + rax*4 + 4]
    sub edx, ecx
    mov [rsp + 56], edx
    mov rdx, [r12 + SAT_ARENA]
    lea rdx, [rdx + rcx*4]
    mov [rsp + 48], rdx
.eval_clause:
    xor ebx, ebx
    xor ebp, ebp
    mov dword [rsp + 64], 0
    mov dword [rsp + 68], 0
.eval_loop:
    cmp ebx, [rsp + 56]
    jae .eval_done
    mov r8, [rsp + 48]
    mov esi, [r8 + rbx*4]
    test esi, esi
    jz .invalid
    mov eax, esi
    test eax, eax
    jns .ev_abs
    neg eax
.ev_abs:
    dec eax
    cmp rax, r13
    jae .invalid
    mov r9, [r12 + SAT_SEEN]
    movzx ecx, byte [r9 + rax]
    test ecx, ecx
    jnz .ev_assigned
    inc ebp
    mov [rsp + 64], esi
    jmp .eval_next
.ev_assigned:
    test esi, esi
    js .ev_neg
    cmp ecx, 1
    jne .eval_next
    mov dword [rsp + 68], 1
    jmp .eval_next
.ev_neg:
    cmp ecx, 2
    jne .eval_next
    mov dword [rsp + 68], 1
.eval_next:
    inc ebx
    jmp .eval_loop
.eval_done:
    cmp dword [rsp + 68], 0
    jne .hint_next
    test ebp, ebp
    jz .conflict_found
    cmp ebp, 1
    jne .invalid
    mov esi, [rsp + 64]
    mov eax, esi
    test eax, eax
    jns .un_abs
    neg eax
.un_abs:
    dec eax
    mov edx, 1
    test esi, esi
    jns .un_set
    mov edx, 2
.un_set:
    mov r9, [r12 + SAT_SEEN]
    mov [r9 + rax], dl
.hint_next:
    inc dword [rsp + 40]
    jmp .hint_loop
.conflict_found:
    mov dword [rsp + 72], 1
.hints_done:
    cmp dword [rsp + 72], 0
    je .invalid
    cmp dword [rsp + 24], 0
    jne .record_ok
    mov r15d, 1
.record_ok:
    mov rax, [rsp + 8]
    add r14, rax
    jmp .parse
.finish:
    test r15d, r15d
    jz .invalid
    mov eax, 1
    jmp .out
.invalid:
    xor eax, eax
    jmp .out
.badargs:
    mov eax, -1
.out:
    add rsp, 128
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
