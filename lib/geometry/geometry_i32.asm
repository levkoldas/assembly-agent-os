; geometry_i32.asm - exact orientation and segment intersection on i32.

format ELF64
use64

include 'geometry_i32.inc'

public orient2d_i32
public segments_intersect_i32
extrn orient_i32

section '.text' executable

orient2d_i32:
    sub rsp, 24
    mov [rsp], edi
    mov [rsp + 4], esi
    mov [rsp + 8], edx
    mov [rsp + 12], ecx
    mov [rsp + 16], r8d
    mov [rsp + 20], r9d
    mov rdi, rsp
    lea rsi, [rsp + 8]
    lea rdx, [rsp + 16]
    call orient_i32
    mov eax, edx
    add rsp, 24
    ret

; on_segment_i32(ax,ay,bx,by,px,py) -> eax 1/0
on_segment_i32:
    ; min/max x, then y, with signed comparisons.
    cmp edi, edx
    jle .x_ordered
    xchg edi, edx
.x_ordered:
    cmp r8d, edi
    jl .no
    cmp r8d, edx
    jg .no
    cmp esi, ecx
    jle .y_ordered
    xchg esi, ecx
.y_ordered:
    cmp r9d, esi
    jl .no
    cmp r9d, ecx
    jg .no
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

segments_intersect_i32:
    test rdi, rdi
    jz .no
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov rbx, rdi

    ; o1 = orient(a,b,c)
    mov edi, [rbx + SEG_AX]
    mov esi, [rbx + SEG_AY]
    mov edx, [rbx + SEG_BX]
    mov ecx, [rbx + SEG_BY]
    mov r8d, [rbx + SEG_CX]
    mov r9d, [rbx + SEG_CY]
    call orient2d_i32
    mov r12d, eax
    ; o2 = orient(a,b,d)
    mov edi, [rbx + SEG_AX]
    mov esi, [rbx + SEG_AY]
    mov edx, [rbx + SEG_BX]
    mov ecx, [rbx + SEG_BY]
    mov r8d, [rbx + SEG_DX]
    mov r9d, [rbx + SEG_DY]
    call orient2d_i32
    mov r13d, eax
    ; o3 = orient(c,d,a)
    mov edi, [rbx + SEG_CX]
    mov esi, [rbx + SEG_CY]
    mov edx, [rbx + SEG_DX]
    mov ecx, [rbx + SEG_DY]
    mov r8d, [rbx + SEG_AX]
    mov r9d, [rbx + SEG_AY]
    call orient2d_i32
    mov r14d, eax
    ; o4 = orient(c,d,b)
    mov edi, [rbx + SEG_CX]
    mov esi, [rbx + SEG_CY]
    mov edx, [rbx + SEG_DX]
    mov ecx, [rbx + SEG_DY]
    mov r8d, [rbx + SEG_BX]
    mov r9d, [rbx + SEG_BY]
    call orient2d_i32
    mov r15d, eax

    test r12d, r12d
    jz .collinear
    test r13d, r13d
    jz .collinear
    mov eax, r12d
    imul eax, r13d
    jns .collinear
    test r14d, r14d
    jz .collinear
    test r15d, r15d
    jz .collinear
    mov eax, r14d
    imul eax, r15d
    jns .collinear
    mov eax, 1
    jmp .out
.collinear:
    test r12d, r12d
    jnz .check_o2
    mov edi, [rbx + SEG_AX]
    mov esi, [rbx + SEG_AY]
    mov edx, [rbx + SEG_BX]
    mov ecx, [rbx + SEG_BY]
    mov r8d, [rbx + SEG_CX]
    mov r9d, [rbx + SEG_CY]
    call on_segment_i32
    test eax, eax
    jnz .yes
.check_o2:
    test r13d, r13d
    jnz .check_o3
    mov edi, [rbx + SEG_AX]
    mov esi, [rbx + SEG_AY]
    mov edx, [rbx + SEG_BX]
    mov ecx, [rbx + SEG_BY]
    mov r8d, [rbx + SEG_DX]
    mov r9d, [rbx + SEG_DY]
    call on_segment_i32
    test eax, eax
    jnz .yes
.check_o3:
    test r14d, r14d
    jnz .check_o4
    mov edi, [rbx + SEG_CX]
    mov esi, [rbx + SEG_CY]
    mov edx, [rbx + SEG_DX]
    mov ecx, [rbx + SEG_DY]
    mov r8d, [rbx + SEG_AX]
    mov r9d, [rbx + SEG_AY]
    call on_segment_i32
    test eax, eax
    jnz .yes
.check_o4:
    test r15d, r15d
    jnz .no_pop
    mov edi, [rbx + SEG_CX]
    mov esi, [rbx + SEG_CY]
    mov edx, [rbx + SEG_DX]
    mov ecx, [rbx + SEG_DY]
    mov r8d, [rbx + SEG_BX]
    mov r9d, [rbx + SEG_BY]
    call on_segment_i32
    test eax, eax
    jnz .yes
.no_pop:
    xor eax, eax
    jmp .out
.yes:
    mov eax, 1
    jmp .out
.no:
    xor eax, eax
    ret
.out:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
