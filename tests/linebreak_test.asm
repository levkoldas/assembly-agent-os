; Independent Unicode line-break tests (UAX #14).
format ELF64
use64
include '../lib/text/unicode_linebreak.inc'
extrn linebreak_scan

section '.text' executable
public _start
_start:
    cld
    xor r15d, r15d
.vector:
    cmp r15d, LB_VEC_COUNT
    jae .edges
    imul rax, r15, 32
    lea r14, [lb_vec + rax]
    mov rax, [r14 + 0]
    mov [ctx + LBX_CP], rax
    mov eax, [r14 + 8]
    mov [ctx + LBX_COUNT], eax
    lea rax, [breaks]
    mov [ctx + LBX_BREAKS], rax
    lea rax, [work]
    mov [ctx + LBX_WORK], rax
    mov dword [ctx + LBX_WORKCAP], 512
    lea rdi, [ctx]
    call linebreak_scan
    mov ecx, [r14 + 8]
    cmp rax, rcx
    jne fail_ret
    cmp dword [ctx + LBX_STATUS], LB_OK
    jne fail_status
    xor ecx, ecx
.check:
    cmp ecx, [r14 + 24]
    jae .next
    mov rdx, [r14 + 16]
    movzx eax, byte [rdx + rcx]
    cmp [breaks + rcx], al
    jne fail_break
    inc ecx
    jmp .check
.next:
    inc r15d
    jmp .vector

.edges:
    ; Empty input succeeds with no break before the empty start and eot set.
    mov dword [ctx + LBX_COUNT], 0
    mov qword [ctx + LBX_CP], 0
    lea rax, [breaks]
    mov [ctx + LBX_BREAKS], rax
    lea rdi, [ctx]
    call linebreak_scan
    test rax, rax
    jnz fail_empty
    cmp dword [ctx + LBX_STATUS], LB_OK
    jne fail_empty
    cmp byte [breaks], 0
    jne fail_empty
    cmp byte [breaks + 1], 1

    ; Too-small work area is a typed capacity result.
    mov dword [ctx + LBX_COUNT], 1
    lea rax, [one]
    mov [ctx + LBX_CP], rax
    mov dword [ctx + LBX_WORKCAP], 1
    lea rdi, [ctx]
    call linebreak_scan
    cmp rax, -1
    jne fail_work
    cmp dword [ctx + LBX_STATUS], LB_EWORK
    jne fail_work

    xor edi, edi
    mov eax, 60
    syscall

fail_ret:    mov eax, 1
             jmp fail
fail_status: mov eax, 2
             jmp fail
fail_break:  mov eax, 3
             jmp fail
fail_empty:  mov eax, 4
             jmp fail
fail_work:   mov eax, 5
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
one: dd 0x41

section '.bss' writeable align 16
work:   rb 512
breaks: rb 256

section '.rodata' align 16
include 'linebreak_vectors.inc'
