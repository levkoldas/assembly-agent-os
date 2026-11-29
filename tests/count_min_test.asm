; Independent Count-Min sketch tests.
format ELF64
use64
include '../lib/statistics/count_min.inc'
extrn cm_init
extrn cm_clear
extrn cm_add
extrn cm_estimate

section '.text' executable
public _start
_start:
    cld
    lea rdi, [ctx]
    lea rsi, [counters]
    xor edx, edx
    mov ecx, 16
    call cm_init
    cmp eax, 1
    jne fail1
    lea rdi, [ctx]
    lea rsi, [counters]
    mov edx, 4
    xor ecx, ecx
    call cm_init
    cmp eax, 1
    jne fail1
    lea rdi, [ctx]
    lea rsi, [counters]
    mov edx, 4
    mov ecx, 3
    call cm_init
    cmp eax, 1
    jne fail1
    lea rdi, [ctx]
    lea rsi, [counters]
    mov edx, 17
    mov ecx, 16
    call cm_init
    cmp eax, 1
    jne fail1
    lea rdi, [ctx]
    lea rsi, [counters]
    mov edx, 4
    mov ecx, 256
    call cm_init
    test eax, eax
    jnz fail1

    ; insert 500 weighted keys and maintain exact counts
    xor r12d, r12d
.add:
    cmp r12d, 500
    jae .check
    mov eax, r12d
    and eax, 7
    inc eax
    mov [exact + r12*4], eax
    lea rdi, [ctx]
    mov rsi, r12
    add rsi, 0x1000
    mov edx, eax
    call cm_add
    test eax, eax
    jnz fail2
    inc r12d
    jmp .add
.check:
    xor r12d, r12d
.verify:
    cmp r12d, 500
    jae .verify_done
    lea rdi, [ctx]
    mov rsi, r12
    add rsi, 0x1000
    call cm_estimate
    cmp eax, [exact + r12*4]
    jb fail3
    inc r12d
    jmp .verify
.verify_done:
    ; repeated updates of one key
    xor r12d, r12d
.rep:
    cmp r12d, 100
    jae .rep_done
    lea rdi, [ctx]
    mov esi, 777
    mov edx, 1
    call cm_add
    test eax, eax
    jnz fail2
    inc r12d
    jmp .rep
.rep_done:
    lea rdi, [ctx]
    mov esi, 777
    call cm_estimate
    cmp rax, 100
    jb fail3

    ; saturation and clear on a second context
    lea rdi, [ctx2]
    lea rsi, [counters2]
    mov edx, 2
    mov ecx, 16
    call cm_init
    test eax, eax
    jnz fail1
    lea rdi, [ctx2]
    mov esi, 42
    mov edx, 0xFFFFFFFE
    call cm_add
    test eax, eax
    jnz fail4
    lea rdi, [ctx2]
    mov esi, 42
    mov edx, 2
    call cm_add
    cmp eax, 1
    jne fail4
    lea rdi, [ctx2]
    mov esi, 42
    call cm_estimate
    cmp eax, 0xFFFFFFFF
    jne fail4
    lea rdi, [ctx2]
    call cm_clear
    test eax, eax
    jnz fail5
    lea rdi, [ctx2]
    mov esi, 42
    call cm_estimate
    test rax, rax
    jnz fail5
    ; zero amount is a no-op
    lea rdi, [ctx2]
    mov esi, 42
    xor edx, edx
    call cm_add
    test eax, eax
    jnz fail4
    lea rdi, [ctx2]
    mov esi, 42
    call cm_estimate
    test rax, rax
    jnz fail5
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
ctx: rb CM_SIZE
ctx2: rb CM_SIZE
counters: rd 4 * 256
counters2: rd 2 * 16
exact: rd 500
result: rd 1
