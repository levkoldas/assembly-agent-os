; Independent Givens QR row-append tests.
format ELF64
use64
include '../lib/numeric/qr_row_append_f32.inc'
extrn qr_row_append_f32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [r2]
    lea rsi, [x2]
    mov edx, 2
    call qr_row_append_f32
    test eax, eax
    jnz fail1
    lea rdi, [r2]
    mov esi, 2
    call gram2
    lea rdi, [g2]
    lea rsi, [want2]
    mov edx, 4
    call checkn

    lea rdi, [r3]
    lea rsi, [x3]
    mov edx, 3
    call qr_row_append_f32
    test eax, eax
    jnz fail2
    lea rdi, [r3]
    mov esi, 3
    call gram3
    lea rdi, [g3]
    lea rsi, [want3]
    mov edx, 9
    call checkn

    lea rdi, [r2]
    lea rsi, [x2]
    xor edx, edx
    call qr_row_append_f32
    cmp eax, QR_ROW_INVALID
    jne fail3
    xor edi, edi
    lea rsi, [x2]
    mov edx, 2
    call qr_row_append_f32
    cmp eax, QR_ROW_INVALID
    jne fail4

    xor edi, edi
    mov eax, 60
    syscall

; rdi=upper R, esi=n -> g2 = R^T R
gram2:
    lea rdx, [g2]
    mov ecx, 2
    jmp gramn
gram3:
    lea rdx, [g3]
    mov ecx, 3
gramn:
    xor r8d, r8d
.gi:
    cmp r8d, ecx
    jae .ok
    xor r9d, r9d
.gj:
    cmp r9d, ecx
    jae .next_i
    xorps xmm0, xmm0
    xor r10d, r10d
.gk:
    cmp r10d, ecx
    jae .store
    mov eax, r10d
    imul rax, rcx
    add rax, r8
    movss xmm1, [rdi + rax*4]
    mov eax, r10d
    imul rax, rcx
    add rax, r9
    mulss xmm1, [rdi + rax*4]
    addss xmm0, xmm1
    inc r10d
    jmp .gk
.store:
    mov eax, r8d
    imul rax, rcx
    add rax, r9
    movss [rdx + rax*4], xmm0
    inc r9d
    jmp .gj
.next_i:
    inc r8d
    jmp .gi
.ok:
    ret

; rdi=actual, rsi=expected, edx=count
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
r2: dd 2.0, 1.0, 0.0, 3.0
x2: dd 1.0, -2.0
want2: dd 5.0, 0.0, 0.0, 14.0
r3: dd 2.0, 1.0, 0.5, 0.0, 3.0, 1.0, 0.0, 0.0, 4.0
x3: dd 1.0, -2.0, 0.5
want3: dd 5.0, 0.0, 1.5
       dd 0.0, 14.0, 2.5
       dd 1.5, 2.5, 17.5
tol: dd 0.0002
align 16
abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF

section '.bss' writeable align 16
g2: rb 16
g3: rb 36
