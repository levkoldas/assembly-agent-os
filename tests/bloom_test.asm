; Independent Bloom filter tests.
format ELF64
use64
include '../lib/containers/bloom.inc'
extrn bloom_init
extrn bloom_clear
extrn bloom_add
extrn bloom_test

section '.text' executable
public _start
_start:
    cld
    ; invalid initializations
    lea rdi, [ctx]
    lea rsi, [blocks]
    xor edx, edx
    mov ecx, 4
    call bloom_init
    cmp eax, 1
    jne fail1
    lea rdi, [ctx]
    lea rsi, [blocks]
    mov edx, 3
    mov ecx, 4
    call bloom_init
    cmp eax, 1
    jne fail1
    lea rdi, [ctx]
    lea rsi, [blocks]
    mov edx, 16
    xor ecx, ecx
    call bloom_init
    cmp eax, 1
    jne fail1
    lea rdi, [ctx]
    lea rsi, [blocks]
    mov edx, 16
    mov ecx, 33
    call bloom_init
    cmp eax, 1
    jne fail1
    ; valid filter: 16 blocks = 8192 bits, k = 5
    lea rdi, [ctx]
    lea rsi, [blocks]
    mov edx, 16
    mov ecx, 5
    call bloom_init
    test eax, eax
    jnz fail1
    ; insert 512 keys
    xor r12d, r12d
.add:
    cmp r12d, 512
    jae .added
    lea rdi, [ctx]
    mov rsi, r12
    shl rsi, 17
    add rsi, 0x1234
    call bloom_add
    test eax, eax
    jnz fail2
    inc r12d
    jmp .add
.added:
    ; no false negatives
    xor r12d, r12d
.present:
    cmp r12d, 512
    jae .present_done
    lea rdi, [ctx]
    mov rsi, r12
    shl rsi, 17
    add rsi, 0x1234
    call bloom_test
    cmp eax, 1
    jne fail3
    inc r12d
    jmp .present
.present_done:
    ; empirical false-positive rate on 5000 absent keys
    mov r13, 0x9E3779B97F4A7C15
    xor r12d, r12d
    xor r14d, r14d
.absent:
    cmp r12d, 5000
    jae .absent_done
    mov rsi, r13
    mov rax, r13
    shl rax, 13
    xor r13, rax
    mov rax, r13
    shr rax, 7
    xor r13, rax
    mov rax, r13
    shl rax, 17
    xor r13, rax
    lea rdi, [ctx]
    call bloom_test
    add r14d, eax
    inc r12d
    jmp .absent
.absent_done:
    cmp r14d, 100                    ; < 2% of 5000
    ja fail4
    ; clear resets every bit
    lea rdi, [ctx]
    call bloom_clear
    test eax, eax
    jnz fail5
    xor r12d, r12d
.cleared:
    cmp r12d, 512
    jae .cleared_done
    lea rdi, [ctx]
    mov rsi, r12
    shl rsi, 17
    add rsi, 0x1234
    call bloom_test
    test eax, eax
    jnz fail5
    inc r12d
    jmp .cleared
.cleared_done:
    ; independent contexts
    lea rdi, [ctx2]
    lea rsi, [blocks2]
    mov edx, 8
    mov ecx, 3
    call bloom_init
    test eax, eax
    jnz fail1
    lea rdi, [ctx2]
    mov esi, 4242
    call bloom_add
    test eax, eax
    jnz fail2
    lea rdi, [ctx2]
    mov esi, 4242
    call bloom_test
    cmp eax, 1
    jne fail6
    lea rdi, [ctx]
    mov esi, 4242
    call bloom_test
    test eax, eax
    jnz fail6
    ; uninitialized contexts are absent
    lea rdi, [ctx3]
    mov esi, 1
    call bloom_test
    test eax, eax
    jnz fail6
    xor eax, eax
    jmp report
fail1: mov eax, 1
    jmp report
fail2: mov eax, 2
    jmp report
fail3: mov eax, 3
    jmp report
fail4: mov eax, 4
    jmp report
fail5: mov eax, 5
    jmp report
fail6: mov eax, 6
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

section '.bss' writeable align 64
ctx: rb BLOOM_SIZE
ctx2: rb BLOOM_SIZE
ctx3: rb BLOOM_SIZE
blocks: rb 16 * BLOOM_BLOCK_BYTES
blocks2: rb 8 * BLOOM_BLOCK_BYTES
result: rd 1
