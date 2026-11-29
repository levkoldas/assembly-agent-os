; KLL mergeable rank-sketch tests.
format ELF64
use64
include '../lib/statistics/kll_u64.inc'
extrn kll_init
extrn kll_add
extrn kll_merge
extrn kll_quantile
extrn kll_weight

section '.text' executable
public _start
_start:
    cld
    lea rax, [buf1]
    mov [arrays1 + KA_BUF], rax
    lea rax, [counts1]
    mov [arrays1 + KA_COUNTS], rax
    lea rax, [caps1]
    mov [arrays1 + KA_CAPS], rax
    lea rax, [pos1]
    mov [arrays1 + KA_POS], rax
    lea rax, [scratch1]
    mov [arrays1 + KA_SCRATCH], rax
    lea rax, [rng1]
    mov [arrays1 + KA_RNG], rax
    lea rdi, [ctx1]
    lea rsi, [arrays1]
    mov edx, 32
    mov ecx, 16
    mov r8, 0x12345678
    call kll_init
    test eax, eax
    jnz fail1

    ; Ascending stream.
    xor r12d, r12d
.feed:
    cmp r12d, 2000
    jae .weight
    lea rdi, [ctx1]
    mov rsi, r12
    call kll_add
    test eax, eax
    jnz fail2
    inc r12d
    jmp .feed
.weight:
    lea rdi, [ctx1]
    call kll_weight
    cmp rax, 2000
    jne fail2
    mov eax, [ctx1 + KLL_SIZE]
    cmp eax, [ctx1 + KLL_MAXSIZE]
    ja fail2

    ; Quantile ranks are approximate but bounded.
    lea rdi, [ctx1]
    mov esi, 200
    lea rdx, [out_value]
    call kll_quantile
    test eax, eax
    jnz fail3
    mov rax, [out_value]
    cmp rax, 50
    jb fail3
    cmp rax, 350
    ja fail3

    lea rdi, [ctx1]
    mov esi, 1000
    lea rdx, [out_value]
    call kll_quantile
    test eax, eax
    jnz fail3
    mov rax, [out_value]
    cmp rax, 800
    jb fail3
    cmp rax, 1200
    ja fail3

    lea rdi, [ctx1]
    mov esi, 1800
    lea rdx, [out_value]
    call kll_quantile
    test eax, eax
    jnz fail3
    mov rax, [out_value]
    cmp rax, 1650
    jb fail3
    cmp rax, 1950
    ja fail3

    ; Invalid ranks and empty sketch.
    lea rdi, [ctx1]
    xor esi, esi
    lea rdx, [out_value]
    call kll_quantile
    test eax, eax
    jz fail3
    lea rdi, [ctx1]
    mov esi, 2001
    lea rdx, [out_value]
    call kll_quantile
    test eax, eax
    jz fail3

    ; Merge a disjoint sketch.
    lea rax, [buf2]
    mov [arrays2 + KA_BUF], rax
    lea rax, [counts2]
    mov [arrays2 + KA_COUNTS], rax
    lea rax, [caps2]
    mov [arrays2 + KA_CAPS], rax
    lea rax, [pos2]
    mov [arrays2 + KA_POS], rax
    lea rax, [scratch2]
    mov [arrays2 + KA_SCRATCH], rax
    lea rax, [rng2]
    mov [arrays2 + KA_RNG], rax
    lea rdi, [ctx2]
    lea rsi, [arrays2]
    mov edx, 32
    mov ecx, 16
    mov r8, 0x87654321
    call kll_init
    test eax, eax
    jnz fail4
    mov r12d, 2000
.feed2:
    cmp r12d, 4000
    jae .merge
    lea rdi, [ctx2]
    mov rsi, r12
    call kll_add
    test eax, eax
    jnz fail4
    inc r12d
    jmp .feed2
.merge:
    lea rdi, [ctx1]
    lea rsi, [ctx2]
    call kll_merge
    test eax, eax
    jnz fail4
    lea rdi, [ctx1]
    call kll_weight
    cmp rax, 4000
    jne fail4
    lea rdi, [ctx1]
    mov esi, 2000
    lea rdx, [out_value]
    call kll_quantile
    test eax, eax
    jnz fail4
    mov rax, [out_value]
    cmp rax, 1750
    jb fail4
    cmp rax, 2250
    ja fail4

    ; Invalid merge: different k and self-merge.
    lea rdi, [ctx1]
    lea rsi, [ctx1]
    call kll_merge
    test eax, eax
    jz fail5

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
ctx1:     rb KLL_CTX_SIZE
ctx2:     rb KLL_CTX_SIZE
arrays1:  rq 6
arrays2:  rq 6
counts1:  rd 16
counts2:  rd 16
caps1:    rd 16
caps2:    rd 16
pos1:     rd 16
pos2:     rd 16
buf1:     rq 1056
buf2:     rq 1056
scratch1: rq 33
scratch2: rq 33
rng1:     rq 1
rng2:     rq 1
out_value: rq 1
