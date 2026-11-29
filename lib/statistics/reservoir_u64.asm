; reservoir_u64.asm - uniform bounded reservoir sampling.
;
; reservoir_add is Vitter's Algorithm R. The skip interface is Li's
; Algorithm L, whose retained sample is uniform while consuming O(k) state
; and skipping records in bulk. Both paths use the shared exact RNG.

format ELF64
use64

include 'reservoir_u64.inc'

extrn rng_bounded
extrn rng_unit
extrn f64_ln
extrn f64_exp

public reservoir_init
public reservoir_clear
public reservoir_add
public reservoir_skip
public reservoir_take
public reservoir_filled

section '.text' executable

; reservoir_init(rdi=ctx, rsi=buf, edx=k, rcx=seed) -> eax 0/1
reservoir_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test edx, edx
    jz .bad
    mov [rdi + RS_BUF], rsi
    mov [rdi + RS_K], edx
    mov qword [rdi + RS_SEEN], 0
    mov [rdi + RS_RNG], rcx
    mov qword [rdi + RS_W], 0
    mov dword [rdi + RS_SLOT], 0
    mov dword [rdi + RS_PENDING], 0
    mov dword [rdi + RS_READY], 0
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; reservoir_clear(rdi=ctx) -> eax 0/1. Keeps buffer, k and RNG state.
reservoir_clear:
    test rdi, rdi
    jz .bad
    mov qword [rdi + RS_SEEN], 0
    mov qword [rdi + RS_W], 0
    mov dword [rdi + RS_SLOT], 0
    mov dword [rdi + RS_PENDING], 0
    mov dword [rdi + RS_READY], 0
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; reservoir_add(rdi=ctx, rsi=value) -> eax 0/1
; Not valid after the skip interface has been used.
reservoir_add:
    test rdi, rdi
    jz .bad
    cmp dword [rdi + RS_PENDING], 0
    jne .bad
    cmp dword [rdi + RS_READY], 0
    jne .bad
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, [rbx + RS_SEEN]
    mov rcx, [rbx + RS_K]
    cmp r13, rcx
    jae .replace
    mov rax, [rbx + RS_BUF]
    mov [rax + r13*8], r12
    inc qword [rbx + RS_SEEN]
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret
.replace:
    inc r13
    mov [rbx + RS_SEEN], r13
    lea rdi, [rbx + RS_RNG]
    mov rsi, r13
    call rng_bounded
    cmp eax, [rbx + RS_K]
    jae .done
    mov rcx, [rbx + RS_BUF]
    mov [rcx + rax*8], r12
.done:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

; reservoir_skip(rdi=ctx) -> rax records to discard, or -1.
; The next record after those records is passed to reservoir_take.
reservoir_skip:
    test rdi, rdi
    jz .bad
    cmp dword [rdi + RS_PENDING], 0
    jne .bad
    mov rax, [rdi + RS_SEEN]
    mov ecx, [rdi + RS_K]
    cmp rax, rcx
    jb .bad
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov rbx, rdi
    mov r12d, [rbx + RS_K]

    cmp dword [rbx + RS_READY], 0
    jne .have_w
    lea rdi, [rbx + RS_RNG]
    call rng_unit
    call f64_ln
    cvtsi2sd xmm1, r12d
    divsd xmm0, xmm1
    call f64_exp
    movsd [rbx + RS_W], xmm0
    mov dword [rbx + RS_READY], 1
.have_w:
    movsd xmm1, [rbx + RS_W]
    ucomisd xmm1, [one]
    jae .zero_skip

    ; ln(1-W), then a fresh ln(U). Store the first on the local stack.
    movsd xmm0, [one]
    subsd xmm0, xmm1
    call f64_ln
    movsd [rsp], xmm0
    lea rdi, [rbx + RS_RNG]
    call rng_unit
    call f64_ln
    divsd xmm0, [rsp]
    cvttsd2si rax, xmm0
    mov rcx, MAX_SKIP
    cmp rax, rcx
    jbe .skip_ok
    mov rax, rcx
.skip_ok:
    mov r13, rax
    jmp .choose_slot
.zero_skip:
    xor r13d, r13d
.choose_slot:
    lea rdi, [rbx + RS_RNG]
    mov esi, r12d
    call rng_bounded
    mov [rbx + RS_SLOT], eax
    mov dword [rbx + RS_PENDING], 1
    mov rax, r13
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov rax, -1
    ret

; reservoir_take(rdi=ctx, rsi=value) -> eax 0/1
reservoir_take:
    test rdi, rdi
    jz .bad
    cmp dword [rdi + RS_PENDING], 1
    jne .bad
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov eax, [rbx + RS_SLOT]
    cmp eax, [rbx + RS_K]
    jae .bad_pop
    mov rcx, [rbx + RS_BUF]
    mov [rcx + rax*8], r12
    inc qword [rbx + RS_SEEN]
    mov dword [rbx + RS_PENDING], 0

    ; W *= exp(ln(U)/k)
    lea rdi, [rbx + RS_RNG]
    call rng_unit
    call f64_ln
    cvtsi2sd xmm1, dword [rbx + RS_K]
    divsd xmm0, xmm1
    call f64_exp
    mulsd xmm0, [rbx + RS_W]
    movsd [rbx + RS_W], xmm0
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret
.bad_pop:
    mov eax, 1
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

; reservoir_filled(rdi=ctx) -> min(seen,k), or -1 for NULL.
reservoir_filled:
    test rdi, rdi
    jz .bad
    mov rax, [rdi + RS_SEEN]
    mov ecx, [rdi + RS_K]
    cmp rax, rcx
    jbe .out
    mov rax, rcx
.out:
    ret
.bad:
    mov rax, -1
    ret

section '.rodata' align 16
one: dq 0x3FF0000000000000
