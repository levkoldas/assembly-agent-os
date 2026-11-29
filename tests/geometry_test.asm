; Independent exact orientation and segment-intersection tests.
format ELF64
use64
include '../lib/geometry/geometry_i32.inc'
extrn orient2d_i32
extrn segments_intersect_i32

section '.text' executable
public _start
_start:
    cld
    ; Counter-clockwise triangle.
    xor edi, edi
    xor esi, esi
    mov edx, 1
    xor ecx, ecx
    xor r8d, r8d
    mov r9d, 1
    call orient2d_i32
    cmp eax, 1
    jne fail7
    ; Clockwise.
    mov edx, 1
    mov r9d, -1
    call orient2d_i32
    cmp eax, -1
    jne fail8
    ; Collinear.
    mov edx, 2
    xor r9d, r9d
    call orient2d_i32
    test eax, eax
    jnz fail9
    ; Extreme i32 product is exact and positive.
    xor edi, edi
    xor esi, esi
    mov edx, 0x7FFFFFFF
    xor ecx, ecx
    xor r8d, r8d
    mov r9d, 0x7FFFFFFF
    call orient2d_i32
    cmp eax, 1
    jne fail10

    ; Crossing diagonals.
    lea rdi, [cross]
    call segments_intersect_i32
    cmp eax, 1
    jne fail2
    ; Disjoint horizontal segments.
    lea rdi, [disjoint]
    call segments_intersect_i32
    test eax, eax
    jnz fail2
    ; Shared endpoint.
    lea rdi, [touching]
    call segments_intersect_i32
    cmp eax, 1
    jne fail3
    ; Collinear overlap.
    lea rdi, [overlap]
    call segments_intersect_i32
    cmp eax, 1
    jne fail3
    ; Collinear but separated.
    lea rdi, [collinear_gap]
    call segments_intersect_i32
    test eax, eax
    jnz fail3
    ; Parallel non-collinear.
    lea rdi, [parallel]
    call segments_intersect_i32
    test eax, eax
    jnz fail4
    ; T-junction: endpoint of one lies on the other.
    lea rdi, [tee]
    call segments_intersect_i32
    cmp eax, 1
    jne fail4
    ; Null record.
    xor edi, edi
    call segments_intersect_i32
    test eax, eax
    jnz fail4

    mov eax, 60
    xor edi, edi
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
fail7:
    mov eax, 7
    jmp fail
fail8:
    mov eax, 8
    jmp fail
fail9:
    mov eax, 9
    jmp fail
fail10:
    mov eax, 10
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
; ax,ay,bx,by,cx,cy,dx,dy
cross:          dd 0,0, 4,4, 0,4, 4,0
disjoint:       dd 0,0, 1,0, 3,0, 4,0
touching:       dd 0,0, 2,2, 2,2, 4,0
overlap:        dd 0,0, 4,0, 2,0, 6,0
collinear_gap:  dd 0,0, 1,0, 3,0, 4,0
parallel:       dd 0,0, 4,0, 0,1, 4,1
tee:            dd 0,0, 4,0, 2,0, 2,3

section '.bss' writeable align 64
scratch: rq 1
