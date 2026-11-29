format ELF64
use64
public _start
section '.text' executable
include 'runtime/cozette_lookup.inc'

_start:
    lea r12, [cozette_records]
    lea r13, [cozette_records_end]
    lea r14, [cozette_bitmaps]
    xor ebx, ebx
.next:
    mov edi, [r12]
.gap:
    cmp ebx, edi
    jae .present
    mov edi, ebx
    call cozette_lookup
    or rax, rdx
    jnz .fail
    inc ebx
    mov edi, [r12]
    jmp .gap
.present:
    call cozette_lookup
    cmp rax, r12
    jne .fail
    mov ecx, [r12 + 4]
    add rcx, r14
    cmp rdx, rcx
    jne .fail
    lea ebx, [rdi + 1]
    add r12, 13
    cmp r12, r13
    jb .next
    mov edi, 0x110000
    call cozette_lookup
    or rax, rdx
    jnz .fail
    mov edi, 0x4E00
    call cozette_lookup
    mov rcx, rdx
    mov rdx, rax
    lea rdi, [pixels + 3]           ; pixel (clip x0, clip y0)
    mov esi, 16
    xor r8d, r8d
    mov r9d, 6
    lea rax, [clip]
    push rax
    call cozette_coverage
    add rsp, 8
    xor ecx, ecx
.pixel:
    xor eax, eax
    cmp ecx, 16 + 3
    jb .check_pixel
    cmp ecx, 16 + 11
    jae .check_pixel
    mov eax, 255
.check_pixel:
    cmp [pixels + rcx], al
    jne .fail
    inc ecx
    cmp ecx, 48
    jb .pixel
    xor edi, edi
    jmp .exit
.fail:
    mov edi, 1
.exit:
    mov eax, 60
    syscall

section '.rodata'
clip: dd 3, 11, 0, 3

section '.bss' writeable
pixels: rb 48

section '.rodata'
