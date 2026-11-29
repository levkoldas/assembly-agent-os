; Exhaustive 8-of-10 Reed-Solomon recovery test.
; For every pair of erased shards, rebuild from the other eight and verify
; all ten reconstructed shards byte-for-byte.
format ELF64
use64
include '../lib/coding/reed_solomon.inc'
extrn rs8x2_encode
extrn rs8x2_recover

SHARD = 257
section '.text' executable
public _start
_start:
    cld
    ; fill the eight data shards
    xor ebx, ebx
.fill_shards:
    cmp ebx, RS_DATA_SHARDS
    jae .encode
    mov rax, rbx
    imul rax, SHARD
    lea rdi, [original + rax]
    mov eax, ebx
    imul eax, eax, 131
    xor ecx, ecx
.fill_bytes:
    cmp ecx, SHARD
    jae .next_shard
    imul eax, eax, 1103515245
    add eax, 12345
    mov edx, eax
    shr edx, 16
    mov [rdi + rcx], dl
    inc ecx
    jmp .fill_bytes
.next_shard:
    inc ebx
    jmp .fill_shards
.encode:
    ; original parity targets
    lea rdi, [original + RS_DATA_SHARDS*SHARD]
    lea rsi, [pointers]
    mov qword [rsi + 0*8], original + 0*SHARD
    mov qword [rsi + 1*8], original + 1*SHARD
    mov qword [rsi + 2*8], original + 2*SHARD
    mov qword [rsi + 3*8], original + 3*SHARD
    mov qword [rsi + 4*8], original + 4*SHARD
    mov qword [rsi + 5*8], original + 5*SHARD
    mov qword [rsi + 6*8], original + 6*SHARD
    mov qword [rsi + 7*8], original + 7*SHARD
    mov qword [rsi + 8*8], original + 8*SHARD
    mov qword [rsi + 9*8], original + 9*SHARD
    mov rdi, rsi
    mov esi, SHARD
    xor edx, edx                    ; caps: bytewise kernel
    call rs8x2_encode
    test eax, eax
    jnz fail1
    ; encode is deterministic
    lea rdi, [work]
    xor eax, eax
    mov ecx, RS_TOTAL_SHARDS * SHARD / 8
    rep stosq
    lea rdi, [workptr]
    xor ebx, ebx
.wp:
    cmp ebx, RS_TOTAL_SHARDS
    jae .wp_done
    mov rax, rbx
    imul rax, SHARD
    lea rax, [work + rax]
    mov [workptr + rbx*8], rax
    inc ebx
    jmp .wp
.wp_done:
    xor ebx, ebx
.copy_data:
    cmp ebx, RS_DATA_SHARDS
    jae .enc2
    mov rax, rbx
    imul rax, SHARD
    lea rsi, [original + rax]
    lea rdi, [work + rax]
    mov ecx, SHARD
    rep movsb
    inc ebx
    jmp .copy_data
.enc2:
    lea rdi, [workptr]
    mov esi, SHARD
    xor edx, edx                    ; caps: bytewise kernel
    call rs8x2_encode
    test eax, eax
    jnz fail2
    xor ebx, ebx
.cmp_parity:
    cmp ebx, RS_PARITY_SHARDS
    jae .error_cases
    mov rax, rbx
    add rax, RS_DATA_SHARDS
    imul rax, SHARD
    lea rsi, [original + rax]
    lea rdi, [work + rax]
    mov ecx, SHARD
    repe cmpsb
    jne fail3
    inc ebx
    jmp .cmp_parity

.error_cases:
    ; fewer than eight present
    lea rdi, [workptr]
    mov esi, 0x7F
    mov edx, SHARD
    xor ecx, ecx
    call rs8x2_recover
    cmp eax, 2
    jne fail4
    ; null pointer rejected
    lea rdi, [workptr]
    mov qword [rdi + 3*8], 0
    mov esi, 0x3FF
    mov edx, SHARD
    xor ecx, ecx
    call rs8x2_recover
    cmp eax, 1
    jne fail5
    lea rax, [work + 3*SHARD]
    mov [workptr + 3*8], rax

    xor r15d, r15d           ; missing a
.pair_a:
    cmp r15, RS_TOTAL_SHARDS
    jae .all_done
    lea r14, [r15 + 1]       ; missing b
.pair_b:
    cmp r14, RS_TOTAL_SHARDS
    jae .next_a
    ; rebuild work from original
    lea rsi, [original]
    lea rdi, [work]
    mov ecx, RS_TOTAL_SHARDS * SHARD
    rep movsb
    ; erase both missing shards
    mov rax, r15
    imul rax, SHARD
    lea rdi, [work + rax]
    xor eax, eax
    mov ecx, SHARD
    rep stosb
    mov rax, r14
    imul rax, SHARD
    lea rdi, [work + rax]
    xor eax, eax
    mov ecx, SHARD
    rep stosb
    ; mask with the two bits clear
    mov esi, 0x3FF
    btr esi, r15d
    btr esi, r14d
    lea rdi, [workptr]
    mov edx, SHARD
    xor ecx, ecx
    call rs8x2_recover
    test eax, eax
    jnz fail6
    ; compare all ten shards
    lea rsi, [original]
    lea rdi, [work]
    mov ecx, RS_TOTAL_SHARDS * SHARD
    repe cmpsb
    jne fail7
    inc r14
    jmp .pair_b
.next_a:
    inc r15
    jmp .pair_a
.all_done:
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
    jmp report
fail7: mov eax, 7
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

section '.bss' writeable align 16
result:   rd 1
align 16
original: rb RS_TOTAL_SHARDS * SHARD
work:     rb RS_TOTAL_SHARDS * SHARD
align 16
pointers: rb RS_TOTAL_SHARDS * 8
workptr:  rb RS_TOTAL_SHARDS * 8
