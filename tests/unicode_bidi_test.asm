; Independent Unicode bidi tests.  Vectors are generated from GNU FriBidi.
format ELF64
use64
include '../lib/text/unicode_bidi.inc'
extrn unicode_bidi
extrn unicode_bidi_mirror

section '.text' executable
public _start
_start:
    cld
    xor r15d, r15d
.vector:
    cmp r15d, BIDI_VEC_COUNT
    jae .edges
    mov eax, r15d
    imul rax, 56
    lea r14, [bidi_vec + rax]
    mov rax, [r14 + 0]
    mov [ctx + BIDI_CP], rax
    mov eax, [r14 + 8]
    mov [ctx + BIDI_COUNT], eax
    mov eax, [r14 + 16]
    mov [ctx + BIDI_BASE], eax
    lea rax, [levels]
    mov [ctx + BIDI_LEVELS], rax
    lea rax, [order]
    mov [ctx + BIDI_ORDER], rax
    lea rax, [work]
    mov [ctx + BIDI_WORK], rax
    mov dword [ctx + BIDI_WORKCAP], 4096
    lea rdi, [ctx]
    call unicode_bidi
    mov ecx, [r14 + 8]
    cmp rax, rcx
    jne fail_ret
    mov eax, [r14 + 24]
    cmp [ctx + BIDI_PARALEVEL], eax
    jne fail_para
    xor ecx, ecx
.check_levels:
    cmp ecx, [r14 + 8]
    jae .check_order
    mov rdi, [r14 + 32]
    movzx eax, byte [rdi + rcx]
    cmp eax, 255
    je .level_skip
    cmp [levels + rcx], al
    jne fail_levels
.level_skip:
    inc ecx
    jmp .check_levels
.check_order:
    xor ecx, ecx
.order_loop:
    cmp ecx, [r14 + 48]
    jae .next
    mov rdi, [r14 + 40]
    mov eax, [rdi + rcx*4]
    cmp [order + rcx*4], eax
    jne fail_order
    inc ecx
    jmp .order_loop
.next:
    inc r15d
    jmp .vector

.edges:
    ; Bidi mirroring.
    mov edi, 0x28
    call unicode_bidi_mirror
    cmp eax, 0x29
    jne fail_mirror
    mov edi, 0x29
    call unicode_bidi_mirror
    cmp eax, 0x28
    jne fail_mirror
    mov edi, 0x41
    call unicode_bidi_mirror
    cmp eax, -1
    jne fail_mirror

    ; Work area one byte short fails without touching the output.
    mov dword [ctx + BIDI_WORKCAP], 11
    mov dword [ctx + BIDI_COUNT], 1
    lea rax, [one]
    mov [ctx + BIDI_CP], rax
    lea rdi, [ctx]
    call unicode_bidi
    cmp rax, -1
    jne fail_work
    cmp dword [ctx + BIDI_STATUS], BIDI_EWORK
    jne fail_work

    ; Empty input succeeds.
    mov dword [ctx + BIDI_COUNT], 0
    mov dword [ctx + BIDI_WORKCAP], 0
    lea rdi, [ctx]
    call unicode_bidi
    test rax, rax
    jnz fail_empty
    cmp dword [ctx + BIDI_STATUS], BIDI_OK
    jne fail_empty

    ; Invalid base direction.
    mov dword [ctx + BIDI_COUNT], 1
    mov dword [ctx + BIDI_WORKCAP], 12
    mov dword [ctx + BIDI_BASE], 2
    lea rdi, [ctx]
    call unicode_bidi
    cmp rax, -1
    jne fail_base
    cmp dword [ctx + BIDI_STATUS], BIDI_EINVAL
    jne fail_base

    xor edi, edi
    mov eax, 60
    syscall

fail_ret:    mov eax, 1
             jmp fail
fail_para:   mov eax, 2
             jmp fail
fail_levels: mov eax, 3
             jmp fail
fail_order:  mov eax, 4
             jmp fail
fail_work:   mov eax, 5
             jmp fail
fail_empty:  mov eax, 6
             jmp fail
fail_base:   mov eax, 7
             jmp fail
fail_mirror: mov eax, 8
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' writeable align 16
ctx:
    dq 0
    dd 0
    dd 0
    dq 0
    dq 0
    dd 0
    dd 0
    dd 0
    dq 0
    dd 0
    dd 0

one: dd 0x0041

section '.bss' writeable align 16
work:   rb 4096
levels: rb 256
order:  rd 256

section '.rodata' align 16
include 'bidi_vectors.inc'
