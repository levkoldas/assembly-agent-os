; fenwick_u64.asm - concrete Fenwick tree over caller-owned u64 storage.

format ELF64
use64

include 'fenwick_u64.inc'

public fw_init
public fw_add
public fw_prefix
public fw_find

section '.text' executable

fw_init:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test edx, edx
    jz .bad
    mov [rdi + FW_TREE], rsi
    mov [rdi + FW_N], edx
    mov rdi, rsi
    xor eax, eax
    mov ecx, edx
    inc ecx
    rep stosq
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; fw_add(rdi=ctx, esi=index, rdx=delta)
fw_add:
    test rdi, rdi
    jz .bad
    cmp esi, [rdi + FW_N]
    jae .bad
    mov r8, [rdi + FW_TREE]
    lea ecx, [rsi + 1]
.loop:
    cmp ecx, [rdi + FW_N]
    ja .done
    add [r8 + rcx*8], rdx
    mov eax, ecx
    neg eax
    and eax, ecx
    add ecx, eax
    jmp .loop
.done:
    xor eax, eax
    ret
.bad:
    mov eax, 1
    ret

; fw_prefix(rdi=ctx, esi=end)
fw_prefix:
    test rdi, rdi
    jz .zero
    mov ecx, esi
    cmp ecx, [rdi + FW_N]
    jbe .ok
    mov ecx, [rdi + FW_N]
.ok:
    mov r8, [rdi + FW_TREE]
    xor eax, eax
.loop:
    test ecx, ecx
    jz .done
    add rax, [r8 + rcx*8]
    mov edx, ecx
    neg edx
    and edx, ecx
    sub ecx, edx
    jmp .loop
.done:
    ret
.zero:
    xor eax, eax
    ret

; fw_find(rdi=ctx, rdx=target) -> smallest index with prefix > target, else n
fw_find:
    test rdi, rdi
    jz .none
    mov r8, [rdi + FW_TREE]
    mov r9d, [rdi + FW_N]
    xor eax, eax             ; position
    mov ecx, 1
.top:
    lea r10d, [ecx + ecx]
    cmp r10d, r9d
    ja .step
    mov ecx, r10d
    jmp .top
.step:
    test ecx, ecx
    jz .ready
    lea r10d, [eax + ecx]
    cmp r10d, r9d
    ja .advance
    mov r11, [r8 + r10*8]
    cmp rdx, r11
    jb .advance
    sub rdx, r11
    mov eax, r10d
.advance:
    shr ecx, 1
    jmp .step
.ready:
    ret
.none:
    xor eax, eax
    ret
