; Independent Welford moments tests.
format ELF64
use64
include '../lib/statistics/welford.inc'
extrn welford_init
extrn welford_add
extrn welford_merge
extrn welford_count
extrn welford_mean
extrn welford_variance
extrn welford_sample_variance
extrn welford_min
extrn welford_max

section '.text' executable
public _start
_start:
    cld
    ; incremental statistics over all values
    lea rdi, [ctx_all]
    call welford_init
    test eax, eax
    jnz fail1
    xor r12d, r12d
.add_all:
    cmp r12d, 8
    jae .all_done
    lea rdi, [ctx_all]
    mov rsi, [values + r12*8]
    call welford_add
    cmp eax, 1
    jne fail1
    inc r12d
    jmp .add_all
.all_done:
    lea rdi, [ctx_all]
    call welford_count
    cmp rax, 8
    jne fail2
    lea rdi, [ctx_all]
    call welford_mean
    cmp rax, [exp_mean]
    jne fail3
    lea rdi, [ctx_all]
    call welford_variance
    cmp rax, [exp_var]
    jne fail4
    lea rdi, [ctx_all]
    call welford_sample_variance
    cmp rax, [exp_sample]
    jne fail5
    lea rdi, [ctx_all]
    call welford_min
    cmp rax, [exp_min]
    jne fail6
    lea rdi, [ctx_all]
    call welford_max
    cmp rax, [exp_max]
    jne fail6

    ; merge two independently built halves
    lea rdi, [ctx_a]
    call welford_init
    lea rdi, [ctx_b]
    call welford_init
    lea rdi, [ctx_c]
    call welford_init
    xor r12d, r12d
.add_a:
    cmp r12d, 4
    jae .add_b_start
    lea rdi, [ctx_a]
    mov rsi, [values + r12*8]
    call welford_add
    cmp eax, 1
    jne fail1
    inc r12d
    jmp .add_a
.add_b_start:
    mov r12d, 4
.add_b:
    cmp r12d, 8
    jae .merge
    lea rdi, [ctx_b]
    mov rsi, [values + r12*8]
    call welford_add
    cmp eax, 1
    jne fail1
    inc r12d
    jmp .add_b
.merge:
    lea rdi, [ctx_c]
    lea rsi, [ctx_a]
    call welford_merge
    cmp eax, 1
    jne fail7
    lea rdi, [ctx_c]
    lea rsi, [ctx_b]
    call welford_merge
    cmp eax, 1
    jne fail7
    lea rdi, [ctx_c]
    call welford_count
    cmp rax, 8
    jne fail7
    lea rdi, [ctx_c]
    call welford_mean
    cmp rax, [exp_mean]
    jne fail7
    lea rdi, [ctx_c]
    call welford_variance
    cmp rax, [exp_mvar]
    jne fail7
    lea rdi, [ctx_c]
    call welford_sample_variance
    cmp rax, [exp_msample]
    jne fail7
    lea rdi, [ctx_c]
    call welford_min
    cmp rax, [exp_min]
    jne fail7
    lea rdi, [ctx_c]
    call welford_max
    cmp rax, [exp_max]
    jne fail7

    ; empty context accessors and empty-source merge
    lea rdi, [ctx_empty]
    call welford_init
    lea rdi, [ctx_empty]
    call welford_count
    test rax, rax
    jnz fail8
    lea rdi, [ctx_empty]
    call welford_mean
    test rax, rax
    jnz fail8
    lea rdi, [ctx_empty]
    call welford_variance
    test rax, rax
    jnz fail8
    lea rdi, [ctx_empty]
    call welford_min
    test rax, rax
    jnz fail8
    lea rdi, [ctx_c]
    lea rsi, [ctx_empty]
    call welford_merge
    cmp eax, 1
    jne fail8
    lea rdi, [ctx_c]
    call welford_count
    cmp rax, 8
    jne fail8

    ; non-finite values are rejected without changing the context
    lea rdi, [ctx_all]
    mov rsi, 0x7FF8000000000000
    call welford_add
    test eax, eax
    jnz fail9
    lea rdi, [ctx_all]
    mov rsi, 0x7FF0000000000000
    call welford_add
    test eax, eax
    jnz fail9
    lea rdi, [ctx_all]
    call welford_count
    cmp rax, 8
    jne fail9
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

section '.rodata' align 16
exp_mean: dq 0x424D1A94A200B000
exp_var: dq 0x44C3DA329B63035A
exp_sample: dq 0x44C6B039D62803D5
exp_min: dq 0xC014000000000000
exp_max: dq 0x426D1A94A2002000
exp_mvar: dq 0x44C3DA329B630358
exp_msample: dq 0x44C6B039D62803D2
values: dq 0x3FF0000000000000, 0x4000000000000000, 0x4008000000000000
        dq 0x4010000000000000, 0x4014000000000000, 0x426D1A94A2000000
        dq 0x426D1A94A2002000, 0xC014000000000000

section '.bss' writeable align 16
ctx_all: rb WF_SIZE
ctx_a: rb WF_SIZE
ctx_b: rb WF_SIZE
ctx_c: rb WF_SIZE
ctx_empty: rb WF_SIZE
result: rd 1
