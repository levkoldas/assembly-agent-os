; Independent STR R-tree build and query tests against brute force.

format ELF64
use64

include '../lib/geometry/rtree_i32.inc'
extrn rtree_init
extrn rtree_point
extrn rtree_rect

MAXN = 256
OUT_CAP = 256

section '.text' executable
public _start
_start:
    cld

    ; Empty tree.
    xor edi, edi
    mov [ctx + RT_N], rdi
    lea rax, [rects]
    mov [ctx + RT_RECTS], rax
    lea rdi, [ctx]
    call rtree_init
    test eax, eax
    jnz fail1
    lea rdi, [ctx]
    xor esi, esi
    xor edx, edx
    lea rcx, [outbuf]
    mov r8d, OUT_CAP
    call rtree_point
    test rax, rax
    jnz fail2

    ; Single rectangle.
    mov dword [rects + 0], 10
    mov dword [rects + 4], 20
    mov dword [rects + 8], 30
    mov dword [rects + 12], 40
    mov rdi, 1
    mov rsi, 4
    call setup_ctx
    lea rdi, [ctx]
    call rtree_init
    test eax, eax
    jnz fail3
    lea rdi, [ctx]
    mov esi, 20
    mov edx, 30
    lea rcx, [outbuf]
    mov r8d, OUT_CAP
    call rtree_point
    cmp rax, 1
    jne fail4
    cmp dword [outbuf], 0
    jne fail4

    ; Invalid rectangle.
    mov dword [rects + 0], 30
    mov dword [rects + 8], 10
    mov rdi, 1
    mov rsi, 4
    call setup_ctx
    lea rdi, [ctx]
    call rtree_init
    cmp eax, RT_EINVAL
    jne fail5

    ; Insufficient node capacity.
    mov dword [rects + 0], 10
    mov dword [rects + 4], 20
    mov dword [rects + 8], 30
    mov dword [rects + 12], 40
    mov rdi, 1
    mov rsi, 4
    call setup_ctx
    mov qword [ctx + RT_NODECAP], 0
    lea rdi, [ctx]
    call rtree_init
    cmp eax, RT_EFULL
    jne fail6

    ; Random trees at several node capacities.
    mov rax, 0x243f6a8885a308d3
    mov [seed], rax
    mov r15, 200
.random_tree:
    mov r12, r15
    call random_u64
    xor edx, edx
    mov ecx, 13
    div rcx
    lea r13, [rdx + 4]            ; M in 4..16
    mov rdi, r12
    mov rsi, r13
    call setup_ctx
    ; Fill rectangles.
    xor ebx, ebx
.fill_rects:
    cmp rbx, r12
    jae .rects_done
    call random_u64
    xor edx, edx
    mov ecx, 1000
    div rcx
    mov r8, rdx                   ; x0
    call random_u64
    xor edx, edx
    mov ecx, 1000
    div rcx
    mov r9, rdx                   ; y0
    call random_u64
    xor edx, edx
    mov ecx, 80
    div rcx
    inc rdx
    mov r10, rdx                  ; width
    call random_u64
    xor edx, edx
    mov ecx, 80
    div rcx
    inc rdx
    mov r11, rdx                  ; height
    mov rax, rbx
    shl rax, 4
    lea rdi, [rects + rax]
    mov [rdi + RECT_X0], r8d
    mov [rdi + RECT_Y0], r9d
    lea rax, [r8 + r10]
    mov [rdi + RECT_X1], eax
    lea rax, [r9 + r11]
    mov [rdi + RECT_Y1], eax
    inc rbx
    jmp .fill_rects
.rects_done:
    lea rdi, [ctx]
    call rtree_init
    test eax, eax
    jnz fail7

    ; Every rectangle center must be found.
    xor ebx, ebx
.center_loop:
    cmp rbx, r12
    jae .query_points
    mov rax, rbx
    shl rax, 4
    lea rsi, [rects + rax]
    mov esi, [rsi + RECT_X0]
    mov edx, [rects + rax + RECT_Y0]
    ; Use the rectangle's lower corner, which it always contains.
    lea rdi, [ctx]
    lea rcx, [outbuf]
    mov r8d, OUT_CAP
    call rtree_point
    cmp rax, -1
    je fail8
    xor ecx, ecx
.scan_center:
    cmp rcx, rax
    jae fail8
    cmp [outbuf + rcx*4], ebx
    je .center_found
    inc rcx
    jmp .scan_center
.center_found:
    inc rbx
    jmp .center_loop

.query_points:
    mov r14, 300
.point_loop:
    call random_u64
    xor edx, edx
    mov ecx, 1100
    div rcx
    mov r8, rdx                   ; x
    call random_u64
    xor edx, edx
    mov ecx, 1100
    div rcx
    mov r9, rdx                   ; y
    call brute_point
    lea rdi, [ctx]
    mov esi, r8d
    mov edx, r9d
    lea rcx, [outbuf]
    mov r8d, OUT_CAP
    call rtree_point
    cmp rax, -1
    je fail9
    call compare_output
    test eax, eax
    jnz fail9
    dec r14
    jnz .point_loop

.query_rects:
    mov r14, 200
.rect_loop:
    call random_u64
    xor edx, edx
    mov ecx, 900
    div rcx
    mov r8, rdx
    call random_u64
    xor edx, edx
    mov ecx, 900
    div rcx
    mov r9, rdx
    call random_u64
    xor edx, edx
    mov ecx, 200
    div rcx
    inc rdx
    mov r10, rdx
    call random_u64
    xor edx, edx
    mov ecx, 200
    div rcx
    inc rdx
    mov r11, rdx
    lea rdi, [qrect]
    mov [rdi + RECT_X0], r8d
    mov [rdi + RECT_Y0], r9d
    lea rax, [r8 + r10]
    mov [rdi + RECT_X1], eax
    lea rax, [r9 + r11]
    mov [rdi + RECT_Y1], eax
    call brute_rect
    lea rdi, [ctx]
    lea rsi, [qrect]
    lea rdx, [outbuf]
    mov ecx, OUT_CAP
    call rtree_rect
    cmp rax, -1
    je fail10
    call compare_output
    test eax, eax
    jnz fail10
    dec r14
    jnz .rect_loop

    dec r15
    jnz .random_tree

    xor edi, edi
    mov eax, 60
    syscall

; setup_ctx: rdi=N, rsi=M
setup_ctx:
    lea rax, [rects]
    mov [ctx + RT_RECTS], rax
    mov [ctx + RT_N], rdi
    mov [ctx + RT_M], rsi
    lea rax, [nodes]
    mov [ctx + RT_NODES], rax
    mov qword [ctx + RT_NODECAP], MAXN
    lea rax, [children]
    mov [ctx + RT_CHILDREN], rax
    mov qword [ctx + RT_CHILDCAP], MAXN * 2
    lea rax, [entries_a]
    mov [ctx + RT_ENTRIES], rax
    lea rax, [entries_b]
    mov [ctx + RT_ENTRIES2], rax
    lea rax, [keys]
    mov [ctx + RT_KEYS], rax
    lea rax, [scratch]
    mov [ctx + RT_SCRATCH], rax
    lea rax, [qstack]
    mov [ctx + RT_STACK], rax
    mov qword [ctx + RT_STACKCAP], MAXN
    ret

; Count point hits for the current input, setting brute_flags.
; r8d=x, r9d=y -> br_count
brute_point:
    xor rcx, rcx
    xor rbx, rbx
.bp_loop:
    cmp rcx, r12
    jae .bp_done
    mov rax, rcx
    shl rax, 4
    lea rdi, [rects + rax]
    cmp r8d, [rdi + RECT_X0]
    jl .bp_next
    cmp r8d, [rdi + RECT_X1]
    jg .bp_next
    cmp r9d, [rdi + RECT_Y0]
    jl .bp_next
    cmp r9d, [rdi + RECT_Y1]
    jg .bp_next
    mov byte [brute_flags + rcx], 1
    inc rbx
    jmp .bp_next
.bp_next:
    inc rcx
    jmp .bp_loop
.bp_done:
    ret

; Count rectangle overlaps from qrect, setting brute_flags.
brute_rect:
    xor rcx, rcx
    xor rbx, rbx
.br_loop:
    cmp rcx, r12
    jae .br_done
    mov rax, rcx
    shl rax, 4
    lea rdi, [rects + rax]
    mov eax, [qrect + RECT_X0]
    cmp eax, [rdi + RECT_X1]
    jg .br_next
    mov eax, [qrect + RECT_X1]
    cmp eax, [rdi + RECT_X0]
    jl .br_next
    mov eax, [qrect + RECT_Y0]
    cmp eax, [rdi + RECT_Y1]
    jg .br_next
    mov eax, [qrect + RECT_Y1]
    cmp eax, [rdi + RECT_Y0]
    jl .br_next
    mov byte [brute_flags + rcx], 1
    inc rbx
.br_next:
    inc rcx
    jmp .br_loop
.br_done:
    ret

; Compare outbuf/RAX against brute_flags/br_count; clears brute_flags.
compare_output:
    push rbx
    push rcx
    push rdx
    push rsi
    push rdi
    push rbp
    mov rbp, rax
    xor rcx, rcx
    xor rdx, rdx                  ; valid count
.co_loop:
    cmp rcx, rbp
    jae .co_done
    mov eax, [outbuf + rcx*4]
    cmp rax, r12
    jae .co_bad
    cmp byte [brute_flags + rax], 1
    jne .co_bad
    cmp byte [seen_flags + rax], 0
    jne .co_bad
    mov byte [seen_flags + rax], 1
    inc rdx
    inc rcx
    jmp .co_loop
.co_done:
    cmp rdx, rbx
    jne .co_bad
    ; Clear flags.
    xor rcx, rcx
.clear:
    cmp rcx, r12
    jae .co_ok
    mov byte [brute_flags + rcx], 0
    mov byte [seen_flags + rcx], 0
    inc rcx
    jmp .clear
.co_ok:
    xor eax, eax
    jmp .co_out
.co_bad:
    mov eax, 1
.co_out:
    pop rbp
    pop rdi
    pop rsi
    pop rdx
    pop rcx
    pop rbx
    ret

random_u64:
    mov rax, [seed]
    mov rdx, rax
    shl rdx, 13
    xor rax, rdx
    mov rdx, rax
    shr rdx, 7
    xor rax, rdx
    mov rdx, rax
    shl rdx, 17
    xor rax, rdx
    mov [seed], rax
    ret

fail1:  mov eax, 1
        jmp exit
fail2:  mov eax, 2
        jmp exit
fail3:  mov eax, 3
        jmp exit
fail4:  mov eax, 4
        jmp exit
fail5:  mov eax, 5
        jmp exit
fail6:  mov eax, 6
        jmp exit
fail7:  mov eax, 7
        jmp exit
fail8:  mov eax, 8
        jmp exit
fail9:  mov eax, 9
        jmp exit
fail10: mov eax, 10
        jmp exit
exit:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' writeable
seed: dq 0

section '.bss' writeable align 16
ctx: rb RT_SIZE
rects: rb MAXN*16
nodes: rb MAXN*32
children: rb MAXN*2*4
entries_a: rb MAXN*32
entries_b: rb MAXN*32
keys: rb MAXN*8
scratch: rb MAXN*8
qstack: rb MAXN*4
outbuf: rb OUT_CAP*4
qrect: rb 16
brute_flags: rb MAXN
seen_flags: rb MAXN
