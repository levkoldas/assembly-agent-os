; random_u64.asm - splitmix64 and exact bounded draws.
;
; Pure library; the caller owns state and synchronisation. The same state
; update is used for scalar draws and unit-double conversion so tests can
; reproduce a stream.

format ELF64
use64

include 'random_u64.inc'

public rng_next
public rng_bounded
public rng_unit

section '.text' executable

; rng_next(rdi=state u64*) -> rax random u64, state advanced.
rng_next:
    mov rcx, RNG_GOLDEN
    add [rdi], rcx
    mov rax, [rdi]
    mov rdx, rax
    shr rdx, 30
    xor rax, rdx
    mov rcx, 0xBF58476D1CE4E5B9
    imul rax, rcx
    mov rdx, rax
    shr rdx, 27
    xor rax, rdx
    mov rcx, 0x94D049BB133111EB
    imul rax, rcx
    mov rdx, rax
    shr rdx, 31
    xor rax, rdx
    ret

; rng_bounded(rdi=state, rsi=bound) -> rax in [0,bound), or -1 if bound=0.
; Exact rejection method (Lemire), with no modulo bias.
rng_bounded:
    test rsi, rsi
    jz .bad
    push rbx
    push r12
    mov rbx, rdi
    mov r12, rsi
.retry:
    mov rdi, rbx
    call rng_next
    mul r12
    mov r8, rax
    mov r9, rdx
    cmp r8, r12
    jae .accept
    mov rax, r12
    neg rax
    xor edx, edx
    div r12
    cmp r8, rdx
    jb .retry
.accept:
    mov rax, r9
    pop r12
    pop rbx
    ret
.bad:
    mov rax, -1
    ret

; rng_unit(rdi=state) -> xmm0 in (0,1), exactly representable at 53 bits.
rng_unit:
    push rbx
    mov rbx, rdi
    call rng_next
    shr rax, 11
    cvtsi2sd xmm0, rax
    addsd xmm0, [unit_half]
    mulsd xmm0, [unit_scale]
    pop rbx
    ret

section '.rodata' align 8
unit_half:  dq 0x3FE0000000000000
unit_scale: dq 0x3CA0000000000000
