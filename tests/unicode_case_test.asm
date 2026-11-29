; Independent Unicode case-conversion tests.
;
; Every generated mapping entry is exercised in its own context, followed by
; Final_Sigma, capacity, malformed-input and empty-input cases.

format ELF64
use64
include '../lib/text/unicode_case.inc'
extrn unicode_case_map_utf8

section '.text' executable
public _start
_start:
    cld
    xor r15d, r15d
.vector_loop:
    cmp r15d, CASE_VEC_COUNT
    jae .edges
    imul rax, r15, 48
    lea r14, [case_vec + rax]
    lea rax, [outbuf]
    mov [ctx + UNICASE_OUT], rax
    mov qword [ctx + UNICASE_OUTCAP], 64
    mov eax, [r14 + 16]
    mov [ctx + UNICASE_MODE], eax
    mov qword [ctx + UNICASE_WORK], work
    mov dword [ctx + UNICASE_WORKCAP], 256
    mov rsi, [r14 + 0]
    mov rdx, [r14 + 8]
    lea rdi, [ctx]
    call unicode_case_map_utf8
    mov rcx, [r14 + 40]
    cmp rax, rcx
    jne fail_vector
    lea rsi, [outbuf]
    mov rdi, [r14 + 32]
    mov rcx, rax
    repe cmpsb
    jne fail_vector
    inc r15d
    jmp .vector_loop

.edges:
    ; Exact capacity succeeds.
    lea rax, [outbuf]
    mov [ctx + UNICASE_OUT], rax
    mov qword [ctx + UNICASE_OUTCAP], 4
    mov dword [ctx + UNICASE_MODE], UNICASE_LOWER
    mov qword [ctx + UNICASE_WORK], work
    mov dword [ctx + UNICASE_WORKCAP], 256
    lea rsi, [alpha_sigma]
    mov rdx, alpha_sigma_len
    lea rdi, [ctx]
    call unicode_case_map_utf8
    cmp rax, 4
    jne fail_capacity_ok
    cmp byte [outbuf + 1], 0xB1
    jne fail_capacity_ok

    ; One byte short fails without publishing a length.
    mov qword [ctx + UNICASE_OUTCAP], 3
    lea rsi, [alpha_sigma]
    mov rdx, alpha_sigma_len
    lea rdi, [ctx]
    call unicode_case_map_utf8
    cmp rax, -1
    jne fail_short_out
    cmp dword [ctx + UNICASE_STATUS], UNICASE_EOUT
    jne fail_short_out
    cmp qword [ctx + UNICASE_LEN], 0
    jne fail_short_out

    ; Zero work capacity is a typed capacity result.
    mov qword [ctx + UNICASE_OUTCAP], 64
    mov dword [ctx + UNICASE_WORKCAP], 0
    lea rsi, [sigma]
    mov rdx, sigma_len
    lea rdi, [ctx]
    call unicode_case_map_utf8
    cmp rax, -1
    jne fail_work
    cmp dword [ctx + UNICASE_STATUS], UNICASE_EWORK
    jne fail_work

    ; Malformed UTF-8.
    mov dword [ctx + UNICASE_WORKCAP], 256
    lea rsi, [invalid]
    mov rdx, 2
    lea rdi, [ctx]
    call unicode_case_map_utf8
    cmp rax, -1
    jne fail_utf8
    cmp dword [ctx + UNICASE_STATUS], UNICASE_EUTF8
    jne fail_utf8

    ; Invalid mode.
    mov dword [ctx + UNICASE_MODE], 3
    lea rsi, [sigma]
    mov rdx, sigma_len
    lea rdi, [ctx]
    call unicode_case_map_utf8
    cmp rax, -1
    jne fail_mode
    cmp dword [ctx + UNICASE_STATUS], UNICASE_EINVAL
    jne fail_mode

    ; Empty input succeeds without touching the work or output buffers.
    mov dword [ctx + UNICASE_MODE], UNICASE_LOWER
    mov qword [ctx + UNICASE_OUT], 0
    mov qword [ctx + UNICASE_OUTCAP], 0
    mov qword [ctx + UNICASE_WORK], 0
    mov dword [ctx + UNICASE_WORKCAP], 0
    xor esi, esi
    xor edx, edx
    lea rdi, [ctx]
    call unicode_case_map_utf8
    test rax, rax
    jnz fail_empty
    cmp dword [ctx + UNICASE_STATUS], UNICASE_OK
    jne fail_empty

    ; Null context is rejected.
    xor edi, edi
    xor esi, esi
    xor edx, edx
    call unicode_case_map_utf8
    cmp rax, -1
    jne fail_null

    xor edi, edi
    mov eax, 60
    syscall

fail_vector:       mov eax, 1
                   jmp fail
fail_capacity_ok:  mov eax, 2
                   jmp fail
fail_short_out:    mov eax, 3
                   jmp fail
fail_work:         mov eax, 4
                   jmp fail
fail_utf8:         mov eax, 5
                   jmp fail
fail_mode:         mov eax, 6
                   jmp fail
fail_empty:        mov eax, 7
                   jmp fail
fail_null:         mov eax, 8
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' writeable align 16
ctx:
    dq 0
    dq 0
    dd 0
    dd 0
    dq 0
    dq 0
    dd 0
    dd 0

sigma:      db 0xCE, 0xA3
sigma_len = $ - sigma
alpha_sigma: db 0xCE, 0x91, 0xCE, 0xA3
alpha_sigma_len = $ - alpha_sigma
invalid:    db 0xC0, 0x80

section '.bss' writeable align 16
work:   rd 256
outbuf: rb 64

section '.rodata' align 16
include 'unicode_case_vectors.inc'
