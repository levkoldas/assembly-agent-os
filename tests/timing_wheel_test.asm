; Timing wheel test: insertion, cancellation, bounded advance and output limits.
format ELF64
use64
include '../lib/containers/timing_wheel.inc'
extrn tw_init
extrn tw_insert
extrn tw_cancel
extrn tw_advance

N = 32
section '.text' executable
public _start
_start:
    cld
    ; nodes start inactive and zeroed (bss)
    lea rdi, [ctx]
    lea rsi, [nodes]
    mov edx, N
    xor ecx, ecx
    call tw_init
    test eax, eax
    jnz fail1
    ; deadlines: node i = 10 + i*37
    xor ebx, ebx
.fill:
    cmp ebx, N
    jae .inserted
    mov rax, rbx
    imul rax, 37
    add rax, 10
    mov rdx, rax
    mov rax, rbx
    imul rax, TW_NODE_SIZE
    mov [nodes + rax + TW_DEADLINE], rdx
    inc ebx
    jmp .fill
.inserted:
    xor ebx, ebx
.insert:
    cmp ebx, N
    jae .cancel_some
    lea rdi, [ctx]
    mov esi, ebx
    call tw_insert
    test eax, eax
    jnz fail2
    inc ebx
    jmp .insert
.cancel_some:
    ; cancel every fourth node
    xor ebx, ebx
.cancel:
    cmp ebx, N
    jae .first_advance
    test ebx, 3
    jnz .cnext
    lea rdi, [ctx]
    mov esi, ebx
    call tw_cancel
    test eax, eax
    jnz fail3
.cnext:
    inc ebx
    jmp .cancel
.first_advance:
    ; advance to 400 ticks; collect in batches of 5 to exercise output limits
    xor r15d, r15d           ; total collected
.advance_loop:
    lea rdi, [ctx]
    mov esi, 400
    mov edx, 100
    lea rcx, [outids]
    mov r8d, 5
    call tw_advance
    test rax, rax
    jz .advance_done
    mov r13d, eax
    xor ebx, ebx
.count_batch:
    cmp ebx, r13d
    jae .advance_loop
    mov edx, [outids + rbx*4]
    cmp edx, N
    jae fail4
    ; node must be active in the reference: not canceled, deadline <=400
    test edx, 3
    jz fail5
    mov rax, rdx
    imul rax, TW_NODE_SIZE
    cmp dword [nodes + rax + TW_ACTIVE], 0
    jne fail6
    mov rax, [nodes + rax + TW_DEADLINE]
    cmp rax, 400
    ja fail7
    inc r15d
    inc ebx
    jmp .count_batch
.advance_done:
    ; expected: deadlines <=400, excluding multiples of 4
    xor ebx, ebx
    xor r14d, r14d
.expected:
    cmp ebx, N
    jae .compare
    test ebx, 3
    jz .enext
    mov rax, rbx
    imul rax, 37
    add rax, 10
    cmp rax, 400
    ja .enext
    inc r14d
.enext:
    inc ebx
    jmp .expected
.compare:
    cmp r15d, r14d
    jne fail8
    ; collect the remaining (later) deadlines and require all 24 non-canceled
    ; nodes exactly once
.remaining:
    lea rdi, [ctx]
    mov esi, 100000
    mov edx, 100
    lea rcx, [outids]
    mov r8d, 5
    call tw_advance
    test rax, rax
    jz .remaining_done
    mov r13d, eax
    xor ebx, ebx
.rem_batch:
    cmp ebx, r13d
    jae .remaining
    mov edx, [outids + rbx*4]
    cmp edx, N
    jae fail9
    test edx, 3
    jz fail9
    mov rax, rdx
    imul rax, TW_NODE_SIZE
    cmp dword [nodes + rax + TW_ACTIVE], 0
    jne fail9
    mov rax, [nodes + rax + TW_DEADLINE]
    cmp rax, 100000
    ja fail9
    inc r15d
    inc ebx
    jmp .rem_batch
.remaining_done:
    cmp r15d, 24
    jne fail9
    ; out-of-range insert/cancel
    lea rdi, [ctx]
    mov esi, N
    call tw_insert
    cmp eax, 1
    jne fail10
    lea rdi, [ctx]
    xor esi, esi
    call tw_cancel
    cmp eax, 1
    jne fail11
    xor eax, eax
    jmp report
fail1: mov eax, 1
    jmp report
fail2: mov eax, 2
    jmp report
fail3: mov eax, 3
    jmp report
fail4: mov eax, 4
    jmp report
fail5: mov eax, 5
    jmp report
fail6: mov eax, 6
    jmp report
fail7: mov eax, 7
    jmp report
fail8: mov eax, 8
    jmp report
fail9: mov eax, 9
    jmp report
fail10: mov eax, 10
    jmp report
fail11: mov eax, 11
report:
    mov [result], eax
    mov eax, 1
    mov edi, 1
    lea rsi, [result]
    mov edx, 4
    syscall
    mov eax, 60
    mov edi, [result]
    syscall
section '.bss' writeable align 16
ctx:    rb TW_SIZE
nodes:  rb N * TW_NODE_SIZE
outids: rb 5 * 4
result: rd 1
