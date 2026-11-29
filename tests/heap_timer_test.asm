; Independent randomized test for the intrusive 4-ary timer heap.
; Maintains a simple scan-based reference model and verifies heap order,
; stored indices, membership and the minimum after every operation.
format ELF64
use64
include '../lib/containers/heap_timer.inc'
extrn htimer_init
extrn htimer_insert
extrn htimer_remove
extrn htimer_change
extrn htimer_min
extrn htimer_count

CAP = 64

section '.text' executable
public _start
_start:
    cld
    ; records: deadline=0, tie=0, index=NONE
    lea rdi, [records]
    xor eax, eax
    mov ecx, CAP * 1
.init:
    mov [rdi + HTIMER_INDEX], dword HTIMER_NONE
    mov qword [rdi + HTIMER_DEADLINE], 0
    mov qword [rdi + HTIMER_TIE], 0
    add rdi, HTIMER_REC_SIZE
    loop .init
    lea rdi, [ctx]
    lea rsi, [slots]
    mov edx, CAP
    call htimer_init
    test eax, eax
    jnz fail_init

    mov dword [seed], 0x12345678
    mov dword [tie], 1
    mov dword [iter], 0
.step:
    call lcg
    mov eax, [rnd]
    shr eax, 8
    and eax, CAP - 1
    mov [id], eax
    mov eax, [rnd]
    and eax, 3
    cmp eax, 2
    je .do_remove
    cmp eax, 3
    je .do_change
    ; insert
    mov ebx, [id]
    lea rsi, [records]
    imul rax, rbx, HTIMER_REC_SIZE
    add rsi, rax
    cmp dword [rsi + HTIMER_INDEX], HTIMER_NONE
    jne .insert_expect_fail
    ; set values
    call lcg
    mov eax, [rnd]
    mov [rsi + HTIMER_DEADLINE], rax
    mov eax, [tie]
    mov [rsi + HTIMER_TIE], rax
    inc dword [tie]
    lea rdi, [ctx]
    imul rsi, rbx, HTIMER_REC_SIZE
    add rsi, records
    call htimer_insert
    test eax, eax
    jnz fail_insert
    lea rdi, [active]
    mov byte [rdi + rbx], 1
    jmp .validate
.insert_expect_fail:
    lea rdi, [ctx]
    imul rsi, rbx, HTIMER_REC_SIZE
    add rsi, records
    call htimer_insert
    test eax, eax
    jz fail_insert_dup
    jmp .validate
.do_remove:
    mov ebx, [id]
    lea rdi, [active]
    cmp byte [rdi + rbx], 0
    je .remove_inactive
    lea rdi, [ctx]
    imul rsi, rbx, HTIMER_REC_SIZE
    add rsi, records
    call htimer_remove
    test eax, eax
    jnz fail_remove
    lea rdi, [active]
    mov byte [rdi + rbx], 0
    jmp .validate
.remove_inactive:
    lea rdi, [ctx]
    imul rsi, rbx, HTIMER_REC_SIZE
    add rsi, records
    call htimer_remove
    test eax, eax
    jz fail_remove_inactive
    jmp .validate
.do_change:
    mov ebx, [id]
    lea rdi, [active]
    cmp byte [rdi + rbx], 0
    je .change_inactive
    call lcg
    mov eax, [rnd]
    lea rsi, [records]
    imul rdx, rbx, HTIMER_REC_SIZE
    add rsi, rdx
    mov [rsi + HTIMER_DEADLINE], rax
    lea rdi, [ctx]
    imul rsi, rbx, HTIMER_REC_SIZE
    add rsi, records
    call htimer_change
    test eax, eax
    jnz fail_change
    jmp .validate
.change_inactive:
    lea rdi, [ctx]
    imul rsi, rbx, HTIMER_REC_SIZE
    add rsi, records
    call htimer_change
    test eax, eax
    jz fail_change_inactive
.validate:
    call check_all
    test eax, eax
    jnz fail_model
    inc dword [iter]
    cmp dword [iter], 20000
    jb .step

    xor eax, eax
    jmp report

; lcg: seed = seed*1103515245 + 12345; rnd = seed.
lcg:
    mov eax, [seed]
    imul eax, eax, 1103515245
    add eax, 12345
    mov [seed], eax
    mov [rnd], eax
    ret

; check_all: verify context against the scan reference.  Returns EAX=0 ok.
check_all:
    push rbx
    push rbp
    push r12
    push r13
    lea rdi, [ctx]
    call htimer_count
    ; reference count
    xor ecx, ecx
    xor ebx, ebx
.count:
    cmp ebx, CAP
    jae .count_done
    lea rdi, [active]
    cmp byte [rdi + rbx], 0
    je .count_next
    inc ecx
.count_next:
    inc ebx
    jmp .count
.count_done:
    cmp ecx, eax
    jne .bad
    ; minimum
    call ref_min
    xor r12d, r12d
    cmp eax, -1
    je .min_ref
    imul r12, rax, HTIMER_REC_SIZE
    add r12, records
.min_ref:
    lea rdi, [ctx]
    call htimer_min
    cmp rax, r12
    jne .bad
    ; slots/index/heap property
    lea rdi, [ctx]
    mov eax, [rdi + HT_COUNT]
    mov r13d, eax
    xor ebx, ebx
.slot_loop:
    cmp ebx, r13d
    jae .ok
    lea rdi, [ctx]
    mov rsi, [rdi + HT_SLOTS]
    mov rax, [rsi + rbx*8]
    sub rax, records
    jb .bad
    xor edx, edx
    mov ecx, HTIMER_REC_SIZE
    div rcx
    test edx, edx
    jnz .bad
    mov ebp, eax
    cmp ebp, CAP
    jae .bad
    lea rsi, [records]
    imul rax, rbp, HTIMER_REC_SIZE
    add rsi, rax
    cmp [rsi + HTIMER_INDEX], ebx
    jne .bad
    lea rax, [active]
    cmp byte [rax + rbp], 0
    je .bad
    ; four children
    lea r12d, [rbx*4 + 1]
.child:
    cmp r12d, r13d
    jae .next
    lea eax, [rbx*4 + 5]
    cmp r12d, eax
    jae .next
    mov edi, r12d
    mov esi, ebx
    call check_pair
    test eax, eax
    jnz .bad
    inc r12d
    jmp .child
.next:
    inc ebx
    jmp .slot_loop
.ok:
    xor eax, eax
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad:
    mov eax, 1
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; check_pair(esi=parent pos, edi=child pos): EAX=1 if parent > child.
check_pair:
    lea rax, [ctx]
    mov r8, [rax + HT_SLOTS]
    mov r9, [r8 + rsi*8]
    mov r10, [r8 + rdi*8]
    mov r11, [r9 + HTIMER_DEADLINE]
    mov rcx, [r9 + HTIMER_TIE]
    mov r8, r10
    mov rax, [r8 + HTIMER_DEADLINE]
    cmp r11, rax
    ja .viol
    jb .fine
    cmp rcx, [r8 + HTIMER_TIE]
    ja .viol
.fine:
    xor eax, eax
    ret
.viol:
    mov eax, 1
    ret

; ref_min: scan active records, return id or -1 in EAX.
ref_min:
    push rbx
    push rbp
    mov ebp, -1
    xor ebx, ebx
    lea r9, [active]
.scan:
    cmp ebx, CAP
    jae .done
    cmp byte [r9 + rbx], 0
    je .next
    cmp ebp, -1
    je .take
    lea rax, [records]
    imul rdx, rbx, HTIMER_REC_SIZE
    mov rsi, [rax + rdx + HTIMER_DEADLINE]
    mov r8, [rax + rdx + HTIMER_TIE]
    imul rdx, rbp, HTIMER_REC_SIZE
    mov r10, [rax + rdx + HTIMER_DEADLINE]
    mov r11, [rax + rdx + HTIMER_TIE]
    cmp rsi, r10
    jb .take
    ja .next
    cmp r8, r11
    jae .next
.take:
    mov ebp, ebx
.next:
    inc ebx
    jmp .scan
.done:
    mov eax, ebp
    pop rbp
    pop rbx
    ret

fail_init: mov eax, 1
    jmp report
fail_insert: mov eax, 2
    jmp report
fail_insert_dup: mov eax, 3
    jmp report
fail_remove: mov eax, 4
    jmp report
fail_remove_inactive: mov eax, 5
    jmp report
fail_change: mov eax, 6
    jmp report
fail_change_inactive: mov eax, 7
    jmp report
fail_model: mov eax, 8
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

section '.data' writeable align 16
ctx:     rb HT_CTX_SIZE
active:  rb CAP
seed:    rd 1
rnd:     rd 1
tie:     rd 1
iter:    rd 1
id:      rd 1
result:  rd 1
align 16
slots:   rq CAP
records: rb CAP * HTIMER_REC_SIZE
