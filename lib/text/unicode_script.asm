; unicode_script.asm - Unicode 18.0.0 Script and Script_Extensions lookup.

format ELF64
use64

include 'unicode_script.inc'

public unicode_script
public unicode_script_extensions

section '.text' executable

; unicode_script(edi=cp) -> eax id
unicode_script:
    mov eax, edi
    xor r8d, r8d
    mov r9d, SCRIPT_RANGE_COUNT - 1
    lea r10, [script_ranges]
.loop:
    cmp r8d, r9d
    jg .miss
    mov r11d, r8d
    add r11d, r9d
    shr r11d, 1
    mov ecx, r11d
    imul ecx, 12
    mov edx, [r10 + rcx + 0]
    cmp eax, edx
    jb .lower
    mov edx, [r10 + rcx + 4]
    cmp eax, edx
    ja .higher
    mov eax, [r10 + rcx + 8]
    ret
.lower:
    lea r9d, [r11d - 1]
    jmp .loop
.higher:
    lea r8d, [r11d + 1]
    jmp .loop
.miss:
    mov eax, SCRIPT_UNKNOWN
    ret

; unicode_script_extensions(edi=cp, rsi=out, edx=cap) -> rax count/-1
unicode_script_extensions:
    push rbx
    push rbp
    push r12
    mov r12d, edi
    mov rbx, rsi
    mov ebp, edx

    mov eax, r12d
    xor r8d, r8d
    mov r9d, SCRIPT_EXT_COUNT - 1
    lea r10, [script_ext_index]
.loop:
    cmp r8d, r9d
    jg .fallback
    mov r11d, r8d
    add r11d, r9d
    shr r11d, 1
    mov ecx, r11d
    shl ecx, 4
    mov edx, [r10 + rcx + 0]
    cmp eax, edx
    jb .lower
    mov edx, [r10 + rcx + 4]
    cmp eax, edx
    ja .higher
    mov edx, [r10 + rcx + 12]   ; count
    cmp edx, ebp
    ja .too_small
    mov ecx, [r10 + rcx + 8]    ; pool offset
    lea r10, [script_ext_pool]
    xor r8d, r8d
.copy:
    cmp r8d, edx
    jae .copied
    mov eax, [r10 + rcx*4]
    mov [rbx + r8*4], eax
    inc ecx
    inc r8d
    jmp .copy
.copied:
    mov eax, edx
    jmp .out
.lower:
    lea r9d, [r11d - 1]
    jmp .loop
.higher:
    lea r8d, [r11d + 1]
    jmp .loop
.fallback:
    test rbx, rbx
    jz .too_small
    cmp ebp, 1
    jb .too_small
    mov edi, r12d
    call unicode_script
    mov [rbx], eax
    mov eax, 1
    jmp .out
.too_small:
    mov rax, -1
.out:
    pop r12
    pop rbp
    pop rbx
    ret

section '.rodata' align 16
include 'unicode_script_data.inc'
