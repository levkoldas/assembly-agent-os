; Independent reservoir sampling tests (Algorithm R and skip/L).
format ELF64
use64
include '../lib/statistics/reservoir_u64.inc'
extrn reservoir_init
extrn reservoir_clear
extrn reservoir_add
extrn reservoir_skip
extrn reservoir_take
extrn reservoir_filled

section '.text' executable
public _start
_start:
    cld

    ; A short stream is retained completely.
    lea rdi, [ctx]
    lea rsi, [buf]
    mov edx, 8
    mov rcx, 1
    call reservoir_init
    test eax, eax
    jnz fail1
    xor r12d, r12d
.short_add:
    cmp r12d, 5
    jae .short_check
    lea rdi, [ctx]
    mov rsi, r12
    add rsi, 10
    call reservoir_add
    test eax, eax
    jnz fail1
    inc r12d
    jmp .short_add
.short_check:
    lea rdi, [ctx]
    call reservoir_filled
    cmp rax, 5
    jne fail1
    xor r12d, r12d
.short_vals:
    cmp r12d, 5
    jae .r_stream
    mov rax, [buf + r12*8]
    lea rcx, [r12 + 10]
    cmp rax, rcx
    jne fail1
    inc r12d
    jmp .short_vals

    ; Algorithm R: 100 distinct records into 8 slots.
.r_stream:
    lea rdi, [ctx]
    call reservoir_clear
    test eax, eax
    jnz fail2
    xor r12d, r12d
.r100:
    cmp r12d, 60
    jae .r100_check
    lea rdi, [ctx]
    mov rsi, r12
    call reservoir_add
    test eax, eax
    jnz fail2
    inc r12d
    jmp .r100
.r100_check:
    lea rdi, [ctx]
    call reservoir_filled
    cmp rax, 8
    jne fail2
    xor r15d, r15d
    xor r12d, r12d
.r100_unique:
    cmp r12d, 8
    jae .r_bias
    mov rax, [buf + r12*8]
    cmp rax, 60
    jae fail2
    bt r15, rax
    jc fail2
    bts r15, rax
    inc r12d
    jmp .r100_unique

    ; Algorithm R unbiasedness over 4000 independent streams.
.r_bias:
    mov qword [counts], 0
    mov qword [counts + 8], 0
    mov qword [counts + 16], 0
    mov qword [counts + 24], 0
    xor r13d, r13d
.r_trial:
    cmp r13d, 4000
    jae .r_bias_check
    lea rdi, [ctx]
    lea rsi, [buf]
    mov rcx, r13
    mov rax, 0x9E3779B1
    imul rcx, rax
    mov edx, 4
    call reservoir_init
    test eax, eax
    jnz fail3
    xor r12d, r12d
.r_feed:
    cmp r12d, 20
    jae .r_trial_done
    lea rdi, [ctx]
    mov rsi, r12
    call reservoir_add
    test eax, eax
    jnz fail3
    inc r12d
    jmp .r_feed
.r_trial_done:
    xor r12d, r12d
.r_collect:
    cmp r12d, 4
    jae .r_next_trial
    mov rax, [buf + r12*8]
    cmp rax, 20
    jae fail3
    inc qword [counts + rax*8]
    inc r12d
    jmp .r_collect
.r_next_trial:
    inc r13d
    jmp .r_trial
.r_bias_check:
    xor r12d, r12d
.r_bias_loop:
    cmp r12d, 20
    jae .l_test
    mov rax, [counts + r12*8]
    cmp rax, 600
    jb fail3
    cmp rax, 1000
    ja fail3
    inc r12d
    jmp .r_bias_loop

    ; Algorithm L skip interface, unbiasedness and uniqueness.
.l_test:
    lea rdi, [counts]
    xor eax, eax
    mov ecx, 20
    rep stosq
    xor r13d, r13d
.l_trial:
    cmp r13d, 4000
    jae .l_check
    lea rdi, [ctx]
    lea rsi, [buf]
    mov rcx, r13
    mov rax, 0x85EBCA77
    imul rcx, rax
    add rcx, 0x1234567
    mov edx, 4
    call reservoir_init
    test eax, eax
    jnz fail4
    xor r12d, r12d
.l_fill:
    cmp r12d, 4
    jae .l_skip_loop
    lea rdi, [ctx]
    mov rsi, r12
    call reservoir_add
    test eax, eax
    jnz fail4
    inc r12d
    jmp .l_fill
.l_skip_loop:
    lea rdi, [ctx]
    call reservoir_skip
    cmp rax, -1
    je fail4
    add r12, rax
    cmp r12, 20
    jae .l_trial_done
    lea rdi, [ctx]
    mov rsi, r12
    call reservoir_take
    test eax, eax
    jnz fail4
    inc r12
    jmp .l_skip_loop
.l_trial_done:
    xor r15d, r15d
    xor r12d, r12d
.l_collect:
    cmp r12d, 4
    jae .l_next_trial
    mov rax, [buf + r12*8]
    cmp rax, 20
    jae fail4
    bt r15, rax
    jc fail4
    bts r15, rax
    inc qword [counts + rax*8]
    inc r12d
    jmp .l_collect
.l_next_trial:
    inc r13d
    jmp .l_trial
.l_check:
    xor r12d, r12d
.l_check_loop:
    cmp r12d, 20
    jae .api_checks
    mov rax, [counts + r12*8]
    cmp rax, 550
    jb fail4
    cmp rax, 1050
    ja fail4
    inc r12d
    jmp .l_check_loop

    ; Invalid interface states are rejected.
.api_checks:
    lea rdi, [ctx]
    lea rsi, [buf]
    mov edx, 4
    xor ecx, ecx
    call reservoir_init
    test eax, eax
    jnz fail5
    lea rdi, [ctx]
    call reservoir_skip
    cmp rax, -1
    jne fail5
    lea rdi, [ctx]
    mov rsi, 0
    call reservoir_take
    test eax, eax
    jz fail5
    lea rdi, [ctx]
    xor esi, esi                ; zero is a legal record value
    call reservoir_add
    test eax, eax
    jnz fail5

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

section '.bss' writeable align 64
ctx:    rb RS_SIZE
buf:    rq 8
counts: rq 20
