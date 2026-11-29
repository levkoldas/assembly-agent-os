include 'hmac_drbg.inc'
include 'hmac.inc'

format ELF64
use64

section '.text' executable

public hmac_drbg_init
public hmac_drbg_reseed
public hmac_drbg_generate

extrn crypto_hmac_sha256_init
extrn crypto_hmac_sha256_update
extrn crypto_hmac_sha256_final

; internal: HMAC_DRBG_Update(ctx, provided_data, len)
; Stack: HMAC ctx 240, temp 32, separator byte at 272; 288-byte frame.
drbg_update:
    push rbx
    push r12
    push r13
    sub rsp, 288
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx

    ; T = HMAC(K, V || 0x00 || data)
    lea rdi, [rsp]
    lea rsi, [rbx + DRBG_K]
    mov edx, 32
    call crypto_hmac_sha256_init
    test eax, eax
    jnz .err
    lea rdi, [rsp]
    lea rsi, [rbx + DRBG_V]
    mov edx, 32
    call crypto_hmac_sha256_update
    test eax, eax
    jnz .err
    mov byte [rsp + 272], 0
    lea rdi, [rsp]
    lea rsi, [rsp + 272]
    mov edx, 1
    call crypto_hmac_sha256_update
    test eax, eax
    jnz .err
    test r13, r13
    jz .no_data
    lea rdi, [rsp]
    mov rsi, r12
    mov rdx, r13
    call crypto_hmac_sha256_update
    test eax, eax
    jnz .err
.no_data:
    lea rdi, [rsp]
    lea rsi, [rsp + 240]
    call crypto_hmac_sha256_final
    test eax, eax
    jnz .err
    mov rax, [rsp + 240]
    mov [rbx + DRBG_K], rax
    mov rax, [rsp + 248]
    mov [rbx + DRBG_K + 8], rax
    mov rax, [rsp + 256]
    mov [rbx + DRBG_K + 16], rax
    mov rax, [rsp + 264]
    mov [rbx + DRBG_K + 24], rax

    ; V = HMAC(K, V)
    lea rdi, [rsp]
    lea rsi, [rbx + DRBG_K]
    mov edx, 32
    call crypto_hmac_sha256_init
    test eax, eax
    jnz .err
    lea rdi, [rsp]
    lea rsi, [rbx + DRBG_V]
    mov edx, 32
    call crypto_hmac_sha256_update
    test eax, eax
    jnz .err
    lea rdi, [rsp]
    lea rsi, [rbx + DRBG_V]
    call crypto_hmac_sha256_final
    test eax, eax
    jnz .err

    ; If provided_data is non-empty, repeat with separator 0x01.
    test r13, r13
    jz .ok

    lea rdi, [rsp]
    lea rsi, [rbx + DRBG_K]
    mov edx, 32
    call crypto_hmac_sha256_init
    test eax, eax
    jnz .err
    lea rdi, [rsp]
    lea rsi, [rbx + DRBG_V]
    mov edx, 32
    call crypto_hmac_sha256_update
    test eax, eax
    jnz .err
    mov byte [rsp + 272], 1
    lea rdi, [rsp]
    lea rsi, [rsp + 272]
    mov edx, 1
    call crypto_hmac_sha256_update
    test eax, eax
    jnz .err
    lea rdi, [rsp]
    mov rsi, r12
    mov rdx, r13
    call crypto_hmac_sha256_update
    test eax, eax
    jnz .err
    lea rdi, [rsp]
    lea rsi, [rsp + 240]
    call crypto_hmac_sha256_final
    test eax, eax
    jnz .err
    mov rax, [rsp + 240]
    mov [rbx + DRBG_K], rax
    mov rax, [rsp + 248]
    mov [rbx + DRBG_K + 8], rax
    mov rax, [rsp + 256]
    mov [rbx + DRBG_K + 16], rax
    mov rax, [rsp + 264]
    mov [rbx + DRBG_K + 24], rax

    lea rdi, [rsp]
    lea rsi, [rbx + DRBG_K]
    mov edx, 32
    call crypto_hmac_sha256_init
    test eax, eax
    jnz .err
    lea rdi, [rsp]
    lea rsi, [rbx + DRBG_V]
    mov edx, 32
    call crypto_hmac_sha256_update
    test eax, eax
    jnz .err
    lea rdi, [rsp]
    lea rsi, [rbx + DRBG_V]
    call crypto_hmac_sha256_final
    test eax, eax
    jnz .err
.ok:
    xor eax, eax
    add rsp, 288
    pop r13
    pop r12
    pop rbx
    ret
.err:
    mov eax, 1
    add rsp, 288
    pop r13
    pop r12
    pop rbx
    ret

; u32 hmac_drbg_init(DRBG *ctx, const void *seed, u64 seed_len)
hmac_drbg_init:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .seed_ok
    test rsi, rsi
    jz .bad
.seed_ok:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    mov rdi, rbx
    xor eax, eax
    mov ecx, 4
    rep stosq
    lea rdi, [rbx + DRBG_V]
    mov rax, 0x0101010101010101
    mov ecx, 4
    rep stosq
    mov qword [rbx + DRBG_COUNTER], 0
    mov qword [rbx + DRBG_RESERVED], 0
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    call drbg_update
    test eax, eax
    jnz .done
    mov qword [rbx + DRBG_COUNTER], 1
    xor eax, eax
.done:
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, DRBG_EINVAL
    ret

; u32 hmac_drbg_reseed(DRBG *ctx, const void *seed, u64 seed_len)
hmac_drbg_reseed:
    test rdi, rdi
    jz .bad
    test rdx, rdx
    jz .seed_ok
    test rsi, rsi
    jz .bad
.seed_ok:
    push rbx
    push r12
    push r13
    mov rbx, rdi
    mov r12, rsi
    mov r13, rdx
    call drbg_update
    test eax, eax
    jnz .done
    mov qword [rbx + DRBG_COUNTER], 1
    xor eax, eax
.done:
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, DRBG_EINVAL
    ret

; u32 hmac_drbg_generate(DRBG *ctx, const void *additional, u64 additional_len,
;                        u8 *out, u64 out_len)
hmac_drbg_generate:
    test rdi, rdi
    jz .bad
    test r8, r8
    jz .len_ok
    test rcx, rcx
    jz .bad
.len_ok:
    test rdx, rdx
    jz .add_ok
    test rsi, rsi
    jz .bad
.add_ok:
    cmp qword [rdi + DRBG_COUNTER], 0
    je .uninit
    mov rax, [rdi + DRBG_COUNTER]
    test rax, rax
    js .bad

    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 288
    mov r12, rdi                ; ctx
    mov r15, rsi                ; additional
    mov rbx, rdx                ; additional_len
    mov r13, rcx                ; out
    mov r14, r8                 ; out_len

    test rbx, rbx
    jz .generate
    mov rdi, r12
    mov rsi, r15
    mov rdx, rbx
    call drbg_update
    test eax, eax
    jnz .err_frame

.generate:
    test r14, r14
    jz .post
    lea rdi, [rsp]
    lea rsi, [r12 + DRBG_K]
    mov edx, 32
    call crypto_hmac_sha256_init
    test eax, eax
    jnz .err_frame
    lea rdi, [rsp]
    lea rsi, [r12 + DRBG_V]
    mov edx, 32
    call crypto_hmac_sha256_update
    test eax, eax
    jnz .err_frame
    lea rdi, [rsp]
    lea rsi, [rsp + 240]
    call crypto_hmac_sha256_final
    test eax, eax
    jnz .err_frame

    ; V = new block
    mov rax, [rsp + 240]
    mov [r12 + DRBG_V], rax
    mov rax, [rsp + 248]
    mov [r12 + DRBG_V + 8], rax
    mov rax, [rsp + 256]
    mov [r12 + DRBG_V + 16], rax
    mov rax, [rsp + 264]
    mov [r12 + DRBG_V + 24], rax

    mov rcx, r14
    cmp rcx, 32
    jbe .take
    mov ecx, 32
.take:
    xor edx, edx
.copy:
    cmp rdx, rcx
    jae .copied
    mov al, [rsp + 240 + rdx]
    mov [r13 + rdx], al
    inc rdx
    jmp .copy
.copied:
    add r13, rcx
    sub r14, rcx
    jmp .generate

.post:
    mov rdi, r12
    mov rsi, r15
    mov rdx, rbx
    call drbg_update
    test eax, eax
    jnz .err_frame
    inc qword [r12 + DRBG_COUNTER]
    xor eax, eax
    jmp .done
.err_frame:
    mov eax, DRBG_EINVAL
.done:
    add rsp, 288
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret
.bad:
    mov eax, DRBG_EINVAL
    ret
.uninit:
    mov eax, DRBG_EUNINIT
    ret
