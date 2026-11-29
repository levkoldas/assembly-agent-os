; heap_u64.asm - binary min-heap with caller-owned storage.

format ELF64
use64

include 'heap_u64.inc'

public heap_u64_init
public heap_u64_push
public heap_u64_pop
public heap_u64_peek
public heap_u64_size

section '.text' executable

heap_u64_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test edx, edx
    jz .bad
    mov [rdi + HEAP_BUF], rsi
    mov [rdi + HEAP_CAP], edx
    mov dword [rdi + HEAP_SIZE_FIELD], 0
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

heap_u64_push:
    test rdi, rdi
    jz .full
    mov eax, [rdi + HEAP_SIZE_FIELD]
    cmp eax, [rdi + HEAP_CAP]
    jae .full
    mov r8, [rdi + HEAP_BUF]
    mov r9d, eax                    ; position
    mov [r8 + r9*8], rsi
    inc dword [rdi + HEAP_SIZE_FIELD]
.sift_up:
    test r9d, r9d
    jz .inserted
    mov ecx, r9d
    dec ecx
    shr ecx, 1                      ; parent
    mov rax, [r8 + rcx*8]
    cmp rsi, rax
    jae .inserted
    mov [r8 + r9*8], rax
    mov [r8 + rcx*8], rsi
    mov r9d, ecx
    jmp .sift_up
.inserted:
    mov eax, 1
    ret
.full:
    xor eax, eax
    ret

heap_u64_pop:
    test rdi, rdi
    jz .empty
    test rsi, rsi
    jz .empty
    mov ecx, [rdi + HEAP_SIZE_FIELD]
    test ecx, ecx
    jz .empty
    mov r8, [rdi + HEAP_BUF]
    mov rax, [r8]
    mov [rsi], rax
    dec ecx
    mov [rdi + HEAP_SIZE_FIELD], ecx
    test ecx, ecx
    jz .done
    mov r10, [r8 + rcx*8]           ; last element
    xor r9d, r9d                    ; position 0
.sift_down:
    lea edx, [r9*2 + 1]             ; left
    cmp edx, ecx
    jae .place
    mov rax, [r8 + rdx*8]           ; left value
    lea r11d, [rdx + 1]
    cmp r11d, ecx
    jae .child_ready
    mov rsi, [r8 + r11*8]
    cmp rsi, rax
    jae .child_ready
    mov edx, r11d
    mov rax, rsi
.child_ready:
    cmp r10, rax
    jbe .place
    mov [r8 + r9*8], rax
    mov r9d, edx
    jmp .sift_down
.place:
    mov [r8 + r9*8], r10
.done:
    mov eax, 1
    ret
.empty:
    xor eax, eax
    ret

heap_u64_peek:
    test rdi, rdi
    jz .empty
    test rsi, rsi
    jz .empty
    cmp dword [rdi + HEAP_SIZE_FIELD], 0
    je .empty
    mov rax, [rdi + HEAP_BUF]
    mov rax, [rax]
    mov [rsi], rax
    mov eax, 1
    ret
.empty:
    xor eax, eax
    ret

heap_u64_size:
    test rdi, rdi
    jz .empty
    mov eax, [rdi + HEAP_SIZE_FIELD]
    ret
.empty:
    xor eax, eax
    ret
