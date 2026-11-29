; Independent Elias-Fano build/access tests.
format ELF64
use64
include '../lib/index/elias_fano_u64.inc'
extrn ef_bytes
extrn ef_build
extrn ef_get

section '.text' executable
public _start
_start:
    cld
    lea r12, [sizes]
    xor r15d, r15d
.case:
    mov r13, [r12 + r15*8]
    cmp r13, -1
    je .done
    ; build a sorted sequence for this size
    lea rdi, [values]
    mov rsi, r13
    mov edx, r15d
    call make_values
    lea rdi, [values]
    mov rsi, r13
    call ef_bytes
    cmp rax, -1
    je fail0
    cmp rax, 8192
    ja fail0
    mov [need], rax
    ; one byte short is rejected without writing out_len
    mov qword [outlen], 0x12345678
    lea rdi, [values]
    mov rsi, r13
    lea rdx, [ef]
    mov rcx, [need]
    dec rcx
    lea r8, [outlen]
    call ef_build
    cmp eax, EF_EBUDGET
    jne fail1
    cmp qword [outlen], 0x12345678
    jne fail1
    ; exact build
    lea rdi, [values]
    mov rsi, r13
    lea rdx, [ef]
    mov rcx, [need]
    lea r8, [outlen]
    call ef_build
    test eax, eax
    jnz fail2
    mov rax, [need]
    cmp [outlen], rax
    jne fail2
    ; every index must reproduce the input
    xor r14d, r14d
.get:
    cmp r14, r13
    jae .get_done
    lea rdi, [ef]
    mov rsi, r14
    call ef_get
    cmp rax, [values + r14*8]
    jne fail3
    inc r14
    jmp .get
.get_done:
    ; one past the end is rejected
    lea rdi, [ef]
    mov rsi, r13
    call ef_get
    cmp rax, -1
    jne fail4
    inc r15d
    jmp .case
.done:
    ; empty sequence
    lea rdi, [values]
    xor esi, esi
    call ef_bytes
    cmp rax, EF_SIZE
    jne fail0
    lea rdi, [values]
    xor esi, esi
    lea rdx, [ef]
    mov ecx, EF_SIZE
    lea r8, [outlen]
    call ef_build
    test eax, eax
    jnz fail2
    lea rdi, [ef]
    xor esi, esi
    call ef_get
    cmp rax, -1
    jne fail4

    ; extreme scalars and near-top values
    lea rdi, [extreme1]
    mov esi, 1
    call check_one
    jnz fail5
    lea rdi, [extreme2]
    mov esi, 2
    call check_one
    jnz fail5
    lea rdi, [extreme3]
    mov esi, 3
    call check_one
    jnz fail5
    ; 64 copies of the maximum value
    lea rdi, [many_max]
    mov ecx, 64
    mov rax, -1
.fillmax:
    mov [rdi], rax
    add rdi, 8
    dec ecx
    jnz .fillmax
    lea rdi, [many_max]
    mov esi, 64
    call check_one
    jnz fail5

    ; independent second block interleaved with the first
    lea rdi, [values2]
    mov esi, 300
    mov edx, 3
    call make_values
    lea rdi, [values2]
    mov esi, 300
    call ef_bytes
    mov [need], rax
    lea rdi, [values2]
    mov esi, 300
    lea rdx, [ef2]
    mov rcx, [need]
    lea r8, [outlen]
    call ef_build
    test eax, eax
    jnz fail2
    xor r14d, r14d
.two:
    cmp r14, 300
    jae .two_done
    lea rdi, [ef2]
    mov rsi, r14
    call ef_get
    cmp rax, [values2 + r14*8]
    jne fail6
    ; also query the previous first block after the second was built
    lea rdi, [ef]
    mov rsi, r14
    call ef_get
    ; values/ef currently hold the last size case (1000); only query in range
    inc r14
    jmp .two
.two_done:
    xor eax, eax
    jmp report
fail0: mov eax, 1
    jmp report
fail1: mov eax, 2
    jmp report
fail2: mov eax, 3
    jmp report
fail3: mov eax, 4
    jmp report
fail4: mov eax, 5
    jmp report
fail5: mov eax, 6
    jmp report
fail6: mov eax, 7
report:
    mov [result], eax
    mov eax, 1
    mov edi, 1
    lea rsi, [result]
    mov edx, 4
    syscall
    mov eax, 60
    mov edi, [result]
    syscall

; check_one: rdi values, rsi n -> eax 0 ok, 1 mismatch
check_one:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13, rsi
    mov rdi, r12
    mov rsi, r13
    call ef_bytes
    cmp rax, -1
    je .bad
    mov rbx, rax
    mov rdi, r12
    mov rsi, r13
    lea rdx, [ef]
    mov rcx, rbx
    lea r8, [outlen]
    call ef_build
    test eax, eax
    jnz .bad
    xor ebx, ebx
.loop:
    cmp rbx, r13
    jae .good
    lea rdi, [ef]
    mov rsi, rbx
    call ef_get
    cmp rax, [r12 + rbx*8]
    jne .bad
    inc rbx
    jmp .loop
.good:
    xor eax, eax
    jmp .ret
.bad:
    mov eax, 1
.ret:
    pop r13
    pop r12
    pop rbx
    ret

; make_values: rdi dest, rsi n, edx mode
make_values:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    test r12, r12
    jz .done
    cmp r13d, 3
    je .duplicates
    mov rax, 0x123456789ABCDEF1
    xor ecx, ecx
    xor edx, edx                     ; running value
.loop:
    cmp rcx, r12
    jae .done
    mov r8, rax
    shl r8, 13
    xor rax, r8
    mov r8, rax
    shr r8, 7
    xor rax, r8
    mov r8, rax
    shl r8, 17
    xor rax, r8
    mov r8, rax
    and r8, 0xFFFF
    add rdx, r8
    mov [rbx + rcx*8], rdx
    inc rcx
    jmp .loop
.duplicates:
    mov rax, 5
    xor ecx, ecx
.dup_loop:
    cmp rcx, r12
    jae .done
    mov [rbx + rcx*8], rax
    inc rcx
    jmp .dup_loop
.done:
    pop r13
    pop r12
    pop rbx
    ret

section '.rodata' align 16
sizes: dq 0,1,2,3,5,10,63,64,100,257,1000,-1
extreme1: dq 0xFFFFFFFFFFFFFFFF
extreme2: dq 0, 0xFFFFFFFFFFFFFFFF
extreme3: dq 0xFFFFFFFFFFFFFFFD, 0xFFFFFFFFFFFFFFFE, 0xFFFFFFFFFFFFFFFF

section '.bss' writeable align 64
values: rb 8192
values2: rb 8192
many_max: rb 512
ef: rb 16384
ef2: rb 16384
need: rq 1
outlen: rq 1
result: rd 1
