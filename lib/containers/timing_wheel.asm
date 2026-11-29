; timing_wheel.asm - coarse expiry wheel with occupancy summaries.
;
; Advance moves nodes between buckets when their deadline is later than the
; tick being processed; due nodes are returned to the caller.  A bounded tick
; allowance prevents an unbounded catch-up burst after a long pause.

format ELF64
use64

include 'timing_wheel.inc'

public tw_init
public tw_insert
public tw_cancel
public tw_advance

section '.text' executable

; tw_link(rdi=ctx, esi=node, edx=bucket) - push node onto bucket head.
tw_link:
    mov r8, [rdi + TW_NODES]
    mov eax, esi
    imul rax, TW_NODE_SIZE
    mov r9, rax
    mov ecx, [rdi + TW_HEADS + rdx*4]
    mov [r8 + r9 + TW_NEXT], ecx
    mov dword [r8 + r9 + TW_PREV], TW_TW_NONE
    mov [r8 + r9 + TW_BUCKET], edx
    cmp ecx, TW_TW_NONE
    je .head
    mov eax, ecx
    imul rax, TW_NODE_SIZE
    mov [r8 + rax + TW_PREV], esi
.head:
    mov [rdi + TW_HEADS + rdx*4], esi
    mov eax, edx
    shr eax, 6
    mov rcx, 1
    mov ecx, edx
    and ecx, 63
    mov r10, 1
    shl r10, cl
    or [rdi + TW_BITS + rax*8], r10
    ret

; tw_unlink(rdi=ctx, esi=node)
tw_unlink:
    mov r8, [rdi + TW_NODES]
    mov eax, esi
    imul rax, TW_NODE_SIZE
    mov r9, rax
    mov edx, [r8 + r9 + TW_BUCKET]
    mov ecx, [r8 + r9 + TW_PREV]
    mov eax, [r8 + r9 + TW_NEXT]
    cmp ecx, TW_TW_NONE
    jne .prev
    mov [rdi + TW_HEADS + rdx*4], eax
    jmp .next
.prev:
    mov r10, rcx
    imul r10, TW_NODE_SIZE
    mov [r8 + r10 + TW_NEXT], eax
.next:
    cmp eax, TW_TW_NONE
    je .bit
    mov r10, rax
    imul r10, TW_NODE_SIZE
    mov [r8 + r10 + TW_PREV], ecx
.bit:
    cmp dword [rdi + TW_HEADS + rdx*4], TW_TW_NONE
    jne .done
    mov eax, edx
    shr eax, 6
    mov ecx, edx
    and ecx, 63
    mov r10, 1
    shl r10, cl
    not r10
    and [rdi + TW_BITS + rax*8], r10
.done:
    ret

tw_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test edx, edx
    jz .bad
    mov [rdi + TW_NODES], rsi
    mov [rdi + TW_CAP], edx
    mov rax, rcx
    shr rax, 6
    mov [rdi + TW_TICK], rax
    lea rdi, [rdi + TW_HEADS]
    mov ecx, 256
    mov eax, TW_TW_NONE
    rep stosd
    ; occupancy words are the 32 bytes just after heads
    xor eax, eax
    mov ecx, 4
    rep stosq
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

tw_insert:
    test rdi, rdi
    jz .bad
    cmp esi, [rdi + TW_CAP]
    jae .bad
    mov r8, [rdi + TW_NODES]
    mov eax, esi
    imul rax, TW_NODE_SIZE
    cmp dword [r8 + rax + TW_ACTIVE], 0
    jne .bad
    mov ecx, 1
    mov [r8 + rax + TW_ACTIVE], ecx
    mov r9, [r8 + rax + TW_DEADLINE]
    shr r9, 6
    mov r10, [rdi + TW_TICK]
    inc r10
    cmp r9, r10
    jae .tick_ok
    mov r9, r10
.tick_ok:
    and r9d, 255
    mov edx, r9d
    ; link at head; tw_link preserves node record contents
    call tw_link
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

tw_cancel:
    test rdi, rdi
    jz .bad
    cmp esi, [rdi + TW_CAP]
    jae .bad
    mov r8, [rdi + TW_NODES]
    mov eax, esi
    imul rax, TW_NODE_SIZE
    cmp dword [r8 + rax + TW_ACTIVE], 0
    je .bad
    push rsi
    call tw_unlink
    pop rsi
    mov r8, [rdi + TW_NODES]
    mov eax, esi
    imul rax, TW_NODE_SIZE
    mov dword [r8 + rax + TW_ACTIVE], 0
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; tw_advance(rdi=ctx, rsi=now, edx=max_ticks, rcx=out, r8d=out_cap)
tw_advance:
    test rdi, rdi
    jz .zero
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov r12, rdi
    mov r13, rsi             ; now
    mov r14d, edx            ; max ticks
    mov r15, rcx             ; out
    mov ebp, r8d             ; out cap
    mov qword [rsp], 0       ; count
    mov qword [rsp + 8], 0   ; steps
    mov rbx, [r12 + TW_TICK]
    mov rax, r13
    shr rax, 6
    mov [rsp + 16], rax      ; target tick
.outer:
    mov rax, [rsp + 8]
    cmp eax, r14d
    jae .finish
    mov rax, [rsp + 16]
    cmp rbx, rax
    jae .finish
    inc rbx
    inc qword [rsp + 8]
    mov edx, ebx
    and edx, 255
    mov eax, edx
    shr eax, 6
    mov ecx, edx
    and ecx, 63
    mov r10, 1
    shl r10, cl
    test [r12 + TW_BITS + rax*8], r10
    jz .outer
    ; detach the bucket into a local singly-linked list
    mov r9d, [r12 + TW_HEADS + rdx*4]
    mov dword [r12 + TW_HEADS + rdx*4], TW_TW_NONE
    not r10
    and [r12 + TW_BITS + rax*8], r10
    xor r11d, r11d            ; blocked flag
.process:
    cmp r9d, TW_TW_NONE
    je .bucket_done
    mov r8, [r12 + TW_NODES]
    mov eax, r9d
    imul rax, TW_NODE_SIZE
    mov r10, rax
    mov ecx, [r8 + r10 + TW_NEXT]  ; next in detached list
    ; due?
    mov rax, [r8 + r10 + TW_DEADLINE]
    cmp rax, r13
    ja .future
    cmp dword [rsp], ebp
    jb .due
    ; out of output capacity: requeue this and all remaining due nodes
    mov esi, r9d
    mov edx, ebx
    and edx, 255
    push rcx
    call tw_link
    pop rcx
    mov r9d, ecx
    mov r11d, 1
    jmp .process
.due:
    mov dword [r8 + r10 + TW_ACTIVE], 0
    mov eax, [rsp]
    mov [r15 + rax*4], r9d
    inc dword [rsp]
    mov r9d, ecx
    jmp .process
.future:
    ; reinsert into the bucket for max(deadline_tick, tick+1)
    mov rax, [r8 + r10 + TW_DEADLINE]
    shr rax, 6
    lea rdx, [rbx + 1]
    cmp rax, rdx
    jae .ftick
    mov rax, rdx
.ftick:
    and eax, 255
    mov edx, eax
    mov esi, r9d
    push rcx
    call tw_link
    pop rcx
    mov r9d, ecx
    jmp .process
.bucket_done:
    test r11d, r11d
    jz .outer
    dec rbx
    jmp .finish
.finish:
    mov [r12 + TW_TICK], rbx
    mov rax, [rsp]
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.zero:
    xor eax, eax
    ret
