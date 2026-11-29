; Independent polygon geometry tests.
format ELF64
use64
include '../lib/geometry/polygon_i32.inc'
extrn convex_hull_i32
extrn point_in_polygon_i32

section '.text' executable
public _start
_start:
    cld
    lea rdi, [square]
    mov esi, 5
    lea rdx, [hull]
    mov ecx, 6
    call convex_hull_i32
    cmp rax, 4
    jne fail1
    lea rdi, [hull]
    lea rsi, [want_square]
    mov edx, 4
    call compare_points
    test eax, eax
    jz fail1

    lea rdi, [line]
    mov esi, 3
    lea rdx, [hull2]
    mov ecx, 4
    call convex_hull_i32
    cmp rax, 2
    jne fail2
    lea rdi, [hull2]
    lea rsi, [want_line]
    mov edx, 2
    call compare_points
    test eax, eax
    jz fail2

    lea rdi, [one]
    mov esi, 1
    lea rdx, [hull3]
    mov ecx, 1
    call convex_hull_i32
    cmp rax, 1
    jne fail3
    mov rax, [hull3]
    cmp rax, [one]
    jne fail3
    lea rdi, [one]
    mov esi, 1
    lea rdx, [hull3]
    xor ecx, ecx
    call convex_hull_i32
    cmp rax, -1
    jne fail3

    lea rdi, [square2]
    mov esi, 4
    mov edx, 2
    mov ecx, 2
    call point_in_polygon_i32
    cmp eax, 1
    jne fail4
    lea rdi, [square2]
    mov esi, 4
    mov edx, 5
    mov ecx, 2
    call point_in_polygon_i32
    test eax, eax
    jnz fail4
    lea rdi, [square2]
    mov esi, 4
    xor edx, edx
    mov ecx, 2
    call point_in_polygon_i32
    cmp eax, -1
    jne fail4
    lea rdi, [square2]
    mov esi, 4
    xor edx, edx
    xor ecx, ecx
    call point_in_polygon_i32
    cmp eax, -1
    jne fail4
    lea rdi, [square2]
    mov esi, 2
    xor edx, edx
    xor ecx, ecx
    call point_in_polygon_i32
    cmp eax, -1
    jne fail4

    xor edi, edi
    mov eax, 60
    syscall

compare_points:
    xor ecx, ecx
.loop:
    cmp ecx, edx
    jae .good
    mov rax, [rdi + rcx*8]
    cmp rax, [rsi + rcx*8]
    jne .bad
    inc ecx
    jmp .loop
.good:
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret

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
square:
    dd 4,0, 0,4, 0,0, 4,4, 2,2
square2:
    dd 0,0, 4,0, 4,4, 0,4
line:
    dd 2,0, 0,0, 1,0
one:
    dd 7,9, 0,0
want_square:
    dq 0x0000000000000000
    dq 0x0000000000000004
    dq 0x0000000400000004
    dq 0x0000000400000000
want_line:
    dq 0x0000000000000000
    dq 0x0000000000000002

section '.bss' writeable align 16
hull: rq 6
hull2: rq 4
hull3: rq 1
