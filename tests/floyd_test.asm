; Independent Floyd-Warshall tests.
format ELF64
use64
include '../lib/graph/floyd_warshall_i64.inc'
extrn floyd_warshall_i64

section '.text' executable
public _start
_start:
    cld
    lea rdi, [dist4]
    mov esi, 4
    call floyd_warshall_i64
    cmp eax, 1
    jne fail1
    cmp qword [dist4 + (0*4 + 1)*8], 5
    jne fail2
    cmp qword [dist4 + (0*4 + 2)*8], 8
    jne fail2
    cmp qword [dist4 + (0*4 + 3)*8], 9
    jne fail2
    cmp qword [dist4 + (1*4 + 3)*8], 4
    jne fail2
    cmp qword [dist4 + (2*4 + 3)*8], 1
    jne fail2
    cmp qword [dist4 + (0*4 + 0)*8], 0
    jne fail2

    lea rdi, [dist3]
    mov esi, 3
    call floyd_warshall_i64
    cmp eax, 1
    jne fail3
    cmp qword [dist3 + (0*3 + 2)*8], 2
    jne fail4
    cmp qword [dist3 + (0*3 + 1)*8], 4
    jne fail4
    cmp qword [dist3 + (1*3 + 2)*8], -2
    jne fail4

    xor edi, edi
    mov esi, 0
    call floyd_warshall_i64
    test eax, eax
    jnz fail5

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
    jmp fail
fail5:
    mov eax, 5
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' writeable align 16
dist4:
    dq 0,5,9,10
    dq FW_INF,0,3,FW_INF
    dq FW_INF,FW_INF,0,1
    dq FW_INF,FW_INF,FW_INF,0
dist3:
    dq 0,4,5
    dq FW_INF,0,-2
    dq FW_INF,FW_INF,0
