; Streaming bivariate covariance tests.
format ELF64
use64
include '../lib/statistics/covariance.inc'
extrn cov_init
extrn cov_add
extrn cov_merge
extrn cov_count
extrn cov_covariance
extrn cov_sample_covariance
extrn cov_correlation

section '.text' executable
public _start
_start:
    cld
    lea rdi, [ctx]
    call cov_init
    test eax, eax
    jnz fail1

    mov rsi, 1
    mov rdx, 2
    call add_pair
    mov rsi, 2
    mov rdx, 4
    call add_pair
    mov rsi, 3
    mov rdx, 6
    call add_pair

    lea rdi, [ctx]
    call cov_count
    cmp rax, 3
    jne fail2
    lea rdi, [ctx]
    call cov_covariance
    movq xmm0, rax
    subsd xmm0, [f_four_thirds]
    andpd xmm0, [abs_mask]
    comisd xmm0, [tol]
    ja fail3
    lea rdi, [ctx]
    call cov_sample_covariance
    movq xmm0, rax
    subsd xmm0, [f_two]
    andpd xmm0, [abs_mask]
    comisd xmm0, [tol]
    ja fail3
    lea rdi, [ctx]
    call cov_correlation
    movq xmm0, rax
    subsd xmm0, [f_one]
    andpd xmm0, [abs_mask]
    comisd xmm0, [tol]
    ja fail3

    ; Merge partial sketches.
    lea rdi, [ctx2]
    call cov_init
    test eax, eax
    jnz fail4
    mov rsi, 1
    mov rdx, 2
    lea rdi, [ctx2]
    call add_pair
    mov rsi, 2
    mov rdx, 4
    lea rdi, [ctx2]
    call add_pair
    lea rdi, [ctx3]
    call cov_init
    test eax, eax
    jnz fail4
    mov rsi, 3
    mov rdx, 6
    lea rdi, [ctx3]
    call add_pair
    lea rdi, [ctx2]
    lea rsi, [ctx3]
    call cov_merge
    test eax, eax
    jz fail4
    lea rdi, [ctx2]
    call cov_correlation
    movq xmm0, rax
    subsd xmm0, [f_one]
    andpd xmm0, [abs_mask]
    comisd xmm0, [tol]
    ja fail4
    lea rdi, [ctx2]
    call cov_count
    cmp rax, 3
    jne fail4

    ; Invalid non-finite input and empty correlation.
    lea rdi, [ctx]
    mov rsi, 0x7FF0000000000000
    mov rdx, 0x3FF0000000000000
    call cov_add
    test eax, eax
    jnz fail5
    lea rdi, [ctx4]
    call cov_init
    lea rdi, [ctx4]
    call cov_correlation
    test rax, rax
    jnz fail5

    mov eax, 60
    xor edi, edi
    syscall

; add_pair(rsi=x int, rdx=y int, rdi=ctx) -> eax from cov_add
add_pair:
    cvtsi2sd xmm0, rsi
    movq rsi, xmm0
    cvtsi2sd xmm0, rdx
    movq rdx, xmm0
    jmp cov_add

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

section '.rodata' align 16
abs_mask: dq 0x7FFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF
tol: dq 0x3D719799812DEA11
f_one: dq 0x3FF0000000000000
f_two: dq 0x4000000000000000
f_four_thirds: dq 0x3FF5555555555555

section '.bss' writeable align 64
ctx:  rb CV_SIZE
ctx2: rb CV_SIZE
ctx3: rb CV_SIZE
ctx4: rb CV_SIZE
