; bloom.asm - cache-line-blocked mutable Bloom filter.
;
; Pure library: caller owns the blocks and context; no module state.

format ELF64
use64

include 'bloom.inc'

public bloom_init
public bloom_clear
public bloom_add
public bloom_test

section '.text' executable

; bloom_init: rdi ctx, rsi blocks, edx block_count, ecx k -> eax 0/1
bloom_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test edx, edx
    jz .bad
    test ecx, ecx
    jz .bad
    cmp ecx, 32
    ja .bad
    ; block_count must be a power of two
    lea eax, [rdx - 1]
    test eax, edx
    jnz .bad
    mov [rdi + BLOOM_BLOCKS], rsi
    mov [rdi + BLOOM_MASK], eax
    mov [rdi + BLOOM_K], ecx
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; bloom_clear: rdi ctx -> eax 0
bloom_clear:
    test rdi, rdi
    jz .bad
    mov rsi, [rdi + BLOOM_BLOCKS]
    test rsi, rsi
    jz .bad
    mov ecx, [rdi + BLOOM_MASK]
    inc ecx
    shl ecx, 3                       ; u64 words = blocks*8
    mov rdi, rsi
    xor eax, eax
    rep stosq
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; bloom_add: rdi ctx, rsi key -> eax 0
bloom_add:
    test rdi, rdi
    jz .bad
    mov rdx, [rdi + BLOOM_BLOCKS]
    test rdx, rdx
    jz .bad
    ; two mixed hashes
    mov rax, rsi
    mov r8, 0x9E3779B97F4A7C15
    xor rax, r8
    mov r8, rax
    shr r8, 30
    xor rax, r8
    mov r8, 0xBF58476D1CE4E5B9
    imul rax, r8
    mov r8, rax
    shr r8, 27
    xor rax, r8
    mov r8, 0x94D049BB133111EB
    imul rax, r8
    mov r8, rax
    shr r8, 31
    xor rax, r8
    mov r9, rax                      ; h1
    mov rax, rsi
    mov r8, 0xD1B54A32D192ED03
    xor rax, r8
    mov r8, rax
    shr r8, 29
    xor rax, r8
    mov r8, 0x94D049BB133111EB
    imul rax, r8
    mov r8, rax
    shr r8, 30
    xor rax, r8
    or rax, 1                        ; h2 odd
    mov r10, rax
    mov ecx, [rdi + BLOOM_K]
    mov r11d, [rdi + BLOOM_MASK]
    xor esi, esi
.loop:
    ; position = h1 + i*h2
    mov rax, rsi
    imul rax, r10
    add rax, r9
    mov r8, rax
    shr r8, 9                        ; bit within the swept space
    and r8, r11                      ; block
    shl r8, 6                        ; byte offset (64-byte block)
    mov rdx, rax
    and edx, 511
    mov rax, rdx
    shr rax, 6                       ; word within block
    shl rax, 3
    add r8, rax
    mov rax, rdx
    and eax, 63
    mov rdx, 1
    mov cl, al
    shl rdx, cl
    ; The context pointer is in rdi; blocks pointer is a separate field.
    mov rax, [rdi + BLOOM_BLOCKS]
    add rax, r8
    or [rax], rdx
    inc rsi
    cmp esi, [rdi + BLOOM_K]
    jb .loop
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; bloom_test: rdi ctx, rsi key -> eax 1/0
bloom_test:
    test rdi, rdi
    jz .absent
    mov rdx, [rdi + BLOOM_BLOCKS]
    test rdx, rdx
    jz .absent
    ; same two hashes
    mov rax, rsi
    mov r8, 0x9E3779B97F4A7C15
    xor rax, r8
    mov r8, rax
    shr r8, 30
    xor rax, r8
    mov r8, 0xBF58476D1CE4E5B9
    imul rax, r8
    mov r8, rax
    shr r8, 27
    xor rax, r8
    mov r8, 0x94D049BB133111EB
    imul rax, r8
    mov r8, rax
    shr r8, 31
    xor rax, r8
    mov r9, rax
    mov rax, rsi
    mov r8, 0xD1B54A32D192ED03
    xor rax, r8
    mov r8, rax
    shr r8, 29
    xor rax, r8
    mov r8, 0x94D049BB133111EB
    imul rax, r8
    mov r8, rax
    shr r8, 30
    xor rax, r8
    or rax, 1
    mov r10, rax
    mov r11d, [rdi + BLOOM_MASK]
    xor esi, esi
.loop:
    mov rax, rsi
    imul rax, r10
    add rax, r9
    mov r8, rax
    shr r8, 9
    and r8, r11
    shl r8, 6
    mov rdx, rax
    and edx, 511
    mov rax, rdx
    shr rax, 6
    shl rax, 3
    add r8, rax
    mov rax, rdx
    and eax, 63
    mov rdx, [rdi + BLOOM_BLOCKS]
    add rdx, r8
    mov r8, 1
    mov cl, al
    shl r8, cl
    test qword [rdx], r8
    jz .absent
    inc rsi
    cmp esi, [rdi + BLOOM_K]
    jb .loop
    mov eax, 1
    ret
.absent:
    xor eax, eax
    ret
