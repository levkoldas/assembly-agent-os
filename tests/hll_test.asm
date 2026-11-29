; Independent dense HyperLogLog tests.
format ELF64
use64
include '../lib/statistics/hll.inc'
extrn hll_init
extrn hll_clear
extrn hll_add
extrn hll_merge
extrn hll_estimate

section '.text' executable
public _start
_start:
    cld
    ; invalid precisions
    lea rdi, [ctx1]
    lea rsi, [regs1]
    mov edx, 3
    call hll_init
    cmp eax, 1
    jne fail1
    lea rdi, [ctx1]
    lea rsi, [regs1]
    mov edx, 17
    call hll_init
    cmp eax, 1
    jne fail1
    ; p=10 cardinality estimate
    lea rdi, [ctx1]
    lea rsi, [regs1]
    mov edx, 10
    call hll_init
    test eax, eax
    jnz fail1
    lea rdi, [ctx1]
    call hll_clear
    xor r12d, r12d
.add:
    cmp r12d, 1000
    jae .estimate
    lea rdi, [ctx1]
    mov rsi, r12
    add rsi, 0x100000
    call hll_add
    test eax, eax
    jnz fail2
    inc r12d
    jmp .add
.estimate:
    lea rdi, [ctx1]
    call hll_estimate
    movq xmm0, rax
    cvttsd2si rax, xmm0
    cmp rax, 850
    jb fail3
    cmp rax, 1150
    ja fail3

    ; duplicate insertions estimate near one
    lea rdi, [ctx2]
    lea rsi, [regs2]
    mov edx, 10
    call hll_init
    test eax, eax
    jnz fail1
    lea rdi, [ctx2]
    call hll_clear
    xor r12d, r12d
.dup:
    cmp r12d, 1000
    jae .dup_estimate
    lea rdi, [ctx2]
    mov esi, 42
    call hll_add
    test eax, eax
    jnz fail2
    inc r12d
    jmp .dup
.dup_estimate:
    lea rdi, [ctx2]
    call hll_estimate
    movq xmm0, rax
    cvttsd2si rax, xmm0
    cmp rax, 3
    ja fail4

    ; merge disjoint sets
    lea rdi, [ctx1]
    lea rsi, [regs1]
    mov edx, 10
    call hll_init
    lea rdi, [ctx1]
    call hll_clear
    lea rdi, [ctx2]
    lea rsi, [regs2]
    mov edx, 10
    call hll_init
    lea rdi, [ctx2]
    call hll_clear
    xor r12d, r12d
.first:
    cmp r12d, 500
    jae .second_start
    lea rdi, [ctx1]
    mov rsi, r12
    add rsi, 0x200000
    call hll_add
    test eax, eax
    jnz fail2
    inc r12d
    jmp .first
.second_start:
    xor r12d, r12d
.second:
    cmp r12d, 500
    jae .merge
    lea rdi, [ctx2]
    mov rsi, r12
    add rsi, 0x300000
    call hll_add
    test eax, eax
    jnz fail2
    inc r12d
    jmp .second
.merge:
    lea rdi, [ctx1]
    lea rsi, [ctx2]
    call hll_merge
    test eax, eax
    jnz fail5
    lea rdi, [ctx1]
    call hll_estimate
    movq xmm0, rax
    cvttsd2si rax, xmm0
    cmp rax, 850
    jb fail5
    cmp rax, 1150
    ja fail5

    ; empty and clear
    lea rdi, [ctx3]
    lea rsi, [regs3]
    mov edx, 8
    call hll_init
    test eax, eax
    jnz fail1
    lea rdi, [ctx3]
    call hll_estimate
    test rax, rax
    jnz fail6
    lea rdi, [ctx1]
    call hll_clear
    test eax, eax
    jnz fail6
    lea rdi, [ctx1]
    call hll_estimate
    test rax, rax
    jnz fail6
    ; small cardinality with linear counting
    xor r12d, r12d
.small:
    cmp r12d, 10
    jae .small_estimate
    lea rdi, [ctx3]
    mov rsi, r12
    add rsi, 0x400000
    call hll_add
    test eax, eax
    jnz fail2
    inc r12d
    jmp .small
.small_estimate:
    lea rdi, [ctx3]
    call hll_estimate
    movq xmm0, rax
    cvttsd2si rax, xmm0
    cmp rax, 5
    jb fail7
    cmp rax, 20
    ja fail7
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

section '.bss' writeable align 64
ctx1: rb HLL_SIZE
ctx2: rb HLL_SIZE
ctx3: rb HLL_SIZE
regs1: rb 1024
regs2: rb 1024
regs3: rb 256
result: rd 1
