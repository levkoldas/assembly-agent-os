; rtree_i32.asm - packed static STR R-tree over i32 rectangles.

format ELF64
use64

include 'rtree_i32.inc'

extrn stable_merge_sort_u64

public rtree_init
public rtree_point
public rtree_rect

section '.text' executable

; Pack sortable center keys for entries[start..start+len).
; rdi=entries, rsi=start, rdx=len, rcx=keys, r8d=axis (0=x,1=y)
rtree_pack_keys:
    push rbx
    push rbp
    xor r9, r9
.loop:
    cmp r9, rdx
    jae .done
    mov rax, r9
    add rax, rsi
    shl rax, 5
    add rax, rdi
    test r8d, r8d
    jnz .axis_y
    movsxd r10, dword [rax + RE_X0]
    movsxd r11, dword [rax + RE_X1]
    jmp .center
.axis_y:
    movsxd r10, dword [rax + RE_Y0]
    movsxd r11, dword [rax + RE_Y1]
.center:
    add r10, r11
    sar r10, 1
    xor r10d, 0x80000000
    shl r10, 32
    mov r11, r9
    add r11, rsi
    or r10, r11
    mov [rcx + r11*8], r10
    inc r9
    jmp .loop
.done:
    pop rbp
    pop rbx
    ret

; Sort entries[start..start+len) on one axis.
; rdi=entries, rsi=start, rdx=len, rcx=keys, r8=scratch, r9d=axis
rtree_sort_slice:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbp, r8
    mov ebx, r9d
    sub rsp, 8
    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    mov rcx, r15
    mov r8d, ebx
    call rtree_pack_keys
    lea rdi, [r15 + r13*8]
    mov rsi, r14
    mov rdx, rbp
    call stable_merge_sort_u64
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rtree_init(rdi=ctx) -> eax
rtree_init:
    test rdi, rdi
    jz .bad_early
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 216
    mov r12, rdi

    mov r15, [r12 + RT_N]
    mov rbp, [r12 + RT_M]
    mov [rsp + 0], r15
    mov [rsp + 8], rbp
    test r15, r15
    jz .empty
    cmp rbp, 2
    jb .bad
    mov rax, 0xFFFFFFFF
    cmp r15, rax
    ja .bad

    mov r13, [r12 + RT_RECTS]
    test r13, r13
    jz .bad
    mov [rsp + 16], r13
    mov rax, [r12 + RT_NODES]
    test rax, rax
    jz .bad
    mov [rsp + 24], rax
    mov rcx, [r12 + RT_NODECAP]
    mov [rsp + 32], rcx
    cmp rcx, r15
    jb .full
    mov rax, [r12 + RT_CHILDREN]
    test rax, rax
    jz .bad
    mov [rsp + 40], rax
    mov rcx, [r12 + RT_CHILDCAP]
    mov [rsp + 48], rcx
    mov rax, r15
    shl rax, 1
    jc .bad
    cmp rcx, rax
    jb .full
    mov rax, [r12 + RT_ENTRIES]
    test rax, rax
    jz .bad
    mov [rsp + 56], rax
    mov rax, [r12 + RT_ENTRIES2]
    test rax, rax
    jz .bad
    mov [rsp + 64], rax
    mov rax, [r12 + RT_KEYS]
    test rax, rax
    jz .bad
    mov [rsp + 72], rax
    mov rax, [r12 + RT_SCRATCH]
    test rax, rax
    jz .bad
    mov [rsp + 80], rax
    mov rax, [r12 + RT_STACK]
    test rax, rax
    jz .bad
    mov [rsp + 88], rax
    mov rax, [r12 + RT_STACKCAP]
    mov [rsp + 96], rax
    cmp rax, r15
    jb .full

    ; Validate and copy rectangles into level-0 entries.
    xor rcx, rcx
.copy_rects:
    cmp rcx, r15
    jae .copy_done
    mov rax, rcx
    shl rax, 4
    add rax, r13
    movsxd rdx, dword [rax + RECT_X0]
    movsxd rsi, dword [rax + RECT_X1]
    cmp rdx, rsi
    jg .bad
    movsxd rdx, dword [rax + RECT_Y0]
    movsxd rsi, dword [rax + RECT_Y1]
    cmp rdx, rsi
    jg .bad
    mov rdi, [rsp + 56]
    mov rax, rcx
    shl rax, 5
    add rdi, rax
    mov rax, rcx
    shl rax, 4
    add rax, r13
    mov edx, [rax + RECT_X0]
    mov [rdi + RE_X0], edx
    mov edx, [rax + RECT_Y0]
    mov [rdi + RE_Y0], edx
    mov edx, [rax + RECT_X1]
    mov [rdi + RE_X1], edx
    mov edx, [rax + RECT_Y1]
    mov [rdi + RE_Y1], edx
    mov [rdi + RE_CHILD], ecx
    inc rcx
    jmp .copy_rects
.copy_done:
    mov [rsp + 104], r15          ; current entry count
    mov qword [rsp + 112], 0      ; node count
    mov qword [rsp + 120], 0      ; child pool position
    mov qword [rsp + 128], 1      ; leaf level
    mov qword [rsp + 136], 0      ; depth

    cmp r15, 1
    jne .level_loop
    ; Single rectangle: create one leaf root.
    mov rdi, [rsp + 24]
    mov rax, [rsp + 56]
    mov edx, [rax + RE_X0]
    mov [rdi + RN_X0], edx
    mov edx, [rax + RE_Y0]
    mov [rdi + RN_Y0], edx
    mov edx, [rax + RE_X1]
    mov [rdi + RN_X1], edx
    mov edx, [rax + RE_Y1]
    mov [rdi + RN_Y1], edx
    mov dword [rdi + RN_FIRST], 0
    mov dword [rdi + RN_COUNT], 1
    mov dword [rdi + RN_LEAF], 1
    mov rax, [rsp + 40]
    mov dword [rax], 0
    mov qword [rsp + 112], 1
    mov qword [rsp + 136], 1
    jmp .success

.level_loop:
    mov r15, [rsp + 104]
    cmp r15, 1
    jbe .level_done

    ; nodes_wanted = ceil(count/M)
    mov rax, r15
    add rax, rbp
    dec rax
    xor edx, edx
    div rbp
    mov [rsp + 152], rax          ; nodes_wanted
    ; slices = smallest s with s*s >= nodes_wanted
    mov rcx, 1
.sqrt_loop:
    mov rax, rcx
    imul rax, rcx
    cmp rax, [rsp + 152]
    jae .sqrt_done
    inc rcx
    jmp .sqrt_loop
.sqrt_done:
    mov [rsp + 160], rcx          ; slices
    ; slice_size = ceil(count/slices)
    mov rax, r15
    add rax, rcx
    dec rax
    xor edx, edx
    div rcx
    mov [rsp + 168], rax          ; slice size

    ; Sort all entries by x.
    mov rdi, [rsp + 56]
    xor esi, esi
    mov rdx, r15
    mov rcx, [rsp + 72]
    mov r8, [rsp + 80]
    xor r9d, r9d
    call rtree_sort_slice

    mov qword [rsp + 144], 0      ; nodes this level
    mov qword [rsp + 176], 0      ; slice index
.slice_loop:
    mov rax, [rsp + 176]
    cmp rax, [rsp + 160]
    jae .slice_done
    mov rsi, rax
    imul rsi, [rsp + 168]         ; start
    cmp rsi, r15
    jae .slice_done
    mov rdx, rsi
    add rdx, [rsp + 168]          ; end candidate
    cmp rdx, r15
    jbe .end_ok
    mov rdx, r15
.end_ok:
    mov [rsp + 184], rsi          ; start
    mov [rsp + 192], rdx          ; end
    ; Sort this slice by y.
    mov rdi, [rsp + 56]
    sub rdx, rsi                  ; length
    mov rcx, [rsp + 72]
    mov r8, [rsp + 80]
    mov r9d, 1
    call rtree_sort_slice

    mov rbx, [rsp + 184]          ; position
.chunk_loop:
    cmp rbx, [rsp + 192]
    jae .next_slice
    mov r14, rbx
    add r14, rbp                  ; chunk end candidate
    cmp r14, [rsp + 192]
    jbe .chunk_end_ok
    mov r14, [rsp + 192]
.chunk_end_ok:
    ; Capacity checks.
    mov rax, [rsp + 112]
    cmp rax, [rsp + 32]
    jae .full
    mov rcx, [rsp + 120]
    mov rdx, r14
    sub rdx, rbx
    add rcx, rdx
    cmp rcx, [rsp + 48]
    ja .full

    ; Aggregate bounds.
    mov rax, [rsp + 72]
    mov eax, [rax + rbx*8]        ; first entry index
    mov rdi, [rsp + 56]
    mov rcx, rax
    shl rcx, 5
    add rcx, rdi
    mov r8d, [rcx + RE_X0]
    mov r9d, [rcx + RE_Y0]
    mov r10d, [rcx + RE_X1]
    mov r11d, [rcx + RE_Y1]
    lea rsi, [rbx + 1]
.agg_loop:
    cmp rsi, r14
    jae .agg_done
    mov rax, [rsp + 72]
    mov eax, [rax + rsi*8]
    shl rax, 5
    add rax, rdi
    cmp [rax + RE_X0], r8d
    jge .agg_x0
    mov r8d, [rax + RE_X0]
.agg_x0:
    cmp [rax + RE_Y0], r9d
    jge .agg_y0
    mov r9d, [rax + RE_Y0]
.agg_y0:
    cmp [rax + RE_X1], r10d
    jle .agg_x1
    mov r10d, [rax + RE_X1]
.agg_x1:
    cmp [rax + RE_Y1], r11d
    jle .agg_y1
    mov r11d, [rax + RE_Y1]
.agg_y1:
    inc rsi
    jmp .agg_loop
.agg_done:
    ; Write node.
    mov rax, [rsp + 112]
    shl rax, 5
    add rax, [rsp + 24]
    mov [rax + RN_X0], r8d
    mov [rax + RN_Y0], r9d
    mov [rax + RN_X1], r10d
    mov [rax + RN_Y1], r11d
    mov rdx, [rsp + 120]
    mov [rax + RN_FIRST], edx
    mov rdx, r14
    sub rdx, rbx
    mov [rax + RN_COUNT], edx
    mov rdx, [rsp + 128]
    mov [rax + RN_LEAF], edx

    ; Append children in sorted order.
    mov rdi, [rsp + 40]
    mov rdx, [rsp + 120]
    mov rsi, rbx
.child_loop:
    cmp rsi, r14
    jae .children_done
    mov rax, [rsp + 72]
    mov eax, [rax + rsi*8]
    shl rax, 5
    add rax, [rsp + 56]
    mov eax, [rax + RE_CHILD]
    mov [rdi + rdx*4], eax
    inc rdx
    inc rsi
    jmp .child_loop
.children_done:
    mov [rsp + 120], rdx

    ; Write next-level entry for this node.
    mov rax, [rsp + 144]
    shl rax, 5
    add rax, [rsp + 64]
    mov rdi, [rsp + 112]
    shl rdi, 5
    add rdi, [rsp + 24]
    mov edx, [rdi + RN_X0]
    mov [rax + RE_X0], edx
    mov edx, [rdi + RN_Y0]
    mov [rax + RE_Y0], edx
    mov edx, [rdi + RN_X1]
    mov [rax + RE_X1], edx
    mov edx, [rdi + RN_Y1]
    mov [rax + RE_Y1], edx
    mov rdx, [rsp + 112]
    mov [rax + RE_CHILD], edx
    inc qword [rsp + 112]
    inc qword [rsp + 144]
    add rbx, rbp
    jmp .chunk_loop

.next_slice:
    inc qword [rsp + 176]
    jmp .slice_loop
.slice_done:
    ; Swap entry arrays and continue with node entries.
    mov rax, [rsp + 56]
    mov rcx, [rsp + 64]
    mov [rsp + 56], rcx
    mov [rsp + 64], rax
    mov rax, [rsp + 144]
    mov [rsp + 104], rax
    mov qword [rsp + 128], 0
    inc qword [rsp + 136]
    jmp .level_loop

.level_done:
    ; The final level created exactly one node.
    mov rax, [rsp + 112]
    test rax, rax
    jz .bad
    dec rax
    mov [r12 + RT_ROOT], eax
    mov rcx, [rsp + 112]
    mov [r12 + RT_NODECOUNT], ecx
    mov rcx, [rsp + 136]
    mov [r12 + RT_DEPTH], ecx
    xor eax, eax
    jmp .out
.success:
    mov rax, [rsp + 112]
    test rax, rax
    jz .bad
    ; root was always node 0 for the single-rectangle case
    mov dword [r12 + RT_ROOT], 0
    mov rcx, [rsp + 112]
    mov [r12 + RT_NODECOUNT], ecx
    mov rcx, [rsp + 136]
    mov [r12 + RT_DEPTH], ecx
    xor eax, eax
    jmp .out
.empty:
    mov dword [r12 + RT_ROOT], -1
    mov dword [r12 + RT_NODECOUNT], 0
    mov dword [r12 + RT_DEPTH], 0
    xor eax, eax
    jmp .out
.full:
    mov eax, RT_EFULL
    jmp .out
.bad:
    mov eax, RT_EINVAL
.out:
    add rsp, 216
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.bad_early:
    mov eax, RT_EINVAL
    ret

; rtree_point(rdi=ctx, esi=x, edx=y, rcx=out, r8=cap) -> rax count or -1
rtree_point:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    test rdi, rdi
    jz .bad
    mov r12, rdi
    mov r13d, esi
    mov r14d, edx
    mov r15, rcx
    mov rbp, r8
    mov eax, [r12 + RT_NODECOUNT]
    test eax, eax
    jz .zero
    test rbp, rbp
    jz .bad
    test r15, r15
    jz .bad
    mov rbx, [r12 + RT_STACK]
    mov eax, [r12 + RT_ROOT]
    mov [rbx], eax
    mov r8, 1                    ; stack top
    xor r9, r9                   ; output count
.point_loop:
    test r8, r8
    jz .done
    dec r8
    mov eax, [rbx + r8*4]
    shl rax, 5
    add rax, [r12 + RT_NODES]
    cmp r13d, [rax + RN_X0]
    jl .point_loop
    cmp r13d, [rax + RN_X1]
    jg .point_loop
    cmp r14d, [rax + RN_Y0]
    jl .point_loop
    cmp r14d, [rax + RN_Y1]
    jg .point_loop
    cmp dword [rax + RN_LEAF], 0
    jne .point_leaf
    ; Push children.
    mov ecx, [rax + RN_FIRST]
    mov edx, [rax + RN_COUNT]
    xor esi, esi
.push_children:
    cmp esi, edx
    jae .point_loop
    mov rdi, [r12 + RT_CHILDREN]
    mov edi, [rdi + rcx*4]
    cmp r8, [r12 + RT_STACKCAP]
    jae .bad
    mov [rbx + r8*4], edi
    inc r8
    inc rcx
    inc esi
    jmp .push_children
.point_leaf:
    mov ecx, [rax + RN_FIRST]
    mov edx, [rax + RN_COUNT]
    xor esi, esi
.point_entries:
    cmp esi, edx
    jae .point_loop
    mov rdi, [r12 + RT_CHILDREN]
    mov edi, [rdi + rcx*4]
    mov rax, rdi
    shl rax, 4
    add rax, [r12 + RT_RECTS]
    cmp r13d, [rax + RECT_X0]
    jl .point_next
    cmp r13d, [rax + RECT_X1]
    jg .point_next
    cmp r14d, [rax + RECT_Y0]
    jl .point_next
    cmp r14d, [rax + RECT_Y1]
    jg .point_next
    cmp r9, rbp
    jae .bad
    mov [r15 + r9*4], edi
    inc r9
.point_next:
    inc rcx
    inc esi
    jmp .point_entries
.done:
    mov rax, r9
    jmp .out
.zero:
    xor eax, eax
    jmp .out
.bad:
    mov rax, -1
.out:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rtree_rect(rdi=ctx, rsi=query rect, rdx=out, rcx=cap) -> rax count or -1
rtree_rect:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov eax, [r12 + RT_NODECOUNT]
    test eax, eax
    jz .zero
    test r15, r15
    jz .bad
    test r14, r14
    jz .bad
    mov rbx, [r12 + RT_STACK]
    mov rax, [r13]
    mov [rsp], rax
    mov rax, [r13 + 8]
    mov [rsp + 8], rax
    mov eax, [r12 + RT_ROOT]
    mov [rbx], eax
    mov r8, 1
    xor r9, r9
.rect_loop:
    test r8, r8
    jz .done
    dec r8
    mov eax, [rbx + r8*4]
    shl rax, 5
    add rax, [r12 + RT_NODES]
    ; overlap test node vs query
    mov ecx, [rsp + 0]
    cmp ecx, [rax + RN_X1]
    jg .rect_loop
    mov ecx, [rsp + 8]
    cmp ecx, [rax + RN_X0]
    jl .rect_loop
    mov ecx, [rsp + 4]
    cmp ecx, [rax + RN_Y1]
    jg .rect_loop
    mov ecx, [rsp + 12]
    cmp ecx, [rax + RN_Y0]
    jl .rect_loop
    cmp dword [rax + RN_LEAF], 0
    jne .rect_leaf
    mov ecx, [rax + RN_FIRST]
    mov edx, [rax + RN_COUNT]
    xor esi, esi
.rect_push:
    cmp esi, edx
    jae .rect_loop
    mov rdi, [r12 + RT_CHILDREN]
    mov edi, [rdi + rcx*4]
    cmp r8, [r12 + RT_STACKCAP]
    jae .bad
    mov [rbx + r8*4], edi
    inc r8
    inc rcx
    inc esi
    jmp .rect_push
.rect_leaf:
    mov ecx, [rax + RN_FIRST]
    mov edx, [rax + RN_COUNT]
    xor esi, esi
.rect_entries:
    cmp esi, edx
    jae .rect_loop
    mov rdi, [r12 + RT_CHILDREN]
    mov edi, [rdi + rcx*4]
    mov rax, rdi
    shl rax, 4
    add rax, [r12 + RT_RECTS]
    mov r10d, [rsp + 0]
    cmp r10d, [rax + RECT_X1]
    jg .rect_next
    mov r10d, [rsp + 8]
    cmp r10d, [rax + RECT_X0]
    jl .rect_next
    mov r10d, [rsp + 4]
    cmp r10d, [rax + RECT_Y1]
    jg .rect_next
    mov r10d, [rsp + 12]
    cmp r10d, [rax + RECT_Y0]
    jl .rect_next
    cmp r9, r15
    jae .bad
    mov [r14 + r9*4], edi
    inc r9
.rect_next:
    inc rcx
    inc esi
    jmp .rect_entries
.done:
    mov rax, r9
    jmp .out
.zero:
    xor eax, eax
    jmp .out
.bad:
    mov rax, -1
.out:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
