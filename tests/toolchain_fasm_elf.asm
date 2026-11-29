; Relocatable operands: fasm 1.73.35 "format ELF64" and the in-guest
; toolchain must emit the same section bytes (relocated fields zero) and the
; same relocations (place, kind, symbol, addend); see toolchain_fasm_test.c.
format ELF64

public entry_point
public shared_value
extrn ext_func
extrn ext_data

section '.text' executable align 16
entry_point:
    call ext_func
    call local_func
    jmp ext_func
    jz ext_func
    jnz near local_func
    mov rax, ext_data
    mov rax, [ext_data]
    lea rsi, [ext_data + 16]
    mov eax, [shared_value]
    lea rdi, [shared_value + 4]
    mov rcx, shared_value
    mov eax, local_func
    push local_func
    add rax, shared_value
    cmp rbx, shared_value
    and ecx, shared_value
    mov dword [rax], shared_value
    mov qword [rax + 8], local_func
    imul rax, rbx, shared_value
    mov edx, [rbx + shared_value]
    mov edx, [rbx + rcx * 8 + shared_value]
    mov edx, [rcx * 2 + shared_value + 8]
    mov qword [shared_value], 7
    cmp byte [ext_data + 3], 1
    lea rax, [entry_point]
    jmp local_func
local_func:
    mov rax, [pointers + 8]
    ret

section '.data' writeable align 8
shared_value dd 5
             dd 0
pointers     dq entry_point, local_func + 8, ext_data, ext_data - 8
             dd shared_value, local_func, ext_func
