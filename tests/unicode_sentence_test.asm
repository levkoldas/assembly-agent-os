; Independent sentence segmentation tests.
format ELF64
use64
include '../lib/text/unicode_sentence.inc'
extrn sentence_state_init
extrn sentence_next
extrn sentence_count

section '.text' executable
public _start
_start:
    cld
    xor r15d, r15d
.vector:
    cmp r15d, SENT_VEC_COUNT
    jae .edges
    mov eax, r15d
    imul rax, 32
    lea r14, [sent_vec + rax]
    lea rdi, [state]
    call sentence_state_init
    xor r13, r13                  ; offset
    xor r12d, r12d                ; expected index
.next:
    cmp r12d, [r14 + 16]
    jae .done_vector
    mov rdi, [r14 + 0]
    mov rsi, [r14 + 8]
    mov rdx, r13
    lea rcx, [state]
    call sentence_next
    cmp rax, -1
    je fail_next
    mov r8, [r14 + 24]
    mov r8d, [r8 + r12*4]
    cmp rax, r8
    jne fail_next
    mov r13, rax
    inc r12d
    jmp .next
.done_vector:
    cmp r13, [r14 + 8]
    jne fail_next
    mov rdi, [r14 + 0]
    mov rsi, [r14 + 8]
    call sentence_count
    cmp rax, [r14 + 16]
    jne fail_count
    inc r15d
    jmp .vector

.edges:
    ; Empty input has zero sentences.
    xor edi, edi
    xor esi, esi
    call sentence_count
    test rax, rax
    jnz fail_empty

    ; Invalid UTF-8 is rejected.
    lea rdi, [invalid]
    mov esi, 2
    call sentence_count
    cmp rax, -1
    jne fail_utf8

    ; Null state is rejected.
    lea rdi, [one]
    mov esi, 1
    xor edx, edx
    xor ecx, ecx
    call sentence_next
    cmp rax, -1
    jne fail_null

    xor edi, edi
    mov eax, 60
    syscall

fail_next:  mov eax, 1
            jmp fail
fail_count: mov eax, 2
            jmp fail
fail_empty: mov eax, 3
            jmp fail
fail_utf8:  mov eax, 4
            jmp fail
fail_null:  mov eax, 5
fail:
    mov edi, eax
    mov eax, 60
    syscall

section '.data' writeable align 16
state:  dd 0,0,0,0
one:    db 0x41
invalid: db 0xC0, 0x80

section '.rodata' align 16
include 'sentence_vectors.inc'
