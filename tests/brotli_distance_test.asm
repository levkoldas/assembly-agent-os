; Independent Brotli backward-distance tests.
format ELF64
use64
include '../lib/compression/brotli_distance.inc'
include '../lib/compression/brotli_prefix.inc'
include '../lib/base/bitstream_u8.inc'
extrn brotli_distance_init
extrn brotli_distance_decode
extrn brotli_prefix_build
extrn bitreader_init
extrn bitwriter_init
extrn bitwriter_write

section '.text' executable
public _start
_start:
    cld
    lea rdi, [state]
    call brotli_distance_init
    test eax, eax
    jnz fail1

    ; Symbol 0 returns the initial last distance 4 and does not push.
    mov edi, 64
    xor esi, esi
    call build_one
    lea rdi, [brctx]
    lea rsi, [nomoredata]
    xor edx, edx
    call bitreader_init
    lea rdi, [params]
    call brotli_distance_decode
    test eax, eax
    jnz fail2
    cmp dword [params+BROTLI_DIST_VALUE], 4
    jne fail2
    cmp dword [params+BROTLI_DIST_ISDICT], 0
    jne fail2
    cmp dword [state], 4
    jne fail2

    ; Symbol 1 returns 11 and pushes it.
    mov edi, 64
    mov esi, 1
    call build_one
    lea rdi, [params]
    call brotli_distance_decode
    test eax, eax
    jnz fail3
    cmp dword [params+BROTLI_DIST_VALUE], 11
    jne fail3
    cmp dword [state], 11
    jne fail3
    cmp dword [state+4], 4
    jne fail3

    ; Symbol 4 is last distance - 1.
    mov edi, 64
    mov esi, 4
    call build_one
    lea rdi, [params]
    call brotli_distance_decode
    test eax, eax
    jnz fail4
    cmp dword [params+BROTLI_DIST_VALUE], 10
    jne fail4
    cmp dword [state], 10
    jne fail4

    ; Symbol 18, extra 3 -> distance 8, but max_backward 3 makes it a
    ; dictionary reference and must not change history.
    mov edi, 64
    mov esi, 18
    call build_one
    lea rdi, [bwctx]
    lea rsi, [stream]
    mov edx, 16
    call bitwriter_init
    mov eax, 3
    mov ecx, 2
    call put
    lea rdi, [brctx]
    lea rsi, [stream]
    mov edx, 16
    call bitreader_init
    mov dword [params+BROTLI_DIST_MAXBACK], 3
    lea rdi, [params]
    call brotli_distance_decode
    test eax, eax
    jnz fail5
    cmp dword [params+BROTLI_DIST_VALUE], 8
    jne fail5
    cmp dword [params+BROTLI_DIST_ISDICT], 1
    jne fail5
    cmp dword [state], 10
    jne fail5

    ; Direct distance with NDIRECT=5: symbol 16 is distance 1.
    mov dword [params+BROTLI_DIST_NDIRECT], 5
    mov dword [params+BROTLI_DIST_MAXBACK], 100
    mov edi, 69
    mov esi, 16
    call build_one
    lea rdi, [params]
    call brotli_distance_decode
    test eax, eax
    jnz fail6
    cmp dword [params+BROTLI_DIST_VALUE], 1
    jne fail6
    cmp dword [params+BROTLI_DIST_ISDICT], 0
    jne fail6
    cmp dword [state], 1
    jne fail6

    xor edi, edi
    mov eax, 60
    syscall

; build_one(edi=alphabet, esi=symbol)
build_one:
    push rbx
    push r12
    push r13
    mov r12d, edi
    mov r13d, esi
    lea rdi, [lengths]
    xor eax, eax
    mov ecx, 520
    rep stosb
    mov [lengths+r13], al
    mov byte [lengths+r13], 1
    lea rdi, [lengths]
    mov esi, r12d
    lea rdx, [ptable]
    lea rcx, [symbols]
    mov r8d, 15
    call brotli_prefix_build
    test eax, eax
    jnz fail7
    lea rdx, [ptable]
    mov [params+BROTLI_DIST_TABLE], rdx
    pop r13
    pop r12
    pop rbx
    ret

put:
    push rbx
    mov ebx, ecx
    mov rdx, rax
    mov rsi, rbx
    lea rdi, [bwctx]
    call bitwriter_write
    test eax, eax
    jnz fail7
    pop rbx
    ret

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

section '.bss' writeable align 16
bwctx: rb BW_CTX_SIZE
brctx: rb BR_CTX_SIZE
stream: rb 16
lengths: rb 520
ptable: rb BPT_SIZE
symbols: rd 520
state: rb BROTLI_DIST_STATE_SIZE
params:
    dq brctx, ptable, state
    dd 0, 0, 100
    dd 0, 0
nomoredata: rb 8
