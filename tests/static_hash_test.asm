; Independent static-hash tests.

format ELF64
use64

include '../lib/containers/static_hash_u64.inc'
extrn static_hash_build
extrn static_hash_lookup

N = 2000
BIG_N = 5000

section '.text' executable
public _start
_start:
    cld
    lea rax, [table]
    mov [ctx + HASH_TABLE], rax
    mov dword [ctx + HASH_TABLE_CAP], 8192
    lea rax, [displ]
    mov [ctx + HASH_DISPL], rax
    mov dword [ctx + HASH_DISPL_CAP], 2048

    ; Fill a bijective key sequence (odd multiplier).
    mov rdx, 0x9e3779b97f4a7c15
    xor ebx, ebx
.fill:
    cmp ebx, BIG_N
    jae .build
    mov rax, rbx
    imul rax, rdx
    mov [keys + rbx*8], rax
    inc ebx
    jmp .fill
.build:
    lea rdi, [ctx]
    lea rsi, [keys]
    mov edx, N
    mov rcx, 0x123456789abcdef
    lea r8, [work]
    mov r9d, 262144
    call static_hash_build
    test eax, eax
    jnz fail1

    ; Every inserted key maps to its own index.
    xor r12d, r12d
.lookup:
    cmp r12d, N
    jae .probes
    lea rdi, [ctx]
    mov rsi, [keys + r12*8]
    call static_hash_lookup
    cmp rax, r12
    jne fail2
    inc r12d
    jmp .lookup

.probes:
    ; Probes must be absent or identify the matching stored key.
    mov r13, 0x243f6a8885a308d3
    mov r12d, 4000
.probe:
    test r12d, r12d
    jz .large
    mov rax, r13
    mov rdx, 0x9e3779b97f4a7c15
    imul rax, rdx
    mov r13, rax
    lea rdi, [ctx]
    mov rsi, rax
    call static_hash_lookup
    cmp rax, -1
    je .probe_next
    cmp rax, N
    jae fail3
    mov rdx, [keys + rax*8]
    cmp rdx, r13
    jne fail3
.probe_next:
    dec r12d
    jmp .probe

.large:
    lea rdi, [ctx]
    lea rsi, [keys]
    mov edx, BIG_N
    mov rcx, 0xfedcba9876543210
    lea r8, [work]
    mov r9d, 262144
    call static_hash_build
    test eax, eax
    jnz fail4
    xor r12d, r12d
.large_check:
    cmp r12d, BIG_N
    jae .empty
    lea rdi, [ctx]
    mov rsi, [keys + r12*8]
    call static_hash_lookup
    cmp rax, r12
    jne fail4
    inc r12d
    jmp .large_check

.empty:
    lea rdi, [ctx]
    xor esi, esi
    xor edx, edx
    xor ecx, ecx
    lea r8, [work]
    mov r9d, 262144
    call static_hash_build
    test eax, eax
    jnz fail5
    lea rdi, [ctx]
    xor esi, esi
    call static_hash_lookup
    cmp rax, -1
    jne fail5

    ; Single key 0.
    mov qword [keys], 0
    lea rdi, [ctx]
    lea rsi, [keys]
    mov edx, 1
    xor ecx, ecx
    lea r8, [work]
    mov r9d, 262144
    call static_hash_build
    test eax, eax
    jnz fail6
    lea rdi, [ctx]
    xor esi, esi
    call static_hash_lookup
    test rax, rax
    jnz fail6
    lea rdi, [ctx]
    mov esi, 1
    call static_hash_lookup
    cmp rax, -1
    jne fail6

    ; Duplicate keys cannot be separated.
    mov qword [keys], 5
    mov qword [keys + 8], 5
    lea rdi, [ctx]
    lea rsi, [keys]
    mov edx, 2
    mov ecx, 7
    lea r8, [work]
    mov r9d, 262144
    call static_hash_build
    cmp eax, HASH_EFAIL
    jne fail7

    ; Capacity and alignment failures.
    lea rdi, [ctx]
    lea rsi, [keys]
    mov edx, 2
    mov ecx, 7
    lea r8, [work]
    mov r9d, 8
    call static_hash_build
    cmp eax, HASH_EWORK
    jne fail8
    mov dword [ctx + HASH_TABLE_CAP], 1
    mov edx, 2
    lea rsi, [keys]
    lea rdi, [ctx]
    mov ecx, 7
    lea r8, [work]
    mov r9d, 262144
    call static_hash_build
    cmp eax, HASH_ECAP
    jne fail8
    mov dword [ctx + HASH_TABLE_CAP], 8192
    mov dword [ctx + HASH_DISPL_CAP], 0
    lea rdi, [ctx]
    lea rsi, [keys]
    mov edx, 2
    mov ecx, 7
    lea r8, [work]
    mov r9d, 262144
    call static_hash_build
    cmp eax, HASH_ECAP
    jne fail8
    mov dword [ctx + HASH_DISPL_CAP], 2048
    lea rdi, [ctx]
    lea rsi, [keys]
    mov edx, 2
    mov ecx, 7
    lea r8, [work + 1]
    mov r9d, 262144
    call static_hash_build
    cmp eax, HASH_EINVAL
    jne fail8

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
        jmp exit
fail8:  mov eax, 8
        jmp exit
exit:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' writeable
ctx: rb HASH_SIZE

section '.bss' writeable align 16
keys: rb BIG_N*8
table: rb 8192*4
displ: rb 2048*4
work: rb 262144
