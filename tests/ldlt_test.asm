; Independent pivoted-LDL^T tests.
format ELF64
use64
include '../lib/numeric/ldlt_f32.inc'
extrn ldlt_f32
extrn ldlt_solve_f32

section '.text' executable
public _start
_start:
    cld

    ; 2x2 indefinite: forces a 2x2 pivot.
    lea rdi, [a2]
    lea rsi, [ld2]
    lea rdx, [perm2]
    lea rcx, [blocks2]
    mov r8d, 2
    call ldlt_f32
    test eax, eax
    jnz fail1
    cmp dword [blocks2], 2
    jne fail1
    cmp dword [blocks2 + 4], 0
    jne fail1
    call solve2
    test eax, eax
    jnz fail1
    lea rdi, [x2]
    lea rsi, [want2]
    mov edx, 2
    call checkn

    ; 3x3 with a 1x1 followed by a 2x2 block.
    lea rdi, [a3]
    lea rsi, [ld3]
    lea rdx, [perm3]
    lea rcx, [blocks3]
    mov r8d, 3
    call ldlt_f32
    test eax, eax
    jnz fail2
    cmp dword [blocks3], 1
    jne fail2
    cmp dword [blocks3 + 4], 2
    jne fail2
    cmp dword [blocks3 + 8], 0
    jne fail2
    call solve3
    test eax, eax
    jnz fail2
    lea rdi, [x3]
    lea rsi, [want3]
    mov edx, 3
    call checkn

    ; Symmetric positive definite path.
    lea rdi, [a4]
    lea rsi, [ld4]
    lea rdx, [perm4]
    lea rcx, [blocks4]
    mov r8d, 3
    call ldlt_f32
    test eax, eax
    jnz fail3
    call solve4
    test eax, eax
    jnz fail3
    lea rdi, [x4]
    lea rsi, [want4]
    mov edx, 3
    call checkn

    ; 4x4 zero-diagonal indefinite matrix.
    lea rdi, [a5]
    lea rsi, [ld5]
    lea rdx, [perm5]
    lea rcx, [blocks5]
    mov r8d, 4
    call ldlt_f32
    test eax, eax
    jnz fail4
    call solve5
    test eax, eax
    jnz fail4
    lea rdi, [x5]
    lea rsi, [want5]
    mov edx, 4
    call checkn

    ; Singular symmetric matrix is rejected.
    lea rdi, [asing]
    lea rsi, [ld2]
    lea rdx, [perm2]
    lea rcx, [blocks2]
    mov r8d, 2
    call ldlt_f32
    cmp eax, LDLT_INVALID
    jne fail5

    ; Zero dimension is invalid.
    lea rdi, [a2]
    lea rsi, [ld2]
    lea rdx, [perm2]
    lea rcx, [blocks2]
    xor r8d, r8d
    call ldlt_f32
    cmp eax, LDLT_INVALID
    jne fail6

    ; Null work scratch is invalid.
    lea rdi, [ld2]
    lea rsi, [perm2]
    lea rdx, [blocks2]
    lea rcx, [b2]
    lea r8, [x2]
    mov r9d, 2
    xor eax, eax
    push rax
    call ldlt_solve_f32
    add rsp, 8
    cmp eax, LDLT_INVALID
    jne fail7

    xor edi, edi
    mov eax, 60
    syscall

solve2:
    lea rdi, [ld2]
    lea rsi, [perm2]
    lea rdx, [blocks2]
    lea rcx, [b2]
    lea r8, [x2]
    mov r9d, 2
    lea rax, [work2]
    push rax
    call ldlt_solve_f32
    add rsp, 8
    ret
solve3:
    lea rdi, [ld3]
    lea rsi, [perm3]
    lea rdx, [blocks3]
    lea rcx, [b3]
    lea r8, [x3]
    mov r9d, 3
    lea rax, [work3]
    push rax
    call ldlt_solve_f32
    add rsp, 8
    ret
solve4:
    lea rdi, [ld4]
    lea rsi, [perm4]
    lea rdx, [blocks4]
    lea rcx, [b4]
    lea r8, [x4]
    mov r9d, 3
    lea rax, [work4]
    push rax
    call ldlt_solve_f32
    add rsp, 8
    ret
solve5:
    lea rdi, [ld5]
    lea rsi, [perm5]
    lea rdx, [blocks5]
    lea rcx, [b5]
    lea r8, [x5]
    mov r9d, 4
    lea rax, [work5]
    push rax
    call ldlt_solve_f32
    add rsp, 8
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
a2:    dd 0.0, 1.0, 1.0, 0.0
b2:    dd 1.0, 2.0
want2: dd 2.0, 1.0
a3:    dd 2.0, 1.0, 0.0, 1.0, 0.0, 1.0, 0.0, 1.0, 2.0
b3:    dd 1.0, 0.0, 3.0
want3: dd -0.5, 2.0, 0.5
a4:    dd 4.0, 1.0, 1.0, 1.0, 3.0, 0.0, 1.0, 0.0, 2.0
b4:    dd 6.0, 4.0, 3.0
want4: dd 1.0, 1.0, 1.0
a5:    dd 0.0, 2.0, 1.0, 0.0, 2.0, 0.0, 0.0, 1.0
       dd 1.0, 0.0, 0.0, 3.0, 0.0, 1.0, 3.0, 0.0
b5:    dd 3.0, 3.0, 4.0, 4.0
want5: dd 1.0, 1.0, 1.0, 1.0
asing: dd 1.0, 2.0, 2.0, 4.0
tol:   dd 0.0001
align 16
abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF

section '.bss' writeable align 16
ld2:    rb 16
perm2:  rb 8
blocks2: rb 8
x2:     rb 8
work2:  rb 8
ld3:    rb 36
perm3:  rb 12
blocks3: rb 12
x3:     rb 12
work3:  rb 12
ld4:    rb 36
perm4:  rb 12
blocks4: rb 12
x4:     rb 12
work4:  rb 12
ld5:    rb 64
perm5:  rb 16
blocks5: rb 16
x5:     rb 16
work5:  rb 16
