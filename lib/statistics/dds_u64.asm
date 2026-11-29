; dds_u64.asm - mergeable relative-error quantiles over non-negative u64.
;
; Uses exact integer bucket counts and logarithmic DDSketch representatives.
; There is no fixed bin cap: capacity exhaustion is reported, never silently
; folded into an edge bucket.

format ELF64
use64

include 'dds_u64.inc'

extrn f64_ln
extrn f64_exp
extrn f64_from_u64

public dds_init
public dds_add
public dds_quantile
public dds_merge
public dds_count

section '.text' executable

dds_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test edx, edx
    jz .bad
    ucomisd xmm0, [dds_zero]
    jbe .bad
    ucomisd xmm0, [dds_one]
    jp .bad
    jae .bad
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13d, edx
    movsd [rbx + DDS_ALPHA], xmm0
    movsd xmm1, [dds_one]
    addsd xmm1, xmm0
    movsd xmm2, [dds_one]
    subsd xmm2, xmm0
    divsd xmm1, xmm2
    movsd [rbx + DDS_GAMMA], xmm1
    movsd xmm0, xmm1
    call f64_ln
    movsd [rbx + DDS_LNGAMMA], xmm0
    movsd xmm1, [rbx + DDS_GAMMA]
    movsd xmm2, xmm1
    addsd xmm2, [dds_one]
    addsd xmm1, xmm1
    divsd xmm1, xmm2
    movsd [rbx + DDS_FACTOR], xmm1
    mov [rbx + DDS_BINS], r12
    mov [rbx + DDS_CAP], r13d
    mov qword [rbx + DDS_COUNT], 0
    mov qword [rbx + DDS_ZEROS], 0
    mov dword [rbx + DDS_MAXIDX], 0
    mov dword [rbx + DDS_VALID], 1
    mov rdi, r12
    xor eax, eax
    mov ecx, r13d
    rep stosq
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

; dds_add(rdi=ctx, rsi=value)
dds_add:
    test rdi, rdi
    jz .bad
    cmp dword [rdi + DDS_VALID], 1
    jne .bad
    test rsi, rsi
    jz .zero
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov rax, r12
    call f64_from_u64
    call f64_ln
    divsd xmm0, [rbx + DDS_LNGAMMA]
    movsd xmm1, xmm0
    cvttsd2si rax, xmm1
    cvtsi2sd xmm2, rax
    ucomisd xmm2, xmm1
    jae .have_index
    inc rax
.have_index:
    test rax, rax
    js .bad_pop
    cmp eax, [rbx + DDS_CAP]
    jae .bad_pop
    mov rcx, [rbx + DDS_BINS]
    inc qword [rcx + rax*8]
    inc qword [rbx + DDS_COUNT]
    cmp eax, [rbx + DDS_MAXIDX]
    jbe .ok
    mov [rbx + DDS_MAXIDX], eax
.ok:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret
.bad_pop:
    mov eax, 1
    pop r13
    pop r12
    pop rbx
    ret
.zero:
    inc qword [rdi + DDS_ZEROS]
    inc qword [rdi + DDS_COUNT]
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; dds_quantile(rdi=ctx, rsi=rank 1..count, rdx=value_out)
dds_quantile:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .bad
    cmp dword [rdi + DDS_VALID], 1
    jne .bad
    test rsi, rsi
    jz .bad
    cmp rsi, [rdi + DDS_COUNT]
    ja .bad
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rdx
    mov r13, rsi
    cmp r13, [rbx + DDS_ZEROS]
    ja .positive
    mov qword [r12], 0
    xor eax, eax
    jmp .out
.positive:
    mov r9, r13
    sub r9, [rbx + DDS_ZEROS]
    mov r8, [rbx + DDS_BINS]
    xor ecx, ecx
.scan:
    cmp ecx, [rbx + DDS_MAXIDX]
    ja .bad_pop
    mov rax, [r8 + rcx*8]
    test rax, rax
    jz .next
    cmp r9, rax
    jbe .found
    sub r9, rax
.next:
    inc ecx
    jmp .scan
.found:
    cvtsi2sd xmm0, ecx
    subsd xmm0, [dds_one]
    mulsd xmm0, [rbx + DDS_LNGAMMA]
    call f64_exp
    mulsd xmm0, [rbx + DDS_FACTOR]
    ucomisd xmm0, [dds_two64]
    jae .saturate
    ucomisd xmm0, [dds_two63]
    jae .above_half
    cvtsd2si rax, xmm0
    test rax, rax
    jns .store
    xor eax, eax
    jmp .store
.above_half:
    subsd xmm0, [dds_two63]
    cvtsd2si rax, xmm0
    bts rax, 63
    jmp .store
.saturate:
    mov rax, -1
.store:
    mov [r12], rax
    xor eax, eax
    jmp .out
.bad_pop:
    mov eax, 1
.out:
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

; dds_merge(rdi=dst, rsi=src)
dds_merge:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    cmp rdi, rsi
    je .bad
    cmp dword [rdi + DDS_VALID], 1
    jne .bad
    cmp dword [rsi + DDS_VALID], 1
    jne .bad
    movsd xmm0, [rdi + DDS_ALPHA]
    ucomisd xmm0, [rsi + DDS_ALPHA]
    jp .bad
    jne .bad
    mov eax, [rsi + DDS_MAXIDX]
    cmp eax, [rdi + DDS_CAP]
    jae .bad
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov rax, [r12 + DDS_ZEROS]
    add [rbx + DDS_ZEROS], rax
    mov rax, [r12 + DDS_COUNT]
    add [rbx + DDS_COUNT], rax
    mov r8, [rbx + DDS_BINS]
    mov r9, [r12 + DDS_BINS]
    xor ecx, ecx
.loop:
    cmp ecx, [r12 + DDS_MAXIDX]
    ja .done
    mov rax, [r9 + rcx*8]
    add [r8 + rcx*8], rax
    inc ecx
    jmp .loop
.done:
    mov eax, [r12 + DDS_MAXIDX]
    cmp eax, [rbx + DDS_MAXIDX]
    jbe .ok
    mov [rbx + DDS_MAXIDX], eax
.ok:
    xor eax, eax
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    ret

dds_count:
    test rdi, rdi
    jz .bad
    mov rax, [rdi + DDS_COUNT]
    ret
.bad:
    mov rax, -1
    ret

section '.rodata' align 16
dds_zero: dq 0x0000000000000000
dds_one:  dq 0x3FF0000000000000
dds_two63: dq 0x43E0000000000000
dds_two64: dq 0x43F0000000000000
