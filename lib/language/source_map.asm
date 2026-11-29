include 'source_map.inc'

format ELF64
use64

section '.text' executable

public source_map_init
public source_map_add
public source_map_sort
public source_map_lookup
public source_map_find

; rdi=context -> eax=1 when the header is coherent
sm_valid:
    test rdi, rdi
    jz .bad
    mov rax, [rdi + SM_ENTRIES]
    test rax, rax
    jz .bad
    mov rcx, [rdi + SM_CAPACITY]
    test rcx, rcx
    jz .bad
    mov rdx, SM_MAX_CAPACITY
    cmp rcx, rdx
    ja .bad
    mov rax, [rdi + SM_COUNT]
    cmp rax, rcx
    ja .bad
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret

; rdi=context, rsi=index -> rax=entry pointer
sm_entry:
    mov rax, rsi
    shl rax, 5
    add rax, [rdi + SM_ENTRIES]
    ret

; rdi=entry a, rsi=entry b
sm_swap:
    mov rax, [rdi]
    mov rcx, [rsi]
    mov [rdi], rcx
    mov [rsi], rax
    mov rax, [rdi + 8]
    mov rcx, [rsi + 8]
    mov [rdi + 8], rcx
    mov [rsi + 8], rax
    mov rax, [rdi + 16]
    mov rcx, [rsi + 16]
    mov [rdi + 16], rcx
    mov [rsi + 16], rax
    mov rax, [rdi + 24]
    mov rcx, [rsi + 24]
    mov [rdi + 24], rcx
    mov [rsi + 24], rax
    ret

; rdi=context, rsi=root, rdx=end exclusive
sm_sift:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
.loop:
    lea r15, [r13 + r13 + 1]
    cmp r15, r14
    jae .done
    mov rdi, r12
    mov rsi, r15
    call sm_entry
    mov rbp, rax
    mov r10, [rax]
    lea rax, [r15 + 1]
    cmp rax, r14
    jae .no_right
    mov rdi, r12
    mov rsi, rax
    call sm_entry
    mov r11, [rax]
    cmp r11, r10
    jbe .no_right
    inc r15
    mov rbp, rax
    mov r10, r11
.no_right:
    mov rdi, r12
    mov rsi, r13
    call sm_entry
    mov rbx, rax
    mov r11, [rax]
    cmp r11, r10
    jae .done
    mov rdi, rbx
    mov rsi, rbp
    call sm_swap
    mov r13, r15
    jmp .loop
.done:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; source_map_init(rdi=ctx, rsi=entries, rdx=capacity)
source_map_init:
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
    mov rax, SM_MAX_CAPACITY
    cmp r14, rax
    ja .bad
    mov [r12 + SM_ENTRIES], r13
    mov qword [r12 + SM_COUNT], 0
    mov [r12 + SM_CAPACITY], r14
    mov qword [r12 + SM_SORTED], 1
    xor eax, eax
    jmp .done
.bad:
    mov eax, SM_EINVAL
.done:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; source_map_add(rdi=ctx, rsi=out_start, rdx=out_len, rcx=src_offset,
;                r8=line, r9=column)
source_map_add:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 8
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov rbx, rcx
    mov ebp, r8d
    mov r15d, r9d
    test r12, r12
    jz .bad
    test r14, r14
    jz .bad
    mov rax, r13
    add rax, r14
    jc .bad
    mov rdi, r12
    call sm_valid
    test eax, eax
    jz .bad
    mov rax, [r12 + SM_COUNT]
    cmp rax, [r12 + SM_CAPACITY]
    jae .full
    mov rdi, r12
    mov rsi, rax
    call sm_entry
    mov [rax + SM_OUT_START], r13
    mov [rax + SM_OUT_LENGTH], r14
    mov [rax + SM_SRC_OFFSET], rbx
    mov [rax + SM_LINE], ebp
    mov [rax + SM_COLUMN], r15d
    inc qword [r12 + SM_COUNT]
    mov qword [r12 + SM_SORTED], 0
    xor eax, eax
    jmp .done
.full:
    mov eax, SM_EFULL
    jmp .done
.bad:
    mov eax, SM_EINVAL
.done:
    add rsp, 8
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; source_map_sort(rdi=ctx)
source_map_sort:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov r12, rdi
    test r12, r12
    jz .bad
    mov rdi, r12
    call sm_valid
    test eax, eax
    jz .bad
    mov r13, [r12 + SM_COUNT]
    cmp r13, 2
    jb .sorted
    mov r14, r13
    shr r14, 1
.build:
    test r14, r14
    jz .extract_setup
    dec r14
    mov rdi, r12
    mov rsi, r14
    mov rdx, r13
    call sm_sift
    jmp .build
.extract_setup:
    mov r14, r13
    dec r14
.extract:
    test r14, r14
    jz .sorted
    mov rdi, r12
    xor esi, esi
    call sm_entry
    mov rbx, rax
    mov rdi, r12
    mov rsi, r14
    call sm_entry
    mov rdi, rbx
    mov rsi, rax
    call sm_swap
    mov rdi, r12
    xor esi, esi
    mov rdx, r14
    call sm_sift
    dec r14
    jmp .extract
.sorted:
    mov qword [r12 + SM_SORTED], 1
    xor ebp, ebp
.check:
    inc rbp
    cmp rbp, [r12 + SM_COUNT]
    jae .ok
    mov rdi, r12
    mov rsi, rbp
    call sm_entry
    mov r10, [rax]
    mov rdi, r12
    lea rsi, [rbp - 1]
    call sm_entry
    mov r11, [rax + SM_OUT_START]
    add r11, [rax + SM_OUT_LENGTH]
    jc .bad
    cmp r10, r11
    jb .overlap
    jmp .check
.ok:
    xor eax, eax
    jmp .done
.overlap:
    mov eax, SM_EOVERLAP
    jmp .done
.bad:
    mov eax, SM_EINVAL
.done:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; source_map_lookup(rdi=ctx, rsi=out_offset, rdx=&src_offset,
;                   rcx=&line, r8=&column)
; source_map_find(rdi=ctx, rsi=out_offset, rdx=&index) -> eax status
; Binary search for the last entry whose out_start <= out_offset; SM_OK only
; when out_offset lies inside that entry, and then writes its index.
source_map_find:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    test r12, r12
    jz .invalid
    test r14, r14
    jz .invalid
    mov rdi, r12
    call sm_valid
    test eax, eax
    jz .invalid
    mov rax, [r12 + SM_COUNT]
    test rax, rax
    jz .miss
    cmp rax, 2
    jb .search
    cmp qword [r12 + SM_SORTED], 0
    je .unsorted
.search:
    xor r8d, r8d                    ; lo
    mov r9, [r12 + SM_COUNT]        ; hi
.loop:
    cmp r8, r9
    jae .found_range
    mov r10, r8
    add r10, r9
    shr r10, 1
    mov rdi, r12
    mov rsi, r10
    call sm_entry
    mov r11, [rax]
    cmp r11, r13
    ja .less
    lea r8, [r10 + 1]
    jmp .loop
.less:
    mov r9, r10
    jmp .loop
.found_range:
    test r8, r8
    jz .miss
    lea rbp, [r8 - 1]
    mov rdi, r12
    mov rsi, rbp
    call sm_entry
    mov r10, [rax + SM_OUT_START]
    mov r11, [rax + SM_OUT_LENGTH]
    add r11, r10
    jc .invalid
    cmp r13, r10
    jb .miss
    cmp r13, r11
    jae .miss
    mov [r14], rbp
    xor eax, eax
    jmp .done
.miss:
    mov eax, SM_EMISS
    jmp .done
.unsorted:
    mov eax, SM_EUNSORTED
    jmp .done
.invalid:
    mov eax, SM_EINVAL
.done:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; source_map_lookup(rdi=ctx, rsi=out_offset, rdx=&src_offset, rcx=&line,
;                   r8=&column) -> eax status
source_map_lookup:
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 16
    mov r12, rdi
    mov r13, rdx
    mov r14, rcx
    mov r15, r8
    test r13, r13
    jz .invalid
    test r14, r14
    jz .invalid
    test r15, r15
    jz .invalid
    mov rdx, rsp
    call source_map_find
    test eax, eax
    jnz .done
    mov rdi, r12
    mov rsi, [rsp]
    call sm_entry
    mov rdx, [rax + SM_SRC_OFFSET]
    mov [r13], rdx
    mov edx, [rax + SM_LINE]
    mov [r14], edx
    mov edx, [rax + SM_COLUMN]
    mov [r15], edx
    xor eax, eax
    jmp .done
.invalid:
    mov eax, SM_EINVAL
.done:
    add rsp, 16
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
