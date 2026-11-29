; dag.asm - task graph validation and run reset (contract: dag.inc).
;
; No global state, no allocation; every array belongs to the caller.

format ELF64
use64

include 'dag.inc'

public dag_check
public dag_reset

section '.text' executable

; dag_check(rdi = nodes, esi = n, rdx = succ, ecx = nsucc_total,
;           r8 = work u32[2n]) -> eax DAG_*
; Pass 1 validates every successor range and counts in-degrees in work[0,n);
; pass 2 compares them with npred and seeds the ready queue work[n,2n) with
; the roots; Kahn's loop then retires nodes in queue order.  Every node is
; queued at most once, so the queue never exceeds n entries.
dag_check:
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov r12d, esi                   ; n
    mov r13, rdx                    ; succ
    mov r14d, ecx                   ; nsucc_total (zero-extended)
    mov r15, r8                     ; in-degree
    lea rbx, [r8 + r12*4]           ; ready queue
    xor r9d, r9d
.zero:
    cmp r9d, r12d
    jae .count
    mov dword [r15 + r9*4], 0
    inc r9d
    jmp .zero
.count:
    xor r9d, r9d
.count_node:
    cmp r9d, r12d
    jae .seed
    mov r10, r9
    shl r10, 5
    add r10, rdi
    mov eax, [r10 + DAG_NODE_SUCC_OFF]
    mov ecx, [r10 + DAG_NODE_NSUCC]
    lea r11, [rax + rcx]
    cmp r11, r14
    ja .range
.count_edge:
    test ecx, ecx
    jz .count_next
    mov r11d, [r13 + rax*4]
    cmp r11d, r12d
    jae .range
    inc dword [r15 + r11*4]
    inc eax
    dec ecx
    jmp .count_edge
.count_next:
    inc r9d
    jmp .count_node
.seed:
    xor r9d, r9d                    ; node
    xor r11d, r11d                  ; queue tail
.seed_node:
    cmp r9d, r12d
    jae .kahn
    mov r10, r9
    shl r10, 5
    mov eax, [r15 + r9*4]
    cmp eax, [rdi + r10 + DAG_NODE_NPRED]
    jne .pred
    test eax, eax
    jnz .seed_next
    mov [rbx + r11*4], r9d
    inc r11d
.seed_next:
    inc r9d
    jmp .seed_node
.kahn:
    xor r9d, r9d                    ; queue head = retired count
.retire:
    cmp r9d, r11d
    jae .done
    mov r10d, [rbx + r9*4]
    inc r9d
    shl r10, 5
    add r10, rdi
    mov eax, [r10 + DAG_NODE_SUCC_OFF]
    mov ecx, [r10 + DAG_NODE_NSUCC]
.release:
    test ecx, ecx
    jz .retire
    mov r10d, [r13 + rax*4]
    dec dword [r15 + r10*4]
    jnz .release_next
    mov [rbx + r11*4], r10d
    inc r11d
.release_next:
    inc eax
    dec ecx
    jmp .release
.done:
    xor eax, eax
    cmp r9d, r12d
    je .out
    mov eax, DAG_E_CYCLE
    jmp .out
.range:
    mov eax, DAG_E_RANGE
    jmp .out
.pred:
    mov eax, DAG_E_PRED
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; dag_reset(rdi = nodes, esi = n, rdx = remaining): remaining[i] = npred.
dag_reset:
    xor ecx, ecx
.next:
    cmp ecx, esi
    jae .out
    mov eax, ecx
    shl rax, 5
    mov eax, [rdi + rax + DAG_NODE_NPRED]
    mov [rdx + rcx*4], eax
    inc ecx
    jmp .next
.out:
    ret
