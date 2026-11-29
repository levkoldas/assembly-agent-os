include 'segment_sweep_i32.inc'
include 'sweep_event_heap.inc'
include 'active_edge_set_i32.inc'
include 'rational2_i128.inc'
include 'segment_sweep_endpoints.inc'
include 'pairwise_segment_intersections.inc'

format ELF64
use64

section '.text' executable

public segment_sweep_init
public segment_sweep_run

extrn event_heap_init
extrn event_heap_push
extrn event_heap_pop
extrn active_edge_set_insert
extrn active_edge_set_remove
extrn active_edge_set_index
extrn active_edge_set_contains
extrn active_edge_set_swap
extrn segment_sweep_push_endpoints
extrn segments_intersect_i32
extrn segment_intersection_i32
extrn hpoint_cmp_xy

; internal: already_reported(ctx, a, b) -> eax 1/0
sw_already:
    mov r8, [rdi + SW_OUT]
    mov r9, [rdi + SW_OUT_COUNT]
    xor ecx, ecx
.loop:
    cmp rcx, r9
    jae .no
    mov eax, ecx
    shl rax, 6
    add rax, r8
    cmp [rax + PWI_A], esi
    jne .next
    cmp [rax + PWI_B], edx
    je .yes
.next:
    inc rcx
    jmp .loop
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret

; internal: append_result(ctx, a, b, point) -> eax 0/1
sw_append:
    mov r8, [rdi + SW_OUT_COUNT]
    cmp r8, [rdi + SW_OUT_CAP]
    jae .full
    mov rax, r8
    shl rax, 6
    add rax, [rdi + SW_OUT]
    mov [rax + PWI_A], esi
    mov [rax + PWI_B], edx
    mov dword [rax + PWI_STATUS], 1
    mov dword [rax + PWI_RESERVED], 0
    mov r9, [rcx + 0]
    mov [rax + PWI_POINT + 0], r9
    mov r9, [rcx + 8]
    mov [rax + PWI_POINT + 8], r9
    mov r9, [rcx + 16]
    mov [rax + PWI_POINT + 16], r9
    mov r9, [rcx + 24]
    mov [rax + PWI_POINT + 24], r9
    mov r9, [rcx + 32]
    mov [rax + PWI_POINT + 32], r9
    mov r9, [rcx + 40]
    mov [rax + PWI_POINT + 40], r9
    inc qword [rdi + SW_OUT_COUNT]
    xor eax, eax
    ret
.full:
    mov eax, 1
    ret

; internal: check_pair(ctx, a, b) -> eax 0 ok / 1 heap full / 3 error
sw_check_pair:
    test rdi, rdi
    jz .bad
    cmp esi, edx
    je .ok
    jb .ordered
    xchg esi, edx
.ordered:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 168
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx

    call sw_already
    test eax, eax
    jnz .ok_frame

    ; record = segment[a], segment[b]
    mov rbx, [r12 + SW_SEGMENTS]
    mov rax, r13
    shl rax, 4
    lea rsi, [rbx + rax]
    mov rdx, [rsi]
    mov [rsp], rdx
    mov rdx, [rsi + 8]
    mov [rsp + 8], rdx
    mov rax, r14
    shl rax, 4
    lea rsi, [rbx + rax]
    mov rdx, [rsi]
    mov [rsp + 16], rdx
    mov rdx, [rsi + 8]
    mov [rsp + 24], rdx

    mov rdi, rsp
    call segments_intersect_i32
    test eax, eax
    jz .ok_frame

    lea rdi, [rsp + 48]
    mov rsi, rsp
    lea rdx, [rsp + 96]
    call segment_intersection_i32
    test eax, eax
    jnz .bad_frame
    cmp dword [rsp + 96], 1
    jne .ok_frame

    lea rdi, [rsp + 48]
    lea rsi, [r12 + SW_CURRENT]
    call hpoint_cmp_xy
    test eax, eax
    jl .ok_frame

    ; event = intersection point, payload = (a << 32) | b, kind = cross
    lea rsi, [rsp + 48]
    lea rdi, [rsp + 104]
    mov ecx, 6
    rep movsq
    mov rax, r13
    shl rax, 32
    or rax, r14
    mov [rsp + 104 + EV_PAYLOAD], rax
    mov qword [rsp + 104 + EV_KIND], 0
    mov byte [rsp + 104 + EV_KIND], SW_EVT_CROSS
    lea rdi, [r12 + SW_HEAP]
    lea rsi, [rsp + 104]
    call event_heap_push
    test eax, eax
    jnz .full_frame
.ok_frame:
    xor eax, eax
    jmp .done
.full_frame:
    mov eax, 1
    jmp .done
.bad_frame:
    mov eax, 3
.done:
    add rsp, 168
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.ok:
    xor eax, eax
    ret
.bad:
    mov eax, 3
    ret

; internal: check_neighbors(ctx, id) -> eax 0 / 1 / 3
sw_check_neighbors:
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13, rsi
    lea rdi, [r12 + SW_ACTIVE]
    call active_edge_set_index
    test eax, eax
    js .ok
    mov r14, rax

    test r14, r14
    jz .right
    mov rdi, [r12 + SW_IDS]
    mov esi, [rdi + r14 * 4 - 4]
    mov rdx, r13
    mov rdi, r12
    call sw_check_pair
    test eax, eax
    jnz .done

.right:
    lea rax, [r14 + 1]
    cmp rax, [r12 + SW_ACTIVE + AES_ACTIVE]
    jae .ok
    mov rdi, [r12 + SW_IDS]
    mov edx, [rdi + rax * 4]
    mov rdi, r12
    mov rsi, r13
    call sw_check_pair
    jmp .done
.ok:
    xor eax, eax
.done:
    pop r14
    pop r13
    pop r12
    ret

; u32 segment_sweep_init(SEGMENT_SWEEP *ctx)
segment_sweep_init:
    test rdi, rdi
    jz .invalid
    mov rax, [rdi + SW_SEGMENTS]
    test rax, rax
    jz .invalid
    mov rcx, [rdi + SW_IDS]
    test rcx, rcx
    jz .invalid
    mov rdx, [rdi + SW_OUT]
    test rdx, rdx
    jz .invalid
    mov r8, [rdi + SW_EVENTS]
    test r8, r8
    jz .invalid
    cmp qword [rdi + SW_ID_CAP], 0
    je .invalid
    cmp qword [rdi + SW_OUT_CAP], 0
    je .invalid
    cmp qword [rdi + SW_EVENT_CAP], 0
    je .invalid

    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov qword [rbx + SW_OUT_COUNT], 0
    mov qword [rbx + SW_CURRENT + 0], 0
    mov qword [rbx + SW_CURRENT + 8], 0
    mov qword [rbx + SW_CURRENT + 16], 0
    mov qword [rbx + SW_CURRENT + 24], 0
    mov qword [rbx + SW_CURRENT + 32], 1
    mov qword [rbx + SW_CURRENT + 40], 0

    lea rdi, [rbx + SW_HEAP]
    mov rsi, [rbx + SW_EVENTS]
    mov rdx, [rbx + SW_EVENT_CAP]
    call event_heap_init
    test eax, eax
    jnz .full

    lea rdi, [rbx + SW_ACTIVE]
    mov rax, [rbx + SW_SEGMENTS]
    mov [rdi + AES_SEGMENTS], rax
    mov rax, [rbx + SW_COUNT]
    mov [rdi + AES_COUNT], rax
    mov rax, [rbx + SW_IDS]
    mov [rdi + AES_IDS], rax
    mov qword [rdi + AES_ACTIVE], 0
    mov rax, [rbx + SW_ID_CAP]
    mov [rdi + AES_CAPACITY], rax

    lea rdi, [rbx + SW_HEAP]
    mov rsi, [rbx + SW_SEGMENTS]
    mov rdx, [rbx + SW_COUNT]
    call segment_sweep_push_endpoints
    test eax, eax
    jnz .full
    xor eax, eax
    jmp .done
.full:
    mov eax, 1
.done:
    pop r13
    pop r12
    pop rbx
    ret
.invalid:
    mov eax, 3
    ret

; u32 segment_sweep_run(SEGMENT_SWEEP *ctx)
segment_sweep_run:
    test rdi, rdi
    jz .invalid
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 72
    mov r12, rdi

.loop:
    lea rdi, [r12 + SW_HEAP]
    mov rsi, rsp
    call event_heap_pop
    test eax, eax
    jz .done

    ; current = event point
    lea rsi, [rsp]
    lea rdi, [r12 + SW_CURRENT]
    mov ecx, 6
    rep movsq

    movzx eax, byte [rsp + EV_KIND]
    cmp eax, SW_EVT_LEFT
    je .left
    cmp eax, SW_EVT_RIGHT
    je .right
    cmp eax, SW_EVT_CROSS
    je .cross
    jmp .loop

.left:
    mov r13, [rsp + EV_PAYLOAD]
    lea rdi, [r12 + SW_ACTIVE]
    mov rsi, r13
    lea rdx, [r12 + SW_CURRENT]
    call active_edge_set_insert
    test eax, eax
    jnz .insert_failed
    mov rdi, r12
    mov rsi, r13
    call sw_check_neighbors
    test eax, eax
    jnz .run_error
    jmp .loop
.insert_failed:
    cmp eax, AES_VERTICAL
    je .loop
    jmp .full

.right:
    mov r13, [rsp + EV_PAYLOAD]
    lea rdi, [r12 + SW_ACTIVE]
    mov rsi, r13
    call active_edge_set_index
    test eax, eax
    js .loop
    mov r14, rax
    lea rdi, [r12 + SW_ACTIVE]
    mov rsi, r13
    call active_edge_set_remove
    test eax, eax
    jnz .loop

    test r14, r14
    jz .right_next
    mov rdi, [r12 + SW_IDS]
    mov esi, [rdi + r14 * 4 - 4]
    mov rdi, r12
    call sw_check_neighbors
    test eax, eax
    jnz .run_error
.right_next:
    cmp r14, [r12 + SW_ACTIVE + AES_ACTIVE]
    jae .loop
    mov rdi, [r12 + SW_IDS]
    mov esi, [rdi + r14 * 4]
    mov rdi, r12
    call sw_check_neighbors
    test eax, eax
    jnz .run_error
    jmp .loop

.cross:
    mov rax, [rsp + EV_PAYLOAD]
    mov r13, rax
    shr r13, 32                 ; a
    mov r14, rax
    mov r14d, r14d              ; b (zero-extended)
    cmp r13, r14
    ja .swap_ids
    jmp .ids_ready
.swap_ids:
    xchg r13, r14
.ids_ready:
    lea rdi, [r12 + SW_ACTIVE]
    mov rsi, r13
    call active_edge_set_contains
    cmp eax, 1
    jne .loop
    lea rdi, [r12 + SW_ACTIVE]
    mov rsi, r14
    call active_edge_set_contains
    cmp eax, 1
    jne .loop

    lea rdi, [r12 + SW_ACTIVE]
    mov rsi, r13
    call active_edge_set_index
    test eax, eax
    js .loop
    mov r15, rax
    lea rdi, [r12 + SW_ACTIVE]
    mov rsi, r14
    call active_edge_set_index
    test eax, eax
    js .loop
    mov rbp, rax
    sub rax, r15
    cmp rax, 1
    je .cross_ready
    cmp rax, -1
    jne .loop
    xchg r15, rbp
.cross_ready:
    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    call sw_already
    test eax, eax
    jnz .loop

    mov rdi, r12
    mov rsi, r13
    mov rdx, r14
    lea rcx, [r12 + SW_CURRENT]
    call sw_append
    test eax, eax
    jnz .full

    lea rdi, [r12 + SW_ACTIVE]
    mov rsi, r13
    mov rdx, r14
    call active_edge_set_swap
    mov rdi, r12
    mov rsi, r13
    call sw_check_neighbors
    test eax, eax
    jnz .run_error
    mov rdi, r12
    mov rsi, r14
    call sw_check_neighbors
    test eax, eax
    jnz .run_error
    jmp .loop

.run_error:
    cmp eax, 1
    je .full
    mov eax, 3
    jmp .done
.full:
    mov eax, 1
    jmp .done
.done:
    add rsp, 72
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.invalid:
    mov eax, 3
    ret
