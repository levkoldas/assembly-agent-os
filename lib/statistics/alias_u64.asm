; alias_u64.asm - integer Vose alias table for static weighted sampling.
;
; Pure library: callers own the table arrays and RNG state. Every sample is
; O(1); build is O(n) with O(n) caller workspace. Thresholds use the exact
; integer total, so no floating-point rounding changes the distribution.

format ELF64
use64

include 'alias_u64.inc'

public alias_build
public alias_sample
public alias_reset

extrn rng_bounded

section '.text' executable

; ---------------------------------------------------------------------------
; alias_build(rdi=ctx, rsi=weights, edx=n, rcx=prob, r8=alias, r9=work)
; ---------------------------------------------------------------------------
alias_build:
    test rdi, rdi
    jz .bad_raw
    test rsi, rsi
    jz .bad
    test rcx, rcx
    jz .bad
    test r8, r8
    jz .bad
    test r9, r9
    jz .bad
    test edx, edx
    jz .bad
    cmp edx, 65536
    ja .bad

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15

    mov r15, rdi                    ; ctx
    mov r14, rsi                    ; weights
    mov r13d, edx                   ; n
    mov r12, rcx                    ; prob
    mov rbx, r8                     ; alias
    mov rbp, r9                     ; work base

    ; total = sum(weights)
    xor eax, eax
    xor ecx, ecx
.sum:
    mov edx, [r14 + rcx*4]
    add rax, rdx
    jc .bad_pop
    inc ecx
    cmp ecx, r13d
    jb .sum
    test rax, rax
    jz .bad_pop
    mov rbp, rax                    ; total

    ; scaled = weights*n; classify against total.
    lea r10, [r9 + r13*8]           ; small stack
    lea r11, [r10 + r13*4]          ; large stack (work+12*n)
    xor r8d, r8d                    ; small count
    xor edx, edx                    ; large count
    xor ecx, ecx
.classify:
    mov eax, [r14 + rcx*4]
    imul rax, r13
    mov [r9 + rcx*8], rax
    cmp rax, rbp
    jae .to_large
    mov [r10 + r8*4], ecx
    inc r8d
    jmp .next
.to_large:
    mov [r11 + rdx*4], ecx
    inc edx
.next:
    inc ecx
    cmp ecx, r13d
    jb .classify

    ; Vose pairing.
.pair:
    test r8d, r8d
    jz .left_large
    test edx, edx
    jz .left_small
    dec r8d
    mov esi, [r10 + r8*4]           ; small index
    dec edx
    mov edi, [r11 + rdx*4]          ; large index
    mov rax, [r9 + rsi*8]
    mov [r12 + rsi*8], rax
    mov [rbx + rsi*4], edi
    mov rcx, rbp
    sub rcx, rax
    sub [r9 + rdi*8], rcx
    mov rax, [r9 + rdi*8]
    cmp rax, rbp
    jae .pair_large
    mov [r10 + r8*4], edi
    inc r8d
    jmp .pair
.pair_large:
    mov [r11 + rdx*4], edi
    inc edx
    jmp .pair

.left_large:
    xor ecx, ecx
.ll_loop:
    cmp ecx, edx
    jae .store
    mov esi, [r11 + rcx*4]
    mov [r12 + rsi*8], rbp
    mov [rbx + rsi*4], esi
    inc ecx
    jmp .ll_loop

.left_small:
    xor ecx, ecx
.ls_loop:
    cmp ecx, r8d
    jae .store
    mov esi, [r10 + rcx*4]
    mov [r12 + rsi*8], rbp
    mov [rbx + rsi*4], esi
    inc ecx
    jmp .ls_loop

.store:
    mov [r15 + AL_PROB], r12
    mov [r15 + AL_ALIAS], rbx
    mov [r15 + AL_N], r13d
    mov [r15 + AL_TOTAL], rbp
    mov dword [r15 + AL_VALID], 1
    xor eax, eax
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.bad_pop:
    mov dword [r15 + AL_VALID], 0
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    mov eax, 1
    ret

.bad:
    mov dword [rdi + AL_VALID], 0
.bad_raw:
    mov eax, 1
    ret

; ---------------------------------------------------------------------------
; alias_sample(rdi=ctx, rsi=rng state u64*) -> rax index or -1.
; ---------------------------------------------------------------------------
alias_sample:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp dword [rdi + AL_VALID], 1
    jne .bad
    push rbx
    push r12
    push r13
    push r14
    push r15
    mov rbx, rdi
    mov r12, rsi
    mov r13d, [rbx + AL_N]
    mov r14, [rbx + AL_TOTAL]
    mov r15, [rbx + AL_PROB]
    test r13d, r13d
    jz .bad_pop
    test r14, r14
    jz .bad_pop

    mov rdi, r12
    mov rsi, r13
    call rng_bounded
    mov r10, rax                     ; chosen column
    mov rdi, r12
    mov rsi, r14
    call rng_bounded
    mov rcx, rax                     ; fraction in [0,total)
    mov rax, [r15 + r10*8]
    cmp rcx, rax
    jb .pick
    mov rax, [rbx + AL_ALIAS]
    mov eax, [rax + r10*4]
    jmp .out
.pick:
    mov rax, r10
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.bad_pop:
    mov rax, -1
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov rax, -1
    ret

; ---------------------------------------------------------------------------
; alias_reset(rdi=ctx) -> eax 0, or 1 if ctx is NULL.
; ---------------------------------------------------------------------------
alias_reset:
    test rdi, rdi
    jz .bad
    mov dword [rdi + AL_VALID], 0
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret
