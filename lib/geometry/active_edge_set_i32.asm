include 'active_edge_set_i32.inc'

format ELF64
use64

section '.text' executable

public active_edge_set_insert
public active_edge_set_remove
public active_edge_set_contains
public active_edge_set_swap
public active_edge_set_index

extrn segment_cmp_at_x_i32

; u32 active_edge_set_insert(AES *ctx, u32 segment_id, const HPoint128 *x)
active_edge_set_insert:
    test rdi, rdi
    jz .invalid
    test rdx, rdx
    jz .invalid
    mov rax, [rdi + AES_SEGMENTS]
    test rax, rax
    jz .invalid
    mov rcx, [rdi + AES_IDS]
    test rcx, rcx
    jz .invalid
    mov r8, [rdi + AES_COUNT]
    cmp rsi, r8
    jae .invalid
    mov r9, [rdi + AES_CAPACITY]
    test r9, r9
    jz .invalid

    ; Reject a vertical segment before any comparison.
    mov r11, rsi
    shl r11, 4
    add r11, rax
    mov r8d, [r11 + 8]
    sub r8d, [r11]
    jz .vertical

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24

    mov r12, rdi                ; context
    mov r13, rdx                ; x point
    mov r14, rsi                ; new id
    mov r15, r11                ; new segment pointer
    xor ebp, ebp                ; low
    mov rbx, [r12 + AES_ACTIVE] ; high (insertion position upper bound)

.find:
    cmp rbp, rbx
    jae .position
    lea rax, [rbp + rbx]
    shr rax, 1
    mov [rsp], rax              ; mid

    mov rcx, [r12 + AES_IDS]
    mov ecx, [rcx + rax * 4]
    mov rdi, [r12 + AES_SEGMENTS]
    mov rdx, rcx
    shl rdx, 4
    add rdi, rdx
    mov rsi, r15
    mov rdx, r13
    call segment_cmp_at_x_i32

    cmp eax, 3
    je .invalid_frame
    cmp eax, 2
    je .vertical_frame
    test eax, eax
    js .right
    jg .left

    ; Equal height: ascending segment id.
    mov rcx, [rsp]
    mov rdx, [r12 + AES_IDS]
    mov edx, [rdx + rcx * 4]
    cmp edx, r14d
    jb .right
    je .duplicate
.left:
    mov rbx, [rsp]
    jmp .find
.right:
    mov rbp, [rsp]
    inc rbp
    jmp .find

.position:
    ; Duplicate suppression is checked before capacity, so a repeated id
    ; remains harmless even when the set is full.
    mov rcx, [r12 + AES_ACTIVE]
    cmp rcx, [r12 + AES_CAPACITY]
    jae .full_frame

    ; Shift ids[position..active) one slot right.
    mov rdx, [r12 + AES_IDS]
.shift:
    cmp rcx, rbp
    jbe .store
    mov eax, [rdx + rcx * 4 - 4]
    mov [rdx + rcx * 4], eax
    dec rcx
    jmp .shift
.store:
    mov [rdx + rbp * 4], r14d
    inc qword [r12 + AES_ACTIVE]
    xor eax, eax
    jmp .done

.duplicate:
    xor eax, eax
    jmp .done
.vertical_frame:
    mov eax, AES_VERTICAL
    jmp .done
.invalid_frame:
    mov eax, AES_INVALID
    jmp .done
.full_frame:
    mov eax, AES_FULL
.done:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

.full:
    mov eax, AES_FULL
    ret
.vertical:
    mov eax, AES_VERTICAL
    ret
.invalid:
    mov eax, AES_INVALID
    ret

; u32 active_edge_set_remove(AES *ctx, u32 segment_id)
active_edge_set_remove:
    test rdi, rdi
    jz .invalid
    mov rax, [rdi + AES_IDS]
    test rax, rax
    jz .invalid
    mov rcx, [rdi + AES_COUNT]
    cmp rsi, rcx
    jae .invalid
    mov r8, [rdi + AES_ACTIVE]
    xor r9d, r9d
.scan:
    cmp r9, r8
    jae .absent
    cmp [rax + r9 * 4], esi
    je .found
    inc r9
    jmp .scan
.found:
    lea rdx, [r9 + 1]
.shift:
    cmp rdx, r8
    jae .shrink
    mov ecx, [rax + rdx * 4]
    mov [rax + rdx * 4 - 4], ecx
    inc rdx
    jmp .shift
.shrink:
    dec qword [rdi + AES_ACTIVE]
    xor eax, eax
    ret
.absent:
    mov eax, 1
    ret
.invalid:
    mov eax, AES_INVALID
    ret

; u32 active_edge_set_contains(const AES *ctx, u32 segment_id)
active_edge_set_contains:
    test rdi, rdi
    jz .invalid
    mov rax, [rdi + AES_IDS]
    test rax, rax
    jz .invalid
    mov r8, [rdi + AES_ACTIVE]
    xor ecx, ecx
.loop:
    cmp rcx, r8
    jae .no
    cmp [rax + rcx * 4], esi
    je .yes
    inc rcx
    jmp .loop
.yes:
    mov eax, 1
    ret
.no:
    xor eax, eax
    ret
.invalid:
    mov eax, AES_INVALID
    ret

; u32 active_edge_set_swap(AES *ctx, u32 id_a, u32 id_b)
active_edge_set_swap:
    test rdi, rdi
    jz .invalid
    mov rax, [rdi + AES_IDS]
    test rax, rax
    jz .invalid
    cmp esi, edx
    je .absent
    mov r8, [rdi + AES_ACTIVE]
    mov r9, -1
    mov r10, -1
    xor ecx, ecx
.scan:
    cmp rcx, r8
    jae .scanned
    mov r11d, [rax + rcx * 4]
    cmp r11d, esi
    jne .not_a
    mov r9, rcx
.not_a:
    cmp r11d, edx
    jne .not_b
    mov r10, rcx
.not_b:
    inc rcx
    jmp .scan
.scanned:
    cmp r9, -1
    je .absent
    cmp r10, -1
    je .absent
    mov ecx, [rax + r9 * 4]
    mov r11d, [rax + r10 * 4]
    mov [rax + r9 * 4], r11d
    mov [rax + r10 * 4], ecx
    xor eax, eax
    ret
.absent:
    mov eax, 1
    ret
.invalid:
    mov eax, AES_INVALID
    ret

; int active_edge_set_index(const AES *ctx, u32 segment_id)
active_edge_set_index:
    test rdi, rdi
    jz .invalid
    mov rax, [rdi + AES_IDS]
    test rax, rax
    jz .invalid
    mov r8, [rdi + AES_ACTIVE]
    xor ecx, ecx
.loop:
    cmp rcx, r8
    jae .absent
    cmp [rax + rcx * 4], esi
    je .found
    inc rcx
    jmp .loop
.found:
    mov eax, ecx
    ret
.absent:
    mov eax, -1
    ret
.invalid:
    mov eax, -2
    ret
