; raster.asm - image-backed coverage and composition primitives.
;
; Rectangles and blends are implemented by image.asm.  This file owns triangle
; coverage: signed 24.8 vertices, incremental Pineda edges, 64-bit
; accumulators, pixel-center samples, and an explicit top-left tie rule.

format ELF64
use64
include 'defs.inc'
include 'graphics.inc'

if defined BOOT_DIAGNOSTICS
extrn image_fill_image
extrn image_blend_image
extrn image_self_test
extrn image_init_packed
end if
extrn image_validate

public raster_triangle
if defined BOOT_DIAGNOSTICS
public raster_self_test
end if

section '.text' executable

; Edge setup.  Inputs are signed 24.8 fixed coordinates and a signed 24.8
; sample point.  Returns:
;   rax = edge value, rdx = per-pixel-x increment, rcx = per-pixel-y increment,
;   r8 = bias (0 for a top/left edge, 1 for a zero-excluding edge).
edge_setup:
    push rbx
    mov r10, rdx
    sub r10, rdi                    ; dx
    mov r11, rcx
    sub r11, rsi                    ; dy
    mov rax, r9
    sub rax, rsi                    ; py - ay
    imul rax, r10
    mov rbx, r8
    sub rbx, rdi                    ; px - ax
    imul rbx, r11
    sub rax, rbx                    ; edge value
    mov rdx, r11
    neg rdx
    shl rdx, 8                      ; -dy * 256
    mov rcx, r10
    shl rcx, 8                      ; dx * 256
    xor r8d, r8d
    test r11, r11
    js .done
    jnz .not_top_left
    test r10, r10
    jle .not_top_left
.done:
    pop rbx
    ret
.not_top_left:
    mov r8d, 1
    pop rbx
    ret

; rdi=image, rsi=vertices {x0,y0,x1,y1,x2,y2} signed 24.8, edx=color
raster_triangle:
    push rbp
    mov rbp, rsp
    push rbx
    push r12
    push r13
    push r14
    push r15
    sub rsp, 192
    mov r12, rdi
    mov r13d, edx
    test r12, r12
    jz .done
    push rsi
    mov rdi, r12
    call image_validate_for_triangle
    pop rsi
    test eax, eax
    jz .done
    ; vertex locals
    mov eax, [rsi + 0]
    mov [rsp + 0], eax
    mov eax, [rsi + 4]
    mov [rsp + 4], eax
    mov eax, [rsi + 8]
    mov [rsp + 8], eax
    mov eax, [rsi + 12]
    mov [rsp + 12], eax
    mov eax, [rsi + 16]
    mov [rsp + 16], eax
    mov eax, [rsi + 20]
    mov [rsp + 20], eax
    ; Guard bound: |coordinate| <= 2^20 pixels in 24.8 fixed point.
    mov ecx, 6
    xor edx, edx
.guard:
    mov eax, [rsp + rdx*4]
    cmp eax, 0x10000000
    jg .done
    cmp eax, -0x10000000
    jl .done
    inc edx
    dec ecx
    jnz .guard
    ; area
    movsxd rax, dword [rsp + 8]
    sub eax, [rsp + 0]
    movsxd rcx, dword [rsp + 12]
    sub ecx, [rsp + 4]
    movsxd rdx, dword [rsp + 16]
    sub edx, [rsp + 0]
    movsxd rbx, dword [rsp + 20]
    sub ebx, [rsp + 4]
    movsxd rax, eax
    movsxd rcx, ecx
    movsxd rdx, edx
    movsxd rbx, ebx
    imul rax, rbx
    imul rcx, rdx
    sub rax, rcx
    test rax, rax
    jz .done
    jns .positive
    ; swap v1/v2
    mov eax, [rsp + 8]
    mov ecx, [rsp + 16]
    mov [rsp + 8], ecx
    mov [rsp + 16], eax
    mov eax, [rsp + 12]
    mov ecx, [rsp + 20]
    mov [rsp + 12], ecx
    mov [rsp + 20], eax
    movsxd rax, dword [rsp + 8]
    sub eax, [rsp + 0]
    movsxd rcx, dword [rsp + 12]
    sub ecx, [rsp + 4]
    movsxd rdx, dword [rsp + 16]
    sub edx, [rsp + 0]
    movsxd rbx, dword [rsp + 20]
    sub ebx, [rsp + 4]
    movsxd rax, eax
    movsxd rcx, ecx
    movsxd rdx, edx
    movsxd rbx, ebx
    imul rax, rbx
    imul rcx, rdx
    sub rax, rcx
.positive:
    ; bounding box in pixels: floor(min) .. ceil(max)
    mov eax, [rsp + 0]
    mov ecx, [rsp + 8]
    cmp ecx, eax
    jge .mx1
    mov eax, ecx
.mx1:
    mov ecx, [rsp + 16]
    cmp ecx, eax
    jge .mx2
    mov eax, ecx
.mx2:
    sar eax, 8
    mov [rsp + 24], eax
    mov eax, [rsp + 0]
    mov ecx, [rsp + 8]
    cmp ecx, eax
    jle .xx1
    mov eax, ecx
.xx1:
    mov ecx, [rsp + 16]
    cmp ecx, eax
    jle .xx2
    mov eax, ecx
.xx2:
    add eax, 255
    sar eax, 8
    inc eax
    mov [rsp + 28], eax
    mov eax, [rsp + 4]
    mov ecx, [rsp + 12]
    cmp ecx, eax
    jge .my1
    mov eax, ecx
.my1:
    mov ecx, [rsp + 20]
    cmp ecx, eax
    jge .my2
    mov eax, ecx
.my2:
    sar eax, 8
    mov [rsp + 32], eax
    mov eax, [rsp + 4]
    mov ecx, [rsp + 12]
    cmp ecx, eax
    jle .yy1
    mov eax, ecx
.yy1:
    mov ecx, [rsp + 20]
    cmp ecx, eax
    jle .yy2
    mov eax, ecx
.yy2:
    add eax, 255
    sar eax, 8
    inc eax
    mov [rsp + 36], eax
    ; clip to image
    cmp dword [rsp + 24], 0
    jge .cx0
    mov dword [rsp + 24], 0
.cx0:
    cmp dword [rsp + 32], 0
    jge .cy0
    mov dword [rsp + 32], 0
.cy0:
    mov eax, [r12 + IMG_W]
    cmp [rsp + 28], eax
    jle .cx1
    mov [rsp + 28], eax
.cx1:
    mov eax, [r12 + IMG_H]
    cmp [rsp + 36], eax
    jle .cy1
    mov [rsp + 36], eax
.cy1:
    mov eax, [rsp + 24]
    cmp eax, [rsp + 28]
    jge .done
    mov eax, [rsp + 32]
    cmp eax, [rsp + 36]
    jge .done
    ; image plane
    mov rax, [r12 + IMG_PLANES]
    mov r15, [rax + PLN_BASE]
    mov r14d, [rax + PLN_PITCH]
    ; sample point at (minx,miny) center
    mov r8d, [rsp + 24]
    shl r8, 8
    add r8, 128
    mov r9d, [rsp + 32]
    shl r9, 8
    add r9, 128
    ; edge 0: v0 -> v1
    movsxd rdi, dword [rsp + 0]
    movsxd rsi, dword [rsp + 4]
    movsxd rdx, dword [rsp + 8]
    movsxd rcx, dword [rsp + 12]
    call edge_setup
    mov [rsp + 48], rax
    mov [rsp + 72], rdx
    mov [rsp + 80], rcx
    mov [rsp + 120], r8
    ; edge 1: v1 -> v2
    movsxd rdi, dword [rsp + 8]
    movsxd rsi, dword [rsp + 12]
    movsxd rdx, dword [rsp + 16]
    movsxd rcx, dword [rsp + 20]
    mov r8d, [rsp + 24]
    shl r8, 8
    add r8, 128
    mov r9d, [rsp + 32]
    shl r9, 8
    add r9, 128
    call edge_setup
    mov [rsp + 56], rax
    mov [rsp + 88], rdx
    mov [rsp + 96], rcx
    mov [rsp + 128], r8
    ; edge 2: v2 -> v0
    movsxd rdi, dword [rsp + 16]
    movsxd rsi, dword [rsp + 20]
    movsxd rdx, dword [rsp + 0]
    movsxd rcx, dword [rsp + 4]
    mov r8d, [rsp + 24]
    shl r8, 8
    add r8, 128
    mov r9d, [rsp + 32]
    shl r9, 8
    add r9, 128
    call edge_setup
    mov [rsp + 64], rax
    mov [rsp + 104], rdx
    mov [rsp + 112], rcx
    mov [rsp + 136], r8
    ; row pointer
    mov eax, [rsp + 32]
    imul rax, r14
    add r15, rax
    mov eax, [rsp + 24]
    shl eax, 2
    add r15, rax
    mov r11d, [rsp + 36]
    sub r11d, [rsp + 32]            ; rows
.row:
    test r11d, r11d
    jz .done
    mov r8, [rsp + 48]
    mov r9, [rsp + 56]
    mov r10, [rsp + 64]
    mov ebx, [rsp + 28]
    sub ebx, [rsp + 24]             ; columns
    mov rdi, r15
    mov ecx, [rsp + 24]
.col:
    test ebx, ebx
    jz .row_end
    cmp r8, [rsp + 120]
    jl .skip
    cmp r9, [rsp + 128]
    jl .skip
    cmp r10, [rsp + 136]
    jl .skip
    mov eax, r13d
    cmp dword [r12 + IMG_FORMAT], IMG_FMT_BGRX
    jne .store
    or eax, 0xFF000000
.store:
    mov [rdi], eax
.skip:
    add r8, [rsp + 72]
    add r9, [rsp + 88]
    add r10, [rsp + 104]
    add rdi, 4
    inc ecx
    dec ebx
    jmp .col
.row_end:
    ; advance edge values to the next row's first sample
    mov rax, [rsp + 80]
    add [rsp + 48], rax
    mov rax, [rsp + 96]
    add [rsp + 56], rax
    mov rax, [rsp + 112]
    add [rsp + 64], rax
    add r15, r14
    dec r11d
    jmp .row
.done:
    add rsp, 192
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    pop rbp
    ret

; rdi=image -> eax 1 if it is a packed 32-bit image
image_validate_for_triangle:
    test rdi, rdi
    jz .bad
    mov eax, [rdi + IMG_FORMAT]
    cmp eax, IMG_FMT_BGRX
    je .check
    cmp eax, IMG_FMT_BGRA
    jne .bad
.check:
    jmp image_validate
.bad:
    xor eax, eax
    ret

if defined BOOT_DIAGNOSTICS
; ---------------------------------------------------------------- test -----
raster_self_test:
    push rbx
    push r12
    push r13
    call image_self_test
    test eax, eax
    jnz .image_fail
    lea rdi, [raster_image]
    lea rsi, [raster_pixels]
    mov edx, 64
    mov ecx, 64
    mov r8d, IMG_FMT_BGRX
    mov r9d, 64 * 64 * 4
    call image_init_packed
    cmp eax, 1
    jne .fail1
    lea rdi, [raster_image]
    xor esi, esi
    xor edx, edx
    mov ecx, 64
    mov r8d, 64
    xor r9d, r9d
    call image_fill_image
    ; transparent source is an exact identity
    mov dword [raster_pixels], 0xFF112233
    lea rdi, [raster_image]
    xor esi, esi
    xor edx, edx
    mov ecx, 1
    mov r8d, 1
    mov r9d, 0x00FF0000
    call image_blend_image
    cmp dword [raster_pixels], 0xFF112233
    jne .fail2
    ; opaque source replaces
    lea rdi, [raster_image]
    mov esi, 1
    xor edx, edx
    mov ecx, 1
    mov r8d, 1
    mov r9d, 0xFFFF0000
    call image_blend_image
    cmp dword [raster_pixels + 4], 0xFFFF0000
    jne .fail3
    ; oblique triangle coverage
    lea rdi, [raster_image]
    lea rsi, [raster_tri]
    mov edx, 0xFF00FF00
    call raster_triangle
    cmp dword [raster_pixels + (10*64 + 10)*4], 0xFF00FF00
    jne .fail4
    cmp dword [raster_pixels + (10*64 + 12)*4], 0xFF00FF00
    jne .fail4
    cmp dword [raster_pixels + (15*64 + 15)*4], 0xFF00FF00
    jne .fail4
    cmp dword [raster_pixels + (3*64 + 3)*4], 0xFF000000
    jne .fail4
    cmp dword [raster_pixels + (20*64 + 20)*4], 0xFF000000
    jne .fail4
    cmp dword [raster_pixels + (25*64 + 5)*4], 0xFF000000
    jne .fail4
    ; shared diagonal ownership: first triangle must not own the tie
    lea rdi, [raster_image]
    xor esi, esi
    xor edx, edx
    mov ecx, 64
    mov r8d, 64
    xor r9d, r9d
    call image_fill_image
    lea rdi, [raster_image]
    lea rsi, [raster_shared_a]
    mov edx, 0xFFFF0000
    call raster_triangle
    cmp dword [raster_pixels + (0*64 + 31)*4], 0xFF000000
    jne .fail5
    ; only the second triangle owns the shared sample
    lea rdi, [raster_image]
    lea rsi, [raster_shared_b]
    mov edx, 0xFF0000FF
    call raster_triangle
    cmp dword [raster_pixels + (0*64 + 31)*4], 0xFF0000FF
    jne .fail5
    ; negative winding produces the same coverage
    lea rdi, [raster_image]
    xor esi, esi
    xor edx, edx
    mov ecx, 64
    mov r8d, 64
    xor r9d, r9d
    call image_fill_image
    lea rdi, [raster_image]
    lea rsi, [raster_tri_neg]
    mov edx, 0xFF00FF00
    call raster_triangle
    cmp dword [raster_pixels + (10*64 + 10)*4], 0xFF00FF00
    jne .fail6
    cmp dword [raster_pixels + (20*64 + 20)*4], 0xFF000000
    jne .fail6
    ; translated/scaled oblique triangle
    lea rdi, [raster_image]
    xor esi, esi
    xor edx, edx
    mov ecx, 64
    mov r8d, 64
    xor r9d, r9d
    call image_fill_image
    lea rdi, [raster_image]
    lea rsi, [raster_tri_shift]
    mov edx, 0xFF00FF00
    call raster_triangle
    cmp dword [raster_pixels + (36*64 + 36)*4], 0xFF00FF00
    jne .fail7
    cmp dword [raster_pixels + (48*64 + 48)*4], 0xFF000000
    jne .fail7
    ; zero area and out-of-guard vertices are no-ops
    lea rdi, [raster_image]
    xor esi, esi
    xor edx, edx
    mov ecx, 64
    mov r8d, 64
    xor r9d, r9d
    call image_fill_image
    lea rdi, [raster_image]
    lea rsi, [raster_degenerate]
    mov edx, 0xFFFF0000
    call raster_triangle
    lea rdi, [raster_image]
    lea rsi, [raster_extreme]
    mov edx, 0xFFFF0000
    call raster_triangle
    cmp dword [raster_pixels + (32*64 + 32)*4], 0xFF000000
    jne .fail8
    ; all six vertex orders own the same coverage
    xor r12d, r12d
.perm:
    cmp r12d, 6
    jae .perm_done
    lea rdi, [raster_image]
    xor esi, esi
    xor edx, edx
    mov ecx, 64
    mov r8d, 64
    xor r9d, r9d
    call image_fill_image
    lea rax, [raster_perms]
    mov rsi, [rax + r12*8]
    lea rdi, [raster_image]
    mov edx, 0xFF00FF00
    call raster_triangle
    cmp dword [raster_pixels + (10*64 + 10)*4], 0xFF00FF00
    jne .fail9
    cmp dword [raster_pixels + (20*64 + 20)*4], 0xFF000000
    jne .fail9
    inc r12d
    jmp .perm
.perm_done:
    xor eax, eax
    jmp .out
.image_fail:
    add eax, 100
    jmp .out
.fail1: mov eax, 1
    jmp .out
.fail2: mov eax, 2
    jmp .out
.fail3: mov eax, 3
    jmp .out
.fail4: mov eax, 4
    jmp .out
.fail5: mov eax, 5
    jmp .out
.fail6: mov eax, 6
    jmp .out
.fail7: mov eax, 7
    jmp .out
.fail8: mov eax, 8
    jmp .out
.fail9: mov eax, 9
.out:
    pop r13
    pop r12
    pop rbx
    ret

section '.data'
align 4
raster_tri:
    dd 4*256, 4*256, 28*256, 9*256, 12*256, 30*256
raster_shared_a:
    dd 0, 0, 32*256, 0, 0, 32*256
raster_shared_b:
    dd 32*256, 0, 32*256, 32*256, 0, 32*256
raster_tri_neg:
    dd 4*256, 4*256, 12*256, 30*256, 28*256, 9*256
raster_tri_shift:
    dd 32*256, 32*256, 48*256, 32*256, 32*256, 48*256
raster_degenerate:
    dd 0, 0, 16*256, 16*256, 32*256, 32*256
raster_extreme:
    dd 0x7FFFFFF0, 0, 8, 8, 0, 8
raster_perms:
    dq raster_p0, raster_p1, raster_p2, raster_p3, raster_p4, raster_p5
raster_p0: dd 4*256, 4*256, 28*256, 9*256, 12*256, 30*256
raster_p1: dd 4*256, 4*256, 12*256, 30*256, 28*256, 9*256
raster_p2: dd 28*256, 9*256, 4*256, 4*256, 12*256, 30*256
raster_p3: dd 28*256, 9*256, 12*256, 30*256, 4*256, 4*256
raster_p4: dd 12*256, 30*256, 4*256, 4*256, 28*256, 9*256
raster_p5: dd 12*256, 30*256, 28*256, 9*256, 4*256, 4*256

section '.bss' writeable align 16
raster_image: rb IMG_SIZE
raster_pixels: rb 64 * 64 * 4
end if
