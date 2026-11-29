; Independent signed DDSketch tests.
format ELF64
use64
include '../lib/statistics/dds_i64.inc'
extrn dds_i64_init
extrn dds_i64_add
extrn dds_i64_quantile
extrn dds_i64_merge
extrn dds_i64_count

section '.text' executable
public _start
_start:
    cld

    lea rdi, [ctx]
    lea rsi, [pos_bins]
    lea rdx, [neg_bins]
    mov ecx, 4096
    movsd xmm0, [d_alpha]
    call dds_i64_init
    test eax, eax
    jnz fail1

    ; -5, -2, 0, 1, 3
    lea rdi, [ctx]
    mov rsi, -5
    call dds_i64_add
    test eax, eax
    jnz fail2
    lea rdi, [ctx]
    mov rsi, -2
    call dds_i64_add
    test eax, eax
    jnz fail2
    lea rdi, [ctx]
    xor esi, esi
    call dds_i64_add
    test eax, eax
    jnz fail2
    lea rdi, [ctx]
    mov esi, 1
    call dds_i64_add
    test eax, eax
    jnz fail2
    lea rdi, [ctx]
    mov esi, 3
    call dds_i64_add
    test eax, eax
    jnz fail2

    lea rdi, [ctx]
    call dds_i64_count
    cmp rax, 5
    jne fail3

    ; Ascending order: -5, -2, 0, 1, 3.
    lea rdi, [ctx]
    mov esi, 1
    lea rdx, [out_value]
    call dds_i64_quantile
    test eax, eax
    jnz fail4
    cmp qword [out_value], -5
    jne fail4
    lea rdi, [ctx]
    mov esi, 2
    lea rdx, [out_value]
    call dds_i64_quantile
    test eax, eax
    jnz fail4
    cmp qword [out_value], -2
    jne fail4
    lea rdi, [ctx]
    mov esi, 3
    lea rdx, [out_value]
    call dds_i64_quantile
    test eax, eax
    jnz fail4
    cmp qword [out_value], 0
    jne fail4
    lea rdi, [ctx]
    mov esi, 4
    lea rdx, [out_value]
    call dds_i64_quantile
    test eax, eax
    jnz fail4
    cmp qword [out_value], 1
    jne fail4
    lea rdi, [ctx]
    mov esi, 5
    lea rdx, [out_value]
    call dds_i64_quantile
    test eax, eax
    jnz fail4
    cmp qword [out_value], 3
    jne fail4

    ; Ranks 0 and 6 are out of range.
    lea rdi, [ctx]
    xor esi, esi
    lea rdx, [out_value]
    call dds_i64_quantile
    test eax, eax
    jz fail4
    lea rdi, [ctx]
    mov esi, 6
    lea rdx, [out_value]
    call dds_i64_quantile
    test eax, eax
    jz fail4

    ; Merge -4, 0, 6: -5 -4 -2 0 0 1 3 6.
    lea rdi, [ctx2]
    lea rsi, [pos_bins2]
    lea rdx, [neg_bins2]
    mov ecx, 4096
    movsd xmm0, [d_alpha]
    call dds_i64_init
    test eax, eax
    jnz fail5
    lea rdi, [ctx2]
    mov rsi, -4
    call dds_i64_add
    test eax, eax
    jnz fail5
    lea rdi, [ctx2]
    xor esi, esi
    call dds_i64_add
    test eax, eax
    jnz fail5
    lea rdi, [ctx2]
    mov esi, 6
    call dds_i64_add
    test eax, eax
    jnz fail5

    lea rdi, [ctx]
    lea rsi, [ctx2]
    call dds_i64_merge
    test eax, eax
    jnz fail5
    lea rdi, [ctx]
    call dds_i64_count
    cmp rax, 8
    jne fail5

    lea rdi, [ctx]
    mov esi, 2
    lea rdx, [out_value]
    call dds_i64_quantile
    test eax, eax
    jnz fail5
    cmp qword [out_value], -4
    jne fail5
    lea rdi, [ctx]
    mov esi, 5
    lea rdx, [out_value]
    call dds_i64_quantile
    test eax, eax
    jnz fail5
    cmp qword [out_value], 0
    jne fail5
    lea rdi, [ctx]
    mov esi, 8
    lea rdx, [out_value]
    call dds_i64_quantile
    test eax, eax
    jnz fail5
    cmp qword [out_value], 6
    jne fail5

    ; INT64_MIN survives as a negated magnitude.
    lea rdi, [ctx3]
    lea rsi, [pos_bins3]
    lea rdx, [neg_bins3]
    mov ecx, 4096
    movsd xmm0, [d_alpha]
    call dds_i64_init
    test eax, eax
    jnz fail6
    lea rdi, [ctx3]
    mov rsi, 0x8000000000000000
    call dds_i64_add
    test eax, eax
    jnz fail6
    lea rdi, [ctx3]
    mov esi, 1
    lea rdx, [out_value]
    call dds_i64_quantile
    test eax, eax
    jnz fail6
    mov rcx, 0x8000000000000000
    cmp qword [out_value], rcx
    jne fail6

    ; A self-merge and an invalid context are rejected.
    lea rdi, [ctx]
    mov rsi, rdi
    call dds_i64_merge
    test eax, eax
    jz fail7
    xor edi, edi
    mov esi, 1
    call dds_i64_add
    test eax, eax
    jz fail7
    xor edi, edi
    call dds_i64_count
    cmp rax, -1
    jne fail7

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
    jmp fail
fail6:
    mov eax, 6
    jmp fail
fail7:
    mov eax, 7
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
d_alpha: dq 0x3F847AE147AE147B

section '.bss' writeable align 64
ctx:       rb DDSI_SIZE
ctx2:      rb DDSI_SIZE
ctx3:      rb DDSI_SIZE
pos_bins:  rq 4096
neg_bins:  rq 4096
pos_bins2: rq 4096
neg_bins2: rq 4096
pos_bins3: rq 4096
neg_bins3: rq 4096
out_value: rq 1
