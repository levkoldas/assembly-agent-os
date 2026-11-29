; Independent Woodbury update-solve tests.
format ELF64
use64
include '../lib/numeric/woodbury_f32.inc'
include '../lib/numeric/lu_f32.inc'
extrn lu_f32
extrn woodbury_f32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [a2]
    lea rsi, [lu2]
    lea rdx, [piv2]
    mov ecx, 2
    call lu_f32
    test eax, eax
    jnz fail1

    ; r=1 update, expected A^-1-like Woodbury result [1, 3].
    lea rdi, [ctx]
    lea rsi, [b2]
    lea rdx, [x2]
    lea rcx, [work]
    call woodbury_f32
    test eax, eax
    jnz fail1
    lea rdi, [x2]
    lea rsi, [wantx]
    mov edx, 2
    call checkn

    ; r=0 reduces to the plain A solve.
    mov dword [ctx + 36], 0
    mov qword [ctx + 40], 0
    lea rdi, [ctx]
    lea rsi, [b2]
    lea rdx, [x2]
    xor ecx, ecx
    call woodbury_f32
    test eax, eax
    jnz fail2
    lea rdi, [x2]
    lea rsi, [plain]
    mov edx, 2
    call checkn
    mov dword [ctx + 36], 1
    lea rax, [spiv]
    mov [ctx + 40], rax

    ; Invalid aliasing and missing work.
    lea rdi, [ctx]
    lea rsi, [b2]
    mov rdx, rsi
    lea rcx, [work]
    call woodbury_f32
    cmp eax, WB_EINVAL
    jne fail3
    lea rdi, [ctx]
    lea rsi, [b2]
    lea rdx, [x2]
    xor ecx, ecx
    call woodbury_f32
    cmp eax, WB_EINVAL
    jne fail4

    xor edi, edi
    mov eax, 60
    syscall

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
a2: dd 4.0, -2.0
    dd 0.5, 1.5
u2: dd -0.5, 2.0
v2: dd 0.0, -1.0
b2: dd -0.5, -1.0
wantx: dd 1.0, 3.0
plain: dd -0.39285714, -0.53571429
align 8
ctx: dq lu2, piv2, u2, v2
     dd 2, 1
     dq spiv
tol: dd 0.0002
align 16
abs_mask: dd 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF, 0x7FFFFFFF

section '.bss' writeable align 16
lu2: rb 16
piv2: rb 8
spiv: rb 4
x2: rb 8
work: rb 24
