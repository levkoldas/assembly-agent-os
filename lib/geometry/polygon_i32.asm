include 'polygon_i32.inc'

format ELF64

section '.text' executable

public convex_hull_i32
public point_in_polygon_i32
extrn orient_i32

; convex_hull_i32(rdi=points, rsi=count, rdx=out, rcx=out capacity)
convex_hull_i32:
 test rdi, rdi
 jz .bad
 test rsi, rsi
 jz .empty
 test rdx, rdx
 jz .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, 8
 mov rbx, rdi
 mov r12, rsi
 mov r13, rdx
 mov r14, rcx
 cmp r12, 1
 jne .multi
 cmp r14, 1
 jb .bad_pop
 mov rax, [rbx]
 mov [r13], rax
 mov eax, 1
 jmp .out
.multi:
 mov rax, r12
 inc rax
 cmp r14, rax
 jb .bad_pop
 mov rdi, rbx
 mov rsi, r12
 call sort_points_i32

 xor r15d, r15d
 xor ebp, ebp
.lower:
 cmp rbp, r12
 jae .lower_done
.lower_pop:
 cmp r15, 2
 jb .lower_push
 lea rdi, [r13 + r15*8 - 16]
 lea rsi, [r13 + r15*8 - 8]
 lea rdx, [rbx + rbp*8]
 call cross_ptr_i32
 test eax, eax
 jg .lower_push
 dec r15
 jmp .lower_pop
.lower_push:
 cmp r15, r14
 jae .bad_pop
 mov rax, [rbx + rbp*8]
 mov [r13 + r15*8], rax
 inc r15
 inc rbp
 jmp .lower
.lower_done:
 lea rax, [r15 + 1]
 mov [rsp], rax
 mov rbp, r12
 sub rbp, 2
.upper:
 js .upper_done
.upper_pop:
 mov rax, [rsp]
 cmp r15, rax
 jb .upper_push
 lea rdi, [r13 + r15*8 - 16]
 lea rsi, [r13 + r15*8 - 8]
 lea rdx, [rbx + rbp*8]
 call cross_ptr_i32
 test eax, eax
 jg .upper_push
 dec r15
 jmp .upper_pop
.upper_push:
 cmp r15, r14
 jae .bad_pop
 mov rax, [rbx + rbp*8]
 mov [r13 + r15*8], rax
 inc r15
 dec rbp
 jmp .upper
.upper_done:
 mov rax, r15
 dec rax
 jmp .out
.empty:
 xor eax, eax
 jmp .ret
.bad_pop:
 mov rax, -1
.out:
 add rsp, 8
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
.ret:
 ret
.bad:
 mov rax, -1
 ret

; cross_ptr_i32(rdi=a, rsi=b, rdx=c) -> eax sign of (b-a) x (c-a)
cross_ptr_i32:
    sub rsp, 8
    call orient_i32
    mov eax, edx
    add rsp, 8
    ret

; point_in_polygon_i32(rdi=points, rsi=count, edx=x, ecx=y)
point_in_polygon_i32:
 test rdi, rdi
 jz .bad
 cmp rsi, 3
 jb .bad
 push rbx
 push rbp
 push r12
 push r13
 push r14
 push r15
 sub rsp, 24
 mov rbx, rdi
 mov r12, rsi
 mov r13d, edx
 mov r14d, ecx
 mov [rsp], r13d
 mov [rsp + 4], r14d
 xor ebp, ebp
 mov r15d, 1
.edge:
 cmp r15, r12
 ja .done
 mov r8, r15
 cmp r8, r12
 jb .edge_index
 xor r8d, r8d
.edge_index:
 lea rdi, [rbx + r15*8 - 8]
 lea rsi, [rbx + r8*8]
 mov rdx, rsp
 call cross_ptr_i32
 mov r8, r15
 cmp r8, r12
 jb .have_index
 xor r8d, r8d
.have_index:
 test eax, eax
 jne .have_cross
 ; Collinear: boundary only when the point lies in the edge box.
 mov rax, r15
 dec rax
 mov ecx, [rbx + rax*8]
 mov edx, [rbx + r8*8]
 cmp ecx, edx
 jle .box_x
 xchg ecx, edx
.box_x:
 cmp r13d, ecx
 jl .no_boundary
 cmp r13d, edx
 jg .no_boundary
 mov ecx, [rbx + rax*8 + 4]
 mov edx, [rbx + r8*8 + 4]
 cmp ecx, edx
 jle .box_y
 xchg ecx, edx
.box_y:
 cmp r14d, ecx
 jl .no_boundary
 cmp r14d, edx
 jg .no_boundary
 mov eax, -1
 jmp .out
.no_boundary:
 inc r15
 jmp .edge

.have_cross:
 mov r10d, eax
 mov rax, r15
 dec rax
 mov eax, [rbx + rax*8 + 4]
 mov edx, [rbx + r8*8 + 4]
 xor ecx, ecx
 cmp eax, r14d
 setg cl
 xor r9d, r9d
 cmp edx, r14d
 setg r9b
 cmp ecx, r9d
 je .next_edge
 cmp edx, eax
 jg .edge_up
 test r10d, r10d
 jns .next_edge
 xor ebp, 1
 jmp .next_edge
.edge_up:
 test r10d, r10d
 jle .next_edge
 xor ebp, 1
.next_edge:
 inc r15
 jmp .edge
.done:
 mov eax, ebp
.out:
 add rsp, 24
 pop r15
 pop r14
 pop r13
 pop r12
 pop rbp
 pop rbx
 ret
.bad:
 mov eax, -1
 ret

; sort_points_i32(rdi=points, rsi=count): ascending (x,y) heapsort.
sort_points_i32:
 push rbx
 push r12
 push r13
 mov rbx, rdi
 mov r12, rsi
 mov r13, r12
 shr r13, 1
.heapify:
 test r13, r13
 jz .extract
 dec r13
 mov rdi, r13
 mov rsi, r12
 call sift_point_i32
 jmp .heapify
.extract:
 mov r13, r12
 dec r13
.next:
 test r13, r13
 jz .done
 mov rax, [rbx]
 mov rdx, [rbx + r13*8]
 mov [rbx], rdx
 mov [rbx + r13*8], rax
 xor edi, edi
 mov rsi, r13
 call sift_point_i32
 dec r13
 jmp .next
.done:
 pop r13
 pop r12
 pop rbx
 ret

; sift_point_i32(rdi=root, rsi=end): restore max heap over [root, end).
sift_point_i32:
 mov r8, rdi
.loop:
 lea r9, [r8 + r8 + 1]
 cmp r9, rsi
 jae .done
 lea r10, [r9 + 1]
 cmp r10, rsi
 jae .no_right
 mov eax, [rbx + r10*8]
 cmp eax, [rbx + r9*8]
 jg .take_right
 jl .no_right
 mov eax, [rbx + r10*8 + 4]
 cmp eax, [rbx + r9*8 + 4]
 jle .no_right
.take_right:
 mov r9, r10
.no_right:
 mov eax, [rbx + r9*8]
 cmp eax, [rbx + r8*8]
 jg .swap
 jl .done
 mov eax, [rbx + r9*8 + 4]
 cmp eax, [rbx + r8*8 + 4]
 jle .done
.swap:
 mov rax, [rbx + r8*8]
 mov rdx, [rbx + r9*8]
 mov [rbx + r8*8], rdx
 mov [rbx + r9*8], rax
 mov r8, r9
 jmp .loop
.done:
 ret
