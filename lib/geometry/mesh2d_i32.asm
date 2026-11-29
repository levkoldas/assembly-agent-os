include 'orient_i32.inc'
include 'mesh2d_i32.inc'

format ELF64
use64

section '.text' executable

public mesh2d_init
public mesh2d_add
public mesh2d_set_neighbor
public mesh2d_retarget
public mesh2d_flip_illegal
extrn orient_i32
extrn incircle_i32

; rdi=ctx -> eax=1 when header is coherent
mesh_valid:
    test rdi, rdi
    jz .bad
    mov rax, [rdi + MESH_TRIS]
    test rax, rax
    jz .bad
    mov rcx, [rdi + MESH_CAPACITY]
    test rcx, rcx
    jz .bad
    mov rdx, MESH_MAX_CAPACITY
    cmp rcx, rdx
    ja .bad
    mov rax, [rdi + MESH_COUNT]
    cmp rax, rcx
    ja .bad
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret

; rdi=ctx, rsi=index -> rax=triangle pointer
mesh_tri:
    mov rax, rsi
    lea rax, [rax + rax * 2]
    shl rax, 3
    add rax, [rdi + MESH_TRIS]
    ret

; rdi=ctx, esi=triangle, rdx=target -> eax=0 and ecx=edge, or eax=1
mesh_link_valid:
    mov r8, [rdi + MESH_COUNT]
    cmp rsi, r8
    jae .bad
    mov rax, rsi
    lea rax, [rax + rax * 2]
    shl rax, 3
    add rax, [rdi + MESH_TRIS]
    xor ecx, ecx
.loop:
    cmp dword [rax + TRI_N0 + rcx * 4], edx
    je .yes
    inc ecx
    cmp ecx, 3
    jb .loop
.bad:
    mov eax, 1
    mov ecx, -1
    ret
.yes:
    xor eax, eax
    ret

; mesh2d_init(rdi=ctx, rsi=triangles, rdx=capacity)
mesh2d_init:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    test r12, r12
    jz .bad
    test r13, r13
    jz .bad
    test r14, r14
    jz .bad
    mov rax, MESH_MAX_CAPACITY
    cmp r14, rax
    ja .bad
    mov [r12 + MESH_TRIS], r13
    mov qword [r12 + MESH_COUNT], 0
    mov [r12 + MESH_CAPACITY], r14
    mov qword [r12 + MESH_SIZE_FIELD], MESH_SIZE
    xor eax, eax
    jmp .done
.bad:
    mov eax, MESH_EINVAL
.done:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; mesh2d_add(rdi=ctx, esi=v0, edx=v1, ecx=v2, r8=&index)
mesh2d_add:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13d, esi
    mov r14d, edx
    mov ebx, ecx
    mov rbp, r8
    test r12, r12
    jz .bad
    test rbp, rbp
    jz .bad
    mov rdi, r12
    call mesh_valid
    test eax, eax
    jz .bad
    mov rax, [r12 + MESH_COUNT]
    cmp rax, [r12 + MESH_CAPACITY]
    jae .full
    mov rdi, r12
    mov rsi, rax
    call mesh_tri
    mov [rax + TRI_V0], r13d
    mov [rax + TRI_V1], r14d
    mov [rax + TRI_V2], ebx
    mov dword [rax + TRI_N0], -1
    mov dword [rax + TRI_N1], -1
    mov dword [rax + TRI_N2], -1
    mov rax, [r12 + MESH_COUNT]
    mov [rbp], eax
    inc qword [r12 + MESH_COUNT]
    xor eax, eax
    jmp .done
.full:
    mov eax, MESH_EFULL
    jmp .done
.bad:
    mov eax, MESH_EINVAL
.done:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; mesh2d_set_neighbor(rdi=ctx, esi=t, edx=edge, ecx=neighbor)
mesh2d_set_neighbor:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13d, esi
    mov r14d, edx
    mov ebx, ecx
    test r12, r12
    jz .bad
    cmp r14d, 3
    jae .bad
    mov rdi, r12
    call mesh_valid
    test eax, eax
    jz .bad
    cmp r13, [r12 + MESH_COUNT]
    jae .bad
    cmp ebx, -1
    je .store
    cmp ebx, r13d
    je .bad
    cmp rbx, [r12 + MESH_COUNT]
    jae .bad
.store:
    mov rdi, r12
    mov rsi, r13
    call mesh_tri
    mov [rax + TRI_N0 + r14 * 4], ebx
    xor eax, eax
    jmp .done
.bad:
    mov eax, MESH_EINVAL
.done:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; mesh2d_retarget(rdi=ctx, esi=triangle, edx=old, ecx=new)
mesh2d_retarget:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13d, esi
    mov r14d, edx
    mov ebx, ecx
    test r12, r12
    jz .bad
    mov rdi, r12
    call mesh_valid
    test eax, eax
    jz .bad
    cmp r13, [r12 + MESH_COUNT]
    jae .bad
    cmp ebx, -1
    je .bad
    cmp rbx, [r12 + MESH_COUNT]
    jae .bad
    mov rdi, r12
    mov rsi, r13
    call mesh_tri
    xor ecx, ecx
.loop:
    cmp dword [rax + TRI_N0 + rcx * 4], r14d
    je .found
    inc ecx
    cmp ecx, 3
    jb .loop
    jmp .bad
.found:
    mov [rax + TRI_N0 + rcx * 4], ebx
    xor eax, eax
    jmp .done
.bad:
    mov eax, MESH_EINVAL
.done:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; mesh2d_flip_illegal(rdi=ctx, rsi=points, rdx=point_count,
;                     ecx=t, r8d=edge, r9=&flipped)
mesh2d_flip_illegal:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 152
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15d, ecx
    mov ebx, r8d
    mov rbp, r9
    test r12, r12
    jz .invalid
    test r13, r13
    jz .invalid
    test r14, r14
    jz .invalid
    test rbp, rbp
    jz .invalid
    mov rdi, r12
    call mesh_valid
    test eax, eax
    jz .invalid
    cmp r15, [r12 + MESH_COUNT]
    jae .invalid
    cmp ebx, 3
    jae .invalid
    mov dword [rbp], 0

    mov rdi, r12
    mov rsi, r15
    call mesh_tri
    mov r10, rax
    movsxd rax, dword [r10 + TRI_N0 + rbx * 4]
    cmp rax, -1
    je .ok
    test rax, rax
    js .invalid
    cmp rax, [r12 + MESH_COUNT]
    jae .invalid
    mov [rsp + 136], rax

    ; Find reciprocal edge in u.
    mov rdi, r12
    mov rsi, rax
    call mesh_tri
    mov r9, rax
    xor ecx, ecx
.find_f:
    mov eax, [r9 + TRI_N0 + rcx * 4]
    cmp eax, r15d
    je .found_f
    inc ecx
    cmp ecx, 3
    jb .find_f
    jmp .invalid
.found_f:
    mov [rsp + 32], rcx

    ; e1/e2 and f1/f2.
    lea eax, [rbx + 1]
    cmp eax, 3
    jb .e1_ok
    xor eax, eax
.e1_ok:
    mov [rsp + 40], rax
    lea eax, [rbx + 2]
    cmp eax, 3
    jb .e2_ok
    sub eax, 3
.e2_ok:
    mov [rsp + 48], rax
    lea eax, [rcx + 1]
    cmp eax, 3
    jb .f1_ok
    xor eax, eax
.f1_ok:
    mov [rsp + 56], rax
    lea eax, [rcx + 2]
    cmp eax, 3
    jb .f2_ok
    sub eax, 3
.f2_ok:
    mov [rsp + 64], rax

    ; a=v[e], b=v[e1], c=v[e2] from t; d=v[f] from u.
    mov eax, [r10 + rbx * 4]
    mov [rsp + 0], rax
    mov rdx, [rsp + 40]
    mov eax, [r10 + rdx * 4]
    mov [rsp + 8], rax
    mov rdx, [rsp + 48]
    mov eax, [r10 + rdx * 4]
    mov [rsp + 16], rax
    mov rdx, [rsp + 32]
    mov eax, [r9 + rdx * 4]
    mov [rsp + 24], rax

    ; Shared edge must appear as (c,b) in u.
    mov rdx, [rsp + 56]
    mov eax, [r9 + rdx * 4]
    cmp eax, [rsp + 16]
    jne .invalid
    mov rdx, [rsp + 64]
    mov eax, [r9 + rdx * 4]
    cmp eax, [rsp + 8]
    jne .invalid

    ; All vertex indices must address points.
    mov rax, [rsp + 0]
    cmp rax, r14
    jae .invalid
    mov rax, [rsp + 8]
    cmp rax, r14
    jae .invalid
    mov rax, [rsp + 16]
    cmp rax, r14
    jae .invalid
    mov rax, [rsp + 24]
    cmp rax, r14
    jae .invalid

    ; orient(a,b,c) > 0
    mov rax, [rsp + 0]
    lea rdi, [r13 + rax * 8]
    mov rax, [rsp + 8]
    lea rsi, [r13 + rax * 8]
    mov rax, [rsp + 16]
    lea rdx, [r13 + rax * 8]
    call orient_i32
    test eax, eax
    jnz .invalid
    cmp edx, 0
    jle .ok

    ; Convexity: orient(a,b,d) > 0 and orient(d,c,a) > 0.
    mov rax, [rsp + 0]
    lea rdi, [r13 + rax * 8]
    mov rax, [rsp + 8]
    lea rsi, [r13 + rax * 8]
    mov rax, [rsp + 24]
    lea rdx, [r13 + rax * 8]
    call orient_i32
    test eax, eax
    jnz .invalid
    cmp edx, 0
    jle .ok
    mov rax, [rsp + 24]
    lea rdi, [r13 + rax * 8]
    mov rax, [rsp + 16]
    lea rsi, [r13 + rax * 8]
    mov rax, [rsp + 0]
    lea rdx, [r13 + rax * 8]
    call orient_i32
    test eax, eax
    jnz .invalid
    cmp edx, 0
    jle .ok

    ; incircle(a,b,c,d) > 0
    mov rax, [rsp + 0]
    lea rdi, [r13 + rax * 8]
    mov rax, [rsp + 8]
    lea rsi, [r13 + rax * 8]
    mov rax, [rsp + 16]
    lea rdx, [r13 + rax * 8]
    mov rax, [rsp + 24]
    lea rcx, [r13 + rax * 8]
    call incircle_i32
    test eax, eax
    jnz .invalid
    cmp edx, 0
    jle .ok

    ; Save old outer neighbours and validate reciprocal links.
    mov rdi, r12
    mov rsi, r15
    call mesh_tri
    mov r10, rax
    mov rdx, [rsp + 40]
    mov eax, [r10 + TRI_N0 + rdx * 4]
    mov [rsp + 80], eax                 ; nCA
    mov rdx, [rsp + 48]
    mov eax, [r10 + TRI_N0 + rdx * 4]
    mov [rsp + 72], eax                 ; nAB
    mov rsi, [rsp + 136]
    mov rdi, r12
    call mesh_tri
    mov r9, rax
    mov rdx, [rsp + 56]
    mov eax, [r9 + TRI_N0 + rdx * 4]
    mov [rsp + 88], eax                 ; nBD
    mov rdx, [rsp + 64]
    mov eax, [r9 + TRI_N0 + rdx * 4]
    mov [rsp + 96], eax                 ; nDC

    mov eax, [rsp + 72]
    cmp eax, -1
    je .nAB_skip
    mov rdi, r12
    mov esi, eax
    mov rdx, r15
    call mesh_link_valid
    test eax, eax
    jnz .invalid
    mov eax, ecx
    mov [rsp + 104], rax
.nAB_skip:
    mov eax, [rsp + 80]
    cmp eax, -1
    je .nCA_skip
    mov rdi, r12
    mov esi, eax
    mov rdx, r15
    call mesh_link_valid
    test eax, eax
    jnz .invalid
    mov eax, ecx
    mov [rsp + 112], rax
.nCA_skip:
    mov eax, [rsp + 88]
    cmp eax, -1
    je .nBD_skip
    mov rdi, r12
    mov esi, eax
    mov rdx, [rsp + 136]
    call mesh_link_valid
    test eax, eax
    jnz .invalid
    mov eax, ecx
    mov [rsp + 120], rax
.nBD_skip:
    mov eax, [rsp + 96]
    cmp eax, -1
    je .nDC_skip
    mov rdi, r12
    mov esi, eax
    mov rdx, [rsp + 136]
    call mesh_link_valid
    test eax, eax
    jnz .invalid
    mov eax, ecx
    mov [rsp + 128], rax
.nDC_skip:

    ; Rewrite t = (a,b,d).
    mov rdi, r12
    mov rsi, r15
    call mesh_tri
    mov r10, rax
    mov rdx, rbx
    mov eax, [rsp + 0]
    mov [r10 + rdx * 4], eax
    mov rdx, [rsp + 40]
    mov eax, [rsp + 8]
    mov [r10 + rdx * 4], eax
    mov rdx, [rsp + 48]
    mov eax, [rsp + 24]
    mov [r10 + rdx * 4], eax
    mov rdx, rbx
    mov eax, [rsp + 88]
    mov [r10 + TRI_N0 + rdx * 4], eax
    mov rdx, [rsp + 40]
    mov eax, [rsp + 136]
    mov [r10 + TRI_N0 + rdx * 4], eax
    mov rdx, [rsp + 48]
    mov eax, [rsp + 72]
    mov [r10 + TRI_N0 + rdx * 4], eax

    ; Rewrite u = (a,d,c).
    mov rdi, r12
    mov rsi, [rsp + 136]
    call mesh_tri
    mov r9, rax
    mov rdx, [rsp + 32]
    mov eax, [rsp + 0]
    mov [r9 + rdx * 4], eax
    mov rdx, [rsp + 56]
    mov eax, [rsp + 24]
    mov [r9 + rdx * 4], eax
    mov rdx, [rsp + 64]
    mov eax, [rsp + 16]
    mov [r9 + rdx * 4], eax
    mov rdx, [rsp + 32]
    mov eax, [rsp + 96]
    mov [r9 + TRI_N0 + rdx * 4], eax
    mov rdx, [rsp + 56]
    mov eax, [rsp + 80]
    mov [r9 + TRI_N0 + rdx * 4], eax
    mov rdx, [rsp + 64]
    mov eax, r15d
    mov [r9 + TRI_N0 + rdx * 4], eax

    ; Retarget nCA from t to u and nBD from u to t.
    mov eax, [rsp + 80]
    cmp eax, -1
    je .retarget_bd
    mov rdi, r12
    mov esi, eax
    call mesh_tri
    mov rdx, [rsp + 112]
    mov ecx, [rsp + 136]
    mov [rax + TRI_N0 + rdx * 4], ecx
.retarget_bd:
    mov eax, [rsp + 88]
    cmp eax, -1
    je .flipped
    mov rdi, r12
    mov esi, eax
    call mesh_tri
    mov rdx, [rsp + 120]
    mov [rax + TRI_N0 + rdx * 4], r15d
.flipped:
    mov dword [rbp], 1
    xor eax, eax
    jmp .done
.ok:
    xor eax, eax
    jmp .done
.invalid:
    mov eax, MESH_EINVAL
.done:
    add rsp, 152
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
