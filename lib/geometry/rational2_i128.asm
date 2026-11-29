include 'rational2_i128.inc'
include 'geometry_i32.inc'
include '../numeric/i256.inc'

format ELF64
use64

section '.text' executable

public hpoint_from_i32
public hpoint_cmp_x
public hpoint_cmp_y
public hpoint_cmp_xy
public segment_intersection_i32
extrn i256_mul_i128
extrn i256_cmp

hpoint_from_i32:
    movsxd rax, dword [rsi]
    mov [rdi], rax
    mov rcx, rax
    sar rcx, 63
    mov [rdi + 8], rcx
    movsxd rax, dword [rsi + 4]
    mov [rdi + 16], rax
    mov rcx, rax
    sar rcx, 63
    mov [rdi + 24], rcx
    mov qword [rdi + 32], 1
    mov qword [rdi + 40], 0
    xor eax, eax
    ret

hpoint_cmp_x:
    push rbx
    push r12
    sub rsp, 72
    mov rbx, rdi
    mov r12, rsi
    mov rdi, rbx
    lea rsi, [r12 + HP_DEN]
    mov rdx, rsp
    call i256_mul_i128
    mov rdi, r12
    lea rsi, [rbx + HP_DEN]
    lea rdx, [rsp + 32]
    call i256_mul_i128
    mov rdi, rsp
    lea rsi, [rsp + 32]
    call i256_cmp
    add rsp, 72
    pop r12
    pop rbx
    ret

hpoint_cmp_y:
    push rbx
    push r12
    sub rsp, 72
    mov rbx, rdi
    mov r12, rsi
    lea rdi, [rbx + HP_Y]
    lea rsi, [r12 + HP_DEN]
    mov rdx, rsp
    call i256_mul_i128
    lea rdi, [r12 + HP_Y]
    lea rsi, [rbx + HP_DEN]
    lea rdx, [rsp + 32]
    call i256_mul_i128
    mov rdi, rsp
    lea rsi, [rsp + 32]
    call i256_cmp
    add rsp, 72
    pop r12
    pop rbx
    ret

hpoint_cmp_xy:
    push rbx
    push r12
    sub rsp, 8
    mov rbx, rdi
    mov r12, rsi
    call hpoint_cmp_x
    test eax, eax
    jnz .done
    mov rdi, rbx
    mov rsi, r12
    call hpoint_cmp_y
.done:
    add rsp, 8
    pop r12
    pop rbx
    ret


; rdi=x1, rsi=y1, rdx=x2, rcx=y2 -> rdx:rax signed cross
rat_cross_i64:
    mov r10, rdx
    mov rax, rdi
    imul rcx
    mov r8, rax
    mov r9, rdx
    mov rax, rsi
    imul r10
    sub r8, rax
    sbb r9, rdx
    mov rax, r8
    mov rdx, r9
    ret

; rdi=&i128 a, rsi=i64 b, rdx=&i128 out; low 128 bits of a*b
rat_mul128_64:
    mov rcx, rdx
    mov r8, [rdi]
    mov r9, [rdi + 8]
    mov rax, r8
    mul rsi
    mov r10, rax
    mov r11, rdx
    mov rax, r9
    mul rsi
    add r11, rax
    test rsi, rsi
    jns .signed_ok
    sub r11, r8
.signed_ok:
    mov [rcx], r10
    mov [rcx + 8], r11
    ret

; rdi=out, rsi=&segment, rdx=&status
segment_intersection_i32:
    test rdi, rdi
    jz .bad
    test rsi, rsi
    jz .bad
    test rdx, rdx
    jz .bad
    push rbx
    push r12
    sub rsp, 152
    mov rbx, rdi
    mov r12, rdx
    mov [rsp + 144], rsi

    ; r = B-A, s = D-C, q = C-A
    movsxd rax, dword [rsi + SEG_BX]
    movsxd rcx, dword [rsi + SEG_AX]
    sub rax, rcx
    mov [rsp], rax
    movsxd rax, dword [rsi + SEG_BY]
    movsxd rcx, dword [rsi + SEG_AY]
    sub rax, rcx
    mov [rsp + 8], rax
    movsxd rax, dword [rsi + SEG_DX]
    movsxd rcx, dword [rsi + SEG_CX]
    sub rax, rcx
    mov [rsp + 16], rax
    movsxd rax, dword [rsi + SEG_DY]
    movsxd rcx, dword [rsi + SEG_CY]
    sub rax, rcx
    mov [rsp + 24], rax
    movsxd rax, dword [rsi + SEG_CX]
    movsxd rcx, dword [rsi + SEG_AX]
    sub rax, rcx
    mov [rsp + 32], rax
    movsxd rax, dword [rsi + SEG_CY]
    movsxd rcx, dword [rsi + SEG_AY]
    sub rax, rcx
    mov [rsp + 40], rax

    mov rax, [rsp]
    or rax, [rsp + 8]
    jz .degenerate
    mov rax, [rsp + 16]
    or rax, [rsp + 24]
    jz .degenerate

    ; den = cross(r,s)
    mov rdi, [rsp]
    mov rsi, [rsp + 8]
    mov rdx, [rsp + 16]
    mov rcx, [rsp + 24]
    call rat_cross_i64
    mov [rsp + 48], rax
    mov [rsp + 56], rdx
    mov rax, [rsp + 48]
    or rax, [rsp + 56]
    jnz .nonparallel

    ; collinear if cross(q,r) == 0
    mov rdi, [rsp + 32]
    mov rsi, [rsp + 40]
    mov rdx, [rsp]
    mov rcx, [rsp + 8]
    call rat_cross_i64
    or rax, rdx
    jz .collinear
    mov dword [r12], 0
    jmp .done

.nonparallel:
    ; t_num = cross(q,s), u_num = cross(q,r)
    mov rdi, [rsp + 32]
    mov rsi, [rsp + 40]
    mov rdx, [rsp + 16]
    mov rcx, [rsp + 24]
    call rat_cross_i64
    mov [rsp + 64], rax
    mov [rsp + 72], rdx
    mov rdi, [rsp + 32]
    mov rsi, [rsp + 40]
    mov rdx, [rsp]
    mov rcx, [rsp + 8]
    call rat_cross_i64
    mov [rsp + 80], rax
    mov [rsp + 88], rdx

    ; Normalize den > 0.
    mov rax, [rsp + 56]
    test rax, rax
    jns .den_ok
    not qword [rsp + 48]
    not qword [rsp + 56]
    add qword [rsp + 48], 1
    adc qword [rsp + 56], 0
    not qword [rsp + 64]
    not qword [rsp + 72]
    add qword [rsp + 64], 1
    adc qword [rsp + 72], 0
    not qword [rsp + 80]
    not qword [rsp + 88]
    add qword [rsp + 80], 1
    adc qword [rsp + 88], 0
.den_ok:
    ; 0 <= t_num <= den
    mov rax, [rsp + 72]
    test rax, rax
    js .none
    mov rcx, [rsp + 56]
    cmp rax, rcx
    ja .none
    jb .t_ok
    mov rax, [rsp + 64]
    cmp rax, [rsp + 48]
    ja .none
.t_ok:
    mov rax, [rsp + 88]
    test rax, rax
    js .none
    mov rcx, [rsp + 56]
    cmp rax, rcx
    ja .none
    jb .u_ok
    mov rax, [rsp + 80]
    cmp rax, [rsp + 48]
    ja .none
.u_ok:
    ; X = A.x*den + r.x*t_num
    mov r10, [rsp + 144]
    movsxd rsi, dword [r10 + SEG_AX]
    lea rdi, [rsp + 48]
    lea rdx, [rsp + 96]
    call rat_mul128_64
    lea rdi, [rsp + 64]
    mov rsi, [rsp]
    lea rdx, [rsp + 128]
    call rat_mul128_64
    mov rax, [rsp + 128]
    add [rsp + 96], rax
    mov rax, [rsp + 136]
    adc [rsp + 104], rax

    ; Y = A.y*den + r.y*t_num
    mov r10, [rsp + 144]
    movsxd rsi, dword [r10 + SEG_AY]
    lea rdi, [rsp + 48]
    lea rdx, [rsp + 112]
    call rat_mul128_64
    lea rdi, [rsp + 64]
    mov rsi, [rsp + 8]
    lea rdx, [rsp + 128]
    call rat_mul128_64
    mov rax, [rsp + 128]
    add [rsp + 112], rax
    mov rax, [rsp + 136]
    adc [rsp + 120], rax

    mov rax, [rsp + 96]
    mov [rbx + HP_X], rax
    mov rax, [rsp + 104]
    mov [rbx + HP_X + 8], rax
    mov rax, [rsp + 112]
    mov [rbx + HP_Y], rax
    mov rax, [rsp + 120]
    mov [rbx + HP_Y + 8], rax
    mov rax, [rsp + 48]
    mov [rbx + HP_DEN], rax
    mov rax, [rsp + 56]
    mov [rbx + HP_DEN + 8], rax
    mov dword [r12], 1
    jmp .done

.none:
    mov dword [r12], 0
    jmp .done
.collinear:
    mov dword [r12], 2
    jmp .done
.degenerate:
    mov dword [r12], 3
.done:
    xor eax, eax
    add rsp, 152
    pop r12
    pop rbx
    ret
.bad:
    mov eax, 1
    ret
