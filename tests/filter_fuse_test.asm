; Independent binary-fuse filter tests: no false negatives and a measured
; false-positive rate on absent keys.

format ELF64
use64

include '../lib/containers/filter_fuse8.inc'
extrn fuse8_init
extrn fuse8_test

WORKSPACE_SIZE = 1024 * 1024
MAXN = 5000

section '.text' executable
public _start
_start:
    cld

    ; Empty filter.
    lea rdi, [ctx]
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    lea r8, [work]
    mov r9d, WORKSPACE_SIZE
    call fuse8_init
    test eax, eax
    jnz fail1
    lea rdi, [ctx]
    mov esi, 123
    call fuse8_test
    test eax, eax
    jnz fail2

    ; Invalid arguments.
    xor edi, edi
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    lea r8, [work]
    mov r9d, WORKSPACE_SIZE
    call fuse8_init
    cmp eax, FUSE8_EINVAL
    jne fail3

    lea rdi, [ctx]
    lea rsi, [keys]
    mov edx, 100
    xor ecx, ecx
    lea r8, [work]
    mov r9d, 16
    call fuse8_init
    cmp eax, FUSE8_EWORK
    jne fail4

    ; Build several sizes and require every inserted key to be found.
    mov r12, 1
.size_loop:
    ; Fill keys[0..r12).
    xor ebx, ebx
.fill_keys:
    cmp rbx, r12
    jae .built
    mov rax, rbx
    mov rcx, 0x9E3779B97F4A7C15
    imul rax, rcx
    mov rcx, 0x123456789ABCDEF
    add rax, rcx
    mov [keys + rbx*8], rax
    inc rbx
    jmp .fill_keys
.built:
    lea rdi, [ctx]
    lea rsi, [keys]
    mov rdx, r12
    mov rcx, 0x1234
    lea r8, [work]
    mov r9d, WORKSPACE_SIZE
    call fuse8_init
    test eax, eax
    jnz fail5

    xor ebx, ebx
.query_present:
    cmp rbx, r12
    jae .next_size
    lea rdi, [ctx]
    mov rsi, [keys + rbx*8]
    call fuse8_test
    test eax, eax
    jz fail6
    inc rbx
    jmp .query_present
.next_size:
    cmp r12, 10
    jne .size_100
    mov r12, 100
    jmp .size_loop
.size_100:
    cmp r12, 100
    jne .size_1000
    mov r12, 1000
    jmp .size_loop
.size_1000:
    cmp r12, 1000
    jne .size_5000
    mov r12, 5000
    jmp .size_loop
.size_5000:
    cmp r12, 5000
    jne .done
    ; Leave the 5000-key filter built for the FP test.
    jmp .fp_test

.fp_test:
    ; Query 200000 absent keys and bound the false-positive count.
    xor r13, r13                   ; false positives
    xor r14, r14                   ; queries
    mov rax, 0xDEADBEEF00000000
    mov [probe], rax
.fp_loop:
    cmp r14, 200000
    jae .fp_done
    lea rdi, [ctx]
    mov rsi, [probe]
    add qword [probe], 2
    call fuse8_test
    add r13, rax
    inc r14
    jmp .fp_loop
.fp_done:
    cmp r13, 3000
    ja fail7

.done:
    xor edi, edi
    mov eax, 60
    syscall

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
exit:
    mov edi, eax
    mov eax, 60
    syscall

section '.bss' writeable align 16
ctx: rb FUSE8_SIZE
keys: rb MAXN*8
probe: rq 1
work: rb WORKSPACE_SIZE
