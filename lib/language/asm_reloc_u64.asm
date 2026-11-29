include 'asm_reloc_u64.inc'

format ELF64
use64

section '.text' executable

public asm_reloc_init
public asm_reloc_add
public asm_reloc_sort
public asm_reloc_apply

; rdi=context -> eax=1 when the header is coherent
rel_valid:
    test rdi, rdi
    jz .bad
    mov rax, [rdi + RL_ENTRIES]
    test rax, rax
    jz .bad
    mov rcx, [rdi + RL_CAPACITY]
    test rcx, rcx
    jz .bad
    mov rdx, RL_MAX_CAPACITY
    cmp rcx, rdx
    ja .bad
    mov rax, [rdi + RL_COUNT]
    cmp rax, rcx
    ja .bad
    mov eax, 1
    ret
.bad:
    xor eax, eax
    ret

; rdi=context, rsi=entry index -> rax=entry pointer
rel_entry:
    mov rax, rsi
    lea rax, [rax + rax * 2]
    shl rax, 3
    add rax, [rdi + RL_ENTRIES]
    ret

; rdi=entry a, rsi=entry b -> swap 24-byte entries
rel_swap:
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
    ret

; rdi=context, rsi=root index, rdx=end (exclusive)
rel_sift:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 24
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
.loop:
    lea r15, [r13 + r13 + 1]
    cmp r15, r14
    jae .done
    mov rdi, r12
    mov rsi, r15
    call rel_entry
    mov rbp, rax
    mov r10, [rax]
    lea rax, [r15 + 1]
    cmp rax, r14
    jae .no_right
    mov rdi, r12
    mov rsi, rax
    call rel_entry
    mov r11, [rax]
    cmp r11, r10
    jbe .no_right
    inc r15
    mov rbp, rax
    mov r10, r11
.no_right:
    mov rdi, r12
    mov rsi, r13
    call rel_entry
    mov rbx, rax
    mov r11, [rax]
    cmp r11, r10
    jae .done
    mov rdi, rbx
    mov rsi, rbp
    call rel_swap
    mov r13, r15
    jmp .loop
.done:
    add rsp, 24
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; rdi=context, rsi=entry, rdx=out_len, rcx=symbols, r8=symbol_count,
; r9=scratch {u64 value, u64 width}, [rsp+8]=base -> eax status
; The value is formed exactly at 128 bits: S (unsigned) + A (signed) - P
; for PC kinds, where P = base + offset, so no wrap at 2^64 can turn an
; unrepresentable value into an in-range one.
rel_compute:
    push rbx
    push r12
    mov r10, [rsi + RL_OFFSET]
    cmp r10, rdx
    jae .range
    mov eax, [rsi + RL_KIND]
    cmp eax, RL_ABS32S
    ja .invalid
    lea r11, [rel_width]
    movzx r11d, byte [r11 + rax]
    mov rax, rdx
    sub rax, r10
    cmp r11, rax
    ja .range
    mov eax, [rsi + RL_SYMBOL]
    cmp rax, r8
    jae .badsym
    mov rax, [rcx + rax * 8]        ; S
    xor edx, edx                    ; RDX:RAX = S
    mov rbx, [rsi + RL_ADDEND]
    mov r12, rbx
    sar r12, 63
    add rax, rbx
    adc rdx, r12                    ; S + A
    mov ebx, [rsi + RL_KIND]
    cmp ebx, RL_PC32
    je .pc
    cmp ebx, RL_PC64
    jne .absolute
.pc:
    mov r12, [rsp + 24]             ; base
    add r12, r10                    ; P, must not wrap
    jc .overflow
    sub rax, r12
    sbb rdx, 0
    cmp ebx, RL_PC64
    je .signed64
    movsxd r12, eax                 ; signed 32-bit domain
    cmp r12, rax
    jne .range
    sar r12, 63
    cmp r12, rdx
    jne .range
    jmp .store
.signed64:
    mov r12, rax
    sar r12, 63
    cmp r12, rdx
    jne .overflow
    jmp .store
.absolute:
    cmp ebx, RL_ABS32S
    je .abs32s
    test rdx, rdx
    jnz .overflow_or_range
    cmp ebx, RL_ABS64
    je .store
    mov r12, 0xff
    cmp ebx, RL_ABS8
    je .limit
    mov r12, 0xffff
    cmp ebx, RL_ABS16
    je .limit
    mov r12, 0xffffffff
.limit:
    cmp rax, r12
    ja .range
    jmp .store
.abs32s:
    movsxd r12, eax
    cmp r12, rax
    jne .range
    sar r12, 63
    cmp r12, rdx
    jne .range
.store:
    mov [r9], rax
    mov [r9 + 8], r11
    xor eax, eax
    jmp .out
.overflow_or_range:
    ; The exact sum lies outside [0, 2^64): a negative result is out of
    ; range, a result >= 2^64 overflowed the 64-bit address space.
    test rdx, rdx
    js .range
.overflow:
    mov eax, RL_EOVERFLOW
    jmp .out
.invalid:
    mov eax, RL_EINVAL
    jmp .out
.range:
    mov eax, RL_ERANGE
    jmp .out
.badsym:
    mov eax, RL_EBADSYM
.out:
    pop r12
    pop rbx
    ret

; asm_reloc_init(rdi=ctx, rsi=entries, rdx=capacity)
asm_reloc_init:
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
    mov rax, RL_MAX_CAPACITY
    cmp r14, rax
    ja .bad
    mov [r12 + RL_ENTRIES], r13
    mov qword [r12 + RL_COUNT], 0
    mov [r12 + RL_CAPACITY], r14
    mov qword [r12 + RL_SORTED], 1
    xor eax, eax
    jmp .done
.bad:
    mov eax, RL_EINVAL
.done:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; asm_reloc_add(rdi=ctx, rsi=offset, rdx=symbol, rcx=kind, r8=addend)
asm_reloc_add:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov ebp, ecx
    mov rbx, r8
    test r12, r12
    jz .bad
    cmp ebp, RL_ABS32S
    ja .bad
    mov rdi, r12
    call rel_valid
    test eax, eax
    jz .bad
    mov rax, [r12 + RL_COUNT]
    cmp rax, [r12 + RL_CAPACITY]
    jae .full
    mov rdi, r12
    mov rsi, rax
    call rel_entry
    mov [rax + RL_OFFSET], r13
    mov [rax + RL_SYMBOL], r14d
    mov [rax + RL_KIND], ebp
    mov [rax + RL_ADDEND], rbx
    inc qword [r12 + RL_COUNT]
    mov qword [r12 + RL_SORTED], 0
    xor eax, eax
    jmp .done
.full:
    mov eax, RL_EFULL
    jmp .done
.bad:
    mov eax, RL_EINVAL
.done:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; asm_reloc_sort(rdi=ctx)
asm_reloc_sort:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    mov r12, rdi
    test r12, r12
    jz .bad
    mov rdi, r12
    call rel_valid
    test eax, eax
    jz .bad
    mov r13, [r12 + RL_COUNT]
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
    call rel_sift
    jmp .build
.extract_setup:
    mov r14, r13
    dec r14
.extract:
    test r14, r14
    jz .sorted
    mov rdi, r12
    xor esi, esi
    call rel_entry
    mov rbx, rax
    mov rdi, r12
    mov rsi, r14
    call rel_entry
    mov rdi, rbx
    mov rsi, rax
    call rel_swap
    mov rdi, r12
    xor esi, esi
    mov rdx, r14
    call rel_sift
    dec r14
    jmp .extract
.sorted:
    mov qword [r12 + RL_SORTED], 1
    xor eax, eax
    jmp .done
.bad:
    mov eax, RL_EINVAL
.done:
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

; asm_reloc_apply(rdi=ctx, rsi=out, rdx=out_len, rcx=symbols,
;                 r8=symbol_count, r9=base)
asm_reloc_apply:
    push rbx
    push rbp
    push r12
    push r13
    push r14
    push r15
    sub rsp, 40
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov r15, rcx
    mov rbx, r8
    mov [rsp + 24], r9
    test r12, r12
    jz .invalid
    test r13, r13
    jz .invalid
    test r15, r15
    jnz .symbols_ok
    test rbx, rbx
    jnz .invalid
.symbols_ok:
    mov rdi, r12
    call rel_valid
    test eax, eax
    jz .invalid
    mov qword [r12 + RL_FAILED], 0
    mov rax, [r12 + RL_COUNT]
    cmp rax, 2
    jb .sorted
    cmp qword [r12 + RL_SORTED], 0
    je .unsorted
.sorted:
    mov qword [rsp + 16], 0         ; first byte not yet covered
    xor ebp, ebp
.validate_loop:
    cmp rbp, [r12 + RL_COUNT]
    jae .write_setup
    mov rdi, r12
    mov rsi, rbp
    call rel_entry
    mov r10, [rax + RL_OFFSET]
    cmp r10, [rsp + 16]
    jb .overlap
    call .compute
    test eax, eax
    jnz .failed
    mov rdi, r12
    mov rsi, rbp
    call rel_entry
    mov rdx, [rax + RL_OFFSET]
    add rdx, [rsp + 8]
    mov [rsp + 16], rdx
    inc rbp
    jmp .validate_loop
.write_setup:
    xor ebp, ebp
.write_loop:
    cmp rbp, [r12 + RL_COUNT]
    jae .ok
    mov rdi, r12
    mov rsi, rbp
    call rel_entry
    call .compute
    test eax, eax
    jnz .failed
    mov rdi, r12
    mov rsi, rbp
    call rel_entry
    mov rdx, [rax + RL_OFFSET]
    add rdx, r13
    mov rax, [rsp]
    mov rcx, [rsp + 8]
    cmp ecx, 1
    je .put1
    cmp ecx, 2
    je .put2
    cmp ecx, 4
    je .put4
    mov [rdx], rax
    jmp .next
.put4:
    mov [rdx], eax
    jmp .next
.put2:
    mov [rdx], ax
    jmp .next
.put1:
    mov [rdx], al
.next:
    inc rbp
    jmp .write_loop
; rax=entry -> eax status; result in [rsp] (value, width) of the caller frame
.compute:
    mov rdi, r12
    mov rsi, rax
    mov rdx, r14
    mov rcx, r15
    mov r8, rbx
    lea r9, [rsp + 8]
    push qword [rsp + 32]           ; base for rel_compute's [rsp+8]
    call rel_compute
    add rsp, 8
    ret
.ok:
    xor eax, eax
    jmp .done
.unsorted:
    mov eax, RL_EUNSORTED
    jmp .done
.overlap:
    mov eax, RL_EOVERLAP
.failed:
    mov [r12 + RL_FAILED], rbp
    jmp .done
.invalid:
    mov eax, RL_EINVAL
.done:
    add rsp, 40
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 8
rel_width db 1, 2, 4, 8, 4, 8, 4
