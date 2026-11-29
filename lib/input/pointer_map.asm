; pointer_map.asm - pure absolute/relative pointer coordinate mapping.
format ELF64
use64

include 'lib/input/pointer_map.inc'

public pointer_map_abs
public pointer_map_rel

section '.text' executable

; pointer_map_abs(snapshot, width, height, out) -> void
;   rdi = pointer snapshot, esi = scanout width, edx = scanout height,
;   rcx = out {u32 x, u32 y}.  Device coordinates are clamped to the
;   advertised axis range before scaling into [0, extent-1].
pointer_map_abs:
    push rbx
    mov r8d, esi                    ; width
    mov r9d, edx                    ; height
    ; x: (clamp(value) - min) * width / span
    test r8d, r8d
    jz .abs_x_zero
    mov ebx, [rdi + PS_MAXX]
    sub ebx, [rdi + PS_MINX]
    jbe .abs_x_zero
    mov eax, [rdi + PS_X]
    cmp eax, [rdi + PS_MINX]
    jae .abs_x_hi
    mov eax, [rdi + PS_MINX]
.abs_x_hi:
    cmp eax, [rdi + PS_MAXX]
    jbe .abs_x_ok
    mov eax, [rdi + PS_MAXX]
.abs_x_ok:
    sub eax, [rdi + PS_MINX]
    imul rax, r8
    xor edx, edx
    div rbx
    cmp rax, r8
    jb .abs_x_store
    lea eax, [r8 - 1]
    jmp .abs_x_done
.abs_x_store:
    mov eax, eax
.abs_x_done:
    mov [rcx + 0], eax
    jmp .abs_y
.abs_x_zero:
    mov dword [rcx + 0], 0
.abs_y:
    ; y: (clamp(value) - min) * height / span
    test r9d, r9d
    jz .abs_y_zero
    mov ebx, [rdi + PS_MAXY]
    sub ebx, [rdi + PS_MINY]
    jbe .abs_y_zero
    mov eax, [rdi + PS_Y]
    cmp eax, [rdi + PS_MINY]
    jae .abs_y_hi
    mov eax, [rdi + PS_MINY]
.abs_y_hi:
    cmp eax, [rdi + PS_MAXY]
    jbe .abs_y_ok
    mov eax, [rdi + PS_MAXY]
.abs_y_ok:
    sub eax, [rdi + PS_MINY]
    imul rax, r9
    xor edx, edx
    div rbx
    cmp rax, r9
    jb .abs_y_store
    lea eax, [r9 - 1]
    jmp .abs_y_done
.abs_y_store:
    mov eax, eax
.abs_y_done:
    mov [rcx + 4], eax
    pop rbx
    ret
.abs_y_zero:
    mov dword [rcx + 4], 0
    pop rbx
    ret

; pointer_map_rel(snapshot, width, height, inout) -> void
;   rdi = pointer snapshot, esi = scanout width, edx = scanout height,
;   rcx = in/out {u32 x, u32 y}.  The native profile uses one device count per
;   display pixel; signed deltas are accumulated in 64 bits and clamped.
pointer_map_rel:
    movsxd r8, dword [rdi + PS_DX]
    movsxd r9, dword [rdi + PS_DY]
    mov eax, [rcx + 0]
    add r8, rax
    test r8, r8
    jns .rel_x_hi
    xor r8d, r8d
.rel_x_hi:
    test esi, esi
    jz .rel_x_zero
    cmp r8d, esi
    jb .rel_x_ok
    mov r8d, esi
    dec r8d
    jmp .rel_x_ok
.rel_x_zero:
    xor r8d, r8d
.rel_x_ok:
    mov [rcx + 0], r8d
    mov eax, [rcx + 4]
    add r9, rax
    test r9, r9
    jns .rel_y_hi
    xor r9d, r9d
.rel_y_hi:
    test edx, edx
    jz .rel_y_zero
    cmp r9d, edx
    jb .rel_y_ok
    mov r9d, edx
    dec r9d
    jmp .rel_y_ok
.rel_y_zero:
    xor r9d, r9d
.rel_y_ok:
    mov [rcx + 4], r9d
    ret
