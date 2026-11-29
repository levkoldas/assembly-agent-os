; Independent integer alias-table tests.
format ELF64
use64
include '../lib/statistics/alias_u64.inc'
extrn alias_build
extrn alias_sample
extrn alias_reset

section '.text' executable
public _start
_start:
    cld

    ; Wrong n and zero-total rejection.
    lea rdi, [ctx]
    lea rsi, [weights_eq]
    xor edx, edx
    lea rcx, [prob]
    lea r8, [alias]
    lea r9, [work]
    call alias_build
    test eax, eax
    jz fail1
    cmp dword [ctx + AL_VALID], 0
    jne fail1

    lea rdi, [ctx]
    lea rsi, [weights_eq]
    mov edx, 65537
    lea rcx, [prob]
    lea r8, [alias]
    lea r9, [work]
    call alias_build
    test eax, eax
    jz fail1

    ; Sample before a successful build is invalid.
    lea rdi, [ctx]
    lea rsi, [rng]
    call alias_sample
    cmp rax, -1
    jne fail1

    ; Uniform weights.
    lea rdi, [ctx]
    lea rsi, [weights_eq]
    mov edx, 4
    lea rcx, [prob]
    lea r8, [alias]
    lea r9, [work]
    call alias_build
    test eax, eax
    jnz fail2
    cmp qword [ctx + AL_TOTAL], 4
    jne fail2
    cmp dword [ctx + AL_N], 4
    jne fail2

    ; Table invariants.
    xor r12d, r12d
.inv:
    cmp r12d, 4
    jae .uniform
    mov rax, [prob + r12*8]
    cmp rax, 4
    ja fail2
    mov ecx, [alias + r12*4]
    cmp ecx, 4
    jae fail2
    inc r12d
    jmp .inv

.uniform:
    xor r12d, r12d
    mov qword [rng], 0x12345678
.uloop:
    cmp r12d, 4000
    jae .ucheck
    lea rdi, [ctx]
    lea rsi, [rng]
    call alias_sample
    cmp rax, 4
    jae fail2
    inc qword [counts + rax*8]
    inc r12d
    jmp .uloop
.ucheck:
    xor r12d, r12d
.uc:
    cmp r12d, 4
    jae .singleton
    mov rax, [counts + r12*8]
    cmp rax, 800
    jb fail2
    cmp rax, 1200
    ja fail2
    inc r12d
    jmp .uc

.singleton:
    lea rdi, [ctx]
    lea rsi, [weights_one]
    mov edx, 4
    lea rcx, [prob]
    lea r8, [alias]
    lea r9, [work]
    call alias_build
    test eax, eax
    jnz fail3
    cmp qword [ctx + AL_TOTAL], 1
    jne fail3
    xor r12d, r12d
.sloop:
    cmp r12d, 200
    jae .weighted
    lea rdi, [ctx]
    lea rsi, [rng]
    call alias_sample
    cmp rax, 1
    jne fail3
    inc r12d
    jmp .sloop

.weighted:
    lea rdi, [ctx]
    lea rsi, [weights_mix]
    mov edx, 4
    lea rcx, [prob]
    lea r8, [alias]
    lea r9, [work]
    call alias_build
    test eax, eax
    jnz fail4
    cmp qword [ctx + AL_TOTAL], 10
    jne fail4
    xor r12d, r12d
    mov rax, 0x0DEADBEEF
    mov [rng], rax
    mov qword [counts], 0
    mov qword [counts + 8], 0
    mov qword [counts + 16], 0
    mov qword [counts + 24], 0
.wloop:
    cmp r12d, 4000
    jae .wcheck
    lea rdi, [ctx]
    lea rsi, [rng]
    call alias_sample
    cmp rax, 4
    jae fail4
    inc qword [counts + rax*8]
    inc r12d
    jmp .wloop
.wcheck:
    ; Expected counts are 400, 800, 1200 and 1600.
    mov rax, [counts]
    cmp rax, 340
    jb fail4
    cmp rax, 460
    ja fail4
    mov rax, [counts + 8]
    cmp rax, 730
    jb fail4
    cmp rax, 870
    ja fail4
    mov rax, [counts + 16]
    cmp rax, 1120
    jb fail4
    cmp rax, 1280
    ja fail4
    mov rax, [counts + 24]
    cmp rax, 1500
    jb fail4
    cmp rax, 1700
    ja fail4

    ; A reset table rejects sampling.
    lea rdi, [ctx]
    call alias_reset
    test eax, eax
    jnz fail5
    lea rdi, [ctx]
    lea rsi, [rng]
    call alias_sample
    cmp rax, -1
    jne fail5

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

section '.rodata' align 8
weights_eq:  dd 1, 1, 1, 1
weights_one: dd 0, 1, 0, 0
weights_mix: dd 1, 2, 3, 4

section '.bss' writeable align 64
ctx:    rb AL_SIZE
prob:   rq 4
alias:  rd 4
work:   rb 64
rng:    rq 1
counts: rq 4
