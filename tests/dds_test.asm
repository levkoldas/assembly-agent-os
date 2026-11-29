; Independent DDSketch relative-error quantile tests.
format ELF64
use64
include '../lib/statistics/dds_u64.inc'
extrn dds_init
extrn dds_add
extrn dds_quantile
extrn dds_merge
extrn dds_count

section '.text' executable
public _start
_start:
    cld

    ; Invalid alpha.
    lea rdi, [ctx]
    lea rsi, [bins]
    mov edx, 4096
    movsd xmm0, [d_zero]
    call dds_init
    test eax, eax
    jz fail1
    lea rdi, [ctx]
    lea rsi, [bins]
    mov edx, 4096
    movsd xmm0, [d_one]
    call dds_init
    test eax, eax
    jz fail1
    lea rdi, [ctx]
    lea rsi, [bins]
    mov edx, 4096
    movsd xmm0, [d_nan]
    call dds_init
    test eax, eax
    jz fail1

    lea rdi, [ctx]
    lea rsi, [bins]
    mov edx, 4096
    movsd xmm0, [d_alpha]
    call dds_init
    test eax, eax
    jnz fail2

    ; Five zeros.
    xor r12d, r12d
.zeros:
    cmp r12d, 5
    jae .values
    lea rdi, [ctx]
    xor esi, esi
    call dds_add
    test eax, eax
    jnz fail2
    inc r12d
    jmp .zeros

.values:
    mov r12d, 1
.vloop:
    cmp r12d, 1000
    ja .count_check
    lea rdi, [ctx]
    mov rsi, r12
    call dds_add
    test eax, eax
    jnz fail3
    inc r12d
    jmp .vloop

.count_check:
    lea rdi, [ctx]
    call dds_count
    cmp rax, 1005
    jne fail3

    ; Zero ranks are exact.
    xor r12d, r12d
.zrank:
    inc r12d
    cmp r12d, 5
    ja .accuracy
    lea rdi, [ctx]
    mov rsi, r12
    lea rdx, [out_value]
    call dds_quantile
    test eax, eax
    jnz fail4
    cmp qword [out_value], 0
    jne fail4
    jmp .zrank

    ; Every single-count rank is within 1.5% of its value.
.accuracy:
    mov r12d, 1
.arank:
    cmp r12d, 1000
    ja .bad_ranks
    lea rdi, [ctx]
    lea rsi, [r12 + 5]
    lea rdx, [out_value]
    call dds_quantile
    test eax, eax
    jnz fail4
    mov rax, [out_value]
    mov rcx, r12
    sub rax, rcx
    jae .abs_ok
    neg rax
.abs_ok:
    imul rax, rax, 100
    mov rdx, r12
    add rdx, 100
    cmp rax, rdx
    ja fail4
    inc r12d
    jmp .arank

.bad_ranks:
    lea rdi, [ctx]
    xor esi, esi
    lea rdx, [out_value]
    call dds_quantile
    test eax, eax
    jz fail4
    lea rdi, [ctx]
    mov rsi, 1006
    lea rdx, [out_value]
    call dds_quantile
    test eax, eax
    jz fail4

    ; Merge a disjoint second sketch.
    lea rdi, [ctx2]
    lea rsi, [bins2]
    mov edx, 4096
    movsd xmm0, [d_alpha]
    call dds_init
    test eax, eax
    jnz fail5
    mov r12d, 1001
.mloop:
    cmp r12d, 2000
    ja .merge
    lea rdi, [ctx2]
    mov rsi, r12
    call dds_add
    test eax, eax
    jnz fail5
    inc r12d
    jmp .mloop
.merge:
    lea rdi, [ctx]
    lea rsi, [ctx2]
    call dds_merge
    test eax, eax
    jnz fail5
    lea rdi, [ctx]
    call dds_count
    cmp rax, 2005
    jne fail5
    ; Median of 1..2000 with five zeros is rank 1007.
    lea rdi, [ctx]
    mov rsi, 1007
    lea rdx, [out_value]
    call dds_quantile
    test eax, eax
    jnz fail5
    mov rax, [out_value]
    cmp rax, 990
    jb fail5
    cmp rax, 1010
    ja fail5

    ; Capacity exhaustion is an error, not a collapsed edge bucket.
    lea rdi, [ctx3]
    lea rsi, [bins3]
    mov edx, 2
    movsd xmm0, [d_alpha]
    call dds_init
    test eax, eax
    jnz fail6
    lea rdi, [ctx3]
    mov esi, 1
    call dds_add
    test eax, eax
    jnz fail6
    lea rdi, [ctx3]
    mov esi, 1000
    call dds_add
    test eax, eax
    jz fail6
    lea rdi, [ctx3]
    call dds_count
    cmp rax, 1
    jne fail6

    ; Different alpha values cannot merge.
    lea rdi, [ctx3]
    lea rsi, [bins3]
    mov edx, 2
    movsd xmm0, [d_alpha2]
    call dds_init
    test eax, eax
    jnz fail7
    lea rdi, [ctx]
    lea rsi, [ctx3]
    call dds_merge
    test eax, eax
    jz fail7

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
d_zero:  dq 0x0000000000000000
d_one:   dq 0x3FF0000000000000
d_nan:   dq 0x7FF8000000000000
d_alpha: dq 0x3F847AE147AE147B
d_alpha2: dq 0x3F947AE147AE147B

section '.bss' writeable align 64
ctx:      rb DDS_SIZE
ctx2:     rb DDS_SIZE
ctx3:     rb DDS_SIZE
bins:     rq 4096
bins2:    rq 4096
bins3:    rq 2
out_value: rq 1
