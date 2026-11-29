; Independent Cholesky rank-one update/downdate tests.
format ELF64
use64
include '../lib/numeric/chol_update_f32.inc'
include '../lib/numeric/cholesky_f32.inc'
extrn cholesky_f32
extrn chol_update_f32
extrn chol_downdate_f32

section '.text' executable
public _start
_start:
    cld

    ; 3x3 SPD base, update by u, verify L*L^T = A + u*u^T.
    lea rdi, [a3]
    lea rsi, [l3]
    mov edx, 3
    call cholesky_f32
    test eax, eax
    jnz fail1
    lea rdi, [l3]
    lea rsi, [u3]
    mov edx, 3
    call chol_update_f32
    test eax, eax
    jnz fail1
    call reconstruct3
    lea rdi, [f3]
    lea rsi, [a3]
    lea rdx, [u3orig]
    mov ecx, 3
    mov r8d, 1
    call check_recon
    test eax, eax
    jnz fail1

    ; Removing the same update restores the original factor.
    lea rdi, [l3]
    lea rsi, [u3orig]
    mov edx, 3
    call chol_downdate_f32
    test eax, eax
    jnz fail20
    call reconstruct3
    lea rdi, [f3]
    lea rsi, [a3]
    lea rdx, [zero3]
    mov ecx, 3
    mov r8d, 1
    call check_recon
    test eax, eax
    jnz fail21

    ; 4x4 update with a negative component.
    lea rdi, [a4]
    lea rsi, [l4]
    mov edx, 4
    call cholesky_f32
    test eax, eax
    jnz fail3
    lea rdi, [l4]
    lea rsi, [u4]
    mov edx, 4
    call chol_update_f32
    test eax, eax
    jnz fail3
    call reconstruct4
    lea rdi, [f4]
    lea rsi, [a4]
    lea rdx, [u4orig]
    mov ecx, 4
    mov r8d, 1
    call check_recon
    test eax, eax
    jnz fail3
    lea rdi, [l4]
    lea rsi, [u4orig]
    mov edx, 4
    call chol_downdate_f32
    test eax, eax
    jnz fail4
    call reconstruct4
    lea rdi, [f4]
    lea rsi, [a4]
    lea rdx, [zero4]
    mov ecx, 4
    mov r8d, 1
    call check_recon
    test eax, eax
    jnz fail4

    ; Removing more than the matrix contains fails.
    lea rdi, [l3]
    lea rsi, [big3]
    mov edx, 3
    call chol_downdate_f32
    cmp eax, CHOL_UPDATE_NOT_SPD
    jne fail5

    ; Invalid arguments.
    lea rdi, [l3]
    lea rsi, [u3]
    xor edx, edx
    call chol_update_f32
    cmp eax, CHOL_UPDATE_INVALID
    jne fail6
    xor edi, edi
    lea rsi, [u3]
    mov edx, 3
    call chol_update_f32
    cmp eax, CHOL_UPDATE_INVALID
    jne fail7

    xor edi, edi
    mov eax, 60
    syscall

; f3 = l3 * l3^T
reconstruct3:
    lea rdi, [f3]
    lea rsi, [l3]
    mov edx, 3
    jmp reconstruct
reconstruct4:
    lea rdi, [f4]
    lea rsi, [l4]
    mov edx, 4
    jmp reconstruct

; rdi=out, rsi=l, edx=n
reconstruct:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov rbx, rdi
    mov rbp, rsi
    mov r12d, edx
    xor r13d, r13d
.ri:
    cmp r13d, r12d
    jae .done
    xor r14d, r14d
.rj:
    cmp r14d, r12d
    jae .next_i
    mov r8d, r13d
    cmp r8d, r14d
    jbe .have_min
    mov r8d, r14d
.have_min:
    xorps xmm0, xmm0
    xor ecx, ecx
.rk:
    cmp ecx, r8d
    ja .store
    mov eax, r13d
    imul rax, r12
    add rax, rcx
    movss xmm1, [rbp + rax*4]
    mov eax, r14d
    imul rax, r12
    add rax, rcx
    mulss xmm1, [rbp + rax*4]
    addss xmm0, xmm1
    inc ecx
    jmp .rk
.store:
    mov eax, r13d
    imul rax, r12
    add rax, r14
    movss [rbx + rax*4], xmm0
    inc r14d
    jmp .rj
.next_i:
    inc r13d
    jmp .ri
.done:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi=f, rsi=a, rdx=u, ecx=n, r8d=add -> eax 0 ok, 90 mismatch
check_recon:
    xor r9d, r9d
.ci:
    cmp r9d, ecx
    jae .ok
    xor r10d, r10d
.cj:
    cmp r10d, ecx
    jae .next
    mov eax, r9d
    imul rax, rcx
    add rax, r10
    movss xmm0, [rdi + rax*4]
    movss xmm1, [rsi + rax*4]
    movss xmm2, [rdx + r9*4]
    mulss xmm2, [rdx + r10*4]
    test r8d, r8d
    jz .sub
    addss xmm1, xmm2
    jmp .cmp
.sub:
    subss xmm1, xmm2
.cmp:
    subss xmm0, xmm1
    andps xmm0, [abs_mask]
    ucomiss xmm0, [tol]
    ja .bad
    inc r10d
    jmp .cj
.next:
    inc r9d
    jmp .ci
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, 90
    ret

fail20: mov eax, 20
        jmp fail
fail21: mov eax, 21
        jmp fail
fail1: mov eax, 1
       jmp fail
fail2: mov eax, 2
       jmp fail
fail3: mov eax, 3
       jmp fail
fail4: mov eax, 4
       jmp fail
fail5: mov eax, 5
       jmp fail
fail6: mov eax, 6
       jmp fail
fail7: mov eax, 7
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' writeable align 16
a3: dd 4.0, 2.0, 0.5
    dd 2.0, 5.0, 1.0
    dd 0.5, 1.0, 3.0
u3: dd 0.5, -0.25, 0.75
u3orig: dd 0.5, -0.25, 0.75
zero3: dd 0.0, 0.0, 0.0
big3: dd 100.0, 100.0, 100.0
a4: dd 5.0, 1.0, 0.0, 0.5
    dd 1.0, 4.0, 1.0, 0.0
    dd 0.0, 1.0, 3.0, 1.0
    dd 0.5, 0.0, 1.0, 6.0
u4: dd -0.5, 0.25, 0.5, -0.75
u4orig: dd -0.5, 0.25, 0.5, -0.75
zero4: dd 0.0, 0.0, 0.0, 0.0
tol: dd 0.0002
align 16
abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF

section '.bss' writeable align 16
l3: rb 36
f3: rb 36
l4: rb 64
f4: rb 64
