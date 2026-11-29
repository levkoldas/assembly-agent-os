; Independent Hungarian assignment tests.
format ELF64
use64
include '../lib/graph/hungarian_i64.inc'
extrn hungarian_i64

section '.text' executable
public _start
_start:
    cld
    lea rdi, [ctx]
    call hungarian_i64
    test eax, eax
    jnz fail1
    cmp dword [assign], 1
    jne fail2
    cmp dword [assign + 4], 0
    jne fail2
    cmp dword [assign + 8], 2
    jne fail2

    ; Total cost of the returned assignment is 5.
    xor ecx, ecx
    xor r8d, r8d
.sum:
    cmp ecx, 3
    jae .check
    mov eax, [assign + rcx*4]
    mov edx, ecx
    imul edx, edx, 3
    add edx, eax
    add r8, [cost + rdx*8]
    inc ecx
    jmp .sum
.check:
    cmp r8, 5
    jne fail3

    ; Invalid size.
    mov qword [ctx + HA_N], 0
    lea rdi, [ctx]
    call hungarian_i64
    test eax, eax
    jz fail4

    xor edi, edi
    mov eax, 60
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
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' align 16
cost: dq 4,1,3, 2,0,5, 3,2,2
ctx:
    dq cost
    dq 3
    dq assign
    dq u
    dq v
    dq p
    dq way
    dq minv
    dq usedbuf

section '.bss' writeable align 16
assign: rd 3
u: rq 4
v: rq 4
p: rd 4
way: rd 4
minv: rq 4
usedbuf: rb 4
