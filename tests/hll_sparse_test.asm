; Sparse HLL register tests and dense conversion.
format ELF64
use64
include '../lib/statistics/hll_sparse.inc'
include '../lib/statistics/hll.inc'
extrn hll_sparse_init
extrn hll_sparse_add
extrn hll_sparse_merge
extrn hll_sparse_estimate
extrn hll_sparse_count
extrn hll_sparse_to_dense
extrn hll_init
extrn hll_clear
extrn hll_estimate

section '.text' executable
public _start
_start:
    cld
    ; Invalid precision and capacity.
    lea rdi, [sctx]
    lea rsi, [entries]
    mov edx, 2048
    mov ecx, 3
    call hll_sparse_init
    test eax, eax
    jz fail1
    lea rdi, [sctx]
    lea rsi, [entries]
    xor edx, edx
    mov ecx, 10
    call hll_sparse_init
    test eax, eax
    jz fail1

    lea rdi, [sctx]
    lea rsi, [entries]
    mov edx, 2048
    mov ecx, 10
    call hll_sparse_init
    test eax, eax
    jnz fail2
    xor r12d, r12d
.feed:
    cmp r12d, 1000
    jae .count
    lea rdi, [sctx]
    mov rsi, r12
    call hll_sparse_add
    test eax, eax
    jnz fail2
    inc r12d
    jmp .feed
.count:
    lea rdi, [sctx]
    call hll_sparse_count
    cmp rax, 1000
    ja fail3
    lea rdi, [sctx]
    call hll_sparse_estimate
    movq xmm0, rax
    cvttsd2si rax, xmm0
    cmp rax, 850
    jb fail3
    cmp rax, 1150
    ja fail3

    ; Duplicate keys update one register.
    lea rdi, [sctx2]
    lea rsi, [entries2]
    mov edx, 2048
    mov ecx, 10
    call hll_sparse_init
    test eax, eax
    jnz fail4
    xor r12d, r12d
.dup:
    cmp r12d, 1000
    jae .dup_check
    lea rdi, [sctx2]
    mov esi, 42
    call hll_sparse_add
    test eax, eax
    jnz fail4
    inc r12d
    jmp .dup
.dup_check:
    lea rdi, [sctx2]
    call hll_sparse_count
    cmp rax, 1
    jne fail4

    ; Merge disjoint sparse sketches.
    lea rdi, [sctx3]
    lea rsi, [entries3]
    mov edx, 2048
    mov ecx, 10
    call hll_sparse_init
    test eax, eax
    jnz fail5
    xor r12d, r12d
.feed3:
    cmp r12d, 500
    jae .merge
    lea rdi, [sctx3]
    mov rsi, r12
    add rsi, 1000
    call hll_sparse_add
    test eax, eax
    jnz fail5
    inc r12d
    jmp .feed3
.merge:
    lea rdi, [sctx]
    lea rsi, [sctx3]
    call hll_sparse_merge
    test eax, eax
    jnz fail5
    lea rdi, [sctx]
    call hll_sparse_estimate
    movq xmm0, rax
    cvttsd2si rax, xmm0
    cmp rax, 1300
    jb fail5
    cmp rax, 1700
    ja fail5

    ; Dense conversion preserves the register set.
    lea rdi, [dctx]
    lea rsi, [dregs]
    mov edx, 10
    call hll_init
    test eax, eax
    jnz fail6
    lea rdi, [dctx]
    call hll_clear
    lea rdi, [sctx]
    lea rsi, [dctx]
    call hll_sparse_to_dense
    test eax, eax
    jnz fail6
    lea rdi, [dctx]
    call hll_estimate
    movq xmm0, rax
    cvttsd2si rax, xmm0
    cmp rax, 1300
    jb fail6
    cmp rax, 1700
    ja fail6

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
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.bss' writeable align 64
sctx:   rb HLS_SIZE
sctx2:  rb HLS_SIZE
sctx3:  rb HLS_SIZE
dctx:   rb HLL_SIZE
entries:  rb 8192
entries2: rb 8192
entries3: rb 8192
dregs:  rb 1024
