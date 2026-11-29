; Independent monotone radix-heap tests.
format ELF64
use64
include '../lib/containers/radix_heap_u64.inc'
extrn radix_heap_u64_init
extrn radix_heap_u64_push
extrn radix_heap_u64_pop

section '.text' executable
public _start
_start:
    cld
    lea rdi, [ctx]
    lea rsi, [entries]
    mov edx, 16
    call radix_heap_u64_init
    test eax, eax
    jnz fail1

    ; Insert out of order and extract ascending.
    lea r12, [keys]
    lea r13, [payloads]
    xor r14d, r14d
.insert:
    cmp r14d, 5
    jae .extract
    lea rdi, [ctx]
    mov rsi, [r12 + r14*8]
    mov edx, [r13 + r14*4]
    call radix_heap_u64_push
    test eax, eax
    jnz fail2
    inc r14d
    jmp .insert

.extract:
    lea r15, [expected_payloads]
    xor ebx, ebx
.pop:
    cmp ebx, 5
    jae .monotone
    lea rdi, [ctx]
    lea rsi, [out_payload]
    call radix_heap_u64_pop
    cmp eax, 1
    jne fail3
    mov eax, [out_payload]
    cmp eax, [r15 + rbx*4]
    jne fail3
    inc ebx
    jmp .pop

.monotone:
    ; Last extracted key is 9; inserting 8 is rejected.
    lea rdi, [ctx]
    mov esi, 8
    mov edx, 99
    call radix_heap_u64_push
    test eax, eax
    jz fail4
    ; Equal key is allowed.
    lea rdi, [ctx]
    mov esi, 9
    mov edx, 77
    call radix_heap_u64_push
    test eax, eax
    jnz fail4
    lea rdi, [ctx]
    lea rsi, [out_payload]
    call radix_heap_u64_pop
    cmp eax, 1
    jne fail4
    cmp dword [out_payload], 77
    jne fail4

    ; Empty pop.
    lea rdi, [ctx]
    lea rsi, [out_payload]
    call radix_heap_u64_pop
    test eax, eax
    jnz fail5

    ; Capacity exhaustion.
    lea rdi, [ctx2]
    lea rsi, [entries2]
    mov edx, 2
    call radix_heap_u64_init
    test eax, eax
    jnz fail6
    lea rdi, [ctx2]
    mov esi, 1
    mov edx, 1
    call radix_heap_u64_push
    test eax, eax
    jnz fail6
    lea rdi, [ctx2]
    mov esi, 2
    mov edx, 2
    call radix_heap_u64_push
    test eax, eax
    jnz fail6
    lea rdi, [ctx2]
    mov esi, 3
    mov edx, 3
    call radix_heap_u64_push
    test eax, eax
    jz fail6

    ; Invalid arguments.
    xor edi, edi
    lea rsi, [entries]
    mov edx, 4
    call radix_heap_u64_init
    test eax, eax
    jz fail7
    lea rdi, [ctx2]
    xor esi, esi
    call radix_heap_u64_pop
    test eax, eax
    jnz fail7

    mov eax, 60
    xor edi, edi
    syscall

fail1:
    mov eax, 1
    jmp fail
fail2:
    mov eax, 2
    jmp fail
fail3:
    mov eax, 3
    jmp fail
fail4:
    mov eax, 4
    jmp fail
fail5:
    mov eax, 5
    jmp fail
fail6:
    mov eax, 6
    jmp fail
fail7:
    mov eax, 7
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
keys:      dq 5,3,8,1,9
payloads:  dd 0,1,2,3,4
expected_payloads: dd 3,1,0,2,4

section '.bss' writeable align 64
ctx:  rb RH_SIZE
ctx2: rb RH_SIZE
entries:  rb 256
entries2: rb 32
out_payload: rd 1
