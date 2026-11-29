; Independent normalized gear-hash CDC tests.
format ELF64
use64
include '../lib/compression/cdc_u8.inc'
extrn cdc_init
extrn cdc_chunk_u8
extrn rng_next

DATA_LEN = 5000

section '.text' executable
public _start
_start:
    cld
    ; Gear table from the documented fixed seed.
    lea rbx, [gear]
    mov rax, 0x123456789ABCDEF
    mov [seed], rax
    mov r14d, 256
.fill_gear:
    lea rdi, [seed]
    call rng_next
    mov [rbx], rax
    add rbx, 8
    dec r14d
    jnz .fill_gear

    ; Deterministic payload from an independent SplitMix64 stream.
    lea rbx, [payload]
    mov rax, 0xDEADBEEFCAFEBABE
    mov [seed], rax
    mov ecx, DATA_LEN
    mov r14d, ecx
.fill_payload:
    lea rdi, [seed]
    call rng_next
    mov [rbx], al
    inc rbx
    dec r14d
    jnz .fill_payload

    ; Chunk lengths must match an independent reference implementation.
    lea rdi, [ctx]
    mov esi, 64
    mov edx, 256
    mov ecx, 1024
    lea r8, [gear]
    call cdc_init
    test eax, eax
    jnz fail1
    xor r12d, r12d                 ; expected index
    xor r13d, r13d                 ; offset
.chunks:
    cmp r13d, DATA_LEN
    jae .chunks_done
    lea rdi, [ctx]
    lea rsi, [payload]
    add rsi, r13
    mov edx, DATA_LEN
    sub edx, r13d
    call cdc_chunk_u8
    cmp rax, -1
    je fail2
    cmp r12d, EXPECTED_COUNT
    jae fail2
    cmp rax, [expected + r12*8]
    jne fail3
    add r13, rax
    inc r12d
    jmp .chunks
.chunks_done:
    cmp r12d, EXPECTED_COUNT
    jne fail3
    cmp r13d, DATA_LEN
    jne fail3

    ; Repeating a query over the same span is deterministic and state-free.
    lea rdi, [ctx]
    lea rsi, [payload + 500]
    mov edx, DATA_LEN - 500
    call cdc_chunk_u8
    mov r14, rax
    lea rdi, [ctx]
    lea rsi, [payload + 500]
    mov edx, DATA_LEN - 500
    call cdc_chunk_u8
    cmp rax, r14
    jne fail4

    ; Empty input yields zero; a short final span yields its own length.
    lea rdi, [ctx]
    lea rsi, [payload]
    xor edx, edx
    call cdc_chunk_u8
    test rax, rax
    jnz fail5
    lea rdi, [ctx]
    lea rsi, [payload]
    mov edx, 10
    call cdc_chunk_u8
    cmp rax, 10
    jne fail5

    ; Invalid size relations are rejected by initialization.
    lea rdi, [ctx]
    xor esi, esi
    mov edx, 256
    mov ecx, 1024
    lea r8, [gear]
    call cdc_init
    test eax, eax
    jz fail6
    lea rdi, [ctx]
    mov esi, 100
    mov edx, 50
    mov ecx, 1024
    lea r8, [gear]
    call cdc_init
    test eax, eax
    jz fail6
    lea rdi, [ctx]
    mov esi, 100
    mov edx, 200
    mov ecx, 150
    lea r8, [gear]
    call cdc_init
    test eax, eax
    jz fail6

    xor edi, edi
    mov eax, 60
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
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.rodata' align 16
EXPECTED_COUNT = 17
expected: dq 309, 306, 272, 284, 333, 299, 488, 138, 266, 304
          dq 267, 471, 261, 340, 288, 361, 13

section '.bss' writeable align 16
ctx: rb CDC_SIZE
gear: rq 256
seed: rq 1
payload: rb DATA_LEN
