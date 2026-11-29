; Independent complex-f32 QR and least-squares tests.
format ELF64
use64
include '../lib/numeric/qr_cf32.inc'
extrn qr_cf32
extrn qr_ls_cf32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [a2]
    lea rsi, [q2]
    lea rdx, [r2]
    lea rcx, [w2]
    mov r8d, 2
    mov r9d, 2
    call qr_cf32
    test eax, eax
    jnz fail1

    ; Q*R must reconstruct A.
    call mul22
    lea rdi, [prod]
    lea rsi, [a2]
    mov edx, 8
    call checkn

    ; Q^H*Q must be identity.
    call gram22
    lea rdi, [gram]
    lea rsi, [ident]
    mov edx, 8
    call checkn

    ; Least squares on a square full-rank system.
    lea rdi, [q2]
    lea rsi, [r2]
    lea rdx, [b2]
    lea rcx, [x2]
    mov r8d, 2
    mov r9d, 2
    call qr_ls_cf32
    test eax, eax
    jnz fail2
    lea rdi, [x2]
    lea rsi, [wantx]
    mov edx, 4
    call checkn

    ; Invalid dimensions and alias.
    lea rdi, [a2]
    lea rsi, [q2]
    lea rdx, [r2]
    lea rcx, [w2]
    mov r8d, 1
    mov r9d, 2
    call qr_cf32
    cmp eax, QRC_EINVAL
    jne fail3
    lea rdi, [q2]
    lea rsi, [r2]
    lea rdx, [b2]
    mov rcx, rdx
    mov r8d, 2
    mov r9d, 2
    call qr_ls_cf32
    cmp eax, QRC_EINVAL
    jne fail4

    xor edi, edi
    mov eax, 60
    syscall

; prod = q2 * r2
mul22:
    xor r8d, r8d
.i:
    cmp r8d, 2
    jae .done
    xor r9d, r9d
.j:
    cmp r9d, 2
    jae .next
    xorps xmm0, xmm0
    xorps xmm1, xmm1
    xor r10d, r10d
.k:
    cmp r10d, 2
    jae .store
    mov eax, r8d
    shl eax, 1
    add eax, r10d
    lea rdx, [q2 + rax*8]
    movss xmm2, [rdx]
    movss xmm3, [rdx + 4]
    mov eax, r10d
    shl eax, 1
    add eax, r9d
    lea rdx, [r2 + rax*8]
    movss xmm4, [rdx]
    movss xmm5, [rdx + 4]
    movaps xmm6, xmm2
    mulss xmm6, xmm4
    movaps xmm7, xmm3
    mulss xmm7, xmm5
    subss xmm6, xmm7
    addss xmm0, xmm6
    movaps xmm6, xmm2
    mulss xmm6, xmm5
    movaps xmm7, xmm3
    mulss xmm7, xmm4
    addss xmm6, xmm7
    addss xmm1, xmm6
    inc r10d
    jmp .k
.store:
    mov eax, r8d
    shl eax, 1
    add eax, r9d
    lea rdx, [prod + rax*8]
    movss [rdx], xmm0
    movss [rdx + 4], xmm1
    inc r9d
    jmp .j
.next:
    inc r8d
    jmp .i
.done:
    ret

; gram = q2^H * q2
gram22:
    xor r8d, r8d
.i:
    cmp r8d, 2
    jae .done
    xor r9d, r9d
.j:
    cmp r9d, 2
    jae .next
    xorps xmm0, xmm0
    xorps xmm1, xmm1
    xor r10d, r10d
.k:
    cmp r10d, 2
    jae .store
    mov eax, r10d
    shl eax, 1
    add eax, r8d
    lea rdx, [q2 + rax*8]
    movss xmm2, [rdx]
    movss xmm3, [rdx + 4]
    mov eax, r10d
    shl eax, 1
    add eax, r9d
    lea rdx, [q2 + rax*8]
    movss xmm4, [rdx]
    movss xmm5, [rdx + 4]
    movaps xmm6, xmm2
    mulss xmm6, xmm4
    movaps xmm7, xmm3
    mulss xmm7, xmm5
    addss xmm6, xmm7
    addss xmm0, xmm6
    movaps xmm6, xmm2
    mulss xmm6, xmm5
    movaps xmm7, xmm3
    mulss xmm7, xmm4
    subss xmm6, xmm7
    addss xmm1, xmm6
    inc r10d
    jmp .k
.store:
    mov eax, r8d
    shl eax, 1
    add eax, r9d
    lea rdx, [gram + rax*8]
    movss [rdx], xmm0
    movss [rdx + 4], xmm1
    inc r9d
    jmp .j
.next:
    inc r8d
    jmp .i
.done:
    ret

checkn:
    xor ecx, ecx
.loop:
    cmp ecx, edx
    jae .ok
    movss xmm0, [rdi + rcx*4]
    subss xmm0, [rsi + rcx*4]
    andps xmm0, [abs_mask]
    ucomiss xmm0, [tol]
    ja .bad
    inc ecx
    jmp .loop
.ok:
    ret
.bad:
    mov eax, 90
    jmp fail

fail1: mov eax, 1
       jmp fail
fail2: mov eax, 2
       jmp fail
fail3: mov eax, 3
       jmp fail
fail4: mov eax, 4
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' writeable align 16
a2: dd 1.0, 1.0
    dd 2.0, -1.0
    dd 3.0, 0.0
    dd 0.0, 4.0
b2: dd 3.0, -2.0
    dd 7.0, 11.0
wantx: dd 1.0, 1.0
       dd 2.0, -1.0
ident: dd 1.0, 0.0
       dd 0.0, 0.0
       dd 0.0, 0.0
       dd 1.0, 0.0
tol: dd 0.0005
align 16
abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF

section '.bss' writeable align 16
q2: rb 32
r2: rb 32
w2: rb 32
prod: rb 32
gram: rb 32
x2: rb 16
