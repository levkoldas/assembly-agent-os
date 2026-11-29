include 'trigram_index_u8.inc'

format ELF64
use64

section '.text' executable

public trigram_index_build
public trigram_index_lookup

macro TI_HASH key, mask {
    mov rax, key
    mov rdx, rax
    shr rdx, 30
    xor rax, rdx
    mov rdx, 0xbf58476d1ce4e5b9
    imul rax, rdx
    mov rdx, rax
    shr rdx, 27
    xor rax, rdx
    mov rdx, 0x94d049bb133111eb
    imul rax, rdx
    mov rdx, rax
    shr rdx, 31
    xor rax, rdx
    and rax, mask
}

; rdi=ctx
trigram_index_build:
    test rdi, rdi
    jz .bad_early
    mov rax, [rdi + TI_CAP]
    test rax, rax
    jz .bad_early
    mov rcx, rax
    dec rcx
    test rax, rcx
    jnz .bad_early
    mov rcx, 0x1000000
    cmp rax, rcx
    ja .bad_early
    mov rdx, [rdi + TI_KEYS]
    test rdx, rdx
    jz .bad_early
    mov rdx, [rdi + TI_HEADS]
    test rdx, rdx
    jz .bad_early
    mov rdx, [rdi + TI_LEN]
    cmp rdx, 3
    jb .ok_no_work
    cmp qword [rdi + TI_DATA], 0
    je .bad_early
    cmp qword [rdi + TI_NEXT], 0
    je .bad_early

    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, [rdi + TI_DATA]
    mov r14, [rdi + TI_LEN]
    mov r15, [rdi + TI_KEYS]
    mov rbx, [rdi + TI_HEADS]
    mov rbp, [rdi + TI_NEXT]
    lea r10, [rax - 1]               ; mask
    mov r11, rax                     ; capacity

    ; Initialize key table and head table.
    mov rdi, r15
    mov rcx, r11
    mov eax, TI_EMPTY_KEY
    cld
    rep stosd
    xor ecx, ecx
.init_heads:
    cmp rcx, r11
    jae .index
    mov qword [rbx + rcx * 8], -1
    inc rcx
    jmp .init_heads

.index:
    xor r9d, r9d                     ; source position
.pos:
    lea rax, [r9 + 2]
    cmp rax, r14
    jae .ok
    movzx r8d, byte [r13 + r9]
    shl r8d, 16
    movzx eax, byte [r13 + r9 + 1]
    shl eax, 8
    or r8d, eax
    movzx eax, byte [r13 + r9 + 2]
    or r8d, eax
    TI_HASH r8, r10
    mov rdx, rax
    xor ecx, ecx
.probe:
    cmp ecx, r11d
    jae .full
    mov eax, [r15 + rdx * 4]
    cmp eax, TI_EMPTY_KEY
    je .insert
    cmp eax, r8d
    je .prepend
    inc rdx
    and rdx, r10
    inc ecx
    jmp .probe
.insert:
    mov [r15 + rdx * 4], r8d
    mov [rbx + rdx * 8], r9
    mov qword [rbp + r9 * 8], -1
    jmp .next_pos
.prepend:
    mov rax, [rbx + rdx * 8]
    mov [rbp + r9 * 8], rax
    mov [rbx + rdx * 8], r9
.next_pos:
    inc r9
    jmp .pos

.ok:
    xor eax, eax
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret
.full:
    mov eax, TI_EINVAL
    jmp .done
.ok_no_work:
    mov r8, rdi
    mov r9, [r8 + TI_KEYS]
    mov rdi, r9
    mov rcx, [r8 + TI_CAP]
    mov eax, TI_EMPTY_KEY
    cld
    rep stosd
    mov r9, [r8 + TI_HEADS]
    xor ecx, ecx
.clear_heads:
    cmp rcx, [r8 + TI_CAP]
    jae .empty_ok
    mov qword [r9 + rcx * 8], -1
    inc rcx
    jmp .clear_heads
.empty_ok:
    xor eax, eax
    ret
.bad_early:
    mov eax, TI_EINVAL
    ret

; rdi=ctx, esi=trigram24 -> rax head or -1
trigram_index_lookup:
    test rdi, rdi
    jz .miss
    cmp esi, 0x1000000
    jae .miss
    mov rcx, [rdi + TI_CAP]
    test rcx, rcx
    jz .miss
    mov r8, [rdi + TI_KEYS]
    test r8, r8
    jz .miss
    mov r9, [rdi + TI_HEADS]
    test r9, r9
    jz .miss
    lea r10, [rcx - 1]
    mov r11d, esi
    TI_HASH r11, r10
    mov rdx, rax
    xor ecx, ecx
.probe:
    mov eax, [r8 + rdx * 4]
    cmp eax, TI_EMPTY_KEY
    je .miss
    cmp eax, r11d
    je .hit
    inc rdx
    and rdx, r10
    inc ecx
    cmp ecx, [rdi + TI_CAP]
    jb .probe
.miss:
    mov rax, -1
    ret
.hit:
    mov rax, [r9 + rdx * 8]
    ret
